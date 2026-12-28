defmodule StreamingGraph.OneShot.ExpressionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Cypher.Expression
  alias StreamingGraph.NodeId
  alias StreamingGraph.OneShot.Expression, as: OneShotExpression
  alias StreamingGraph.Testing.CypherValueGenerators

  @file_id NodeId.from_values(["file"])
  @runs 25

  describe "HasLabel evaluation" do
    test "a label the node has is true" do
      context =
        context(
          bindings: %{"n" => @file_id},
          get_node_snapshot: fn _node_id ->
            %StreamingGraph.NodeState{labels: MapSet.new(["Process"])}
          end
        )

      assert evaluate(%Expression.HasLabel{variable: "n", label: "Process"}, context) ==
               {:ok, true}
    end

    test "a label the node does not have is false" do
      context =
        context(
          bindings: %{"n" => @file_id},
          get_node_snapshot: fn _node_id ->
            %StreamingGraph.NodeState{labels: MapSet.new(["Process"])}
          end
        )

      assert evaluate(%Expression.HasLabel{variable: "n", label: "Endpoint"}, context) ==
               {:ok, false}
    end

    test "a variable whose node has no snapshot reads null, like property access" do
      context =
        context(
          bindings: %{"n" => @file_id},
          get_node_snapshot: fn _node_id -> nil end
        )

      assert evaluate(%Expression.HasLabel{variable: "n", label: "Process"}, context) ==
               {:ok, nil}
    end

    test "a HasLabel on an unbound variable is an error" do
      assert evaluate(%Expression.HasLabel{variable: "n", label: "Process"}, context()) ==
               {:error, {:unbound_variable, "n"}}
    end
  end

  describe "scalar evaluation" do
    test "a literal evaluates to its value" do
      assert evaluate(%Expression.Literal{value: "WRITE"}) == {:ok, "WRITE"}
      assert evaluate(%Expression.Literal{value: 5}) == {:ok, 5}
      assert evaluate(%Expression.Literal{value: 1.5}) == {:ok, 1.5}
      assert evaluate(%Expression.Literal{value: true}) == {:ok, true}
      assert evaluate(%Expression.Literal{value: nil}) == {:ok, nil}
    end

    test "a parameter evaluates to the parameter's value" do
      context = context(parameters: %{"that" => %{"pid" => 5}})

      assert evaluate(%Expression.Parameter{name: "that"}, context) ==
               {:ok, %{"pid" => 5}}
    end

    test "a missing parameter is an error, not null" do
      assert evaluate(%Expression.Parameter{name: "that"}, context()) ==
               {:error, {:missing_parameter, "that"}}
    end

    test "a bound variable evaluates to the node id it is bound to" do
      context = context(bindings: %{"file" => @file_id})

      assert evaluate(%Expression.Variable{name: "file"}, context) == {:ok, @file_id}
    end

    test "an unbound variable is an error" do
      assert evaluate(%Expression.Variable{name: "file"}, context()) ==
               {:error, {:unbound_variable, "file"}}
    end
  end

  describe "property evaluation" do
    test "a property on a variable reads the node snapshot's properties" do
      context =
        context(
          bindings: %{"write_event" => @file_id},
          get_node_snapshot: fn _node_id ->
            node_state(%{"type" => "WRITE"})
          end
        )

      assert evaluate(property_on(variable("write_event"), "type"), context) ==
               {:ok, "WRITE"}
    end

    test "a missing property is null" do
      context =
        context(
          bindings: %{"write_event" => @file_id},
          get_node_snapshot: fn _node_id -> node_state(%{}) end
        )

      assert evaluate(property_on(variable("write_event"), "type"), context) == {:ok, nil}
    end

    test "a variable whose node has no snapshot reads null" do
      context =
        context(
          bindings: %{"write_event" => @file_id},
          get_node_snapshot: fn _node_id -> nil end
        )

      assert evaluate(property_on(variable("write_event"), "type"), context) == {:ok, nil}
    end

    test "a property on a parameter reads the map" do
      context = context(parameters: %{"that" => %{"pid" => 5}})

      assert evaluate(property_on(parameter("that"), "pid"), context) == {:ok, 5}
    end

    test "a chained property reads nested maps" do
      context = context(parameters: %{"that" => %{"detail" => %{"proto" => "TCP"}}})

      chained = property_on(property_on(parameter("that"), "detail"), "proto")

      assert evaluate(chained, context) == {:ok, "TCP"}
    end

    test "a property on an unbound variable is an error" do
      assert {:error, {:unbound_variable, "file"}} =
               evaluate(property_on(variable("file"), "type"), context())
    end

    test "a property on null is null, and on another scalar is an error" do
      nil_base = property_on(%Expression.Literal{value: nil}, "key")
      number_base = property_on(%Expression.Literal{value: 5}, "key")

      assert evaluate(nil_base, context()) == {:ok, nil}
      assert {:error, {:invalid_property_access, _message}} = evaluate(number_base, context())
    end

    test "a property on a function call that yields a node id reads the snapshot" do
      context =
        context(
          bindings: %{"file" => @file_id},
          get_node_snapshot: fn node_id ->
            assert node_id == @file_id
            node_state(%{"type" => "WRITE"})
          end
        )

      id_call = %Expression.Function{
        name: "id",
        arguments: [variable("file")]
      }

      assert evaluate(property_on(id_call, "type"), context) == {:ok, "WRITE"}
    end
  end

  describe "function evaluation" do
    property "idFrom evaluates to the node id of its evaluated arguments" do
      check all(
              first_argument <- CypherValueGenerators.plain_string(),
              second_argument <- CypherValueGenerators.plain_string(),
              max_runs: @runs
            ) do
        call = %Expression.Function{
          name: "idFrom",
          arguments: [
            %Expression.Literal{value: "endpoint"},
            %Expression.Literal{value: first_argument},
            %Expression.Literal{value: second_argument}
          ]
        }

        expected =
          NodeId.from_values(["endpoint", first_argument, second_argument])

        assert evaluate(call, context()) == {:ok, expected}
      end
    end

    test "id and strId evaluate over a bound variable" do
      context = context(bindings: %{"file" => @file_id})

      id_call = %Expression.Function{name: "id", arguments: [variable("file")]}
      str_id_call = %Expression.Function{name: "strId", arguments: [variable("file")]}

      assert evaluate(id_call, context) == {:ok, @file_id}
      assert evaluate(str_id_call, context) == {:ok, NodeId.to_string(@file_id)}
    end

    test "text.urlencode evaluates its argument" do
      call = %Expression.Function{
        name: "text.urlencode",
        arguments: [%Expression.Literal{value: "a b"}]
      }

      assert evaluate(call, context()) == {:ok, "a+b"}
    end

    test "an unknown function is an error, not null" do
      call = %Expression.Function{
        name: "nope",
        arguments: [%Expression.Literal{value: 1}]
      }

      assert evaluate(call, context()) == {:error, {:unknown_function, "nope"}}
    end
  end

  describe "operator evaluation" do
    test "add, comparisons, and logic map onto Cypher value semantics" do
      add = binary(:add, %Expression.Literal{value: "count: "}, %Expression.Literal{value: 7})
      eq = binary(:eq, %Expression.Literal{value: "WRITE"}, %Expression.Literal{value: "WRITE"})
      lt = binary(:lt, %Expression.Literal{value: 1}, %Expression.Literal{value: 2})
      mixed = binary(:eq, %Expression.Literal{value: 1}, %Expression.Literal{value: "a"})

      assert evaluate(add, context()) == {:ok, "count: 7"}
      assert evaluate(eq, context()) == {:ok, true}
      assert evaluate(lt, context()) == {:ok, true}
      assert evaluate(mixed, context()) == {:ok, nil}
    end

    test "the remaining operators map onto their Cypher value functions" do
      five = %Expression.Literal{value: 5}

      operators = [
        {:neq, binary(:neq, five, %Expression.Literal{value: 4}), true},
        {:lte, binary(:lte, five, %Expression.Literal{value: 5}), true},
        {:gt, binary(:gt, five, %Expression.Literal{value: 4}), true},
        {:gte, binary(:gte, five, %Expression.Literal{value: 4}), true},
        {:or, binary(:or, five, %Expression.Literal{value: true}), true},
        {:xor, binary(:xor, five, %Expression.Literal{value: true}), nil}
      ]

      for {_operator, expression, expected} <- operators do
        assert evaluate(expression, context()) == {:ok, expected}
      end
    end

    test "null propagates and never raises through operators" do
      missing = binary(:add, %Expression.Literal{value: "a"}, missing_parameter())

      assert evaluate(missing, context()) == {:error, {:missing_parameter, "that"}}
    end

    test "AND short-circuits on false without evaluating the right side" do
      right = binary(:add, missing_parameter(), %Expression.Literal{value: 1})
      conjunction = binary(:and, %Expression.Literal{value: false}, right)

      assert evaluate(conjunction, context()) == {:ok, false}
    end

    test "OR short-circuits on true without evaluating the right side" do
      right = binary(:add, missing_parameter(), %Expression.Literal{value: 1})
      disjunction = binary(:or, %Expression.Literal{value: true}, right)

      assert evaluate(disjunction, context()) == {:ok, true}
    end

    test "three-valued logic flows through operators" do
      context =
        context(
          bindings: %{"file" => @file_id},
          get_node_snapshot: fn _node_id -> node_state(%{}) end
        )

      unknown_and_false =
        binary(:and, property_on(variable("file"), "missing"), %Expression.Literal{value: false})

      not_null = %Expression.Not{operand: property_on(variable("file"), "missing")}

      assert evaluate(unknown_and_false, context) == {:ok, false}
      assert evaluate(not_null, context) == {:ok, nil}
    end
  end

  describe "null checks" do
    test "IS NULL and IS NOT NULL evaluate to booleans" do
      missing_property = property_on(variable("file"), "missing")
      present_property = property_on(variable("file"), "type")

      context =
        context(
          bindings: %{"file" => @file_id},
          get_node_snapshot: fn _node_id -> node_state(%{"type" => "WRITE"}) end
        )

      assert evaluate(%Expression.IsNull{operand: missing_property, negated: false}, context) ==
               {:ok, true}

      assert evaluate(%Expression.IsNull{operand: missing_property, negated: true}, context) ==
               {:ok, false}

      assert evaluate(%Expression.IsNull{operand: present_property, negated: false}, context) ==
               {:ok, false}

      assert evaluate(%Expression.IsNull{operand: present_property, negated: true}, context) ==
               {:ok, true}
    end
  end

  describe "the enrichment query's url expression (section 10.2)" do
    @enrichment_query ~s"""
    MATCH (writer)-[:EVENT]->(write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event)<-[:EVENT]-(process),
          (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)-[:EVENT]->(destination)
    WHERE id(file) = $that.fileId
      AND write_event.type = "WRITE" AND read_event.type = "READ"
      AND delete_event.type = "DELETE" AND send_event.type = "SEND"
      AND write_event.time < read_event.time
      AND read_event.time < delete_event.time
      AND read_event.time < send_event.time
    CREATE (write_event)-[:NEXT]->(read_event)-[:NEXT]->(send_event)-[:NEXT]->(delete_event)
    WITH file, process, destination,
         "http://localhost/#" + `text.urlencode`("id(file)='" + strId(file) + "'") AS url
    RETURN url
    """

    property "parses, lowers, and evaluates to a localhost url with the encoded string-form id" do
      check all(node_id <- CypherValueGenerators.node_id(), max_runs: @runs) do
        assert {:ok, url_expression} = lowered_enrichment_url_expression()

        context =
          context(
            bindings: %{"file" => node_id},
            get_node_snapshot: fn _node_id -> node_state(%{"type" => "WRITE"}) end
          )

        assert {:ok, url} = OneShotExpression.evaluate(url_expression, context)
        assert String.starts_with?(url, "http://localhost/#")

        encoded_id = URI.encode_www_form(NodeId.to_string(node_id))
        assert String.contains?(url, encoded_id)

        expected_suffix =
          URI.encode_www_form("id(file)='" <> NodeId.to_string(node_id) <> "'")

        assert url == "http://localhost/#" <> expected_suffix
      end
    end

    test "the hand-built url expression evaluates the same way without the parser" do
      node_id = NodeId.from_values(["file"])

      url_expression = %Expression.Binary{
        operator: :add,
        left: %Expression.Literal{value: "http://localhost/#"},
        right: %Expression.Function{
          name: "text.urlencode",
          arguments: [
            %Expression.Binary{
              operator: :add,
              left: %Expression.Binary{
                operator: :add,
                left: %Expression.Literal{value: "id(file)='"},
                right: %Expression.Function{
                  name: "strId",
                  arguments: [variable("file")]
                }
              },
              right: %Expression.Literal{value: "'"}
            }
          ]
        }
      }

      context =
        context(
          bindings: %{"file" => node_id},
          get_node_snapshot: fn _node_id -> node_state(%{"type" => "WRITE"}) end
        )

      string_form = NodeId.to_string(node_id)

      assert OneShotExpression.evaluate(url_expression, context) ==
               {:ok,
                "http://localhost/#" <>
                  URI.encode_www_form("id(file)='" <> string_form <> "'")}
    end
  end

  # Lowers the url expression of the enrichment query's WITH clause, the last
  # item of the last multi-part part.
  defp lowered_enrichment_url_expression do
    {:ok, parsed} = StreamingGraph.Cypher.Parser.DecypherPort.parse(@enrichment_query)

    parsed.ast
    |> Map.fetch!("statements")
    |> List.first()
    |> Map.fetch!("body")
    |> Map.fetch!("SingleQuery")
    |> Map.fetch!("kind")
    |> Map.fetch!("MultiPart")
    |> Map.fetch!("parts")
    |> List.last()
    |> Map.fetch!("with")
    |> Map.fetch!("items")
    |> List.last()
    |> Map.fetch!("expression")
    |> StreamingGraph.Cypher.Normalizer.Decypher.Expression.lower()
  end

  # Evaluates one expression against the plain default context.
  defp evaluate(expression, context \\ context()) do
    StreamingGraph.OneShot.Expression.evaluate(expression, context)
  end

  # Builds the default context: no bindings, no parameters, a snapshot lookup
  # that always misses.
  defp context(options \\ []) do
    %OneShotExpression.Context{
      bindings: Keyword.get(options, :bindings, %{}),
      parameters: Keyword.get(options, :parameters, %{}),
      get_node_snapshot: Keyword.get(options, :get_node_snapshot, fn _node_id -> nil end)
    }
  end

  defp variable(name), do: %Expression.Variable{name: name}
  defp parameter(name), do: %Expression.Parameter{name: name}
  defp missing_parameter, do: %Expression.Property{base: parameter("that"), key: "missing"}

  defp property_on(base, key), do: %Expression.Property{base: base, key: key}

  defp binary(operator, left, right),
    do: %Expression.Binary{operator: operator, left: left, right: right}

  defp node_state(properties), do: %StreamingGraph.NodeState{properties: properties}
end
