defmodule StreamingGraph.ObservabilityScriptTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/observability", __DIR__)
  @compose Path.expand("../../observability/docker-compose.yml", __DIR__)

  test "project name is derived from the worktree root" do
    alpha_root = "/worktrees/alpha"
    beta_root = "/worktrees/beta"

    alpha_project = StreamingGraph.Observability.project_name(alpha_root)
    beta_project = StreamingGraph.Observability.project_name(beta_root)

    assert alpha_project =~ ~r/^sg-obs-[a-z0-9]{8}$/
    assert beta_project != alpha_project
  end

  test "env exports the same project name as the Elixir helper" do
    root = "/worktrees/alpha"

    {output, 0} =
      System.cmd("bash", [@script, "env"], env: [{"OBSERVABILITY_WORKTREE_ROOT", root}])

    project = StreamingGraph.Observability.project_name(root)

    assert output =~ "export COMPOSE_PROJECT_NAME=#{project}\n"
  end

  test "env works without Mix on PATH" do
    bash = System.find_executable("bash")
    root = "/worktrees/alpha"

    {output, 0} =
      System.cmd(bash, [@script, "env"],
        env: [
          {"OBSERVABILITY_WORKTREE_ROOT", root},
          {"PATH", "/usr/bin:/bin"}
        ]
      )

    project = StreamingGraph.Observability.project_name(root)
    assert output =~ "export COMPOSE_PROJECT_NAME=#{project}\n"
  end

  test "compose stack uses dynamic host ports and only proxies data sources" do
    compose = File.read!(@compose)

    dynamic_ports = ~w(3000 3100 3200)

    assert Enum.all?(dynamic_ports, fn port -> String.contains?(compose, "- \"#{port}\"") end)
    refute compose =~ "prometheus"
  end
end
