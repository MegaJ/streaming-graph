defmodule StreamingGraph.Ingest.Source do
  @moduledoc """
  Behaviour for ingest source strategies consumed by `StreamingGraph.Ingest`.

  A source owns format/source concerns (files, streams, brokers) and yields
  tagged items. The ingest core lowers the query once and executes each decoded
  record; it does not know about line formats or transports.

  ## Items

  `stream/1` returns `{:ok, enumerable}` where each item is one of:

  - `{:record, origin, record}` - a decoded record to execute (`record` is passed
    as the ingest parameter value, usually a map).
  - `{:malformed, origin, reason}` - a source item that could not be decoded; it
    is counted/logged and never executed.
  - `{:skip, origin}` - an intentionally ignored source item (for example a
    blank line).

  `origin` is a human-readable location string such as `"line 12"` or an
  offset/id used in logs and summaries.
  """

  @typedoc "Human-readable source location for logs and summaries."
  @type origin :: String.t()

  @typedoc "One tagged item yielded by a source strategy."
  @type item ::
          {:record, origin(), term()}
          | {:malformed, origin(), String.t()}
          | {:skip, origin()}

  @doc "Returns a lazy enumerable of tagged ingest items."
  @callback stream(source :: struct()) :: {:ok, Enumerable.t(item())} | {:error, term()}
end
