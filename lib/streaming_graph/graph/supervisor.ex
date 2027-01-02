defmodule StreamingGraph.Graph.Supervisor do
  @moduledoc """
  Supervisor of one graph instance's per-graph components.

  Children, in start order:

      StreamingGraph.NodeRegistry             (:via-named GenServer owning one ETS node table)
      StreamingGraph.NodeSupervisor           (dynamic supervisor for the graph's nodes)
      StreamingGraph.TaskSupervisor           (per-graph dynamic supervisor for delivery tasks)
      StreamingGraph.StandingQuery.Registry   (unnamed public ETS table per graph)
      StreamingGraph.StandingQuery.Manager    (GenServer per graph)
      StreamingGraph.InFlightCounter          (:atomics ref per graph)

  Every child registers its live resource under `{graph_id, component}` in
  `StreamingGraph.Graphs` from its own `init/1`, so no dynamic atoms are needed
  and every component dies with the graph.

  The supervisor registers itself under `{graph_id, :graph_supervisor}` so
  `StreamingGraph.Graphs` can find it; a dying graph supervisor takes every
  per-graph component with it. A graph started through
  `StreamingGraph.Graphs.start_graph/1` is restarted by the application
  supervisor if it dies on its own and is stopped by `StreamingGraph.stop_graph/1`.
  A host can also place `{__MODULE__, graph_id}` in its own supervision tree;
  such a host-owned graph is stopped by its owning supervisor, and
  `StreamingGraph.stop_graph/1` returns `{:error, :not_managed}` for it.
  """

  use Supervisor

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeSupervisor
  alias StreamingGraph.StandingQuery.Manager, as: StandingQueryManager
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry
  alias StreamingGraph.TaskSupervisor

  @doc "Returns the child id this graph supervisor uses under the application supervisor."
  @spec child_id(Graphs.graph_id()) :: {__MODULE__, Graphs.graph_id()}
  def child_id(graph_id), do: {__MODULE__, graph_id}

  @doc "Returns the child specification for one graph instance."
  @spec child_spec(Graphs.graph_id()) :: Supervisor.child_spec()
  def child_spec(graph_id) do
    %{
      id: child_id(graph_id),
      start: {__MODULE__, :start_link, [graph_id]},
      type: :supervisor
    }
  end

  @doc "Starts the supervisor of the addressed graph instance."
  @spec start_link(Graphs.graph_id()) :: Supervisor.on_start()
  def start_link(graph_id) do
    Supervisor.start_link(__MODULE__, graph_id)
  end

  @impl Supervisor
  def init(graph_id) do
    :ok = Graphs.register_component(graph_id, :graph_supervisor, self())
    Supervisor.init(children(graph_id), strategy: :one_for_one)
  end

  defp children(graph_id) do
    [
      {NodeRegistry, graph_id},
      {NodeSupervisor, graph_id},
      {TaskSupervisor, graph_id},
      {StandingQueryRegistry, graph_id},
      {StandingQueryManager, graph_id},
      {InFlightCounter, graph_id}
    ]
  end
end
