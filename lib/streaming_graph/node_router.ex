defmodule StreamingGraph.NodeRouter do
  @moduledoc """
  The only way to address a node process of one graph instance.

  A node is started on the first message. Concurrent starters can race; the
  addressed graph's `NodeRegistry` elects one winner and the loser reuses the
  pid returned in `{:error, {:already_started, pid}}`.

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

  @doc "Transitional shim: sends the message through the default graph."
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
  Applies one edge in the addressed graph synchronously by delivering a
  half-edge to each endpoint.

  Each half-edge is a direct write batch sent with `GenServer.call`, so the
  function returns `:ok` only after both endpoints applied theirs. Re-creating
  an existing edge is an idempotent set-add and changes nothing. Callers that
  do not need to know when the edge exists can still send the half-edge casts
  themselves through `send_to_node/3`, which stays asynchronous.

  The half-edges are built through the `HalfEdge` helpers so the edge
  representation stays in one place.
  """
  @spec apply_edge(Graphs.graph_id(), {NodeState.node_id(), String.t(), NodeState.node_id()}) ::
          :ok
  def apply_edge(graph_id, {source_id, edge_type, target_id}) when is_binary(edge_type) do
    :ok =
      apply_write_operations(graph_id, source_id, [
        {:add_half_edge, HalfEdge.pointing_back(:incoming, edge_type, target_id)}
      ])

    :ok =
      apply_write_operations(graph_id, target_id, [
        {:add_half_edge, HalfEdge.pointing_back(:outgoing, edge_type, source_id)}
      ])
  end

  @doc "Transitional shim: applies the edge in the default graph."
  @spec apply_edge(NodeState.node_id(), String.t(), NodeState.node_id()) :: :ok
  def apply_edge(source_id, edge_type, target_id) when is_binary(edge_type) do
    apply_edge(StreamingGraph.default_graph_id(), {source_id, edge_type, target_id})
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

  @doc "Transitional shim: applies the write batch in the default graph."
  @spec apply_write_operations(NodeState.node_id(), [term()]) :: :ok
  def apply_write_operations(node_id, operations) when is_list(operations) do
    apply_write_operations(StreamingGraph.default_graph_id(), node_id, operations)
  end

  # Returns the registered pid for a node of the addressed graph, or starts
  # the node when no process is registered yet. Two local ETS reads on the hot
  # path: one in Graphs for the node table, one in that table for the node id.
  defp ensure_node_started(graph_id, node_id)
       when is_binary(node_id) and byte_size(node_id) == 16 do
    node_table = Graphs.fetch_component(graph_id, :node_table)

    case GenServer.whereis(NodeRegistry.via_tuple(node_table, node_id)) do
      nil -> start_node(graph_id, node_id)
      node_pid -> node_pid
    end
  end

  # Starts a node under the addressed graph's supervisor and resolves the race
  # where a concurrent caller already started the same node.
  defp start_node(graph_id, node_id) do
    case NodeSupervisor.start_node(graph_id, node_id) do
      {:ok, node_pid} -> node_pid
      {:error, {:already_started, node_pid}} -> node_pid
      {:error, reason} -> raise "could not start node: #{inspect(reason)}"
    end
  end
end
