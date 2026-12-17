defmodule StreamingGraph.Cypher.NormalizedStandingQuery do
  @moduledoc """
  Minimal parser-agnostic normalized form for tier-0 standing queries.

  This is intentionally narrow: it only represents the shape needed to lower
  the APT/exfiltration standing query into `StreamingGraph.StandingQuery`.
  """

  @type direction :: :incoming | :outgoing

  @type local_predicate :: {:property_equals, String.t(), String.t()}

  @type edge_requirement :: %{
          direction: direction(),
          edge_type: String.t(),
          child: String.t()
        }

  @type subpattern :: %{
          id: String.t(),
          local_predicates: [local_predicate()],
          child_requirements: [edge_requirement()]
        }

  @type t :: %__MODULE__{
          name: String.t(),
          root_subpattern_id: String.t(),
          result_name: String.t(),
          result_variable: String.t(),
          subpatterns: [subpattern()]
        }

  @enforce_keys [:name, :root_subpattern_id, :result_name, :result_variable, :subpatterns]
  defstruct [:name, :root_subpattern_id, :result_name, :result_variable, :subpatterns]
end
