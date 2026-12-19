defmodule StreamingGraph.Cypher.Error do
  @moduledoc """
  Normalized Cypher parse/validation/lowering error.

  The `kind` distinguishes syntax, semantic, and unsupported/lowering failures.
  `span` is a best-effort byte range in the original query text.
  """

  @typedoc "Error classification."
  @type kind ::
          :syntax
          | :semantic
          | :unsupported
          | :invalid_utf8
          | :internal
          | :port

  @typedoc "Byte span in source text."
  @type span :: %{start: non_neg_integer(), end: non_neg_integer()} | nil

  @type t :: %__MODULE__{
          kind: kind(),
          message: String.t(),
          span: span(),
          details: map()
        }

  @enforce_keys [:kind, :message]
  defstruct kind: :internal, message: "", span: nil, details: %{}

  @typedoc "Optional error fields: `:span` (byte range) and `:details` (extra data)."
  @type options :: [span: span(), details: map()]

  @doc """
  Builds a normalized error.

  ## Examples

      iex> StreamingGraph.Cypher.Error.new(:syntax, "bad query", span: %{start: 0, end: 1})
      %StreamingGraph.Cypher.Error{kind: :syntax, message: "bad query", span: %{start: 0, end: 1}, details: %{}}

  """
  @spec new(kind(), String.t(), options()) :: t()
  def new(kind, message, options \\ [])
      when is_atom(kind) and is_binary(message) and is_list(options) do
    %__MODULE__{
      kind: kind,
      message: message,
      span: Keyword.get(options, :span),
      details: Keyword.get(options, :details, %{})
    }
  end
end
