defmodule StreamingGraph.Cypher.Normalizer.OneShot do
  @moduledoc """
  Behaviour for lowering parsed Cypher into the one-shot plan IR
  (docs/ARCHITECTURE.md sections 9.3 and 10.5).

  A normalizer receives the `StreamingGraph.Cypher.Parsed` value produced by a
  `StreamingGraph.Cypher.Parser` adapter, so it is tied to that parser's AST
  shape. Shapes it cannot represent must return an `:unsupported` error
  instead of being dropped.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.OneShot.Plan

  @typedoc "Normalizer options."
  @type options :: keyword()

  @doc """
  Lowers a parsed one-shot query into `StreamingGraph.OneShot.Plan`.
  """
  @callback normalize_one_shot_query(Parsed.t(), options()) ::
              {:ok, Plan.t()} | {:error, Error.t()}
end
