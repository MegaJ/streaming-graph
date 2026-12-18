defmodule StreamingGraph.Cypher.Parser.DecypherPortFakeExecutableTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  @moduletag :tmp_dir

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
