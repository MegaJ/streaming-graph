# Standing-query outputs (docs/ARCHITECTURE.md section 11.2): per-match
# enrichment and delivery outside the manager process. Each output runs one
# task under the graph's task supervisor, covered by the graph's
# InFlightCounter so Testing.wait_for_quiescence/2 waits for delivery.

defmodule StreamingGraph.StandingQuery.Output do
  @moduledoc """
  One standing-query output: an optional enrichment plan plus the destination
  that receives its rows.

  `deliver_match/4` starts one task per output under the graph's task
  supervisor (`StreamingGraph.Graphs` component `{graph_id, :task_supervisor}`).
  The task increments the graph's `InFlightCounter`, runs the enrichment plan
  with the match bound to `parameter_name` (default `"that"`), invokes the
  `{:callback, fun}` destination with every resulting row, and decrements the
  counter in an `after` block. Without an enrichment plan the match row itself
  is delivered. Evaluation errors in the enrichment plan and failures in the
  destination callback are logged with the standing-query and output names and
  never escape the task; a task crash (for example a graph shutting down
  mid-lookup) is contained by the graph's task supervisor and still drains
  the counter.
  """

  alias StreamingGraph.Cypher.Error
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

  # Everything one output delivery needs.
  @typep delivery :: %{
           graph_id: Graphs.graph_id(),
           standing_query_id: StandingQuery.standing_query_id(),
           output: t(),
           match: StreamingGraph.StandingQuery.Manager.match()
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
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def deliver_match(graph_id, standing_query_id, outputs, match)
      when is_binary(graph_id) and is_binary(standing_query_id) and is_list(outputs) and
             is_map(match) do
    Enum.each(outputs, fn output ->
      :ok =
        start_delivery_task(%{
          graph_id: graph_id,
          standing_query_id: standing_query_id,
          output: output,
          match: match
        })
    end)
  end

  # Increments the counter before scheduling the task so the match's own
  # counter decrement in the manager can never race the task's increment and
  # let quiescence read zero before delivery starts. The task decrements it in
  # its `after` block no matter how the delivery ends. The task runs under the
  # graph's own task supervisor, resolved per use through `Graphs` (section 5).
  @spec start_delivery_task(delivery()) :: :ok
  defp start_delivery_task(delivery) do
    graph_id = delivery.graph_id
    :ok = InFlightCounter.increment(graph_id)
    task_supervisor = Graphs.fetch_component(graph_id, :task_supervisor)

    case Task.Supervisor.start_child(task_supervisor, fn ->
           try do
             deliver_output(delivery)
           after
             InFlightCounter.decrement(graph_id)
           end
         end) do
      {:ok, _task_pid} ->
        :ok

      {:error, reason} ->
        :ok = InFlightCounter.decrement(graph_id)
        log_output_failure(delivery, "task could not start", inspect(reason))
        :ok
    end
  end

  # Runs one output's enrichment (if any) and hands its rows to the
  # destination. Without an enrichment plan the match row is the only row.
  @spec deliver_output(delivery()) :: :ok
  defp deliver_output(delivery) do
    case run_enrichment(delivery) do
      {:ok, rows} ->
        Enum.each(rows, &invoke_destination(delivery, &1))

      {:error, reason} ->
        log_output_failure(delivery, "enrichment failed", reason)
    end
  end

  @spec run_enrichment(delivery()) :: {:ok, [Executor.row()]} | {:error, String.t()}
  defp run_enrichment(%{output: %__MODULE__{enrichment_plan: nil}, match: match}),
    do: {:ok, [match]}

  defp run_enrichment(%{
         graph_id: graph_id,
         output: %__MODULE__{enrichment_plan: plan, parameter_name: parameter_name},
         match: match
       }) do
    # Executor.run returns evaluation errors as values, so every enrichment
    # failure reaches the log below. An unexpected raise (for example a graph
    # shutting down mid-lookup) ends this delivery task; TaskSupervisor
    # contains the crash and the `after` block in start_delivery_task still
    # drains the counter.
    case Executor.run(graph_id, plan, %{parameter_name => match}) do
      {:ok, rows} -> {:ok, rows}
      {:error, error} -> {:error, describe_error(error)}
    end
  end

  @spec invoke_destination(delivery(), Executor.row()) :: :ok
  defp invoke_destination(delivery, row) do
    {:callback, callback} = delivery.output.destination
    _callback_result = callback.(row)
    :ok
  rescue
    exception ->
      log_output_failure(delivery, "destination callback failed", Exception.message(exception))
      :ok
  catch
    kind, reason ->
      log_output_failure(delivery, "destination callback failed", "#{kind}: #{inspect(reason)}")
      :ok
  end

  @spec log_output_failure(delivery(), String.t(), String.t()) :: :ok
  defp log_output_failure(delivery, action, description) do
    Logger.warning(
      "standing query #{inspect(delivery.standing_query_id)} " <>
        "output #{inspect(delivery.output.name)}: #{action}: #{description}"
    )

    :ok
  end

  @spec describe_error(Error.t()) :: String.t()
  defp describe_error(%Error{message: message}), do: message
end
