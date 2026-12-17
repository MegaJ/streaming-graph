defmodule StreamingGraph.Cypher.CypherApiTest do
  use ExUnit.Case, async: false

  alias StreamingGraph.Cypher
  alias StreamingGraph.Cypher.Error

  test "parse/1 returns parsed AST wrapper" do
    assert {:ok, parsed} = Cypher.parse("MATCH (n) RETURN n")
    assert parsed.parser == StreamingGraph.Cypher.Parser.DecypherPort
    assert [%{"body" => _body}] = parsed.ast["statements"]
  end

  test "validate/1 accepts tier-0 standing query" do
    query = """
    MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
          (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
    WHERE write_event.type = "WRITE" AND read_event.type = "READ"
      AND delete_event.type = "DELETE" AND send_event.type = "SEND"
    RETURN DISTINCT id(file) AS fileId
    """

    assert :ok = Cypher.validate(query)
  end

  test "validate/1 returns semantic error for unknown function in strict catalog" do
    assert {:error, %Error{kind: :semantic} = error} = Cypher.validate("RETURN nope(1)")
    assert error.message != ""
  end

  test "parse/1 returns syntax error" do
    assert {:error, %Error{kind: :syntax}} = Cypher.parse("RETURN;")
  end

  test "default_catalog/0 includes tier-0 functions" do
    catalog = Cypher.default_catalog()
    names = Enum.map(catalog.functions, & &1.name)
    assert "idFrom" in names
    assert "text.urlencode" in names
    assert catalog.strict
  end
end
