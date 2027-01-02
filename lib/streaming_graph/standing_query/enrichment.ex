defmodule StreamingGraph.StandingQuery.Enrichment do
  @moduledoc """
  Runs one standing-query enrichment plan against the graph
  (docs/ARCHITECTURE.md section 11.2).

  Enrichment is compute, not egress: it derives rows from a match through the
  shared one-shot executor, binding the match under `parameter_name` — and per
  section 11.2 it also writes any `CREATE`-produced edges, so a run is a graph
  write path like any other caller. Delivering the resulting rows to
  destinations lives in `StreamingGraph.StandingQuery.Output`.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Graphs
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan

  @doc """
  Runs the enrichment plan with the given parameters (the match bound under
  `parameter_name`), returning the resulting rows.

  Evaluation errors come back as `{:error, reason}` values. An unexpected
  raise (for example a graph shutting down mid-lookup) propagates to the
  caller, which is the delivery task; the graph's task supervisor contains it
  and the delivery's `after` block still drains the in-flight counter.
  """
  @spec run(Graphs.graph_id(), Plan.t(), Executor.parameters()) ::
          {:ok, [Executor.row()]} | {:error, String.t()}
  def run(graph_id, %Plan{} = plan, parameters) when is_binary(graph_id) and is_map(parameters) do
    case Executor.run(graph_id, plan, parameters) do
      {:ok, rows} -> {:ok, rows}
      {:error, error} -> {:error, describe_error(error)}
    end
  end

  @spec describe_error(Error.t()) :: String.t()
  defp describe_error(%Error{message: message}), do: message
end
