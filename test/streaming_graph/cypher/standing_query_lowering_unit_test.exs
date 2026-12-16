defmodule StreamingGraph.Cypher.StandingQueryLoweringUnitTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error
  alias StreamingGraph.Cypher.Normalized.StandingQuery, as: NormalizedStandingQuery
  alias StreamingGraph.Cypher.Normalizer.OpenCypher
  alias StreamingGraph.Cypher.Parser.OpenCypherPort
  alias StreamingGraph.Cypher.StandingQueryLowering
  alias StreamingGraph.StandingQuery.Patterns

  defmodule FakeParser do
    @behaviour StreamingGraph.Cypher.Parser

    @impl true
    def parse("ok", _options) do
      {:ok, %{"fake" => true}}
    end

    def parse("error", _options) do
      {:error, Error.new(:syntax, "boom", %{})}
    end
  end

  defmodule FakeNormalizer do
    @spec normalize_standing_query(map()) ::
            {:ok, NormalizedStandingQuery.t()} | {:error, Error.t()}
    def normalize_standing_query(%{"fake" => true}) do
      {:ok,
       %NormalizedStandingQuery{
         patterns: [
           [
             %{kind: :node, variable: "file"}
           ]
         ],
         where: [%{variable: "file", property: "type", value: "FILE"}],
         return: %{variable: "file", alias: "fileId"}
       }}
    end
  end

  test "public entrypoint uses injected parser and normalizer" do
    assert {:ok, query} =
             Cypher.parse_and_lower_standing_query("ok",
               parser: FakeParser,
               normalizer: FakeNormalizer,
               standing_query_id: "file",
               name: "file"
             )

    assert query.root_subpattern_id == "file"
    assert query.result_name == "fileId"
  end

  test "public entrypoint returns parser errors" do
    assert {:error, %Error{reason: :syntax}} =
             Cypher.parse_and_lower_standing_query("error",
               parser: FakeParser,
               normalizer: FakeNormalizer
             )
  end

  test "parser returns explicit error when executable path is missing" do
    assert {:error, %Error{reason: :port_failure}} = OpenCypherPort.parse("RETURN 1", [])
  end

  test "parser returns explicit error when executable path does not exist" do
    assert {:error, %Error{reason: :port_failure} = error} =
             OpenCypherPort.parse("RETURN 1", executable_path: "/nope/missing")

    assert error.details.executable_path == "/nope/missing"
  end

  test "parser returns explicit error for invalid executable path type" do
    assert {:error, %Error{reason: :port_failure}} =
             OpenCypherPort.parse("RETURN 1", executable_path: 123)
  end

  test "normalizer rejects non-map ast" do
    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query("nope")
  end

  test "normalizer rejects statement shape that is not a regular query" do
    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             OpenCypher.normalize_standing_query(%{"statements" => []})
  end

  test "lowering rejects non-normalized input" do
    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(%{})
  end

  test "lowering rejects unsupported where predicate shape" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "n"}]],
      where: [%{variable: "n", property: "type", value: 1}],
      return: %{variable: "n", alias: "nId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects disconnected pattern" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}], [%{kind: :node, variable: "b"}]],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects return variable not bound in match" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}]],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "missing", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects undirected relationships" do
    normalized = %NormalizedStandingQuery{
      patterns: [
        [
          %{kind: :node, variable: "a"},
          %{kind: :relationship, direction: :none, edge_type: "R"},
          %{kind: :node, variable: "b"}
        ]
      ],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects where referencing unknown variable" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}]],
      where: [%{variable: "missing", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects non-list patterns" do
    normalized = %NormalizedStandingQuery{
      patterns: :nope,
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects bad return shape" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}]],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowers a minimal normalized single-node standing query" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "file"}]],
      where: [%{variable: "file", property: "type", value: "FILE"}],
      return: %{variable: "file", alias: "fileId"}
    }

    assert {:ok, query} =
             StandingQueryLowering.lower(normalized, standing_query_id: "file", name: "file")

    assert query.root_subpattern_id == "file"
    assert query.parent_subpattern_ids == %{}
    assert query.subpatterns["file"].local_predicates == [{:property_equals, "type", "FILE"}]
  end

  test "exfiltration pattern remains the lowering target" do
    assert Patterns.exfiltration().result_name == "fileId"
  end

  test "error struct helper builds details map" do
    assert %Error{reason: :syntax, message: "x", details: %{a: 1}} =
             Error.new(:syntax, "x", %{a: 1})
  end

  test "lowering rejects empty pattern list" do
    normalized = %NormalizedStandingQuery{
      patterns: [],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects match pattern that does not start with named node" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :relationship, direction: :right, edge_type: "R"}]],
      where: [],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects non-list match pattern" do
    normalized = %NormalizedStandingQuery{
      patterns: [%{kind: :node, variable: "a"}],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects malformed pattern elements" do
    normalized = %NormalizedStandingQuery{
      patterns: [[%{kind: :node, variable: "a"}, %{kind: :node, variable: "b"}]],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end

  test "lowering rejects duplicate relationship constraints" do
    normalized = %NormalizedStandingQuery{
      patterns: [
        [
          %{kind: :node, variable: "a"},
          %{kind: :relationship, direction: :right, edge_type: "R"},
          %{kind: :node, variable: "b"}
        ],
        [
          %{kind: :node, variable: "a"},
          %{kind: :relationship, direction: :right, edge_type: "R"},
          %{kind: :node, variable: "b"}
        ]
      ],
      where: [%{variable: "a", property: "type", value: "A"}],
      return: %{variable: "a", alias: "aId"}
    }

    assert {:error, %Error{reason: :unsupported_standing_query_shape}} =
             StandingQueryLowering.lower(normalized)
  end
end
