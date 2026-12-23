defmodule StreamingGraph.NodeSupervisor do
  @moduledoc """
  Dynamic supervisor for one graph instance's temporary, lazily started node
  processes.

  One instance per graph; the default graph's instance lives directly under
  the application supervisor until the graph supervisor lands. Nodes are
  addressed through their registration in `StreamingGraph.NodeRegistry` under
  the graph-scoped key.
  """

  use DynamicSupervisor

  alias StreamingGraph.Graphs
  alias StreamingGraph.Node
  alias StreamingGraph.NodeState

  @doc "Starts the dynamic supervisor of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: DynamicSupervisor.on_start()
  def start_link(graph_id, options \\ []) do
    DynamicSupervisor.start_link(__MODULE__, graph_id, options)
  end

  @doc """
  Starts one node in the addressed graph, resolving the graph's node
  supervisor through `StreamingGraph.Graphs.fetch_context/1`.
  """
  @spec start_node(Graphs.graph_id(), NodeState.node_id()) :: {:ok, pid()} | {:error, term()}
  def start_node(graph_id, node_id) do
    context = Graphs.fetch_context(graph_id)
    DynamicSupervisor.start_child(context.node_supervisor, Node.child_spec(graph_id, node_id))
  end

  @impl DynamicSupervisor
  def init(graph_id) do
    :ok = Graphs.register_component(graph_id, :node_supervisor, self())
    DynamicSupervisor.init(strategy: :one_for_one)
  end
end
