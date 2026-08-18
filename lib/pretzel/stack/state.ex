defmodule Pretzel.Stack.State do
  @moduledoc """
  Holds the installed definition and one runtime record for each managed process.

  This module is data and pure access only. `Pretzel.Stack` stays the one place
  that starts daemons, runs probes, and owns monitors: nothing here touches a
  process or the clock, so a caller can build any state a test needs and ask the
  reconciler what it would do.
  """

  alias Pretzel.Config.Definition
  alias Pretzel.Config.Process, as: ProcessConfig
  alias Pretzel.Stack.Runtime

  defmodule Process do
    @moduledoc """
    Contains one managed process's runtime record.

    The four dimensions `Pretzel.Stack.Runtime` governs are separate fields:
    `desired` is what a caller asked for, `state` is the observed lifecycle
    position, and `readiness` and `health` are independent verdicts. Keeping them
    apart is what lets a process be alive but not ready, or ready earlier and
    unhealthy now.
    """

    @enforce_keys [:spec]
    defstruct spec: nil,
              state: :stopped,
              desired: false,
              readiness: :unknown,
              health: :unknown,
              run_id: nil,
              daemon_pid: nil,
              monitor_ref: nil,
              health_task: nil,
              health_timer: nil,
              health_started_at: nil

    @type t :: %__MODULE__{
            spec: ProcessConfig.t(),
            state: Runtime.process_state(),
            desired: boolean(),
            readiness: Runtime.readiness(),
            health: Runtime.health(),
            run_id: String.t() | nil,
            daemon_pid: pid() | nil,
            monitor_ref: reference() | nil,
            health_task: Task.t() | nil,
            health_timer: {reference(), reference()} | nil,
            health_started_at: integer() | nil
          }
  end

  defstruct definition: nil, order: [], processes: %{}

  @type t :: %__MODULE__{
          definition: Definition.t() | nil,
          order: [String.t()],
          processes: %{optional(String.t()) => Process.t()}
        }

  @doc """
  Returns an empty state with no installed definition.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Installs a definition and replaces every runtime record with a stopped one.

  `order` is the declaration order the definition carries, so every later plan and
  every snapshot reads processes in the order the file listed them.
  """
  @spec install(t(), Definition.t(), [String.t()]) :: t()
  def install(%__MODULE__{} = state, %Definition{} = definition, order) do
    processes = Map.new(order, fn name -> {name, %Process{spec: spec!(definition, name)}} end)
    %{state | definition: definition, order: order, processes: processes}
  end

  @doc """
  Returns the state to having no installed definition.
  """
  @spec clear(t()) :: t()
  def clear(%__MODULE__{}), do: new()

  @doc """
  Returns true once a definition is installed.
  """
  @spec installed?(t()) :: boolean()
  def installed?(%__MODULE__{definition: nil}), do: false
  def installed?(%__MODULE__{}), do: true

  @doc """
  Returns one process record, raising when the name is not configured.
  """
  @spec fetch!(t(), String.t()) :: Process.t()
  def fetch!(%__MODULE__{} = state, name), do: Map.fetch!(state.processes, name)

  @doc """
  Returns one process record, or `:error` when the name is not configured.
  """
  @spec fetch(t(), String.t()) :: {:ok, Process.t()} | :error
  def fetch(%__MODULE__{} = state, name), do: Map.fetch(state.processes, name)

  @doc """
  Replaces one process record.
  """
  @spec put(t(), String.t(), Process.t()) :: t()
  def put(%__MODULE__{} = state, name, %Process{} = process) do
    %{state | processes: Map.put(state.processes, name, process)}
  end

  @doc """
  Applies a function to one process record.
  """
  @spec update!(t(), String.t(), (Process.t() -> Process.t())) :: t()
  def update!(%__MODULE__{} = state, name, fun) do
    put(state, name, fun.(fetch!(state, name)))
  end

  @doc """
  Marks each named process as desired or not desired.
  """
  @spec set_desired(t(), [String.t()], boolean()) :: t()
  def set_desired(%__MODULE__{} = state, names, desired) when is_boolean(desired) do
    Enum.reduce(names, state, fn name, current ->
      update!(current, name, &%{&1 | desired: desired})
    end)
  end

  @doc """
  Returns every configured process name in declaration order.
  """
  @spec names(t()) :: [String.t()]
  def names(%__MODULE__{} = state), do: state.order

  @doc """
  Returns true when every dependency of `spec` is healthy.

  A dependant starts only behind a healthy dependency, which is the rule the
  reconciler applies and the readiness slices later extend.
  """
  @spec dependencies_healthy?(t(), ProcessConfig.t()) :: boolean()
  def dependencies_healthy?(%__MODULE__{} = state, spec) do
    Enum.all?(spec.depends_on, fn dependency ->
      fetch!(state, dependency).state == :healthy
    end)
  end

  defp spec!(definition, name) do
    Enum.find(definition.processes, &(&1.name == name)) ||
      raise ArgumentError, "definition has no process named #{inspect(name)}"
  end
end
