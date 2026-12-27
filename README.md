<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="logos/streaming-graph-logo-dark.png">
    <img src="logos/streaming-graph-logo.png" width="560" alt="streaming graph">
  </picture>
</p>

# StreamingGraph

A clean-room reimagining of a streaming graph engine on the BEAM: data arrives
as a stream, nodes are processes, and standing queries fire as soon as a pattern
completes. See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for the full
specification and milestone plan. The name "Quine" is deliberately not used.

## Setup

```bash
mix deps.get
pnpm install          # installs lefthook via the prepare script
bw prime              # required before any agent starts work
mix ci                # format check, tests, Credo, ExDNA, Reach
```

Elixir >= 1.20.5 and OTP >= 29 are required. JavaScript tooling (only used for
lefthook) is managed with `pnpm`; do not use `npm` or `npx`.

## Working here

- Work is tracked in `bw`; see [`AGENTS.md`](AGENTS.md) for the short rules.
- Work in small steps: one ticket, one worktree, one concern, one PR. Unrelated
  work such as observability gets its own PR.
- Push the branch or `main` as appropriate, open a PR when review is needed, and
  post review comments freely, then stop. Agents never merge unless explicitly
  instructed; the user normally merges on GitHub.
- Follow RED → GREEN → REFACTOR and run `mix ci` before pushing.
- Local observability: `scripts/observability up` / `urls` / `down`
  ([`docs/OBSERVABILITY.md`](docs/OBSERVABILITY.md)).

## License

MIT — see [`LICENSE`](LICENSE). Public design sources are listed in
[`SOURCES.md`](SOURCES.md).

The "streaming graph" name and logo are trademarks of Jenweil Yang. The logo is
provided for referential use only under
[`LicenseRef-StreamingGraph-Logo`](LICENSES/LicenseRef-StreamingGraph-Logo.txt).
