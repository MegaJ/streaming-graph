defmodule StreamingGraph.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        # PromEx starts first so it can capture Telemetry events from the rest
        # of the supervision tree. Disabled in the test environment.
        StreamingGraph.PromEx,
        StreamingGraph.NodeRegistry,
        StreamingGraph.NodeSupervisor,
        StreamingGraph.InFlightCounter,
        StreamingGraph.StandingQuery.Registry,
        StreamingGraph.StandingQuery.Manager
      ] ++ decypher_parser_children()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: StreamingGraph.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp decypher_parser_children do
    config = Application.get_env(:streaming_graph, StreamingGraph.Cypher.Parser.DecypherPort, [])

    case Keyword.get(config, :server, true) do
      false ->
        []

      nil ->
        []

      true ->
        [
          {StreamingGraph.Cypher.Parser.DecypherPort,
           Keyword.put_new(
             config,
             :name,
             StreamingGraph.Cypher.Parser.DecypherPort.default_server()
           )}
        ]

      name when is_atom(name) or is_pid(name) or is_tuple(name) ->
        [{StreamingGraph.Cypher.Parser.DecypherPort, Keyword.put(config, :name, name)}]

      _other ->
        []
    end
  end
end
