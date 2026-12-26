defmodule StreamingGraph.Cypher.Normalizer.Decypher.BFS do
  @moduledoc """
  The breadth-first search that lowers one MATCH flush's pending edges into
  expand steps (rule 5 of section 10.5) and places the flush's filters as
  their variables become bound (rule 6).

  Edges whose endpoints are both bound already emit as existence checks
  before the search starts. The queue starts with the edges adjacent to the
  bound variables, in pattern-text order. Each outer pass visits one level:
  the inner loop drains the current level's edges while building the next
  level in an empty queue — with one bound endpoint an edge expands and
  binds the other endpoint, and every binding event emits the edges it just
  completed as checks immediately (before the filters it made placeable
  attach and before the next edge of the level is visited) and enqueues the
  newly bound variable's waiting edges, in text order. A level that empties
  with unbound variables remaining scan-anchors the first one in pattern
  order. Stop when the queue is empty and every pattern variable is bound.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Normalizer.Decypher.Pattern
  alias StreamingGraph.OneShot.Plan

  require Logger

  @typedoc "The search state: per-variable (text position, edge) pairs in text order, the queue of pairs waiting for the next level, the text positions not lowered yet (queued or still waiting for their first bound endpoint), the bound variables, the steps emitted so far, the filters still waiting to attach, and the number of levels visited so far."
  @type frontier :: %{
          adjacency: %{optional(String.t()) => [{non_neg_integer(), Pattern.edge()}]},
          queue: [{non_neg_integer(), Pattern.edge()}],
          pending: MapSet.t(non_neg_integer()),
          bindings: MapSet.t(String.t()),
          steps: [Plan.step()],
          unplaced: [Expression.t()],
          level: non_neg_integer()
        }

  @doc false
  @spec drain([Pattern.edge()], [String.t()], %{
          bindings: MapSet.t(String.t()),
          steps: [Plan.step()],
          filters: [Expression.t()]
        }) :: {:ok, %{steps: [Plan.step()], bindings: MapSet.t(String.t())}} | {:error, Error.t()}
  def drain(edges, pattern_variable_order, drain) do
    binding_map = binding_indices(drain.steps)
    {completed_checks, search_edges} = split_completed_edges(edges, drain.bindings)
    {placeable_filters, unplaced} = split_placeable_filters(drain.filters, drain.bindings)

    breadth_first_search(
      %{
        adjacency: build_edge_adjacency(search_edges),
        queue: compute_initial_queue(search_edges, drain.bindings),
        pending: MapSet.new(0..(length(search_edges) - 1)//1),
        bindings: drain.bindings,
        steps:
          insert_placements(
            drain.steps,
            line_up_placements(completed_checks, placeable_filters, binding_map)
          ),
        unplaced: unplaced,
        level: 0
      },
      pattern_variable_order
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

  # One pass splits the flush's edges (rule 5) by how the search starts on
  # them: an edge whose endpoints are both bound already emits as an
  # existence check right away — in pattern-text order — so it never enters
  # the search; the rest wait in the queue or for their first bound endpoint.
  @spec split_completed_edges([Pattern.edge()], MapSet.t(String.t())) ::
          {[Plan.step()], [Pattern.edge()]}
  defp split_completed_edges(edges, bindings) do
    {search_edges, checks} =
      Enum.flat_map_reduce(Enum.with_index(edges), [], fn {edge, _index}, checks ->
        case expand_for_edge(edge, bindings) do
          {:check, step} -> {[], [step | checks]}
          _waiting -> {[edge], checks}
        end
      end)

    {Enum.reverse(checks), search_edges}
  end

  # Splits the flush's filters (rule 6): a filter whose variables are all
  # bound already places over the existing steps, and the rest stay unplaced
  # for the search to attach as their variables become bound. The MATCH
  # labels come first (has_label filters), then the WHERE conjuncts, both in
  # query order.
  @spec split_placeable_filters([Expression.t()], MapSet.t(String.t())) ::
          {[Expression.t()], [Expression.t()]}
  defp split_placeable_filters(filters, bindings) do
    Enum.split_with(filters, fn filter ->
      MapSet.size(Expression.compute_unbound_variables(filter, bindings)) == 0
    end)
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

  # The insertion index of one completed check or placeable filter:
  # immediately after the step that binds the last of the variables it
  # references — for a check, the binding event that completed it — and a
  # placement that references no variable goes before the first step.
  @spec compute_insertion_index([String.t()], %{optional(String.t()) => non_neg_integer()}) ::
          integer()
  defp compute_insertion_index(variables, binding_map) do
    variables
    |> Enum.map(&Map.fetch!(binding_map, &1))
    |> Enum.max(fn -> -1 end)
  end

  # Lines the flush's placements up for insertion: each carries its
  # insertion index, and within one index — one binding event — the checks
  # that event completed come first (rule 5), each kind in its own order
  # (checks in pattern-text order, filters in query order).
  @spec line_up_placements(
          [Plan.step()],
          [Expression.t()],
          %{optional(String.t()) => non_neg_integer()}
        ) :: [{:check | :filter, integer(), non_neg_integer(), Plan.step()}]
  defp line_up_placements(completed_checks, placeable_filters, binding_map) do
    check_placements =
      Enum.with_index(completed_checks, fn step, seq ->
        {:check, compute_insertion_index(expand_variables(step), binding_map), seq, step}
      end)

    filter_placements =
      Enum.with_index(placeable_filters, fn filter, seq ->
        {:filter,
         compute_insertion_index(Expression.collect_variables_in_text_order(filter), binding_map),
         seq, {:filter, filter}}
      end)

    check_placements ++ filter_placements
  end

  # The two variables a check step's edge joins.
  @spec expand_variables(Plan.step()) :: [String.t()]
  defp expand_variables({:expand, from, _direction, _edge_type, to}), do: [from, to]

  # Inserts the placements into the steps: each at its computed index
  # (immediately after the binding step), a no-variable placement before the
  # first step.
  @spec insert_placements([Plan.step()], [
          {:check | :filter, integer(), non_neg_integer(), Plan.step()}
        ]) ::
          [Plan.step()]
  defp insert_placements(base_steps, placements) do
    by_index = Enum.group_by(placements, &elem(&1, 1))

    before_first = placements_at_index(by_index, -1)

    middle =
      base_steps
      |> Enum.with_index()
      |> Enum.flat_map(fn {step, index} -> [step | placements_at_index(by_index, index)] end)

    before_first ++ middle
  end

  # The placements at one index: checks before filters (a completed edge
  # checks before the filters the same binding event made placeable), each
  # kind in its own text order.
  @spec placements_at_index(%{optional(integer()) => [tuple()]}, integer()) :: [Plan.step()]
  defp placements_at_index(by_index, index) do
    by_index
    |> Map.get(index, [])
    |> Enum.sort_by(fn {kind, _index, seq, _step} -> {placement_rank(kind), seq} end)
    |> Enum.map(&elem(&1, 3))
  end

  defp placement_rank(:check), do: 0
  defp placement_rank(:filter), do: 1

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

  defp breadth_first_search(frontier, pattern_variable_order) do
    frontier
    |> Stream.iterate(fn
      %{queue: []} = frontier ->
        anchor_unbound_variable(frontier, pattern_variable_order)

      frontier ->
        visit_level(frontier)
    end)
    |> Enum.find(&search_complete?(&1, pattern_variable_order))
  end

  # Inner loop: drain the current level while building the next one in an
  # empty queue. The level counter counts visited levels; a scan anchor
  # binds a variable between levels and is not a level of its own.
  defp visit_level(%{queue: current_level, level: level} = frontier) do
    Logger.debug(fn ->
      "one-shot expand BFS: level #{level + 1}: visiting #{length(current_level)} edge(s), bindings so far: #{inspect(MapSet.to_list(frontier.bindings))}"
    end)

    Enum.reduce(current_level, %{frontier | queue: [], level: level + 1}, &visit_edge/2)
  end

  # Visits one queued edge: with one bound endpoint the edge expands and
  # binds the other endpoint. An edge this level's earlier binding events
  # already completed left the pending set when its check emitted, so
  # visiting skips it.
  defp visit_edge({index, edge}, frontier) do
    if MapSet.member?(frontier.pending, index) do
      case expand_for_edge(edge, frontier.bindings) do
        {:bind, step, variable} ->
          %{
            frontier
            | steps: frontier.steps ++ [step],
              pending: MapSet.delete(frontier.pending, index)
          }
          |> bind_variable(variable)

        {:check, step} ->
          # Unreachable while every completed edge leaves the pending set at
          # the binding event that completed it; kept so the case stays total.
          %{
            frontier
            | steps: frontier.steps ++ [step],
              pending: MapSet.delete(frontier.pending, index)
          }

        :none ->
          # Unreachable for a queued edge: it enqueued with a bound endpoint.
          frontier
      end
    else
      frontier
    end
  end

  # Nothing reaches the anchor step from an edge, so a scan is the only way
  # to bind this variable.
  defp anchor_unbound_variable(frontier, pattern_variable_order) do
    unbound_variable =
      Enum.find(pattern_variable_order, &(not MapSet.member?(frontier.bindings, &1)))

    %{frontier | steps: frontier.steps ++ [{:anchor, unbound_variable, :scan}]}
    |> bind_variable(unbound_variable)
  end

  # The protocol of one binding event (rules 5 and 6): the binding completes
  # every adjacent edge whose other endpoint is bound, each of which emits
  # as an existence check immediately; then the filters the binding made
  # placeable attach; then the newly bound variable's waiting edges join the
  # next level's queue.
  defp bind_variable(frontier, variable) do
    %{frontier | bindings: MapSet.put(frontier.bindings, variable)}
    |> emit_completed_checks(variable)
    |> attach_placeable_filters()
    |> enqueue_neighbor_edges(variable)
  end

  # Emits the edges this binding completed (rule 5): both endpoints are now
  # bound, so each becomes an existence check at once, in pattern-text
  # order. A completed edge leaves the pending set and the queue — it is
  # never visited again.
  @spec emit_completed_checks(frontier(), String.t()) :: frontier()
  defp emit_completed_checks(frontier, variable) do
    {completed_indices, check_steps} =
      frontier.adjacency
      |> Map.get(variable, [])
      |> Enum.filter(&MapSet.member?(frontier.pending, elem(&1, 0)))
      |> Enum.flat_map(fn {index, edge} ->
        case expand_for_edge(edge, frontier.bindings) do
          {:check, step} -> [{index, step}]
          _waiting -> []
        end
      end)
      |> Enum.unzip()

    completed = MapSet.new(completed_indices)

    %{
      frontier
      | steps: frontier.steps ++ check_steps,
        pending: MapSet.difference(frontier.pending, completed),
        queue: Enum.reject(frontier.queue, &MapSet.member?(completed, elem(&1, 0)))
    }
  end

  defp attach_placeable_filters(frontier) do
    {attached, unplaced} =
      Enum.split_with(frontier.unplaced, fn filter ->
        Enum.all?(Expression.collect_variables_in_text_order(filter), fn variable ->
          MapSet.member?(frontier.bindings, variable)
        end)
      end)

    %{frontier | steps: frontier.steps ++ Enum.map(attached, &{:filter, &1}), unplaced: unplaced}
  end

  # Enqueues the newly bound variable's edges that wait for their other
  # endpoint, in text order: the edges this binding completed were just
  # emitted as checks, so what is left in the pending set expands. An
  # enqueued edge stays pending until it expands or a later binding event
  # completes it.
  defp enqueue_neighbor_edges(frontier, variable) do
    to_enqueue =
      frontier.adjacency
      |> Map.get(variable, [])
      |> Enum.filter(fn {index, edge} ->
        MapSet.member?(frontier.pending, index) and
          match?({:bind, _step, _variable}, expand_for_edge(edge, frontier.bindings))
      end)

    %{frontier | queue: frontier.queue ++ to_enqueue}
  end

  # Stop when the queue is empty and every pattern variable is bound.
  defp search_complete?(%{queue: []} = frontier, pattern_variable_order),
    do: Enum.all?(pattern_variable_order, &MapSet.member?(frontier.bindings, &1))

  defp search_complete?(_frontier, _pattern_variable_order), do: false

  # Every pattern variable is bound at this point, so a leftover filter
  # references a variable no step binds.
  defp settle(%{unplaced: [], steps: steps, bindings: bindings}),
    do: {:ok, %{steps: steps, bindings: bindings}}

  defp settle(%{unplaced: [filter | _rest], bindings: bindings}) do
    unbound = Expression.compute_unbound_variables(filter, bindings)
    variable = Enum.min(MapSet.to_list(unbound))

    {:error,
     Error.new(:unsupported, "filter references unbound variable #{variable}",
       details: %{variable: variable}
     )}
  end
end
