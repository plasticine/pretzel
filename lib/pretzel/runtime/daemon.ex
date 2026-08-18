defmodule Pretzel.Runtime.Daemon do
  @moduledoc """
  Runs one managed command as a supervised operating-system daemon.

  This is the only module that names MuonTrap. `Pretzel.Stack` asks for a daemon
  and gets back a pid; how a native process is contained, how its output is
  captured, and how its exit status becomes a reason all stay here.

  ## Pretzel owns the restart policy

  Every daemon is a `:temporary` child, so its supervisor never restarts it. An
  unexpected exit reaches `Pretzel.Stack` as a monitor message and becomes a
  `failed` process the user can see, rather than a silent relaunch behind their
  back. Restarting is a decision, and the coordinator makes it.

  ## Output goes to the run's ingestor

  A daemon's output callback admits into the ingestor for its process run. It
  never touches SQLite, and it never blocks on anything but that one ingestor, so
  a slow line backpressures its own daemon and nothing else. A storage failure
  comes back as a retained line rather than an exception, so the callback cannot
  take the daemon down with it.
  """

  alias Pretzel.Config.Process, as: ProcessConfig
  alias Pretzel.LogStore
  alias Pretzel.Logs

  @doc """
  Starts a daemon for one process run under the runtime process supervisor.

  Returns the daemon pid, or an actionable reason when the command cannot launch.
  """
  @spec start(ProcessConfig.t(), String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start(%ProcessConfig{} = spec, run_id, opts \\ []) do
    supervisor = Keyword.get(opts, :supervisor, Pretzel.ProcessSupervisor)

    DynamicSupervisor.start_child(supervisor, child_spec(spec, run_id, opts))
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Stops a running daemon and waits for its native process to be reaped.
  """
  @spec stop(pid(), keyword()) :: :ok
  def stop(pid, opts \\ []) when is_pid(pid) do
    supervisor = Keyword.get(opts, :supervisor, Pretzel.ProcessSupervisor)

    case DynamicSupervisor.terminate_child(supervisor, pid) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Returns the child specification for one process run.

  Exposed so a caller can inspect the restart policy without launching anything.
  """
  @spec child_spec(ProcessConfig.t(), String.t(), keyword()) :: Supervisor.child_spec()
  def child_spec(%ProcessConfig{} = spec, run_id, opts \\ []) do
    Supervisor.child_spec(
      {MuonTrap.Daemon, [spec.command, spec.args, daemon_options(spec, run_id, opts)]},
      id: {:pretzel_process, spec.name, run_id},
      restart: :temporary
    )
  end

  @doc """
  Returns the callback a daemon uses for one captured line.

  Admission is durable and synchronous. The in-memory store is still written for
  the prototype interface, which reads it directly; `V1-38` replaces that reader
  with the durable one and this second write goes away.
  """
  @spec logger_fun(String.t(), String.t(), keyword()) :: (String.t() -> :ok)
  def logger_fun(process_name, run_id, opts \\ []) do
    registry = Keyword.get(opts, :registry, Pretzel.Logs.Registry)

    fn line ->
      Logs.admit(process_name, run_id, line, registry: registry)
      LogStore.append(process_name, line)
      :ok
    end
  end

  defp daemon_options(spec, run_id, opts) do
    [
      cd: spec.cwd,
      env: spec.env,
      stderr_to_stdout: true,
      logger_fun: logger_fun(spec.name, run_id, opts),
      exit_status_to_reason: fn status -> {:shutdown, {:exit_status, status}} end
    ]
  end
end
