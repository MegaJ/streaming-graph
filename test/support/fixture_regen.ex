defmodule StreamingGraph.Testing.FixtureRegen do
  @moduledoc """
  Small replay/regenerate helper for committed data fixtures.

  Default runs read committed fixtures (deterministic replay). Regeneration is
  explicit: set `REGENERATE_FIXTURES=1` (or `=name` / comma list) to re-record a
  fixture via a generator. This is intentionally small and dependency-free (a
  Jest `-u`/Polly-style pattern for generated data files).
  """

  @spec regenerate?(String.t()) :: boolean()
  def regenerate?(name) when is_binary(name) do
    case System.get_env("REGENERATE_FIXTURES") do
      nil -> false
      "" -> false
      "1" -> true
      "true" -> true
      "all" -> true
      value -> name in String.split(value, ",", trim: true)
    end
  end

  @doc """
  Reads `path` unless regeneration is requested for `name`; then generates,
  validates, writes, and returns the generated content/metadata.
  """
  @spec maybe_regenerate_ndjson!(String.t(), String.t(), (-> %{records: [map()], metadata: map()})) ::
          %{
            path: String.t(),
            records: [map()],
            metadata: map() | nil,
            regenerated: boolean()
          }
  def maybe_regenerate_ndjson!(name, path, generator)
      when is_binary(name) and is_binary(path) and is_function(generator, 0) do
    if regenerate?(name) do
      %{records: records, metadata: metadata} = generator.()
      content = Enum.map_join(records, "\n", &Jason.encode!/1) <> "\n"
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      write_meta!(path, metadata)
      %{path: path, records: records, metadata: metadata, regenerated: true}
    else
      records =
        path
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      %{path: path, records: records, metadata: read_meta(path), regenerated: false}
    end
  end

  @spec write_meta!(String.t(), map()) :: :ok
  defp write_meta!(path, metadata) do
    meta_path = path <> ".meta.json"

    File.write!(
      meta_path,
      Jason.encode!(Map.put(metadata, :generated_at, DateTime.utc_now() |> DateTime.to_iso8601()),
        pretty: true
      ) <> "\n"
    )

    :ok
  end

  @spec read_meta(String.t()) :: map() | nil
  defp read_meta(path) do
    meta_path = path <> ".meta.json"

    if File.exists?(meta_path) do
      meta_path |> File.read!() |> Jason.decode!()
    end
  end
end
