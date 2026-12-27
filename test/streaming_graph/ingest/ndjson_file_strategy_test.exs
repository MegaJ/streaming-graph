defmodule StreamingGraph.Ingest.NDJSONFileStrategyTest do
  use ExUnit.Case, async: true

  alias StreamingGraph.Ingest.NDJSONFile

  @moduletag :tmp_dir

  test "streams decoded records with 1-based line origins", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "records.ndjson")
    File.write!(path, ~s({"a":1}\n\n{"b":2}\n{bad}\n))

    assert {:ok, items} = NDJSONFile.stream(%NDJSONFile{path: path})

    assert [
             {:record, "line 1", %{"a" => 1}},
             {:skip, "line 2"},
             {:record, "line 3", %{"b" => 2}},
             {:malformed, "line 4", reason}
           ] = Enum.to_list(items)

    assert reason =~ "%Jason.DecodeError"
  end

  test "returns an error for a missing file" do
    assert {:error, :enoent} = NDJSONFile.stream(%NDJSONFile{path: "/nope/missing.ndjson"})
  end
end
