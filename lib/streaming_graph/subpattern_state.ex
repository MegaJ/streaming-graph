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

  @type t :: %__MODULE__{
          subscribers: %{optional(subscriber_id()) => required_half_edge()},
          subscribed_to: MapSet.t(NodeSubpattern.t()),
          answers_received: %{optional(NodeSubpattern.t()) => boolean()},
          last_answers_sent: %{optional(subscriber_id()) => boolean()}
        }

  defstruct subscribers: %{},
            subscribed_to: MapSet.new(),
            answers_received: %{},
            last_answers_sent: %{}
end
