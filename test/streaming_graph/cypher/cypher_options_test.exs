defmodule StreamingGraph.Cypher.CypherOptionsTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.NormalizedStandingQuery
  alias StreamingGraph.Cypher.Parsed

  defmodule FakeParser do
    @behaviour StreamingGraph.Cypher.Parser

    @impl true
    def parse("ok", _opts),
      do: {:ok, %Parsed{text: "ok", ast: %{"fake" => true}, parser: __MODULE__}}

    def parse(_q, _opts), do: {:error, Error.new(:syntax, "bad", %{start: 0, end: 1})}

    @impl true
    def analyze("ok", _catalog, _opts), do: :ok
    def analyze(_q, _catalog, _opts), do: {:error, Error.new(:semantic, "nope")}
  end

  defmodule FakeNormalizer do
    def normalize_standing_query(%Parsed{ast: %{"fake" => true}}, _opts) do
      {:ok,
       %NormalizedStandingQuery{
         name: "n",
         root_subpattern_id: "a",
         result_name: "aId",
         result_variable: "a",
         subpatterns: [%{id: "a", local_predicates: [], child_requirements: []}]
       }}
    end
  end

  test "parse/2 uses injected parser" do
    assert {:ok, %Parsed{parser: FakeParser}} = Cypher.parse("ok", parser: FakeParser)
  end

  test "validate/2 uses injected parser/catalog" do
    assert :ok =
             Cypher.validate("ok", parser: FakeParser, catalog: %{strict: true, functions: []})

    assert {:error, %Error{kind: :syntax}} = Cypher.validate("bad", parser: FakeParser)
  end

  test "parse_and_lower_standing_query/2 uses injected normalizer" do
    assert {:ok, sq} =
             Cypher.parse_and_lower_standing_query("ok",
               parser: FakeParser,
               normalizer: FakeNormalizer,
               standing_query_id: "x"
             )

    assert sq.root_subpattern_id == "a"
  end
end
