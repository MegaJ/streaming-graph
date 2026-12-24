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

  def lower(node), do: unsupported("expressions outside tier 0", node)

  # Builds the shared :unsupported error for a construct the tier-0 lowering
  # cannot represent; the offending AST node lands in the error details so the
  # failure is diagnosable instead of silently dropped.
  @spec unsupported(String.t(), term()) :: {:error, Error.t()}
  defp unsupported(message, node) do
    {:error,
     Error.new(:unsupported, "#{message} are outside tier 0", details: %{expression: node})}
  end
end
