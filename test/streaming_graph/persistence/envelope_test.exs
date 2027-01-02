defmodule StreamingGraph.Persistence.EnvelopeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias StreamingGraph.Persistence.Envelope

  @version 1

  describe "wrap/2 and unwrap/1" do
    test "roundtrips a payload" do
      payload = "encoded payload bytes"
      version = @version

      assert {:ok, wrapped} = Envelope.wrap(payload)
      assert {:ok, {^version, flags, ^payload}} = Envelope.unwrap(wrapped)
      assert is_integer(flags)
    end

    test "records a caller-supplied version and flags" do
      assert {:ok, wrapped} = Envelope.wrap("payload", version: 1, flags: 0x0001)
      assert {:ok, {1, 0x0001, "payload"}} = Envelope.unwrap(wrapped)
    end

    test "wrapped bytes start with the magic marker" do
      assert {:ok, wrapped} = Envelope.wrap("payload")
      assert binary_part(wrapped, 0, 4) == "SGPV"
    end

    test "the wrapped size is the header plus the payload" do
      payload = "payload"
      assert {:ok, wrapped} = Envelope.wrap(payload)
      # magic(4) + version(1) + flags(2) + checksum(4)
      assert byte_size(wrapped) == byte_size(payload) + 11
    end
  end

  describe "unwrap/1 rejects garbage" do
    test "truncated input" do
      assert {:ok, wrapped} = Envelope.wrap("payload")

      assert Envelope.unwrap(binary_part(wrapped, 0, byte_size(wrapped) - 1)) ==
               {:error, :corrupt}

      assert Envelope.unwrap("") == {:error, :corrupt}
    end

    test "wrong magic" do
      assert {:ok, wrapped} = Envelope.wrap("payload")
      tampered = "XXXX" <> binary_part(wrapped, 4, byte_size(wrapped) - 4)
      assert Envelope.unwrap(tampered) == {:error, :corrupt}
    end

    test "tampered payload fails the checksum" do
      assert {:ok, wrapped} = Envelope.wrap("payload")
      tampered = binary_part(wrapped, 0, 11) <> "Payload"
      assert Envelope.unwrap(tampered) == {:error, :corrupt}
    end

    test "version 0 is corrupt, higher versions are unsupported" do
      assert {:ok, version_zero} = Envelope.wrap("payload", version: 0)
      assert Envelope.unwrap(version_zero) == {:error, :corrupt}

      assert {:ok, version_two} = Envelope.wrap("payload", version: 2)
      assert Envelope.unwrap(version_two) == {:error, :unsupported_version}
    end

    test "oversized input is rejected as too large" do
      oversized = :binary.copy(<<0>>, Envelope.max_payload_bytes() + 100)
      assert Envelope.unwrap(oversized) == {:error, :too_large}
    end

    test "input that is not a binary is corrupt" do
      assert Envelope.unwrap(:not_a_record) == {:error, :corrupt}
    end

    property "unwrap never raises on arbitrary input" do
      check all(input <- StreamData.binary(min_length: 0, max_length: 64), max_runs: 200) do
        assert unwrap_is_total?(Envelope.unwrap(input))
      end
    end

    property "flipping any single bit of a wrapped record either decodes or reports corrupt" do
      payload = :binary.copy(<<1>>, 16)
      record_size_bits = 8 * (11 + byte_size(payload))

      check all(bit_index <- StreamData.integer(0..(record_size_bits - 1)), max_runs: 100) do
        assert {:ok, wrapped} = Envelope.wrap(payload)
        tampered = flip_bit(wrapped, bit_index)

        assert flip_survives?(Envelope.unwrap(tampered))
      end
    end
  end

  defp unwrap_is_total?({:ok, _decoded}), do: true

  defp unwrap_is_total?({:error, reason}),
    do: reason in [:corrupt, :too_large, :unsupported_version]

  defp flip_survives?({:ok, {1, _flags, _payload}}), do: true
  defp flip_survives?({:error, reason}), do: reason in [:corrupt, :unsupported_version]
  defp flip_survives?(_other), do: false

  defp flip_bit(binary, bit_index) do
    byte_index = div(bit_index, 8)
    bit = rem(bit_index, 8)

    <<prefix::binary-size(^byte_index), byte::8, rest::binary>> = binary
    flipped = Bitwise.bxor(byte, Bitwise.bsl(1, bit))
    <<prefix::binary, flipped::8, rest::binary>>
  end
end
