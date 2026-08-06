defmodule Pretzel.ExamplesTest do
  use ExUnit.Case, async: false

  @config_path Path.expand("../examples/pretzel.toml", __DIR__)
  @eventual_timeout_ms 20_000

  setup do
    assert :ok = Pretzel.shutdown()

    state_root =
      Path.join(
        System.tmp_dir!(),
        "pretzel-example-test-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(state_root)
    previous_state_root = System.get_env("PRETZEL_DEMO_STATE_ROOT")
    System.put_env("PRETZEL_DEMO_STATE_ROOT", state_root)

    on_exit(fn ->
      if Process.whereis(Pretzel.Stack), do: Pretzel.shutdown()

      case previous_state_root do
        nil -> System.delete_env("PRETZEL_DEMO_STATE_ROOT")
        value -> System.put_env("PRETZEL_DEMO_STATE_ROOT", value)
      end

      File.rm_rf!(state_root)
    end)

    %{state_root: state_root}
  end

  test "the portable example gates three real processes, captures logs, and shuts them down", %{
    state_root: state_root
  } do
    assert :ok = Pretzel.load(@config_path)
    assert :ok = Pretzel.start_all()

    state_dir = only_state_directory(state_root)

    assert_eventually(fn ->
      File.exists?(Path.join(state_dir, "alpha.health-failures")) and
        File.exists?(Path.join(state_dir, "beta.health-failures"))
    end)

    assert_eventually(fn ->
      states = Map.new(Pretzel.snapshot().processes, &{&1.name, &1.state})

      states == %{
        "demo-alpha" => :healthy,
        "demo-beta" => :healthy,
        "demo-worker" => :running
      }
    end)

    assert read_integer(state_dir, "beta.started-at") >=
             read_integer(state_dir, "alpha.ready-at")

    assert read_integer(state_dir, "worker.started-at") >=
             read_integer(state_dir, "beta.ready-at")

    Enum.each(["alpha", "beta", "worker"], fn name ->
      assert_eventually(fn ->
        logs = Pretzel.logs("demo-#{name}", 100)

        Enum.any?(logs, &String.contains?(&1, "[demo:#{name}:stdout]")) and
          Enum.any?(logs, &String.contains?(&1, "[demo:#{name}:stderr]"))
      end)
    end)

    os_pids =
      Enum.map(["alpha", "beta", "worker"], fn name ->
        read_integer(state_dir, "#{name}.pid")
      end)

    assert Enum.all?(os_pids, &os_process_alive?/1)
    assert :ok = Pretzel.shutdown()
    assert Pretzel.snapshot() == %{path: nil, processes: []}

    Enum.each(os_pids, fn os_pid ->
      assert_eventually(fn -> not os_process_alive?(os_pid) end)
    end)
  end

  defp only_state_directory(state_root) do
    assert_eventually_value(fn ->
      case File.ls(state_root) do
        {:ok, [entry]} -> Path.join(state_root, entry)
        _missing_or_ambiguous -> nil
      end
    end)
  end

  defp read_integer(state_dir, filename) do
    path = Path.join(state_dir, filename)

    assert_eventually_value(fn ->
      with {:ok, contents} <- File.read(path),
           {integer, ""} <- contents |> String.trim() |> Integer.parse() do
        integer
      else
        _missing_or_invalid -> nil
      end
    end)
  end

  defp os_process_alive?(pid) do
    kill = System.find_executable("kill") || raise "the kill executable is required"
    {_output, status} = System.cmd(kill, ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end

  defp assert_eventually(fun) do
    assert_eventually_value(fn -> if fun.(), do: true end)
  end

  defp assert_eventually_value(fun) do
    deadline = System.monotonic_time(:millisecond) + @eventual_timeout_ms
    wait_for_value(fun, deadline)
  end

  defp wait_for_value(fun, deadline) do
    case fun.() do
      value when value not in [false, nil] ->
        value

      _unavailable ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(20)
          wait_for_value(fun, deadline)
        else
          flunk("condition did not become true within the bounded timeout")
        end
    end
  end
end
