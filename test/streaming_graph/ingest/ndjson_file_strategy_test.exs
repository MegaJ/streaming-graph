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

  test "streams lines across 64 KiB chunk boundaries with 1-based origins", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "large_lines.ndjson")
    blob = String.duplicate("x", 70_000)
    first_line = Jason.encode!(%{"blob" => blob})
    File.write!(path, first_line <> "\n" <> ~s({"after":true}\n))

    assert {:ok, items} = NDJSONFile.stream(%NDJSONFile{path: path})

    assert [
             {:record, "line 1", %{"blob" => ^blob}},
             {:record, "line 2", %{"after" => true}}
           ] = Enum.to_list(items)
  end

  test "yields a final line without a trailing newline", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "no_trailing_newline.ndjson")
    File.write!(path, ~s({"a":1}\n{"b":2}))

    assert {:ok, items} = NDJSONFile.stream(%NDJSONFile{path: path})

    assert [
             {:record, "line 1", %{"a" => 1}},
             {:record, "line 2", %{"b" => 2}}
           ] = Enum.to_list(items)
  end

  test "returns an error for a missing file" do
    assert {:error, :enoent} = NDJSONFile.stream(%NDJSONFile{path: "/nope/missing.ndjson"})
  end
end
