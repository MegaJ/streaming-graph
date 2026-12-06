defmodule StreamingGraph.Visualization do
  @moduledoc """
  Read-only inspection API for graph nodes.

  This boundary is intentionally pure and non-mutating: it projects snapshots of
  live nodes for visualization or debugging and never starts nodes as a side
  effect of inspection.
  """

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeState
  alias StreamingGraph.Visualization.NodeDetail

  @doc """
  Returns projected details for all currently live nodes.

  Nodes that exit while the list is being collected are skipped. Missing or
  unstarted nodes are never created.
  """
  @spec list_node_details() :: [NodeDetail.t()]
  def list_node_details do
    NodeRegistry.list_node_ids()
    |> Enum.sort()
    |> Enum.flat_map(fn node_id ->
      case get_node_detail(node_id) do
        {:ok, node_detail} -> [node_detail]
        {:error, :not_started} -> []
      end
    end)
  end

  @doc """
  Returns a projected detail for a live node.

  This function is read-only: it does not start nodes. If the node is not
  running, or exits before it can answer the snapshot call, it returns
  `{:error, :not_started}`.
  """
  @spec get_node_detail(NodeState.node_id() | String.t()) ::
          {:ok, NodeDetail.t()} | {:error, :not_started | :invalid_node_id}
  def get_node_detail(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    case NodeRouter.fetch_node_snapshot(node_id) do
      {:ok, node_state} -> {:ok, NodeDetail.from_node_state(node_state)}
      {:error, :not_started} -> {:error, :not_started}
    end
  end

  def get_node_detail(node_id_string) when is_binary(node_id_string) do
    case NodeId.parse(node_id_string) do
      {:ok, node_id} -> get_node_detail(node_id)
      {:error, :invalid_node_id} -> {:error, :invalid_node_id}
    end
  end

  def get_node_detail(_invalid_node_id), do: {:error, :invalid_node_id}
end
