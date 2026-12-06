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
    counter_ref = :sys.get_state(InFlightCounter)

    assert 1 == :counters.get(counter_ref, 1)

    assert :ok = InFlightCounter.decrement()
  end
end
