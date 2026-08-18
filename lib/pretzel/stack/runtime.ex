defmodule Pretzel.Stack.Runtime do
  @moduledoc """
  Defines the legal changes a managed process may make.

  A process carries four independent dimensions, and keeping them apart is what
  lets Pretzel say something a single status field cannot:

    * `desired` — whether a caller asked for this process to run
    * `state` — the observed lifecycle position
    * `readiness` — whether the process has reported itself ready once
    * `health` — whether its latest ongoing check passed

  Readiness is answered once during startup; health is answered repeatedly
  afterwards. A process that became ready and later failed a health check is
  unhealthy but still ready, and collapsing the two would lose that.

  Every function here is pure. An illegal change returns an error rather than
  silently correcting itself, so a coordinator bug surfaces as a value instead of
  a state that quietly drifts.
  """

  @type process_state ::
          :stopped
          | :blocked
          | :starting
          | :running
          | :healthy
          | :unhealthy
          | :stopping
          | :failed

  @type readiness :: :unknown | :waiting | :ready | :timed_out
  @type health :: :unknown | :passing | :failing

  @transitions %{
    stopped: [:blocked, :starting, :running, :failed],
    blocked: [:blocked, :starting, :running, :stopped, :failed],
    starting: [:running, :healthy, :unhealthy, :stopping, :failed],
    running: [:healthy, :unhealthy, :stopping, :failed, :stopped],
    healthy: [:unhealthy, :stopping, :failed, :stopped],
    unhealthy: [:healthy, :stopping, :failed, :stopped],
    stopping: [:stopped, :failed],
    failed: [:starting, :running, :blocked, :stopped]
  }

  @readiness_transitions %{
    unknown: [:waiting, :ready],
    waiting: [:ready, :timed_out, :unknown],
    ready: [:unknown],
    timed_out: [:unknown, :waiting]
  }

  @health_transitions %{
    unknown: [:passing, :failing],
    passing: [:failing, :unknown],
    failing: [:passing, :unknown]
  }

  @doc """
  Returns every lifecycle state a process can hold.
  """
  @spec states() :: [process_state()]
  def states, do: Map.keys(@transitions)

  @doc """
  Returns true when a process in `state` is running an operating-system daemon.
  """
  @spec live?(process_state()) :: boolean()
  def live?(state), do: state in [:starting, :running, :healthy, :unhealthy]

  @doc """
  Returns true when a lifecycle change is legal.
  """
  @spec allowed?(process_state(), process_state()) :: boolean()
  def allowed?(from, to), do: to in Map.get(@transitions, from, [])

  @doc """
  Returns the next lifecycle state, or an error naming the illegal change.
  """
  @spec transition(process_state(), process_state()) ::
          {:ok, process_state()}
          | {:error, {:illegal_transition, process_state(), process_state()}}
  def transition(from, from), do: {:ok, from}

  def transition(from, to) do
    if allowed?(from, to), do: {:ok, to}, else: {:error, {:illegal_transition, from, to}}
  end

  @doc """
  Returns the next readiness verdict, or an error naming the illegal change.
  """
  @spec readiness(readiness(), readiness()) ::
          {:ok, readiness()} | {:error, {:illegal_readiness, readiness(), readiness()}}
  def readiness(from, from), do: {:ok, from}

  def readiness(from, to) do
    if to in Map.get(@readiness_transitions, from, []) do
      {:ok, to}
    else
      {:error, {:illegal_readiness, from, to}}
    end
  end

  @doc """
  Returns the next health verdict, or an error naming the illegal change.
  """
  @spec health(health(), health()) ::
          {:ok, health()} | {:error, {:illegal_health, health(), health()}}
  def health(from, from), do: {:ok, from}

  def health(from, to) do
    if to in Map.get(@health_transitions, from, []) do
      {:ok, to}
    else
      {:error, {:illegal_health, from, to}}
    end
  end

  @doc """
  Returns the lifecycle state a process enters when its daemon starts.

  A process with an ongoing health check waits for its first verdict; one without
  a check is running as soon as its daemon is alive, because nothing else will
  ever report on it.
  """
  @spec started_state(boolean()) :: process_state()
  def started_state(true), do: :starting
  def started_state(false), do: :running
end
