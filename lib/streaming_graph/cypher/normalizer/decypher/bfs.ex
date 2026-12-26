defmodule StreamingGraph.Cypher.Normalizer.Decypher.BFS do
  @moduledoc """
  The breadth-first search that lowers one MATCH flush's pending edges into
  expand steps (rule 5 of section 10.5) and attaches the flush's filters as
  their variables become bound (rule 6).

  The queue starts with the edges adjacent to the anchors, in pattern-text
  order. Each outer pass visits one level: the inner loop drains the current
  level's edges while building the next level in an empty queue — with one
  bound endpoint an edge expands and binds the other endpoint; with both
  endpoints bound it only checks the edge, and each binding event enqueues
  the newly bound variable's ready edges, in text order. A level that
  empties with unbound variables remaining scan-anchors the first one in
  pattern order. Stop when the queue is empty and every pattern variable is
  bound.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Normalizer.Decypher.Pattern
  alias StreamingGraph.OneShot.Plan

  require Logger

  @typedoc "The search state: per-variable (text position, edge) pairs in text order, the queue of pairs waiting for the next level, the positions not enqueued yet, the bound variables, the steps emitted so far, and the filters still waiting to attach."
  @type frontier :: %{
          adjacency: %{optional(String.t()) => [{non_neg_integer(), Pattern.edge()}]},
          queue: [{non_neg_integer(), Pattern.edge()}],
          unenqueued: MapSet.t(non_neg_integer()),
          bindings: MapSet.t(String.t()),
          steps: [Plan.step()],
          unplaced: [Expression.t()]
        }

  @doc false
  @spec drain([Pattern.edge()], [String.t()], %{
          bindings: MapSet.t(String.t()),
          steps: [Plan.step()],
          unplaced: [Expression.t()]
        }) :: {:ok, %{steps: [Plan.step()], bindings: MapSet.t(String.t())}} | {:error, Error.t()}
  def drain(edges, variable_order, drain) do
    queue = compute_initial_queue(edges, drain.bindings)

    breadth_first_search(
      %{
        adjacency: build_edge_adjacency(edges),
        queue: queue,
        unenqueued:
          MapSet.difference(
            MapSet.new(0..(length(edges) - 1)//1),
            MapSet.new(queue, &elem(&1, 0))
          ),
        bindings: drain.bindings,
        steps: drain.steps,
        unplaced: drain.unplaced
      },
      variable_order
    )
    |> settle()
  end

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

  @doc false
  @spec expression_variables(Expression.t()) :: MapSet.t(String.t())
  def expression_variables(%Expression.Variable{name: name}), do: MapSet.new([name])
  def expression_variables(%Expression.Property{base: base}), do: expression_variables(base)
  def expression_variables(%Expression.HasLabel{variable: variable}), do: MapSet.new([variable])

  def expression_variables(%Expression.Function{arguments: arguments}) do
    Enum.reduce(arguments, MapSet.new(), fn argument, variables ->
      MapSet.union(variables, expression_variables(argument))
    end)
  end

  def expression_variables(%Expression.Binary{left: left, right: right}),
    do: MapSet.union(expression_variables(left), expression_variables(right))

  def expression_variables(%Expression.Not{operand: operand}), do: expression_variables(operand)

  def expression_variables(%Expression.IsNull{operand: operand}),
    do: expression_variables(operand)

  def expression_variables(%Expression.Literal{}), do: MapSet.new()
  def expression_variables(%Expression.Parameter{}), do: MapSet.new()

  @doc false
  @spec compute_unbound_variables(Expression.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  def compute_unbound_variables(expression, bindings),
    do: MapSet.difference(expression_variables(expression), bindings)

  @spec unbound_filter_variable(String.t()) :: {:error, Error.t()}
  def unbound_filter_variable(variable) do
    {:error,
     Error.new(:unsupported, "filter references unbound variable #{variable}",
       details: %{variable: variable}
     )}
  end

  defp compute_initial_queue(edges, bindings) do
    Enum.flat_map(Enum.with_index(edges), fn {edge, index} ->
      if MapSet.member?(bindings, edge.left) or MapSet.member?(bindings, edge.right),
        do: [{index, edge}],
        else: []
    end)
  end

  # Adjacency: one map entry per variable to its (text position, edge) pairs,
  # in edge text order — the order the edges appear in the pattern text, so
  # position ties adjacent variables' pairs together in one global order.
  # A self-loop appears once under its variable, not twice, so each edge
  # enqueues exactly once.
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

  defp breadth_first_search(frontier, variable_order) do
    frontier
    |> Stream.iterate(fn
      %{queue: []} = frontier -> anchor_unbound_variable(frontier, variable_order)
      frontier -> visit_level(frontier)
    end)
    |> Enum.find(&search_complete?(&1, variable_order))
  end

  # Inner loop: drain the current level while building the next one in an
  # empty queue.
  defp visit_level(%{queue: current_level} = frontier) do
    Logger.debug(fn ->
      "one-shot expand BFS: visiting level of #{length(current_level)} edge(s), bindings so far: #{inspect(MapSet.to_list(frontier.bindings))}"
    end)

    Enum.reduce(current_level, %{frontier | queue: []}, &visit_edge/2)
  end

  defp visit_edge({_index, edge}, frontier) do
    case expand_for_edge(edge, frontier.bindings) do
      {:bind, step, variable} ->
        %{frontier | steps: frontier.steps ++ [step]}
        |> bind_variable(variable)

      {:check, step} ->
        %{frontier | steps: frontier.steps ++ [step]}
    end
  end

  # Nothing reaches the anchor step from an edge, so a scan is the only way
  # to bind this variable.
  defp anchor_unbound_variable(frontier, variable_order) do
    unbound_variable = Enum.find(variable_order, &(not MapSet.member?(frontier.bindings, &1)))

    %{frontier | steps: frontier.steps ++ [{:anchor, unbound_variable, :scan}]}
    |> bind_variable(unbound_variable)
  end

  defp bind_variable(frontier, variable) do
    %{frontier | bindings: MapSet.put(frontier.bindings, variable)}
    |> enqueue_neighbor_edges(variable)
    |> attach_placeable_filters()
  end

  defp enqueue_neighbor_edges(frontier, variable) do
    to_enqueue =
      frontier.adjacency
      |> Map.get(variable, [])
      |> Enum.filter(&MapSet.member?(frontier.unenqueued, elem(&1, 0)))

    unenqueued = MapSet.difference(frontier.unenqueued, MapSet.new(to_enqueue, &elem(&1, 0)))
    %{frontier | queue: frontier.queue ++ to_enqueue, unenqueued: unenqueued}
  end

  defp attach_placeable_filters(frontier) do
    {attached, unplaced} =
      Enum.split_with(frontier.unplaced, fn filter ->
        MapSet.subset?(expression_variables(filter), frontier.bindings)
      end)

    %{frontier | steps: frontier.steps ++ Enum.map(attached, &{:filter, &1}), unplaced: unplaced}
  end

  # Stop when the queue is empty and every pattern variable is bound.
  defp search_complete?(%{queue: []} = frontier, variable_order),
    do: Enum.all?(variable_order, &MapSet.member?(frontier.bindings, &1))

  defp search_complete?(_frontier, _variable_order), do: false

  # Every pattern variable is bound at this point, so a leftover filter
  # references a variable no step binds.
  defp settle(%{unplaced: [], steps: steps, bindings: bindings}),
    do: {:ok, %{steps: steps, bindings: bindings}}

  defp settle(%{unplaced: [filter | _rest], bindings: bindings}) do
    unbound = compute_unbound_variables(filter, bindings)
    unbound_filter_variable(Enum.min(MapSet.to_list(unbound)))
  end
end
