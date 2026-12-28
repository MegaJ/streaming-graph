# TODO: more run_query/3 coverage once StreamingGraph.register_standing_query/1
# and StreamingGraph.ingest_ndjson_file/3 land (M6.9/M6.10); the wrapper's
# existing branches are exercised end to end in the one-shot executor tests.
defmodule StreamingGraphTest do
  use ExUnit.Case

  doctest StreamingGraph

  describe "run_query/3" do
    test "is the public one-shot query entry point" do
      assert {:error, %StreamingGraph.Cypher.Error{kind: :syntax}} =
               StreamingGraph.run_query("MATCH (")
    end
  end

  test "the default graph id is the graph the application starts at boot" do
    assert StreamingGraph.default_graph_id() == "default"
  end
end
