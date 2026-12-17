defmodule StreamingGraph.Cypher.Parser.DecypherPortBuildErrorTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  test "parse/2 reports cargo build failures" do
    assert {:error, %Error{kind: :port, message: "cargo build failed for cypher_ast_port"}} =
             DecypherPort.parse("RETURN 1", manifest_path: "/nope/Cargo.toml")
  end

  test "analyze/3 reports cargo build failures" do
    assert {:error, %Error{kind: :port}} =
             DecypherPort.analyze("RETURN 1", %{}, manifest_path: "/nope/Cargo.toml")
  end
end
