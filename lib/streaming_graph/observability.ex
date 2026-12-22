defmodule StreamingGraph.Observability do
  @moduledoc """
  Pure helpers for worktree-scoped observability configuration.

  The shell wrapper in `scripts/observability` calls these helpers so compose
  project names cannot drift between worktrees.
  """

  @doc "Returns a deterministic, compose-safe project name for a worktree root."
  @spec project_name(String.t()) :: String.t()
  def project_name(worktree_root) do
    "sg-obs-" <> digest(worktree_root)
  end

  defp digest(worktree_root) do
    :crypto.hash(:sha256, worktree_root)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 8)
  end
end
