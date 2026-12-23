defmodule StreamingGraph.InFlightCounter do
  @moduledoc """
  Counts protocol messages that have been sent but not yet handled.

  The count lets `StreamingGraph.Testing.wait_for_quiescence/1` wait until all
  casts have been processed. The counter itself is an Erlang `:counters` ref
  owned by this supervised process.

  Temporary: this global counter is only a closed-batch test synchronization aid.
  It is not a snapshot barrier and is not valid under continuous streaming, where
  it may never reach zero. Plan to replace/reimplement with batch/watermark-scoped
  completion tracking; see https://github.com/MegaJ/streaming-graph/issues/14.
  """

  use GenServer

  alias StreamingGraph.Graphs

  @counter_index 1

  @typedoc "The `:counters` ref one graph's in-flight count is stored in."
  @type counters_ref :: :counters.counters_ref()

  @doc "Starts the counter under the name of this module."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put(options, :name, __MODULE__))
  end

  @doc "Returns the number of protocol messages still in flight."
  @spec read() :: integer()
  def read, do: GenServer.call(__MODULE__, :read)

  @doc "Records one protocol message as sent."
  @spec increment() :: :ok
  def increment, do: GenServer.call(__MODULE__, :increment)

  @doc "Records one protocol message as handled."
  @spec decrement() :: :ok
  def decrement, do: GenServer.call(__MODULE__, :decrement)

  @doc """
  Sets the in-flight count to zero.

  Test-support only: suites that terminate live node processes discard those
  nodes' unprocessed casts, which would otherwise leave the count stuck above
  zero and break later quiescence waits. Never call this while real protocol
  work is still in flight.
  """
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl GenServer
  def init(:ok) do
    counters_ref = :counters.new(1, [:write_concurrency])

    :ok =
      Graphs.register_component(
        StreamingGraph.default_graph_id(),
        :in_flight_counter,
        counters_ref
      )

    {:ok, counters_ref}
  end

  @impl GenServer
  def handle_call(:read, _from, counter_ref) do
    {:reply, :counters.get(counter_ref, @counter_index), counter_ref}
  end

  @impl GenServer
  def handle_call(:increment, _from, counter_ref) do
    :counters.add(counter_ref, @counter_index, 1)
    {:reply, :ok, counter_ref}
  end

  @impl GenServer
  def handle_call(:decrement, _from, counter_ref) do
    :counters.sub(counter_ref, @counter_index, 1)
    {:reply, :ok, counter_ref}
  end

  @impl GenServer
  def handle_call(:reset, _from, counter_ref) do
    :counters.put(counter_ref, @counter_index, 0)
    {:reply, :ok, counter_ref}
  end
end
