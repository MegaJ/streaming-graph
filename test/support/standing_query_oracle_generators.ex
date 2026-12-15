defmodule StreamingGraph.Testing.StandingQueryOracleGenerators do
  @moduledoc """
  Generates small random graphs and tree-shaped standing queries for the M4 oracle property.

  The generated graph is represented both as a plain map for
  `StreamingGraph.Testing.BatchMatcher` and as a list of idempotent write
  operations for the live engine. Every generated edge is represented by the
  two reciprocal half-edges, so the oracle sees a fully reified graph.

  ## What one case looks like

  A generated case has this shape:

      %{
        graph: %{node_id => %{properties: %{}, labels: MapSet.new(), half_edges: MapSet.new()}},
        operations: [{node_id, {:set_property, "type", "WRITE"}}, ...],
        standing_query: %StreamingGraph.StandingQuery{...}
      }

  `node_properties/1` is generated as a fixed list of `{name, event_type | nil}`
  tuples and then converted to a map. Conceptually:

      iex> names = ["node_0", "node_1"]
      iex> # generated properties might look like [{"node_0", "WRITE"}, {"node_1", nil}]
      iex> Map.new([{"node_0", "WRITE"}, {"node_1", nil}])
      %{"node_0" => "WRITE", "node_1" => nil}

  `edges/1` generates a small unique list of directed edge records:

      [%{source: "node_0", edge_type: "EVENT", target: "node_1"}]

  `tree_pattern/1` first generates a nested, generator-friendly tree where
  children carry their edge metadata:

      %{
        name: "node_0",
        local_predicates: [{:property_equals, "type", "WRITE"}],
        children: [
          %{
            direction: :outgoing,
            edge_type: "EVENT",
            pattern: %{name: "node_1", local_predicates: [], children: []}
          }
        ]
      }

  `build_standing_query/2` flattens that tree into the engine/oracle
  `StandingQuery` shape:

      %StandingQuery{
        root_subpattern_id: "node_0",
        subpatterns: %{
          "node_0" => %Subpattern{
            local_predicates: [{:property_equals, "type", "WRITE"}],
            child_requirements: [
              %ChildSubpatternRequirement{
                direction: :outgoing,
                edge_type: "EVENT",
                child_subpattern_id: "node_1"
              }
            ]
          },
          "node_1" => %Subpattern{local_predicates: [], child_requirements: []}
        },
        parent_subpattern_ids: %{"node_1" => "node_0"}
      }

  ## Data flow

  - `node_names/0` picks 1..5 distinct names.
  - `node_properties/1` and `edges/1` are generated independently; graph and
    query are also generated independently. Zero-match cases are intentional and
    guard against false positives.
  - `build_graph/3` and `build_operations/3` are pure projections of the same
    generated inputs. Operations contain only idempotent sets/adds.
  - No symmetry-hardening is applied in this generator; order/duplicate delivery
    is exercised by the property test.
  """

  alias StreamingGraph.NodeId
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @edge_types ["EVENT", "NEXT"]
  @event_types ["WRITE", "READ", "DELETE", "SEND"]
  # Total-edge cap factor for generated cases. This bounds the whole case, not
  # each node: max total edges is factor * node_count. A single node may still
  # have more than `@edge_count_factor` incident edges, and self-loops are allowed.
  @edge_count_factor 2
  @default_max_nodes 5

  @doc "Generates a random case: graph, operations, and a tree-shaped standing query."
  @spec oracle_case() :: StreamData.t(map())
  def oracle_case do
    StreamData.bind(node_names(), fn names ->
      case_prefix = "oracle-#{System.unique_integer([:positive])}"
      build_case_for_names(case_prefix, names)
    end)
  end

  # Builds graph, operations, and query once the node names are chosen.
  defp build_case_for_names(case_prefix, names) do
    StreamData.bind(node_properties(names), fn properties_by_name ->
      build_case_for_properties(case_prefix, names, properties_by_name)
    end)
  end

  # Adds generated edges/pattern after node properties are fixed.
  defp build_case_for_properties(case_prefix, names, properties_by_name) do
    StreamData.bind(edges(names), fn edges ->
      StreamData.map(tree_pattern(names), fn pattern ->
        node_ids = node_ids(case_prefix, names)

        %{
          graph: build_graph(node_ids, properties_by_name, edges),
          operations: build_operations(node_ids, properties_by_name, edges),
          standing_query: build_standing_query(case_prefix, pattern)
        }
      end)
    end)
  end

  # Generates 1..max distinct node names so each case stays small and fast.
  # Max is configurable so CI can stress larger cases without slowing local loops.
  defp node_names do
    max_nodes = max_nodes()

    1..max_nodes
    |> StreamData.integer()
    |> StreamData.map(fn count -> Enum.map(0..(count - 1), &"node_#{&1}") end)
  end

  # Generates an optional `type` property for each node. `nil` means no property.
  defp node_properties(names) do
    names
    |> Enum.map(fn name ->
      StreamData.map(StreamData.member_of([nil | @event_types]), fn event_type ->
        {name, event_type}
      end)
    end)
    |> StreamData.fixed_list()
    |> StreamData.map(&Map.new/1)
  end

  # Generates a small set of directed edges between generated node names.
  #
  # The max is a total-case cap (`@edge_count_factor * node_count`), not a per-node
  # limit. Because edges are sampled independently, a node may participate in more
  # than `@edge_count_factor` incident edges and self-loops are allowed.
  defp edges(names) do
    edge =
      StreamData.fixed_map(%{
        source: StreamData.member_of(names),
        edge_type: StreamData.member_of(@edge_types),
        target: StreamData.member_of(names)
      })

    max_total_edges = @edge_count_factor * length(names)
    StreamData.uniq_list_of(edge, max_length: max_total_edges)
  end

  # Generates a rooted tree pattern. Depth is limited to 2 levels to keep cases small.
  #
  # Input:  names :: [String.t()]
  # Output: StreamData.t(nested_pattern())
  #   where nested_pattern() is %{name, local_predicates, children: [child_spec()]}
  defp tree_pattern(names) do
    StreamData.bind(StreamData.member_of(names), fn root_name ->
      available_child_names = List.delete(names, root_name)
      subpattern_tree(root_name, available_child_names, 2)
    end)
  end

  # Builds one subpattern node. `depth` limits how deep children may nest.
  #
  # Input:  name, available_child_names :: [String.t()], depth :: non_neg_integer()
  # Output: StreamData.t(nested_pattern())
  # This is the generator-friendly nested shape; flatten_pattern/3 later converts
  # it to the engine/oracle IR (subpattern maps keyed by id plus parent links).
  # The two shapes are intentionally separate: names are convenient while
  # generating, while the engine addresses children by subpattern id.
  # Future extraction into a dedicated pattern generator module is a possible seam.
  defp subpattern_tree(name, available_child_names, depth) do
    StreamData.bind(local_predicates(), fn predicates ->
      StreamData.bind(child_patterns(available_child_names, depth), fn children ->
        StreamData.constant(%{name: name, local_predicates: predicates, children: children})
      end)
    end)
  end

  # Leaf nodes have no children.
  #
  # Input:  available_child_names :: [String.t()], depth :: non_neg_integer()
  # Output: StreamData.t([child_spec()])
  defp child_patterns(_available_child_names, 0), do: StreamData.constant([])

  defp child_patterns([], _depth), do: StreamData.constant([])

  # Generates 0..2 children, each consuming a distinct node name.
  #
  # Output child specs keep edge metadata next to the nested child pattern:
  #   %{direction: :incoming | :outgoing, edge_type: String.t(), pattern: nested_pattern()}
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
  #
  # Input state:
  #   %{available_child_names: [String.t()], depth: non_neg_integer(),
  #     child_count: non_neg_integer(), children: [child_spec()]}
  # Output: StreamData.t([child_spec()]) in generation order.
  # Children are prepended for O(1) accumulation, then reversed once at the end.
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
  #
  # Input:  state with :remaining_names, child_name :: String.t()
  # Output: StreamData.t([child_spec()]) via attach_child_pattern/1 recursion.
  defp build_child_spec(state, child_name) do
    StreamData.bind(child_edge(), fn edge ->
      attach_child_pattern(Map.merge(state, %{edge: edge, child_name: child_name}))
    end)
  end

  # Attaches a generated child subtree and recurses to pick remaining siblings.
  #
  # Input:  state with :edge, :child_name, :remaining_names, :depth, :child_count, :children
  # Output: StreamData.t([child_spec()])
  # `names_remaining_after_subtree` prevents reusing names consumed deeper in the
  # child subtree, preserving the tree shape.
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
  #
  # Output: StreamData.t(%{direction: :incoming | :outgoing, edge_type: String.t()})
  defp child_edge do
    StreamData.fixed_map(%{
      direction: StreamData.member_of([:incoming, :outgoing]),
      edge_type: StreamData.member_of(@edge_types)
    })
  end

  # Collects node names used in a pattern subtree.
  #
  # Input:  nested_pattern()
  # Output: [String.t()], used to remove already-consumed names from sibling picks.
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

  # Builds stable node ids for one generated case.
  defp node_ids(case_prefix, names) do
    Map.new(names, fn name -> {name, NodeId.from_values([case_prefix, name])} end)
  end

  # Builds a plain graph map for the brute-force oracle.
  defp build_graph(node_ids, properties_by_name, edges) do
    Map.new(node_ids, fn {name, node_id} ->
      properties =
        case Map.fetch!(properties_by_name, name) do
          nil -> %{}
          event_type -> %{"type" => event_type}
        end

      {node_id,
       %{
         properties: properties,
         labels: MapSet.new(),
         half_edges: MapSet.new(half_edges_for(node_ids, edges, name))
       }}
    end)
  end

  # Builds write operations that establish the same graph in the live engine.
  defp build_operations(node_ids, properties_by_name, edges) do
    property_operations =
      Enum.flat_map(node_ids, fn {name, node_id} ->
        case Map.fetch!(properties_by_name, name) do
          nil -> []
          event_type -> [{node_id, {:set_property, "type", event_type}}]
        end
      end)

    half_edge_operations =
      Enum.flat_map(edges, fn edge ->
        source_id = Map.fetch!(node_ids, edge.source)
        target_id = Map.fetch!(node_ids, edge.target)

        [
          {source_id, {:add_half_edge, {:outgoing, edge.edge_type, target_id}}},
          {target_id, {:add_half_edge, {:incoming, edge.edge_type, source_id}}}
        ]
      end)

    property_operations ++ half_edge_operations
  end

  # Returns all half-edges incident to one named node.
  defp half_edges_for(node_ids, edges, name) do
    Enum.flat_map(edges, fn edge ->
      source_matches? = edge.source == name
      target_matches? = edge.target == name

      []
      |> maybe_add_half_edge(
        source_matches?,
        {:outgoing, edge.edge_type, Map.fetch!(node_ids, edge.target)}
      )
      |> maybe_add_half_edge(
        target_matches?,
        {:incoming, edge.edge_type, Map.fetch!(node_ids, edge.source)}
      )
    end)
  end

  # Adds a half-edge when the node participates in that endpoint.
  defp maybe_add_half_edge(half_edges, true, half_edge), do: [half_edge | half_edges]
  defp maybe_add_half_edge(half_edges, false, _half_edge), do: half_edges

  # Converts a generated tree pattern into a compiled standing query struct.
  defp build_standing_query(case_prefix, root_pattern) do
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

  # Flattens the nested generated pattern into the standing-query maps.
  #
  # Input:
  #   pattern :: nested_pattern()
  #   parent_name :: String.t() | nil
  #   acc :: %{subpatterns: %{id => %Subpattern{}}, parent_subpattern_ids: %{id => parent_id}}
  # Output: same acc shape, fully populated for the subtree.
  # This is the nested-tree -> flat engine IR boundary.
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

  # Configurable graph-size cap for generated oracle cases.
  defp max_nodes do
    "STREAMING_GRAPH_ORACLE_MAX_NODES"
    |> System.get_env(Integer.to_string(@default_max_nodes))
    |> String.to_integer()
  end
end
