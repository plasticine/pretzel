defmodule Pretzel.Config.Validator do
  @moduledoc false

  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.Process
  alias Pretzel.Config.ReadyCheck
  alias Pretzel.Config.ReadyCheck.Command
  alias Pretzel.Config.ReadyCheck.Delay
  alias Pretzel.Config.ReadyCheck.Http
  alias Pretzel.Config.ReadyCheck.Output
  alias Pretzel.Config.ReadyCheck.Tcp
  alias Pretzel.DependencyGraph
  alias Pretzel.Error

  @top_fields ~w(version processes settings)
  @process_fields ~w(name command args cwd env unset_env depends_on ready health logs)
  @max_timer_ms 4_294_967_295
  @duration_factors %{
    "ms" => 1,
    "s" => 1_000,
    "m" => 60_000,
    "h" => 3_600_000,
    "d" => 86_400_000
  }

  @type duration_context :: :timer | :retention
  @type duration_error ::
          :invalid_format
          | :must_be_positive
          | :retention_only_unit
          | :outside_timer_range

  @spec validate(term(), Path.t(), Path.t()) :: {:ok, [Process.t()]} | {:error, Error.t()}
  def validate(document, path, directory)
      when is_map(document) and is_binary(path) and is_binary(directory) do
    with :ok <- known_fields(document, @top_fields, path, nil, "top-level configuration"),
         {:ok, version} <- required(document, "version", path, nil, "top-level configuration"),
         :ok <- version(version, path),
         {:ok, processes} <- required(document, "processes", path, nil, "top-level configuration"),
         :ok <- process_array(processes, path),
         :ok <- optional_table(document, "settings", path, nil, "top-level configuration"),
         {:ok, processes} <- processes(processes, path, directory),
         :ok <- dependency_graph(processes, path) do
      {:ok, processes}
    end
  end

  def validate(_document, path, _directory) when is_binary(path) do
    error(
      path,
      nil,
      nil,
      "the decoded configuration must be a table",
      "Define version and processes as top-level TOML fields."
    )
  end

  @doc false
  @spec parse_duration(term(), duration_context()) ::
          {:ok, pos_integer()} | {:error, duration_error()}
  def parse_duration(value, context) when context in [:timer, :retention] do
    with true <- is_binary(value) and String.valid?(value),
         [_, amount, unit] <- Regex.run(~r/\A(-?\d+)(ms|s|m|h|d)\z/, value),
         {amount, ""} <- Integer.parse(amount),
         :ok <- positive_duration(amount),
         :ok <- allowed_duration_unit(unit, context),
         milliseconds = amount * Map.fetch!(@duration_factors, unit),
         :ok <- timer_range(milliseconds) do
      {:ok, milliseconds}
    else
      false -> {:error, :invalid_format}
      nil -> {:error, :invalid_format}
      {:error, reason} -> {:error, reason}
      {_amount, _rest} -> {:error, :invalid_format}
    end
  end

  defp positive_duration(amount) when amount > 0, do: :ok
  defp positive_duration(_amount), do: {:error, :must_be_positive}

  defp allowed_duration_unit("d", :timer), do: {:error, :retention_only_unit}
  defp allowed_duration_unit(_unit, _context), do: :ok

  defp timer_range(milliseconds) when milliseconds <= @max_timer_ms, do: :ok
  defp timer_range(_milliseconds), do: {:error, :outside_timer_range}

  defp version(1, _path), do: :ok

  defp version(_version, path) do
    error(
      path,
      nil,
      "version",
      "the version field must be the integer 1",
      "Set version = 1."
    )
  end

  defp process_array(processes, _path) when is_list(processes), do: :ok

  defp process_array(_processes, path) do
    error(
      path,
      nil,
      "processes",
      "the processes field must be an ordered array of tables",
      "Define each process with a [[processes]] table."
    )
  end

  defp processes(processes, path, directory) do
    processes
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn {raw, index}, {:ok, decoded, names} ->
      case process(raw, index, path, directory) do
        {:ok, %Process{name: name} = process} ->
          if MapSet.member?(names, name) do
            {:halt,
             error(
               path,
               name,
               "name",
               "the process name must be unique",
               "Rename this process so every process has a unique name."
             )}
          else
            {:cont, {:ok, [process | decoded], MapSet.put(names, name)}}
          end

        {:error, %Error{}} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, decoded, _names} -> {:ok, Enum.reverse(decoded)}
      {:error, %Error{}} = error -> error
    end
  end

  defp process(raw, index, path, _directory) when not is_map(raw) do
    error(
      path,
      nil,
      "processes",
      "process at index #{index} must be a table",
      "Replace it with a [[processes]] table containing name and command."
    )
  end

  defp process(raw, index, path, directory) do
    process_name = known_process_name(raw)
    scope = "process at index #{index}"

    with :ok <- known_fields(raw, @process_fields, path, process_name, scope),
         {:ok, name} <- required(raw, "name", path, process_name, scope),
         :ok <- process_name(name, path),
         {:ok, command} <- required(raw, "command", path, name, scope),
         :ok <- command(command, path, name),
         {:ok, args} <- utf8_string_list(raw, "args", [], path, name),
         {:ok, cwd} <- cwd(Map.get(raw, "cwd", "."), path, name, directory),
         {:ok, env} <- environment(raw, path, name),
         {:ok, unset_env} <- binary_list(raw, "unset_env", [], path, name),
         :ok <- environment_overlap(env, unset_env, path, name),
         {:ok, depends_on} <- utf8_string_list(raw, "depends_on", [], path, name),
         {:ok, ready} <- readiness(raw, path, name, scope),
         {:ok, health} <- optional_table_value(raw, "health", path, name, scope),
         {:ok, logs} <- optional_table_value(raw, "logs", path, name, scope),
         health_check = runtime_health_check(health) do
      {:ok,
       %Process{
         name: name,
         command: command,
         args: args,
         cwd: cwd,
         env: env,
         unset_env: unset_env,
         depends_on: depends_on,
         ready: ready,
         health: health,
         logs: logs,
         health_check: health_check
       }}
    end
  end

  defp known_process_name(%{"name" => name}) when is_binary(name) do
    if valid_process_name?(name), do: name
  end

  defp known_process_name(_raw), do: nil

  defp process_name(name, path) when is_binary(name) do
    if valid_process_name?(name) do
      :ok
    else
      error(
        path,
        nil,
        "name",
        "the process name must contain 1 through 128 valid UTF-8 bytes",
        "Set name to a unique UTF-8 string from 1 through 128 bytes."
      )
    end
  end

  defp process_name(_name, path) do
    error(
      path,
      nil,
      "name",
      "the process name must be a string",
      "Set name to a unique UTF-8 string from 1 through 128 bytes."
    )
  end

  defguardp valid_name_size(name) when byte_size(name) >= 1 and byte_size(name) <= 128

  defp valid_process_name?(name) when is_binary(name) and valid_name_size(name) do
    String.valid?(name) and not terminal_control?(name)
  end

  defp valid_process_name?(_name), do: false

  defp command(value, path, process) when is_binary(value) do
    if value != "" and String.valid?(value) do
      :ok
    else
      command_error(path, process)
    end
  end

  defp command(_value, path, process), do: command_error(path, process)

  defp command_error(path, process) do
    error(
      path,
      process,
      "command",
      "the command field must be a non-empty UTF-8 executable string",
      "Set command to an executable name or path. Arguments belong in args."
    )
  end

  defp utf8_string_list(raw, field, default, path, process) do
    case Map.get(raw, field, default) do
      values when is_list(values) ->
        case Enum.find_index(values, &(not (is_binary(&1) and String.valid?(&1)))) do
          nil ->
            {:ok, values}

          index ->
            string_list_error(path, process, field, "entry at index #{index} is not valid UTF-8")
        end

      _other ->
        string_list_error(path, process, field, "it is not a list of strings")
    end
  end

  defp string_list_error(path, process, field, detail) do
    error(
      path,
      process,
      field,
      "the #{field} field must be a list of UTF-8 strings; #{detail}",
      "Set #{field} to a TOML string array."
    )
  end

  defp binary_list(raw, field, default, path, process) do
    case Map.get(raw, field, default) do
      values when is_list(values) ->
        if Enum.all?(values, &is_binary/1) do
          {:ok, values}
        else
          error(
            path,
            process,
            field,
            "the #{field} field must contain only string values",
            "Set #{field} to a TOML string array."
          )
        end

      _other ->
        error(
          path,
          process,
          field,
          "the #{field} field must be a list of strings",
          "Set #{field} to a TOML string array."
        )
    end
  end

  defp cwd(value, path, process, directory) when is_binary(value) do
    if String.valid?(value) do
      cwd_path(Path.expand(value, directory), path, process)
    else
      cwd_error(path, process, "the cwd field must contain valid UTF-8")
    end
  end

  defp cwd(_value, path, process, _directory) do
    cwd_error(path, process, "the cwd field must be a directory string")
  end

  defp cwd_path(resolved, path, process) do
    case File.stat(resolved) do
      {:ok, %File.Stat{type: :directory}} ->
        {:ok, resolved}

      {:ok, _stat} ->
        cwd_error(
          path,
          process,
          "the working-directory path #{inspect(resolved)} is not a directory"
        )

      {:error, :enoent} ->
        cwd_error(path, process, "the working directory #{inspect(resolved)} does not exist")

      {:error, reason} ->
        cwd_error(
          path,
          process,
          "the working directory #{inspect(resolved)} is invalid (#{:file.format_error(reason)})"
        )
    end
  end

  defp cwd_error(path, process, detail) do
    error(
      path,
      process,
      "cwd",
      detail,
      "Set cwd to an existing directory path relative to the configuration file."
    )
  end

  defp environment(raw, path, process) do
    case Map.get(raw, "env", %{}) do
      env when is_map(env) -> validate_environment_entries(env, path, process)
      _other -> environment_error(path, process, "the env field must be a table")
    end
  end

  defp validate_environment_entries(env, path, process) do
    case Enum.find(sorted_entries(env), fn {key, value} ->
           not (is_binary(key) and is_binary(value))
         end) do
      nil ->
        {:ok, env}

      {key, _value} ->
        environment_error(
          path,
          process,
          "env entry #{inspect(key)} must use string key and value data"
        )
    end
  end

  defp environment_error(path, process, detail) do
    error(
      path,
      process,
      "env",
      detail,
      "Set env to a TOML table with string keys and string values."
    )
  end

  defp environment_overlap(env, unset_env, path, process) do
    case unset_env |> Enum.filter(&Map.has_key?(env, &1)) |> Enum.sort() |> List.first() do
      nil ->
        :ok

      name ->
        error(
          path,
          process,
          "unset_env",
          "environment name #{inspect(name)} occurs in both env and unset_env",
          "Remove #{inspect(name)} from either env or unset_env."
        )
    end
  end

  defp readiness(document, path, process, scope) do
    case Map.fetch(document, "ready") do
      :error ->
        {:ok, nil}

      {:ok, ready} when is_map(ready) ->
        decode_readiness(ready, path, process)

      {:ok, _value} ->
        error(
          path,
          process,
          "ready",
          "#{scope} field \"ready\" must be a table",
          "Define ready as a TOML table or remove it."
        )
    end
  end

  defp decode_readiness(ready, path, process) do
    scope = "readiness for process #{inspect(process)}"

    with :ok <- known_fields(ready, ~w(timeout checks), path, process, scope),
         {:ok, timeout_ms} <-
           duration_field(ready, "timeout", "30s", path, process, scope),
         {:ok, checks} <- required(ready, "checks", path, process, scope),
         {:ok, checks} <- readiness_checks(checks, path, process),
         :ok <- delay_combination(checks, path, process) do
      {:ok, %ReadyCheck{timeout_ms: timeout_ms, checks: checks}}
    end
  end

  defp readiness_checks(checks, path, process) when is_list(checks) and checks != [] do
    checks
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {check, index}, {:ok, decoded} ->
      case readiness_check(check, index, path, process) do
        {:ok, check} -> {:cont, {:ok, [check | decoded]}}
        {:error, %Error{}} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, decoded} -> {:ok, Enum.reverse(decoded)}
      {:error, %Error{}} = error -> error
    end
  end

  defp readiness_checks(_checks, path, process) do
    error(
      path,
      process,
      "checks",
      "readiness checks must be a non-empty ordered array of tables",
      "Add at least one [[processes.ready.checks]] table."
    )
  end

  defp readiness_check(check, index, path, process) when is_map(check) do
    scope = "readiness check at index #{index}"

    with {:ok, type} <- required(check, "type", path, process, scope) do
      case type do
        "delay" -> delay_check(check, path, process, scope)
        "output" -> output_check(check, path, process, scope)
        "http" -> http_check(check, path, process, scope)
        "tcp" -> tcp_check(check, path, process, scope)
        "command" -> command_check(check, path, process, scope)
        _unsupported -> unsupported_check_type(type, path, process, scope)
      end
    end
  end

  defp readiness_check(_check, index, path, process) do
    error(
      path,
      process,
      "checks",
      "readiness check at index #{index} must be a table",
      "Define each check with a [[processes.ready.checks]] table."
    )
  end

  defp unsupported_check_type(type, path, process, scope) do
    error(
      path,
      process,
      "type",
      "#{scope} has unsupported type #{inspect(type)}",
      "Set type to delay, output, http, tcp, or command."
    )
  end

  defp delay_check(check, path, process, scope) do
    with :ok <- known_fields(check, ~w(type duration), path, process, scope),
         {:ok, duration_ms} <- required_duration(check, "duration", path, process, scope) do
      {:ok, %Delay{duration_ms: duration_ms}}
    end
  end

  defp output_check(check, path, process, scope) do
    with :ok <- known_fields(check, ~w(type pattern), path, process, scope),
         {:ok, pattern} <- required_utf8_string(check, "pattern", path, process, scope, false),
         {:ok, pattern} <- compile_pattern(pattern, path, process) do
      {:ok, %Output{pattern: pattern}}
    end
  end

  defp http_check(check, path, process, scope) do
    with :ok <-
           known_fields(
             check,
             ~w(type url statuses interval request_timeout),
             path,
             process,
             scope
           ),
         {:ok, url} <- required_utf8_string(check, "url", path, process, scope, true),
         {:ok, statuses} <- http_statuses(check, path, process),
         {:ok, interval_ms} <-
           duration_field(check, "interval", "500ms", path, process, scope),
         {:ok, request_timeout_ms} <-
           duration_field(check, "request_timeout", "5s", path, process, scope) do
      {:ok,
       %Http{
         url: url,
         statuses: statuses,
         interval_ms: interval_ms,
         request_timeout_ms: request_timeout_ms
       }}
    end
  end

  defp tcp_check(check, path, process, scope) do
    with :ok <-
           known_fields(
             check,
             ~w(type port host interval connect_timeout),
             path,
             process,
             scope
           ),
         {:ok, port} <- required(check, "port", path, process, scope),
         :ok <- tcp_port(port, path, process),
         {:ok, host} <- optional_utf8_string(check, "host", "127.0.0.1", path, process, scope),
         {:ok, interval_ms} <-
           duration_field(check, "interval", "500ms", path, process, scope),
         {:ok, connect_timeout_ms} <-
           duration_field(check, "connect_timeout", "5s", path, process, scope) do
      {:ok,
       %Tcp{
         host: host,
         port: port,
         interval_ms: interval_ms,
         connect_timeout_ms: connect_timeout_ms
       }}
    end
  end

  defp command_check(check, path, process, scope) do
    with :ok <-
           known_fields(
             check,
             ~w(type command args interval attempt_timeout),
             path,
             process,
             scope
           ),
         {:ok, command} <-
           required_utf8_string(check, "command", path, process, scope, true),
         {:ok, args} <- utf8_string_list(check, "args", [], path, process),
         {:ok, interval_ms} <-
           duration_field(check, "interval", "500ms", path, process, scope),
         {:ok, attempt_timeout_ms} <-
           duration_field(check, "attempt_timeout", "5s", path, process, scope) do
      {:ok,
       %Command{
         command: command,
         args: args,
         interval_ms: interval_ms,
         attempt_timeout_ms: attempt_timeout_ms
       }}
    end
  end

  defp required_duration(document, field, path, process, scope) do
    with {:ok, value} <- required(document, field, path, process, scope) do
      duration_value(value, field, path, process)
    end
  end

  defp duration_field(document, field, default, path, process, _scope) do
    document
    |> Map.get(field, default)
    |> duration_value(field, path, process)
  end

  defp duration_value(value, field, path, process) do
    case parse_duration(value, :timer) do
      {:ok, milliseconds} ->
        {:ok, milliseconds}

      {:error, reason} ->
        duration_error(reason, value, field, path, process)
    end
  end

  defp duration_error(reason, value, field, path, process) do
    detail =
      case reason do
        :invalid_format ->
          "the #{field} field must be a duration string using ms, s, m, or h"

        :must_be_positive ->
          "the #{field} field must be a positive duration"

        :retention_only_unit ->
          "the #{field} field cannot use d because days are valid only for retention"

        :outside_timer_range ->
          "the #{field} field exceeds the supported timer range of 4_294_967_295 milliseconds"
      end

    error(
      path,
      process,
      field,
      "#{detail}; received #{inspect(value)}",
      "Use a positive duration that fits the timer range, such as \"500ms\" or \"30s\"."
    )
  end

  defp required_utf8_string(document, field, path, process, scope, nonempty?) do
    with {:ok, value} <- required(document, field, path, process, scope) do
      utf8_string(value, field, path, process, nonempty?)
    end
  end

  defp optional_utf8_string(document, field, default, path, process, _scope) do
    document
    |> Map.get(field, default)
    |> utf8_string(field, path, process, true)
  end

  defp utf8_string(value, field, path, process, nonempty?) do
    if is_binary(value) and String.valid?(value) and (not nonempty? or value != "") do
      {:ok, value}
    else
      requirement = if nonempty?, do: "a non-empty UTF-8 string", else: "a UTF-8 string"

      error(
        path,
        process,
        field,
        "the #{field} field must be #{requirement}",
        "Set #{field} to #{requirement}."
      )
    end
  end

  defp compile_pattern(pattern, path, process) do
    case Regex.compile(pattern) do
      {:ok, compiled} ->
        {:ok, compiled}

      {:error, reason} ->
        error(
          path,
          process,
          "pattern",
          "the pattern field is not a valid regular expression: #{inspect(reason)}",
          "Set pattern to a valid Elixir regular expression."
        )
    end
  end

  defp http_statuses(check, path, process) do
    statuses = Map.get(check, "statuses", Enum.to_list(200..299))

    if is_list(statuses) and
         Enum.all?(statuses, &(is_integer(&1) and &1 >= 100 and &1 <= 599)) and
         length(statuses) == length(Enum.uniq(statuses)) do
      {:ok, statuses}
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

  defp tcp_port(port, _path, _process) when is_integer(port) and port >= 1 and port <= 65_535,
    do: :ok

  defp tcp_port(_port, path, process) do
    error(
      path,
      process,
      "port",
      "the port field must be an integer from 1 through 65535",
      "Set port to an integer from 1 through 65535."
    )
  end

  defp delay_combination([%Delay{}], _path, _process), do: :ok

  defp delay_combination(checks, path, process) do
    if Enum.any?(checks, &match?(%Delay{}, &1)) do
      error(
        path,
        process,
        "checks",
        "a delay check is valid only as the sole readiness check",
        "Remove the other checks or replace delay with a non-delay check."
      )
    else
      :ok
    end
  end

  # The prototype stack still runs command health checks. Keep that runtime green
  # until V1-09 replaces this bridge with the complete typed health schema.
  defp runtime_health_check(
         %{
           "type" => "command",
           "command" => command
         } = health
       )
       when is_binary(command) do
    args = Map.get(health, "args", [])

    with true <- command != "" and String.valid?(command),
         true <- is_list(args) and Enum.all?(args, &(is_binary(&1) and String.valid?(&1))),
         {:ok, interval_ms} <- parse_duration(Map.get(health, "interval", "1s"), :timer),
         {:ok, timeout_ms} <-
           parse_duration(Map.get(health, "attempt_timeout", "5s"), :timer) do
      %HealthCheck{
        command: command,
        args: args,
        interval_ms: interval_ms,
        timeout_ms: timeout_ms
      }
    else
      _invalid_or_deferred -> nil
    end
  end

  defp runtime_health_check(_health), do: nil

  defp optional_table(document, field, path, process, scope) do
    case optional_table_value(document, field, path, process, scope) do
      {:ok, _value} -> :ok
      {:error, %Error{}} = error -> error
    end
  end

  defp optional_table_value(document, field, path, process, scope) do
    case Map.fetch(document, field) do
      :error ->
        {:ok, nil}

      {:ok, value} when is_map(value) ->
        {:ok, value}

      {:ok, _value} ->
        error(
          path,
          process,
          field,
          "#{scope} field #{inspect(field)} must be a table",
          "Define #{field} as a TOML table or remove it."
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

  defp dependency_graph(processes, path) do
    case DependencyGraph.new(processes) do
      {:ok, _graph} -> :ok
      {:error, reason} -> dependency_graph_error(reason, path)
    end
  end

  defp dependency_graph_error({:duplicate_process, name}, path) do
    error(path, name, "name", "the process name must be unique", "Rename this process.")
  end

  defp dependency_graph_error({:duplicate_dependency, process, dependency}, path) do
    error(
      path,
      process,
      "depends_on",
      "dependency #{inspect(dependency)} occurs more than once",
      "List each dependency name only once."
    )
  end

  defp dependency_graph_error({:missing_dependency, process, dependency}, path) do
    error(
      path,
      process,
      "depends_on",
      "dependency #{inspect(dependency)} is not configured",
      "Add a process named #{inspect(dependency)} or remove it from depends_on."
    )
  end

  defp dependency_graph_error({:self_dependency, process}, path) do
    error(
      path,
      process,
      "depends_on",
      "the process cannot depend on itself",
      "Remove #{inspect(process)} from its depends_on list."
    )
  end

  defp dependency_graph_error({:cycle, [process | _rest] = cycle}, path) do
    error(
      path,
      process,
      "depends_on",
      "the dependency graph contains a cycle: #{Enum.join(cycle, " -> ")}",
      "Remove a depends_on entry so the dependency graph is acyclic."
    )
  end

  defp dependency_graph_error({:dependency_without_readiness, dependency, dependant}, path) do
    error(
      path,
      dependency,
      "ready",
      "the process is depended on by #{inspect(dependant)} but does not define readiness",
      "Add a ready table so dependants can wait until this process is ready."
    )
  end

  defp sorted_entries(map) do
    Enum.sort_by(map, fn {key, _value} -> :erlang.term_to_binary(key) end)
  end

  defp terminal_control?(value) do
    value
    |> String.to_charlist()
    |> Enum.any?(fn codepoint -> codepoint in 0x00..0x1F or codepoint in 0x7F..0x9F end)
  end

  defp error(path, process, field, detail, correction) do
    process_location = if is_nil(process), do: nil, else: "process #{inspect(process)}"
    field_location = if is_nil(field), do: nil, else: "field #{inspect(field)}"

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
