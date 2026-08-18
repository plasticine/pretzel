defmodule Pretzel.Logs.ReaderTest do
  use Pretzel.SQLiteCase, async: false

  alias Exqlite.Sqlite3
  alias Pretzel.Logs
  alias Pretzel.Logs.Cursor
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Reader
  alias Pretzel.Logs.Reader.Entry
  alias Pretzel.Logs.Reader.Window
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer
  @reader __MODULE__.Reader

  @insert_sql """
  INSERT INTO log_records (
    process_name, run_id, arrival_at_utc_us, message, source,
    level, parsed_message, logger, structured_fields_json,
    truncated, invalid_utf8, parser_failure, preceding_gap
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
  """

  describe "an empty log" do
    test "reports no records and no cursor bounds", %{database: database} do
      start_logs(database)

      assert {:ok, %Window{} = window} = Logs.newest_window("web", reader: @reader)
      assert window.process_name == "web"
      assert window.generation == 0
      assert window.entries == []
      assert window.oldest_cursor == nil
      assert window.newest_cursor == nil
      assert window.truncated == false
    end
  end

  describe "newest/3" do
    test "returns the newest records in ascending cursor order", %{database: database} do
      seed!(database, for(index <- 1..5, do: [message: "line-#{index}"]))
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader, limit: 3)
      assert messages(window) == ["line-3", "line-4", "line-5"]
      assert window.truncated == true
    end

    test "reports the bounds of the whole log, not of the page", %{database: database} do
      seed!(database, for(index <- 1..5, do: [message: "line-#{index}"]))
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader, limit: 2)
      assert {:ok, full} = Logs.newest_window("web", reader: @reader)

      assert window.oldest_cursor == List.first(full.entries).cursor
      assert window.newest_cursor == List.last(full.entries).cursor
    end

    test "isolates one process from another", %{database: database} do
      seed!(database, [
        [process_name: "web", message: "web-1"],
        [process_name: "worker", message: "worker-1"],
        [process_name: "web", message: "web-2"]
      ])

      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert messages(window) == ["web-1", "web-2"]
    end
  end

  describe "paging" do
    setup %{database: database} do
      seed!(database, for(index <- 1..10, do: [message: "line-#{index}"]))
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      %{window: window}
    end

    test "pages forward from a cursor", %{window: window} do
      third = Enum.at(window.entries, 2)

      assert {:ok, next} = Logs.window_after("web", third.cursor, reader: @reader, limit: 3)
      assert messages(next) == ["line-4", "line-5", "line-6"]
      assert next.truncated == true
    end

    test "pages backward from a cursor", %{window: window} do
      eighth = Enum.at(window.entries, 7)

      assert {:ok, previous} = Logs.window_before("web", eighth.cursor, reader: @reader, limit: 3)
      assert messages(previous) == ["line-5", "line-6", "line-7"]
      assert previous.truncated == true
    end

    test "returns nothing after the newest cursor", %{window: window} do
      assert {:ok, next} = Logs.window_after("web", window.newest_cursor, reader: @reader)
      assert next.entries == []
      assert next.truncated == false
    end

    test "returns nothing before the oldest cursor", %{window: window} do
      assert {:ok, previous} = Logs.window_before("web", window.oldest_cursor, reader: @reader)
      assert previous.entries == []
      assert previous.truncated == false
    end

    test "reports no truncation when a page reaches the end", %{window: window} do
      seventh = Enum.at(window.entries, 6)

      assert {:ok, next} = Logs.window_after("web", seventh.cursor, reader: @reader, limit: 3)
      assert messages(next) == ["line-8", "line-9", "line-10"]
      assert next.truncated == false
    end

    test "pages past deleted records", %{database: database, window: window} do
      fifth = Enum.at(window.entries, 4)
      delete!(database, "DELETE FROM log_records WHERE cursor <= #{position(fifth.cursor)}")

      assert {:ok, next} = Logs.window_after("web", fifth.cursor, reader: @reader)
      assert messages(next) == ["line-6", "line-7", "line-8", "line-9", "line-10"]
    end
  end

  describe "page limits" do
    test "stops at the record limit", %{database: database} do
      seed!(database, for(index <- 1..250, do: [message: "line-#{index}"]))
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert length(window.entries) == Reader.page_records()
      assert window.truncated == true
    end

    test "clamps a larger requested limit to the page maximum", %{database: database} do
      seed!(database, for(index <- 1..250, do: [message: "line-#{index}"]))
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader, limit: 5_000)
      assert length(window.entries) == Reader.page_records()
    end

    test "stops at the byte limit before the record limit", %{database: database} do
      seed!(database, for(_index <- 1..10, do: [message: String.duplicate("x", 40_000)]))
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)

      assert length(window.entries) < 10
      assert window.truncated == true
      assert page_bytes(window) <= Reader.page_bytes()
    end

    test "always returns one record even when it alone exceeds the byte limit", %{
      database: database
    } do
      seed!(database, [[message: String.duplicate("x", Reader.page_bytes() * 2)]])
      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert length(window.entries) == 1
      assert window.truncated == false
    end

    test "the largest legal record fits inside the page byte limit", %{database: database} do
      # `max_line_bytes` caps a message at 64 KiB, and both the parsed message and
      # the structured fields derive from that same bounded message.
      largest = String.duplicate("x", 65_536)

      seed!(database, [
        [
          message: largest,
          parsed_message: largest,
          structured_fields_json: largest,
          level: "error",
          logger: "a-very-long-logger-name"
        ]
      ])

      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert [%Entry{}] = window.entries
      assert page_bytes(window) <= Reader.page_bytes()
      assert window.truncated == false
    end
  end

  describe "opaque cursors" do
    setup %{database: database} do
      seed!(database, for(index <- 1..3, do: [message: "line-#{index}"]))
      start_logs(database)
      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      %{window: window}
    end

    test "a cursor is an opaque token rather than a row number", %{window: window} do
      cursor = List.first(window.entries).cursor

      assert is_binary(cursor)
      refute String.contains?(cursor, "1")
      assert {:error, error} = Logs.window_after("web", cursor <> "tampered", reader: @reader)
      assert error.message =~ "not a cursor this reader issued"
    end

    test "rejects a cursor that is not a token at all", %{} do
      assert {:error, error} = Logs.window_after("web", "1", reader: @reader)
      assert error.field == :cursor
    end

    test "resets a cursor from a retired generation instead of failing", %{
      database: database,
      window: window
    } do
      cursor = List.first(window.entries).cursor

      delete!(
        database,
        "INSERT INTO log_generations (process_name, generation) VALUES ('web', 1)"
      )

      assert {:ok, reset} = Logs.window_after("web", cursor, reader: @reader)
      assert reset.reset == true
      assert reset.generation == 1
      assert messages(reset) == ["line-1", "line-2", "line-3"]
    end

    test "reports no reset while the generation still matches", %{window: window} do
      assert {:ok, next} = Logs.window_after("web", window.oldest_cursor, reader: @reader)
      assert next.reset == false
    end

    test "issues cursors carrying the current generation", %{database: database} do
      delete!(
        database,
        "INSERT INTO log_generations (process_name, generation) VALUES ('web', 7)"
      )

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert window.generation == 7
      assert {:ok, 7, _position} = Cursor.decode(List.first(window.entries).cursor)

      assert {:ok, _next} =
               Logs.window_after("web", List.first(window.entries).cursor, reader: @reader)
    end
  end

  describe "query/1" do
    @describetag :filters

    setup %{database: database} do
      seed!(database, [
        [process_name: "web", run_id: "run-1", message: "a", level: "debug"],
        [process_name: "web", run_id: "run-1", message: "b", level: "error"],
        [process_name: "web", run_id: "run-2", message: "c", level: "info"],
        [process_name: "worker", run_id: "run-1", message: "d", level: "fatal"],
        [process_name: "web", run_id: "run-1", message: "e", level: nil]
      ])

      start_logs(database)
      :ok
    end

    test "spans every process when no process is given" do
      assert {:ok, window} = Logs.query(reader: @reader)
      assert Enum.sort(messages(window)) == ["a", "b", "c", "d", "e"]
      assert window.process_name == nil
      assert window.generation == nil
    end

    test "filters by process" do
      assert {:ok, window} = Logs.query(reader: @reader, process: "worker")
      assert messages(window) == ["d"]
    end

    test "filters by run" do
      assert {:ok, window} = Logs.query(reader: @reader, process: "web", run_id: "run-2")
      assert messages(window) == ["c"]
    end

    test "filters by minimum level" do
      assert {:ok, window} = Logs.query(reader: @reader, min_level: "info")
      assert Enum.sort(messages(window)) == ["b", "c", "d"]
    end

    test "excludes a record with no parsed level from a minimum-level filter" do
      assert {:ok, window} = Logs.query(reader: @reader, min_level: "trace")
      refute "e" in messages(window)
    end

    test "returns nothing for a level it does not recognize" do
      assert {:ok, window} = Logs.query(reader: @reader, min_level: "loud")
      assert window.entries == []
    end

    test "filters by relative time range", %{database: database} do
      delete!(database, "UPDATE log_records SET arrival_at_utc_us = 0 WHERE message = 'a'")

      assert {:ok, window} = Logs.query(reader: @reader, within_ms: 60_000)
      refute "a" in messages(window)
      assert "b" in messages(window)
    end

    test "narrows a page with cursor bounds" do
      assert {:ok, all} = Logs.query(reader: @reader, process: "web")
      first = List.first(all.entries)

      assert {:ok, window} =
               Logs.query(reader: @reader, process: "web", after_cursor: first.cursor)

      refute first.message in messages(window)
    end
  end

  describe "the public boundary" do
    test "returns plain terms with no adapter values", %{database: database} do
      seed!(database, [
        [
          message: "line",
          level: "warn",
          parsed_message: "line",
          logger: "app",
          structured_fields_json: ~s({"a":1}),
          truncated: 1,
          invalid_utf8: 1,
          parser_failure: 1,
          preceding_gap: 1
        ]
      ])

      start_logs(database)

      assert {:ok, window} = Logs.newest_window("web", reader: @reader)
      assert [%Entry{} = entry] = window.entries

      assert entry.process_name == "web"
      assert entry.source == :managed_output
      assert entry.level == "warn"
      assert entry.structured_fields_json == ~s({"a":1})
      assert entry.truncated == true
      assert entry.invalid_utf8 == true
      assert entry.parser_failure == true
      assert entry.preceding_gap == true
      assert is_binary(entry.cursor)
      assert is_integer(entry.arrival_at_utc_us)
    end

    test "reports an unavailable reader as a value rather than an exit" do
      assert {:error, error} = Logs.newest_window("web", reader: __MODULE__.MissingReader)
      assert error.message =~ "unavailable"
    end
  end

  defp start_logs(database) do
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

    @reader
  end

  # Seeding through a migrated write connection before the subsystem starts keeps
  # record sizes exact, which the page-limit cases depend on.
  defp seed!(database, records) do
    {:ok, connection} = Migrations.initialize(database)

    try do
      :ok = Sqlite3.execute(connection, "BEGIN IMMEDIATE")
      {:ok, statement} = Sqlite3.prepare(connection, @insert_sql)

      Enum.each(records, fn record ->
        :ok = Sqlite3.bind(statement, row(record))
        :done = Sqlite3.step(connection, statement)
      end)

      :ok = Sqlite3.release(connection, statement)
      :ok = Sqlite3.execute(connection, "COMMIT")
    after
      :ok = Sqlite3.close(connection)
    end
  end

  defp row(record) do
    [
      Keyword.get(record, :process_name, "web"),
      Keyword.get(record, :run_id, "run-1"),
      Keyword.get(record, :arrival_at_utc_us, System.system_time(:microsecond)),
      Keyword.fetch!(record, :message),
      Keyword.get(record, :source, "managed_output"),
      Keyword.get(record, :level),
      Keyword.get(record, :parsed_message),
      Keyword.get(record, :logger),
      Keyword.get(record, :structured_fields_json),
      Keyword.get(record, :truncated, 0),
      Keyword.get(record, :invalid_utf8, 0),
      Keyword.get(record, :parser_failure, 0),
      Keyword.get(record, :preceding_gap, 0)
    ]
  end

  defp delete!(database, sql) do
    connection = open_database!(database)

    try do
      execute!(connection, sql)
    after
      close_database(connection)
    end
  end

  defp messages(%Window{entries: entries}), do: Enum.map(entries, & &1.message)

  defp page_bytes(%Window{entries: entries}) do
    Enum.reduce(entries, 0, fn entry, total ->
      total + byte_size(entry.process_name) + byte_size(entry.run_id) +
        byte_size(entry.message) + text_bytes(entry.level) + text_bytes(entry.parsed_message) +
        text_bytes(entry.logger) + text_bytes(entry.structured_fields_json)
    end)
  end

  defp text_bytes(nil), do: 0
  defp text_bytes(text), do: byte_size(text)

  defp position(cursor) do
    {:ok, _generation, position} = Cursor.decode(cursor)
    position
  end
end
