defmodule StreamingGraph.InFlightCounter do
  @moduledoc """
  Counts, per graph, the protocol messages that have been sent but not yet
  handled.

  The count lets `StreamingGraph.Testing.wait_for_quiescence/1` wait until all
  casts have been processed. Each graph owns an `:atomics` ref
  held by its per-graph counter process; the ref is resolved through
  `StreamingGraph.Graphs.fetch_component/2` on each use, so no caller caches it
  long-term.

  A single sequentially consistent atomic word is required here: increments
  happen before sending a message and decrements after handling it (and
  dispatching its children), so a read of zero is a valid quiescence point only
  when readers cannot see a decrement without its causally prior increment.
  `:counters` with `[:write_concurrency]` shards writes across schedulers and
  allows such inconsistent reads; `:atomics` avoids that.

  Temporary: this counter is only a closed-batch test synchronization aid. It
  is not a snapshot barrier and is not valid under continuous streaming, where
  it may never reach zero. Plan to replace/reimplement with batch/watermark-
  scoped completion tracking; see https://github.com/MegaJ/streaming-graph/issues/14.
  """

  use GenServer

  alias StreamingGraph.Graphs

  @counter_index 1

  @typedoc "The `:atomics` ref one graph's in-flight count is stored in."
  @type atomics_ref :: :atomics.atomics_ref()

  @doc "Starts the counter process of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: GenServer.on_start()
  def start_link(graph_id, options \\ []) do
    GenServer.start_link(__MODULE__, graph_id, options)
  end

  @doc """
  Returns the `:atomics` ref of the addressed graph, raising when the graph
  is not running.
  """
  @spec counter_ref(Graphs.graph_id()) :: atomics_ref()
  def counter_ref(graph_id), do: Graphs.fetch_component(graph_id, :in_flight_counter)

  @doc "Returns how many protocol messages of the addressed graph are still in flight."
  @spec read(Graphs.graph_id()) :: integer()
  def read(graph_id) when is_binary(graph_id) do
    :atomics.get(counter_ref(graph_id), @counter_index)
  end

  @doc "Records one protocol message of the addressed graph as sent."
  @spec increment(Graphs.graph_id()) :: :ok
  def increment(graph_id) when is_binary(graph_id) do
    :atomics.add(counter_ref(graph_id), @counter_index, 1)
    :ok
  end

  @doc "Records one protocol message of the addressed graph as handled."
  @spec decrement(Graphs.graph_id()) :: :ok
  def decrement(graph_id) when is_binary(graph_id) do
    :atomics.sub(counter_ref(graph_id), @counter_index, 1)
    :ok
  end

  @doc """
  Sets the addressed graph's in-flight count to zero.

  Test-support only: suites that terminate live node processes discard those
  nodes' unprocessed casts, which would otherwise leave the count stuck above
  zero and break later quiescence waits. Never call this while real protocol
  work of the graph is still in flight.
  """
  @spec reset(Graphs.graph_id()) :: :ok
  def reset(graph_id) when is_binary(graph_id) do
    :atomics.put(counter_ref(graph_id), @counter_index, 0)
    :ok
  end

  @doc "Transitional shim: reads the default graph's in-flight count."
  @spec read() :: integer()
  def read, do: read(StreamingGraph.default_graph_id())

  @doc "Transitional shim: records one message as sent in the default graph."
  @spec increment() :: :ok
  def increment, do: increment(StreamingGraph.default_graph_id())

  @doc "Transitional shim: records one message as handled in the default graph."
  @spec decrement() :: :ok
  def decrement, do: decrement(StreamingGraph.default_graph_id())

  @doc "Transitional shim: resets the default graph's in-flight count."
  @spec reset() :: :ok
  def reset, do: reset(StreamingGraph.default_graph_id())

  @impl GenServer
  def init(graph_id) do
    atomics_ref = :atomics.new(1, [])
    :ok = Graphs.register_component(graph_id, :in_flight_counter, atomics_ref)
    {:ok, atomics_ref}
  end
end
