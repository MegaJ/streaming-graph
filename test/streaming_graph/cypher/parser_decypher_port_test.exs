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

  test "parse/2 reuses an explicit long-lived server and keeps the port open" do
    name = :"decypher_port_test_#{System.unique_integer([:positive])}"
    pid = start_supervised!({DecypherPort, name: name})
    port_before = :sys.get_state(pid).port
    assert is_port(port_before)

    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) RETURN n", server: name)
    assert [%{"body" => _body}] = parsed.ast["statements"]

    assert :ok =
             DecypherPort.analyze(
               ~s|RETURN strId(\"x\")|,
               %{functions: [%{name: "strId", min_args: 1, max_args: 1}], strict: true},
               server: name
             )

    assert :sys.get_state(pid).port == port_before
    assert :ok = DecypherPort.stop(pid)
    refute Process.alive?(pid)
  end

  defp wait_until(condition, remaining_attempts \\ 200) do
    cond do
      condition.() ->
        :ok

      remaining_attempts == 0 ->
        flunk("condition was not met in time")

      true ->
        Process.sleep(10)
        wait_until(condition, remaining_attempts - 1)
    end
  end

  test "parse/2 reopens the port after an unexpected OS process exit" do
    name = :"decypher_port_reopen_#{System.unique_integer([:positive])}"
    pid = start_supervised!({DecypherPort, name: name})
    port_before = :sys.get_state(pid).port
    {:os_pid, os_pid} = Port.info(port_before, :os_pid)

    System.cmd("kill", ["-9", Integer.to_string(os_pid)])

    # The server clears state.port once it handles the port's exit_status message.
    wait_until(fn -> :sys.get_state(pid).port == nil end)

    assert {:ok, parsed} = DecypherPort.parse("MATCH (n) RETURN n", server: name)
    assert [%{"body" => _body}] = parsed.ast["statements"]
    assert is_port(:sys.get_state(pid).port)
  end

  test "analyze/3 rejects a catalog function with min_args but no max_args" do
    catalog = %{strict: true, functions: [%{name: "pairwise", min_args: 2}]}

    assert {:error, %Error{kind: :unsupported, message: message}} =
             DecypherPort.analyze("RETURN pairwise(1, 2)", catalog)

    assert message =~ "pairwise"
    assert message =~ "max_args"
  end

  test "analyze/3 enforces min_args and max_args from the catalog" do
    catalog = %{strict: true, functions: [%{name: "between", min_args: 1, max_args: 2}]}

    assert :ok = DecypherPort.analyze("RETURN between(1)", catalog)
    assert :ok = DecypherPort.analyze("RETURN between(1, 2)", catalog)
    assert {:error, %Error{kind: :semantic}} = DecypherPort.analyze("RETURN between()", catalog)

    assert {:error, %Error{kind: :semantic}} =
             DecypherPort.analyze("RETURN between(1, 2, 3)", catalog)
  end

  test "parse/2 returns a port error when configured server is unavailable" do
    assert {:error, %Error{kind: :port, message: "cypher_ast_port server is not running"} = error} =
             DecypherPort.parse("MATCH (n) RETURN n", server: :missing_decypher_port_server)

    assert error.details.server == ":missing_decypher_port_server"

    assert {:error, %Error{kind: :port, message: "cypher_ast_port server is not running"}} =
             DecypherPort.parse("MATCH (n) RETURN n", server: nil)

    assert {:error, %Error{kind: :port, message: "cypher_ast_port server is not running"}} =
             DecypherPort.parse("MATCH (n) RETURN n", server: "invalid_server")
  end

  test "default_server/0 returns module name" do
    assert DecypherPort.default_server() == DecypherPort
  end

  describe "error paths" do
    test "init/1 stops with the cargo build failure" do
      assert {:stop, %Error{kind: :port, message: "cargo build failed for cypher_ast_port"}} =
               DecypherPort.init(manifest_path: "/nope/Cargo.toml")
    end

    test "init/1 stops with a port error when the executable is missing" do
      assert {:stop, %Error{kind: :port, message: "failed to open cypher_ast_port"}} =
               DecypherPort.init(executable_path: "/nope/cypher_ast_port")
    end

    test "start_link/1 returns the normalized error instead of a bad_return_value crash" do
      Process.flag(:trap_exit, true)

      assert {:error, %Error{kind: :port, message: "failed to open cypher_ast_port"}} =
               DecypherPort.start_link(
                 name: :decypher_port_missing_executable,
                 executable_path: "/nope/cypher_ast_port"
               )

      # A failed start_link/1 reports through its return value only: OTP removes the
      # linked process's :EXIT message from the caller's mailbox before returning.
      assert Process.whereis(:decypher_port_missing_executable) == nil
    end

    test "returns timeout error when port does not respond", %{tmp_dir: tmp_dir} do
      script = Path.join(tmp_dir, "sleepy.sh")

      File.write!(script, """
      #!/usr/bin/env sh
      sleep 5
      """)

      File.chmod!(script, 0o755)
      server = start_fake_server!(script)

      assert {:error,
              %Error{kind: :port, message: "timed out waiting for cypher_ast_port response"}} =
               DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 50)
    end
  end

  describe "fake port protocol and error mapping" do
    defp start_fake_server!(script) do
      name = :"fake_decypher_port_#{System.unique_integer([:positive])}"

      start_supervised!(
        Supervisor.child_spec({DecypherPort, name: name, executable_path: script}, id: name)
      )

      name
    end

    # Fake decypher port scripts (POSIX sh). They consume one {packet,4} request and
    # emit one {packet,4} JSON response. No python dependency.
    defp write_script!(tmp_dir, name, body) do
      script = Path.join(tmp_dir, name)
      File.write!(script, body)
      File.chmod!(script, 0o755)
      script
    end

    # Reads and discards the 4-byte length prefix + payload in a loop, then writes a framed response.
    defp framed_response_script(response_body) do
      """
      #!/usr/bin/env sh
      while hdr=$(dd bs=1 count=4 2>/dev/null | od -An -tu1 | tr -s ' ') && [ -n "$hdr" ]; do
        n=$(printf '%s' "$hdr" | awk '{print ($1*16777216)+($2*65536)+($3*256)+$4}')
        if [ -n "$n" ] && [ "$n" -gt 0 ] 2>/dev/null; then dd bs=1 count="$n" >/dev/null 2>&1; fi
        resp='#{response_body}'
        n=$(printf '%s' "$resp" | wc -c | tr -d ' ')
        b1=$(( (n >> 24) & 255 )); b2=$(( (n >> 16) & 255 )); b3=$(( (n >> 8) & 255 )); b4=$(( n & 255 ))
        printf "\\\\$(printf '%03o' "$b1")\\\\$(printf '%03o' "$b2")\\\\$(printf '%03o' "$b3")\\\\$(printf '%03o' "$b4")%s" "$resp"
      done
      """
    end

    test "maps structured port error and success payloads", %{tmp_dir: tmp_dir} do
      script =
        write_script!(tmp_dir, "fake_port.sh", """
        #!/usr/bin/env sh
        while hdr=$(dd bs=1 count=4 2>/dev/null | od -An -tu1 | tr -s ' ') && [ -n "$hdr" ]; do
          n=$(printf '%s' "$hdr" | awk '{print ($1*16777216)+($2*65536)+($3*256)+$4}')
          payload=$(dd bs=1 count="${n:-0}" 2>/dev/null)
          case "$payload" in
            *'"op":"analyze"'*) resp='{"ok":true}' ;;
            *) resp='{"ok":false,"error":{"kind":"semantic","message":"bad","span":{"start":1,"end":2}}}' ;;
          esac
          n=$(printf '%s' "$resp" | wc -c | tr -d ' ')
          b1=$(( (n >> 24) & 255 )); b2=$(( (n >> 16) & 255 )); b3=$(( (n >> 8) & 255 )); b4=$(( n & 255 ))
          printf "\\\\$(printf '%03o' "$b1")\\\\$(printf '%03o' "$b2")\\\\$(printf '%03o' "$b3")\\\\$(printf '%03o' "$b4")%s" "$resp"
        done
        """)

      server = start_fake_server!(script)

      assert {:error, %Error{kind: :semantic, message: "bad", span: %{start: 1, end: 2}}} =
               DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 1000)

      assert :ok = DecypherPort.analyze("RETURN 1", %{}, server: server, timeout: 1000)
    end

    test "maps unexpected and invalid port responses", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "bad_json.sh", framed_response_script("not-json"))
      server = start_fake_server!(script)

      assert {:error, %Error{kind: :port, message: "invalid JSON from cypher port"}} =
               DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 1000)
    end

    test "maps unexpected object responses and exit status", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "wat.sh", framed_response_script(~s({"wat":1})))
      server = start_fake_server!(script)

      assert {:error, %Error{kind: :port, message: "unexpected decypher port response"}} =
               DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 1000)

      assert {:error, %Error{kind: :port, message: "unexpected decypher port response"}} =
               DecypherPort.analyze("RETURN 1", %{}, server: server, timeout: 1000)
    end

    test "reports a port error when the OS process died before the request was handled", %{
      tmp_dir: tmp_dir
    } do
      script = write_script!(tmp_dir, "idle.sh", "#!/usr/bin/env sh\nexec sleep 30\n")
      server = start_fake_server!(script)
      server_pid = Process.whereis(server)
      port = :sys.get_state(server_pid).port
      {:os_pid, os_pid} = Port.info(port, :os_pid)

      # Queue the request behind a suspended server, then kill the OS process so
      # the port closes before the server reads its mailbox. The request is
      # handled first and the :exit_status message only afterwards.
      :ok = :sys.suspend(server_pid)

      request =
        Task.async(fn ->
          DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 1000)
        end)

      wait_until(fn ->
        Process.info(server_pid, :message_queue_len) == {:message_queue_len, 1}
      end)

      System.cmd("kill", ["-9", Integer.to_string(os_pid)])
      wait_until(fn -> Port.info(port) == nil end)
      :ok = :sys.resume(server_pid)

      assert {:error, %Error{kind: :port, message: "cypher port exited before responding"}} =
               Task.await(request)

      assert Process.alive?(server_pid)
    end

    test "maps early exit", %{tmp_dir: tmp_dir} do
      script =
        write_script!(tmp_dir, "exit.sh", """
        #!/usr/bin/env sh
        exit 7
        """)

      server = start_fake_server!(script)

      assert {:error, %Error{kind: :port, message: "cypher port exited before responding"}} =
               DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 1000)
    end

    test "maps a port death signal while a request is in flight", %{tmp_dir: tmp_dir} do
      marker_dir = Path.join(tmp_dir, "markers")
      File.mkdir_p!(marker_dir)
      marker = Path.join(marker_dir, "stdin_closed")
      child_pid_path = Path.join(marker_dir, "child_pid")

      script =
        write_script!(tmp_dir, "close_stdin.sh", """
        #!/usr/bin/env sh
        exec 0<&-
        touch #{marker}
        printf '%s\\n' "$$" > #{child_pid_path}
        exec sleep 30 2>/dev/null
        """)

      # The orphaned child must never outlive the test VM: a surviving process
      # keeps inherited file descriptors (ex_check's tool output pipe) open and
      # delays anything waiting for this VM's output pipes to close (sg-ogc).
      on_exit(fn ->
        if File.exists?(child_pid_path), do: kill_fake_port_child!(child_pid_path)
      end)

      server = start_fake_server!(script)
      server_pid = Process.whereis(server)

      # The child closes its stdin while staying alive, so the next write fails
      # with EPIPE: ERTS closes the port and delivers an exit signal instead of
      # a response or {:exit_status, _} (erlang/otp#12233).
      wait_until(fn -> File.exists?(marker) end)

      assert {:error, %Error{kind: :port, message: "cypher port exited before responding"}} =
               DecypherPort.parse("MATCH (n) RETURN n", server: server, timeout: 1000)

      assert Process.alive?(server_pid)

      kill_fake_port_child!(child_pid_path)
    end

    # Ends the close_stdin.sh child deterministically: the script records its
    # own pid (the sh pid becomes the exec'd sleep's pid), so a TERM reaps it
    # even though ERTS already closed the port and will not reap the child.
    defp kill_fake_port_child!(child_pid_path) do
      child_pid = String.trim(File.read!(child_pid_path))

      System.cmd("kill", [child_pid])

      wait_until(fn ->
        match?({_, 1}, System.cmd("kill", ["-0", child_pid], stderr_to_stdout: true))
      end)

      :ok
    end

    test "clears a dead port on a death signal between requests", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "responsive.sh", framed_response_script(~s({"ok":true})))
      server = start_fake_server!(script)
      server_pid = Process.whereis(server)

      assert :ok = DecypherPort.analyze("RETURN 1", %{}, server: server, timeout: 1000)
      port_before = :sys.get_state(server_pid).port

      # A death signal can also land while no request is in flight. Clearing
      # state.port lets the next request reopen the port.
      send(server_pid, {:EXIT, port_before, :epipe})
      wait_until(fn -> :sys.get_state(server_pid).port == nil end)

      assert :ok = DecypherPort.analyze("RETURN 1", %{}, server: server, timeout: 1000)
      assert :sys.get_state(server_pid).port != port_before

      # A real linked-process exit must never match the port pattern.
      send(server_pid, {:EXIT, self(), :normal})
      assert is_port(:sys.get_state(server_pid).port)
    end

    test "maps error kinds and missing span/default message", %{tmp_dir: tmp_dir} do
      unsupported_error_server =
        write_script!(
          tmp_dir,
          "unsupported_error.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"unsupported","message":"u"}}))
        )
        |> start_fake_server!()

      invalid_utf8_error_server =
        write_script!(
          tmp_dir,
          "invalid_utf8_error.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"invalid_utf8","message":"i"}}))
        )
        |> start_fake_server!()

      internal_error_server =
        write_script!(
          tmp_dir,
          "internal_error.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"internal","message":"x"}}))
        )
        |> start_fake_server!()

      missing_message_server =
        write_script!(
          tmp_dir,
          "missing_message_error.sh",
          framed_response_script(~s({"ok":false,"error":{"kind":"weird"}}))
        )
        |> start_fake_server!()

      assert {:error, %Error{kind: :unsupported, message: "u"}} =
               DecypherPort.parse("RETURN 1", server: unsupported_error_server, timeout: 1000)

      assert {:error, %Error{kind: :invalid_utf8, message: "i"}} =
               DecypherPort.parse("RETURN 1", server: invalid_utf8_error_server, timeout: 1000)

      assert {:error, %Error{kind: :internal, message: "x"}} =
               DecypherPort.parse("RETURN 1", server: internal_error_server, timeout: 1000)

      assert {:error, %Error{kind: :port, message: "cypher port error", span: nil}} =
               DecypherPort.parse("RETURN 1", server: missing_message_server, timeout: 1000)
    end

    test "maps non-object json response", %{tmp_dir: tmp_dir} do
      script = write_script!(tmp_dir, "array.sh", framed_response_script(~s([1,2,3])))
      server = start_fake_server!(script)

      assert {:error, %Error{kind: :port, message: "port response was not a JSON object"}} =
               DecypherPort.parse("RETURN 1", server: server, timeout: 1000)
    end
  end
end
