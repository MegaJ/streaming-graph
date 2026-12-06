defmodule StreamingGraph.Node do
  @moduledoc """
  GenServer that holds the in-memory state of one graph node.

  Single protocol messages arrive as casts from `StreamingGraph.NodeRouter`;
  read snapshots and direct write batches from the executor use calls. Direct
  writes take the call path; propagated/cascade messages stay casts. Node
  processes are temporary: a crash loses their state and lets tests fail
  loudly.
  """

  use GenServer

  require Logger

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeState
  alias StreamingGraph.Telemetry
  alias StreamingGraph.WriteOperations

  @doc "Starts a node registered under its canonical node id."
  @spec start_link(NodeState.node_id()) :: GenServer.on_start()
  def start_link(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    GenServer.start_link(__MODULE__, node_id, name: NodeRegistry.via_tuple(node_id))
  end

  @doc "Returns a temporary child specification for one node."
  @spec child_spec(NodeState.node_id()) :: map()
  def child_spec(node_id) do
    %{
      id: {__MODULE__, node_id},
      start: {__MODULE__, :start_link, [node_id]},
      restart: :temporary,
      type: :worker
    }
  end

  @impl true
  def init(node_id) do
    Telemetry.node_started(node_id)
    {:ok, %NodeState{node_id: node_id}}
  end

  @impl true
  def handle_call(:get_node_snapshot, _from, node_state), do: {:reply, node_state, node_state}

  @impl true
  def handle_call({:apply_write_operations, operations}, _from, node_state)
      when is_list(operations) do
    updated_node_state = Enum.reduce(operations, node_state, &apply_supported_operation/2)

    # The router counted this batch as in flight when it sent it.
    InFlightCounter.decrement()
    {:reply, :ok, updated_node_state}
  end

  @impl true
  def handle_cast(message, node_state) do
    updated_node_state = apply_supported_operation(message, node_state)

    # M2 operations emit no outgoing casts, so the in-flight message is fully
    # handled once the state update is complete.
    InFlightCounter.decrement()
    {:noreply, updated_node_state}
  end

  defp apply_supported_operation({:set_property, _property_key, _value} = operation, node_state),
    do: apply_operation(operation, node_state)

  defp apply_supported_operation({:add_label, _label} = operation, node_state),
    do: apply_operation(operation, node_state)

  defp apply_supported_operation({:add_half_edge, _half_edge} = operation, node_state),
    do: apply_operation(operation, node_state)

  defp apply_supported_operation(unsupported_message, node_state) do
    Logger.warning(
      "node #{NodeId.to_string(node_state.node_id)} ignored unsupported message: " <>
        inspect(unsupported_message, limit: 10, printable_limit: 200)
    )

    node_state
  end

  defp apply_operation(operation, node_state) do
    case WriteOperations.apply_write_operation(node_state, operation) do
      {:changed, updated_node_state} -> updated_node_state
      :unchanged -> node_state
    end
  end
end
