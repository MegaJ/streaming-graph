defmodule StreamingGraph.Cypher.StandingQueryLowering do
  @moduledoc """
  Lowers normalized tier-0 standing-query form into `StreamingGraph.StandingQuery`.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.NormalizedStandingQuery
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern

  @doc """
  Lowers a normalized standing query into the engine IR.
  """
  @spec lower(NormalizedStandingQuery.t(), keyword()) ::
          {:ok, StandingQuery.t()} | {:error, Error.t()}
  def lower(%NormalizedStandingQuery{} = normalized, options \\ []) do
    standing_query_id = Keyword.get(options, :standing_query_id, normalized.name)

    subpatterns =
      normalized.subpatterns
      |> Map.new(fn subpattern ->
        {subpattern.id,
         %Subpattern{
           subpattern_id: subpattern.id,
           local_predicates: Enum.map(subpattern.local_predicates, &lower_predicate/1),
           child_requirements: Enum.map(subpattern.child_requirements, &lower_requirement/1)
         }}
      end)

    parent_subpattern_ids =
      normalized.subpatterns
      |> Enum.flat_map(fn subpattern ->
        Enum.map(subpattern.child_requirements, fn requirement ->
          {requirement.child, subpattern.id}
        end)
      end)
      |> Map.new()

    {:ok,
     %StandingQuery{
       standing_query_id: standing_query_id,
       name: normalized.name,
       root_subpattern_id: normalized.root_subpattern_id,
       result_name: normalized.result_name,
       subpatterns: subpatterns,
       parent_subpattern_ids: parent_subpattern_ids
     }}
  rescue
    error in ArgumentError ->
      {:error, Error.new(:unsupported, Exception.message(error), nil, %{normalized: normalized})}
  end

  defp lower_predicate({:property_equals, key, value}) when is_binary(key) and is_binary(value) do
    {:property_equals, key, value}
  end

  defp lower_predicate(other) do
    raise ArgumentError, "unsupported predicate: #{inspect(other)}"
  end

  defp lower_requirement(%{direction: direction, edge_type: edge_type, child: child})
       when direction in [:incoming, :outgoing] and is_binary(edge_type) and is_binary(child) do
    %ChildSubpatternRequirement{
      direction: direction,
      edge_type: edge_type,
      child_subpattern_id: child
    }
  end
end
