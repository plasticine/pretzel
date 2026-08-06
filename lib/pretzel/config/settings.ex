defmodule Pretzel.Config.Settings do
  @moduledoc """
  Holds effective global configuration for logs and the terminal interface.

  Process log settings use the same complete `Logs` value after overrides are
  applied. Both retention limits therefore remain active for every process.
  """

  alias Pretzel.Config.Validator
  alias Pretzel.Error

  defmodule Logs do
    @moduledoc false

    defstruct format: :text,
              time_retention_ms: 604_800_000,
              line_retention: 10_000,
              max_line_bytes: 16_384

    @type format :: :text | :json | :logfmt

    @type t :: %__MODULE__{
            format: format(),
            time_retention_ms: pos_integer(),
            line_retention: pos_integer(),
            max_line_bytes: 1..65_536
          }
  end

  defmodule Tui do
    @moduledoc false

    defstruct theme: "default"

    @type t :: %__MODULE__{theme: String.t()}
  end

  @enforce_keys [:logs, :tui]
  defstruct [:logs, :tui]

  @type t :: %__MODULE__{logs: Logs.t(), tui: Tui.t()}

  @doc false
  @spec theme_names() :: [String.t()]
  def theme_names, do: ["default" | Elui.Theme.names()]

  @doc false
  @spec decode(map(), Path.t()) :: {:ok, t()} | {:error, Error.t()}
  def decode(document, path) do
    case Map.get(document, "settings", %{}) do
      settings when is_map(settings) -> decode_settings(settings, path)
      _invalid -> settings_table_error(path)
    end
  end

  @doc false
  @spec effective_logs(map(), Logs.t(), Path.t(), String.t()) ::
          {:ok, Logs.t()} | {:error, Error.t()}
  def effective_logs(process, global, path, process_name) do
    case Map.get(process, "logs", %{}) do
      logs when is_map(logs) -> decode_logs(logs, global, path, process_name)
      _invalid -> logs_table_error(path, process_name)
    end
  end

  defp decode_settings(settings, path) do
    with :ok <- known_fields(settings, ~w(logs tui), path, nil, "settings"),
         {:ok, logs} <- global_logs(settings, path),
         {:ok, tui} <- tui(settings, path) do
      {:ok, %__MODULE__{logs: logs, tui: tui}}
    end
  end

  defp global_logs(settings, path) do
    case Map.get(settings, "logs", %{}) do
      logs when is_map(logs) -> decode_logs(logs, %Logs{}, path, nil)
      _invalid -> logs_table_error(path, nil)
    end
  end

  defp decode_logs(logs, base, path, process) do
    scope = if process, do: "logs for process #{inspect(process)}", else: "settings.logs"

    allowed_fields =
      if process,
        do: ~w(format time_retention line_retention),
        else: ~w(format time_retention line_retention max_line_bytes)

    with :ok <- known_fields(logs, allowed_fields, path, process, scope),
         {:ok, format} <- log_format(logs, base.format, path, process),
         {:ok, time_retention_ms} <-
           retention(logs, base.time_retention_ms, path, process),
         {:ok, line_retention} <-
           positive_integer(
             Map.get(logs, "line_retention", base.line_retention),
             "line_retention",
             path,
             process
           ),
         {:ok, max_line_bytes} <- max_line_bytes(logs, base, path, process) do
      {:ok,
       %Logs{
         format: format,
         time_retention_ms: time_retention_ms,
         line_retention: line_retention,
         max_line_bytes: max_line_bytes
       }}
    end
  end

  defp tui(settings, path) do
    case Map.get(settings, "tui", %{}) do
      tui when is_map(tui) -> decode_tui(tui, path)
      _invalid -> tui_table_error(path)
    end
  end

  defp decode_tui(tui, path) do
    with :ok <- known_fields(tui, ~w(theme), path, nil, "settings.tui"),
         {:ok, theme} <- theme(Map.get(tui, "theme", "default"), path) do
      {:ok, %Tui{theme: theme}}
    end
  end

  defp log_format(logs, default, path, process) do
    case Map.fetch(logs, "format") do
      :error -> {:ok, default}
      {:ok, "text"} -> {:ok, :text}
      {:ok, "json"} -> {:ok, :json}
      {:ok, "logfmt"} -> {:ok, :logfmt}
      {:ok, _invalid} -> log_format_error(path, process)
    end
  end

  defp log_format_error(path, process) do
    error(
      path,
      process,
      "format",
      "the format field must be text, json, or logfmt",
      "Set format to \"text\", \"json\", or \"logfmt\"."
    )
  end

  defp retention(logs, default, path, process) do
    case Map.fetch(logs, "time_retention") do
      :error ->
        {:ok, default}

      {:ok, value} ->
        case Validator.parse_duration(value, :retention) do
          {:ok, milliseconds} ->
            {:ok, milliseconds}

          {:error, reason} ->
            duration_error(reason, value, "time_retention", path, process)
        end
    end
  end

  defp positive_integer(value, _field, _path, _process) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp positive_integer(_value, field, path, process) do
    error(
      path,
      process,
      field,
      "the #{field} field must be a positive integer",
      "Set #{field} to an integer greater than zero."
    )
  end

  defp max_line_bytes(_logs, base, _path, process) when not is_nil(process),
    do: {:ok, base.max_line_bytes}

  defp max_line_bytes(logs, base, path, nil) do
    line_bytes(Map.get(logs, "max_line_bytes", base.max_line_bytes), path, nil)
  end

  defp line_bytes(value, _path, _process)
       when is_integer(value) and value >= 1 and value <= 65_536,
       do: {:ok, value}

  defp line_bytes(_value, path, process) do
    error(
      path,
      process,
      "max_line_bytes",
      "the max_line_bytes field must be an integer from 1 through 65536",
      "Set max_line_bytes to an integer from 1 through 65536."
    )
  end

  defp theme(value, path) when is_binary(value) do
    if value in theme_names() do
      {:ok, value}
    else
      theme_error(path)
    end
  end

  defp theme(_value, path), do: theme_error(path)

  defp theme_error(path) do
    names = Enum.map_join(theme_names(), ", ", &inspect/1)

    error(
      path,
      nil,
      "theme",
      "the theme field is not a built-in theme name",
      "Set theme to one of: #{names}."
    )
  end

  defp duration_error(reason, value, field, path, process) do
    detail =
      case reason do
        :invalid_format -> "must use ms, s, m, h, or d"
        :must_be_positive -> "must be positive"
        :retention_only_unit -> "uses an unsupported unit"
        :outside_timer_range -> "exceeds 4_294_967_295 milliseconds"
      end

    error(
      path,
      process,
      field,
      "the #{field} field #{detail}; received #{inspect(value)}",
      "Use a positive retention duration that fits the timer range, such as \"7d\"."
    )
  end

  defp settings_table_error(path) do
    error(
      path,
      nil,
      "settings",
      "the settings field must be a table",
      "Define settings as a TOML table or remove it."
    )
  end

  defp logs_table_error(path, process) do
    error(
      path,
      process,
      "logs",
      "the logs field must be a table",
      "Define logs as a TOML table or remove it."
    )
  end

  defp tui_table_error(path) do
    error(
      path,
      nil,
      "tui",
      "the tui field must be a table",
      "Define settings.tui as a TOML table or remove it."
    )
  end

  defp known_fields(document, allowed, path, process, scope) do
    unknown =
      document
      |> Map.keys()
      |> Enum.reject(&(&1 in allowed))
      |> Enum.sort_by(fn
        key when is_binary(key) -> {0, key}
        key -> {1, inspect(key)}
      end)
      |> List.first()

    if is_nil(unknown) do
      :ok
    else
      error(
        path,
        process,
        unknown,
        "#{scope} contains unknown field #{inspect(unknown)}",
        "Remove it and use only these fields: #{Enum.join(allowed, ", ")}."
      )
    end
  end

  defp error(path, process, field, detail, correction) do
    process_location = if process, do: "process #{inspect(process)}"
    field_location = if field, do: "field #{inspect(field)}"

    location =
      [path, process_location, field_location]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    {:error,
     %Error{
       message: "#{location}: #{detail}. #{correction}",
       path: path,
       process: process,
       field: field,
       correction: correction
     }}
  end
end
