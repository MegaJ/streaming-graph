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

  describe "fake port protocol and error mapping" do
    # Fake decypher port scripts (POSIX sh). They consume one {packet,4} request and
    # emit one {packet,4} JSON response. No python dependency.
    defp write_script!(tmp_dir, name, body) do
      script = Path.join(tmp_dir, name)
      File.write!(script, body)
      File.chmod!(script, 0o755)
      script
    end

    # Reads and discards the 4-byte length prefix + payload, then writes a framed response.
    defp framed_response_script(response_body) do
      """
      #!/usr/bin/env sh
      hdr=$(dd bs=1 count=4 2>/dev/null | od -An -tu1 | tr -s ' ')
      n=$(printf '%s' "$hdr" | awk '{print ($1*16777216)+($2*65536)+($3*256)+$4}')
      if [ -n "$n" ] && [ "$n" -gt 0 ] 2>/dev/null; then dd bs=1 count="$n" >/dev/null 2>&1; fi
      resp='#{response_body}'
      n=$(printf '%s' "$resp" | wc -c | tr -d ' ')
      b1=$(( (n >> 24) & 255 )); b2=$(( (n >> 16) & 255 )); b3=$(( (n >> 8) & 255 )); b4=$(( n & 255 ))
      printf "\\\\$(printf '%03o' "$b1")\\\\$(printf '%03o' "$b2")\\\\$(printf '%03o' "$b3")\\\\$(printf '%03o' "$b4")%s" "$resp"
      """
    end

    test "maps structured port error and success payloads", %{tmp_dir: tmp_dir} do
      script =
        write_script!(tmp_dir, "fake_port.sh", """
        #!/usr/bin/env sh
        hdr=$(dd bs=1 count=4 2>/dev/null | od -An -tu1 | tr -s ' ')
        n=$(printf '%s' "$hdr" | awk '{print ($1*16777216)+($2*65536)+($3*256)+$4}')
        payload=$(dd bs=1 count="${n:-0}" 2>/dev/null)
        case "$payload" in
          *'"op":"analyze"'*) resp='{"ok":true}' ;;
          *) resp='{"ok":false,"error":{"kind":"semantic","message":"bad","span":{"start":1,"end":2}}}' ;;
        esac
        n=$(printf '%s' "$resp" | wc -c | tr -d ' ')
        b1=$(( (n >> 24) & 255 )); b2=$(( (n >> 16) & 255 )); b3=$(( (n >> 8) & 255 )); b4=$(( n & 255 ))
        printf "\\\\$(printf '%03o' "$b1")\\\\$(printf '%03o' "$b2")\\\\$(printf '%03o' "$b3")\\\\$(printf '%03o' "$b4")%s" "$resp"
        """)

      assert {:error, %Error{kind: :semantic, message: "bad", span: %{start: 1, end: 2}}} =
               DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)

      assert :ok = DecypherPort.analyze("RETURN 1", %{}, executable_path: script, timeout: 1000)
    end

    test "maps unexpected and invalid port responses", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "bad_json.sh", framed_response_script("not-json"))

      assert {:error, %Error{kind: :port, message: "invalid JSON from cypher port"}} =
               DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)
    end

    test "maps unexpected object responses and exit status", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "wat.sh", framed_response_script(~s({"wat":1})))

      assert {:error, %Error{kind: :port, message: "unexpected decypher port response"}} =
               DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)

      assert {:error, %Error{kind: :port, message: "unexpected decypher port response"}} =
               DecypherPort.analyze("RETURN 1", %{}, executable_path: script, timeout: 1000)
    end

    test "maps early exit", %{tmp_dir: tmp_dir} do
      script =
        write_script!(tmp_dir, "exit.sh", """
        #!/usr/bin/env sh
        exit 7
        """)

      assert {:error, %Error{kind: :port, message: "cypher port exited before responding"}} =
               DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)
    end

    test "maps error kinds and missing span/default message", %{tmp_dir: tmp_dir} do
      s1 =
        write_script!(
          tmp_dir,
          "u.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"unsupported","message":"u"}}))
        )

      s2 =
        write_script!(
          tmp_dir,
          "i.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"invalid_utf8","message":"i"}}))
        )

      s3 =
        write_script!(
          tmp_dir,
          "x.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"internal","message":"x"}}))
        )

      s4 =
        write_script!(
          tmp_dir,
          "w.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"weird"}}))
        )

      assert {:error, %Error{kind: :unsupported, message: "u"}} =
               DecypherPort.parse("RETURN 1", executable_path: s1, timeout: 1000)

      assert {:error, %Error{kind: :invalid_utf8, message: "i"}} =
               DecypherPort.parse("RETURN 1", executable_path: s2, timeout: 1000)

      assert {:error, %Error{kind: :internal, message: "x"}} =
               DecypherPort.parse("RETURN 1", executable_path: s3, timeout: 1000)

      assert {:error, %Error{kind: :port, message: "cypher port error", span: nil}} =
               DecypherPort.parse("RETURN 1", executable_path: s4, timeout: 1000)
    end

    test "maps non-object json response", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "array.sh", framed_response_script(~s([1,2,3])))

      assert {:error, %Error{kind: :port, message: "port response was not a JSON object"}} =
               DecypherPort.parse("RETURN 1", executable_path: script, timeout: 1000)
    end
  end
end
