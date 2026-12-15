defmodule StreamingGraph.Cypher.Normalizer.ErrorCasesTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.OpenCypher

  defp base(clauses) do
    %{
      "statements" => [
        %{
          "kind" => %{
            "Query" => %{
              "query" => %{
                "kind" => %{
                  "Regular" => %{"head" => %{"kind" => %{"clauses" => clauses}}}
                }
              }
            }
          }
        }
      ]
    }
  end

  defp node_factor(name) do
    %{
      "kind" => %{
        "Node" => %{
          "variable" => %{"kind" => %{"escaped" => false, "text" => name}},
          "labels" => nil,
          "properties" => nil,
          "where_clause" => nil
        }
      }
    }
  end

  defp rel(direction, type, extra \\ %{}) do
    Map.merge(
      %{
        "kind" => %{
          "Relationship" => %{
            "direction" => %{"kind" => direction},
            "labels" => %{
              "kind" => %{"Name" => %{"kind" => %{"escaped" => false, "text" => type}}}
            },
            "variable" => nil,
            "properties" => nil,
            "where_clause" => nil,
            "legacy_quantifier" => nil,
            "graph_quantifier" => nil
          }
        }
      },
      extra
    )
  end

  defp where_eq(var \\ "a") do
    %{
      "kind" => %{
        "Binary" => %{
          "operator" => %{"kind" => "Equal"},
          "left" => %{
            "kind" => %{
              "Property" => %{
                "expression" => %{
                  "kind" => %{"Variable" => %{"kind" => %{"escaped" => false, "text" => var}}}
                },
                "key" => %{"kind" => %{"escaped" => false, "text" => "type"}}
              }
            }
          },
          "right" => %{"kind" => %{"Literal" => %{"kind" => %{"String" => %{"value" => "X"}}}}}
        }
      }
    }
  end

  defp return_clause(var \\ "a") do
    %{
      "kind" => %{
        "Return" => %{
          "projection" => %{
            "quantifier" => %{"kind" => "Distinct"},
            "items" => [
              %{
                "kind" => %{
                  "Expression" => %{
                    "alias" => %{"kind" => %{"escaped" => false, "text" => "#{var}Id"}},
                    "expression" => %{
                      "kind" => %{
                        "Function" => %{
                          "name" => %{
                            "parts" => [%{"kind" => %{"escaped" => false, "text" => "id"}}]
                          },
                          "arguments" => [
                            %{
                              "kind" => %{
                                "Variable" => %{"kind" => %{"escaped" => false, "text" => var}}
                              }
                            }
                          ],
                          "quantifier" => nil
                        }
                      }
                    }
                  }
                }
              }
            ],
            "order_by" => nil,
            "limit" => nil,
            "offset" => nil
          }
        }
      }
    }
  end

  test "rejects where missing" do
    ast =
      base([
        %{
          "kind" => %{
            "Match" => %{
              "pattern" => %{
                "parts" => [
                  %{"kind" => %{"path" => %{"kind" => %{"factors" => [node_factor("a")]}}}}
                ]
              },
              "where_clause" => nil
            }
          }
        },
        return_clause()
      ])

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(ast)
  end

  test "rejects wrong return function" do
    bad_return = %{
      "kind" => %{
        "Return" => %{
          "projection" => %{
            "quantifier" => %{"kind" => "Distinct"},
            "items" => [
              %{
                "kind" => %{
                  "Expression" => %{
                    "alias" => %{"kind" => %{"escaped" => false, "text" => "x"}},
                    "expression" => %{
                      "kind" => %{
                        "Function" => %{
                          "name" => %{
                            "parts" => [%{"kind" => %{"escaped" => false, "text" => "foo"}}]
                          },
                          "arguments" => [
                            %{
                              "kind" => %{
                                "Variable" => %{"kind" => %{"escaped" => false, "text" => "a"}}
                              }
                            }
                          ],
                          "quantifier" => nil
                        }
                      }
                    }
                  }
                }
              }
            ],
            "order_by" => nil,
            "limit" => nil,
            "offset" => nil
          }
        }
      }
    }

    ast =
      base([
        %{
          "kind" => %{
            "Match" => %{
              "pattern" => %{
                "parts" => [
                  %{"kind" => %{"path" => %{"kind" => %{"factors" => [node_factor("a")]}}}}
                ]
              },
              "where_clause" => where_eq()
            }
          }
        },
        bad_return
      ])

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(ast)
  end

  test "rejects unsupported where operator" do
    bad_where = %{
      "kind" => %{
        "Binary" => %{
          "operator" => %{"kind" => "LessThan"},
          "left" => %{
            "kind" => %{"Variable" => %{"kind" => %{"escaped" => false, "text" => "a"}}}
          },
          "right" => %{"kind" => %{"Literal" => %{"kind" => %{"String" => %{"value" => "X"}}}}}
        }
      }
    }

    ast =
      base([
        %{
          "kind" => %{
            "Match" => %{
              "pattern" => %{
                "parts" => [
                  %{"kind" => %{"path" => %{"kind" => %{"factors" => [node_factor("a")]}}}}
                ]
              },
              "where_clause" => bad_where
            }
          }
        },
        return_clause()
      ])

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(ast)
  end
end
