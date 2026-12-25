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
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Normalizer.Decypher.Ast
  alias StreamingGraph.Cypher.Normalizer.Decypher.Expression, as: DecypherExpression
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
         {:ok, where} <- split_where_conjuncts(matches),
         {:ok, steps} <- execution_steps(patterns, where),
         {:ok, return} <- return_clause(body),
         :ok <- check_return_shape(return),
         {:ok, project, columns} <- project_step(return) do
      steps = append_step(steps, project)
      {:ok, %Plan{steps: steps, columns: columns}}
    end
  end

  defp lower_single_part(other, _options),
    do:
      {:error,
       Error.new(:unsupported, "expected clauses and a body in the query part",
         details: %{value: other}
       )}

  # Appends an optional step to a step list.
  @spec append_step([Plan.step()], Plan.step() | nil) :: [Plan.step()]
  defp append_step(steps, nil), do: steps
  defp append_step(steps, step), do: steps ++ [step]

  # Lowers the RETURN clause into one project step and the output column
  # names (rule 9): the items lower to (alias, expression) pairs, DISTINCT
  # sets distinct?, and each column name is the alias when present, otherwise
  # the variable name, otherwise the expression's source text.
  @spec project_step(term()) :: {:ok, Plan.step() | nil, [String.t()]} | {:error, Error.t()}
  defp project_step(nil), do: {:ok, nil, []}

  defp project_step(return) do
    with {:ok, items, columns} <- lower_return_items(return["items"]) do
      project = {:project, items, Map.get(return, "distinct", false)}
      {:ok, project, columns}
    end
  end

  # Lowers the RETURN items in order, pairing each with its column name.
  @spec lower_return_items(term()) ::
          {:ok, [{String.t() | nil, Expression.t()}], [String.t()]} | {:error, Error.t()}
  defp lower_return_items(items) do
    Enum.reduce_while(items, {:ok, [], []}, fn item, {:ok, items_so_far, columns_so_far} ->
      case lower_return_item(item) do
        {:ok, item_pair, column} ->
          {:cont, {:ok, items_so_far ++ [item_pair], columns_so_far ++ [column]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Lowers one RETURN item into its (alias, expression) pair and column name.
  @spec lower_return_item(term()) ::
          {:ok, {String.t() | nil, Expression.t()}, String.t()} | {:error, Error.t()}
  defp lower_return_item(%{"expression" => expression_ast} = item) do
    with {:ok, expression} <- DecypherExpression.lower(expression_ast),
         {:ok, alias_name} <- return_alias(item) do
      column = alias_name || variable_name(expression) || Map.get(item, "expression_text")
      {:ok, {alias_name, expression}, column}
    end
  end

  defp lower_return_item(other),
    do: {:error, Error.new(:unsupported, "expected a RETURN item", details: %{value: other})}

  # Reads a RETURN item's alias, or nil when it has none.
  @spec return_alias(term()) :: {:ok, String.t() | nil} | {:error, Error.t()}
  defp return_alias(%{"alias" => %{"name" => %{"name" => name}}}) when is_binary(name),
    do: {:ok, name}

  defp return_alias(%{"alias" => nil}), do: {:ok, nil}

  defp return_alias(other),
    do: {:error, Error.new(:unsupported, "expected a RETURN alias", details: %{value: other})}

  # The variable name of a bare variable expression, or nil.
  @spec variable_name(Expression.t()) :: String.t() | nil
  defp variable_name(%Expression.Variable{name: name}), do: name
  defp variable_name(_expression), do: nil

  # Builds the execution steps (rules 4 to 6 of section 10.5): the anchors in
  # WHERE conjunct order, then the expansion steps over the pattern edges
  # (rule 5), then the filters placed after the steps that bind their last
  # referenced variable (rule 6).
  @spec execution_steps(patterns(), where_split()) :: {:ok, [Plan.step()]} | {:error, Error.t()}
  defp execution_steps(patterns, where) do
    base_steps = where.anchors ++ expansion_steps(patterns, where)

    with {:ok, placements} <- filter_placements(base_steps, patterns, where.filters) do
      {:ok, insert_filters(base_steps, placements)}
    end
  end

  # Splits the WHERE conjuncts of every MATCH clause (rule 4): each conjunct
  # id(v) = expr or expr = id(v) whose variable has no anchor yet becomes an
  # anchor; every remaining conjunct becomes a filter expression.
  @type where_split :: %{anchors: [Plan.step()], filters: [Expression.t()]}

  @spec split_where_conjuncts([term()]) :: {:ok, where_split()} | {:error, Error.t()}
  defp split_where_conjuncts(matches) do
    with {:ok, expressions} <- lower_where_expressions(matches) do
      {:ok, partition_conjuncts(expressions)}
    end
  end

  # Lowers every MATCH clause's WHERE conjuncts, in clause and conjunct order.
  @spec lower_where_expressions([term()]) :: {:ok, [Expression.t()]} | {:error, Error.t()}
  defp lower_where_expressions(matches) do
    Enum.reduce_while(matches, {:ok, []}, fn match, {:ok, expressions_so_far} ->
      case lower_match_where(match) do
        {:ok, expressions} ->
          {:cont, {:ok, expressions_so_far ++ expressions}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  @spec lower_match_where(term()) :: {:ok, [Expression.t()]} | {:error, Error.t()}
  defp lower_match_where(%{"where_clause" => nil}), do: {:ok, []}

  defp lower_match_where(%{"where_clause" => where_clause}) do
    where_clause
    |> Ast.flatten_and()
    |> Enum.reduce_while({:ok, []}, fn conjunct, {:ok, lowered_so_far} ->
      case DecypherExpression.lower(conjunct) do
        {:ok, expression} ->
          {:cont, {:ok, lowered_so_far ++ [expression]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp lower_match_where(other),
    do: {:error, Error.new(:unsupported, "expected a WHERE clause", details: %{value: other})}

  # Partitions the lowered conjuncts into anchors and filters, remembering
  # which variables are anchored so a second id(v) = expr conjunct on the same
  # variable stays a filter.
  @spec partition_conjuncts([Expression.t()]) :: where_split()
  defp partition_conjuncts(expressions) do
    initial = %{anchors: [], filters: [], anchored: MapSet.new()}

    final =
      Enum.reduce(expressions, initial, fn expression, split ->
        case anchor_conjunct(expression) do
          {:ok, anchor} ->
            add_anchor_conjunct(split, anchor, expression)

          :none ->
            %{split | filters: split.filters ++ [expression]}
        end
      end)

    %{anchors: final.anchors, filters: final.filters}
  end

  # Adds one id(v) = expr conjunct: an anchor when v has no anchor yet, a
  # filter otherwise (rule 4).
  @spec add_anchor_conjunct(
          %{anchors: [term()], filters: [term()], anchored: MapSet.t(String.t())},
          {:anchor, String.t(), Expression.t()},
          Expression.t()
        ) :: %{anchors: [term()], filters: [term()], anchored: MapSet.t(String.t())}
  defp add_anchor_conjunct(split, {:anchor, variable, id_expression}, full_expression) do
    if MapSet.member?(split.anchored, variable) do
      %{split | filters: split.filters ++ [full_expression]}
    else
      %{
        split
        | anchors: split.anchors ++ [{:anchor, variable, {:node_id, id_expression}}],
          anchored: MapSet.put(split.anchored, variable)
      }
    end
  end

  # Recognizes one id(v) = expr or expr = id(v) conjunct: returns the anchor
  # step shape for the variable and the other side, or :none when the
  # conjunct is not an anchor.
  @spec anchor_conjunct(Expression.t()) ::
          {:ok, {:anchor, String.t(), Expression.t()}} | :none
  defp anchor_conjunct(%Expression.Binary{operator: :eq, left: left, right: right}) do
    case {id_argument_variable(left), id_argument_variable(right)} do
      {{:ok, variable}, :error} -> {:ok, {:anchor, variable, right}}
      {:error, {:ok, variable}} -> {:ok, {:anchor, variable, left}}
      _ -> :none
    end
  end

  defp anchor_conjunct(_expression), do: :none

  # Matches an id(variable) call with exactly one variable argument.
  @spec id_argument_variable(Expression.t()) :: {:ok, String.t()} | :error
  defp id_argument_variable(%Expression.Function{
         name: "id",
         arguments: [%Expression.Variable{name: variable}]
       }), do: {:ok, variable}

  defp id_argument_variable(_expression), do: :error

  # Builds the expansion steps over the pattern edges (rule 5 of section
  # 10.5): the edges are visited in text order, again and again; the first
  # time an edge is visited with at least one bound endpoint it is lowered to
  # exactly one expand step. When a pass makes no progress while unbound
  # variables remain, the first unbound variable in pattern order gets a scan
  # anchor and the loop continues.
  @spec expansion_steps(patterns(), where_split()) :: [Plan.step()]
  defp expansion_steps(patterns, where) do
    initial_bound = anchored_variables(where.anchors)

    expand_pass(patterns.edges, patterns.variable_order, %{steps: [], bound: initial_bound})
  end

  @spec anchored_variables([Plan.step()]) :: MapSet.t(String.t())
  defp anchored_variables(anchors) do
    MapSet.new(anchors, fn {:anchor, variable, _anchor} -> variable end)
  end

  # One pass over the pending edges in text order; recursion continues until
  # every edge is lowered and every variable is bound. The state carries the
  # steps lowered so far and the bound variables.
  @spec expand_pass([Pattern.edge()], [String.t()], %{
          steps: [Plan.step()],
          bound: MapSet.t(String.t())
        }) :: [Plan.step()]
  defp expand_pass(pending_edges, variable_order, state) do
    {pass_steps, bound_after_pass, remaining} =
      Enum.reduce(pending_edges, {[], state.bound, []}, fn edge,
                                                           {steps_acc, bound_acc, remaining_acc} ->
        case expand_for_edge(edge, bound_acc) do
          {:bind, step, variable} ->
            {steps_acc ++ [step], MapSet.put(bound_acc, variable), remaining_acc}

          {:check, step} ->
            {steps_acc ++ [step], bound_acc, remaining_acc}

          :none ->
            {steps_acc, bound_acc, remaining_acc ++ [edge]}
        end
      end)

    state_after_pass = %{steps: state.steps ++ pass_steps, bound: bound_after_pass}
    unbound = Enum.reject(variable_order, &MapSet.member?(bound_after_pass, &1))

    cond do
      remaining == [] and unbound == [] ->
        state_after_pass.steps

      pass_steps != [] ->
        expand_pass(remaining, variable_order, state_after_pass)

      true ->
        expand_pass(remaining, variable_order, scan_unbound(state_after_pass, unbound))
    end
  end

  # Scans the first unbound variable in pattern order (rule 5 fallback): no
  # edge can make progress while unbound variables remain. An edge left
  # pending by a no-progress pass has two unbound endpoints, so an empty
  # unbound list cannot happen here; the catch-all keeps the function total.
  @spec scan_unbound(%{steps: [Plan.step()], bound: MapSet.t(String.t())}, [String.t()]) ::
          %{steps: [Plan.step()], bound: MapSet.t(String.t())}
  defp scan_unbound(state, unbound) do
    case unbound do
      [variable | _rest] ->
        %{
          state
          | steps: state.steps ++ [{:anchor, variable, :scan}],
            bound: MapSet.put(state.bound, variable)
        }

      [] ->
        state
    end
  end

  # Lowers one edge with at least one bound endpoint: one bound endpoint binds
  # the other; two bound endpoints only check the edge (the cycle check).
  @spec expand_for_edge(Pattern.edge(), MapSet.t(String.t())) ::
          {:bind, Plan.step(), String.t()} | {:check, Plan.step()} | :none
  defp expand_for_edge(edge, bound) do
    left_bound = MapSet.member?(bound, edge.left)
    right_bound = MapSet.member?(bound, edge.right)

    cond do
      left_bound and right_bound ->
        {:check, {:expand, edge.left, edge.direction_from_left, edge.edge_type, edge.right}}

      left_bound ->
        {:bind,
         {:expand, edge.left, Pattern.edge_direction(edge, edge.left), edge.edge_type,
          edge.right}, edge.right}

      right_bound ->
        {:bind,
         {:expand, edge.right, Pattern.edge_direction(edge, edge.right), edge.edge_type,
          edge.left}, edge.left}

      true ->
        :none
    end
  end

  # Computes every filter's insertion point (rule 6): immediately after the
  # step that binds the last of the variables it references; a filter that
  # references no variable goes before the first step. The MATCH labels come
  # first (has_label filters), then the WHERE conjuncts, both in query order.
  @spec filter_placements([Plan.step()], patterns(), [Expression.t()]) ::
          {:ok, [{integer(), Expression.t()}]} | {:error, Error.t()}
  defp filter_placements(base_steps, patterns, where_filters) do
    filters = Enum.map(patterns.label_items, &has_label_filter/1) ++ where_filters
    bindings = binding_indices(base_steps)

    Enum.reduce_while(filters, {:ok, []}, fn filter_expression, {:ok, placements} ->
      case placement_index(filter_expression, bindings) do
        {:ok, index} -> {:cont, {:ok, placements ++ [{index, filter_expression}]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Wraps one (variable, label) item into its HasLabel filter expression: a
  # dedicated state-level struct, not a catalog-function call (sg-rds).
  @spec has_label_filter({String.t(), String.t()}) :: Expression.t()
  defp has_label_filter({variable, label}) do
    %Expression.HasLabel{variable: variable, label: label}
  end

  # Maps each variable to the index of the step that binds it: its anchor, or
  # the expand step that first binds it.
  @spec binding_indices([Plan.step()]) :: %{optional(String.t()) => non_neg_integer()}
  defp binding_indices(base_steps) do
    base_steps
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn
      {{:anchor, variable, _anchor}, index}, bindings ->
        Map.put(bindings, variable, index)

      {{:expand, _from, _direction, _edge_type, to_variable}, index}, bindings ->
        if Map.has_key?(bindings, to_variable) do
          bindings
        else
          Map.put(bindings, to_variable, index)
        end

      {_other, _index}, bindings ->
        bindings
    end)
  end

  # Returns the insertion point for one filter, or an error naming the
  # variable no step binds.
  @spec placement_index(Expression.t(), %{optional(String.t()) => non_neg_integer()}) ::
          {:ok, integer()} | {:error, Error.t()}
  defp placement_index(filter_expression, bindings) do
    variables = expression_variables(filter_expression)

    if MapSet.size(variables) == 0 do
      {:ok, -1}
    else
      latest_binding_index(variables, bindings)
    end
  end

  # The largest binding index among the variables, or an error naming the
  # first variable no step binds.
  @spec latest_binding_index(MapSet.t(String.t()), %{optional(String.t()) => non_neg_integer()}) ::
          {:ok, integer()} | {:error, Error.t()}
  defp latest_binding_index(variables, bindings) do
    Enum.reduce_while(MapSet.to_list(variables), {:ok, -1}, fn variable, {:ok, latest} ->
      case Map.fetch(bindings, variable) do
        {:ok, index} -> {:cont, {:ok, max(latest, index)}}
        :error -> {:halt, unbound_filter_variable(variable)}
      end
    end)
  end

  @spec unbound_filter_variable(String.t()) :: {:error, Error.t()}
  defp unbound_filter_variable(variable) do
    {:error,
     Error.new(:unsupported, "filter references unbound variable #{variable}",
       details: %{variable: variable}
     )}
  end

  # Collects the variable names one expression references.
  @spec expression_variables(Expression.t()) :: MapSet.t(String.t())
  defp expression_variables(%Expression.Variable{name: name}), do: MapSet.new([name])
  defp expression_variables(%Expression.Property{base: base}), do: expression_variables(base)
  defp expression_variables(%Expression.HasLabel{variable: variable}), do: MapSet.new([variable])

  defp expression_variables(%Expression.Function{arguments: arguments}) do
    Enum.reduce(arguments, MapSet.new(), fn argument, variables ->
      MapSet.union(variables, expression_variables(argument))
    end)
  end

  defp expression_variables(%Expression.Binary{left: left, right: right}),
    do: MapSet.union(expression_variables(left), expression_variables(right))

  defp expression_variables(%Expression.Not{operand: operand}), do: expression_variables(operand)

  defp expression_variables(%Expression.IsNull{operand: operand}),
    do: expression_variables(operand)

  defp expression_variables(%Expression.Literal{}), do: MapSet.new()
  defp expression_variables(%Expression.Parameter{}), do: MapSet.new()

  # Inserts the filters into the steps: each at its computed index (immediately
  # after the binding step), a no-variable filter before the first step.
  @spec insert_filters([Plan.step()], [{integer(), Expression.t()}]) :: [Plan.step()]
  defp insert_filters(base_steps, placements) do
    by_index =
      Enum.group_by(placements, fn {index, _expression} -> index end, fn {_index, expression} ->
        {:filter, expression}
      end)

    before_first = Map.get(by_index, -1, [])

    middle =
      base_steps
      |> Enum.with_index()
      |> Enum.flat_map(fn {step, index} -> [step | Map.get(by_index, index, [])] end)

    before_first ++ middle
  end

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
