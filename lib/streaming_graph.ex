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
  independently. The application starts no graph at boot.

  The module also exposes `run_query/4`, the one-shot Cypher entry point,
  `ingest_records/4` (record ingest through a source strategy), and
  `register_standing_query/2` (detection-only standing queries).
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Graphs
  alias StreamingGraph.Ingest
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Manager

  @typedoc "One result row: output column name to Cypher value."
  @type row :: Executor.row()

  @typedoc "A standing-query definition map (docs/ARCHITECTURE.md section 11.2)."
  @type standing_query_definition :: %{
          required(:name) => String.t(),
          required(:query) => String.t(),
          required(:mode) => :distinct_id
        }

  @typedoc "The result of registering a standing query."
  @type register_standing_query_result ::
          {:ok, StandingQuery.standing_query_id()}
          | {:error, Error.t() | {:invalid_definition, String.t()}}

  @doc """
  Parses, lowers, and runs a one-shot Cypher query against the addressed graph.

  Returns one row per surviving binding — a map of output column name to
  Cypher value, where a node value is its 16-byte node id — or an error when
  the query cannot be parsed or lowered, or fails at runtime. Row order is
  unspecified; callers must not depend on it.

  `parameters` is a map of `String.t()` to value for the query's `$name`
  parameters; `options` are the `StreamingGraph.Cypher` injection options.
  """
  @spec run_query(Graphs.graph_id(), String.t(), map(), Cypher.options()) ::
          {:ok, [row()]} | {:error, Error.t()}
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def run_query(graph_id, query_text, parameters \\ %{}, options \\ [])

  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def run_query(graph_id, query_text, parameters, options)
      when is_binary(graph_id) and is_map(parameters) do
    with {:ok, plan} <- Cypher.parse_and_lower_one_shot_query(query_text, options) do
      Executor.run(graph_id, plan, parameters)
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def run_query(_graph_id, _query_text, _parameters, _options),
    do: {:error, Error.new(:semantic, "parameters must be a map")}

  @doc """
  Registers a detection-only standing query in `graph_id` and returns its id
  (`definition.name`).

  The definition is a map with `:name`, `:query`, and `:mode` (only
  `:distinct_id` today). The standing query is a standalone component: it
  watches the graph and records matches, and it forces neither an enrichment
  nor a destination to exist. Composition — running an enrichment query per
  match and delivering rows to destinations, organized as a pipeline rooted
  at a standing query — is specified in `docs/domains/egress.md` (issue #189)
  and is not built yet.

  A malformed definition returns `{:error, {:invalid_definition, description}}`;
  a query that cannot be parsed or lowered returns its
  `%StreamingGraph.Cypher.Error{}`.
  """
  @spec register_standing_query(Graphs.graph_id(), standing_query_definition()) ::
          register_standing_query_result()
  def register_standing_query(graph_id, definition) when is_binary(graph_id) do
    with {:ok, validated} <- validate_standing_query_definition(definition),
         {:ok, standing_query} <- lower_standing_query(validated) do
      Manager.register(graph_id, standing_query)
    end
  end

  def register_standing_query(_graph_id, _definition) do
    {:error, {:invalid_definition, "definition must be a map"}}
  end

  @doc """
  Returns the matches recorded for `standing_query_id` in `graph_id`, in
  emission order — the observable result of a detection-only standing query
  (section 11.2). A thin delegation to the manager's store; library users
  never need to reach into `StandingQuery.Manager`.
  """
  @spec matches(Graphs.graph_id(), StandingQuery.standing_query_id()) :: [Manager.match()]
  def matches(graph_id, standing_query_id) when is_binary(graph_id) do
    Manager.matches(graph_id, standing_query_id)
  end

  @doc """
  Ingests records from `source` into `graph_id` using `ingest_query_text`,
  returning a summary.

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
  @spec ingest_records(Graphs.graph_id(), struct(), String.t(), keyword()) ::
          {:ok, Ingest.summary()} | {:error, Error.t() | term()}
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def ingest_records(graph_id, source, ingest_query_text, options \\ []) do
    Ingest.ingest_records(graph_id, source, ingest_query_text, options)
  end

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

  # Validates the standing-query definition shape before anything is lowered or
  # registered. Returns the normalized fields the lowering needs.
  @spec validate_standing_query_definition(term()) ::
          {:ok, %{name: String.t(), query: String.t()}}
          | {:error, {:invalid_definition, String.t()}}
  defp validate_standing_query_definition(definition) when is_map(definition) do
    with {:ok, :distinct_id} <- validate_standing_query_mode(definition),
         {:ok, name} <- validate_required_string(definition, :name),
         {:ok, query} <- validate_required_string(definition, :query),
         :ok <- validate_known_keys(definition) do
      {:ok, %{name: name, query: query}}
    end
  end

  defp validate_standing_query_definition(_definition) do
    {:error, {:invalid_definition, "definition must be a map"}}
  end

  # The detection-only definition takes exactly name, query, and mode. Unknown
  # keys — outputs or enrichment options from the pre-decoupling shape, or
  # typos — must fail loudly instead of being silently ignored: a silently
  # dropped destination would look like a working registration.
  @spec validate_known_keys(map()) :: :ok | {:error, {:invalid_definition, String.t()}}
  defp validate_known_keys(definition) do
    extra_keys = Map.keys(definition) -- [:name, :query, :mode]

    if extra_keys == [] do
      :ok
    else
      {:error,
       {:invalid_definition,
        "unknown definition keys #{inspect(Enum.sort(extra_keys))} " <>
          "(only :name, :query, and :mode are accepted)"}}
    end
  end

  @spec validate_standing_query_mode(map()) ::
          {:ok, :distinct_id} | {:error, {:invalid_definition, String.t()}}
  defp validate_standing_query_mode(%{mode: :distinct_id}), do: {:ok, :distinct_id}

  defp validate_standing_query_mode(_definition) do
    {:error, {:invalid_definition, "mode must be :distinct_id"}}
  end

  @spec validate_required_string(map(), atom()) ::
          {:ok, String.t()} | {:error, {:invalid_definition, String.t()}}
  defp validate_required_string(definition, key) do
    case Map.get(definition, key) do
      value when is_binary(value) ->
        if String.trim(value) == "" do
          {:error, {:invalid_definition, "#{key} must be a non-empty string"}}
        else
          {:ok, value}
        end

      _value ->
        {:error, {:invalid_definition, "#{key} must be a non-empty string"}}
    end
  end

  # Lowers the standing query once, naming it with the definition's name so the
  # standing_query_id is stable and readable.
  @spec lower_standing_query(%{name: String.t(), query: String.t()}) ::
          {:ok, StandingQuery.t()} | {:error, Error.t()}
  defp lower_standing_query(%{name: name, query: query}) do
    Cypher.parse_and_lower_standing_query(query,
      name: name,
      standing_query_id: name
    )
  end
end
