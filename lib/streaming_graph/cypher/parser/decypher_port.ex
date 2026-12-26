defmodule StreamingGraph.Cypher.Parser.DecypherPort do
  @moduledoc """
  Cypher parser adapter backed by the local decypher Rust port.

  The port communicates over stdin/stdout using 4-byte big-endian packet framing
  and runs as a long-lived `GenServer` owning a persistent OS process.

  ## Building the port executable

  The Rust executable (`tools/cypher_ast_port/target/debug/cypher_ast_port`) is
  built on demand with `cargo build` during `init/1`, before the port is opened.
  A configured `executable_path` (application config, as in
  `config/test.exs` and `test/test_helper.exs`) names the expected location; in
  a fresh checkout or git worktree that binary does not exist yet, so the build
  runs synchronously during application startup. This matters because
  `mix test` starts the application before it requires `test/test_helper.exs`,
  so the helper's own build fires too late to save a missing binary — the port
  module itself must be able to build before the app finishes starting.
  `test/test_helper.exs` keeps an equivalent pre-build as a fallback for
  environments where the application is started outside this module.

  ## Example AST shape

  For `MATCH (n) RETURN n`, `parsed.ast` is the full string-keyed decypher JSON AST:

      %{
        "span" => %{"end" => 18, "start" => 0},
        "statements" => [
          %{
            "body" => %{
              "SingleQuery" => %{
                "kind" => %{
                  "SinglePart" => %{
                    "body" => %{
                      "Return" => %{
                        "distinct" => false,
                        "group_by" => nil,
                        "items" => [
                          %{
                            "alias" => nil,
                            "expression" => %{
                              "Variable" => %{
                                "name" => %{
                                  "name" => "n",
                                  "span" => %{"end" => 18, "start" => 17}
                                }
                              }
                            },
                            "expression_span" => %{"end" => 18, "start" => 17},
                            "expression_text" => "n"
                          }
                        ],
                        "limit" => nil,
                        "order" => nil,
                        "skip" => nil,
                        "span" => %{"end" => 18, "start" => 10},
                        "star" => false
                      }
                    },
                    "clauses" => [
                      %{
                        "Reading" => %{
                          "Match" => %{
                            "hints" => [],
                            "mode" => nil,
                            "optional" => false,
                            "pattern" => %{
                              "parts" => [
                                %{
                                  "anonymous" => %{
                                    "element" => %{
                                      "Path" => %{
                                        "chains" => [],
                                        "start" => %{
                                          "labels" => [],
                                          "properties" => nil,
                                          "span" => %{"end" => 9, "start" => 6},
                                          "variable" => %{
                                            "name" => %{
                                              "name" => "n",
                                              "span" => %{"end" => 8, "start" => 7}
                                            }
                                          },
                                          "where_clause" => nil
                                        }
                                      }
                                    }
                                  },
                                  "selector" => nil,
                                  "span" => %{"end" => 9, "start" => 6},
                                  "variable" => nil
                                }
                              ],
                              "span" => %{"end" => 9, "start" => 6}
                            },
                            "search" => nil,
                            "span" => %{"end" => 9, "start" => 0},
                            "where_clause" => nil
                          }
                        }
                      }
                    ]
                  }
                },
                "use_clause" => nil
              }
            },
            "options" => []
          }
        ]
      }
  """

  @behaviour StreamingGraph.Cypher.Parser

  use GenServer

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parsed

  require Logger

  @default_manifest "tools/cypher_ast_port/Cargo.toml"
  @default_timeout 15_000
  @executable_name "cypher_ast_port"
  @default_server __MODULE__

  @type options :: keyword()

  @doc """
  Parses Cypher text via the decypher port.

  ## Examples

      iex> {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse("MATCH (n) RETURN n")
      iex> is_map(parsed.ast)
      true

  """
  @impl StreamingGraph.Cypher.Parser
  @spec parse(String.t(), options()) :: {:ok, Parsed.t()} | {:error, Error.t()}
  def parse(query_text, options \\ []) when is_binary(query_text) and is_list(options) do
    with {:ok, response} <- request(%{op: "parse", query: query_text}, options) do
      case response do
        %{"ok" => true, "ast" => ast} when is_map(ast) ->
          {:ok, %Parsed{text: query_text, ast: ast, parser: __MODULE__}}

        %{"ok" => false, "error" => error} ->
          {:error, error_from_port(error)}

        other ->
          {:error,
           Error.new(:port, "unexpected decypher port response", details: %{response: other})}
      end
    end
  end

  @doc """
  Performs semantic analysis via the decypher port.

  ## Examples

      iex> catalog = %{functions: [%{name: "strId", min_args: 1, max_args: 1}], strict: true}
      iex> StreamingGraph.Cypher.Parser.DecypherPort.analyze(~s|RETURN strId("x")|, catalog)
      :ok

  """
  @impl StreamingGraph.Cypher.Parser
  @spec analyze(String.t(), map(), options()) :: :ok | {:error, Error.t()}
  def analyze(query_text, catalog, options \\ [])
      when is_binary(query_text) and is_map(catalog) and is_list(options) do
    with {:ok, response} <-
           request(%{op: "analyze", query: query_text, catalog: catalog}, options) do
      case response do
        %{"ok" => true} ->
          :ok

        %{"ok" => false, "error" => error} ->
          {:error, error_from_port(error)}

        other ->
          {:error,
           Error.new(:port, "unexpected decypher port response", details: %{response: other})}
      end
    end
  end

  @doc """
  Starts a long-lived decypher port process for reuse across requests.

  Pass the returned server as `server: server` in `parse/2` or `analyze/3`.
  """
  @spec start_link(options()) :: GenServer.on_start()
  def start_link(options \\ []) when is_list(options) do
    name = Keyword.get(options, :name, @default_server)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  @doc "Returns the default named server used by parse/analyze when configured."
  @spec default_server() :: atom()
  def default_server, do: @default_server

  @doc "Stops a long-lived decypher port process."
  @spec stop(GenServer.server()) :: :ok
  def stop(server), do: GenServer.stop(server)

  # Fail fast: resolve the executable and open the port during init so a bad
  # config/binary breaks application startup instead of failing later at query time.
  @impl GenServer
  def init(options) do
    with {:ok, executable_path} <- executable_path(options),
         {:ok, port} <- open_port_safe(executable_path) do
      {:ok, %{executable_path: executable_path, port: port, options: options}}
    else
      {:error, %Error{} = error} -> {:stop, error}
    end
  end

  @impl GenServer
  def handle_call({:request, payload, options}, _from, state) do
    timeout =
      Keyword.get(options, :timeout, Keyword.get(state.options, :timeout, @default_timeout))

    case ensure_port(state) do
      {:ok, state} ->
        {reply, state} = request_on_port(state, payload, timeout)
        {:reply, reply, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("cypher_ast_port exited status=#{status}")
    {:noreply, %{state | port: nil}}
  end

  def handle_info({port, {:data, _data}}, %{port: port} = state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %{port: port}) when is_port(port) do
    safe_close_port(port)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # Precedence: executable_path option > manifest_path option > configured
  # executable_path > configured manifest_path/default build. Explicit options win
  # so tests/diagnostics can target a specific binary or manifest.
  @spec executable_path(options()) :: {:ok, String.t()} | {:error, Error.t()}
  defp executable_path(options) do
    executable_path = Keyword.get(options, :executable_path)
    manifest_path = Keyword.get(options, :manifest_path)

    cond do
      is_binary(executable_path) ->
        {:ok, executable_path}

      is_binary(manifest_path) ->
        build_executable(options)

      true ->
        configured_executable_path_or_build(options)
    end
  end

  # A configured `executable_path` (application config) is an expected location,
  # not a hard requirement: Mix starts the application — and therefore init/1 —
  # before test/test_helper.exs can build the port, so a fresh checkout or git
  # worktree may point at a `target/debug` binary that does not exist yet. When
  # the configured binary is missing, run the same on-demand `cargo build` used
  # when nothing is configured instead of failing application startup with
  # :enoent. Explicit `executable_path` options above stay fail-fast.
  defp configured_executable_path_or_build(options) do
    case config(:executable_path) do
      path when is_binary(path) ->
        if File.exists?(path) do
          {:ok, path}
        else
          build_executable(options)
        end

      _ ->
        build_executable(options)
    end
  end

  @spec build_executable(options()) :: {:ok, String.t()} | {:error, Error.t()}
  defp build_executable(options) do
    manifest_path =
      (Keyword.get(options, :manifest_path) || config(:manifest_path) || @default_manifest)
      |> Path.expand()

    project_directory = Path.dirname(manifest_path)

    with :ok <- cargo_build(manifest_path, project_directory) do
      {:ok, Path.join([project_directory, "target", "debug", @executable_name])}
    end
  end

  @spec cargo_build(String.t(), String.t()) :: :ok | {:error, Error.t()}
  defp cargo_build(manifest_path, project_directory) do
    arguments = ["build", "--manifest-path", manifest_path]

    case System.cmd("cargo", arguments, cd: project_directory, stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, status} ->
        message = "cargo build failed for #{@executable_name}"

        {:error, Error.new(:port, message, details: %{status: status, output: output})}
    end
  end

  # Requests always go through a long-lived DecypherPort GenServer so the decypher
  # OS process stays warm across queries.
  @spec request(map(), options()) :: {:ok, map()} | {:error, Error.t()}
  defp request(payload, options) do
    server = server_option(options)
    timeout = Keyword.get(options, :timeout, @default_timeout)

    if server_available?(server) do
      GenServer.call(server, {:request, payload, options}, timeout + 100)
    else
      {:error,
       Error.new(:port, "cypher_ast_port server is not running",
         details: %{server: inspect(server)}
       )}
    end
  end

  defp server_option(options) do
    case Keyword.fetch(options, :server) do
      {:ok, server} -> server
      :error -> config(:name, @default_server)
    end
  end

  # The server is started by the application/supervisor and addressed by pid or
  # registered name. A missing server is an error (fail fast) rather than a silent
  # fallback to per-request port spawning.
  defp server_available?(server) when is_pid(server), do: Process.alive?(server)

  defp server_available?(server) when is_atom(server) and not is_nil(server),
    do: not is_nil(Process.whereis(server))

  defp server_available?(_server), do: false

  # The long-lived server keeps one OS process. If it exits, we reopen on the next
  # request (the server itself stays alive so callers keep a stable address).
  defp ensure_port(%{port: port} = state) when is_port(port), do: {:ok, state}

  defp ensure_port(state) do
    with {:ok, port} <- open_port_safe(state.executable_path) do
      {:ok, %{state | port: port}}
    end
  end

  defp request_on_port(state, payload, timeout) do
    port = state.port

    if port_command(port, Jason.encode!(payload)) do
      await_port_response(state, port, timeout)
    else
      Logger.warning(
        "cypher_ast_port command failed because the port is closed; will reopen on next request " <>
          "(executable_path=#{inspect(state.executable_path)})"
      )

      {{:error, Error.new(:port, "cypher port exited before responding")}, %{state | port: nil}}
    end
  end

  # Port.command/2 raises ArgumentError when the OS process already exited and the
  # port closed, which can happen before this server handles the :exit_status
  # message. Report that as a normal port failure instead of crashing the server.
  defp port_command(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> false
  end

  defp await_port_response(state, port, timeout) do
    receive do
      {^port, {:data, response_payload}} ->
        {decode_response(response_payload), state}

      {^port, {:exit_status, status}} ->
        Logger.warning(
          "cypher_ast_port exited before responding status=#{status}; will reopen on next request " <>
            "(executable_path=#{inspect(state.executable_path)})"
        )

        {{:error,
          Error.new(:port, "cypher port exited before responding", details: %{status: status})},
         %{state | port: nil}}
    after
      timeout ->
        safe_close_port(port)

        {{:error,
          Error.new(:port, "timed out waiting for cypher_ast_port response",
            details: %{
              timeout: timeout
            }
          )}, %{state | port: nil}}
    end
  end

  defp decode_response(response_payload) do
    case Jason.decode(response_payload) do
      {:ok, response} when is_map(response) ->
        {:ok, response}

      {:ok, other} ->
        {:error,
         Error.new(:port, "port response was not a JSON object", details: %{response: other})}

      {:error, reason} ->
        {:error,
         Error.new(:port, "invalid JSON from cypher port", details: %{reason: inspect(reason)})}
    end
  end

  defp open_port(executable_path) do
    Port.open({:spawn_executable, String.to_charlist(executable_path)}, [
      :binary,
      {:packet, 4},
      :exit_status
    ])
  end

  defp open_port_safe(executable_path) do
    {:ok, open_port(executable_path)}
  rescue
    error in ErlangError ->
      {:error,
       Error.new(:port, "failed to open cypher_ast_port",
         details: %{
           reason: Exception.message(error),
           executable_path: executable_path
         }
       )}
  end

  @spec safe_close_port(port()) :: :ok
  defp safe_close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end

    :ok
  catch
    kind, reason ->
      Logger.warning("failed to close cypher_ast_port: #{inspect({kind, reason})}")
      :ok
  end

  @spec error_from_port(map()) :: Error.t()
  defp error_from_port(error) when is_map(error) do
    kind = port_error_kind(Map.get(error, "kind"))
    span = port_error_span(Map.get(error, "span"))

    Error.new(kind, Map.get(error, "message", "cypher port error"),
      span: span,
      details: %{raw: error}
    )
  end

  # Maps string error kinds from the port into normalized atoms.
  defp port_error_kind(kind) do
    case kind do
      "syntax" -> :syntax
      "semantic" -> :semantic
      "unsupported" -> :unsupported
      "invalid_utf8" -> :invalid_utf8
      "internal" -> :internal
      _ -> :port
    end
  end

  # Extracts a byte span map when present and well-formed.
  defp port_error_span(%{"start" => start_offset, "end" => end_offset})
       when is_integer(start_offset) and is_integer(end_offset) do
    %{start: start_offset, end: end_offset}
  end

  defp port_error_span(_span), do: nil

  defp config(key) do
    config(key, nil)
  end

  defp config(key, default) do
    Application.get_env(:streaming_graph, __MODULE__, []) |> Keyword.get(key, default)
  end
end
