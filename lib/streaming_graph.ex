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
  `register_standing_query/2` (standing queries with outputs; the
  single-argument form reads the graph id from the definition).
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Graphs
  alias StreamingGraph.Ingest
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Output

  @typedoc "One result row: output column name to Cypher value."
  @type row :: Executor.row()

  @typedoc "One output definition inside a standing-query definition map."
  @type standing_query_output_definition :: %{
          required(:name) => String.t(),
          required(:destination) => Output.destination(),
          optional(:enrichment_query) => String.t() | nil,
          optional(:parameter_name) => String.t()
        }

  @typedoc "A standing-query definition map (docs/ARCHITECTURE.md section 11.2)."
  @type standing_query_definition :: %{
          required(:name) => String.t(),
          required(:query) => String.t(),
          required(:mode) => :distinct_id,
          required(:outputs) => [standing_query_output_definition()]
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
  Registers a standing query in `graph_id` with its outputs and returns its
  id (`definition.name`).

  The definition is a map with `:name`, `:query`, `:mode` (`:distinct_id`),
  and `:outputs`. Each output needs a `:name` and a `:destination` of the
  form `{:callback, fun}`, and may set an `:enrichment_query` and a
  `:parameter_name` (default `"that"`). The standing query and every
  enrichment query are lowered once at registration.

  A malformed definition returns `{:error, {:invalid_definition, description}}`;
  a query that cannot be parsed or lowered returns its
  `%StreamingGraph.Cypher.Error{}`.

  `register_standing_query/1` accepts the same definition with a
  `:graph_id` key when the graph is not passed separately. The two-argument
  form is preferred and matches the graph-scoped entry points.
  """
  @spec register_standing_query(standing_query_definition()) :: register_standing_query_result()
  def register_standing_query(%{graph_id: graph_id} = definition) when is_binary(graph_id) do
    register_standing_query(graph_id, definition)
  end

  def register_standing_query(%{} = _definition) do
    {:error, {:invalid_definition, "definition must include a string :graph_id"}}
  end

  def register_standing_query(_definition) do
    {:error, {:invalid_definition, "definition must be a map"}}
  end

  @doc """
  Registers a standing query in `graph_id` with its outputs and returns its
  id (`definition.name`).
  """
  @spec register_standing_query(Graphs.graph_id(), standing_query_definition()) ::
          register_standing_query_result()
  def register_standing_query(graph_id, definition) when is_binary(graph_id) do
    with {:ok, validated} <- validate_standing_query_definition(definition),
         {:ok, standing_query} <- lower_standing_query(validated),
         {:ok, outputs} <- lower_outputs(validated.outputs) do
      on_match = fn match ->
        Output.deliver_match(graph_id, standing_query.standing_query_id, outputs, match)
      end

      Manager.register(graph_id, standing_query, on_match: on_match)
    end
  end

  def register_standing_query(_graph_id, _definition) do
    {:error, {:invalid_definition, "definition must be a map"}}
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
          {:ok, %{name: String.t(), query: String.t(), outputs: [map()]}}
          | {:error, {:invalid_definition, String.t()}}
  defp validate_standing_query_definition(definition) when is_map(definition) do
    with {:ok, :distinct_id} <- validate_standing_query_mode(definition),
         {:ok, name} <- validate_required_string(definition, :name),
         {:ok, query} <- validate_required_string(definition, :query),
         {:ok, outputs} <- validate_outputs(definition) do
      {:ok, %{name: name, query: query, outputs: outputs}}
    end
  end

  defp validate_standing_query_definition(_definition) do
    {:error, {:invalid_definition, "definition must be a map"}}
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

  @spec validate_outputs(map()) ::
          {:ok, [map()]} | {:error, {:invalid_definition, String.t()}}
  defp validate_outputs(%{outputs: outputs}) when is_list(outputs) do
    outputs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {output, index}, {:ok, validated} ->
      case validate_output(output, index) do
        {:ok, valid_output} -> {:cont, {:ok, [valid_output | validated]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> reverse_ok()
  end

  defp validate_outputs(_definition) do
    {:error, {:invalid_definition, "outputs must be a list"}}
  end

  @spec validate_output(term(), pos_integer()) ::
          {:ok, map()} | {:error, {:invalid_definition, String.t()}}
  defp validate_output(output, _index) when is_map(output) do
    with {:ok, name} <- validate_required_string(output, :name),
         {:ok, destination} <- validate_destination(output, name),
         {:ok, parameter_name} <- validate_parameter_name(output, name),
         {:ok, enrichment_query} <- validate_enrichment_query(output, name) do
      {:ok,
       %{
         name: name,
         destination: destination,
         parameter_name: parameter_name,
         enrichment_query: enrichment_query
       }}
    end
  end

  defp validate_output(_output, index) do
    {:error, {:invalid_definition, "output #{index} must be a map"}}
  end

  @spec validate_destination(map(), String.t()) ::
          {:ok, Output.destination()} | {:error, {:invalid_definition, String.t()}}
  defp validate_destination(%{destination: {:callback, callback}}, _name)
       when is_function(callback, 1) do
    {:ok, {:callback, callback}}
  end

  defp validate_destination(_output, name) do
    {:error,
     {:invalid_definition,
      "output #{inspect(name)} must have a destination of the form {:callback, fun}"}}
  end

  @spec validate_parameter_name(map(), String.t()) ::
          {:ok, String.t()} | {:error, {:invalid_definition, String.t()}}
  defp validate_parameter_name(output, name) do
    case Map.get(output, :parameter_name, "that") do
      parameter_name when is_binary(parameter_name) ->
        if String.trim(parameter_name) == "" do
          {:error,
           {:invalid_definition,
            "output #{inspect(name)} parameter_name must be a non-empty string"}}
        else
          {:ok, parameter_name}
        end

      _value ->
        {:error,
         {:invalid_definition,
          "output #{inspect(name)} parameter_name must be a non-empty string"}}
    end
  end

  @spec validate_enrichment_query(map(), String.t()) ::
          {:ok, String.t() | nil} | {:error, {:invalid_definition, String.t()}}
  defp validate_enrichment_query(output, name) do
    case Map.get(output, :enrichment_query) do
      nil ->
        {:ok, nil}

      enrichment_query when is_binary(enrichment_query) ->
        if String.trim(enrichment_query) == "" do
          {:error,
           {:invalid_definition,
            "output #{inspect(name)} enrichment_query must be a non-empty string"}}
        else
          {:ok, enrichment_query}
        end

      _value ->
        {:error,
         {:invalid_definition,
          "output #{inspect(name)} enrichment_query must be a non-empty string"}}
    end
  end

  # Lowers the standing query once, naming it with the definition's name so the
  # standing_query_id is stable and readable.
  @spec lower_standing_query(%{name: String.t(), query: String.t(), outputs: [map()]}) ::
          {:ok, StandingQuery.t()} | {:error, Error.t()}
  defp lower_standing_query(%{name: name, query: query}) do
    Cypher.parse_and_lower_standing_query(query,
      name: name,
      standing_query_id: name
    )
  end

  # Lowers every output's enrichment query once, in definition order, keeping
  # the first lowering error and registering nothing if any fails.
  @spec lower_outputs([map()]) ::
          {:ok, [Output.t()]} | {:error, Error.t()}
  defp lower_outputs(outputs) do
    outputs
    |> Enum.reduce_while({:ok, []}, fn output, {:ok, lowered} ->
      case lower_output(output) do
        {:ok, lowered_output} -> {:cont, {:ok, [lowered_output | lowered]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> reverse_ok()
  end

  @spec lower_output(map()) :: {:ok, Output.t()} | {:error, Error.t()}
  defp lower_output(
         %{name: name, destination: destination, parameter_name: parameter_name} = output
       ) do
    with {:ok, enrichment_plan} <- lower_enrichment_plan(output.enrichment_query) do
      {:ok,
       %Output{
         name: name,
         parameter_name: parameter_name,
         destination: destination,
         enrichment_plan: enrichment_plan
       }}
    end
  end

  @spec lower_enrichment_plan(String.t() | nil) ::
          {:ok, StreamingGraph.OneShot.Plan.t() | nil} | {:error, Error.t()}
  defp lower_enrichment_plan(nil), do: {:ok, nil}

  defp lower_enrichment_plan(enrichment_query) do
    Cypher.parse_and_lower_one_shot_query(enrichment_query, [])
  end

  @spec reverse_ok({:ok, [term()]} | {:error, term()}) ::
          {:ok, [term()]} | {:error, term()}
  defp reverse_ok({:ok, items}), do: {:ok, Enum.reverse(items)}
  defp reverse_ok({:error, _reason} = error), do: error
end
