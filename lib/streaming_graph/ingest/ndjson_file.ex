# NDJSON file ingest strategy (docs/ARCHITECTURE.md section 11.1). It owns the
# file/line concerns — opening, line numbers, blank lines, JSON decoding — and
# yields tagged items consumed by StreamingGraph.Ingest.

defmodule StreamingGraph.Ingest.NDJSONFile do
  @moduledoc """
  Ingest source strategy for a newline-delimited JSON file.

  `stream/1` reads the file and yields tagged items:
  `{:record, "line N", decoded_map}`, `{:malformed, "line N", reason}`, or
  `{:skip, "line N"}` for blank lines. Decoding uses `Jason`; file access is
  read-only, raw, and chunked (64 KiB per read) so large files do not need to
  fit in memory and do not pay one file-server round trip per line. Each chunk
  is split on newlines with the trailing partial line carried into the next
  read; a final line without a trailing newline is still yielded.
  """

  @behaviour StreamingGraph.Ingest.Source

  @chunk_size 64 * 1024

  @enforce_keys [:path]
  defstruct [:path]

  @typedoc "A newline-delimited JSON file source."
  @type t :: %__MODULE__{path: String.t()}

  # The caller supplies the file path by design (section 11.1); only this
  # strategy opens it, and no path-derived value is ever passed to a shell.
  @doc "Streams one NDJSON file as tagged ingest items."
  @impl StreamingGraph.Ingest.Source
  @spec stream(t()) :: {:ok, Enumerable.t(StreamingGraph.Ingest.Source.item())} | {:error, term()}
  # sobelow_skip ["Traversal.FileModule"]
  def stream(%__MODULE__{path: path}) when is_binary(path) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, device} -> {:ok, item_stream(device)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Builds a lazy stream of tagged items with 1-based line origins. The state
  # holds the open device, the unterminated tail of the previous chunk, and the
  # next line number.
  @spec item_stream(File.io_device()) :: Enumerable.t(StreamingGraph.Ingest.Source.item())
  defp item_stream(device) do
    Stream.resource(
      fn -> {device, "", 1} end,
      &next_items/1,
      fn {device, _buffer, _line_number} -> File.close(device) end
    )
  end

  # Reads one chunk and emits every complete line it completes, carrying any
  # trailing partial line to the next read. At EOF, a non-empty tail is the
  # last line (file without a trailing newline).
  @spec next_items({File.io_device(), binary(), pos_integer()}) ::
          {[StreamingGraph.Ingest.Source.item()], {File.io_device(), binary(), pos_integer()}}
          | {:halt, {File.io_device(), binary(), pos_integer()}}
  defp next_items({device, buffer, line_number}) do
    case IO.binread(device, @chunk_size) do
      :eof ->
        if buffer == "" do
          {:halt, {device, buffer, line_number}}
        else
          {[decode_line(buffer, line_number)], {device, "", line_number + 1}}
        end

      {:error, reason} ->
        raise "NDJSON ingest read failed: #{inspect(reason)}"

      chunk ->
        {lines, rest} = split_complete_lines(buffer <> chunk)

        items =
          lines
          |> Enum.with_index(line_number)
          |> Enum.map(fn {line, number} -> decode_line(line, number) end)

        {items, {device, rest, line_number + length(lines)}}
    end
  end

  # Splits buffered bytes into complete newline-terminated lines plus the
  # trailing partial line. `:binary.split/3` keeps a trailing empty segment
  # when the data ends with a newline, so that segment becomes the empty tail.
  @spec split_complete_lines(binary()) :: {[binary()], binary()}
  defp split_complete_lines(data) do
    parts = :binary.split(data, "\n", [:global])
    {lines, [tail]} = Enum.split(parts, -1)
    {lines, tail}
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
