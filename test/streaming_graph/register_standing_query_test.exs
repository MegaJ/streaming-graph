defmodule StreamingGraph.RegisterStandingQueryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("register-standing-query-test")

  @standing_query ~S"""
  MATCH (n)
  WHERE n.type = "X"
  RETURN DISTINCT id(n) AS nodeId
  """

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "definition validation" do
    test "rejects a non-map definition" do
      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, "not a map")

      assert description =~ "definition"
    end

    test "rejects a non-binary graph_id" do
      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(42, valid_definition())

      assert description =~ "definition"
    end

    test "rejects an empty-string name" do
      definition = valid_definition(name: "")

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "name"
    end

    test "rejects an unknown mode" do
      definition = valid_definition(mode: :multiple_values)

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "mode"
    end

    test "rejects a missing name" do
      definition = Map.delete(valid_definition(), :name)

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "name"
    end

    test "rejects a missing query" do
      definition = Map.delete(valid_definition(), :query)

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "query"
    end

    test "rejects a non-string query" do
      definition = valid_definition(query: 42)

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "query"
    end

    test "rejects keys from the pre-decoupling definition shape" do
      # enrichment_query, parameter_name, and outputs belonged to the coupled
      # definition; passing them now must fail loudly instead of being
      # silently ignored (a dropped destination would look like success).
      for key <- [:enrichment_query, :parameter_name, :outputs] do
        definition = Map.put(valid_definition(), key, :anything)

        assert {:error, {:invalid_definition, description}} =
                 StreamingGraph.register_standing_query(@graph_id, definition)

        assert description =~ inspect(key)
        assert description =~ "only :name, :query, and :mode"
      end
    end
  end

  describe "registration and lowering" do
    test "registers the standing query under its name" do
      assert {:ok, standing_query_id} =
               StreamingGraph.register_standing_query(@graph_id, valid_definition())

      assert standing_query_id == "exfiltration-detection"
      assert {:ok, standing_query} = Registry.get(@graph_id, standing_query_id)
      assert standing_query.name == "exfiltration-detection"
      assert standing_query.result_name == "nodeId"
    end

    test "returns the standing-query lowering error and registers nothing" do
      definition = valid_definition(query: "MATCH (")

      assert {:error, %Error{kind: :syntax}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert :error == Registry.get(@graph_id, definition.name)
    end
  end

  describe "detection" do
    test "records matches without an enrichment or a destination" do
      node_id = NodeId.from_values(["register-standing-query-test", "node"])
      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "value", 9}])

      assert {:ok, standing_query_id} =
               StreamingGraph.register_standing_query(@graph_id, valid_definition())

      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "type", "X"}])
      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)

      # The standing query is a standalone component: it records the match and
      # nothing else happens — no delivery, no user code, no graph writes.
      assert Manager.matches(@graph_id, standing_query_id) == [%{"nodeId" => node_id}]
    end

    test "records nothing when the graph never satisfies the pattern" do
      assert {:ok, standing_query_id} =
               StreamingGraph.register_standing_query(@graph_id, valid_definition())

      node_id = NodeId.from_values(["register-standing-query-test", "other"])
      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "type", "Y"}])
      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)

      assert Manager.matches(@graph_id, standing_query_id) == []
    end
  end

  defp valid_definition(overrides \\ []) do
    base = %{
      name: "exfiltration-detection",
      query: @standing_query,
      mode: :distinct_id
    }

    Map.merge(base, Map.new(overrides))
  end
end
