defmodule StreamingGraph.Cypher.Parser.DecypherPort do
  @moduledoc """
  Cypher parser adapter backed by the local decypher Rust port.

  The port communicates over stdin/stdout using 4-byte big-endian packet framing.
  """

  @behaviour StreamingGraph.Cypher.Parser

  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Parsed

  @default_manifest "tools/cypher_ast_port/Cargo.toml"
  @default_timeout 15_000

  @type options :: keyword()

  @doc """
  Parses Cypher text via the decypher port.

  ## Examples

      iex> {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse("MATCH (n) RETURN n")
      iex> is_map(parsed.ast)
      true

  """
  @impl true
  @spec parse(String.t(), options()) :: {:ok, Parsed.t()} | {:error, Error.t()}
  def parse(query_text, options \\ []) when is_binary(query_text) and is_list(options) do
    with {:ok, executable_path} <- executable_path(options),
         {:ok, response} <- request(executable_path, %{op: "parse", query: query_text}, options) do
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
  @impl true
  @spec analyze(String.t(), map(), options()) :: :ok | {:error, Error.t()}
  def analyze(query_text, catalog, options \\ [])
      when is_binary(query_text) and is_map(catalog) and is_list(options) do
    with {:ok, executable_path} <- executable_path(options),
         {:ok, response} <-
           request(
             executable_path,
             %{op: "analyze", query: query_text, catalog: catalog},
             options
           ) do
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

  @spec executable_path(options()) :: {:ok, String.t()} | {:error, Error.t()}
  defp executable_path(options) do
    case Keyword.get(options, :executable_path) do
      path when is_binary(path) ->
        {:ok, path}

      _ ->
        manifest_path =
          options
          |> Keyword.get(:manifest_path, @default_manifest)
          |> Path.expand()

        project_directory = Path.dirname(manifest_path)

        case System.cmd(
               "cargo",
               ["build", "--manifest-path", manifest_path],
               cd: project_directory,
               stderr_to_stdout: true
             ) do
          {_output, 0} ->
            {:ok, Path.join([project_directory, "target", "debug", "cypher_ast_port"])}

          {output, status} ->
            {:error,
             Error.new(:port, "cargo build failed for cypher_ast_port", nil, %{
               status: status,
               output: output
             })}
        end
    end
  end

  @spec request(String.t(), map(), options()) :: {:ok, map()} | {:error, Error.t()}
  defp request(executable_path, payload, options) do
    timeout = Keyword.get(options, :timeout, @default_timeout)

    try do
      port =
        Port.open({:spawn_executable, String.to_charlist(executable_path)}, [
          :binary,
          {:packet, 4},
          :exit_status
        ])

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
        case Jason.decode(response_payload) do
          {:ok, response} when is_map(response) ->
            {:ok, response}

          {:ok, other} ->
            {:error,
             Error.new(:port, "port response was not a JSON object", nil, %{response: other})}

          {:error, reason} ->
            {:error,
             Error.new(:port, "invalid JSON from cypher port", nil, %{reason: inspect(reason)})}
        end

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

  @spec safe_close_port(port()) :: :ok
  defp safe_close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end

    :ok
  catch
    _, _ -> :ok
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
end
