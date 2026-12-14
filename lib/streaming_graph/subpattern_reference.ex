defmodule StreamingGraph.SubpatternReference do
  @moduledoc """
  Identifies one subpattern within one standing query.

  Used as the key in `NodeState.standing_query_states` and accepted by
  `StreamingGraph.StandingQuery.Evaluator.notify_subscribers_if_changed/3`.
  """

  alias StreamingGraph.StandingQuery

  @enforce_keys [:standing_query_id, :subpattern_id]
  defstruct [:standing_query_id, :subpattern_id]

  @type t :: %__MODULE__{
          standing_query_id: StandingQuery.standing_query_id(),
          subpattern_id: StandingQuery.subpattern_id()
        }
end
