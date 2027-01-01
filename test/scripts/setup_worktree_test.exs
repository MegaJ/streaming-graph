defmodule StreamingGraph.SetupWorktreeScriptTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/setup-worktree", __DIR__)

  # System.unique_integer restarts per BEAM instance, so a directory named
  # only after it can collide with one left by a previous run (and the stale
  # mise.log then breaks the assertion). Include the OS pid, which differs
  # across runs, and always remove the directory in on_exit.
  setup do
    worktree_root =
      Path.join(
        System.tmp_dir!(),
        "setup-worktree-#{:os.getpid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(worktree_root) end)

    %{worktree_root: worktree_root}
  end

  test "trusts mise config for the worktree root", %{worktree_root: worktree_root} do
    fake_bin = Path.join(worktree_root, "bin")
    log_path = Path.join(worktree_root, "mise.log")
    config_path = Path.join(worktree_root, "mise.toml")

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

  test "is a no-op when mise is not installed", %{worktree_root: worktree_root} do
    File.mkdir!(worktree_root)
    File.write!(Path.join(worktree_root, "mise.toml"), "[tools]\n")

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
