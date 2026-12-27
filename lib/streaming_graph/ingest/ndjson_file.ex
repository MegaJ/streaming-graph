# NDJSON file ingest strategy (docs/ARCHITECTURE.md section 11.1). It owns the
# file/line concerns — opening, line numbers, blank lines, JSON decoding — and
# yields tagged items consumed by StreamingGraph.Ingest.

defmodule StreamingGraph.Ingest.NDJSONFile do
  @moduledoc """
  Ingest source strategy for a newline-delimited JSON file.

  `stream/1` reads the file and yields tagged items:
  `{:record, "line N", decoded_map}`, `{:malformed, "line N", reason}`, or
  `{:skip, "line N"}` for blank lines. Decoding uses `Jason`; file access is
  read-only and line-oriented so large files do not need to fit in memory.
  """

  @behaviour StreamingGraph.Ingest.Source

  @enforce_keys [:path]
  defstruct [:path]

  @typedoc "A newline-delimited JSON file source."
  @type t :: %__MODULE__{path: String.t()}

  # The caller supplies the file path by design (section 11.1); only this
  # strategy opens it, and no path-derived value is ever passed to a shell.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Streams one NDJSON file as tagged ingest items."
  @impl StreamingGraph.Ingest.Source
  @spec stream(t()) :: {:ok, Enumerable.t(StreamingGraph.Ingest.Source.item())} | {:error, term()}
  def stream(%__MODULE__{path: path}) when is_binary(path) do
    case File.open(path, [:read, :utf8]) do
      {:ok, device} -> {:ok, line_stream(device)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Builds a lazy line stream with 1-based origins.
  @spec line_stream(File.io_device()) :: Enumerable.t(StreamingGraph.Ingest.Source.item())
  defp line_stream(device) do
    Stream.resource(
      fn -> {device, 1} end,
      &next_line/1,
      fn {device, _line_number} -> File.close(device) end
    )
  end

  # Reads one line and tags it with its 1-based line origin.
  @spec next_line({File.io_device(), pos_integer()}) ::
          {[StreamingGraph.Ingest.Source.item()], {File.io_device(), pos_integer()}}
          | {:halt, {File.io_device(), pos_integer()}}
  defp next_line({device, line_number}) do
    case IO.read(device, :line) do
      :eof -> {:halt, {device, line_number}}
      {:error, reason} -> raise "NDJSON ingest read failed: #{inspect(reason)}"
      line -> {[decode_line(line, line_number)], {device, line_number + 1}}
    end
  end

  # Decodes one JSON line; blank lines are skipped.
  @spec decode_line(iodata(), pos_integer()) :: StreamingGraph.Ingest.Source.item()
  defp decode_line(line, line_number) do
    origin = "line #{line_number}"

    if String.trim(line) == "" do
      {:skip, origin}
    else
      case Jason.decode(line) do
        {:ok, record} -> {:record, origin, record}
        {:error, reason} -> {:malformed, origin, inspect(reason)}
      end
    end
  end
end
