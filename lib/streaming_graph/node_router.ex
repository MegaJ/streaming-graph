defmodule StreamingGraph.NodeRouter do
  @moduledoc """
  The only way to address a node process of one graph instance.

  A node is started on the first message. Concurrent starters can race; the
  registry elects one winner and the loser reuses the pid returned in
  `{:error, {:already_started, pid}}`.

  Every entry point takes the graph id as its first argument. The lower-arity
  functions without a graph id are transitional shims that delegate to the
  default graph (`StreamingGraph.default_graph_id/0`); they keep the current
  suite green until suites move to private instances.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.HalfEdge
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSupervisor

  @doc "Sends one protocol message to a canonical node id of the addressed graph, starting the node if needed."
  @spec send_to_node(Graphs.graph_id(), NodeState.node_id(), term()) :: :ok
  def send_to_node(graph_id, node_id, message)
      when is_binary(graph_id) and is_binary(node_id) and byte_size(node_id) == 16 do
    node_pid = ensure_node_started(graph_id, node_id)
    :ok = InFlightCounter.increment(graph_id)
    GenServer.cast(node_pid, message)
  end

  @doc """
  Transitional shim: sends the message through the default graph.
  """
  @spec send_to_node(NodeState.node_id(), term()) :: :ok
  def send_to_node(node_id, message) when is_binary(node_id) and byte_size(node_id) == 16 do
    send_to_node(StreamingGraph.default_graph_id(), node_id, message)
  end

  @doc "Returns a node's snapshot in the addressed graph, starting the node if needed."
  @spec get_node_snapshot(Graphs.graph_id(), NodeState.node_id()) :: NodeState.t()
  def get_node_snapshot(graph_id, node_id)
      when is_binary(graph_id) and is_binary(node_id) and byte_size(node_id) == 16 do
    node_pid = ensure_node_started(graph_id, node_id)
    GenServer.call(node_pid, :get_node_snapshot)
  end

  @doc "Transitional shim: reads the snapshot from the default graph."
  @spec get_node_snapshot(NodeState.node_id()) :: NodeState.t()
  def get_node_snapshot(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    get_node_snapshot(StreamingGraph.default_graph_id(), node_id)
  end

  @doc """
  Creates an edge in the addressed graph by delivering a half-edge to each
  endpoint.

  The edge is given as a named map with `:source_id`, `:edge_type`, and
  `:target_id`. Both deliveries go through `send_to_node/3`, so they are
  tracked for quiescence. There is no cross-node transaction: one endpoint may
  temporarily hold its half-edge before the other one does.
  """
  @spec create_edge(Graphs.graph_id(), %{
          source_id: NodeState.node_id(),
          edge_type: String.t(),
          target_id: NodeState.node_id()
        }) :: :ok
  def create_edge(graph_id, %{source_id: source_id, edge_type: edge_type, target_id: target_id})
      when is_binary(graph_id) and is_binary(edge_type) do
    forward_half_edge = {:outgoing, edge_type, target_id}
    :ok = send_to_node(graph_id, source_id, {:add_half_edge, forward_half_edge})

    :ok =
      send_to_node(
        graph_id,
        target_id,
        {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
      )
  end

  @doc """
  Transitional shim: creates the edge through the default graph.
  """
  @spec create_edge(NodeState.node_id(), String.t(), NodeState.node_id()) :: :ok
  def create_edge(source_id, edge_type, target_id) when is_binary(edge_type) do
    create_edge(StreamingGraph.default_graph_id(), %{
      source_id: source_id,
      edge_type: edge_type,
      target_id: target_id
    })
  end

  @doc """
  Applies a direct write batch to one node of the addressed graph, returning
  once every write is applied.

  Direct writes use a call for the ack. Propagated node-to-node messages still
  go through `send_to_node/3` and stay casts.
  """
  @spec apply_write_operations(Graphs.graph_id(), NodeState.node_id(), [term()]) :: :ok
  def apply_write_operations(graph_id, node_id, operations)
      when is_binary(graph_id) and is_list(operations) do
    node_pid = ensure_node_started(graph_id, node_id)
    :ok = InFlightCounter.increment(graph_id)
    :ok = GenServer.call(node_pid, {:apply_write_operations, operations})
  end

  @doc "Transitional shim: applies the write batch through the default graph."
  @spec apply_write_operations(NodeState.node_id(), [term()]) :: :ok
  def apply_write_operations(node_id, operations) when is_list(operations) do
    apply_write_operations(StreamingGraph.default_graph_id(), node_id, operations)
  end

  # Returns the registered pid for a node of the addressed graph, or starts the
  # node when no process is registered yet.
  @spec ensure_node_started(Graphs.graph_id(), NodeState.node_id()) :: pid()
  defp ensure_node_started(graph_id, node_id)
       when is_binary(node_id) and byte_size(node_id) == 16 do
    case GenServer.whereis(NodeRegistry.via_tuple(graph_id, node_id)) do
      nil -> start_node(graph_id, node_id)
      node_pid -> node_pid
    end
  end

  # Starts a node under the addressed graph's supervisor and resolves the race
  # where a concurrent caller already started the same node.
  @spec start_node(Graphs.graph_id(), NodeState.node_id()) :: pid()
  defp start_node(graph_id, node_id) do
    case NodeSupervisor.start_node(graph_id, node_id) do
      {:ok, node_pid} -> node_pid
      {:error, {:already_started, node_pid}} -> node_pid
      {:error, reason} -> raise "could not start node: #{inspect(reason)}"
    end
  end
end
