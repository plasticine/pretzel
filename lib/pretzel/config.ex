defmodule Pretzel.Config do
  @moduledoc """
  Loads and validates a trusted Pretzel config file.

  Config files execute as Elixir code with the same privileges as Pretzel. Only
  load files from trusted projects.
  """

  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.Process
  alias Pretzel.DependencyGraph
  alias Pretzel.Error

  @top_fields [:processes]
  @process_fields [:name, :command, :args, :cwd, :env, :depends_on, :health_check]
  @health_check_fields [:command, :args, :interval_ms, :timeout_ms]
  @max_health_timer_ms 4_294_967_295

  @enforce_keys [:path]
  defstruct path: nil, processes: []

  @type t :: %__MODULE__{path: String.t(), processes: [Process.t()]}

  @doc """
  Evaluates a trusted config file and returns its validated process records.

  Recoverable file, evaluation, and validation failures include the config
  location and a suggested correction.
  """
  @spec load(Path.t()) :: {:ok, t()} | {:error, Error.t()}
  def load(path) when is_binary(path) do
    path = Path.expand(path)
    config_dir = Path.dirname(path)

    with :ok <- validate_readable_file(path),
         {:ok, value} <- evaluate(path, config_dir),
         {:ok, processes} <- decode_config(value, path, config_dir) do
      {:ok, %__MODULE__{path: path, processes: processes}}
    end
  end

  def load(path) do
    path = inspect(path)

    error(
      path,
      nil,
      nil,
      "the config path must be a string",
      "Pass a path string for a trusted Elixir config file."
    )
  end

  defp validate_readable_file(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        case File.open(path, [:read], fn _file -> :ok end) do
          {:ok, :ok} -> :ok
          {:error, reason} -> unreadable_file_error(path, reason)
        end

      {:ok, _stat} ->
        unreadable_file_error(path, :einval)

      {:error, reason} ->
        unreadable_file_error(path, reason)
    end
  end

  defp unreadable_file_error(path, reason) do
    detail = "the config file cannot be read (#{format_file_reason(reason)})"

    error(
      path,
      nil,
      nil,
      detail,
      "Provide an existing readable config file."
    )
  end

  defp evaluate(path, config_dir) do
    try do
      {value, _binding} = Code.eval_file(path, config_dir)
      {:ok, value}
    rescue
      exception ->
        evaluation_error(path, Exception.message(exception))
    catch
      kind, reason ->
        evaluation_error(path, "#{kind}: #{inspect(reason)}")
    end
  end

  defp evaluation_error(path, reason) do
    error(
      path,
      nil,
      nil,
      "the config file could not be evaluated: #{reason}",
      "Fix the Elixir syntax or evaluation error in the config file."
    )
  end

  defp decode_config(value, path, _config_dir) when not is_map(value) do
    error(
      path,
      nil,
      nil,
      "the config file's last expression must be a map",
      "Return a map with a :processes list as the last expression."
    )
  end

  defp decode_config(config, path, config_dir) do
    with :ok <- validate_known_fields(config, @top_fields, path, nil, "top-level config"),
         {:ok, processes} <- required_field(config, :processes, path, nil, "top-level config"),
         :ok <- validate_process_list(processes, path),
         {:ok, processes} <- decode_processes(processes, path, config_dir),
         :ok <- validate_dependency_graph(processes, path) do
      {:ok, processes}
    end
  end

  defp validate_process_list(processes, _path) when is_list(processes), do: :ok

  defp validate_process_list(_processes, path) do
    error(
      path,
      nil,
      :processes,
      "the :processes field must be a list",
      "Set :processes to a declaration-ordered list of process maps."
    )
  end

  defp decode_processes(processes, path, config_dir) do
    processes
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn {raw_process, index},
                                                     {:ok, decoded, names} ->
      case decode_process(raw_process, index, path, config_dir) do
        {:ok, %Process{name: name} = process} ->
          if MapSet.member?(names, name) do
            {:halt, duplicate_name_error(path, name)}
          else
            {:cont, {:ok, [process | decoded], MapSet.put(names, name)}}
          end

        {:error, _error} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, decoded, _names} -> {:ok, Enum.reverse(decoded)}
      {:error, _error} = error -> error
    end
  end

  defp decode_process(process, index, path, _config_dir) when not is_map(process) do
    error(
      path,
      nil,
      :processes,
      "process at index #{index} must be a map",
      "Replace it with a map containing at least :name and :command."
    )
  end

  defp decode_process(process, index, path, config_dir) do
    process_name = known_process_name(process)
    scope = "process at index #{index}"

    with :ok <- validate_known_fields(process, @process_fields, path, process_name, scope),
         {:ok, name} <- required_field(process, :name, path, process_name, scope),
         :ok <- validate_name(name, path),
         {:ok, command} <- required_field(process, :command, path, name, scope),
         :ok <-
           validate_identity_string(
             command,
             path,
             name,
             :command,
             "an executable string",
             "the process :command field"
           ),
         :ok <- validate_string_list(Map.get(process, :args, []), path, name, :args),
         {:ok, cwd} <- validate_cwd(Map.get(process, :cwd, "."), path, name, config_dir),
         :ok <- validate_env(Map.get(process, :env, %{}), path, name),
         :ok <-
           validate_identity_string_list(
             Map.get(process, :depends_on, []),
             path,
             name,
             :depends_on
           ),
         {:ok, health_check} <-
           decode_health_check(Map.get(process, :health_check), path, name) do
      {:ok,
       %Process{
         name: name,
         command: command,
         args: Map.get(process, :args, []),
         cwd: cwd,
         env: Map.get(process, :env, %{}),
         depends_on: Map.get(process, :depends_on, []),
         health_check: health_check
       }}
    end
  end

  defp known_process_name(%{name: name}) when is_binary(name) do
    if name != "" and valid_identity_string?(name), do: name, else: nil
  end

  defp known_process_name(_process), do: nil

  defp validate_name(name, path) when is_binary(name) and byte_size(name) > 0 do
    validate_identity_text(name, path, nil, :name, "the process name")
  end

  defp validate_name(name, path) when is_binary(name) do
    error(
      path,
      nil,
      :name,
      "the process name must be a non-empty string",
      "Set :name to a unique non-empty string."
    )
  end

  defp validate_name(_name, path) do
    error(
      path,
      nil,
      :name,
      "the process name must be a string",
      "Set :name to a unique non-empty string."
    )
  end

  defp duplicate_name_error(path, name) do
    error(
      path,
      name,
      :name,
      "the process name must be unique",
      "Rename this process so every process has a unique name."
    )
  end

  defp decode_health_check(nil, _path, _process), do: {:ok, nil}

  defp decode_health_check(health_check, path, process) when is_map(health_check) do
    scope = "health check for process #{inspect(process)}"

    with :ok <-
           validate_known_fields(
             health_check,
             @health_check_fields,
             path,
             process,
             scope
           ),
         {:ok, command} <- required_field(health_check, :command, path, process, scope),
         :ok <-
           validate_identity_string(
             command,
             path,
             process,
             :command,
             "an executable string for the health check",
             "the health check :command field"
           ),
         :ok <-
           validate_string_list(Map.get(health_check, :args, []), path, process, :args, scope),
         :ok <-
           validate_positive_integer(
             Map.get(health_check, :interval_ms, 1_000),
             path,
             process,
             :interval_ms,
             scope
           ),
         :ok <-
           validate_positive_integer(
             Map.get(health_check, :timeout_ms, 1_000),
             path,
             process,
             :timeout_ms,
             scope
           ) do
      {:ok,
       %HealthCheck{
         command: command,
         args: Map.get(health_check, :args, []),
         interval_ms: Map.get(health_check, :interval_ms, 1_000),
         timeout_ms: Map.get(health_check, :timeout_ms, 1_000)
       }}
    end
  end

  defp decode_health_check(_health_check, path, process) do
    error(
      path,
      process,
      :health_check,
      "the :health_check field must be a map or nil",
      "Set :health_check to nil or a map containing at least :command."
    )
  end

  defp validate_known_fields(map, allowed_fields, path, process, scope) do
    case Enum.find(Map.keys(map), &(&1 not in allowed_fields)) do
      nil ->
        :ok

      field ->
        error(
          path,
          process,
          field,
          "#{scope} contains unknown field #{inspect(field)}",
          "Remove it and use only these atom keys: #{inspect(allowed_fields)}."
        )
    end
  end

  defp required_field(map, field, path, process, scope) do
    case Map.fetch(map, field) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        error(
          path,
          process,
          field,
          "#{scope} is missing required field #{inspect(field)}",
          "Add the #{inspect(field)} field with the documented type."
        )
    end
  end

  defp validate_string(value, _path, _process, _field, _description) when is_binary(value),
    do: :ok

  defp validate_string(_value, path, process, field, description) do
    error(
      path,
      process,
      field,
      "the #{inspect(field)} field must be #{description}",
      "Set #{inspect(field)} to #{description}."
    )
  end

  defp validate_identity_string(value, path, process, field, description, subject) do
    with :ok <- validate_string(value, path, process, field, description) do
      validate_identity_text(value, path, process, field, subject)
    end
  end

  defp validate_string_list(value, path, process, field, scope \\ "the process")

  defp validate_string_list(value, path, process, field, scope) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      validate_utf8_string_list(value, path, process, field, scope)
    else
      string_list_error(path, process, field, scope)
    end
  end

  defp validate_string_list(_value, path, process, field, scope) do
    string_list_error(path, process, field, scope)
  end

  defp string_list_error(path, process, field, scope) do
    error(
      path,
      process,
      field,
      "#{scope} #{inspect(field)} field must be a list of strings",
      "Set #{inspect(field)} to a list containing only strings."
    )
  end

  defp validate_utf8_string_list(value, path, process, field, scope) do
    case Enum.find_index(value, &(not String.valid?(&1))) do
      nil ->
        :ok

      index ->
        invalid_utf8_error(
          path,
          process,
          field,
          "#{scope} #{inspect(field)} field entry at index #{index}"
        )
    end
  end

  defp validate_identity_string_list(value, path, process, field) do
    with :ok <- validate_string_list(value, path, process, field) do
      case Enum.find_index(value, &terminal_control?/1) do
        nil ->
          :ok

        index ->
          terminal_control_error(
            path,
            process,
            field,
            "the process #{inspect(field)} field entry at index #{index}"
          )
      end
    end
  end

  defp validate_positive_integer(value, _path, _process, _field, _scope)
       when is_integer(value) and value > 0 and value <= @max_health_timer_ms,
       do: :ok

  defp validate_positive_integer(_value, path, process, field, scope) do
    error(
      path,
      process,
      field,
      "#{scope} #{inspect(field)} field must be a positive integer no greater than 4_294_967_295",
      "Set #{inspect(field)} to an integer from 1 through 4_294_967_295."
    )
  end

  defp validate_env(env, path, process) when is_map(env) do
    case Enum.find(env, fn {key, _value} -> not is_binary(key) end) do
      {key, _value} ->
        error(
          path,
          process,
          :env,
          "the :env field must use string keys; found #{inspect(key)}",
          "Change every environment key to a string."
        )

      nil ->
        with :ok <- validate_env_keys(env, path, process) do
          validate_env_values(env, path, process)
        end
    end
  end

  defp validate_env(_env, path, process) do
    error(
      path,
      process,
      :env,
      "the :env field must be a map",
      "Set :env to a map with string keys and string-or-nil values."
    )
  end

  defp validate_env_keys(env, path, process) do
    case Enum.find(Map.keys(env), &(not String.valid?(&1))) do
      nil -> :ok
      _invalid_env_key -> invalid_utf8_error(path, process, :env, "an :env key")
    end
  end

  defp validate_env_values(env, path, process) do
    case Enum.find(env, fn {_key, value} -> not (is_binary(value) or is_nil(value)) end) do
      {key, value} ->
        error(
          path,
          process,
          :env,
          "the :env field values must be strings or nil; #{inspect(key)} has #{inspect(value)}",
          "Change every environment value to a string or nil."
        )

      nil ->
        validate_env_utf8_values(env, path, process)
    end
  end

  defp validate_env_utf8_values(env, path, process) do
    case Enum.find(env, fn {_key, value} -> is_binary(value) and not String.valid?(value) end) do
      nil ->
        :ok

      {key, _value} ->
        invalid_utf8_error(path, process, :env, "the :env value for #{inspect(key)}")
    end
  end

  defp validate_cwd(cwd, path, process, config_dir) when is_binary(cwd) do
    with :ok <- validate_utf8(cwd, path, process, :cwd, "the :cwd field") do
      validate_cwd_path(cwd, path, process, config_dir)
    end
  end

  defp validate_cwd(_cwd, path, process, _config_dir) do
    error(
      path,
      process,
      :cwd,
      "the :cwd field must be a directory string",
      "Set :cwd to a directory path string relative to the config file."
    )
  end

  defp validate_cwd_path(cwd, path, process, config_dir) do
    resolved_cwd = Path.expand(cwd, config_dir)

    case File.stat(resolved_cwd) do
      {:ok, %File.Stat{type: :directory}} ->
        {:ok, resolved_cwd}

      {:ok, _stat} ->
        error(
          path,
          process,
          :cwd,
          "the working-directory path #{inspect(resolved_cwd)} is not a directory",
          "Set :cwd to an existing directory path relative to the config file."
        )

      {:error, :enoent} ->
        error(
          path,
          process,
          :cwd,
          "the working directory #{inspect(resolved_cwd)} does not exist",
          "Create the directory or set :cwd to an existing directory path."
        )

      {:error, reason} ->
        error(
          path,
          process,
          :cwd,
          "the working directory #{inspect(resolved_cwd)} is invalid (#{format_file_reason(reason)})",
          "Set :cwd to an existing accessible directory path."
        )
    end
  end

  defp validate_utf8(value, path, process, field, subject) do
    if String.valid?(value),
      do: :ok,
      else: invalid_utf8_error(path, process, field, subject)
  end

  defp validate_identity_text(value, path, process, field, subject) do
    with :ok <- validate_utf8(value, path, process, field, subject) do
      if terminal_control?(value),
        do: terminal_control_error(path, process, field, subject),
        else: :ok
    end
  end

  defp valid_identity_string?(value) do
    String.valid?(value) and not terminal_control?(value)
  end

  defp terminal_control?(value) do
    value
    |> String.to_charlist()
    |> Enum.any?(fn codepoint ->
      codepoint in 0x00..0x1F or codepoint in 0x7F..0x9F
    end)
  end

  defp invalid_utf8_error(path, process, field, subject) do
    error(
      path,
      process,
      field,
      "#{subject} must contain valid UTF-8",
      "Replace the invalid bytes in #{inspect(field)} with valid UTF-8 text."
    )
  end

  defp terminal_control_error(path, process, field, subject) do
    error(
      path,
      process,
      field,
      "#{subject} must not contain terminal control characters",
      "Remove terminal control characters (C0, DEL, and C1) from #{inspect(field)}."
    )
  end

  defp validate_dependency_graph(processes, path) do
    case DependencyGraph.new(processes) do
      {:ok, _graph} -> :ok
      {:error, reason} -> dependency_graph_error(reason, path)
    end
  end

  defp dependency_graph_error({:duplicate_process, name}, path) do
    duplicate_name_error(path, name)
  end

  defp dependency_graph_error({:duplicate_dependency, process, dependency}, path) do
    error(
      path,
      process,
      :depends_on,
      "dependency #{inspect(dependency)} appears more than once in :depends_on",
      "List each dependency name only once."
    )
  end

  defp dependency_graph_error({:missing_dependency, process, dependency}, path) do
    error(
      path,
      process,
      :depends_on,
      "dependency #{inspect(dependency)} is not configured",
      "Add a process named #{inspect(dependency)} or remove it from :depends_on."
    )
  end

  defp dependency_graph_error({:self_dependency, process}, path) do
    error(
      path,
      process,
      :depends_on,
      "the process cannot depend on itself",
      "Remove #{inspect(process)} from its own :depends_on list."
    )
  end

  defp dependency_graph_error({:cycle, [process | _rest] = cycle}, path) do
    error(
      path,
      process,
      :depends_on,
      "the dependency graph contains a cycle: #{Enum.join(cycle, " -> ")}",
      "Remove a :depends_on entry so the dependency graph is acyclic."
    )
  end

  defp dependency_graph_error(
         {:dependency_without_health_check, dependency, dependant},
         path
       ) do
    error(
      path,
      dependency,
      :health_check,
      "the process is depended on by #{inspect(dependant)} but does not define a health check",
      "Add a :health_check map so dependants can wait until this process is ready."
    )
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

  defp format_file_reason(:einval), do: "the path is not a regular file"
  defp format_file_reason(reason), do: reason |> :file.format_error() |> List.to_string()
end
