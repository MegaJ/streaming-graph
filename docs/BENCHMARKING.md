# Benchmarking and profiling

Agent-facing guide for measuring stream-graph performance. The scope here is
**repeatable ExUnit benchmarks**: benchee for A/B measurement and eflame for
finding where time and memory go. This is not an observability guide — no
long-lived metrics, logs, or traces; those live in
[docs/OBSERVABILITY.md](OBSERVABILITY.md).

## Current state

**No benchmark suites exist yet.** This document ships with the scaffolding
(sg-r9y.1): the dependencies, the tag convention, and the recipes. The first
suites land with sg-r9y.2 (GitHub #54, decision benchmark for
`Node.evaluate_all_participating` message accumulation) and sg-r9y.3
(GitHub #175, tracking E2E ingest + exfiltration standing-query benchmark).

## Two benchmark purposes

Every benchmark suite serves exactly one of these purposes. Tag it
accordingly, run it accordingly, and retire it accordingly.

| | **Tracking** | **Decision** |
|---|---|---|
| Question | *How* does performance move across feature changes? | *Which* of these two designs is faster — settled once? |
| Lifetime | Permanent; stays in the repo | One-shot: posted, then deleted or promoted |
| Tag | `@moduletag :benchmark` | `@moduletag :benchmark_decision` |
| Command | `mix test --only benchmark` | `mix test --only benchmark_decision` |
| Output | benchee `:save` comparison files in `tmp/bench/` (git-ignored) | Numbers + recommendation in a comment on the GitHub issue/PR |
| End state | Lives on | **Delete** the suite (git history keeps the script), **or promote** it to tracking (drop `:benchmark_decision`, keep `:benchmark`) if it is cheap and directly guards the chosen strategy |

Neither kind accumulates a graveyard: a decision suite outlives its decision
is dead weight in the default-suite hygiene, and an unanswered decision
benchmark is unfinished work. If a one-shot A/B turns out to be worth keeping,
promotion is the only way it stays.

## Running

Benchmark suites live under `test/streaming_graph/benchmark/`, are marked
`async: false` (they hog the scheduler; parallelizing them skews the numbers),
and are excluded from the default suite and `mix ci` by the tag configuration
in `test/test_helper.exs`. Run them explicitly:

```sh
mix test --only benchmark                 # tracking suites
mix test --only benchmark_decision        # one-shot A/B suites
mix test --only benchmark test/streaming_graph/benchmark/<file>_test.exs
```

**Record sizes.** Suites scale their synthetic workloads through
`STREAMING_GRAPH_BENCH_*` environment variables. The default tier is
**[100, 1_000, 10_000] records**; override a tier from the shell when a
scenario needs more data than the default:

```sh
STREAMING_GRAPH_BENCH_MAX_RECORDS=100_000 mix test --only benchmark ...
```

Later suites define their own `STREAMING_GRAPH_BENCH_*` variables as their
workloads demand; the names are documented in each suite's `@moduledoc`.

## Adding a new benchmark scenario

1. **Build the workload.** Write a deterministic workload builder in
   `test/support/benchmark/` (analogous to the existing `test/support/`
   modules): it produces the records, graph setup, or standing queries the
   scenario feeds the engine. Keep it in support, not in the suite, so other
   scenarios can reuse it.
2. **Write the tagged suite.** Add
   `test/streaming_graph/benchmark/<scenario>_test.exs` with
   `@moduletag :benchmark` (tracking) or `@moduletag :benchmark_decision`
   (one-shot), `async: false`, benchee formatters, and the size tier from the
   `STREAMING_GRAPH_BENCH_*` variables it reads.
3. **Update this document.** If the scenario introduces new env variables or
   a different lifecycle answer than the table above, record that here.

<!-- Worked example: the first end-to-end recipe (builder + suite + doc
update) lands with sg-r9y.6 (one-shot/enrichment read-path benchmark), which
doubles as the worked example for this recipe. -->

## Profiling with eflame

benchee answers *which is faster*; eflame answers *where does the time (or
memory) go* inside one implementation. Profiling scripts live in `flames/`
(the first ones land with sg-r9y.5); a script runs the workload directly under
the tracer:

```elixir
# flames/<workload>.exs
# Traces the process that runs the fun and writes collapsed stacks to
# stacks.out (eflame's default output file; default mode
# :normal_with_children, which also traces locally spawned processes).
:eflame.apply(&Mod.under_test/1, [input])
```

Then render the collapsed stacks into a flame graph SVG:

```sh
deps/eflame/stack_to_flame.sh < stacks.out > flame.svg
```

(For many processes: `stacks_to_flames.sh stacks.out`, which emits one SVG
per traced PID.)

Things to know before trusting a flame graph:

- **Per-process vs whole-VM.** eflame traces via `erlang:trace/3`, so what it
  sees depends on the mode: `:normal` traces only the running process,
  `:normal_with_children` (the default) also traces locally spawned
  processes, and the `:with_seqs` variants additionally record interleave
  ordering across processes. Tracing is per-process — work done by unrelated
  processes in the VM does not show up unless they are in the traced tree.
- **Tracing overhead.** eflame's local-call tracing slows the traced process
  by an order of magnitude. Use flame graphs for *shape* (which functions
  dominate), not for absolute timings; keep benchee for the numbers.
- **No-Perl fallback.** `stack_to_flame.sh` needs Perl. When it is not
  available, `mix profile.tprof -- ...` gives a coarse time breakdown with no
  extra tooling.

## A/B protocol

When two implementations are compared (a decision benchmark, or a tracking
before/after):

1. **Same machine, same sizes.** Both runs on this machine, with the same
   `STREAMING_GRAPH_BENCH_*` values. Cross-machine numbers are not evidence.
2. **Back-to-back.** Run both variants in one sitting, interleaving the runs
   (benchee's `:parallel` or manual re-runs) so thermal/background drift hits
   both equally.
3. **Persist with benchee's `:save` option.** Configure the run with
   `save: [path: "tmp/bench/<name>.benchee", tag: "<variant>"]` (external term
   format, one tag per variant) so a later run can `load: [...]` and report
   the comparison directly. `tmp/` is git-ignored; numbers that matter get
   copied into the GitHub issue/PR comment.
4. **Respect BEAM warm-up.** First-run numbers are noisy: JIT-less BEAM
   warming, map set growth, scheduler spin-up. Benchee's own warm-up time
   helps; still distrust a single run, and re-run anything within 10–20% of a
   claimed difference before acting on it.
