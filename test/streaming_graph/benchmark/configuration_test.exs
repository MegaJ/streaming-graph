defmodule StreamingGraph.Benchmark.ConfigurationTest do
  @moduledoc """
  Guards the benchmark tag convention from the test side: the default suite
  (and therefore `mix ci`) must never pay for benchmark suites, so both
  benchmark tags have to be excluded by default (docs/BENCHMARKING.md).
  """

  use ExUnit.Case, async: true

  # Exclude lists mix bare atoms (`:regenerate_fixtures`) and keyword pairs
  # (`benchmark: true`); normalize both shapes to `{tag, true}` so the
  # assertions below can treat them uniformly.
  test "the default suite excludes the tracking benchmark tag" do
    assert {:benchmark, true} in collect_excluded_tags()
  end

  test "the default suite excludes the one-shot decision benchmark tag" do
    assert {:benchmark_decision, true} in collect_excluded_tags()
  end

  # A bare atom excludes a tag regardless of its value, while a keyword pair
  # excludes only when the tag value is truthy; both mean "excluded" here.
  defp collect_excluded_tags do
    Enum.map(ExUnit.configuration()[:exclude], fn
      tag_atom when is_atom(tag_atom) -> {tag_atom, true}
      tag_pair when is_tuple(tag_pair) -> tag_pair
    end)
  end
end
