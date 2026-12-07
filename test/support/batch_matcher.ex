defmodule StreamingGraph.Testing.BatchMatcher do
  @moduledoc """
  Brute-force reference matcher for compiled standing queries (section 14.2).

  The graph is a plain map from node id to node data:

      %{
        node_id => %{
          properties: %{String.t() => term()},
          labels: MapSet.t(String.t()),
          half_edges: MapSet.t({:incoming | :outgoing, String.t(), node_id})
        }
      }

  `StreamingGraph.NodeState` structs also work because they expose the same
  fields. Half-edges use the engine convention: an edge `source -[type]-> target`
  stores `{:outgoing, type, target}` on `source` and `{:incoming, type, source}`
  on `target`.

  Every node is tried as the root. Local predicates prune first, then child
  requirements are satisfied recursively by scanning the node's half-edges and
  backtracking over every candidate neighbor. There is no incremental state and
  no process involvement; the only goal is to be simple and trustworthy.
  """

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @type node_id :: term()
  @type node_data :: %{
          optional(:properties) => %{String.t() => term()},
          optional(:labels) => MapSet.t(String.t()),
          optional(:half_edges) => MapSet.t({StandingQuery.direction(), String.t(), node_id()})
        }
  @type graph :: %{optional(node_id()) => node_data()}

  @doc "Returns the ids of every node that satisfies the standing query's root subpattern."
  @spec match(graph(), StandingQuery.t()) :: MapSet.t(node_id())
  def match(graph, %StandingQuery{} = standing_query) do
    root_subpattern = StandingQuery.root_subpattern(standing_query)

    graph
    |> Map.keys()
    |> Enum.filter(fn node_id ->
      subpattern_satisfied?(graph, node_id, root_subpattern, standing_query, MapSet.new())
    end)
    |> MapSet.new()
  end

  defp subpattern_satisfied?(graph, node_id, %Subpattern{} = subpattern, standing_query, visited) do
    with false <- MapSet.member?(visited, subpattern.subpattern_id),
         {:ok, node} <- Map.fetch(graph, node_id) do
      visited = MapSet.put(visited, subpattern.subpattern_id)

      local_predicates_hold?(node, subpattern.local_predicates) and
        Enum.all?(subpattern.child_requirements, fn requirement ->
          child_requirement_satisfied?(graph, node, requirement, standing_query, visited)
        end)
    else
      _unsatisfied -> false
    end
  end

  defp child_requirement_satisfied?(
         graph,
         node,
         %ChildSubpatternRequirement{} = requirement,
         standing_query,
         visited
       ) do
    child_subpattern = Map.fetch!(standing_query.subpatterns, requirement.child_subpattern_id)

    node
    |> half_edges()
    |> Enum.any?(fn {direction, edge_type, neighbor_id} ->
      direction == requirement.direction and edge_type == requirement.edge_type and
        subpattern_satisfied?(graph, neighbor_id, child_subpattern, standing_query, visited)
    end)
  end

  defp local_predicates_hold?(node, local_predicates) do
    Enum.all?(local_predicates, fn predicate -> predicate_holds?(node, predicate) end)
  end

  defp predicate_holds?(node, {:property_equals, property_key, literal}) do
    case Map.fetch(properties(node), property_key) do
      {:ok, value} -> value == literal
      :error -> false
    end
  end

  defp predicate_holds?(node, {:property_is_null, property_key}) do
    Map.get(properties(node), property_key) == nil
  end

  defp predicate_holds?(node, {:property_is_not_null, property_key}) do
    Map.get(properties(node), property_key) != nil
  end

  defp predicate_holds?(node, {:property_matches_regex, property_key, compiled_regex}) do
    case Map.fetch(properties(node), property_key) do
      {:ok, value} when is_binary(value) -> Regex.match?(compiled_regex, value)
      _missing_or_not_a_string -> false
    end
  end

  defp predicate_holds?(node, {:has_label, label}) do
    MapSet.member?(labels(node), label)
  end

  defp properties(node), do: Map.get(node, :properties, %{})
  defp labels(node), do: Map.get(node, :labels, MapSet.new())
  defp half_edges(node), do: Map.get(node, :half_edges, MapSet.new())
end
