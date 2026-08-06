defmodule Pretzel.Logs.Supervisor do
  @moduledoc """
  Isolates durable log processes from managed runtime processes.

  Start a configured instance with `:database` after configuration selects the
  stack's log database. This supervisor runs migrations, hands the configured
  connection to one writer, and rebuilds that writer after a child failure. The
  root application starts an empty instance so the log failure domain exists
  before later runtime wiring installs a database-backed instance.
  """

  use Supervisor

  alias Pretzel.Error
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Writer

  @doc false
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    case Keyword.fetch(opts, :database) do
      {:ok, database} -> init_writer(database, opts)
      :error -> Supervisor.init([], strategy: :one_for_one)
    end
  end

  defp init_writer(database, opts) do
    case Migrations.initialize(database) do
      {:ok, connection} ->
        writer_name = Keyword.get(opts, :writer_name, Writer)

        children = [
          {Writer, database: database, connection: connection, name: writer_name}
        ]

        Supervisor.init(children, strategy: :one_for_one)

      {:error, %Error{} = error} ->
        {:stop, error}
    end
  end
end
