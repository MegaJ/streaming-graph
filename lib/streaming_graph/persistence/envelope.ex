defmodule StreamingGraph.Persistence.Envelope do
  @moduledoc """
  Codec-agnostic transport wrapper around every persisted payload.

  Layout, from front to back (docs/domains/persistence.md section 9):

      magic "SGPV" (4 bytes) | version u8 | flags u16 | CRC-32C u32 | payload

  The checksum covers version, flags, and payload, so a corrupted or torn
  record is caught before any payload parsing happens. The envelope never
  changes shape across codec versions: a codec swap (JSON to a binary codec)
  is a new version value with a bridge migration, not a format rewrite.

  Read time is total: `unwrap/1` returns `{:ok, {version, flags, payload}}` or
  `{:error, :corrupt | :too_large | :unsupported_version}` and never raises.
  """

  alias StreamingGraph.Persistence.Crc32c

  @magic "SGPV"
  @header_size 11
  @lowest_known_version 1
  @highest_known_version 1
  @default_version 1
  @default_flags 0

  @typedoc "A wrapped payload's codec version."
  @type version :: 1..255

  @typedoc "Reserved per-record flag bits; unused in v1."
  @type flags :: 0..0xFFFF

  @typedoc "Why a wrapped payload could not be read."
  @type error_reason :: :corrupt | :too_large | :unsupported_version

  @typedoc "One decoded payload with its envelope header."
  @type decoded :: {version(), flags(), binary()}

  @max_payload_bytes 64 * 1024 * 1024

  @doc "The largest payload `unwrap/1` will accept, guarding decoder allocation."
  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: @max_payload_bytes

  @doc """
  Wraps `payload` bytes, checksumming `version` and `flags` alongside it.
  """
  @spec wrap(binary(), keyword()) :: {:ok, binary()}
  def wrap(payload, options \\ []) when is_binary(payload) do
    version = Keyword.get(options, :version, @default_version)
    flags = Keyword.get(options, :flags, @default_flags)
    checksum = Crc32c.compute(<<version::8, flags::16, payload::binary>>)

    {:ok, <<@magic::binary, version::8, flags::16, checksum::32, payload::binary>>}
  end

  @doc """
  Verifies and unwraps one record, returning its version, flags, and payload.

  Never raises: garbage in, error tuple out.
  """
  @spec unwrap(binary()) :: {:ok, decoded()} | {:error, error_reason()}
  def unwrap(record) when is_binary(record) do
    with :ok <- reject_oversized(record),
         {:ok, {version, flags, payload}} <- split_header(record),
         :ok <- reject_unknown_version(version),
         :ok <- verify_checksum(version, flags, record, payload) do
      {:ok, {version, flags, payload}}
    end
  end

  def unwrap(_other), do: {:error, :corrupt}

  @spec reject_oversized(binary()) :: :ok | {:error, :too_large}
  defp reject_oversized(record) do
    if byte_size(record) > @header_size + @max_payload_bytes,
      do: {:error, :too_large},
      else: :ok
  end

  @spec split_header(binary()) :: {:ok, {version(), flags(), binary()}} | {:error, :corrupt}
  defp split_header(record) do
    case record do
      <<@magic::binary, version::8, flags::16, _checksum::32, payload::binary>> ->
        {:ok, {version, flags, payload}}

      _other ->
        {:error, :corrupt}
    end
  end

  @spec reject_unknown_version(version()) :: :ok | {:error, :corrupt | :unsupported_version}
  defp reject_unknown_version(version) do
    cond do
      version < @lowest_known_version -> {:error, :corrupt}
      version > @highest_known_version -> {:error, :unsupported_version}
      true -> :ok
    end
  end

  @spec verify_checksum(version(), flags(), binary(), binary()) :: :ok | {:error, :corrupt}
  defp verify_checksum(version, flags, record, payload) do
    <<_magic::binary-size(4), _version::8, _flags::16, stored_checksum::32, _payload::binary>> =
      record

    if Crc32c.compute(<<version::8, flags::16, payload::binary>>) == stored_checksum do
      :ok
    else
      {:error, :corrupt}
    end
  end
end
