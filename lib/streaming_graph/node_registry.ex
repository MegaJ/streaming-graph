defmodule StreamingGraph.NodeRegistry do
  @moduledoc """
  Registry that maps each canonical node id to exactly one node process.
  """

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

  @doc "Returns the via tuple used to register and address a node process."
  @spec via_tuple(NodeState.node_id()) :: {:via, Registry, {__MODULE__, NodeState.node_id()}}
  def via_tuple(node_id), do: {:via, Registry, {__MODULE__, node_id}}

  @doc "Returns the ids of all live node processes registered in this registry."
  @spec list_node_ids() :: [NodeState.node_id()]
  def list_node_ids do
    Registry.select(__MODULE__, [{{:"$1", :_, :_}, [], [:"$1"]}])
  end
end
