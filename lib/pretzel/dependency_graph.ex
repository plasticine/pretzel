defmodule Pretzel.DependencyGraph do
  @moduledoc """
  Stores and queries one immutable process dependency graph.

  Build the graph once from declaration-ordered process records. Lifecycle queries
  use only the stored adjacency maps and preserve declaration order when several
  nodes are eligible at the same point.
  """

  alias Pretzel.Config.Process
  alias Pretzel.DependencyGraph.Validator

  @enforce_keys [:dependencies, :dependants, :topological_order]
  defstruct [:dependencies, :dependants, :topological_order]

  @opaque t :: %__MODULE__{
            dependencies: %{String.t() => [String.t()]},
            dependants: %{String.t() => [String.t()]},
            topological_order: [String.t()]
          }

  @type validation_error :: Validator.validation_error()

  @doc """
  Builds a validated graph from declaration-ordered process records.

  Validation errors identify the process names needed to produce a configuration
  error at the loading boundary. The returned graph contains no process state.
  """
  @spec new([Process.t()]) :: {:ok, t()} | {:error, validation_error()}
  def new(processes) when is_list(processes) do
    with :ok <- Validator.validate(processes) do
      names = Enum.map(processes, & &1.name)
      dependencies = Map.new(processes, &{&1.name, &1.depends_on})
      dependants = build_dependants(names, processes)
      positions = names |> Enum.with_index() |> Map.new()
      topological_order = stable_topological_order(names, dependencies, dependants, positions)

      {:ok,
       %__MODULE__{
         dependencies: dependencies,
         dependants: dependants,
         topological_order: topological_order
       }}
    end
  end

  @doc """
  Returns every process in dependency-first startup order.
  """
  @spec topological_order(t()) :: [String.t()]
  def topological_order(%__MODULE__{topological_order: order}), do: order

  @doc """
  Returns every process in dependant-first shutdown order.
  """
  @spec shutdown_order(t()) :: [String.t()]
  def shutdown_order(%__MODULE__{topological_order: order}), do: Enum.reverse(order)

  @doc """
  Returns the direct dependencies of one process in declaration order.
  """
  @spec dependencies(t(), String.t()) :: [String.t()]
  def dependencies(%__MODULE__{dependencies: dependencies}, name) when is_binary(name) do
    Map.fetch!(dependencies, name)
  end

  @doc """
  Returns the direct dependants of one process in declaration order.
  """
  @spec dependants(t(), String.t()) :: [String.t()]
  def dependants(%__MODULE__{dependants: dependants}, name) when is_binary(name) do
    Map.fetch!(dependants, name)
  end

  @doc """
  Returns a process and its transitive dependencies in startup order.

  `name` must identify a process in the graph.
  """
  @spec dependency_closure(t(), String.t()) :: [String.t()]
  def dependency_closure(%__MODULE__{} = graph, name) when is_binary(name) do
    required = reachable_names(graph.dependencies, name)
    Enum.filter(graph.topological_order, &Map.has_key?(required, &1))
  end

  @doc """
  Returns a process and its transitive dependants in shutdown order.

  `name` must identify a process in the graph.
  """
  @spec dependant_closure(t(), String.t()) :: [String.t()]
  def dependant_closure(%__MODULE__{} = graph, name) when is_binary(name) do
    required = reachable_names(graph.dependants, name)
    Enum.filter(shutdown_order(graph), &Map.has_key?(required, &1))
  end

  defp build_dependants(names, processes) do
    dependants = Map.new(names, &{&1, []})

    processes
    |> Enum.reduce(dependants, fn process, graph ->
      Enum.reduce(process.depends_on, graph, fn dependency, updated_graph ->
        Map.update!(updated_graph, dependency, &[process.name | &1])
      end)
    end)
    |> Map.new(fn {name, names} -> {name, Enum.reverse(names)} end)
  end

  defp stable_topological_order(names, dependencies, dependants, positions) do
    indegrees = Map.new(names, &{&1, length(Map.fetch!(dependencies, &1))})
    ready = Enum.filter(names, &(Map.fetch!(indegrees, &1) == 0))

    build_topological_order(ready, indegrees, dependants, positions, [])
  end

  defp build_topological_order([], _indegrees, _dependants, _positions, order) do
    Enum.reverse(order)
  end

  defp build_topological_order(
         [name | ready],
         indegrees,
         dependants,
         positions,
         order
       ) do
    {indegrees, newly_ready} =
      Enum.reduce(Map.fetch!(dependants, name), {indegrees, []}, fn dependant,
                                                                    {degrees, unlocked} ->
        degree = Map.fetch!(degrees, dependant) - 1
        degrees = Map.put(degrees, dependant, degree)
        unlocked = if degree == 0, do: [dependant | unlocked], else: unlocked
        {degrees, unlocked}
      end)

    ready = Enum.sort_by(ready ++ newly_ready, &Map.fetch!(positions, &1))
    build_topological_order(ready, indegrees, dependants, positions, [name | order])
  end

  @spec reachable_names(%{String.t() => [String.t()]}, String.t()) :: %{String.t() => true}
  defp reachable_names(adjacency, name) do
    collect_reachable([name], adjacency, %{})
  end

  @spec collect_reachable([String.t()], %{String.t() => [String.t()]}, %{String.t() => true}) ::
          %{String.t() => true}
  defp collect_reachable([], _adjacency, visited), do: visited

  defp collect_reachable([name | rest], adjacency, visited) do
    if Map.has_key?(visited, name) do
      collect_reachable(rest, adjacency, visited)
    else
      neighbours = Map.fetch!(adjacency, name)
      collect_reachable(neighbours ++ rest, adjacency, Map.put(visited, name, true))
    end
  end
end
