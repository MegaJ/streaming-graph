defmodule StreamingGraph.NodeSubpattern do
  @moduledoc """
  Identifies one subpattern evaluated against one node.

  Used as the key in `SubpatternState.subscribed_to` (subscription targets) and
  `SubpatternState.answers_received` (answers received from those targets).
  """

  alias StreamingGraph.NodeState
  alias StreamingGraph.StandingQuery

  @enforce_keys [:node_id, :subpattern_id]
  defstruct [:node_id, :subpattern_id]

  @type t :: %__MODULE__{
          node_id: NodeState.node_id(),
          subpattern_id: StandingQuery.subpattern_id()
        }
end
