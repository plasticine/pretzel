defmodule Pretzel.Config.Definition do
  @moduledoc """
  Holds one complete immutable stack definition.

  Every field derives from the same validated TOML document. Runtime code receives
  this value only after schema and graph validation succeeds, so it never rebuilds
  process lookup or dependency data from raw configuration.
  """

  alias Pretzel.Config.Process
  alias Pretzel.Config.Settings
  alias Pretzel.DependencyGraph

  @enforce_keys [
    :path,
    :directory,
    :generation,
    :processes,
    :process_by_name,
    :graph,
    :settings
  ]
  defstruct [:path, :directory, :generation, :processes, :process_by_name, :graph, :settings]

  @type generation :: pos_integer()

  @type t :: %__MODULE__{
          path: String.t(),
          directory: String.t(),
          generation: generation(),
          processes: [Process.t()],
          process_by_name: %{String.t() => Process.t()},
          graph: DependencyGraph.t(),
          settings: Settings.t()
        }

  @doc false
  @spec new(Path.t(), Path.t(), %{
          processes: [Process.t()],
          graph: DependencyGraph.t(),
          settings: Settings.t()
        }) :: t()
  def new(path, directory, validated) do
    processes = validated.processes

    %__MODULE__{
      path: path,
      directory: directory,
      generation: System.unique_integer([:positive, :monotonic]),
      processes: processes,
      process_by_name: Map.new(processes, &{&1.name, &1}),
      graph: validated.graph,
      settings: validated.settings
    }
  end
end
