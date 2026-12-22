defmodule StreamingGraph.Testing do
  @moduledoc """
  Helpers for tests that need to wait for asynchronous graph work or isolate
  the shared graph between suites.
  """

  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeSupervisor

  @poll_interval_in_milliseconds 5

  @doc "Waits until no protocol messages are in flight, or raises on timeout."
  @spec wait_for_quiescence(non_neg_integer()) :: :ok
  def wait_for_quiescence(timeout_in_milliseconds \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_in_milliseconds

    wait_for_quiescence(deadline, timeout_in_milliseconds)
  end

  defp wait_for_quiescence(deadline, timeout_in_milliseconds) do
    in_flight_count = InFlightCounter.read()

    cond do
      in_flight_count <= 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise RuntimeError,
              "timed out after #{timeout_in_milliseconds} ms waiting for quiescence: " <>
                "#{in_flight_count} protocol message(s) still in flight"

      true ->
        Process.sleep(@poll_interval_in_milliseconds)
        wait_for_quiescence(deadline, timeout_in_milliseconds)
    end
  end

  @doc """
  Terminates every live node process and waits until the node registry is empty.

  Node processes live in the shared `NodeRegistry` for the whole test run, and
  `Manager.register/2` broadcasts every new standing query to all live nodes.
  A node left behind by an earlier suite re-emits a match under a later suite's
  query id whenever the query shapes align, because per-node dedup state is
  keyed by `SubpatternReference`, which includes the standing query id. Suites
  that start node processes or register standing queries call this in setup and
  on_exit so each suite starts from an empty graph.
  """
  @spec clear_live_nodes(non_neg_integer()) :: :ok
  def clear_live_nodes(timeout_in_milliseconds \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_in_milliseconds

    clear_live_nodes(deadline, timeout_in_milliseconds)
  end

  defp clear_live_nodes(deadline, timeout_in_milliseconds) do
    terminate_live_nodes()

    cond do
      NodeRegistry.list_node_ids() == [] ->
        # Terminated nodes discard their unprocessed casts, so their in-flight
        # counts can never be decremented by anyone.
        InFlightCounter.reset()

        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise RuntimeError,
              "timed out after #{timeout_in_milliseconds} ms clearing live nodes: " <>
                "#{length(NodeRegistry.list_node_ids())} node process(es) still live"

      true ->
        Process.sleep(@poll_interval_in_milliseconds)
        clear_live_nodes(deadline, timeout_in_milliseconds)
    end
  end

  # Terminates every currently registered node process. A dying node's outbound
  # cascade can lazily restart a peer through `NodeRouter`, so callers re-check
  # the registry and terminate again until it stays empty.
  @spec terminate_live_nodes() :: :ok
  defp terminate_live_nodes do
    NodeRegistry.list_node_ids()
    |> Enum.map(&GenServer.whereis(NodeRegistry.via_tuple(&1)))
    |> Enum.uniq()
    |> Enum.reject(&is_nil/1)
    |> Enum.each(&DynamicSupervisor.terminate_child(NodeSupervisor, &1))

    :ok
  end
end
