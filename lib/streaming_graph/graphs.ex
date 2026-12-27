defmodule StreamingGraph.Graphs do
  @moduledoc """
  Directory of the per-graph components of each running graph instance.

  This atom-named `Registry` maps `{graph_id, component}` to that component's
  live resource: a pid for process components, an ETS table ref for the
  standing-query and node registries, and a `:counters` ref for the in-flight
  counter. Each component registers itself from its own `init/1`, so a
  restarted component re-registers with a fresh resource and every later
  lookup sees it.

  Per-graph processes are named with `:via` tuples referencing this registry
  (`via_tuple/2`), so no dynamic atoms are needed and a caller-supplied string
  `graph_id` (a UUID or display name) can name any graph. Callers resolve only
  the component they need through `fetch_component/2` on each use and never
  store a resource in long-lived state.
  """

  @registry_name __MODULE__

  @typedoc "The caller-chosen id of one graph instance."
  @type graph_id :: String.t()

  @typedoc "One per-graph component kind."
  @type component ::
          :graph_supervisor
          | :node_registry
          | :node_table
          | :node_supervisor
          | :standing_query_registry
          | :standing_query_manager
          | :in_flight_counter

  @typedoc "The live resource of one per-graph component."
  @type resource :: pid() | :ets.tid() | :counters.counters_ref()

  @typedoc "The `:via` name of one per-graph component process."
  @type via_tuple :: {:via, Registry, {__MODULE__, {graph_id(), component()}}}

  @doc "Returns the child specification for the graphs registry."
  @spec child_spec(keyword()) :: map()
  def child_spec(options \\ []) do
    Registry.child_spec(Keyword.merge([keys: :unique, name: @registry_name], options))
  end

  @doc """
  Returns the `:via` name under which the addressed per-graph process is
  registered in this registry. Pass it as the `:name` option of `start_link/1`.
  """
  @spec via_tuple(graph_id(), component()) :: via_tuple()
  def via_tuple(graph_id, component),
    do: {:via, Registry, {@registry_name, {graph_id, component}}}

  @doc """
  Registers `resource` under `{graph_id, component}` on behalf of the calling
  process. Called by resource-bearing components from their own `init/1`.
  """
  @spec register_component(graph_id(), component(), resource()) :: :ok
  def register_component(graph_id, component, resource) do
    {:ok, _owner_pid} = Registry.register(@registry_name, {graph_id, component}, resource)
    :ok
  end

  @doc """
  Returns the live resource registered for `{graph_id, component}`, raising
  when the component is not running. One local ETS read in the caller.
  """
  @spec fetch_component(graph_id(), component()) :: resource()
  def fetch_component(graph_id, component) do
    case Registry.lookup(@registry_name, {graph_id, component}) do
      [{_owner_pid, resource}] ->
        resource

      [] ->
        raise ArgumentError,
              "component #{inspect(component)} of graph #{inspect(graph_id)} is not running"
    end
  end

  @doc "Returns the ids of every currently running graph."
  @spec list_graph_ids() :: [graph_id()]
  def list_graph_ids do
    @registry_name
    |> Registry.select([{{{:"$1", :_}, :_, :_}, [], [:"$1"]}])
    |> Enum.uniq()
  end
end
