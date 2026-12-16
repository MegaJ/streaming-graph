defmodule StreamingGraph.Cypher.Error do
  @moduledoc """
  Structured Cypher parse/lowering error.

  The `reason` is stable for programmatic checks. The `message` is a short
  human-readable explanation. `details` carries adapter-specific context such as
  parser spans without leaking parser AST types.
  """

  @enforce_keys [:reason, :message]
  defstruct reason: nil,
            message: nil,
            details: %{}

  @type reason ::
          :syntax
          | :invalid_utf8
          | :port_failure
          | :unsupported_standing_query_shape

  @type t :: %__MODULE__{
          reason: reason(),
          message: String.t(),
          details: map()
        }

  @spec new(reason(), String.t(), map()) :: t()
  def new(reason, message, details \\ %{})
      when is_atom(reason) and is_binary(message) and is_map(details) do
    %__MODULE__{reason: reason, message: message, details: details}
  end
end
