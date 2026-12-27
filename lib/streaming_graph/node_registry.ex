defmodule StreamingGraph.NodeRegistry do
  @moduledoc """
  Per-graph registry that maps each `node_id` to exactly one node process.

  One process per graph, named through `StreamingGraph.Graphs` with
  `{:via, Registry, {StreamingGraph.Graphs, {graph_id, :node_registry}}}`, so
  no dynamic atoms are needed and `graph_id` is any caller-supplied string.
  The process owns an unnamed `:public` ETS table keyed by `node_id` alone and
  registers its ref in `Graphs` under `{graph_id, :node_table}`.

  Node processes are named via `{:via, __MODULE__, {table, node_id}}`. The
  `:via` callbacks read that table directly in the caller, so resolving a
  node's pid takes one `Registry.lookup/2` in `Graphs` plus one
  `:ets.lookup/2` in the node table, with no GenServer hop on the hot path.
  Registration and crash cleanup go through this process so concurrent
  starters elect one winner and a killed node's stale entry is removed.
  """

  use GenServer

  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeState

  @typedoc "The ETS table ref of one graph's node registry."
  @type table :: :ets.tid()

  @typedoc "The `:via` name of one node in a graph's node registry."
  @type via_tuple :: {:via, __MODULE__, {table(), NodeState.node_id()}}

  @doc "Starts the node registry of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: GenServer.on_start()
  def start_link(graph_id, options \\ []) when is_binary(graph_id) do
    GenServer.start_link(
      __MODULE__,
      graph_id,
      Keyword.put(options, :name, Graphs.via_tuple(graph_id, :node_registry))
    )
  end

  @doc "Returns the `:via` name used to register and address a node in `table`."
  @spec via_tuple(table(), NodeState.node_id()) :: via_tuple()
  def via_tuple(table, node_id) when is_binary(node_id) do
    {:via, __MODULE__, {table, node_id}}
  end

  @doc "Returns the ids of all live node processes in `table`."
  @spec list_node_ids(table()) :: [NodeState.node_id()]
  def list_node_ids(table) do
    table
    |> :ets.tab2list()
    |> Enum.flat_map(fn
      {node_id, pid} ->
        if Process.alive?(pid), do: [node_id], else: []
    end)
  end

  # `:via` callbacks. `whereis_name/1` and `send/2` read the ETS table directly
  # in the caller; `register_name/2` goes through the owning process so that
  # concurrent starters are serialized and monitors are set up.

  @doc false
  @spec whereis_name({table(), NodeState.node_id()}) :: pid() | :undefined
  def whereis_name({table, node_id}) do
    case :ets.lookup(table, node_id) do
      [{^node_id, pid}] ->
        if Process.alive?(pid), do: pid, else: :undefined

      [] ->
        :undefined
    end
  end

  @doc false
  @spec register_name({table(), NodeState.node_id()}, pid()) :: :yes | :no
  def register_name({table, node_id}, pid) do
    table
    |> :ets.info(:owner)
    |> GenServer.call({:register_name, node_id, pid})
  end

  @doc false
  @spec unregister_name({table(), NodeState.node_id()}) :: :ok
  def unregister_name({table, node_id}) do
    case :ets.lookup(table, node_id) do
      [{^node_id, pid}] ->
        if pid == self(), do: :ets.delete_object(table, {node_id, pid}), else: :ok

      [] ->
        :ok
    end

    :ok
  end

  @doc false
  @spec send({table(), NodeState.node_id()}, term()) :: pid()
  def send(name, message) do
    case whereis_name(name) do
      :undefined -> :erlang.error(:badarg, [name, message])
      pid -> Kernel.send(pid, message)
    end
  end

  @impl GenServer
  def init(graph_id) do
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
    :ok = Graphs.register_component(graph_id, :node_table, table)
    {:ok, %{table: table, monitors: %{}}}
  end

  @impl GenServer
  def handle_call(
        {:register_name, node_id, pid},
        _from,
        %{table: table, monitors: monitors} = state
      ) do
    {answer, monitors} = claim_node(table, node_id, pid, monitors)
    {:reply, answer, %{state | monitors: monitors}}
  end

  @impl GenServer
  def handle_info(
        {:DOWN, ref, :process, pid, _reason},
        %{table: table, monitors: monitors} = state
      ) do
    case Map.pop(monitors, ref) do
      {nil, _monitors} ->
        {:noreply, state}

      {{node_id, ^pid}, remaining_monitors} ->
        :ets.delete_object(table, {node_id, pid})
        {:noreply, %{state | monitors: remaining_monitors}}
    end
  end

  defp claim_node(table, node_id, pid, monitors) do
    case whereis_name({table, node_id}) do
      ^pid ->
        {:yes, monitors}

      live_pid when is_pid(live_pid) ->
        {:no, monitors}

      :undefined ->
        :ets.match_delete(table, {node_id, :_})
        true = :ets.insert_new(table, {node_id, pid})
        ref = Process.monitor(pid)
        {:yes, Map.put(monitors, ref, {node_id, pid})}
    end
  end
end
