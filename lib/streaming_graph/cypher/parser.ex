defmodule StreamingGraph.Cypher.Parser do
  @moduledoc """
  Behaviour for Cypher parser adapters.

  Adapters must return a parser-native AST on success or a structured error on
  failure. The parser-native AST must not leak past the adapter boundary; use a
  dedicated normalizer/lowering module to translate it.
  """

  alias StreamingGraph.Cypher.Error

  @type query :: String.t()
  @type native_ast :: term()
  @type parse_opt :: {:executable_path, String.t()} | {atom(), term()}

  @callback parse(query(), [parse_opt()]) :: {:ok, native_ast()} | {:error, Error.t()}
end
