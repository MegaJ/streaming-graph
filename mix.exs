defmodule StreamingGraph.MixProject do
  use Mix.Project

  @minimum_elixir_requirement "~> 1.20.5"
  @minimum_otp_release 29

  def project do
    ensure_otp_version!()

    [
      app: :streaming_graph,
      version: "0.1.0",
      elixir: @minimum_elixir_requirement,
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      test_coverage: [tool: ExCoveralls],
      deps: deps(),
      aliases: aliases(),
      usage_rules: usage_rules()
    ]
  end

  defp usage_rules do
    [
      # Keep AGENTS.md small (hard limit in this repo). Sync dependency usage
      # rules into OpenCode skills instead of inlining into AGENTS.md.
      skills: [
        location: ".opencode/skills",
        build: [
          "elixir-core": [
            description:
              "Use when writing or reviewing Elixir code. Covers Elixir/OTP idioms, " <>
                "pattern matching, error handling, processes, and testing conventions.",
            usage_rules: [:elixir, :otp]
          ],
          igniter: [
            description:
              "Use when running or writing Igniter-based code generators or project patching tasks.",
            usage_rules: [:igniter]
          ],
          "usage-rules": [
            description:
              "Use when configuring usage_rules or searching dependency docs with usage_rules tasks.",
            usage_rules: [:usage_rules]
          ]
        ]
      ]
    ]
  end

  @spec otp_supported?(String.t()) :: boolean()
  def otp_supported?(otp_release) when is_binary(otp_release) do
    String.to_integer(otp_release) >= @minimum_otp_release
  end

  defp ensure_otp_version! do
    otp_release = System.otp_release()

    unless otp_supported?(otp_release) do
      raise Mix.Error,
        message:
          "streaming_graph requires OTP #{@minimum_otp_release} or newer, but OTP #{otp_release} " <>
            "is running. Install OTP #{@minimum_otp_release} with mise and use `mise exec -- mix ...`."
    end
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
      preferred_envs: [
        ci: :test,
        coveralls: :test,
        "coveralls.html": :test,
        "coveralls.detail": :test
      ]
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
      {:usage_rules, "~> 1.1", only: [:dev, :test], runtime: false},
      # Engine dependencies (docs/ARCHITECTURE.md section 1.3).
      {:telemetry, "~> 1.0"},
      {:nimble_parsec, "~> 1.4"},
      {:jason, "~> 1.4"},
      {:stream_data, "~> 1.0", only: :test},
      {:excoveralls, "~> 0.18", only: :test},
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
        "usage_rules.sync --check",
        "coveralls",
        "credo --strict",
        "ex_dna --max-clones 0",
        "reach.check --arch --smells"
      ]
    ]
  end
end
