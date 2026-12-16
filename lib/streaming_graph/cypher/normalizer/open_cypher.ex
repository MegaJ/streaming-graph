defmodule StreamingGraph.Cypher.Normalizer.OpenCypher do
  @moduledoc """
  Translates the open-cypher port's native AST map into the tiny tier-0
  normalized standing-query form.

  This module is the only place that should understand the open-cypher AST
  shape for this slice.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalized.StandingQuery, as: NormalizedStandingQuery

  @spec normalize_standing_query(map()) ::
          {:ok, NormalizedStandingQuery.t()} | {:error, Error.t()}
  def normalize_standing_query(ast) when is_map(ast) do
    with {:ok, clauses} <- extract_clauses(ast),
         {:ok, match_clause, where_clause, return_clause} <- pick_standing_query_clauses(clauses),
         {:ok, patterns} <- normalize_match_patterns(match_clause),
         {:ok, where} <- normalize_where(where_clause),
         {:ok, return_spec} <- normalize_return(return_clause) do
      {:ok, %NormalizedStandingQuery{patterns: patterns, where: where, return: return_spec}}
    end
  end

  def normalize_standing_query(_ast) do
    unsupported("open-cypher AST must be a map")
  end

  defp extract_clauses(ast) do
    case ast do
      %{
        "statements" => [
          %{
            "kind" => %{
              "Query" => %{
                "query" => %{
                  "kind" => %{"Regular" => %{"head" => %{"kind" => %{"clauses" => clauses}}}}
                }
              }
            }
          }
        ]
      }
      when is_list(clauses) ->
        {:ok, clauses}

      _other ->
        unsupported("expected a single regular query statement")
    end
  end

  defp pick_standing_query_clauses([
         %{"kind" => %{"Match" => match_clause}},
         %{"kind" => %{"Return" => return_clause}}
       ]) do
    {:ok, match_clause, Map.get(match_clause, "where_clause"), return_clause}
  end

  defp pick_standing_query_clauses(_clauses) do
    unsupported("standing query must be MATCH ... WHERE ... RETURN DISTINCT id(var) AS alias")
  end

  defp normalize_match_patterns(%{"pattern" => %{"parts" => parts}}) when is_list(parts) do
    parts
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case normalize_pattern_part(part) do
        {:ok, pattern} -> {:cont, {:ok, acc ++ [pattern]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp normalize_match_patterns(_match_clause),
    do: unsupported("MATCH pattern is missing path parts")

  defp normalize_pattern_part(%{"kind" => %{"path" => %{"kind" => %{"factors" => factors}}}})
       when is_list(factors) do
    factors
    |> Enum.reduce_while({:ok, []}, fn factor, {:ok, acc} ->
      case normalize_factor(factor) do
        {:ok, element} -> {:cont, {:ok, acc ++ [element]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp normalize_pattern_part(_part), do: unsupported("MATCH pattern part must be a simple path")

  defp normalize_factor(%{
         "kind" => %{
           "Node" => %{
             "variable" => variable,
             "labels" => nil,
             "properties" => nil,
             "where_clause" => nil
           }
         }
       }) do
    case variable_name(variable) do
      {:ok, name} -> {:ok, %{kind: :node, variable: name}}
      :error -> unsupported("MATCH nodes must have a variable name")
    end
  end

  defp normalize_factor(%{"kind" => %{"Node" => %{}}}) do
    unsupported("MATCH nodes may only be plain named nodes in tier-0 standing queries")
  end

  defp normalize_factor(%{
         "kind" => %{
           "Relationship" => %{
             "direction" => %{"kind" => direction},
             "labels" => labels,
             "variable" => nil,
             "properties" => nil,
             "where_clause" => nil,
             "legacy_quantifier" => nil,
             "graph_quantifier" => nil
           }
         }
       }) do
    with {:ok, direction} <- normalize_direction(direction),
         {:ok, edge_type} <- normalize_relationship_label(labels) do
      {:ok, %{kind: :relationship, direction: direction, edge_type: edge_type}}
    end
  end

  defp normalize_factor(%{"kind" => %{"Relationship" => %{}}}) do
    unsupported(
      "relationships must be simple typed edges without variables/properties/quantifiers"
    )
  end

  defp normalize_factor(_factor), do: unsupported("MATCH path contains an unsupported element")

  defp normalize_direction("Left"), do: {:ok, :left}
  defp normalize_direction("Right"), do: {:ok, :right}
  defp normalize_direction("None"), do: {:ok, :none}
  defp normalize_direction(_other), do: unsupported("relationship direction is not supported")

  defp normalize_relationship_label(%{"kind" => %{"Name" => name}}) do
    case variable_name(name) do
      {:ok, edge_type} -> {:ok, edge_type}
      :error -> unsupported("relationship type label must be a plain name")
    end
  end

  defp normalize_relationship_label(_labels),
    do: unsupported("relationships must have exactly one type label")

  defp normalize_where(nil), do: unsupported("standing query must include a WHERE clause")

  defp normalize_where(expression) do
    expression
    |> flatten_and()
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case normalize_where_predicate(item) do
        {:ok, predicate} -> {:cont, {:ok, acc ++ [predicate]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp flatten_and(%{
         "kind" => %{
           "Binary" => %{"operator" => %{"kind" => "And"}, "left" => left, "right" => right}
         }
       }) do
    flatten_and(left) ++ flatten_and(right)
  end

  defp flatten_and(other), do: [other]

  defp normalize_where_predicate(%{
         "kind" => %{
           "Binary" => %{
             "operator" => %{"kind" => "Equal"},
             "left" => %{"kind" => %{"Property" => %{"expression" => expression, "key" => key}}},
             "right" => %{
               "kind" => %{"Literal" => %{"kind" => %{"String" => %{"value" => value}}}}
             }
           }
         }
       }) do
    with {:ok, variable} <- normalize_variable_expression(expression),
         {:ok, property} <- variable_name(key),
         true <- is_binary(value) do
      {:ok, %{variable: variable, property: property, value: value}}
    else
      _other -> unsupported("WHERE predicates must be variable.property = \"literal\"")
    end
  end

  defp normalize_where_predicate(_other) do
    unsupported("WHERE must be a conjunction of variable.property = \"literal\" predicates")
  end

  defp normalize_return(%{
         "projection" => %{
           "quantifier" => %{"kind" => "Distinct"},
           "items" => [
             %{
               "kind" => %{
                 "Expression" => %{
                   "alias" => alias_name,
                   "expression" => %{
                     "kind" => %{
                       "Function" => %{
                         "name" => %{"parts" => [function_name]},
                         "arguments" => [argument],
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
       }) do
    with {:ok, "id"} <- variable_name(function_name),
         {:ok, variable} <- normalize_variable_expression(argument),
         {:ok, alias_name} <- variable_name(alias_name) do
      {:ok, %{variable: variable, alias: alias_name}}
    else
      _other -> unsupported("RETURN must be DISTINCT id(var) AS alias")
    end
  end

  defp normalize_return(_return_clause),
    do: unsupported("RETURN must be DISTINCT id(var) AS alias")

  defp normalize_variable_expression(%{"kind" => %{"Variable" => variable}}),
    do: variable_name(variable)

  defp normalize_variable_expression(_other), do: :error

  defp variable_name(%{"kind" => %{"escaped" => false, "text" => text}}) when is_binary(text),
    do: {:ok, text}

  defp variable_name(_other), do: :error

  defp unsupported(message) do
    {:error, Error.new(:unsupported_standing_query_shape, message, %{parser: :open_cypher})}
  end
end
