defmodule StreamingGraph.Cypher.Parser.DecypherPortFakeExecutableTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.DecypherPort

  @moduletag :tmp_dir

  test "maps structured port error and success payloads", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "fake_port.py")

    File.write!(script, """
    #!/usr/bin/env python3
    import sys, struct, json
    length = sys.stdin.buffer.read(4)
    if not length:
        sys.exit(0)
    n = struct.unpack('>I', length)[0]
    payload = sys.stdin.buffer.read(n)
    req = json.loads(payload.decode())
    if req.get('op') == 'analyze':
        resp = {"ok": True}
    else:
        resp = {"ok": False, "error": {"kind":"semantic","message":"bad","span":{"start":1,"end":2}}}
    out = json.dumps(resp).encode()
    sys.stdout.buffer.write(struct.pack('>I', len(out)) + out)
    sys.stdout.buffer.flush()
    """)

    File.chmod!(script, 0o755)

    assert {:error, %Error{kind: :semantic, message: "bad", span: %{start: 1, end: 2}}} =
             DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)

    assert :ok = DecypherPort.analyze("RETURN 1", %{}, executable_path: script, timeout: 1000)
  end

  test "maps unexpected and invalid port responses", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "fake_port.py")

    File.write!(script, """
    #!/usr/bin/env python3
    import sys, struct, json
    length = sys.stdin.buffer.read(4)
    n = struct.unpack('>I', length)[0]
    sys.stdin.buffer.read(n)
    out = b'not-json'
    sys.stdout.buffer.write(struct.pack('>I', len(out)) + out)
    sys.stdout.buffer.flush()
    """)

    File.chmod!(script, 0o755)

    assert {:error, %Error{kind: :port, message: "invalid JSON from cypher port"}} =
             DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)
  end

  test "maps unexpected object responses and exit status", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "fake_port.py")

    File.write!(script, """
    #!/usr/bin/env python3
    import sys, struct, json
    length = sys.stdin.buffer.read(4)
    n = struct.unpack('>I', length)[0]
    sys.stdin.buffer.read(n)
    out = json.dumps({"wat": 1}).encode()
    sys.stdout.buffer.write(struct.pack('>I', len(out)) + out)
    sys.stdout.buffer.flush()
    """)

    File.chmod!(script, 0o755)

    assert {:error, %Error{kind: :port, message: "unexpected decypher port response"}} =
             DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)

    assert {:error, %Error{kind: :port, message: "unexpected decypher port response"}} =
             DecypherPort.analyze("RETURN 1", %{}, executable_path: script, timeout: 1000)
  end

  test "maps early exit", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "fake_port.sh")

    File.write!(script, """
    #!/usr/bin/env bash
    exit 7
    """)

    File.chmod!(script, 0o755)

    assert {:error, %Error{kind: :port, message: "cypher port exited before responding"}} =
             DecypherPort.parse("MATCH (n) RETURN n", executable_path: script, timeout: 1000)
  end

  test "maps error kinds and missing span/default message", %{tmp_dir: tmp_dir} do
    make = fn name, body ->
      script = Path.join(tmp_dir, name)
      File.write!(script, body)
      File.chmod!(script, 0o755)
      script
    end

    s1 =
      make.("u.py", """
      #!/usr/bin/env python3
      import sys, struct, json
      length = sys.stdin.buffer.read(4); n = struct.unpack('>I', length)[0]; sys.stdin.buffer.read(n)
      out = json.dumps({"ok": False, "error": {"kind":"unsupported","message":"u"}}).encode()
      sys.stdout.buffer.write(struct.pack('>I', len(out)) + out); sys.stdout.buffer.flush()
      """)

    s2 =
      make.("i.py", """
      #!/usr/bin/env python3
      import sys, struct, json
      length = sys.stdin.buffer.read(4); n = struct.unpack('>I', length)[0]; sys.stdin.buffer.read(n)
      out = json.dumps({"ok": False, "error": {"kind":"invalid_utf8","message":"i"}}).encode()
      sys.stdout.buffer.write(struct.pack('>I', len(out)) + out); sys.stdout.buffer.flush()
      """)

    s3 =
      make.("x.py", """
      #!/usr/bin/env python3
      import sys, struct, json
      length = sys.stdin.buffer.read(4); n = struct.unpack('>I', length)[0]; sys.stdin.buffer.read(n)
      out = json.dumps({"ok": False, "error": {"kind":"internal","message":"x"}}).encode()
      sys.stdout.buffer.write(struct.pack('>I', len(out)) + out); sys.stdout.buffer.flush()
      """)

    s4 =
      make.("w.py", """
      #!/usr/bin/env python3
      import sys, struct, json
      length = sys.stdin.buffer.read(4); n = struct.unpack('>I', length)[0]; sys.stdin.buffer.read(n)
      out = json.dumps({"ok": False, "error": {"kind":"weird"}}).encode()
      sys.stdout.buffer.write(struct.pack('>I', len(out)) + out); sys.stdout.buffer.flush()
      """)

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
    script = Path.join(tmp_dir, "fake_port.py")

    File.write!(script, """
    #!/usr/bin/env python3
    import sys, struct, json
    length = sys.stdin.buffer.read(4)
    n = struct.unpack('>I', length)[0]
    sys.stdin.buffer.read(n)
    out = json.dumps([1,2,3]).encode()
    sys.stdout.buffer.write(struct.pack('>I', len(out)) + out)
    sys.stdout.buffer.flush()
    """)

    File.chmod!(script, 0o755)

    assert {:error, %Error{kind: :port, message: "port response was not a JSON object"}} =
             DecypherPort.parse("RETURN 1", executable_path: script, timeout: 1000)
  end
end
