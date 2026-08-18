defmodule Pretzel.Logs.Cursor do
  @moduledoc """
  Encodes an opaque keyset position in one process's log.

  A cursor is a token, not a number. Callers outside the log subsystem pass one
  back unchanged and never compute with it, so the reader can change its keyset
  without breaking the TUI or the CLI.

  The token carries the log generation that produced it. Clearing a process
  increments its generation, so a cursor taken before a clear still decodes but no
  longer matches. That is how the reader reports a stale position instead of
  silently serving rows from a generation the caller never saw.
  """

  @version 1

  @opaque t :: String.t()

  @doc false
  @spec encode(non_neg_integer(), non_neg_integer()) :: t()
  def encode(generation, position)
      when is_integer(generation) and generation >= 0 and is_integer(position) and position >= 0 do
    Base.url_encode64(<<@version, generation::unsigned-64, position::unsigned-64>>,
      padding: false
    )
  end

  @doc false
  @spec decode(t()) :: {:ok, non_neg_integer(), non_neg_integer()} | :error
  def decode(token) when is_binary(token) do
    case Base.url_decode64(token, padding: false) do
      {:ok, <<@version, generation::unsigned-64, position::unsigned-64>>} ->
        {:ok, generation, position}

      _other ->
        :error
    end
  end

  def decode(_token), do: :error
end
