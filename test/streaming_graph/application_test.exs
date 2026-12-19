defmodule StreamingGraph.ApplicationTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Application
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeSupervisor

  test "PromEx starts first, followed by graph services and standing-query services" do
    children = Supervisor.which_children(StreamingGraph.Supervisor)
    child_names = Enum.map(children, &elem(&1, 0))

    # Supervisor.which_children/1 reports children in reverse start order.
    assert child_names == [
             StreamingGraph.Cypher.Parser.DecypherPort,
             StreamingGraph.StandingQuery.Manager,
             StreamingGraph.StandingQuery.Registry,
             InFlightCounter,
             NodeSupervisor,
             NodeRegistry,
             StreamingGraph.PromEx
           ]

    assert {:error, {:already_started, supervisor_pid}} = Application.start(:normal, [])
    assert supervisor_pid == Process.whereis(StreamingGraph.Supervisor)
  end

  describe "decypher_parser_child_specs/1" do
    alias StreamingGraph.Cypher.Parser.DecypherPort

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

  test "the node registry uses unique node-id keys" do
    node_id = NodeId.from_values(["application-test-unused"])

    assert {:via, Registry, {NodeRegistry, ^node_id}} = NodeRegistry.via_tuple(node_id)
    assert [] == Registry.lookup(NodeRegistry, node_id)
  end
end
