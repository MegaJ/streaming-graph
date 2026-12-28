defmodule StreamingGraph.Node do
  @moduledoc """
  GenServer that holds the in-memory state of one graph node.

  Single protocol messages arrive as casts from `StreamingGraph.NodeRouter`;
  read snapshots and direct write batches from the executor use calls. Direct
  writes take the call path; propagated/cascade messages stay casts. Node
  processes are temporary: a crash loses their state and lets tests fail
  loudly.

  The standing-query protocol is node-local and message-driven. A node takes
  part in a query either because every node tries the root subpattern or because
  another node sent it `{:subscribe_to_subpattern, ...}`. When a write or a
  neighbor answer changes its inputs, it re-evaluates only the subpatterns it
  participates in and sends messages only for answers that changed.

  Incoming messages are `:subscribe_to_subpattern`, `:subpattern_answer_changed`,
  `:register_standing_query`, and the write operations above.
  `:standing_query_matched` is manager-facing; a node receiving one is a bug and
  logs it. The full protocol vocabulary is in `docs/ARCHITECTURE.md` section 8.4.
  """

  use GenServer

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Evaluator
  alias StreamingGraph.StandingQuery.Manager, as: StandingQueryManager
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.SubpatternState
  alias StreamingGraph.Telemetry
  alias StreamingGraph.WriteOperations

  require Logger

  @typedoc "The GenServer state: which graph the node belongs to and its graph data."
  @type state :: %{graph_id: Graphs.graph_id(), node_state: NodeState.t()}

  @doc "Starts a node of the addressed graph, registered under its canonical node id."
  @spec start_link(Graphs.graph_id(), NodeState.node_id()) :: GenServer.on_start()
  def start_link(graph_id, node_id)
      when is_binary(graph_id) and is_binary(node_id) and byte_size(node_id) == 16 do
    node_table = Graphs.fetch_component(graph_id, :node_table)

    GenServer.start_link(__MODULE__, {graph_id, node_id},
      name: NodeRegistry.via_tuple(node_table, node_id)
    )
  end

  @doc "Transitional shim: starts the node in the default graph."
  @spec start_link(NodeState.node_id()) :: GenServer.on_start()
  def start_link(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    start_link(StreamingGraph.default_graph_id(), node_id)
  end

  @doc "Returns a temporary child specification for one node of the addressed graph."
  @spec child_spec(Graphs.graph_id(), NodeState.node_id()) :: map()
  def child_spec(graph_id, node_id)
      when is_binary(graph_id) and is_binary(node_id) and byte_size(node_id) == 16 do
    %{
      id: {__MODULE__, graph_id, node_id},
      start: {__MODULE__, :start_link, [graph_id, node_id]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc "Transitional shim: child specification for the default graph."
  @spec child_spec(NodeState.node_id()) :: map()
  def child_spec(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    child_spec(StreamingGraph.default_graph_id(), node_id)
  end

  @impl GenServer
  def init({graph_id, node_id}) do
    Telemetry.node_started(graph_id, node_id)

    {seed_messages, node_state} =
      Enum.flat_map_reduce(
        StandingQueryRegistry.all(graph_id),
        %NodeState{node_id: node_id},
        fn standing_query, current_state ->
          {updated_state, messages} = register_and_evaluate_root(current_state, standing_query)
          {messages, updated_state}
        end
      )

    dispatch_messages(graph_id, seed_messages)

    {:ok, %{graph_id: graph_id, node_state: node_state}}
  end

  @impl GenServer
  def handle_call(:get_node_snapshot, _from, state), do: {:reply, state.node_state, state}

  @impl GenServer
  def handle_call({:apply_write_operations, operations}, _from, state) when is_list(operations) do
    {updated_node_state, outgoing_messages} =
      apply_write_batch(state.graph_id, operations, state.node_state)

    dispatch_messages(state.graph_id, outgoing_messages)

    # The router counted this batch as in flight when it sent it. Dispatch
    # outgoing messages before decrementing so quiescence never observes zero
    # while a cascade is still pending.
    InFlightCounter.decrement(state.graph_id)
    {:reply, :ok, %{state | node_state: updated_node_state}}
  end

  @impl GenServer
  def handle_cast(message, state) do
    {updated_node_state, outgoing_messages} =
      apply_supported_operation(state.graph_id, message, state.node_state)

    dispatch_messages(state.graph_id, outgoing_messages)

    InFlightCounter.decrement(state.graph_id)
    {:noreply, %{state | node_state: updated_node_state}}
  end

  # Applies a direct write batch without evaluating each operation separately.
  # It reports whether any operation changed state and evaluates participating
  # subpatterns once at the end.
  defp apply_write_batch(graph_id, operations, node_state) do
    {updated_node_state, changed?} =
      Enum.reduce(operations, {node_state, false}, fn operation, {current_state, any_changed?} ->
        case apply_write_without_evaluation(graph_id, operation, current_state) do
          {:changed, next_state} -> {next_state, true}
          :unchanged -> {current_state, any_changed?}
        end
      end)

    if changed? do
      evaluate_all_participating(graph_id, updated_node_state)
    else
      {updated_node_state, []}
    end
  end

  # Applies one supported write operation and returns its `:changed`/`:unchanged`
  # result without triggering evaluation.
  defp apply_write_without_evaluation(graph_id, operation, node_state) do
    case do_apply_write_without_evaluation(operation, node_state) do
      :unsupported ->
        log_unsupported_message(graph_id, node_state, operation)
        :unchanged

      result ->
        result
    end
  end

  defp do_apply_write_without_evaluation(
         {:set_property, _property_key, _value} = operation,
         node_state
       ),
       do: WriteOperations.apply_write_operation(node_state, operation)

  defp do_apply_write_without_evaluation({:add_label, _label} = operation, node_state),
    do: WriteOperations.apply_write_operation(node_state, operation)

  defp do_apply_write_without_evaluation({:add_half_edge, _half_edge} = operation, node_state),
    do: WriteOperations.apply_write_operation(node_state, operation)

  defp do_apply_write_without_evaluation(_unsupported_operation, _node_state), do: :unsupported

  # Applies one write operation sent as a cast and evaluates all participating
  # subpatterns when the operation changed state.
  defp apply_supported_operation(graph_id, message, node_state) do
    case do_apply_supported_operation(graph_id, message, node_state) do
      :unsupported ->
        log_unsupported_message(graph_id, node_state, message)
        {node_state, []}

      result ->
        result
    end
  end

  defp do_apply_supported_operation(
         graph_id,
         {:set_property, _property_key, _value} = operation,
         node_state
       ),
       do: apply_operation_and_evaluate(graph_id, operation, node_state)

  defp do_apply_supported_operation(graph_id, {:add_label, _label} = operation, node_state),
    do: apply_operation_and_evaluate(graph_id, operation, node_state)

  defp do_apply_supported_operation(
         graph_id,
         {:add_half_edge, _half_edge} = operation,
         node_state
       ),
       do: apply_operation_and_evaluate(graph_id, operation, node_state)

  # Records root participation for a newly registered query and evaluates the
  # root subpattern against the node's current state.
  defp do_apply_supported_operation(
         _graph_id,
         {:register_standing_query, %StandingQuery{} = standing_query},
         node_state
       ) do
    register_and_evaluate_root(node_state, standing_query)
  end

  # Records a new subscriber for one subpattern and evaluates that subpattern so
  # the subscriber gets an immediate answer if the node already satisfies it.
  defp do_apply_supported_operation(
         graph_id,
         {:subscribe_to_subpattern, standing_query_id, subpattern_id, subscriber_id,
          required_half_edge_or_nil},
         node_state
       ) do
    record_subscriber_and_evaluate(node_state, %{
      graph_id: graph_id,
      standing_query_id: standing_query_id,
      subpattern_id: subpattern_id,
      subscriber_id: subscriber_id,
      required_half_edge: required_half_edge_or_nil
    })
  end

  # Stores a neighbor's answer and re-evaluates the parent subpattern, because
  # that answer may be the last missing child requirement.
  defp do_apply_supported_operation(
         graph_id,
         {:subpattern_answer_changed, standing_query_id, subpattern_id, answering_node_id,
          satisfied?},
         node_state
       )
       when is_boolean(satisfied?) do
    record_neighbor_answer_and_evaluate(node_state, %{
      graph_id: graph_id,
      standing_query_id: standing_query_id,
      child_subpattern_id: subpattern_id,
      answering_node_id: answering_node_id,
      satisfied?: satisfied?
    })
  end

  # `:standing_query_matched` is sent to the manager, never to a node. Log it
  # instead of silently ignoring it so protocol mistakes are visible.
  defp do_apply_supported_operation(
         _graph_id,
         {:standing_query_matched, standing_query_id, root_node_id},
         node_state
       ) do
    # Issue #45: decide whether a match notification should clean up/retract
    # subpattern state. `:standing_query_matched` is manager-facing (§8.4), so
    # receiving it here is a bug; log it instead of ignoring it silently.
    Logger.warning(
      "node #{NodeId.to_string(node_state.node_id)} received manager-facing " <>
        "standing-query match notification for #{inspect(standing_query_id)} " <>
        "(root node #{inspect(root_node_id)}); ignoring it"
    )

    {node_state, []}
  end

  defp do_apply_supported_operation(_graph_id, _unsupported_message, _node_state),
    do: :unsupported

  # Applies one write operation through `WriteOperations` and evaluates only when
  # the operation added a new fact.
  defp apply_operation_and_evaluate(graph_id, operation, node_state) do
    case WriteOperations.apply_write_operation(node_state, operation) do
      {:changed, updated_node_state} ->
        evaluate_all_participating(graph_id, updated_node_state)

      :unchanged ->
        {node_state, []}
    end
  end

  # Adds the manager as the root subpattern's subscriber and evaluates the root.
  @spec register_and_evaluate_root(NodeState.t(), StandingQuery.t()) ::
          {NodeState.t(), [Evaluator.outgoing_message()]}
  defp register_and_evaluate_root(node_state, %StandingQuery{} = standing_query) do
    updated_node_state =
      update_subpattern_state(
        node_state,
        %SubpatternReference{
          standing_query_id: standing_query.standing_query_id,
          subpattern_id: standing_query.root_subpattern_id
        },
        fn subpattern_state ->
          %{
            subpattern_state
            | subscribers: Map.put_new(subpattern_state.subscribers, :standing_query_manager, nil)
          }
        end
      )

    Evaluator.evaluate_subpattern(
      updated_node_state,
      standing_query,
      standing_query.root_subpattern_id
    )
  end

  # Stores a subscriber only when it is new or changed, then evaluates so the
  # subscriber immediately learns whether this node already satisfies the
  # subpattern.
  @spec record_subscriber_and_evaluate(NodeState.t(), %{
          graph_id: Graphs.graph_id(),
          standing_query_id: StandingQuery.standing_query_id(),
          subpattern_id: StandingQuery.subpattern_id(),
          subscriber_id: SubpatternState.subscriber_id(),
          required_half_edge: SubpatternState.required_half_edge()
        }) :: {NodeState.t(), [Evaluator.outgoing_message()]}
  defp record_subscriber_and_evaluate(node_state, %{
         graph_id: graph_id,
         standing_query_id: standing_query_id,
         subpattern_id: subpattern_id,
         subscriber_id: subscriber_id,
         required_half_edge: required_half_edge
       }) do
    subpattern_reference = %SubpatternReference{
      standing_query_id: standing_query_id,
      subpattern_id: subpattern_id
    }

    current_subpattern_state =
      Map.get(node_state.standing_query_states, subpattern_reference, %SubpatternState{})

    if Map.fetch(current_subpattern_state.subscribers, subscriber_id) == {:ok, required_half_edge} do
      {node_state, []}
    else
      updated_node_state =
        update_subpattern_state(node_state, subpattern_reference, fn subpattern_state ->
          %{
            subpattern_state
            | subscribers:
                Map.put(subpattern_state.subscribers, subscriber_id, required_half_edge)
          }
        end)

      evaluate_if_registered(updated_node_state, %{
        graph_id: graph_id,
        standing_query_id: standing_query_id,
        subpattern_id: subpattern_id
      })
    end
  end

  # Looks up the query, converts a child answer into a parent-relative answer,
  # and delegates to the parent storage step.
  @spec record_neighbor_answer_and_evaluate(NodeState.t(), %{
          graph_id: Graphs.graph_id(),
          standing_query_id: StandingQuery.standing_query_id(),
          child_subpattern_id: StandingQuery.subpattern_id(),
          answering_node_id: NodeState.node_id(),
          satisfied?: boolean()
        }) :: {NodeState.t(), [Evaluator.outgoing_message()]}
  defp record_neighbor_answer_and_evaluate(node_state, %{
         graph_id: graph_id,
         standing_query_id: standing_query_id,
         child_subpattern_id: child_subpattern_id,
         answering_node_id: answering_node_id,
         satisfied?: satisfied?
       }) do
    case StandingQueryRegistry.get(graph_id, standing_query_id) do
      {:ok, standing_query} ->
        store_neighbor_answer_and_evaluate(node_state, standing_query, %{
          graph_id: graph_id,
          standing_query_id: standing_query_id,
          parent_subpattern_id:
            Map.get(standing_query.parent_subpattern_ids, child_subpattern_id),
          child_subpattern_id: child_subpattern_id,
          answering_node_id: answering_node_id,
          satisfied?: satisfied?
        })

      :error ->
        {node_state, []}
    end
  end

  # Root subpatterns have no parent; their match status is reported to the
  # manager, not stored as a parent's neighbor answer.
  defp store_neighbor_answer_and_evaluate(node_state, _standing_query, %{
         parent_subpattern_id: nil
       }),
       do: {node_state, []}

  # Stores the answer under the parent subpattern and re-evaluates that parent.
  defp store_neighbor_answer_and_evaluate(node_state, standing_query, %{
         standing_query_id: standing_query_id,
         parent_subpattern_id: parent_subpattern_id,
         child_subpattern_id: child_subpattern_id,
         answering_node_id: answering_node_id,
         satisfied?: satisfied?
       }) do
    updated_node_state =
      update_subpattern_state(
        node_state,
        %SubpatternReference{
          standing_query_id: standing_query_id,
          subpattern_id: parent_subpattern_id
        },
        fn subpattern_state ->
          answers_received =
            Map.put(
              subpattern_state.answers_received,
              %NodeSubpattern{
                node_id: answering_node_id,
                subpattern_id: child_subpattern_id
              },
              satisfied?
            )

          %{subpattern_state | answers_received: answers_received}
        end
      )

    Evaluator.evaluate_subpattern(updated_node_state, standing_query, parent_subpattern_id)
  end

  # Evaluates every subpattern this node participates in after a write. Each
  # subpattern returns its own list of messages, so the batches are collected and
  # flattened once at the end.
  defp evaluate_all_participating(graph_id, node_state) do
    {evaluated_state, reversed_message_batches} =
      node_state.standing_query_states
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({node_state, []}, fn
        %SubpatternReference{
          standing_query_id: standing_query_id,
          subpattern_id: subpattern_id
        },
        {current_state, message_batches} ->
          {updated_state, subpattern_messages} =
            evaluate_if_registered(current_state, %{
              graph_id: graph_id,
              standing_query_id: standing_query_id,
              subpattern_id: subpattern_id
            })

          {updated_state, [subpattern_messages | message_batches]}
      end)

    {evaluated_state, reversed_message_batches |> Enum.reverse() |> List.flatten()}
  end

  # Evaluates one subpattern only if its query is still registered in the
  # addressed graph and still contains that subpattern; stale state is otherwise
  # ignored.
  defp evaluate_if_registered(node_state, %{
         graph_id: graph_id,
         standing_query_id: standing_query_id,
         subpattern_id: subpattern_id
       }) do
    case StandingQueryRegistry.get(graph_id, standing_query_id) do
      {:ok, %StandingQuery{} = standing_query} ->
        if Map.has_key?(standing_query.subpatterns, subpattern_id) do
          Evaluator.evaluate_subpattern(node_state, standing_query, subpattern_id)
        else
          {node_state, []}
        end

      :error ->
        {node_state, []}
    end
  end

  # Sends each outgoing message to its destination inside the addressed graph.
  # Root matches go to the manager; every other message goes to a node through
  # the router, which validates the destination node id.
  defp dispatch_messages(graph_id, messages) do
    Enum.each(messages, fn
      {:standing_query_manager, {:standing_query_matched, standing_query_id, root_node_id}} ->
        StandingQueryManager.notify_match(graph_id, standing_query_id, root_node_id)

      {target_node_id, protocol_message} ->
        NodeRouter.send_to_node(graph_id, target_node_id, protocol_message)
    end)
  end

  # Logs a message the node does not understand, including which graph it is
  # part of and enough of the message's shape to debug the sender without
  # dumping unbounded terms.
  defp log_unsupported_message(graph_id, node_state, unsupported_message) do
    Logger.warning(
      "graph #{inspect(graph_id)} node #{NodeId.to_string(node_state.node_id)} " <>
        "ignored unsupported message: " <>
        inspect(unsupported_message, limit: 10, printable_limit: 200)
    )
  end

  # Reads, updates, and stores one subpattern entry, creating it on first use.
  @spec update_subpattern_state(
          NodeState.t(),
          SubpatternReference.t(),
          (SubpatternState.t() -> SubpatternState.t())
        ) :: NodeState.t()
  defp update_subpattern_state(node_state, %SubpatternReference{} = subpattern_reference, updater) do
    current_state =
      Map.get(node_state.standing_query_states, subpattern_reference, %SubpatternState{})

    updated_state = updater.(current_state)

    %{
      node_state
      | standing_query_states:
          Map.put(node_state.standing_query_states, subpattern_reference, updated_state)
    }
  end
end
