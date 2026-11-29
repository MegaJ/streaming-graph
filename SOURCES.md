# Sources

The design in `docs/ARCHITECTURE.md` is a clean-room reimagining, not a copy of
Quine. No source code from `github.com/thatdot/quine` has been read or vendored.
Every public source used for a design decision is recorded here.

| Source | Used for |
| --- | --- |
| `docs/ARCHITECTURE.md` (local, authored for this project) | Scope, node/protocol model, module layout, milestones |
| Quine documentation site (`quine.io`) — Cypher differences, standing queries, ingest streams, core concepts, APT detection scenario | Behaviour only; no recipe YAML or sample data copied |
| https://quine.io/reference/rest-api/?av=v2#/ | Public REST API reference; REST API is out of MVP scope (`docs/ARCHITECTURE.md` section 2.2) |
| openCypher project — language spec, grammar, TCK (Apache-2.0) | Parser/planner conformance; license notices live beside any copied material |
| `nimble_parsec`, `jason`, `stream_data` documentation | Toolchain choices (architecture section 1.3) |
| https://github.com/elixir-vibe/vibe_kit and https://hex.pm/packages/vibe_kit | Quality stack (`mix ci`, Credo, ExDNA, ExSlop, Reach); Dialyzer deliberately removed |
| https://hex.pm/packages/jump_credo_checks | Opinionated Credo checks in `.credo.exs` |
| https://hexdocs.pm/prom_ex/1.12.0/ | Standalone PromEx metrics server configuration |
| https://lefthook.dev/ | Pre-push hook manager configuration |

## Deliberately not adopted yet

- **Ash** — the MVP has an in-memory, process-per-node data model and no
  persistence (`docs/ARCHITECTURE.md` sections 2.2 and 5). Revisit when the
  persistence milestone lands.
- **Dialyzer** — explicitly excluded from the Elixir Vibe stack for this repo.
