defmodule StreamingGraph.TestSupport.CypherPort do
  @moduledoc false

  @manifest "tools/cypher_ast_port/Cargo.toml"
  @executable "tools/cypher_ast_port/target/debug/cypher_ast_port"

  def ensure_built! do
    manifest = Path.expand(@manifest)
    project_dir = Path.dirname(manifest)
    executable = Path.expand(@executable)

    if !File.exists?(executable) do
      {output, status} =
        System.cmd("cargo", ["build", "--manifest-path", manifest],
          cd: project_dir,
          stderr_to_stdout: true
        )

      if status != 0 do
        raise "failed to build cypher_ast_port (#{status}):\n#{output}"
      end
    end

    executable
  end
end

executable = StreamingGraph.TestSupport.CypherPort.ensure_built!()

Application.put_env(:streaming_graph, StreamingGraph.Cypher.Parser.DecypherPort,
  executable_path: executable
)

# Tests stay quiet: every test captures its logs, so nothing prints. Run
# LOG_LEVEL=debug mix test to print the logs instead (for example the
# one-shot BFS trace in the lowering), or LOG_LEVEL=warning to keep the
# warnings visible.
#
# Regenerate committed data fixtures explicitly (Jest -u style):
#   mix test --only regenerate_fixtures
# or run the generator and the full suite:
#   mix fixtures
#
# Benchmark suites are excluded by default (docs/BENCHMARKING.md) so that the
# default suite and `mix ci` never pay for them; run them explicitly with
# `mix test --only benchmark` (tracking) or `mix test --only benchmark_decision`
# (one-shot A/B). The two tags share one exclusion list here because
# ExUnit.configure/1 replaces the :exclude key wholesale — splitting the tags
# into a second call would drop :regenerate_fixtures.
ExUnit.start(
  capture_log: is_nil(System.get_env("LOG_LEVEL")),
  exclude: [
    :regenerate_fixtures,
    # Tracking: permanent suites watching performance across feature changes.
    benchmark: true,
    # Decision: one-shot A/B that is deleted (or promoted) once it has settled
    # its question; see the lifecycle table in docs/BENCHMARKING.md.
    benchmark_decision: true
  ]
)

Logger.configure(level: String.to_existing_atom(System.get_env("LOG_LEVEL") || "debug"))

# The application starts no graph at boot; test suites that touch graph state
# start a private graph for their own use.
{:ok, _application_started} = Application.ensure_all_started(:streaming_graph)
