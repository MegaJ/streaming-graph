defmodule StreamingGraph.Cypher.Parser.DecypherPortMoreTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "analyze/3 returns port error when executable is missing" do
    assert {:error, %Error{kind: :port}} =
             DecypherPort.analyze("RETURN 1", %{}, executable_path: "/nope/cypher_ast_port")
  end
end
