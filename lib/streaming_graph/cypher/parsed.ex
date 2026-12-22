defmodule StreamingGraph.Cypher.Parsed do
  @moduledoc """
  Parsed Cypher query wrapper.

  `ast` is parser-native data (decypher JSON AST for the decypher adapter).
  """

  @type t :: %__MODULE__{
          text: String.t(),
          ast: map(),
          parser: module()
        }

  @enforce_keys [:text, :ast, :parser]
  defstruct [:text, :ast, :parser]
end
