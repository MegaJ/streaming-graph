defmodule StreamingGraph.StandingQuery.Evaluator do
  @moduledoc """
  Pure incremental subpattern evaluator for standing queries.

  Implements the node-local evaluation and change-only notification algorithm
  described in `docs/ARCHITECTURE.md` section 8.5. Every function takes node
  state and returns `{updated_node_state, outgoing_messages}` without performing
  process communication or side effects. Callers are responsible for sending
  the returned messages.
  """

  alias StreamingGraph.HalfEdge
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.SubpatternState

  @type protocol_message ::
          {:subscribe_to_subpattern, StandingQuery.standing_query_id(),
           StandingQuery.subpattern_id(), SubpatternState.subscriber_id(),
           SubpatternState.required_half_edge()}
          | {:subpattern_answer_changed, StandingQuery.standing_query_id(),
             StandingQuery.subpattern_id(), NodeState.node_id(), boolean()}
          | {:standing_query_matched, StandingQuery.standing_query_id(), NodeState.node_id()}

  @type outgoing_message :: {SubpatternState.subscriber_id(), protocol_message()}

  @doc """
  Evaluates `subpattern_id` against `node_state` for `standing_query`.

  Subscribes to any candidate neighbors not yet subscribed to, determines
  whether local predicates and child requirements hold, and notifies
  subscribers whose answer changed.
  """
  @spec evaluate_subpattern(NodeState.t(), StandingQuery.t(), StandingQuery.subpattern_id()) ::
          {NodeState.t(), [outgoing_message()]}
  def evaluate_subpattern(
        %NodeState{} = node_state,
        %StandingQuery{standing_query_id: standing_query_id} = standing_query,
        subpattern_id
      )
      when is_binary(standing_query_id) and is_binary(subpattern_id) do
    subpattern = Map.fetch!(standing_query.subpatterns, subpattern_id)

    subpattern_reference = %SubpatternReference{
      standing_query_id: standing_query_id,
      subpattern_id: subpattern_id
    }

    if local_predicates_hold?(node_state, subpattern) do
      evaluate_when_local_predicates_hold(node_state, %{
        subpattern_reference: subpattern_reference,
        subpattern: subpattern
      })
    else
      evaluate_when_local_predicates_fail(node_state, subpattern_reference)
    end
  end

  @doc """
  Builds outgoing notification messages for subscribers whose gated answer changed
  since the last answer sent.

  Returns the updated `NodeState` with `last_answers_sent` refreshed for this
  subpattern. It does not send messages; callers dispatch the returned messages.
  """
  @spec build_notification_messages(
          NodeState.t(),
          SubpatternReference.t(),
          boolean()
        ) :: {NodeState.t(), [outgoing_message()]}
  def build_notification_messages(
        %NodeState{} = node_state,
        %SubpatternReference{standing_query_id: standing_query_id, subpattern_id: subpattern_id} =
          subpattern_reference,
        subpattern_matches?
      )
      when is_boolean(subpattern_matches?) do
    subpattern_state = fetch_subpattern_state(node_state, subpattern_reference)

    {updated_answers_sent, reversed_messages} =
      Enum.reduce(
        subpattern_state.subscribers,
        {subpattern_state.last_answers_sent, []},
        fn {subscriber_id, required_half_edge}, {answers_sent, messages} ->
          answer_for_subscriber =
            subpattern_matches? and half_edge_requirement_met?(node_state, required_half_edge)

          previously_sent_answer = Map.get(answers_sent, subscriber_id, false)

          if answer_for_subscriber == previously_sent_answer do
            {answers_sent, messages}
          else
            updated_messages =
              prepend_subscriber_notification(messages, %{
                subscriber_id: subscriber_id,
                standing_query_id: standing_query_id,
                subpattern_id: subpattern_id,
                root_node_id: node_state.node_id,
                answer_for_subscriber: answer_for_subscriber
              })

            {Map.put(answers_sent, subscriber_id, answer_for_subscriber), updated_messages}
          end
        end
      )

    updated_node_state =
      put_subpattern_state(node_state, subpattern_reference, %{
        subpattern_state
        | last_answers_sent: updated_answers_sent
      })

    {updated_node_state, Enum.reverse(reversed_messages)}
  end

  @doc "Returns true when `node_state` satisfies one compiled local predicate."
  @spec predicate_holds?(NodeState.t(), StandingQuery.local_predicate()) :: boolean()
  def predicate_holds?(%NodeState{properties: properties}, {:property_equals, key, literal}) do
    case Map.fetch(properties, key) do
      {:ok, value} -> value == literal
      :error -> false
    end
  end

  def predicate_holds?(%NodeState{properties: properties}, {:property_is_null, key}) do
    Map.get(properties, key) == nil
  end

  def predicate_holds?(%NodeState{properties: properties}, {:property_is_not_null, key}) do
    Map.get(properties, key) != nil
  end

  def predicate_holds?(
        %NodeState{properties: properties},
        {:property_matches_regex, key, compiled_regex}
      ) do
    case Map.fetch(properties, key) do
      {:ok, value} when is_binary(value) -> Regex.match?(compiled_regex, value)
      _missing_or_non_string -> false
    end
  end

  def predicate_holds?(%NodeState{labels: labels}, {:has_label, label}) do
    MapSet.member?(labels, label)
  end

  @doc """
  Returns the set of neighbor node ids reachable through half-edges matching
  `direction` and `edge_type`.
  """
  @spec neighbor_ids(NodeState.t(), StandingQuery.direction(), String.t()) ::
          MapSet.t(NodeState.node_id())
  def neighbor_ids(%NodeState{half_edges: half_edges}, direction, edge_type)
      when direction in [:incoming, :outgoing] and is_binary(edge_type) do
    for {^direction, ^edge_type, neighbor_id} <- half_edges, into: MapSet.new(), do: neighbor_id
  end

  @doc "Returns true when `required_half_edge` is `nil` or present on `node_state`."
  @spec half_edge_requirement_met?(NodeState.t(), SubpatternState.required_half_edge()) ::
          boolean()
  def half_edge_requirement_met?(%NodeState{}, nil), do: true

  def half_edge_requirement_met?(%NodeState{half_edges: half_edges}, required_half_edge) do
    MapSet.member?(half_edges, required_half_edge)
  end

  # Evaluates a subpattern whose local predicates hold. It asks candidate
  # neighbors that have not been subscribed to yet, checks whether every child
  # requirement is satisfied by a known true answer, then builds answer-change
  # messages for subscribers whose gated answer changed.
  defp evaluate_when_local_predicates_hold(node_state, ctx) do
    %{subpattern_reference: subpattern_reference, subpattern: subpattern} = ctx

    candidate_neighbors = candidate_neighbors(node_state, subpattern)

    {node_state, subscription_messages} =
      build_subscription_messages(node_state, %{
        subpattern_reference: subpattern_reference,
        candidate_neighbors: candidate_neighbors
      })

    child_requirements_satisfied? =
      child_requirements_satisfied?(node_state, subpattern_reference, candidate_neighbors)

    {node_state, notification_messages} =
      build_notification_messages(
        node_state,
        subpattern_reference,
        child_requirements_satisfied?
      )

    {node_state, subscription_messages ++ notification_messages}
  end

  # Returns true when every child requirement has at least one candidate neighbor
  # whose latest recorded answer is true.
  defp child_requirements_satisfied?(node_state, subpattern_reference, candidate_neighbors) do
    answers_received =
      node_state
      |> fetch_subpattern_state(subpattern_reference)
      |> Map.fetch!(:answers_received)

    every_child_requirement_satisfied?(candidate_neighbors, answers_received)
  end

  # Evaluates a subpattern whose local predicates do not hold. Candidate lookup
  # and subscriptions are skipped because children cannot make the subpattern
  # match; only a previous `true` answer may need to be retracted.
  defp evaluate_when_local_predicates_fail(node_state, subpattern_reference) do
    build_notification_messages(node_state, subpattern_reference, false)
  end

  # Returns true when every compiled local predicate matches the node's own state.
  defp local_predicates_hold?(node_state, subpattern) do
    Enum.all?(subpattern.local_predicates, fn predicate ->
      predicate_holds?(node_state, predicate)
    end)
  end

  # Returns `%{child_subpattern_id => {requirement, MapSet<neighbor_id>}}` for
  # every child requirement. Keying by child subpattern id lets callers look
  # candidates up the same way neighbor answers are keyed, instead of comparing
  # whole requirement structs for every candidate.
  defp candidate_neighbors(node_state, subpattern) do
    Map.new(subpattern.child_requirements, fn child_requirement ->
      neighbor_ids =
        neighbor_ids(node_state, child_requirement.direction, child_requirement.edge_type)

      {child_requirement.child_subpattern_id, {child_requirement, neighbor_ids}}
    end)
  end

  # Records a subscription for every candidate neighbor not yet subscribed to
  # so the same question is never asked twice, and builds the messages a caller
  # must dispatch to ask them.
  defp build_subscription_messages(node_state, ctx) do
    %{
      subpattern_reference: subpattern_reference,
      candidate_neighbors: candidate_neighbors
    } = ctx

    %SubpatternReference{standing_query_id: standing_query_id} = subpattern_reference
    subpattern_state = fetch_subpattern_state(node_state, subpattern_reference)

    candidates_to_subscribe_to =
      for {child_subpattern_id, {child_requirement, neighbor_ids}} <- candidate_neighbors,
          neighbor_id <- neighbor_ids,
          node_subpattern = %NodeSubpattern{
            node_id: neighbor_id,
            subpattern_id: child_subpattern_id
          },
          not MapSet.member?(subpattern_state.subscribed_to, node_subpattern) do
        {child_requirement, node_subpattern}
      end

    messages =
      Enum.map(candidates_to_subscribe_to, fn {child_requirement, node_subpattern} ->
        required_half_edge =
          HalfEdge.pointing_back(
            child_requirement.direction,
            child_requirement.edge_type,
            node_state.node_id
          )

        {node_subpattern.node_id,
         {:subscribe_to_subpattern, standing_query_id, node_subpattern.subpattern_id,
          node_state.node_id, required_half_edge}}
      end)

    updated_subscribed =
      Enum.reduce(candidates_to_subscribe_to, subpattern_state.subscribed_to, fn
        {_child_requirement, node_subpattern}, subscribed_to ->
          MapSet.put(subscribed_to, node_subpattern)
      end)

    updated_node_state =
      put_subpattern_state(node_state, subpattern_reference, %{
        subpattern_state
        | subscribed_to: updated_subscribed
      })

    {updated_node_state, messages}
  end

  # A child requirement holds when at least one of its candidate neighbors
  # answered true. Missing answers count as false, so silence never satisfies a
  # requirement.
  defp every_child_requirement_satisfied?(candidate_neighbors, answers_received) do
    Enum.all?(candidate_neighbors, fn {child_subpattern_id, {_requirement, neighbor_ids}} ->
      Enum.any?(neighbor_ids, fn neighbor_id ->
        node_subpattern = %NodeSubpattern{
          node_id: neighbor_id,
          subpattern_id: child_subpattern_id
        }

        Map.get(answers_received, node_subpattern, false)
      end)
    end)
  end

  # Prefixes the message list with a root match notification. The manager is the
  # only subscriber that receives `:standing_query_matched` instead of
  # `:subpattern_answer_changed`.
  defp prepend_subscriber_notification(messages, %{
         subscriber_id: :standing_query_manager,
         standing_query_id: standing_query_id,
         root_node_id: root_node_id,
         answer_for_subscriber: true
       }) do
    [
      {:standing_query_manager, {:standing_query_matched, standing_query_id, root_node_id}}
      | messages
    ]
  end

  # Root retraction (true -> false) is not emitted in MVP; only last_answers_sent
  # resets so a subsequent false -> true transition can emit again.
  defp prepend_subscriber_notification(messages, %{
         subscriber_id: :standing_query_manager,
         answer_for_subscriber: false
       }) do
    messages
  end

  # Prefixes the message list with a normal subscriber answer change.
  defp prepend_subscriber_notification(messages, ctx) do
    %{
      subscriber_id: subscriber_id,
      standing_query_id: standing_query_id,
      subpattern_id: subpattern_id,
      root_node_id: root_node_id,
      answer_for_subscriber: answer_for_subscriber
    } = ctx

    [
      {subscriber_id,
       {:subpattern_answer_changed, standing_query_id, subpattern_id, root_node_id,
        answer_for_subscriber}}
      | messages
    ]
  end

  # Returns the stored state for this subpattern, or empty state if the node has
  # never participated in it.
  defp fetch_subpattern_state(node_state, %SubpatternReference{} = subpattern_reference) do
    Map.get(node_state.standing_query_states, subpattern_reference, %SubpatternState{})
  end

  # Stores the updated state for this subpattern, creating the entry if needed.
  defp put_subpattern_state(
         node_state,
         %SubpatternReference{} = subpattern_reference,
         subpattern_state
       ) do
    %{
      node_state
      | standing_query_states:
          Map.put(node_state.standing_query_states, subpattern_reference, subpattern_state)
    }
  end
end
