defmodule StreamingGraph.TestSupport.NodeMessageAccumulationWorkload do
  @moduledoc """
  Deterministic workload builder for the message-accumulation decision
  benchmark (GitHub #54, ticket sg-r9y.2).

  Builds the evaluation input one write hands the production accumulator in
  `Node.evaluate_all_participating/1`: one entry per participating subpattern,
  each carrying the outgoing messages that subpattern's evaluation produced.
  Shapes follow the real protocol (architecture section 8.4): outgoing
  messages are `{subscriber_id, {:subpattern_answer_changed, ...}}` pairs with
  16-byte node ids, every message names the subpattern that produced it, and a
  subpattern whose answer did not change contributes an empty batch (exactly
  what happens when most answers are unchanged, per the change-only
  notification algorithm in section 8.5).

  No randomness: identical calls return identical inputs, so runs are
  comparable and the suite's correctness assertions are exact.
  """

  alias StreamingGraph.NodeId
  alias StreamingGraph.StandingQuery.Evaluator
  alias StreamingGraph.SubpatternReference

  @standing_query_id "exfiltration"

  # One entry per participating subpattern, in the order a sorted
  # `standing_query_states` key list would present them. Sized for the largest
  # fan-out the benchmark grid uses.
  @subpattern_ids [
    "file",
    "write_event",
    "read_event",
    "delete_event",
    "process",
    "send_event",
    "receive_event",
    "open_event"
  ]

  @type message_batch :: [Evaluator.outgoing_message()]

  @type evaluation_input :: [
          {SubpatternReference.t(), message_batch()}
        ]

  @doc """
  Builds one evaluation input with `fan_out` batches sharing `total_messages`.

  Messages are distributed as evenly as the counts allow and trailing batches
  stay empty when there are fewer messages than subpatterns.
  """
  @spec build_evaluation_input(total_messages :: non_neg_integer(), fan_out :: pos_integer()) ::
          evaluation_input()
  def build_evaluation_input(total_messages, fan_out)
      when is_integer(total_messages) and total_messages >= 0 and is_integer(fan_out) and
             fan_out > 0 and fan_out <= length(@subpattern_ids) do
    subpattern_ids = Enum.take(@subpattern_ids, fan_out)

    subpattern_ids
    |> Enum.zip(distribute_messages_across_batches(total_messages, fan_out))
    |> Enum.with_index()
    |> Enum.map(fn {{subpattern_id, batch_size}, batch_index} ->
      {%SubpatternReference{standing_query_id: @standing_query_id, subpattern_id: subpattern_id},
       build_message_batch(batch_size, subpattern_id, batch_index)}
    end)
  end

  @doc "Human-readable benchee input label, e.g. `\"100 messages / 8 subpatterns\"`."
  @spec build_input_label(total_messages :: non_neg_integer(), fan_out :: pos_integer()) ::
          String.t()
  def build_input_label(total_messages, fan_out) do
    "#{total_messages} messages / #{fan_out} subpatterns"
  end

  # Splits `total_messages` across `fan_out` batches as evenly as the counts
  # allow; the first `rem` batches carry one extra message.
  @spec distribute_messages_across_batches(non_neg_integer(), pos_integer()) :: [
          non_neg_integer()
        ]
  defp distribute_messages_across_batches(total_messages, fan_out) do
    base_batch_size = div(total_messages, fan_out)
    batches_with_extra_message = rem(total_messages, fan_out)

    Enum.map(1..fan_out, fn batch_position ->
      if batch_position <= batches_with_extra_message do
        base_batch_size + 1
      else
        base_batch_size
      end
    end)
  end

  # Builds one subpattern's outgoing messages: every message in the batch names
  # the subpattern that produced it, as `Evaluator.evaluate_subpattern/3` does,
  # and node ids are real 16-byte `NodeId` values so term sizes are realistic.
  @spec build_message_batch(non_neg_integer(), String.t(), non_neg_integer()) :: message_batch()
  defp build_message_batch(batch_size, subpattern_id, batch_index) do
    Enum.map(1..batch_size, fn position_in_batch ->
      {NodeId.from_values(["m4b-subscriber", batch_index, position_in_batch]),
       {:subpattern_answer_changed, @standing_query_id, subpattern_id,
        NodeId.from_values(["m4b-answering-node", batch_index, position_in_batch]),
        rem(position_in_batch, 2) == 1}}
    end)
  end
end
