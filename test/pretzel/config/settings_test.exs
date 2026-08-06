defmodule Pretzel.Config.SettingsTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config
  alias Pretzel.Config.Definition
  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.HealthCheck.Command
  alias Pretzel.Config.HealthCheck.Http
  alias Pretzel.Config.HealthCheck.Tcp
  alias Pretzel.Config.Process
  alias Pretzel.Config.Settings
  alias Pretzel.Config.Settings.Logs
  alias Pretzel.Config.Settings.Tui
  alias Pretzel.Config.Validator

  @path "/workspace/project/pretzel.toml"

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-settings-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  test "applies complete global settings and process log defaults", %{directory: directory} do
    path = Path.join(directory, "pretzel.toml")
    File.write!(path, "version = 1\n[[processes]]\nname = \"web\"\ncommand = \"server\"\n")

    assert {:ok, %Definition{settings: settings, processes: [process]}} = Config.load(path)

    assert settings == %Settings{
             logs: %Logs{
               format: :text,
               time_retention_ms: 604_800_000,
               line_retention: 10_000,
               max_line_bytes: 16_384
             },
             tui: %Tui{theme: "default"}
           }

    assert process.logs == settings.logs
  end

  test "process log overrides inherit a complete effective global configuration", %{
    directory: directory
  } do
    path = Path.join(directory, "pretzel.toml")

    File.write!(path, """
    version = 1

    [settings.logs]
    format = "json"
    time_retention = "12h"
    line_retention = 20000
    max_line_bytes = 32768

    [settings.tui]
    theme = "high-contrast"

    [[processes]]
    name = "web"
    command = "server"

    [processes.logs]
    format = "logfmt"
    line_retention = 500
    """)

    assert {:ok, %Definition{settings: settings, processes: [%Process{} = process]}} =
             Config.load(path)

    assert settings.logs == %Logs{
             format: :json,
             time_retention_ms: 43_200_000,
             line_retention: 20_000,
             max_line_bytes: 32_768
           }

    assert settings.tui == %Tui{theme: "high-contrast"}

    assert process.logs == %Logs{
             format: :logfmt,
             time_retention_ms: 43_200_000,
             line_retention: 500,
             max_line_bytes: 32_768
           }
  end

  test "decodes typed HTTP, TCP, and command health checks with documented defaults", %{
    directory: directory
  } do
    document = %{
      "version" => 1,
      "processes" => [
        %{
          "name" => "http",
          "command" => "server",
          "health" => %{"type" => "http", "url" => "http://localhost/health"}
        },
        %{
          "name" => "tcp",
          "command" => "server",
          "health" => %{"type" => "tcp", "port" => 5432}
        },
        %{
          "name" => "command",
          "command" => "server",
          "health" => %{"type" => "command", "command" => "health-tool"}
        }
      ]
    }

    assert {:ok, [http_process, tcp_process, command_process]} =
             Validator.validate(document, @path, directory)

    assert http_process.health == %Http{
             url: "http://localhost/health",
             statuses: Enum.to_list(200..299),
             interval_ms: 1_000,
             attempt_timeout_ms: 5_000
           }

    assert tcp_process.health == %Tcp{
             host: "127.0.0.1",
             port: 5432,
             interval_ms: 1_000,
             attempt_timeout_ms: 5_000
           }

    assert command_process.health == %Command{
             command: "health-tool",
             args: [],
             interval_ms: 1_000,
             attempt_timeout_ms: 5_000
           }
  end

  test "accepts inclusive health and line-size boundaries", %{directory: directory} do
    document = %{
      "version" => 1,
      "processes" => [
        %{
          "name" => "http",
          "command" => "server",
          "health" => %{
            "type" => "http",
            "url" => "http://localhost/health",
            "statuses" => [100, 599]
          }
        },
        %{
          "name" => "tcp-low",
          "command" => "server",
          "health" => %{"type" => "tcp", "port" => 1}
        },
        %{
          "name" => "tcp-high",
          "command" => "server",
          "health" => %{"type" => "tcp", "port" => 65_535}
        }
      ]
    }

    assert {:ok, [http, tcp_low, tcp_high]} = Validator.validate(document, @path, directory)
    assert %Http{statuses: [100, 599]} = http.health
    assert %Tcp{port: 1} = tcp_low.health
    assert %Tcp{port: 65_535} = tcp_high.health

    for max_line_bytes <- [1, 65_536] do
      settings_document = %{
        "version" => 1,
        "processes" => [],
        "settings" => %{"logs" => %{"max_line_bytes" => max_line_bytes}}
      }

      assert {:ok, %{settings: %Settings{logs: %Logs{max_line_bytes: ^max_line_bytes}}}} =
               Validator.validate_config(settings_document, @path, directory)
    end
  end

  test "preserves explicit health options and separate command arguments", %{directory: directory} do
    document = %{
      "version" => 1,
      "processes" => [
        %{
          "name" => "http",
          "command" => "server",
          "health" => %{
            "type" => "http",
            "url" => "https://localhost/health",
            "statuses" => [204, 200],
            "interval" => "2s",
            "attempt_timeout" => "3s"
          }
        },
        %{
          "name" => "tcp",
          "command" => "server",
          "health" => %{
            "type" => "tcp",
            "host" => "::1",
            "port" => 4000,
            "interval" => "3s",
            "attempt_timeout" => "4s"
          }
        },
        %{
          "name" => "command",
          "command" => "server",
          "health" => %{
            "type" => "command",
            "command" => "echo healthy | cat",
            "args" => ["$HOME", ">", "output"],
            "interval" => "4s",
            "attempt_timeout" => "5s"
          }
        }
      ]
    }

    assert {:ok, [http_process, tcp_process, command_process]} =
             Validator.validate(document, @path, directory)

    assert %Http{statuses: [204, 200], interval_ms: 2_000, attempt_timeout_ms: 3_000} =
             http_process.health

    assert %Tcp{host: "::1", port: 4000, interval_ms: 3_000, attempt_timeout_ms: 4_000} =
             tcp_process.health

    assert %Command{
             command: "echo healthy | cat",
             args: ["$HOME", ">", "output"],
             interval_ms: 4_000,
             attempt_timeout_ms: 5_000
           } = command_process.health

    assert %HealthCheck{} = command_process.health_check
  end
end
