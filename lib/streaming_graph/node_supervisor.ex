defmodule StreamingGraph.NodeSupervisor do
  @moduledoc """
  Dynamic supervisor for one graph instance's temporary, lazily started node
  processes.

  One instance per graph; the default graph's instance lives directly under
  the application supervisor until the graph supervisor lands. Nodes are
  addressed through their registration in the addressed graph's
  `StreamingGraph.NodeRegistry` ETS table.
  """

  use DynamicSupervisor

  alias StreamingGraph.Graphs
  alias StreamingGraph.Node
  alias StreamingGraph.NodeState

  @doc "Starts the dynamic supervisor of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: DynamicSupervisor.on_start()
  def start_link(graph_id, options \\ []) when is_binary(graph_id) do
    DynamicSupervisor.start_link(__MODULE__, graph_id, options)
  end

  @doc """
  Starts one node in the addressed graph, resolving that graph's node
  supervisor through `StreamingGraph.Graphs.fetch_component/2`.
  """
  @spec start_node(Graphs.graph_id(), NodeState.node_id()) :: {:ok, pid()} | {:error, term()}
  def start_node(graph_id, node_id) do
    node_supervisor = Graphs.fetch_component(graph_id, :node_supervisor)
    DynamicSupervisor.start_child(node_supervisor, Node.child_spec(graph_id, node_id))
  end

  @doc "Transitional shim: starts one node in the default graph."
  @spec start_node(NodeState.node_id()) :: {:ok, pid()} | {:error, term()}
  def start_node(node_id), do: start_node(StreamingGraph.default_graph_id(), node_id)

  @impl DynamicSupervisor
  def init(graph_id) do
    :ok = Graphs.register_component(graph_id, :node_supervisor, self())
    DynamicSupervisor.init(strategy: :one_for_one)
  end
end
