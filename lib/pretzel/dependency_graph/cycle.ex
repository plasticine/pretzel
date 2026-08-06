defmodule Pretzel.DependencyGraph.Cycle do
  @moduledoc false

  @spec find([String.t()], %{String.t() => [String.t()]}) :: [String.t()] | nil
  def find(names, dependencies) do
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
end
