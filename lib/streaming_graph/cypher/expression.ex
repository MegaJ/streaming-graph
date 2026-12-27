# Expression IR: the value layer of the Cypher lowering (docs/ARCHITECTURE.md
# section 10.6). One struct per decypher expression construct tier 0 supports;
# `Cypher.Normalizer.Decypher.Expression` turns the parser's string-keyed AST
# nodes into these structs, and the one-shot plan embeds them in its filter and
# write steps.

defmodule StreamingGraph.Cypher.Expression do
  @moduledoc false

  @typedoc "Any lowered expression."
  @type t ::
          Literal.t()
          | Parameter.t()
          | Variable.t()
          | Property.t()
          | HasLabel.t()
          | Function.t()
          | Binary.t()
          | Not.t()
          | IsNull.t()

  defmodule Literal do
    @moduledoc false

    @typedoc "String, number, boolean, or null literal."
    @type value :: String.t() | number() | boolean() | nil

    @type t :: %__MODULE__{value: value()}

    defstruct value: nil
  end

  defmodule Parameter do
    @moduledoc false

    @typedoc "`$that`-style parameter reference."
    @type t :: %__MODULE__{name: String.t()}

    defstruct name: nil
  end

  defmodule Variable do
    @moduledoc false

    @typedoc "A named pattern variable, such as `file`."
    @type t :: %__MODULE__{name: String.t()}

    defstruct name: nil
  end

  defmodule Property do
    @moduledoc false

    @typedoc "Property access whose base is a variable, parameter, or property."
    @type t :: %__MODULE__{base: StreamingGraph.Cypher.Expression.t(), key: String.t()}

    defstruct base: nil, key: nil
  end

  defmodule HasLabel do
    @moduledoc false

    @typedoc """
    Label check on a named pattern node (`(n:Process)`), a state-level construct
    the evaluator resolves through the context's node-snapshot lookup.
    """
    @type t :: %__MODULE__{variable: String.t(), label: String.t()}

    defstruct variable: nil, label: nil
  end

  defmodule Function do
    @moduledoc false

    @typedoc "Function call; the name keeps dots as written (`text.urlencode`)."
    @type t :: %__MODULE__{
            name: String.t(),
            arguments: [StreamingGraph.Cypher.Expression.t()]
          }

    defstruct name: nil, arguments: []
  end

  defmodule Binary do
    @moduledoc false

    @typedoc "`:add | :and | :or | :xor | :eq | :neq | :lt | :lte | :gt | :gte`"
    @type operator :: :add | :and | :or | :xor | :eq | :neq | :lt | :lte | :gt | :gte

    @type t :: %__MODULE__{
            operator: operator(),
            left: StreamingGraph.Cypher.Expression.t(),
            right: StreamingGraph.Cypher.Expression.t()
          }

    defstruct operator: nil, left: nil, right: nil
  end

  defmodule Not do
    @moduledoc false

    @typedoc "`NOT operand`."
    @type t :: %__MODULE__{operand: StreamingGraph.Cypher.Expression.t()}

    defstruct operand: nil
  end

  defmodule IsNull do
    @moduledoc false

    @typedoc "`IS NULL` (`negated: false`) or `IS NOT NULL` (`negated: true`)."
    @type t :: %__MODULE__{
            operand: StreamingGraph.Cypher.Expression.t(),
            negated: boolean()
          }

    defstruct operand: nil, negated: false
  end

  # Collects the variable names one lowered expression references, deduped,
  # in the order they appear in the expression's text: the shared traversal
  # of this IR, used for filter placement (rule 6 of section 10.5).
  # Parser-agnostic by construction — it only sees these structs.
  @doc false
  @spec collect_variables_in_text_order(t()) :: [String.t()]
  def collect_variables_in_text_order(%Variable{name: name}), do: [name]

  def collect_variables_in_text_order(%Property{base: base}),
    do: collect_variables_in_text_order(base)

  def collect_variables_in_text_order(%HasLabel{variable: variable}), do: [variable]

  def collect_variables_in_text_order(%Function{arguments: arguments}) do
    Enum.uniq(Enum.flat_map(arguments, &collect_variables_in_text_order/1))
  end

  def collect_variables_in_text_order(%Binary{left: left, right: right}) do
    Enum.uniq(collect_variables_in_text_order(left) ++ collect_variables_in_text_order(right))
  end

  def collect_variables_in_text_order(%Not{operand: operand}),
    do: collect_variables_in_text_order(operand)

  def collect_variables_in_text_order(%IsNull{operand: operand}),
    do: collect_variables_in_text_order(operand)

  def collect_variables_in_text_order(%Literal{}), do: []
  def collect_variables_in_text_order(%Parameter{}), do: []

  # The variables one expression references that the given set does not bind:
  # the difference between the collected variables and the bound set.
  @doc false
  @spec compute_unbound_variables(t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  def compute_unbound_variables(expression, bindings),
    do: MapSet.difference(MapSet.new(collect_variables_in_text_order(expression)), bindings)
end
