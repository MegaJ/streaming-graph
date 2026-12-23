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

  describe "one counter per graph" do
    setup do
      graph_a_id = "in-flight-isolation-a-#{unique_integer()}"
      graph_b_id = "in-flight-isolation-b-#{unique_integer()}"

      assert {:ok, _graph_supervisor_pid} = StreamingGraph.start_graph(graph_a_id)
      assert {:ok, _graph_supervisor_pid} = StreamingGraph.start_graph(graph_b_id)

      on_exit(fn ->
        StreamingGraph.stop_graph(graph_a_id)
        StreamingGraph.stop_graph(graph_b_id)
      end)

      %{graph_a_id: graph_a_id, graph_b_id: graph_b_id}
    end

    test "work in one graph never changes another graph's count", %{
      graph_a_id: graph_a_id,
      graph_b_id: graph_b_id
    } do
      assert 0 == InFlightCounter.read(graph_a_id)
      assert 0 == InFlightCounter.read(graph_b_id)

      assert :ok = InFlightCounter.increment(graph_a_id)
      assert 1 == InFlightCounter.read(graph_a_id)
      assert 0 == InFlightCounter.read(graph_b_id)

      assert :ok = InFlightCounter.increment(graph_b_id)
      assert 1 == InFlightCounter.read(graph_b_id)
      assert 1 == InFlightCounter.read(graph_a_id)

      assert :ok = InFlightCounter.decrement(graph_b_id)
      assert 0 == InFlightCounter.read(graph_b_id)
      assert 1 == InFlightCounter.read(graph_a_id)

      assert :ok = InFlightCounter.decrement(graph_a_id)
      assert 0 == InFlightCounter.read(graph_a_id)
    end

    test "each graph counts through its own :counters ref", %{
      graph_a_id: graph_a_id,
      graph_b_id: graph_b_id
    } do
      assert :ok = InFlightCounter.increment(graph_a_id)

      refute InFlightCounter.counter_ref(graph_a_id) == InFlightCounter.counter_ref(graph_b_id)

      assert 0 == :counters.get(InFlightCounter.counter_ref(graph_b_id), 1)

      assert :ok = InFlightCounter.decrement(graph_a_id)
    end

    test "stopping one graph leaves the other graphs' counters intact", %{
      graph_a_id: graph_a_id,
      graph_b_id: graph_b_id
    } do
      assert :ok = InFlightCounter.increment(graph_a_id)
      assert :ok = InFlightCounter.increment(graph_b_id)

      assert :ok = StreamingGraph.stop_graph(graph_a_id)

      assert_raise ArgumentError, ~r/graph "#{graph_a_id}" is not running/, fn ->
        InFlightCounter.read(graph_a_id)
      end

      assert 1 == InFlightCounter.read(graph_b_id)

      assert :ok = InFlightCounter.increment(graph_b_id)
      assert 2 == InFlightCounter.read(graph_b_id)
      assert :ok = InFlightCounter.decrement(graph_b_id)
      assert :ok = InFlightCounter.decrement(graph_b_id)
      assert 0 == InFlightCounter.read(graph_b_id)
    end
  end

  defp unique_integer, do: System.unique_integer([:positive])
end
