# The one-shot executor. It walks a lowered plan's steps over bindings:
# lowered plan's steps over bindings: execution starts from one empty binding
# and every step maps each input binding to zero or more output bindings. The
# final projection turns each surviving binding into the result row the caller
# sees; runtime evaluation errors surface as `%Cypher.Error{kind: :semantic}`.

defmodule StreamingGraph.OneShot.Executor do
  @moduledoc """
  Executes a lowered one-shot plan.

  The executor's currency is the binding: one assignment of query variables to
  node ids. It starts from one empty binding and walks the plan's steps; every
  step maps each input binding to zero or more output bindings, and the plan's
  final `project` step turns each surviving binding into one result row
  (`%{column => value}`). Zero surviving bindings yield an empty row list.
  Result-row order is unspecified. Node state is read through the expression
  context's node-snapshot lookup, and runtime errors — a missing parameter, an
  unknown function, an id expression that is not a node id — fail the query
  with `%StreamingGraph.Cypher.Error{kind: :semantic}`.

  Write steps leave the bindings unchanged: consecutive `set_property` and
  `set_label` steps evaluate their expressions for every binding, merge into
  one synchronous write batch per node (`NodeRouter.apply_write_operations/3`),
  and the execution continues only once every batch is applied. Reads within
  one query follow the Cypher visibility rule: a read observes every write the
  query issued before it, and never a write issued after it — each write batch
  refreshes the node's cached snapshot, so a read after a write sees the
  written state.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Graphs
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeRegistry
  alias StreamingGraph.NodeRouter
  alias StreamingGraph.NodeState
  alias StreamingGraph.OneShot.Expression, as: OneShotExpression
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.StandingQuery.Evaluator

  require Logger
  require StreamingGraph.NodeId

  @typedoc "One result row: output column name to Cypher value."
  @type row :: %{optional(String.t()) => term()}

  @typedoc "Query parameter values by name (`$that` and friends)."
  @type parameters :: %{optional(String.t()) => term()}

  defstruct [:graph_id, :plan, :context_template, :snapshot_cache]

  @typedoc "Per-query execution state: the graph, plan, shared evaluation template, and cache."
  @type t :: %__MODULE__{
          graph_id: Graphs.graph_id(),
          plan: Plan.t(),
          context_template: OneShotExpression.Context.t(),
          snapshot_cache: :ets.tid()
        }

  @doc """
  Runs a lowered plan against the addressed graph, returning one row per
  surviving binding, or a `%StreamingGraph.Cypher.Error{}`.
  """
  @spec run(Graphs.graph_id(), Plan.t(), parameters()) :: {:ok, [row()]} | {:error, Error.t()}
  def run(graph_id, %Plan{} = plan, parameters) when is_binary(graph_id) and is_map(parameters) do
    with_snapshot_cache(fn cache ->
      execution = %__MODULE__{
        graph_id: graph_id,
        plan: plan,
        context_template: %OneShotExpression.Context{
          parameters: parameters,
          get_node_snapshot: cached_snapshot_lookup(cache, graph_id)
        },
        snapshot_cache: cache
      }

      case execute_steps(plan.steps, [%{}], execution) do
        {:ok, bindings} -> {:ok, output_rows(bindings, plan)}
        {:error, error} -> {:error, error}
      end
    end)
  end

  @cache_table_options [:set, :private, read_concurrency: true]

  # Runs the query with a per-query snapshot cache, so every read in the query
  # sees the latest state the query has observed for the node: the first read
  # fetches the node's state, and each write the query issues refreshes the
  # entry. The cache lives in a private ETS table owned by the calling
  # process, because the context's lookup closure must fill it while
  # expressions evaluate.
  #
  # The table is created unnamed (no :named_table option), so the atom is only
  # a display name: :ets.new/2 hands back a fresh table id every call, and the
  # lookups, inserts and the delete below all use that id, never the atom.
  # Concurrent queries therefore create independent tables that cannot share
  # or overwrite each other's cached rows.
  @spec with_snapshot_cache((term() -> {:ok, [row()]} | {:error, Error.t()})) ::
          {:ok, [row()]} | {:error, Error.t()}
  defp with_snapshot_cache(run_when_cached) do
    cache = :ets.new(:streaming_graph_one_shot_snapshot_cache, @cache_table_options)

    try do
      run_when_cached.(cache)
    after
      :ets.delete(cache)
    end
  end

  # The lookup the context uses: the first read of a node fetches its state
  # through NodeRouter and fills the cache; later reads in the same query
  # reuse the cached state until the query writes to the node, which refreshes
  # the entry through refresh_snapshot_cache/2.
  @spec cached_snapshot_lookup(term(), Graphs.graph_id()) ::
          OneShotExpression.Context.snapshot_lookup()
  defp cached_snapshot_lookup(cache, graph_id) do
    fn node_id ->
      case :ets.lookup(cache, node_id) do
        [{^node_id, node_state}] ->
          node_state

        [] ->
          node_state = NodeRouter.get_node_snapshot(graph_id, node_id)
          true = :ets.insert(cache, {node_id, node_state})
          node_state
      end
    end
  end

  # Walks the steps over the bindings. Zero survivors end the execution early;
  # every later step would map an empty binding list to itself.
  @spec execute_steps([Plan.step()], [Plan.binding()], t()) ::
          {:ok, [Plan.binding()]} | {:error, Error.t()}
  defp execute_steps([], bindings, _execution), do: {:ok, bindings}

  defp execute_steps(_steps, [], _execution), do: {:ok, []}

  defp execute_steps([{:project, items, distinct?} | rest], bindings, execution) do
    with {:ok, columns} <- project_columns(items, execution, rest == []),
         {:ok, rows} <- project_rows(bindings, {items, columns, distinct?}, execution) do
      execute_steps(rest, rows, execution)
    end
  end

  # A run of consecutive write steps (set_property and set_label) merges into
  # one batch per node: each step's expression is evaluated for every binding,
  # the operations are grouped by node id, and one direct write batch is
  # applied per node. A SET clause lowers to consecutive write steps, so it
  # costs one batch per node instead of one per item. The execution continues
  # once every batch is applied; bindings pass through unchanged.
  defp execute_steps([{:set_property, _, _, _} | _] = steps, bindings, execution),
    do: execute_write_run(steps, bindings, execution)

  defp execute_steps([{:set_label, _, _} | _] = steps, bindings, execution),
    do: execute_write_run(steps, bindings, execution)

  defp execute_steps([step | rest], bindings, execution) do
    with {:ok, bindings} <- execute_step(step, bindings, execution) do
      execute_steps(rest, bindings, execution)
    end
  end

  # Filters one binding: the binding is kept when the expression is exactly
  # true, and dropped (nil) otherwise.
  @spec filtered_binding(Plan.binding(), Expression.t(), t()) ::
          {:ok, Plan.binding() | nil} | {:error, Error.t()}
  defp filtered_binding(binding, expression, execution) do
    context = binding_context(binding, execution)

    with {:ok, holds} <- evaluated_expression(expression, context) do
      if holds == true do
        {:ok, binding}
      else
        {:ok, nil}
      end
    end
  end

  # Expands one binding along the step's half-edges, from `from_variable`'s
  # point of view.
  @spec expand_binding(
          Plan.binding(),
          {String.t(), Plan.direction(), String.t(), String.t()},
          t()
        ) :: {:ok, [Plan.binding()]} | {:error, Error.t()}
  defp expand_binding(binding, {from_variable, direction, edge_type, to_variable}, execution) do
    with {:ok, from_node_id} <- bound_node_id(binding, from_variable) do
      neighbors = neighbor_node_ids(from_node_id, {direction, edge_type}, execution)
      {:ok, discovered_bindings(binding, neighbors, to_variable)}
    end
  end

  # An expand's from-variable must be bound by an earlier step.
  @spec bound_node_id(Plan.binding(), String.t()) :: {:ok, NodeId.t()} | {:error, Error.t()}
  defp bound_node_id(binding, variable) do
    case Map.fetch(binding, variable) do
      {:ok, node_id} -> {:ok, node_id}
      :error -> {:error, semantic_error({:unbound_variable, variable})}
    end
  end

  # Reads the from-node's snapshot through the context's node-snapshot lookup
  # and returns the neighbor ids reachable through half-edges of the given
  # direction and type, shared with the standing-query evaluator.
  @spec neighbor_node_ids(NodeId.t(), {Plan.direction(), String.t()}, t()) ::
          MapSet.t(NodeId.t())
  defp neighbor_node_ids(node_id, {direction, edge_type}, execution) do
    node_state = execution.context_template.get_node_snapshot.(node_id)
    neighbor_ids(node_state, direction, edge_type)
  end

  @spec neighbor_ids(NodeState.t() | nil, Plan.direction(), String.t()) :: MapSet.t(NodeId.t())
  defp neighbor_ids(%NodeState{} = node_state, direction, edge_type),
    do: Evaluator.neighbor_ids(node_state, direction, edge_type)

  # A node whose snapshot the lookup cannot provide has no half-edges to follow.
  defp neighbor_ids(nil, _direction, _edge_type), do: MapSet.new()

  # With `to_variable` unbound, one output binding per matching half-edge; with
  # it already bound, the binding survives only when the half-edge to that node
  # exists (the cycle check).
  @spec discovered_bindings(Plan.binding(), MapSet.t(NodeId.t()), String.t()) ::
          [Plan.binding()]
  defp discovered_bindings(binding, neighbors, to_variable) do
    if Map.has_key?(binding, to_variable) do
      if MapSet.member?(neighbors, binding[to_variable]), do: [binding], else: []
    else
      for neighbor_id <- neighbors, do: Map.put(binding, to_variable, neighbor_id)
    end
  end

  # An anchor evaluates the id expression and gains the variable on every
  # binding, one output binding per input binding.
  defp execute_step({:anchor, variable, {:node_id, id_expression}}, bindings, execution) do
    map_while_ok(bindings, &anchor_binding(&1, {variable, id_expression}, execution))
  end

  # A filter keeps the bindings whose expression evaluates to `true`; a false
  # or null (unknown) expression drops the binding.
  defp execute_step({:filter, expression}, bindings, execution) do
    with {:ok, filtered} <-
           map_while_ok(bindings, &filtered_binding(&1, expression, execution)) do
      {:ok, Enum.reject(filtered, &is_nil/1)}
    end
  end

  # An expand follows the from-node's half-edges: with the target
  # variable unbound it discovers one binding per matching half-edge; with it
  # already bound the binding survives only when the half-edge to that node
  # exists — the cycle check.
  defp execute_step(
         {:expand, from_variable, direction, edge_type, to_variable},
         bindings,
         execution
       ) do
    expansion = {from_variable, direction, edge_type, to_variable}

    with {:ok, expanded_groups} <-
           map_while_ok(bindings, &expand_binding(&1, expansion, execution)) do
      {:ok, List.flatten(expanded_groups)}
    end
  end

  # A scan binds every live node id in turn: one output binding per live node
  # per input binding, with one warning per executed scan because scans only
  # cover reified nodes and do not scale.
  defp execute_step({:anchor, variable, :scan}, bindings, execution) do
    Logger.warning(
      "one-shot query scan: binding every live node id to variable " <>
        inspect(variable) <> "; scans only see reified nodes and do not scale"
    )

    node_table = Graphs.fetch_component(execution.graph_id, :node_table)

    {:ok,
     for(
       binding <- bindings,
       node_id <- NodeRegistry.list_node_ids(node_table),
       do: Map.put(binding, variable, node_id)
     )}
  end

  # A set_property step writes the evaluated value for every binding and
  # leaves the bindings unchanged; a set_label step adds its label the same
  # way. Both go through the shared write-batch path, which groups the
  # operations by node id and applies one direct write batch per node.
  # A create_edge step creates one edge per binding through
  # NodeRouter.apply_edge/2, which returns only after both endpoints applied
  # their half-edges. Every step maps bindings to bindings — expand and scan
  # add variables, so they bind — but create_edge is pure creation: the edge
  # carries no data in tier 0, so each binding maps to itself. Concretely,
  # binding `%{"source" => s, "target" => t}` comes out unchanged after its
  # edge applies. If a later tier lets an edge carry properties, the
  # properties are their own write step and still add no variable.
  defp execute_step(
         {:create_edge, source_variable, edge_type, target_variable},
         bindings,
         execution
       ) do
    map_while_ok(
      bindings,
      &create_binding_edge(&1, {source_variable, edge_type, target_variable}, execution)
    )
  end

  # Creates the edge one binding names. After the edge applies, both
  # endpoints' cache entries are refreshed, so a read later in the same query
  # observes the edge the query created.
  @spec create_binding_edge(Plan.binding(), {String.t(), String.t(), String.t()}, t()) ::
          {:ok, Plan.binding()} | {:error, Error.t()}
  defp create_binding_edge(binding, {source_variable, edge_type, target_variable}, execution) do
    with {:ok, source_id} <- bound_node_id(binding, source_variable),
         {:ok, target_id} <- bound_node_id(binding, target_variable) do
      :ok = NodeRouter.apply_edge(execution.graph_id, {source_id, edge_type, target_id})
      refresh_snapshot_cache(source_id, execution)
      refresh_snapshot_cache(target_id, execution)
      {:ok, binding}
    end
  end

  # Applies one run of write steps: every leading write step joins the run, so
  # the first non-write step (or the end of the plan) ends it.
  @spec execute_write_run([Plan.step()], [Plan.binding()], t()) ::
          {:ok, [Plan.binding()]} | {:error, Error.t()}
  defp execute_write_run(steps, bindings, execution) do
    {write_steps, remaining} = Enum.split_while(steps, &write_step?/1)

    with {:ok, batches} <- write_batches(write_steps, bindings, execution) do
      :ok = apply_write_batches(batches, execution)
      execute_steps(remaining, bindings, execution)
    end
  end

  defp write_step?({:set_property, _, _, _}), do: true
  defp write_step?({:set_label, _, _}), do: true
  defp write_step?(_other), do: false

  # One operation per binding per write step, accumulated in step order and,
  # within a step, in binding order. A set_property evaluates its expression
  # against the binding (a read); a set_label needs no evaluation.
  @spec write_batches([Plan.step()], [Plan.binding()], t()) ::
          {:ok, %{optional(NodeId.t()) => [term()]}} | {:error, Error.t()}
  defp write_batches(write_steps, bindings, execution) do
    with {:ok, operations} <- write_operations(write_steps, bindings, execution) do
      {:ok, group_by_node_id(operations)}
    end
  end

  @spec write_operations([Plan.step()], [Plan.binding()], t()) ::
          {:ok, [{NodeId.t(), term()}]} | {:error, Error.t()}
  defp write_operations(write_steps, bindings, execution) do
    Enum.reduce_while(write_steps, {:ok, []}, fn step, {:ok, operations} ->
      case write_step_operations(step, bindings, execution) do
        {:ok, step_operations} -> {:cont, {:ok, operations ++ step_operations}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  @spec write_step_operations(Plan.step(), [Plan.binding()], t()) ::
          {:ok, [{NodeId.t(), term()}]} | {:error, Error.t()}
  defp write_step_operations(
         {:set_property, variable, property_key, expression},
         bindings,
         execution
       ) do
    map_while_ok(bindings, fn binding ->
      context = binding_context(binding, execution)

      with {:ok, node_id} <- bound_node_id(binding, variable),
           {:ok, value} <- evaluated_expression(expression, context) do
        {:ok, {node_id, {:set_property, property_key, value}}}
      end
    end)
  end

  defp write_step_operations({:set_label, variable, label}, bindings, _execution) do
    map_while_ok(bindings, fn binding ->
      with {:ok, node_id} <- bound_node_id(binding, variable) do
        {:ok, {node_id, {:add_label, label}}}
      end
    end)
  end

  # Groups (node id, operation) pairs into one batch per node id, each node's
  # operations in encounter order — step order across steps, binding order
  # within a step — which Enum.group_by preserves. Writes to distinct nodes
  # are independent synchronous calls, so the batches themselves carry no
  # order any reader depends on.
  @spec group_by_node_id([{NodeId.t(), term()}]) :: %{optional(NodeId.t()) => [term()]}
  defp group_by_node_id(operations) do
    Enum.group_by(operations, &elem(&1, 0), &elem(&1, 1))
  end

  # Applies every batch, continuing only once each write is applied by its
  # node: NodeRouter's direct write path is a synchronous call. After each
  # batch, the node's cache entry is refreshed with its new state, so reads
  # later in the query observe the writes done by the batches before them —
  # a clause in a Cypher query observes every write done by the clauses
  # before it, and never the writes of clauses after it.
  @spec apply_write_batches(%{optional(NodeId.t()) => [term()]}, t()) :: :ok
  defp apply_write_batches(batches, execution) do
    Enum.each(batches, fn {node_id, operations} ->
      :ok = NodeRouter.apply_write_operations(execution.graph_id, node_id, operations)
      refresh_snapshot_cache(node_id, execution)
    end)

    :ok
  end

  # Overwrites the per-query cache entry with the node's current state, so
  # later reads in the same query observe what the query wrote.
  @spec refresh_snapshot_cache(NodeId.t(), t()) :: NodeState.t()
  defp refresh_snapshot_cache(node_id, execution) do
    node_state = NodeRouter.get_node_snapshot(execution.graph_id, node_id)
    true = :ets.insert(execution.snapshot_cache, {node_id, node_state})
    node_state
  end

  # Anchors one binding: the expression's value must be a 16-byte node id or a
  # string-form id.
  @spec anchor_binding(Plan.binding(), {String.t(), Expression.t()}, t()) ::
          {:ok, Plan.binding()} | {:error, Error.t()}
  defp anchor_binding(binding, {variable, id_expression}, execution) do
    context = binding_context(binding, execution)

    with {:ok, value} <- evaluated_expression(id_expression, context),
         {:ok, node_id} <- anchor_node_id(value) do
      {:ok, Map.put(binding, variable, node_id)}
    end
  end

  @spec anchor_node_id(term()) :: {:ok, NodeId.t()} | {:error, Error.t()}
  defp anchor_node_id(node_id) when NodeId.is_node_id(node_id), do: {:ok, node_id}

  defp anchor_node_id(value) when is_binary(value) do
    case NodeId.parse(value) do
      {:ok, node_id} -> {:ok, node_id}
      {:error, :invalid_node_id} -> {:error, not_a_node_id_error(value)}
    end
  end

  defp anchor_node_id(value), do: {:error, not_a_node_id_error(value)}

  @spec not_a_node_id_error(term()) :: Error.t()
  defp not_a_node_id_error(value) do
    semantic_error(
      {:not_a_node_id, value},
      "the anchor expression did not evaluate to a node id"
    )
  end

  # The plan's output is the rows of its final project step; a plan without a
  # projection (an update-only query) yields no rows.
  @spec output_rows([Plan.binding()], Plan.t()) :: [row()]
  defp output_rows(bindings, %Plan{steps: steps}) do
    case List.last(steps) do
      {:project, _items, _distinct?} -> bindings
      _other -> []
    end
  end

  # The final project names its columns from plan.columns (the alias when
  # present, otherwise the variable name, otherwise the expression's source
  # text); an intermediate project names each item by its alias or the bare
  # variable it projects — the plan IR carries no source text for it.
  @spec project_columns([Plan.step()], t(), boolean()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  defp project_columns(_items, %__MODULE__{plan: %Plan{columns: columns}}, true),
    do: {:ok, columns}

  defp project_columns(items, _execution, false), do: item_column_names(items)

  @spec item_column_names([{String.t() | nil, Expression.t()}]) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  defp item_column_names(items) do
    map_while_ok(items, &item_column_name/1)
  end

  @spec item_column_name({String.t() | nil, Expression.t()}) ::
          {:ok, String.t()} | {:error, Error.t()}
  defp item_column_name({nil, %Expression.Variable{name: name}}), do: {:ok, name}

  defp item_column_name({alias_name, _expression}) when is_binary(alias_name),
    do: {:ok, alias_name}

  defp item_column_name({nil, _expression}),
    do:
      {:error, Error.new(:unsupported, "a project item without an alias must be a bare variable")}

  @spec project_rows([Plan.binding()], {[Plan.step()], [String.t()], boolean()}, t()) ::
          {:ok, [row()]} | {:error, Error.t()}
  defp project_rows(bindings, {items, columns, distinct?}, execution) do
    with {:ok, rows} <- map_while_ok(bindings, &project_row(&1, {items, columns}, execution)) do
      {:ok, distinct_rows(rows, distinct?)}
    end
  end

  # `distinct?` removes duplicate rows; row order is unspecified, so the first
  # occurrence kept by Enum.uniq is arbitrary.
  @spec distinct_rows([row()], boolean()) :: [row()]
  defp distinct_rows(rows, false), do: rows
  defp distinct_rows(rows, true), do: Enum.uniq(rows)

  @spec project_row(Plan.binding(), {[Plan.step()], [String.t()]}, t()) ::
          {:ok, row()} | {:error, Error.t()}
  defp project_row(binding, {items, columns}, execution) do
    context = binding_context(binding, execution)

    with {:ok, values} <-
           map_while_ok(items, fn {_alias, expression} ->
             evaluated_expression(expression, context)
           end) do
      {:ok, columns |> Enum.zip(values) |> Map.new()}
    end
  end

  # Evaluates one expression, failing the query on a runtime evaluation error.
  @spec evaluated_expression(Expression.t(), OneShotExpression.Context.t()) ::
          {:ok, term()} | {:error, Error.t()}
  defp evaluated_expression(expression, context) do
    case OneShotExpression.evaluate(expression, context) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, semantic_error(reason)}
    end
  end

  # Maps every element through `fun`, stopping at the first error.
  @spec map_while_ok([term()], (term() -> {:ok, term()} | {:error, Error.t()})) ::
          {:ok, [term()]} | {:error, Error.t()}
  defp map_while_ok(elements, fun) do
    Enum.reduce_while(elements, {:ok, []}, fn element, {:ok, mapped} ->
      case fun.(element) do
        {:ok, value} -> {:cont, {:ok, mapped ++ [value]}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  @spec binding_context(Plan.binding(), t()) :: OneShotExpression.Context.t()
  defp binding_context(binding, execution) do
    %{execution.context_template | bindings: binding}
  end

  @spec semantic_error(term()) :: Error.t()
  defp semantic_error(reason), do: semantic_error(reason, format_reason(reason))

  @spec semantic_error(term(), String.t()) :: Error.t()
  defp semantic_error(reason, message) do
    Error.new(:semantic, "one-shot query evaluation failed: " <> message,
      details: %{reason: reason}
    )
  end

  @spec format_reason(term()) :: String.t()
  defp format_reason({:missing_parameter, name}), do: "missing parameter $" <> name
  defp format_reason({:unbound_variable, name}), do: "unbound variable " <> name
  defp format_reason({:unknown_function, name}), do: "unknown function " <> name

  defp format_reason({:invalid_argument, message}) when is_binary(message), do: message

  defp format_reason({:invalid_property_access, message}) when is_binary(message), do: message

  defp format_reason({:not_a_node_id, value}),
    do: "the value is not a node id: " <> inspect(value)

  defp format_reason(reason), do: inspect(reason)
end
