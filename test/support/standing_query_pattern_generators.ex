defmodule StreamingGraph.Testing.StandingQueryPatternGenerators do
  @moduledoc """
  Generates small tree-shaped standing-query patterns for oracle/property tests.

  The generator builds a nested tree first, then flattens it into the engine's
  `%StreamingGraph.StandingQuery{}` IR.
  """

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @edge_types ["EVENT", "NEXT"]
  @event_types ["WRITE", "READ", "DELETE", "SEND"]

  @doc "Generates a rooted tree pattern. Depth is limited to 2 levels to keep cases small."
  @spec tree_pattern([String.t()]) :: StreamData.t(map())
  def tree_pattern(names) do
    StreamData.bind(StreamData.member_of(names), fn root_name ->
      available_child_names = List.delete(names, root_name)
      subpattern_tree(root_name, available_child_names, 2)
    end)
  end

  @doc "Converts a generated tree pattern into a compiled standing query struct."
  @spec build_standing_query(String.t(), map()) :: StandingQuery.t()
  def build_standing_query(case_prefix, root_pattern) do
    flattened =
      flatten_pattern(root_pattern, nil, %{subpatterns: %{}, parent_subpattern_ids: %{}})

    %StandingQuery{
      standing_query_id: "oracle-#{case_prefix}",
      name: "oracle-#{case_prefix}",
      root_subpattern_id: root_pattern.name,
      result_name: "rootId",
      subpatterns: flattened.subpatterns,
      parent_subpattern_ids: flattened.parent_subpattern_ids
    }
  end

  # Builds one subpattern node. `depth` limits how deep children may nest.
  defp subpattern_tree(name, available_child_names, depth) do
    StreamData.bind(local_predicates(), fn predicates ->
      StreamData.bind(child_patterns(available_child_names, depth), fn children ->
        StreamData.constant(%{name: name, local_predicates: predicates, children: children})
      end)
    end)
  end

  # Leaf nodes have no children.
  defp child_patterns(_available_child_names, 0), do: StreamData.constant([])

  defp child_patterns([], _depth), do: StreamData.constant([])

  # Generates 0..2 children, each consuming a distinct node name.
  defp child_patterns(available_child_names, depth) do
    max_children = min(length(available_child_names), 2)

    StreamData.bind(StreamData.integer(0..max_children), fn child_count ->
      pick_children(%{
        available_child_names: available_child_names,
        depth: depth - 1,
        child_count: child_count,
        children: []
      })
    end)
  end

  # Picks distinct children recursively so the pattern remains a tree.
  defp pick_children(%{child_count: 0, children: children}) do
    StreamData.constant(Enum.reverse(children))
  end

  defp pick_children(%{available_child_names: [], children: children}) do
    StreamData.constant(Enum.reverse(children))
  end

  defp pick_children(state) do
    StreamData.bind(StreamData.member_of(state.available_child_names), fn child_name ->
      remaining_names = List.delete(state.available_child_names, child_name)
      build_child_spec(Map.put(state, :remaining_names, remaining_names), child_name)
    end)
  end

  # Builds one child requirement and its subtree, then continues picking siblings.
  defp build_child_spec(state, child_name) do
    StreamData.bind(child_edge(), fn edge ->
      attach_child_pattern(Map.merge(state, %{edge: edge, child_name: child_name}))
    end)
  end

  # Attaches a generated child subtree and recurses to pick remaining siblings.
  defp attach_child_pattern(state) do
    StreamData.bind(
      subpattern_tree(state.child_name, state.remaining_names, state.depth),
      fn child_pattern ->
        child = Map.put(state.edge, :pattern, child_pattern)
        names_remaining_after_subtree = state.remaining_names -- subtree_names(child_pattern)

        pick_children(%{
          state
          | available_child_names: names_remaining_after_subtree,
            child_count: state.child_count - 1,
            children: [child | state.children]
        })
      end
    )
  end

  # Generates the direction and edge type for one child requirement.
  defp child_edge do
    StreamData.fixed_map(%{
      direction: StreamData.member_of([:incoming, :outgoing]),
      edge_type: StreamData.member_of(@edge_types)
    })
  end

  # Collects node names used in a pattern subtree.
  defp subtree_names(pattern) do
    [pattern.name | Enum.flat_map(pattern.children, fn child -> subtree_names(child.pattern) end)]
  end

  # Generates local predicates. Most nodes have no predicate; some constrain `type`.
  defp local_predicates do
    StreamData.frequency([
      {3, StreamData.constant([])},
      {2,
       StreamData.map(StreamData.member_of(@event_types), fn event_type ->
         [{:property_equals, "type", event_type}]
       end)}
    ])
  end

  # Flattens the nested generated pattern into the standing-query maps.
  defp flatten_pattern(pattern, parent_name, acc) do
    subpattern = %Subpattern{
      subpattern_id: pattern.name,
      local_predicates: pattern.local_predicates,
      child_requirements:
        Enum.map(pattern.children, fn child ->
          %ChildSubpatternRequirement{
            direction: child.direction,
            edge_type: child.edge_type,
            child_subpattern_id: child.pattern.name
          }
        end)
    }

    subpatterns = Map.put(acc.subpatterns, pattern.name, subpattern)
    parent_subpattern_ids = maybe_put_parent(acc.parent_subpattern_ids, pattern.name, parent_name)
    next_acc = %{subpatterns: subpatterns, parent_subpattern_ids: parent_subpattern_ids}

    Enum.reduce(pattern.children, next_acc, fn child, current_acc ->
      flatten_pattern(child.pattern, pattern.name, current_acc)
    end)
  end

  # Records the parent link for non-root subpatterns.
  defp maybe_put_parent(parent_subpattern_ids, _name, nil), do: parent_subpattern_ids

  defp maybe_put_parent(parent_subpattern_ids, name, parent_name) do
    Map.put(parent_subpattern_ids, name, parent_name)
  end
end
