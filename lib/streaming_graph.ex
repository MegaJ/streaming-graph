defmodule StreamingGraph do
  @moduledoc """
  Multiple independent graph instances in one BEAM application.

  Each graph instance is a set of per-graph components (node supervisor,
  standing-query registry and manager, in-flight counter) whose resources are
  resolved through `StreamingGraph.Graphs`. The application starts one default
  graph at boot; its id is `default_graph_id/0`.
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
end
