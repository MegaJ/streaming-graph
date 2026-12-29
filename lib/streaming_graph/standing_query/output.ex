# Standing-query outputs (docs/ARCHITECTURE.md section 11.2): per-match
# enrichment and delivery outside the manager process. Each output runs one
# task under StreamingGraph.TaskSupervisor, covered by the graph's
# InFlightCounter so Testing.wait_for_quiescence/2 waits for delivery.

defmodule StreamingGraph.StandingQuery.Output do
  @moduledoc """
  One standing-query output: an optional enrichment plan plus the destination
  that receives its rows.

  `deliver_match/4` starts one task per output under
  `StreamingGraph.TaskSupervisor`. The task increments the graph's
  `InFlightCounter`, runs the enrichment plan with the match bound to
  `parameter_name` (default `"that"`), invokes the `{:callback, fun}`
  destination with every resulting row, and decrements the counter in an
  `after` block. Without an enrichment plan the match row itself is delivered.
  Errors in enrichment or in the destination callback are logged with the
  standing-query and output names and never escape the task.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.StandingQuery

  require Logger

  @default_parameter_name "that"

  @typedoc "A destination shape; `{:callback, fun}` is the only MVP destination."
  @type destination :: {:callback, (Executor.row() -> term())}

  @typedoc "One compiled standing-query output."
  @type t :: %__MODULE__{
          name: String.t() | nil,
          parameter_name: String.t(),
          destination: destination(),
          enrichment_plan: Plan.t() | nil
        }

  defstruct [:name, :destination, :enrichment_plan, parameter_name: @default_parameter_name]

  @doc """
  Delivers one standing-query match to every output, one task per output, and
  returns immediately after scheduling them.

  Every task is counted in the graph's `InFlightCounter` before it starts, so
  `StreamingGraph.Testing.wait_for_quiescence/2` covers the whole delivery.
  """
  @spec deliver_match(
          Graphs.graph_id(),
          StandingQuery.standing_query_id(),
          [t()],
          StreamingGraph.StandingQuery.Manager.match()
        ) :: :ok
  def deliver_match(graph_id, standing_query_id, outputs, match)
      when is_binary(graph_id) and is_binary(standing_query_id) and is_list(outputs) and
             is_map(match) do
    Enum.each(outputs, &start_delivery_task(graph_id, standing_query_id, &1, match))
  end

  # Increments the counter before scheduling the task so the match's own
  # counter decrement in the manager can never race the task's increment and
  # let quiescence read zero before delivery starts. The task decrements it in
  # its `after` block no matter how the delivery ends.
  @spec start_delivery_task(
          Graphs.graph_id(),
          StandingQuery.standing_query_id(),
          t(),
          StreamingGraph.StandingQuery.Manager.match()
        ) :: :ok
  defp start_delivery_task(graph_id, standing_query_id, output, match) do
    :ok = InFlightCounter.increment(graph_id)

    case Task.Supervisor.start_child(StreamingGraph.TaskSupervisor, fn ->
           try do
             deliver_output(graph_id, standing_query_id, output, match)
           after
             InFlightCounter.decrement(graph_id)
           end
         end) do
      {:ok, _task_pid} ->
        :ok

      {:error, reason} ->
        :ok = InFlightCounter.decrement(graph_id)
        log_output_failure(standing_query_id, output, "task could not start", inspect(reason))
        :ok
    end
  end

  # Runs one output's enrichment (if any) and hands its rows to the
  # destination. Without an enrichment plan the match row is the only row.
  @spec deliver_output(
          Graphs.graph_id(),
          StandingQuery.standing_query_id(),
          t(),
          StreamingGraph.StandingQuery.Manager.match()
        ) :: :ok
  defp deliver_output(graph_id, standing_query_id, output, match) do
    case run_enrichment(graph_id, standing_query_id, output, match) do
      {:ok, rows} ->
        Enum.each(rows, &invoke_destination(standing_query_id, output, &1))

      {:error, reason} ->
        log_output_failure(standing_query_id, output, "enrichment failed", reason)
    end
  end

  @spec run_enrichment(
          Graphs.graph_id(),
          StandingQuery.standing_query_id(),
          t(),
          StreamingGraph.StandingQuery.Manager.match()
        ) :: {:ok, [Executor.row()]} | {:error, String.t()}
  defp run_enrichment(_graph_id, _standing_query_id, %__MODULE__{enrichment_plan: nil}, match),
    do: {:ok, [match]}

  defp run_enrichment(
         graph_id,
         standing_query_id,
         %__MODULE__{enrichment_plan: plan, parameter_name: parameter_name},
         match
       ) do
    case Executor.run(graph_id, plan, %{parameter_name => match}) do
      {:ok, rows} -> {:ok, rows}
      {:error, error} -> {:error, describe_error(error)}
    end
  rescue
    exception ->
      {:error, Exception.message(exception)}
  catch
    kind, reason ->
      {:error, "#{kind}: #{inspect(reason)} standing query #{standing_query_id}"}
  end

  @spec invoke_destination(StandingQuery.standing_query_id(), t(), Executor.row()) :: :ok
  defp invoke_destination(standing_query_id, output, row) do
    {:callback, callback} = output.destination
    _callback_result = callback.(row)
    :ok
  rescue
    exception ->
      log_output_failure(
        standing_query_id,
        output,
        "destination callback failed",
        Exception.message(exception)
      )

      :ok
  catch
    kind, reason ->
      log_output_failure(
        standing_query_id,
        output,
        "destination callback failed",
        "#{kind}: #{inspect(reason)}"
      )

      :ok
  end

  @spec log_output_failure(
          StandingQuery.standing_query_id(),
          t(),
          String.t(),
          String.t()
        ) :: :ok
  defp log_output_failure(standing_query_id, output, action, description) do
    Logger.warning(
      "standing query #{inspect(standing_query_id)} output #{inspect(output.name)}: " <>
        "#{action}: #{description}"
    )

    :ok
  end

  @spec describe_error(term()) :: String.t()
  defp describe_error(%{message: message}) when is_binary(message), do: message
  defp describe_error(reason), do: inspect(reason)
end
