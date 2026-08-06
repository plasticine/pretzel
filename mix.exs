defmodule Pretzel.MixProject do
  use Mix.Project

  def project do
    [
      app: :pretzel,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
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
      {:toml, "0.7.0"}
    ]
  end
end
