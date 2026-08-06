defmodule Pretzel.DependencyPinsTest do
  @moduledoc """
  Guards the accepted technical stack in `docs/v1-spec.md` section 5.

  Release jobs use exact dependency and native tool versions. These tests fail when
  a pin drifts away from the accepted table.
  """

  use ExUnit.Case, async: true

  @hex_pins %{
    burrito: "1.6.0",
    exqlite: "0.39.0",
    muontrap: "2.0.0-rc.1",
    toml: "0.7.0"
  }

  @elui_commit "2e950b3f862efea1bb08232bc7031d1812023bc4"

  @tool_pins %{"elixir" => "1.20.2-otp-29", "erlang" => "29.0.4", "zig" => "0.16.0"}

  test "locks every accepted hex dependency to its exact version" do
    lock = Mix.Dep.Lock.read()

    for {application, version} <- @hex_pins do
      entry = Map.fetch!(lock, application)

      assert elem(entry, 0) == :hex
      assert elem(entry, 1) == application
      assert elem(entry, 2) == version
    end
  end

  test "locks Elui to the accepted git revision" do
    entry = Map.fetch!(Mix.Dep.Lock.read(), :elui)

    assert elem(entry, 0) == :git
    assert elem(entry, 2) == @elui_commit
  end

  test "requires the exact version of every accepted hex dependency" do
    required = Map.new(Mix.Project.config()[:deps], fn dep -> {elem(dep, 0), elem(dep, 1)} end)

    for {application, version} <- @hex_pins do
      assert Map.fetch!(required, application) == version
    end
  end

  test "pins every language and native build tool in the mise configuration" do
    contents = File.read!(".mise.toml")

    for {tool, version} <- @tool_pins do
      assert contents =~ ~r/^#{tool} = "#{Regex.escape(version)}"$/m,
             ~s(expected .mise.toml to pin #{tool} to "#{version}")
    end
  end

  test "runs the pinned Elixir and OTP release" do
    assert System.version() == "1.20.2"
    assert List.to_string(:erlang.system_info(:otp_release)) == "29"
  end
end
