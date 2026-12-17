defmodule StreamingGraph.Cypher.Normalizer.DecypherDefensiveMoreTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parsed

  defp parsed(ast), do: %Parsed{text: "q", ast: ast, parser: Fake}

  test "rejects non-distinct return" do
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
                                      "start" => %{"variable" => %{"name" => %{"name" => "n"}}},
                                      "chains" => []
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
                      "distinct" => false,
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

  test "rejects unsupported path element" do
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
                            "parts" => [%{"anonymous" => %{"element" => %{"Node" => %{}}}}]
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
end
