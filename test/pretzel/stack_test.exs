defmodule Pretzel.StackTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Pretzel.Error
  alias Pretzel.LogStore
  alias Pretzel.Stack

  @process_fixture Path.expand("../support/fixture_process.exs", __DIR__)
  @health_fixture Path.expand("../support/fixture_health_check.exs", __DIR__)
  @eventual_timeout_ms 5_000

  setup do
    assert Process.whereis(Stack)
    assert :ok = Stack.shutdown()

    tmp_dir =
      Path.join(
        physical_path(System.tmp_dir!()),
        "pretzel-stack-test-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)
    process_name = "fixture-#{System.unique_integer([:positive, :monotonic])}"

    on_exit(fn ->
      if Process.whereis(Stack), do: Stack.shutdown()
      terminate_all_daemons()
      File.rm_rf!(tmp_dir)
    end)

    %{tmp_dir: tmp_dir, process_name: process_name}
  end

  @tag :single_process
  test "loads validated config and returns declaration-ordered bounded summaries", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    second_name = process_name <> "-second"

    path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run", Path.join(tmp_dir, "first.pid")]),
        fixture_spec(second_name, tmp_dir, ["run", Path.join(tmp_dir, "second.pid")])
      ])

    assert :ok = Stack.load(path)

    assert Stack.snapshot() == %{
             path: Path.expand(path),
             processes: [
               %{
                 name: process_name,
                 state: :stopped,
                 desired: false,
                 depends_on: []
               },
               %{
                 name: second_name,
                 state: :stopped,
                 desired: false,
                 depends_on: []
               }
             ]
           }
  end

  @tag :single_process
  test "successful config replacement clears logs for removed and reused process names", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    removed_name = process_name <> "-removed"

    first_path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run", Path.join(tmp_dir, "first.pid")]),
        fixture_spec(removed_name, tmp_dir, ["run", Path.join(tmp_dir, "removed.pid")])
      ])

    assert :ok = Stack.load(first_path)
    assert :ok = LogStore.append(process_name, "old reused-name log")
    assert :ok = LogStore.append(removed_name, "old removed-name log")
    assert Stack.logs(process_name, 10) == ["old reused-name log"]
    assert Stack.logs(removed_name, 10) == ["old removed-name log"]

    second_path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run", Path.join(tmp_dir, "second.pid")])
      ])

    assert :ok = Stack.load(second_path)
    assert Stack.logs(process_name, 10) == []
    assert Stack.logs(removed_name, 10) == []
  end

  @tag :single_process
  test "rejects an invalid config before any subprocess can start", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "must-not-start.pid")

    path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run", pid_path]),
        %{name: "broken"}
      ])

    assert {:error, %Error{process: "broken", field: "command"}} = Stack.load(path)
    assert Stack.snapshot() == %{path: nil, processes: []}
    refute File.exists?(pid_path)
  end

  @tag :single_process
  test "invalid config does not erase the current stack logs", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    current_path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run", Path.join(tmp_dir, "current.pid")])
      ])

    assert :ok = Stack.load(current_path)
    assert :ok = LogStore.append(process_name, "current log")
    current_snapshot = Stack.snapshot()
    current_generation = :sys.get_state(Stack).definition.generation

    invalid_path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run", Path.join(tmp_dir, "replacement.pid")]),
        %{name: "broken"}
      ])

    assert {:error, %Error{process: "broken", field: "command"}} = Stack.load(invalid_path)
    assert Stack.snapshot() == current_snapshot
    assert :sys.get_state(Stack).definition.generation == current_generation
    assert Stack.logs(process_name, 10) == ["current log"]
  end

  @tag :single_process
  @tag :single_process
  test "starts a real daemon, captures merged stdout and stderr, and stops it intentionally", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "running.pid")
    path = write_config(tmp_dir, [fixture_spec(process_name, tmp_dir, ["run", pid_path])])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_all()

    assert_eventually(fn ->
      match?(%{state: :running, desired: true}, process_summary(process_name))
    end)

    os_pid = assert_eventually_value(fn -> read_pid(pid_path) end)
    assert os_process_alive?(os_pid)

    assert_eventually(fn ->
      logs = Stack.logs(process_name, 10)
      "fixture stdout" in logs and "fixture stderr" in logs
    end)

    assert :ok = Stack.stop_process(process_name)

    assert_eventually(fn ->
      match?(%{state: :stopped, desired: false}, process_summary(process_name))
    end)

    refute os_process_alive?(os_pid)
    assert File.read!(pid_path) == Integer.to_string(os_pid)
  end

  @tag :single_process
  @tag :single_process
  test "stop waits for MuonTrap native cleanup before reporting stopped", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "ignore-sigterm.pid")

    path =
      write_config(tmp_dir, [
        fixture_spec(process_name, tmp_dir, ["run_ignore_sigterm", pid_path])
      ])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(process_name)
    os_pid = assert_eventually_value(fn -> read_live_pid(pid_path) end)

    assert :ok = Stack.stop_process(process_name)

    assert %{state: :stopped, desired: false} = process_summary(process_name)
    refute os_process_alive?(os_pid)
  end

  @tag :health
  test "health checks inherit cwd and env, repeat, and never overlap", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "healthy.pid")
    health = health_fixture(tmp_dir, "repeat", "delay:120:healthy", interval_ms: 30)

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run", pid_path])
      |> attach_health(health)

    path = write_config(tmp_dir, [process])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(process_name)
    assert %{state: :starting, desired: true} = process_summary(process_name)

    assert_eventually(fn ->
      match?(%{state: :healthy, desired: true}, process_summary(process_name))
    end)

    assert_eventually(fn -> invocation_count(health.count_path) >= 3 end)
    refute File.exists?(health.overlap_path)

    os_pid = assert_eventually_value(fn -> read_pid(pid_path) end)
    assert os_process_alive?(os_pid)
    assert :ok = Stack.stop_all()
    assert_eventually(fn -> not os_process_alive?(os_pid) end)
  end

  @tag :health
  test "timed-out health commands finish native cleanup before another check starts", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "timeout-overlap-main.pid")

    health =
      health_fixture(
        tmp_dir,
        "timeout-overlap",
        "ignore_sigterm_delay:2_000:healthy",
        interval_ms: 20,
        timeout_ms: 500
      )

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run", pid_path])
      |> attach_health(health)

    assert :ok = Stack.load(write_config(tmp_dir, [process]))
    assert :ok = Stack.start_all()

    assert_eventually(fn -> invocation_count(health.count_path) >= 2 end)
    refute File.exists?(health.overlap_path)

    health_pid = assert_eventually_value(fn -> read_live_pid(health.active_path) end)
    assert :ok = Stack.stop_process(process_name)
    refute os_process_alive?(health_pid)
  end

  @tag :health
  test "non-zero health checks become unhealthy and later recover", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "recovering.pid")
    health = health_fixture(tmp_dir, "recovering", "unhealthy", interval_ms: 40)

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run", pid_path])
      |> attach_health(health)

    path = write_config(tmp_dir, [process])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_all()

    assert_eventually(fn ->
      match?(%{state: :unhealthy, desired: true}, process_summary(process_name))
    end)

    assert_eventually(fn ->
      Enum.any?(Stack.logs(process_name, 20), fn line ->
        String.contains?(line, "health check") and String.contains?(line, "exit status 7")
      end)
    end)

    refute Enum.any?(Stack.logs(process_name, 20), &String.contains?(&1, "fixture unhealthy"))

    File.write!(health.state_path, "healthy")

    assert_eventually(fn ->
      match?(%{state: :healthy, desired: true}, process_summary(process_name))
    end)

    assert invocation_count(health.count_path) >= 2
  end

  @tag :health
  test "health timeout becomes unhealthy and terminates the timed-out command", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "timeout-main.pid")
    health = health_fixture(tmp_dir, "timeout", "delay:1_000:healthy", timeout_ms: 500)

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run", pid_path])
      |> attach_health(health)

    path = write_config(tmp_dir, [process])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(process_name)

    health_pid = assert_eventually_value(fn -> read_pid(health.active_path) end)

    assert_eventually(fn ->
      match?(%{state: :unhealthy, desired: true}, process_summary(process_name))
    end)

    assert_eventually(fn -> not os_process_alive?(health_pid) end)

    logs = Stack.logs(process_name, 20)

    assert Enum.any?(logs, &String.contains?(&1, "timed out after 500 ms")),
           "expected timeout diagnostic, got: #{inspect(logs)}"
  end

  @tag :health
  test "health command task exits become unhealthy with a useful diagnostic", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "task-exit-main.pid")
    missing_command = Path.join(tmp_dir, "missing-health-command")

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run", pid_path])
      |> Map.put(:health_check, %{
        command: missing_command,
        interval_ms: 1_000,
        timeout_ms: 100
      })

    path = write_config(tmp_dir, [process])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(process_name)

    assert_eventually(fn ->
      match?(%{state: :unhealthy, desired: true}, process_summary(process_name))
    end)

    assert_eventually(fn ->
      Enum.any?(Stack.logs(process_name, 20), fn line ->
        String.contains?(line, missing_command) and
          String.contains?(line, "executable not found")
      end)
    end)
  end

  @tag :health
  test "stopping cancels an active health task and stale results before a new start", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "cancel-main.pid")

    health =
      health_fixture(
        tmp_dir,
        "cancel",
        "ignore_sigterm_delay:2_000:healthy",
        interval_ms: 20,
        timeout_ms: 500
      )

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run", pid_path])
      |> attach_health(health)

    path = write_config(tmp_dir, [process])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(process_name)

    first_main_pid = assert_eventually_value(fn -> read_pid(pid_path) end)
    health_pid = assert_eventually_value(fn -> read_pid(health.active_path) end)
    assert :ok = Stack.stop_process(process_name)

    refute os_process_alive?(first_main_pid)
    refute os_process_alive?(health_pid)
    assert %{state: :stopped, desired: false} = process_summary(process_name)

    File.write!(health.state_path, "healthy")
    assert :ok = Stack.start_process(process_name)

    assert_eventually(fn ->
      match?(%{state: :healthy, desired: true}, process_summary(process_name))
    end)

    assert invocation_count(health.count_path) >= 2
  end

  @tag :single_process
  test "a missing executable becomes failed and adds a launch diagnostic", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    command = Path.join(tmp_dir, "missing-executable")
    path = write_config(tmp_dir, [%{name: process_name, command: command}])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_all()

    assert_eventually(fn ->
      match?(%{state: :failed, desired: true}, process_summary(process_name))
    end)

    assert_eventually(fn ->
      Enum.any?(Stack.logs(process_name, 10), fn line ->
        String.contains?(line, "launch failed") and String.contains?(line, command)
      end)
    end)
  end

  @tag :single_process
  test "expected daemon and health failures do not expose environment values in Logger", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    secret = "pretzel-review-secret-#{System.unique_integer([:positive])}"
    health_name = process_name <> "-health"
    daemon_name = process_name <> "-daemon"
    health_pid_path = Path.join(tmp_dir, "redacted-health.pid")
    daemon_pid_path = Path.join(tmp_dir, "redacted-daemon.pid")
    missing_health_command = Path.join(tmp_dir, "missing-health-command")

    log =
      capture_log(fn ->
        health_process =
          health_name
          |> fixture_spec(tmp_dir, ["run", health_pid_path])
          |> Map.put(:env, %{"PRETZEL_REVIEW_SECRET" => secret})
          |> Map.put(:health_check, %{
            command: missing_health_command,
            interval_ms: 1_000,
            timeout_ms: 100
          })

        assert :ok = Stack.load(write_config(tmp_dir, [health_process]))
        assert :ok = Stack.start_all()

        assert_eventually(fn ->
          match?(%{state: :unhealthy}, process_summary(health_name))
        end)

        assert :ok = Stack.shutdown()

        daemon_process =
          daemon_name
          |> fixture_spec(tmp_dir, ["exit", daemon_pid_path, "23"])
          |> Map.put(:env, %{"PRETZEL_REVIEW_SECRET" => secret})

        assert :ok = Stack.load(write_config(tmp_dir, [daemon_process]))
        assert :ok = Stack.start_all()

        assert_eventually(fn ->
          match?(%{state: :failed}, process_summary(daemon_name))
        end)
      end)

    refute log =~ secret
  end

  @tag :single_process
  test "an unexpected non-zero exit becomes failed, is logged, and is not restarted", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "failed.pid")

    path =
      write_config(tmp_dir, [fixture_spec(process_name, tmp_dir, ["exit", pid_path, "23"])])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(process_name)

    assert_eventually(fn ->
      match?(%{state: :failed, desired: true}, process_summary(process_name))
    end)

    os_pid = assert_eventually_value(fn -> read_pid(pid_path) end)
    assert_eventually(fn -> not os_process_alive?(os_pid) end)

    assert_eventually(fn ->
      logs = Stack.logs(process_name, 10)

      "fixture exiting with status 23" in logs and
        Enum.any?(logs, fn line ->
          String.contains?(line, "exited unexpectedly") and String.contains?(line, "23")
        end)
    end)

    assert File.read!(pid_path) == Integer.to_string(os_pid)
  end

  @tag :single_process
  test "rejects lifecycle requests for a process outside the loaded stack", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    path =
      write_config(tmp_dir, [%{name: process_name, command: System.find_executable("elixir")}])

    assert :ok = Stack.load(path)

    assert {:error, %Error{process: "missing", field: :name}} =
             Stack.start_process("missing")

    assert {:error, %Error{process: "missing", field: :name}} =
             Stack.stop_process("missing")
  end

  @tag :dependencies
  test "start_all blocks dependants, starts independent processes, and releases on health", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    database_name = process_name <> "-database"
    web_name = process_name <> "-web"
    worker_name = process_name <> "-worker"
    database_pid_path = Path.join(tmp_dir, "database.pid")
    web_pid_path = Path.join(tmp_dir, "web.pid")
    worker_pid_path = Path.join(tmp_dir, "worker.pid")
    health = health_fixture(tmp_dir, "database", "delay:120:unhealthy", interval_ms: 40)

    database =
      database_name
      |> fixture_spec(tmp_dir, ["run", database_pid_path])
      |> attach_health(health)

    web =
      web_name
      |> fixture_spec(tmp_dir, ["run", web_pid_path])
      |> Map.put(:depends_on, [database_name])

    worker = fixture_spec(worker_name, tmp_dir, ["run", worker_pid_path])
    path = write_config(tmp_dir, [database, web, worker])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_all()

    assert_eventually(fn ->
      match?(%{state: :unhealthy, desired: true}, process_summary(database_name)) and
        match?(%{state: :blocked, desired: true}, process_summary(web_name)) and
        match?(%{state: :running, desired: true}, process_summary(worker_name))
    end)

    worker_pid = assert_eventually_value(fn -> read_pid(worker_pid_path) end)
    refute File.exists?(web_pid_path)
    File.write!(health.state_path, "healthy")

    assert_eventually(fn ->
      match?(%{state: :healthy}, process_summary(database_name)) and
        match?(%{state: :running, desired: true}, process_summary(web_name))
    end)

    assert_eventually(fn -> read_pid(web_pid_path) end)
    assert File.read!(worker_pid_path) == Integer.to_string(worker_pid)
    assert os_process_alive?(worker_pid)
  end

  @tag :dependencies
  test "a process starts only after all direct dependencies are healthy", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    database_name = process_name <> "-database"
    cache_name = process_name <> "-cache"
    api_name = process_name <> "-api"
    database_health = health_fixture(tmp_dir, "database-all", "healthy")
    cache_health = health_fixture(tmp_dir, "cache-all", "unhealthy")
    api_pid_path = Path.join(tmp_dir, "api.pid")

    database =
      database_name
      |> fixture_spec(tmp_dir, ["run", Path.join(tmp_dir, "database-all.pid")])
      |> attach_health(database_health)

    cache =
      cache_name
      |> fixture_spec(tmp_dir, ["run", Path.join(tmp_dir, "cache-all.pid")])
      |> attach_health(cache_health)

    api =
      api_name
      |> fixture_spec(tmp_dir, ["run", api_pid_path])
      |> Map.put(:depends_on, [database_name, cache_name])

    path = write_config(tmp_dir, [database, cache, api])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(api_name)

    assert_eventually(fn ->
      match?(%{state: :healthy, desired: true}, process_summary(database_name)) and
        match?(%{state: :unhealthy, desired: true}, process_summary(cache_name)) and
        match?(%{state: :blocked, desired: true}, process_summary(api_name))
    end)

    refute File.exists?(api_pid_path)
    File.write!(cache_health.state_path, "healthy")

    assert_eventually(fn ->
      match?(%{state: :healthy}, process_summary(cache_name)) and
        match?(%{state: :running, desired: true}, process_summary(api_name))
    end)
  end

  @tag :dependencies
  test "runtime unhealthy does not stop running dependants but blocks later starts", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    database_name = process_name <> "-database"
    web_name = process_name <> "-web"
    later_name = process_name <> "-later"
    web_pid_path = Path.join(tmp_dir, "runtime-web.pid")
    later_pid_path = Path.join(tmp_dir, "runtime-later.pid")
    health = health_fixture(tmp_dir, "runtime-unhealthy", "healthy", interval_ms: 40)

    database =
      database_name
      |> fixture_spec(tmp_dir, ["run", Path.join(tmp_dir, "runtime-database.pid")])
      |> attach_health(health)

    web =
      web_name
      |> fixture_spec(tmp_dir, ["run", web_pid_path])
      |> Map.put(:depends_on, [database_name])

    later =
      later_name
      |> fixture_spec(tmp_dir, ["run", later_pid_path])
      |> Map.put(:depends_on, [database_name])

    path = write_config(tmp_dir, [database, web, later])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(web_name)

    assert_eventually(fn ->
      match?(%{state: :healthy}, process_summary(database_name)) and
        match?(%{state: :running}, process_summary(web_name))
    end)

    web_pid = assert_eventually_value(fn -> read_pid(web_pid_path) end)
    File.write!(health.state_path, "unhealthy")

    assert_eventually(fn ->
      match?(%{state: :unhealthy}, process_summary(database_name))
    end)

    assert %{state: :running, desired: true} = process_summary(web_name)
    assert os_process_alive?(web_pid)
    assert :ok = Stack.start_process(later_name)
    assert %{state: :blocked, desired: true} = process_summary(later_name)
    refute File.exists?(later_pid_path)
    assert File.read!(web_pid_path) == Integer.to_string(web_pid)
  end

  @tag :lifecycle
  test "stop_process disables and stops the transitive dependant closure in shutdown order", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    chain = ordered_chain(tmp_dir, process_name)
    path = write_config(tmp_dir, chain.processes)

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(chain.names.worker)
    wait_for_chain(chain)

    main_pids = chain_main_pids(chain)
    health_pids = delay_active_health_checks(chain)
    assert :ok = Stack.stop_process(chain.names.database)

    assert_stop_order([chain.names.worker, chain.names.api, chain.names.database])

    Enum.each(Map.values(chain.names), fn name ->
      assert %{state: :stopped, desired: false} = process_summary(name)
    end)

    assert_pids_stopped(main_pids ++ health_pids)
  end

  @tag :lifecycle
  test "stop_process disables blocked dependants and cancels active health work", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    database_name = process_name <> "-blocked-database"
    web_name = process_name <> "-blocked-web"
    database_pid_path = Path.join(tmp_dir, "blocked-database.pid")
    web_pid_path = Path.join(tmp_dir, "blocked-web.pid")

    health =
      health_fixture(
        tmp_dir,
        process_name <> "-blocked-health",
        "delay:1_000:healthy",
        timeout_ms: 2_000
      )

    database =
      database_name
      |> lifecycle_fixture_spec(tmp_dir, database_pid_path)
      |> attach_health(health)

    web =
      web_name
      |> lifecycle_fixture_spec(tmp_dir, web_pid_path)
      |> Map.put(:depends_on, [database_name])

    path = write_config(tmp_dir, [database, web])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(web_name)
    assert %{state: :starting, desired: true} = process_summary(database_name)
    assert %{state: :blocked, desired: true} = process_summary(web_name)

    database_pid = assert_eventually_value(fn -> read_pid(database_pid_path) end)
    health_pid = assert_eventually_value(fn -> read_live_pid(health.active_path) end)
    refute File.exists?(web_pid_path)
    assert :ok = Stack.stop_process(database_name)

    assert_stop_order([database_name])
    assert %{state: :stopped, desired: false} = process_summary(database_name)
    assert %{state: :stopped, desired: false} = process_summary(web_name)
    assert_pids_stopped([database_pid, health_pid])
  end

  @tag :lifecycle
  test "restart_process restores only previously desired dependants after health returns", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    chain = ordered_chain(tmp_dir, process_name)
    optional_name = process_name <> "-optional"
    optional_pid_path = Path.join(tmp_dir, "optional.pid")

    optional =
      optional_name
      |> lifecycle_fixture_spec(tmp_dir, optional_pid_path)
      |> Map.put(:depends_on, [chain.names.api])

    path = write_config(tmp_dir, chain.processes ++ [optional])

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(chain.names.worker)
    wait_for_chain(chain)

    old_database_pid = assert_eventually_value(fn -> read_pid(chain.pid_paths.database) end)
    old_api_pid = assert_eventually_value(fn -> read_pid(chain.pid_paths.api) end)
    old_worker_pid = assert_eventually_value(fn -> read_pid(chain.pid_paths.worker) end)

    File.write!(chain.health.api.state_path, "delay:800:healthy")

    old_health_pid =
      assert_eventually_value(fn -> read_live_pid(chain.health.api.active_path) end)

    assert :ok = Stack.restart_process(chain.names.api)

    assert_stop_order([chain.names.worker, chain.names.api])
    assert_pids_stopped([old_api_pid, old_worker_pid, old_health_pid])

    new_api_pid =
      assert_eventually_value(fn -> read_new_pid(chain.pid_paths.api, old_api_pid) end)

    new_worker_pid =
      assert_eventually_value(fn -> read_new_pid(chain.pid_paths.worker, old_worker_pid) end)

    assert_eventually(fn ->
      match?(%{state: :healthy, desired: true}, process_summary(chain.names.api)) and
        match?(%{state: :running, desired: true}, process_summary(chain.names.worker))
    end)

    assert File.read!(chain.pid_paths.database) == Integer.to_string(old_database_pid)
    assert os_process_alive?(old_database_pid)
    assert os_process_alive?(new_api_pid)
    assert os_process_alive?(new_worker_pid)
    assert %{state: :stopped, desired: false} = process_summary(optional_name)
    refute File.exists?(optional_pid_path)
  end

  @tag :lifecycle
  test "restart_process starts stopped processes, retries failed processes, and rejects unknown names",
       %{
         tmp_dir: tmp_dir,
         process_name: process_name
       } do
    stopped_name = process_name <> "-stopped"
    failed_name = process_name <> "-failed"
    stopped_pid_path = Path.join(tmp_dir, "restart-stopped.pid")
    missing_command = Path.join(tmp_dir, "still-missing")

    stopped = lifecycle_fixture_spec(stopped_name, tmp_dir, stopped_pid_path)
    failed = %{name: failed_name, command: missing_command}
    path = write_config(tmp_dir, [stopped, failed])

    assert :ok = Stack.load(path)
    assert :ok = Stack.restart_process(stopped_name)

    assert_eventually(fn ->
      match?(%{state: :running, desired: true}, process_summary(stopped_name))
    end)

    assert_eventually(fn -> read_pid(stopped_pid_path) end)
    assert :ok = Stack.start_process(failed_name)

    assert_eventually(fn ->
      match?(%{state: :failed, desired: true}, process_summary(failed_name))
    end)

    launch_failures_before =
      Stack.logs(failed_name, 20)
      |> Enum.count(&String.contains?(&1, "launch failed"))

    assert :ok = Stack.restart_process(failed_name)
    assert %{state: :failed, desired: true} = process_summary(failed_name)

    launch_failures_after =
      Stack.logs(failed_name, 20)
      |> Enum.count(&String.contains?(&1, "launch failed"))

    assert launch_failures_after == launch_failures_before + 1

    assert {:error, %Error{process: "missing", field: :name}} =
             Stack.restart_process("missing")
  end

  @tag :lifecycle
  test "restart waits for the previous native process before starting its replacement", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "guarded-restart.pid")
    overlap_path = Path.join(tmp_dir, "guarded-restart.overlap")

    process =
      fixture_spec(process_name, tmp_dir, [
        "run_guarded_ignore_sigterm",
        pid_path,
        overlap_path
      ])

    assert :ok = Stack.load(write_config(tmp_dir, [process]))
    assert :ok = Stack.start_all()
    old_pid = assert_eventually_value(fn -> read_live_pid(pid_path) end)

    assert :ok = Stack.restart_process(process_name)

    refute os_process_alive?(old_pid)
    new_pid = assert_eventually_value(fn -> read_new_pid(pid_path, old_pid) end)
    assert os_process_alive?(new_pid)
    refute File.exists?(overlap_path)
  end

  @tag :shutdown
  test "a coordinator crash removes managed daemons before the coordinator restarts", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    pid_path = Path.join(tmp_dir, "coordinator-crash.pid")

    health =
      health_fixture(tmp_dir, "coordinator-crash", "delay:2_000:healthy", timeout_ms: 5_000)

    process =
      process_name
      |> fixture_spec(tmp_dir, ["run_ignore_sigterm", pid_path])
      |> attach_health(health)

    assert :ok = Stack.load(write_config(tmp_dir, [process]))
    assert :ok = Stack.start_all()
    os_pid = assert_eventually_value(fn -> read_live_pid(pid_path) end)
    health_pid = assert_eventually_value(fn -> read_live_pid(health.active_path) end)
    assert :ok = LogStore.append(process_name, "before coordinator crash")
    assert "before coordinator crash" in Stack.logs(process_name, 20)
    old_stack = Process.whereis(Stack)
    monitor_ref = Process.monitor(old_stack)

    Process.exit(old_stack, :kill)
    assert_receive {:DOWN, ^monitor_ref, :process, ^old_stack, :killed}, 1_000

    assert_eventually(fn ->
      case Process.whereis(Stack) do
        pid when is_pid(pid) -> pid != old_stack
        nil -> false
      end
    end)

    assert_eventually(
      fn -> DynamicSupervisor.which_children(Pretzel.ProcessSupervisor) == [] end,
      1_000
    )

    # The runtime domain now tears the daemon down as part of its own shutdown
    # rather than through a synchronous wait in the coordinator, so the native
    # reap completes shortly after the supervisor is gone rather than before it.
    assert_eventually(fn -> not os_process_alive?(os_pid) end)
    assert_eventually(fn -> not os_process_alive?(health_pid) end)
    assert Stack.snapshot() == %{path: nil, processes: []}
    assert Stack.logs(process_name, 20) == []
  end

  @tag :shutdown
  test "stop_all stops reverse topological order, cancels health work, and retains config", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    chain = ordered_chain(tmp_dir, process_name)
    path = write_config(tmp_dir, chain.processes)

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(chain.names.worker)
    wait_for_chain(chain)

    main_pids = chain_main_pids(chain)
    health_pids = delay_active_health_checks(chain)
    assert :ok = Stack.stop_all()

    assert_stop_order([chain.names.worker, chain.names.api, chain.names.database])

    assert Stack.snapshot().path == Path.expand(path)

    Enum.each(Map.values(chain.names), fn name ->
      assert %{state: :stopped, desired: false} = process_summary(name)
    end)

    assert_pids_stopped(main_pids ++ health_pids)
  end

  @tag :shutdown
  test "shutdown clears config and logs after synchronously stopping known PIDs", %{
    tmp_dir: tmp_dir,
    process_name: process_name
  } do
    chain = ordered_chain(tmp_dir, process_name)
    path = write_config(tmp_dir, chain.processes)

    assert :ok = Stack.load(path)
    assert :ok = Stack.start_process(chain.names.worker)
    wait_for_chain(chain)

    main_pids = chain_main_pids(chain)
    health_pids = delay_active_health_checks(chain)

    Enum.each(Map.values(chain.names), fn name ->
      assert :ok = LogStore.append(name, "before shutdown")
    end)

    assert :ok = Stack.shutdown()
    assert Stack.snapshot() == %{path: nil, processes: []}

    Enum.each(Map.values(chain.names), fn name ->
      assert Stack.logs(name, 20) == []
    end)

    Enum.each(main_pids ++ health_pids, fn pid ->
      refute os_process_alive?(pid)
    end)
  end

  defp fixture_spec(process_name, cwd, args) do
    %{
      name: process_name,
      command: System.find_executable("elixir"),
      args: [@process_fixture | args],
      cwd: cwd
    }
  end

  defp lifecycle_fixture_spec(process_name, cwd, pid_path) do
    fixture_spec(process_name, cwd, ["run", pid_path])
  end

  defp ordered_chain(tmp_dir, base_name) do
    names = %{
      database: base_name <> "-database",
      api: base_name <> "-api",
      worker: base_name <> "-worker"
    }

    pid_paths = %{
      database: Path.join(tmp_dir, "#{base_name}-database.pid"),
      api: Path.join(tmp_dir, "#{base_name}-api.pid"),
      worker: Path.join(tmp_dir, "#{base_name}-worker.pid")
    }

    database_health =
      health_fixture(tmp_dir, base_name <> "-database", "healthy",
        interval_ms: 50,
        timeout_ms: 2_000
      )

    api_health =
      health_fixture(tmp_dir, base_name <> "-api", "healthy",
        interval_ms: 50,
        timeout_ms: 2_000
      )

    database =
      names.database
      |> lifecycle_fixture_spec(tmp_dir, pid_paths.database)
      |> attach_health(database_health)

    api =
      names.api
      |> lifecycle_fixture_spec(tmp_dir, pid_paths.api)
      |> Map.put(:depends_on, [names.database])
      |> attach_health(api_health)

    worker =
      names.worker
      |> lifecycle_fixture_spec(tmp_dir, pid_paths.worker)
      |> Map.put(:depends_on, [names.api])

    %{
      names: names,
      pid_paths: pid_paths,
      health: %{database: database_health, api: api_health},
      processes: [database, api, worker]
    }
  end

  defp wait_for_chain(chain) do
    assert_eventually(fn ->
      match?(%{state: :healthy, desired: true}, process_summary(chain.names.database)) and
        match?(%{state: :healthy, desired: true}, process_summary(chain.names.api)) and
        match?(%{state: :running, desired: true}, process_summary(chain.names.worker))
    end)
  end

  defp chain_main_pids(chain) do
    Enum.map([:database, :api, :worker], fn key ->
      assert_eventually_value(fn -> read_pid(Map.fetch!(chain.pid_paths, key)) end)
    end)
  end

  defp delay_active_health_checks(chain) do
    health_checks = [chain.health.database, chain.health.api]
    baselines = Enum.map(health_checks, &invocation_count(&1.count_path))

    Enum.each(health_checks, fn health ->
      File.write!(health.state_path, "delay:800:healthy")
    end)

    health_checks
    |> Enum.zip(baselines)
    |> Enum.map(fn {health, baseline} ->
      assert_eventually_value(fn ->
        if invocation_count(health.count_path) > baseline do
          read_live_pid(health.active_path)
        end
      end)
    end)
  end

  defp read_live_pid(path) do
    case read_pid(path) do
      pid when is_integer(pid) -> if os_process_alive?(pid), do: pid
      _missing -> nil
    end
  end

  defp read_new_pid(path, previous_pid) do
    case read_pid(path) do
      pid when is_integer(pid) and pid != previous_pid -> pid
      _same_or_missing -> nil
    end
  end

  defp assert_stop_order(expected) do
    Enum.with_index(expected, 1)
    |> Enum.each(fn {name, position} ->
      assert Enum.any?(Stack.logs(name, 20), fn line ->
               line == "Pretzel: stop requested at position #{position}"
             end)
    end)
  end

  defp assert_pids_stopped(pids) do
    Enum.each(pids, fn pid ->
      assert_eventually(fn -> not os_process_alive?(pid) end)
    end)
  end

  defp terminate_all_daemons do
    children = DynamicSupervisor.which_children(Pretzel.ProcessSupervisor)

    Enum.each(children, fn {:undefined, pid, :worker, _modules} ->
      DynamicSupervisor.terminate_child(Pretzel.ProcessSupervisor, pid)
    end)

    if children != [], do: Process.sleep(700)
  end

  defp health_fixture(tmp_dir, label, state, opts \\ []) do
    state_path = Path.join(tmp_dir, "#{label}.health-state")
    count_path = Path.join(tmp_dir, "#{label}.health-count")
    active_path = Path.join(tmp_dir, "#{label}.health-active")
    overlap_path = Path.join(tmp_dir, "#{label}.health-overlap")
    env_key = "PRETZEL_HEALTH_TOKEN"
    env_value = "#{label}-token"
    File.write!(state_path, state)

    %{
      state_path: state_path,
      count_path: count_path,
      active_path: active_path,
      overlap_path: overlap_path,
      env: %{env_key => env_value},
      spec: %{
        command: System.find_executable("elixir"),
        args: [
          @health_fixture,
          state_path,
          count_path,
          active_path,
          overlap_path,
          tmp_dir,
          env_key,
          env_value
        ],
        interval_ms: Keyword.get(opts, :interval_ms, 50),
        timeout_ms: Keyword.get(opts, :timeout_ms, 1_000)
      }
    }
  end

  defp attach_health(process, health) do
    process
    |> Map.put(:health_check, health.spec)
    |> Map.put(:env, Map.merge(Map.get(process, :env, %{}), health.env))
  end

  defp invocation_count(path) do
    case File.read(path) do
      {:ok, contents} -> contents |> String.split("\n", trim: true) |> length()
      {:error, _reason} -> 0
    end
  end

  defp write_config(tmp_dir, processes) do
    path = Path.join(tmp_dir, "pretzel.toml")

    ready_names =
      processes
      |> Enum.flat_map(&Map.get(&1, :depends_on, []))
      |> MapSet.new()

    contents =
      "version = 1\n\n" <>
        Enum.map_join(processes, "\n", &encode_process(&1, ready_names))

    File.write!(path, contents)
    path
  end

  defp encode_process(process, ready_names) do
    health_check = Map.get(process, :health_check)

    fields =
      [
        "[[processes]]",
        toml_assignment(process, :name, &toml_string/1),
        toml_assignment(process, :command, &toml_string/1),
        toml_assignment(process, :args, &toml_array/1),
        toml_assignment(process, :cwd, &toml_string/1),
        toml_assignment(process, :env, &toml_inline_table/1),
        toml_assignment(process, :depends_on, &toml_array/1)
      ]
      |> Enum.reject(&is_nil/1)

    ready =
      if MapSet.member?(ready_names, Map.get(process, :name)) and is_map(health_check) do
        command_probe("processes.ready", health_check, true)
      end

    health =
      if is_map(health_check) do
        command_probe("processes.health", health_check, false)
      end

    [Enum.join(fields, "\n"), ready, health]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  defp command_probe(prefix, health_check, readiness?) do
    command = Map.fetch!(health_check, :command)
    args = Map.get(health_check, :args, [])
    interval_ms = Map.get(health_check, :interval_ms, 1_000)
    timeout_ms = Map.get(health_check, :timeout_ms, 1_000)

    if readiness? do
      """
      [#{prefix}]

      [[#{prefix}.checks]]
      type = "command"
      command = #{toml_string(command)}
      args = #{toml_array(args)}
      interval = "#{interval_ms}ms"
      attempt_timeout = "#{timeout_ms}ms"
      """
      |> String.trim()
    else
      """
      [#{prefix}]
      type = "command"
      command = #{toml_string(command)}
      args = #{toml_array(args)}
      interval = "#{interval_ms}ms"
      attempt_timeout = "#{timeout_ms}ms"
      """
      |> String.trim()
    end
  end

  defp toml_assignment(map, key, encoder) do
    case Map.fetch(map, key) do
      {:ok, value} -> "#{key} = #{encoder.(value)}"
      :error -> nil
    end
  end

  defp toml_array(values) do
    "[" <> Enum.map_join(values, ", ", &toml_string/1) <> "]"
  end

  defp toml_inline_table(values) do
    entries =
      values
      |> Enum.sort_by(fn {key, _value} -> key end)
      |> Enum.map_join(", ", fn {key, value} ->
        "#{toml_string(key)} = #{toml_string(value)}"
      end)

    "{#{entries}}"
  end

  defp toml_string(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    "\"#{escaped}\""
  end

  defp process_summary(name) do
    Stack.snapshot().processes
    |> Enum.find(&(&1.name == name))
  end

  # macOS reports the system temporary directory through the `/var` symlink, but a
  # spawned process reports the physical `/private/var` path. Fixtures compare their
  # inherited working directory against the configured value, so tests resolve the
  # physical path before they configure it.
  defp physical_path(path) do
    path
    |> Path.split()
    |> Enum.reduce("/", fn segment, resolved ->
      joined = Path.join(resolved, segment)

      case File.read_link(joined) do
        {:ok, target} -> Path.expand(target, resolved)
        {:error, _not_a_link} -> joined
      end
    end)
  end

  defp read_pid(path) do
    with {:ok, contents} <- File.read(path),
         {pid, ""} <- Integer.parse(contents) do
      pid
    else
      _error -> nil
    end
  end

  defp os_process_alive?(pid) when is_integer(pid) do
    kill = System.find_executable("kill") || raise "the kill executable is required"
    {_output, status} = System.cmd(kill, ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end

  defp assert_eventually(fun, timeout_ms \\ @eventual_timeout_ms) do
    assert_eventually_value(fn -> if fun.(), do: true end, timeout_ms)
  end

  defp assert_eventually_value(fun, timeout_ms \\ @eventual_timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    wait_for_value(fun, deadline)
  end

  defp wait_for_value(fun, deadline) do
    case fun.() do
      value when value not in [false, nil] ->
        value

      _unavailable ->
        if System.monotonic_time(:millisecond) < deadline do
          receive do
          after
            10 -> wait_for_value(fun, deadline)
          end
        else
          flunk("condition did not become true within the bounded timeout")
        end
    end
  end
end
