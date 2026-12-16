defmodule StreamingGraph.Cypher.CoverageEdgesTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalized.StandingQuery, as: NormalizedStandingQuery
  alias StreamingGraph.Cypher.Normalizer.OpenCypher
  alias StreamingGraph.Cypher.StandingQueryLowering

  @fixture "test/fixtures/cypher_ast_port_open_cypher/tier0_standing_query.json"

  defp ast do
    @fixture |> File.read!() |> Jason.decode!() |> Map.fetch!("ast")
  end

  defp clauses(ast) do
    get_in(ast, [
      "statements",
      Access.at(0),
      "kind",
      "Query",
      "query",
      "kind",
      "Regular",
      "head",
      "kind",
      "clauses"
    ])
  end

  defp put_clauses(ast, clauses) do
    put_in(
      ast,
      [
        "statements",
        Access.at(0),
        "kind",
        "Query",
        "query",
        "kind",
        "Regular",
        "head",
        "kind",
        "clauses"
      ],
      clauses
    )
  end

  test "rejects non-map ast normalize" do
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query([])
  end

  test "rejects unexpected clause list shape" do
    a =
      ast()
      |> put_clauses([
        %{"kind" => %{"Match" => %{"pattern" => %{"parts" => []}, "where_clause" => nil}}}
      ])

    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(a)
  end

  test "rejects match missing path parts" do
    a = ast()
    [m, r] = clauses(a)
    m = put_in(m, ["kind", "Match", "pattern"], %{})
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects bad pattern part" do
    a = ast()
    [m, r] = clauses(a)
    m = put_in(m, ["kind", "Match", "pattern", "parts"], [%{"kind" => %{}}])
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects node missing variable name" do
    a = ast()
    [m, r] = clauses(a)
    parts = get_in(m, ["kind", "Match", "pattern", "parts"])

    bad = [
      %{
        "kind" => %{
          "path" => %{
            "kind" => %{
              "factors" => [
                %{
                  "kind" => %{
                    "Node" => %{
                      "variable" => nil,
                      "labels" => nil,
                      "properties" => nil,
                      "where_clause" => nil
                    }
                  }
                }
              ]
            }
          }
        }
      }
    ]

    m = put_in(m, ["kind", "Match", "pattern", "parts"], bad)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects node with labels" do
    a = ast()
    [m, r] = clauses(a)

    bad = [
      %{
        "kind" => %{
          "path" => %{
            "kind" => %{
              "factors" => [
                %{
                  "kind" => %{
                    "Node" => %{
                      "variable" => %{"kind" => %{"escaped" => false, "text" => "n"}},
                      "labels" => %{},
                      "properties" => nil,
                      "where_clause" => nil
                    }
                  }
                }
              ]
            }
          }
        }
      }
    ]

    m = put_in(m, ["kind", "Match", "pattern", "parts"], bad)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects relationship variable/properties" do
    a = ast()
    [m, r] = clauses(a)

    rel = %{
      "kind" => %{
        "Relationship" => %{
          "direction" => %{"kind" => "Right"},
          "labels" => %{"kind" => %{"Name" => %{"kind" => %{"escaped" => false, "text" => "R"}}}},
          "variable" => %{"kind" => %{"escaped" => false, "text" => "r"}},
          "properties" => nil,
          "where_clause" => nil,
          "legacy_quantifier" => nil,
          "graph_quantifier" => nil
        }
      }
    }

    node = fn n ->
      %{
        "kind" => %{
          "Node" => %{
            "variable" => %{"kind" => %{"escaped" => false, "text" => n}},
            "labels" => nil,
            "properties" => nil,
            "where_clause" => nil
          }
        }
      }
    end

    bad = [%{"kind" => %{"path" => %{"kind" => %{"factors" => [node.("a"), rel, node.("b")]}}}}]
    m = put_in(m, ["kind", "Match", "pattern", "parts"], bad)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects relationship with bad direction" do
    a = ast()
    [m, r] = clauses(a)

    rel = %{
      "kind" => %{
        "Relationship" => %{
          "direction" => %{"kind" => "Sideways"},
          "labels" => %{"kind" => %{"Name" => %{"kind" => %{"escaped" => false, "text" => "R"}}}},
          "variable" => nil,
          "properties" => nil,
          "where_clause" => nil,
          "legacy_quantifier" => nil,
          "graph_quantifier" => nil
        }
      }
    }

    node = fn n ->
      %{
        "kind" => %{
          "Node" => %{
            "variable" => %{"kind" => %{"escaped" => false, "text" => n}},
            "labels" => nil,
            "properties" => nil,
            "where_clause" => nil
          }
        }
      }
    end

    bad = [%{"kind" => %{"path" => %{"kind" => %{"factors" => [node.("a"), rel, node.("b")]}}}}]
    m = put_in(m, ["kind", "Match", "pattern", "parts"], bad)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects relationship with missing label" do
    a = ast()
    [m, r] = clauses(a)

    rel = %{
      "kind" => %{
        "Relationship" => %{
          "direction" => %{"kind" => "Right"},
          "labels" => nil,
          "variable" => nil,
          "properties" => nil,
          "where_clause" => nil,
          "legacy_quantifier" => nil,
          "graph_quantifier" => nil
        }
      }
    }

    node = fn n ->
      %{
        "kind" => %{
          "Node" => %{
            "variable" => %{"kind" => %{"escaped" => false, "text" => n}},
            "labels" => nil,
            "properties" => nil,
            "where_clause" => nil
          }
        }
      }
    end

    bad = [%{"kind" => %{"path" => %{"kind" => %{"factors" => [node.("a"), rel, node.("b")]}}}}]
    m = put_in(m, ["kind", "Match", "pattern", "parts"], bad)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects unknown path factor" do
    a = ast()
    [m, r] = clauses(a)
    bad = [%{"kind" => %{"path" => %{"kind" => %{"factors" => [%{"kind" => %{"Nope" => %{}}}]}}}}]
    m = put_in(m, ["kind", "Match", "pattern", "parts"], bad)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "rejects return not distinct id alias" do
    a = ast()
    [m, _r] = clauses(a)

    bad_return = %{
      "kind" => %{
        "Return" => %{
          "projection" => %{
            "quantifier" => %{"kind" => "All"},
            "items" => [],
            "order_by" => nil,
            "limit" => nil,
            "offset" => nil
          }
        }
      }
    }

    assert {:error, %Error{}} =
             OpenCypher.normalize_standing_query(put_clauses(a, [m, bad_return]))
  end

  test "rejects bad where predicate expression" do
    a = ast()
    [m, r] = clauses(a)

    bad_where = %{
      "kind" => %{
        "Binary" => %{
          "operator" => %{"kind" => "Or"},
          "left" => %{"kind" => %{"Literal" => %{"kind" => %{"Boolean" => true}}}},
          "right" => %{"kind" => %{"Literal" => %{"kind" => %{"Boolean" => true}}}}
        }
      }
    }

    m = put_in(m, ["kind", "Match", "where_clause"], bad_where)
    assert {:error, %Error{}} = OpenCypher.normalize_standing_query(put_clauses(a, [m, r]))
  end

  test "lowering rejects empty node patterns and bad where non-list" do
    n = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}]],
      where: :nope,
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{}} = StandingQueryLowering.lower(n)
  end

  test "lowering rejects unsupported predicate map" do
    n = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}]],
      where: [%{foo: 1}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{}} = StandingQueryLowering.lower(n)
  end

  test "lowering rejects patterns where elements are malformed (missing relationship node)" do
    n = %NormalizedStandingQuery{
      patterns: [
        [%{kind: :node, variable: "a"}, %{kind: :relationship, direction: :right, edge_type: "R"}]
      ],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{}} = StandingQueryLowering.lower(n)
  end
end
