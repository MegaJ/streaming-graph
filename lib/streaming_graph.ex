defmodule StreamingGraph do
  @moduledoc """
  The public API of the streaming graph engine.

  Multiple independent graph instances live in one BEAM application. Each
  instance is a set of per-graph components (node registry and supervisor,
  standing-query registry and manager, in-flight counter) supervised under a
  `StreamingGraph.Graph.Supervisor`. A host decides when a graph starts:
  dynamically through `start_graph/1`, or declaratively by placing
  `{StreamingGraph.Graph.Supervisor, graph_id}` in its own supervision tree.
  `stop_graph/1` stops dynamically-started graphs; a host-owned graph is
  stopped by its owning supervisor. Nodes, standing queries, and in-flight
  counts are scoped per graph, so two graphs can hold the same node id
  independently. The application starts no graph at boot; `default_graph_id/0`
  is the conventional id used by transitional default-graph shims.

  The module also exposes `run_query/3` (one-shot Cypher) and `ingest_records/3`
  (record ingest through a source strategy); standing-query registration lands in
  a later slice.
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Graphs
  alias StreamingGraph.Ingest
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
  Ingests records from `source` using `ingest_query_text`, returning a summary.

  `source` is an ingest strategy struct (for example
  `%StreamingGraph.Ingest.NDJSONFile{path: path}`). The query is lowered once
  per invocation and its plan runs once per decoded record, with
  `%{parameter_name => record}` as parameters (`:parameter_name` defaults to
  `"that"`). Records run concurrently under `:max_concurrency` (default
  `System.schedulers_online/0`); order and duplicates do not change the
  resulting graph.

  Malformed source items and failing records are logged with their origin and
  counted in the `%{records: n, applied: n, malformed_lines: n, failed: n}`
  summary. Options also accept `StreamingGraph.Cypher` injection options
  (`:parser`, `:normalizer`, `:catalog`, `:one_shot_normalizer`).
  """
  @spec ingest_records(struct(), String.t(), keyword()) ::
          {:ok, Ingest.summary()} | {:error, Error.t() | term()}
  def ingest_records(source, ingest_query_text, options \\ []) do
    Ingest.ingest_records(source, ingest_query_text, options)
  end

  @doc """
  Returns the conventional default graph id, `"default"`.

  The application no longer starts a graph with this id at boot; it remains
  the id used by transitional default-graph shims.

  ## Examples

      iex> StreamingGraph.default_graph_id()
      "default"

  """
  @spec default_graph_id() :: Graphs.graph_id()
  def default_graph_id, do: @default_graph_id

  @doc """
  Starts a graph instance under the application supervisor.

  Returns `{:ok, graph_supervisor_pid}` once every per-graph component is up,
  or `{:error, {:already_started, graph_supervisor_pid}}` when a graph with
  the same id is already running, including a graph owned by a host
  supervision tree.

  A host can instead declare `{StreamingGraph.Graph.Supervisor, graph_id}` in
  its own supervision tree to start and supervise a graph declaratively.
  """
  @spec start_graph(Graphs.graph_id()) :: {:ok, pid()} | {:error, {:already_started, pid()}}
  def start_graph(graph_id), do: Graphs.start_graph(graph_id)

  @doc """
  Stops a graph instance started under the application supervisor.

  Terminates the graph supervisor, which kills every per-graph component with
  it: node processes, the standing-query ETS table, and the in-flight counter.
  Returns `{:error, :not_running}` for an unknown graph id, and
  `{:error, :not_managed}` for a graph owned by a host supervision tree,
  leaving it running; the owning supervisor stops it.
  """
  @spec stop_graph(Graphs.graph_id()) :: :ok | {:error, :not_running | :not_managed}
  def stop_graph(graph_id), do: Graphs.stop_graph(graph_id)
end
