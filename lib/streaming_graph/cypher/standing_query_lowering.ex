defmodule StreamingGraph.Cypher.StandingQueryLowering do
  @moduledoc """
  Lowers the tiny tier-0 normalized Cypher standing-query form into a
  `%StreamingGraph.StandingQuery{}`.

  Supported shape (tier 0 only):

  * `MATCH` node/relationship patterns (named nodes, named/unnamed relationships,
    single edge type label, left/right direction)
  * `WHERE` conjunction of equality predicates in the form `var.property = "literal"`
  * `RETURN DISTINCT id(var) AS alias`

  Anything else returns `{:error, %StreamingGraph.Cypher.Error{}}`.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalized.StandingQuery, as: NormalizedStandingQuery
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @spec lower(term(), keyword()) :: {:ok, StandingQuery.t()} | {:error, Error.t()}
  def lower(normalized, options \\ [])

  def lower(%NormalizedStandingQuery{} = normalized, options) do
    with {:ok, root_variable} <- fetch_root_variable(normalized),
         {:ok, graph} <- build_graph(normalized.patterns),
         :ok <- validate_connected_tree(graph, root_variable),
         {:ok, predicates_by_variable} <- group_predicates(normalized.where),
         :ok <- validate_predicate_variables(predicates_by_variable, graph.nodes),
         {:ok, subpatterns} <- build_subpatterns(graph, root_variable, predicates_by_variable),
         {:ok, parent_subpattern_ids} <- build_parent_subpattern_ids(graph, root_variable) do
      standing_query = %StandingQuery{
        standing_query_id: Keyword.get(options, :standing_query_id, root_variable),
        name: Keyword.get(options, :name, root_variable),
        root_subpattern_id: root_variable,
        result_name: normalized.return.alias,
        subpatterns: subpatterns,
        parent_subpattern_ids: parent_subpattern_ids
      }

      {:ok, standing_query}
    end
  end

  def lower(_other, _options) do
    unsupported("expected a normalized tier-0 standing query")
  end

  defp fetch_root_variable(%NormalizedStandingQuery{return: %{variable: variable, alias: alias}})
       when is_binary(variable) and is_binary(alias) do
    {:ok, variable}
  end

  defp fetch_root_variable(_normalized) do
    unsupported("RETURN must be DISTINCT id(var) AS alias")
  end

  defp build_graph(patterns) when is_list(patterns) and patterns != [] do
    Enum.reduce_while(patterns, {:ok, %{nodes: MapSet.new(), edges: []}}, fn pattern,
                                                                             {:ok, graph} ->
      case add_pattern(pattern, graph) do
        {:ok, graph} -> {:cont, {:ok, graph}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp build_graph(_patterns),
    do: unsupported("MATCH must contain at least one node/relationship pattern")

  defp add_pattern(pattern, graph) when is_list(pattern) do
    case pattern do
      [%{kind: :node, variable: first} | rest] when is_binary(first) ->
        graph = %{graph | nodes: MapSet.put(graph.nodes, first)}
        add_pattern_elements(rest, first, graph)

      _other ->
        unsupported("MATCH patterns must start with a named node")
    end
  end

  defp add_pattern(_pattern, _graph),
    do: unsupported("MATCH pattern must be a list of path elements")

  defp add_pattern_elements([], _current_node, graph), do: {:ok, graph}

  defp add_pattern_elements(
         [
           %{kind: :relationship, direction: direction, edge_type: edge_type},
           %{kind: :node, variable: next_node} | rest
         ],
         current_node,
         graph
       )
       when direction in [:left, :right] and is_binary(edge_type) and is_binary(next_node) do
    edge = normalize_edge({current_node, next_node, direction, edge_type})
    graph = %{graph | nodes: MapSet.put(graph.nodes, next_node), edges: graph.edges ++ [edge]}

    add_pattern_elements(rest, next_node, graph)
  end

  defp add_pattern_elements(
         [%{kind: :relationship, direction: :none} | _rest],
         _current_node,
         _graph
       ) do
    unsupported("undirected relationships are not supported in tier-0 standing queries")
  end

  defp add_pattern_elements(_elements, _current_node, _graph) do
    unsupported("MATCH patterns must alternate named nodes and typed relationships")
  end

  # Normalizes an edge into {from_node, to_node, edge_type} in the Cypher arrow direction.
  defp normalize_edge({left_node, right_node, :right, edge_type}),
    do: {left_node, right_node, edge_type}

  defp normalize_edge({left_node, right_node, :left, edge_type}),
    do: {right_node, left_node, edge_type}

  defp validate_connected_tree(%{nodes: nodes, edges: edges}, root_variable) do
    cond do
      not MapSet.member?(nodes, root_variable) ->
        unsupported("RETURN id(#{root_variable}) must reference a node bound in MATCH")

      has_duplicate_edge?(edges) ->
        unsupported("MATCH contains duplicate relationship constraints")

      true ->
        undirected = Enum.map(edges, fn {from, to, _type} -> MapSet.new([from, to]) end)

        if connected?(nodes, undirected) and length(edges) == MapSet.size(nodes) - 1 do
          :ok
        else
          unsupported("MATCH pattern must form a connected tree")
        end
    end
  end

  defp has_duplicate_edge?(edges) do
    edges
    |> Enum.map(fn {from, to, type} -> {from, to, type} end)
    |> then(&(length(&1) != length(Enum.uniq(&1))))
  end

  defp connected?(nodes, _undirected) when nodes == %MapSet{}, do: true

  defp connected?(nodes, undirected) do
    case MapSet.to_list(nodes) do
      [] -> true
      [_single] -> true
      [start | _rest] -> walk([start], MapSet.new([start]), undirected) |> MapSet.equal?(nodes)
    end
  end

  defp walk([], visited, _undirected), do: visited

  defp walk([current | rest], visited, undirected) do
    neighbors =
      undirected
      |> Enum.flat_map(fn pair ->
        pair_list = MapSet.to_list(pair)

        case pair_list do
          [^current, other] -> [other]
          [other, ^current] -> [other]
          _other -> []
        end
      end)
      |> Enum.reject(&MapSet.member?(visited, &1))

    walk(rest ++ neighbors, Enum.reduce(neighbors, visited, &MapSet.put(&2, &1)), undirected)
  end

  defp group_predicates(predicates) when is_list(predicates) do
    Enum.reduce_while(predicates, {:ok, %{}}, fn predicate, {:ok, acc} ->
      case predicate do
        %{variable: variable, property: property, value: value}
        when is_binary(variable) and is_binary(property) and is_binary(value) ->
          {:cont,
           {:ok,
            Map.update(
              acc,
              variable,
              [{:property_equals, property, value}],
              &(&1 ++ [{:property_equals, property, value}])
            )}}

        _other ->
          {:halt,
           unsupported(
             "WHERE must be a conjunction of variable.property = \"literal\" predicates"
           )}
      end
    end)
  end

  defp group_predicates(_predicates),
    do: unsupported("WHERE must contain supported equality predicates")

  defp validate_predicate_variables(predicates_by_variable, nodes) do
    unknown = predicates_by_variable |> Map.keys() |> Enum.reject(&MapSet.member?(nodes, &1))

    case unknown do
      [] -> :ok
      [variable | _rest] -> unsupported("WHERE references unknown MATCH variable #{variable}")
    end
  end

  defp build_subpatterns(%{nodes: nodes, edges: edges}, root_variable, predicates_by_variable) do
    adjacency = adjacency(edges)

    nodes
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn node, {:ok, acc} ->
      local_predicates = Map.get(predicates_by_variable, node, [])
      child_requirements = child_requirements(node, root_variable, adjacency)

      subpattern = %Subpattern{
        subpattern_id: node,
        local_predicates: local_predicates,
        child_requirements: child_requirements
      }

      {:cont, {:ok, Map.put(acc, node, subpattern)}}
    end)
  end

  # Builds undirected adjacency with edge metadata.
  defp adjacency(edges) do
    Enum.reduce(edges, %{}, fn {from, to, edge_type}, acc ->
      acc
      |> Map.update(
        from,
        [%{neighbor: to, direction: :outgoing, edge_type: edge_type}],
        fn entries ->
          entries ++ [%{neighbor: to, direction: :outgoing, edge_type: edge_type}]
        end
      )
      |> Map.update(
        to,
        [%{neighbor: from, direction: :incoming, edge_type: edge_type}],
        fn entries ->
          entries ++ [%{neighbor: from, direction: :incoming, edge_type: edge_type}]
        end
      )
    end)
  end

  defp child_requirements(node, root_variable, adjacency) do
    parent = parent_of(node, root_variable, adjacency)

    adjacency
    |> Map.get(node, [])
    |> Enum.reject(fn %{neighbor: neighbor} -> neighbor == parent end)
    |> Enum.map(fn %{neighbor: neighbor, direction: direction, edge_type: edge_type} ->
      %ChildSubpatternRequirement{
        direction: direction,
        edge_type: edge_type,
        child_subpattern_id: neighbor
      }
    end)
  end

  defp build_parent_subpattern_ids(%{nodes: nodes, edges: edges}, root_variable) do
    adjacency = adjacency(edges)
    parents = bfs_parents(root_variable, adjacency)

    nodes
    |> Enum.sort()
    |> Enum.reject(&(&1 == root_variable))
    |> Enum.reduce_while({:ok, %{}}, fn node, {:ok, acc} ->
      case Map.get(parents, node) do
        nil ->
          {:halt,
           unsupported("MATCH pattern must form a connected tree rooted at #{root_variable}")}

        parent ->
          {:cont, {:ok, Map.put(acc, node, parent)}}
      end
    end)
  end

  defp parent_of(root_variable, root_variable, _adjacency), do: nil

  defp parent_of(node, root_variable, adjacency) do
    parents = bfs_parents(root_variable, adjacency)
    Map.get(parents, node)
  end

  defp bfs_parents(root_variable, adjacency) do
    state = %{
      queue: [root_variable],
      visited: MapSet.new([root_variable]),
      parents: %{root_variable => nil}
    }

    do_bfs(state, adjacency)
  end

  defp do_bfs(%{queue: []} = state, _adjacency), do: state.parents

  defp do_bfs(%{queue: [current | rest], visited: visited, parents: parents}, adjacency) do
    neighbors =
      adjacency
      |> Map.get(current, [])
      |> Enum.map(& &1.neighbor)
      |> Enum.reject(&MapSet.member?(visited, &1))
      |> Enum.sort()

    next_state =
      Enum.reduce(neighbors, %{queue: rest, visited: visited, parents: parents}, fn neighbor,
                                                                                    acc ->
        %{
          queue: acc.queue ++ [neighbor],
          visited: MapSet.put(acc.visited, neighbor),
          parents: Map.put(acc.parents, neighbor, current)
        }
      end)

    do_bfs(next_state, adjacency)
  end

  defp unsupported(message) do
    {:error, Error.new(:unsupported_standing_query_shape, message, %{})}
  end
end
