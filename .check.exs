[
  ## Tools run in parallel; output streams one tool at a time. See `mix help check`.
  tools: [
    ## Not currently part of the `mix ci` gate; enable via their own follow-up
    ## tickets once the pre-existing findings are resolved.
    # Fails on unused mix.lock entries left over from removed dependencies.
    {:unused_deps, false},
    # Fails on security advisories (currently mint 1.11.0).
    {:hex_audit, false},

    ## The `ci` alias runs coverage instead of a plain test suite.
    {:ex_unit, false},
    {:coveralls, command: "mix coveralls", env: %{"MIX_ENV" => "test"}},

    ## Arguments previously spelled out in the `ci` alias, preserved here.
    {:credo, command: "mix credo --strict"},
    {:sobelow, command: "mix sobelow --config --exit --private --no-router --ignore Config.HTTPS"}
  ]
]
