# NDJSON file ingest (docs/ARCHITECTURE.md section 11.1). One call is one
# stream: the ingest query is lowered once, then every decoded line reuses
# that plan through OneShot.Executor.run/2. Write operations are set-like, so
# lines may run in any order and duplicates converge to the same graph.

defmodule StreamingGraph.Ingest do
  @moduledoc """
  Drives NDJSON file ingest with a lowered one-shot plan.

  Each non-blank line is decoded with `Jason`, wrapped as
  `%{parameter_name => record}`, and run through `OneShot.Executor.run/2`.
  Lines are processed with `Task.async_stream/3` (`ordered: false`), so the
  result must not depend on record order. Returned rows are discarded; the
  executor's writes are synchronous, so the call returns only after every
  record's writes have been applied. Malformed JSON lines and records whose
  plan fails are logged with their line numbers and never abort the ingest.
  """

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan

  require Logger

  @typedoc "Counts for one pass over an NDJSON file (docs/ARCHITECTURE.md section 11.1)."
  @type summary :: %{
          records: non_neg_integer(),
          applied: non_neg_integer(),
          malformed_lines: non_neg_integer(),
          failed: non_neg_integer()
        }

  @doc """
  Ingests one NDJSON file with `ingest_query_text`, returning the summary.

  The query is lowered once per call with
  `StreamingGraph.Cypher.parse_and_lower_one_shot_query/2`. Options
  `:max_concurrency` (default `System.schedulers_online/0`) and
  `:parameter_name` (default `"that"`) configure the stream; every other
  option is passed through to `StreamingGraph.Cypher` (`:parser`,
  `:normalizer`, `:catalog`, `:one_shot_normalizer`).
  """
  @spec ingest_ndjson_file(String.t(), String.t(), keyword()) ::
          {:ok, summary()} | {:error, Error.t() | term()}
  def ingest_ndjson_file(path, ingest_query_text, options \\ [])
      when is_binary(path) and is_binary(ingest_query_text) and is_list(options) do
    parameter_name = Keyword.get(options, :parameter_name, "that")
    max_concurrency = Keyword.get(options, :max_concurrency, System.schedulers_online())

    with {:ok, plan} <- Cypher.parse_and_lower_one_shot_query(ingest_query_text, options) do
      ingest_file(path, plan, {parameter_name, max_concurrency})
    end
  end

  # Streams one file's lines concurrently through the plan. File.open/3 closes
  # the device when the block returns or raises, and returns {:error, reason}
  # when the file cannot be opened. Enum.with_index/2 keeps each line's
  # original 1-based number for diagnostics after the unordered async stream.
  # The caller supplies the file path by design (section 11.1); only this
  # function opens it, and no path-derived value is ever passed to a shell.
  # sobelow_skip ["Traversal.FileModule"]
  @spec ingest_file(String.t(), Plan.t(), {String.t(), pos_integer()}) ::
          {:ok, summary()} | {:error, term()}
  defp ingest_file(path, plan, {parameter_name, max_concurrency}) do
    File.open(path, [:read, :utf8], fn file ->
      file
      |> IO.stream(:line)
      |> Enum.with_index(1)
      |> Stream.reject(fn {line, _line_number} -> String.trim(line) == "" end)
      |> Task.async_stream(&ingest_line(&1, {plan, parameter_name}),
        max_concurrency: max_concurrency,
        ordered: false
      )
      |> Enum.reduce(empty_summary(), &accumulate_outcome/2)
    end)
  end

  # Decodes and runs one line. A decoding failure never reaches the executor;
  # an executor error is captured with its line number instead of raising.
  @spec ingest_line({String.t(), pos_integer()}, {Plan.t(), String.t()}) ::
          {:applied, pos_integer(), nil}
          | {:malformed, pos_integer(), String.t()}
          | {:failed, pos_integer(), String.t()}
  defp ingest_line({line, line_number}, {plan, parameter_name}) do
    case Jason.decode(line) do
      {:ok, record} ->
        case Executor.run(plan, %{parameter_name => record}) do
          {:ok, _rows} -> {:applied, line_number, nil}
          {:error, error} -> {:failed, line_number, describe_error(error)}
        end

      {:error, reason} ->
        {:malformed, line_number, inspect(reason)}
    end
  end

  # Logs any non-applied line with its number and folds its outcome into the
  # summary. Task.async_stream wraps each result in {:ok, outcome}.
  @spec accumulate_outcome({:ok, tuple()}, summary()) :: summary()
  defp accumulate_outcome({:ok, {kind, line_number, detail}}, summary) do
    log_outcome(kind, line_number, detail)
    count_outcome(kind, summary)
  end

  # Updates the summary for one line's outcome; skipped blank lines never
  # appear here, and malformed lines were never decoded into records.
  @spec count_outcome(atom(), summary()) :: summary()
  defp count_outcome(:applied, summary),
    do: %{summary | records: summary.records + 1, applied: summary.applied + 1}

  defp count_outcome(:failed, summary),
    do: %{summary | records: summary.records + 1, failed: summary.failed + 1}

  defp count_outcome(:malformed, summary),
    do: %{summary | malformed_lines: summary.malformed_lines + 1}

  @spec empty_summary() :: summary()
  defp empty_summary, do: %{records: 0, applied: 0, malformed_lines: 0, failed: 0}

  @spec log_outcome(atom(), pos_integer(), String.t() | nil) :: :ok
  defp log_outcome(:applied, _line_number, _detail), do: :ok

  defp log_outcome(:malformed, line_number, detail),
    do: Logger.warning("NDJSON ingest line #{line_number}: malformed JSON (#{detail})")

  defp log_outcome(:failed, line_number, detail),
    do: Logger.warning("NDJSON ingest line #{line_number}: record failed (#{detail})")

  @spec describe_error(Error.t() | term()) :: String.t()
  defp describe_error(%Error{message: message}), do: message
  defp describe_error(reason), do: inspect(reason)
end
