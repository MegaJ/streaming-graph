defmodule StreamingGraph.Cypher.Parser.OpenCypherPortTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.OpenCypherPort

  @moduletag :tmp_dir

  test "maps syntax error responses from the port", %{tmp_dir: tmp_dir} do
    executable =
      fake_port!(tmp_dir, "syntax_error.py", %{
        "ok" => false,
        "error" => %{
          "kind" => "syntax",
          "message" => "bad",
          "span" => %{"start" => 0, "end" => 1}
        }
      })

    assert {:error,
            %Error{
              reason: :syntax,
              message: "bad",
              details: %{span: %{"start" => 0, "end" => 1}}
            }} = OpenCypherPort.parse("BAD", executable_path: executable)
  end

  test "maps invalid_utf8 error responses from the port", %{tmp_dir: tmp_dir} do
    executable =
      fake_port!(tmp_dir, "utf8_error.py", %{
        "ok" => false,
        "error" => %{"kind" => "invalid_utf8", "message" => "utf8"}
      })

    assert {:error, %Error{reason: :invalid_utf8}} =
             OpenCypherPort.parse("x", executable_path: executable)
  end

  test "returns port_failure on invalid json", %{tmp_dir: tmp_dir} do
    executable = fake_port_raw!(tmp_dir, "bad_json.py", "not json")

    assert {:error, %Error{reason: :port_failure}} =
             OpenCypherPort.parse("x", executable_path: executable)
  end

  test "returns port_failure on unexpected response shape", %{tmp_dir: tmp_dir} do
    executable = fake_port!(tmp_dir, "weird.py", %{"ok" => true, "wat" => 1})

    assert {:error, %Error{reason: :port_failure}} =
             OpenCypherPort.parse("x", executable_path: executable)
  end

  test "returns port_failure when executable exits before response", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "exit.sh")
    File.write!(script, "#!/bin/sh\nexit 7\n")
    File.chmod!(script, 0o755)

    assert {:error, %Error{reason: :port_failure, details: %{exit_status: 7}}} =
             OpenCypherPort.parse("x", executable_path: script)
  end

  test "returns port_failure on timeout", %{tmp_dir: tmp_dir} do
    script = Path.join(tmp_dir, "sleep.sh")
    File.write!(script, "#!/bin/sh\nsleep 2\n")
    File.chmod!(script, 0o755)

    assert {:error, %Error{reason: :port_failure, message: "open-cypher parser port timed out"}} =
             OpenCypherPort.parse("x", executable_path: script, timeout_milliseconds: 10)
  end

  defp fake_port!(tmp_dir, name, response_map) do
    fake_port_raw!(tmp_dir, name, Jason.encode!(response_map))
  end

  defp fake_port_raw!(tmp_dir, name, payload_string) do
    path = Path.join(tmp_dir, name)

    File.write!(path, """
    import sys, struct
    length = struct.unpack('>I', sys.stdin.buffer.read(4))[0]
    sys.stdin.buffer.read(length)
    payload = #{inspect(payload_string)}.encode('utf-8')
    sys.stdout.buffer.write(struct.pack('>I', len(payload)) + payload)
    sys.stdout.buffer.flush()
    """)

    script = Path.join(tmp_dir, Path.rootname(name) <> ".sh")
    File.write!(script, "#!/bin/sh\nexec python3 #{path}\n")
    File.chmod!(script, 0o755)
    script
  end
end
