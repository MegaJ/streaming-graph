defmodule StreamingGraph.Persistence.Codec.JSONTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.NodeId
  alias StreamingGraph.Persistence.Codec.JSON
  alias StreamingGraph.Persistence.Envelope
  alias StreamingGraph.Testing.PersistenceGenerators

  @runs 25

  describe "encode/2 and decode/2" do
    property "node state records roundtrip identically" do
      check all(node_state <- PersistenceGenerators.node_state(), max_runs: @runs) do
        record = {7, node_state}

        assert {:ok, encoded} = JSON.encode(:node_state, record)
        assert {:ok, ^record} = JSON.decode(:node_state, encoded)
      end
    end

    property "journal records roundtrip identically" do
      check all(record <- PersistenceGenerators.journal_record(), max_runs: @runs) do
        assert {:ok, encoded} = JSON.encode(:journal_record, record)
        assert {:ok, ^record} = JSON.decode(:journal_record, encoded)
      end
    end

    property "compiled standing queries roundtrip identically" do
      check all(
              suffix <- StreamData.integer(1..1000),
              query <- PersistenceGenerators.standing_query("codec-#{suffix}"),
              max_runs: @runs
            ) do
        assert {:ok, encoded} = JSON.encode(:standing_query, query)
        assert {:ok, decoded} = JSON.decode(:standing_query, encoded)

        # A compiled regex is never `==` to a second compile of the same
        # source (the re_pattern embeds compile-local state), so the
        # recompiled-on-decode regex is compared by its source and options.
        recompiled_regex_normalized(decoded, query)
      end
    end

    property "meta values roundtrip identically" do
      check all(
              key <- StreamData.string(:alphanumeric, min_length: 1),
              meta_value <- PersistenceGenerators.meta_value(),
              max_runs: @runs
            ) do
        record = %{key => meta_value}

        assert {:ok, encoded} = JSON.encode(:meta, record)
        assert {:ok, ^record} = JSON.decode(:meta, encoded)
      end
    end
  end

  describe "the write boundary rejects what the codec cannot represent" do
    test "the BEAM cannot construct a non-finite float, which is why the codec's finite check is defensive" do
      # docs/domains/persistence.md section 9.3: "The BEAM does not produce
      # them" — arithmetic overflows raise, the float bit-syntax match rejects
      # IEEE NaN/Inf patterns, and both ETF float tags reject the values on
      # modern OTP. The codec still rejects non-finite floats at the write
      # boundary (defense in depth against a future NIF- or port-sourced
      # value), and those checks are exercised by review; there is no public
      # way to construct the input on this toolchain.
      assert is_float(1.5)

      assert_raise(ArithmeticError, fn -> 1.0e308 * 10.0 end)
      assert match?({:error, _}, match_non_finite_pattern())
    end

    test "pids, refs, and functions are rejected" do
      for unencodable <- [self(), make_ref(), fn -> :ok end] do
        assert {:error, {:unencodable, _}} =
                 JSON.encode(:node_state, {1, node_state_with_property("thing", unencodable)})
      end
    end

    test "value maps with non-string keys are rejected" do
      assert {:error, {:unencodable, _}} =
               JSON.encode(:node_state, {1, node_state_with_property("map", %{1 => "a"})})
    end

    test "value maps with the reserved struct tag key are rejected" do
      assert {:error, {:unencodable, _}} =
               JSON.encode(:node_state, {1, node_state_with_property("map", %{"__t" => "fake"})})
    end

    test "a 16-byte string stays a string through the roundtrip" do
      sixteen_bytes = "0123456789abcdef"
      assert byte_size(sixteen_bytes) == 16

      record = {1, node_state_with_property("name", sixteen_bytes)}
      assert {:ok, encoded} = JSON.encode(:node_state, record)
      assert {:ok, {1, decoded}} = JSON.decode(:node_state, encoded)
      assert decoded.properties["name"] == sixteen_bytes
    end

    test "a node id inside a value roundtrips as a node id" do
      node_id = NodeId.from_values(["neighbor"])

      record = {1, node_state_with_property("neighbor", node_id)}
      assert {:ok, encoded} = JSON.encode(:node_state, record)
      assert {:ok, {1, decoded}} = JSON.decode(:node_state, encoded)
      assert decoded.properties["neighbor"] == node_id
    end
  end

  describe "decode/2 is total" do
    property "arbitrary binaries never raise" do
      check all(input <- StreamData.binary(min_length: 0, max_length: 128), max_runs: 200) do
        for kind <- [:node_state, :journal_record, :standing_query, :meta] do
          result = JSON.decode(kind, input)

          assert match?({:ok, _}, result) or decode_error?(result)
        end
      end
    end

    property "bit-flipped node state records either decode or report corrupt" do
      check all(
              node_state <- PersistenceGenerators.node_state(),
              bit_index <- StreamData.integer(0..255),
              max_runs: 50
            ) do
        assert {:ok, encoded} = JSON.encode(:node_state, {7, node_state})
        tampered = flip_bit(encoded, rem(bit_index, 8 * byte_size(encoded)))

        assert match?({:ok, _}, JSON.decode(:node_state, tampered)) or
                 JSON.decode(:node_state, tampered) in [
                   {:error, :corrupt},
                   {:error, :unsupported_version}
                 ]
      end
    end

    test "an envelope with an unknown codec version is unsupported" do
      assert {:ok, encoded} = JSON.encode(:meta, %{"k" => 1})

      {:ok, {_version, flags, payload}} = Envelope.unwrap(encoded)
      assert {:ok, future} = Envelope.wrap(payload, version: 2, flags: flags)

      assert JSON.decode(:meta, future) == {:error, :unsupported_version}
    end

    test "a payload wrapped for a different payload kind is corrupt" do
      assert {:ok, meta_encoded} = JSON.encode(:meta, %{"k" => 1})
      assert JSON.decode(:node_state, meta_encoded) == {:error, :corrupt}
    end
  end

  describe "the envelope carries the active codec version" do
    test "encode wraps in an envelope stamped with the active version" do
      assert {:ok, encoded} = JSON.encode(:meta, %{"k" => 1})
      assert {:ok, {version, _flags, _payload}} = Envelope.unwrap(encoded)
      assert version == JSON.active_version()
    end
  end

  defp decode_error?({:error, _reason}), do: true
  defp decode_error?(_other), do: false

  # Asserts that the decoded query matches the original modulo recompiled
  # regexes: every predicate regex pair must share source and options.
  defp recompiled_regex_normalized(decoded, original) do
    assert normalize_regexes(decoded) == normalize_regexes(original)
  end

  defp normalize_regexes(query) do
    %{
      query
      | subpatterns:
          Map.new(query.subpatterns, fn {subpattern_id, subpattern} ->
            {subpattern_id,
             %{
               subpattern
               | local_predicates:
                   Enum.map(subpattern.local_predicates, fn
                     {:property_matches_regex, key, regex} ->
                       {:property_matches_regex, key, {Regex.source(regex), Regex.opts(regex)}}

                     predicate ->
                       predicate
                   end)
             }}
          end)
    }
  end

  defp normalize_regexes(query) do
    %{
      query
      | subpatterns:
          Map.new(query.subpatterns, fn {subpattern_id, subpattern} ->
            {subpattern_id,
             %{
               subpattern
               | local_predicates:
                   Enum.map(subpattern.local_predicates, fn
                     {:property_matches_regex, key, regex} ->
                       {:property_matches_regex, key, {Regex.source(regex), Regex.opts(regex)}}

                     predicate ->
                       predicate
                   end)
             }}
          end)
    }
  end

  defp match_non_finite_pattern do
    <<_value::float-size(64)>> = <<0x7FF8000000000000::unsigned-integer-size(64)>>
    :matched
  rescue
    _error -> {:error, :rejected}
  end

  defp node_state_with_property(property_key, value) do
    node_id = NodeId.from_values(["codec"])

    %StreamingGraph.NodeState{
      node_id: node_id,
      properties: %{property_key => value}
    }
  end

  defp flip_bit(binary, bit_index) do
    byte_index = div(bit_index, 8)
    bit = rem(bit_index, 8)

    <<prefix::binary-size(byte_index), byte::8, rest::binary>> = binary
    flipped = Bitwise.bxor(byte, Bitwise.bsl(1, bit))
    <<prefix::binary, flipped::8, rest::binary>>
  end
end
