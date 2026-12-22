defmodule StreamingGraph.Cypher.Normalizer.StandingQuery do
  @moduledoc """
  Behaviour for lowering parsed Cypher into the standing-query intermediate
  representation.

  A normalizer receives the `StreamingGraph.Cypher.Parsed` value produced by a
  `StreamingGraph.Cypher.Parser` adapter, so it is tied to that parser's AST shape.
  Shapes it cannot represent must return an `:unsupported` error instead of being
  dropped.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.StandingQuery

  @typedoc "Normalizer options, for example `:name` and `:standing_query_id`."
  @type options :: keyword()

  @doc """
  Lowers a parsed standing query into `StreamingGraph.StandingQuery`.
  """
  @callback normalize_standing_query(Parsed.t(), options()) ::
              {:ok, StandingQuery.t()} | {:error, Error.t()}
end
