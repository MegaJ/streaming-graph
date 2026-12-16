defmodule StreamingGraph.Cypher.Parser.OpenCypherPortMoreTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.OpenCypherPort

  @moduletag :tmp_dir

  test "maps unknown parser error kind to port_failure", %{tmp_dir: tmp_dir} do
    executable =
      fake_port!(tmp_dir, "unknown.py", %{
        "ok" => false,
        "error" => %{"kind" => "wat", "message" => "nope"}
      })

    assert {:error, %Error{reason: :port_failure, message: "nope"}} =
             OpenCypherPort.parse("x", executable_path: executable)
  end

  test "returns port_failure when executable path is empty string" do
    assert {:error, %Error{reason: :port_failure}} =
             OpenCypherPort.parse("x", executable_path: "")
  end

  defp fake_port!(tmp_dir, name, response_map) do
    path = Path.join(tmp_dir, name)

    File.write!(path, """
    import sys, struct
    length = struct.unpack('>I', sys.stdin.buffer.read(4))[0]
    sys.stdin.buffer.read(length)
    payload = #{inspect(Jason.encode!(response_map))}.encode('utf-8')
    sys.stdout.buffer.write(struct.pack('>I', len(payload)) + payload)
    sys.stdout.buffer.flush()
    """)

    script = Path.join(tmp_dir, Path.rootname(name) <> ".sh")
    File.write!(script, "#!/bin/sh\nexec python3 #{path}\n")
    File.chmod!(script, 0o755)
    script
  end
end
