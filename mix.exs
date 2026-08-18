defmodule Pretzel.MixProject do
  use Mix.Project

  def project do
    [
      app: :pretzel,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      releases: releases(),
      deps: deps()
    ]
  end

  # The minimum v1 release matrix. Task V1-47 defines the complete target matrix
  # and the immutable artifact names.
  defp releases do
    [
      pretzel: [
        steps: [:assemble, &Burrito.wrap/1],
        burrito: [
          targets: [
            darwin_arm64: [os: :darwin, cpu: :aarch64] ++ erts_source(),
            linux_x86_64: [os: :linux, cpu: :x86_64] ++ erts_source()
          ]
        ]
      ]
    ]
  end

  # `PRETZEL_ERTS` names an ERTS directory, tarball, or URL. Burrito downloads a
  # precompiled ERTS when the variable is absent, and the public archive has no
  # build for every pinned OTP release. Task V1-50 supplies mirrored,
  # checksum-validated inputs for production release jobs.
  defp erts_source do
    case System.get_env("PRETZEL_ERTS") do
      nil -> []
      source -> [custom_erts: source]
    end
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {Pretzel.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:elui, github: "douglascorrea/elui", ref: "2e950b3f862efea1bb08232bc7031d1812023bc4"},
      {:burrito, "1.6.0"},
      {:exqlite, "0.39.0"},
      {:muontrap, "2.0.0-rc.1"},
      # Already in the lock through Exqlite's connection stack. Declared here
      # because the log subsystem emits measurements directly.
      {:telemetry, "1.4.2"},
      {:toml, "0.7.0"}
    ]
  end
end
