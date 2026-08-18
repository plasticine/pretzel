defmodule Pretzel.Logs.Migrations do
  @moduledoc """
  Opens and upgrades the file-backed log database before runtime startup.

  A successful initialization returns the configured connection for the single
  log writer. The caller owns that connection and must close it when the log
  subsystem stops. A failure closes the connection and returns a `Pretzel.Error`
  with the database path and a suggested correction.
  """

  alias Exqlite.Sqlite3
  alias Pretzel.Error

  @busy_timeout_ms 5_000

  @migration_table_sql """
  CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    applied_at_utc_us INTEGER NOT NULL
  )
  """

  @migrations [
    {1,
     [
       """
       CREATE TABLE log_records (
         cursor INTEGER PRIMARY KEY AUTOINCREMENT,
         process_name TEXT NOT NULL,
         run_id TEXT NOT NULL,
         arrival_at_utc_us INTEGER NOT NULL,
         message TEXT NOT NULL,
         source TEXT NOT NULL CHECK (source IN ('managed_output', 'pretzel_diagnostic')),
         level TEXT,
         parsed_message TEXT,
         logger TEXT,
         structured_fields_json TEXT,
         truncated INTEGER NOT NULL DEFAULT 0 CHECK (truncated IN (0, 1)),
         invalid_utf8 INTEGER NOT NULL DEFAULT 0 CHECK (invalid_utf8 IN (0, 1)),
         parser_failure INTEGER NOT NULL DEFAULT 0 CHECK (parser_failure IN (0, 1)),
         preceding_gap INTEGER NOT NULL DEFAULT 0 CHECK (preceding_gap IN (0, 1))
       )
       """,
       """
       CREATE TABLE log_generations (
         process_name TEXT PRIMARY KEY,
         generation INTEGER NOT NULL DEFAULT 0 CHECK (generation >= 0)
       )
       """
     ]},
    {2,
     [
       """
       CREATE INDEX log_records_process_cursor_idx
       ON log_records (process_name, cursor)
       """,
       """
       CREATE INDEX log_records_process_arrival_cursor_idx
       ON log_records (process_name, arrival_at_utc_us, cursor)
       """,
       """
       CREATE INDEX log_records_process_run_cursor_idx
       ON log_records (process_name, run_id, cursor)
       """
     ]}
  ]

  @migration_versions Enum.map(@migrations, &elem(&1, 0))

  @typedoc "An Exqlite connection configured for Pretzel's log writer."
  @type connection :: Sqlite3.db()

  @doc """
  Opens, configures, and migrates a log database.

  Call this before starting any managed process. On success, pass the returned
  connection to the single log writer. On failure, show the returned error and
  do not start the stack.
  """
  @spec initialize(String.t()) :: {:ok, connection()} | {:error, Error.t()}
  def initialize(database) when is_binary(database) do
    case Sqlite3.open(database) do
      {:ok, connection} -> initialize_connection(connection, database)
      {:error, reason} -> initialization_error(database, "could not open: #{inspect(reason)}")
    end
  end

  defp initialize_connection(connection, database) do
    with :ok <- configure(connection),
         :ok <- migrate(connection) do
      {:ok, connection}
    else
      {:error, detail} ->
        Sqlite3.close(connection)
        initialization_error(database, detail)
    end
  end

  @doc """
  Opens a configured read-only connection for an already initialized database.

  The log subsystem keeps the reader's connection separate from the writer's. The
  read-only mode makes that separation structural rather than conventional: this
  handle cannot write, so a query can never take a write lock or begin a
  transaction the writer is waiting for.

  Fails when the database is absent or its migration history is not the ordered
  prefix this release expects, so a reader never serves rows from a schema it does
  not understand.
  """
  @spec open_reader(String.t()) :: {:ok, connection()} | {:error, Error.t()}
  def open_reader(database) when is_binary(database) do
    case Sqlite3.open(database, mode: :readonly) do
      {:ok, connection} ->
        configure_reader(connection, database)

      {:error, reason} ->
        initialization_error(database, "could not open for reading: #{inspect(reason)}")
    end
  end

  defp configure_reader(connection, database) do
    with :ok <- set_busy_timeout(connection),
         {:ok, _applied} <- applied_versions(connection) do
      {:ok, connection}
    else
      {:error, detail} ->
        Sqlite3.close(connection)
        initialization_error(database, detail)
    end
  end

  defp configure(connection) do
    with :ok <- set_busy_timeout(connection),
         :ok <- set_journal_mode(connection),
         :ok <- execute(connection, "PRAGMA synchronous = NORMAL", "set synchronous=NORMAL"),
         {:ok, 1} <- pragma_value(connection, "PRAGMA synchronous") do
      :ok
    else
      {:ok, value} -> {:error, "set synchronous=NORMAL returned #{inspect(value)}"}
      {:error, _detail} = error -> error
    end
  end

  defp set_busy_timeout(connection) do
    case Sqlite3.set_busy_timeout(connection, @busy_timeout_ms) do
      :ok -> :ok
      {:error, reason} -> {:error, "set the busy timeout: #{inspect(reason)}"}
    end
  end

  defp set_journal_mode(connection) do
    case pragma_value(connection, "PRAGMA journal_mode = WAL") do
      {:ok, "wal"} -> :ok
      {:ok, value} -> {:error, "set WAL journal mode returned #{inspect(value)}"}
      {:error, reason} -> {:error, "set WAL journal mode: #{reason}"}
    end
  end

  defp migrate(connection) do
    with :ok <- execute(connection, @migration_table_sql, "create the migration table"),
         {:ok, applied} <- applied_versions(connection) do
      Enum.reduce_while(@migrations, :ok, fn {version, statements}, :ok ->
        if MapSet.member?(applied, version) do
          {:cont, :ok}
        else
          case apply_migration(connection, version, statements) do
            :ok -> {:cont, :ok}
            {:error, _detail} = error -> {:halt, error}
          end
        end
      end)
    end
  end

  defp applied_versions(connection) do
    case query(connection, "SELECT version FROM schema_migrations ORDER BY version") do
      {:ok, rows} ->
        versions = Enum.map(rows, fn [version] -> version end)

        with :ok <- validate_migration_history(versions) do
          {:ok, MapSet.new(versions)}
        end

      {:error, reason} ->
        {:error, "read applied migrations: #{reason}"}
    end
  end

  defp validate_migration_history(versions) do
    expected_prefix = Enum.take(@migration_versions, length(versions))

    cond do
      versions == expected_prefix ->
        :ok

      future = Enum.find(versions, &(&1 > List.last(@migration_versions))) ->
        {:error, "database has migration version #{future}; open it with a newer Pretzel release"}

      true ->
        {:error,
         "database migration versions #{inspect(versions)} are not an ordered prefix of #{inspect(@migration_versions)}"}
    end
  end

  defp apply_migration(connection, version, statements) do
    case Sqlite3.execute(connection, "BEGIN IMMEDIATE") do
      :ok -> run_migration_transaction(connection, version, statements)
      {:error, reason} -> {:error, "migration #{version} could not begin: #{inspect(reason)}"}
    end
  end

  defp run_migration_transaction(connection, version, statements) do
    result =
      with :ok <- execute_migration_statements(connection, version, statements),
           :ok <- record_migration(connection, version),
           :ok <- commit_migration(connection, version) do
        :ok
      end

    case result do
      :ok ->
        :ok

      {:error, _detail} = error ->
        Sqlite3.execute(connection, "ROLLBACK")
        error
    end
  end

  defp execute_migration_statements(connection, version, statements) do
    Enum.reduce_while(statements, :ok, fn statement, :ok ->
      case Sqlite3.execute(connection, statement) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, "migration #{version} failed: #{inspect(reason)}"}}
      end
    end)
  end

  defp record_migration(connection, version) do
    applied_at = System.system_time(:microsecond)

    execute(
      connection,
      "INSERT INTO schema_migrations (version, applied_at_utc_us) VALUES (#{version}, #{applied_at})",
      "record migration #{version}"
    )
  end

  defp commit_migration(connection, version) do
    execute(connection, "COMMIT", "commit migration #{version}")
  end

  defp execute(connection, sql, operation) do
    case Sqlite3.execute(connection, sql) do
      :ok -> :ok
      {:error, reason} -> {:error, "#{operation}: #{inspect(reason)}"}
    end
  end

  defp pragma_value(connection, sql) do
    case query(connection, sql) do
      {:ok, [[value]]} -> {:ok, value}
      {:ok, rows} -> {:error, "#{sql} returned #{inspect(rows)}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp query(connection, sql) do
    case Sqlite3.prepare(connection, sql) do
      {:ok, statement} -> fetch_and_release(connection, statement)
      {:error, reason} -> {:error, "prepare #{sql}: #{inspect(reason)}"}
    end
  end

  defp fetch_and_release(connection, statement) do
    result = Sqlite3.fetch_all(connection, statement)
    release = Sqlite3.release(connection, statement)

    case {result, release} do
      {{:ok, rows}, :ok} -> {:ok, rows}
      {{:error, reason}, _release} -> {:error, "fetch rows: #{inspect(reason)}"}
      {_result, {:error, reason}} -> {:error, "release statement: #{inspect(reason)}"}
    end
  end

  defp initialization_error(database, detail) do
    correction =
      "Use a writable database path with a compatible Pretzel log schema, then retry startup."

    {:error,
     %Error{
       message: "could not initialize log database #{database}: #{detail}. #{correction}",
       path: database,
       field: :database,
       correction: correction
     }}
  end
end
