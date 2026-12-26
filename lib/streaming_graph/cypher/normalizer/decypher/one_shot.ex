defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShot do
  @moduledoc """
  Lowers a parsed decypher AST into a `StreamingGraph.OneShot.Plan` for
  tier-0 one-shot queries: a single Cypher statement run once, turned into an
  ordered list of plan steps that the executor walks once per run, starting
  from one empty binding.

  The input AST is string-keyed, as decoded from the decypher port JSON; it
  is not Elixir structs. Path, node, and relationship lowering is shared with
  the standing-query normalizer through `Normalizer.Decypher.Pattern`, and
  expression lowering through `Normalizer.Decypher.Expression`.

  decypher splits a query into parts only at `WITH`: a query with no `WITH`
  is one part — a run of reading and updating clauses in source order plus an
  optional `RETURN` — and a query with `WITH` is one part per run of clauses
  between `WITH`s plus the final part, whose `RETURN` supplies the columns.
  This module lowers both compositions into one plan, appending steps as it
  walks the clauses in query order:

  - `MATCH` (not `OPTIONAL`) contributes anchor, expand, and filter steps
    from its patterns and `WHERE` conjuncts.
  - `SET` lowers to one `set_label` or `set_property` write step per item.
  - `CREATE` lowers to `create_edge` steps between already-bound variables.
  - A write clause first flushes the pending `MATCH` steps, so its steps
    follow every binding the pattern contributes; a later `MATCH` chains the
    plan from those bindings with no `WITH` in between.
  - `WITH` and `RETURN [DISTINCT]` each lower to one `project` step, and a
    `WHERE` attached to `WITH` lowers to filters right after it.

  Every other clause — `UNWIND`, `MERGE`, `DELETE`, `REMOVE`, `CALL`, `ORDER
  BY`, `SKIP`, `LIMIT`, `RETURN *`, unions, and the rest — is named and
  rejected with `kind: :unsupported`; nothing the plan cannot represent is
  dropped silently.

  Example, this query with no `WITH`:

      MATCH (file)
      WHERE id(file) = $that.fileId
      SET file.seen = true
      MATCH (file)-[:EVENT]->(event)
      RETURN event

  lowers to the steps

      [
        {:anchor, "file", {:node_id, $that.fileId}},
        {:set_property, "file", "seen", true},
        {:expand, "file", :outgoing, "EVENT", "event"},
        {:project, [{nil, event}], false}
      ]

  where `$that.fileId` stands for the lowered parameter expression and `true`
  for the lowered literal. The `SET` flushes the `MATCH`'s pending steps
  first, so the write follows the binding the pattern contributes, and the
  second `MATCH`'s expand chains the plan from that binding without a `WITH`
  in between.

  The same query composed with a `WITH` —

      MATCH (file)
      WHERE id(file) = $that.fileId
      SET file.seen = true
      WITH file
      MATCH (file)-[:EVENT]->(event)
      RETURN event

  — lowers to the same steps plus one `project` step after the write; both
  compositions are supported, and the final part is where the `RETURN`
  columns come from.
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

  @typedoc """
  The lowering state: the steps emitted so far, the bindings: the variables
  bound so far (anchors and expansion discoveries), the variables with an id-conjunct
  anchor, and the MATCH material still waiting for the next flush: the pattern
  variables in first-appearance order, the unexpanded edges, the label items,
  and the WHERE filter conjuncts.
  """
  @type state :: %{
          steps: [Plan.step()],
          bindings: MapSet.t(String.t()),
          anchored: MapSet.t(String.t()),
          variable_order: [String.t()],
          pending_edges: [Pattern.edge()],
          label_items: [{String.t(), String.t()}],
          pending_filters: [Expression.t()]
        }

  @doc """
  Converts a parsed decypher one-shot query into `StreamingGraph.OneShot.Plan`.
  """
  @impl StreamingGraph.Cypher.Normalizer.OneShot
  @spec normalize_one_shot_query(Parsed.t(), keyword()) ::
          {:ok, Plan.t()} | {:error, Error.t()}
  def normalize_one_shot_query(%Parsed{ast: ast}, _options \\ []) when is_map(ast) do
    with {:ok, body} <- Ast.single_statement_body(ast) do
      lower_query(body)
    end
  end

  # Dispatches on the query body kind: a SinglePart body is one part — a run
  # of clauses plus an optional RETURN — and a MultiPart body is the parts
  # joined by WITH plus the final part; both lower into one plan. Unions and
  # unrecognized bodies are named and rejected.
  @spec lower_query(term()) :: {:ok, Plan.t()} | {:error, Error.t()}
  defp lower_query(%{"SingleQuery" => %{"kind" => %{"SinglePart" => part}}}),
    do: lower_final_part(part, empty_state())

  defp lower_query(%{
         "SingleQuery" => %{
           "kind" => %{"MultiPart" => %{"parts" => parts, "final_part" => final}}
         }
       })
       when is_list(parts) do
    with {:ok, state} <- lower_with_parts(parts, empty_state()) do
      lower_final_part(final, state)
    end
  end

  defp lower_query(%{"SingleQuery" => %{"kind" => %{"MultiPart" => _}}}),
    do: unsupported("WITH clauses")

  defp lower_query(%{"Union" => _}), do: unsupported("UNION queries")

  defp lower_query(%{"Composite" => _}), do: unsupported("UNION queries")

  defp lower_query(other),
    do:
      {:error,
       Error.new(:unsupported, "expected a single-part one-shot query", details: %{value: other})}

  @spec empty_state() :: state()
  defp empty_state do
    %{
      steps: [],
      bindings: MapSet.new(),
      anchored: MapSet.new(),
      variable_order: [],
      pending_edges: [],
      label_items: [],
      pending_filters: []
    }
  end

  @spec construct_name(map(), String.t()) :: String.t()
  defp construct_name(names, key), do: Map.get(names, key, key)

  # Checks a RETURN or WITH clause's shape; the star and LET forms, ORDER BY,
  # SKIP, LIMIT, and GROUP BY are named and rejected. The items lower into the
  # project step.
  @spec check_projection_shape(term(), String.t()) :: :ok | {:error, Error.t()}
  defp check_projection_shape(%{"let_clause" => true}, _name), do: unsupported("LET clauses")

  defp check_projection_shape(%{"star" => true}, name), do: unsupported("#{name} *")

  defp check_projection_shape(%{"group_by" => group_by}, _name) when not is_nil(group_by),
    do: unsupported("GROUP BY")

  defp check_projection_shape(%{"order" => order}, _name) when not is_nil(order),
    do: unsupported("ORDER BY")

  defp check_projection_shape(%{"skip" => skip}, _name) when not is_nil(skip),
    do: unsupported("SKIP")

  defp check_projection_shape(%{"limit" => limit}, _name) when not is_nil(limit),
    do: unsupported("LIMIT")

  defp check_projection_shape(_return, _name), do: :ok

  # Lowers the final part of a query (rule 1): its clauses in order, then its
  # RETURN, if any, as the last project step.
  @spec lower_final_part(term(), state()) :: {:ok, Plan.t()} | {:error, Error.t()}
  defp lower_final_part(%{"clauses" => clauses, "body" => body}, state) do
    with {:ok, state} <- lower_clauses(clauses, state),
         {:ok, state} <- flush_pending(state),
         {:ok, return} <- return_clause(body),
         :ok <- check_projection_shape(return, "RETURN"),
         {:ok, project, columns} <- project_step(return) do
      {:ok, %Plan{steps: append_step(state.steps, project), columns: columns}}
    end
  end

  defp lower_final_part(other, _state),
    do:
      {:error,
       Error.new(:unsupported, "expected clauses and a body in the query part",
         details: %{value: other}
       )}

  # Lowers each intermediate part (rule 1): its clauses in order, then its
  # WITH as a project step with any WHERE filters right after it.
  @spec lower_with_parts([term()], state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_with_parts(parts, state) do
    Enum.reduce_while(parts, {:ok, state}, fn part, {:ok, state} ->
      case lower_with_part(part, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @spec lower_with_part(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_with_part(%{"clauses" => clauses, "with" => with_clause}, state) do
    with {:ok, state} <- lower_clauses(clauses, state),
         {:ok, state} <- flush_pending(state),
         {:ok, project} <- with_project(with_clause),
         {:ok, filters} <- with_where_filters(with_clause) do
      {:ok, %{state | steps: append_step(state.steps, project) ++ filters}}
    end
  end

  defp lower_with_part(other, _state),
    do:
      {:error,
       Error.new(:unsupported, "expected a query part with a WITH clause",
         details: %{value: other}
       )}

  # Lowers a WITH clause into its project step (rule 9): the items lower like
  # RETURN items and DISTINCT sets distinct?.
  @spec with_project(term()) :: {:ok, Plan.step()} | {:error, Error.t()}
  defp with_project(%{"items" => items} = with_clause) when is_list(items) do
    with :ok <- check_projection_shape(with_clause, "WITH"),
         {:ok, items, _columns} <- lower_return_items(items) do
      {:ok, {:project, items, Map.get(with_clause, "distinct", false)}}
    end
  end

  defp with_project(other),
    do: {:error, Error.new(:unsupported, "expected a WITH clause", details: %{value: other})}

  # Lowers a WITH clause's WHERE (rule 1): the conjuncts become filter steps
  # right after the WITH's project step. In
  #
  #     MATCH (file)-[:EVENT]->(event)
  #     WITH event WHERE event.time < $before
  #     MATCH (event)-[:WHO]->(process)
  #     RETURN process
  #
  # the WITH projects only `event`, so the filter drops the bindings whose
  # event time is not before `$before` before the second part's expand runs
  # from them: it sits between the WITH's project step and that expand.
  @spec with_where_filters(term()) :: {:ok, [Plan.step()]} | {:error, Error.t()}
  defp with_where_filters(%{"where_clause" => nil}), do: {:ok, []}

  defp with_where_filters(%{"where_clause" => where_clause}) do
    where_clause
    |> Ast.flatten_and()
    |> Enum.reduce_while({:ok, []}, fn conjunct, {:ok, filters_so_far} ->
      case DecypherExpression.lower(conjunct) do
        {:ok, expression} ->
          {:cont, {:ok, filters_so_far ++ [{:filter, expression}]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp with_where_filters(other),
    do:
      {:error, Error.new(:unsupported, "expected a WITH WHERE clause", details: %{value: other})}

  # Walks one part's clauses in query order (rule 1), appending steps as it
  # goes: a MATCH lowers its pattern and WHERE conjuncts, and a SET or CREATE
  # first flushes the pending MATCH steps, then lowers its items (rule 7 and
  # rule 8). Every other clause kind is named and rejected (rule 2).
  @spec lower_clauses([term()], state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_clauses(clauses, state) do
    Enum.reduce_while(clauses, {:ok, state}, fn clause, {:ok, state} ->
      case lower_clause(clause, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Reads one clause map: a non-optional MATCH, a SET, or a CREATE lowers;
  # every other clause kind is named and rejected.
  @spec lower_clause(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_clause(%{"Reading" => %{"Match" => %{"optional" => false} = match}}, state),
    do: lower_match_clause(match, state)

  defp lower_clause(%{"Reading" => %{"Match" => _}}, _state),
    do: unsupported("OPTIONAL MATCH clauses")

  defp lower_clause(%{"Reading" => reading}, _state) do
    [{key, _value}] = Map.to_list(reading)
    unsupported(construct_name(@reading_clause_names, key) <> " clauses")
  end

  defp lower_clause(%{"Updating" => %{"Set" => set}}, state), do: lower_set_clause(set, state)

  defp lower_clause(%{"Updating" => %{"Create" => create}}, state),
    do: lower_create_clause(create, state)

  defp lower_clause(%{"Updating" => updating}, _state) do
    [{key, _value}] = Map.to_list(updating)
    unsupported(construct_name(@updating_clause_names, key) <> " clauses")
  end

  defp lower_clause(other, _state),
    do: {:error, Error.new(:unsupported, "expected a Cypher clause", details: %{value: other})}

  # Lowers a SET clause (rule 7 of section 10.5): first flushes the pending
  # MATCH steps so the writes follow every binding the MATCH contributes,
  # then one step per item, in item order.
  @spec lower_set_clause(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_set_clause(%{"items" => items}, state) when is_list(items) do
    with {:ok, state} <- flush_pending(state) do
      lower_set_items(items, state)
    end
  end

  defp lower_set_clause(other, _state),
    do: {:error, Error.new(:unsupported, "expected SET items", details: %{value: other})}

  @spec lower_set_items([term()], state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_set_items(items, state) do
    Enum.reduce_while(items, {:ok, state}, fn item, {:ok, state} ->
      case lower_set_item(item, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Lowers one SET item (rule 7): a static label or a variable's property
  # assignment. Any other form — an operator other than `=`, variable
  # assignment, a dynamic property key, dynamic labels — is named and
  # rejected.
  @spec lower_set_item(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_set_item(
         %{"Labels" => %{"variable" => %{"name" => %{"name" => name}}} = item},
         state
       )
       when is_binary(name) do
    with {:ok, labels} <- static_set_labels(Map.get(item, "labels", [])) do
      steps = Enum.map(labels, fn label -> {:set_label, name, label} end)
      {:ok, %{state | steps: state.steps ++ steps}}
    end
  end

  defp lower_set_item(%{"Property" => %{"operator" => "Assign"} = item}, state) do
    with {:ok, lowered_property} <- DecypherExpression.lower(item["property"]),
         {:ok, name, key} <- set_property_target(lowered_property),
         {:ok, value} <- DecypherExpression.lower(item["value"]) do
      {:ok, %{state | steps: state.steps ++ [{:set_property, name, key, value}]}}
    end
  end

  defp lower_set_item(%{"Property" => _item}, _state),
    do: unsupported("SET assignments with an operator other than =")

  defp lower_set_item(%{"Variable" => _item}, _state),
    do: unsupported("SET items that assign a variable")

  defp lower_set_item(%{"DynamicProperty" => _item}, _state),
    do: unsupported("SET items with a dynamic property key")

  defp lower_set_item(other, _state),
    do: {:error, Error.new(:unsupported, "expected a SET item", details: %{value: other})}

  # Reads a SET property assignment's target (rule 7): the variable name and
  # key of a property lookup on a plain variable.
  @spec set_property_target(Expression.t()) :: {:ok, String.t(), String.t()} | {:error, Error.t()}
  defp set_property_target(%Expression.Property{
         base: %Expression.Variable{name: name},
         key: key
       }), do: {:ok, name, key}

  defp set_property_target(_expression),
    do: unsupported("SET properties on expressions that are not variables")

  # Reads a SET label item's labels as static names, in list order; each
  # label becomes its own set_label step.
  @spec static_set_labels(term()) :: {:ok, [String.t()]} | {:error, Error.t()}
  defp static_set_labels(labels) do
    Enum.reduce_while(labels, {:ok, []}, fn label, {:ok, names_so_far} ->
      case static_label(label) do
        {:ok, name} -> {:cont, {:ok, names_so_far ++ [name]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Lowers a CREATE clause (rule 8 of section 10.5): first flushes the
  # pending MATCH steps so every node binding the MATCH contributes is bound,
  # then one create_edge step per relationship, in path order.
  @spec lower_create_clause(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_create_clause(%{"insert" => false, "pattern" => %{"parts" => parts}}, state)
       when is_list(parts) do
    with {:ok, state} <- flush_pending(state) do
      lower_create_parts(parts, state)
    end
  end

  defp lower_create_clause(%{"insert" => true}, _state), do: unsupported("INSERT clauses")

  defp lower_create_clause(other, _state),
    do: {:error, Error.new(:unsupported, "expected a CREATE pattern", details: %{value: other})}

  @spec lower_create_parts([term()], state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_create_parts(parts, state) do
    Enum.reduce_while(parts, {:ok, state}, fn part, {:ok, state} ->
      case lower_create_part(part, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Lowers one CREATE path part (rule 8): every node must be named, carry no
  # labels or property map, and already be bound; each relationship becomes
  # one create_edge step, in path order.
  @spec lower_create_part(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_create_part(part, state) do
    with {:ok, fragment} <- path_fragment(part),
         {:ok, start_variable} <- check_create_node(fragment.start, state),
         {:ok, edges} <- create_edges(fragment.chains, start_variable, state) do
      {:ok, %{state | steps: state.steps ++ edges}}
    end
  end

  # Lowers one path part's chains into create_edge steps in path order (rule
  # 8): the source and target follow the written direction.
  @spec create_edges([term()], String.t(), state()) :: {:ok, [Plan.step()]} | {:error, Error.t()}
  defp create_edges(chains, start_variable, state) do
    Enum.reduce_while(chains, {:ok, [], start_variable}, fn chain,
                                                            {:ok, steps_so_far, previous} ->
      case create_edge(chain, previous, state) do
        {:ok, step, node_variable} ->
          {:cont, {:ok, steps_so_far ++ [step], node_variable}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, steps, _last_variable} -> {:ok, steps}
      error -> error
    end
  end

  # Lowers one chain: the relationship extras of rule 3, its node (named,
  # bare, bound), and the create_edge step for the written direction.
  @spec create_edge(term(), String.t(), state()) ::
          {:ok, Plan.step(), String.t()} | {:error, Error.t()}
  defp create_edge(chain, previous, state) do
    with :ok <- reject_relationship_extras(Map.get(chain, "relationship")),
         {:ok, edge_type, direction_from_left} <- Pattern.relationship(chain),
         {:ok, node_variable} <- check_create_node(Map.get(chain, "node"), state) do
      step =
        case direction_from_left do
          :outgoing -> {:create_edge, previous, edge_type, node_variable}
          :incoming -> {:create_edge, node_variable, edge_type, previous}
        end

      {:ok, step, node_variable}
    end
  end

  # Checks one CREATE pattern node (rule 8): a named variable, no labels or
  # property map or inline WHERE — nodes always exist in this model, so a
  # node pattern can only name a bound variable (section 9.4).
  @spec check_create_node(term(), state()) :: {:ok, String.t()} | {:error, Error.t()}
  defp check_create_node(node, state) do
    with {:ok, variable} <- Pattern.node_variable(node),
         :ok <- reject_create_node_extras(node),
         :ok <- check_bound_node(variable, state) do
      {:ok, variable}
    end
  end

  # Rejects labels, property maps, and inline WHERE on CREATE pattern nodes
  # (section 9.4): only edges are created.
  @spec reject_create_node_extras(term()) :: :ok | {:error, Error.t()}
  defp reject_create_node_extras(%{"labels" => labels}) when labels != [],
    do: unsupported("nodes with labels in CREATE patterns")

  defp reject_create_node_extras(%{"properties" => properties}) when not is_nil(properties),
    do: unsupported("property maps in CREATE patterns")

  defp reject_create_node_extras(%{"where_clause" => where_clause}) when not is_nil(where_clause),
    do: unsupported("inline WHERE in CREATE patterns")

  defp reject_create_node_extras(_node), do: :ok

  # Checks one CREATE node is already bound (rule 8): a node no step binds
  # would have to be created, which this model never does (section 9.4).
  @spec check_bound_node(String.t(), state()) :: :ok | {:error, Error.t()}
  defp check_bound_node(variable, state) do
    if MapSet.member?(state.bindings, variable) do
      :ok
    else
      {:error,
       Error.new(:unsupported, "CREATE patterns with unbound nodes are unsupported",
         details: %{variable: variable}
       )}
    end
  end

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

  # Lowers one MATCH clause: its pattern (rule 3) merges into the pending
  # material; its WHERE conjuncts split into anchors, emitted immediately
  # (rule 4), and filters, held for the next flush (rule 6).
  @spec lower_match_clause(term(), state()) :: {:ok, state()} | {:error, Error.t()}
  defp lower_match_clause(match, state) do
    with {:ok, patterns} <- lower_match_pattern(match),
         {:ok, anchors, filters, anchored} <- split_match_where(match, state.anchored) do
      {:ok,
       %{
         state
         | steps: state.steps ++ anchors,
           bindings: MapSet.union(state.bindings, anchored_variables(anchors)),
           anchored: anchored,
           pending_edges: state.pending_edges ++ patterns.edges,
           variable_order: merge_variable_order(state.variable_order, patterns.variable_order),
           label_items: state.label_items ++ patterns.label_items,
           pending_filters: state.pending_filters ++ filters
       }}
    end
  end

  # Splits one MATCH clause's WHERE conjuncts (rule 4): each conjunct
  # id(v) = expr or expr = id(v) whose variable has no anchor yet becomes an
  # anchor; every remaining conjunct becomes a filter expression.
  @spec split_match_where(term(), MapSet.t(String.t())) ::
          {:ok, [Plan.step()], [Expression.t()], MapSet.t(String.t())} | {:error, Error.t()}
  defp split_match_where(match, anchored) do
    with {:ok, expressions} <- lower_match_where(match) do
      partition_conjuncts(expressions, anchored)
    end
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

  # Partitions the lowered conjuncts into anchors and filters in conjunct
  # order, carrying the anchored set so a second id(v) = expr conjunct on the
  # same variable stays a filter.
  @spec partition_conjuncts([Expression.t()], MapSet.t(String.t())) ::
          {:ok, [Plan.step()], [Expression.t()], MapSet.t(String.t())}
  defp partition_conjuncts(expressions, anchored) do
    initial = %{anchors: [], filters: [], anchored: anchored}

    final =
      Enum.reduce(expressions, initial, fn expression, split ->
        case anchor_conjunct(expression) do
          {:ok, anchor} ->
            add_anchor_conjunct(split, anchor, expression)

          :none ->
            %{split | filters: split.filters ++ [expression]}
        end
      end)

    {:ok, final.anchors, final.filters, final.anchored}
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

  # Flushes the pending MATCH material into the steps (rules 5 and 6 of
  # section 10.5): a breadth-first search (BFS) lowers each pending edge
  # exactly once, and every filter attaches right after the step that binds
  # its last referenced variable. Write and projection clauses flush first
  # so their bound-variable checks see every binding the MATCH contributes.
  @spec flush_pending(state()) :: {:ok, state()} | {:error, Error.t()}
  defp flush_pending(state) do
    filters = Enum.map(state.label_items, &has_label_filter/1) ++ state.pending_filters

    with {:ok, placements, unplaced} <-
           split_placeable_filters(filters, state.steps, state.bindings) do
      case drain_expansion(state.pending_edges, state.variable_order, %{
             bindings: state.bindings,
             steps: insert_filters(state.steps, placements),
             unplaced: unplaced
           }) do
        {:ok, %{steps: steps, bindings: bindings}} ->
          {:ok,
           %{
             state
             | steps: steps,
               bindings: bindings,
               pending_edges: [],
               label_items: [],
               pending_filters: []
           }}

        {:error, _} = error ->
          error
      end
    end
  end

  # Runs the BFS over the pending edges (rule 5 of section 10.5) from a
  # starting step list and unplaced filter list. Public for the sweep oracle
  # in the test suite, which runs the pre-sg-eok text-order pass lowering
  # next to this one and asserts both agree on what they lower.
  @doc false
  @spec drain_expansion([Pattern.edge()], [String.t()], %{
          bindings: MapSet.t(String.t()),
          steps: [Plan.step()],
          unplaced: [Expression.t()]
        }) ::
          {:ok, %{steps: [Plan.step()], bindings: MapSet.t(String.t())}} | {:error, Error.t()}
  def drain_expansion(edges, variable_order, drain) do
    queue =
      Enum.flat_map(Enum.with_index(edges), fn {edge, index} ->
        bound? =
          MapSet.member?(drain.bindings, edge.left) or
            MapSet.member?(drain.bindings, edge.right)

        if bound?, do: [{index, edge}], else: []
      end)

    drain_frontier(
      %{
        adjacency: build_edge_adjacency(edges),
        queue: queue,
        unenqueued:
          MapSet.difference(
            MapSet.new(0..(length(edges) - 1)),
            MapSet.new(queue, &elem(&1, 0))
          ),
        bindings: drain.bindings,
        steps: drain.steps,
        unplaced: drain.unplaced
      },
      variable_order
    )
  end

  @typedoc """
  One BFS drain: the per-variable adjacency as (text position, edge) pairs in
  text order, the queue of pairs waiting for the next level, the positions
  not enqueued yet, the bound variables, the steps emitted so far, and the
  filters still waiting to attach.
  """
  @type frontier :: %{
          adjacency: %{optional(String.t()) => [{non_neg_integer(), Pattern.edge()}]},
          queue: [{non_neg_integer(), Pattern.edge()}],
          unenqueued: MapSet.t(non_neg_integer()),
          bindings: MapSet.t(String.t()),
          steps: [Plan.step()],
          unplaced: [Expression.t()]
        }

  # Maps each variable to its (text position, edge) pairs, in edge text
  # order; a self-loop appears once under its variable, not twice, so each
  # edge enqueues exactly once.
  @spec build_edge_adjacency([Pattern.edge()]) ::
          %{optional(String.t()) => [{non_neg_integer(), Pattern.edge()}]}
  defp build_edge_adjacency(edges) do
    edges
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {edge, index}, adjacency ->
      adjacency
      |> Map.update(edge.left, [{index, edge}], &(&1 ++ [{index, edge}]))
      |> Map.update(edge.right, [{index, edge}], &(&1 ++ [{index, edge}]))
    end)
    |> Map.new(fn {variable, endpoints} -> {variable, Enum.uniq(endpoints)} end)
  end

  @spec anchored_variables([Plan.step()]) :: MapSet.t(String.t())
  defp anchored_variables(anchors) do
    MapSet.new(anchors, fn {:anchor, variable, _anchor} -> variable end)
  end

  # Drains the frontier as a breadth-first search (rule 5 of section 10.5).
  # Each outer iteration is one BFS level: the inner `reduce_while` dequeues
  # the whole level, lowering each edge exactly once — with one bound
  # endpoint it expands and binds the other endpoint, with both endpoints
  # bound it only checks the edge — and every binding event enqueues the
  # newly bound variable's edges that are not queued yet (they form the next
  # level) and attaches the unplaced filters whose variables are now all
  # bound. When a level empties while unbound variables remain, the first
  # unbound variable in pattern order gets a scan anchor and the search
  # continues.
  @spec drain_frontier(frontier(), [String.t()]) ::
          {:ok, %{steps: [Plan.step()], bindings: MapSet.t(String.t())}} | {:error, Error.t()}
  defp drain_frontier(%{queue: []} = frontier, variable_order) do
    case Enum.reject(variable_order, &MapSet.member?(frontier.bindings, &1)) do
      [] ->
        reject_unplaced_filters(frontier)

      [variable | _rest] ->
        %{
          frontier
          | steps: frontier.steps ++ [{:anchor, variable, :scan}],
            bindings: MapSet.put(frontier.bindings, variable)
        }
        |> enqueue_incident_edges(variable)
        |> attach_placeable_filters()
        |> drain_frontier(variable_order)
    end
  end

  defp drain_frontier(%{queue: queue} = frontier, variable_order) do
    Enum.reduce_while(queue, %{frontier | queue: []}, fn
      {_index, edge}, frontier ->
        case expand_for_edge(edge, frontier.bindings) do
          {:bind, step, variable} ->
            {:cont,
             %{
               frontier
               | steps: frontier.steps ++ [step],
                 bindings: MapSet.put(frontier.bindings, variable)
             }
             |> enqueue_incident_edges(variable)
             |> attach_placeable_filters()}

          {:check, step} ->
            {:cont, %{frontier | steps: frontier.steps ++ [step]}}
        end
    end)
    |> drain_frontier(variable_order)
  end

  # Enqueues the edges of one newly bound variable that are not queued yet,
  # in edge text order; each edge enters the queue exactly once, when its
  # first endpoint binds.
  @spec enqueue_incident_edges(frontier(), String.t()) :: frontier()
  defp enqueue_incident_edges(frontier, variable) do
    to_enqueue =
      frontier.adjacency
      |> Map.get(variable, [])
      |> Enum.filter(&MapSet.member?(frontier.unenqueued, elem(&1, 0)))

    unenqueued = MapSet.difference(frontier.unenqueued, MapSet.new(to_enqueue, &elem(&1, 0)))
    %{frontier | queue: frontier.queue ++ to_enqueue, unenqueued: unenqueued}
  end

  # Attaches the unplaced filters whose variables are all bound (rule 6):
  # each attaches right after the step just emitted, in filter order.
  @spec attach_placeable_filters(frontier()) :: frontier()
  defp attach_placeable_filters(frontier) do
    {attached, unplaced} =
      Enum.split_with(frontier.unplaced, fn filter ->
        MapSet.subset?(expression_variables(filter), frontier.bindings)
      end)

    filter_steps = Enum.map(attached, &{:filter, &1})
    %{frontier | steps: frontier.steps ++ filter_steps, unplaced: unplaced}
  end

  # Rejects the unplaced filters once every pattern variable is bound: the
  # search attached the placeable ones at their binding event, so a leftover
  # references a variable no step binds.
  @spec reject_unplaced_filters(frontier()) ::
          {:ok, %{steps: [Plan.step()], bindings: MapSet.t(String.t())}} | {:error, Error.t()}
  defp reject_unplaced_filters(frontier) do
    Enum.reduce_while(
      frontier.unplaced,
      {:ok, %{steps: frontier.steps, bindings: frontier.bindings}},
      fn filter, {:ok, _} = lowered ->
        unbound = compute_unbound_variables(filter, frontier.bindings)

        if MapSet.size(unbound) == 0 do
          {:cont, lowered}
        else
          {:halt, unbound_filter_variable(Enum.min(MapSet.to_list(unbound)))}
        end
      end
    )
  end

  # The variables of one expression that no step binds: the set difference
  # between the expression's variables and the bound set.
  @spec compute_unbound_variables(Expression.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  defp compute_unbound_variables(expression, bindings) do
    MapSet.difference(expression_variables(expression), bindings)
  end

  # Lowers one edge with at least one bound endpoint: one bound endpoint binds
  # the other; two bound endpoints only check the edge (the cycle check).
  # Public for the sweep oracle in the test suite.
  @doc false
  @spec expand_for_edge(Pattern.edge(), MapSet.t(String.t())) ::
          {:bind, Plan.step(), String.t()} | {:check, Plan.step()} | :none
  def expand_for_edge(edge, bindings) do
    left_bound = MapSet.member?(bindings, edge.left)
    right_bound = MapSet.member?(bindings, edge.right)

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

  # Splits one flush's filters (rule 6): a filter whose variables are all
  # bound already gets its insertion point over the existing steps — its
  # binding steps precede this flush — and the rest stay unplaced, attaching
  # inline during the BFS right after the step that binds the last
  # variable they reference. The MATCH labels come first (has_label filters),
  # then the WHERE conjuncts, both in query order.
  @spec split_placeable_filters([Expression.t()], [Plan.step()], MapSet.t(String.t())) ::
          {:ok, [{integer(), Expression.t()}], [Expression.t()]} | {:error, Error.t()}
  defp split_placeable_filters(filters, steps, bindings) do
    {placeable, unplaced} =
      Enum.split_with(filters, &MapSet.subset?(expression_variables(&1), bindings))

    with {:ok, placements} <- compute_insertion_points(placeable, binding_indices(steps)) do
      {:ok, placements, unplaced}
    end
  end

  # Computes the insertion point of each already-placeable filter (rule 6):
  # immediately after the step that binds the last of the variables it
  # references; a filter that references no variable goes before the first
  # step.
  @spec compute_insertion_points([Expression.t()], %{
          optional(String.t()) => non_neg_integer()
        }) :: {:ok, [{integer(), Expression.t()}]} | {:error, Error.t()}
  defp compute_insertion_points(placeable, binding_map) do
    Enum.reduce_while(placeable, {:ok, []}, fn filter, {:ok, placements} ->
      case placement_index(filter, binding_map) do
        {:ok, index} -> {:cont, {:ok, placements ++ [{index, filter}]}}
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

  # Lowers one MATCH clause's pattern parts (rule 3 of section 10.5): the
  # edges in text order, the variables in first-appearance order, and the
  # node labels that become has_label filters. Anything a pattern can express
  # beyond named nodes and typed directed relationships is named and rejected.
  @spec lower_match_pattern(term()) :: {:ok, patterns()} | {:error, Error.t()}
  defp lower_match_pattern(match) do
    with {:ok, parts} <- pattern_parts(match) do
      lower_pattern_parts(parts)
    end
  end

  defp empty_patterns, do: %{edges: [], variable_order: [], label_items: []}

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
