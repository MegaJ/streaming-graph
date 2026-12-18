defmodule StreamingGraph.Cypher.Parser.DecypherPort do
  @moduledoc """
  Cypher parser adapter backed by the local decypher Rust port.

  The port communicates over stdin/stdout using 4-byte big-endian packet framing.

  The adapter can either run one request per OS process (default) or reuse a
  long-lived port process owned by this module when `:server` is provided.

  ## Example AST shape

  For `MATCH (n) RETURN n`, the port returns a string-keyed decypher AST like:

      %{
        "statements" => [
          %{
            "body" => %{
              "SingleQuery" => %{
                "kind" => %{
                  "SinglePart" => %{
                    "clauses" => [
                      %{
                        "Reading" => %{
                          "Match" => %{
                            "pattern" => %{
                              "parts" => [
                                %{
                                  "anonymous" => %{
                                    "element" => %{
                                      "Path" => %{
                                        "start" => %{
                                          "variable" => %{"name" => %{"name" => "n"}},
                                          "labels" => [],
                                          "properties" => nil
                                        },
                                        "chains" => []
                                      }
                                    }
                                  }
                                }
                              ]
                            },
                            "where_clause" => nil
                          }
                        }
                      }
                    ],
                    "body" => %{
                      "Return" => %{
                        "distinct" => false,
                        "items" => [
                          %{
                            "alias" => nil,
                            "expression" => %{"Variable" => %{"name" => %{"name" => "n"}}}
                          }
                        ]
                      }
                    }
                  }
                }
              }
            }
          }
        ]
      }

  (Spans and other metadata omitted above; the real AST includes them.)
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
          {:error, Error.new(:port, "unexpected decypher port response", nil, %{response: other})}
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
          {:error, Error.new(:port, "unexpected decypher port response", nil, %{response: other})}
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

  @impl GenServer
  def init(options) do
    with {:ok, executable_path} <- executable_path(options) do
      {:ok, %{executable_path: executable_path, port: nil, options: options}}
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

  @spec executable_path(options()) :: {:ok, String.t()} | {:error, Error.t()}
  defp executable_path(options) do
    cond do
      is_binary(Keyword.get(options, :executable_path)) ->
        {:ok, Keyword.get(options, :executable_path)}

      is_binary(Keyword.get(options, :manifest_path)) ->
        build_executable(options)

      is_binary(config(:executable_path)) ->
        {:ok, config(:executable_path)}

      is_binary(config(:manifest_path)) ->
        build_executable(Keyword.put_new(options, :manifest_path, config(:manifest_path)))

      true ->
        build_executable(options)
    end
  end

  @spec build_executable(options()) :: {:ok, String.t()} | {:error, Error.t()}
  defp build_executable(options) do
    manifest_path =
      options
      |> Keyword.get(:manifest_path, @default_manifest)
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

        {:error, Error.new(:port, message, nil, %{status: status, output: output})}
    end
  end

  @spec request(map(), options()) :: {:ok, map()} | {:error, Error.t()}
  defp request(payload, options) do
    if explicit_executable?(options) do
      request_once_from_options(payload, options)
    else
      request_via_server_or_once(payload, options)
    end
  end

  defp explicit_executable?(options) do
    Keyword.has_key?(options, :executable_path) or Keyword.has_key?(options, :manifest_path)
  end

  defp request_via_server_or_once(payload, options) do
    server = server_option(options)
    timeout = Keyword.get(options, :timeout, @default_timeout)

    if server && server_available?(server) do
      GenServer.call(server, {:request, payload, options}, timeout + 100)
    else
      request_once_from_options(payload, options)
    end
  end

  defp request_once_from_options(payload, options) do
    with {:ok, executable_path} <- executable_path(options) do
      request_once(executable_path, payload, options)
    end
  end

  defp server_option(options) do
    case Keyword.fetch(options, :server) do
      {:ok, server} -> server
      :error -> config(:server, @default_server)
    end
  end

  defp server_available?(server) when is_pid(server), do: Process.alive?(server)
  defp server_available?(server) when is_atom(server), do: not is_nil(Process.whereis(server))

  defp server_available?({name, node}) when is_atom(name) and is_atom(node),
    do: node == Node.self() and not is_nil(Process.whereis(name))

  defp server_available?({:global, _name}), do: true
  defp server_available?({:via, _mod, _name}), do: true
  defp server_available?(_server), do: false

  @spec request_once(String.t(), map(), options()) :: {:ok, map()} | {:error, Error.t()}
  defp request_once(executable_path, payload, options) do
    timeout = Keyword.get(options, :timeout, @default_timeout)

    try do
      port = open_port(executable_path)
      request_with_port(port, payload, timeout)
    rescue
      error in ErlangError ->
        {:error,
         Error.new(:port, "failed to open cypher_ast_port", nil, %{
           reason: Exception.message(error),
           executable_path: executable_path
         })}
    end
  end

  defp request_with_port(port, payload, timeout) do
    true = Port.command(port, Jason.encode!(payload))

    receive do
      {^port, {:data, response_payload}} ->
        decode_response(response_payload)

      {^port, {:exit_status, status}} ->
        {:error, Error.new(:port, "cypher port exited before responding", nil, %{status: status})}
    after
      timeout ->
        {:error,
         Error.new(:port, "timed out waiting for cypher_ast_port response", nil, %{
           timeout: timeout
         })}
    end
  after
    safe_close_port(port)
  end

  defp ensure_port(%{port: port} = state) when is_port(port), do: {:ok, state}

  defp ensure_port(state) do
    {:ok, %{state | port: open_port(state.executable_path)}}
  rescue
    error in ErlangError ->
      {:error,
       Error.new(:port, "failed to open cypher_ast_port", nil, %{
         reason: Exception.message(error),
         executable_path: state.executable_path
       })}
  end

  defp request_on_port(state, payload, timeout) do
    port = state.port
    true = Port.command(port, Jason.encode!(payload))

    receive do
      {^port, {:data, response_payload}} ->
        {decode_response(response_payload), state}

      {^port, {:exit_status, status}} ->
        {{:error,
          Error.new(:port, "cypher port exited before responding", nil, %{status: status})},
         %{state | port: nil}}
    after
      timeout ->
        safe_close_port(port)

        {{:error,
          Error.new(:port, "timed out waiting for cypher_ast_port response", nil, %{
            timeout: timeout
          })}, %{state | port: nil}}
    end
  end

  defp decode_response(response_payload) do
    case Jason.decode(response_payload) do
      {:ok, response} when is_map(response) ->
        {:ok, response}

      {:ok, other} ->
        {:error, Error.new(:port, "port response was not a JSON object", nil, %{response: other})}

      {:error, reason} ->
        {:error,
         Error.new(:port, "invalid JSON from cypher port", nil, %{reason: inspect(reason)})}
    end
  end

  defp open_port(executable_path) do
    Port.open({:spawn_executable, String.to_charlist(executable_path)}, [
      :binary,
      {:packet, 4},
      :exit_status
    ])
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
    Error.new(kind, Map.get(error, "message", "cypher port error"), span, %{raw: error})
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
