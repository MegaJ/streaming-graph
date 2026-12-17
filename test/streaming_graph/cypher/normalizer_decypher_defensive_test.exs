defmodule StreamingGraph.Cypher.Normalizer.DecypherDefensiveTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parsed

  defp parsed(ast), do: %Parsed{text: "q", ast: ast, parser: Fake}

  test "rejects missing statements key" do
    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed(%{}))
  end

  test "rejects unsupported node shape" do
    ast = %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{
                "SinglePart" => %{
                  "clauses" => [
                    %{
                      "Reading" => %{
                        "Match" => %{
                          "pattern" => %{
                            "parts" => [
                              %{
                                "anonymous" => %{
                                  "element" => %{
                                    "Path" => %{"start" => %{"bad" => 1}, "chains" => []}
                                  }
                                }
                              }
                            ]
                          },
                          "where_clause" => %{
                            "Comparison" => %{
                              "lhs" => %{
                                "PropertyLookup" => %{
                                  "base" => %{"Variable" => %{"name" => %{"name" => "n"}}},
                                  "property" => %{"name" => %{"name" => "type"}}
                                }
                              },
                              "operators" => [
                                ["Eq", %{"Literal" => %{"String" => %{"value" => "X"}}}]
                              ]
                            }
                          }
                        }
                      }
                    }
                  ],
                  "body" => %{
                    "Return" => %{
                      "distinct" => true,
                      "items" => [
                        %{
                          "alias" => %{"name" => %{"name" => "nId"}},
                          "expression" => %{
                            "FunctionCall" => %{
                              "name" => [%{"name" => "id"}],
                              "arguments" => [%{"Variable" => %{"name" => %{"name" => "n"}}}]
                            }
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }
          }
        }
      ]
    }

    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed(ast))
  end

  test "rejects unsupported relationship direction" do
    ast = %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{
                "SinglePart" => %{
                  "clauses" => [
                    %{
                      "Reading" => %{
                        "Match" => %{
                          "pattern" => %{
                            "parts" => [
                              %{
                                "anonymous" => %{
                                  "element" => %{
                                    "Path" => %{
                                      "start" => %{"variable" => %{"name" => %{"name" => "a"}}},
                                      "chains" => [
                                        %{
                                          "relationship" => %{
                                            "direction" => "Sideways",
                                            "detail" => %{
                                              "types" => %{"Static" => %{"name" => "R"}}
                                            }
                                          },
                                          "node" => %{"variable" => %{"name" => %{"name" => "b"}}}
                                        }
                                      ]
                                    }
                                  }
                                }
                              }
                            ]
                          },
                          "where_clause" => %{
                            "Comparison" => %{
                              "lhs" => %{
                                "PropertyLookup" => %{
                                  "base" => %{"Variable" => %{"name" => %{"name" => "a"}}},
                                  "property" => %{"name" => %{"name" => "type"}}
                                }
                              },
                              "operators" => [
                                ["Eq", %{"Literal" => %{"String" => %{"value" => "X"}}}]
                              ]
                            }
                          }
                        }
                      }
                    }
                  ],
                  "body" => %{
                    "Return" => %{
                      "distinct" => true,
                      "items" => [
                        %{
                          "alias" => %{"name" => %{"name" => "aId"}},
                          "expression" => %{
                            "FunctionCall" => %{
                              "name" => [%{"name" => "id"}],
                              "arguments" => [%{"Variable" => %{"name" => %{"name" => "a"}}}]
                            }
                          }
                        }
                      ]
                    }
                  }
                }
              }
            }
          }
        }
      ]
    }

    assert {:error, %Error{kind: :unsupported}} = Decypher.normalize_standing_query(parsed(ast))
  end
end
