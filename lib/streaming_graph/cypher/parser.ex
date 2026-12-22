defmodule StreamingGraph.Cypher.Parser do
  @moduledoc """
  Behaviour for Cypher parser adapters.

  Implementations parse Cypher text and may also perform semantic analysis.
  Callers should depend on this boundary, not on a concrete parser.

  ## Terms

  - **Parse**: turn query text into a parser-specific AST/structure (syntax).
  - **Semantic analysis**: validate meaning beyond syntax (for example unknown
    functions or wrong arity) using a catalog.
  - **Catalog**: the known symbols/rules for semantic analysis. In this codebase
    it is a map like `%{strict: boolean(), functions: [%{name: ..., min_args: ..., max_args: ...}]}`.
  - **Strict/policy**: when `strict` is true, unknown functions are rejected.
  """

  alias StreamingGraph.Cypher.Error

  @typedoc "Opaque parser-specific parsed query value."
  @type parsed :: term()

  @typedoc "Parser options."
  @type options :: keyword()

  @typedoc "Semantic analysis catalog (known functions and strictness policy)."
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
