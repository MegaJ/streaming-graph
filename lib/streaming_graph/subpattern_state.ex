defmodule StreamingGraph.SubpatternState do
  @moduledoc """
  Per-node state for one standing-query subpattern.

  This tracks subscriptions and the latest answers needed by the incremental
  standing-query protocol described in docs/ARCHITECTURE.md section 8.
  """

  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSubpattern

  @type subscriber_id :: NodeState.node_id() | atom() | pid()
  @type required_half_edge :: NodeState.half_edge() | nil
  @type answer_buckets :: %{optional(boolean()) => MapSet.t(NodeState.node_id())}

  @type t :: %__MODULE__{
          subscribers: %{optional(subscriber_id()) => required_half_edge()},
          subscribed_to: MapSet.t(NodeSubpattern.t()),
          neighbors_by_answer: %{
            optional(StandingQuery.subpattern_id()) => answer_buckets()
          },
          last_answers_sent: %{optional(subscriber_id()) => boolean()}
        }

  defstruct subscribers: %{},
            subscribed_to: MapSet.new(),
            neighbors_by_answer: %{},
            last_answers_sent: %{}

  @doc """
  Records `neighbor_id`'s latest answer for `child_subpattern_id`.

  The neighbor is moved out of the opposite bucket before landing in its new
  one, so replaying an answer is idempotent.
  """
  @spec put_neighbor_answer(
          t(),
          StandingQuery.subpattern_id(),
          {NodeState.node_id(), boolean()}
        ) :: t()
  def put_neighbor_answer(
        %__MODULE__{} = subpattern_state,
        child_subpattern_id,
        {neighbor_id, satisfied?}
      )
      when is_binary(child_subpattern_id) and is_binary(neighbor_id) and is_boolean(satisfied?) do
    opposite? = not satisfied?

    buckets =
      subpattern_state.neighbors_by_answer
      |> Map.get(child_subpattern_id, empty_buckets())
      |> Map.update!(satisfied?, &MapSet.put(&1, neighbor_id))
      |> Map.update!(opposite?, &MapSet.delete(&1, neighbor_id))

    %{
      subpattern_state
      | neighbors_by_answer:
          Map.put(subpattern_state.neighbors_by_answer, child_subpattern_id, buckets)
    }
  end

  @doc """
  Returns true when at least one neighbor answered true for `child_subpattern_id`.

  Unasked neighbors and neighbors that answered false never satisfy the
  requirement.
  """
  @spec child_requirement_satisfied?(t(), StandingQuery.subpattern_id()) :: boolean()
  def child_requirement_satisfied?(%__MODULE__{} = subpattern_state, child_subpattern_id)
      when is_binary(child_subpattern_id) do
    subpattern_state.neighbors_by_answer
    |> Map.get(child_subpattern_id, empty_buckets())
    |> Map.fetch!(true)
    |> MapSet.size() > 0
  end

  @doc """
  Returns true when `neighbor_id`'s latest answer for `child_subpattern_id` is true.
  """
  @spec neighbor_answered_true?(t(), StandingQuery.subpattern_id(), NodeState.node_id()) ::
          boolean()
  def neighbor_answered_true?(%__MODULE__{} = subpattern_state, child_subpattern_id, neighbor_id)
      when is_binary(child_subpattern_id) and is_binary(neighbor_id) do
    subpattern_state.neighbors_by_answer
    |> Map.get(child_subpattern_id, empty_buckets())
    |> Map.fetch!(true)
    |> MapSet.member?(neighbor_id)
  end

  defp empty_buckets, do: %{true => MapSet.new(), false => MapSet.new()}
end
