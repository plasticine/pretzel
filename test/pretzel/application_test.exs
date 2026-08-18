defmodule Pretzel.ApplicationTest do
  use ExUnit.Case, async: false

  alias Pretzel.Logs
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

  # Each test kills part of the log tree, and a restarted tree registers its
  # names after the old ones drain. Prove the tree serves a full start and stop
  # before the next test reads it, so one test never observes the previous
  # test's dying processes.
  setup do
    await_runtime()
    await_log_tree()

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "pretzel-application-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)

    on_exit(fn ->
      # These tests kill the coordinator on purpose, so it may be mid-restart
      # here. Shutting down is cleanup, not an assertion.
      try do
        Pretzel.Stack.shutdown()
      catch
        :exit, _reason -> :ok
      end

      File.rm_rf!(tmp_dir)
    end)

    %{tmp_dir: tmp_dir}
  end

  @tag :log_failure_domain
  test "restarting the log supervisor does not stop runtime children" do
    logs_supervisor = Process.whereis(LogsSupervisor)
    assert is_pid(logs_supervisor)

    assert {:ok, runtime_child} =
             DynamicSupervisor.start_child(
               Pretzel.ProcessSupervisor,
               {Agent, fn -> :running end}
             )

    on_exit(fn ->
      if Process.alive?(runtime_child) do
        DynamicSupervisor.terminate_child(Pretzel.ProcessSupervisor, runtime_child)
      end
    end)

    monitor = Process.monitor(logs_supervisor)
    Process.exit(logs_supervisor, :kill)

    assert_receive {:DOWN, ^monitor, :process, ^logs_supervisor, :killed}, 1_000

    restarted = await_restarted_supervisor(logs_supervisor)

    assert Process.alive?(restarted)
    assert Process.alive?(runtime_child)
    assert Agent.get(runtime_child, & &1) == :running
  end

  @tag :log_failure_domain
  test "restarting the ingestor registry does not stop runtime children" do
    logs_supervisor = Process.whereis(LogsSupervisor)
    registry = Process.whereis(Pretzel.Logs.Registry)
    ingestor_supervisor = Process.whereis(Pretzel.Logs.IngestorSupervisor)

    assert {:ok, ingestor} = Logs.start_ingestor("registry-failure", "run-1")

    assert {:ok, runtime_child} =
             DynamicSupervisor.start_child(
               Pretzel.ProcessSupervisor,
               {Agent, fn -> :running end}
             )

    on_exit(fn ->
      if Process.alive?(runtime_child) do
        DynamicSupervisor.terminate_child(Pretzel.ProcessSupervisor, runtime_child)
      end
    end)

    monitor = Process.monitor(registry)
    Process.exit(registry, :kill)

    assert_receive {:DOWN, ^monitor, :process, ^registry, :killed}, 1_000

    restarted_registry = await_restarted_process(Pretzel.Logs.Registry, registry)

    restarted_ingestor_supervisor =
      await_restarted_process(Pretzel.Logs.IngestorSupervisor, ingestor_supervisor)

    assert Process.whereis(LogsSupervisor) == logs_supervisor
    assert Process.alive?(restarted_registry)
    assert Process.alive?(restarted_ingestor_supervisor)
    refute Process.alive?(ingestor)
    assert Process.alive?(runtime_child)
    assert Agent.get(runtime_child, & &1) == :running
  end

  @tag :runtime_failure_domain
  test "a stack crash stops runtime children and restarts with no installed definition", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "pretzel.toml")
    File.write!(path, "version = 1\nprocesses = []\n")

    assert :ok = Pretzel.load(path)
    assert Pretzel.snapshot().path == Path.expand(path)

    stack = Process.whereis(Pretzel.Stack)
    process_supervisor = Process.whereis(Pretzel.ProcessSupervisor)
    health_supervisor = Process.whereis(Pretzel.HealthSupervisor)

    Process.exit(stack, :kill)

    # The coordinator holds the only record of which daemons exist, so losing it
    # must take the whole runtime domain with it rather than leave processes
    # nothing tracks.
    restarted_stack = await_restarted_process(Pretzel.Stack, stack)
    restarted_processes = await_restarted_process(Pretzel.ProcessSupervisor, process_supervisor)
    restarted_health = await_restarted_process(Pretzel.HealthSupervisor, health_supervisor)

    assert Process.alive?(restarted_stack)
    assert Process.alive?(restarted_processes)
    assert Process.alive?(restarted_health)
    assert Pretzel.snapshot() == %{path: nil, processes: []}
  end

  @tag :runtime_failure_domain
  test "a log child failure does not stop the runtime supervisor" do
    runtime = Process.whereis(Pretzel.Runtime.Supervisor)
    stack = Process.whereis(Pretzel.Stack)
    registry = Process.whereis(Pretzel.Logs.Registry)

    Process.exit(registry, :kill)
    await_restarted_process(Pretzel.Logs.Registry, registry)

    assert Process.whereis(Pretzel.Runtime.Supervisor) == runtime
    assert Process.whereis(Pretzel.Stack) == stack
  end

  @tag :runtime_failure_domain
  test "logging degrades without stopping the runtime supervisor" do
    runtime = Process.whereis(Pretzel.Runtime.Supervisor)
    writer = Process.whereis(Pretzel.Logs.Writer)

    if is_pid(writer) do
      Process.exit(writer, :kill)
      Process.sleep(100)
    end

    assert Process.whereis(Pretzel.Runtime.Supervisor) == runtime
    assert Process.alive?(runtime)
  end

  defp await_restarted_supervisor(previous) do
    await_restarted_process(LogsSupervisor, previous)
  end

  # A test that killed the coordinator leaves the whole runtime domain restarting.
  # Prove it answers before the next test reads it.
  defp await_runtime do
    Enum.reduce_while(1..300, false, fn _attempt, _ready ->
      if runtime_ready?() do
        {:halt, true}
      else
        Process.sleep(10)
        {:cont, false}
      end
    end) || flunk("the runtime domain did not become ready")
  end

  defp runtime_ready? do
    with pid when is_pid(pid) <- Process.whereis(Pretzel.Runtime.Supervisor),
         true <- Process.alive?(pid),
         processes when is_pid(processes) <- Process.whereis(Pretzel.ProcessSupervisor),
         health when is_pid(health) <- Process.whereis(Pretzel.HealthSupervisor),
         true <- Process.alive?(processes) and Process.alive?(health),
         %{} <- Pretzel.snapshot() do
      true
    else
      _other -> false
    end
  catch
    :exit, _reason -> false
  end

  defp await_log_tree do
    Enum.reduce_while(1..200, false, fn _attempt, _ready ->
      if log_tree_ready?() do
        {:halt, true}
      else
        Process.sleep(10)
        {:cont, false}
      end
    end) || flunk("the log tree did not become ready")
  end

  defp log_tree_ready? do
    case Logs.start_ingestor("log-tree-readiness", "run-0") do
      {:ok, ingestor} ->
        Logs.stop_ingestor("log-tree-readiness", "run-0")
        is_pid(ingestor)

      _other ->
        false
    end
  end

  defp await_restarted_process(name, previous) do
    Enum.reduce_while(1..100, nil, fn _attempt, _pid ->
      case Process.whereis(name) do
        pid when is_pid(pid) and pid != previous ->
          {:halt, pid}

        _other ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("#{inspect(name)} did not restart")
  end
end
