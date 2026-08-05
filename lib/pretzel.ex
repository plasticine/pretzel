defmodule Pretzel do
  @moduledoc """
  Provides the supported boundary for one loaded development stack.

  Use this module from user-facing entrypoints such as the TUI and Mix task.
  Process supervision, dependency reconciliation, and log storage remain internal
  to `Pretzel.Stack`.
  """

  alias Pretzel.Error
  alias Pretzel.Stack

  @type process_state :: Stack.process_state()
  @type process_summary :: Stack.process_summary()
  @type snapshot :: Stack.snapshot()

  @doc """
  Loads and validates one trusted Pretzel configuration file.

  Validation completes before any configured process can start. Returns an
  actionable error when the file cannot be read, evaluated, or validated.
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
