defmodule StreamingGraph.Testing.PrivateGraph do
  @moduledoc false

  alias StreamingGraph.Graph.Supervisor, as: GraphSupervisor

  @doc "Returns a unique graph id with a fixed prefix."
  @spec unique_id(String.t()) :: String.t()
  def unique_id(prefix) when is_binary(prefix) do
    "#{prefix}-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"
  end

  @doc "Starts a private graph supervised by ExUnit for the current test."
  @spec start!(String.t()) :: :ok
  def start!(graph_id) when is_binary(graph_id) do
    _graph_supervisor_pid = ExUnit.Callbacks.start_supervised!({GraphSupervisor, graph_id})
    :ok
  end
end
