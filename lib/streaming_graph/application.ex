defmodule StreamingGraph.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # PromEx starts first so it can capture Telemetry events from the rest
      # of the supervision tree. Disabled in the test environment.
      StreamingGraph.PromEx,
      StreamingGraph.NodeRegistry,
      StreamingGraph.NodeSupervisor,
      StreamingGraph.InFlightCounter,
      StreamingGraph.StandingQuery.Registry,
      StreamingGraph.StandingQuery.Manager
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: StreamingGraph.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
