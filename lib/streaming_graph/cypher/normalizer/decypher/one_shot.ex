defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShot do
  @moduledoc """
  Lowers a decypher AST into a `StreamingGraph.OneShot.Plan` for tier-0
  one-shot queries (docs/ARCHITECTURE.md sections 9 and 10.5).

  The AST is string-keyed (as decoded from the decypher port JSON), not Elixir
  structs; path, node, and relationship lowering is shared with the
  standing-query normalizer through `Normalizer.Decypher.Pattern`, and
  expression lowering through `Normalizer.Decypher.Expression`.

  In this slice (M6.5) the lowering supports single-part queries made of
  `MATCH`, `WHERE`, and `RETURN [DISTINCT]`; `SET`, `CREATE`, and `WITH` are
  named and rejected with `kind: :unsupported` until M6.6. Nothing a rule in
  section 10.5 cannot represent is dropped silently.
  """

  @behaviour StreamingGraph.Cypher.Normalizer.OneShot

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher.Ast
  alias StreamingGraph.Cypher.Normalizer.Decypher.Pattern
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.OneShot.Plan

  # Names the construct a clause map stands for, for error messages.
  @reading_clause_names %{
    "Match" => "MATCH",
    "Unwind" => "UNWIND",
    "InQueryCall" => "CALL",
    "CallSubquery" => "CALL"
  }

  @updating_clause_names %{
    "Set" => "SET",
    "Create" => "CREATE",
    "Merge" => "MERGE",
    "Delete" => "DELETE",
    "Remove" => "REMOVE"
  }

  @typedoc """
  The lowered MATCH patterns: the edges in text order, the variables in
  first-appearance order, and the (variable, label) items that become
  has_label filters.
  """
  @type patterns :: %{
          edges: [Pattern.edge()],
          variable_order: [String.t()],
          label_items: [{String.t(), String.t()}]
        }

  @doc """
  Converts a parsed decypher one-shot query into `StreamingGraph.OneShot.Plan`.
  """
  @impl StreamingGraph.Cypher.Normalizer.OneShot
  @spec normalize_one_shot_query(Parsed.t(), keyword()) ::
          {:ok, Plan.t()} | {:error, Error.t()}
  def normalize_one_shot_query(%Parsed{ast: ast}, options \\ []) when is_map(ast) do
    with {:ok, body} <- Ast.single_statement_body(ast),
         {:ok, part} <- single_part(body) do
      lower_single_part(part, options)
    end
  end

  # Reads the SinglePart kind of a single query; multi-part queries (WITH) and
  # unions are named and rejected.
  @spec single_part(term()) :: {:ok, term()} | {:error, Error.t()}
  defp single_part(%{"SingleQuery" => %{"kind" => %{"SinglePart" => part}}}), do: {:ok, part}

  defp single_part(%{"SingleQuery" => %{"kind" => %{"MultiPart" => _}}}),
    do: unsupported("WITH clauses")

  defp single_part(%{"Union" => _}), do: unsupported("UNION queries")

  defp single_part(%{"Composite" => _}), do: unsupported("UNION queries")

  defp single_part(other),
    do:
      {:error,
       Error.new(:unsupported, "expected a single-part one-shot query", details: %{value: other})}

  # Walks the clauses in query order, collecting the MATCH clauses; every
  # other clause kind is named and rejected (rule 2 of section 10.5).
  @spec collect_match_clauses(term()) :: {:ok, [term()]} | {:error, Error.t()}
  defp collect_match_clauses(clauses) do
    Enum.reduce_while(clauses, {:ok, []}, fn clause, {:ok, matches_so_far} ->
      case collect_clause(clause) do
        {:ok, match} ->
          {:cont, {:ok, matches_so_far ++ [match]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Reads one clause map: a non-optional MATCH is collected, every other clause
  # kind is named and rejected.
  @spec collect_clause(term()) :: {:ok, term()} | {:error, Error.t()}
  defp collect_clause(%{"Reading" => %{"Match" => %{"optional" => false} = match}}),
    do: {:ok, match}

  defp collect_clause(%{"Reading" => %{"Match" => _}}), do: unsupported("OPTIONAL MATCH clauses")

  defp collect_clause(%{"Reading" => reading}) do
    [{key, _value}] = Map.to_list(reading)
    unsupported(construct_name(@reading_clause_names, key) <> " clauses")
  end

  defp collect_clause(%{"Updating" => updating}) do
    [{key, _value}] = Map.to_list(updating)
    unsupported(construct_name(@updating_clause_names, key) <> " clauses")
  end

  defp collect_clause(other),
    do: {:error, Error.new(:unsupported, "expected a Cypher clause", details: %{value: other})}

  # Returns the construct name for a clause key, or the key itself when no
  # friendlier name is known.
  @spec construct_name(map(), String.t()) :: String.t()
  defp construct_name(names, key), do: Map.get(names, key, key)

  # Checks the RETURN clause's shape; ORDER BY, SKIP, LIMIT, GROUP BY, and
  # RETURN * are named and rejected. The items lower into the project step.
  @spec check_return_shape(term()) :: :ok | {:error, Error.t()}
  defp check_return_shape(%{"star" => true}), do: unsupported("RETURN *")

  defp check_return_shape(%{"group_by" => group_by}) when not is_nil(group_by),
    do: unsupported("GROUP BY")

  defp check_return_shape(%{"order" => order}) when not is_nil(order), do: unsupported("ORDER BY")

  defp check_return_shape(%{"skip" => skip}) when not is_nil(skip), do: unsupported("SKIP")

  defp check_return_shape(%{"limit" => limit}) when not is_nil(limit), do: unsupported("LIMIT")

  defp check_return_shape(_return), do: :ok

  # Builds the plan from the collected MATCH clauses and the RETURN clause.
  @spec lower_single_part(term(), keyword()) :: {:ok, Plan.t()} | {:error, Error.t()}
  defp lower_single_part(%{"clauses" => clauses, "body" => body}, _options) do
    with {:ok, matches} <- collect_match_clauses(clauses),
         {:ok, patterns} <- lower_patterns(matches),
         {:ok, return} <- return_clause(body),
         :ok <- check_return_shape(return) do
      # The anchors, expansion, filter placement, and project step arrive with
      # the remaining lowering rules of section 10.5 in the next sg-zhn.5
      # commits (rules 4, 5, 6, and 9).
      _ = patterns
      {:ok, %Plan{}}
    end
  end

  defp lower_single_part(other, _options),
    do:
      {:error,
       Error.new(:unsupported, "expected clauses and a body in the query part",
         details: %{value: other}
       )}

  # Lowers every MATCH clause's pattern parts (rule 3 of section 10.5): the
  # edges in text order, the variables in first-appearance order, and the
  # node labels that become has_label filters. Anything a pattern can express
  # beyond named nodes and typed directed relationships is named and rejected.
  @spec lower_patterns([term()]) :: {:ok, patterns()} | {:error, Error.t()}
  defp lower_patterns(matches) do
    Enum.reduce_while(matches, {:ok, empty_patterns()}, fn match, {:ok, accumulated} ->
      case lower_match_pattern(match) do
        {:ok, lowered} ->
          {:cont, {:ok, merge_patterns(accumulated, lowered)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp empty_patterns, do: %{edges: [], variable_order: [], label_items: []}

  @spec lower_match_pattern(term()) :: {:ok, patterns()} | {:error, Error.t()}
  defp lower_match_pattern(match) do
    with {:ok, parts} <- pattern_parts(match) do
      lower_pattern_parts(parts)
    end
  end

  # Returns the path parts of a MATCH clause's pattern.
  @spec pattern_parts(term()) :: {:ok, [term()]} | {:error, Error.t()}
  defp pattern_parts(%{"pattern" => %{"parts" => parts}}) when is_list(parts), do: {:ok, parts}

  defp pattern_parts(other),
    do: {:error, Error.new(:unsupported, "expected pattern parts", details: %{value: other})}

  @spec lower_pattern_parts([term()]) :: {:ok, patterns()} | {:error, Error.t()}
  defp lower_pattern_parts(parts) do
    Enum.reduce_while(parts, {:ok, empty_patterns()}, fn part, {:ok, accumulated} ->
      case lower_path_part(part) do
        {:ok, lowered} ->
          {:cont, {:ok, merge_patterns(accumulated, lowered)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Lowers one path part: the node and relationship checks of rule 3, then the
  # shared edge/variable lowering through `Normalizer.Decypher.Pattern`.
  @spec lower_path_part(term()) :: {:ok, patterns()} | {:error, Error.t()}
  defp lower_path_part(part) do
    with {:ok, fragment} <- path_fragment(part),
         {:ok, label_items, start_variable} <- check_path_nodes(fragment),
         {:ok, path} <- Pattern.extract_path(part) do
      ordered_variables =
        if path.edges == [] do
          [start_variable]
        else
          [start_variable | Enum.map(path.edges, fn edge -> edge.right end)]
        end

      {:ok, %{edges: path.edges, label_items: label_items, variable_order: ordered_variables}}
    end
  end

  # Returns the start node and relationship chains of one path part.
  @spec path_fragment(term()) :: {:ok, %{start: term(), chains: [term()]}} | {:error, Error.t()}
  defp path_fragment(%{
         "anonymous" => %{"element" => %{"Path" => %{"start" => start, "chains" => chains}}}
       })
       when is_list(chains), do: {:ok, %{start: start, chains: chains}}

  defp path_fragment(other),
    do:
      {:error,
       Error.new(:unsupported, "expected a simple path pattern", details: %{value: other})}

  # Checks the start node and every chain's relationship and node (rule 3),
  # collecting each node's labels as (variable, label) items and the start
  # node's variable name.
  @spec check_path_nodes(%{start: term(), chains: [term()]}) ::
          {:ok, [{String.t(), String.t()}], String.t()} | {:error, Error.t()}
  defp check_path_nodes(%{start: start, chains: chains}) do
    nodes_and_relationships =
      [check_node(start) | Enum.map(chains, &check_chain/1)]

    Enum.reduce_while(nodes_and_relationships, {:ok, [], nil}, fn
      {:ok, variable, label_items}, {:ok, items_so_far, first_variable} ->
        {:cont, {:ok, items_so_far ++ label_items, first_variable || variable}}

      {:error, _} = error, _acc ->
        {:halt, error}
    end)
  end

  # Checks one chain: the relationship extras of rule 3, then its node.
  @spec check_chain(term()) :: {:ok, String.t(), [{String.t(), String.t()}]} | {:error, Error.t()}
  defp check_chain(%{"relationship" => relationship, "node" => node}) do
    with :ok <- reject_relationship_extras(relationship) do
      check_node(node)
    end
  end

  defp check_chain(other),
    do:
      {:error, Error.new(:unsupported, "expected a relationship chain", details: %{value: other})}

  # Checks one pattern node: a named variable, static labels only, no property
  # map, and no inline WHERE (rule 3).
  @spec check_node(term()) :: {:ok, String.t(), [{String.t(), String.t()}]} | {:error, Error.t()}
  defp check_node(node) do
    with {:ok, variable} <- Pattern.node_variable(node),
         {:ok, label_items} <- node_labels(node, variable),
         :ok <- reject_node_extras(node) do
      {:ok, variable, label_items}
    end
  end

  # Reads a node's static labels as (variable, label) items.
  @spec node_labels(term(), String.t()) :: {:ok, [{String.t(), String.t()}]} | {:error, Error.t()}
  defp node_labels(node, variable) do
    node
    |> Map.get("labels", [])
    |> Enum.reduce_while({:ok, []}, fn label, {:ok, items_so_far} ->
      case static_label(label) do
        {:ok, name} -> {:cont, {:ok, items_so_far ++ [{variable, name}]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @spec static_label(term()) :: {:ok, String.t()} | {:error, Error.t()}
  defp static_label(%{"Static" => %{"name" => name}}) when is_binary(name), do: {:ok, name}

  defp static_label(other),
    do: {:error, Error.new(:unsupported, "expected a static label", details: %{label: other})}

  # Rejects property maps and inline WHERE on pattern nodes (rule 3).
  @spec reject_node_extras(term()) :: :ok | {:error, Error.t()}
  defp reject_node_extras(%{"properties" => properties}) when not is_nil(properties),
    do: unsupported("property maps in MATCH patterns")

  defp reject_node_extras(%{"where_clause" => where_clause}) when not is_nil(where_clause),
    do: unsupported("inline WHERE in MATCH patterns")

  defp reject_node_extras(_node), do: :ok

  # Rejects the relationship extras rule 3 does not support: relationship
  # variables, variable-length relationships, property maps, and inline WHERE.
  # Typed-relationship reading itself is delegated to `Pattern.relationship`.
  @spec reject_relationship_extras(term()) :: :ok | {:error, Error.t()}
  defp reject_relationship_extras(
         %{
           "detail" => %{
             "variable" => variable,
             "range" => range,
             "properties" => properties,
             "where_clause" => where_clause
           }
         } = relationship
       ) do
    cond do
      variable != nil -> unsupported("relationship variables")
      range != nil -> unsupported("variable-length relationships")
      properties != nil -> unsupported("relationship property maps")
      where_clause != nil -> unsupported("inline WHERE on relationships")
      true -> check_relationship_direction_and_types(relationship)
    end
  end

  defp reject_relationship_extras(other),
    do:
      {:error, Error.new(:unsupported, "expected a typed relationship", details: %{value: other})}

  # Delegates direction and type reading to the shared pattern lowering, so
  # undirected, untyped, and multi-type relationships get its errors.
  @spec check_relationship_direction_and_types(term()) :: :ok | {:error, Error.t()}
  defp check_relationship_direction_and_types(relationship) do
    case Pattern.relationship(%{"relationship" => relationship}) do
      {:ok, _edge_type, _direction} -> :ok
      {:error, _} = error -> error
    end
  end

  # Merges one MATCH clause's lowered pattern into the accumulated ones:
  # edges and labels append, variables keep their first-appearance order.
  @spec merge_patterns(patterns(), patterns()) :: patterns()
  defp merge_patterns(accumulated, lowered) do
    %{
      edges: accumulated.edges ++ lowered.edges,
      variable_order: merge_variable_order(accumulated.variable_order, lowered.variable_order),
      label_items: accumulated.label_items ++ lowered.label_items
    }
  end

  @spec merge_variable_order([String.t()], [String.t()]) :: [String.t()]
  defp merge_variable_order(existing, additional),
    do: existing ++ Enum.reject(additional, &(&1 in existing))

  # Returns the RETURN clause map, or nil when the query has none (for
  # example an update-only query).
  @spec return_clause(term()) :: {:ok, term() | nil} | {:error, Error.t()}
  defp return_clause(%{"Return" => return}), do: {:ok, return}
  defp return_clause(_body), do: {:ok, nil}

  # Builds the shared :unsupported error naming the construct that the
  # tier-0 lowering cannot represent.
  @spec unsupported(String.t()) :: {:error, Error.t()}
  defp unsupported(construct),
    do: {:error, Error.new(:unsupported, "#{construct} are unsupported")}
end
