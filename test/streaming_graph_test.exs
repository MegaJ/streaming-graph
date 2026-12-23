defmodule StreamingGraphTest do
  use ExUnit.Case

  doctest StreamingGraph

  test "the default graph id is the graph the application starts at boot" do
    assert StreamingGraph.default_graph_id() == "default"
  end
end
