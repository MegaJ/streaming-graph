defmodule StreamingGraph.Node do
  @moduledoc """
  GenServer that holds the in-memory state of one graph node.

  Single protocol messages arrive as casts from `StreamingGraph.NodeRouter`;
  read snapshots and direct write batches from the executor use calls. Direct
  writes take the call path; propagated/cascade messages stay casts. Node
  processes are temporary: a crash loses their state and lets tests fail
  loudly.
  """

  use GenServer

  require Logger

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeState
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry
  alias StreamingGraph.SubpatternState
  alias StreamingGraph.Telemetry
  alias StreamingGraph.WriteOperations

  @doc "Starts a node registered under its canonical node id."
  @spec start_link(NodeState.node_id()) :: GenServer.on_start()
  def start_link(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    GenServer.start_link(__MODULE__, node_id, name: NodeRegistry.via_tuple(node_id))
  end

  @doc "Returns a temporary child specification for one node."
  @spec child_spec(NodeState.node_id()) :: map()
  def child_spec(node_id) do
    %{
      id: {__MODULE__, node_id},
      start: {__MODULE__, :start_link, [node_id]},
      restart: :temporary,
      type: :worker
    }
  end

  @impl GenServer
  def init(node_id) do
    Telemetry.node_started(node_id)

    node_state =
      Enum.reduce(StandingQueryRegistry.all(), %NodeState{node_id: node_id}, fn standing_query,
                                                                                node_state ->
        register_standing_query(node_state, standing_query)
      end)

    {:ok, node_state}
  end

  @impl GenServer
  def handle_call(:get_node_snapshot, _from, node_state), do: {:reply, node_state, node_state}

  @impl GenServer
  def handle_call({:apply_write_operations, operations}, _from, node_state)
      when is_list(operations) do
    updated_node_state = Enum.reduce(operations, node_state, &apply_supported_operation/2)

    # The router counted this batch as in flight when it sent it.
    InFlightCounter.decrement()
    {:reply, :ok, updated_node_state}
  end

  @impl GenServer
  def handle_cast(message, node_state) do
    updated_node_state = apply_supported_operation(message, node_state)

    # M2 operations emit no outgoing casts, so the in-flight message is fully
    # handled once the state update is complete.
    InFlightCounter.decrement()
    {:noreply, updated_node_state}
  end

  defp apply_supported_operation({:set_property, _property_key, _value} = operation, node_state),
    do: apply_operation(operation, node_state)

  defp apply_supported_operation({:add_label, _label} = operation, node_state),
    do: apply_operation(operation, node_state)

  defp apply_supported_operation({:add_half_edge, _half_edge} = operation, node_state),
    do: apply_operation(operation, node_state)

  defp apply_supported_operation(
         {:register_standing_query, %StandingQuery{} = standing_query},
         node_state
       ) do
    register_standing_query(node_state, standing_query)
  end

  defp apply_supported_operation(
         {:subscribe_to_subpattern, standing_query_id, subpattern_id, subscriber_id,
          required_half_edge_or_nil},
         node_state
       ) do
    record_subscriber(
      node_state,
      standing_query_id,
      subpattern_id,
      subscriber_id,
      required_half_edge_or_nil
    )
  end

  defp apply_supported_operation(
         {:subpattern_answer_changed, standing_query_id, subpattern_id, answering_node_id,
          satisfied?},
         node_state
       )
       when is_boolean(satisfied?) do
    record_neighbor_answer(
      node_state,
      standing_query_id,
      subpattern_id,
      answering_node_id,
      satisfied?
    )
  end

  defp apply_supported_operation(
         {:standing_query_matched, _standing_query_id, _root_node_id},
         node_state
       ) do
    # Match delivery is manager-facing; nodes ignore this message in M4-B.
    node_state
  end

  defp apply_supported_operation(unsupported_message, node_state) do
    Logger.warning(
      "node #{NodeId.to_string(node_state.node_id)} ignored unsupported message: " <>
        inspect(unsupported_message, limit: 10, printable_limit: 200)
    )

    node_state
  end

  defp apply_operation(operation, node_state) do
    case WriteOperations.apply_write_operation(node_state, operation) do
      {:changed, updated_node_state} -> updated_node_state
      :unchanged -> node_state
    end
  end

  @spec register_standing_query(NodeState.t(), StandingQuery.t()) :: NodeState.t()
  defp register_standing_query(node_state, %StandingQuery{} = standing_query) do
    # M4-B plumbing: record root participation. Evaluation is wired in M4-C.
    ensure_subpattern_state(
      node_state,
      standing_query.standing_query_id,
      standing_query.root_subpattern_id
    )
  end

  @spec record_subscriber(
          NodeState.t(),
          StandingQuery.standing_query_id(),
          StandingQuery.subpattern_id(),
          term(),
          NodeState.half_edge() | nil
        ) :: NodeState.t()
  defp record_subscriber(
         node_state,
         standing_query_id,
         subpattern_id,
         subscriber_id,
         required_half_edge_or_nil
       ) do
    update_subpattern_state(node_state, standing_query_id, subpattern_id, fn subpattern_state ->
      %{
        subpattern_state
        | subscribers:
            Map.put(subpattern_state.subscribers, subscriber_id, required_half_edge_or_nil)
      }
    end)
  end

  @spec record_neighbor_answer(
          NodeState.t(),
          StandingQuery.standing_query_id(),
          StandingQuery.subpattern_id(),
          NodeState.node_id(),
          boolean()
        ) :: NodeState.t()
  defp record_neighbor_answer(
         node_state,
         standing_query_id,
         child_subpattern_id,
         answering_node_id,
         satisfied?
       ) do
    case StandingQueryRegistry.get(standing_query_id) do
      {:ok, standing_query} ->
        parent_subpattern_id = Map.get(standing_query.parent_subpattern_ids, child_subpattern_id)

        store_neighbor_answer(
          node_state,
          standing_query_id,
          parent_subpattern_id,
          child_subpattern_id,
          answering_node_id,
          satisfied?
        )

      :error ->
        node_state
    end
  end

  defp store_neighbor_answer(
         node_state,
         _standing_query_id,
         nil,
         _child_subpattern_id,
         _answering_node_id,
         _satisfied?
       ),
       do: node_state

  defp store_neighbor_answer(
         node_state,
         standing_query_id,
         parent_subpattern_id,
         child_subpattern_id,
         answering_node_id,
         satisfied?
       ) do
    update_subpattern_state(
      node_state,
      standing_query_id,
      parent_subpattern_id,
      fn subpattern_state ->
        neighbor_answers =
          Map.put(
            subpattern_state.neighbor_answers,
            {child_subpattern_id, answering_node_id},
            satisfied?
          )

        %{subpattern_state | neighbor_answers: neighbor_answers}
      end
    )
  end

  @spec ensure_subpattern_state(
          NodeState.t(),
          StandingQuery.standing_query_id(),
          StandingQuery.subpattern_id()
        ) ::
          NodeState.t()
  defp ensure_subpattern_state(node_state, standing_query_id, subpattern_id) do
    update_subpattern_state(node_state, standing_query_id, subpattern_id, & &1)
  end

  @spec update_subpattern_state(
          NodeState.t(),
          StandingQuery.standing_query_id(),
          StandingQuery.subpattern_id(),
          (SubpatternState.t() -> SubpatternState.t())
        ) :: NodeState.t()
  defp update_subpattern_state(node_state, standing_query_id, subpattern_id, updater) do
    key = {standing_query_id, subpattern_id}
    current_state = Map.get(node_state.standing_query_states, key, %SubpatternState{})
    updated_state = updater.(current_state)

    %{
      node_state
      | standing_query_states: Map.put(node_state.standing_query_states, key, updated_state)
    }
  end
end
