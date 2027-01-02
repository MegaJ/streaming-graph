defmodule StreamingGraph.Persistence.Crc32c do
  @moduledoc """
  CRC-32C (Castagnoli polynomial `0x1EDC6F41`, reflected `0x82F63B78`), computed
  in pure Elixir from a 256-entry lookup table.

  This is the persistence envelope's checksum (docs/domains/persistence.md
  section 9): the same checksum RocksDB and other storage systems use for
  bit-rot and torn-write detection. No NIF and no dependency; envelope payloads
  here are kilobytes, where the table-driven cost is negligible.
  """

  import Bitwise

  @poly 0x82F63B78

  @table Enum.map(0..255, fn index ->
           Enum.reduce(1..8, index, fn _, acc ->
             if band(acc, 1) == 1, do: bxor(bsr(acc, 1), @poly), else: bsr(acc, 1)
           end)
         end)
         |> List.to_tuple()

  @doc "Computes the CRC-32C of `data`."
  @spec compute(binary()) :: 0..0xFFFFFFFF
  def compute(data) when is_binary(data) do
    compute_bytes(data, 0xFFFFFFFF)
  end

  defp compute_bytes(<<byte, rest::binary>>, crc) do
    index = bxor(crc, byte) |> band(0xFF)
    compute_bytes(rest, bxor(bsr(crc, 8), elem(@table, index)))
  end

  defp compute_bytes(<<>>, crc), do: bxor(crc, 0xFFFFFFFF)
end
