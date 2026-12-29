defmodule StreamingGraph.StandingQuery.RegistryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("standing-query-registry-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "stores and returns registered standing queries" do
    standing_query = Patterns.exfiltration()

    assert :ok = Registry.put(@graph_id, standing_query)
    assert {:ok, standing_query} == Registry.get(@graph_id, standing_query.standing_query_id)
    assert [standing_query] == Registry.all(@graph_id)
  end

  test "returns error for unknown standing query" do
    assert :error == Registry.get(@graph_id, "missing")
  end
end
