defmodule Pretzel.Logs.Supervisor do
  @moduledoc """
  Isolates durable log processes from managed runtime processes.

  Every instance owns a `Pretzel.Logs.Ingestion` domain holding a unique-key
  ingestor registry and dynamic supervisor. A configured instance also runs
  migrations, hands the configured write connection to one writer, and starts one
  reader that opens its own read-only connection. The root application starts the
  infrastructure without a database before later runtime wiring installs the
  configured log subtree.

  The strategy is `:one_for_one` so the children fail independently: a writer
  crash leaves live ingestors registered and admitting into the restarted writer,
  a reader crash leaves admission untouched, and an ingestion rebuild leaves the
  writer's batch alone.
  """

  use Supervisor

  alias Pretzel.Error
  alias Pretzel.Logs.EmergencyTail
  alias Pretzel.Logs.Ingestion
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Reader
  alias Pretzel.Logs.Retention
  alias Pretzel.Logs.Writer

  @registry Pretzel.Logs.Registry
  @ingestor_supervisor Pretzel.Logs.IngestorSupervisor

  @doc false
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    # The tail starts before the writer and outlives its restarts, so records
    # retained during a failure survive the child that failed.
    infrastructure = [
      {EmergencyTail, emergency_tail_opts(opts)},
      {Ingestion, ingestion_opts(opts)}
    ]

    case Keyword.fetch(opts, :database) do
      {:ok, database} -> init_writer(database, opts, infrastructure)
      :error -> Supervisor.init(infrastructure, strategy: :one_for_one)
    end
  end

  defp ingestion_opts(opts) do
    Keyword.merge(
      [
        registry_name: Keyword.get(opts, :registry_name, @registry),
        ingestor_supervisor_name:
          Keyword.get(opts, :ingestor_supervisor_name, @ingestor_supervisor)
      ],
      Keyword.take(opts, [:max_ingestors])
    )
  end

  defp emergency_tail_opts(opts) do
    Keyword.merge(
      [
        name: Keyword.get(opts, :tail_name, EmergencyTail),
        writer: Keyword.get(opts, :writer_name, Writer)
      ],
      Keyword.take(opts, [:max_records, :max_bytes, :retry_interval_ms])
    )
  end

  defp retention_opts(opts, writer_name) do
    Keyword.merge(
      [writer: writer_name, name: Keyword.get(opts, :retention_name, Retention)],
      Keyword.take(opts, [:time_retention_ms, :line_retention, :chunk, :interval_ms, :clock])
    )
  end

  defp init_writer(database, opts, infrastructure) do
    case Migrations.initialize(database) do
      {:ok, connection} ->
        writer_name = Keyword.get(opts, :writer_name, Writer)
        reader_name = Keyword.get(opts, :reader_name, Reader)

        children =
          infrastructure ++
            [
              {Writer, database: database, connection: connection, name: writer_name},
              {Reader, database: database, name: reader_name},
              {Retention, retention_opts(opts, writer_name)}
            ]

        Supervisor.init(children, strategy: :one_for_one)

      {:error, %Error{} = error} ->
        {:stop, error}
    end
  end
end
