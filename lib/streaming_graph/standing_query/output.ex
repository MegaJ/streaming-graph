# Standing-query outputs (docs/ARCHITECTURE.md section 11.2): per-match
# delivery outside the manager process. One task per match runs under the
# graph's task supervisor, covered by the graph's InFlightCounter so
# Testing.wait_for_quiescence/2 waits for delivery.

defmodule StreamingGraph.StandingQuery.Output do
  @moduledoc """
  One standing-query output destination, and the delivery of a match's rows.

  A registered standing query compiles one enrichment plan (see
  `StreamingGraph.StandingQuery.Enrichment`) and a list of outputs, each an
  egress point with a name and a destination. `deliver_match/4` starts one
  task per match under the graph's task supervisor
  (`StreamingGraph.Graphs` component `{graph_id, :task_supervisor}`). The task
  increments the graph's `InFlightCounter`, runs the enrichment plan once,
  fans every resulting row to every output's `{:callback, fun}` destination,
  and decrements the counter in an `after` block. Without an enrichment plan
  the match row itself is the only row. Enrichment errors and destination
  failures are logged with the standing-query and output names and never
  escape the task; a task crash (for example a graph shutting down
  mid-lookup) is contained by the graph's task supervisor and still drains
  the counter.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Enrichment

  require Logger

  @typedoc "A destination shape; `{:callback, fun}` is the only MVP destination."
  @type destination :: {:callback, (Executor.row() -> term())}

  @typedoc "One compiled standing-query output: a named egress point."
  @type t :: %__MODULE__{
          name: String.t(),
          destination: destination()
        }

  # Everything one match delivery needs, compiled once at registration.
  @typep compiled :: %{
           enrichment_plan: Plan.t() | nil,
           parameter_name: String.t(),
           outputs: [t()]
         }

  # Everything one delivery task needs.
  @typep delivery :: %{
           graph_id: Graphs.graph_id(),
           standing_query_id: StandingQuery.standing_query_id(),
           compiled: compiled(),
           match: StreamingGraph.StandingQuery.Manager.match()
         }

  defstruct [:name, :destination]

  @doc """
  Delivers one standing-query match to every output and returns immediately
  after scheduling the delivery task.

  The task is counted in the graph's `InFlightCounter` before it starts, so
  `StreamingGraph.Testing.wait_for_quiescence/2` covers the whole delivery.
  """
  @spec deliver_match(
          Graphs.graph_id(),
          StandingQuery.standing_query_id(),
          compiled(),
          StreamingGraph.StandingQuery.Manager.match()
        ) :: :ok
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def deliver_match(graph_id, standing_query_id, compiled, match)
      when is_binary(graph_id) and is_binary(standing_query_id) and is_map(compiled) and
             is_map(match) do
    :ok =
      start_delivery_task(%{
        graph_id: graph_id,
        standing_query_id: standing_query_id,
        compiled: compiled,
        match: match
      })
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
             deliver_rows(delivery)
           after
             InFlightCounter.decrement(graph_id)
           end
         end) do
      {:ok, _task_pid} ->
        :ok

      {:error, reason} ->
        :ok = InFlightCounter.decrement(graph_id)

        log_failure(
          failure_prefix(delivery.standing_query_id, nil),
          "task could not start",
          inspect(reason)
        )

        :ok
    end
  end

  # Runs the enrichment plan once (if any) and hands its rows to every output
  # destination. Without an enrichment plan the match row is the only row.
  @spec deliver_rows(delivery()) :: :ok
  defp deliver_rows(%{
         compiled: %{enrichment_plan: nil, outputs: outputs},
         standing_query_id: standing_query_id,
         match: match
       }) do
    Enum.each(outputs, &invoke_destination(standing_query_id, &1, match))
  end

  defp deliver_rows(%{
         graph_id: graph_id,
         standing_query_id: standing_query_id,
         compiled: %{enrichment_plan: plan, parameter_name: parameter_name, outputs: outputs},
         match: match
       }) do
    case Enrichment.run(graph_id, plan, %{parameter_name => match}) do
      {:ok, rows} ->
        Enum.each(outputs, fn output ->
          Enum.each(rows, &invoke_destination(standing_query_id, output, &1))
        end)

      {:error, reason} ->
        log_failure(failure_prefix(standing_query_id, nil), "enrichment failed", reason)
        :ok
    end
  end

  @spec invoke_destination(String.t(), t(), Executor.row()) :: :ok
  defp invoke_destination(standing_query_id, output, row) do
    {:callback, callback} = output.destination
    _callback_result = callback.(row)
    :ok
  rescue
    exception ->
      log_failure(
        failure_prefix(standing_query_id, output.name),
        "destination callback failed",
        Exception.message(exception)
      )

      :ok
  catch
    kind, reason ->
      log_failure(
        failure_prefix(standing_query_id, output.name),
        "destination callback failed",
        "#{kind}: #{inspect(reason)}"
      )

      :ok
  end

  # The output name is nil where there is no single output to name: the
  # enrichment runs once for the whole match, before any output is involved.
  @spec failure_prefix(String.t(), String.t() | nil) :: String.t()
  defp failure_prefix(standing_query_id, output_name) do
    "standing query #{inspect(standing_query_id)} " <> output_part(output_name)
  end

  defp output_part(nil), do: ""
  defp output_part(name), do: "output #{inspect(name)}: "

  @spec log_failure(String.t(), String.t(), String.t()) :: :ok
  defp log_failure(prefix, action, description) do
    Logger.warning("#{prefix}#{action}: #{description}")
    :ok
  end
end
