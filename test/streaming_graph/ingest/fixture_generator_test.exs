defmodule StreamingGraph.Ingest.FixtureGeneratorTest do
  @moduledoc """
  Regenerates the committed APT-detection NDJSON fixtures.

  Excluded from default runs; run explicitly with
  `mix test --only regenerate_fixtures` (or `mix fixtures`, which regenerates
  first and then runs the full suite against the regenerated files).
  """

  use ExUnit.Case, async: false

  alias StreamingGraph.Testing.SyntheticAptRecords

  @moduletag :regenerate_fixtures

  @endpoint_path "test/fixtures/apt_detection/endpoint.ndjson"
  @network_path "test/fixtures/apt_detection/network.ndjson"

  test "regenerates the committed APT detection NDJSON fixtures" do
    fixture = SyntheticAptRecords.generate_fixture()

    SyntheticAptRecords.assert_endpoint_invariants!(
      fixture.endpoint,
      fixture.metadata.planted_file
    )

    File.mkdir_p!(Path.dirname(@endpoint_path))
    File.write!(@endpoint_path, SyntheticAptRecords.to_ndjson!(fixture.endpoint))
    File.write!(@network_path, SyntheticAptRecords.to_ndjson!(fixture.network))

    assert File.exists?(@endpoint_path)
    assert File.exists?(@network_path)
    IO.puts("Regenerated APT detection fixtures (seed=#{fixture.metadata.seed})")
  end
end
