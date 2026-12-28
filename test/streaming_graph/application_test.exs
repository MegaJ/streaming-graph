defmodule StreamingGraph.ApplicationTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Application
  alias StreamingGraph.Cypher.Parser.DecypherPort
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeSupervisor

  test "graph services start, followed by standing-query services" do
    children = Supervisor.which_children(StreamingGraph.Supervisor)
    child_names = Enum.map(children, &elem(&1, 0))

    # Supervisor.which_children/1 reports children in reverse start order.
    assert child_names == [
             DecypherPort,
             StreamingGraph.StandingQuery.Manager,
             StreamingGraph.StandingQuery.Registry,
             InFlightCounter,
             NodeSupervisor,
             NodeRegistry,
             StreamingGraph.Graphs
           ]

    assert {:error, {:already_started, supervisor_pid}} = Application.start(:normal, [])
    assert supervisor_pid == Process.whereis(StreamingGraph.Supervisor)
  end

  describe "decypher_parser_child_specs/1" do
    test "starts the parser under its default name when enabled is omitted" do
      assert [{DecypherPort, port_options}] = Application.decypher_parser_child_specs([])
      assert port_options == [name: DecypherPort]
    end

    test "resolves the configured executable_path from application config and drops enabled" do
      # `executable_path` in application config is an expected location, not an
      # explicit start_link option: DecypherPort resolves it from the app env
      # itself and builds on demand when the binary is missing, so passing it
      # through would turn a fresh worktree's unbuilt port into a fail-fast
      # application startup error.
      config = [enabled: true, name: :custom_parser, executable_path: "/tmp/port"]

      assert [{DecypherPort, port_options}] = Application.decypher_parser_child_specs(config)
      assert Keyword.fetch!(port_options, :name) == :custom_parser
      refute Keyword.has_key?(port_options, :executable_path)
      refute Keyword.has_key?(port_options, :enabled)
    end

    test "starts nothing when enabled is false" do
      assert [] == Application.decypher_parser_child_specs(enabled: false)
    end
  end

  test "the node registry uses unique node-id keys" do
    node_id = NodeId.from_values(["application-test-unused"])
    table = StreamingGraph.Graphs.fetch_component(StreamingGraph.default_graph_id(), :node_table)

    assert {:via, NodeRegistry, {^table, ^node_id}} = NodeRegistry.via_tuple(table, node_id)
    assert nil == GenServer.whereis(NodeRegistry.via_tuple(table, node_id))
  end
end
