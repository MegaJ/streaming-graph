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
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.SubpatternState

  @type protocol_message ::
          {:subscribe_to_subpattern, StandingQuery.standing_query_id(),
           StandingQuery.subpattern_id(), SubpatternState.subscriber_id(),
           SubpatternState.required_half_edge()}
          | {:subpattern_answer_changed, StandingQuery.standing_query_id(),
             StandingQuery.subpattern_id(), NodeState.node_id(), boolean()}
          | {:standing_query_matched, StandingQuery.standing_query_id(), NodeState.node_id()}

  @type outgoing_message :: {SubpatternState.subscriber_id(), protocol_message()}

  @type subpattern_reference :: %{
          standing_query_id: StandingQuery.standing_query_id(),
          subpattern_id: StandingQuery.subpattern_id()
        }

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

    {node_state, subscription_messages, child_requirements_satisfied?} =
      if local_predicates_hold?(node_state, subpattern) do
        subscribe_and_check_child_requirements(node_state, %{
          standing_query_id: standing_query_id,
          subpattern_id: subpattern_id,
          subpattern: subpattern
        })
      else
        # Local predicates are false: asking children cannot make this
        # subpattern match, so skip candidate lookup and subscriptions. Only a
        # previous `true` answer may need to be retracted below.
        {node_state, [], false}
      end

    {node_state, notification_messages} =
      notify_subscribers_if_changed(
        node_state,
        %{standing_query_id: standing_query_id, subpattern_id: subpattern_id},
        child_requirements_satisfied?
      )

    {node_state, subscription_messages ++ notification_messages}
  end

  @doc """
  Notifies subscribers of the subpattern named by `subpattern_reference` whose
  gated answer changed from the last answer sent.
  """
  @spec notify_subscribers_if_changed(
          NodeState.t(),
          subpattern_reference(),
          boolean()
        ) :: {NodeState.t(), [outgoing_message()]}
  def notify_subscribers_if_changed(
        %NodeState{} = node_state,
        %{standing_query_id: standing_query_id, subpattern_id: subpattern_id},
        subpattern_matches?
      )
      when is_binary(standing_query_id) and is_binary(subpattern_id) and
             is_boolean(subpattern_matches?) do
    subpattern_state = fetch_subpattern_state(node_state, standing_query_id, subpattern_id)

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
      put_subpattern_state(node_state, %{
        standing_query_id: standing_query_id,
        subpattern_id: subpattern_id,
        subpattern_state: %{subpattern_state | last_answers_sent: updated_answers_sent}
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

  # Runs the child half of evaluation: records subscriptions for candidate
  # neighbors that are not yet subscribed to, then checks whether every child
  # requirement has at least one candidate that answered true.
  #
  # A candidate neighbor is a neighbor reachable through a half-edge matching a
  # child requirement's direction and edge type. A `{child_subpattern_id,
  # neighbor_id}` pair is a candidate to subscribe to when it is absent from
  # `subscribed_to`.
  #
  # This function computes subscription messages and reads the node's local
  # answer state; it never sends. `Node.dispatch_messages/1` sends the returned
  # messages.
  # Returns the subscribed state, messages, and whether all requirements hold.
  defp subscribe_and_check_child_requirements(node_state, ctx) do
    %{standing_query_id: standing_query_id, subpattern_id: subpattern_id, subpattern: subpattern} =
      ctx

    candidate_neighbors = candidate_neighbors(node_state, subpattern)

    {node_state, subscription_messages} =
      subscribe_to_candidates(node_state, %{
        standing_query_id: standing_query_id,
        subpattern_id: subpattern_id,
        candidate_neighbors: candidate_neighbors
      })

    answers_received =
      node_state
      |> fetch_subpattern_state(standing_query_id, subpattern_id)
      |> Map.fetch!(:answers_received)

    child_requirements_satisfied? =
      every_child_requirement_satisfied?(candidate_neighbors, answers_received)

    {node_state, subscription_messages, child_requirements_satisfied?}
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
  # so the same question is never asked twice, and returns the messages a caller
  # must send to ask them.
  defp subscribe_to_candidates(node_state, ctx) do
    %{
      standing_query_id: standing_query_id,
      subpattern_id: subpattern_id,
      candidate_neighbors: candidate_neighbors
    } = ctx

    subpattern_state = fetch_subpattern_state(node_state, standing_query_id, subpattern_id)

    candidates_to_subscribe_to =
      for {child_subpattern_id, {child_requirement, neighbor_ids}} <- candidate_neighbors,
          neighbor_id <- neighbor_ids,
          not MapSet.member?(
            subpattern_state.subscribed_to,
            {child_subpattern_id, neighbor_id}
          ) do
        {child_subpattern_id, child_requirement, neighbor_id}
      end

    messages =
      Enum.map(candidates_to_subscribe_to, fn {child_subpattern_id, child_requirement,
                                               neighbor_id} ->
        required_half_edge =
          HalfEdge.pointing_back(
            child_requirement.direction,
            child_requirement.edge_type,
            node_state.node_id
          )

        {neighbor_id,
         {:subscribe_to_subpattern, standing_query_id, child_subpattern_id, node_state.node_id,
          required_half_edge}}
      end)

    updated_subscribed =
      Enum.reduce(candidates_to_subscribe_to, subpattern_state.subscribed_to, fn
        {child_subpattern_id, _child_requirement, neighbor_id}, subscribed_to ->
          MapSet.put(subscribed_to, {child_subpattern_id, neighbor_id})
      end)

    updated_node_state =
      put_subpattern_state(node_state, %{
        standing_query_id: standing_query_id,
        subpattern_id: subpattern_id,
        subpattern_state: %{subpattern_state | subscribed_to: updated_subscribed}
      })

    {updated_node_state, messages}
  end

  # A child requirement holds when at least one of its candidate neighbors
  # answered true. Missing answers count as false, so silence never satisfies a
  # requirement.
  defp every_child_requirement_satisfied?(candidate_neighbors, answers_received) do
    Enum.all?(candidate_neighbors, fn {child_subpattern_id, {_requirement, neighbor_ids}} ->
      Enum.any?(neighbor_ids, fn neighbor_id ->
        Map.get(answers_received, {child_subpattern_id, neighbor_id}, false)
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
  defp fetch_subpattern_state(node_state, standing_query_id, subpattern_id) do
    Map.get(
      node_state.standing_query_states,
      {standing_query_id, subpattern_id},
      %SubpatternState{}
    )
  end

  # Stores the updated state for this subpattern, creating the entry if needed.
  defp put_subpattern_state(node_state, %{
         standing_query_id: standing_query_id,
         subpattern_id: subpattern_id,
         subpattern_state: subpattern_state
       }) do
    %{
      node_state
      | standing_query_states:
          Map.put(
            node_state.standing_query_states,
            {standing_query_id, subpattern_id},
            subpattern_state
          )
    }
  end
end
