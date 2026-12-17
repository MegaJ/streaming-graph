defmodule StreamingGraph.Cypher.StandingQueryLoweringErrorTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.NormalizedStandingQuery
  alias StreamingGraph.Cypher.StandingQueryLowering

  test "returns unsupported error when normalized form cannot be lowered" do
    normalized = %NormalizedStandingQuery{
      name: "bad",
      root_subpattern_id: "a",
      result_name: "aId",
      result_variable: "a",
      subpatterns: [
        %{id: "a", local_predicates: [{:property_equals, :bad_key, "x"}], child_requirements: []}
      ]
    }

    assert {:error, %Error{kind: :unsupported}} = StandingQueryLowering.lower(normalized)
  end
end
