defmodule StreamingGraph.Testing.SyntheticAptRecords do
  @moduledoc """
  Generates synthetic endpoint and network NDJSON records shaped like the
  public APT-detection scenario (docs/ARCHITECTURE.md sections 2.3, 14.3).

  The generator is shape-controlled but varied: each regeneration picks a random
  seed (unless given) and produces benign noise plus exactly one planted
  exfiltration sequence and several near-misses. Determinism comes from the
  committed fixture files, not from the generator. The data is original (never
  copied from Quine sample data).
  """

  @type event_record :: map()
  @type metadata :: %{
          seed: integer(),
          planted_file: String.t(),
          endpoint_count: non_neg_integer(),
          network_count: non_neg_integer()
        }

  @endpoint_types ~w(WRITE READ DELETE SEND RECEIVE SPAWN OPEN CLOSE)
  @network_protos ~w(TCP UDP POP SMTP HTTP DNS)

  @default_planted_file "/tmp/miscellaneous.data"

  @doc "Returns the planted file/object path for a generated fixture."
  @spec planted_file() :: String.t()
  def planted_file, do: @default_planted_file

  @doc """
  Generates endpoint records plus metadata.

  Options:
  - `:seed` - integer seed (default: random); stored in metadata for re-recording
  - `:noise_count` - number of benign endpoint noise records (default: random 120..220)
  - `:planted_file` - planted exfil file/object path
  """
  @spec generate_endpoint(keyword()) :: %{records: [event_record()], metadata: metadata()}
  def generate_endpoint(options \\ []) do
    seed = Keyword.get_lazy(options, :seed, fn -> :erlang.unique_integer([:positive]) end)
    planted_file = Keyword.get(options, :planted_file, @default_planted_file)
    :rand.seed(:exsss, {seed, seed * 3 + 1, seed * 7 + 3})
    noise_count = Keyword.get(options, :noise_count, Enum.random(120..220))

    planted = planted_endpoint_records(planted_file)
    noise = endpoint_noise(noise_count)
    records = interleave_planted(noise, planted)

    %{
      records: records,
      metadata: %{
        seed: seed,
        planted_file: planted_file,
        endpoint_count: length(records),
        network_count: 0
      }
    }
  end

  @doc """
  Generates network records plus metadata.

  Options:
  - `:seed` - integer seed (default: random)
  - `:count` - number of network records (default: random 80..160)
  - `:planted_file` - recorded for metadata consistency
  """
  @spec generate_network(keyword()) :: %{records: [event_record()], metadata: metadata()}
  def generate_network(options \\ []) do
    seed = Keyword.get_lazy(options, :seed, fn -> :erlang.unique_integer([:positive]) end)
    count = Keyword.get(options, :count, Enum.random(80..160))
    planted_file = Keyword.get(options, :planted_file, @default_planted_file)
    :rand.seed(:exsss, {seed + 99, seed * 5 + 2, seed * 11 + 5})

    records =
      for index <- 1..count do
        %{
          "src_ip" => ip(index + rand(0, 20)),
          "src_port" => 20_000 + rem(index * pick([37, 41, 53, 59]) + rand(0, 50), 20_000),
          "dst_ip" => ip(index + 500 + rand(0, 20)),
          "dst_port" => 1000 + rem(index * pick([13, 17, 19, 23]) + rand(0, 30), 9_000),
          "proto" => pick(@network_protos),
          "detail" => maybe_detail(index),
          "time" => 1_638_338_400_000 + index * rand(500, 2_000),
          "sequence" => Integer.to_string(index + rand(0, 5))
        }
      end

    %{
      records: records,
      metadata: %{
        seed: seed,
        planted_file: planted_file,
        endpoint_count: 0,
        network_count: length(records)
      }
    }
  end

  @doc "Generates a paired endpoint+network fixture with shared seed/metadata."
  @spec generate_fixture(keyword()) :: %{
          endpoint: [event_record()],
          network: [event_record()],
          metadata: metadata()
        }
  def generate_fixture(options \\ []) do
    seed = Keyword.get_lazy(options, :seed, fn -> :erlang.unique_integer([:positive]) end)
    opts = Keyword.put(options, :seed, seed)
    endpoint = generate_endpoint(opts)
    network = generate_network(opts)

    %{
      endpoint: endpoint.records,
      network: network.records,
      metadata: %{
        seed: seed,
        planted_file: endpoint.metadata.planted_file,
        endpoint_count: endpoint.metadata.endpoint_count,
        network_count: network.metadata.network_count
      }
    }
  end

  @doc "Renders records as NDJSON."
  @spec to_ndjson!([event_record()]) :: String.t()
  def to_ndjson!(records) when is_list(records) do
    Enum.map_join(records, "\n", &Jason.encode!/1) <> "\n"
  end

  @doc "Asserts shape invariants for a generated endpoint fixture; raises on violation."
  @spec assert_endpoint_invariants!([event_record()], String.t()) :: :ok
  def assert_endpoint_invariants!(records, planted_file \\ @default_planted_file)
      when is_list(records) do
    file_events = Enum.filter(records, &(&1["object"] == planted_file))
    read = Enum.find(file_events, &(&1["event_type"] == "READ"))
    delete = Enum.find(file_events, &(&1["event_type"] == "DELETE"))
    writer = Enum.find(file_events, &(&1["event_type"] == "WRITE"))
    actor = read && read["pid"]
    send_ = actor && planted_send(records, actor, planted_file)

    if writer && read && delete && send_ && actor == delete["pid"] do
      :ok
    else
      raise "synthetic endpoint fixture missing planted exfil sequence for #{inspect(planted_file)}"
    end
  end

  defp planted_send(records, actor, planted_file) do
    Enum.find(
      records,
      &(&1["event_type"] == "SEND" and &1["pid"] == actor and &1["object"] != planted_file)
    )
  end

  # One planted exfiltration sequence shaped like the real scenario:
  # write by one process, read/delete/send by the same other process.
  defp planted_endpoint_records(planted_file) do
    base = 1_638_347_000_000 + rand(0, 5_000_000)
    writer = pick(["excel", "wordpad", "browser", "editor-#{rand(1, 99)}"])
    actor = pick(["ntclean", "svchost-clean", "agent-#{rand(1, 99)}"])
    dest = "10.1.#{rand(2, 200)}.#{rand(2, 200)}:#{rand(1024, 65_000)}"

    [
      endpoint(%{
        pid: writer,
        event_type: "WRITE",
        object: planted_file,
        time: base,
        sequence: Integer.to_string(rand(10_000, 90_000))
      }),
      endpoint(%{
        pid: actor,
        event_type: "READ",
        object: planted_file,
        time: base + rand(10_000, 500_000),
        sequence: Integer.to_string(rand(10_000, 90_000))
      }),
      endpoint(%{
        pid: actor,
        event_type: "DELETE",
        object: planted_file,
        time: base + rand(700_000, 1_500_000),
        sequence: Integer.to_string(rand(10_000, 90_000))
      }),
      endpoint(%{
        pid: actor,
        event_type: "SEND",
        object: dest,
        time: base + rand(500_000, 900_000),
        sequence: Integer.to_string(rand(10_000, 90_000))
      })
    ]
  end

  # Benign endpoint noise including near-misses (no delete, no send, wrong sender).
  defp endpoint_noise(count) do
    base =
      for index <- 1..count do
        pid =
          if(rem(index, 5) == 0,
            do: "proc-#{index}-#{rand(1, 999)}",
            else: 10_000 + index + rand(0, 99)
          )

        type = pick(@endpoint_types)
        object = endpoint_object(index)

        endpoint(%{
          pid: pid,
          event_type: type,
          object: object,
          time: 1_638_338_400_000 + index * rand(500, 3_000),
          sequence: Integer.to_string(index + rand(0, 10_000))
        })
      end

    near_misses() ++ base
  end

  defp near_misses do
    suffix = Integer.to_string(rand(100, 999))

    [
      endpoint(%{
        pid: "p-a-#{suffix}",
        event_type: "WRITE",
        object: "/tmp/no-delete-#{suffix}.data",
        time: 1_638_338_410_000,
        sequence: "n1-#{suffix}"
      }),
      endpoint(%{
        pid: "p-a-#{suffix}",
        event_type: "READ",
        object: "/tmp/no-delete-#{suffix}.data",
        time: 1_638_338_420_000,
        sequence: "n2-#{suffix}"
      }),
      endpoint(%{
        pid: "p-a-#{suffix}",
        event_type: "SEND",
        object: "10.1.2.10:9000",
        time: 1_638_338_430_000,
        sequence: "n3-#{suffix}"
      }),
      endpoint(%{
        pid: "p-b-#{suffix}",
        event_type: "WRITE",
        object: "/tmp/no-send-#{suffix}.data",
        time: 1_638_338_440_000,
        sequence: "n4-#{suffix}"
      }),
      endpoint(%{
        pid: "p-b-#{suffix}",
        event_type: "READ",
        object: "/tmp/no-send-#{suffix}.data",
        time: 1_638_338_450_000,
        sequence: "n5-#{suffix}"
      }),
      endpoint(%{
        pid: "p-b-#{suffix}",
        event_type: "DELETE",
        object: "/tmp/no-send-#{suffix}.data",
        time: 1_638_338_460_000,
        sequence: "n6-#{suffix}"
      }),
      endpoint(%{
        pid: "p-c-#{suffix}",
        event_type: "WRITE",
        object: "/tmp/wrong-sender-#{suffix}.data",
        time: 1_638_338_470_000,
        sequence: "n7-#{suffix}"
      }),
      endpoint(%{
        pid: "p-d-#{suffix}",
        event_type: "READ",
        object: "/tmp/wrong-sender-#{suffix}.data",
        time: 1_638_338_480_000,
        sequence: "n8-#{suffix}"
      }),
      endpoint(%{
        pid: "p-d-#{suffix}",
        event_type: "DELETE",
        object: "/tmp/wrong-sender-#{suffix}.data",
        time: 1_638_338_490_000,
        sequence: "n9-#{suffix}"
      }),
      endpoint(%{
        pid: "p-e-#{suffix}",
        event_type: "SEND",
        object: "10.1.2.11:9001",
        time: 1_638_338_485_000,
        sequence: "n10-#{suffix}"
      })
    ]
  end

  defp endpoint(attrs) do
    %{
      "pid" => attrs.pid,
      "event_type" => attrs.event_type,
      "object" => attrs.object,
      "time" => attrs.time,
      "sequence" => attrs.sequence
    }
  end

  defp endpoint_object(index) do
    case rem(index, 4) do
      0 -> "/tmp/file-#{index}-#{rand(1, 999)}.data"
      1 -> "10.1.#{rem(index, 200)}.#{rem(index, 50)}:#{2000 + index + rand(0, 20)}"
      2 -> 5000 + index + rand(0, 500)
      _ -> "/var/log/app-#{index}-#{rand(1, 99)}.log"
    end
  end

  defp ip(index), do: "10.#{rem(index, 200)}.#{rem(div(index, 3), 200)}.#{rem(index, 250)}"

  defp maybe_detail(index) do
    if rem(index, pick([3, 5, 7])) == 0, do: "meta-#{index}-#{rand(1, 999)}"
  end

  defp interleave_planted(noise, planted) do
    positions =
      planted
      |> Enum.with_index()
      |> Enum.map(fn {record, i} -> {min(length(noise), 30 + i * rand(15, 45)), record} end)

    interleave_at(noise, positions)
  end

  # Inserts items at 0-based positions without repeated list scans.
  defp interleave_at(records, insertions) do
    insertion_map =
      Enum.reduce(insertions, %{}, fn {pos, rec}, acc ->
        Map.update(acc, pos, [rec], &(&1 ++ [rec]))
      end)

    {result, _index} =
      Enum.flat_map_reduce(records, 0, fn record, index ->
        extras = Map.get(insertion_map, index, [])
        {extras ++ [record], index + 1}
      end)

    extras = for {pos, recs} <- insertion_map, pos >= length(records), rec <- recs, do: rec
    result ++ extras
  end

  defp pick(list), do: Enum.random(list)
  defp rand(min, max) when max >= min, do: Enum.random(min..max)
end
