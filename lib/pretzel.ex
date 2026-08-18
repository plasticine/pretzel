defmodule Pretzel do
  @moduledoc """
  Provides the supported boundary for one loaded development stack.

  Use this module from user-facing entrypoints such as the TUI and Mix task.
  Process supervision, dependency reconciliation, and log storage remain internal
  to `Pretzel.Stack`.
  """

  alias Pretzel.Error
  alias Pretzel.Logs
  alias Pretzel.Logs.Cursor
  alias Pretzel.Logs.Reader
  alias Pretzel.Stack

  @type process_state :: Stack.process_state()
  @type process_summary :: Stack.process_summary()
  @type snapshot :: Stack.snapshot()

  @type log_cursor :: Cursor.t()
  @type log_entry :: Reader.Entry.t()
  @type log_window :: Reader.Window.t()

  @doc """
  Loads and validates one Pretzel TOML configuration file.

  Validation completes before any configured process can start. Returns an
  actionable error when the file cannot be read, decoded, or validated.
  """
  @spec load(Path.t()) :: :ok | {:error, Error.t()}
  defdelegate load(path), to: Stack

  @doc """
  Returns the loaded config path and declaration-ordered process summaries.
  """
  @spec snapshot() :: snapshot()
  defdelegate snapshot(), to: Stack

  @doc """
  Returns at most `limit` sanitized lines for one configured process.
  """
  @spec logs(String.t(), non_neg_integer()) :: [String.t()]
  defdelegate logs(name, limit), to: Stack

  @doc """
  Returns the newest bounded window of durable log records for one process.

  Cursors in the returned window are opaque. Pass them back to `log_window_after/3`
  and `log_window_before/3` unchanged.
  """
  @spec log_window(String.t(), keyword()) :: {:ok, log_window()} | {:error, Error.t()}
  defdelegate log_window(name, opts \\ []), to: Logs, as: :newest_window

  @doc """
  Returns the durable log window immediately after an opaque cursor.
  """
  @spec log_window_after(String.t(), log_cursor(), keyword()) ::
          {:ok, log_window()} | {:error, Error.t()}
  defdelegate log_window_after(name, cursor, opts \\ []), to: Logs, as: :window_after

  @doc """
  Returns the durable log window immediately before an opaque cursor.
  """
  @spec log_window_before(String.t(), log_cursor(), keyword()) ::
          {:ok, log_window()} | {:error, Error.t()}
  defdelegate log_window_before(name, cursor, opts \\ []), to: Logs, as: :window_before

  @doc """
  Returns one bounded page for a general durable log query.

  See `Pretzel.Logs.Reader.query/2` for the supported filters.
  """
  @spec log_query(keyword()) :: {:ok, log_window()} | {:error, Error.t()}
  defdelegate log_query(opts \\ []), to: Logs, as: :query

  @doc """
  Deletes one process log history and returns its new generation.

  Takes no confirmation parameter: confirming a destructive command belongs to the
  CLI, not to this boundary. A caller still paging the retired generation receives
  a window whose `reset` is true rather than an error.
  """
  @spec clear_log(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  defdelegate clear_log(name, opts \\ []), to: Logs, as: :clear

  @doc """
  Returns whether logging is normal or degraded, with its declared loss counters.

  Dropped counters record loss the subsystem declared rather than loss inferred
  from a gap in cursors, so a caller can show exactly what was given up.
  """
  @spec log_status(keyword()) :: Logs.status()
  defdelegate log_status(opts \\ []), to: Logs, as: :status

  @doc """
  Returns log records the database has not accepted yet, in arrival order.

  Emergency records stay queryable while logging is degraded, so output is visible
  before it is durable.
  """
  @spec emergency_log_records(keyword()) :: [struct()]
  defdelegate emergency_log_records(opts \\ []), to: Logs, as: :emergency_records

  @doc """
  Starts a process after marking its dependency closure as desired.
  """
  @spec start_process(String.t()) :: :ok | {:error, Error.t()}
  defdelegate start_process(name), to: Stack

  @doc """
  Stops a process after stopping its active transitive dependants.
  """
  @spec stop_process(String.t()) :: :ok | {:error, Error.t()}
  defdelegate stop_process(name), to: Stack

  @doc """
  Restarts a process and restores the prior desired state of affected dependants.
  """
  @spec restart_process(String.t()) :: :ok | {:error, Error.t()}
  defdelegate restart_process(name), to: Stack

  @doc """
  Marks every configured process as desired and starts eligible processes.
  """
  @spec start_all() :: :ok | {:error, Error.t()}
  defdelegate start_all(), to: Stack

  @doc """
  Stops every configured process while keeping the current config loaded.
  """
  @spec stop_all() :: :ok
  defdelegate stop_all(), to: Stack

  @doc """
  Performs dependency-aware shutdown and clears the loaded stack.
  """
  @spec shutdown() :: :ok
  defdelegate shutdown(), to: Stack
end
