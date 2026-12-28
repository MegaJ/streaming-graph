defmodule StreamingGraph.NodeId do
  @moduledoc """
  Stable node identities derived from Cypher values via canonical byte encoding.
  """

  alias StreamingGraph.NodeId.StringForm

  @type t() :: <<_::128>>

  @tag_null 0
  @tag_false 1
  @tag_true 2
  @tag_integer 3
  @tag_big_integer 4
  @tag_float 5
  @tag_string 6
  @tag_list 7
  @tag_map 8

  @min_signed_64 -9_223_372_036_854_775_808
  @max_signed_64 9_223_372_036_854_775_807

  @doc "Guard: true when the value is a 16-byte node id."
  defguard is_node_id(value) when is_binary(value) and byte_size(value) == 16

  @doc "Returns the 16-byte node id for the given 1 to 16 values."
  @spec from_values([term()]) :: t()
  def from_values(values) when is_list(values) do
    argument_count = length(values)

    if argument_count not in 1..16 do
      raise ArgumentError, "idFrom accepts 1 to 16 values, got #{argument_count}"
    end

    encoded_values =
      [<<argument_count>> | Enum.map(values, &encode_value/1)]
      |> IO.iodata_to_binary()

    :crypto.hash(:sha256, encoded_values) |> binary_part(0, 16)
  end

  @doc "Converts a node id to lowercase hex in 8-4-4-4-12 groups."
  @spec to_string(t()) :: String.t()
  defdelegate to_string(node_id), to: StringForm

  @doc "Parses a canonical string-form node id."
  @spec parse(term()) :: {:ok, t()} | {:error, :invalid_node_id}
  defdelegate parse(string), to: StringForm

  defp encode_value(nil), do: <<@tag_null>>
  defp encode_value(false), do: <<@tag_false>>
  defp encode_value(true), do: <<@tag_true>>

  defp encode_value(value)
       when is_integer(value) and value >= @min_signed_64 and value <= @max_signed_64 do
    <<@tag_integer, value::signed-64>>
  end

  defp encode_value(value) when is_integer(value) do
    decimal = Integer.to_string(value)
    [<<@tag_big_integer, byte_size(decimal)::32>>, decimal]
  end

  defp encode_value(value) when is_float(value), do: <<@tag_float, value::float-64>>

  defp encode_value(value) when is_binary(value),
    do: [<<@tag_string, byte_size(value)::32>>, value]

  defp encode_value(value) when is_list(value) do
    [<<@tag_list, length(value)::32>>, Enum.map(value, &encode_value/1)]
  end

  defp encode_value(value) when is_map(value) do
    sorted_entries =
      value
      |> Enum.map(fn {key, entry_value} ->
        {IO.iodata_to_binary(encode_map_key(key)), entry_value}
      end)
      |> Enum.sort_by(fn {encoded_key, _entry_value} -> encoded_key end)

    [
      <<@tag_map, length(sorted_entries)::32>>,
      Enum.map(sorted_entries, fn {encoded_key, entry_value} ->
        [encoded_key, encode_value(entry_value)]
      end)
    ]
  end

  defp encode_value(value),
    do: raise(ArgumentError, "unsupported idFrom value: #{inspect(value)}")

  defp encode_map_key(key) when is_binary(key), do: encode_value(key)

  defp encode_map_key(_key), do: raise(ArgumentError, "idFrom map keys must be strings")
end
