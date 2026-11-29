defmodule StreamingGraph.ToolchainTest do
  use ExUnit.Case, async: true

  test "project declares Elixir 1.20.5 as the minimum" do
    requirement = Mix.Project.config()[:elixir]

    assert Version.match?("1.20.5", requirement)
    refute Version.match?("1.20.4", requirement)
  end

  test "OTP releases before 29 are rejected" do
    refute StreamingGraph.MixProject.otp_supported?("28")
    assert StreamingGraph.MixProject.otp_supported?("29")
  end
end
