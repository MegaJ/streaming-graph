defmodule StreamingGraph.InFlightCounterTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("in-flight-counter-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "read, increment, and decrement track in-flight protocol messages" do
    assert 0 == InFlightCounter.read(@graph_id)

    assert :ok = InFlightCounter.increment(@graph_id)
    assert 1 == InFlightCounter.read(@graph_id)

    assert :ok = InFlightCounter.increment(@graph_id)
    assert 2 == InFlightCounter.read(@graph_id)

    assert :ok = InFlightCounter.decrement(@graph_id)
    assert 1 == InFlightCounter.read(@graph_id)

    assert :ok = InFlightCounter.decrement(@graph_id)
    assert 0 == InFlightCounter.read(@graph_id)
  end

  test "the counter is backed by an :atomics instance" do
    assert :ok = InFlightCounter.increment(@graph_id)
    counter_ref = InFlightCounter.counter_ref(@graph_id)

    assert 1 == :atomics.get(counter_ref, 1)

    assert :ok = InFlightCounter.decrement(@graph_id)
  end

  test "reset sets the addressed graph's count to zero" do
    assert :ok = InFlightCounter.increment(@graph_id)

    assert :ok = InFlightCounter.reset(@graph_id)

    assert 0 == InFlightCounter.read(@graph_id)
  end
end
