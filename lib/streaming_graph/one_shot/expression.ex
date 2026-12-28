# Expression evaluation for one-shot queries (docs/ARCHITECTURE.md sections
# 9.1 and 10.6). The evaluator walks the lowered expression IR over one
# binding: parameters come from the query's parameters map, variables come
# from the row bindings, and node properties come through a node-snapshot
# lookup function. Every failure is returned, never raised, and null flows
# through the value semantics of `Cypher.Values`.

defmodule StreamingGraph.OneShot.Expression do
  @moduledoc """
  Evaluates a lowered Cypher expression (section 10.6) against one binding.

  The context carries everything evaluation may read: the row bindings
  (variable name to node id), the parameters map (`$that` and friends), and a
  node-snapshot lookup function (node id to `StreamingGraph.NodeState.t()`).
  Results are `{:ok, value}` or `{:error, reason}` — a missing parameter is an
  error (`{:error, {:missing_parameter, name}}`), while a missing property,
  missing parameter *value inside a map*, or type mismatch is null, following
  docs/ARCHITECTURE.md section 7.
  """

  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Functions
  alias StreamingGraph.Cypher.Values
  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState

  require StreamingGraph.NodeId

  defmodule Context do
    @moduledoc """
    Everything one expression evaluation may read: row bindings, parameters,
    and the node-snapshot lookup function.
    """

    @typedoc "Node id for a bound variable, or a missing one."
    @type bindings :: %{optional(String.t()) => StreamingGraph.NodeId.t()}

    @typedoc "Parameter values by name, mirroring the JSON shape of `$that`."
    @type parameters :: %{optional(String.t()) => term()}

    @typedoc """
    Reads one node's state by id, or yields nil when the node does not exist
    yet; the executor (section 9.1) supplies a per-query cached lookup.
    """
    @type snapshot_lookup :: (StreamingGraph.NodeId.t() -> NodeState.t() | nil)

    @type t :: %__MODULE__{
            bindings: bindings(),
            parameters: parameters(),
            get_node_snapshot: snapshot_lookup()
          }

    @enforce_keys [:get_node_snapshot]
    defstruct bindings: %{}, parameters: %{}, get_node_snapshot: nil
  end

  @typedoc """
  Why evaluation failed: a parameter the query does not provide, a variable no
  step bound, an unknown function name, arguments a function rejects, or a
  property read on a value that has no properties.
  """
  @type error_reason ::
          {:missing_parameter, String.t()}
          | {:unbound_variable, String.t()}
          | Functions.error_reason()
          | {:invalid_property_access, String.t()}

  @type evaluation_result :: {:ok, term()} | {:error, error_reason()}

  @doc """
  Evaluates one expression against one context.

  ## Examples

      iex> expression = %StreamingGraph.Cypher.Expression.Literal{value: 5}
      iex> context = %StreamingGraph.OneShot.Expression.Context{get_node_snapshot: fn _node_id -> nil end}
      iex> StreamingGraph.OneShot.Expression.evaluate(expression, context)
      {:ok, 5}

  """
  @spec evaluate(Expression.t(), Context.t()) :: evaluation_result()
  def evaluate(%Expression.Literal{value: value}, _context), do: {:ok, value}

  def evaluate(%Expression.Parameter{name: name}, %Context{parameters: parameters}) do
    case Map.fetch(parameters, name) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_parameter, name}}
    end
  end

  def evaluate(%Expression.Variable{name: name}, %Context{bindings: bindings}) do
    case Map.fetch(bindings, name) do
      {:ok, node_id} -> {:ok, node_id}
      :error -> {:error, {:unbound_variable, name}}
    end
  end

  def evaluate(%Expression.Property{base: base, key: key}, context) do
    with {:ok, base_value} <- property_base_value(base, context) do
      property_value(base_value, key, context)
    end
  end

  def evaluate(%Expression.HasLabel{variable: variable, label: label}, context) do
    with {:ok, node_id} <- variable_node_id(variable, context) do
      has_label(node_id, label, context)
    end
  end

  def evaluate(%Expression.Function{name: name, arguments: arguments}, context) do
    with {:ok, argument_values} <- evaluate_all(arguments, context) do
      Functions.call(name, argument_values)
    end
  end

  def evaluate(%Expression.Binary{} = binary, context) do
    with {:ok, left_value} <- evaluate(binary.left, context) do
      case short_circuit(binary.operator, left_value) do
        {:ok, decided_value} ->
          {:ok, decided_value}

        :continue ->
          evaluate_binary_with_decided_left(binary, left_value, context)
      end
    end
  end

  def evaluate(%Expression.Not{operand: operand}, context) do
    with {:ok, value} <- evaluate(operand, context) do
      {:ok, Values.logical_not(value)}
    end
  end

  def evaluate(%Expression.IsNull{operand: operand, negated: negated}, context) do
    with {:ok, value} <- evaluate(operand, context) do
      is_null = is_nil(value)
      {:ok, if(negated, do: not is_null, else: is_null)}
    end
  end

  # Resolves the value a property lookup reads from: a variable means the
  # bound node's properties, everything else evaluates first.
  @spec property_base_value(Expression.t(), Context.t()) :: evaluation_result()
  defp property_base_value(%Expression.Variable{name: name}, %Context{} = context),
    do: variable_node_id(name, context)

  defp property_base_value(base, context), do: evaluate(base, context)

  # Resolves one variable's node id from the row bindings; an unbound variable
  # is an error naming it.
  @spec variable_node_id(String.t(), Context.t()) :: evaluation_result()
  defp variable_node_id(name, %Context{bindings: bindings}) do
    case Map.fetch(bindings, name) do
      {:ok, node_id} -> {:ok, node_id}
      :error -> {:error, {:unbound_variable, name}}
    end
  end

  # Checks one label on the bound node's snapshot. A missing snapshot reads
  # null, consistent with property access on a node that has no state yet.
  @spec has_label(StreamingGraph.NodeId.t(), String.t(), Context.t()) :: evaluation_result()
  defp has_label(node_id, label, %Context{get_node_snapshot: get_node_snapshot}) do
    node_state = get_node_snapshot.(node_id)
    {:ok, node_state && MapSet.member?(node_state.labels, label)}
  end

  # Reads one property off an already-resolved base value: node ids read the
  # node snapshot, maps read by string key, null reads as null, and any other
  # value has no properties to read.
  @spec property_value(term(), String.t(), Context.t()) :: evaluation_result()
  defp property_value(nil, _key, _context), do: {:ok, nil}

  defp property_value(base_value, key, %Context{get_node_snapshot: get_node_snapshot})
       when NodeId.is_node_id(base_value) do
    node_state = get_node_snapshot.(base_value)
    {:ok, node_state && node_state.properties[key]}
  end

  defp property_value(base_value, key, _context) when is_map(base_value),
    do: {:ok, Map.get(base_value, key)}

  defp property_value(_base_value, _key, _context),
    do: {:error, {:invalid_property_access, "property access on a value without properties"}}

  # Stops evaluating the right side when the left side alone decides an AND or
  # an OR; every other operator needs both operands.
  @spec short_circuit(Expression.Binary.operator(), term()) :: :continue | evaluation_result()
  defp short_circuit(:and, false), do: {:ok, false}
  defp short_circuit(:or, true), do: {:ok, true}
  defp short_circuit(_operator, _left_value), do: :continue

  # Continues a binary evaluation once the left side is known and did not by
  # itself decide an AND or an OR.
  @spec evaluate_binary_with_decided_left(Expression.Binary.t(), term(), Context.t()) ::
          evaluation_result()
  defp evaluate_binary_with_decided_left(binary, left_value, context) do
    with {:ok, right_value} <- evaluate(binary.right, context) do
      {:ok, apply_operator(binary.operator, left_value, right_value)}
    end
  end

  # Maps one expression IR operator onto its Cypher value function.
  @spec apply_operator(Expression.Binary.operator(), term(), term()) :: term()
  defp apply_operator(:add, left, right), do: Values.add(left, right)
  defp apply_operator(:and, left, right), do: Values.logical_and(left, right)
  defp apply_operator(:or, left, right), do: Values.logical_or(left, right)
  defp apply_operator(:xor, left, right), do: Values.logical_xor(left, right)
  defp apply_operator(:eq, left, right), do: Values.eq(left, right)
  defp apply_operator(:neq, left, right), do: Values.neq(left, right)
  defp apply_operator(:lt, left, right), do: Values.lt(left, right)
  defp apply_operator(:lte, left, right), do: Values.lte(left, right)
  defp apply_operator(:gt, left, right), do: Values.gt(left, right)
  defp apply_operator(:gte, left, right), do: Values.gte(left, right)

  # Evaluates a list of expressions in order, stopping at the first error.
  @spec evaluate_all([Expression.t()], Context.t()) ::
          {:ok, [term()]} | {:error, error_reason()}
  defp evaluate_all(expressions, context) do
    Enum.reduce_while(expressions, {:ok, []}, fn expression, {:ok, values_so_far} ->
      case evaluate(expression, context) do
        {:ok, value} -> {:cont, {:ok, values_so_far ++ [value]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end
