defmodule StreamingGraph.RegisterStandingQueryTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Registry
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("register-standing-query-test")

  @standing_query ~S"""
  MATCH (n)
  WHERE n.type = "X"
  RETURN DISTINCT id(n) AS nodeId
  """

  @enrichment_query ~S"""
  MATCH (n)
  WHERE id(n) = $that.nodeId
  RETURN n.value AS value
  """

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "definition validation" do
    test "rejects a non-map definition" do
      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query("not a map")

      assert description =~ "definition"
    end

    test "rejects the single-argument form without a string :graph_id" do
      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(valid_definition())

      assert description =~ ":graph_id"
    end

    test "rejects a non-map definition in the two-argument form" do
      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, :not_a_map)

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

    test "rejects an output that is not a map" do
      definition = valid_definition(outputs: [:not_a_map])

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "output 1 must be a map"
    end

    test "rejects a non-string enrichment query" do
      definition =
        valid_definition(
          outputs: [
            %{
              name: "stolen-data",
              enrichment_query: 42,
              destination: {:callback, fn _row -> :ok end}
            }
          ]
        )

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert description =~ "enrichment_query"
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

    test "rejects missing or non-list outputs" do
      missing_outputs = Map.delete(valid_definition(), :outputs)
      bad_outputs = valid_definition(outputs: :not_a_list)

      for definition <- [missing_outputs, bad_outputs] do
        assert {:error, {:invalid_definition, description}} =
                 StreamingGraph.register_standing_query(@graph_id, definition)

        assert description =~ "outputs"
      end
    end

    test "rejects an output without a valid destination" do
      for destination <- [nil, :not_a_destination, {:callback, :not_a_function}] do
        definition =
          valid_definition(
            outputs: [
              %{
                name: "stolen-data",
                destination: destination
              }
            ]
          )

        assert {:error, {:invalid_definition, description}} =
                 StreamingGraph.register_standing_query(@graph_id, definition)

        assert description =~ "destination"
      end
    end

    test "rejects an output with an invalid enrichment query or parameter name" do
      invalid_enrichment =
        valid_definition(
          outputs: [
            %{
              name: "stolen-data",
              enrichment_query: "",
              destination: {:callback, fn _row -> :ok end}
            }
          ]
        )

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, invalid_enrichment)

      assert description =~ "enrichment_query"

      invalid_parameter =
        valid_definition(
          outputs: [
            %{
              name: "stolen-data",
              parameter_name: nil,
              destination: {:callback, fn _row -> :ok end}
            }
          ]
        )

      assert {:error, {:invalid_definition, description}} =
               StreamingGraph.register_standing_query(@graph_id, invalid_parameter)

      assert description =~ "parameter_name"
    end
  end

  describe "registration and lowering" do
    test "registers the standing query under its name and lowers its enrichment query once" do
      definition =
        valid_definition(
          outputs: [
            %{
              name: "stolen-data",
              enrichment_query: @enrichment_query,
              parameter_name: "that",
              destination: {:callback, fn _row -> :ok end}
            }
          ]
        )

      assert {:ok, standing_query_id} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert standing_query_id == definition.name
      assert {:ok, standing_query} = Registry.get(@graph_id, standing_query_id)
      assert standing_query.name == definition.name
      assert standing_query.result_name == "nodeId"
    end

    test "returns the standing-query lowering error and registers nothing" do
      definition = valid_definition(query: "MATCH (")

      assert {:error, %Error{kind: :syntax}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert :error == Registry.get(@graph_id, definition.name)
    end

    test "returns the enrichment-query lowering error and registers nothing" do
      definition =
        valid_definition(
          outputs: [
            %{
              name: "stolen-data",
              enrichment_query: "MATCH (",
              destination: {:callback, fn _row -> :ok end}
            }
          ]
        )

      assert {:error, %Error{kind: :syntax}} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      assert :error == Registry.get(@graph_id, definition.name)
    end

    test "accepts a definition carrying graph_id as the single-argument form" do
      definition = Map.put(valid_definition(), :graph_id, @graph_id)

      assert {:ok, standing_query_id} = StreamingGraph.register_standing_query(definition)
      assert standing_query_id == definition.name
      assert {:ok, _standing_query} = Registry.get(@graph_id, standing_query_id)
    end
  end

  describe "delivery" do
    test "delivers a match through the registered output callback outside the manager" do
      test_pid = self()
      node_id = NodeId.from_values(["register-standing-query-test", "node"])
      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "value", 9}])

      definition =
        valid_definition(
          outputs: [
            %{
              name: "stolen-data",
              enrichment_query: @enrichment_query,
              destination: {:callback, fn row -> send(test_pid, {:row, row, self()}) end}
            }
          ]
        )

      assert {:ok, "exfiltration-detection"} =
               StreamingGraph.register_standing_query(@graph_id, definition)

      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "type", "X"}])
      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)

      assert_received {:row, %{"value" => 9}, task_pid}
      assert task_pid != test_pid
      task_supervisor = Graphs.fetch_component(@graph_id, :task_supervisor)
      assert Process.alive?(task_supervisor)
    end
  end

  defp valid_definition(overrides \\ []) do
    base = %{
      name: "exfiltration-detection",
      query: @standing_query,
      mode: :distinct_id,
      outputs: [
        %{
          name: "stolen-data",
          destination: {:callback, fn _row -> :ok end}
        }
      ]
    }

    Map.merge(base, Map.new(overrides))
  end
end
