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
