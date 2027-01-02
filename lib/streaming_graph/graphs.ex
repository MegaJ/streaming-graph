defmodule StreamingGraph.Graphs do
  @moduledoc """
  Directory of the per-graph components of each running graph instance.

  This atom-named `Registry` maps `{graph_id, component}` to that component's
  live resource: a pid for process components, an ETS table ref for the
  standing-query registry and the per-graph node table, and an `:atomics` ref
  for the in-flight counter. Each component registers itself from its own
  `init/1`, so a restarted component re-registers with a fresh resource and
  every later lookup sees it.

  Per-graph processes are named with `:via` tuples referencing this registry
  (`via_tuple/2`), so no dynamic atoms are needed and a caller-supplied string
  `graph_id` (a UUID or display name) can name any graph. Callers resolve only
  the component they need through `fetch_component/2` on each use and never
  store a resource in long-lived state. `fetch_context/1` resolves all
  components into a `StreamingGraph.Graph.Context` struct for inspection and
  debugging.

  Lifecycle lives here too: `StreamingGraph.start_graph/1` and
  `StreamingGraph.stop_graph/1` start and stop one
  `StreamingGraph.Graph.Supervisor` per graph id under the application
  supervisor, so a dying graph never takes the application down. The
  application does not start any graph at boot: a host starts graphs on demand
  with `StreamingGraph.start_graph/1` or by placing a
  `StreamingGraph.Graph.Supervisor` child in its own supervision tree. A
  host-owned graph supervisor is stopped by its owning supervisor, not by
  `stop_graph/1`.
  """

  alias StreamingGraph.Graph.Context
  alias StreamingGraph.Graph.Supervisor, as: GraphSupervisor

  @stop_timeout_in_milliseconds 5_000
  @stop_poll_interval_in_milliseconds 5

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
          | :persistence_store

  @typedoc "The live resource of one per-graph component."
  @type resource ::
          pid()
          | :ets.tid()
          | :atomics.atomics_ref()
          | StreamingGraph.Persistence.Store.Handle.t()

  @typedoc "The `:via` name of one per-graph component process."
  @type via_tuple :: {:via, Registry, {__MODULE__, {graph_id(), component()}}}

  @doc "Returns the child specification for the graphs registry."
  @spec child_spec(keyword()) :: map()
  def child_spec(options \\ []) do
    Registry.child_spec(Keyword.merge([keys: :unique, name: __MODULE__], options))
  end

  @doc """
  Returns the `:via` name under which the addressed per-graph process is
  registered in this registry. Pass it as the `:name` option of `start_link/1`.
  """
  @spec via_tuple(graph_id(), component()) :: via_tuple()
  def via_tuple(graph_id, component), do: {:via, Registry, {__MODULE__, {graph_id, component}}}

  @doc """
  Registers `resource` under `{graph_id, component}` on behalf of the calling
  process. Called by resource-bearing components from their own `init/1`.
  """
  @spec register_component(graph_id(), component(), resource()) :: :ok
  def register_component(graph_id, component, resource) do
    {:ok, _owner_pid} = Registry.register(__MODULE__, {graph_id, component}, resource)
    :ok
  end

  @doc "Returns the live resource registered for `{graph_id, component}`, or `:error`."
  @spec component(graph_id(), component()) :: {:ok, resource()} | :error
  def component(graph_id, component) do
    case Registry.lookup(__MODULE__, {graph_id, component}) do
      [{owner_pid, resource}] -> {:ok, resource || owner_pid}
      [] -> :error
    end
  end

  @doc """
  Returns the live resource registered for `{graph_id, component}`, raising
  when the component is not running. For `:via`-registered processes, which
  store no resource value, this returns the owning pid. One local ETS read in
  the caller.
  """
  @spec fetch_component(graph_id(), component()) :: resource()
  def fetch_component(graph_id, component) do
    case component(graph_id, component) do
      {:ok, resource} ->
        resource

      :error ->
        raise ArgumentError,
              "component #{inspect(component)} of graph #{inspect(graph_id)} is not running"
    end
  end

  @doc """
  Returns the addressed graph's context, raising when the graph is not running.

  Resolves every component from its live registration on each call, so the
  snapshot reflects component restarts and is useful for inspection and
  debugging. Normal callers resolve only the component they need with
  `fetch_component/2`; nothing is cached.
  """
  @spec fetch_context(graph_id()) :: Context.t()
  def fetch_context(graph_id) do
    %Context{
      graph_id: graph_id,
      node_registry: fetch_component(graph_id, :node_registry),
      node_table: fetch_component(graph_id, :node_table),
      node_supervisor: fetch_component(graph_id, :node_supervisor),
      standing_query_table: fetch_component(graph_id, :standing_query_registry),
      in_flight_counter: fetch_component(graph_id, :in_flight_counter),
      standing_query_manager: fetch_component(graph_id, :standing_query_manager),
      persistence_store: fetch_component(graph_id, :persistence_store)
    }
  end

  @doc "Returns the ids of every currently running graph."
  @spec list_graph_ids() :: [graph_id()]
  def list_graph_ids do
    # A persistence store is graph-independent: a host-owned store may serve a
    # graph id whose supervisor is stopped (persistence.md section 10.2), so a
    # bare store registration does not make a graph "running".
    match_spec = [
      {{{:"$1", :"$2"}, :_, :_}, [{:"/=", :"$2", :persistence_store}], [:"$1"]}
    ]

    __MODULE__
    |> Registry.select(match_spec)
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
  Starts a graph instance under the application supervisor.

  Returns `{:ok, graph_supervisor_pid}` once every per-graph component is up,
  or `{:error, {:already_started, graph_supervisor_pid}}` when a graph with
  the same id is already running, including a graph owned by a host
  supervision tree.
  """
  @spec start_graph(graph_id()) :: {:ok, pid()} | {:error, {:already_started, pid()}}
  def start_graph(graph_id) do
    case graph_supervisor_pid(graph_id) do
      nil -> start_unregistered_graph(graph_id)
      graph_supervisor_pid -> {:error, {:already_started, graph_supervisor_pid}}
    end
  end

  @doc false
  # Starts a graph under `StreamingGraph.Supervisor` once no graph with the id
  # is registered. Returns `{:error, {:already_started, graph_supervisor_pid}}`
  # when a concurrent start wins the race and registers first.
  @spec start_unregistered_graph(graph_id()) ::
          {:ok, pid()} | {:error, {:already_started, pid()}} | {:error, term()}
  defp start_unregistered_graph(graph_id) do
    case Supervisor.start_child(StreamingGraph.Supervisor, GraphSupervisor.child_spec(graph_id)) do
      {:ok, graph_supervisor_pid} ->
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

    with :ok <- Supervisor.terminate_child(StreamingGraph.Supervisor, child_id),
         :ok <- Supervisor.delete_child(StreamingGraph.Supervisor, child_id) do
      :ok
    else
      {:error, :not_found} -> :ok
    end
  end

  @doc """
  Stops the addressed graph instance started under the application supervisor.

  Terminates the graph supervisor, which kills every per-graph component with
  it: the node registry and node processes, the standing-query ETS table, and
  the in-flight counter. Returns once the graph's process-tree components are
  fully unregistered, so callers can immediately rely on `fetch_context/1`
  raising for them. A persistence-store registration is excluded from that
  check: a host-owned store may outlive the graph it served. Returns
  `{:error, :not_running}` for an unknown graph id, and
  `{:error, :not_managed}` for a graph owned by a host supervision tree, which
  the owning supervisor must stop; such a graph is left running.
  """
  @spec stop_graph(graph_id()) :: :ok | {:error, :not_running | :not_managed}
  def stop_graph(graph_id) do
    case graph_supervisor_pid(graph_id) do
      nil ->
        {:error, :not_running}

      _graph_supervisor_pid ->
        child_id = GraphSupervisor.child_id(graph_id)

        case Supervisor.terminate_child(StreamingGraph.Supervisor, child_id) do
          :ok ->
            :ok = Supervisor.delete_child(StreamingGraph.Supervisor, child_id)

            # Registry cleans up a dead component's registrations asynchronously;
            # wait until the graph is fully unregistered so `fetch_context/1`
            # fails as soon as this returns.
            :ok = await_graph_stopped(graph_id, stop_deadline())
            :ok

          {:error, :not_found} ->
            {:error, :not_managed}
        end
    end
  end

  # Polls the graphs registry until the graph's process-tree components are
  # all gone. The persistence-store registration is deliberately excluded: a
  # host-owned or test-owned store may outlive the graph it served, and the
  # store is not part of the graph's process tree.
  @spec await_graph_stopped(graph_id(), integer()) :: :ok
  defp await_graph_stopped(graph_id, deadline) do
    if graph_supervisor_pid(graph_id) == nil and not process_components_running?(graph_id) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        raise RuntimeError, "timed out waiting for graph #{inspect(graph_id)} to stop"
      end

      Process.sleep(@stop_poll_interval_in_milliseconds)
      await_graph_stopped(graph_id, deadline)
    end
  end

  @spec process_components_running?(graph_id()) :: boolean()
  defp process_components_running?(graph_id) do
    match_spec = [
      {{{graph_id, :"$2"}, :_, :_}, [{:"/=", :"$2", :persistence_store}], [:"$2"]}
    ]

    Registry.select(__MODULE__, match_spec) != []
  end

  @spec stop_deadline() :: integer()
  defp stop_deadline, do: System.monotonic_time(:millisecond) + @stop_timeout_in_milliseconds
end
