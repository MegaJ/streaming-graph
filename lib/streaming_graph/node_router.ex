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
