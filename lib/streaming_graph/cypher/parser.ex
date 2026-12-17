defmodule StreamingGraph.Cypher.Parser do
  @moduledoc """
  Behaviour for Cypher parser adapters.

  Implementations parse Cypher text and may also perform semantic analysis.
  Callers should depend on this boundary, not on a concrete parser.
  """

  alias StreamingGraph.Cypher.Error

  @typedoc "Opaque parser-specific parsed query value."
  @type parsed :: term()

  @typedoc "Parser options."
  @type options :: keyword()

  @typedoc "Semantic analysis catalog/options."
  @type analysis_catalog :: map()

  @doc """
  Parses a Cypher query string.
  """
  @callback parse(String.t(), options()) :: {:ok, parsed()} | {:error, Error.t()}

  @doc """
  Performs semantic analysis for a Cypher query string using a catalog/policy.
  """
  @callback analyze(String.t(), analysis_catalog(), options()) :: :ok | {:error, Error.t()}
end
