defmodule StreamingGraph.Cypher.Normalizer.Decypher.Ast do
  @moduledoc """
  Shared decypher AST reading helpers for the lowering modules.

  Every lowering reads the same string-keyed AST (as decoded from the decypher
  port JSON), so the generic walking lives here once: one statement's body,
  required map keys, and the flattening of nested `AND` conjuncts. Shape
  reading that belongs to one IR (patterns, returns, clauses) stays in that
  lowering's module.
  """

  alias StreamingGraph.Cypher.Error

  @doc """
  Returns the body of the AST's single statement.

  Input:  a full parsed AST map
  Output: `{:ok, body}` when there is exactly one statement, or an error
          naming what is missing
  """
  @spec single_statement_body(term()) :: {:ok, term()} | {:error, Error.t()}
  def single_statement_body(ast) do
    with {:ok, statements} <- fetch_required(ast, "statements", :unsupported),
         [statement] <- statements do
      fetch_required(statement, "body", :unsupported)
    end
  end

  @doc """
  Reads a required map key, or returns an error of the given kind.
  """
  @spec fetch_required(map(), String.t(), Error.kind()) ::
          {:ok, term()} | {:error, Error.t()}
  def fetch_required(map, key, kind) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, Error.new(kind, "missing #{key} in decypher AST", details: %{key: key})}
    end
  end

  @doc """
  Flattens nested `AND` nodes into the list of their conjuncts, in query order.
  """
  @spec flatten_and(term()) :: [term()]
  def flatten_and(%{"BinaryOp" => %{"op" => "And", "lhs" => lhs, "rhs" => rhs}}),
    do: flatten_and(lhs) ++ flatten_and(rhs)

  def flatten_and(other), do: [other]
end
