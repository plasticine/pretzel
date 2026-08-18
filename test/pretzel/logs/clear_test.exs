defmodule Pretzel.Logs.ClearTest do
  use Pretzel.SQLiteCase, async: false

  alias Pretzel.Logs
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer
  @reader __MODULE__.Reader

  setup %{database: database} do
    start_supervised!(
      {LogsSupervisor,
       name: nil,
       database: database,
       writer_name: @writer,
       reader_name: @reader,
       tail_name: __MODULE__.Tail,
       registry_name: @registry,
       ingestor_supervisor_name: @ingestor_supervisor}
    )

    :ok
  end

  describe "clear/2" do
    test "deletes one history and increments its generation", %{database: database} do
      admit!("web", ["one", "two", "three"])

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert length(window.entries) == 3
      assert window.generation == 0

      assert {:ok, 1} = Logs.clear("web", writer: @writer)

      assert {:ok, cleared} = Logs.newest_window("web", reader: @reader)
      assert cleared.entries == []
      assert cleared.generation == 1
      assert cleared.oldest_cursor == nil
      assert cleared.newest_cursor == nil

      assert rows(database, "SELECT COUNT(*) FROM log_records WHERE process_name = 'web'") ==
               [[0]]
    end

    test "leaves another process history untouched" do
      admit!("web", ["web-one", "web-two"])
      admit!("worker", ["worker-one"])

      assert {:ok, 1} = Logs.clear("web", writer: @writer)

      assert {:ok, worker} = Logs.newest_window("worker", reader: @reader)
      assert Enum.map(worker.entries, & &1.message) == ["worker-one"]
      assert worker.generation == 0
    end

    test "increments again on each clear" do
      admit!("web", ["one"])
      assert {:ok, 1} = Logs.clear("web", writer: @writer)

      admit!("web", ["two"])
      assert {:ok, 2} = Logs.clear("web", writer: @writer)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert window.generation == 2
      assert window.entries == []
    end

    test "starts a generation for a process that has no rows" do
      assert {:ok, 1} = Logs.clear("never-ran", writer: @writer)

      assert {:ok, window} = Logs.newest_window("never-ran", reader: @reader)
      assert window.generation == 1
    end

    test "commits pending admissions before deleting them", %{database: database} do
      # The writer batches, so a clear arriving mid-batch must not strand a caller
      # still waiting for its cursor.
      start_ingestor!("web")

      admissions =
        for index <- 1..5 do
          Task.async(fn -> Logs.admit("web", "run-1", "line-#{index}", registry: @registry) end)
        end

      Enum.each(admissions, fn admission ->
        assert {:ok, cursor} = Task.await(admission, 2_000)
        assert is_integer(cursor)
      end)

      assert {:ok, 1} = Logs.clear("web", writer: @writer)
      assert rows(database, "SELECT COUNT(*) FROM log_records") == [[0]]
    end
  end

  describe "an active reader" do
    test "receives a reset window for a cursor from the retired generation" do
      admit!("web", ["before-one", "before-two"])

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      held = List.first(window.entries).cursor

      assert {:ok, 1} = Logs.clear("web", writer: @writer)
      admit!("web", ["after-one"])

      assert {:ok, reset} = Logs.window_after("web", held, reader: @reader)
      assert reset.reset == true
      assert reset.generation == 1
      assert Enum.map(reset.entries, & &1.message) == ["after-one"]
    end

    test "issues cursors in the new generation after a reset" do
      admit!("web", ["one"])
      assert {:ok, before} = Logs.newest_window("web", reader: @reader)
      held = List.first(before.entries).cursor

      assert {:ok, 1} = Logs.clear("web", writer: @writer)
      admit!("web", ["two"])

      assert {:ok, reset} = Logs.window_after("web", held, reader: @reader)
      fresh = List.first(reset.entries).cursor

      assert {:ok, next} = Logs.window_after("web", fresh, reader: @reader)
      assert next.reset == false
      assert next.entries == []
    end

    test "resets a general query bounded by a retired cursor" do
      admit!("web", ["one", "two"])
      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      held = List.last(window.entries).cursor

      assert {:ok, 1} = Logs.clear("web", writer: @writer)
      admit!("web", ["three"])

      assert {:ok, query} = Logs.query(reader: @reader, process: "web", after_cursor: held)
      assert query.reset == true
      assert Enum.map(query.entries, & &1.message) == ["three"]
    end
  end

  describe "the public boundary" do
    test "clears without a confirmation parameter" do
      admit!("web", ["one"])

      assert {:ok, 1} = Pretzel.clear_log("web", writer: @writer)
      assert {:ok, window} = Pretzel.log_window("web", reader: @reader)
      assert window.entries == []
    end

    test "reports an unavailable writer as a value" do
      assert {:error, error} = Logs.clear("web", writer: __MODULE__.MissingWriter)
      assert error.message =~ "unavailable"
    end
  end

  defp start_ingestor!(process_name) do
    {:ok, ingestor} =
      Logs.start_ingestor(process_name, "run-1",
        writer: @writer,
        registry: @registry,
        supervisor: @ingestor_supervisor,
        tail: __MODULE__.Tail,
        max_line_bytes: 16_384
      )

    ingestor
  end

  defp admit!(process_name, messages) do
    start_ingestor!(process_name)

    Enum.each(messages, fn message ->
      {:ok, _cursor} = Logs.admit(process_name, "run-1", message, registry: @registry)
    end)

    Logs.stop_ingestor(process_name, "run-1",
      registry: @registry,
      supervisor: @ingestor_supervisor
    )
  end

  defp rows(database, sql) do
    connection = open_database!(database)

    try do
      query!(connection, sql)
    after
      close_database(connection)
    end
  end
end
