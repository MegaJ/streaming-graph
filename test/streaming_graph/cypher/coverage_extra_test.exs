defmodule StreamingGraph.Cypher.CoverageExtraTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "parse_and_lower_standing_query propagates parse errors" do
    assert {:error, %Error{kind: :syntax}} = Cypher.parse_and_lower_standing_query("RETURN;")
  end

  test "normalizer rejects missing return alias" do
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
                      "distinct" => true,
                      "items" => [
                        %{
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

    assert {:error, %Error{kind: :unsupported}} =
             Decypher.normalize_standing_query(%Parsed{text: "q", ast: ast, parser: Fake})
  end

  test "parser maps non-object json response", %{} do
    # covered by fake executable tests; keep a direct call for manifest build path
    assert {:error, %Error{kind: :port}} =
             DecypherPort.parse("RETURN 1", manifest_path: "/nope/Cargo.toml")
  end

  test "normalizer handles multiple predicates on same variable" do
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
                            "BinaryOp" => %{
                              "op" => "And",
                              "lhs" => %{
                                "Comparison" => %{
                                  "lhs" => %{
                                    "PropertyLookup" => %{
                                      "base" => %{"Variable" => %{"name" => %{"name" => "n"}}},
                                      "property" => %{"name" => %{"name" => "a"}}
                                    }
                                  },
                                  "operators" => [
                                    ["Eq", %{"Literal" => %{"String" => %{"value" => "x"}}}]
                                  ]
                                }
                              },
                              "rhs" => %{
                                "Comparison" => %{
                                  "lhs" => %{
                                    "PropertyLookup" => %{
                                      "base" => %{"Variable" => %{"name" => %{"name" => "n"}}},
                                      "property" => %{"name" => %{"name" => "b"}}
                                    }
                                  },
                                  "operators" => [
                                    ["Eq", %{"Literal" => %{"String" => %{"value" => "y"}}}]
                                  ]
                                }
                              }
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
                          "alias" => %{"name" => %{"name" => "id"}},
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

    assert {:ok, normalized} =
             Decypher.normalize_standing_query(%Parsed{text: "q", ast: ast, parser: Fake})

    assert [%{id: "n", local_predicates: [p1, p2]}] = normalized.subpatterns
    assert p1 == {:property_equals, "a", "x"}
    assert p2 == {:property_equals, "b", "y"}
  end

  test "normalizer rejects bad match clause shape" do
    ast = %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{
                "SinglePart" => %{
                  "clauses" => "nope",
                  "body" => %{"Return" => %{"distinct" => true, "items" => []}}
                }
              }
            }
          }
        }
      ]
    }

    assert {:error, %Error{kind: :unsupported, message: "expected MATCH clause"}} =
             Decypher.normalize_standing_query(%Parsed{text: "q", ast: ast, parser: Fake})
  end

  test "normalizer rejects bad relationship shape" do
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
                                      "chains" => [
                                        %{
                                          "relationship" => %{
                                            "direction" => "Right",
                                            "detail" => %{}
                                          },
                                          "node" => %{"variable" => %{"name" => %{"name" => "m"}}}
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
                          "alias" => %{"name" => %{"name" => "id"}},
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

    assert {:error, %Error{kind: :unsupported, message: "expected typed relationship"}} =
             Decypher.normalize_standing_query(%Parsed{text: "q", ast: ast, parser: Fake})
  end
end
