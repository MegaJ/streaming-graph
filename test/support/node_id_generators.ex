defmodule StreamingGraph.Testing.NodeIdGenerators do
  @moduledoc """
  Generators for the supported Cypher values used by property tests.

  Values mirror the JSON shape of `$that`: maps have string keys, and nested
  lists and maps are bounded so generated tests terminate quickly.
  """

  @max_arguments 16
  @max_nesting_depth 3
  @max_collection_length 4
  @big_integer_base Bitwise.bsl(1, 64) + 1

  @doc "Generates lists of 1 to 16 supported Cypher values."
  @spec values() :: StreamData.t([term()])
  def values do
    StreamData.list_of(value(), min_length: 1, max_length: @max_arguments)
  end

  defp value do
    StreamData.integer(0..@max_nesting_depth) |> StreamData.bind(&value_at_depth/1)
  end

  defp value_at_depth(0), do: scalar_value()

  defp value_at_depth(remaining_depth) do
    nested_value = value_at_depth(remaining_depth - 1)

    StreamData.one_of([
      scalar_value(),
      StreamData.list_of(nested_value, max_length: @max_collection_length),
      StreamData.map_of(StreamData.string(:utf8), nested_value,
        max_length: @max_collection_length
      )
    ])
  end

  defp scalar_value do
    StreamData.one_of([
      StreamData.constant(nil),
      StreamData.boolean(),
      StreamData.integer(),
      big_integer(),
      StreamData.float(),
      StreamData.string(:utf8)
    ])
  end

  defp big_integer do
    positive =
      StreamData.integer()
      |> StreamData.map(fn offset -> offset + @big_integer_base end)

    negative =
      StreamData.integer()
      |> StreamData.map(fn offset -> -@big_integer_base - offset end)

    StreamData.one_of([positive, negative])
  end
end
