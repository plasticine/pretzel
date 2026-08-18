defmodule Pretzel.Logs.Writer do
  @moduledoc """
  Serializes durable log writes through one SQLite connection.

  Admissions are synchronous: callers receive a cursor only after their complete
  batch commits. The writer flushes at 100 records or after 100 milliseconds,
  whichever happens first. A failed batch is rolled back, reported to every
  admitted caller, and stops the writer so its supervisor can restart it.
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Pretzel.Error
  alias Pretzel.Logs.Telemetry

  defmodule Record do
    @moduledoc """
    Contains one normalized log record ready for durable storage.

    Ingestors construct records only after bounding and sanitizing process output.
    Optional structured fields stay `nil`; SQLite flags are represented as
    booleans at this boundary.
    """

    @enforce_keys [:process_name, :run_id, :arrival_at_utc_us, :message, :source]
    defstruct process_name: nil,
              run_id: nil,
              arrival_at_utc_us: nil,
              message: nil,
              source: nil,
              level: nil,
              parsed_message: nil,
              logger: nil,
              structured_fields_json: nil,
              truncated: false,
              invalid_utf8: false,
              parser_failure: false,
              preceding_gap: false

    @type source :: :managed_output | :pretzel_diagnostic

    @type t :: %__MODULE__{
            process_name: String.t(),
            run_id: String.t() | integer(),
            arrival_at_utc_us: integer(),
            message: String.t(),
            source: source(),
            level: String.t() | nil,
            parsed_message: String.t() | nil,
            logger: String.t() | nil,
            structured_fields_json: String.t() | nil,
            truncated: boolean(),
            invalid_utf8: boolean(),
            parser_failure: boolean(),
            preceding_gap: boolean()
          }
  end

  @batch_size 100
  @flush_interval_ms 100
  @sqlite_integer_min -9_223_372_036_854_775_808
  @sqlite_integer_max 9_223_372_036_854_775_807

  @insert_sql """
  INSERT INTO log_records (
    process_name,
    run_id,
    arrival_at_utc_us,
    message,
    source,
    level,
    parsed_message,
    logger,
    structured_fields_json,
    truncated,
    invalid_utf8,
    parser_failure,
    preceding_gap
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
  """

  @bump_generation_sql """
  INSERT INTO log_generations (process_name, generation) VALUES (?1, 1)
  ON CONFLICT (process_name) DO UPDATE SET generation = generation + 1
  """

  @generation_sql "SELECT generation FROM log_generations WHERE process_name = ?1"

  @processes_sql "SELECT DISTINCT process_name FROM log_records"

  @delete_expired_sql """
  DELETE FROM log_records WHERE cursor IN (
    SELECT cursor FROM log_records
    WHERE arrival_at_utc_us < ?1
    ORDER BY cursor ASC
    LIMIT ?2
  )
  """

  # The subquery names the newest cursor still inside the count limit. A process
  # holding no more than the limit yields NULL, and `cursor <= NULL` matches
  # nothing, so a short history is left alone without a separate branch.
  @delete_excess_sql """
  DELETE FROM log_records WHERE cursor IN (
    SELECT cursor FROM log_records
    WHERE process_name = ?1
      AND cursor <= (
        SELECT cursor FROM log_records
        WHERE process_name = ?1
        ORDER BY cursor DESC
        LIMIT 1 OFFSET ?2
      )
    ORDER BY cursor ASC
    LIMIT ?3
  )
  """

  @doc """
  Starts the single writer for an initialized `:connection` and its `:database` path.

  `Pretzel.Logs.Supervisor` is the supported owner. It passes the connection
  after migrations complete and retains it across writer child restarts.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)

    if name do
      GenServer.start_link(__MODULE__, init_opts, name: name)
    else
      GenServer.start_link(__MODULE__, init_opts)
    end
  end

  @doc """
  Admits one normalized record and returns its committed SQLite cursor.

  The call waits for the record's whole batch. A failed batch returns the same
  actionable error to every caller admitted to that transaction.
  """
  @spec admit(GenServer.server(), Record.t()) :: {:ok, pos_integer()} | {:error, Error.t()}
  def admit(writer, %Record{} = record) do
    with :ok <- validate_record(record) do
      try do
        GenServer.call(writer, {:admit, record}, :infinity)
      catch
        :exit, _reason -> {:error, unavailable_error()}
      end
    end
  end

  @impl true
  def init(opts) do
    connection = Keyword.fetch!(opts, :connection)
    database = Keyword.fetch!(opts, :database)

    case recover_connection(connection) do
      :ok -> prepare_writer(connection, database)
      {:error, reason} -> {:stop, writer_error(database, reason)}
    end
  end

  @doc """
  Deletes one process history and increments its log generation atomically.

  Returns the new generation. A pending batch commits first, so a clear never
  races admissions that were accepted before it was requested; those records are
  committed, then deleted with the rest of the generation.

  Confirmation belongs to the CLI, not to this call.
  """
  @spec clear(GenServer.server(), String.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def clear(writer, process_name) when is_binary(process_name) do
    GenServer.call(writer, {:clear, process_name}, :infinity)
  catch
    :exit, _reason -> {:error, unavailable_error()}
  end

  @doc """
  Deletes at most `:chunk` retention-eligible rows and returns how many went.

  A row is eligible once it passes `:before_us` or once its process holds more
  than `:line_retention` rows. Both limits apply, and either alone makes a row
  removable.

  One call is deliberately small. The caller repeats it until a pass returns fewer
  than `:chunk`, which keeps every delete short enough that queued admissions
  interleave between chunks rather than waiting behind one long transaction.

  Never reclaims file space: no caller runs a foreground `VACUUM`.
  """
  @spec prune(GenServer.server(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def prune(writer, opts) do
    GenServer.call(writer, {:prune, opts}, :infinity)
  catch
    :exit, _reason -> {:error, unavailable_error()}
  end

  @doc """
  Commits retained emergency records in their original sequence.

  Runs before the writer accepts anything new, so recovery restores the order the
  records arrived in rather than interleaving them with live output. A record
  already carrying `preceding_gap` keeps it, which is how declared loss survives
  into durable history.
  """
  @spec replay(GenServer.server(), [Record.t()]) :: :ok | {:error, Error.t()}
  def replay(writer, records) when is_list(records) do
    GenServer.call(writer, {:replay, records}, :infinity)
  catch
    :exit, _reason -> {:error, unavailable_error()}
  end

  @impl true
  def handle_call({:admit, record}, from, state) do
    state = enqueue(state, record, from)

    if state.batch_count == @batch_size do
      flush(state)
    else
      {:noreply, state}
    end
  end

  def handle_call({:clear, process_name}, _from, state) do
    case drain(state) do
      {:ok, drained} ->
        reply_clear(drained, process_name)

      {:error, error, drained} ->
        {:stop, {:batch_failed, error.message}, {:error, error}, drained}
    end
  end

  def handle_call({:replay, []}, _from, state), do: {:reply, :ok, state}

  def handle_call({:replay, records}, _from, state) do
    case drain(state) do
      {:ok, drained} ->
        case commit_batch(drained, Enum.map(records, &{&1, nil})) do
          {:ok, _cursors} ->
            {:reply, :ok, drained}

          {:error, reason} ->
            error = writer_error(drained.database, "replay failed: #{reason}")
            {:stop, {:replay_failed, error.message}, {:error, error}, drained}
        end

      {:error, error, drained} ->
        {:stop, {:batch_failed, error.message}, {:error, error}, drained}
    end
  end

  def handle_call({:prune, opts}, _from, state) do
    case drain(state) do
      {:ok, drained} ->
        reply_prune(drained, opts)

      {:error, error, drained} ->
        {:stop, {:batch_failed, error.message}, {:error, error}, drained}
    end
  end

  @impl true
  def handle_info({:flush, token}, %{flush_timer: {_timer, token}} = state) do
    flush(state)
  end

  def handle_info({:flush, _stale_token}, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    cancel_flush(state.flush_timer)
    Sqlite3.release(state.connection, state.insert_statement)

    if shutdown?(reason) do
      Sqlite3.close(state.connection)
    end

    :ok
  end

  defp recover_connection(connection) do
    case Sqlite3.transaction_status(connection) do
      {:ok, :idle} ->
        :ok

      {:ok, :transaction} ->
        execute(connection, "ROLLBACK")
    end
  end

  defp prepare_writer(connection, database) do
    case Sqlite3.prepare(connection, @insert_sql) do
      {:ok, statement} ->
        {:ok,
         %{
           database: database,
           connection: connection,
           insert_statement: statement,
           batch: [],
           batch_count: 0,
           flush_timer: nil
         }}

      {:error, reason} ->
        {:stop,
         writer_error(database, "could not prepare the insert statement: #{inspect(reason)}")}
    end
  end

  defp enqueue(%{batch_count: 0} = state, record, from) do
    token = make_ref()
    timer = Process.send_after(self(), {:flush, token}, @flush_interval_ms)

    %{state | batch: [{record, from}], batch_count: 1, flush_timer: {timer, token}}
  end

  defp enqueue(state, record, from) do
    %{state | batch: [{record, from} | state.batch], batch_count: state.batch_count + 1}
  end

  defp flush(state) do
    case drain(state) do
      {:ok, drained} -> {:noreply, drained}
      {:error, error, drained} -> {:stop, {:batch_failed, error.message}, drained}
    end
  end

  # Commits whatever is pending and answers its callers, so another write can run
  # against a connection with no open batch.
  defp drain(%{batch_count: 0} = state), do: {:ok, state}

  defp drain(state) do
    cancel_flush(state.flush_timer)
    batch = Enum.reverse(state.batch)

    {duration_us, result} = :timer.tc(fn -> commit_batch(state, batch) end)

    case result do
      {:ok, cursors} ->
        Telemetry.batch(%{records: length(batch), duration_us: duration_us}, %{
          outcome: :committed
        })

        reply_successes(batch, cursors)
        {:ok, clear_batch(state)}

      {:error, reason} ->
        Telemetry.failure(%{records: length(batch)}, %{operation: :batch})
        error = writer_error(state.database, "batch failed: #{reason}")
        reply_errors(batch, error)
        {:error, error, clear_batch(state)}
    end
  end

  defp reply_clear(state, process_name) do
    case clear_process(state, process_name) do
      {:ok, generation} ->
        {:reply, {:ok, generation}, state}

      {:error, reason} ->
        Telemetry.failure(%{records: 0}, %{operation: :clear})
        error = writer_error(state.database, "clear failed: #{reason}")
        {:stop, {:clear_failed, error.message}, {:error, error}, state}
    end
  end

  # REQ-LOG-019: the delete and the generation increment share one transaction, so
  # a reader can never observe emptied rows still carrying the old generation.
  defp clear_process(state, process_name) do
    with :ok <- execute(state.connection, "BEGIN IMMEDIATE"),
         :ok <- run(state, "DELETE FROM log_records WHERE process_name = ?1", [process_name]),
         :ok <- run(state, @bump_generation_sql, [process_name]),
         {:ok, generation} <- fetch_generation(state, process_name),
         :ok <- execute(state.connection, "COMMIT") do
      {:ok, generation}
    else
      {:error, reason} ->
        Sqlite3.execute(state.connection, "ROLLBACK")
        {:error, reason}
    end
  end

  defp reply_prune(state, opts) do
    {duration_us, result} = :timer.tc(fn -> prune_chunk(state, opts) end)

    case result do
      {:ok, deleted} ->
        Telemetry.retention(%{deleted: deleted, duration_us: duration_us}, %{})
        {:reply, {:ok, deleted}, state}

      {:error, reason} ->
        Telemetry.failure(%{records: 0}, %{operation: :retention})
        error = writer_error(state.database, "retention failed: #{reason}")
        {:stop, {:retention_failed, error.message}, {:error, error}, state}
    end
  end

  # Retention deletes rows only. It never touches `log_generations`, so a cursor
  # stays valid across a pass and only the oldest available position moves.
  defp prune_chunk(state, opts) do
    chunk = Keyword.fetch!(opts, :chunk)

    with :ok <- execute(state.connection, "BEGIN IMMEDIATE"),
         {:ok, expired} <- delete_expired(state, Keyword.get(opts, :before_us), chunk),
         {:ok, excess} <-
           delete_excess(state, Keyword.get(opts, :line_retention), chunk - expired),
         :ok <- execute(state.connection, "COMMIT") do
      {:ok, expired + excess}
    else
      {:error, reason} ->
        Sqlite3.execute(state.connection, "ROLLBACK")
        {:error, reason}
    end
  end

  defp delete_expired(_state, nil, _budget), do: {:ok, 0}
  defp delete_expired(_state, _before_us, budget) when budget <= 0, do: {:ok, 0}

  defp delete_expired(state, before_us, budget) do
    with :ok <- run(state, @delete_expired_sql, [before_us, budget]) do
      changes(state)
    end
  end

  defp delete_excess(_state, nil, _budget), do: {:ok, 0}
  defp delete_excess(_state, _line_retention, budget) when budget <= 0, do: {:ok, 0}

  defp delete_excess(state, line_retention, budget) do
    with {:ok, processes} <- process_names(state) do
      Enum.reduce_while(processes, {:ok, 0}, fn process_name, {:ok, deleted} ->
        remaining = budget - deleted

        if remaining <= 0 do
          {:halt, {:ok, deleted}}
        else
          case delete_process_excess(state, process_name, line_retention, remaining) do
            {:ok, count} -> {:cont, {:ok, deleted + count}}
            {:error, _reason} = error -> {:halt, error}
          end
        end
      end)
    end
  end

  defp delete_process_excess(state, process_name, line_retention, budget) do
    with :ok <- run(state, @delete_excess_sql, [process_name, line_retention, budget]) do
      changes(state)
    end
  end

  defp process_names(state) do
    case Sqlite3.prepare(state.connection, @processes_sql) do
      {:ok, statement} ->
        result =
          case Sqlite3.fetch_all(state.connection, statement) do
            {:ok, rows} -> {:ok, Enum.map(rows, fn [name] -> name end)}
            {:error, reason} -> {:error, inspect(reason)}
          end

        Sqlite3.release(state.connection, statement)
        result

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp changes(state) do
    case Sqlite3.changes(state.connection) do
      {:ok, count} -> {:ok, count}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp run(state, sql, params) do
    case Sqlite3.prepare(state.connection, sql) do
      {:ok, statement} ->
        result =
          with :ok <- Sqlite3.bind(statement, params),
               :done <- Sqlite3.step(state.connection, statement) do
            :ok
          else
            unexpected -> {:error, inspect(unexpected)}
          end

        Sqlite3.release(state.connection, statement)
        result

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp fetch_generation(state, process_name) do
    case Sqlite3.prepare(state.connection, @generation_sql) do
      {:ok, statement} ->
        result =
          with :ok <- Sqlite3.bind(statement, [process_name]),
               {:ok, [[generation]]} <- Sqlite3.fetch_all(state.connection, statement) do
            {:ok, generation}
          else
            unexpected -> {:error, inspect(unexpected)}
          end

        Sqlite3.release(state.connection, statement)
        result

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp commit_batch(state, batch) do
    case Sqlite3.execute(state.connection, "BEGIN IMMEDIATE") do
      :ok -> run_batch_transaction(state, batch)
      {:error, reason} -> {:error, "could not begin the transaction: #{inspect(reason)}"}
    end
  end

  defp run_batch_transaction(state, batch) do
    result =
      with {:ok, cursors} <- insert_records(state, batch),
           :ok <- execute(state.connection, "COMMIT") do
        {:ok, cursors}
      end

    case result do
      {:ok, _cursors} = success ->
        success

      {:error, reason} ->
        case Sqlite3.execute(state.connection, "ROLLBACK") do
          :ok ->
            {:error, reason}

          {:error, rollback_reason} ->
            {:error, "#{reason}; rollback failed: #{inspect(rollback_reason)}"}
        end
    end
  end

  defp insert_records(state, batch) do
    Enum.reduce_while(batch, {:ok, []}, fn {record, _from}, {:ok, cursors} ->
      case insert_record(state, record) do
        {:ok, cursor} -> {:cont, {:ok, [cursor | cursors]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, cursors} -> {:ok, Enum.reverse(cursors)}
      {:error, _reason} = error -> error
    end
  end

  defp insert_record(state, record) do
    with :ok <- bind_record(state.insert_statement, record),
         :done <- Sqlite3.step(state.connection, state.insert_statement),
         {:ok, cursor} <- Sqlite3.last_insert_rowid(state.connection) do
      {:ok, cursor}
    else
      unexpected -> {:error, "could not insert a log record: #{inspect(unexpected)}"}
    end
  end

  defp bind_record(statement, record) do
    Sqlite3.bind(statement, [
      record.process_name,
      record.run_id,
      record.arrival_at_utc_us,
      record.message,
      source(record.source),
      record.level,
      record.parsed_message,
      record.logger,
      record.structured_fields_json,
      flag(record.truncated),
      flag(record.invalid_utf8),
      flag(record.parser_failure),
      flag(record.preceding_gap)
    ])
  end

  defp source(:managed_output), do: "managed_output"
  defp source(:pretzel_diagnostic), do: "pretzel_diagnostic"

  defp flag(true), do: 1
  defp flag(false), do: 0

  defp validate_record(record) do
    cond do
      not is_binary(record.process_name) ->
        invalid_record("process_name must be a string")

      not valid_run_id?(record.run_id) ->
        invalid_record("run_id must be a string or signed 64-bit integer")

      not sqlite_integer?(record.arrival_at_utc_us) ->
        invalid_record("arrival_at_utc_us must be a signed 64-bit integer")

      not is_binary(record.message) ->
        invalid_record("message must be a string")

      record.source not in [:managed_output, :pretzel_diagnostic] ->
        invalid_record("source must be :managed_output or :pretzel_diagnostic")

      not optional_binary?(record.level) ->
        invalid_record("level must be a string or nil")

      not optional_binary?(record.parsed_message) ->
        invalid_record("parsed_message must be a string or nil")

      not optional_binary?(record.logger) ->
        invalid_record("logger must be a string or nil")

      not optional_binary?(record.structured_fields_json) ->
        invalid_record("structured_fields_json must be a string or nil")

      not flags_valid?(record) ->
        invalid_record("log flags must be booleans")

      true ->
        :ok
    end
  end

  defp valid_run_id?(run_id), do: is_binary(run_id) or sqlite_integer?(run_id)

  defp sqlite_integer?(value) do
    is_integer(value) and value >= @sqlite_integer_min and value <= @sqlite_integer_max
  end

  defp optional_binary?(value), do: is_nil(value) or is_binary(value)

  defp flags_valid?(record) do
    Enum.all?(
      [record.truncated, record.invalid_utf8, record.parser_failure, record.preceding_gap],
      &is_boolean/1
    )
  end

  defp invalid_record(detail) do
    correction = "Build the record from normalized log data before admission."

    {:error,
     %Error{
       message: "invalid log record: #{detail}. #{correction}",
       path: "",
       field: :log_record,
       correction: correction
     }}
  end

  defp execute(connection, sql) do
    case Sqlite3.execute(connection, sql) do
      :ok -> :ok
      {:error, reason} -> {:error, "#{sql} failed: #{inspect(reason)}"}
    end
  end

  defp reply_successes(batch, cursors) do
    Enum.zip_with(batch, cursors, fn {_record, from}, cursor ->
      GenServer.reply(from, {:ok, cursor})
    end)
  end

  defp reply_errors(batch, error) do
    Enum.each(batch, fn {_record, from} -> GenServer.reply(from, {:error, error}) end)
  end

  defp clear_batch(state) do
    %{state | batch: [], batch_count: 0, flush_timer: nil}
  end

  defp cancel_flush(nil), do: :ok

  defp cancel_flush({timer, _token}) do
    Process.cancel_timer(timer, async: true, info: false)
    :ok
  end

  defp shutdown?(:shutdown), do: true
  defp shutdown?({:shutdown, _reason}), do: true
  defp shutdown?(_reason), do: false

  defp unavailable_error do
    correction =
      "Check log subsystem status before retrying because the interrupted batch may have committed."

    %Error{
      message: "the log writer is unavailable and its commit result is unknown. #{correction}",
      path: "",
      field: :log_record,
      correction: correction
    }
  end

  defp writer_error(database, detail) do
    correction = "Allow the log supervisor to restart the writer, then retry the admission."

    %Error{
      message: "could not write to log database #{database}: #{detail}. #{correction}",
      path: database,
      field: :log_record,
      correction: correction
    }
  end
end
