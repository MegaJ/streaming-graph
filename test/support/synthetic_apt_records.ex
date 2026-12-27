defmodule StreamingGraph.Testing.SyntheticAptRecords do
  @moduledoc """
  Generates synthetic endpoint and network NDJSON records shaped like the
  public APT-detection scenario (docs/ARCHITECTURE.md sections 2.3, 14.3).

  The fixture is deterministic and local: mostly benign noise plus one planted
  exfiltration sequence interleaved at fixed positions. The data is original
  (never copied from Quine sample data) and may be committed as fixture files.
  """

  @type event_record :: map()

  @endpoint_types ~w(WRITE READ DELETE SEND RECEIVE SPAWN OPEN CLOSE)
  @network_protos ~w(TCP UDP POP SMTP HTTP DNS)

  @doc "Returns the planted file/object path for a fixture."
  @spec planted_file() :: String.t()
  def planted_file, do: "/tmp/miscellaneous.data"

  @doc "Returns deterministic synthetic endpoint records with one planted exfil sequence."
  @spec endpoint_records() :: [event_record()]
  def endpoint_records do
    planted = planted_endpoint_records()
    noise = endpoint_noise()

    noise
    |> interleave_at([
      {40, Enum.at(planted, 0)},
      {90, Enum.at(planted, 1)},
      {140, Enum.at(planted, 2)},
      {141, Enum.at(planted, 3)}
    ])
  end

  @doc "Returns deterministic synthetic network records (benign noise)."
  @spec network_records() :: [event_record()]
  def network_records do
    for index <- 1..120 do
      %{
        "src_ip" => ip(index),
        "src_port" => 20_000 + rem(index * 37, 20_000),
        "dst_ip" => ip(index + 500),
        "dst_port" => 1000 + rem(index * 13, 9000),
        "proto" => Enum.at(@network_protos, rem(index, length(@network_protos))),
        "detail" => if(rem(index, 7) == 0, do: "meta-#{index}"),
        "time" => 1_638_338_400_000 + index * 1_000,
        "sequence" => Integer.to_string(index)
      }
    end
  end

  @doc "Renders records as NDJSON."
  @spec to_ndjson!([event_record()]) :: String.t()
  def to_ndjson!(records) when is_list(records) do
    Enum.map_join(records, "\n", &Jason.encode!/1) <> "\n"
  end

  # One planted exfiltration sequence shaped like the real scenario:
  # write by one process, read/delete/send by the same other process.
  @spec planted_endpoint_records() :: [event_record()]
  defp planted_endpoint_records do
    [
      endpoint(%{
        pid: "excel",
        event_type: "WRITE",
        object: planted_file(),
        time: 1_638_347_382_836,
        sequence: "60038"
      }),
      endpoint(%{
        pid: "ntclean",
        event_type: "READ",
        object: planted_file(),
        time: 1_638_348_893_620,
        sequence: "70000"
      }),
      endpoint(%{
        pid: "ntclean",
        event_type: "DELETE",
        object: planted_file(),
        time: 1_638_349_644_345,
        sequence: "75000"
      }),
      endpoint(%{
        pid: "ntclean",
        event_type: "SEND",
        object: "10.1.2.195:14842",
        time: 1_638_348_893_834,
        sequence: "70002"
      })
    ]
  end

  # Benign endpoint noise including near-misses (no delete, no send, wrong sender).
  @spec endpoint_noise() :: [event_record()]
  defp endpoint_noise do
    base =
      for index <- 1..180 do
        pid = if(rem(index, 5) == 0, do: "proc-#{index}", else: 10_000 + index)
        type = Enum.at(@endpoint_types, rem(index, length(@endpoint_types)))
        object = endpoint_object(index)

        endpoint(%{
          pid: pid,
          event_type: type,
          object: object,
          time: 1_638_338_400_000 + index * 2_000,
          sequence: Integer.to_string(index)
        })
      end

    near_misses() ++ base
  end

  @spec near_misses() :: [event_record()]
  defp near_misses do
    [
      endpoint(%{
        pid: "p-a",
        event_type: "WRITE",
        object: "/tmp/no-delete.data",
        time: 1_638_338_410_000,
        sequence: "n1"
      }),
      endpoint(%{
        pid: "p-a",
        event_type: "READ",
        object: "/tmp/no-delete.data",
        time: 1_638_338_420_000,
        sequence: "n2"
      }),
      endpoint(%{
        pid: "p-a",
        event_type: "SEND",
        object: "10.1.2.10:9000",
        time: 1_638_338_430_000,
        sequence: "n3"
      }),
      endpoint(%{
        pid: "p-b",
        event_type: "WRITE",
        object: "/tmp/no-send.data",
        time: 1_638_338_440_000,
        sequence: "n4"
      }),
      endpoint(%{
        pid: "p-b",
        event_type: "READ",
        object: "/tmp/no-send.data",
        time: 1_638_338_450_000,
        sequence: "n5"
      }),
      endpoint(%{
        pid: "p-b",
        event_type: "DELETE",
        object: "/tmp/no-send.data",
        time: 1_638_338_460_000,
        sequence: "n6"
      }),
      endpoint(%{
        pid: "p-c",
        event_type: "WRITE",
        object: "/tmp/wrong-sender.data",
        time: 1_638_338_470_000,
        sequence: "n7"
      }),
      endpoint(%{
        pid: "p-d",
        event_type: "READ",
        object: "/tmp/wrong-sender.data",
        time: 1_638_338_480_000,
        sequence: "n8"
      }),
      endpoint(%{
        pid: "p-d",
        event_type: "DELETE",
        object: "/tmp/wrong-sender.data",
        time: 1_638_338_490_000,
        sequence: "n9"
      }),
      endpoint(%{
        pid: "p-e",
        event_type: "SEND",
        object: "10.1.2.11:9001",
        time: 1_638_338_485_000,
        sequence: "n10"
      })
    ]
  end

  @spec endpoint(map()) :: event_record()
  defp endpoint(attrs) do
    %{
      "pid" => attrs.pid,
      "event_type" => attrs.event_type,
      "object" => attrs.object,
      "time" => attrs.time,
      "sequence" => attrs.sequence
    }
  end

  @spec endpoint_object(integer()) :: term()
  defp endpoint_object(index) do
    case rem(index, 4) do
      0 -> "/tmp/file-#{index}.data"
      1 -> "10.1.#{rem(index, 200)}.#{rem(index, 50)}:#{2000 + index}"
      2 -> 5000 + index
      _ -> "/var/log/app-#{index}.log"
    end
  end

  @spec ip(integer()) :: String.t()
  defp ip(index), do: "10.#{rem(index, 200)}.#{rem(div(index, 3), 200)}.#{rem(index, 250)}"

  # Inserts items at deterministic 0-based positions without repeated list scans.
  @spec interleave_at([event_record()], [{non_neg_integer(), event_record()}]) :: [event_record()]
  defp interleave_at(records, insertions) do
    insertion_map = Map.new(insertions)

    {result, _index} =
      Enum.flat_map_reduce(records, 0, fn record, index ->
        case Map.fetch(insertion_map, index) do
          {:ok, extra} -> {[extra, record], index + 1}
          :error -> {[record], index + 1}
        end
      end)

    extras = for {pos, rec} <- insertions, pos >= length(records), do: rec
    result ++ extras
  end
end
