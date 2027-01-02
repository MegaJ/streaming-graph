defmodule StreamingGraph.Persistence.Codec.JSON do
  @moduledoc """
  JSON codec v1 for persisted payloads, declared as data.

  Every payload kind has a per-version schema in `@schemas`: a tree of type
  descriptors interpreted by the `encode_type/2` and `decode_type/2`
  interpreters. Migrating an older payload version to the active one walks
  `@converters`, so adding a version means adding one schema and one converter
  step, not scattered code (docs/domains/persistence.md section 9.4).

  Payload rules (section 9.3):

  - Map keys decode as strings only; runtime atoms come back only through
    `String.to_existing_atom/1`, so decoding never creates atoms.
  - Node ids use the canonical hex `NodeId.to_string/1` form — never
    `term_to_binary`.
  - `MapSet` encodes as a JSON array; structs encode as tagged maps
    (`{"__t": "node_state", ...}`); engine tuples encode as arrays, with
    data-carrying tag atoms (journal records, write operations, predicates)
    kept as the leading array element.
  - Values inside the Cypher value space (`:value`) tag 16-byte node ids as
    `{"__t": "node_id", "id": "<hex>"}`, because a 16-byte node id and a
    16-character string are both plain binaries to the BEAM. Value maps with a
    reserved `__t` key are rejected at the write boundary so only
    codec-produced tags exist on disk.
  - Floats must be finite: NaN/Inf are an error at the write boundary, since
    the BEAM does not produce them and a value that carries one is corrupt
    input.
  - Compiled regexes encode as source plus option atoms and are recompiled on
    decode; a plan therefore reloads instead of recompiling its queries, with
    the regex as the one rebuilt leaf dependency.
  - Decode is total: `{:ok, value} | {:error, :corrupt | :too_large |
    :unsupported_version}` — never raises.

  Known cost, accepted for v1 (section 9.3): JSON is 2-5x slower and 2-3x
  larger than a purpose-built binary codec; a future codec swap is a new
  envelope version, not an architectural change.
  """

  alias StreamingGraph.NodeId
  alias StreamingGraph.NodeState
  alias StreamingGraph.NodeSubpattern
  alias StreamingGraph.Persistence.Envelope
  alias StreamingGraph.StandingQuery
  alias StreamingGraph.StandingQuery.ChildSubpatternRequirement
  alias StreamingGraph.StandingQuery.Subpattern
  alias StreamingGraph.SubpatternReference
  alias StreamingGraph.SubpatternState

  require NodeId

  @active_version 1

  # ---------------------------------------------------------------------------
  # Schema declarations (as data, one per payload kind per version)
  # ---------------------------------------------------------------------------

  @half_edge {:tuple, [:direction, :string, :node_id]}
  @subscriber_key {:one_of, [:node_id, :atom]}
  @node_subpattern {:struct, NodeSubpattern,
                    [
                      node_id: :node_id,
                      subpattern_id: :string
                    ]}
  @subpattern_reference_key {:struct_key, SubpatternReference,
                             [
                               standing_query_id: :string,
                               subpattern_id: :string
                             ]}

  @node_state_v1 {:object,
                  [
                    last_seq: :integer,
                    node_state:
                      {:struct, NodeState,
                       [
                         node_id: :node_id,
                         properties: {:map, :string, :value},
                         labels: {:set, :string},
                         half_edges: {:set, @half_edge},
                         standing_query_states:
                           {:map, @subpattern_reference_key,
                            {:struct, SubpatternState,
                             [
                               subscribers:
                                 {:map, @subscriber_key, {:one_of, [@half_edge, :null]}},
                               subscribed_to: {:set, @node_subpattern},
                               answers_received:
                                 {:map,
                                  {:struct_key, NodeSubpattern,
                                   [node_id: :node_id, subpattern_id: :string]}, :boolean},
                               last_answers_sent: {:map, @subscriber_key, :boolean}
                             ]}}
                       ]}
                  ]}

  @write_op_v1 {:one_of,
                [
                  {:tagged_tuple, :set_property, [:string, :value]},
                  {:tagged_tuple, :add_label, [:string]},
                  {:tagged_tuple, :add_half_edge, [{:tuple, [:direction, :string, :node_id]}]}
                ]}

  @stream_source_v1 {:tuple, [:string, {:one_of, [:integer, {:tuple, [:integer, :integer]}]}]}

  @journal_record_v1 {:one_of,
                      [
                        {:tagged_tuple, :batch,
                         [
                           :integer,
                           :node_id,
                           {:list, @write_op_v1},
                           {:list, @stream_source_v1},
                           :integer
                         ]},
                        {:tagged_tuple, :ingest_watermark, [:integer, :string, :integer]}
                      ]}

  @local_predicate_v1 {:one_of,
                       [
                         {:tagged_tuple, :property_equals, [:string, :value]},
                         {:tagged_tuple, :property_is_null, [:string]},
                         {:tagged_tuple, :property_is_not_null, [:string]},
                         {:tagged_tuple, :property_matches_regex, [:string, :regex]},
                         {:tagged_tuple, :has_label, [:string]}
                       ]}

  @subpattern_v1 {:struct, Subpattern,
                  [
                    subpattern_id: {:nullable, :string},
                    local_predicates: {:list, @local_predicate_v1},
                    child_requirements:
                      {:list,
                       {:struct, ChildSubpatternRequirement,
                        [
                          direction: {:nullable, :direction},
                          edge_type: {:nullable, :string},
                          child_subpattern_id: {:nullable, :string}
                        ]}}
                  ]}

  @standing_query_v1 {:struct, StandingQuery,
                      [
                        standing_query_id: {:nullable, :string},
                        name: {:nullable, :string},
                        root_subpattern_id: {:nullable, :string},
                        result_name: {:nullable, :string},
                        subpatterns: {:map, :string, @subpattern_v1},
                        parent_subpattern_ids: {:map, :string, :string}
                      ]}

  @meta_v1 {:map, :string, {:one_of, [:string, :integer, :float]}}

  @schemas %{
    node_state: %{1 => @node_state_v1},
    journal_record: %{1 => @journal_record_v1},
    standing_query: %{1 => @standing_query_v1},
    meta: %{1 => @meta_v1}
  }

  @payload_kinds Map.keys(@schemas)

  # Version n -> n+1 converters over the decoded JSON representation. Empty
  # while only v1 exists; a new version adds its schema above and one
  # converter step here, and old payloads walk the chain on read.
  @converters %{1 => []}

  @typedoc "A schema type descriptor, declared as data."
  @type schema_type ::
          :string
          | :integer
          | :float
          | :boolean
          | :node_id
          | :direction
          | :atom
          | :value
          | :regex
          | :null
          | {:tuple, [schema_type()]}
          | {:list, schema_type()}
          | {:set, schema_type()}
          | {:nullable, schema_type()}
          | {:tagged_tuple, atom(), [schema_type()]}
          | {:struct, module(), keyword()}
          | {:struct_key, module(), keyword()}
          | {:map, schema_type(), schema_type()}
          | {:object, keyword()}
          | {:one_of, [schema_type()]}

  @typedoc "The stored payload kinds."
  @type payload_kind :: unquote(Enum.reduce(@payload_kinds, &{:|, [], [&1, &2]}))

  @typedoc "Why encoding refused a value."
  @type encode_error :: {:unencodable, String.t()}

  @typedoc "Why decoding refused an input."
  @type decode_error :: Envelope.error_reason()

  @doc "The codec version `encode/2` writes."
  @spec active_version() :: pos_integer()
  def active_version, do: @active_version

  @doc """
  Encodes `value` for `kind` and wraps it in the persistence envelope.

  Returns `{:error, {:unencodable, description}}` for anything the JSON value
  space cannot represent — NaN/Inf floats, pids, refs, functions, tuples in
  the Cypher value space, or value maps with non-string or reserved keys.
  """
  @spec encode(payload_kind(), term()) :: {:ok, binary()} | {:error, encode_error()}
  def encode(kind, value) when kind in @payload_kinds do
    with {:ok, json} <- encode_type(schema(kind, @active_version), value),
         {:ok, payload} <- encode_json(json) do
      Envelope.wrap(payload, version: @active_version)
    end
  end

  @doc """
  Verifies, unwraps, migrates, and decodes one stored record for `kind`.

  Never raises: malformed, truncated, or tampered input is `{:error, :corrupt}`,
  and a payload written by a newer codec is `{:error, :unsupported_version}`.
  """
  @spec decode(payload_kind(), binary()) :: {:ok, term()} | {:error, decode_error()}
  def decode(kind, record) when kind in @payload_kinds do
    with {:ok, {version, _flags, payload}} <- Envelope.unwrap(record),
         {:ok, json} <- parse_json(version, payload),
         {:ok, migrated} <- migrate_json(version, json) do
      decode_type(schema(kind, @active_version), migrated)
    end
  end

  # ---------------------------------------------------------------------------
  # Versioning: parse and migrate between declared versions
  # ---------------------------------------------------------------------------

  @spec schema(payload_kind(), pos_integer()) :: schema_type()
  defp schema(kind, version) do
    @schemas |> Map.fetch!(kind) |> Map.fetch!(version)
  end

  @spec encode_json(term()) :: {:ok, binary()} | {:error, encode_error()}
  defp encode_json(json) do
    {:ok, Jason.encode!(json)}
  rescue
    Jason.EncodeError -> {:error, {:unencodable, "payload failed JSON encoding"}}
    ArgumentError -> {:error, {:unencodable, "payload failed JSON encoding"}}
  end

  @spec parse_json(pos_integer(), binary()) :: {:ok, term()} | {:error, :corrupt}
  defp parse_json(version, payload) when version <= @active_version do
    case Jason.decode(payload) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, :corrupt}
    end
  end

  defp parse_json(_version, _payload), do: {:error, :unsupported_version}

  @spec migrate_json(pos_integer(), term()) :: {:ok, term()} | {:error, :corrupt}
  defp migrate_json(version, json) when version < @active_version do
    with {:ok, migrated} <- apply_converters(Map.fetch!(@converters, version), json) do
      migrate_json(version + 1, migrated)
    end
  end

  defp migrate_json(_version, json), do: {:ok, json}

  @spec apply_converters([function()], term()) :: {:ok, term()} | {:error, :corrupt}
  defp apply_converters(converters, json) do
    Enum.reduce_while(converters, {:ok, json}, fn converter, {:ok, current} ->
      case apply_converter(converter, current) do
        {:ok, converted} -> {:cont, {:ok, converted}}
        {:error, :corrupt} -> {:halt, {:error, :corrupt}}
      end
    end)
  end

  @spec apply_converter(function(), term()) :: {:ok, term()} | {:error, :corrupt}
  defp apply_converter(converter, json) do
    {:ok, converter.(json)}
  rescue
    _error -> {:error, :corrupt}
  end

  # ---------------------------------------------------------------------------
  # Encoding
  # ---------------------------------------------------------------------------

  @spec encode_type(schema_type(), term()) :: {:ok, term()} | {:error, encode_error()}

  defp encode_type(:null, nil), do: {:ok, nil}

  defp encode_type(:string, value) when is_binary(value), do: {:ok, value}

  defp encode_type(:integer, value) when is_integer(value), do: {:ok, value}

  defp encode_type(:float, value) when is_float(value) do
    if finite?(value), do: {:ok, value}, else: {:error, {:unencodable, "float must be finite"}}
  end

  defp encode_type(:boolean, value) when is_boolean(value), do: {:ok, value}

  defp encode_type(:node_id, value) do
    if NodeId.is_node_id(value),
      do: {:ok, NodeId.to_string(value)},
      else: {:error, {:unencodable, "expected a 16-byte node id"}}
  end

  defp encode_type(:direction, value) when value in [:outgoing, :incoming],
    do: {:ok, Atom.to_string(value)}

  defp encode_type(:atom, value)
       when is_atom(value) and not is_boolean(value) and not is_nil(value),
       do: {:ok, Atom.to_string(value)}

  defp encode_type(:regex, %Regex{} = value) do
    options = value |> Regex.opts() |> Enum.map(&Atom.to_string/1)

    {:ok,
     %{
       "__t" => "regex",
       "source" => Regex.source(value),
       "opts" => options
     }}
  end

  defp encode_type({:nullable, type}, value), do: encode_nullable(type, value)

  defp encode_type({:tuple, types}, value) when is_tuple(value) do
    encode_positional(Enum.zip(types, Tuple.to_list(value)), [])
  end

  defp encode_type({:tagged_tuple, tag, types}, value)
       when is_tuple(value) and tuple_size(value) == length(types) + 1 do
    if elem(value, 0) == tag do
      encode_positional(Enum.zip(types, tl(Tuple.to_list(value))), [])
      |> map_result(&[Atom.to_string(tag) | &1])
    else
      {:error, {:unencodable, "expected a #{tag} tuple"}}
    end
  end

  defp encode_type({:list, type}, value) when is_list(value) do
    encode_positional(Enum.zip(List.duplicate(type, length(value)), value), [])
  end

  defp encode_type({:set, type}, %MapSet{} = value) do
    encode_positional(
      Enum.zip(List.duplicate(type, MapSet.size(value)), MapSet.to_list(value)),
      []
    )
  end

  defp encode_type({:map, key_type, value_type}, value) when is_map(value) do
    encode_entries(Map.to_list(value), key_type, value_type)
  end

  defp encode_type({:object, fields}, value)
       when is_tuple(value) and tuple_size(value) == length(fields) do
    fields
    |> Enum.zip(Tuple.to_list(value))
    |> Enum.map(fn {{field, type}, field_value} -> {field, type, field_value} end)
    |> encode_named_fields(%{})
  end

  defp encode_type({:one_of, types}, value), do: encode_first_match(types, value)

  defp encode_type({:struct, module, fields}, value) do
    if is_struct(value, module) do
      fields
      |> Enum.map(fn {field, type} -> {field, type, Map.fetch!(value, field)} end)
      |> encode_named_fields(%{})
      |> map_result(&Map.put(&1, "__t", struct_tag(module)))
    else
      {:error, {:unencodable, "expected a #{inspect(module)} struct"}}
    end
  end

  # The Cypher value space: null, booleans, integers, finite floats, strings,
  # 16-byte node ids (tagged), lists, and string-keyed maps.
  defp encode_type(:value, value) when is_nil(value) or is_boolean(value) or is_integer(value),
    do: {:ok, value}

  defp encode_type(:value, value) when is_float(value) do
    if finite?(value), do: {:ok, value}, else: {:error, {:unencodable, "float must be finite"}}
  end

  defp encode_type(:value, value) when NodeId.is_node_id(value) do
    {:ok, %{"__t" => "node_id", "id" => NodeId.to_string(value)}}
  end

  defp encode_type(:value, value) when is_binary(value), do: {:ok, value}

  defp encode_type(:value, value) when is_list(value) do
    encode_positional(
      Enum.zip(List.duplicate(:value, length(value)), value),
      []
    )
  end

  defp encode_type(:value, value) when is_map(value) do
    if valid_value_map?(value) do
      encode_positional(
        Enum.zip(List.duplicate(:value, map_size(value)), Map.values(value)),
        []
      )
      |> build_value_map(value)
    else
      {:error,
       {:unencodable, "value map keys must be strings and may not use the reserved __t key"}}
    end
  end

  defp encode_type(:value, value),
    do:
      {:error, {:unencodable, "unsupported value type #{describe(value)}: cannot encode as JSON"}}

  defp encode_type(_type, value), do: {:error, {:unencodable, "no schema for #{describe(value)}"}}

  @spec encode_nullable(schema_type(), term()) :: {:ok, term()} | {:error, encode_error()}
  defp encode_nullable(_type, nil), do: {:ok, nil}
  defp encode_nullable(type, value), do: encode_type(type, value)

  @spec encode_positional([{schema_type(), term()}], [term()]) ::
          {:ok, [term()]} | {:error, encode_error()}
  defp encode_positional([], encoded), do: {:ok, Enum.reverse(encoded)}

  defp encode_positional([{type, value} | rest], encoded) do
    with {:ok, encoded_value} <- encode_type(type, value) do
      encode_positional(rest, [encoded_value | encoded])
    end
  end

  # Encodes named (field, type, value) triples into a JSON object keyed by
  # each field's string name: used for structs and for top-level records.
  @spec encode_named_fields([{atom(), schema_type(), term()}], %{String.t() => term()}) ::
          {:ok, %{String.t() => term()}} | {:error, encode_error()}
  defp encode_named_fields([], encoded), do: {:ok, encoded}

  defp encode_named_fields([{field, type, value} | rest], encoded) do
    with {:ok, encoded_value} <- encode_type(type, value) do
      encode_named_fields(rest, Map.put(encoded, Atom.to_string(field), encoded_value))
    end
  end

  # Encodes a (key, value) entry pair, threading encoded entries into a
  # JSON object keyed by each entry's JSON key.
  @spec encode_entries([{term(), term()}], schema_type(), schema_type()) ::
          {:ok, %{String.t() => term()}} | {:error, encode_error()}
  defp encode_entries(entries, key_type, value_type) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {key, value}, {:ok, encoded} ->
      with {:ok, json_key} <- encode_key(key_type, key),
           {:ok, json_value} <- encode_type(value_type, value) do
        {:cont, {:ok, Map.put(encoded, json_key, json_value)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @spec encode_key(schema_type(), term()) :: {:ok, String.t()} | {:error, encode_error()}
  defp encode_key(:string, key) when is_binary(key), do: {:ok, key}

  defp encode_key(:node_id, key) do
    if NodeId.is_node_id(key),
      do: {:ok, NodeId.to_string(key)},
      else: {:error, {:unencodable, "expected a 16-byte node id key"}}
  end

  defp encode_key(:atom, key) when is_atom(key) and not is_boolean(key) and not is_nil(key),
    do: {:ok, "atom:" <> Atom.to_string(key)}

  defp encode_key({:struct_key, module, fields}, key) do
    encode_type({:struct, module, fields}, key) |> encode_struct_key()
  end

  defp encode_key({:one_of, types}, key), do: encode_first_match(types, key)

  defp encode_key(_key_type, key),
    do: {:error, {:unencodable, "unsupported map key #{describe(key)}"}}

  @spec encode_struct_key({:ok, term()} | {:error, encode_error()}) ::
          {:ok, String.t()} | {:error, encode_error()}
  defp encode_struct_key({:ok, tagged_map}), do: {:ok, Jason.encode!(tagged_map)}
  defp encode_struct_key({:error, reason}), do: {:error, reason}

  @spec encode_first_match([schema_type()], term()) :: {:ok, term()} | {:error, encode_error()}
  defp encode_first_match([], value),
    do: {:error, {:unencodable, "no schema alternative matches #{describe(value)}"}}

  defp encode_first_match([type | rest], value) do
    case encode_type(type, value) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, _reason} -> encode_first_match(rest, value)
    end
  end

  # ---------------------------------------------------------------------------
  # Decoding (total: every failure is {:error, :corrupt})
  # ---------------------------------------------------------------------------

  @spec decode_type(schema_type(), term()) :: {:ok, term()} | {:error, :corrupt}

  defp decode_type(:null, nil), do: {:ok, nil}

  defp decode_type(:string, value) when is_binary(value), do: {:ok, value}

  defp decode_type(:integer, value) when is_integer(value), do: {:ok, value}

  defp decode_type(:float, value) when is_float(value), do: {:ok, value}

  defp decode_type(:boolean, value) when is_boolean(value), do: {:ok, value}

  defp decode_type(:node_id, value) when is_binary(value), do: decode_node_id(value)

  defp decode_type(:direction, value) when is_binary(value) do
    case value do
      "outgoing" -> {:ok, :outgoing}
      "incoming" -> {:ok, :incoming}
      _other -> {:error, :corrupt}
    end
  end

  defp decode_type(:atom, value) when is_binary(value), do: decode_existing_atom(value)

  defp decode_type(:regex, %{"__t" => "regex", "source" => source, "opts" => options})
       when is_binary(source) and is_list(options) do
    with {:ok, option_atoms} <- decode_regex_options(options) do
      compile_regex(source, option_atoms)
    end
  end

  defp decode_type({:nullable, type}, value), do: decode_nullable(type, value)

  defp decode_type({:tuple, types}, value)
       when is_list(value) and length(value) == length(types) do
    decode_positional(Enum.zip(types, value), [])
    |> map_result(&List.to_tuple/1)
  end

  defp decode_type({:tagged_tuple, tag, types}, value)
       when is_list(value) and length(value) == length(types) + 1 do
    if hd(value) == Atom.to_string(tag) do
      with {:ok, elements} <- decode_positional(Enum.zip(types, tl(value)), []) do
        {:ok, List.to_tuple([tag | elements])}
      end
    else
      {:error, :corrupt}
    end
  end

  defp decode_type({:list, type}, value) when is_list(value) do
    decode_positional(Enum.zip(List.duplicate(type, length(value)), value), [])
  end

  defp decode_type({:set, type}, value) when is_list(value) do
    with {:ok, elements} <-
           decode_positional(Enum.zip(List.duplicate(type, length(value)), value), []) do
      {:ok, MapSet.new(elements)}
    end
  end

  defp decode_type({:map, key_type, value_type}, value) when is_map(value) do
    decode_entries(Map.to_list(value), key_type, value_type)
  end

  defp decode_type({:object, fields}, value) when is_map(value) do
    if Map.keys(value) |> Enum.sort() == field_names(fields) |> Enum.sort() do
      decode_named(fields, value, [])
      |> map_result(&List.to_tuple/1)
    else
      {:error, :corrupt}
    end
  end

  defp decode_type({:one_of, types}, value), do: decode_first_match(types, value)

  defp decode_type({:struct, module, fields}, %{"__t" => tag} = value) do
    expected_keys = Enum.sort(["__t" | field_names(fields)])

    if tag == struct_tag(module) and Map.keys(value) |> Enum.sort() == expected_keys do
      decode_named(fields, value, [])
      |> map_result(&struct(module, Enum.zip(Keyword.keys(fields), &1)))
    else
      {:error, :corrupt}
    end
  end

  # The Cypher value space.
  defp decode_type(:value, value) when is_nil(value) or is_boolean(value) or is_number(value),
    do: {:ok, value}

  defp decode_type(:value, value) when is_binary(value), do: {:ok, value}

  defp decode_type(:value, value) when is_list(value) do
    decode_positional(Enum.zip(List.duplicate(:value, length(value)), value), [])
  end

  defp decode_type(:value, %{"__t" => "node_id", "id" => hex} = value)
       when map_size(value) == 2 do
    decode_node_id(hex)
  end

  defp decode_type(:value, %{"__t" => _tagged}), do: {:error, :corrupt}

  defp decode_type(:value, value) when is_map(value) do
    decode_positional(Enum.zip(List.duplicate(:value, map_size(value)), Map.values(value)), [])
    |> build_value_map(value)
  end

  defp decode_type(_type, _value), do: {:error, :corrupt}

  @spec decode_nullable(schema_type(), term()) :: {:ok, term()} | {:error, :corrupt}
  defp decode_nullable(_type, nil), do: {:ok, nil}
  defp decode_nullable(type, value), do: decode_type(type, value)

  @spec decode_positional([{schema_type(), term()}], [term()]) ::
          {:ok, [term()]} | {:error, :corrupt}
  defp decode_positional([], decoded), do: {:ok, Enum.reverse(decoded)}

  defp decode_positional([{type, json} | rest], decoded) do
    with {:ok, decoded_value} <- decode_type(type, json) do
      decode_positional(rest, [decoded_value | decoded])
    end
  end

  # Decodes named (field, type) pairs from a JSON object in field order.
  @spec decode_named([{atom(), schema_type()}], %{String.t() => term()}, [term()]) ::
          {:ok, [term()]} | {:error, :corrupt}
  defp decode_named([], _json_object, decoded), do: {:ok, Enum.reverse(decoded)}

  defp decode_named([{field, type} | fields], json_object, decoded) do
    with {:ok, decoded_value} <-
           decode_type(type, Map.fetch!(json_object, Atom.to_string(field))) do
      decode_named(fields, json_object, [decoded_value | decoded])
    end
  end

  # Decodes a (JSON key, JSON value) entry pair into a map keyed by the
  # schema's decoded key.
  @spec decode_entries([{String.t(), term()}], schema_type(), schema_type()) ::
          {:ok, %{term() => term()}} | {:error, :corrupt}
  defp decode_entries(entries, key_type, value_type) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {json_key, json_value}, {:ok, decoded} ->
      with {:ok, key} <- decode_key(key_type, json_key),
           {:ok, value} <- decode_type(value_type, json_value) do
        {:cont, {:ok, Map.put(decoded, key, value)}}
      else
        {:error, :corrupt} -> {:halt, {:error, :corrupt}}
      end
    end)
  end

  @spec decode_key(schema_type(), term()) :: {:ok, term()} | {:error, :corrupt}
  defp decode_key(:string, key) when is_binary(key), do: {:ok, key}

  defp decode_key(:node_id, key) when is_binary(key), do: decode_node_id(key)

  defp decode_key(:atom, "atom:" <> name) when is_binary(name), do: decode_existing_atom(name)

  defp decode_key({:struct_key, module, fields}, key) when is_binary(key) do
    with {:ok, json} <- parse_json(@active_version, key) do
      decode_type({:struct, module, fields}, json)
    end
  end

  defp decode_key({:one_of, types}, key), do: decode_first_match(types, key)

  defp decode_key(_key_type, _key), do: {:error, :corrupt}

  @spec decode_first_match([schema_type()], term()) :: {:ok, term()} | {:error, :corrupt}
  defp decode_first_match([], _value), do: {:error, :corrupt}

  defp decode_first_match([type | rest], value) do
    case decode_type(type, value) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, :corrupt} -> decode_first_match(rest, value)
    end
  end

  # ---------------------------------------------------------------------------
  # Shared helpers
  # ---------------------------------------------------------------------------

  # Rebuilds a string-keyed map from decoded values by zipping them with the
  # original keys; `Map.keys/1` and `Map.values/1` iterate one map in the same
  # order, so this restores every entry.
  @spec build_value_map({:ok, [term()]} | {:error, term()}, %{term() => term()}) ::
          {:ok, %{term() => term()}} | {:error, term()}
  defp build_value_map({:ok, decoded_values}, original_map) do
    {:ok, Map.new(Enum.zip(Map.keys(original_map), decoded_values))}
  end

  defp build_value_map({:error, reason}, _original_map), do: {:error, reason}

  @spec valid_value_map?(%{term() => term()}) :: boolean()
  defp valid_value_map?(value) do
    Enum.all?(Map.keys(value), &is_binary/1) and not Map.has_key?(value, "__t")
  end

  @spec decode_node_id(String.t()) :: {:ok, NodeId.t()} | {:error, :corrupt}
  defp decode_node_id(hex) do
    case NodeId.parse(hex) do
      {:ok, node_id} -> {:ok, node_id}
      {:error, :invalid_node_id} -> {:error, :corrupt}
    end
  end

  @spec decode_existing_atom(String.t()) :: {:ok, atom()} | {:error, :corrupt}
  defp decode_existing_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> {:error, :corrupt}
  end

  @spec decode_regex_options([String.t()]) :: {:ok, [atom()]} | {:error, :corrupt}
  defp decode_regex_options(options) do
    decode_positional(
      Enum.zip(List.duplicate(:atom, length(options)), options),
      []
    )
  end

  @spec compile_regex(String.t(), [atom()]) :: {:ok, Regex.t()} | {:error, :corrupt}
  # sobelow_skip ["DOS.Regex"]
  # The recompiled regex comes from a persisted plan that was already compiled
  # at standing-query registration, so its resource risk is the one the
  # registration path accepted; reload must not reject what registration
  # accepted (docs/domains/persistence.md section 8.3).
  defp compile_regex(source, options) do
    case Regex.compile(source, options) do
      {:ok, regex} -> {:ok, regex}
      {:error, _reason} -> {:error, :corrupt}
    end
  end

  @spec map_result({:ok, term()} | {:error, term()}, (term() -> term())) ::
          {:ok, term()} | {:error, term()}
  defp map_result({:ok, value}, fun), do: {:ok, fun.(value)}
  defp map_result({:error, reason}, _fun), do: {:error, reason}

  # The BEAM cannot construct an infinite float (arithmetic raises, the float
  # bit-syntax match rejects IEEE patterns), so every float is in range by
  # construction; NaN — which a future NIF- or port-sourced value could carry —
  # is the only detectable non-finite state (persistence.md section 9.3).
  @spec finite?(float()) :: boolean()
  defp finite?(value), do: value == value

  @spec describe(term()) :: String.t()
  defp describe(value) do
    cond do
      is_atom(value) -> ":#{value}"
      is_pid(value) -> "a process id"
      is_reference(value) -> "a reference"
      is_function(value) -> "a function"
      is_tuple(value) -> "a tuple"
      true -> inspect(value)
    end
  end

  @spec struct_tag(module()) :: String.t()
  defp struct_tag(module) do
    module |> Module.split() |> List.last() |> Macro.underscore()
  end

  @spec field_names(keyword()) :: [String.t()]
  defp field_names(fields), do: fields |> Keyword.keys() |> Enum.map(&Atom.to_string/1)
end
