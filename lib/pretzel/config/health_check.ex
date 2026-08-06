defmodule Pretzel.Config.HealthCheck do
  @moduledoc """
  Holds one validated ongoing health probe.

  HTTP, TCP, and command probes contain complete defaults. Command executables and
  arguments remain separate data and never pass through a shell.
  """

  alias Pretzel.Config.Validator
  alias Pretzel.Error

  defmodule Http do
    @moduledoc false

    @enforce_keys [:url]
    defstruct url: nil,
              statuses: Enum.to_list(200..299),
              interval_ms: 1_000,
              attempt_timeout_ms: 5_000

    @type t :: %__MODULE__{
            url: String.t(),
            statuses: [integer()],
            interval_ms: pos_integer(),
            attempt_timeout_ms: pos_integer()
          }
  end

  defmodule Tcp do
    @moduledoc false

    @enforce_keys [:port]
    defstruct host: "127.0.0.1",
              port: nil,
              interval_ms: 1_000,
              attempt_timeout_ms: 5_000

    @type t :: %__MODULE__{
            host: String.t(),
            port: 1..65_535,
            interval_ms: pos_integer(),
            attempt_timeout_ms: pos_integer()
          }
  end

  defmodule Command do
    @moduledoc false

    @enforce_keys [:command]
    defstruct command: nil,
              args: [],
              interval_ms: 1_000,
              attempt_timeout_ms: 5_000

    @type t :: %__MODULE__{
            command: String.t(),
            args: [String.t()],
            interval_ms: pos_integer(),
            attempt_timeout_ms: pos_integer()
          }
  end

  @type t :: Http.t() | Tcp.t() | Command.t()

  # Temporary command bridge for the prototype runtime. V1 runtime code will consume
  # the typed `Command` value directly after stack-definition installation lands.
  @enforce_keys [:command]
  defstruct command: nil, args: [], interval_ms: 1_000, timeout_ms: 5_000

  @type runtime_command :: %__MODULE__{
          command: String.t(),
          args: [String.t()],
          interval_ms: pos_integer(),
          timeout_ms: pos_integer()
        }

  @doc false
  @spec decode(map(), Path.t(), String.t()) :: {:ok, t()} | {:error, Error.t()}
  def decode(health, path, process) do
    scope = "health for process #{inspect(process)}"

    with {:ok, type} <- required(health, "type", path, process, scope) do
      case type do
        "http" -> http(health, path, process, scope)
        "tcp" -> tcp(health, path, process, scope)
        "command" -> command(health, path, process, scope)
        _unsupported -> unsupported_type(type, path, process, scope)
      end
    end
  end

  @doc false
  @spec runtime_bridge(t() | nil) :: runtime_command() | nil
  def runtime_bridge(%Command{} = command) do
    %__MODULE__{
      command: command.command,
      args: command.args,
      interval_ms: command.interval_ms,
      timeout_ms: command.attempt_timeout_ms
    }
  end

  def runtime_bridge(_health), do: nil

  defp http(health, path, process, scope) do
    with :ok <-
           known_fields(
             health,
             ~w(type url statuses interval attempt_timeout),
             path,
             process,
             scope
           ),
         {:ok, url} <- required_string(health, "url", path, process, scope),
         {:ok, statuses} <- statuses(health, path, process),
         {:ok, interval_ms} <- duration(health, "interval", "1s", path, process),
         {:ok, attempt_timeout_ms} <-
           duration(health, "attempt_timeout", "5s", path, process) do
      {:ok,
       %Http{
         url: url,
         statuses: statuses,
         interval_ms: interval_ms,
         attempt_timeout_ms: attempt_timeout_ms
       }}
    end
  end

  defp tcp(health, path, process, scope) do
    with :ok <-
           known_fields(
             health,
             ~w(type port host interval attempt_timeout),
             path,
             process,
             scope
           ),
         {:ok, port} <- required(health, "port", path, process, scope),
         :ok <- port(port, path, process),
         {:ok, host} <- string(Map.get(health, "host", "127.0.0.1"), "host", path, process),
         {:ok, interval_ms} <- duration(health, "interval", "1s", path, process),
         {:ok, attempt_timeout_ms} <-
           duration(health, "attempt_timeout", "5s", path, process) do
      {:ok,
       %Tcp{
         host: host,
         port: port,
         interval_ms: interval_ms,
         attempt_timeout_ms: attempt_timeout_ms
       }}
    end
  end

  defp command(health, path, process, scope) do
    with :ok <-
           known_fields(
             health,
             ~w(type command args interval attempt_timeout),
             path,
             process,
             scope
           ),
         {:ok, command} <- required_string(health, "command", path, process, scope),
         {:ok, args} <- args(Map.get(health, "args", []), path, process),
         {:ok, interval_ms} <- duration(health, "interval", "1s", path, process),
         {:ok, attempt_timeout_ms} <-
           duration(health, "attempt_timeout", "5s", path, process) do
      {:ok,
       %Command{
         command: command,
         args: args,
         interval_ms: interval_ms,
         attempt_timeout_ms: attempt_timeout_ms
       }}
    end
  end

  defp unsupported_type(type, path, process, scope) do
    error(
      path,
      process,
      "type",
      "#{scope} has unsupported type #{inspect(type)}",
      "Set type to http, tcp, or command."
    )
  end

  defp required_string(document, field, path, process, scope) do
    with {:ok, value} <- required(document, field, path, process, scope) do
      string(value, field, path, process)
    end
  end

  defp string(value, field, path, process) do
    if is_binary(value) and value != "" and String.valid?(value) do
      {:ok, value}
    else
      error(
        path,
        process,
        field,
        "the #{field} field must be a non-empty UTF-8 string",
        "Set #{field} to a non-empty UTF-8 string."
      )
    end
  end

  defp args(values, path, process) do
    if is_list(values) and Enum.all?(values, &(is_binary(&1) and String.valid?(&1))) do
      {:ok, values}
    else
      error(
        path,
        process,
        "args",
        "the args field must be a list of UTF-8 strings",
        "Set args to a TOML string array."
      )
    end
  end

  defp statuses(health, path, process) do
    values = Map.get(health, "statuses", Enum.to_list(200..299))

    if is_list(values) and
         Enum.all?(values, &(is_integer(&1) and &1 >= 100 and &1 <= 599)) and
         length(values) == length(Enum.uniq(values)) do
      {:ok, values}
    else
      error(
        path,
        process,
        "statuses",
        "the statuses field must be a unique list of integers from 100 through 599",
        "Remove duplicates and use only HTTP status integers from 100 through 599."
      )
    end
  end

  defp port(value, _path, _process) when is_integer(value) and value >= 1 and value <= 65_535,
    do: :ok

  defp port(_value, path, process) do
    error(
      path,
      process,
      "port",
      "the port field must be an integer from 1 through 65535",
      "Set port to an integer from 1 through 65535."
    )
  end

  defp duration(health, field, default, path, process) do
    value = Map.get(health, field, default)

    case Validator.parse_duration(value, :timer) do
      {:ok, milliseconds} ->
        {:ok, milliseconds}

      {:error, reason} ->
        duration_error(reason, value, field, path, process)
    end
  end

  defp duration_error(reason, value, field, path, process) do
    detail =
      case reason do
        :invalid_format -> "must use ms, s, m, or h"
        :must_be_positive -> "must be positive"
        :retention_only_unit -> "cannot use d because days are valid only for retention"
        :outside_timer_range -> "exceeds 4_294_967_295 milliseconds"
      end

    error(
      path,
      process,
      field,
      "the #{field} field #{detail}; received #{inspect(value)}",
      "Use a positive duration that fits the timer range, such as \"1s\"."
    )
  end

  defp required(document, field, path, process, scope) do
    case Map.fetch(document, field) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        error(
          path,
          process,
          field,
          "#{scope} is missing required field #{inspect(field)}",
          "Add the #{field} field with the documented type."
        )
    end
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
