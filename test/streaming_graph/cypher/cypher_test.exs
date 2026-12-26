defmodule StreamingGraph.CypherTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.Cypher.Parsed
  alias StreamingGraph.OneShot.Plan
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.Patterns
  alias StreamingGraph.StandingQuery.Subpattern

  @tier0_standing_query """
  MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
        (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
  WHERE write_event.type = "WRITE" AND read_event.type = "READ"
    AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  RETURN DISTINCT id(file) AS fileId
  """

  defmodule FakeParser do
    @behaviour StreamingGraph.Cypher.Parser

    @impl StreamingGraph.Cypher.Parser
    def parse("ok", _options),
      do: {:ok, %Parsed{text: "ok", ast: %{"fake" => true}, parser: __MODULE__}}

    def parse(_query, _options),
      do: {:error, Error.new(:syntax, "bad", span: %{start: 0, end: 1})}

    @impl StreamingGraph.Cypher.Parser
    def analyze("ok", _catalog, _options), do: :ok
    def analyze(_query, _catalog, _options), do: {:error, Error.new(:semantic, "nope")}
  end

  defmodule FakeNormalizer do
    @behaviour StreamingGraph.Cypher.Normalizer.StandingQuery

    @impl StreamingGraph.Cypher.Normalizer.StandingQuery
    def normalize_standing_query(%Parsed{ast: %{"fake" => true}}, options) do
      {:ok,
       %StandingQuery{
         standing_query_id: Keyword.get(options, :standing_query_id, "n"),
         name: "n",
         root_subpattern_id: "a",
         result_name: "aId",
         subpatterns: %{"a" => %Subpattern{subpattern_id: "a"}},
         parent_subpattern_ids: %{}
       }}
    end
  end

  defmodule FakeOneShotNormalizer do
    @behaviour StreamingGraph.Cypher.Normalizer.OneShot

    @impl StreamingGraph.Cypher.Normalizer.OneShot
    def normalize_one_shot_query(%Parsed{ast: %{"fake" => true}}, options) do
      {:ok,
       %Plan{
         steps: [{:anchor, "n", :scan}],
         columns: [Keyword.get(options, :marker, "n")]
       }}
    end
  end

  describe "public API" do
    test "parse/1 returns parsed AST wrapper" do
      assert {:ok, parsed} = Cypher.parse("MATCH (n) RETURN n")
      assert parsed.parser == StreamingGraph.Cypher.Parser.DecypherPort
      assert [%{"body" => _body}] = parsed.ast["statements"]
    end

    test "parse/1 returns syntax error" do
      assert {:error, %Error{kind: :syntax}} = Cypher.parse("RETURN;")
    end

    test "validate/1 accepts tier-0 standing query" do
      assert :ok = Cypher.validate(@tier0_standing_query)
    end

    test "validate/1 returns semantic error for unknown function in strict catalog" do
      assert {:error, %Error{kind: :semantic} = error} = Cypher.validate("RETURN nope(1)")
      assert error.message != ""
    end

    test "default_catalog/0 includes tier-0 functions" do
      catalog = Cypher.default_catalog()
      names = Enum.map(catalog.functions, & &1.name)
      assert "idFrom" in names
      assert "text.urlencode" in names
      assert catalog.strict
    end

    test "default_catalog/0 declares idFrom with the 1 to 16 argument arity" do
      assert %{min_args: 1, max_args: 16} =
               Cypher.default_catalog().functions |> Enum.find(&(&1.name == "idFrom"))
    end

    test "default_catalog/0 declares recentNodes with the 1 argument arity" do
      assert %{min_args: 1, max_args: 1} =
               Cypher.default_catalog().procedures |> Enum.find(&(&1.name == "recentNodes"))
    end
  end

  describe "standing query lowering" do
    test "tier-0 standing query string parses, validates, and lowers to exfiltration pattern" do
      assert {:ok, standing_query} =
               Cypher.parse_and_lower_standing_query(@tier0_standing_query,
                 name: "exfiltration",
                 standing_query_id: "exfiltration"
               )

      assert standing_query == Patterns.exfiltration()
    end

    test "parse_and_lower_standing_query propagates parse errors" do
      assert {:error, %Error{kind: :syntax}} = Cypher.parse_and_lower_standing_query("RETURN;")
    end

    test "parse_and_lower_standing_query propagates normalizer errors" do
      assert {:error, %Error{kind: :unsupported}} =
               Cypher.parse_and_lower_standing_query("MATCH (n) SET n.x = 1 RETURN n")
    end
  end

  describe "one-shot lowering" do
    test "parses, validates, and lowers a read query into a plan" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               Cypher.parse_and_lower_one_shot_query(
                 ~s|MATCH (n) WHERE id(n) = $that.fileId RETURN n|
               )

      assert steps == [
               {:anchor, "n",
                {:node_id,
                 %Expression.Property{base: %Expression.Parameter{name: "that"}, key: "fileId"}}},
               {:project, [{nil, %Expression.Variable{name: "n"}}], false}
             ]

      assert columns == ["n"]
    end

    test "propagates parse errors" do
      assert {:error, %Error{kind: :syntax}} = Cypher.parse_and_lower_one_shot_query("RETURN;")
    end

    test "propagates unsupported clause errors naming the construct" do
      assert {:error, %Error{kind: :unsupported, message: message}} =
               Cypher.parse_and_lower_one_shot_query("MATCH (n) DELETE n")

      assert message =~ "DELETE"
    end

    test "the tier-0 standing query text lowers to a scan-only read plan returning id(file) rows" do
      assert {:ok, %Plan{steps: steps, columns: columns}} =
               Cypher.parse_and_lower_one_shot_query(@tier0_standing_query)

      property_expression = fn variable, key ->
        %Expression.Property{base: %Expression.Variable{name: variable}, key: key}
      end

      type_filter = fn variable, value ->
        %Expression.Binary{
          operator: :eq,
          left: property_expression.(variable, "type"),
          right: %Expression.Literal{value: value}
        }
      end

      assert steps == [
               {:anchor, "write_event", :scan},
               {:filter, type_filter.("write_event", "WRITE")},
               {:expand, "write_event", :outgoing, "EVENT", "file"},
               {:expand, "file", :incoming, "EVENT", "read_event"},
               {:filter, type_filter.("read_event", "READ")},
               {:expand, "file", :incoming, "EVENT", "delete_event"},
               {:filter, type_filter.("delete_event", "DELETE")},
               {:expand, "delete_event", :incoming, "EVENT", "process"},
               {:expand, "process", :outgoing, "EVENT", "send_event"},
               {:filter, type_filter.("send_event", "SEND")},
               {:project,
                [
                  {"fileId",
                   %Expression.Function{
                     name: "id",
                     arguments: [%Expression.Variable{name: "file"}]
                   }}
                ], true}
             ]

      assert columns == ["fileId"]
    end
  end

  describe "options injection" do
    test "parse/2 uses injected parser" do
      assert {:ok, %Parsed{parser: FakeParser}} = Cypher.parse("ok", parser: FakeParser)
    end

    test "validate/2 uses injected parser/catalog" do
      assert :ok =
               Cypher.validate("ok", parser: FakeParser, catalog: %{strict: true, functions: []})

      assert {:error, %Error{kind: :syntax}} = Cypher.validate("bad", parser: FakeParser)
    end

    test "parse_and_lower_standing_query/2 uses injected normalizer" do
      assert {:ok, standing_query} =
               Cypher.parse_and_lower_standing_query("ok",
                 parser: FakeParser,
                 normalizer: FakeNormalizer,
                 standing_query_id: "x"
               )

      assert standing_query.root_subpattern_id == "a"
    end

    test "parse_and_lower_one_shot_query/2 uses injected parser and normalizer" do
      assert {:ok, %Plan{columns: columns}} =
               Cypher.parse_and_lower_one_shot_query("ok",
                 parser: FakeParser,
                 one_shot_normalizer: FakeOneShotNormalizer,
                 marker: "from-options"
               )

      assert columns == ["from-options"]
    end
  end
end
