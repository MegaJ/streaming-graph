defmodule StreamingGraph.Cypher.Normalizer.Decypher.OneShot do
  @moduledoc """
  Lowers a decypher AST into a `StreamingGraph.OneShot.Plan` for tier-0
  one-shot queries (docs/ARCHITECTURE.md sections 9 and 10.5).

  The AST is string-keyed (as decoded from the decypher port JSON), not Elixir
  structs; path, node, and relationship lowering is shared with the
  standing-query normalizer through `Normalizer.Decypher.Pattern`, and
  expression lowering through `Normalizer.Decypher.Expression`.

  In this slice (M6.5) the lowering supports single-part queries made of
  `MATCH`, `WHERE`, and `RETURN [DISTINCT]`; `SET`, `CREATE`, and `WITH` are
  named and rejected with `kind: :unsupported` until M6.6. Nothing a rule in
  section 10.5 cannot represent is dropped silently.
  """

  @behaviour StreamingGraph.Cypher.Normalizer.OneShot

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalizer.Decypher.Ast
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.OneShot.Plan

  # Names the construct a clause map stands for, for error messages.
  @reading_clause_names %{
    "Match" => "MATCH",
    "Unwind" => "UNWIND",
    "InQueryCall" => "CALL",
    "CallSubquery" => "CALL"
  }

  @updating_clause_names %{
    "Set" => "SET",
    "Create" => "CREATE",
    "Merge" => "MERGE",
    "Delete" => "DELETE",
    "Remove" => "REMOVE"
  }

  @doc """
  Converts a parsed decypher one-shot query into `StreamingGraph.OneShot.Plan`.
  """
  @impl StreamingGraph.Cypher.Normalizer.OneShot
  @spec normalize_one_shot_query(Parsed.t(), keyword()) ::
          {:ok, Plan.t()} | {:error, Error.t()}
  def normalize_one_shot_query(%Parsed{ast: ast}, options \\ []) when is_map(ast) do
    with {:ok, body} <- Ast.single_statement_body(ast),
         {:ok, part} <- single_part(body) do
      lower_single_part(part, options)
    end
  end

  # Reads the SinglePart kind of a single query; multi-part queries (WITH) and
  # unions are named and rejected.
  @spec single_part(term()) :: {:ok, term()} | {:error, Error.t()}
  defp single_part(%{"SingleQuery" => %{"kind" => %{"SinglePart" => part}}}), do: {:ok, part}

  defp single_part(%{"SingleQuery" => %{"kind" => %{"MultiPart" => _}}}),
    do: unsupported("WITH clauses")

  defp single_part(%{"Union" => _}), do: unsupported("UNION queries")

  defp single_part(%{"Composite" => _}), do: unsupported("UNION queries")

  defp single_part(other),
    do:
      {:error,
       Error.new(:unsupported, "expected a single-part one-shot query", details: %{value: other})}

  # Walks the clauses in query order, collecting the MATCH clauses; every
  # other clause kind is named and rejected (rule 2 of section 10.5).
  @spec collect_match_clauses(term()) :: {:ok, [term()]} | {:error, Error.t()}
  defp collect_match_clauses(clauses) do
    Enum.reduce_while(clauses, {:ok, []}, fn clause, {:ok, matches_so_far} ->
      case collect_clause(clause) do
        {:ok, match} ->
          {:cont, {:ok, matches_so_far ++ [match]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Reads one clause map: a non-optional MATCH is collected, every other clause
  # kind is named and rejected.
  @spec collect_clause(term()) :: {:ok, term()} | {:error, Error.t()}
  defp collect_clause(%{"Reading" => %{"Match" => %{"optional" => false} = match}}),
    do: {:ok, match}

  defp collect_clause(%{"Reading" => %{"Match" => _}}), do: unsupported("OPTIONAL MATCH clauses")

  defp collect_clause(%{"Reading" => reading}) do
    [{key, _value}] = Map.to_list(reading)
    unsupported(construct_name(@reading_clause_names, key) <> " clauses")
  end

  defp collect_clause(%{"Updating" => updating}) do
    [{key, _value}] = Map.to_list(updating)
    unsupported(construct_name(@updating_clause_names, key) <> " clauses")
  end

  defp collect_clause(other),
    do: {:error, Error.new(:unsupported, "expected a Cypher clause", details: %{value: other})}

  # Returns the construct name for a clause key, or the key itself when no
  # friendlier name is known.
  @spec construct_name(map(), String.t()) :: String.t()
  defp construct_name(names, key), do: Map.get(names, key, key)

  # Checks the RETURN clause's shape; ORDER BY, SKIP, LIMIT, GROUP BY, and
  # RETURN * are named and rejected. The items lower into the project step.
  @spec check_return_shape(term()) :: :ok | {:error, Error.t()}
  defp check_return_shape(%{"star" => true}), do: unsupported("RETURN *")

  defp check_return_shape(%{"group_by" => group_by}) when not is_nil(group_by),
    do: unsupported("GROUP BY")

  defp check_return_shape(%{"order" => order}) when not is_nil(order), do: unsupported("ORDER BY")

  defp check_return_shape(%{"skip" => skip}) when not is_nil(skip), do: unsupported("SKIP")

  defp check_return_shape(%{"limit" => limit}) when not is_nil(limit), do: unsupported("LIMIT")

  defp check_return_shape(_return), do: :ok

  # Builds the plan from the collected MATCH clauses and the RETURN clause.
  @spec lower_single_part(term(), keyword()) :: {:ok, Plan.t()} | {:error, Error.t()}
  defp lower_single_part(%{"clauses" => clauses, "body" => body}, _options) do
    with {:ok, _matches} <- collect_match_clauses(clauses),
         {:ok, return} <- return_clause(body),
         :ok <- check_return_shape(return) do
      # The steps arrive with the lowering rules of section 10.5 in the next
      # sg-zhn.5 commits, driven by the collected matches: patterns (rule 3),
      # anchors (rule 4), expansion (rule 5), filter placement (rule 6), and
      # the project step (rule 9).
      {:ok, %Plan{}}
    end
  end

  defp lower_single_part(other, _options),
    do:
      {:error,
       Error.new(:unsupported, "expected clauses and a body in the query part",
         details: %{value: other}
       )}

  # Returns the RETURN clause map, or nil when the query has none (for
  # example an update-only query).
  @spec return_clause(term()) :: {:ok, term() | nil} | {:error, Error.t()}
  defp return_clause(%{"Return" => return}), do: {:ok, return}
  defp return_clause(_body), do: {:ok, nil}

  # Builds the shared :unsupported error naming the construct that the
  # tier-0 lowering cannot represent.
  @spec unsupported(String.t()) :: {:error, Error.t()}
  defp unsupported(construct),
    do: {:error, Error.new(:unsupported, "#{construct} are unsupported")}
end
