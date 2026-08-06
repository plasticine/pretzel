defmodule Pretzel.Stack do
  @moduledoc """
  Owns the loaded stack and the runtime state of its managed processes.

  Callers load one TOML config path, request lifecycle changes, and poll bounded
  summaries. Subprocess supervisors and MuonTrap remain implementation details.
  """

  use GenServer

  alias Pretzel.Config
  alias Pretzel.Config.Definition
  alias Pretzel.Config.Process, as: ProcessConfig
  alias Pretzel.DependencyGraph
  alias Pretzel.Error
  alias Pretzel.LogStore

  @health_output_limit 2_048
  @health_cleanup_allowance_ms 1_000
  @health_sigkill_delay_ms 100
  @health_task_wait_buffer_ms 250
  @native_cleanup_poll_ms 10
  @native_cleanup_timeout_ms 5_000

  @type process_state ::
          :stopped
          | :blocked
          | :starting
          | :running
          | :healthy
          | :unhealthy
          | :stopping
          | :failed

  @type process_summary :: %{
          name: String.t(),
          state: process_state(),
          desired: boolean(),
          depends_on: [String.t()]
        }

  @type snapshot :: %{
          path: String.t() | nil,
          processes: [process_summary()]
        }

  defmodule Runtime do
    @moduledoc false

    @enforce_keys [:spec]
    defstruct spec: nil,
              state: :stopped,
              desired: false,
              daemon_pid: nil,
              monitor_ref: nil,
              health_task: nil,
              health_timer: nil,
              health_started_at: nil
  end

  defmodule HealthOutput do
    @moduledoc false

    defstruct data: "", limit: 0
  end

  defimpl Collectable, for: HealthOutput do
    def into(output) do
      collector = fn
        output, {:cont, chunk} -> append(output, IO.iodata_to_binary(chunk))
        output, :done -> output.data
        _output, :halt -> :ok
      end

      {output, collector}
    end

    defp append(%{data: data, limit: limit} = output, chunk) do
      remaining = max(limit - byte_size(data), 0)
      bytes = min(byte_size(chunk), remaining)
      %{output | data: data <> binary_part(chunk, 0, bytes)}
    end
  end

  defmodule State do
    @moduledoc false

    defstruct definition: nil, order: [], processes: %{}
  end

  @doc """
  Starts the single named stack coordinator.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %State{}, name: __MODULE__)
  end

  @doc """
  Validates a TOML config path and installs it as the current stack.

  Validation finishes before the coordinator can start any subprocess. Loading a
  new valid config first stops the previously loaded stack.
  """
  @spec load(Path.t()) :: :ok | {:error, Error.t()}
  def load(path) do
    with {:ok, config} <- Config.load(path) do
      GenServer.call(__MODULE__, {:load, config}, :infinity)
    end
  end

  @doc """
  Returns the config path and declaration-ordered process summaries.
  """
  @spec snapshot() :: snapshot()
  def snapshot do
    GenServer.call(__MODULE__, :snapshot)
  end

  @doc """
  Marks a process and its dependency closure as desired and starts eligible ones.

  Processes wait in `:blocked` until all direct dependencies are `:healthy`.
  """
  @spec start_process(String.t()) :: :ok | {:error, Error.t()}
  def start_process(name) do
    GenServer.call(__MODULE__, {:start_process, name})
  end

  @doc """
  Marks every configured process as desired and starts eligible processes.
  """
  @spec start_all() :: :ok | {:error, Error.t()}
  def start_all do
    GenServer.call(__MODULE__, :start_all)
  end

  @doc """
  Stops a process and its transitive dependants in dependant-first order.
  """
  @spec stop_process(String.t()) :: :ok | {:error, Error.t()}
  def stop_process(name) do
    GenServer.call(__MODULE__, {:stop_process, name}, :infinity)
  end

  @doc """
  Restarts a process and restores the prior desired state of its dependants.

  The selected process and its dependency closure become desired. Dependants that
  were not desired before the restart remain stopped.
  """
  @spec restart_process(String.t()) :: :ok | {:error, Error.t()}
  def restart_process(name) do
    GenServer.call(__MODULE__, {:restart_process, name}, :infinity)
  end

  @doc """
  Stops all configured processes and keeps the config loaded.
  """
  @spec stop_all() :: :ok
  def stop_all do
    GenServer.call(__MODULE__, :stop_all, :infinity)
  end

  @doc """
  Stops every known daemon and clears the loaded stack.

  The call does not return until termination has been requested synchronously for
  each managed MuonTrap daemon.
  """
  @spec shutdown() :: :ok
  def shutdown do
    GenServer.call(__MODULE__, :shutdown, :infinity)
  end

  @doc """
  Returns at most `limit` stored lines for one process.
  """
  @spec logs(String.t(), non_neg_integer()) :: [String.t()]
  def logs(name, limit)
      when is_binary(name) and is_integer(limit) and limit >= 0 do
    LogStore.tail(name, limit)
  end

  @impl true
  def init(%State{} = state) do
    cleanup_orphaned_runtime()
    :ok = LogStore.reset()
    {:ok, state}
  end

  @impl true
  def handle_call({:load, %Definition{} = definition}, _from, state) do
    stop_all_processes(state)

    processes =
      Map.new(definition.process_by_name, fn {name, spec} ->
        {name, %Runtime{spec: spec}}
      end)

    state = %State{
      definition: definition,
      order: Enum.map(definition.processes, & &1.name),
      processes: processes
    }

    :ok = LogStore.reset()
    {:reply, :ok, state}
  end

  def handle_call(:snapshot, _from, state) do
    summaries =
      Enum.map(state.order, fn name ->
        runtime = Map.fetch!(state.processes, name)

        %{
          name: runtime.spec.name,
          state: runtime.state,
          desired: runtime.desired,
          depends_on: runtime.spec.depends_on
        }
      end)

    path = if state.definition, do: state.definition.path
    {:reply, %{path: path, processes: summaries}, state}
  end

  def handle_call({:start_process, name}, _from, state) do
    case Map.fetch(state.processes, name) do
      {:ok, _runtime} ->
        names = DependencyGraph.dependency_closure(state.definition.graph, name)
        state = set_desired(state, names, true)
        {:reply, :ok, reconcile(state, MapSet.new(names))}

      :error ->
        {:reply, unknown_process_error(state, name), state}
    end
  end

  def handle_call(:start_all, _from, %State{definition: nil} = state) do
    {:reply, no_config_error(), state}
  end

  def handle_call(:start_all, _from, state) do
    state = set_desired(state, state.order, true)
    {:reply, :ok, reconcile(state, MapSet.new(state.order))}
  end

  def handle_call({:stop_process, name}, _from, state) do
    case Map.fetch(state.processes, name) do
      {:ok, _runtime} ->
        names = DependencyGraph.dependant_closure(state.definition.graph, name)
        {:reply, :ok, stop_processes(state, names)}

      :error ->
        {:reply, unknown_process_error(state, name), state}
    end
  end

  def handle_call({:restart_process, name}, _from, state) do
    case Map.fetch(state.processes, name) do
      {:ok, _runtime} ->
        affected_names = DependencyGraph.dependant_closure(state.definition.graph, name)

        desired_dependants =
          Enum.filter(affected_names, fn affected_name ->
            affected_name != name and Map.fetch!(state.processes, affected_name).desired
          end)

        state = stop_processes(state, affected_names)
        startup_names = DependencyGraph.dependency_closure(state.definition.graph, name)
        state = set_desired(state, startup_names, true)
        state = reconcile(state, MapSet.new(startup_names))
        state = set_desired(state, desired_dependants, true)
        state = reconcile(state)

        {:reply, :ok, state}

      :error ->
        {:reply, unknown_process_error(state, name), state}
    end
  end

  def handle_call(:stop_all, _from, state) do
    {:reply, :ok, stop_all_processes(state)}
  end

  def handle_call(:shutdown, _from, state) do
    _state = stop_all_processes(state)
    :ok = LogStore.reset()
    {:reply, :ok, %State{}}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case runtime_by_health_ref(state, ref) do
      nil ->
        {:noreply, state}

      {name, runtime} ->
        Process.demonitor(ref, [:flush])

        runtime = %{runtime | health_task: nil}
        state = put_runtime(state, name, runtime)
        {:noreply, complete_health_check(state, name, result)}
    end
  end

  def handle_info({:run_health_check, name, token}, state) do
    case Map.fetch(state.processes, name) do
      {:ok, %Runtime{health_timer: {_timer_ref, ^token}} = runtime} ->
        state = put_runtime(state, name, %{runtime | health_timer: nil})
        {:noreply, start_health_check(state, name)}

      _stale_or_missing ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case runtime_by_health_monitor(state, ref, pid) do
      {name, runtime} ->
        runtime = %{runtime | health_task: nil}
        state = put_runtime(state, name, runtime)
        {:noreply, fail_health_task(state, name, reason)}

      nil ->
        handle_daemon_down(state, ref, pid, reason)
    end
  end

  defp handle_daemon_down(state, ref, pid, reason) do
    case runtime_by_monitor(state, ref, pid) do
      nil ->
        {:noreply, state}

      {name, runtime} ->
        runtime = cancel_health(runtime)
        runtime = %{runtime | daemon_pid: nil, monitor_ref: nil}

        if runtime.state == :stopping or not runtime.desired do
          {:noreply, put_runtime(state, name, %{runtime | state: :stopped, desired: false})}
        else
          append_exit_diagnostic(runtime.spec, reason)
          {:noreply, put_runtime(state, name, %{runtime | state: :failed})}
        end
    end
  end

  defp reconcile(state, retry_failed \\ MapSet.new()) do
    Enum.reduce(state.order, state, fn name, current_state ->
      reconcile_runtime(current_state, name, retry_failed)
    end)
  end

  defp reconcile_runtime(state, name, retry_failed) do
    runtime = Map.fetch!(state.processes, name)

    cond do
      not runtime.desired ->
        state

      runtime.daemon_pid != nil or runtime.state == :stopping ->
        state

      runtime.state == :failed and not MapSet.member?(retry_failed, name) ->
        state

      dependencies_healthy?(state, runtime.spec) ->
        start_runtime(state, name, runtime)

      true ->
        put_runtime(state, name, %{runtime | state: :blocked})
    end
  end

  defp dependencies_healthy?(state, spec) do
    Enum.all?(spec.depends_on, fn dependency ->
      Map.fetch!(state.processes, dependency).state == :healthy
    end)
  end

  defp start_runtime(state, name, runtime) do
    runtime = cancel_health(runtime)
    child_spec = daemon_child_spec(runtime.spec)

    case start_daemon(child_spec) do
      {:ok, pid} ->
        monitor_ref = Process.monitor(pid)
        process_state = if runtime.spec.health_check, do: :starting, else: :running

        state =
          put_runtime(state, name, %{
            runtime
            | state: process_state,
              daemon_pid: pid,
              monitor_ref: monitor_ref
          })

        if runtime.spec.health_check do
          start_health_check(state, name)
        else
          state
        end

      {:error, reason} ->
        append_launch_diagnostic(runtime.spec, reason)

        put_runtime(state, name, %{
          runtime
          | state: :failed,
            daemon_pid: nil,
            monitor_ref: nil
        })
    end
  end

  defp start_daemon(child_spec) do
    DynamicSupervisor.start_child(Pretzel.ProcessSupervisor, child_spec)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp daemon_child_spec(%ProcessConfig{} = spec) do
    options = [
      cd: spec.cwd,
      env: spec.env,
      stderr_to_stdout: true,
      logger_fun: fn line -> LogStore.append(spec.name, line) end,
      exit_status_to_reason: fn status -> {:shutdown, {:exit_status, status}} end
    ]

    Supervisor.child_spec(
      {MuonTrap.Daemon, [spec.command, spec.args, options]},
      id: {:pretzel_process, spec.name},
      restart: :temporary
    )
  end

  defp start_health_check(state, name) do
    runtime = Map.fetch!(state.processes, name)

    if runtime.daemon_pid != nil and runtime.spec.health_check != nil and
         runtime.health_task == nil and runtime.health_timer == nil do
      spec = runtime.spec
      health_check = spec.health_check

      task =
        Task.Supervisor.async_nolink(
          Pretzel.HealthSupervisor,
          fn -> run_health_command(spec, health_check) end,
          shutdown: :brutal_kill
        )

      put_runtime(state, name, %{
        runtime
        | health_task: task,
          health_started_at: System.monotonic_time(:millisecond)
      })
    else
      state
    end
  end

  defp run_health_command(spec, health_check) do
    if System.find_executable(health_check.command) do
      try do
        {output, status} =
          MuonTrap.cmd(
            health_check.command,
            health_check.args,
            cd: spec.cwd,
            env: spec.env,
            stderr_to_stdout: true,
            timeout: health_check.timeout_ms,
            delay_to_sigkill: @health_sigkill_delay_ms,
            into: %HealthOutput{limit: @health_output_limit}
          )

        if status == :timeout, do: Process.sleep(@health_cleanup_allowance_ms)
        {:ok, output, status}
      rescue
        _exception -> {:error, :command_failed}
      catch
        :exit, reason ->
          if contains_enoent?(reason),
            do: {:error, :executable_not_found},
            else: {:error, :command_failed}

        _kind, _reason ->
          {:error, :command_failed}
      end
    else
      {:error, :executable_not_found}
    end
  end

  defp complete_health_check(state, name, {:ok, _output, 0}) do
    runtime = Map.fetch!(state.processes, name)
    state = put_runtime(state, name, %{runtime | state: :healthy})
    state = schedule_next_health_check(state, name)
    reconcile(state)
  end

  defp complete_health_check(state, name, {:ok, _output, :timeout}) do
    runtime = Map.fetch!(state.processes, name)
    timeout_ms = runtime.spec.health_check.timeout_ms
    append_health_diagnostic(runtime.spec, "timed out after #{timeout_ms} ms")

    state
    |> put_runtime(name, %{runtime | state: :unhealthy})
    |> schedule_next_health_check(name)
  end

  defp complete_health_check(state, name, {:ok, _output, status}) when is_integer(status) do
    runtime = Map.fetch!(state.processes, name)
    append_health_diagnostic(runtime.spec, "exit status #{status}")

    state
    |> put_runtime(name, %{runtime | state: :unhealthy})
    |> schedule_next_health_check(name)
  end

  defp complete_health_check(state, name, {:error, reason}) do
    runtime = Map.fetch!(state.processes, name)

    detail =
      case reason do
        :executable_not_found -> "task exited: executable not found"
        :command_failed -> "task exited unexpectedly"
      end

    append_health_diagnostic(runtime.spec, detail)

    state
    |> put_runtime(name, %{runtime | state: :unhealthy})
    |> schedule_next_health_check(name)
  end

  defp complete_health_check(state, name, _unexpected_result) do
    runtime = Map.fetch!(state.processes, name)
    append_health_diagnostic(runtime.spec, "returned an unexpected result")

    state
    |> put_runtime(name, %{runtime | state: :unhealthy})
    |> schedule_next_health_check(name)
  end

  defp fail_health_task(state, name, _reason) do
    runtime = Map.fetch!(state.processes, name)
    append_health_diagnostic(runtime.spec, "task exited unexpectedly")

    state
    |> put_runtime(name, %{runtime | state: :unhealthy})
    |> schedule_next_health_check(name)
  end

  defp schedule_next_health_check(state, name) do
    runtime = Map.fetch!(state.processes, name)

    if runtime.daemon_pid != nil and runtime.desired and runtime.spec.health_check != nil do
      elapsed =
        max(System.monotonic_time(:millisecond) - runtime.health_started_at, 0)

      delay = max(runtime.spec.health_check.interval_ms - elapsed, 0)
      token = make_ref()
      timer_ref = Process.send_after(self(), {:run_health_check, name, token}, delay)

      put_runtime(state, name, %{
        runtime
        | health_timer: {timer_ref, token},
          health_started_at: nil
      })
    else
      put_runtime(state, name, %{runtime | health_started_at: nil})
    end
  end

  defp cancel_health(runtime) do
    cancel_health_timer(runtime)
    cancel_health_task(runtime.health_task, runtime.spec.health_check)

    %{
      runtime
      | health_task: nil,
        health_timer: nil,
        health_started_at: nil
    }
  end

  defp cancel_health_timer(%Runtime{health_timer: nil}), do: :ok

  defp cancel_health_timer(%Runtime{
         spec: spec,
         health_timer: {timer_ref, token}
       }) do
    if Process.cancel_timer(timer_ref) == false do
      receive do
        {:run_health_check, name, ^token} when name == spec.name -> :ok
      after
        0 -> :ok
      end
    end

    :ok
  end

  defp cancel_health_task(nil, _health_check), do: :ok

  defp cancel_health_task(%Task{} = task, health_check) do
    wait_ms =
      health_check.timeout_ms + @health_cleanup_allowance_ms + @health_sigkill_delay_ms +
        @health_task_wait_buffer_ms

    case Task.yield(task, wait_ms) do
      {:ok, _result} ->
        :ok

      {:exit, _reason} ->
        :ok

      nil ->
        Task.shutdown(task, :brutal_kill)
        Process.sleep(@health_cleanup_allowance_ms)
        raise "health check did not stop within its configured timeout"
    end

    Process.demonitor(task.ref, [:flush])
    :ok
  end

  defp stop_all_processes(%State{definition: nil} = state), do: state

  defp stop_all_processes(state) do
    stop_processes(state, DependencyGraph.shutdown_order(state.definition.graph))
  end

  defp stop_processes(state, names) do
    state = set_desired(state, names, false)

    {state, _next_position} =
      Enum.reduce(names, {state, 1}, fn name, {current_state, position} ->
        runtime = Map.fetch!(current_state.processes, name)

        if runtime.daemon_pid do
          append_stop_diagnostic(runtime.spec, position)
          {stop_runtime(current_state, name), position + 1}
        else
          {stop_runtime(current_state, name), position}
        end
      end)

    state
  end

  defp stop_runtime(state, name) do
    runtime = state.processes |> Map.fetch!(name) |> cancel_health()
    state = put_runtime(state, name, runtime)

    case runtime.daemon_pid do
      nil ->
        put_runtime(state, name, %{
          runtime
          | state: :stopped,
            desired: false,
            monitor_ref: nil,
            health_task: nil,
            health_timer: nil,
            health_started_at: nil
        })

      pid ->
        runtime = %{runtime | state: :stopping, desired: false}
        state = put_runtime(state, name, runtime)
        wrapper_pid = daemon_wrapper_pid(pid)

        case DynamicSupervisor.terminate_child(Pretzel.ProcessSupervisor, pid) do
          :ok ->
            wait_for_native_cleanup(wrapper_pid)
            finish_stop(state, name)

          {:error, :not_found} ->
            wait_for_native_cleanup(wrapper_pid)
            finish_stop(state, name)
        end
    end
  end

  defp finish_stop(state, name) do
    runtime = Map.fetch!(state.processes, name)

    if runtime.monitor_ref do
      Process.demonitor(runtime.monitor_ref, [:flush])
    end

    put_runtime(state, name, %{
      runtime
      | state: :stopped,
        desired: false,
        daemon_pid: nil,
        monitor_ref: nil,
        health_task: nil,
        health_timer: nil,
        health_started_at: nil
    })
  end

  defp set_desired(state, names, desired) do
    Enum.reduce(names, state, fn name, current_state ->
      runtime = Map.fetch!(current_state.processes, name)
      put_runtime(current_state, name, %{runtime | desired: desired})
    end)
  end

  defp put_runtime(state, name, runtime) do
    %{state | processes: Map.put(state.processes, name, runtime)}
  end

  defp runtime_by_health_ref(state, ref) do
    Enum.find_value(state.processes, fn {name, runtime} ->
      case runtime.health_task do
        %Task{ref: ^ref} -> {name, runtime}
        _other -> nil
      end
    end)
  end

  defp runtime_by_health_monitor(state, ref, pid) do
    Enum.find_value(state.processes, fn {name, runtime} ->
      case runtime.health_task do
        %Task{ref: ^ref, pid: ^pid} -> {name, runtime}
        _other -> nil
      end
    end)
  end

  defp runtime_by_monitor(state, ref, pid) do
    Enum.find_value(state.processes, fn {name, runtime} ->
      if runtime.monitor_ref == ref and runtime.daemon_pid == pid do
        {name, runtime}
      end
    end)
  end

  defp cleanup_orphaned_runtime do
    daemons = DynamicSupervisor.which_children(Pretzel.ProcessSupervisor)

    Enum.each(daemons, fn {:undefined, pid, :worker, _modules} ->
      wrapper_pid = daemon_wrapper_pid(pid)
      _result = DynamicSupervisor.terminate_child(Pretzel.ProcessSupervisor, pid)
      wait_for_native_cleanup(wrapper_pid)
    end)

    cleanup_orphaned_health_tasks()
  end

  defp cleanup_orphaned_health_tasks do
    tasks = Task.Supervisor.children(Pretzel.HealthSupervisor)

    Enum.each(tasks, fn pid ->
      _result = Task.Supervisor.terminate_child(Pretzel.HealthSupervisor, pid)
    end)

    if tasks != [], do: Process.sleep(@health_cleanup_allowance_ms)
  end

  defp daemon_wrapper_pid(pid) do
    case MuonTrap.Daemon.os_pid(pid) do
      wrapper_pid when is_integer(wrapper_pid) -> wrapper_pid
      :error -> nil
    end
  catch
    :exit, _reason -> nil
  end

  defp wait_for_native_cleanup(nil), do: :ok

  defp wait_for_native_cleanup(wrapper_pid) do
    deadline = System.monotonic_time(:millisecond) + @native_cleanup_timeout_ms
    wait_for_native_cleanup(wrapper_pid, deadline)
  end

  defp wait_for_native_cleanup(wrapper_pid, deadline) do
    if os_process_alive?(wrapper_pid) do
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(@native_cleanup_poll_ms)
        wait_for_native_cleanup(wrapper_pid, deadline)
      else
        raise "MuonTrap wrapper #{wrapper_pid} did not stop within #{@native_cleanup_timeout_ms} ms"
      end
    else
      :ok
    end
  end

  defp os_process_alive?(pid) do
    kill = System.find_executable("kill") || raise "the kill executable is required"
    {_output, status} = System.cmd(kill, ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end

  defp append_stop_diagnostic(spec, position) do
    LogStore.append(spec.name, "Pretzel: stop requested at position #{position}")
  end

  defp append_launch_diagnostic(spec, reason) do
    LogStore.append(
      spec.name,
      "Pretzel: launch failed for #{inspect(spec.name)} command #{inspect(spec.command)}: #{format_reason(reason)}"
    )
  end

  defp append_exit_diagnostic(spec, reason) do
    LogStore.append(
      spec.name,
      "Pretzel: process #{inspect(spec.name)} exited unexpectedly: #{format_reason(reason)}"
    )
  end

  defp append_health_diagnostic(spec, detail) do
    LogStore.append(
      spec.name,
      "Pretzel: health check for #{inspect(spec.name)} using #{inspect(spec.health_check.command)} failed: #{detail}"
    )
  end

  defp contains_enoent?(:enoent), do: true

  defp contains_enoent?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&contains_enoent?/1)
  end

  defp contains_enoent?(list) when is_list(list), do: Enum.any?(list, &contains_enoent?/1)
  defp contains_enoent?(_other), do: false

  defp format_reason({:shutdown, {:exit_status, status}}), do: "exit status #{status}"
  defp format_reason({:exit_status, status}), do: "exit status #{status}"
  defp format_reason({:enoent, _details}), do: "executable not found"
  defp format_reason(reason), do: inspect(reason)

  defp no_config_error do
    {:error,
     %Error{
       message: "no stack config is loaded",
       path: "",
       process: nil,
       field: nil,
       correction: "Load a valid TOML config path before starting processes."
     }}
  end

  defp unknown_process_error(state, name) do
    process = if is_binary(name), do: name

    {:error,
     %Error{
       message: "process #{inspect(name)} is not present in the loaded stack",
       path: if(state.definition, do: state.definition.path, else: ""),
       process: process,
       field: :name,
       correction: "Use a process name from the current stack snapshot."
     }}
  end
end
