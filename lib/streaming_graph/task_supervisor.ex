defmodule StreamingGraph.TaskSupervisor do
  @moduledoc """
  Per-graph supervisor of standing-query delivery tasks
  (docs/ARCHITECTURE.md section 5).

  One graph's deliveries run under its own supervisor: stopping a graph takes
  its in-flight deliveries down with it, and concurrent graphs never share one
  task pool. The supervisor registers itself under `{graph_id, :task_supervisor}`
  in `StreamingGraph.Graphs` from its own `init/1`; delivery resolves it through
  `Graphs` on each use (section 5.2), so no dynamic atom names are needed.
  """

  use DynamicSupervisor

  alias StreamingGraph.Graphs

  @spec start_link(Graphs.graph_id()) :: DynamicSupervisor.on_start()
  def start_link(graph_id) do
    DynamicSupervisor.start_link(__MODULE__, graph_id)
  end

  @impl DynamicSupervisor
  def init(graph_id) do
    :ok = Graphs.register_component(graph_id, :task_supervisor, self())

    # `Task.Supervisor.start_child/2` sends a `:start_task` call whose handler
    # reads `{restart, shutdown}` from this process dictionary (set by
    # `Task.Supervisor.init/1` in the stock supervisor). Delivery tasks are
    # temporary: a crashed task is logged and its counter drained, never
    # restarted.
    Process.put(Task.Supervisor, {:temporary, :brutal_kill})

    DynamicSupervisor.init([])
  end
end
