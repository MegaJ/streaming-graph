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
#   REGENERATE_FIXTURES=1 mix test --include regenerate_fixtures
ExUnit.start(
  capture_log: is_nil(System.get_env("LOG_LEVEL")),
  exclude: [:regenerate_fixtures]
)

Logger.configure(level: String.to_existing_atom(System.get_env("LOG_LEVEL") || "debug"))

# The application no longer starts a default graph at boot. Existing suites
# still target `StreamingGraph.default_graph_id/0` until sg-vuu.5 migrates them
# to private graphs, so start it here for the test run.
{:ok, _application_started} = Application.ensure_all_started(:streaming_graph)

{:ok, _default_graph_supervisor_pid} =
  StreamingGraph.start_graph(StreamingGraph.default_graph_id())
