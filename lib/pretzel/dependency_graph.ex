defmodule Pretzel.DependencyGraph do
  @moduledoc """
  Validates and queries the static process dependency graph.

  Build a graph from declaration-ordered process records after field-level config
  validation. Lifecycle queries preserve declaration order when several nodes are
  eligible at the same point.
  """

  alias Pretzel.Config.Process

  @enforce_keys [:dependencies, :dependants, :topological_order]
  defstruct [:dependencies, :dependants, :topological_order]

  @opaque t :: %__MODULE__{
            dependencies: %{String.t() => [String.t()]},
            dependants: %{String.t() => [String.t()]},
            topological_order: [String.t()]
          }

  @type validation_error ::
          {:duplicate_process, String.t()}
          | {:duplicate_dependency, String.t(), String.t()}
          | {:missing_dependency, String.t(), String.t()}
          | {:self_dependency, String.t()}
          | {:cycle, [String.t()]}
          | {:dependency_without_health_check, String.t(), String.t()}

  @doc """
  Builds a validated graph from declaration-ordered process records.

  Validation errors identify the process names needed to produce a config error
  at the loading boundary. The returned graph contains no process state.
  """
  @spec new([Process.t()]) :: {:ok, t()} | {:error, validation_error()}
  def new(processes) when is_list(processes) do
    with :ok <- validate_unique_process_names(processes),
         :ok <- validate_unique_dependencies(processes),
         names = Enum.map(processes, & &1.name),
         name_set = MapSet.new(names),
         :ok <- validate_dependency_targets(processes, name_set),
         :ok <- validate_self_dependencies(processes),
         dependencies = Map.new(processes, &{&1.name, &1.depends_on}),
         nil <- find_cycle(names, dependencies),
         dependants = build_dependants(names, processes),
         :ok <- validate_dependency_health(processes, dependants) do
      positions = names |> Enum.with_index() |> Map.new()
      topological_order = stable_topological_order(names, dependencies, dependants, positions)

      {:ok,
       %__MODULE__{
         dependencies: dependencies,
         dependants: dependants,
         topological_order: topological_order
       }}
    else
      {:error, _reason} = error -> error
      cycle when is_list(cycle) -> {:error, {:cycle, cycle}}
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

  defp validate_unique_process_names(processes) do
    case find_duplicate(Enum.map(processes, & &1.name)) do
      nil -> :ok
      name -> {:error, {:duplicate_process, name}}
    end
  end

  defp validate_unique_dependencies(processes) do
    Enum.find_value(processes, :ok, fn process ->
      case find_duplicate(process.depends_on) do
        nil -> false
        dependency -> {:error, {:duplicate_dependency, process.name, dependency}}
      end
    end)
  end

  defp validate_dependency_targets(processes, names) do
    Enum.find_value(processes, :ok, fn process ->
      case Enum.find(process.depends_on, &(not MapSet.member?(names, &1))) do
        nil -> false
        dependency -> {:error, {:missing_dependency, process.name, dependency}}
      end
    end)
  end

  defp validate_self_dependencies(processes) do
    case Enum.find(processes, &(&1.name in &1.depends_on)) do
      nil -> :ok
      process -> {:error, {:self_dependency, process.name}}
    end
  end

  defp validate_dependency_health(processes, dependants) do
    case Enum.find(processes, fn process ->
           is_nil(process.health_check) and Map.fetch!(dependants, process.name) != []
         end) do
      nil ->
        :ok

      process ->
        [dependant | _rest] = Map.fetch!(dependants, process.name)
        {:error, {:dependency_without_health_check, process.name, dependant}}
    end
  end

  defp find_duplicate(values) do
    Enum.reduce_while(values, MapSet.new(), fn value, seen ->
      if MapSet.member?(seen, value) do
        {:halt, value}
      else
        {:cont, MapSet.put(seen, value)}
      end
    end)
    |> case do
      %MapSet{} -> nil
      duplicate -> duplicate
    end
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

  defp find_cycle(names, dependencies) do
    Enum.reduce_while(names, %{}, fn name, states ->
      case visit(name, dependencies, states, []) do
        {:ok, updated_states} -> {:cont, updated_states}
        {:cycle, cycle} -> {:halt, cycle}
      end
    end)
    |> case do
      states when is_map(states) -> nil
      cycle -> cycle
    end
  end

  defp visit(name, dependencies, states, path) do
    case Map.get(states, name) do
      :visited ->
        {:ok, states}

      nil ->
        states = Map.put(states, name, :visiting)
        path = path ++ [name]

        dependencies
        |> Map.fetch!(name)
        |> Enum.reduce_while({:ok, states}, fn dependency, {:ok, current_states} ->
          case Map.get(current_states, dependency) do
            :visiting ->
              cycle = Enum.drop_while(path, &(&1 != dependency)) ++ [dependency]
              {:halt, {:cycle, cycle}}

            :visited ->
              {:cont, {:ok, current_states}}

            nil ->
              case visit(dependency, dependencies, current_states, path) do
                {:ok, updated_states} -> {:cont, {:ok, updated_states}}
                {:cycle, cycle} -> {:halt, {:cycle, cycle}}
              end
          end
        end)
        |> case do
          {:ok, updated_states} -> {:ok, Map.put(updated_states, name, :visited)}
          {:cycle, cycle} -> {:cycle, cycle}
        end
    end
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
