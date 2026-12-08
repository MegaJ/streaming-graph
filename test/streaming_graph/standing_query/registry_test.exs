defmodule StreamingGraph.StandingQuery.RegistryTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Registry

  setup do
    # Registry is started by the application; clear any state left by other tests.
    Registry.clear()
    :ok
  end

  test "stores and returns registered standing queries" do
    standing_query = Patterns.exfiltration()

    assert :ok = Registry.put(standing_query)
    assert {:ok, standing_query} == Registry.get(standing_query.standing_query_id)
    assert [standing_query] == Registry.all()
  end

  test "returns error for unknown standing query" do
    assert :error == Registry.get("missing")
  end
end
