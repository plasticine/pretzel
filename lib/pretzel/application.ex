defmodule Pretzel.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, strategy: :one_for_one, name: Pretzel.ProcessSupervisor},
      {Task.Supervisor, name: Pretzel.HealthSupervisor},
      Pretzel.LogStore,
      Pretzel.Stack
    ]

    opts = [strategy: :one_for_one, name: Pretzel.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
