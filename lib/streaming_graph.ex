defmodule StreamingGraph do
  @moduledoc """
  Public API of the streaming graph engine (docs/ARCHITECTURE.md section 12).
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.OneShot.Executor

  @typedoc "One result row: output column name to Cypher value."
  @type row :: Executor.row()

  @doc """
  Parses, lowers, and runs a one-shot Cypher query against the graph.

  Returns one row per surviving binding — a map of output column name to
  Cypher value, where a node value is its 16-byte node id — or an error when
  the query cannot be parsed or lowered, or fails at runtime. Row order is
  unspecified (docs/ARCHITECTURE.md section 9.4).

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
end
