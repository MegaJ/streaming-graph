defmodule StreamingGraph.TelemetryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.Telemetry
  alias StreamingGraph.Testing.PrivateGraph

  @node_started_event [:streaming_graph, :node, :started]
  @graph_id PrivateGraph.unique_id("telemetry-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "emits a node started event when a node process starts through the router" do
    node_id = unique_node_id("telemetry-node-started")
    handler_id = unique_handler_id()
    test_process = self()

    :ok = attach_forwarding_handler(handler_id, test_process)
    on_exit(fn -> :telemetry.detach(handler_id) end)

    node_snapshot = NodeRouter.get_node_snapshot(@graph_id, node_id)

    assert node_snapshot.node_id == node_id
    assert_receive {:telemetry_event, @node_started_event, %{count: 1}, %{node_id: ^node_id}}
  end

  test "emits the event for the addressed graph" do
    node_id = unique_node_id("telemetry-graph-id")
    handler_id = unique_handler_id()
    test_process = self()

    :ok = attach_forwarding_handler(handler_id, test_process)
    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert :ok = Telemetry.node_started(@graph_id, node_id)

    assert_receive {:telemetry_event, @node_started_event, %{count: 1},
                    %{graph_id: @graph_id, node_id: ^node_id}}
  end

  test "detaching the handler stops deliveries to that test process" do
    handler_id = unique_handler_id()
    test_process = self()

    :ok = attach_forwarding_handler(handler_id, test_process)
    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert :ok = :telemetry.detach(handler_id)

    _node_snapshot = NodeRouter.get_node_snapshot(@graph_id, unique_node_id("telemetry-detached"))

    refute_receive {:telemetry_event, _, _, _}, 100
  end

  # Temporary contract test (GH #30): remove once the standing-query and
  # watermark behavior tests assert the event names directly.
  test "reserves event names for later observability work" do
    assert Telemetry.event_name(:node_started) == @node_started_event

    assert Telemetry.event_name(:standing_query_registered) ==
             [:streaming_graph, :standing_query, :registered]

    assert Telemetry.event_name(:standing_query_unregistered) ==
             [:streaming_graph, :standing_query, :unregistered]

    assert Telemetry.event_name(:standing_query_match) ==
             [:streaming_graph, :standing_query, :match]

    assert Telemetry.event_name(:standing_query_output_error) ==
             [:streaming_graph, :standing_query, :output_error]

    assert Telemetry.event_name(:watermark_committed) ==
             [:streaming_graph, :watermark, :committed]
  end

  @doc false
  @spec handle_telemetry_event([atom()], map(), map(), {pid(), String.t()}) :: :ok
  # The :telemetry handler contract fixes this arity at 4.
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def handle_telemetry_event(
        event_name,
        measurements,
        %{graph_id: graph_id} = metadata,
        {test_process, expected_graph_id}
      ) do
    if graph_id == expected_graph_id do
      send(test_process, {:telemetry_event, event_name, measurements, metadata})
    end

    :ok
  end

  defp attach_forwarding_handler(handler_id, test_process) do
    :telemetry.attach(
      handler_id,
      @node_started_event,
      &__MODULE__.handle_telemetry_event/4,
      {test_process, @graph_id}
    )
  end

  defp unique_handler_id, do: "telemetry-test-#{System.unique_integer([:positive])}"

  defp unique_node_id(prefix),
    do: NodeId.from_values([prefix, System.unique_integer([:positive])])
end
