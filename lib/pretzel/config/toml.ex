defmodule Pretzel.Config.Toml do
  @moduledoc """
  Resolves configuration paths and decodes TOML documents.

  TOML is the only accepted project configuration format. This module reads a file
  and calls the non-raising decoder with string keys, so process names,
  environment names, and user values stay binaries and a document never creates an
  atom or runs code.

  The decoder rejects temporal values, infinite numbers, and not-a-number values.
  Every error names the absolute configuration path.
  """

  alias Pretzel.Error

  @default_file "pretzel.toml"

  @doc """
  Returns the default configuration path inside one directory.
  """
  @spec default_path(Path.t()) :: String.t()
  def default_path(directory) when is_binary(directory) do
    directory |> Path.expand() |> Path.join(@default_file)
  end

  @doc """
  Expands one selected configuration path.

  A relative path resolves against `directory`. The result names the canonical
  configuration path and the directory that contains it. Process working
  directories default to that directory.
  """
  @spec resolve(Path.t(), Path.t()) :: %{path: String.t(), directory: String.t()}
  def resolve(path, directory) when is_binary(path) and is_binary(directory) do
    expanded = Path.expand(path, Path.expand(directory))

    %{path: expanded, directory: Path.dirname(expanded)}
  end

  @doc """
  Reads and decodes one TOML file.

  Returns the string-keyed document, or one `Pretzel.Error` for the first
  deterministic problem.
  """
  @spec decode_file(Path.t()) :: {:ok, map()} | {:error, Error.t()}
  def decode_file(path) when is_binary(path) do
    with {:ok, contents} <- read(path),
         {:ok, document} <- decode(contents, path) do
      reject_unsupported(document, path)
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, contents} ->
        {:ok, contents}

      {:error, reason} ->
        {:error,
         %Error{
           message:
             "could not read the configuration file #{path}: #{:file.format_error(reason)}",
           path: path,
           correction: "Create a readable #{@default_file} file, or select one with --config."
         }}
    end
  end

  # `Toml.decode/2` keeps string keys by default. The `:filename` option puts the
  # absolute path inside the decoder message, and some duplicate-key errors carry
  # no line or column, so Pretzel does not promise source coordinates.
  defp decode(contents, path) do
    case Toml.decode(contents, keys: :strings, filename: path) do
      {:ok, document} when is_map(document) ->
        {:ok, document}

      {:error, {:invalid_toml, message}} ->
        {:error, invalid_toml(message, path)}

      {:error, message} when is_binary(message) ->
        {:error, invalid_toml(message, path)}
    end
  end

  defp invalid_toml(message, path) do
    %Error{
      message: "#{path} is not valid TOML: #{String.trim(message)}",
      path: path,
      correction: "Correct the TOML syntax. See https://toml.io/en/v1.0.0."
    }
  end

  # Section 7.2 rejects temporal values, infinite numbers, and not-a-number values.
  # The walk reports the first rejected value with its key path.
  defp reject_unsupported(document, path) do
    case find_unsupported(document, []) do
      nil ->
        {:ok, document}

      {field, description, correction} ->
        {:error, unsupported(field, description, correction, path)}
    end
  end

  defp unsupported(field, description, correction, path) do
    %Error{
      message: "#{path} uses an unsupported #{description} value at #{field}",
      path: path,
      field: field,
      correction: correction
    }
  end

  defp find_unsupported(value, trail) when is_map(value) and not is_struct(value) do
    value
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.find_value(fn {key, nested} -> find_unsupported(nested, [{:key, key} | trail]) end)
  end

  defp find_unsupported(values, trail) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.find_value(fn {nested, index} ->
      find_unsupported(nested, [{:index, index} | trail])
    end)
  end

  defp find_unsupported(%Date{}, trail), do: temporal(trail, "date")
  defp find_unsupported(%Time{}, trail), do: temporal(trail, "time")
  defp find_unsupported(%NaiveDateTime{}, trail), do: temporal(trail, "local date and time")
  defp find_unsupported(%DateTime{}, trail), do: temporal(trail, "offset date and time")

  defp find_unsupported(:infinity, trail), do: number(trail, "infinite")
  defp find_unsupported(:negative_infinity, trail), do: number(trail, "infinite")
  defp find_unsupported(:nan, trail), do: number(trail, "not-a-number")

  defp find_unsupported(_supported, _trail), do: nil

  defp temporal(trail, description) do
    {field_path(trail), description,
     "Quote the value when the intended value is a string, or use a duration such as \"30s\"."}
  end

  defp number(trail, description) do
    {field_path(trail), description, "Use a finite number."}
  end

  defp field_path(trail) do
    trail
    |> Enum.reverse()
    |> Enum.map_join(fn
      {:key, key} -> ".#{key}"
      {:index, index} -> "[#{index}]"
    end)
    |> String.trim_leading(".")
  end
end
