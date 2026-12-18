defmodule StreamingGraph.Cypher.Parser.DecypherPortTimeoutTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  @moduletag :tmp_dir

  test "returns timeout error when port does not respond", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "sleepy.sh")

    File.write!(script, """
    #!/usr/bin/env sh
    sleep 5
    """)

    File.chmod!(script, 0o755)

    assert {:error,
            %Error{kind: :port, message: "timed out waiting for cypher_ast_port response"}} =
             DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 50)
  end
end
