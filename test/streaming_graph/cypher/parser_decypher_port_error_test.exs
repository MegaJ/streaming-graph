defmodule StreamingGraph.Cypher.Parser.DecypherPortErrorTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "returns port error when executable is missing" do
    assert {:error, %Error{kind: :port}} =
             DecypherPort.parse("MATCH (n) RETURN n", executable_path: "/nope/cypher_ast_port")
  end
end
