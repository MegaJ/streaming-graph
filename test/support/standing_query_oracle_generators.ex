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
  alias StreamingGraph.Testing.StandingQueryPatternGenerators

  @edge_types ["EVENT", "NEXT"]
  @event_types ["WRITE", "READ", "DELETE", "SEND"]
  # Total-edge cap factor for generated cases. This bounds the whole case, not
  # each node: max total edges is factor * node_count. A single node may still
  # have more than `@edge_count_factor` incident edges, and self-loops are allowed.
  @edge_count_factor 2
  @default_max_nodes 5
  # Above this many possible directed edges, draw edges directly instead of
  # enumerating and shuffling the whole edge space. The default max nodes (5)
  # yields at most 50 edges, so default runs stay on the structural path.
  @max_enumerated_edges 100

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
  #
  # Example return shape:
  #
  #     %{
  #       graph: %{node_id_0 => %{properties: %{"type" => "WRITE"}, labels: MapSet.new(), half_edges: MapSet.new([{:outgoing, "EVENT", node_id_1}])}},
  #       operations: [
  #         {node_id_0, {:set_property, "type", "WRITE"}},
  #         {node_id_0, {:add_half_edge, {:outgoing, "EVENT", node_id_1}}},
  #         {node_id_1, {:add_half_edge, {:incoming, "EVENT", node_id_0}}}
  #       ],
  #       standing_query: %StreamingGraph.StandingQuery{root_subpattern_id: "node_0", ...}
  #     }
  defp build_case_for_properties(case_prefix, names, properties_by_name) do
    StreamData.bind(edges(names), fn edges ->
      StreamData.map(StandingQueryPatternGenerators.tree_pattern(names), fn pattern ->
        node_ids = node_ids(case_prefix, names)

        %{
          graph: build_graph(node_ids, properties_by_name, edges),
          operations: build_operations(node_ids, properties_by_name, edges),
          standing_query:
            StandingQueryPatternGenerators.build_standing_query(case_prefix, pattern)
        }
      end)
    end)
  end

  # Generates 1..max distinct node names so each case stays small and fast.
  #
  # Examples (max_nodes = 5):
  #
  #     ["node_0"]
  #     ["node_0", "node_1", "node_2"]
  #     ["node_0", "node_1", "node_2", "node_3", "node_4"]
  defp node_names do
    max_nodes = max_nodes()

    1..max_nodes
    |> StreamData.integer()
    |> StreamData.map(fn count -> Enum.map(0..(count - 1), &"node_#{&1}") end)
  end

  # Generates an optional `type` property for each node. `nil` means no property.
  #
  # Examples:
  #
  #     %{"node_0" => "WRITE", "node_1" => nil}
  #     %{"node_0" => nil, "node_1" => "READ", "node_2" => "DELETE"}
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

  # Generates a small set of unique directed edges between generated node names.
  #
  # Total-case cap: at most `@edge_count_factor * length(names)` edges, and never
  # more than the number of possible unique edges for the case (which matters when
  # the node/edge-type space is tiny).
  # A node may have more than `@edge_count_factor` incident edges; self-loops allowed.
  #
  # The possible edge count is computed combinatorially: one directed edge per
  # `{source, edge_type, target}` record. Ordered pairs already include
  # `(node, node)` once, and that single self-loop record expands into both the
  # outgoing and incoming half-edges when the graph is built, so there is no
  # self-loop duplicate to subtract.
  #
  # A small edge space is enumerated and shuffled so uniqueness is structural;
  # a large edge space draws unique edges directly without materializing it.
  #
  # Example possible outputs (actual edge_type values here are "EVENT"/"NEXT"):
  #
  #     []
  #
  #     [%{source: "node_0", target: "node_2", edge_type: "EVENT"}]
  #
  #     [
  #       %{source: "node_2", target: "node_2", edge_type: "NEXT"},
  #       %{source: "node_0", target: "node_1", edge_type: "EVENT"},
  #       %{source: "node_1", target: "node_0", edge_type: "NEXT"}
  #     ]
  defp edges(names) do
    node_count = length(names)
    possible_edge_count = node_count * node_count * length(@edge_types)
    max_total_edges = min(@edge_count_factor * node_count, possible_edge_count)

    if possible_edge_count <= @max_enumerated_edges do
      enumerated_edges(names, max_total_edges)
    else
      sampled_edges(names, max_total_edges)
    end
  end

  # Enumerates every directed edge for a small edge space, shuffles them, and
  # takes a random count. Uniqueness is structural, so no duplicate draws are
  # retried.
  #
  # Example (names = ["node_0"], max_total_edges = 2):
  #
  #     # possible_edges: [node_0 -> node_0 :EVENT, node_0 -> node_0 :NEXT]
  #     # shuffled and take(0..2)
  defp enumerated_edges(names, max_total_edges) do
    possible_edges =
      for source <- names,
          target <- names,
          edge_type <- @edge_types,
          do: %{source: source, edge_type: edge_type, target: target}

    StreamData.bind(StreamData.shuffle(possible_edges), fn shuffled_edges ->
      StreamData.bind(StreamData.integer(0..max_total_edges), fn count ->
        StreamData.constant(Enum.take(shuffled_edges, count))
      end)
    end)
  end

  # Draws unique edges directly for a large edge space. The space is much
  # larger than the requested count, so duplicate retries are negligible and
  # the StreamData defaults apply.
  #
  # Example (names = ["node_0", "node_1"]):
  #
  #     StreamData.uniq_list_of(edge, max_length: 4)
  defp sampled_edges(names, max_total_edges) do
    edge =
      StreamData.fixed_map(%{
        source: StreamData.member_of(names),
        edge_type: StreamData.member_of(@edge_types),
        target: StreamData.member_of(names)
      })

    StreamData.uniq_list_of(edge, max_length: max_total_edges)
  end

  # Builds stable node ids for one generated case.
  #
  # Example (shape):
  #
  #     %{
  #       "node_0" => <<...16 bytes...>>,
  #       "node_1" => <<...16 bytes...>>
  #     }
  defp node_ids(case_prefix, names) do
    Map.new(names, fn name -> {name, NodeId.from_values([case_prefix, name])} end)
  end

  # Builds a plain graph map for the brute-force oracle.
  #
  # Example (shape):
  #
  #     %{
  #       node_id_0 => %{
  #         properties: %{"type" => "WRITE"},
  #         labels: MapSet.new(),
  #         half_edges: MapSet.new([{:outgoing, "EVENT", node_id_1}])
  #       },
  #       node_id_1 => %{
  #         properties: %{},
  #         labels: MapSet.new(),
  #         half_edges: MapSet.new([{:incoming, "EVENT", node_id_0}])
  #       }
  #     }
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
  #
  # Example:
  #
  #     [
  #       {node_id_0, {:set_property, "type", "WRITE"}},
  #       {node_id_0, {:add_half_edge, {:outgoing, "EVENT", node_id_1}}},
  #       {node_id_1, {:add_half_edge, {:incoming, "EVENT", node_id_0}}}
  #     ]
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
  #
  # Example:
  #
  #     name: "node_0"
  #     edges: [%{source: "node_0", edge_type: "EVENT", target: "node_1"}]
  #     => [{:outgoing, "EVENT", node_id_1}]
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
  #
  # Examples:
  #
  #     maybe_add_half_edge([], true, {:outgoing, "EVENT", node_id_1})
  #     #=> [{:outgoing, "EVENT", node_id_1}]
  #
  #     maybe_add_half_edge([{:outgoing, "EVENT", node_id_1}], false, {:incoming, "EVENT", node_id_0})
  #     #=> [{:outgoing, "EVENT", node_id_1}]
  defp maybe_add_half_edge(half_edges, true, half_edge), do: [half_edge | half_edges]
  defp maybe_add_half_edge(half_edges, false, _half_edge), do: half_edges

  # Configurable graph-size cap for generated oracle cases.
  defp max_nodes do
    "STREAMING_GRAPH_ORACLE_MAX_NODES"
    |> System.get_env(Integer.to_string(@default_max_nodes))
    |> String.to_integer()
  end
end
