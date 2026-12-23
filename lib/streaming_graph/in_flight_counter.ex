defmodule StreamingGraph.InFlightCounter do
  @moduledoc """
  Counts, per graph, the protocol messages that have been sent but not yet
  handled.

  The count lets `StreamingGraph.Testing.wait_for_quiescence/2` wait until all
  casts of one graph have been processed. Each graph owns a `:counters` ref
  held by its per-graph counter process under
  `StreamingGraph.Graph.Supervisor`; the ref is resolved through the graph's
  `StreamingGraph.Graph.Context` on each use, so no caller caches it
  long-term.

  Temporary: this counter is only a closed-batch test synchronization aid. It
  is not a snapshot barrier and is not valid under continuous streaming, where
  it may never reach zero. Plan to replace/reimplement with batch/watermark-
  scoped completion tracking; see https://github.com/MegaJ/streaming-graph/issues/14.
  """

  use GenServer

  alias StreamingGraph.Graphs

  @counter_index 1

  @typedoc "The `:counters` ref one graph's in-flight count is stored in."
  @type counters_ref :: :counters.counters_ref()

  @doc "Starts the counter process of the addressed graph."
  @spec start_link(Graphs.graph_id(), keyword()) :: GenServer.on_start()
  def start_link(graph_id, options \\ []) do
    GenServer.start_link(__MODULE__, graph_id, options)
  end

  @doc """
  Returns the `:counters` ref of the addressed graph, raising when the graph
  is not running.
  """
  @spec counter_ref(Graphs.graph_id()) :: counters_ref()
  def counter_ref(graph_id), do: Graphs.fetch_context(graph_id).in_flight_counter

  @doc "Returns how many protocol messages of the addressed graph are still in flight."
  @spec read(Graphs.graph_id()) :: integer()
  def read(graph_id) when is_binary(graph_id) do
    :counters.get(counter_ref(graph_id), @counter_index)
  end

  @doc "Records one protocol message of the addressed graph as sent."
  @spec increment(Graphs.graph_id()) :: :ok
  def increment(graph_id) when is_binary(graph_id) do
    :counters.add(counter_ref(graph_id), @counter_index, 1)
    :ok
  end

  @doc "Records one protocol message of the addressed graph as handled."
  @spec decrement(Graphs.graph_id()) :: :ok
  def decrement(graph_id) when is_binary(graph_id) do
    :counters.sub(counter_ref(graph_id), @counter_index, 1)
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

  @doc """
  Sets the addressed graph's in-flight count to zero.

  Test-support only: suites that terminate live node processes discard those
  nodes' unprocessed casts, which would otherwise leave the count stuck above
  zero and break later quiescence waits. Never call this while real protocol
  work of the graph is still in flight.
  """
  @spec reset(Graphs.graph_id()) :: :ok
  def reset(graph_id) when is_binary(graph_id) do
    :counters.put(counter_ref(graph_id), @counter_index, 0)
    :ok
  end

  @doc "Transitional shim: resets the default graph's in-flight count."
  @spec reset() :: :ok
  def reset, do: reset(StreamingGraph.default_graph_id())

  @impl GenServer
  def init(graph_id) do
    counters_ref = :counters.new(1, [:write_concurrency])
    :ok = Graphs.register_component(graph_id, :in_flight_counter, counters_ref)
    {:ok, counters_ref}
  end
end
