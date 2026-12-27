defmodule StreamingGraph do
  @moduledoc """
  The public API of the streaming graph engine.

  Today the module exposes `run_query/3`, the one-shot Cypher entry point, and
  `default_graph_id/0`, the id of the graph instance the application starts at
  boot (the other public entry points — standing-query registration, ingest —
  land in later slices and will appear here as they do).

  Multiple independent graph instances live in one BEAM application: each
  instance is a set of per-graph components (node supervisor, standing-query
  registry and manager, in-flight counter) whose resources are resolved
  through `StreamingGraph.Graphs`.
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Graphs
  alias StreamingGraph.OneShot.Executor

  @typedoc "One result row: output column name to Cypher value."
  @type row :: Executor.row()

  @default_graph_id "default"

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
  Returns the graph id of the graph the application starts at boot.

  ## Examples

      iex> StreamingGraph.default_graph_id()
      "default"

  """
  @spec default_graph_id() :: Graphs.graph_id()
  def default_graph_id, do: @default_graph_id
end
