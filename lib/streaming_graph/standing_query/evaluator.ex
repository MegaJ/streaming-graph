defmodule StreamingGraph.StandingQuery.Evaluator do
  @moduledoc """
  Pure incremental subpattern evaluator for standing queries.

  Implements the node-local evaluation and change-only notification algorithm
  described in `docs/ARCHITECTURE.md` section 8.5. Every function takes node
  state and returns `{updated_node_state, outgoing_messages}` without performing
  process communication or side effects.
  """

  alias StreamingGraph.NodeState
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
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

  Subscribes to any unasked candidate neighbors, determines whether local
  predicates and child requirements hold, and notifies subscribers whose answer
  changed.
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

    local_predicates_hold? =
      Enum.all?(subpattern.local_predicates, fn predicate ->
        predicate_holds?(node_state, predicate)
      end)

    candidate_neighbors =
      for child_requirement <- subpattern.child_requirements,
          neighbor_id <-
            neighbor_ids(node_state, child_requirement.direction, child_requirement.edge_type) do
        {child_requirement, neighbor_id}
      end

    {node_state, subscription_messages} =
      subscribe_to_unasked_neighbors(
        node_state,
        standing_query_id,
        subpattern_id,
        candidate_neighbors
      )

    every_child_requirement_satisfied? =
      Enum.all?(subpattern.child_requirements, fn child_requirement ->
        Enum.any?(candidate_neighbors, fn {candidate_requirement, neighbor_id} ->
          candidate_requirement == child_requirement and
            neighbor_answered_yes?(
              node_state,
              standing_query_id,
              subpattern_id,
              child_requirement.child_subpattern_id,
              neighbor_id
            )
        end)
      end)

    subpattern_matches? = local_predicates_hold? and every_child_requirement_satisfied?

    {node_state, notification_messages} =
      notify_subscribers_if_changed(
        node_state,
        standing_query_id,
        subpattern_id,
        subpattern_matches?
      )

    {node_state, subscription_messages ++ notification_messages}
  end

  @doc """
  Notifies subscribers of `subpattern_id` whose gated answer changed from the
  last answer sent.
  """
  @spec notify_subscribers_if_changed(
          NodeState.t(),
          StandingQuery.standing_query_id(),
          StandingQuery.subpattern_id(),
          boolean()
        ) :: {NodeState.t(), [outgoing_message()]}
  def notify_subscribers_if_changed(
        %NodeState{} = node_state,
        standing_query_id,
        subpattern_id,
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
              prepend_subscriber_notification(
                messages,
                subscriber_id,
                standing_query_id,
                subpattern_id,
                node_state.node_id,
                answer_for_subscriber
              )

            {Map.put(answers_sent, subscriber_id, answer_for_subscriber), updated_messages}
          end
        end
      )

    updated_node_state =
      put_subpattern_state(node_state, standing_query_id, subpattern_id, %{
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

  @doc "Returns all neighbor node ids reachable via half-edges matching `direction` and `edge_type`."
  @spec neighbor_ids(NodeState.t(), StandingQuery.direction(), String.t()) :: [
          NodeState.node_id()
        ]
  def neighbor_ids(%NodeState{half_edges: half_edges}, direction, edge_type)
      when direction in [:incoming, :outgoing] and is_binary(edge_type) do
    half_edges
    |> Enum.reduce([], fn
      {^direction, ^edge_type, neighbor_id}, matching_ids -> [neighbor_id | matching_ids]
      _other_half_edge, matching_ids -> matching_ids
    end)
    |> Enum.sort()
  end

  @doc "Returns true when `required_half_edge` is `nil` or present on `node_state`."
  @spec half_edge_requirement_met?(NodeState.t(), SubpatternState.required_half_edge()) ::
          boolean()
  def half_edge_requirement_met?(%NodeState{}, nil), do: true

  def half_edge_requirement_met?(%NodeState{half_edges: half_edges}, required_half_edge) do
    MapSet.member?(half_edges, required_half_edge)
  end

  defp subscribe_to_unasked_neighbors(
         node_state,
         standing_query_id,
         subpattern_id,
         candidate_neighbors
       ) do
    subpattern_state = fetch_subpattern_state(node_state, standing_query_id, subpattern_id)

    {updated_subscribed, reversed_messages} =
      Enum.reduce(
        candidate_neighbors,
        {subpattern_state.subscribed_neighbors, []},
        fn {%ChildSubpatternRequirement{
              direction: direction,
              edge_type: edge_type,
              child_subpattern_id: child_subpattern_id
            }, neighbor_id},
           {subscribed_neighbors, messages} ->
          subscription_key = {child_subpattern_id, neighbor_id}

          if MapSet.member?(subscribed_neighbors, subscription_key) do
            {subscribed_neighbors, messages}
          else
            required_half_edge = reverse_half_edge(direction, edge_type, node_state.node_id)

            message =
              {neighbor_id,
               {:subscribe_to_subpattern, standing_query_id, child_subpattern_id,
                node_state.node_id, required_half_edge}}

            {MapSet.put(subscribed_neighbors, subscription_key), [message | messages]}
          end
        end
      )

    updated_node_state =
      put_subpattern_state(node_state, standing_query_id, subpattern_id, %{
        subpattern_state
        | subscribed_neighbors: updated_subscribed
      })

    {updated_node_state, Enum.reverse(reversed_messages)}
  end

  defp neighbor_answered_yes?(
         node_state,
         standing_query_id,
         parent_subpattern_id,
         child_subpattern_id,
         neighbor_id
       ) do
    subpattern_state = fetch_subpattern_state(node_state, standing_query_id, parent_subpattern_id)
    Map.get(subpattern_state.neighbor_answers, {child_subpattern_id, neighbor_id}, false) == true
  end

  defp prepend_subscriber_notification(
         messages,
         :standing_query_manager,
         standing_query_id,
         _subpattern_id,
         root_node_id,
         true
       ) do
    [
      {:standing_query_manager, {:standing_query_matched, standing_query_id, root_node_id}}
      | messages
    ]
  end

  # Root retraction (true -> false) is not emitted in MVP; only last_answers_sent
  # resets so a subsequent false -> true transition can emit again.
  defp prepend_subscriber_notification(
         messages,
         :standing_query_manager,
         _standing_query_id,
         _subpattern_id,
         _root_node_id,
         false
       ) do
    messages
  end

  defp prepend_subscriber_notification(
         messages,
         subscriber_id,
         standing_query_id,
         subpattern_id,
         node_id,
         answer_for_subscriber
       ) do
    [
      {subscriber_id,
       {:subpattern_answer_changed, standing_query_id, subpattern_id, node_id,
        answer_for_subscriber}}
      | messages
    ]
  end

  defp reverse_half_edge(:incoming, edge_type, node_id), do: {:outgoing, edge_type, node_id}
  defp reverse_half_edge(:outgoing, edge_type, node_id), do: {:incoming, edge_type, node_id}

  defp fetch_subpattern_state(node_state, standing_query_id, subpattern_id) do
    Map.get(
      node_state.standing_query_states,
      {standing_query_id, subpattern_id},
      %SubpatternState{}
    )
  end

  defp put_subpattern_state(node_state, standing_query_id, subpattern_id, subpattern_state) do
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
