[
  ## Tools run in parallel; output streams one tool at a time. See `mix help check`.
  tools: [
    ## The curated `:hex_audit` tool (enabled by default, no config needed)
    ## fails `mix ci` when any locked dependency has a hex.pm security
    ## advisory; bump the flagged package in mix.lock immediately.

    ## The `ci` alias runs coverage instead of a plain test suite.
    {:ex_unit, false},
    {:coveralls, command: "mix coveralls --warnings-as-errors", env: %{"MIX_ENV" => "test"}},

    ## Arguments previously spelled out in the `ci` alias, preserved here.
    {:credo, command: "mix credo --strict"},
    # --skip lets inline `# sobelow_skip ["Traversal.FileModule"]` annotations
    # apply; ingest opens a caller-supplied path by design (section 11.1).
    {:sobelow,
     command: "mix sobelow --config --exit --private --no-router --ignore Config.HTTPS --skip"}
  ]
]
