[
  ## Tools run in parallel; output streams one tool at a time. See `mix help check`.
  tools: [
    ## The curated `:hex_audit` tool (enabled by default, no config needed)
    ## fails `mix ci` when any locked dependency has a hex.pm security
    ## advisory; bump the flagged package in mix.lock immediately.

    ## The `ci` alias runs the suite with coverage (coveralls.json thresholds).
    ## `mix test --cover` prints the excoveralls report locally without
    ## POSTing it to coveralls.io, keeping the CI gate free of a network call.
    {:ex_unit, command: "mix test --cover", env: %{"MIX_ENV" => "test"}},

    ## Arguments previously spelled out in the `ci` alias, preserved here.
    {:credo, command: "mix credo --strict"},
    # Sobelow only activates inline `# sobelow_skip` false-positive annotations
    # when `--skip` is passed (nccgroup/sobelow README, "False Positives"); it
    # does not disable unannotated checks. The one annotation is on
    # `StreamingGraph.Ingest.NDJSONFile.stream/1`, which opens a caller-supplied
    # path by design (docs/ARCHITECTURE.md section 11.1).
    {:sobelow,
     command: "mix sobelow --config --exit --private --no-router --ignore Config.HTTPS --skip"}
  ]
]
