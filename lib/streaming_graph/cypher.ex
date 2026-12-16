defmodule StreamingGraph.Cypher do
  @moduledoc """
  Small Cypher front-end seam for tier-0 standing-query lowering.

  The parser is swappable via the `:parser` option. Adapters are responsible for
  parser-specific execution and must return decoded parser-native AST maps; this
  module keeps native AST handling behind the adapter/normalizer boundary.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.OpenCypher, as: OpenCypherNormalizer
  alias StreamingGraph.Cypher.Parser.OpenCypherPort
  alias StreamingGraph.Cypher.StandingQueryLowering
  alias StreamingGraph.StandingQuery

  @type option ::
          {:parser, module()}
          | {:parser_opts, keyword()}
          | {:normalizer, module()}
          | {:standing_query_id, String.t()}
          | {:name, String.t()}

  @spec parse_and_lower_standing_query(String.t(), [option()]) ::
          {:ok, StandingQuery.t()} | {:error, Error.t()}
  def parse_and_lower_standing_query(query_text, options \\ [])
      when is_binary(query_text) and is_list(options) do
    parser = Keyword.get(options, :parser, OpenCypherPort)
    parser_options = Keyword.get(options, :parser_opts, [])
    normalizer = Keyword.get(options, :normalizer, OpenCypherNormalizer)

    with {:ok, native_ast} <- parser.parse(query_text, parser_options),
         {:ok, normalized} <- normalizer.normalize_standing_query(native_ast) do
      StandingQueryLowering.lower(normalized, options)
    end
  end
end
