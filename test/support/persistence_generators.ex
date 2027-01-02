defmodule StreamingGraph.Testing.PersistenceGenerators do
  @moduledoc """
  StreamData generators for the shapes the persistence codec v1 stores:
  materialized node states, journal records, compiled standing queries, and
  meta values.

  Property values reuse `StreamingGraph.Testing.CypherValueGenerators`, so
  strings stay under 16 bytes per the engine's value-space convention: any
  16-byte binary is a node id (see the codec's moduledoc).
  """

  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.SubpatternState
  alias StreamingGraph.Testing.CypherValueGenerators
  alias StreamingGraph.Testing.StandingQueryPatternGenerators

  @max_items 3

  @doc "A generated `%NodeState{}` for codec roundtrip properties."
  @spec node_state() :: StreamData.t(NodeState.t())
  def node_state do
    StreamData.bind(node_id(), fn node_id ->
      gen_all([
        properties(),
        labels(),
        half_edges(),
        standing_query_states()
      ])
      |> StreamData.map(fn [properties, labels, half_edges, standing_query_states] ->
        %NodeState{
          node_id: node_id,
          properties: properties,
          labels: labels,
          half_edges: half_edges,
          standing_query_states: standing_query_states
        }
      end)
    end)
  end

  @doc "A generated journal record: a write batch or an ingest watermark marker."
  @spec journal_record() :: StreamData.t(tuple())
  def journal_record do
    StreamData.frequency([
      {4, batch_record()},
      {1, watermark_record()}
    ])
  end

  @doc "A generated compiled standing query with every local predicate kind."
  @spec standing_query(String.t()) :: StreamData.t(StandingQuery.t())
  def standing_query(case_prefix) do
    pattern = %{
      name: "node_0",
      local_predicates: [],
      children: [
        %{
          direction: :outgoing,
          edge_type: "EVENT",
          pattern: %{name: "node_1", local_predicates: [], children: []}
        }
      ]
    }

    query =
      %StandingQuery{} = StandingQueryPatternGenerators.build_standing_query(case_prefix, pattern)

    StreamData.list_of(local_predicates(), min_length: 1, max_length: @max_items)
    |> StreamData.map(fn generated_predicates ->
      %{
        query
        | subpatterns:
            Map.new(query.subpatterns, fn {subpattern_id, subpattern} ->
              {subpattern_id, %{subpattern | local_predicates: generated_predicates}}
            end)
      }
    end)
  end

  @doc "Small meta values: string, integer, or float scalars."
  @spec meta_value() :: StreamData.t(String.t() | number())
  def meta_value do
    StreamData.one_of([
      CypherValueGenerators.plain_string(),
      StreamData.integer(),
      StreamData.float()
    ])
  end

  # --- internal generators ---

  defp gen_all(generators) do
    StreamData.fixed_list(generators)
  end

  defp node_id, do: CypherValueGenerators.node_id()

  defp properties do
    StreamData.map_of(CypherValueGenerators.plain_string(), CypherValueGenerators.value(),
      max_length: @max_items
    )
  end

  defp labels do
    StreamData.map(
      StreamData.list_of(CypherValueGenerators.plain_string(), max_length: @max_items),
      &MapSet.new/1
    )
  end

  defp half_edges do
    half_edge()
    |> StreamData.list_of(max_length: @max_items)
    |> StreamData.map(&MapSet.new/1)
  end

  defp half_edge do
    tuple_of([direction(), CypherValueGenerators.plain_string(), node_id()])
  end

  defp direction, do: StreamData.member_of([:outgoing, :incoming])

  defp standing_query_states do
    StreamData.map_of(subpattern_reference(), subpattern_state(), max_length: @max_items)
  end

  defp subpattern_reference do
    tuple_of([CypherValueGenerators.plain_string(), CypherValueGenerators.plain_string()])
    |> StreamData.map(fn {standing_query_id, subpattern_id} ->
      %SubpatternReference{
        standing_query_id: standing_query_id,
        subpattern_id: subpattern_id
      }
    end)
  end

  defp subpattern_state do
    gen_all([
      subscribers(),
      subscribed_to(),
      answers_received(),
      last_answers_sent()
    ])
    |> StreamData.map(fn [subscribers, subscribed_to, answers_received, last_answers_sent] ->
      %SubpatternState{
        subscribers: subscribers,
        subscribed_to: subscribed_to,
        answers_received: answers_received,
        last_answers_sent: last_answers_sent
      }
    end)
  end

  defp subscribers do
    StreamData.map_of(subscriber_id(), required_half_edge(), max_length: @max_items)
  end

  defp subscriber_id do
    StreamData.one_of([node_id(), StreamData.constant(:standing_query_manager)])
  end

  defp required_half_edge do
    StreamData.one_of([half_edge(), StreamData.constant(nil)])
  end

  defp subscribed_to do
    node_subpattern()
    |> StreamData.list_of(max_length: @max_items)
    |> StreamData.map(&MapSet.new/1)
  end

  defp answers_received do
    StreamData.map_of(node_subpattern(), StreamData.boolean(), max_length: @max_items)
  end

  defp last_answers_sent do
    StreamData.map_of(subscriber_id(), StreamData.boolean(), max_length: @max_items)
  end

  defp node_subpattern do
    tuple_of([node_id(), CypherValueGenerators.plain_string()])
    |> StreamData.map(fn {node_id, subpattern_id} ->
      %NodeSubpattern{node_id: node_id, subpattern_id: subpattern_id}
    end)
  end

  defp batch_record do
    tuple_of([
      StreamData.positive_integer(),
      node_id(),
      StreamData.list_of(write_op(), max_length: @max_items),
      StreamData.list_of(stream_source(), max_length: @max_items),
      StreamData.integer()
    ])
    |> StreamData.map(fn {seq, node_id, ops, source, timestamp} ->
      {:batch, seq, node_id, ops, source, timestamp}
    end)
  end

  defp watermark_record do
    tuple_of([
      StreamData.positive_integer(),
      CypherValueGenerators.plain_string(),
      StreamData.integer()
    ])
    |> StreamData.map(fn {seq, stream_id, offset} ->
      {:ingest_watermark, seq, stream_id, offset}
    end)
  end

  defp write_op do
    StreamData.frequency([
      {3,
       tuple_of([
         StreamData.constant(:set_property),
         CypherValueGenerators.plain_string(),
         CypherValueGenerators.value()
       ])},
      {2, tuple_of([StreamData.constant(:add_label), CypherValueGenerators.plain_string()])},
      {2,
       half_edge()
       |> StreamData.map(fn {direction, edge_type, other_node_id} ->
         {:add_half_edge, {direction, edge_type, other_node_id}}
       end)}
    ])
  end

  defp stream_source do
    tuple_of([CypherValueGenerators.plain_string(), offset_range()])
  end

  defp offset_range do
    StreamData.one_of([
      StreamData.integer(),
      tuple_of([StreamData.integer(), StreamData.integer()])
    ])
  end

  defp local_predicates do
    StreamData.frequency([
      {3,
       tuple_of([
         StreamData.constant(:property_equals),
         CypherValueGenerators.plain_string(),
         CypherValueGenerators.value()
       ])},
      {1,
       tuple_of([StreamData.constant(:property_is_null), CypherValueGenerators.plain_string()])},
      {1,
       tuple_of([
         StreamData.constant(:property_is_not_null),
         CypherValueGenerators.plain_string()
       ])},
      {2,
       tuple_of([
         StreamData.constant(:property_matches_regex),
         CypherValueGenerators.plain_string(),
         compiled_regex()
       ])},
      {2, tuple_of([StreamData.constant(:has_label), CypherValueGenerators.plain_string()])}
    ])
  end

  defp compiled_regex do
    sources =
      StreamData.one_of([
        StreamData.constant("a+b"),
        StreamData.constant("[a-z]+"),
        StreamData.constant("x{2}"),
        StreamData.constant("foo|bar")
      ])

    options = StreamData.member_of([[], "i", "u", "iu"])

    StreamData.bind(sources, &compile_regex_with(&1, options))
  end

  defp compile_regex_with(source, options) do
    StreamData.map(options, fn option ->
      case Regex.compile(source, option) do
        {:ok, regex} -> regex
        {:error, _reason} -> Regex.compile!("a+b")
      end
    end)
  end

  defp tuple_of(generators) do
    StreamData.fixed_list(generators) |> StreamData.map(&List.to_tuple/1)
  end
end
