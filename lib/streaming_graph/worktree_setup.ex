defmodule StreamingGraph.WorktreeSetup do
  @moduledoc false

  @spec mise_config_path(String.t()) :: String.t()
  def mise_config_path(worktree_root) do
    Path.join(worktree_root, "mise.toml")
  end
end
