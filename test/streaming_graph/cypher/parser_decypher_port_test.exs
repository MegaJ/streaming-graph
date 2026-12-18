defmodule StreamingGraph.Cypher.Parser.DecypherPortTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  @moduletag :tmp_dir

  test "parse/1 returns AST payload for valid query" do
    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) RETURN n")
    assert [%{"body" => _body}] = parsed.ast["statements"]
  end

  test "parse/1 maps syntax errors to Cypher.Error with span" do
    assert {:error, %Error{} = error} = DecypherPort.parse("RETURN;")
    assert error.kind == :syntax
    assert error.message != ""
    assert %{start: start_offset, end: end_offset} = error.span
    assert is_integer(start_offset)
    assert is_integer(end_offset)
    assert end_offset >= start_offset
  end

  test "analyze/2 validates known tier-0 catalog functions" do
    query = ~s|RETURN idFrom("n", "x") AS id, strId($that) AS sid, `text.urlencode`("x") AS u|

    catalog = %{
      functions: [
        %{name: "idFrom", min_args: 2, max_args: 2},
        %{name: "strId", min_args: 1, max_args: 1},
        %{name: "text.urlencode", min_args: 1, max_args: 1}
      ],
      strict: true
    }

    assert :ok = DecypherPort.analyze(query, catalog)
  end

  test "analyze/2 maps semantic diagnostics to Cypher.Error" do
    query = ~s|RETURN unknownFunc("x") AS value|

    catalog = %{
      functions: [
        %{name: "strId", min_args: 1, max_args: 1}
      ],
      strict: true
    }

    assert {:error, %Error{} = error} = DecypherPort.analyze(query, catalog)
    assert error.kind == :semantic
    assert error.message =~ "unknown"
  end

  test "parse/2 reuses an explicit long-lived server" do
    name = :"decypher_port_test_#{System.unique_integer([:positive])}"
    start_supervised!({DecypherPort, name: name})

    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) RETURN n", server: name)
    assert [%{"body" => _body}] = parsed.ast["statements"]

    assert :ok =
             DecypherPort.analyze(
               ~s|RETURN strId(\"x\")|,
               %{functions: [%{name: "strId", min_args: 1, max_args: 1}], strict: true},
               server: name
             )
  end

  test "parse/2 returns a port error when configured server is unavailable" do
    assert {:error, %Error{kind: :port, message: "cypher_ast_port server is not running"} = error} =
             DecypherPort.parse("MATCH (n) RETURN n", server: :missing_decypher_port_server)

    assert error.details.server == ":missing_decypher_port_server"
  end

  test "parse/2 can bypass server mode explicitly" do
    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) RETURN n", server: nil)
    assert [%{"body" => _body}] = parsed.ast["statements"]
  end

  test "default_server/0 returns module name" do
    assert DecypherPort.default_server() == DecypherPort
  end

  describe "error paths" do
    test "parse/2 reports cargo build failures" do
      assert {:error, %Error{kind: :port, message: "cargo build failed for cypher_ast_port"}} =
               DecypherPort.parse("RETURN 1", manifest_path: "/nope/Cargo.toml")
    end

    test "analyze/3 reports cargo build failures" do
      assert {:error, %Error{kind: :port}} =
               DecypherPort.analyze("RETURN 1", %{}, manifest_path: "/nope/Cargo.toml")
    end

    test "returns port error when executable is missing" do
      assert {:error, %Error{kind: :port}} =
               DecypherPort.parse("MATCH (n) RETURN n", executable_path: "/nope/cypher_ast_port")
    end

    test "analyze/3 returns port error when executable is missing" do
      assert {:error, %Error{kind: :port}} =
               DecypherPort.analyze("RETURN 1", %{}, executable_path: "/nope/cypher_ast_port")
    end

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
end
