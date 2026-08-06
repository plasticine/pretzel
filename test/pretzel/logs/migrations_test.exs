defmodule Pretzel.Logs.MigrationsTest do
  use Pretzel.SQLiteCase, async: true

  alias Exqlite.Sqlite3
  alias Pretzel.Error
  alias Pretzel.Logs.Migrations

  @log_record_columns [
    "cursor",
    "process_name",
    "run_id",
    "arrival_at_utc_us",
    "message",
    "source",
    "level",
    "parsed_message",
    "logger",
    "structured_fields_json",
    "truncated",
    "invalid_utf8",
    "parser_failure",
    "preceding_gap"
  ]

  test "applies ordered schema migrations and configures the connection", %{database: database} do
    assert {:ok, connection} = Migrations.initialize(database)
    on_exit(fn -> close_database(connection) end)

    assert query!(connection, "SELECT version FROM schema_migrations ORDER BY version") == [
             [1],
             [2]
           ]

    assert query!(connection, "PRAGMA journal_mode") == [["wal"]]
    assert query!(connection, "PRAGMA synchronous") == [[1]]

    columns =
      connection
      |> query!("PRAGMA table_info(log_records)")
      |> Enum.map(fn [_position, name, _type, _required, _default, _primary_key] -> name end)

    assert columns == @log_record_columns

    assert query!(connection, "PRAGMA table_info(log_generations)")
           |> Enum.map(fn [_position, name, _type, _required, _default, _primary_key] -> name end) ==
             ["process_name", "generation"]
  end

  test "waits for a held write lock instead of failing immediately", %{database: database} do
    assert {:ok, first} = Migrations.initialize(database)
    assert {:ok, second} = Migrations.initialize(database)

    on_exit(fn -> close_database(second) end)
    on_exit(fn -> close_database(first) end)

    execute!(first, "BEGIN IMMEDIATE")

    test_process = self()

    write =
      Task.async(fn ->
        send(test_process, :write_started)

        Sqlite3.execute(
          second,
          "INSERT INTO log_generations (process_name, generation) VALUES ('web', 0)"
        )
      end)

    assert_receive :write_started
    assert Task.yield(write, 100) == nil
    execute!(first, "ROLLBACK")

    assert :ok = Task.await(write, 1_000)
  end

  test "reopening an initialized database preserves schema and data", %{database: database} do
    assert {:ok, first} = Migrations.initialize(database)

    execute!(
      first,
      """
      INSERT INTO log_records (
        process_name,
        run_id,
        arrival_at_utc_us,
        message,
        source
      ) VALUES ('web', 'run-1', 123, 'ready', 'managed_output')
      """
    )

    execute!(
      first,
      "INSERT INTO log_generations (process_name, generation) VALUES ('web', 3)"
    )

    close_database(first)

    assert {:ok, reopened} = Migrations.initialize(database)
    on_exit(fn -> close_database(reopened) end)

    assert query!(reopened, "SELECT process_name, message FROM log_records") == [
             ["web", "ready"]
           ]

    assert query!(reopened, "SELECT process_name, generation FROM log_generations") == [
             ["web", 3]
           ]

    assert query!(reopened, "SELECT version FROM schema_migrations ORDER BY version") == [
             [1],
             [2]
           ]
  end

  test "rolls back a failed migration without recording its version", %{database: database} do
    assert {:ok, connection} = Migrations.initialize(database)

    execute!(connection, "DROP INDEX log_records_process_cursor_idx")
    execute!(connection, "DROP INDEX log_records_process_arrival_cursor_idx")
    execute!(connection, "DROP INDEX log_records_process_run_cursor_idx")
    execute!(connection, "DELETE FROM schema_migrations WHERE version = 2")
    execute!(connection, "CREATE TABLE log_records_process_arrival_cursor_idx (id INTEGER)")

    close_database(connection)

    assert {:error, %Error{} = error} = Migrations.initialize(database)
    assert error.path == database
    assert error.message =~ "migration 2"
    assert error.correction =~ "writable"

    reopened = open_database!(database)
    on_exit(fn -> close_database(reopened) end)

    assert query!(reopened, "SELECT version FROM schema_migrations ORDER BY version") == [[1]]

    assert query!(
             reopened,
             """
             SELECT name
             FROM sqlite_schema
             WHERE type = 'index' AND name = 'log_records_process_cursor_idx'
             """
           ) == []
  end

  test "rejects an unversioned table that omits required log fields", %{database: database} do
    connection = open_database!(database)

    execute!(
      connection,
      """
      CREATE TABLE log_records (
        cursor INTEGER PRIMARY KEY,
        process_name TEXT NOT NULL,
        run_id TEXT NOT NULL,
        arrival_at_utc_us INTEGER NOT NULL
      )
      """
    )

    close_database(connection)

    assert {:error, %Error{} = error} = Migrations.initialize(database)
    assert error.path == database
    assert error.message =~ "migration 1"
  end

  test "rejects a database created by a newer migration version", %{database: database} do
    connection = open_database!(database)

    execute!(
      connection,
      "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, applied_at_utc_us INTEGER NOT NULL)"
    )

    execute!(connection, "INSERT INTO schema_migrations VALUES (999, 1)")
    close_database(connection)

    assert {:error, %Error{} = error} = Migrations.initialize(database)
    assert error.path == database
    assert error.message =~ "migration version 999"
    assert error.message =~ "newer Pretzel release"
  end

  test "rejects a migration history that skips an earlier version", %{database: database} do
    connection = open_database!(database)

    execute!(
      connection,
      "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, applied_at_utc_us INTEGER NOT NULL)"
    )

    execute!(connection, "INSERT INTO schema_migrations VALUES (2, 1)")
    close_database(connection)

    assert {:error, %Error{} = error} = Migrations.initialize(database)
    assert error.path == database
    assert error.message =~ "ordered prefix"
  end

  test "returns an actionable error when the database cannot be opened", %{database: database} do
    File.mkdir_p!(database)

    assert {:error, %Error{} = error} = Migrations.initialize(database)
    assert error.path == database
    assert error.message =~ database
    assert error.message =~ "could not open"
    assert error.correction =~ "writable"
  end
end
