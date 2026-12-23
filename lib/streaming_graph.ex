defmodule StreamingGraph do
  @moduledoc """
  Multiple independent graph instances in one BEAM application.

  One graph instance is a set of per-graph components (node supervisor,
  standing-query registry and manager, in-flight counter) supervised under a
  `StreamingGraph.Graph.Supervisor`, started dynamically through
  `start_graph/1` and stopped through `stop_graph/1`. Nodes, standing queries,
  and in-flight counts are scoped per graph, so two graphs can hold the same
  node id independently. The application starts one default graph at boot; its
  id is `default_graph_id/0`.
  """

  alias StreamingGraph.Graphs

  @default_graph_id "default"

  @doc """
  Returns the graph id of the graph the application starts at boot.

  ## Examples

      iex> StreamingGraph.default_graph_id()
      "default"

  """
  @spec default_graph_id() :: Graphs.graph_id()
  def default_graph_id, do: @default_graph_id

  @doc """
  Starts a graph instance under the application supervisor.

  Returns `{:ok, graph_supervisor_pid}` once every per-graph component is up,
  or `{:error, {:already_started, graph_supervisor_pid}}` when a graph with
  the same id is already running.
  """
  @spec start_graph(Graphs.graph_id()) :: {:ok, pid()} | {:error, {:already_started, pid()}}
  def start_graph(graph_id), do: Graphs.start_graph(graph_id)

  @doc """
  Stops a graph instance.

  Terminates the graph supervisor, which kills every per-graph component with
  it: node processes, the standing-query ETS table, and the in-flight counter.
  Returns `{:error, :not_running}` for an unknown graph id.
  """
  @spec stop_graph(Graphs.graph_id()) :: :ok | {:error, :not_running}
  def stop_graph(graph_id), do: Graphs.stop_graph(graph_id)
end
