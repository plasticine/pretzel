defmodule Pretzel.Logs.Parser do
  @moduledoc """
  Extracts structured fields from one normalized log line.

  Pretzel parses during ingestion, so query consumers never parse the original
  line again. The parser reads the sanitized message, which is already bounded
  and terminal-safe, so decoding never sees raw process bytes.

  Text mode stores no structured data. JSON mode accepts one object per line.
  Logfmt mode accepts one `key=value` record per line. Input that does not match
  its configured format is not an error: the caller keeps the normalized text and
  the record carries the parser-failure flag. Pretzel does not detect the format
  automatically in v1.

  ## Promoted fields

  Both structured modes promote three keys into their own columns and leave every
  other key in the structured fields:

  | Column | Keys, in precedence order |
  | -- | -- |
  | `level` | `level`, `severity` |
  | `parsed_message` | `message`, `msg` |
  | `logger` | `logger`, `logger_name` |

  The first key present wins, and only that key leaves the structured fields. A
  present key whose value has the wrong shape, such as a numeric `message`, stays
  in the structured fields rather than being promoted, so no field is ever lost.

  ## Levels

  A level is canonicalized to one of `levels/0` so the reader can filter by
  minimum severity. A level Pretzel does not recognize stays in the structured
  fields and leaves the column empty, which keeps the stored column totally
  ordered.

  ## Structured fields

  Remaining fields encode with sorted keys at every depth, so one record always
  produces one JSON document.
  """

  defmodule Result do
    @moduledoc """
    Contains the structured fields extracted from one line.
    """

    @enforce_keys [:level, :parsed_message, :logger, :structured_fields_json, :parser_failure]
    defstruct [:level, :parsed_message, :logger, :structured_fields_json, :parser_failure]

    @type t :: %__MODULE__{
            level: String.t() | nil,
            parsed_message: String.t() | nil,
            logger: String.t() | nil,
            structured_fields_json: String.t() | nil,
            parser_failure: boolean()
          }
  end

  @type format :: :text | :json | :logfmt

  @level_keys ["level", "severity"]
  @message_keys ["message", "msg"]
  @logger_keys ["logger", "logger_name"]

  @canonical_levels %{
    "trace" => "trace",
    "debug" => "debug",
    "info" => "info",
    "information" => "info",
    "notice" => "info",
    "warn" => "warn",
    "warning" => "warn",
    "error" => "error",
    "err" => "error",
    "fatal" => "fatal",
    "critical" => "fatal",
    "crit" => "fatal",
    "alert" => "fatal",
    "emergency" => "fatal",
    "panic" => "fatal"
  }

  @doc """
  Returns the canonical severities from least to most severe.

  The reader compares a minimum-level filter against this order.
  """
  @spec levels() :: [String.t()]
  def levels, do: ["trace", "debug", "info", "warn", "error", "fatal"]

  @doc """
  Extracts the structured fields of one normalized line.

  Never raises. Input that does not match `format` returns an empty result whose
  `parser_failure` is true.
  """
  @spec parse(String.t(), format()) :: Result.t()
  def parse(message, format)

  def parse(message, :text) when is_binary(message), do: unstructured(false)

  def parse(message, :json) when is_binary(message) do
    case JSON.decode(message) do
      {:ok, fields} when is_map(fields) -> promote(fields)
      _other -> unstructured(true)
    end
  end

  def parse(message, :logfmt) when is_binary(message) do
    case logfmt(message) do
      {:ok, fields} -> promote(fields)
      :error -> unstructured(true)
    end
  end

  defp unstructured(parser_failure) do
    %Result{
      level: nil,
      parsed_message: nil,
      logger: nil,
      structured_fields_json: nil,
      parser_failure: parser_failure
    }
  end

  defp promote(fields) do
    {level, fields} = take_level(fields)
    {parsed_message, fields} = take_string(fields, @message_keys)
    {logger, fields} = take_string(fields, @logger_keys)

    %Result{
      level: level,
      parsed_message: parsed_message,
      logger: logger,
      structured_fields_json: encode_fields(fields),
      parser_failure: false
    }
  end

  defp take_level(fields) do
    with {:ok, key} <- first_key(fields, @level_keys),
         value when is_binary(value) <- Map.fetch!(fields, key),
         {:ok, level} <- Map.fetch(@canonical_levels, String.downcase(value)) do
      {level, Map.delete(fields, key)}
    else
      _other -> {nil, fields}
    end
  end

  defp take_string(fields, keys) do
    with {:ok, key} <- first_key(fields, keys),
         value when is_binary(value) <- Map.fetch!(fields, key) do
      {value, Map.delete(fields, key)}
    else
      _other -> {nil, fields}
    end
  end

  defp first_key(fields, keys) do
    case Enum.find(keys, &Map.has_key?(fields, &1)) do
      nil -> :error
      key -> {:ok, key}
    end
  end

  defp encode_fields(fields) when map_size(fields) == 0, do: nil
  defp encode_fields(fields), do: fields |> encode_value() |> IO.iodata_to_binary()

  # `JSON.encode!/1` follows map iteration order, which is only incidentally
  # stable. Sort at every depth so one record always encodes to one document.
  defp encode_value(value) when is_map(value) do
    encoded =
      value
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, nested} -> [JSON.encode!(key), ?:, encode_value(nested)] end)
      |> Enum.intersperse(?,)

    [?{, encoded, ?}]
  end

  defp encode_value(value) when is_list(value) do
    [?[, value |> Enum.map(&encode_value/1) |> Enum.intersperse(?,), ?]]
  end

  defp encode_value(value), do: JSON.encode!(value)

  # Logfmt is a whitespace-separated sequence of `key=value` pairs. Anything that
  # is not a complete pair makes the whole record malformed, so a caller never
  # stores half of a misread line. Duplicate keys keep the last occurrence.
  defp logfmt(input) do
    case scan_pairs(input, []) do
      {:ok, []} -> :error
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      :error -> :error
    end
  end

  defp scan_pairs(<<>>, pairs), do: {:ok, Enum.reverse(pairs)}

  defp scan_pairs(<<byte, rest::binary>>, pairs) when byte in [?\s, ?\t] do
    scan_pairs(rest, pairs)
  end

  defp scan_pairs(input, pairs) do
    with {:ok, key, rest} <- scan_key(input, []),
         {:ok, value, rest} <- scan_value(rest) do
      scan_pairs(rest, [{key, value} | pairs])
    end
  end

  defp scan_key(<<>>, _acc), do: :error
  defp scan_key(<<?=, _rest::binary>>, []), do: :error
  defp scan_key(<<?=, rest::binary>>, acc), do: {:ok, collect(acc), rest}

  defp scan_key(<<byte, _rest::binary>>, _acc) when byte in [?\s, ?\t, ?"] do
    :error
  end

  defp scan_key(<<byte, rest::binary>>, acc), do: scan_key(rest, [byte | acc])

  defp scan_value(<<?", rest::binary>>), do: scan_quoted(rest, [])
  defp scan_value(input), do: scan_bare(input, [])

  defp scan_bare(<<>>, acc), do: {:ok, collect(acc), <<>>}

  defp scan_bare(<<byte, _rest::binary>> = input, acc) when byte in [?\s, ?\t] do
    {:ok, collect(acc), input}
  end

  defp scan_bare(<<byte, rest::binary>>, acc), do: scan_bare(rest, [byte | acc])

  defp scan_quoted(<<>>, _acc), do: :error
  defp scan_quoted(<<?\\>>, _acc), do: :error
  defp scan_quoted(<<?", rest::binary>>, acc), do: {:ok, collect(acc), rest}

  defp scan_quoted(<<?\\, escaped, rest::binary>>, acc) do
    scan_quoted(rest, [unescape(escaped) | acc])
  end

  defp scan_quoted(<<byte, rest::binary>>, acc), do: scan_quoted(rest, [byte | acc])

  defp unescape(?n), do: ?\n
  defp unescape(?r), do: ?\r
  defp unescape(?t), do: ?\t
  defp unescape(?"), do: ?"
  defp unescape(?\\), do: ?\\

  # An unrecognized escape keeps both bytes, so a value round-trips instead of
  # silently losing its backslash.
  defp unescape(byte), do: [?\\, byte]

  defp collect(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
end
