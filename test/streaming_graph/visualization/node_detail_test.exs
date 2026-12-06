defmodule StreamingGraph.Visualization.NodeDetailTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState
  alias StreamingGraph.Visualization.NodeDetail

  defmodule TestSubpatternState do
    defstruct subscribers: %{},
              subscribed_neighbors: MapSet.new(),
              neighbor_answers: %{},
              last_answers_sent: %{}
  end

  test "projects a fully populated node state into a JSON-friendly detail" do
    node_id = NodeId.from_values(["file", "secret.txt"])
    neighbor_id = NodeId.from_values(["process", 42])
    other_neighbor_id = NodeId.from_values(["event", "write"])

    node_state = %NodeState{
      node_id: node_id,
      properties: %{"path" => "/tmp/secret.txt", "size" => 12},
      labels: MapSet.new(["File", "Sensitive"]),
      half_edges:
        MapSet.new([
          {:incoming, "EVENT", neighbor_id},
          {:outgoing, "NEXT", other_neighbor_id}
        ]),
      standing_query_states: %{}
    }

    detail = NodeDetail.from_node_state(node_state)

    assert detail.node_id == node_id
    assert detail.node_id_string == NodeId.to_string(node_id)
    assert detail.properties == %{"path" => "/tmp/secret.txt", "size" => 12}
    assert detail.labels == ["File", "Sensitive"]

    assert detail.half_edges == [
             %{
               direction: :incoming,
               edge_type: "EVENT",
               other_node_id: neighbor_id,
               other_node_id_string: NodeId.to_string(neighbor_id)
             },
             %{
               direction: :outgoing,
               edge_type: "NEXT",
               other_node_id: other_neighbor_id,
               other_node_id_string: NodeId.to_string(other_neighbor_id)
             }
           ]

    assert detail.subpatterns == []

    encoded = Jason.encode!(detail)
    decoded = Jason.decode!(encoded)

    assert decoded["node_id_string"] == NodeId.to_string(node_id)
    assert decoded["labels"] == ["File", "Sensitive"]
    assert [first_half_edge | _] = decoded["half_edges"]
    assert first_half_edge["direction"] == "incoming"
    assert first_half_edge["other_node_id_string"] == NodeId.to_string(neighbor_id)
  end

  test "projects standing query states from plain maps with deterministic ordering" do
    node_id = NodeId.from_values(["node", "map-state"])
    subscriber_id = NodeId.from_values(["subscriber", 1])
    other_subscriber_id = NodeId.from_values(["subscriber", 2])
    neighbor_id = NodeId.from_values(["neighbor", 1])
    other_neighbor_id = NodeId.from_values(["neighbor", 2])

    node_state = %NodeState{
      node_id: node_id,
      standing_query_states: %{
        {"standing-query-b", "subpattern-2"} => %{
          subscribers: %{
            other_subscriber_id => {:outgoing, "EVENT", node_id},
            subscriber_id => nil
          },
          subscribed_neighbors:
            MapSet.new([
              {"subpattern-child-b", other_neighbor_id},
              {"subpattern-child-a", neighbor_id}
            ]),
          neighbor_answers: %{
            {"subpattern-child-b", other_neighbor_id} => false,
            {"subpattern-child-a", neighbor_id} => true
          },
          last_answers_sent: %{
            other_subscriber_id => true,
            subscriber_id => false
          }
        },
        {"standing-query-a", "subpattern-1"} => %{
          subscribers: %{},
          subscribed_neighbors: MapSet.new(),
          neighbor_answers: %{},
          last_answers_sent: %{}
        }
      }
    }

    detail = NodeDetail.from_node_state(node_state)

    assert [
             %{
               standing_query_id: "standing-query-a",
               subpattern_id: "subpattern-1",
               subscribers: [],
               subscribed_neighbors: [],
               neighbor_answers: [],
               last_answers_sent: []
             },
             %{
               standing_query_id: "standing-query-b",
               subpattern_id: "subpattern-2",
               subscribers: subscribers,
               subscribed_neighbors: subscribed_neighbors,
               neighbor_answers: neighbor_answers,
               last_answers_sent: last_answers_sent
             }
           ] = detail.subpatterns

    expected_subscribers =
      [
        %{
          subscriber_node_id: subscriber_id,
          subscriber_node_id_string: NodeId.to_string(subscriber_id),
          required_half_edge: nil
        },
        %{
          subscriber_node_id: other_subscriber_id,
          subscriber_node_id_string: NodeId.to_string(other_subscriber_id),
          required_half_edge: %{
            direction: :outgoing,
            edge_type: "EVENT",
            other_node_id: node_id,
            other_node_id_string: NodeId.to_string(node_id)
          }
        }
      ]
      |> Enum.sort_by(&{&1.subscriber_node_id_string, inspect(&1.required_half_edge)})

    assert subscribers == expected_subscribers

    assert subscribed_neighbors == [
             %{
               child_subpattern_id: "subpattern-child-a",
               neighbor_node_id: neighbor_id,
               neighbor_node_id_string: NodeId.to_string(neighbor_id)
             },
             %{
               child_subpattern_id: "subpattern-child-b",
               neighbor_node_id: other_neighbor_id,
               neighbor_node_id_string: NodeId.to_string(other_neighbor_id)
             }
           ]

    assert neighbor_answers == [
             %{
               child_subpattern_id: "subpattern-child-a",
               neighbor_node_id: neighbor_id,
               neighbor_node_id_string: NodeId.to_string(neighbor_id),
               satisfied: true
             },
             %{
               child_subpattern_id: "subpattern-child-b",
               neighbor_node_id: other_neighbor_id,
               neighbor_node_id_string: NodeId.to_string(other_neighbor_id),
               satisfied: false
             }
           ]

    expected_last_answers_sent =
      [
        %{
          subscriber_node_id: subscriber_id,
          subscriber_node_id_string: NodeId.to_string(subscriber_id),
          satisfied: false
        },
        %{
          subscriber_node_id: other_subscriber_id,
          subscriber_node_id_string: NodeId.to_string(other_subscriber_id),
          satisfied: true
        }
      ]
      |> Enum.sort_by(&{&1.subscriber_node_id_string, inspect(&1.satisfied)})

    assert last_answers_sent == expected_last_answers_sent
  end

  test "projects standing query states from structs and tolerates missing keys" do
    node_id = NodeId.from_values(["node", "struct-state"])
    subscriber_id = NodeId.from_values(["subscriber", "struct"])

    node_state = %NodeState{
      node_id: node_id,
      standing_query_states: %{
        {"standing-query", "subpattern"} => %TestSubpatternState{
          subscribers: %{subscriber_id => nil},
          subscribed_neighbors: MapSet.new([{"child", subscriber_id}]),
          neighbor_answers: %{{"child", subscriber_id} => true},
          last_answers_sent: %{subscriber_id => true}
        },
        {"standing-query", "missing-keys"} => %{}
      }
    }

    detail = NodeDetail.from_node_state(node_state)

    assert [missing_keys_projection, struct_projection] = detail.subpatterns
    assert struct_projection.standing_query_id == "standing-query"
    assert struct_projection.subpattern_id == "subpattern"

    assert struct_projection.subscribers == [
             %{
               subscriber_node_id: subscriber_id,
               subscriber_node_id_string: NodeId.to_string(subscriber_id),
               required_half_edge: nil
             }
           ]

    assert missing_keys_projection == %{
             standing_query_id: "standing-query",
             subpattern_id: "missing-keys",
             subscribers: [],
             subscribed_neighbors: [],
             neighbor_answers: [],
             last_answers_sent: []
           }

    encoded = Jason.encode!(detail)
    decoded = Jason.decode!(encoded)

    assert decoded["subpatterns"]
           |> Enum.any?(fn subpattern -> subpattern["subpattern_id"] == "subpattern" end)
  end
end
