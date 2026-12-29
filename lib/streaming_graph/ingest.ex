# NDJSON/file ingest core (docs/ARCHITECTURE.md section 11.1). One call is one
# stream: the ingest query is lowered once, then every decoded record reuses
# that plan through OneShot.Executor.run/2. Write operations are set-like, so
# records may run in any order and duplicates converge to the same graph.

defmodule StreamingGraph.Ingest do
  @moduledoc """
  Drives record ingest with a lowered one-shot plan.

  A source strategy struct supplies the record stream; this module lowers the
  query once, runs each record concurrently through `OneShot.Executor.run/2`,
  and returns a summary. Lines/items are processed with `Task.async_stream/3`
  (`ordered: false`), so the result must not depend on record order. Returned
  rows are discarded; the executor's writes are synchronous, so the call
  returns only after every record's writes have been applied. Malformed items
  and records whose plan fails are logged with their origin and never abort
  the ingest.
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Ingest.Source
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan

  require Logger

  @typedoc "Counts for one pass over an ingest source (docs/ARCHITECTURE.md section 11.1)."
  @type summary :: %{
          records: non_neg_integer(),
          applied: non_neg_integer(),
          malformed_lines: non_neg_integer(),
          failed: non_neg_integer()
        }

  @doc """
  Ingests records from `source` into `graph_id` using `ingest_query_text`,
  returning a summary.

  `source` is a strategy struct whose module implements
  `StreamingGraph.Ingest.Source` (`stream/1` returns `{:ok, enumerable}` of
  tagged items or `{:error, reason}`). The query is lowered once per call with
  `StreamingGraph.Cypher.parse_and_lower_one_shot_query/2`.

  Options `:max_concurrency` (default `System.schedulers_online/0`) and
  `:parameter_name` (default `"that"`) configure execution; every other option
  is passed through to `StreamingGraph.Cypher` (`:parser`, `:normalizer`,
  `:catalog`, `:one_shot_normalizer`).
  """
  @spec ingest_records(StreamingGraph.Graphs.graph_id(), struct(), String.t(), keyword()) ::
          {:ok, summary()} | {:error, Error.t() | term()}
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def ingest_records(graph_id, %module{} = source, ingest_query_text, options \\ [])
      when is_binary(graph_id) and is_binary(ingest_query_text) and is_list(options) do
    parameter_name = Keyword.get(options, :parameter_name, "that")
    max_concurrency = Keyword.get(options, :max_concurrency, System.schedulers_online())

    with {:ok, plan} <- Cypher.parse_and_lower_one_shot_query(ingest_query_text, options),
         {:ok, items} <- module.stream(source) do
      context = {graph_id, plan, parameter_name}
      {:ok, run_items(items, context, max_concurrency)}
    end
  end

  # Runs decoded source items concurrently through the plan. Each item carries
  # its origin string for diagnostics; skips are dropped before execution.
  @spec run_items(
          Enumerable.t(Source.item()),
          {StreamingGraph.Graphs.graph_id(), Plan.t(), String.t()},
          pos_integer()
        ) :: summary()
  defp run_items(items, context, max_concurrency) do
    items
    |> Stream.reject(&match?({:skip, _origin}, &1))
    |> Task.async_stream(&ingest_item(&1, context),
      max_concurrency: max_concurrency,
      ordered: false
    )
    |> Enum.reduce(empty_summary(), &accumulate_outcome/2)
  end

  # Handles one source item. A malformed item never reaches the executor; an
  # executor error is captured with its origin instead of raising.
  @spec ingest_item(Source.item(), {StreamingGraph.Graphs.graph_id(), Plan.t(), String.t()}) ::
          {:applied, Source.origin(), nil}
          | {:malformed, Source.origin(), String.t()}
          | {:failed, Source.origin(), String.t()}
  defp ingest_item({:record, origin, record}, {graph_id, plan, parameter_name}) do
    case Executor.run(graph_id, plan, %{parameter_name => record}) do
      {:ok, _rows} -> {:applied, origin, nil}
      {:error, error} -> {:failed, origin, describe_error(error)}
    end
  end

  defp ingest_item({:malformed, origin, reason}, _context), do: {:malformed, origin, reason}

  # Logs any non-applied item with its origin and folds its outcome into the
  # summary. Task.async_stream wraps each result in {:ok, outcome}.
  @spec accumulate_outcome({:ok, tuple()}, summary()) :: summary()
  defp accumulate_outcome({:ok, {kind, origin, detail}}, summary) do
    log_outcome(kind, origin, detail)
    count_outcome(kind, summary)
  end

  # Updates the summary for one item's outcome; malformed items were never
  # decoded into records.
  @spec count_outcome(atom(), summary()) :: summary()
  defp count_outcome(:applied, summary),
    do: %{summary | records: summary.records + 1, applied: summary.applied + 1}

  defp count_outcome(:failed, summary),
    do: %{summary | records: summary.records + 1, failed: summary.failed + 1}

  defp count_outcome(:malformed, summary),
    do: %{summary | malformed_lines: summary.malformed_lines + 1}

  @spec empty_summary() :: summary()
  defp empty_summary, do: %{records: 0, applied: 0, malformed_lines: 0, failed: 0}

  @spec log_outcome(atom(), Source.origin(), String.t() | nil) :: :ok
  defp log_outcome(:applied, _origin, _detail), do: :ok

  defp log_outcome(:malformed, origin, detail),
    do: Logger.warning("ingest #{origin}: malformed JSON (#{detail})")

  defp log_outcome(:failed, origin, detail),
    do: Logger.warning("ingest #{origin}: record failed (#{detail})")

  @spec describe_error(Error.t() | term()) :: String.t()
  defp describe_error(%Error{message: message}), do: message
  defp describe_error(reason), do: inspect(reason)
end
