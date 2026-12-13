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
  on `target`. They may also be given as `StreamingGraph.Testing.HalfEdge`
  structs; both forms are normalized before matching.

  Every node is tried as the root. Local predicates prune first, then child
  requirements are satisfied recursively by scanning the node's half-edges and
  backtracking over every candidate neighbor. There is no incremental state and
  no process involvement; the only goal is to be simple and trustworthy.

  The graph is fully reified, not a live graph with writes still in flight, so
  every edge must already exist as reciprocal half-edges on both endpoints.
  `match/2` raises `ArgumentError` when a half-edge is one-sided or points to a
  missing node.
  """

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.Testing.HalfEdge

  @type node_id :: term()
  @type half_edge :: HalfEdge.t() | {StandingQuery.direction(), String.t(), node_id()}
  @type node_data :: %{
          optional(:properties) => %{String.t() => term()},
          optional(:labels) => MapSet.t(String.t()),
          optional(:half_edges) => MapSet.t(half_edge())
        }
  @type graph :: %{optional(node_id()) => node_data()}
  @type evaluation_context :: %{
          graph: graph(),
          standing_query: StandingQuery.t(),
          visited: MapSet.t(StandingQuery.subpattern_id())
        }

  @doc """
  Returns the set of ids of every node that satisfies the standing query's root subpattern.

  The result is a `MapSet` so callers can compare matches as a set regardless of
  graph iteration order.
  """
  @spec match(graph(), StandingQuery.t()) :: MapSet.t(node_id())
  def match(graph, %StandingQuery{} = standing_query) do
    root_subpattern = StandingQuery.root_subpattern(standing_query)
    context = %{graph: graph, standing_query: standing_query, visited: MapSet.new()}

    graph
    |> Map.keys()
    |> Enum.filter(fn node_id -> subpattern_satisfied?(context, node_id, root_subpattern) end)
    |> MapSet.new()
  end

  defp subpattern_satisfied?(context, node_id, %Subpattern{} = subpattern) do
    with false <- MapSet.member?(context.visited, subpattern.subpattern_id),
         {:ok, node} <- Map.fetch(context.graph, node_id),
         true <- local_predicates_hold?(node, subpattern.local_predicates) do
      context = %{context | visited: MapSet.put(context.visited, subpattern.subpattern_id)}

      Enum.all?(subpattern.child_requirements, fn child_requirement ->
        child_subpattern =
          Map.fetch!(context.standing_query.subpatterns, child_requirement.child_subpattern_id)

        Enum.any?(
          candidate_neighbor_ids(context, node_id, child_requirement),
          &subpattern_satisfied?(context, &1, child_subpattern)
        )
      end)
    else
      _unsatisfied -> false
    end
  end

  # Candidate neighbors are the ones reachable by a half-edge of the required
  # direction and type. Every such half-edge must have its reciprocal already,
  # because the graph is fully reified.
  defp candidate_neighbor_ids(context, node_id, child_requirement) do
    node = Map.fetch!(context.graph, node_id)

    node
    |> half_edges()
    |> Enum.filter(fn %HalfEdge{} = half_edge ->
      half_edge.direction == child_requirement.direction and
        half_edge.edge_type == child_requirement.edge_type
    end)
    |> Enum.map(fn %HalfEdge{} = half_edge ->
      ensure_reciprocal_half_edge!(context, node_id, half_edge)
      half_edge.neighbor_id
    end)
  end

  # The live engine stores both directions of every edge, and a missing half-edge
  # there only means the write has not arrived yet. In a fully reified graph it is
  # an invariant violation, so fail loudly instead of treating it as a non-match.
  defp ensure_reciprocal_half_edge!(context, node_id, %HalfEdge{} = half_edge) do
    neighbor =
      case Map.fetch(context.graph, half_edge.neighbor_id) do
        {:ok, neighbor} ->
          neighbor

        :error ->
          raise ArgumentError,
                "malformed graph: #{inspect(node_id)}'s #{inspect(half_edge)} half-edge points " <>
                  "to missing node #{inspect(half_edge.neighbor_id)}"
      end

    reciprocal = %HalfEdge{
      direction: complementary_direction(half_edge.direction),
      edge_type: half_edge.edge_type,
      neighbor_id: node_id
    }

    if !MapSet.member?(half_edges(neighbor), reciprocal) do
      raise ArgumentError,
            "malformed graph: node #{inspect(half_edge.neighbor_id)} is missing reciprocal " <>
              "half-edge #{inspect(reciprocal)} for #{inspect(node_id)}'s " <>
              "#{inspect(half_edge)} half-edge"
    end
  end

  defp complementary_direction(:incoming), do: :outgoing
  defp complementary_direction(:outgoing), do: :incoming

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

  defp half_edges(node) do
    node
    |> Map.get(:half_edges, MapSet.new())
    |> MapSet.new(&as_half_edge/1)
  end

  defp as_half_edge(%HalfEdge{} = half_edge), do: half_edge
  defp as_half_edge(half_edge_tuple), do: HalfEdge.from_tuple(half_edge_tuple)
end
