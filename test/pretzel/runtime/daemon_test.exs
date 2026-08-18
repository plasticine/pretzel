defmodule Pretzel.Runtime.DaemonTest do
  use Pretzel.SQLiteCase, async: false

  alias Pretzel.Config.Process, as: ProcessConfig
  alias Pretzel.Logs
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor
  alias Pretzel.Runtime.Daemon

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer
  @reader __MODULE__.Reader
  @tail __MODULE__.Tail
  @supervisor __MODULE__.ProcessSupervisor

  setup %{database: database} do
    start_supervised!(
      {LogsSupervisor,
       name: nil,
       database: database,
       writer_name: @writer,
       reader_name: @reader,
       tail_name: @tail,
       registry_name: @registry,
       ingestor_supervisor_name: @ingestor_supervisor,
       retry_interval_ms: 60_000,
       interval_ms: 60_000}
    )

    start_supervised!(
      {DynamicSupervisor, strategy: :one_for_one, name: @supervisor},
      id: @supervisor
    )

    :ok
  end

  describe "restart policy" do
    test "every daemon is a temporary child" do
      assert %{restart: :temporary, id: {:pretzel_process, "web", "run-1"}} =
               Daemon.child_spec(spec("web"), "run-1")
    end

    test "an exited daemon is not restarted by its supervisor" do
      assert {:ok, pid} = start_daemon(spec("brief", "true"), "run-1")
      reference = Process.monitor(pid)

      assert_receive {:DOWN, ^reference, :process, ^pid, _reason}, 5_000

      # Pretzel owns the restart decision. Nothing may relaunch behind it.
      Process.sleep(200)
      assert DynamicSupervisor.count_children(@supervisor).active == 0
    end
  end

  describe "output capture" do
    test "captured lines reach the run's ingestor and become durable" do
      open_ingestor("web", "run-1")

      assert {:ok, _pid} =
               start_daemon(spec("web", "sh", ["-c", "echo hello; echo world"]), "run-1")

      await_committed!("web", 2)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert Enum.map(window.entries, & &1.message) == ["hello", "world"]
      assert Enum.all?(window.entries, &(&1.run_id == "run-1"))
    end

    test "merges stderr into the same run" do
      open_ingestor("web", "run-1")

      assert {:ok, _pid} =
               start_daemon(spec("web", "sh", ["-c", "echo out; echo err 1>&2"]), "run-1")

      await_committed!("web", 2)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert Enum.sort(Enum.map(window.entries, & &1.message)) == ["err", "out"]
    end

    test "a run's output never joins the previous run's history" do
      open_ingestor("web", "run-1")
      assert {:ok, _pid} = start_daemon(spec("web", "sh", ["-c", "echo first"]), "run-1")
      await_committed!("web", 1)

      open_ingestor("web", "run-2")
      assert {:ok, _pid} = start_daemon(spec("web", "sh", ["-c", "echo second"]), "run-2")
      await_committed!("web", 2)

      assert {:ok, first} = Logs.query(reader: @reader, process: "web", run_id: "run-1")
      assert Enum.map(first.entries, & &1.message) == ["first"]

      assert {:ok, second} = Logs.query(reader: @reader, process: "web", run_id: "run-2")
      assert Enum.map(second.entries, & &1.message) == ["second"]
    end

    test "the callback survives a storage failure without taking the daemon down", %{
      database: database
    } do
      open_ingestor("web", "run-1")
      break_storage!(database)

      assert {:ok, pid} =
               start_daemon(spec("web", "sh", ["-c", "echo one; sleep 0.4; echo two"]), "run-1")

      Process.sleep(300)

      assert Process.alive?(pid)
      assert Logs.status(tail: @tail).state == :degraded
    end
  end

  describe "stopping" do
    test "stops a long-running daemon and reaps its native process" do
      assert {:ok, pid} =
               start_daemon(spec("web", "sh", ["-c", "while true; do sleep 0.05; done"]), "run-1")

      assert Process.alive?(pid)
      assert :ok = Daemon.stop(pid, supervisor: @supervisor)

      refute Process.alive?(pid)
      assert DynamicSupervisor.count_children(@supervisor).active == 0
    end

    test "stopping something already gone is not an error" do
      assert {:ok, pid} = start_daemon(spec("web", "true"), "run-1")
      Process.sleep(200)

      assert :ok = Daemon.stop(pid, supervisor: @supervisor)
    end
  end

  defp start_daemon(spec, run_id) do
    Daemon.start(spec, run_id, supervisor: @supervisor, registry: @registry)
  end

  defp open_ingestor(name, run_id) do
    {:ok, ingestor} =
      Logs.start_ingestor(name, run_id,
        writer: @writer,
        registry: @registry,
        supervisor: @ingestor_supervisor,
        tail: @tail,
        max_line_bytes: 16_384
      )

    ingestor
  end

  defp spec(name, command \\ "true", args \\ []) do
    %ProcessConfig{name: name, command: command, args: args, cwd: File.cwd!()}
  end

  defp break_storage!(database) do
    connection = open_database!(database)

    try do
      execute!(connection, """
      CREATE TRIGGER fail_all_inserts
      BEFORE INSERT ON log_records
      BEGIN
        SELECT RAISE(ABORT, 'injected storage failure');
      END
      """)
    after
      close_database(connection)
    end
  end

  defp await_committed!(process_name, expected) do
    Enum.reduce_while(1..200, false, fn _attempt, _ready ->
      case Logs.newest_window(process_name, reader: @reader) do
        {:ok, window} when length(window.entries) >= expected -> {:halt, true}
        _other -> Process.sleep(25) && {:cont, false}
      end
    end) || flunk("#{process_name} produced fewer than #{expected} committed lines")
  end
end
