defmodule Pretzel.ConfigTest do
  use ExUnit.Case, async: true

  alias Pretzel.Config
  alias Pretzel.Config.HealthCheck
  alias Pretzel.Config.Process
  alias Pretzel.Error

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "pretzel-config-test-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    %{tmp_dir: tmp_dir}
  end

  describe "load/1" do
    test "evaluates trusted Elixir and returns ordered typed structs with defaults", %{
      tmp_dir: tmp_dir
    } do
      service_dir = Path.join(tmp_dir, "services/web")
      File.mkdir_p!(service_dir)
      marker_path = Path.join(tmp_dir, "evaluated")

      config = %{
        processes: [
          %{
            name: "database",
            command: "postgres",
            health_check: %{command: "pg_isready"}
          },
          %{
            name: "web",
            command: "mix",
            args: ["phx.server"],
            cwd: "services/web",
            env: %{"MIX_ENV" => "dev", "OPTIONAL" => nil},
            depends_on: ["database"],
            health_check: %{
              command: "curl",
              args: ["--fail", "http://localhost:4000"],
              interval_ms: 250,
              timeout_ms: 500
            }
          }
        ]
      }

      path =
        write_source(
          tmp_dir,
          "File.write!(#{inspect(marker_path)}, \"evaluated\")\n#{inspect(config, pretty: true, limit: :infinity)}"
        )

      assert {:ok, loaded} = Config.load(path)
      assert File.read!(marker_path) == "evaluated"
      assert loaded.__struct__ == Config
      assert loaded.path == Path.expand(path)

      assert [database, web] = loaded.processes

      assert database == %{
               __struct__: Process,
               name: "database",
               command: "postgres",
               args: [],
               cwd: tmp_dir,
               env: %{},
               depends_on: [],
               health_check: %{
                 __struct__: HealthCheck,
                 command: "pg_isready",
                 args: [],
                 interval_ms: 1_000,
                 timeout_ms: 1_000
               }
             }

      assert web == %{
               __struct__: Process,
               name: "web",
               command: "mix",
               args: ["phx.server"],
               cwd: service_dir,
               env: %{"MIX_ENV" => "dev", "OPTIONAL" => nil},
               depends_on: ["database"],
               health_check: %{
                 __struct__: HealthCheck,
                 command: "curl",
                 args: ["--fail", "http://localhost:4000"],
                 interval_ms: 250,
                 timeout_ms: 500
               }
             }
    end

    test "applies health-check defaults", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [
            %{
              name: "web",
              command: "mix",
              health_check: %{command: "curl"}
            }
          ]
        })

      assert {:ok, loaded} = Config.load(path)
      assert [process] = loaded.processes

      assert process.health_check == %{
               __struct__: HealthCheck,
               command: "curl",
               args: [],
               interval_ms: 1_000,
               timeout_ms: 1_000
             }
    end

    test "rejects duplicate dependency names", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [
            %{
              name: "database",
              command: "postgres",
              health_check: %{command: "pg_isready"}
            },
            %{name: "web", command: "mix", depends_on: ["database", "database"]}
          ]
        })

      error = assert_error(Config.load(path), path, "web", :depends_on)

      assert error.message =~ "database"
      assert error.message =~ "more than once"
    end

    test "rejects missing dependency targets", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [%{name: "web", command: "mix", depends_on: ["database"]}]
        })

      error = assert_error(Config.load(path), path, "web", :depends_on)

      assert error.message =~ "database"
      assert error.message =~ "not configured"
    end

    test "rejects self-dependencies", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [
            %{
              name: "web",
              command: "mix",
              depends_on: ["web"],
              health_check: %{command: "curl"}
            }
          ]
        })

      error = assert_error(Config.load(path), path, "web", :depends_on)

      assert error.message =~ "itself"
    end

    test "rejects dependency cycles", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [
            %{
              name: "database",
              command: "postgres",
              depends_on: ["api"],
              health_check: %{command: "pg_isready"}
            },
            %{
              name: "api",
              command: "mix",
              depends_on: ["web"],
              health_check: %{command: "curl"}
            },
            %{
              name: "web",
              command: "mix",
              depends_on: ["database"],
              health_check: %{command: "curl"}
            }
          ]
        })

      error = assert_error(Config.load(path), path, "database", :depends_on)

      assert error.message =~ "database -> api -> web -> database"
      assert error.message =~ "cycle"
    end

    test "rejects depended-on processes without health checks", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [
            %{name: "database", command: "postgres"},
            %{name: "web", command: "mix", depends_on: ["database"]}
          ]
        })

      error = assert_error(Config.load(path), path, "database", :health_check)

      assert error.message =~ "web"
      assert error.message =~ "health check"
    end

    test "reports a missing config file", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "missing.exs")

      error = assert_error(Config.load(path), path, nil, nil)

      assert error.message =~ "cannot be read"
    end

    test "reports a path that is not a readable config file", %{tmp_dir: tmp_dir} do
      error = assert_error(Config.load(tmp_dir), tmp_dir, nil, nil)

      assert error.message =~ "cannot be read"
    end

    test "reports syntax failures", %{tmp_dir: tmp_dir} do
      path = write_source(tmp_dir, "%{processes: [")

      error = assert_error(Config.load(path), path, nil, nil)

      assert error.message =~ "could not be evaluated"
    end

    test "reports evaluation failures", %{tmp_dir: tmp_dir} do
      path = write_source(tmp_dir, ~s(raise "boom"))

      error = assert_error(Config.load(path), path, nil, nil)

      assert error.message =~ "could not be evaluated"
      assert error.message =~ "boom"
    end

    test "rejects a non-map last expression", %{tmp_dir: tmp_dir} do
      path = write_source(tmp_dir, "[:not, :a, :map]")

      error = assert_error(Config.load(path), path, nil, nil)

      assert error.message =~ "last expression"
    end

    test "rejects a missing top-level processes field", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{})

      error = assert_error(Config.load(path), path, nil, :processes)

      assert error.message =~ "required"
    end

    test "rejects unknown top-level fields", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{processes: [], unexpected: true})

      error = assert_error(Config.load(path), path, nil, :unexpected)

      assert error.message =~ "unknown"
    end

    test "reports arbitrary unknown keys without raising", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{false => true, processes: []})

      error = assert_error(Config.load(path), path, nil, false)

      assert error.message =~ "unknown"
    end

    test "rejects a non-list processes field", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{processes: %{}})

      error = assert_error(Config.load(path), path, nil, :processes)

      assert error.message =~ "list"
    end

    test "rejects a process entry that is not a map", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{processes: ["web"]})

      error = assert_error(Config.load(path), path, nil, :processes)

      assert error.message =~ "process at index 0"
    end

    test "rejects unknown process fields", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [%{name: "web", command: "mix", unexpected: true}]
        })

      error = assert_error(Config.load(path), path, "web", :unexpected)

      assert error.message =~ "unknown"
    end

    test "does not convert string process keys to atoms", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [%{"name" => "web", command: "mix"}]
        })

      error = assert_error(Config.load(path), path, nil, "name")

      assert error.message =~ "unknown"
    end

    test "rejects missing process names", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{processes: [%{command: "mix"}]})

      error = assert_error(Config.load(path), path, nil, :name)

      assert error.message =~ "required"
      assert error.message =~ "process at index 0"
    end

    test "rejects missing process commands", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{processes: [%{name: "web"}]})

      error = assert_error(Config.load(path), path, "web", :command)

      assert error.message =~ "required"
    end

    test "rejects empty process names", %{tmp_dir: tmp_dir} do
      path = write_config(tmp_dir, %{processes: [%{name: "", command: "mix"}]})

      error = assert_error(Config.load(path), path, nil, :name)

      assert error.message =~ "non-empty"
    end

    test "rejects duplicate process names", %{tmp_dir: tmp_dir} do
      path =
        write_config(tmp_dir, %{
          processes: [
            %{name: "web", command: "mix"},
            %{name: "web", command: "elixir"}
          ]
        })

      error = assert_error(Config.load(path), path, "web", :name)

      assert error.message =~ "unique"
    end

    for {field_class, error_field, expected_process} <- [
          {:name, :name, nil},
          {:command, :command, "web"},
          {:args, :args, "web"},
          {:cwd, :cwd, "web"},
          {:env_key, :env, "web"},
          {:env_value, :env, "web"},
          {:depends_on, :depends_on, "web"},
          {:health_command, :command, "web"},
          {:health_args, :args, "web"}
        ] do
      @field_class field_class
      @error_field error_field
      @expected_process expected_process

      test "rejects invalid UTF-8 in the #{@field_class} string field class", %{
        tmp_dir: tmp_dir
      } do
        process = invalid_utf8_process(@field_class, <<0xFF>>)
        path = write_config(tmp_dir, %{processes: [process]})

        error = assert_error(Config.load(path), path, @expected_process, @error_field)

        assert error.message =~ "valid UTF-8"
        assert error.correction =~ "valid UTF-8"
      end
    end

    for {field_class, error_field, expected_process, control_value} <- [
          {:name, :name, nil, "web\e]0;spoofed\a"},
          {:command, :command, "web", "mix\nspoofed"},
          {:depends_on, :depends_on, "web", "database\u009Dspoofed\a"},
          {:health_command, :command, "web", "curl\e[31m"}
        ] do
      @field_class field_class
      @error_field error_field
      @expected_process expected_process
      @control_value control_value

      test "rejects terminal control characters in #{@field_class}", %{tmp_dir: tmp_dir} do
        process = identity_control_process(@field_class, @control_value)
        path = write_config(tmp_dir, %{processes: [process]})

        error = assert_error(Config.load(path), path, @expected_process, @error_field)

        assert error.message =~ "terminal control"
        assert error.correction =~ "terminal control"
      end
    end

    test "accepts valid non-ASCII Unicode strings", %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, "服務"))

      path =
        write_config(tmp_dir, %{
          processes: [
            %{
              name: "資料庫",
              command: "啟動資料庫",
              args: ["こんにちは"],
              cwd: "服務",
              env: %{"環境" => "développement", "可選" => nil},
              health_check: %{command: "健康診断", args: ["成功"]}
            },
            %{
              name: "網路",
              command: "啟動網路",
              depends_on: ["資料庫"]
            }
          ]
        })

      assert {:ok, config} = Config.load(path)
      assert [database, web] = config.processes
      assert database.name == "資料庫"
      assert database.cwd == Path.join(tmp_dir, "服務")
      assert database.env == %{"環境" => "développement", "可選" => nil}
      assert database.health_check == %HealthCheck{command: "健康診断", args: ["成功"]}
      assert web.name == "網路"
      assert web.depends_on == ["資料庫"]
    end

    for {field, invalid_value} <- [
          name: :web,
          command: :mix,
          args: ["phx.server", 4000],
          cwd: :project,
          env: [],
          depends_on: [:database],
          health_check: []
        ] do
      @field field
      @invalid_value invalid_value

      test "rejects an incorrectly typed #{field} process field", %{tmp_dir: tmp_dir} do
        process = Map.put(valid_process(), @field, @invalid_value)
        path = write_config(tmp_dir, %{processes: [process]})
        expected_process = if @field == :name, do: nil, else: "web"

        error = assert_error(Config.load(path), path, expected_process, @field)

        assert error.message =~ "must be"
      end
    end

    test "rejects non-string environment keys", %{tmp_dir: tmp_dir} do
      process = Map.put(valid_process(), :env, %{123 => "value"})
      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", :env)

      assert error.message =~ "keys"
    end

    test "rejects environment values other than strings or nil", %{tmp_dir: tmp_dir} do
      process = Map.put(valid_process(), :env, %{"PORT" => 4000})
      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", :env)

      assert error.message =~ "values"
    end

    test "rejects unknown health-check fields", %{tmp_dir: tmp_dir} do
      process =
        Map.put(valid_process(), :health_check, %{
          command: "curl",
          unexpected: true
        })

      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", :unexpected)

      assert error.message =~ "unknown"
      assert error.message =~ "health check"
    end

    test "does not convert string health-check keys to atoms", %{tmp_dir: tmp_dir} do
      process = Map.put(valid_process(), :health_check, %{"command" => "curl"})
      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", "command")

      assert error.message =~ "unknown"
    end

    test "rejects a missing health-check command", %{tmp_dir: tmp_dir} do
      process = Map.put(valid_process(), :health_check, %{})
      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", :command)

      assert error.message =~ "required"
      assert error.message =~ "health check"
    end

    for {field, invalid_value} <- [
          command: :curl,
          args: ["--fail", 4000],
          interval_ms: 0,
          timeout_ms: -1
        ] do
      @field field
      @invalid_value invalid_value

      test "rejects an invalid #{field} health-check field", %{tmp_dir: tmp_dir} do
        health_check = Map.put(%{command: "curl"}, @field, @invalid_value)
        process = Map.put(valid_process(), :health_check, health_check)
        path = write_config(tmp_dir, %{processes: [process]})

        error = assert_error(Config.load(path), path, "web", @field)

        assert error.message =~ "must be"
        assert error.message =~ "health check"
      end
    end

    for field <- [:interval_ms, :timeout_ms] do
      @field field

      test "rejects #{field} values above the portable timer maximum", %{tmp_dir: tmp_dir} do
        health_check = Map.put(%{command: "curl"}, @field, 4_294_967_296)
        process = Map.put(valid_process(), :health_check, health_check)
        path = write_config(tmp_dir, %{processes: [process]})

        error = assert_error(Config.load(path), path, "web", @field)

        assert error.message =~ "4_294_967_295"
        assert error.message =~ "health check"
      end
    end

    test "accepts the portable timer maximum", %{tmp_dir: tmp_dir} do
      process =
        Map.put(valid_process(), :health_check, %{
          command: "curl",
          interval_ms: 4_294_967_295,
          timeout_ms: 4_294_967_295
        })

      path = write_config(tmp_dir, %{processes: [process]})

      assert {:ok, config} = Config.load(path)
      assert [loaded] = config.processes
      assert loaded.health_check.interval_ms == 4_294_967_295
      assert loaded.health_check.timeout_ms == 4_294_967_295
    end

    test "rejects a working directory that does not exist", %{tmp_dir: tmp_dir} do
      process = Map.put(valid_process(), :cwd, "missing")
      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", :cwd)

      assert error.message =~ "does not exist"
    end

    test "rejects a working-directory path that is not a directory", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "not-a-directory"), "content")
      process = Map.put(valid_process(), :cwd, "not-a-directory")
      path = write_config(tmp_dir, %{processes: [process]})

      error = assert_error(Config.load(path), path, "web", :cwd)

      assert error.message =~ "not a directory"
    end
  end

  defp valid_process do
    %{name: "web", command: "mix"}
  end

  defp invalid_utf8_process(:name, invalid), do: %{name: invalid, command: "mix"}
  defp invalid_utf8_process(:command, invalid), do: %{name: "web", command: invalid}
  defp invalid_utf8_process(:args, invalid), do: %{name: "web", command: "mix", args: [invalid]}
  defp invalid_utf8_process(:cwd, invalid), do: %{name: "web", command: "mix", cwd: invalid}

  defp invalid_utf8_process(:env_key, invalid),
    do: %{name: "web", command: "mix", env: %{invalid => "value"}}

  defp invalid_utf8_process(:env_value, invalid),
    do: %{name: "web", command: "mix", env: %{"KEY" => invalid}}

  defp invalid_utf8_process(:depends_on, invalid),
    do: %{name: "web", command: "mix", depends_on: [invalid]}

  defp invalid_utf8_process(:health_command, invalid),
    do: %{name: "web", command: "mix", health_check: %{command: invalid}}

  defp invalid_utf8_process(:health_args, invalid),
    do: %{name: "web", command: "mix", health_check: %{command: "curl", args: [invalid]}}

  defp identity_control_process(:name, control), do: %{name: control, command: "mix"}
  defp identity_control_process(:command, control), do: %{name: "web", command: control}

  defp identity_control_process(:depends_on, control),
    do: %{name: "web", command: "mix", depends_on: [control]}

  defp identity_control_process(:health_command, control),
    do: %{name: "web", command: "mix", health_check: %{command: control}}

  defp write_config(tmp_dir, config) do
    write_source(tmp_dir, inspect(config, pretty: true, limit: :infinity))
  end

  defp write_source(tmp_dir, source) do
    path = Path.join(tmp_dir, "pretzel.exs")
    File.write!(path, source)
    path
  end

  defp assert_error(result, path, process, field) do
    assert {:error, error} = result
    assert error.__struct__ == Error
    assert error.path == Path.expand(path)
    assert error.process == process
    assert error.field == field
    assert is_binary(error.correction)
    assert error.correction != ""
    assert error.message =~ error.path
    assert error.message =~ error.correction

    if process do
      assert error.message =~ process
    end

    error
  end
end
