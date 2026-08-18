defmodule Pretzel.Logs.DegradationTest do
  use Pretzel.SQLiteCase, async: false

  alias Pretzel.Logs
  alias Pretzel.Logs.EmergencyTail
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor
  alias Pretzel.Logs.Writer
  alias Pretzel.Logs.Writer.Record

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer
  @reader __MODULE__.Reader
  @tail __MODULE__.Tail

  describe "a failing writer" do
    setup %{database: database} do
      start_logs(database)
      start_ingestor!("web")
      :ok
    end

    test "keeps the caller alive and retains the line", %{database: database} do
      assert {:ok, 1} = admit("healthy")

      break_storage!(database)

      assert {:ok, :degraded} = admit("during-failure")
      assert Logs.status(tail: @tail).state == :degraded
      assert Process.alive?(ingestor_pid("web"))
    end

    test "reports the retained records while degraded", %{database: database} do
      break_storage!(database)

      assert {:ok, :degraded} = admit("first")
      assert {:ok, :degraded} = admit("second")

      retained = Logs.emergency_records(tail: @tail)
      assert Enum.map(retained, & &1.message) == ["first", "second"]
      assert Enum.all?(retained, &match?(%Record{}, &1))
    end

    test "counts nothing as dropped while the tail has room", %{database: database} do
      break_storage!(database)
      assert {:ok, :degraded} = admit("kept")

      status = Logs.status(tail: @tail)
      assert status.retained == 1
      assert status.retained_bytes > 0
      assert status.dropped_lines == 0
      assert status.dropped_bytes == 0
    end

    test "keeps admitting without an unbounded mailbox", %{database: database} do
      break_storage!(database)
      ingestor = ingestor_pid("web")

      for index <- 1..50 do
        assert {:ok, :degraded} = admit("line-#{index}")
        assert Process.info(ingestor, :message_queue_len) == {:message_queue_len, 0}
      end

      assert Logs.status(tail: @tail).retained == 50
    end

    test "survives the writer restarting under it", %{database: database} do
      break_storage!(database)
      assert {:ok, :degraded} = admit("retained")

      # The failed batch stops the writer and its supervisor starts a new one.
      # The tail is a sibling, so what it holds outlives that restart.
      assert await_writer!() != nil
      assert Logs.status(tail: @tail).retained == 1

      repair_storage!(database)
      assert {:ok, 1} = EmergencyTail.recover(@tail)
    end
  end

  describe "tail bounds" do
    test "drops the oldest records and declares the loss", %{database: database} do
      start_logs(database, max_records: 3)
      start_ingestor!("web")
      break_storage!(database)

      for index <- 1..6, do: assert({:ok, :degraded} = admit("line-#{index}"))

      status = Logs.status(tail: @tail)
      assert status.retained == 3
      assert status.dropped_lines == 3
      assert status.dropped_bytes > 0

      retained = Logs.emergency_records(tail: @tail)
      assert Enum.map(retained, & &1.message) == ["line-4", "line-5", "line-6"]
    end

    test "marks the oldest survivor with a preceding gap", %{database: database} do
      start_logs(database, max_records: 2)
      start_ingestor!("web")
      break_storage!(database)

      for index <- 1..4, do: assert({:ok, :degraded} = admit("line-#{index}"))

      assert [oldest, newest] = Logs.emergency_records(tail: @tail)
      assert oldest.message == "line-3"
      assert oldest.preceding_gap == true
      assert newest.preceding_gap == false
    end

    test "declares no gap while nothing overflowed", %{database: database} do
      start_logs(database, max_records: 10)
      start_ingestor!("web")
      break_storage!(database)

      for index <- 1..3, do: assert({:ok, :degraded} = admit("line-#{index}"))

      assert Enum.all?(Logs.emergency_records(tail: @tail), &(&1.preceding_gap == false))
      assert Logs.status(tail: @tail).dropped_lines == 0
    end

    test "keeps one record even past the byte bound", %{database: database} do
      start_logs(database, max_bytes: 10)
      start_ingestor!("web")
      break_storage!(database)

      assert {:ok, :degraded} = admit(String.duplicate("x", 5_000))
      assert Logs.status(tail: @tail).retained == 1
    end

    test "holds any legal record inside the default bound" do
      # A legal record is a 64 KiB message whose parsed text and structured
      # fields derive from it. The default bound must never reject one.
      assert EmergencyTail.max_bytes() > 3 * 65_536
      assert EmergencyTail.max_records() == 10_000
    end
  end

  describe "recovery" do
    @describetag :recovery

    test "replays retained records in their original sequence", %{database: database} do
      start_logs(database)
      start_ingestor!("web")

      assert {:ok, 1} = admit("first")
      break_storage!(database)

      assert {:ok, :degraded} = admit("second")
      assert {:ok, :degraded} = admit("third")

      repair_storage!(database)
      assert {:ok, 2} = EmergencyTail.recover(@tail)
      assert Logs.status(tail: @tail).state == :normal

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert Enum.map(window.entries, & &1.message) == ["first", "second", "third"]
    end

    test "resumes cursor order after replay", %{database: database} do
      start_logs(database)
      start_ingestor!("web")

      assert {:ok, 1} = admit("one")
      break_storage!(database)
      assert {:ok, :degraded} = admit("two")

      repair_storage!(database)
      assert {:ok, 1} = EmergencyTail.recover(@tail)
      assert {:ok, 3} = admit("three")

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert Enum.map(window.entries, & &1.message) == ["one", "two", "three"]
    end

    test "adds no gap marker when nothing overflowed", %{database: database} do
      start_logs(database, max_records: 100)
      start_ingestor!("web")

      break_storage!(database)
      assert {:ok, :degraded} = admit("retained")

      repair_storage!(database)
      assert {:ok, 1} = EmergencyTail.recover(@tail)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert Enum.all?(window.entries, &(&1.preceding_gap == false))
    end

    test "stores a visible gap when overflow caused declared loss", %{database: database} do
      start_logs(database, max_records: 2)
      start_ingestor!("web")

      break_storage!(database)
      for index <- 1..5, do: assert({:ok, :degraded} = admit("line-#{index}"))

      assert Logs.status(tail: @tail).dropped_lines == 3

      repair_storage!(database)
      assert {:ok, 2} = EmergencyTail.recover(@tail)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert [first, second] = window.entries
      assert Enum.map(window.entries, & &1.message) == ["line-4", "line-5"]
      assert first.preceding_gap == true
      assert second.preceding_gap == false
    end

    test "keeps a new line behind an older retained one", %{database: database} do
      start_logs(database)
      start_ingestor!("web")

      break_storage!(database)
      assert {:ok, :degraded} = admit("older")

      # Storage works again and the writer has restarted, but the tail still
      # holds a record, so this line must queue behind it rather than commit
      # ahead of it.
      repair_storage!(database)
      assert await_writer!() != nil
      assert {:ok, :degraded} = admit("newer")

      assert {:ok, 2} = EmergencyTail.recover(@tail)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert Enum.map(window.entries, & &1.message) == ["older", "newer"]
    end

    test "counters match the loss that was declared", %{database: database} do
      start_logs(database, max_records: 2)
      start_ingestor!("web")

      break_storage!(database)
      for index <- 1..5, do: assert({:ok, :degraded} = admit("line-#{index}"))

      repair_storage!(database)
      assert {:ok, 2} = EmergencyTail.recover(@tail)

      status = Logs.status(tail: @tail)
      assert status.state == :normal
      assert status.retained == 0
      assert status.dropped_lines == 3

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert length(window.entries) == 2
    end
  end

  describe "daemon survival" do
    @describetag :daemon_survival

    test "a real managed process keeps running through a storage failure", %{
      database: database
    } do
      start_logs(database)
      start_ingestor!("daemon")

      {:ok, daemon} =
        MuonTrap.Daemon.start_link(
          "sh",
          ["-c", "while true; do echo tick; sleep 0.05; done"],
          stderr_to_stdout: true,
          logger_fun: fn line -> Logs.admit("daemon", "run-1", line, registry: @registry) end
        )

      on_exit(fn -> if Process.alive?(daemon), do: Supervisor.stop(daemon, :normal) end)

      await_committed!("daemon", 1)
      break_storage!(database)

      # The daemon's own output callback hits the storage failure. It must keep
      # running rather than exiting with the log subsystem.
      Process.sleep(300)
      assert Process.alive?(daemon)
      assert Logs.status(tail: @tail).state == :degraded
      assert Logs.status(tail: @tail).retained > 0

      repair_storage!(database)
      assert {:ok, _committed} = EmergencyTail.recover(@tail)
      assert Process.alive?(daemon)
    end
  end

  defp start_logs(database, opts \\ []) do
    start_supervised!(
      {LogsSupervisor,
       Keyword.merge(
         [
           name: nil,
           database: database,
           writer_name: @writer,
           reader_name: @reader,
           tail_name: @tail,
           registry_name: @registry,
           ingestor_supervisor_name: @ingestor_supervisor,
           retry_interval_ms: 60_000,
           interval_ms: 60_000
         ],
         opts
       )}
    )
  end

  defp start_ingestor!(process_name) do
    {:ok, ingestor} =
      Logs.start_ingestor(process_name, "run-1",
        writer: @writer,
        registry: @registry,
        supervisor: @ingestor_supervisor,
        tail: @tail,
        max_line_bytes: 16_384
      )

    ingestor
  end

  defp ingestor_pid(process_name) do
    [{pid, _value}] = Registry.lookup(@registry, {process_name, "run-1"})
    pid
  end

  defp admit(line), do: Logs.admit("web", "run-1", line, registry: @registry)

  # A trigger that aborts every insert is a real storage fault: the failure
  # happens inside the writer's own transaction, with no hook in production code.
  defp break_storage!(database) do
    execute_sql!(database, """
    CREATE TRIGGER fail_all_inserts
    BEFORE INSERT ON log_records
    BEGIN
      SELECT RAISE(ABORT, 'injected storage failure');
    END
    """)
  end

  # The failed batch stopped the writer, so repairing storage also means waiting
  # for its replacement. In production the tail's own retry loop covers this gap;
  # a test calling `recover/1` directly has to wait for it explicitly.
  defp repair_storage!(database) do
    execute_sql!(database, "DROP TRIGGER IF EXISTS fail_all_inserts")
    await_writer!()
  end

  defp execute_sql!(database, sql) do
    connection = open_database!(database)

    try do
      execute!(connection, sql)
    after
      close_database(connection)
    end
  end

  # A registered name can still point at a writer that is dying, so probe with a
  # call the writer answers only once it is serving. An empty replay commits
  # nothing and returns immediately.
  defp await_writer! do
    Enum.reduce_while(1..200, nil, fn _attempt, _acc ->
      case Writer.replay(@writer, []) do
        :ok -> {:halt, GenServer.whereis(@writer)}
        {:error, _reason} -> Process.sleep(10) && {:cont, nil}
      end
    end) || flunk("the writer did not restart")
  end

  defp await_committed!(process_name, expected) do
    Enum.reduce_while(1..200, false, fn _attempt, _ready ->
      case Logs.newest_window(process_name, reader: @reader) do
        {:ok, window} when length(window.entries) >= expected -> {:halt, true}
        _other -> Process.sleep(25) && {:cont, false}
      end
    end) || flunk("no committed output appeared for #{process_name}")
  end
end
