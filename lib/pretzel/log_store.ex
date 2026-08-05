defmodule Pretzel.LogStore do
  @moduledoc """
  Stores a bounded, sanitized log history for each managed process.

  The application starts a store registered under this module. Tests and other
  isolated callers can start another store with `name: nil` and pass its PID to
  `append/3`, `tail/3`, and `reset/1`.
  """

  use GenServer

  @default_limit 1_000
  @osc_pattern ~r/(?:\x1B\]|\x{009D}).*?(?:\x07|\x1B\\|\x{009C}|$)/us
  @csi_pattern ~r/(?:\x1B\[|\x{009B})[0-?]*[ -\/]*[@-~]/u
  @ansi_escape_pattern ~r/\x1B(?:[ -\/]*[@-~]|.)/us
  @control_pattern ~r/[\x00-\x1F\x{007F}-\x{009F}]/u

  @doc """
  Starts a log store.

  The store keeps 1,000 lines per process unless `:limit` is configured. Pass
  `name: nil` when an isolated, unregistered store is needed.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Sanitizes and stores one complete line for a process.

  The call returns only after the line has been stored, which provides
  backpressure to subprocess log producers.
  """
  @spec append(String.t(), binary()) :: :ok
  def append(process_name, line) when is_binary(process_name) and is_binary(line) do
    append(__MODULE__, process_name, line)
  end

  @doc false
  @spec append(GenServer.server(), String.t(), binary()) :: :ok
  def append(server, process_name, line) when is_binary(process_name) and is_binary(line) do
    GenServer.call(server, {:append, process_name, line})
  end

  @doc """
  Returns up to `limit` newest lines for a process in insertion order.
  """
  @spec tail(String.t(), non_neg_integer()) :: [String.t()]
  def tail(process_name, limit)
      when is_binary(process_name) and is_integer(limit) and limit >= 0 do
    tail(__MODULE__, process_name, limit)
  end

  @doc false
  @spec tail(GenServer.server(), String.t(), non_neg_integer()) :: [String.t()]
  def tail(server, process_name, limit)
      when is_binary(process_name) and is_integer(limit) and limit >= 0 do
    GenServer.call(server, {:tail, process_name, limit})
  end

  @doc """
  Clears all stored process logs.

  The call returns only after every process queue has been removed.
  """
  @spec reset() :: :ok
  def reset do
    reset(__MODULE__)
  end

  @doc false
  @spec reset(GenServer.server()) :: :ok
  def reset(server) do
    GenServer.call(server, :reset)
  end

  @impl true
  def init(opts) do
    limit = Keyword.get_lazy(opts, :limit, &configured_limit/0)

    if is_integer(limit) and limit > 0 do
      {:ok, %{limit: limit, logs: %{}}}
    else
      {:stop, {:invalid_log_limit, limit}}
    end
  end

  @impl true
  def handle_call({:append, process_name, line}, _from, state) do
    queue =
      sanitize(line)
      |> :queue.in(Map.get(state.logs, process_name, :queue.new()))
      |> trim(state.limit)

    {:reply, :ok, %{state | logs: Map.put(state.logs, process_name, queue)}}
  end

  def handle_call({:tail, process_name, limit}, _from, state) do
    lines =
      state.logs
      |> Map.get(process_name, :queue.new())
      |> :queue.to_list()
      |> Enum.take(-limit)

    {:reply, lines, state}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | logs: %{}}}
  end

  defp configured_limit do
    :pretzel
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:limit, @default_limit)
  end

  defp trim(queue, limit) do
    if :queue.len(queue) > limit do
      {{:value, _line}, queue} = :queue.out(queue)
      queue
    else
      queue
    end
  end

  defp sanitize(line) do
    line
    |> String.replace_invalid()
    |> then(&Regex.replace(@osc_pattern, &1, ""))
    |> then(&Regex.replace(@csi_pattern, &1, ""))
    |> then(&Regex.replace(@ansi_escape_pattern, &1, ""))
    |> then(&Regex.replace(@control_pattern, &1, ""))
  end
end
