defmodule StreamingGraph.Testing do
  @moduledoc """
  Helpers for tests that need to wait for asynchronous graph work.
  """

  alias StreamingGraph.InFlightCounter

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
end
