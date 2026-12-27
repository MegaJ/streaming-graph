# The tier-0 Cypher function library (docs/ARCHITECTURE.md sections 4.1, 7,
# and 10.2). The evaluator calls `call/2` with the function name exactly as
# written in the query (dots included); unknown names are returned as errors
# so a misspelled function is diagnosable instead of silently null.

defmodule StreamingGraph.Cypher.Functions do
  @moduledoc """
  The Cypher functions tier 0 supports: `id`, `strId`, `idFrom`, and
  `text.urlencode`.

  `call/2` receives the function name and already-evaluated arguments and
  returns the function's value, or an error tuple: an unknown function name
  yields `{:error, {:unknown_function, name}}`, and a call the function cannot
  accept (wrong arity, wrong argument type) yields
  `{:error, {:invalid_argument, message}}`. Nothing raises.
  """

  alias StreamingGraph.NodeId

  require StreamingGraph.NodeId

  @typedoc "The result of a function call: a Cypher value or an error reason."
  @type call_result :: {:ok, term()} | {:error, error_reason()}

  @typedoc """
  Why a function call failed: the function does not exist, or its arguments
  are outside what the function accepts.
  """
  @type error_reason :: {:unknown_function, String.t()} | {:invalid_argument, String.t()}

  @max_id_from_arguments 16

  # Guards.
  defguardp node_id?(value) when NodeId.is_node_id(value)

  @doc """
  Calls the function named `name` with already-evaluated `arguments`.

  ## Examples

      iex> StreamingGraph.Cypher.Functions.call("text.urlencode", ["a b"])
      {:ok, "a+b"}

      iex> StreamingGraph.Cypher.Functions.call("nope", [1])
      {:error, {:unknown_function, "nope"}}

  """
  @spec call(String.t(), [term()]) :: call_result()
  def call("id", [argument]), do: id(argument)
  def call("id", arguments), do: invalid_arity("id", arguments, 1)

  def call("strId", [argument]), do: str_id(argument)
  def call("strId", arguments), do: invalid_arity("strId", arguments, 1)

  def call("idFrom", arguments) when length(arguments) in 1..@max_id_from_arguments,
    do: {:ok, NodeId.from_values(arguments)}

  def call("idFrom", arguments),
    do:
      {:error,
       {:invalid_argument,
        "idFrom accepts 1 to #{@max_id_from_arguments} arguments, got #{length(arguments)}"}}

  def call("text.urlencode", [argument]), do: text_urlencode(argument)
  def call("text.urlencode", arguments), do: invalid_arity("text.urlencode", arguments, 1)

  def call(name, _arguments), do: {:error, {:unknown_function, name}}

  # `id`: the node reference's 16-byte id; a string-form id parses to its
  # bytes, null stays null, and anything else is not a node reference.
  defp id(nil), do: {:ok, nil}

  defp id(node_id) when node_id?(node_id), do: {:ok, node_id}

  defp id(string) when is_binary(string) do
    case NodeId.parse(string) do
      {:ok, node_id} -> {:ok, node_id}
      {:error, _reason} -> {:error, {:invalid_argument, "id expects a node reference"}}
    end
  end

  defp id(_other), do: {:error, {:invalid_argument, "id expects a node reference"}}

  # `strId`: the node reference's string form; a string-form id comes back in
  # its canonical rendering, null stays null, and anything else is not a node
  # reference.
  defp str_id(nil), do: {:ok, nil}

  defp str_id(node_id) when node_id?(node_id), do: {:ok, NodeId.to_string(node_id)}

  defp str_id(string) when is_binary(string) do
    case NodeId.parse(string) do
      {:ok, node_id} -> {:ok, NodeId.to_string(node_id)}
      {:error, _reason} -> {:error, {:invalid_argument, "strId expects a node reference"}}
    end
  end

  defp str_id(_other), do: {:error, {:invalid_argument, "strId expects a node reference"}}

  # `text.urlencode`: percent-encoding for query strings, the same as
  # URI.encode_www_form; null stays null.
  defp text_urlencode(nil), do: {:ok, nil}
  defp text_urlencode(text) when is_binary(text), do: {:ok, URI.encode_www_form(text)}

  defp text_urlencode(_other),
    do: {:error, {:invalid_argument, "text.urlencode expects a string"}}

  # The shared invalid-arity error for a call with the wrong argument count.
  defp invalid_arity(name, arguments, expected_count) do
    {:error,
     {:invalid_argument, "#{name} accepts #{expected_count} argument, got #{length(arguments)}"}}
  end
end
