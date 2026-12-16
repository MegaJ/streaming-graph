defmodule StreamingGraph.Cypher.Parser.OpenCypherPort do
  @moduledoc """
  Cypher parser adapter backed by the `tools/cypher_ast_port_open_cypher` port.

  This adapter contains the parser-specific executable/packet protocol and maps
  port responses to `%StreamingGraph.Cypher.Error{}` values. It returns the
  decoded open-cypher native AST map on success; callers should lower it through
  a normalizer rather than depending on its shape.
  """

  @behaviour StreamingGraph.Cypher.Parser

  alias StreamingGraph.Cypher.Error

  @default_timeout_milliseconds 15_000

  @impl true
  @spec parse(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def parse(query_text, options \\ []) when is_binary(query_text) and is_list(options) do
    with {:ok, executable_path} <- fetch_executable_path(options),
         {:ok, response} <- run_port(executable_path, query_text, options) do
      decode_response(response)
    end
  end

  defp fetch_executable_path(options) do
    case Keyword.fetch(options, :executable_path) do
      {:ok, executable_path} when is_binary(executable_path) and executable_path != "" ->
        if File.exists?(executable_path) do
          {:ok, executable_path}
        else
          {:error,
           Error.new(:port_failure, "open-cypher parser executable was not found", %{
             executable_path: executable_path
           })}
        end

      {:ok, executable_path} ->
        {:error,
         Error.new(
           :port_failure,
           "open-cypher parser executable path must be a non-empty string",
           %{
             executable_path: executable_path
           }
         )}

      :error ->
        {:error,
         Error.new(
           :port_failure,
           "open-cypher parser executable path is required; pass parser_opts: [executable_path: ...]",
           %{}
         )}
    end
  end

  defp run_port(executable_path, query_text, options) do
    timeout_milliseconds =
      Keyword.get(options, :timeout_milliseconds, @default_timeout_milliseconds)

    port =
      Port.open({:spawn_executable, String.to_charlist(executable_path)}, [
        :binary,
        {:packet, 4},
        :exit_status
      ])

    true = Port.command(port, query_text)

    response =
      receive do
        {^port, {:data, payload}} ->
          {:ok, payload}

        {^port, {:exit_status, status}} ->
          {:error,
           Error.new(:port_failure, "open-cypher parser port exited before responding", %{
             exit_status: status
           })}
      after
        timeout_milliseconds ->
          {:error,
           Error.new(:port_failure, "open-cypher parser port timed out", %{
             timeout_milliseconds: timeout_milliseconds
           })}
      end

    safe_close_port(port)
    response
  end

  defp safe_close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  rescue
    ArgumentError -> :ok
  end

  defp decode_response(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, %{"ok" => true, "ast" => ast}} when is_map(ast) ->
        {:ok, ast}

      {:ok, %{"ok" => false, "error" => %{"kind" => kind, "message" => message} = error}} ->
        {:error,
         Error.new(map_error_kind(kind), message, %{parser: :open_cypher, span: error["span"]})}

      {:ok, other} ->
        {:error,
         Error.new(:port_failure, "open-cypher parser returned an unexpected response", %{
           response: other
         })}

      {:error, decode_error} ->
        {:error,
         Error.new(:port_failure, "open-cypher parser returned invalid JSON", %{
           decode_error: Exception.message(decode_error)
         })}
    end
  end

  defp map_error_kind("syntax"), do: :syntax
  defp map_error_kind("invalid_utf8"), do: :invalid_utf8
  defp map_error_kind(_kind), do: :port_failure
end
