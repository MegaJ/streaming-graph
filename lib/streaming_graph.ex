defmodule StreamingGraph do
  @moduledoc """
  The public API of the streaming graph engine.

  Multiple independent graph instances live in one BEAM application. Each
  instance is a set of per-graph components (node registry and supervisor,
  standing-query registry and manager, in-flight counter) supervised under a
  `StreamingGraph.Graph.Supervisor`, started dynamically through `start_graph/1`
  and stopped through `stop_graph/1`. Nodes, standing queries, and in-flight
  counts are scoped per graph, so two graphs can hold the same node id
  independently. The application starts one default graph at boot; its id is
  `default_graph_id/0`.

  The module also exposes `run_query/3`, the one-shot Cypher entry point (the
  other public entry points — standing-query registration, ingest — land in
  later slices and will appear here as they do).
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

  @doc """
  Starts a graph instance under the application supervisor.

  Returns `{:ok, graph_supervisor_pid}` once every per-graph component is up,
  or `{:error, {:already_started, graph_supervisor_pid}}` when a graph with
  the same id is already running.
  """
  @spec start_graph(Graphs.graph_id()) :: {:ok, pid()} | {:error, {:already_started, pid()}}
  def start_graph(graph_id), do: Graphs.start_graph(graph_id)

  @doc """
  Stops a graph instance.

  Terminates the graph supervisor, which kills every per-graph component with
  it: node processes, the standing-query ETS table, and the in-flight counter.
  Returns `{:error, :not_running}` for an unknown graph id.
  """
  @spec stop_graph(Graphs.graph_id()) :: :ok | {:error, :not_running}
  def stop_graph(graph_id), do: Graphs.stop_graph(graph_id)
end
