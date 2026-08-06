defmodule Pretzel.ApplicationTest do
  use ExUnit.Case, async: false

  alias Pretzel.Logs
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

  # Each test kills part of the log tree, and a restarted tree registers its
  # names after the old ones drain. Prove the tree serves a full start and stop
  # before the next test reads it, so one test never observes the previous
  # test's dying processes.
  setup do
    await_log_tree()
    :ok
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

  defp await_restarted_supervisor(previous) do
    await_restarted_process(LogsSupervisor, previous)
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
