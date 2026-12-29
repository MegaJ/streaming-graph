defmodule NodeRegistryTestProcess do
  @moduledoc false

  use GenServer

  def init(:ok), do: {:ok, :ok}

  def handle_cast({:ping, from}, state) do
    send(from, :pong)
    {:noreply, state}
  end
end
