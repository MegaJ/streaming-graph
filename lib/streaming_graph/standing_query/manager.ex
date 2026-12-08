defmodule StreamingGraph.StandingQuery.Manager do
  @moduledoc """
  Owns standing-query registration and receives root match notifications.

  Registration stores the compiled query in the registry and broadcasts it to
  every live node. Match delivery/output handling is wired up in later M4 slices.
  """

  use GenServer

  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Registry, as: StandingQueryRegistry

  @type register_result :: {:ok, StandingQuery.standing_query_id()} | {:error, term()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: __MODULE__)
  end

  @spec register(StandingQuery.t()) :: register_result()
  def register(%StandingQuery{} = standing_query) do
    GenServer.call(__MODULE__, {:register_standing_query, standing_query})
  end

  @impl GenServer
  def init(_options) do
    {:ok, %{match_callbacks: %{}}}
  end

  @impl GenServer
  def handle_call({:register_standing_query, %StandingQuery{} = standing_query}, _from, state) do
    :ok = StandingQueryRegistry.put(standing_query)
    :ok = broadcast_to_live_nodes({:register_standing_query, standing_query})
    {:reply, {:ok, standing_query.standing_query_id}, state}
  end

  @impl GenServer
  def handle_cast({:standing_query_matched, _standing_query_id, _root_node_id}, state) do
    # Match dispatch/output callbacks are wired in slice C.
    {:noreply, state}
  end

  @spec broadcast_to_live_nodes(term()) :: :ok
  defp broadcast_to_live_nodes(message) do
    NodeRegistry
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.each(fn node_id -> NodeRouter.send_to_node(node_id, message) end)

    :ok
  end
end
