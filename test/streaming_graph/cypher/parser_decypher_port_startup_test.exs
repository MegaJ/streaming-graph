defmodule StreamingGraph.Cypher.Parser.DecypherPortStartupTest do
  # Serial because the test mutates global application config.
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher.Parser.DecypherPort

  @tag :tmp_dir
  test "init/1 builds on demand when the configured executable is missing", %{tmp_dir: tmp_dir} do
    # A configured `executable_path` is an expected location, not a hard
    # requirement: Mix starts the application before test/test_helper.exs can
    # build the port, so a fresh checkout may point at a binary that does not
    # exist yet. init/1 must build on demand instead of failing app startup.
    original_config = Application.get_env(:streaming_graph, DecypherPort, [])

    Application.put_env(
      :streaming_graph,
      DecypherPort,
      Keyword.put(
        original_config,
        :executable_path,
        Path.join(tmp_dir, "missing/cypher_ast_port")
      )
    )

    on_exit(fn ->
      Application.put_env(:streaming_graph, DecypherPort, original_config)
    end)

    assert {:ok, %{executable_path: executable_path, port: port}} = DecypherPort.init([])
    assert is_port(port)
    assert executable_path == Path.expand("tools/cypher_ast_port/target/debug/cypher_ast_port")
    assert File.exists?(executable_path)

    # init/1 was called directly, so this test process owns the port.
    assert :ok = DecypherPort.terminate(:shutdown, %{port: port})
  end
end
