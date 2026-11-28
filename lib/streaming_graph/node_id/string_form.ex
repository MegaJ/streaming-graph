defmodule StreamingGraph.NodeId.StringForm do
  @moduledoc """
  Canonical lowercase hexadecimal string form of a 16-byte node id.
  """

  @type node_id :: <<_::128>>

  @doc "Converts a 16-byte node id to lowercase hex in 8-4-4-4-12 groups."
  @spec to_string(node_id()) :: String.t()
  def to_string(<<node_id::binary-size(16)>>) do
    <<first::binary-size(8), second::binary-size(4), third::binary-size(4),
      fourth::binary-size(4), fifth::binary-size(12)>> = Base.encode16(node_id, case: :lower)

    Enum.join([first, second, third, fourth, fifth], "-")
  end

  @doc "Parses a canonical string-form node id, returning an error for any other input."
  @spec parse(term()) :: {:ok, node_id()} | {:error, :invalid_node_id}
  def parse(
        <<first::binary-size(8), ?-, second::binary-size(4), ?-, third::binary-size(4), ?-,
          fourth::binary-size(4), ?-, fifth::binary-size(12)>>
      ) do
    hex = first <> second <> third <> fourth <> fifth

    case Base.decode16(hex, case: :lower) do
      {:ok, node_id} -> {:ok, node_id}
      :error -> {:error, :invalid_node_id}
    end
  end

  def parse(_), do: {:error, :invalid_node_id}
end
