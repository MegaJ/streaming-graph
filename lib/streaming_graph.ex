defmodule StreamingGraph do
  @moduledoc """
  The public API of the streaming graph engine.

  Today the module exposes `run_query/3` and `ingest_ndjson_file/3`;
  standing-query registration lands in a later slice.
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Ingest
  alias StreamingGraph.OneShot.Executor

  @typedoc "One result row: output column name to Cypher value."
  @type row :: Executor.row()

  @doc """
  Parses, lowers, and runs a one-shot Cypher query against the graph.

  Returns one row per surviving binding — a map of output column name to
  Cypher value, where a node value is its 16-byte node id — or an error when
  the query cannot be parsed or lowered, or fails at runtime. Row order is
  unspecified; callers must not depend on it.

  `parameters` is a map of `String.t()` to value for the query's `$name`
  parameters; `options` are the `StreamingGraph.Cypher` injection options.
  """
  @spec run_query(String.t(), map(), Cypher.options()) :: {:ok, [row()]} | {:error, Error.t()}
  def run_query(query_text, parameters \\ %{}, options \\ [])

  def run_query(query_text, parameters, options) when is_map(parameters) do
    with {:ok, plan} <- Cypher.parse_and_lower_one_shot_query(query_text, options) do
      Executor.run(plan, parameters)
    end
  end

  def run_query(_query_text, _parameters, _options),
    do: {:error, Error.new(:semantic, "parameters must be a map")}

  @doc """
  Ingests one NDJSON file using `ingest_query_text`, returning a summary.

  The query is lowered once per invocation and its plan runs once per decoded
  line, with `%{parameter_name => record}` as parameters (`:parameter_name`
  defaults to `"that"`). Lines run concurrently under `:max_concurrency`
  (default `System.schedulers_online/0`); order and duplicates do not change
  the resulting graph. Blank lines are skipped; malformed JSON lines and
  failing records are logged with their line numbers and counted in the
  `%{records: n, applied: n, malformed_lines: n, failed: n}` summary.

  Options also accept the `StreamingGraph.Cypher` injection options
  (`:parser`, `:normalizer`, `:catalog`, `:one_shot_normalizer`).
  """
  @spec ingest_ndjson_file(String.t(), String.t(), keyword()) ::
          {:ok, Ingest.summary()} | {:error, Error.t() | term()}
  def ingest_ndjson_file(path, ingest_query_text, options \\ []) do
    Ingest.ingest_ndjson_file(path, ingest_query_text, options)
  end
end
