defmodule Pretzel.Logs.Reader do
  @moduledoc """
  Serves bounded log windows from one read-only connection.

  The log subsystem keeps the reader's connection separate from the writer's, so a
  query never contends for the write lock. Every window is a keyset query over
  `(process_name, cursor)`, so a page costs the same at the start and at the end of
  a long log.

  ## Page limits

  A page stops at the first of two limits: `page_records/0` records or
  `page_bytes/0` bytes of record text. Rows stream one at a time, so a page that
  stops early never materializes the rows it would have discarded. A page stopped
  by either limit reports `truncated: true`, which tells the caller more records
  exist in that direction.

  One record always fits in a page, even when that single record is larger than the
  byte limit. A byte limit that could return an empty page would leave a caller
  unable to advance past a large record.

  ## Cursors and generations

  Positions cross the boundary as opaque `Pretzel.Logs.Cursor` tokens. A window
  reports the oldest and newest cursor available for the process, not just for the
  page, so a caller knows whether it can page further.

  A token carries the generation that produced it. A cursor from a cleared
  generation is reported as stale rather than resolved against the current rows.

  ## Structured fields

  `structured_fields_json` crosses the boundary as the stored document. The
  ingestor already parsed the line once, and re-decoding that document on every
  read would undo the point of parsing during ingestion. A consumer that needs a
  map decodes it once for itself.
  """

  use GenServer

  alias Exqlite.Sqlite3
  alias Pretzel.Error
  alias Pretzel.Logs.Cursor
  alias Pretzel.Logs.Migrations
  alias Pretzel.Logs.Parser
  alias Pretzel.Logs.Telemetry

  defmodule Entry do
    @moduledoc """
    Contains one stored log record and its opaque cursor.

    This is the specification's log record as it crosses the public boundary. It
    holds no Exqlite value and no connection.
    """

    @enforce_keys [:cursor, :process_name, :run_id, :arrival_at_utc_us, :message, :source]
    defstruct [
      :cursor,
      :process_name,
      :run_id,
      :arrival_at_utc_us,
      :message,
      :source,
      :level,
      :parsed_message,
      :logger,
      :structured_fields_json,
      truncated: false,
      invalid_utf8: false,
      parser_failure: false,
      preceding_gap: false
    ]

    @type t :: %__MODULE__{
            cursor: Cursor.t(),
            process_name: String.t(),
            run_id: String.t(),
            arrival_at_utc_us: integer(),
            message: String.t(),
            source: :managed_output | :pretzel_diagnostic,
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

  defmodule Window do
    @moduledoc """
    Contains one bounded page of log records and its position in the log.

    `process_name` and `generation` are `nil` for a query that spans processes,
    because a generation belongs to one process.
    """

    @enforce_keys [:entries, :truncated]
    defstruct [
      :process_name,
      :generation,
      :oldest_cursor,
      :newest_cursor,
      :entries,
      :truncated,
      reset: false
    ]

    @type t :: %__MODULE__{
            process_name: String.t() | nil,
            generation: non_neg_integer() | nil,
            oldest_cursor: Cursor.t() | nil,
            newest_cursor: Cursor.t() | nil,
            entries: [Entry.t()],
            truncated: boolean(),
            reset: boolean()
          }
  end

  @page_records 200
  @page_bytes 262_144

  @columns """
  cursor,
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
  """

  @doc """
  Returns the maximum number of records in one page.
  """
  @spec page_records() :: pos_integer()
  def page_records, do: @page_records

  @doc """
  Returns the maximum number of record text bytes in one page.
  """
  @spec page_bytes() :: pos_integer()
  def page_bytes, do: @page_bytes

  @doc """
  Starts the single reader for an initialized `:database` path.

  `Pretzel.Logs.Supervisor` is the supported owner. The reader opens and owns its
  own read-only connection, so a restart never disturbs the writer's handle.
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
  Returns the newest page of records for one process.
  """
  @spec newest(GenServer.server(), String.t(), keyword()) ::
          {:ok, Window.t()} | {:error, Error.t()}
  def newest(reader, process_name, opts \\ []) when is_binary(process_name) do
    call(reader, {:window, :newest, process_name, nil, opts})
  end

  @doc """
  Returns the page of records immediately after `cursor` for one process.
  """
  @spec after_cursor(GenServer.server(), String.t(), Cursor.t(), keyword()) ::
          {:ok, Window.t()} | {:error, Error.t()}
  def after_cursor(reader, process_name, cursor, opts \\ []) when is_binary(process_name) do
    call(reader, {:window, :after, process_name, cursor, opts})
  end

  @doc """
  Returns the page of records immediately before `cursor` for one process.
  """
  @spec before_cursor(GenServer.server(), String.t(), Cursor.t(), keyword()) ::
          {:ok, Window.t()} | {:error, Error.t()}
  def before_cursor(reader, process_name, cursor, opts \\ []) when is_binary(process_name) do
    call(reader, {:window, :before, process_name, cursor, opts})
  end

  @doc """
  Returns one bounded page for a general log query.

  Supported options:

    * `:process` — one process name; omit to span every process
    * `:within_ms` — records that arrived within this many milliseconds
    * `:run_id` — one run of the process
    * `:min_level` — the least severe level to include, by `Parser.levels/0` order
    * `:after_cursor` and `:before_cursor` — opaque bounds
    * `:limit` — records per page, clamped to `page_records/0`

  A record with no parsed level is excluded by `:min_level`, because an unknown
  severity cannot be proven to meet a minimum.
  """
  @spec query(GenServer.server(), keyword()) :: {:ok, Window.t()} | {:error, Error.t()}
  def query(reader, opts \\ []), do: call(reader, {:query, opts})

  @impl true
  def init(opts) do
    database = Keyword.fetch!(opts, :database)

    case Migrations.open_reader(database) do
      {:ok, connection} -> {:ok, %{database: database, connection: connection}}
      {:error, %Error{} = error} -> {:stop, error}
    end
  end

  @impl true
  def handle_call({:window, direction, process_name, cursor, opts}, _from, state) do
    {:reply, measured(direction, fn -> window(state, direction, process_name, cursor, opts) end),
     state}
  end

  def handle_call({:query, opts}, _from, state) do
    {:reply, measured(:query, fn -> general_query(state, opts) end), state}
  end

  defp measured(kind, work) do
    {duration_us, result} = :timer.tc(work)

    case result do
      {:ok, %Window{} = window} ->
        Telemetry.query(
          %{
            records: length(window.entries),
            bytes:
              Enum.reduce(window.entries, 0, fn entry, total -> total + entry_bytes(entry) end),
            duration_us: duration_us
          },
          %{kind: kind, truncated: window.truncated, reset: window.reset}
        )

      _error ->
        :ok
    end

    result
  end

  @impl true
  def terminate(_reason, state) do
    Sqlite3.close(state.connection)
    :ok
  end

  defp call(reader, message) do
    GenServer.call(reader, message, :infinity)
  catch
    :exit, _reason -> {:error, unavailable_error()}
  end

  defp window(state, direction, process_name, cursor, opts) do
    with {:ok, generation} <- generation(state, process_name) do
      case resolve_cursor(cursor, generation) do
        {:ok, position} ->
          build(state, direction, process_name, generation, position, opts, false)

        # Clearing a process retires its generation. Rather than failing a caller
        # that was paging when the clear landed, serve the newest window of the
        # new generation and say the position was reset.
        :stale ->
          build(state, :newest, process_name, generation, nil, opts, true)

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp build(state, direction, process_name, generation, position, opts, reset?) do
    with {:ok, bounds} <- bounds(state, [process_name]),
         {:ok, entries, truncated} <-
           select(state, direction, generation, position, filters(process_name, opts), opts) do
      {:ok,
       %Window{
         process_name: process_name,
         generation: generation,
         oldest_cursor: encode_bound(bounds.oldest, generation),
         newest_cursor: encode_bound(bounds.newest, generation),
         entries: entries,
         truncated: truncated,
         reset: reset?
       }}
    end
  end

  defp general_query(state, opts) do
    process_name = Keyword.get(opts, :process)

    with {:ok, generation} <- generation(state, process_name),
         {:ok, after_position, after_reset?} <-
           resolve_bound(Keyword.get(opts, :after_cursor), generation),
         {:ok, before_position, before_reset?} <-
           resolve_bound(Keyword.get(opts, :before_cursor), generation),
         {:ok, bounds} <- bounds(state, [process_name]),
         # The general query returns the newest matching page, so a cursor bound
         # narrows the range rather than choosing a paging direction.
         filters =
           process_name
           |> filters(opts)
           |> maybe_bound("cursor > ", after_position)
           |> maybe_bound("cursor < ", before_position),
         {:ok, entries, truncated} <- select(state, :newest, generation, nil, filters, opts) do
      {:ok,
       %Window{
         process_name: process_name,
         generation: generation,
         oldest_cursor: encode_bound(bounds.oldest, generation),
         newest_cursor: encode_bound(bounds.newest, generation),
         entries: entries,
         truncated: truncated,
         reset: after_reset? or before_reset?
       }}
    end
  end

  # A retired bound is dropped rather than failing the query, and the window says
  # the caller's position was reset.
  defp resolve_bound(token, generation) do
    case resolve_cursor(token, generation) do
      {:ok, position} -> {:ok, position, false}
      :stale -> {:ok, nil, true}
      {:error, error} -> {:error, error}
    end
  end

  # A generation belongs to one process. A query that spans processes has none, and
  # a process that was never cleared has generation zero with no stored row.
  defp generation(_state, nil), do: {:ok, nil}

  defp generation(state, process_name) do
    sql = "SELECT generation FROM log_generations WHERE process_name = ?1"

    case rows(state, sql, [process_name]) do
      {:ok, [[generation]]} -> {:ok, generation}
      {:ok, []} -> {:ok, 0}
      {:error, reason} -> {:error, read_error(state.database, reason)}
    end
  end

  defp resolve_cursor(nil, _generation), do: {:ok, nil}

  # A query that spans processes has no single generation to compare against, so
  # it accepts any well-formed cursor as a plain range bound.
  defp resolve_cursor(token, nil) do
    case Cursor.decode(token) do
      {:ok, _generation, position} -> {:ok, position}
      :error -> {:error, invalid_cursor_error()}
    end
  end

  defp resolve_cursor(token, generation) do
    case Cursor.decode(token) do
      {:ok, ^generation, position} -> {:ok, position}
      {:ok, _other_generation, _position} -> :stale
      :error -> {:error, invalid_cursor_error()}
    end
  end

  defp bounds(state, process_names) do
    {clause, params} =
      case Enum.reject(process_names, &is_nil/1) do
        [] -> {"", []}
        [process_name] -> {" WHERE process_name = ?1", [process_name]}
      end

    sql = "SELECT MIN(cursor), MAX(cursor) FROM log_records" <> clause

    case rows(state, sql, params) do
      {:ok, [[oldest, newest]]} -> {:ok, %{oldest: oldest, newest: newest}}
      {:ok, []} -> {:ok, %{oldest: nil, newest: nil}}
      {:error, reason} -> {:error, read_error(state.database, reason)}
    end
  end

  defp encode_bound(nil, _generation), do: nil
  defp encode_bound(position, generation), do: Cursor.encode(generation || 0, position)

  defp filters(process_name, opts) do
    []
    |> maybe_filter("process_name = ", process_name)
    |> maybe_filter("run_id = ", Keyword.get(opts, :run_id))
    |> maybe_arrival(Keyword.get(opts, :within_ms))
    |> maybe_level(Keyword.get(opts, :min_level))
  end

  defp maybe_filter(filters, _clause, nil), do: filters
  defp maybe_filter(filters, clause, value), do: filters ++ [{clause, value}]

  defp maybe_arrival(filters, nil), do: filters

  defp maybe_arrival(filters, within_ms) when is_integer(within_ms) and within_ms > 0 do
    since = System.system_time(:microsecond) - within_ms * 1_000
    filters ++ [{"arrival_at_utc_us >= ", since}]
  end

  # A minimum level admits every level at or above it. Matching a list keeps the
  # comparison in the index-friendly domain of equality rather than relying on a
  # collation of level text.
  defp maybe_level(filters, nil), do: filters

  defp maybe_level(filters, min_level) when is_binary(min_level) do
    levels = Parser.levels()

    case Enum.find_index(levels, &(&1 == min_level)) do
      nil -> filters ++ [{:impossible, nil}]
      index -> filters ++ [{:levels, Enum.drop(levels, index)}]
    end
  end

  defp maybe_bound(filters, _clause, nil), do: filters
  defp maybe_bound(filters, clause, position), do: filters ++ [{clause, position}]

  defp select(state, direction, generation, position, filters, opts) do
    filters = position_filter(filters, direction, position)
    limit = limit(opts)
    {where, params} = compile(filters)
    order = if direction == :after, do: "ASC", else: "DESC"

    # REQ-SEC-005: every dynamic value binds as a parameter, including the page
    # size. Only the ordering direction and the generated placeholders are
    # interpolated, and both come from this module rather than from a caller.
    sql = """
    SELECT #{@columns} FROM log_records
    #{where}
    ORDER BY cursor #{order}
    LIMIT ?#{length(params) + 1}
    """

    case stream(state, sql, params ++ [limit + 1], limit, generation) do
      {:ok, entries, truncated} ->
        entries = if order == "DESC", do: Enum.reverse(entries), else: entries
        {:ok, entries, truncated}

      {:error, reason} ->
        {:error, read_error(state.database, reason)}
    end
  end

  defp position_filter(filters, :after, position), do: maybe_bound(filters, "cursor > ", position)

  defp position_filter(filters, :before, position),
    do: maybe_bound(filters, "cursor < ", position)

  defp position_filter(filters, :newest, _position), do: filters

  defp limit(opts) do
    case Keyword.get(opts, :limit) do
      nil -> @page_records
      limit when is_integer(limit) and limit > 0 -> min(limit, @page_records)
      _invalid -> @page_records
    end
  end

  defp compile([]), do: {"", []}

  defp compile(filters) do
    {clauses, params, _index} =
      Enum.reduce(filters, {[], [], 1}, fn filter, {clauses, params, index} ->
        {clause, added} = clause(filter, index)
        {clauses ++ [clause], params ++ added, index + length(added)}
      end)

    {"WHERE " <> Enum.join(clauses, " AND "), params}
  end

  defp clause({:impossible, nil}, _index), do: {"1 = 0", []}

  defp clause({:levels, levels}, index) do
    placeholders =
      levels |> Enum.with_index(index) |> Enum.map_join(", ", fn {_l, i} -> "?#{i}" end)

    {"level IN (#{placeholders})", levels}
  end

  defp clause({column, value}, index), do: {"#{column}?#{index}", [value]}

  defp stream(state, sql, params, limit, generation) do
    case Sqlite3.prepare(state.connection, sql) do
      {:ok, statement} ->
        result =
          case Sqlite3.bind(statement, params) do
            :ok -> collect(state.connection, statement, limit, generation, 0, 0, [])
            {:error, reason} -> {:error, reason}
          end

        Sqlite3.release(state.connection, statement)
        result

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Streaming one row at a time keeps a page that stops at the byte limit from
  # materializing the rows it would have discarded. A large record is always
  # returned alone rather than producing an empty page a caller cannot advance past.
  defp collect(connection, statement, limit, generation, count, bytes, acc) do
    case Sqlite3.step(connection, statement) do
      :done ->
        {:ok, Enum.reverse(acc), false}

      {:row, values} ->
        entry = to_entry(values, generation)
        size = entry_bytes(entry)

        cond do
          count == limit ->
            {:ok, Enum.reverse(acc), true}

          count > 0 and bytes + size > @page_bytes ->
            {:ok, Enum.reverse(acc), true}

          true ->
            collect(connection, statement, limit, generation, count + 1, bytes + size, [
              entry | acc
            ])
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp to_entry(
         [
           position,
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
         ],
         generation
       ) do
    %Entry{
      cursor: Cursor.encode(generation || 0, position),
      process_name: process_name,
      run_id: run_id,
      arrival_at_utc_us: arrival_at_utc_us,
      message: message,
      source: String.to_existing_atom(source),
      level: level,
      parsed_message: parsed_message,
      logger: logger,
      structured_fields_json: structured_fields_json,
      truncated: truncated == 1,
      invalid_utf8: invalid_utf8 == 1,
      parser_failure: parser_failure == 1,
      preceding_gap: preceding_gap == 1
    }
  end

  # A page's byte budget covers the text a caller receives. Integer columns and
  # flags are fixed width and cannot push a legal record past the limit.
  defp entry_bytes(%Entry{} = entry) do
    byte_size(entry.process_name) + byte_size(entry.run_id) + byte_size(entry.message) +
      text_bytes(entry.level) + text_bytes(entry.parsed_message) + text_bytes(entry.logger) +
      text_bytes(entry.structured_fields_json)
  end

  defp text_bytes(nil), do: 0
  defp text_bytes(text), do: byte_size(text)

  defp rows(state, sql, params) do
    with {:ok, statement} <- Sqlite3.prepare(state.connection, sql),
         :ok <- Sqlite3.bind(statement, params),
         {:ok, rows} <- Sqlite3.fetch_all(state.connection, statement) do
      Sqlite3.release(state.connection, statement)
      {:ok, rows}
    end
  end

  defp read_error(database, reason) do
    correction = "Check the log database, then retry the query."

    %Error{
      message: "could not read the log database #{database}: #{inspect(reason)}. #{correction}",
      path: database,
      field: :logs,
      correction: correction
    }
  end

  defp invalid_cursor_error do
    correction = "Pass a cursor from a log window without modifying it."

    %Error{
      message: "the log cursor is not a cursor this reader issued. #{correction}",
      path: "",
      field: :cursor,
      correction: correction
    }
  end

  defp unavailable_error do
    correction = "Wait for the log supervisor to restart the reader, then retry."

    %Error{
      message: "the log reader is unavailable. #{correction}",
      path: "",
      field: :logs,
      correction: correction
    }
  end
end
