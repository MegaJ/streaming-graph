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
  executable_path: executable,
  server: StreamingGraph.Cypher.Parser.DecypherPort
)

ExUnit.start()
