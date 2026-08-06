defmodule Pretzel.Config do
  @moduledoc """
  Loads and validates one Pretzel TOML configuration file.

  The decoded document remains string-keyed until validation produces one immutable
  stack definition. Configuration is data: loading never evaluates project code or
  passes command strings through a shell.
  """

  alias Pretzel.Config.Definition
  alias Pretzel.Config.Toml
  alias Pretzel.Config.Validator
  alias Pretzel.Error

  @doc """
  Reads one TOML file and returns its complete validated stack definition.

  Relative paths resolve from the invocation working directory. Recoverable decoder,
  schema, and graph failures return one actionable `Pretzel.Error`.
  """
  @spec load(Path.t()) :: {:ok, Definition.t()} | {:error, Error.t()}
  def load(path) when is_binary(path) do
    %{path: path, directory: directory} = Toml.resolve(path, File.cwd!())

    with {:ok, document} <- Toml.decode_file(path),
         {:ok, validated} <- Validator.validate_config(document, path, directory) do
      {:ok, Definition.new(path, directory, validated)}
    end
  end

  def load(path) do
    path = inspect(path)
    correction = "Pass a path string for a TOML configuration file."

    {:error,
     %Error{
       message: "#{path}: the configuration path must be a string. #{correction}",
       path: path,
       correction: correction
     }}
  end
end
