defmodule StreamingGraph.StandingQuery.Manager do
  @moduledoc """
  Owns standing-query registration and delivers root match notifications.

  Registration stores the compiled query in `StreamingGraph.StandingQuery.Registry`
  and broadcasts `{:register_standing_query, standing_query}` to every live node.
  Nodes report root `false -> true` transitions via
  `{:standing_query_matched, standing_query_id, root_node_id}`; the manager
  receives those notifications, records the match, and delivers it to the
  registered `:on_match` callback as `%{result_name => root_node_id}`.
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

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: __MODULE__)
  end

  @doc """
  Registers a compiled standing query and broadcasts it to all live nodes.

  Supports `:on_match`, a 1-arity callback invoked with `%{result_name => root_node_id}`
  on each root `false -> true` match notification.
  """
  @spec register(StandingQuery.t(), [register_option()]) :: register_result()
  def register(%StandingQuery{} = standing_query, options \\ []) do
    on_match = Keyword.get(options, :on_match)

    # `nil` means "record matches without a callback"; anything else must be a
    # 1-arity function.
    if on_match != nil and not is_function(on_match, 1) do
      raise ArgumentError, "expected :on_match to be a 1-arity function or nil"
    end

    GenServer.call(__MODULE__, {:register_standing_query, standing_query, on_match})
  end

  @doc """
  Delivers a root match notification from a node to the manager.

  Increments `InFlightCounter` before casting so `Testing.wait_for_quiescence/1`
  waits until match callbacks and recording complete.
  """
  @spec notify_match(StandingQuery.standing_query_id(), NodeState.node_id()) :: :ok
  def notify_match(standing_query_id, root_node_id)
      when is_binary(standing_query_id) and is_binary(root_node_id) and
             byte_size(root_node_id) == 16 do
    :ok = InFlightCounter.increment()
    GenServer.cast(__MODULE__, {:standing_query_matched, standing_query_id, root_node_id})
  end

  @doc "Returns recorded match rows in emission order for `standing_query_id`."
  @spec matches(StandingQuery.standing_query_id()) :: [match()]
  def matches(standing_query_id) when is_binary(standing_query_id) do
    GenServer.call(__MODULE__, {:matches, standing_query_id})
  end

  @doc "Returns the set of matched root node ids recorded for `standing_query_id`."
  @spec matched_node_ids(StandingQuery.standing_query_id()) :: MapSet.t(NodeState.node_id())
  def matched_node_ids(standing_query_id) when is_binary(standing_query_id) do
    GenServer.call(__MODULE__, {:matched_node_ids, standing_query_id})
  end

  @doc "Clears recorded matches and callbacks. Intended for tests."
  @spec clear() :: :ok
  def clear do
    GenServer.call(__MODULE__, :clear)
  end

  @impl GenServer
  def init(_options) do
    :ok =
      Graphs.register_component(
        StreamingGraph.default_graph_id(),
        :standing_query_manager,
        self()
      )

    {:ok, initial_state()}
  end

  @impl GenServer
  def handle_call(
        {:register_standing_query, %StandingQuery{} = standing_query, on_match},
        _from,
        state
      ) do
    standing_query_id = standing_query.standing_query_id
    :ok = StandingQueryRegistry.put(standing_query)
    :ok = broadcast_to_live_nodes({:register_standing_query, standing_query})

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
  def handle_call(:clear, _from, _state) do
    {:reply, :ok, initial_state()}
  end

  # Nodes use casts so a slow or user-supplied `:on_match` callback cannot block
  # the node process or deadlock if the callback calls back into the graph.
  # `notify_match/2` increments `InFlightCounter` before casting, so quiescence
  # still waits for the callback and recording to finish.
  @impl GenServer
  def handle_cast({:standing_query_matched, standing_query_id, root_node_id}, state) do
    updated_state =
      try do
        record_and_dispatch_match(state, standing_query_id, root_node_id)
      after
        InFlightCounter.decrement()
      end

    {:noreply, updated_state}
  end

  # Returns the empty manager state.
  @spec initial_state() :: state()
  defp initial_state do
    %{
      callbacks: %{},
      matches_by_query: %{},
      matched_query_to_node_ids: %{}
    }
  end

  # Records one match row for a known query, then invokes its callback. Unknown
  # queries are logged and ignored.
  defp record_and_dispatch_match(state, standing_query_id, root_node_id) do
    case StandingQueryRegistry.get(standing_query_id) do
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

  # Sends one message to every node that is currently alive.
  @spec broadcast_to_live_nodes(term()) :: :ok
  defp broadcast_to_live_nodes(message) do
    node_table = Graphs.fetch_component(StreamingGraph.default_graph_id(), :node_table)

    node_table
    |> NodeRegistry.list_node_ids()
    |> Enum.each(fn node_id -> NodeRouter.send_to_node(node_id, message) end)

    :ok
  end
end
