defmodule StreamingGraph.Cypher.Normalizer.Decypher.Pattern do
  @moduledoc """
  Lowers decypher MATCH path fragments into edge maps and variable sets.

  Shared by every lowering that reads patterns: the standing-query normalizer
  (`StreamingGraph.Cypher.Normalizer.Decypher`) and the one-shot lowering use
  this module so paths, nodes, and relationships are lowered the same way in
  both. The AST is string-keyed (as decoded from the decypher port JSON), not
  Elixir structs.

  ## Expected shape (paths only)

  For a path part like `(person)-[:KNOWS]->(friend)` the decypher AST fragment
  this module reads looks like:

      %{
        "anonymous" => %{
          "element" => %{
            "Path" => %{
              "start" => %{"variable" => %{"name" => %{"name" => "person"}}},
              "chains" => [
                %{
                  "relationship" => %{
                    "direction" => "Right",
                    "detail" => %{"types" => %{"Static" => %{"name" => "KNOWS"}}}
                  },
                  "node" => %{"variable" => %{"name" => %{"name" => "friend"}}}
                }
              ]
            }
          }
        }
      }
  """

  alias StreamingGraph.Cypher.Error

  @typedoc "Direction of a relationship as written in the pattern."
  @type direction :: :outgoing | :incoming

  @typedoc """
  A lowered edge between two node variables, stored undirected: the endpoints
  keep their pattern order (`left`, `right`) and the written direction is kept
  in `direction_from_left`.
  """
  @type edge :: %{
          required(:left) => String.t(),
          required(:right) => String.t(),
          required(:direction_from_left) => direction(),
          required(:edge_type) => String.t()
        }

  @typedoc "A lowered path: its edges and every node variable it mentions."
  @type path :: %{edges: [edge()], variables: MapSet.t(String.t())}

  @doc """
  Extracts a simple path into edges and the variables it mentions.
  """
  @spec extract_path(term()) :: {:ok, path()} | {:error, Error.t()}
  def extract_path(%{
        "anonymous" => %{"element" => %{"Path" => %{"start" => start, "chains" => chains}}}
      }) do
    with {:ok, start_name} <- node_variable(start) do
      initial = %{current: start_name, edges: [], variables: MapSet.new([start_name])}

      case Enum.reduce_while(chains, {:ok, initial}, &accumulate_chain/2) do
        {:ok, state} -> {:ok, %{edges: state.edges, variables: state.variables}}
        error -> error
      end
    end
  end

  def extract_path(other),
    do:
      {:error, Error.new(:unsupported, "expected simple path pattern", details: %{value: other})}

  @doc """
  Adds one path part's edges/variables into a reduce_while accumulator.

  Use as the callback of `Enum.reduce_while/3` over the MATCH `parts` list,
  starting from `{:ok, %{edges: [], variables: MapSet.new()}}`.
  """
  @spec accumulate_path(term(), {:ok, path()} | {:error, Error.t()}) ::
          {:cont, {:ok, path()}} | {:halt, {:error, Error.t()}}
  def accumulate_path(part, {:ok, accumulated}) do
    case extract_path(part) do
      {:ok, path} ->
        {:cont,
         {:ok,
          %{
            edges: accumulated.edges ++ path.edges,
            variables: MapSet.union(accumulated.variables, path.variables)
          }}}

      {:error, _} = error ->
        {:halt, error}
    end
  end

  # Extends a path with one relationship chain element.
  #
  # Input:  chain like %{ "relationship" => <Right :KNOWS>, "node" => <"friend"> }
  #         state %{current: "person", edges: [], variables: #MapSet<["person"]>}
  # Output: {:cont, {:ok, %{current: "friend", edges: [edge], variables: #MapSet<["friend","person"]>}}}
  defp accumulate_chain(chain, {:ok, state}) do
    with {:ok, edge_type, direction} <- relationship(chain),
         {:ok, next_name} <- node_variable(Map.get(chain, "node")) do
      edge = %{
        left: state.current,
        right: next_name,
        direction_from_left: direction,
        edge_type: edge_type
      }

      {:cont,
       {:ok,
        %{
          current: next_name,
          edges: state.edges ++ [edge],
          variables: MapSet.put(state.variables, next_name)
        }}}
    else
      {:error, _} = error -> {:halt, error}
    end
  end

  @doc """
  Reads a node variable name from a MATCH node AST fragment.

  Input:  `%{"variable" => %{"name" => %{"name" => "person"}}, ...}`
  Output: `{:ok, "person"}`
  """
  @spec node_variable(term()) :: {:ok, String.t()} | {:error, Error.t()}
  def node_variable(%{"variable" => %{"name" => %{"name" => name}}}) when is_binary(name),
    do: {:ok, name}

  def node_variable(other),
    do:
      {:error, Error.new(:unsupported, "expected named node variable", details: %{value: other})}

  @doc """
  Reads a typed relationship's edge type and direction from a chain AST fragment.

  Input:
      %{"relationship" => %{"direction" => "Right",
        "detail" => %{"types" => %{"Static" => %{"name" => "KNOWS"}}}}}

  Output: `{:ok, "KNOWS", :outgoing}` (`Right` means left -> right) or
  `{:ok, "KNOWS", :incoming}` (`Left` means left <- right).
  """
  @spec relationship(term()) :: {:ok, String.t(), direction()} | {:error, Error.t()}
  def relationship(%{
        "relationship" => %{
          "direction" => direction,
          "detail" => %{"types" => %{"Static" => %{"name" => edge_type}}}
        }
      })
      when is_binary(edge_type) do
    case direction do
      "Left" ->
        {:ok, edge_type, :incoming}

      "Right" ->
        {:ok, edge_type, :outgoing}

      _ ->
        {:error,
         Error.new(:unsupported, "unsupported relationship direction",
           details: %{
             direction: direction
           }
         )}
    end
  end

  def relationship(other),
    do: {:error, Error.new(:unsupported, "expected typed relationship", details: %{value: other})}

  @doc """
  Returns edge direction as seen from `current` toward the other endpoint.

  Example: edge left="person", right="friend", direction_from_left=:outgoing

      edge_direction(edge, "person") => :outgoing  (person -[:KNOWS]-> friend)
      edge_direction(edge, "friend") => :incoming  (friend <-[:KNOWS]- person)
  """
  @spec edge_direction(edge(), String.t()) :: direction()
  def edge_direction(edge, current) do
    case {edge.left == current, edge.direction_from_left} do
      {true, :outgoing} -> :outgoing
      {true, :incoming} -> :incoming
      {false, :outgoing} -> :incoming
      {false, :incoming} -> :outgoing
    end
  end
end
