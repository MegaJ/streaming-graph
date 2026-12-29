defmodule StreamingGraph.TestSupport.NodeMessageAccumulationStrategies do
  @moduledoc """
  Replicas of the message-accumulation patterns evaluated for
  `Node.evaluate_all_participating/1` (GitHub #54, ticket sg-r9y.2).

  Fidelity: every candidate reproduces the production shape — one reduce over
  one entry per participating subpattern that threads the updated node state
  and collects that subpattern's message batch. The per-subpattern evaluation
  is a cheap stand-in (`record_answers_sent/3`): it returns the prebuilt batch
  and performs the one state update the real evaluator ends with, so the state
  threading costs the same in every candidate. Because the real
  `Evaluator.evaluate_subpattern/3` dwarfs the accumulator it feeds, these
  numbers bound the accumulator's share of the cost; they do not profile the
  evaluator.

  All candidates preserve the production semantics: batches appear in
  subpattern order and each batch's internal message order is untouched.
  """

  alias StreamingGraph.StandingQuery.Evaluator
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.TestSupport.NodeMessageAccumulationWorkload

  @type evaluation_state :: %{optional(SubpatternReference.t()) => non_neg_integer()}

  @type evaluation_result :: {evaluation_state(), [Evaluator.outgoing_message()]}

  @doc "Current production pattern: prepend each batch, then reverse and flatten once."
  @spec accumulate_with_reverse_and_flatten(
          NodeMessageAccumulationWorkload.evaluation_input(),
          evaluation_state()
        ) :: evaluation_result()
  def accumulate_with_reverse_and_flatten(evaluation_inputs, initial_state) do
    {updated_state, reversed_batches} =
      Enum.reduce(evaluation_inputs, {initial_state, []}, fn {subpattern_reference, batch},
                                                             {current_state, batches} ->
        {record_answers_sent(current_state, subpattern_reference, batch), [batch | batches]}
      end)

    {updated_state, Enum.reverse(reversed_batches) |> List.flatten()}
  end

  @doc """
  Alternative from the PR #48 review: append each batch with `++` so the
  accumulator needs neither the final reversal nor a flatten pass.
  """
  @spec accumulate_with_append(
          NodeMessageAccumulationWorkload.evaluation_input(),
          evaluation_state()
        ) :: evaluation_result()
  def accumulate_with_append(evaluation_inputs, initial_state) do
    Enum.reduce(evaluation_inputs, {initial_state, []}, fn {subpattern_reference, batch},
                                                           {current_state, messages} ->
      {record_answers_sent(current_state, subpattern_reference, batch), messages ++ batch}
    end)
  end

  @doc """
  Same prepend-and-reverse accumulation, flattened with `Enum.flat_map/2`
  instead of `List.flatten/1`. The batches are one level deep, so the two
  flattening calls are semantically interchangeable.
  """
  @spec accumulate_with_flat_map(
          NodeMessageAccumulationWorkload.evaluation_input(),
          evaluation_state()
        ) :: evaluation_result()
  def accumulate_with_flat_map(evaluation_inputs, initial_state) do
    {updated_state, reversed_batches} =
      Enum.reduce(evaluation_inputs, {initial_state, []}, fn {subpattern_reference, batch},
                                                             {current_state, batches} ->
        {record_answers_sent(current_state, subpattern_reference, batch), [batch | batches]}
      end)

    {updated_state, Enum.flat_map(Enum.reverse(reversed_batches), & &1)}
  end

  @doc """
  Single-pass alternative: `Enum.flat_map_reduce/3` threads the node state and
  emits the messages in the same traversal, so no intermediate batch list is
  ever materialized. It is a faithful representation because the production
  evaluator is already a pure `{state, messages}` function (architecture
  section 8.5).
  """
  @spec accumulate_with_flat_map_reduce(
          NodeMessageAccumulationWorkload.evaluation_input(),
          evaluation_state()
        ) :: evaluation_result()
  def accumulate_with_flat_map_reduce(evaluation_inputs, initial_state) do
    {messages, updated_state} =
      Enum.flat_map_reduce(evaluation_inputs, initial_state, fn {subpattern_reference, batch},
                                                                current_state ->
        {batch, record_answers_sent(current_state, subpattern_reference, batch)}
      end)

    {updated_state, messages}
  end

  # Stand-in for the per-subpattern state update `Evaluator.evaluate_subpattern/3`
  # performs on its way out (it records the answers it just sent in
  # `last_answers_sent`). One map put, identical for every candidate, so the
  # state threading is real but free of strategy-specific bias.
  @spec record_answers_sent(
          evaluation_state(),
          SubpatternReference.t(),
          NodeMessageAccumulationWorkload.message_batch()
        ) :: evaluation_state()
  defp record_answers_sent(current_state, subpattern_reference, batch) do
    Map.put(current_state, subpattern_reference, length(batch))
  end
end
