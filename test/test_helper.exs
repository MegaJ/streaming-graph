defmodule StreamingGraph.TestSupport.CypherPort do
  @moduledoc false

  @manifest "tools/cypher_ast_port/Cargo.toml"
  @exe "tools/cypher_ast_port/target/debug/cypher_ast_port"

  def ensure_built! do
    manifest = Path.expand(@manifest)
    project_dir = Path.dirname(manifest)
    exe = Path.expand(@exe)

    if !File.exists?(exe) do
      {output, status} =
        System.cmd("cargo", ["build", "--manifest-path", manifest],
          cd: project_dir,
          stderr_to_stdout: true
        )

      if status != 0 do
        raise "failed to build cypher_ast_port (#{status}):\n#{output}"
      end
    end

    exe
  end
end

exe = StreamingGraph.TestSupport.CypherPort.ensure_built!()

Application.put_env(:streaming_graph, StreamingGraph.Cypher.Parser.DecypherPort,
  executable_path: exe,
  server: StreamingGraph.Cypher.Parser.DecypherPort
)

ExUnit.start()
