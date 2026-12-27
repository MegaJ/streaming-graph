defmodule StreamingGraph.Cypher do
  @moduledoc """
  Public Cypher boundary for parsing, validating, and lowering supported queries.

  Callers must use this module (or the `StreamingGraph.Cypher.Parser` behaviour)
  and must not depend on decypher internals or the Rust port protocol.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher, as: DecypherNormalizer
  alias StreamingGraph.Cypher.Normalizer.Decypher.OneShot, as: DecypherOneShotNormalizer
  alias StreamingGraph.Cypher.Parser.DecypherPort
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.StandingQuery

  @default_parser DecypherPort

  @typedoc "Options for parse/validate/lower calls."
  @type options :: keyword()

  @doc """
  Parses a Cypher query string using the configured parser adapter.

  ## Examples

      iex> {:ok, parsed} = StreamingGraph.Cypher.parse("MATCH (n) RETURN n")
      iex> is_map(parsed.ast)
      true

  """
  @spec parse(String.t(), options()) :: {:ok, term()} | {:error, Error.t()}
  def parse(query_text, options \\ []) when is_binary(query_text) and is_list(options) do
    parser(options).parse(query_text, options)
  end

  @doc """
  Validates a Cypher query string via parser syntax + semantic analysis.

  The default catalog is intentionally small and strict for tier-0 support.
  """
  @spec validate(String.t(), options()) :: :ok | {:error, Error.t()}
  def validate(query_text, options \\ []) when is_binary(query_text) and is_list(options) do
    parser = parser(options)

    with {:ok, _parsed} <- parser.parse(query_text, options) do
      parser.analyze(query_text, catalog(options), options)
    end
  end

  @doc """
  Parses, validates, and lowers a supported standing query into engine IR.
  """
  @spec parse_and_lower_standing_query(String.t(), options()) ::
          {:ok, StandingQuery.t()} | {:error, Error.t()}
  def parse_and_lower_standing_query(query_text, options \\ [])
      when is_binary(query_text) and is_list(options) do
    parser = parser(options)

    with {:ok, parsed} <- parser.parse(query_text, options),
         :ok <- parser.analyze(query_text, catalog(options), options) do
      normalizer(options).normalize_standing_query(parsed, options)
    end
  end

  @doc """
  Parses, validates, and lowers a supported one-shot query into engine IR.
  """
  @spec parse_and_lower_one_shot_query(String.t(), options()) ::
          {:ok, Plan.t()} | {:error, Error.t()}
  def parse_and_lower_one_shot_query(query_text, options \\ [])
      when is_binary(query_text) and is_list(options) do
    parser = parser(options)

    with {:ok, parsed} <- parser.parse(query_text, options),
         :ok <- parser.analyze(query_text, catalog(options), options) do
      one_shot_normalizer(options).normalize_one_shot_query(parsed, options)
    end
  end

  @doc """
  Returns the default strict tier-0 semantic catalog.
  """
  @spec default_catalog() :: map()
  def default_catalog do
    %{
      strict: true,
      functions: [
        %{name: "id", min_args: 1, max_args: 1},
        %{name: "idFrom", min_args: 1, max_args: 16},
        %{name: "strId", min_args: 1, max_args: 1},
        %{name: "text.urlencode", min_args: 1, max_args: 1}
      ],
      procedures: [
        %{name: "recentNodes", min_args: 1, max_args: 1}
      ]
    }
  end

  defp parser(options), do: Keyword.get(options, :parser, @default_parser)

  defp normalizer(options), do: Keyword.get(options, :normalizer, DecypherNormalizer)

  defp one_shot_normalizer(options),
    do: Keyword.get(options, :one_shot_normalizer, DecypherOneShotNormalizer)

  defp catalog(options), do: Keyword.get(options, :catalog, default_catalog())
end
