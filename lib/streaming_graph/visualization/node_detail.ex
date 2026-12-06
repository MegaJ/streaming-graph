defmodule StreamingGraph.Visualization.NodeDetail do
  @moduledoc """
  Read-only, JSON-friendly projection of a `StreamingGraph.NodeState`.

  This module is pure data transformation: it does not start nodes, subscribe to
  updates, or depend on standing-query runtime modules. Standing-query state is
  projected from plain maps or structs so future runtime state shapes can be
  inspected without changing this boundary.
  """

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState

  @typedoc "A node id in canonical 16-byte binary form."
  @type node_id :: NodeState.node_id()

  @typedoc "A JSON-friendly half-edge projection."
  @type half_edge_detail :: %{
          required(:direction) => NodeState.direction(),
          required(:edge_type) => String.t(),
          required(:other_node_id) => node_id(),
          required(:other_node_id_string) => String.t()
        }

  @typedoc "A JSON-friendly standing-query subscription projection."
  @type subscriber_detail :: %{
          required(:subscriber_node_id) => node_id(),
          required(:subscriber_node_id_string) => String.t(),
          required(:required_half_edge) => half_edge_detail() | nil
        }

  @typedoc "A JSON-friendly standing-query neighbor subscription projection."
  @type subscribed_neighbor_detail :: %{
          required(:child_subpattern_id) => term(),
          required(:neighbor_node_id) => node_id(),
          required(:neighbor_node_id_string) => String.t()
        }

  @typedoc "A JSON-friendly standing-query neighbor answer projection."
  @type neighbor_answer_detail :: %{
          required(:child_subpattern_id) => term(),
          required(:neighbor_node_id) => node_id(),
          required(:neighbor_node_id_string) => String.t(),
          required(:satisfied) => boolean()
        }

  @typedoc "A JSON-friendly standing-query answer emission projection."
  @type last_answer_sent_detail :: %{
          required(:subscriber_node_id) => node_id(),
          required(:subscriber_node_id_string) => String.t(),
          required(:satisfied) => boolean()
        }

  @typedoc "A JSON-friendly standing-query subpattern projection."
  @type subpattern_detail :: %{
          required(:standing_query_id) => term(),
          required(:subpattern_id) => term(),
          required(:subscribers) => [subscriber_detail()],
          required(:subscribed_neighbors) => [subscribed_neighbor_detail()],
          required(:neighbor_answers) => [neighbor_answer_detail()],
          required(:last_answers_sent) => [last_answer_sent_detail()]
        }

  @typedoc "A JSON-friendly node snapshot projection."
  @type t :: %__MODULE__{
          node_id: node_id(),
          node_id_string: String.t(),
          properties: %{String.t() => term()},
          labels: [String.t()],
          half_edges: [half_edge_detail()],
          subpatterns: [subpattern_detail()]
        }

  defstruct [
    :node_id,
    :node_id_string,
    properties: %{},
    labels: [],
    half_edges: [],
    subpatterns: []
  ]

  @doc "Projects a node state into a deterministic, JSON-friendly detail struct."
  @spec from_node_state(NodeState.t()) :: t()
  def from_node_state(%NodeState{} = node_state) do
    %__MODULE__{
      node_id: node_state.node_id,
      node_id_string: NodeId.to_string(node_state.node_id),
      properties: node_state.properties,
      labels: node_state.labels |> MapSet.to_list() |> Enum.sort(),
      half_edges:
        node_state.half_edges
        |> Enum.map(&project_half_edge/1)
        |> Enum.sort_by(&half_edge_sort_key/1),
      subpatterns:
        node_state.standing_query_states
        |> Enum.map(&project_subpattern_state/1)
        |> Enum.sort_by(&subpattern_sort_key/1)
    }
  end

  defp project_half_edge({direction, edge_type, other_node_id}) do
    %{
      direction: direction,
      edge_type: edge_type,
      other_node_id: other_node_id,
      other_node_id_string: NodeId.to_string(other_node_id)
    }
  end

  defp half_edge_sort_key(half_edge_detail) do
    {
      direction_sort_value(half_edge_detail.direction),
      half_edge_detail.edge_type,
      half_edge_detail.other_node_id_string
    }
  end

  defp direction_sort_value(:incoming), do: 0
  defp direction_sort_value(:outgoing), do: 1
  defp direction_sort_value(_other_direction), do: 2

  defp project_subpattern_state({{standing_query_id, subpattern_id}, subpattern_state}) do
    normalized_subpattern_state = normalize_subpattern_state(subpattern_state)

    %{
      standing_query_id: standing_query_id,
      subpattern_id: subpattern_id,
      subscribers: project_subscribers(Map.get(normalized_subpattern_state, :subscribers, %{})),
      subscribed_neighbors:
        project_subscribed_neighbors(
          Map.get(normalized_subpattern_state, :subscribed_neighbors, MapSet.new())
        ),
      neighbor_answers:
        project_neighbor_answers(Map.get(normalized_subpattern_state, :neighbor_answers, %{})),
      last_answers_sent:
        project_last_answers_sent(Map.get(normalized_subpattern_state, :last_answers_sent, %{}))
    }
  end

  defp project_subpattern_state({standing_query_key, subpattern_state}) do
    normalized_subpattern_state = normalize_subpattern_state(subpattern_state)

    %{
      standing_query_id: standing_query_key,
      subpattern_id: nil,
      subscribers: project_subscribers(Map.get(normalized_subpattern_state, :subscribers, %{})),
      subscribed_neighbors:
        project_subscribed_neighbors(
          Map.get(normalized_subpattern_state, :subscribed_neighbors, MapSet.new())
        ),
      neighbor_answers:
        project_neighbor_answers(Map.get(normalized_subpattern_state, :neighbor_answers, %{})),
      last_answers_sent:
        project_last_answers_sent(Map.get(normalized_subpattern_state, :last_answers_sent, %{}))
    }
  end

  defp normalize_subpattern_state(subpattern_state) when is_struct(subpattern_state) do
    Map.from_struct(subpattern_state)
  end

  defp normalize_subpattern_state(subpattern_state) when is_map(subpattern_state),
    do: subpattern_state

  defp normalize_subpattern_state(_subpattern_state), do: %{}

  defp project_subscribers(subscribers) when is_map(subscribers) do
    subscribers
    |> Enum.map(fn {subscriber_node_id, required_half_edge} ->
      %{
        subscriber_node_id: subscriber_node_id,
        subscriber_node_id_string: node_id_to_string(subscriber_node_id),
        required_half_edge: project_required_half_edge(required_half_edge)
      }
    end)
    |> Enum.sort_by(&subscriber_sort_key/1)
  end

  defp project_subscribers(_subscribers), do: []

  defp project_required_half_edge(nil), do: nil
  defp project_required_half_edge(half_edge), do: project_half_edge(half_edge)

  defp project_subscribed_neighbors(subscribed_neighbors) do
    subscribed_neighbors
    |> normalize_collection()
    |> Enum.map(fn
      {child_subpattern_id, neighbor_node_id} ->
        %{
          child_subpattern_id: child_subpattern_id,
          neighbor_node_id: neighbor_node_id,
          neighbor_node_id_string: node_id_to_string(neighbor_node_id)
        }

      other_value ->
        %{
          child_subpattern_id: other_value,
          neighbor_node_id: nil,
          neighbor_node_id_string: nil
        }
    end)
    |> Enum.sort_by(fn subscribed_neighbor_detail ->
      {
        inspect(subscribed_neighbor_detail.child_subpattern_id),
        subscribed_neighbor_detail.neighbor_node_id_string || ""
      }
    end)
  end

  defp project_neighbor_answers(neighbor_answers) when is_map(neighbor_answers) do
    neighbor_answers
    |> Enum.map(fn
      {{child_subpattern_id, neighbor_node_id}, satisfied} ->
        %{
          child_subpattern_id: child_subpattern_id,
          neighbor_node_id: neighbor_node_id,
          neighbor_node_id_string: node_id_to_string(neighbor_node_id),
          satisfied: satisfied
        }

      {other_key, satisfied} ->
        %{
          child_subpattern_id: other_key,
          neighbor_node_id: nil,
          neighbor_node_id_string: nil,
          satisfied: satisfied
        }
    end)
    |> Enum.sort_by(fn neighbor_answer_detail ->
      {
        inspect(neighbor_answer_detail.child_subpattern_id),
        neighbor_answer_detail.neighbor_node_id_string || "",
        inspect(neighbor_answer_detail.satisfied)
      }
    end)
  end

  defp project_neighbor_answers(_neighbor_answers), do: []

  defp project_last_answers_sent(last_answers_sent) when is_map(last_answers_sent) do
    last_answers_sent
    |> Enum.map(fn {subscriber_node_id, satisfied} ->
      %{
        subscriber_node_id: subscriber_node_id,
        subscriber_node_id_string: node_id_to_string(subscriber_node_id),
        satisfied: satisfied
      }
    end)
    |> Enum.sort_by(fn last_answer_sent_detail ->
      {
        last_answer_sent_detail.subscriber_node_id_string || "",
        inspect(last_answer_sent_detail.satisfied)
      }
    end)
  end

  defp project_last_answers_sent(_last_answers_sent), do: []

  defp normalize_collection(%MapSet{} = map_set), do: MapSet.to_list(map_set)
  defp normalize_collection(values) when is_list(values), do: values
  defp normalize_collection(_values), do: []

  defp subscriber_sort_key(subscriber_detail) do
    {
      subscriber_detail.subscriber_node_id_string || "",
      inspect(subscriber_detail.required_half_edge)
    }
  end

  defp subpattern_sort_key(subpattern_detail) do
    {
      inspect(subpattern_detail.standing_query_id),
      inspect(subpattern_detail.subpattern_id)
    }
  end

  defp node_id_to_string(node_id) when is_binary(node_id) and byte_size(node_id) == 16 do
    NodeId.to_string(node_id)
  end

  defp node_id_to_string(other_node_id), do: inspect(other_node_id)

  defimpl Jason.Encoder do
    def encode(node_detail, options) do
      node_detail
      |> Map.from_struct()
      |> Map.delete(:node_id)
      |> sanitize_for_json()
      |> Jason.Encode.map(options)
    end

    defp sanitize_for_json(value) when is_map(value) and not is_struct(value) do
      value
      |> Enum.map(fn {map_key, map_value} -> {map_key, sanitize_for_json(map_value)} end)
      |> Map.new()
    end

    defp sanitize_for_json(value) when is_list(value), do: Enum.map(value, &sanitize_for_json/1)

    defp sanitize_for_json(%MapSet{} = map_set) do
      map_set
      |> MapSet.to_list()
      |> Enum.map(&sanitize_for_json/1)
      |> Enum.sort_by(&inspect/1)
    end

    defp sanitize_for_json(value) when is_tuple(value) do
      value
      |> Tuple.to_list()
      |> Enum.map(&sanitize_for_json/1)
    end

    defp sanitize_for_json(value) when is_binary(value) do
      if String.valid?(value) do
        value
      else
        Base.encode16(value, case: :lower)
      end
    end

    defp sanitize_for_json(value), do: value
  end
end
