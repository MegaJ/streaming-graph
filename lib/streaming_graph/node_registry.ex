defmodule StreamingGraph.NodeRegistry do
  @moduledoc """
  Registry that maps each `{graph_id, node_id}` pair to exactly one node
  process.

  The registry process is shared by every graph instance; a graph's nodes are
  scoped by the graph id inside the registry key. `Registry.start_link/1`
  requires an atom name and dynamic atoms are banned, so per-graph registries
  are not separate processes — the scoping happens at the registry key, and
  two graphs can hold the same node id independently.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeState

  @typedoc "The name of this shared registry, as passed to `Registry` functions."
  @type t :: __MODULE__

  @doc "Returns the name of the shared node registry."
  @spec registry_name() :: t()
  def registry_name, do: __MODULE__

  @doc "Returns the child specification for the unique-keyed registry."
  @spec child_spec(keyword()) :: map()
  def child_spec(options \\ []) do
    Registry.child_spec(Keyword.merge([keys: :unique, name: __MODULE__], options))
  end

  @doc "Returns the via tuple used to register and address a node process of the addressed graph."
  @spec via_tuple(Graphs.graph_id(), NodeState.node_id()) ::
          {:via, Registry, {__MODULE__, {Graphs.graph_id(), NodeState.node_id()}}}
  def via_tuple(graph_id, node_id), do: {:via, Registry, {__MODULE__, {graph_id, node_id}}}

  @doc "Transitional shim: via tuple of the default graph."
  @spec via_tuple(NodeState.node_id()) ::
          {:via, Registry, {__MODULE__, {Graphs.graph_id(), NodeState.node_id()}}}
  def via_tuple(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    via_tuple(StreamingGraph.default_graph_id(), node_id)
  end

  @doc """
  Returns the registrations for one node of the addressed graph.

  One `{node_pid, value}` pair while the node is live, `[]` otherwise.
  """
  @spec lookup(Graphs.graph_id(), NodeState.node_id()) :: [{pid(), nil}]
  def lookup(graph_id, node_id), do: Registry.lookup(__MODULE__, {graph_id, node_id})

  @doc "Returns the ids of all live node processes registered for the addressed graph."
  @spec list_node_ids(Graphs.graph_id()) :: [NodeState.node_id()]
  def list_node_ids(graph_id) do
    Registry.select(__MODULE__, [{{{graph_id, :"$1"}, :_, :_}, [], [:"$1"]}])
  end

  @doc "Transitional shim: lists the default graph's live node ids."
  @spec list_node_ids() :: [NodeState.node_id()]
  def list_node_ids, do: list_node_ids(StreamingGraph.default_graph_id())
end
