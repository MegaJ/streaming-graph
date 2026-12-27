# The Cypher value layer (docs/ARCHITECTURE.md section 7). Pure functions over
# the supported value set: null, booleans, numbers, strings, lists, maps with
# string keys, and 16-byte node ids. Every operator implements null
# propagation, so a null operand flows through unchanged instead of raising or
# coercing, and a type mismatch yields null rather than an error.

defmodule StreamingGraph.Cypher.Values do
  @moduledoc """
  Value semantics for Cypher expressions (docs/ARCHITECTURE.md section 7).

  All functions are pure, total, and null-propagating: a null operand makes a
  comparison or addition yield null, and a comparison or addition between
  mismatched types also yields null, never an error. Ordering comparisons are
  defined only for two numbers (numerically, integers and floats
  interchangeable), two strings (lexicographically), and two booleans
  (`false < true`); node ids — any 16-byte binary — are never ordered.

  `OneShot.Expression` maps the expression IR's operators onto these
  functions; the executor's `WHERE` step keeps a binding only when a predicate
  evaluates to exactly `true`.
  """

  alias StreamingGraph.NodeId

  require StreamingGraph.NodeId

  @typedoc """
  A Cypher value: null, boolean, number, string, list, map (string keys), or a
  node id (a 16-byte binary, which is `NodeId.t()`).
  """
  @type value ::
          nil
          | boolean()
          | number()
          | String.t()
          | list(value())
          | map()
          | NodeId.t()

  @typedoc "The outcome of ordering two orderable values."
  @type ordering :: :lt | :eq | :gt

  @typedoc "The result of a comparison or logic operator: a boolean, or null."
  @type boolean_or_null :: boolean() | nil

  # Guards.
  defguardp node_id?(value) when NodeId.is_node_id(value)

  defguardp concats_to_text?(value) when is_number(value) or is_boolean(value)

  @doc """
  Three-way ordering of two values: `:lt`, `:eq`, or `:gt`, or null when
  either operand is null or the two values are of different types.

  Node ids are never ordered, so two 16-byte binaries also yield null here;
  equality between node ids is handled by `eq/2`.
  """
  @spec compare(value(), value()) :: ordering() | nil
  def compare(left, right) when is_number(left) and is_number(right), do: ordering(left, right)

  def compare(left, right) when is_boolean(left) and is_boolean(right), do: ordering(left, right)

  def compare(left, right) when is_binary(left) and is_binary(right),
    do: string_ordering(left, right)

  # Null operands and mismatched types are never orderable.
  def compare(_left, _right), do: nil

  @doc """
  Equality: true or false, or null when either operand is null or the two
  values are of different types. A 16-byte node id equals its canonical string
  form, and is simply not equal to a string that is not a node id.
  """
  @spec eq(value(), value()) :: boolean_or_null()
  def eq(nil, _right), do: nil
  def eq(_left, nil), do: nil

  def eq(left, right) when is_number(left) and is_number(right), do: left == right

  def eq(left, right) when is_boolean(left) and is_boolean(right), do: left == right

  def eq(left, right) when is_binary(left) and is_binary(right), do: binary_equality(left, right)

  def eq(left, right) when is_list(left) and is_list(right), do: left == right

  def eq(left, right) when is_map(left) and is_map(right), do: left == right

  # Numbers, strings, booleans, lists, maps, and node ids do not mix.
  def eq(_left, _right), do: nil

  @doc """
  Inequality, the three-valued negation of `eq/2`: null stays null.
  """
  @spec neq(value(), value()) :: boolean_or_null()
  def neq(left, right), do: three_valued_not(eq(left, right))

  @doc "Strictly less than; null when either operand is null or types mismatch."
  @spec lt(value(), value()) :: boolean_or_null()
  def lt(left, right), do: ordering_holds?(compare(left, right), [:lt])

  @doc "Less than or equal; null when either operand is null or types mismatch."
  @spec lte(value(), value()) :: boolean_or_null()
  def lte(left, right), do: ordering_holds?(compare(left, right), [:lt, :eq])

  @doc "Strictly greater than; null when either operand is null or types mismatch."
  @spec gt(value(), value()) :: boolean_or_null()
  def gt(left, right), do: ordering_holds?(compare(left, right), [:gt])

  @doc "Greater than or equal; null when either operand is null or types mismatch."
  @spec gte(value(), value()) :: boolean_or_null()
  def gte(left, right), do: ordering_holds?(compare(left, right), [:gt, :eq])

  @doc """
  Three-valued `AND` (docs/ARCHITECTURE.md section 7): `false` dominates, so
  `null AND false` is `false`; `true AND true` is `true`; everything else with
  a null or non-boolean operand is null.
  """
  @spec logical_and(value(), value()) :: boolean_or_null()
  def logical_and(left, right),
    do: three_valued_and(to_boolean_operand(left), to_boolean_operand(right))

  @doc """
  Three-valued `OR`: `true` dominates, so `null OR true` is `true`;
  `false OR false` is `false`; everything else with a null or non-boolean
  operand is null.
  """
  @spec logical_or(value(), value()) :: boolean_or_null()
  def logical_or(left, right),
    do: three_valued_or(to_boolean_operand(left), to_boolean_operand(right))

  @doc """
  Three-valued `XOR`: null propagates, and two booleans differ exactly when
  the result is `true`.
  """
  @spec logical_xor(value(), value()) :: boolean_or_null()
  def logical_xor(left, right),
    do: three_valued_xor(to_boolean_operand(left), to_boolean_operand(right))

  @doc """
  Three-valued `NOT`: null stays null, booleans negate, and any other operand
  is treated as unknown and yields null.
  """
  @spec logical_not(value()) :: boolean_or_null()
  def logical_not(value), do: three_valued_not(to_boolean_operand(value))

  @doc """
  Addition: two numbers add, two strings concatenate, and a string plus a
  number or boolean (in either order) concatenates the operand's text form.
  Anything with null is null; any other combination yields null, never an
  error.
  """
  @spec add(value(), value()) :: value()
  def add(nil, _right), do: nil
  def add(_left, nil), do: nil

  def add(left, right) when is_number(left) and is_number(right), do: left + right

  def add(left, right)
      when is_binary(left) and is_binary(right) and not node_id?(left) and not node_id?(right),
      do: left <> right

  def add(left, right) when is_binary(left) and not node_id?(left) and concats_to_text?(right),
    do: left <> text_form(right)

  def add(left, right) when concats_to_text?(left) and is_binary(right) and not node_id?(right),
    do: text_form(left) <> right

  # Booleans, lists, maps, node ids, and mismatched pairs do not add.
  def add(_left, _right), do: nil

  # Orders two already same-typed orderable values.
  defp ordering(left, right) when left < right, do: :lt
  defp ordering(left, right) when left > right, do: :gt
  defp ordering(_left, _right), do: :eq

  # Two node ids (any 16-byte binary) are never ordered; every other binary
  # pair orders lexicographically.
  defp string_ordering(left, right) when node_id?(left) or node_id?(right), do: nil
  defp string_ordering(left, right), do: ordering(left, right)

  # Translates a three-way ordering into the boolean answer of one comparison
  # operator, keeping null propagation.
  defp ordering_holds?(nil, _expected_orderings), do: nil
  defp ordering_holds?(ordering, expected_orderings), do: ordering in expected_orderings

  # Equality of two binaries: two 16-byte binaries are node ids and compare by
  # bytes; a node id equals a string exactly when the string parses to it; a
  # node id and a string that is not a node id are simply not equal.
  defp binary_equality(left, right) when node_id?(left) and node_id?(right), do: left == right

  defp binary_equality(left, right) when node_id?(left), do: parse_node_id(right) == left
  defp binary_equality(left, right) when node_id?(right), do: binary_equality(right, left)
  defp binary_equality(left, right), do: left == right

  # Parses a canonical string-form node id, yielding nil when it is not one.
  defp parse_node_id(string) do
    case NodeId.parse(string) do
      {:ok, node_id} -> node_id
      {:error, _reason} -> nil
    end
  end

  # Classifies an operand of the three-valued logic operators: the boolean it
  # is, or null when it is null or not a boolean (unknown).
  defp to_boolean_operand(value) when is_boolean(value), do: value
  defp to_boolean_operand(_value), do: nil

  # The AND row of the three-valued truth table.
  defp three_valued_and(false, _other), do: false
  defp three_valued_and(_other, false), do: false
  defp three_valued_and(true, true), do: true
  defp three_valued_and(_left, _right), do: nil

  # The OR row of the three-valued truth table.
  defp three_valued_or(true, _other), do: true
  defp three_valued_or(_other, true), do: true
  defp three_valued_or(false, false), do: false
  defp three_valued_or(_left, _right), do: nil

  # The XOR row of the three-valued truth table: null propagates, two known
  # booleans differ exactly when the result is true.
  defp three_valued_xor(nil, _other), do: nil
  defp three_valued_xor(_other, nil), do: nil
  defp three_valued_xor(left, right), do: left != right

  # Three-valued negation: null stays null, booleans negate.
  defp three_valued_not(nil), do: nil
  defp three_valued_not(value), do: not value

  # The text form of a number or boolean operand for concatenation: integers
  # plainly, floats in their round-trip rendering, booleans as the Cypher
  # keywords.
  defp text_form(value) when is_integer(value), do: Integer.to_string(value)
  defp text_form(value) when is_float(value), do: Float.to_string(value)
  defp text_form(true), do: "true"
  defp text_form(false), do: "false"
end
