defmodule StreamingGraph.ObservabilityScriptTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/observability", __DIR__)
  @compose Path.expand("../../observability/docker-compose.yml", __DIR__)
  @prometheus_template Path.expand("../../observability/prometheus.yml", __DIR__)

  test "project name and metrics port are derived from the worktree root" do
    alpha_root = "/worktrees/alpha"
    beta_root = "/worktrees/beta"

    alpha_project = StreamingGraph.Observability.project_name(alpha_root)
    beta_project = StreamingGraph.Observability.project_name(beta_root)

    assert alpha_project =~ ~r/^sg-obs-[a-z0-9]{8}$/
    assert beta_project != alpha_project
    assert StreamingGraph.Observability.metrics_port(alpha_root) in 25_000..44_999
  end

  test "metrics port honors an explicit override" do
    assert StreamingGraph.Observability.metrics_port("/worktrees/alpha", 41_234) == 41_234
  end

  test "env exports the same values as the Elixir helpers" do
    root = "/worktrees/alpha"

    {output, 0} =
      System.cmd("bash", [@script, "env"], env: [{"OBSERVABILITY_WORKTREE_ROOT", root}])

    project = StreamingGraph.Observability.project_name(root)
    port = StreamingGraph.Observability.metrics_port(root)

    assert output =~ "export COMPOSE_PROJECT_NAME=#{project}\n"
    assert output =~ "export PROMEX_PORT=#{port}\n"

    {override_output, 0} =
      System.cmd("bash", [@script, "env"],
        env: [
          {"OBSERVABILITY_WORKTREE_ROOT", root},
          {"OBSERVABILITY_PROMEX_PORT", "41234"}
        ]
      )

    assert override_output =~ "export PROMEX_PORT=41234\n"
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

    port = StreamingGraph.Observability.metrics_port(root)
    assert output =~ "export PROMEX_PORT=#{port}\n"
  end

  test "compose stack uses dynamic host ports and scrapes the rendered PromEx port" do
    compose = File.read!(@compose)
    template = File.read!(@prometheus_template)

    rendered =
      StreamingGraph.Observability.render_prometheus_config(template, %{
        project_name: "sg-obs-abcdef12",
        metrics_port: 41_234
      })

    dynamic_ports = ~w(3000 9090 3100 3200)

    assert Enum.all?(dynamic_ports, fn port -> String.contains?(compose, "- \"#{port}\"") end)
    assert compose =~ "host.docker.internal"
    assert rendered =~ "host.docker.internal:41234"
    assert rendered =~ ~s(worktree: "sg-obs-abcdef12")
    refute rendered =~ "${PROMEX_PORT:-9568}"
  end
end
