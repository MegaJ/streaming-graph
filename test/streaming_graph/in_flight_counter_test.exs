defmodule StreamingGraph.InFlightCounterTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.InFlightCounter

  test "read, increment, and decrement track in-flight protocol messages" do
    assert 0 == InFlightCounter.read()

    assert :ok = InFlightCounter.increment()
    assert 1 == InFlightCounter.read()

    assert :ok = InFlightCounter.increment()
    assert 2 == InFlightCounter.read()

    assert :ok = InFlightCounter.decrement()
    assert 1 == InFlightCounter.read()

    assert :ok = InFlightCounter.decrement()
    assert 0 == InFlightCounter.read()
  end

  test "the counter is backed by a :counters instance" do
    assert :ok = InFlightCounter.increment()
    counter_ref = InFlightCounter.counter_ref(StreamingGraph.default_graph_id())

    assert 1 == :counters.get(counter_ref, 1)

    assert :ok = InFlightCounter.decrement()
  end

  test "the transitional shim resets the default graph's count" do
    assert :ok = InFlightCounter.increment()

    assert :ok = InFlightCounter.reset()

    assert 0 == InFlightCounter.read()
  end
end
