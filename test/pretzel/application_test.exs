defmodule Pretzel.ApplicationTest do
  use ExUnit.Case, async: false

  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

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

  defp await_restarted_supervisor(previous) do
    Enum.reduce_while(1..100, nil, fn _attempt, _pid ->
      case Process.whereis(LogsSupervisor) do
        pid when is_pid(pid) and pid != previous ->
          {:halt, pid}

        _other ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("log supervisor did not restart")
  end
end
