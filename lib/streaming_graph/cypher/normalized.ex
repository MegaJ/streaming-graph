defmodule StreamingGraph.Cypher.Normalized.StandingQuery do
  @moduledoc """
  Tiny parser-agnostic normalized form for tier-0 standing-query lowering.

  This is intentionally not a full Cypher AST. It only represents the shape
  accepted by `StreamingGraph.Cypher.StandingQueryLowering`.
  """

  @enforce_keys [:patterns, :where, :return]
  defstruct patterns: [],
            where: [],
            return: nil

  @type direction :: :left | :right | :none

  @type node_pattern :: %{kind: :node, variable: String.t()}
  @type relationship_pattern :: %{
          kind: :relationship,
          direction: direction(),
          edge_type: String.t()
        }
  @type pattern_element :: node_pattern() | relationship_pattern()
  @type pattern :: [pattern_element()]

  @type where_predicate :: %{variable: String.t(), property: String.t(), value: term()}

  @type return_spec :: %{variable: String.t(), alias: String.t()}

  @type t :: %__MODULE__{
          patterns: [pattern()],
          where: [where_predicate()],
          return: return_spec()
        }
end
