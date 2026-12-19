defmodule StreamingGraph.SetupWorktreeScriptTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/setup-worktree", __DIR__)

  test "trusts mise config for the worktree root" do
    worktree_root =
      Path.join(System.tmp_dir!(), "setup-worktree-#{System.unique_integer([:positive])}")

    fake_bin = Path.join(worktree_root, "bin")
    log_path = Path.join(worktree_root, "mise.log")
    config_path = StreamingGraph.WorktreeSetup.mise_config_path(worktree_root)

    File.mkdir_p!(fake_bin)
    File.write!(config_path, "[tools]\n")

    File.write!(Path.join(fake_bin, "mise"), """
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\n' "$*" >> "#{log_path}"
    exit 0
    """)

    File.chmod!(Path.join(fake_bin, "mise"), 0o755)

    {_output, 0} =
      System.cmd("bash", [@script],
        env: [
          {"SETUP_WORKTREE_ROOT", worktree_root},
          {"PATH", "#{fake_bin}:/usr/bin:/bin"}
        ],
        stderr_to_stdout: true
      )

    assert File.read!(log_path) == "trust #{config_path}\n"
  end

  test "is a no-op when mise is not installed" do
    worktree_root =
      Path.join(System.tmp_dir!(), "setup-worktree-#{System.unique_integer([:positive])}")

    File.mkdir_p!(worktree_root)
    File.write!(StreamingGraph.WorktreeSetup.mise_config_path(worktree_root), "[tools]\n")

    {output, 0} =
      System.cmd("bash", [@script],
        env: [
          {"SETUP_WORKTREE_ROOT", worktree_root},
          {"PATH", "/usr/bin:/bin"}
        ],
        stderr_to_stdout: true
      )

    assert output =~ "mise not found"
  end
end
