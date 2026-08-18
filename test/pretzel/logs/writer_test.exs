defmodule Pretzel.Logs.WriterTest do
  use Pretzel.SQLiteCase, async: false

  alias Exqlite.Sqlite3
  alias Pretzel.Error
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor
  alias Pretzel.Logs.Writer
  alias Pretzel.Logs.Writer.Record

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor

  test "commits concurrent callers with one ordered cursor per record", %{database: database} do
    writer = start_writer(database)

    results =
      1..100
      |> Task.async_stream(
        fn sequence -> {sequence, Writer.admit(writer, record(sequence))} end,
        max_concurrency: 100,
        ordered: false,
        timeout: 2_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, fn {_sequence, result} -> match?({:ok, _cursor}, result) end)

    cursors = Enum.map(results, fn {_sequence, {:ok, cursor}} -> cursor end)
    assert Enum.sort(cursors) == Enum.to_list(1..100)

    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    assert query!(reader, "SELECT COUNT(*) FROM log_records") == [[100]]
  end

  test "flushes a partial batch after the 100 millisecond interval", %{database: database} do
    writer = start_writer(database)
    started_at = System.monotonic_time(:millisecond)

    assert {:ok, 1} = Writer.admit(writer, record(1))

    elapsed = System.monotonic_time(:millisecond) - started_at
    assert elapsed >= 50
    assert elapsed < 500
  end

  test "waits through a transient busy lock and returns the committed cursor", %{
    database: database
  } do
    writer = start_writer(database)
    assert {:ok, blocker} = Migrations.initialize(database)
    on_exit(fn -> close_database(blocker) end)

    execute!(blocker, "BEGIN IMMEDIATE")

    admission = Task.async(fn -> Writer.admit(writer, record(1)) end)

    assert Task.yield(admission, 150) == nil
    execute!(blocker, "ROLLBACK")

    assert {:ok, 1} = Task.await(admission, 1_000)
  end

  test "rolls back the whole batch and restarts after an insert fails", %{database: database} do
    assert {:ok, setup_connection} = Migrations.initialize(database)

    execute!(
      setup_connection,
      """
      CREATE TRIGGER fail_second_record
      BEFORE INSERT ON log_records
      WHEN NEW.message = 'line 2'
      BEGIN
        SELECT RAISE(ABORT, 'injected insert failure');
      END
      """
    )

    close_database(setup_connection)

    name = writer_name()
    writer = start_writer(database, writer_name: name)
    :sys.suspend(writer)

    first = Task.async(fn -> Writer.admit(name, record(1)) end)
    second = Task.async(fn -> Writer.admit(name, record(2)) end)

    await_mailbox_length(writer, 2)
    :sys.resume(writer)

    assert {:error, %Error{} = first_error} = Task.await(first, 1_000)
    assert {:error, %Error{} = second_error} = Task.await(second, 1_000)
    assert first_error.message == second_error.message
    assert first_error.message =~ "batch"

    restarted = await_restarted_writer(name, writer)
    assert Process.alive?(restarted)

    reader = open_database!(database)
    assert query!(reader, "SELECT COUNT(*) FROM log_records") == [[0]]
    close_database(reader)

    assert {:ok, 1} = Writer.admit(name, record(3))
  end

  test "rolls back a retained transaction before restarting the writer", %{database: database} do
    name = writer_name()
    writer = start_writer(database, writer_name: name)
    connection = :sys.get_state(writer).connection

    assert :ok = Sqlite3.execute(connection, "BEGIN IMMEDIATE")
    assert {:ok, :transaction} = Sqlite3.transaction_status(connection)

    Process.exit(writer, :kill)
    restarted = await_restarted_writer(name, writer)

    assert {:ok, :idle} = Sqlite3.transaction_status(connection)
    assert {:ok, 1} = Writer.admit(restarted, record(1))
  end

  test "restarts with the same database and preserves committed rows", %{database: database} do
    name = writer_name()
    writer = start_writer(database, writer_name: name)

    assert {:ok, 1} = Writer.admit(name, record(1))

    Process.exit(writer, :kill)
    restarted = await_restarted_writer(name, writer)

    assert {:ok, 2} = Writer.admit(restarted, record(2))

    reader = open_database!(database)
    on_exit(fn -> close_database(reader) end)

    assert query!(reader, "SELECT cursor, message FROM log_records ORDER BY cursor") == [
             [1, "line 1"],
             [2, "line 2"]
           ]
  end

  test "the log supervisor owns exactly one configured writer", %{database: database} do
    {supervisor, writer} = start_logs(database)

    assert Enum.any?(Supervisor.which_children(supervisor), fn
             {Writer, ^writer, :worker, [Writer]} -> true
             _other -> false
           end)
  end

  test "a log supervisor restart rebuilds its writer and returns an error to pending callers", %{
    database: database
  } do
    supervisor_name = {:global, {__MODULE__, :supervisor, make_ref()}}
    writer_name = writer_name()

    {supervisor, writer} =
      start_logs(database, name: supervisor_name, writer_name: writer_name)

    :sys.suspend(writer)
    admission = Task.async(fn -> Writer.admit(writer_name, record(1)) end)
    await_mailbox_length(writer, 1)

    Process.exit(supervisor, :kill)

    assert {:error, %Error{} = error} = Task.await(admission, 1_000)
    assert error.message =~ "unavailable"

    restarted_supervisor = await_restarted_process(supervisor_name, supervisor)
    assert Process.alive?(restarted_supervisor)

    restarted_writer = await_restarted_writer(writer_name, writer)
    assert {:ok, 1} = Writer.admit(restarted_writer, record(2))
  end

  test "rejects malformed records without crashing the writer", %{database: database} do
    writer = start_writer(database)

    assert {:error, %Error{} = source_error} =
             Writer.admit(writer, record(1, %{source: :unknown_source}))

    assert source_error.field == :log_record

    oversized_integer = :erlang.bsl(1, 100)

    assert {:error, %Error{} = timestamp_error} =
             Writer.admit(writer, record(2, %{arrival_at_utc_us: oversized_integer}))

    assert timestamp_error.field == :log_record
    assert timestamp_error.message =~ "64-bit"

    assert {:error, %Error{} = run_id_error} =
             Writer.admit(writer, record(3, %{run_id: oversized_integer}))

    assert run_id_error.field == :log_record
    assert run_id_error.message =~ "64-bit"
    assert Process.alive?(writer)
  end

  defp start_writer(database, opts \\ []) do
    {_supervisor, writer} = start_logs(database, opts)
    writer
  end

  defp start_logs(database, opts \\ []) do
    writer_name = Keyword.get(opts, :writer_name, writer_name())

    supervisor =
      start_supervised!(
        {LogsSupervisor,
         opts
         |> Keyword.put_new(:name, nil)
         |> Keyword.put(:database, database)
         |> Keyword.put(:writer_name, writer_name)
         |> Keyword.put_new(:tail_name, __MODULE__.Tail)
         |> Keyword.put_new(:registry_name, @registry)
         |> Keyword.put_new(:ingestor_supervisor_name, @ingestor_supervisor)}
      )

    {supervisor, GenServer.whereis(writer_name)}
  end

  defp record(sequence, overrides \\ %{}) do
    Record
    |> struct!(%{
      process_name: "web",
      run_id: "run-1",
      arrival_at_utc_us: sequence,
      message: "line #{sequence}",
      source: :managed_output
    })
    |> struct!(overrides)
  end

  defp writer_name do
    {:global, {__MODULE__, make_ref()}}
  end

  defp await_restarted_writer(name, previous) do
    await_restarted_process(name, previous)
  end

  defp await_restarted_process(name, previous) do
    Enum.reduce_while(1..100, nil, fn _attempt, _pid ->
      case GenServer.whereis(name) do
        pid when is_pid(pid) and pid != previous ->
          {:halt, pid}

        _other ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("process did not restart")
  end

  defp await_mailbox_length(process, expected) do
    Enum.reduce_while(1..100, nil, fn _attempt, _length ->
      case Process.info(process, :message_queue_len) do
        {:message_queue_len, length} when length >= expected ->
          {:halt, length}

        _other ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || flunk("process mailbox did not reach #{expected} messages")
  end
end
