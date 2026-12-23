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

  Lifecycle lives here too: `StreamingGraph.start_graph/1` and
  `StreamingGraph.stop_graph/1` start and stop one
  `StreamingGraph.Graph.Supervisor` per graph id under the application
  supervisor, so a dying graph never takes the application down. The
  application starts one default graph at boot; its id comes from
  `StreamingGraph.default_graph_id/0`.
  """

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graph.Supervisor, as: GraphSupervisor
  alias StreamingGraph.NodeRegistry

  @registry_name __MODULE__

  @stop_timeout_in_milliseconds 5_000
  @stop_poll_interval_in_milliseconds 5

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

  @doc "Returns the pid of the addressed graph's supervisor, or nil when it is not running."
  @spec graph_supervisor_pid(graph_id()) :: pid() | nil
  def graph_supervisor_pid(graph_id) do
    case component(graph_id, :graph_supervisor) do
      {:ok, graph_supervisor_pid} -> graph_supervisor_pid
      :error -> nil
    end
  end

  @doc "Returns whether the addressed graph is currently running."
  @spec running?(graph_id()) :: boolean()
  def running?(graph_id), do: graph_supervisor_pid(graph_id) != nil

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

  @doc """
  Starts a graph instance under the application supervisor.

  Returns `{:ok, graph_supervisor_pid}` once every per-graph component is up,
  or `{:error, {:already_started, graph_supervisor_pid}}` when a graph with
  the same id is already running.
  """
  @spec start_graph(graph_id()) :: {:ok, pid()} | {:error, {:already_started, pid()}}
  def start_graph(graph_id) do
    case Supervisor.start_child(StreamingGraph.Supervisor, GraphSupervisor.child_spec(graph_id)) do
      {:ok, graph_supervisor_pid} ->
        {:ok, graph_supervisor_pid}

      {:ok, graph_supervisor_pid, _child} ->
        {:ok, graph_supervisor_pid}

      {:error, {:already_started, graph_supervisor_pid}} ->
        {:error, {:already_started, graph_supervisor_pid}}

      {:error, :already_present} ->
        # A concurrent `stop_graph/1` can leave the child specification behind
        # between its `terminate_child/2` and `delete_child/2`. Clear the stale
        # specification and retry once.
        :ok = clear_stale_child_spec(graph_id)
        start_graph(graph_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Terminates and deletes a child specification left behind by a concurrent
  # stop. Returns `:ok` when the specification is already gone.
  @spec clear_stale_child_spec(graph_id()) :: :ok
  defp clear_stale_child_spec(graph_id) do
    child_id = GraphSupervisor.child_id(graph_id)

    case Supervisor.terminate_child(StreamingGraph.Supervisor, child_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end

    case Supervisor.delete_child(StreamingGraph.Supervisor, child_id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end

  @doc """
  Stops the addressed graph instance.

  Terminates the graph supervisor, which kills every per-graph component with
  it: node processes, the standing-query ETS table, and the in-flight counter.
  Returns once the graph is fully unregistered: its components are gone from
  `StreamingGraph.Graphs` and the shared node registry holds no nodes of the
  graph anymore, so callers can immediately rely on `context/1` answering
  `:error`. Returns `{:error, :not_running}` for an unknown graph id.
  """
  @spec stop_graph(graph_id()) :: :ok | {:error, :not_running}
  def stop_graph(graph_id) do
    case graph_supervisor_pid(graph_id) do
      nil ->
        {:error, :not_running}

      _graph_supervisor_pid ->
        child_id = GraphSupervisor.child_id(graph_id)
        :ok = Supervisor.terminate_child(StreamingGraph.Supervisor, child_id)
        :ok = Supervisor.delete_child(StreamingGraph.Supervisor, child_id)

        # Registry cleans up a dead component's registrations asynchronously;
        # wait until the graph is fully unregistered so `context/1` answers
        # `:error` as soon as this returns.
        :ok = await_graph_stopped(graph_id, stop_deadline())
        :ok
    end
  end

  # Polls the graphs registry until every registration of the graph is gone and
  # the shared node registry holds no nodes of the graph anymore.
  @spec await_graph_stopped(graph_id(), integer()) :: :ok
  defp await_graph_stopped(graph_id, deadline) do
    if context(graph_id) == :error and graph_supervisor_pid(graph_id) == nil and
         NodeRegistry.list_node_ids(graph_id) == [] do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        raise RuntimeError, "timed out waiting for graph #{inspect(graph_id)} to stop"
      end

      Process.sleep(@stop_poll_interval_in_milliseconds)
      await_graph_stopped(graph_id, deadline)
    end
  end

  @spec stop_deadline() :: integer()
  defp stop_deadline, do: System.monotonic_time(:millisecond) + @stop_timeout_in_milliseconds
end
