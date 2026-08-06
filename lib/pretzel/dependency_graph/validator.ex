defmodule Pretzel.DependencyGraph.Validator do
  @moduledoc false

  alias Pretzel.DependencyGraph.Cycle

  @type validation_error ::
          {:duplicate_process, String.t()}
          | {:duplicate_dependency, String.t(), String.t()}
          | {:missing_dependency, String.t(), String.t()}
          | {:self_dependency, String.t()}
          | {:cycle, [String.t()]}
          | {:dependency_without_readiness, String.t(), String.t()}

  @spec validate([Pretzel.Config.Process.t()]) :: :ok | {:error, validation_error()}
  def validate(processes) do
    with :ok <- unique_process_names(processes),
         :ok <- unique_dependencies(processes),
         names = Enum.map(processes, & &1.name),
         name_set = MapSet.new(names),
         :ok <- dependency_targets(processes, name_set),
         :ok <- self_dependencies(processes),
         dependencies = Map.new(processes, &{&1.name, &1.depends_on}),
         nil <- Cycle.find(names, dependencies),
         :ok <- dependency_readiness(processes) do
      :ok
    else
      {:error, _reason} = error -> error
      cycle when is_list(cycle) -> {:error, {:cycle, cycle}}
    end
  end

  defp unique_process_names(processes) do
    case duplicate(Enum.map(processes, & &1.name)) do
      nil -> :ok
      name -> {:error, {:duplicate_process, name}}
    end
  end

  defp unique_dependencies(processes) do
    Enum.find_value(processes, :ok, fn process ->
      case duplicate(process.depends_on) do
        nil -> false
        dependency -> {:error, {:duplicate_dependency, process.name, dependency}}
      end
    end)
  end

  defp dependency_targets(processes, names) do
    Enum.find_value(processes, :ok, fn process ->
      case Enum.find(process.depends_on, &(not MapSet.member?(names, &1))) do
        nil -> false
        dependency -> {:error, {:missing_dependency, process.name, dependency}}
      end
    end)
  end

  defp self_dependencies(processes) do
    case Enum.find(processes, &(&1.name in &1.depends_on)) do
      nil -> :ok
      process -> {:error, {:self_dependency, process.name}}
    end
  end

  defp dependency_readiness(processes) do
    case Enum.find(processes, fn process ->
           is_nil(process.ready) and dependant(processes, process.name) != nil
         end) do
      nil ->
        :ok

      process ->
        dependant = dependant(processes, process.name)
        {:error, {:dependency_without_readiness, process.name, dependant.name}}
    end
  end

  defp dependant(processes, dependency) do
    Enum.find(processes, &(dependency in &1.depends_on))
  end

  defp duplicate(values) do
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
end
