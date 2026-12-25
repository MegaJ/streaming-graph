[
  ## Tools run in parallel; output streams one tool at a time. See `mix help check`.
  tools: [
    ## Fails `mix ci` when any locked dependency has a hex.pm security
    ## advisory. Bump the flagged package in mix.lock immediately.
    {:hex_audit, true},

    ## The `ci` alias runs coverage instead of a plain test suite.
    {:ex_unit, false},
    {:coveralls, command: "mix coveralls", env: %{"MIX_ENV" => "test"}},

    ## Arguments previously spelled out in the `ci` alias, preserved here.
    {:credo, command: "mix credo --strict"},
    {:sobelow, command: "mix sobelow --config --exit --private --no-router --ignore Config.HTTPS"}
  ]
]
