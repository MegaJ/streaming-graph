defmodule StreamingGraph.Cypher.Normalizer.Decypher do
  @moduledoc """
  Lowers decypher AST directly into `StreamingGraph.StandingQuery` for tier-0
  standing queries.

  This module understands only the small decypher AST shape used by tier-0
  standing queries. The AST is string-keyed (as decoded from the decypher
  port JSON), not Elixir structs.

  ## Expected shape (minimal)

  For a query like:

      MATCH (person:Person)-[:KNOWS]->(friend:Person)
      WHERE friend.name = "Alice"
      RETURN DISTINCT id(person) AS person_id

  the decypher AST fragments this module reads look like:

      # MATCH path part (single hop)
      %{
        "anonymous" => %{
          "element" => %{
            "Path" => %{
              "start" => %{"variable" => %{"name" => %{"name" => "person"}}},
              "chains" => [
                %{
                  "relationship" => %{
                    "direction" => "Right",
                    "detail" => %{"types" => %{"Static" => %{"name" => "KNOWS"}}}
                  },
                  "node" => %{"variable" => %{"name" => %{"name" => "friend"}}}
                }
              ]
            }
          }
        }
      }

      # WHERE predicate (property string equality)
      %{
        "Comparison" => %{
          "lhs" => %{
            "PropertyLookup" => %{
              "base" => %{"Variable" => %{"name" => %{"name" => "friend"}}},
              "property" => %{"name" => %{"name" => "name"}}
            }
          },
          "operators" => [["Eq", %{"Literal" => %{"String" => %{"value" => "Alice"}}}]]
        }
      }

      # RETURN item
      %{
        "alias" => %{"name" => %{"name" => "person_id"}},
        "expression" => %{
          "FunctionCall" => %{
            "name" => [%{"name" => "id"}],
            "arguments" => [%{"Variable" => %{"name" => %{"name" => "person"}}}]
          }
        }
      }
  """

  @behaviour StreamingGraph.Cypher.Normalizer.StandingQuery

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @doc """
  Converts a parsed decypher standing query directly into `StreamingGraph.StandingQuery`.
  """
  @impl StreamingGraph.Cypher.Normalizer.StandingQuery
  @spec normalize_standing_query(Parsed.t(), keyword()) ::
          {:ok, StandingQuery.t()} | {:error, Error.t()}
  def normalize_standing_query(%Parsed{ast: ast}, options \\ []) when is_map(ast) do
    with {:ok, single_part} <- single_part(ast),
         {:ok, match_clause} <- match_clause(single_part),
         {:ok, where_expression} <- fetch_required(match_clause, "where_clause", :unsupported),
         {:ok, return_clause} <- return_clause(single_part),
         {:ok, %{edges: edges, variables: variables}} <-
           extract_edges_and_variables(match_clause),
         {:ok, predicates} <- extract_predicates(where_expression),
         {:ok, %{result_name: result_name, result_variable: result_variable}} <-
           extract_return(return_clause),
         {:ok, root_subpattern_id} <- infer_root(edges, result_variable) do
      oriented = orient_edges(edges, root_subpattern_id)
      name = Keyword.get(options, :name, "tier0-standing-query")
      standing_query_id = Keyword.get(options, :standing_query_id, name)

      subpatterns = build_subpatterns(variables, predicates, oriented)
      parent_subpattern_ids = build_parent_subpattern_ids(oriented)

      {:ok,
       %StandingQuery{
         standing_query_id: standing_query_id,
         name: name,
         root_subpattern_id: root_subpattern_id,
         result_name: result_name,
         subpatterns: subpatterns,
         parent_subpattern_ids: parent_subpattern_ids
       }}
    end
  end

  defp build_subpatterns(variables, predicates, oriented) do
    Map.new(variables, fn variable ->
      child_requirements =
        oriented
        |> Map.get(variable, [])
        |> Enum.map(fn %{direction: direction, edge_type: edge_type, child: child} ->
          %ChildSubpatternRequirement{
            direction: direction,
            edge_type: edge_type,
            child_subpattern_id: child
          }
        end)

      {variable,
       %Subpattern{
         subpattern_id: variable,
         local_predicates: Map.get(predicates, variable, []),
         child_requirements: child_requirements
       }}
    end)
  end

  defp build_parent_subpattern_ids(oriented) do
    for {parent_id, requirements} <- oriented,
        %{child: child_id} <- requirements,
        into: %{} do
      {child_id, parent_id}
    end
  end

  defp single_part(ast) do
    with {:ok, statements} <- fetch_required(ast, "statements", :unsupported),
         [statement] <- statements,
         {:ok, body} <- fetch_required(statement, "body", :unsupported),
         {:ok, single_query} <- fetch_required(body, "SingleQuery", :unsupported),
         {:ok, kind} <- fetch_required(single_query, "kind", :unsupported),
         {:ok, single_part} <- fetch_required(kind, "SinglePart", :unsupported) do
      {:ok, single_part}
    else
      _ ->
        {:error,
         Error.new(:unsupported, "expected a single-part standing query", details: %{ast: ast})}
    end
  end

  defp match_clause(%{"clauses" => clauses}) when is_list(clauses) do
    case clauses do
      [%{"Reading" => %{"Match" => match_clause}} | _] ->
        {:ok, match_clause}

      _ ->
        {:error,
         Error.new(:unsupported, "expected MATCH as first clause", details: %{clauses: clauses})}
    end
  end

  defp return_clause(%{"body" => %{"Return" => return_clause}}), do: {:ok, return_clause}

  defp return_clause(other),
    do: {:error, Error.new(:unsupported, "expected RETURN clause", details: %{value: other})}

  defp extract_edges_and_variables(match_clause) do
    with {:ok, pattern} <- fetch_required(match_clause, "pattern", :unsupported),
         {:ok, parts} <- fetch_required(pattern, "parts", :unsupported) do
      parts
      |> Enum.reduce_while({:ok, %{edges: [], variables: MapSet.new()}}, &accumulate_path/2)
      |> case do
        {:ok, %{edges: edges, variables: variables}} ->
          {:ok, %{edges: edges, variables: MapSet.to_list(variables)}}

        error ->
          error
      end
    end
  end

  # Adds one path part's edges/variables into the accumulator.
  # Input:  a MATCH `parts` entry (a path pattern AST fragment)
  # Output: {:cont, {:ok, %{edges: edges, variables: variables_set}}} | {:halt, {:error, %Error{}}}
  defp accumulate_path(part, {:ok, accumulated}) do
    case extract_path(part) do
      {:ok, path} ->
        {:cont,
         {:ok,
          %{
            edges: accumulated.edges ++ path.edges,
            variables: MapSet.union(accumulated.variables, path.variables)
          }}}

      {:error, _} = error ->
        {:halt, error}
    end
  end

  # Extracts a simple path into edges and the variables it mentions.
  #
  # Input (AST fragment):
  #   %{"anonymous" => %{"element" => %{"Path" => %{
  #     "start" => <node "person">,
  #     "chains" => [<relationship :KNOWS, Right, node "friend">]
  #   }}}}
  #
  # Output:
  #   {:ok,
  #    %{edges: [%{left: "person", right: "friend", direction_from_left: :outgoing, edge_type: "KNOWS"}],
  #      variables: #MapSet<["friend", "person"]>}}
  defp extract_path(%{
         "anonymous" => %{"element" => %{"Path" => %{"start" => start, "chains" => chains}}}
       }) do
    with {:ok, start_name} <- node_variable(start) do
      initial = %{current: start_name, edges: [], variables: MapSet.new([start_name])}

      case Enum.reduce_while(chains, {:ok, initial}, &accumulate_chain/2) do
        {:ok, state} -> {:ok, %{edges: state.edges, variables: state.variables}}
        error -> error
      end
    end
  end

  defp extract_path(other),
    do:
      {:error, Error.new(:unsupported, "expected simple path pattern", details: %{value: other})}

  # Extends a path with one relationship chain element.
  #
  # Input:  chain like %{ "relationship" => <Right :KNOWS>, "node" => <"friend"> }
  #         state %{current: "person", edges: [], variables: #MapSet<["person"]>}
  # Output: {:cont, {:ok, %{current: "friend", edges: [edge], variables: #MapSet<["friend","person"]>}}}
  defp accumulate_chain(chain, {:ok, state}) do
    with {:ok, edge_type, direction} <- relationship(chain),
         {:ok, next_name} <- node_variable(Map.get(chain, "node")) do
      edge = %{
        left: state.current,
        right: next_name,
        direction_from_left: direction,
        edge_type: edge_type
      }

      {:cont,
       {:ok,
        %{
          current: next_name,
          edges: state.edges ++ [edge],
          variables: MapSet.put(state.variables, next_name)
        }}}
    else
      {:error, _} = error -> {:halt, error}
    end
  end

  # Reads a node variable name from a MATCH node AST fragment.
  #
  # Input:  %{"variable" => %{"name" => %{"name" => "person"}}, ...}
  # Output: {:ok, "person"} | {:error, %Error{}}
  defp node_variable(%{"variable" => %{"name" => %{"name" => name}}}) when is_binary(name),
    do: {:ok, name}

  defp node_variable(other),
    do:
      {:error, Error.new(:unsupported, "expected named node variable", details: %{value: other})}

  # Reads a typed relationship's edge type and direction from a chain AST fragment.
  #
  # Input:
  #   %{"relationship" => %{"direction" => "Right",
  #     "detail" => %{"types" => %{"Static" => %{"name" => "KNOWS"}}}}}
  #
  # Output:
  #   {:ok, "KNOWS", :outgoing}   # Right means left -> right
  #   {:ok, "KNOWS", :incoming}   # Left  means left <- right
  defp relationship(%{
         "relationship" => %{
           "direction" => direction,
           "detail" => %{"types" => %{"Static" => %{"name" => edge_type}}}
         }
       })
       when is_binary(edge_type) do
    case direction do
      "Left" ->
        {:ok, edge_type, :incoming}

      "Right" ->
        {:ok, edge_type, :outgoing}

      _ ->
        {:error,
         Error.new(:unsupported, "unsupported relationship direction",
           details: %{
             direction: direction
           }
         )}
    end
  end

  defp relationship(other),
    do: {:error, Error.new(:unsupported, "expected typed relationship", details: %{value: other})}

  # Flattens a WHERE expression into per-variable local predicates.
  #
  # Input:  a decypher WHERE AST expression (possibly nested BinaryOp/And)
  # Output: {:ok, %{"friend" => [{:property_equals, "name", "Alice"}]}} | {:error, %Error{}}
  defp extract_predicates(expression) do
    expression
    |> flatten_and()
    |> Enum.reduce_while({:ok, %{}}, fn expression, {:ok, accumulated_predicates} ->
      case predicate(expression) do
        {:ok, %{variable: variable, predicate: predicate}} ->
          {:cont,
           {:ok, Map.update(accumulated_predicates, variable, [predicate], &(&1 ++ [predicate]))}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Orients path edges away from the root so each node knows its child requirements.
  #
  # Input:
  #   edges = [%{left: "person", right: "friend", direction_from_left: :outgoing, edge_type: "KNOWS"}]
  #   root  = "person"
  #
  # Output:
  #   %{"person" => [%{direction: :outgoing, edge_type: "KNOWS", child: "friend"}]}
  defp orient_edges(edges, root) do
    adjacency =
      Enum.reduce(edges, %{}, fn edge, adjacency_so_far ->
        adjacency_so_far
        |> Map.update(edge.left, [edge], &(&1 ++ [edge]))
        |> Map.update(edge.right, [edge], &(&1 ++ [edge]))
      end)

    walk_edges(%{adjacency: adjacency, frontier: [root], seen: MapSet.new([root]), oriented: %{}})
  end

  # Breadth-first walk from root, orienting edges away from the root.
  #
  # Input edges (undirected as stored):
  #   [%{left: "person", right: "friend", direction_from_left: :outgoing, edge_type: "KNOWS"}]
  # Root: "person"
  #
  # Output:
  #   %{"person" => [%{direction: :outgoing, edge_type: "KNOWS", child: "friend"}]}
  defp walk_edges(%{frontier: []} = state), do: state.oriented

  defp walk_edges(%{frontier: [current | rest]} = state) do
    visited =
      state.adjacency
      |> Map.get(current, [])
      |> Enum.reduce(
        %{newly_seen: [], seen: state.seen, oriented: state.oriented},
        fn edge, accumulator -> visit_edge(edge, current, accumulator) end
      )

    walk_edges(%{
      state
      | frontier: rest ++ Enum.reverse(visited.newly_seen),
        seen: visited.seen,
        oriented: visited.oriented
    })
  end

  # Adds one unseen neighbor to the frontier and records its oriented requirement.
  defp visit_edge(edge, current, accumulator) do
    other = if edge.left == current, do: edge.right, else: edge.left

    if MapSet.member?(accumulator.seen, other) do
      accumulator
    else
      requirement = %{
        direction: edge_direction(edge, current),
        edge_type: edge.edge_type,
        child: other
      }

      %{
        newly_seen: [other | accumulator.newly_seen],
        seen: MapSet.put(accumulator.seen, other),
        oriented: Map.update(accumulator.oriented, current, [requirement], &(&1 ++ [requirement]))
      }
    end
  end

  # Returns edge direction as seen from `current` toward the other endpoint.
  #
  # Example: edge left="person", right="friend", direction_from_left=:outgoing
  #   edge_direction(edge, "person") => :outgoing  (person -[:KNOWS]-> friend)
  #   edge_direction(edge, "friend") => :incoming  (friend <-[:KNOWS]- person)
  defp edge_direction(edge, current) do
    case {edge.left == current, edge.direction_from_left} do
      {true, :outgoing} -> :outgoing
      {true, :incoming} -> :incoming
      {false, :outgoing} -> :incoming
      {false, :incoming} -> :outgoing
    end
  end

  # Flattens nested AND nodes into a list of conjuncts.
  #
  # Input:  %{"BinaryOp" => %{"op" => "And", "lhs" => <cmp1>, "rhs" => <cmp2>}}
  # Output: [<cmp1>, <cmp2>]
  defp flatten_and(%{"BinaryOp" => %{"op" => "And", "lhs" => lhs, "rhs" => rhs}}),
    do: flatten_and(lhs) ++ flatten_and(rhs)

  defp flatten_and(other), do: [other]

  # Converts one supported WHERE comparison into a local predicate tuple.
  #
  # Input (AST fragment):
  #   friend.name = "Alice"
  #   => %{"Comparison" => %{
  #        "lhs" => %{"PropertyLookup" => %{
  #          "base" => %{"Variable" => %{"name" => %{"name" => "friend"}}},
  #          "property" => %{"name" => %{"name" => "name"}}}},
  #        "operators" => [["Eq", %{"Literal" => %{"String" => %{"value" => "Alice"}}}]]}}
  #
  # Output: {:ok, %{variable: "friend", predicate: {:property_equals, "name", "Alice"}}}
  defp predicate(%{
         "Comparison" => %{
           "lhs" => %{
             "PropertyLookup" => %{
               "base" => %{"Variable" => %{"name" => %{"name" => variable}}},
               "property" => %{"name" => %{"name" => property}}
             }
           },
           "operators" => [["Eq", %{"Literal" => %{"String" => %{"value" => value}}}]]
         }
       })
       when is_binary(variable) and is_binary(property) and is_binary(value) do
    {:ok, %{variable: variable, predicate: {:property_equals, property, value}}}
  end

  defp predicate(other) do
    {:error,
     Error.new(
       :unsupported,
       "only AND of property string equality predicates are supported",
       details: %{expression: other}
     )}
  end

  # Extracts the tier-0 RETURN shape: DISTINCT id(var) AS alias.
  #
  # Input (AST fragment):
  #   %{"distinct" => true, "items" => [
  #     %{"alias" => %{"name" => %{"name" => "person_id"}},
  #       "expression" => %{"FunctionCall" => %{"name" => [%{"name" => "id"}],
  #         "arguments" => [%{"Variable" => %{"name" => %{"name" => "person"}}}]}}}
  #   ]}
  #
  # Output: {:ok, %{result_name: "person_id", result_variable: "person"}}
  defp extract_return(%{"distinct" => true, "items" => [item]}) do
    with {:ok, alias_name} <- return_alias(item),
         {:ok, variable} <- return_variable(item) do
      {:ok, %{result_name: alias_name, result_variable: variable}}
    end
  end

  defp extract_return(other),
    do:
      {:error,
       Error.new(:unsupported, "expected RETURN DISTINCT id(variable) AS alias",
         details: %{value: other}
       )}

  # Input: return item map. Output: {:ok, alias_name}
  defp return_alias(%{"alias" => %{"name" => %{"name" => name}}}) when is_binary(name),
    do: {:ok, name}

  defp return_alias(_), do: {:error, Error.new(:unsupported, "RETURN item must have alias")}

  # Input: return item map containing id(variable). Output: {:ok, variable_name}
  defp return_variable(%{
         "expression" => %{
           "FunctionCall" => %{
             "name" => [%{"name" => "id"}],
             "arguments" => [%{"Variable" => %{"name" => %{"name" => variable}}}]
           }
         }
       })
       when is_binary(variable), do: {:ok, variable}

  defp return_variable(_),
    do: {:error, Error.new(:unsupported, "RETURN expression must be id(variable)")}

  defp infer_root(_edges, result_variable), do: {:ok, result_variable}

  defp fetch_required(map, key, kind) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, Error.new(kind, "missing #{key} in decypher AST", details: %{key: key})}
    end
  end
end
