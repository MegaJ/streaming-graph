defmodule StreamingGraph.ApplicationTest do
  # The supervision tree is inspected as shared mutable state: graph instances
  # can start and stop under the same supervisor from other suites, so this
  # suite must not run in parallel with them.
  use ExUnit.Case, async: false

  alias StreamingGraph.Application
  alias StreamingGraph.Cypher.Parser.DecypherPort
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry

  test "the graphs registry, node registry, and one default graph start at boot" do
    children = Supervisor.which_children(StreamingGraph.Supervisor)
    child_names = Enum.map(children, &elem(&1, 0))

    # Supervisor.which_children/1 reports children in reverse start order.
    assert child_names == [
             DecypherPort,
             {StreamingGraph.Graph.Supervisor, StreamingGraph.default_graph_id()},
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

    test "passes executable and custom name through and drops the enabled flag" do
      config = [enabled: true, name: :custom_parser, executable_path: "/tmp/port"]

      assert [{DecypherPort, port_options}] = Application.decypher_parser_child_specs(config)
      assert Keyword.fetch!(port_options, :name) == :custom_parser
      assert Keyword.fetch!(port_options, :executable_path) == "/tmp/port"
      refute Keyword.has_key?(port_options, :enabled)
    end

    test "starts nothing when enabled is false" do
      assert [] == Application.decypher_parser_child_specs(enabled: false)
    end
  end

  test "the node registry scopes node ids per graph" do
    graph_id = StreamingGraph.default_graph_id()
    node_id = NodeId.from_values(["application-test-unused"])

    assert {:via, Registry, {NodeRegistry, {^graph_id, ^node_id}}} =
             NodeRegistry.via_tuple(graph_id, node_id)

    assert [] == NodeRegistry.lookup(graph_id, node_id)
  end
end
