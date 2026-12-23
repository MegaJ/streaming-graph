defmodule StreamingGraph.StandingQuery.Manager do
  @moduledoc """
  Owns one graph's standing-query registration and delivers its root match
  notifications.

  Registration stores the compiled query in the graph's
  `StreamingGraph.StandingQuery.Registry` and broadcasts
  `{:register_standing_query, standing_query}` to every live node of the same
  graph. Nodes report root `false -> true` transitions via
  `{:standing_query_matched, standing_query_id, root_node_id}`; the manager
  receives those notifications, records the match, and delivers it to the
  registered `:on_match` callback as `%{result_name => root_node_id}`.

  One instance per graph lives under that graph's
  `StreamingGraph.Graph.Supervisor`. The zero-arity and single-query-id
  functions are transitional shims that operate on the default graph
  (`StreamingGraph.default_graph_id/0`); they keep the current suite green
  until suites move to private instances.
  """

  use GenServer

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeState
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry

  require Logger

  @type match :: %{optional(String.t()) => NodeState.node_id()}
  @type on_match_callback :: (match() -> term())
  @type register_option :: {:on_match, on_match_callback() | nil}
  @type register_result :: {:ok, StandingQuery.standing_query_id()} | {:error, term()}
  @type state :: %{
          graph_id: Graphs.graph_id(),
          callbacks: %{
            optional(StandingQuery.standing_query_id()) => on_match_callback() | nil
          },
          matches_by_query: %{
            optional(StandingQuery.standing_query_id()) => [match()]
          },
          matched_query_to_node_ids: %{
            optional(StandingQuery.standing_query_id()) => MapSet.t(NodeState.node_id())
          }
        }

  @doc "Starts the standing-query manager of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: GenServer.on_start()
  def start_link(graph_id, options \\ []) do
    GenServer.start_link(__MODULE__, graph_id, options)
  end

  @doc """
  Registers a compiled standing query in the addressed graph and broadcasts it
  to all of that graph's live nodes.

  Supports `:on_match`, a 1-arity callback invoked with `%{result_name => root_node_id}`
  on each root `false -> true` match notification. The two-arity clauses that
  take the query first are transitional shims for the default graph
  (`StreamingGraph.default_graph_id/0`).
  """
  @spec register(Graphs.graph_id(), StandingQuery.t(), [register_option()]) :: register_result()
  def register(graph_id, %StandingQuery{} = standing_query, options) when is_binary(graph_id) do
    on_match = Keyword.get(options, :on_match)

    # `nil` means "record matches without a callback"; anything else must be a
    # 1-arity function.
    if on_match != nil and not is_function(on_match, 1) do
      raise ArgumentError, "expected :on_match to be a 1-arity function or nil"
    end

    manager_pid = Graphs.fetch_context(graph_id).standing_query_manager
    GenServer.call(manager_pid, {:register_standing_query, standing_query, on_match})
  end

  @spec register(Graphs.graph_id(), StandingQuery.t()) :: register_result()
  def register(graph_id, %StandingQuery{} = standing_query) when is_binary(graph_id) do
    register(graph_id, standing_query, [])
  end

  @spec register(StandingQuery.t(), [register_option()]) :: register_result()
  def register(%StandingQuery{} = standing_query, options) when is_list(options) do
    register(StreamingGraph.default_graph_id(), standing_query, options)
  end

  @spec register(StandingQuery.t()) :: register_result()
  def register(%StandingQuery{} = standing_query) do
    register(StreamingGraph.default_graph_id(), standing_query, [])
  end

  @doc """
  Delivers a root match notification from a node of the addressed graph to that
  graph's manager.

  Increments the graph's `InFlightCounter` before casting so
  `Testing.wait_for_quiescence/2` waits until match callbacks and recording
  complete.
  """
  @spec notify_match(Graphs.graph_id(), StandingQuery.standing_query_id(), NodeState.node_id()) ::
          :ok
  def notify_match(graph_id, standing_query_id, root_node_id)
      when is_binary(graph_id) and is_binary(standing_query_id) and is_binary(root_node_id) and
             byte_size(root_node_id) == 16 do
    :ok = InFlightCounter.increment(graph_id)
    manager_pid = Graphs.fetch_context(graph_id).standing_query_manager
    GenServer.cast(manager_pid, {:standing_query_matched, standing_query_id, root_node_id})
  end

  @doc "Transitional shim: delivers the match notification to the default graph's manager."
  @spec notify_match(StandingQuery.standing_query_id(), NodeState.node_id()) :: :ok
  def notify_match(standing_query_id, root_node_id)
      when is_binary(standing_query_id) and is_binary(root_node_id) and
             byte_size(root_node_id) == 16 do
    notify_match(StreamingGraph.default_graph_id(), standing_query_id, root_node_id)
  end

  @doc "Returns the addressed graph's recorded match rows in emission order for `standing_query_id`."
  @spec matches(Graphs.graph_id(), StandingQuery.standing_query_id()) :: [match()]
  def matches(graph_id, standing_query_id)
      when is_binary(graph_id) and is_binary(standing_query_id) do
    manager_pid = Graphs.fetch_context(graph_id).standing_query_manager
    GenServer.call(manager_pid, {:matches, standing_query_id})
  end

  @doc "Transitional shim: reads match rows from the default graph's manager."
  @spec matches(StandingQuery.standing_query_id()) :: [match()]
  def matches(standing_query_id) when is_binary(standing_query_id) do
    matches(StreamingGraph.default_graph_id(), standing_query_id)
  end

  @doc "Returns the set of matched root node ids recorded in the addressed graph for `standing_query_id`."
  @spec matched_node_ids(Graphs.graph_id(), StandingQuery.standing_query_id()) ::
          MapSet.t(NodeState.node_id())
  def matched_node_ids(graph_id, standing_query_id)
      when is_binary(graph_id) and is_binary(standing_query_id) do
    manager_pid = Graphs.fetch_context(graph_id).standing_query_manager
    GenServer.call(manager_pid, {:matched_node_ids, standing_query_id})
  end

  @doc "Transitional shim: reads matched node ids from the default graph's manager."
  @spec matched_node_ids(StandingQuery.standing_query_id()) :: MapSet.t(NodeState.node_id())
  def matched_node_ids(standing_query_id) when is_binary(standing_query_id) do
    matched_node_ids(StreamingGraph.default_graph_id(), standing_query_id)
  end

  @doc "Clears the addressed graph's recorded matches and callbacks. Intended for tests."
  @spec clear(Graphs.graph_id()) :: :ok
  def clear(graph_id) when is_binary(graph_id) do
    manager_pid = Graphs.fetch_context(graph_id).standing_query_manager
    GenServer.call(manager_pid, :clear)
  end

  @doc "Transitional shim: clears the default graph's recorded matches and callbacks."
  @spec clear() :: :ok
  def clear, do: clear(StreamingGraph.default_graph_id())

  @impl GenServer
  def init(graph_id) do
    :ok = Graphs.register_component(graph_id, :standing_query_manager, self())
    {:ok, initial_state(graph_id)}
  end

  @impl GenServer
  def handle_call(
        {:register_standing_query, %StandingQuery{} = standing_query, on_match},
        _from,
        state
      ) do
    standing_query_id = standing_query.standing_query_id
    :ok = StandingQueryRegistry.put(state.graph_id, standing_query)
    :ok = broadcast_to_live_nodes(state.graph_id, {:register_standing_query, standing_query})

    updated_state = %{
      state
      | callbacks: Map.put(state.callbacks, standing_query_id, on_match),
        matches_by_query: Map.put(state.matches_by_query, standing_query_id, []),
        matched_query_to_node_ids:
          Map.put(state.matched_query_to_node_ids, standing_query_id, MapSet.new())
    }

    {:reply, {:ok, standing_query_id}, updated_state}
  end

  @impl GenServer
  def handle_call({:matches, standing_query_id}, _from, state) do
    matches =
      state.matches_by_query
      |> Map.get(standing_query_id, [])
      |> Enum.reverse()

    {:reply, matches, state}
  end

  @impl GenServer
  def handle_call({:matched_node_ids, standing_query_id}, _from, state) do
    node_ids = Map.get(state.matched_query_to_node_ids, standing_query_id, MapSet.new())
    {:reply, node_ids, state}
  end

  @impl GenServer
  def handle_call(:clear, _from, state), do: {:reply, :ok, initial_state(state.graph_id)}

  # Nodes use casts so a slow or user-supplied `:on_match` callback cannot block
  # the node process or deadlock if the callback calls back into the graph.
  # `notify_match/3` increments the graph's `InFlightCounter` before casting, so
  # quiescence still waits for the callback and recording to finish.
  @impl GenServer
  def handle_cast({:standing_query_matched, standing_query_id, root_node_id}, state) do
    updated_state =
      try do
        record_and_dispatch_match(state, standing_query_id, root_node_id)
      after
        InFlightCounter.decrement(state.graph_id)
      end

    {:noreply, updated_state}
  end

  # Returns the empty manager state of one graph.
  @spec initial_state(Graphs.graph_id()) :: state()
  defp initial_state(graph_id) do
    %{
      graph_id: graph_id,
      callbacks: %{},
      matches_by_query: %{},
      matched_query_to_node_ids: %{}
    }
  end

  # Records one match row for a known query, then invokes its callback. Unknown
  # queries are logged and ignored.
  defp record_and_dispatch_match(state, standing_query_id, root_node_id) do
    case StandingQueryRegistry.get(state.graph_id, standing_query_id) do
      {:ok, %StandingQuery{} = standing_query} ->
        result_key = standing_query.result_name || standing_query.root_subpattern_id || "root"
        match = %{result_key => root_node_id}

        invoke_callback(Map.get(state.callbacks, standing_query_id), standing_query_id, match)

        %{
          state
          | matches_by_query:
              Map.update(
                state.matches_by_query,
                standing_query_id,
                [match],
                &[match | &1]
              ),
            matched_query_to_node_ids:
              Map.update(
                state.matched_query_to_node_ids,
                standing_query_id,
                MapSet.new([root_node_id]),
                &MapSet.put(&1, root_node_id)
              )
        }

      :error ->
        Logger.warning(
          "StandingQueryManager ignored match notification for unknown standing query " <>
            "#{inspect(standing_query_id)} (root node #{NodeId.to_string(root_node_id)})"
        )

        state
    end
  end

  # A missing callback means matches are still recorded, just not delivered.
  defp invoke_callback(nil, _standing_query_id, _match), do: :ok

  # Invokes the registered callback, logging instead of crashing the manager when
  # user code raises.
  defp invoke_callback(callback, standing_query_id, match) when is_function(callback, 1) do
    callback.(match)
    :ok
  rescue
    exception ->
      Logger.warning(
        "StandingQueryManager on_match callback failed for #{inspect(standing_query_id)}: " <>
          Exception.message(exception)
      )

      :ok
  end

  # Sends one message to every node that is currently alive in the addressed graph.
  @spec broadcast_to_live_nodes(Graphs.graph_id(), term()) :: :ok
  defp broadcast_to_live_nodes(graph_id, message) do
    graph_id
    |> NodeRegistry.list_node_ids()
    |> Enum.each(fn node_id -> NodeRouter.send_to_node(graph_id, node_id, message) end)

    :ok
  end
end
