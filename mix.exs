defmodule StreamingGraph.MixProject do
  use Mix.Project

  def project do
    [
      app: :streaming_graph,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:crypto, :logger],
      mod: {StreamingGraph.Application, []}
    ]
  end

  def cli do
    [
      preferred_envs: [ci: :test]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_environment), do: ["lib"]

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Elixir Vibe quality stack (VibeKit minus Dialyzer, per project convention).
      {:ex_slop, "~> 0.4", only: [:dev, :test], runtime: false},
      {:reach, "~> 2.0", only: [:dev, :test], runtime: false},
      {:ex_dna, "~> 1.0", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.0", only: [:dev, :test], runtime: false},
      {:jump_credo_checks, "~> 0.7", only: [:dev, :test], runtime: false},
      {:vibe_kit, "~> 0.1", only: [:dev, :test], runtime: false},
      {:igniter, "~> 0.9", only: [:dev, :test], runtime: false},
      # Engine dependencies (docs/ARCHITECTURE.md section 1.3).
      {:nimble_parsec, "~> 1.4"},
      {:jason, "~> 1.4"},
      {:stream_data, "~> 1.0", only: :test},
      # Observability. PromEx.Plug needs Plug in the host project even though
      # this MVP exposes metrics via PromEx's standalone HTTP server.
      {:plug, "~> 1.20"},
      {:plug_cowboy, "~> 2.7"},
      {:prom_ex, "~> 1.12"}
    ]
  end

  defp aliases() do
    [
      ci: [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "test",
        "credo --strict",
        "ex_dna --max-clones 0",
        "reach.check --arch --smells"
      ]
    ]
  end
end
