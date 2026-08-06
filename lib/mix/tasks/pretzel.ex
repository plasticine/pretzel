defmodule Mix.Tasks.Pretzel do
  @shortdoc "Runs the Pretzel development stack TUI"

  @moduledoc """
  Loads a trusted Pretzel config, starts its processes, and opens the TUI.

      mix pretzel
      mix pretzel --config examples/pretzel.toml

  The config defaults to `./pretzel.toml`. Unknown options and positional
  arguments are rejected before the application or terminal starts.
  """

  use Mix.Task

  alias Pretzel.Error

  @default_config "./pretzel.toml"
  @switches [config: :string]
  @usage "mix pretzel [--config PATH]"

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args), do: run(args, [])

  @doc false
  @spec run([String.t()], keyword()) :: :ok
  def run(args, runtime_opts) do
    case parse_args(args) do
      {:ok, path} -> run_stack(path, runtime_opts)
      {:error, message} -> Mix.raise(message)
    end
  end

  @doc false
  @spec parse_args([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def parse_args(args) do
    {options, positionals, invalid} = OptionParser.parse(args, strict: @switches)

    cond do
      invalid != [] ->
        {:error, invalid_options_message(invalid)}

      positionals != [] ->
        values = Enum.map_join(positionals, ", ", &inspect/1)
        {:error, "unexpected positional argument(s): #{values}; use #{@usage}"}

      true ->
        config_path(options)
    end
  end

  defp config_path(options) do
    case Keyword.fetch(options, :config) do
      :error -> {:ok, @default_config}
      {:ok, path} when is_binary(path) and path != "" -> {:ok, path}
      {:ok, _path} -> {:error, "--config requires a non-empty PATH; usage: #{@usage}"}
    end
  end

  defp invalid_options_message(invalid) do
    case Enum.find(invalid, fn {option, _value} -> option == "--config" end) do
      {"--config", nil} ->
        "--config requires PATH; usage: #{@usage}"

      nil ->
        options = Enum.map_join(invalid, ", ", fn {option, _value} -> option end)
        "unknown option(s): #{options}; usage: #{@usage}"
    end
  end

  defp run_stack(path, runtime_opts) do
    ensure_started = Keyword.get(runtime_opts, :ensure_started, &ensure_started/0)
    boundary = Keyword.get(runtime_opts, :boundary, Pretzel)
    runner = Keyword.get(runtime_opts, :runner, fn -> Elui.App.run(Pretzel.TUI) end)

    :ok = ensure_started.()

    case boundary.load(path) do
      :ok -> run_loaded_stack(boundary, runner)
      {:error, %Error{} = error} -> Mix.raise(error.message)
    end
  end

  defp run_loaded_stack(boundary, runner) do
    try do
      case boundary.start_all() do
        :ok ->
          runner.()
          :ok

        {:error, %Error{} = error} ->
          Mix.raise(error.message)
      end
    after
      boundary.shutdown()
    end
  end

  defp ensure_started do
    case Application.ensure_all_started(:pretzel) do
      {:ok, _applications} ->
        :ok

      {:error, {application, reason}} ->
        Mix.raise("could not start #{application}: #{inspect(reason)}")
    end
  end
end
