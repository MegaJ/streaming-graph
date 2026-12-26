defmodule StreamingGraph.NodeRouter do
  @moduledoc """
  The only way to address a node process.

  A node is started on the first message. Concurrent starters can race; the
  registry elects one winner and the loser reuses the pid returned in
  `{:error, {:already_started, pid}}`.
  """

  alias StreamingGraph.HalfEdge
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSupervisor

  @doc "Sends one protocol message to a canonical node id, starting the node if needed."
  @spec send_to_node(NodeState.node_id(), term()) :: :ok
  def send_to_node(node_id, message) when is_binary(node_id) and byte_size(node_id) == 16 do
    node_pid = ensure_node_started(node_id)
    :ok = InFlightCounter.increment()
    GenServer.cast(node_pid, message)
  end

  @doc "Returns a node's snapshot, starting the node if needed."
  @spec get_node_snapshot(NodeState.node_id()) :: NodeState.t()
  def get_node_snapshot(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    node_pid = ensure_node_started(node_id)
    GenServer.call(node_pid, :get_node_snapshot)
  end

  @doc """
  Creates an edge by delivering a half-edge to each endpoint.

  Both deliveries go through `send_to_node/2`, so they are tracked for
  quiescence. There is no cross-node transaction: one endpoint may temporarily
  hold its half-edge before the other one does.
  """
  @spec create_edge(NodeState.node_id(), String.t(), NodeState.node_id()) :: :ok
  def create_edge(source_id, edge_type, target_id) when is_binary(edge_type) do
    forward_half_edge = {:outgoing, edge_type, target_id}
    :ok = send_to_node(source_id, {:add_half_edge, forward_half_edge})

    :ok =
      send_to_node(
        target_id,
        {:add_half_edge, HalfEdge.counterpart(forward_half_edge, source_id)}
      )
  end

  @doc """
  Applies one edge synchronously by delivering a half-edge to each endpoint.

  Each half-edge is a direct write batch sent with `GenServer.call`, so the
  function returns `:ok` only after both endpoints applied theirs. Re-creating
  an existing edge is an idempotent set-add and changes nothing. Callers that
  do not need to know when the edge exists use `create_edge/3`, which stays
  asynchronous.

  The half-edges are built through the `HalfEdge` helpers so the edge
  representation stays in one place.
  """
  @spec apply_edge(NodeState.node_id(), String.t(), NodeState.node_id()) :: :ok
  def apply_edge(source_id, edge_type, target_id) when is_binary(edge_type) do
    # The source holds the outgoing half-edge naming the target; the target
    # holds the incoming half-edge naming the source. `pointing_back/3` builds
    # the half-edge one endpoint holds for the edge the other endpoint
    # expressed: the target expressed `:incoming` toward the source, and the
    # source expressed `:outgoing` toward the target.
    :ok =
      apply_write_operations(source_id, [
        {:add_half_edge, HalfEdge.pointing_back(:incoming, edge_type, target_id)}
      ])

    :ok =
      apply_write_operations(target_id, [
        {:add_half_edge, HalfEdge.pointing_back(:outgoing, edge_type, source_id)}
      ])
  end

  @doc """
  Applies a direct write batch to one node, returning once every write is applied.

  Direct writes use a call for the ack. Propagated node-to-node messages still
  go through `send_to_node/2` and stay casts.
  """
  @spec apply_write_operations(NodeState.node_id(), [term()]) :: :ok
  def apply_write_operations(node_id, operations) when is_list(operations) do
    node_pid = ensure_node_started(node_id)
    :ok = InFlightCounter.increment()
    :ok = GenServer.call(node_pid, {:apply_write_operations, operations})
  end

  # Returns the registered pid for a node, or starts the node when no process is
  # registered yet.
  defp ensure_node_started(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    case GenServer.whereis(NodeRegistry.via_tuple(node_id)) do
      nil -> start_node(node_id)
      node_pid -> node_pid
    end
  end

  # Starts a node under the supervisor and resolves the race where a concurrent
  # caller already started the same node.
  defp start_node(node_id) do
    case NodeSupervisor.start_node(node_id) do
      {:ok, node_pid} -> node_pid
      {:error, {:already_started, node_pid}} -> node_pid
      {:error, reason} -> raise "could not start node: #{inspect(reason)}"
    end
  end
end
