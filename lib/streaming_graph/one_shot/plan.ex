# Plan IR: the query layer of the one-shot lowering (docs/ARCHITECTURE.md
# sections 9.1 and 9.3). The lowering emits one plan per query; the executor
# (M6.7) walks its steps, carrying bindings from step to step. The steps
# embed `Cypher.Expression` structs (section 10.6) for every scalar value
# they need; the relationship goes one way, from the plan into the values.

defmodule StreamingGraph.OneShot.Plan do
  @moduledoc """
  The plan IR for one-shot queries: an ordered list of operator steps plus the
  output column names.

  Execution starts from one empty binding and each step maps each input
  binding to zero or more output bindings (`anchor` and `expand` can produce
  cartesian products). `steps` is walked in order; `columns` lists the output
  column names in the order the final `project` step emits them.
  """

  alias StreamingGraph.Cypher.Expression

  @typedoc "One assignment of query variables to node ids."
  @type binding :: %{optional(String.t()) => term()}

  @typedoc """
  Where an anchor takes a variable's node id from: the value of an expression
  (a 16-byte id or a string-form id), or every live node id (`:scan`).
  """
  @type anchor :: {:node_id, Expression.t()} | :scan

  @typedoc "Direction of an expand, from `from_variable`'s point of view."
  @type direction :: :outgoing | :incoming

  @typedoc """
  One operator step. See the step table in docs/ARCHITECTURE.md section 9.3
  for each step's behavior.
  """
  @type step ::
          {:anchor, variable :: String.t(), anchor()}
          | {:expand, from_variable :: String.t(), direction(), edge_type :: String.t(),
             to_variable :: String.t()}
          | {:filter, Expression.t()}
          | {:set_property, variable :: String.t(), property_key :: String.t(), Expression.t()}
          | {:set_label, variable :: String.t(), label :: String.t()}
          | {:create_edge, source_variable :: String.t(), edge_type :: String.t(),
             target_variable :: String.t()}
          | {:project, [{alias :: String.t() | nil, Expression.t()}], distinct? :: boolean()}

  @type t :: %__MODULE__{steps: [step()], columns: [String.t()]}

  defstruct steps: [], columns: []
end
