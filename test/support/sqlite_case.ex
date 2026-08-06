defmodule Pretzel.SQLiteCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      import Pretzel.SQLiteCase
    end
  end

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-sqlite-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    %{database: Path.join(directory, "logs.sqlite3")}
  end

  def open_database!(database) do
    case Exqlite.Sqlite3.open(database) do
      {:ok, connection} -> connection
      {:error, reason} -> raise "could not open test database: #{inspect(reason)}"
    end
  end

  def close_database(connection) do
    :ok = Exqlite.Sqlite3.close(connection)
  end

  def execute!(connection, sql) do
    case Exqlite.Sqlite3.execute(connection, sql) do
      :ok -> :ok
      {:error, reason} -> raise "could not execute test SQL: #{inspect(reason)}"
    end
  end

  def query!(connection, sql) do
    case Exqlite.Sqlite3.prepare(connection, sql) do
      {:ok, statement} ->
        try do
          case Exqlite.Sqlite3.fetch_all(connection, statement) do
            {:ok, rows} -> rows
            {:error, reason} -> raise "could not fetch test rows: #{inspect(reason)}"
          end
        after
          :ok = Exqlite.Sqlite3.release(connection, statement)
        end

      {:error, reason} ->
        raise "could not prepare test SQL: #{inspect(reason)}"
    end
  end
end
