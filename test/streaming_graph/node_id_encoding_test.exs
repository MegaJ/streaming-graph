defmodule StreamingGraph.NodeIdEncodingTest do
  use ExUnit.Case, async: true

  defp hashed_id(encoded_values) do
    :crypto.hash(:sha256, encoded_values) |> binary_part(0, 16)
  end

  test "canonical encoding is deterministic and hashes to 16 bytes" do
    encoded_values = <<5, 0, 1, 2, 3, 0, 0, 0, 0, 0, 0, 0, 1, 6, 0, 0, 0, 1, "x">>
    expected_id = hashed_id(encoded_values)

    assert StreamingGraph.NodeId.from_values([nil, false, true, 1, "x"]) == expected_id
    assert StreamingGraph.NodeId.from_values([nil, false, true, 1, "x"]) == expected_id
    assert byte_size(expected_id) == 16
  end

  test "argument order changes the id" do
    first = StreamingGraph.NodeId.from_values(["process", 42])
    second = StreamingGraph.NodeId.from_values([42, "process"])

    refute first == second
  end

  test "integer, float, and string values produce different ids" do
    ids = [
      StreamingGraph.NodeId.from_values([1]),
      StreamingGraph.NodeId.from_values([1.0]),
      StreamingGraph.NodeId.from_values(["1"])
    ]

    assert Enum.uniq(ids) == ids
  end

  test "floats use an 8-byte IEEE-754 payload" do
    expected_id = hashed_id(<<1, 5, 1.0::float-64>>)

    assert StreamingGraph.NodeId.from_values([1.0]) == expected_id
  end

  test "maps are encoded with entries sorted by encoded key bytes" do
    encoded_values =
      <<1, 8, 0, 0, 0, 2, 6, 0, 0, 0, 1, "a", 3, 0, 0, 0, 0, 0, 0, 0, 5, 6, 0, 0, 0, 1, "b", 7, 0,
        0, 0, 2, 2, 3, 0, 0, 0, 0, 0, 0, 0, 7>>

    expected_id = hashed_id(encoded_values)

    assert StreamingGraph.NodeId.from_values([%{"b" => [true, 7], "a" => 5}]) == expected_id
    assert StreamingGraph.NodeId.from_values([%{"a" => 5, "b" => [true, 7]}]) == expected_id
  end

  test "accepts one through sixteen values and rejects other counts" do
    sixteen_values = Enum.to_list(1..16)
    seventeen_values = Enum.to_list(0..16)

    reject = fn values ->
      assert_raise ArgumentError, fn -> StreamingGraph.NodeId.from_values(values) end
    end

    assert byte_size(StreamingGraph.NodeId.from_values([1])) == 16
    assert byte_size(StreamingGraph.NodeId.from_values(sixteen_values)) == 16
    reject.([])
    reject.(seventeen_values)
  end

  test "big integers use a length-prefixed decimal payload" do
    big_integer = Integer.pow(2, 200)
    decimal = Integer.to_string(big_integer)
    expected_id = hashed_id(<<1, 4, byte_size(decimal)::32, decimal::binary>>)

    assert StreamingGraph.NodeId.from_values([big_integer]) == expected_id
  end

  test "only documented atoms and string map keys are accepted" do
    reject = fn values ->
      assert_raise ArgumentError, fn -> StreamingGraph.NodeId.from_values(values) end
    end

    reject.([:unsupported])
    reject.([%{unsupported: 1}])
  end
end
