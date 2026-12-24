defmodule StreamingGraph.Cypher.Normalizer.Decypher.Expression do
  @moduledoc """
  Lowers one decypher expression AST node into a
  `StreamingGraph.Cypher.Expression` struct (docs/ARCHITECTURE.md section 10.6).

  The decypher AST is string-keyed (as decoded from the decypher port JSON), so
  `lower/1` reads exactly the shapes tier 0 needs. Anything outside tier 0 —
  list and map literals, comprehensions, `CASE`, `IN`, `=~`, `STARTS WITH` and
  friends, arithmetic beyond string/number `+`, aggregation, chained
  comparisons, pattern expressions — is rejected with
  `{:error, %StreamingGraph.Cypher.Error{kind: :unsupported}}`; a construct is
  never dropped silently.
  """

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression

  @doc """
  Lowers one decypher expression AST node into the expression IR.
  """
  @spec lower(term()) :: {:ok, Expression.t()} | {:error, Error.t()}
  def lower(%{"Literal" => %{"String" => %{"value" => value}}}) when is_binary(value) do
    {:ok, %Expression.Literal{value: value}}
  end

  def lower(%{"Literal" => %{"Number" => %{"value" => %{"Integer" => value}}}})
      when is_integer(value) do
    {:ok, %Expression.Literal{value: value}}
  end

  def lower(%{"Literal" => %{"Number" => %{"value" => %{"Float" => value}}}})
      when is_float(value) do
    {:ok, %Expression.Literal{value: value}}
  end

  def lower(%{"Literal" => %{"Boolean" => %{"value" => value}}}) when is_boolean(value) do
    {:ok, %Expression.Literal{value: value}}
  end

  def lower(%{"Literal" => %{"Null" => %{}}}) do
    {:ok, %Expression.Literal{value: nil}}
  end

  def lower(%{"Literal" => %{"List" => _}} = node), do: unsupported("list literals", node)

  def lower(%{"Literal" => %{"Map" => _}} = node), do: unsupported("map literals", node)

  def lower(%{"Variable" => %{"name" => %{"name" => name}}}) when is_binary(name) do
    {:ok, %Expression.Variable{name: name}}
  end

  def lower(%{"Parameter" => %{"name" => %{"name" => name}}}) when is_binary(name) do
    {:ok, %Expression.Parameter{name: name}}
  end

  def lower(%{"PropertyLookup" => %{"base" => base, "property" => %{"name" => %{"name" => key}}}})
      when is_binary(key) do
    with {:ok, lowered_base} <- lower(base) do
      {:ok, %Expression.Property{base: lowered_base, key: key}}
    end
  end

  def lower(%{"ListComprehension" => _} = node), do: unsupported("list comprehensions", node)

  @binary_operators %{"Add" => :add, "And" => :and, "Or" => :or, "Xor" => :xor}

  def lower(%{"BinaryOp" => %{"op" => op, "lhs" => lhs, "rhs" => rhs}} = node) do
    case Map.fetch(@binary_operators, op) do
      {:ok, operator} ->
        with {:ok, lowered_left} <- lower(lhs),
             {:ok, lowered_right} <- lower(rhs) do
          {:ok, %Expression.Binary{operator: operator, left: lowered_left, right: lowered_right}}
        end

      :error ->
        unsupported("binary operations other than add, and, or, and xor", node)
    end
  end

  @comparison_operators %{
    "Eq" => :eq,
    "Ne" => :neq,
    "Lt" => :lt,
    "Le" => :lte,
    "Gt" => :gt,
    "Ge" => :gte
  }

  def lower(%{"Comparison" => %{"lhs" => lhs, "operators" => operators}} = node) do
    with {:ok, [step]} <- exactly_one_comparison_step(operators, node),
         {:ok, comparison_atom, rhs} <- comparison_step(step, node),
         {:ok, lowered_left} <- lower(lhs),
         {:ok, lowered_right} <- lower(rhs) do
      {:ok,
       %Expression.Binary{operator: comparison_atom, left: lowered_left, right: lowered_right}}
    end
  end

  # Chainable comparison steps beyond one (`a < b < c`) are outside tier 0.
  @spec exactly_one_comparison_step(term(), term()) ::
          {:ok, [term()]} | {:error, Error.t()}
  defp exactly_one_comparison_step([_] = steps, _node), do: {:ok, steps}

  defp exactly_one_comparison_step(steps, node) when is_list(steps) and length(steps) > 1,
    do: unsupported("chained comparisons", node)

  defp exactly_one_comparison_step(other, node),
    do: unsupported("comparisons without operator steps", other)

  # Reads one comparison step (a two-element [operator, rhs] pair) into its IR
  # operator atom and right-hand side.
  @spec comparison_step(term(), term()) ::
          {:ok, Expression.Binary.operator(), term()} | {:error, Error.t()}
  defp comparison_step([operator, rhs], node) when is_binary(operator) do
    case Map.fetch(@comparison_operators, operator) do
      {:ok, operator_atom} -> {:ok, operator_atom, rhs}
      :error -> unsupported("comparisons other than eq, neq, lt, lte, gt, and gte", node)
    end
  end

  defp comparison_step(other, node), do: unsupported("comparisons without operator steps", other)

  def lower(%{"In" => _} = node), do: unsupported("IN expressions", node)

  def lower(%{"UnaryOp" => %{"op" => "Not", "operand" => operand}} = node) do
    with {:ok, lowered_operand} <- lower(operand) do
      {:ok, %Expression.Not{operand: lowered_operand}}
    end
  end

  def lower(%{"UnaryOp" => %{"op" => op}} = node), do: unsupported("#{op} operations", node)

  def lower(%{"IsNull" => %{"operand" => operand, "negated" => negated}})
      when is_boolean(negated) do
    with {:ok, lowered_operand} <- lower(operand) do
      {:ok, %Expression.IsNull{operand: lowered_operand, negated: negated}}
    end
  end

  def lower(%{"IsNull" => %{}} = node),
    do: unsupported("IS NULL checks without a negation flag", node)

  def lower(%{"Pattern" => _} = node), do: unsupported("pattern expressions", node)

  def lower(%{"Case" => _} = node), do: unsupported("CASE expressions", node)

  def lower(%{"FunctionCall" => %{"name" => name_parts, "arguments" => arguments}} = node) do
    with {:ok, name} <- function_name(name_parts),
         :ok <- reject_aggregation(name, node),
         {:ok, lowered_arguments} <- lower_arguments(arguments) do
      {:ok, %Expression.Function{name: name, arguments: lowered_arguments}}
    end
  end

  def lower(node), do: unsupported("expressions outside tier 0", node)

  @aggregating_function_names MapSet.new([
                                "avg",
                                "collect",
                                "count",
                                "max",
                                "min",
                                "percentileCont",
                                "percentileDisc",
                                "stDev",
                                "stDevP",
                                "sum"
                              ])

  # Joins the decypher function name parts with dots; the port emits a dotted
  # backtick-quoted name as one part, and a future unquoted form (#75) as
  # several.
  @spec function_name(term()) :: {:ok, String.t()} | {:error, Error.t()}
  defp function_name(name_parts) when is_list(name_parts) do
    Enum.reduce_while(name_parts, {:ok, []}, fn
      %{"name" => part}, {:ok, parts_so_far} when is_binary(part) ->
        {:cont, {:ok, [part | parts_so_far]}}

      _, _ ->
        {:halt, unsupported("function calls without a plain name", name_parts)}
    end)
    |> case do
      {:ok, reversed_parts} -> {:ok, reversed_parts |> Enum.reverse() |> Enum.join(".")}
      error -> error
    end
  end

  defp function_name(other), do: unsupported("function calls without a plain name", other)

  # Refuses aggregating functions at the expression layer: tier 0 has no
  # aggregation, and the evaluator (M6.3) has no aggregate value to return.
  @spec reject_aggregation(String.t(), term()) :: :ok | {:error, Error.t()}
  defp reject_aggregation(name, node) do
    if MapSet.member?(@aggregating_function_names, name) do
      unsupported("aggregation function calls", node)
    else
      :ok
    end
  end

  # Lowers one function call's arguments in order.
  @spec lower_arguments([term()]) :: {:ok, [Expression.t()]} | {:error, Error.t()}
  defp lower_arguments(arguments) do
    Enum.reduce_while(arguments, {:ok, []}, fn argument, {:ok, lowered_so_far} ->
      case lower(argument) do
        {:ok, lowered} -> {:cont, {:ok, [lowered | lowered_so_far]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  # Builds the shared :unsupported error for a construct the tier-0 lowering
  # cannot represent; the offending AST node lands in the error details so the
  # failure is diagnosable instead of silently dropped.
  @spec unsupported(String.t(), term()) :: {:error, Error.t()}
  defp unsupported(message, node) do
    {:error,
     Error.new(:unsupported, "#{message} are outside tier 0", details: %{expression: node})}
  end
end
