defmodule StreamingGraph.NodeId.StringFormTest do
  use ExUnit.Case, async: true

  @sample_id <<
    202,
    135,
    181,
    93,
    18,
    52,
    171,
    205,
    239,
    1,
    35,
    69,
    103,
    137,
    171,
    205
  >>
  @sample_string "ca87b55d-1234-abcd-ef01-23456789abcd"
  @zero_id <<0::128>>
  @zero_string "00000000-0000-0000-0000-000000000000"
  @max_id <<255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255>>
  @max_string "ffffffff-ffff-ffff-ffff-ffffffffffff"

  describe "to_string/1" do
    test "formats a 16-byte node id in lowercase 8-4-4-4-12 groups" do
      assert StreamingGraph.NodeId.StringForm.to_string(@sample_id) == @sample_string
    end

    test "formats zero and all-ones node ids" do
      assert StreamingGraph.NodeId.StringForm.to_string(@zero_id) == @zero_string
      assert StreamingGraph.NodeId.StringForm.to_string(@max_id) == @max_string
    end
  end

  describe "parse/1" do
    test "parses a canonical string form" do
      assert StreamingGraph.NodeId.StringForm.parse(@sample_string) == {:ok, @sample_id}
    end

    test "round trips 16-byte node ids through the string form" do
      for node_id <- [@zero_id, @max_id, @sample_id] do
        string_form = StreamingGraph.NodeId.StringForm.to_string(node_id)
        assert StreamingGraph.NodeId.StringForm.parse(string_form) == {:ok, node_id}
      end
    end

    test "rejects strings with the wrong length" do
      for invalid <- [
            "",
            "ca87b55d-1234-abcd-ef01-23456789abc",
            "ca87b55d-1234-abcd-ef01-23456789abcde",
            "ca87b55d1234abcdef0123456789abcd",
            "ca87b55d-1234-abcd-ef01-23456789abcd-extra"
          ] do
        assert StreamingGraph.NodeId.StringForm.parse(invalid) == {:error, :invalid_node_id}
      end
    end

    test "rejects uppercase hexadecimal digits" do
      for invalid <- [
            String.upcase(@sample_string),
            "CA87b55d-1234-abcd-ef01-23456789abcd",
            "ca87b55d-1234-abcd-ef01-23456789abCD"
          ] do
        assert StreamingGraph.NodeId.StringForm.parse(invalid) == {:error, :invalid_node_id}
      end
    end

    test "rejects non-hexadecimal characters" do
      for invalid <- [
            "ga87b55d-1234-abcd-ef01-23456789abcd",
            "ca87b55d-1234-abcd-ef0z-23456789abcd",
            "ca87b55d-1234-abcd-ef01-23456789abgd",
            "ca87b55d-1234-abcd-ef01-23456789abc "
          ] do
        assert StreamingGraph.NodeId.StringForm.parse(invalid) == {:error, :invalid_node_id}
      end
    end

    test "rejects dashes that are not at positions 9, 14, 19, and 24" do
      for invalid <- [
            "ca87b55-d123-4abc-def0-123456789abcd",
            "ca87b55d1-234a-bcde-f012-3456789abcd",
            "ca87b55de1234-abcd-ef01-23456789abcd",
            "ca87b55d--234-abcd-ef01-23456789abcd",
            "ca87b55d_1234-abcd-ef01-23456789abcd"
          ] do
        assert StreamingGraph.NodeId.StringForm.parse(invalid) == {:error, :invalid_node_id}
      end
    end

    test "rejects non-binary input" do
      for invalid <- [123, nil, :atom, ["ca87b55d-1234-abcd-ef01-23456789abcd"]] do
        assert StreamingGraph.NodeId.StringForm.parse(invalid) == {:error, :invalid_node_id}
      end
    end
  end
end
