defmodule Pretzel.Config.Validator do
  @moduledoc false

  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.Process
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
         {:ok, ready} <- optional_table_value(raw, "ready", path, name, scope),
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
