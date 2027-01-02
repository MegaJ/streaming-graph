defmodule StreamingGraph.Persistence.Crc32cTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Persistence.Crc32c

  describe "compute/1" do
    test "matches the published Castagnoli check vectors" do
      # Canonical CRC-32C (Castagnoli) test vectors.
      assert Crc32c.compute("") == 0x0000_0000
      assert Crc32c.compute("123456789") == 0xE306_9283
      assert Crc32c.compute("a") == 0xC1D0_4330
      assert Crc32c.compute("The quick brown fox jumps over the lazy dog") == 0x2262_0404
    end

    test "differs when one byte differs" do
      refute Crc32c.compute("attack at dawn") == Crc32c.compute("attack at danw")
    end
  end
end
