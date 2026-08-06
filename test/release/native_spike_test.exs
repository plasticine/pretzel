defmodule Pretzel.Release.NativeSpikeTest do
  use ExUnit.Case, async: false

  alias Pretzel.Release.NativeSpike

  setup do
    state_dir =
      Path.join(
        System.tmp_dir!(),
        "pretzel-native-spike-#{System.unique_integer([:positive, :monotonic])}"
      )

    on_exit(fn -> File.rm_rf!(state_dir) end)

    %{state_dir: state_dir}
  end

  describe "successful run" do
    test "passes every native check", %{state_dir: state_dir} do
      report = NativeSpike.run(state_dir: state_dir)

      assert report.ok?, inspect(report.checks, pretty: true)
      assert NativeSpike.failed_component(report) == nil
    end

    test "proves MuonTrap captured managed output and cleaned up the child", %{
      state_dir: state_dir
    } do
      report = NativeSpike.run(state_dir: state_dir)

      assert result_of(report, :muontrap, :captured_output) == :ok
      assert result_of(report, :muontrap, :native_cleanup) == :ok
    end

    test "migrates, writes, reopens, and reads the database", %{state_dir: state_dir} do
      report = NativeSpike.run(state_dir: state_dir)

      assert result_of(report, :exqlite, :migrate) == :ok
      assert result_of(report, :exqlite, :write_reopen_read) == :ok
    end

    test "keeps the database outside the code root directory", %{state_dir: state_dir} do
      report = NativeSpike.run(state_dir: state_dir)

      assert result_of(report, :state_path, :outside_code_root) == :ok
      assert report.paths.database == Path.join(state_dir, "native-spike.sqlite3")
      refute String.starts_with?(report.paths.database, List.to_string(:code.root_dir()))
      assert File.exists?(report.paths.database)
    end
  end

  describe "failure identification" do
    test "names MuonTrap when the managed command does not exist", %{state_dir: state_dir} do
      report =
        NativeSpike.run(state_dir: state_dir, echo_command: "pretzel-absent-executable")

      refute report.ok?
      assert NativeSpike.failed_component(report) == :muontrap
      assert {:error, _reason} = result_of(report, :muontrap, :captured_output)
    end

    test "names MuonTrap when the long-running command does not exist", %{state_dir: state_dir} do
      report =
        NativeSpike.run(state_dir: state_dir, sleep_command: "pretzel-absent-executable")

      refute report.ok?
      assert NativeSpike.failed_component(report) == :muontrap
      assert {:error, _reason} = result_of(report, :muontrap, :native_cleanup)
    end

    test "names Exqlite when the database cannot be opened", %{state_dir: state_dir} do
      File.mkdir_p!(state_dir)
      unopenable = Path.join(state_dir, "a-directory-is-not-a-database")
      File.mkdir_p!(unopenable)

      report = NativeSpike.run(state_dir: state_dir, database_path: unopenable)

      refute report.ok?
      assert NativeSpike.failed_component(report) == :exqlite
    end

    test "names the first failed component in check order", %{state_dir: state_dir} do
      File.mkdir_p!(state_dir)
      unopenable = Path.join(state_dir, "a-directory-is-not-a-database")
      File.mkdir_p!(unopenable)

      report =
        NativeSpike.run(
          state_dir: state_dir,
          database_path: unopenable,
          echo_command: "pretzel-absent-executable"
        )

      assert NativeSpike.failed_component(report) == :muontrap
    end
  end

  describe "release gate" do
    test "runs only when the release job requests the spike" do
      refute NativeSpike.enabled?()

      System.put_env("PRETZEL_NATIVE_SPIKE", "1")
      on_exit(fn -> System.delete_env("PRETZEL_NATIVE_SPIKE") end)

      assert NativeSpike.enabled?()
    end

    test "writes evidence to the configured file", %{state_dir: state_dir} do
      evidence = Path.join(state_dir, "evidence.json")
      File.mkdir_p!(state_dir)

      report = NativeSpike.run(state_dir: state_dir)
      :ok = NativeSpike.write_evidence(report, evidence)

      assert JSON.decode!(File.read!(evidence)) == JSON.decode!(NativeSpike.encode!(report))
    end

    test "reports an unwritable evidence path", %{state_dir: state_dir} do
      report = NativeSpike.run(state_dir: state_dir)
      unwritable = Path.join([state_dir, "native-spike.sqlite3", "evidence.json"])

      assert {:error, _reason} = NativeSpike.write_evidence(report, unwritable)
    end

    test "skips evidence when no file is configured", %{state_dir: state_dir} do
      report = NativeSpike.run(state_dir: state_dir)

      assert NativeSpike.write_evidence(report, nil) == :ok
    end

    test "ignores any value other than the requested one" do
      System.put_env("PRETZEL_NATIVE_SPIKE", "0")
      on_exit(fn -> System.delete_env("PRETZEL_NATIVE_SPIKE") end)

      refute NativeSpike.enabled?()
    end
  end

  describe "evidence" do
    test "encodes a machine-readable report", %{state_dir: state_dir} do
      decoded = state_dir |> report_json() |> JSON.decode!()

      assert decoded["ok"] == true
      assert decoded["schema"] == "pretzel.native_spike/1"
      assert is_list(decoded["checks"])
      assert length(decoded["checks"]) == 5
    end

    test "records host, runtime, and native tool identity", %{state_dir: state_dir} do
      environment = state_dir |> report_json() |> JSON.decode!() |> Map.fetch!("environment")

      assert environment["architecture"] ==
               List.to_string(:erlang.system_info(:system_architecture))

      assert environment["elixir"] == System.version()
      assert environment["erlang"] == List.to_string(:erlang.system_info(:system_version))
      assert environment["erts"] == List.to_string(:erlang.system_info(:version))
      assert environment["otp"] == List.to_string(:erlang.system_info(:otp_release))
      assert environment["os"] == "darwin" or environment["os"] == "linux"
      assert environment["burrito"] == "1.6.0"
      assert environment["elui"] == "0.1.0"
      assert environment["muontrap"] == "2.0.0-rc.1"
      assert environment["exqlite"] == "0.39.0"
    end

    test "reports whether the run used a packaged artifact", %{state_dir: state_dir} do
      decoded = state_dir |> report_json() |> JSON.decode!()

      assert decoded["artifact"]["packaged"] == false
      assert decoded["artifact"]["code_root"] == List.to_string(:code.root_dir())
    end

    test "names every failed check in the encoded report", %{state_dir: state_dir} do
      decoded =
        [state_dir: state_dir, echo_command: "pretzel-absent-executable"]
        |> NativeSpike.run()
        |> NativeSpike.encode!()
        |> JSON.decode!()

      assert decoded["ok"] == false
      assert decoded["failed_component"] == "muontrap"

      failed = Enum.find(decoded["checks"], &(&1["result"] != "ok"))

      assert failed["component"] == "muontrap"
      assert failed["check"] == "captured_output"
      assert is_binary(failed["result"])
    end
  end

  defp report_json(state_dir) do
    [state_dir: state_dir] |> NativeSpike.run() |> NativeSpike.encode!()
  end

  defp result_of(report, component, check) do
    found =
      Enum.find(report.checks, fn entry ->
        entry.component == component and entry.check == check
      end)

    assert found, "expected a #{component}/#{check} check in #{inspect(report.checks)}"

    found.result
  end
end
