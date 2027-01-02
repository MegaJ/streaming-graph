defmodule StreamingGraph.StandingQuery.OutputTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias StreamingGraph.Cypher
  alias StreamingGraph.InFlightCounter
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Output
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph

  @graph_id PrivateGraph.unique_id("standing-query-output-test")

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  describe "deliver_match/4" do
    test "delivers the match row as is when the standing query has no enrichment plan" do
      test_pid = self()
      match = %{"fileId" => NodeId.from_values(["output-test", "file"])}

      compiled = %{
        enrichment_plan: nil,
        parameter_name: "that",
        outputs: [
          %Output{
            name: "raw-match",
            destination: {:callback, fn row -> send(test_pid, {:row, row, self()}) end}
          }
        ]
      }

      assert :ok = Output.deliver_match(@graph_id, "exfiltration", compiled, match)
      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)

      assert_received {:row, ^match, task_pid}
      assert task_pid != test_pid
      assert 0 == InFlightCounter.read(@graph_id)
    end

    test "runs the enrichment once and fans its rows to every output" do
      test_pid = self()
      node_id = NodeId.from_values(["output-test", "fanned-node"])
      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "value", 42}])

      {:ok, plan} =
        Cypher.parse_and_lower_one_shot_query(
          "MATCH (n) WHERE id(n) = $that.nodeId RETURN n.value AS value",
          []
        )

      compiled = %{
        enrichment_plan: plan,
        parameter_name: "that",
        outputs: [
          %Output{
            name: "first",
            destination: {:callback, fn row -> send(test_pid, {:first, row}) end}
          },
          %Output{
            name: "second",
            destination: {:callback, fn row -> send(test_pid, {:second, row}) end}
          }
        ]
      }

      assert :ok =
               Output.deliver_match(@graph_id, "exfiltration", compiled, %{"nodeId" => node_id})

      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
      assert_received {:first, %{"value" => 42}}
      assert_received {:second, %{"value" => 42}}
      refute_received {:first, _other}
      assert 0 == InFlightCounter.read(@graph_id)
    end

    test "binds the match under a custom parameter_name" do
      test_pid = self()
      node_id = NodeId.from_values(["output-test", "custom-parameter"])
      :ok = NodeRouter.apply_write_operations(@graph_id, node_id, [{:set_property, "value", 7}])

      {:ok, plan} =
        Cypher.parse_and_lower_one_shot_query(
          "MATCH (n) WHERE id(n) = $matched.nodeId RETURN n.value AS value",
          []
        )

      compiled = %{
        enrichment_plan: plan,
        parameter_name: "matched",
        outputs: [
          %Output{
            name: "custom-parameter",
            destination: {:callback, fn row -> send(test_pid, {:row, row}) end}
          }
        ]
      }

      assert :ok =
               Output.deliver_match(@graph_id, "exfiltration", compiled, %{"nodeId" => node_id})

      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
      assert_received {:row, %{"value" => 7}}
    end

    test "logs enrichment failures with the standing-query name without invoking the callbacks" do
      test_pid = self()
      node_id = NodeId.from_values(["output-test", "failing-enrichment"])

      {:ok, plan} =
        Cypher.parse_and_lower_one_shot_query(
          "MATCH (n) WHERE id(n) = $that.nodeId RETURN n.value AS value",
          []
        )

      # parameter_name "other" leaves $that unbound, so the enrichment plan fails.
      compiled = %{
        enrichment_plan: plan,
        parameter_name: "other",
        outputs: [
          %Output{
            name: "broken-enrichment",
            destination: {:callback, fn row -> send(test_pid, {:row, row}) end}
          }
        ]
      }

      log =
        capture_log(fn ->
          assert :ok =
                   Output.deliver_match(@graph_id, "exfiltration", compiled, %{
                     "nodeId" => node_id
                   })

          assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
        end)

      assert log =~ "exfiltration"
      assert log =~ "enrichment failed"
      refute_received {:row, _row}
      assert 0 == InFlightCounter.read(@graph_id)
    end

    test "isolates destination callback failures between outputs" do
      test_pid = self()
      match = %{"fileId" => NodeId.from_values(["output-test", "isolation"])}

      compiled = %{
        enrichment_plan: nil,
        parameter_name: "that",
        outputs: [
          %Output{name: "raising-output", destination: {:callback, fn _row -> raise "boom" end}},
          %Output{
            name: "healthy-output",
            destination: {:callback, fn row -> send(test_pid, {:row, row}) end}
          }
        ]
      }

      log =
        capture_log(fn ->
          assert :ok = Output.deliver_match(@graph_id, "exfiltration", compiled, match)
          assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
        end)

      assert_received {:row, ^match}
      assert log =~ "exfiltration"
      assert log =~ "raising-output"
      assert log =~ "boom"
      assert 0 == InFlightCounter.read(@graph_id)
    end

    test "isolates a destination callback that throws" do
      test_pid = self()
      match = %{"fileId" => NodeId.from_values(["output-test", "throwing"])}

      compiled = %{
        enrichment_plan: nil,
        parameter_name: "that",
        outputs: [
          %Output{name: "throwing-output", destination: {:callback, fn _row -> throw(:boom) end}},
          %Output{
            name: "healthy-output",
            destination: {:callback, fn row -> send(test_pid, {:row, row}) end}
          }
        ]
      }

      log =
        capture_log(fn ->
          assert :ok = Output.deliver_match(@graph_id, "exfiltration", compiled, match)
          assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
        end)

      assert_received {:row, ^match}
      assert log =~ "exfiltration"
      assert log =~ "throwing-output"
      assert log =~ "destination callback failed"
      assert 0 == InFlightCounter.read(@graph_id)
    end

    test "keeps the output in flight until the destination callback returns" do
      test_pid = self()

      compiled = %{
        enrichment_plan: nil,
        parameter_name: "that",
        outputs: [
          %Output{
            name: "blocking",
            destination:
              {:callback,
               fn row ->
                 send(test_pid, {:started, row})
                 assert_receive {:release, ^row}
               end}
          }
        ]
      }

      match = %{"fileId" => NodeId.from_values(["output-test", "blocking"])}

      assert :ok = Output.deliver_match(@graph_id, "exfiltration", compiled, match)

      # The counter stays above zero while the callback is still running.
      assert_receive {:started, ^match}
      assert InFlightCounter.read(@graph_id) > 0

      send(test_pid, {:release, match})
      assert :ok = Testing.wait_for_quiescence(@graph_id, 1_000)
      assert 0 == InFlightCounter.read(@graph_id)
    end
  end
end
