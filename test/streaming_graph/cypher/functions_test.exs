defmodule StreamingGraph.Cypher.FunctionsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Cypher.Functions
  alias StreamingGraph.NodeId
  alias StreamingGraph.Testing.CypherValueGenerators

  @runs 25

  describe "call/2 with id" do
    test "returns the 16-byte node id unchanged" do
      node_id = NodeId.from_values(["file"])

      assert Functions.call("id", [node_id]) == {:ok, node_id}
    end

    test "converts a string-form node id to its 16-byte form" do
      node_id = NodeId.from_values(["file"])
      string_form = NodeId.to_string(node_id)

      assert Functions.call("id", [string_form]) == {:ok, node_id}
    end

    test "null stays null" do
      assert Functions.call("id", [nil]) == {:ok, nil}
    end

    test "values that are not node references are invalid arguments" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("id", ["hello"])
      assert {:error, {:invalid_argument, _message}} = Functions.call("id", [5])
      assert {:error, {:invalid_argument, _message}} = Functions.call("id", [true])
      assert {:error, {:invalid_argument, _message}} = Functions.call("id", [[1]])
    end

    test "rejects wrong arities" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("id", [])
      node_id = NodeId.from_values(["file"])
      assert {:error, {:invalid_argument, _message}} = Functions.call("id", [node_id, node_id])
    end
  end

  describe "call/2 with strId" do
    test "converts a 16-byte node id to its string form" do
      node_id = NodeId.from_values(["file"])

      assert Functions.call("strId", [node_id]) == {:ok, NodeId.to_string(node_id)}
    end

    test "keeps a string-form node id as is" do
      node_id = NodeId.from_values(["file"])
      string_form = NodeId.to_string(node_id)

      assert Functions.call("strId", [string_form]) == {:ok, string_form}
    end

    test "null stays null" do
      assert Functions.call("strId", [nil]) == {:ok, nil}
    end

    test "values that are not node references are invalid arguments" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("strId", ["hello"])
      assert {:error, {:invalid_argument, _message}} = Functions.call("strId", [5])
    end

    test "rejects wrong arities" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("strId", [])
    end
  end

  describe "call/2 with idFrom" do
    property "computes the node id of 1 to 16 arguments through NodeId.from_values" do
      check all(arguments <- CypherValueGenerators.arguments(), max_runs: @runs) do
        assert Functions.call("idFrom", arguments) == {:ok, NodeId.from_values(arguments)}
      end
    end

    test "rejects zero arguments with an invalid-argument error, not a raise" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("idFrom", [])
    end

    test "rejects seventeen arguments with an invalid-argument error, not a raise" do
      seventeen = List.duplicate("value", 17)

      assert {:error, {:invalid_argument, _message}} = Functions.call("idFrom", seventeen)
    end
  end

  describe "call/2 with text.urlencode" do
    property "percent-encodes a string like URI.encode_www_form" do
      check all(text <- CypherValueGenerators.plain_string(), max_runs: @runs) do
        assert Functions.call("text.urlencode", [text]) == {:ok, URI.encode_www_form(text)}
      end
    end

    test "null stays null" do
      assert Functions.call("text.urlencode", [nil]) == {:ok, nil}
    end

    test "non-strings are invalid arguments" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("text.urlencode", [5])
    end

    test "rejects wrong arities" do
      assert {:error, {:invalid_argument, _message}} = Functions.call("text.urlencode", [])
    end
  end

  describe "call/2 with an unknown function" do
    test "returns an unknown-function error with the requested name" do
      assert Functions.call("nope", [1]) == {:error, {:unknown_function, "nope"}}
      assert Functions.call("count", [1]) == {:error, {:unknown_function, "count"}}

      assert Functions.call("TEXT.URLENCODE", ["a"]) ==
               {:error, {:unknown_function, "TEXT.URLENCODE"}}
    end
  end
end
