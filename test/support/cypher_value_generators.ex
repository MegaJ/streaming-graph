defmodule StreamingGraph.Testing.CypherValueGenerators do
  @moduledoc """
  StreamData generators for the Cypher value set of docs/ARCHITECTURE.md
  section 7: null, booleans, numbers, strings, lists, maps with string keys,
  and 16-byte node ids.

  Strings are kept at most 15 bytes long because any 16-byte binary is a node
  id in this engine, so a longer string would silently cross the type boundary
  these generators exist to exercise.
  """

  alias StreamingGraph.NodeId

  @max_string_bytes 15
  @max_collection_length 3
  @max_nesting_depth 2
  @max_arguments 16

  @typedoc "The category of a generated value, for mixed-type properties."
  @type category :: :number | :string | :boolean | :list | :map | :node_id

  @doc "Any supported Cypher value, including nested lists and maps."
  @spec value() :: StreamData.t(term())
  def value do
    StreamData.integer(0..@max_nesting_depth)
    |> StreamData.bind(&value_at_depth/1)
  end

  @doc "A value tagged with its category, for mixed-type comparison properties."
  @spec tagged_value() :: StreamData.t({category(), term()})
  def tagged_value do
    StreamData.one_of([
      {:number, number()},
      {:string, plain_string()},
      {:boolean, StreamData.boolean()},
      {:list, list_value()},
      {:map, map_value()},
      {:node_id, node_id()}
    ])
  end

  @doc "A number: plain integers, big integers, and floats."
  @spec number() :: StreamData.t(number())
  def number do
    StreamData.one_of([
      StreamData.integer(),
      big_integer(),
      StreamData.float()
    ])
  end

  @doc "A string short enough to never collide with the 16-byte node id encoding."
  @spec plain_string() :: StreamData.t(String.t())
  def plain_string do
    StreamData.string(:ascii, max_length: @max_string_bytes)
  end

  @doc "A 16-byte node id, built through NodeId.from_values like real ids are."
  @spec node_id() :: StreamData.t(NodeId.t())
  def node_id do
    plain_string()
    |> StreamData.map(&NodeId.from_values([&1]))
  end

  @doc "A list of 1 to 16 supported Cypher values, as `idFrom` accepts them."
  @spec arguments() :: StreamData.t([term()])
  def arguments do
    StreamData.list_of(value(), min_length: 1, max_length: @max_arguments)
  end

  # Bounded recursion so generated values terminate quickly.
  defp value_at_depth(0), do: scalar_value()

  defp value_at_depth(remaining_depth) do
    StreamData.one_of([
      scalar_value(),
      list_value_at_depth(remaining_depth),
      map_value_at_depth(remaining_depth)
    ])
  end

  defp scalar_value do
    StreamData.one_of([
      StreamData.constant(nil),
      StreamData.boolean(),
      number(),
      plain_string()
    ])
  end

  defp list_value, do: list_value_at_depth(@max_nesting_depth)

  defp list_value_at_depth(remaining_depth) do
    value_at_depth(remaining_depth - 1)
    |> StreamData.list_of(max_length: @max_collection_length)
  end

  defp map_value, do: map_value_at_depth(@max_nesting_depth)

  defp map_value_at_depth(remaining_depth) do
    StreamData.map_of(plain_string(), value_at_depth(remaining_depth - 1),
      max_length: @max_collection_length
    )
  end

  defp big_integer do
    base = Bitwise.bsl(1, 64) + 1

    positive = StreamData.integer() |> StreamData.map(&(&1 + base))
    negative = StreamData.integer() |> StreamData.map(&(-&1 - base))

    StreamData.one_of([positive, negative])
  end
end
