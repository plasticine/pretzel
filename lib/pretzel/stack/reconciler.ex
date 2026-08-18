defmodule Pretzel.Stack.Reconciler do
  @moduledoc """
  Decides which processes to start, block, and stop.

  Every function here is pure: it reads a `Pretzel.Stack.State` and returns a
  plan. Nothing starts a daemon, cancels a timer, or reads the clock, so the
  policy can be tested by building a state directly rather than by running real
  operating-system processes.

  `Pretzel.Stack` remains the only mutable coordinator. It asks for a plan and
  then performs the effects the plan names.

  ## Why a plan rather than a fold

  Deciding and acting in one pass made the two impossible to separate: a
  dependency rule could only be exercised by launching real processes and
  observing what happened. Returning the decision first means the ordering rules
  are checkable on their own, and the coordinator's job shrinks to carrying them
  out.
  """

  alias Pretzel.DependencyGraph
  alias Pretzel.Stack.Runtime
  alias Pretzel.Stack.State

  defmodule Plan do
    @moduledoc """
    Names the processes to start and the processes to mark blocked.

    Both lists are in declaration order, so the same state always produces the
    same plan.
    """

    defstruct starts: [], blocks: []

    @type t :: %__MODULE__{starts: [String.t()], blocks: [String.t()]}
  end

  @doc """
  Returns the start plan for the current state.

  A process is started when it is desired, has no live daemon, and every
  dependency is healthy. A desired process whose dependencies are not yet healthy
  is blocked rather than started, which is what makes dependency order observable
  instead of implicit in a launch failure.

  A failed process stays failed unless its name is in `retry_failed`, so an
  unexpected exit is not silently retried by the next unrelated reconcile.
  """
  @spec plan(State.t(), MapSet.t()) :: Plan.t()
  def plan(state, retry_failed \\ MapSet.new())

  def plan(%State{definition: nil}, _retry_failed), do: %Plan{}

  def plan(%State{} = state, retry_failed) do
    {starts, blocks} =
      Enum.reduce(State.names(state), {[], []}, fn name, {starts, blocks} ->
        case decide(state, name, retry_failed) do
          :start -> {[name | starts], blocks}
          :block -> {starts, [name | blocks]}
          :skip -> {starts, blocks}
        end
      end)

    %Plan{starts: Enum.reverse(starts), blocks: Enum.reverse(blocks)}
  end

  @doc """
  Returns the stop plan for every configured process, dependants first.
  """
  @spec stop_plan(State.t()) :: [String.t()]
  def stop_plan(%State{definition: nil}), do: []

  def stop_plan(%State{} = state) do
    DependencyGraph.shutdown_order(state.definition.graph)
  end

  @doc """
  Returns the given names ordered so a dependant always stops before what it needs.
  """
  @spec stop_plan(State.t(), [String.t()]) :: [String.t()]
  def stop_plan(%State{definition: nil}, _names), do: []

  def stop_plan(%State{} = state, names) do
    requested = MapSet.new(names)

    state
    |> stop_plan()
    |> Enum.filter(&MapSet.member?(requested, &1))
  end

  # A plan is computed against one snapshot of state, so `decide/3` reads only
  # what that snapshot holds.
  defp decide(state, name, retry_failed) do
    process = State.fetch!(state, name)

    cond do
      not process.desired -> :skip
      process.daemon_pid != nil -> :skip
      process.state == :stopping -> :skip
      process.state == :failed and not MapSet.member?(retry_failed, name) -> :skip
      State.dependencies_healthy?(state, process.spec) -> :start
      true -> :block
    end
  end

  @doc """
  Returns the lifecycle state a started process enters.
  """
  @spec started_state(State.Process.t()) :: Runtime.process_state()
  def started_state(%State.Process{} = process) do
    Runtime.started_state(process.spec.health_check != nil)
  end
end
