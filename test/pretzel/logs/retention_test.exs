defmodule Pretzel.Logs.RetentionTest do
  use Pretzel.SQLiteCase, async: false

  alias Exqlite.Sqlite3
  alias Pretzel.Logs
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Retention
  alias Pretzel.Logs.Supervisor, as: LogsSupervisor

  @registry __MODULE__.Registry
  @ingestor_supervisor __MODULE__.IngestorSupervisor
  @writer __MODULE__.Writer
  @reader __MODULE__.Reader
  @retention __MODULE__.Retention

  @day_us 86_400_000_000

  @insert_sql """
  INSERT INTO log_records (
    process_name, run_id, arrival_at_utc_us, message, source
  ) VALUES (?1, ?2, ?3, ?4, 'managed_output')
  """

  describe "eligibility" do
    test "removes rows past the time limit", %{database: database} do
      now = System.system_time(:microsecond)

      seed!(database, [
        {"web", now - 8 * @day_us, "old"},
        {"web", now - 6 * @day_us, "recent"},
        {"web", now, "new"}
      ])

      start_logs(database, time_retention_ms: 7 * 86_400_000, line_retention: nil)

      assert {:ok, 1} = Retention.sweep(@retention)
      assert messages(database) == ["recent", "new"]
    end

    test "removes rows past the count limit", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..10, do: {"web", now, "line-#{index}"}))

      start_logs(database, time_retention_ms: nil, line_retention: 4)

      assert {:ok, 6} = Retention.sweep(@retention)
      assert messages(database) == ["line-7", "line-8", "line-9", "line-10"]
    end

    test "applies the count limit to each process separately", %{database: database} do
      now = System.system_time(:microsecond)

      seed!(
        database,
        for(index <- 1..5, do: {"web", now, "web-#{index}"}) ++
          for(index <- 1..5, do: {"worker", now, "worker-#{index}"})
      )

      start_logs(database, time_retention_ms: nil, line_retention: 2)

      assert {:ok, 6} = Retention.sweep(@retention)

      assert messages(database) == [
               "web-4",
               "web-5",
               "worker-4",
               "worker-5"
             ]
    end

    test "leaves a short history alone", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..3, do: {"web", now, "line-#{index}"}))

      start_logs(database, time_retention_ms: nil, line_retention: 10)

      assert {:ok, 0} = Retention.sweep(@retention)
      assert length(messages(database)) == 3
    end

    test "either limit alone makes a row removable", %{database: database} do
      now = System.system_time(:microsecond)

      seed!(
        database,
        [{"web", now - 8 * @day_us, "old"}] ++
          for(index <- 1..5, do: {"web", now, "line-#{index}"})
      )

      start_logs(database, time_retention_ms: 7 * 86_400_000, line_retention: 3)

      assert {:ok, 3} = Retention.sweep(@retention)
      assert messages(database) == ["line-3", "line-4", "line-5"]
    end
  end

  describe "a retention pass" do
    test "deletes in bounded chunks", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..25, do: {"web", now - 8 * @day_us, "line-#{index}"}))

      start_logs(database, time_retention_ms: 7 * 86_400_000, line_retention: nil, chunk: 10)

      # One chunk deletes its budget and no more.
      assert {:ok, 10} = Pretzel.Logs.Writer.prune(@writer, before_us: now, chunk: 10)
      assert length(messages(database)) == 15

      # The worker repeats chunks until it catches up.
      assert {:ok, 15} = Retention.sweep(@retention)
      assert messages(database) == []
    end

    test "preserves the log generation and moves only the oldest cursor", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..10, do: {"web", now, "line-#{index}"}))

      start_logs(database, time_retention_ms: nil, line_retention: 4)

      assert {:ok, before} = Logs.newest_window("web", reader: @reader)
      assert before.generation == 0
      newest_before = before.newest_cursor

      assert {:ok, 6} = Retention.sweep(@retention)

      assert {:ok, after_pass} = Logs.newest_window("web", reader: @reader)
      assert after_pass.generation == 0
      assert after_pass.newest_cursor == newest_before
      assert after_pass.oldest_cursor != before.oldest_cursor
    end

    test "leaves a cursor issued before the pass usable", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..10, do: {"web", now, "line-#{index}"}))

      start_logs(database, time_retention_ms: nil, line_retention: 4)

      assert {:ok, before} = Logs.newest_window("web", reader: @reader)
      held = Enum.at(before.entries, 6).cursor

      assert {:ok, 6} = Retention.sweep(@retention)

      assert {:ok, next} = Logs.window_after("web", held, reader: @reader)
      assert next.reset == false
      assert Enum.map(next.entries, & &1.message) == ["line-8", "line-9", "line-10"]
    end

    test "never reclaims file space with a foreground vacuum", %{database: database} do
      now = System.system_time(:microsecond)

      seed!(
        database,
        for(
          index <- 1..400,
          do: {"web", now - 8 * @day_us, String.duplicate("x", 2_000) <> "#{index}"}
        )
      )

      start_logs(database, time_retention_ms: 7 * 86_400_000, line_retention: nil)

      assert {:ok, 400} = Retention.sweep(@retention)

      # A VACUUM would return the emptied pages to the filesystem and leave no
      # free list. Retention keeps them for reuse instead.
      assert pragma(database, "PRAGMA freelist_count") > 0
    end
  end

  describe "responsiveness" do
    @tag :lifecycle_responsiveness
    test "admissions stay responsive during a large pass", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..2_000, do: {"web", now - 8 * @day_us, "old-#{index}"}))

      start_logs(database,
        time_retention_ms: 7 * 86_400_000,
        line_retention: nil,
        chunk: 50,
        interval_ms: 60_000
      )

      start_ingestor!("live")

      sweep = Task.async(fn -> Retention.sweep(@retention) end)

      # Every admission must complete while retention is still deleting. A pass
      # held in one transaction would block these until it finished.
      latencies =
        for index <- 1..20 do
          {microseconds, result} =
            :timer.tc(fn -> Logs.admit("live", "run-1", "live-#{index}", registry: @registry) end)

          assert {:ok, _cursor} = result
          microseconds
        end

      assert {:ok, deleted} = Task.await(sweep, 30_000)
      assert deleted >= 2_000

      assert Enum.max(latencies) < 1_000_000

      assert {:ok, window} = Logs.newest_window("live", reader: @reader)
      assert length(window.entries) == 20
    end

    @tag :lifecycle_responsiveness
    test "a query stays responsive during a large pass", %{database: database} do
      now = System.system_time(:microsecond)
      seed!(database, for(index <- 1..2_000, do: {"web", now - 8 * @day_us, "old-#{index}"}))

      start_logs(database,
        time_retention_ms: 7 * 86_400_000,
        line_retention: nil,
        chunk: 50,
        interval_ms: 60_000
      )

      sweep = Task.async(fn -> Retention.sweep(@retention) end)

      for _attempt <- 1..10 do
        assert {:ok, _window} = Logs.newest_window("web", reader: @reader, limit: 5)
      end

      assert {:ok, _deleted} = Task.await(sweep, 30_000)
    end
  end

  describe "an unavailable writer" do
    test "reports a value rather than exiting the worker", %{database: database} do
      start_logs(database, time_retention_ms: nil, line_retention: nil)

      retention =
        start_supervised!(
          {Retention, name: nil, writer: __MODULE__.MissingWriter, interval_ms: 60_000, chunk: 10}
        )

      assert {:error, error} = Retention.sweep(retention)
      assert error.message =~ "unavailable"
      assert Process.alive?(retention)
    end
  end

  defp start_logs(database, opts) do
    start_supervised!(
      {LogsSupervisor,
       Keyword.merge(
         [
           name: nil,
           database: database,
           writer_name: @writer,
           reader_name: @reader,
           retention_name: @retention,
           tail_name: __MODULE__.Tail,
           registry_name: @registry,
           ingestor_supervisor_name: @ingestor_supervisor,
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

  defp seed!(database, records) do
    {:ok, connection} = Migrations.initialize(database)

    try do
      :ok = Sqlite3.execute(connection, "BEGIN IMMEDIATE")
      {:ok, statement} = Sqlite3.prepare(connection, @insert_sql)

      Enum.each(records, fn {process_name, arrival, message} ->
        :ok = Sqlite3.bind(statement, [process_name, "run-1", arrival, message])
        :done = Sqlite3.step(connection, statement)
      end)

      :ok = Sqlite3.release(connection, statement)
      :ok = Sqlite3.execute(connection, "COMMIT")
    after
      :ok = Sqlite3.close(connection)
    end
  end

  defp messages(database) do
    connection = open_database!(database)

    try do
      connection
      |> query!("SELECT message FROM log_records ORDER BY cursor")
      |> Enum.map(fn [message] -> message end)
    after
      close_database(connection)
    end
  end

  defp pragma(database, sql) do
    connection = open_database!(database)

    try do
      [[value]] = query!(connection, sql)
      value
    after
      close_database(connection)
    end
  end
end
