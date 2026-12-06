defmodule StreamingGraph.NodeRouter do
  @moduledoc """
  The only way to address a node process.

  A node is started on the first message. Concurrent starters can race; the
  registry elects one winner and the loser reuses the pid returned in
  `{:error, {:already_started, pid}}`.
  """

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSupervisor

  @doc "Sends one protocol message to a node, starting it if needed."
  @spec send_to_node(NodeState.node_id(), term()) :: :ok
  def send_to_node(node_id, message) do
    node_pid = ensure_node_started(node_id)
    :ok = InFlightCounter.increment()
    GenServer.cast(node_pid, message)
  end

  @doc "Returns a node's snapshot, starting the node if needed."
  @spec get_node_snapshot(NodeState.node_id()) :: NodeState.t()
  def get_node_snapshot(node_id) do
    node_pid = ensure_node_started(node_id)
    GenServer.call(node_pid, :get_node_snapshot)
  end

  @doc """
  Returns a node's snapshot only when the node is already running.

  This is a read-only path for inspection. It does not start nodes and returns
  `{:error, :not_started}` when the node is not currently registered.
  """
  @spec fetch_node_snapshot(NodeState.node_id()) :: {:ok, NodeState.t()} | {:error, :not_started}
  def fetch_node_snapshot(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    case GenServer.whereis(NodeRegistry.via_tuple(node_id)) do
      nil -> {:error, :not_started}
      node_pid -> safe_get_node_snapshot(node_pid)
    end
  end

  @doc """
  Creates an edge by delivering a half-edge to each endpoint.

  Both deliveries go through `send_to_node/2`, so they are tracked for
  quiescence. There is no cross-node transaction: one endpoint may temporarily
  hold its half-edge before the other one does.
  """
  @spec create_edge(NodeState.node_id(), String.t(), NodeState.node_id()) :: :ok
  def create_edge(source_id, edge_type, target_id) when is_binary(edge_type) do
    :ok = send_to_node(source_id, {:add_half_edge, {:outgoing, edge_type, target_id}})
    :ok = send_to_node(target_id, {:add_half_edge, {:incoming, edge_type, source_id}})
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

  defp safe_get_node_snapshot(node_pid) do
    {:ok, GenServer.call(node_pid, :get_node_snapshot)}
  catch
    :exit, _reason -> {:error, :not_started}
  end

  defp ensure_node_started(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    case GenServer.whereis(NodeRegistry.via_tuple(node_id)) do
      nil -> start_node(node_id)
      node_pid -> node_pid
    end
  end

  defp start_node(node_id) do
    case NodeSupervisor.start_node(node_id) do
      {:ok, node_pid} -> node_pid
      {:error, {:already_started, node_pid}} -> node_pid
      {:error, reason} -> raise "could not start node: #{inspect(reason)}"
    end
  end
end
