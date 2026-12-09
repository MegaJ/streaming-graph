defmodule StreamingGraph.SubpatternState do
  @moduledoc """
  Per-node state for one standing-query subpattern.

  This tracks subscriptions and the latest answers needed by the incremental
  standing-query protocol described in docs/ARCHITECTURE.md section 8.
  """

  alias StreamingGraph.NodeState
  alias StreamingGraph.StandingQuery

  @type subscriber_id :: NodeState.node_id() | atom() | pid()
  @type required_half_edge :: NodeState.half_edge() | nil
  @type neighbor_answer_key :: {StandingQuery.subpattern_id(), NodeState.node_id()}

  @type t :: %__MODULE__{
          subscribers: %{optional(subscriber_id()) => required_half_edge()},
          subscribed_neighbors: MapSet.t(neighbor_answer_key()),
          neighbor_answers: %{optional(neighbor_answer_key()) => boolean()},
          last_answers_sent: %{optional(subscriber_id()) => boolean()}
        }

  defstruct subscribers: %{},
            subscribed_neighbors: MapSet.new(),
            neighbor_answers: %{},
            last_answers_sent: %{}
end
