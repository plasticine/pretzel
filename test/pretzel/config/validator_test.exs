defmodule Pretzel.Config.ValidatorTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.HealthCheck.Command, as: HealthCommand
  alias Pretzel.Config.Process
  alias Pretzel.Config.ReadyCheck
  alias Pretzel.Config.ReadyCheck.Delay
  alias Pretzel.Config.Settings
  alias Pretzel.Config.Settings.Logs
  alias Pretzel.Config.Settings.Tui
  alias Pretzel.Config.Validator
  alias Pretzel.Error

  @moduletag :process_schema
  @path "/workspace/project/pretzel.toml"

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pretzel-validator-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(Path.join(directory, "services/web"))
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  describe "validate/3" do
    test "returns declaration-ordered process records with documented defaults", %{
      directory: directory
    } do
      document = %{
        "version" => 1,
        "processes" => [
          %{
            "name" => "database",
            "command" => "postgres",
            "ready" => %{"checks" => [delay_check()]}
          },
          %{
            "name" => "web",
            "command" => "mix",
            "args" => ["phx.server"],
            "cwd" => "services/web",
            "env" => %{"MIX_ENV" => "dev"},
            "unset_env" => ["DATABASE_URL"],
            "depends_on" => ["database"],
            "health" => %{"type" => "command", "command" => "health-tool"},
            "logs" => %{}
          }
        ],
        "settings" => %{}
      }

      assert {:ok, [database, web]} = Validator.validate(document, @path, directory)

      assert database == %Process{
               name: "database",
               command: "postgres",
               args: [],
               cwd: directory,
               env: %{},
               unset_env: [],
               depends_on: [],
               ready: %ReadyCheck{timeout_ms: 30_000, checks: [%Delay{duration_ms: 1_000}]},
               health: nil,
               logs: %Logs{}
             }

      assert web == %Process{
               name: "web",
               command: "mix",
               args: ["phx.server"],
               cwd: Path.join(directory, "services/web"),
               env: %{"MIX_ENV" => "dev"},
               unset_env: ["DATABASE_URL"],
               depends_on: ["database"],
               ready: nil,
               health: %HealthCommand{
                 command: "health-tool",
                 args: [],
                 interval_ms: 1_000,
                 attempt_timeout_ms: 5_000
               },
               logs: %Logs{},
               health_check: %HealthCheck{
                 command: "health-tool",
                 args: [],
                 interval_ms: 1_000,
                 timeout_ms: 5_000
               }
             }
    end

    test "requires version 1 and an ordered process array", %{directory: directory} do
      assert_error(Validator.validate(%{"processes" => []}, @path, directory), "version")

      assert_error(
        Validator.validate(%{"version" => 2, "processes" => []}, @path, directory),
        "version"
      )

      assert_error(
        Validator.validate(%{"version" => 1, "processes" => %{}}, @path, directory),
        "processes"
      )
    end

    test "requires process names and commands and validates optional field types", %{
      directory: directory
    } do
      assert_error(
        Validator.validate(
          %{"version" => 1, "processes" => [%{"command" => "mix"}]},
          @path,
          directory
        ),
        "name"
      )

      assert_error(
        Validator.validate(
          %{"version" => 1, "processes" => [%{"name" => "web"}]},
          @path,
          directory
        ),
        "command",
        "web"
      )

      for {field, value} <- [
            {"args", "phx.server"},
            {"cwd", 123},
            {"env", []},
            {"unset_env", "PORT"},
            {"depends_on", "database"},
            {"ready", []},
            {"health", []},
            {"logs", []}
          ] do
        document = valid_document() |> put_in(["processes", Access.at(0), field], value)
        assert_error(Validator.validate(document, @path, directory), field, "web")
      end
    end

    test "rejects non-table process entries and settings", %{directory: directory} do
      process_error =
        assert_error(
          Validator.validate(%{"version" => 1, "processes" => ["web"]}, @path, directory),
          "processes"
        )

      assert process_error.message =~ "index 0"

      assert_error(
        Validator.validate(
          %{"version" => 1, "processes" => [], "settings" => []},
          @path,
          directory
        ),
        "settings"
      )
    end

    test "validates strings inside process collections", %{directory: directory} do
      for {field, value} <- [
            {"command", ""},
            {"command", <<0xFF>>},
            {"args", ["valid", 123]},
            {"args", [<<0xFF>>]},
            {"env", %{123 => "value"}},
            {"env", %{"PORT" => 4000}},
            {"unset_env", [123]},
            {"depends_on", [<<0xFF>>]}
          ] do
        document = valid_document() |> put_in(["processes", Access.at(0), field], value)
        assert_error(Validator.validate(document, @path, directory), field, "web")
      end
    end

    test "reports unknown fields deterministically", %{directory: directory} do
      top_level = %{"version" => 1, "processes" => [], "zeta" => true, "alpha" => true}

      assert %Error{field: "alpha"} =
               assert_error(Validator.validate(top_level, @path, directory), "alpha")

      process = %{"name" => "web", "command" => "mix", "zeta" => true, "alpha" => true}
      document = %{"version" => 1, "processes" => [process]}

      assert %Error{field: "alpha", process: "web"} =
               assert_error(Validator.validate(document, @path, directory), "alpha", "web")
    end

    test "validates unique UTF-8 process names from 1 through 128 bytes", %{directory: directory} do
      accepted_name = String.duplicate("é", 64)

      assert {:ok, [%Process{name: ^accepted_name}]} =
               Validator.validate(process_document(accepted_name), @path, directory)

      for name <- ["", String.duplicate("a", 129), <<0xFF>>] do
        assert_error(Validator.validate(process_document(name), @path, directory), "name")
      end

      duplicate = %{"version" => 1, "processes" => [valid_process(), valid_process()]}
      assert_error(Validator.validate(duplicate, @path, directory), "name", "web")
    end

    test "resolves working directories from the configuration directory and requires them to exist",
         %{
           directory: directory
         } do
      document = put_in(valid_document(), ["processes", Access.at(0), "cwd"], "services/web")
      assert {:ok, [%Process{cwd: cwd}]} = Validator.validate(document, @path, directory)
      assert cwd == Path.join(directory, "services/web")

      missing = put_in(valid_document(), ["processes", Access.at(0), "cwd"], "missing")
      error = assert_error(Validator.validate(missing, @path, directory), "cwd", "web")
      assert error.message =~ "does not exist"

      File.write!(Path.join(directory, "not-a-directory"), "content")

      not_directory =
        put_in(valid_document(), ["processes", Access.at(0), "cwd"], "not-a-directory")

      error = assert_error(Validator.validate(not_directory, @path, directory), "cwd", "web")
      assert error.message =~ "not a directory"
    end

    test "preserves binary environment data and rejects env and unset_env overlap", %{
      directory: directory
    } do
      key = <<0xFF, "KEY">>
      value = <<0xFE, "VALUE">>

      document =
        valid_document()
        |> put_in(["processes", Access.at(0), "env"], %{key => value})
        |> put_in(["processes", Access.at(0), "unset_env"], [<<0xFD, "OTHER">>])

      assert {:ok, [%Process{env: %{^key => ^value}, unset_env: [<<0xFD, "OTHER">>]}]} =
               Validator.validate(document, @path, directory)

      conflict =
        valid_document()
        |> put_in(["processes", Access.at(0), "env"], %{"PORT" => "4000"})
        |> put_in(["processes", Access.at(0), "unset_env"], ["PORT"])

      error = assert_error(Validator.validate(conflict, @path, directory), "unset_env", "web")
      assert error.message =~ "PORT"
      assert error.message =~ "both"
    end

    test "keeps commands and arguments as separate executable data", %{directory: directory} do
      document = %{
        "version" => 1,
        "processes" => [
          %{
            "name" => "web",
            "command" => "echo value | cat",
            "args" => ["$HOME", ">", "output"]
          }
        ]
      }

      assert {:ok, [%Process{command: command, args: args}]} =
               Validator.validate(document, @path, directory)

      assert command == "echo value | cat"
      assert args == ["$HOME", ">", "output"]
    end

    test "requires readiness only for a process with dependants", %{directory: directory} do
      assert {:ok, [_leaf]} = Validator.validate(valid_document(), @path, directory)

      document = %{
        "version" => 1,
        "processes" => [
          %{"name" => "database", "command" => "postgres"},
          %{"name" => "web", "command" => "mix", "depends_on" => ["database"]}
        ]
      }

      error = assert_error(Validator.validate(document, @path, directory), "ready", "database")
      assert error.message =~ "web"
      assert error.message =~ "readiness"
    end
  end

  describe "readiness validation" do
    @describetag :readiness

    test "requires a positive bounded timeout and a non-empty ordered check list", %{
      directory: directory
    } do
      assert_error(Validator.validate(ready_document(%{}), @path, directory), "checks", "web")

      assert_error(
        Validator.validate(ready_document(%{"checks" => []}), @path, directory),
        "checks",
        "web"
      )

      for timeout <- ["0s", "1d", "4294967296ms"] do
        ready = %{"timeout" => timeout, "checks" => [delay_check()]}

        assert_error(
          Validator.validate(ready_document(ready), @path, directory),
          "timeout",
          "web"
        )
      end
    end

    test "requires readiness check tables with supported types", %{directory: directory} do
      assert_error(
        Validator.validate(ready_document(%{"checks" => ["delay"]}), @path, directory),
        "checks",
        "web"
      )

      assert_error(
        Validator.validate(ready_document(%{"checks" => [%{}]}), @path, directory),
        "type",
        "web"
      )

      assert_error(
        Validator.validate(
          ready_document(%{"checks" => [%{"type" => "udp"}]}),
          @path,
          directory
        ),
        "type",
        "web"
      )
    end

    test "requires each check type's fields and rejects inapplicable fields", %{
      directory: directory
    } do
      for {type, field} <- [
            {"delay", "duration"},
            {"output", "pattern"},
            {"http", "url"},
            {"tcp", "port"},
            {"command", "command"}
          ] do
        ready = %{"checks" => [%{"type" => type}]}
        assert_error(Validator.validate(ready_document(ready), @path, directory), field, "web")
      end

      invalid = %{
        "checks" => [
          %{"type" => "delay", "duration" => "1s", "zeta" => true, "alpha" => true}
        ]
      }

      error =
        assert_error(
          Validator.validate(ready_document(invalid), @path, directory),
          "alpha",
          "web"
        )

      assert error.message =~ "check at index 0"
    end

    test "allows delay only as the sole readiness check", %{directory: directory} do
      ready = %{
        "checks" => [
          delay_check(),
          %{"type" => "output", "pattern" => "ready"}
        ]
      }

      error =
        assert_error(Validator.validate(ready_document(ready), @path, directory), "checks", "web")

      assert error.message =~ "delay"
      assert error.message =~ "only"
    end

    test "compiles output patterns and reports invalid regular expressions", %{
      directory: directory
    } do
      ready = %{"checks" => [%{"type" => "output", "pattern" => "["}]}

      error =
        assert_error(
          Validator.validate(ready_document(ready), @path, directory),
          "pattern",
          "web"
        )

      assert error.message =~ "regular expression"
    end

    test "validates unique HTTP status codes from 100 through 599", %{directory: directory} do
      for statuses <- ["200", [200, "204"], [99], [600], [200, 200]] do
        ready = %{
          "checks" => [
            %{"type" => "http", "url" => "http://localhost/ready", "statuses" => statuses}
          ]
        }

        assert_error(
          Validator.validate(ready_document(ready), @path, directory),
          "statuses",
          "web"
        )
      end
    end

    test "validates TCP ports and non-empty probe identity strings", %{directory: directory} do
      for port <- [0, 65_536, "4000"] do
        ready = %{"checks" => [%{"type" => "tcp", "port" => port}]}
        assert_error(Validator.validate(ready_document(ready), @path, directory), "port", "web")
      end

      for check <- [
            %{"type" => "http", "url" => ""},
            %{"type" => "tcp", "port" => 4_000, "host" => ""},
            %{"type" => "command", "command" => ""}
          ] do
        field = check |> Enum.find(fn {_key, value} -> value == "" end) |> elem(0)
        ready = %{"checks" => [check]}
        assert_error(Validator.validate(ready_document(ready), @path, directory), field, "web")
      end
    end

    test "validates command arguments and every probe duration", %{directory: directory} do
      invalid_values = [
        {%{"type" => "command", "command" => "check", "args" => ["ok", 1]}, "args"},
        {%{"type" => "http", "url" => "http://localhost", "interval" => "0s"}, "interval"},
        {%{
           "type" => "http",
           "url" => "http://localhost",
           "request_timeout" => "1d"
         }, "request_timeout"},
        {%{"type" => "tcp", "port" => 4_000, "connect_timeout" => "4294967296ms"},
         "connect_timeout"},
        {%{"type" => "command", "command" => "check", "attempt_timeout" => "-1s"},
         "attempt_timeout"}
      ]

      for {check, field} <- invalid_values do
        ready = %{"checks" => [check]}
        assert_error(Validator.validate(ready_document(ready), @path, directory), field, "web")
      end
    end
  end

  describe "health and settings validation" do
    @describetag :settings

    test "requires supported health types and their type-specific fields", %{directory: directory} do
      for {health, field} <- [
            {%{}, "type"},
            {%{"type" => "output", "pattern" => "healthy"}, "type"},
            {%{"type" => "http"}, "url"},
            {%{"type" => "tcp"}, "port"},
            {%{"type" => "command"}, "command"}
          ] do
        document = put_in(valid_document(), ["processes", Access.at(0), "health"], health)
        assert_error(Validator.validate(document, @path, directory), field, "web")
      end
    end

    test "rejects unknown and type-inapplicable health fields deterministically", %{
      directory: directory
    } do
      health = %{
        "type" => "command",
        "command" => "check",
        "url" => "http://localhost",
        "zeta" => true,
        "alpha" => true
      }

      document = put_in(valid_document(), ["processes", Access.at(0), "health"], health)
      error = assert_error(Validator.validate(document, @path, directory), "alpha", "web")
      assert error.message =~ "health"
    end

    test "validates health status, port, arguments, and durations", %{directory: directory} do
      invalid_values = [
        {%{"type" => "http", "url" => "http://localhost", "statuses" => [200, 200]}, "statuses"},
        {%{"type" => "http", "url" => "http://localhost", "statuses" => [99]}, "statuses"},
        {%{"type" => "tcp", "port" => 0}, "port"},
        {%{"type" => "tcp", "port" => 65_536}, "port"},
        {%{"type" => "command", "command" => "check", "args" => [1]}, "args"},
        {%{"type" => "command", "command" => "check", "interval" => "0s"}, "interval"},
        {%{"type" => "command", "command" => "check", "attempt_timeout" => "1d"},
         "attempt_timeout"}
      ]

      for {health, field} <- invalid_values do
        document = put_in(valid_document(), ["processes", Access.at(0), "health"], health)
        assert_error(Validator.validate(document, @path, directory), field, "web")
      end
    end

    test "rejects unknown global settings in lexical order", %{directory: directory} do
      for settings <- [
            %{"zeta" => true, "alpha" => true},
            %{"logs" => %{"zeta" => true, "alpha" => true}},
            %{"tui" => %{"zeta" => true, "alpha" => true}}
          ] do
        document = %{"version" => 1, "processes" => [], "settings" => settings}
        assert_error(Validator.validate_config(document, @path, directory), "alpha")
      end
    end

    test "validates global log values and bounds", %{directory: directory} do
      for {field, value} <- [
            {"format", "yaml"},
            {"format", 1},
            {"time_retention", "0s"},
            {"time_retention", 1_000},
            {"time_retention", "4294967296ms"},
            {"line_retention", 0},
            {"line_retention", 1.5},
            {"max_line_bytes", 0},
            {"max_line_bytes", 65_537}
          ] do
        document = settings_document(%{"logs" => %{field => value}})
        assert_error(Validator.validate_config(document, @path, directory), field)
      end
    end

    test "validates process log overrides before producing effective settings", %{
      directory: directory
    } do
      for {field, value} <- [
            {"format", "yaml"},
            {"time_retention", "0s"},
            {"line_retention", 0},
            {"unexpected", true}
          ] do
        document =
          put_in(valid_document(), ["processes", Access.at(0), "logs"], %{field => value})

        assert_error(Validator.validate(document, @path, directory), field, "web")
      end

      document =
        put_in(
          valid_document(),
          ["processes", Access.at(0), "logs"],
          %{"max_line_bytes" => 32_768}
        )

      error =
        assert_error(Validator.validate(document, @path, directory), "max_line_bytes", "web")

      assert error.message =~ "unknown field"
    end

    test "accepts the documented default alias and every Elui built-in theme", %{
      directory: directory
    } do
      for theme <- ["default", "dark", "light", "high-contrast"] do
        document = settings_document(%{"tui" => %{"theme" => theme}})

        assert {:ok, %{settings: %Settings{tui: %Tui{theme: ^theme}}}} =
                 Validator.validate_config(document, @path, directory)
      end
    end

    test "rejects unknown TUI themes and non-string values", %{directory: directory} do
      for theme <- ["solarized", 1] do
        document = settings_document(%{"tui" => %{"theme" => theme}})
        assert_error(Validator.validate_config(document, @path, directory), "theme")
      end
    end
  end

  describe "parse_duration/2" do
    test "accepts millisecond through hour units for timers and days only for retention" do
      assert {:ok, 1} = Validator.parse_duration("1ms", :timer)
      assert {:ok, 2_000} = Validator.parse_duration("2s", :timer)
      assert {:ok, 180_000} = Validator.parse_duration("3m", :timer)
      assert {:ok, 14_400_000} = Validator.parse_duration("4h", :timer)
      assert {:ok, 86_400_000} = Validator.parse_duration("1d", :retention)
      assert {:error, :retention_only_unit} = Validator.parse_duration("1d", :timer)
    end

    test "rejects non-positive, malformed, and out-of-range durations" do
      assert {:error, :must_be_positive} = Validator.parse_duration("0s", :timer)
      assert {:error, :must_be_positive} = Validator.parse_duration("-1s", :timer)
      assert {:error, :invalid_format} = Validator.parse_duration("1.5s", :timer)
      assert {:error, :invalid_format} = Validator.parse_duration(1, :timer)
      assert {:ok, 4_294_967_295} = Validator.parse_duration("4294967295ms", :timer)
      assert {:error, :outside_timer_range} = Validator.parse_duration("4294967296ms", :timer)
      assert {:error, :outside_timer_range} = Validator.parse_duration("50d", :retention)
    end
  end

  defp valid_document, do: %{"version" => 1, "processes" => [valid_process()]}
  defp valid_process, do: %{"name" => "web", "command" => "mix"}
  defp delay_check, do: %{"type" => "delay", "duration" => "1s"}

  defp ready_document(ready) do
    %{
      "version" => 1,
      "processes" => [%{"name" => "web", "command" => "mix", "ready" => ready}]
    }
  end

  defp settings_document(settings) do
    %{"version" => 1, "processes" => [], "settings" => settings}
  end

  defp process_document(name),
    do: %{"version" => 1, "processes" => [%{"name" => name, "command" => "mix"}]}

  defp assert_error(result, field, process \\ nil) do
    assert {:error, %Error{} = error} = result
    assert error.path == @path
    assert error.field == field
    assert error.process == process
    assert is_binary(error.correction)
    assert error.correction != ""
    assert error.message =~ @path
    error
  end
end
