defmodule StreamingGraph.NodeSupervisor do
  @moduledoc """
  Dynamic supervisor for the temporary, lazily started node processes.
  """

  use DynamicSupervisor

  alias StreamingGraph.Graphs
  alias StreamingGraph.Node
  alias StreamingGraph.NodeState

  @doc "Starts the dynamic supervisor."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []) do
    DynamicSupervisor.start_link(__MODULE__, :ok, Keyword.put(options, :name, __MODULE__))
  end

  @doc "Starts one node, propagating `:already_started` with the winning pid on a race."
  @spec start_node(NodeState.node_id()) :: {:ok, pid()} | {:error, term()}
  def start_node(node_id) do
    DynamicSupervisor.start_child(__MODULE__, Node.child_spec(node_id))
  end

  @impl DynamicSupervisor
  def init(:ok) do
    :ok = Graphs.register_component(StreamingGraph.default_graph_id(), :node_supervisor, self())
    DynamicSupervisor.init(strategy: :one_for_one)
  end
end
