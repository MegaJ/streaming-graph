defmodule StreamingGraph.MixProject do
  use Mix.Project

  @minimum_elixir_requirement "~> 1.20.5"
  @minimum_otp_release 29

  def project do
    ensure_otp_version!()

    [
      app: :streaming_graph,
      version: "0.0.0-dev",
      elixir: @minimum_elixir_requirement,
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      test_coverage: [tool: ExCoveralls],
      deps: deps(),
      aliases: aliases(),
      usage_rules: usage_rules(),

      # Documentation pipeline (preview locally via `mix docs`; publishing to
      # hex.pm is intentionally deferred — see docs/process.md).
      description:
        "A clean-room reimagining of a streaming graph engine on the BEAM: " <>
          "data arrives as a stream, nodes are processes, and standing queries " <>
          "fire as soon as a pattern completes.",
      source_url: "https://github.com/MegaJ/streaming-graph",
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => "https://github.com/MegaJ/streaming-graph"}
      ],
      docs: [
        main: "readme",
        logo: "logos/streaming-graph-logo.png",
        # Copy the logos directory into the doc output so the README's
        # repo-relative <img>/<source> paths resolve in `doc/` (file://,
        # and on a future hexdocs) exactly as they do on GitHub.
        assets: %{"logos" => "logos"},
        extras: ["README.md"]
      ]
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

    if !otp_supported?(otp_release) do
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
      # Elixir Vibe quality stack (Dialyzer excluded, per project convention).
      # ex_check runs the independent quality tools of the `ci` alias in
      # parallel via `mix check`.
      {:ex_check, "~> 0.17", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4", only: [:dev, :test], runtime: false},
      {:reach, "~> 2.0", only: [:dev, :test], runtime: false},
      {:ex_dna, "~> 1.0", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.0", only: [:dev, :test], runtime: false},
      {:jump_credo_checks, "~> 0.7", only: [:dev, :test], runtime: false},
      {:igniter, "~> 0.9", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false},
      {:quokka, "~> 2.13", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      # Engine dependencies (docs/ARCHITECTURE.md section 1.3).
      {:telemetry, "~> 1.0"},
      {:jason, "~> 1.4"},
      # Benchmarking stack (docs/BENCHMARKING.md). Runtime deps in dev/test:
      # benchee drives the repeatable suites under
      # test/streaming_graph/benchmark/, and eflame ships flamegraph.pl with
      # its shell scripts for flame-graph profiling.
      {:benchee, "~> 1.5", only: [:dev, :test]},
      {:eflame, "~> 1.0", only: [:dev, :test]},
      {:stream_data, "~> 1.0", only: :test},
      {:excoveralls, "~> 0.18", only: :test},
      # Documentation generation (`mix docs`, `mix hex.build`). Never a runtime
      # dependency of the engine; available in :test so the ex_check batch of
      # `mix ci` (which runs in the test env) can build the docs as a gate.
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      ci: [
        # Warnings fail fast before the parallel batch starts.
        "compile --warnings-as-errors",
        # Independent quality tools run in parallel via ex_check.
        "check",
        # Analysis tools ex_check doesn't know about stay sequential here.
        "ex_dna --max-clones 0",
        "reach.check --arch --smells"
      ],
      # Regenerates committed data fixtures first, then runs the suite against
      # the regenerated files (Jest -u style).
      fixtures: [
        "cmd mix test --only regenerate_fixtures",
        "cmd mix test"
      ]
    ]
  end
end
