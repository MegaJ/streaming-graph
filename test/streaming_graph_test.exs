defmodule StreamingGraphTest do
  use ExUnit.Case

  describe "run_query/3" do
    test "is the public one-shot query entry point" do
      assert {:error, %StreamingGraph.Cypher.Error{kind: :syntax}} =
               StreamingGraph.run_query("MATCH (")
    end
  end
end
