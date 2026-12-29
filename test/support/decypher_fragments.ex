defmodule StreamingGraph.Testing.DecypherFragments do
  @moduledoc """
  Hand-built decypher AST fragments and one-shot lowering wrappers shared by
  the one-shot normalizer tests.

  The decypher port hands `StreamingGraph.Cypher.Normalizer.Decypher.OneShot`
  a string-keyed AST. These builders produce that shape by hand, so tests can
  exercise ASTs the port cannot be asked to parse (malformed bodies, clauses,
  patterns, and RETURN items). The wrappers either parse a query through the
  port adapter or wrap a hand-built AST into a parsed value, then lower it
  through the one-shot normalizer.
  """

  alias StreamingGraph.Cypher.Normalizer.Decypher.OneShot
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.Cypher.Parser.DecypherPort

  # Parses a query and lowers it through the one-shot normalizer — parse and
  # lower only, skipping the port's analyze step. The public
  # `StreamingGraph.Cypher.parse_and_lower_one_shot_query/2` runs analyze in
  # between, and every analyzer-valid lowering test goes through it. This
  # helper exists for the eight defense-in-depth pins: input the analyzer
  # rejects (`:semantic`) but the normalizer has its own verdict for — a
  # WHERE over an unbound or later-bound variable, a LET projection, a CALL
  # of an uncataloged procedure, a label or a property map on a bound CREATE
  # node, and an undirected or untyped CREATE relationship. The analyzer's
  # message would hide the normalizer rule each pin targets. (Hand-built ASTs
  # cannot run analyze at all: they have no query text.)
  def lower_one_shot(query_text) do
    with {:ok, parsed} <- DecypherPort.parse(query_text) do
      OneShot.normalize_one_shot_query(parsed)
    end
  end

  # Wraps a hand-built AST fragment into a parsed value, the way the port
  # adapter would produce it. Hand-built ASTs have no query text behind them,
  # so `text` carries a dummy marker instead of the empty string to make that
  # explicit; nothing in the lowering reads it.
  def normalize_hand_built(ast) do
    OneShot.normalize_one_shot_query(%Parsed{text: "dummy", ast: ast, parser: DecypherPort})
  end

  # Builds a SinglePart body fragment from clauses and a body value.
  def single_part_ast(clauses: clauses, body: body) do
    %{
      "statements" => [
        %{
          "body" => %{
            "SingleQuery" => %{
              "kind" => %{"SinglePart" => %{"clauses" => clauses, "body" => body}}
            }
          }
        }
      ]
    }
  end

  # Builds a MATCH clause fragment with optional pattern parts, a path, and a
  # WHERE clause (omitted to exercise the missing-key path).
  def match_clause(opts) do
    match = %{"optional" => false}

    match =
      if Keyword.has_key?(opts, :pattern_parts) do
        Map.put(match, "pattern", %{"parts" => Keyword.fetch!(opts, :pattern_parts)})
      else
        match
      end

    match =
      if Keyword.has_key?(opts, :path) do
        Map.put(match, "pattern", %{"parts" => [Keyword.fetch!(opts, :path)]})
      else
        match
      end

    %{"Reading" => %{"Match" => match}}
  end

  # Builds a path fragment whose start node is the given one.
  def with_start(path, node), do: Map.put(path, "start", node)

  # Builds a path fragment from a start node and chains.
  def path_with_chains(start_node, chains) do
    %{"anonymous" => %{"element" => %{"Path" => %{"start" => start_node, "chains" => chains}}}}
  end

  # Builds a named pattern node fragment.
  def named_node(name) do
    %{
      "variable" => %{"name" => %{"name" => name}},
      "labels" => [],
      "properties" => nil,
      "where_clause" => nil
    }
  end

  # Builds a variable expression fragment.
  def variable_ast(name), do: %{"Variable" => %{"name" => %{"name" => name}}}

  # Builds a property lookup expression fragment over a variable.
  def property_lookup_ast(variable, key) do
    %{
      "PropertyLookup" => %{
        "base" => variable_ast(variable),
        "property" => %{"name" => %{"name" => key}}
      }
    }
  end

  # Builds a SET clause fragment over its items.
  def set_clause(items), do: %{"Updating" => %{"Set" => %{"items" => items}}}

  # Builds a RETURN item fragment over a variable expression.
  def return_variable_item(name) do
    %{"expression" => variable_ast(name), "alias" => nil, "expression_text" => name}
  end
end
