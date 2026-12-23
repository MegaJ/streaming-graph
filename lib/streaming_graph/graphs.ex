defmodule StreamingGraph.Graphs do
  @moduledoc """
  Maps graph ids to the per-graph components of each running graph instance.

  The registry holds one unique key per graph component
  (`{graph_id, component}`), whose value is the resolved resource: a pid for
  process components, an ETS table ref for the per-graph standing-query
  registry, and a `:counters` ref for the per-graph in-flight counter. Each
  component registers itself from its own `init/1`, so a restarted component
  re-registers with a fresh resource and every later context resolution picks
  it up.

  There are no dynamic atoms: per-graph components are unnamed processes
  addressed through the resolved pids and refs in
  `StreamingGraph.Graph.Context`.
  """

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.NodeRegistry

  @registry_name __MODULE__

  @typedoc "The caller-chosen id of one graph instance."
  @type graph_id :: String.t()

  @typedoc "One per-graph component kind."
  @type component ::
          :graph_supervisor
          | :node_supervisor
          | :standing_query_registry
          | :standing_query_manager
          | :in_flight_counter

  @typedoc "The resolved resource of one per-graph component."
  @type resource :: pid() | :ets.tid() | :counters.counters_ref()

  @doc "Returns the child specification for the graphs registry."
  @spec child_spec(keyword()) :: map()
  def child_spec(options \\ []) do
    Registry.child_spec(Keyword.merge([keys: :unique, name: @registry_name], options))
  end

  @doc """
  Registers `resource` under `{graph_id, component}` on behalf of the calling
  process. Called by each per-graph component from its own `init/1`.
  """
  @spec register_component(graph_id(), component(), resource()) :: :ok
  def register_component(graph_id, component, resource) do
    {:ok, _owner_pid} = Registry.register(@registry_name, {graph_id, component}, resource)
    :ok
  end

  @doc "Returns the live resource registered for `{graph_id, component}`."
  @spec component(graph_id(), component()) :: {:ok, resource()} | :error
  def component(graph_id, component) do
    case Registry.lookup(@registry_name, {graph_id, component}) do
      [{_owner_pid, resource}] -> {:ok, resource}
      [] -> :error
    end
  end

  @doc "Returns the ids of every currently running graph."
  @spec list_graph_ids() :: [graph_id()]
  def list_graph_ids do
    @registry_name
    |> Registry.select([{{{:"$1", :_}, :_, :_}, [], [:"$1"]}])
    |> Enum.uniq()
  end

  @doc """
  Returns the addressed graph's context when the graph is running.

  The context is resolved from the graph's live component registrations on
  every call, so it reflects component restarts. It is `:error` exactly when
  the graph is not running.
  """
  @spec context(graph_id()) :: {:ok, Context.t()} | :error
  def context(graph_id) do
    with {:ok, node_supervisor} <- component(graph_id, :node_supervisor),
         {:ok, standing_query_table} <- component(graph_id, :standing_query_registry),
         {:ok, in_flight_counter} <- component(graph_id, :in_flight_counter),
         {:ok, standing_query_manager} <- component(graph_id, :standing_query_manager) do
      {:ok,
       %Context{
         graph_id: graph_id,
         node_registry: NodeRegistry.registry_name(),
         node_supervisor: node_supervisor,
         standing_query_table: standing_query_table,
         in_flight_counter: in_flight_counter,
         standing_query_manager: standing_query_manager
       }}
    end
  end

  @doc """
  Returns the addressed graph's context, raising when the graph is not running.
  """
  @spec fetch_context(graph_id()) :: Context.t()
  def fetch_context(graph_id) do
    case context(graph_id) do
      {:ok, context} -> context
      :error -> raise ArgumentError, "graph #{inspect(graph_id)} is not running"
    end
  end
end
