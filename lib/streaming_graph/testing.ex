defmodule StreamingGraph.Testing do
  @moduledoc """
  Helpers for tests that need to wait for asynchronous graph work or isolate a
  graph between suites.

  Every helper takes the graph id it operates on. The zero-arity and
  timeout-only functions are transitional shims that operate on the default
  graph (`StreamingGraph.default_graph_id/0`); they keep the current suite
  green until suites move to private instances.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry

  @default_timeout_in_milliseconds 5_000
  @poll_interval_in_milliseconds 5

  @doc """
  Waits until no protocol messages of the addressed graph are in flight, or
  raises on timeout.

  Addressed by graph id; the timeout-only clauses are transitional shims for
  the default graph (`StreamingGraph.default_graph_id/0`).
  """
  @spec wait_for_quiescence(Graphs.graph_id(), non_neg_integer()) :: :ok
  def wait_for_quiescence(graph_id, timeout_in_milliseconds) when is_binary(graph_id) do
    deadline = System.monotonic_time(:millisecond) + timeout_in_milliseconds

    wait_for_quiescence_loop(graph_id, deadline, timeout_in_milliseconds)
  end

  @spec wait_for_quiescence(Graphs.graph_id()) :: :ok
  def wait_for_quiescence(graph_id) when is_binary(graph_id) do
    wait_for_quiescence(graph_id, @default_timeout_in_milliseconds)
  end

  @doc "Transitional shim: waits for quiescence of the default graph."
  @spec wait_for_quiescence(non_neg_integer()) :: :ok
  def wait_for_quiescence(timeout_in_milliseconds) when is_integer(timeout_in_milliseconds) do
    wait_for_quiescence(StreamingGraph.default_graph_id(), timeout_in_milliseconds)
  end

  @doc "Transitional shim: waits for quiescence of the default graph with the default timeout."
  @spec wait_for_quiescence() :: :ok
  def wait_for_quiescence do
    wait_for_quiescence(StreamingGraph.default_graph_id(), @default_timeout_in_milliseconds)
  end

  # Polls the addressed graph's in-flight counter until it reads zero.
  @spec wait_for_quiescence_loop(Graphs.graph_id(), integer(), non_neg_integer()) :: :ok
  defp wait_for_quiescence_loop(graph_id, deadline, timeout_in_milliseconds) do
    in_flight_count = InFlightCounter.read(graph_id)

    cond do
      in_flight_count <= 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise RuntimeError,
              "timed out after #{timeout_in_milliseconds} ms waiting for quiescence: " <>
                "#{in_flight_count} protocol message(s) still in flight"

      true ->
        Process.sleep(@poll_interval_in_milliseconds)
        wait_for_quiescence_loop(graph_id, deadline, timeout_in_milliseconds)
    end
  end

  @doc """
  Terminates every live node process of the addressed graph and waits until
  that graph's node registry is empty.

  Addressed by graph id; the timeout-only clauses are transitional shims for
  the default graph (`StreamingGraph.default_graph_id/0`).

  Node processes live in the graph-scoped `NodeRegistry` keys for the whole
  test run, and `Manager.register/3` broadcasts every new standing query to all
  live nodes of its graph. A node left behind by an earlier suite re-emits a
  match under a later suite's query id whenever the query shapes align, because
  per-node dedup state is keyed by `SubpatternReference`, which includes the
  standing query id. Suites that start node processes or register standing
  queries call this in setup and on_exit so each suite starts from an empty
  graph.
  """
  @spec clear_live_nodes(Graphs.graph_id(), non_neg_integer()) :: :ok
  def clear_live_nodes(graph_id, timeout_in_milliseconds) when is_binary(graph_id) do
    deadline = System.monotonic_time(:millisecond) + timeout_in_milliseconds

    clear_live_nodes_loop(graph_id, deadline, timeout_in_milliseconds)
  end

  @spec clear_live_nodes(Graphs.graph_id()) :: :ok
  def clear_live_nodes(graph_id) when is_binary(graph_id) do
    clear_live_nodes(graph_id, @default_timeout_in_milliseconds)
  end

  @doc "Transitional shim: clears the live nodes of the default graph."
  @spec clear_live_nodes(non_neg_integer()) :: :ok
  def clear_live_nodes(timeout_in_milliseconds) when is_integer(timeout_in_milliseconds) do
    clear_live_nodes(StreamingGraph.default_graph_id(), timeout_in_milliseconds)
  end

  @doc "Transitional shim: clears the live nodes of the default graph with the default timeout."
  @spec clear_live_nodes() :: :ok
  def clear_live_nodes do
    clear_live_nodes(StreamingGraph.default_graph_id(), @default_timeout_in_milliseconds)
  end

  # Terminates and re-checks until the addressed graph's registry stays empty.
  @spec clear_live_nodes_loop(Graphs.graph_id(), integer(), non_neg_integer()) :: :ok
  defp clear_live_nodes_loop(graph_id, deadline, timeout_in_milliseconds) do
    terminate_live_nodes(graph_id)

    cond do
      NodeRegistry.list_node_ids(graph_id) == [] ->
        # Terminated nodes discard their unprocessed casts, so their in-flight
        # counts can never be decremented by anyone.
        InFlightCounter.reset(graph_id)

        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise RuntimeError,
              "timed out after #{timeout_in_milliseconds} ms clearing live nodes: " <>
                "#{length(NodeRegistry.list_node_ids(graph_id))} node process(es) still live"

      true ->
        Process.sleep(@poll_interval_in_milliseconds)
        clear_live_nodes_loop(graph_id, deadline, timeout_in_milliseconds)
    end
  end

  # Terminates every currently registered node process of the addressed graph.
  # A dying node's outbound cascade can lazily restart a peer through
  # `NodeRouter`, so callers re-check the registry and terminate again until it
  # stays empty.
  @spec terminate_live_nodes(Graphs.graph_id()) :: :ok
  defp terminate_live_nodes(graph_id) do
    node_supervisor = Graphs.fetch_context(graph_id).node_supervisor

    graph_id
    |> NodeRegistry.list_node_ids()
    |> Enum.map(&GenServer.whereis(NodeRegistry.via_tuple(graph_id, &1)))
    |> Enum.uniq()
    |> Enum.reject(&is_nil/1)
    |> Enum.each(&DynamicSupervisor.terminate_child(node_supervisor, &1))

    :ok
  end
end
