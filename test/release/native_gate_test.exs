defmodule Pretzel.Release.NativeGateTest do
  use ExUnit.Case, async: true

  @inspector Path.expand("../../scripts/release/inspect_native_artifacts.sh", __DIR__)
  @finalizer Path.expand("../../scripts/release/finalize_native_evidence.py", __DIR__)

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "pretzel-native-gate-#{System.unique_integer([:positive, :monotonic])}"
      )

    payload = Path.join(root, ".burrito/pretzel_erts-test_0.1.0")
    wrapper = Path.join(root, "pretzel")

    copy_native!(
      Application.app_dir(:muontrap, "priv/muontrap"),
      payload,
      "lib/muontrap-test/priv/muontrap"
    )

    copy_native!(
      Application.app_dir(:exqlite, "priv/sqlite3_nif.so"),
      payload,
      "lib/exqlite-test/priv/sqlite3_nif.so"
    )

    copy_native!(
      Path.join([
        List.to_string(:code.root_dir()),
        "erts-#{List.to_string(:erlang.system_info(:version))}",
        "bin/beam.smp"
      ]),
      payload,
      "erts-test/bin/beam.smp"
    )

    File.cp!(System.find_executable("sh"), wrapper)
    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root, wrapper: wrapper}
  end

  test "accepts every native component on the target host", %{root: root, wrapper: wrapper} do
    {output, status} =
      System.cmd(@inspector, [host_target(), root, wrapper], stderr_to_stdout: true)

    assert status == 0, output
    assert output =~ "host operating system"
    assert output =~ "host architecture"
    assert output =~ "burrito wrapper"
    assert output =~ "muontrap port"
    assert output =~ "exqlite nif"
    assert output =~ "erts emulator"
  end

  test "rejects a target that does not match the host", %{root: root, wrapper: wrapper} do
    {output, status} =
      System.cmd(@inspector, [other_target(), root, wrapper], stderr_to_stdout: true)

    assert status != 0
    assert output =~ "host operating system" or output =~ "host architecture"
  end

  test "finalizes complete gate evidence with host and artifact provenance", %{
    root: root,
    wrapper: wrapper
  } do
    evidence = Path.join(root, "evidence.json")
    File.write!(evidence, JSON.encode!(valid_report(root)))

    {output, status} = finalize(evidence, wrapper, ["0", "0", "0"])

    assert status == 0, output

    report = evidence |> File.read!() |> JSON.decode!()
    gate = report["gate"]

    assert gate["schema"] == "pretzel.native_gate/1"
    assert gate["result"] == "passed"
    assert gate["failure_reasons"] == []
    assert gate["target"] == host_target()
    assert gate["scope"] == "local_preflight"
    assert is_binary(gate["host"]["os_version"])
    assert is_binary(gate["host"]["kernel"])
    assert is_binary(gate["host"]["architecture"])
    assert gate["tool_versions"]["zig"] == "0.16.0"

    assert gate["tool_versions"]["elui_revision"] ==
             "2e950b3f862efea1bb08232bc7031d1812023bc4"

    assert gate["artifact"]["sha256"] ==
             :sha256 |> :crypto.hash(File.read!(wrapper)) |> Base.encode16(case: :lower)

    assert gate["inspected_components"] == [
             "host",
             "burrito_wrapper",
             "muontrap_port",
             "exqlite_nif",
             "erts_emulator"
           ]
  end

  test "writes honest failure evidence before returning nonzero", %{
    root: root,
    wrapper: wrapper
  } do
    evidence = Path.join(root, "evidence.json")
    File.write!(evidence, JSON.encode!(%{}))

    {output, status} = finalize(evidence, wrapper, ["0", "23", "1"])

    assert status != 0
    assert output =~ "native package gate failed"

    gate = evidence |> File.read!() |> JSON.decode!() |> Map.fetch!("gate")

    assert gate["result"] == "failed"
    assert gate["failure_reasons"] != []
    assert gate["artifact"]["sha256"]
    assert gate["host"]["kernel"]
    assert gate["tool_versions"]["zig"] == "0.16.0"
    assert gate["tool_versions"]["burrito"] == "1.6.0"
    assert gate["tool_versions"]["exqlite"] == "0.39.0"
    assert gate["tool_versions"]["muontrap"] == "2.0.0-rc.1"
    assert gate["tool_versions"]["elui_revision"]
  end

  test "does not promote local preflight evidence to a release-gate pass", %{
    root: root,
    wrapper: wrapper
  } do
    evidence = Path.join(root, "evidence.json")
    File.write!(evidence, JSON.encode!(valid_report(root)))

    {_output, status} =
      finalize(evidence, wrapper, ["0", "0", "0"], [{"PRETZEL_REQUIRE_CI", "1"}])

    assert status != 0

    gate = evidence |> File.read!() |> JSON.decode!() |> Map.fetch!("gate")

    assert gate["scope"] == "release_gate"
    assert gate["result"] == "failed"
    assert "release-gate evidence did not run in GitHub Actions" in gate["failure_reasons"]
  end

  test "fails finalized evidence when workflow verification failed", %{
    root: root,
    wrapper: wrapper
  } do
    evidence = Path.join(root, "evidence.json")
    File.write!(evidence, JSON.encode!(valid_report(root)))

    {_output, status} =
      finalize(
        evidence,
        wrapper,
        ["0", "0", "0"],
        [{"PRETZEL_VERIFICATION_RESULT", "failure"}]
      )

    assert status != 0

    gate = evidence |> File.read!() |> JSON.decode!() |> Map.fetch!("gate")

    assert gate["preflight"]["verification"] == "failure"
    assert "the workflow verification step ended with 'failure'" in gate["failure_reasons"]
  end

  defp finalize(evidence, wrapper, statuses, extra_env \\ []) do
    System.cmd(
      System.find_executable("python3"),
      [@finalizer, evidence, host_target(), wrapper | statuses],
      env: [{"PRETZEL_ZIG_VERSION", "0.16.0"} | extra_env],
      stderr_to_stdout: true
    )
  end

  defp valid_report(root) do
    %{
      "schema" => "pretzel.native_spike/1",
      "ok" => true,
      "checks" => [
        %{"component" => "state_path", "check" => "outside_code_root", "result" => "ok"},
        %{"component" => "muontrap", "check" => "captured_output", "result" => "ok"},
        %{"component" => "muontrap", "check" => "native_cleanup", "result" => "ok"},
        %{"component" => "exqlite", "check" => "migrate", "result" => "ok"},
        %{"component" => "exqlite", "check" => "write_reopen_read", "result" => "ok"}
      ],
      "paths" => %{
        "state_dir" => root,
        "database" => Path.join(root, "native-spike.sqlite3")
      },
      "environment" => %{
        "architecture" => List.to_string(:erlang.system_info(:system_architecture)),
        "burrito" => "1.6.0",
        "elixir" => System.version(),
        "elui" => "0.1.0",
        "erlang" => List.to_string(:erlang.system_info(:system_version)),
        "erts" => List.to_string(:erlang.system_info(:version)),
        "exqlite" => "0.39.0",
        "muontrap" => "2.0.0-rc.1",
        "os" => :os.type() |> elem(1) |> Atom.to_string(),
        "otp" => List.to_string(:erlang.system_info(:otp_release))
      },
      "artifact" => %{"packaged" => true, "target" => host_target()}
    }
  end

  defp copy_native!(source, payload, relative_destination) do
    destination = Path.join(payload, relative_destination)
    File.mkdir_p!(Path.dirname(destination))
    File.cp!(source, destination)
  end

  defp host_target do
    architecture = :erlang.system_info(:system_architecture) |> List.to_string()

    case {:os.type(), architecture} do
      {{:unix, :darwin}, "aarch64" <> _rest} -> "darwin_arm64"
      {{:unix, :linux}, "x86_64" <> _rest} -> "linux_x86_64"
      unsupported -> raise "unsupported native-gate test host: #{inspect(unsupported)}"
    end
  end

  defp other_target do
    case host_target() do
      "darwin_arm64" -> "linux_x86_64"
      "linux_x86_64" -> "darwin_arm64"
    end
  end
end
