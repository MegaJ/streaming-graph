defmodule StreamingGraph.StandingQuery.SyntheticAptAcceptanceTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.NodeRouter
  alias StreamingGraph.StandingQuery.Manager
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.Testing
  alias StreamingGraph.Testing.PrivateGraph
  alias StreamingGraph.Testing.SyntheticAptData

  @graph_id PrivateGraph.unique_id("synthetic-apt-acceptance-test")

  @moduletag timeout: 120_000

  setup do
    :ok = PrivateGraph.start!(@graph_id)
  end

  test "synthetic APT noise with one planted exfiltration yields exactly one match" do
    test_pid = self()
    run_id = System.unique_integer([:positive])
    planted_file_id = SyntheticAptData.planted_file_id(run_id)

    assert {:ok, "exfiltration"} ==
             Manager.register(@graph_id, Patterns.exfiltration(),
               on_match: fn match -> send(test_pid, {:synthetic_apt_match, match}) end
             )

    # Fixture operations are canonical/deterministic; the test owns delivery order.
    # ExUnit's seed makes this shuffle reproducible when diagnosing failures.
    operations = SyntheticAptData.operations(run_id) |> Enum.shuffle()

    Enum.each(operations, fn {node_id, operation} ->
      :ok = NodeRouter.send_to_node(@graph_id, node_id, operation)
    end)

    assert :ok = Testing.wait_for_quiescence(@graph_id)

    assert_receive {:synthetic_apt_match, %{"fileId" => ^planted_file_id}}, 5_000
    refute_receive {:synthetic_apt_match, _other_match}, 100

    assert Manager.matches(@graph_id, "exfiltration") == [%{"fileId" => planted_file_id}]

    assert Manager.matched_node_ids(@graph_id, "exfiltration") ==
             MapSet.new([planted_file_id])
  end
end
