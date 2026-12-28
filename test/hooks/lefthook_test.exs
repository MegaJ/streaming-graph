defmodule StreamingGraph.HookConfigTest do
  use ExUnit.Case, async: true

  @lefthook Path.expand("../../lefthook.yml", __DIR__)
  @package_json Path.expand("../../package.json", __DIR__)

  test "pre-push hook runs format, Credo, and tests without a skip flag" do
    config = File.read!(@lefthook)

    assert config =~ "pre-push:"
    assert Enum.all?(~w(format credo test), fn name -> config =~ "    #{name}:" end)
    assert config =~ "mix format --check-formatted"
    assert config =~ "mix credo --strict"
    assert config =~ "mix test"
    refute config =~ "--no-verify"
  end

  test "pre-push format hook removes stale emacs lock symlinks before formatting" do
    config = File.read!(@lefthook)

    assert config =~ "name '.#*' -type l -exec rm -f {} +"
    assert config =~ "-prune"
    assert config =~ "mix format --check-formatted"
  end

  test "lefthook is a pnpm dev dependency installed by prepare" do
    package = Jason.decode!(File.read!(@package_json))

    assert get_in(package, ["devDependencies", "lefthook"]) =~ "^"
    assert get_in(package, ["scripts", "prepare"]) == "lefthook install"
    assert package["packageManager"] =~ ~r/^pnpm@/
    assert get_in(package, ["pnpm", "onlyBuiltDependencies"]) == ["lefthook"]
    refute Map.has_key?(package["scripts"], "postinstall")
  end
end
