defmodule StreamingGraph.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl Application
  def start(_type, _args) do
    children =
      [
        StreamingGraph.Graphs,
        {StreamingGraph.NodeRegistry, StreamingGraph.default_graph_id()},
        {StreamingGraph.NodeSupervisor, StreamingGraph.default_graph_id()},
        StreamingGraph.InFlightCounter,
        StreamingGraph.StandingQuery.Registry,
        StreamingGraph.StandingQuery.Manager
      ] ++ decypher_parser_children()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    supervisor_options = [strategy: :one_for_one, name: StreamingGraph.Supervisor]
    Supervisor.start_link(children, supervisor_options)
  end

  defp decypher_parser_children do
    :streaming_graph
    |> Application.get_env(StreamingGraph.Cypher.Parser.DecypherPort, [])
    |> decypher_parser_child_specs()
  end

  @doc false
  # `:enabled` (default true) decides whether the long-lived Cypher parser port
  # starts under the application supervisor. `:name` (default: the module name)
  # is the registered name callers address. `:executable_path` is application
  # config, not a start_link option: it stays in the app env so
  # `DecypherPort` resolves it during init/1 and builds the port on demand when
  # the binary is missing (fresh checkout/worktree). Every other key is passed
  # through to `DecypherPort.start_link/1`.
  @spec decypher_parser_child_specs(keyword()) :: [
          Supervisor.child_spec() | {module(), keyword()}
        ]
  def decypher_parser_child_specs(config) when is_list(config) do
    if Keyword.get(config, :enabled, true) do
      port_options =
        config
        |> Keyword.drop([:enabled, :executable_path])
        |> Keyword.put_new(:name, StreamingGraph.Cypher.Parser.DecypherPort.default_server())

      [{StreamingGraph.Cypher.Parser.DecypherPort, port_options}]
    else
      []
    end
  end
end
