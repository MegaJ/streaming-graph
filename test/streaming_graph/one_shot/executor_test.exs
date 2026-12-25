defmodule StreamingGraph.OneShot.ExecutorTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.NodeId
  alias StreamingGraph.OneShot.Executor
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.Testing

  @file_id NodeId.from_values(["executor-test", "file"])
  @other_id NodeId.from_values(["executor-test", "other"])

  setup do
    Testing.clear_live_nodes()
    on_exit(fn -> Testing.clear_live_nodes() end)
    :ok
  end

  describe "anchoring (section 9.2)" do
    test "an anchor binds the variable to the id expression's node id" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(plan, %{"fileId" => @file_id}) == {:ok, [%{"file" => @file_id}]}
    end

    test "an anchor accepts a string-form node id" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert Executor.run(plan, %{"fileId" => NodeId.to_string(@file_id)}) ==
               {:ok, [%{"file" => @file_id}]}
    end

    test "an anchor whose expression is not a node id fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, message: message} = error} =
               Executor.run(plan, %{"fileId" => 5})

      assert message =~ "node id"
      assert error.details.reason == {:not_a_node_id, 5}
    end

    test "an anchor whose string id does not parse fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error, %Error{kind: :semantic, details: %{reason: {:not_a_node_id, "not-an-id"}}}} =
               Executor.run(plan, %{"fileId" => "not-an-id"})
    end

    test "anchors on different variables accumulate into one binding" do
      plan =
        plan_with_columns(
          [
            {:anchor, "source", {:node_id, parameter("sourceId")}},
            {:anchor, "destination", {:node_id, parameter("destinationId")}},
            {:project, [{nil, variable("source")}, {nil, variable("destination")}], false}
          ],
          ["source", "destination"]
        )

      assert Executor.run(plan, %{"sourceId" => @file_id, "destinationId" => @other_id}) ==
               {:ok, [%{"source" => @file_id, "destination" => @other_id}]}
    end

    test "a missing parameter fails as a semantic error" do
      plan =
        plan_with_columns(
          [
            {:anchor, "file", {:node_id, parameter("fileId")}},
            {:project, [{nil, variable("file")}], false}
          ],
          ["file"]
        )

      assert {:error,
              %Error{
                kind: :semantic,
                details: %{reason: {:missing_parameter, "fileId"}}
              }} = Executor.run(plan, %{})
    end
  end

  describe "projection (section 9.3)" do
    test "an intermediate project renames a variable for later steps" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:project, [{"x", variable("n")}], false},
            {:project, [{nil, variable("x")}], false}
          ],
          ["x"]
        )

      assert Executor.run(plan, %{"nId" => @file_id}) == {:ok, [%{"x" => @file_id}]}
    end

    test "an intermediate project item without an alias must be a bare variable" do
      plan =
        plan_with_columns(
          [
            {:anchor, "n", {:node_id, parameter("nId")}},
            {:project, [{nil, property_on("n", "kind")}], false},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert {:error, %Error{kind: :unsupported, message: message}} =
               Executor.run(plan, %{"nId" => @file_id})

      assert message =~ "bare variable"
    end
  end

  describe "write steps (M6.8)" do
    test "a write step is rejected until the write path lands" do
      plan =
        plan_with_columns(
          [
            {:set_label, "n", "Process"},
            {:project, [{nil, variable("n")}], false}
          ],
          ["n"]
        )

      assert {:error, %Error{kind: :unsupported, message: message}} = Executor.run(plan, %{})
      assert message =~ "M6.8"
    end
  end

  defp parameter(name), do: %Expression.Parameter{name: name}

  defp variable(name), do: %Expression.Variable{name: name}

  defp property_on(variable_name, key),
    do: %Expression.Property{base: variable(variable_name), key: key}

  defp plan_with_columns(steps, columns), do: %Plan{steps: steps, columns: columns}
end
