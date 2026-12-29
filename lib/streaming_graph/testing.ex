defmodule StreamingGraph.Testing do
  @moduledoc """
  Helpers for tests that need to wait for asynchronous graph work.
  """

  alias StreamingGraph.Graphs
  alias StreamingGraph.InFlightCounter

  @default_timeout_in_milliseconds 5_000
  @poll_interval_in_milliseconds 5

  @doc "Waits until no protocol messages of the addressed graph are in flight, or raises on timeout."
  @spec wait_for_quiescence(Graphs.graph_id(), non_neg_integer()) :: :ok
  def wait_for_quiescence(graph_id, timeout_in_milliseconds \\ @default_timeout_in_milliseconds)
      when is_binary(graph_id) do
    deadline = System.monotonic_time(:millisecond) + timeout_in_milliseconds

    wait_for_quiescence_loop(graph_id, deadline, timeout_in_milliseconds)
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
end
