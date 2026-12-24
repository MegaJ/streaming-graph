defmodule StreamingGraph.OneShot.PlanTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.OneShot.Plan

  describe "plan struct" do
    test "starts with no steps and no columns" do
      assert %Plan{} == %Plan{steps: [], columns: []}
    end

    test "holds the step types of section 9.3" do
      filter_expression = %StreamingGraph.Cypher.Expression.Literal{value: true}
      project_items = [{"fileId", %StreamingGraph.Cypher.Expression.Variable{name: "file"}}]

      plan = %Plan{
        steps: [
          {:anchor, "file",
           {:node_id, %StreamingGraph.Cypher.Expression.Parameter{name: "that"}}},
          {:anchor, "reader", :scan},
          {:expand, "file", :outgoing, "EVENT", "reader"},
          {:filter, filter_expression},
          {:set_property, "file", "seen", %StreamingGraph.Cypher.Expression.Literal{value: 1}},
          {:set_label, "file", "Seen"},
          {:create_edge, "file", "NEXT", "reader"},
          {:project, project_items, true}
        ],
        columns: ["fileId"]
      }

      assert length(plan.steps) == 8
      assert plan.columns == ["fileId"]
    end
  end
end
