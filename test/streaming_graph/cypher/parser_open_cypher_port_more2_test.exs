defmodule StreamingGraph.Cypher.Parser.OpenCypherPortMore2Test do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parser.OpenCypherPort

  @moduletag :tmp_dir

  test "returns port_failure when ok true but ast missing", %{tmp_dir: tmp_dir} do
    executable = fake_port!(tmp_dir, "missing_ast.py", %{"ok" => true})

    assert {:error, %Error{reason: :port_failure}} =
             OpenCypherPort.parse("x", executable_path: executable)
  end

  test "returns port_failure when error shape missing kind/message", %{tmp_dir: tmp_dir} do
    executable =
      fake_port!(tmp_dir, "bad_error.py", %{"ok" => false, "error" => %{"message" => "x"}})

    assert {:error, %Error{reason: :port_failure}} =
             OpenCypherPort.parse("x", executable_path: executable)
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
