defmodule StreamingGraph.StandingQuery do
  @moduledoc """
  Compiled standing-query intermediate representation.

  A standing query is a rooted tree of subpatterns. Nodes evaluate the
  subpatterns they participate in and propagate answer changes to subscribers.
  """

  @typedoc "Stable identifier for a registered standing query."
  @type standing_query_id :: String.t()

  @typedoc "Identifier for one subpattern within a standing query."
  @type subpattern_id :: String.t()

  @typedoc "Direction of a half-edge requirement."
  @type direction :: :incoming | :outgoing

  @typedoc "Compiled local predicate evaluated against a node's own state."
  @type local_predicate ::
          {:property_equals, property_key :: String.t(), literal :: term()}
          | {:property_is_null, property_key :: String.t()}
          | {:property_is_not_null, property_key :: String.t()}
          | {:property_matches_regex, property_key :: String.t(), compiled_regex :: Regex.t()}
          | {:has_label, label :: String.t()}

  @typedoc "Map of subpattern ids to subpattern definitions."
  @type subpatterns :: %{optional(subpattern_id()) => __MODULE__.Subpattern.t()}

  @typedoc "Map from child subpattern id to its parent subpattern id."
  @type parent_subpattern_ids :: %{optional(subpattern_id()) => subpattern_id()}

  @type t :: %__MODULE__{
          standing_query_id: standing_query_id() | nil,
          name: String.t() | nil,
          root_subpattern_id: subpattern_id() | nil,
          result_column_name: String.t() | nil,
          subpatterns: subpatterns(),
          parent_subpattern_ids: parent_subpattern_ids()
        }

  defstruct standing_query_id: nil,
            name: nil,
            root_subpattern_id: nil,
            result_column_name: nil,
            subpatterns: %{},
            parent_subpattern_ids: %{}

  @spec root_subpattern(t()) :: __MODULE__.Subpattern.t()
  def root_subpattern(%__MODULE__{
        subpatterns: subpatterns,
        root_subpattern_id: root_subpattern_id
      }) do
    Map.fetch!(subpatterns, root_subpattern_id)
  end
end

defmodule StreamingGraph.StandingQuery.Subpattern do
  @moduledoc """
  One node-local part of a compiled standing query.
  """

  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement

  @type t :: %__MODULE__{
          subpattern_id: StandingQuery.subpattern_id() | nil,
          local_predicates: [StandingQuery.local_predicate()],
          child_requirements: [ChildSubpatternRequirement.t()]
        }

  defstruct subpattern_id: nil,
            local_predicates: [],
            child_requirements: []
end

defmodule StreamingGraph.StandingQuery.ChildSubpatternRequirement do
  @moduledoc """
  A requirement that a neighboring node satisfies a child subpattern over a typed edge.
  """

  alias StreamingGraph.StandingQuery

  @type t :: %__MODULE__{
          direction: StandingQuery.direction() | nil,
          edge_type: String.t() | nil,
          child_subpattern_id: StandingQuery.subpattern_id() | nil
        }

  defstruct direction: nil,
            edge_type: nil,
            child_subpattern_id: nil
end
