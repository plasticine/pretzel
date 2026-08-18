defmodule Pretzel.Runtime.Supervisor do
  @moduledoc """
  Owns the runtime failure domain: managed daemons, probes, and the coordinator.

  The strategy is `:one_for_all` because `Pretzel.Stack` holds the only record of
  which daemons exist and which probes are in flight. A Stack crash loses that
  record, and a surviving daemon would then be an operating-system process nothing
  tracks or can stop. Taking the domain down together and starting it with no
  installed definition is the only honest recovery: it leaves nothing orphaned and
  nothing half-remembered.

  The log subsystem is deliberately outside this domain. Logging can degrade or
  rebuild without touching a managed process, and a managed process must keep
  running when logging fails, so the two never share a supervisor.
  """

  use Supervisor

  alias Pretzel.Stack

  @doc false
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    children = [
      {DynamicSupervisor,
       strategy: :one_for_one,
       name: Keyword.get(opts, :process_supervisor_name, Pretzel.ProcessSupervisor)},
      {Task.Supervisor,
       name: Keyword.get(opts, :health_supervisor_name, Pretzel.HealthSupervisor)},
      {Stack, Keyword.take(opts, [:name])}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
