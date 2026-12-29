defmodule RegistryNameTestProcess do
  @moduledoc false

  use GenServer

  def init(:ok), do: {:ok, :ok}
end
