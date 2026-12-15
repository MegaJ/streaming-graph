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

## M5a parser comparison spike (sg-0bn, open-cypher)

| Source | Used for |
| --- | --- |
| https://github.com/a-poor/open-cypher (`open-cypher` 0.5.0, Apache-2.0; pinned in `tools/cypher_ast_port_open_cypher/Cargo.toml`, `serde` feature) | Rust openCypher parser evaluated as an alternative to decypher for the M5a tier-0 spike |
| https://crates.io/crates/open-cypher/0.5.0 | Version/features/MSRV confirmation (serde feature, rust-version 1.88) |
| `docs/ARCHITECTURE.md` section 10.2 / 15 (M5a) | Tier-0 query fixtures and construct checklist (same matrix as decypher spike) |

### Build / install

- Port: `tools/cypher_ast_port_open_cypher/` (`cypher_ast_port_open_cypher` binary). Pinned toolchain `rustc 1.94.0` (`tools/cypher_ast_port_open_cypher/rust-toolchain.toml`), crate MSRV 1.88.
- Build: `cargo build --manifest-path tools/cypher_ast_port_open_cypher/Cargo.toml` (debug binary at `tools/cypher_ast_port_open_cypher/target/debug/cypher_ast_port_open_cypher`).
- Protocol: same 4-byte big-endian length-prefixed request/response frames over stdin/stdout as the decypher spike (`Port.open({:spawn_executable, path}, [:binary, packet: 4])`). Response JSON: `{"ok":true,"ast":...}` or `{"ok":false,"error":{"kind":"syntax|invalid_utf8","message":"...","span":{"start":N,"end":M}|null}}`.

### Tier-0 fixture results (open-cypher 0.5.0)

Golden JSON: `test/fixtures/cypher_ast_port_open_cypher/*.json` (generated via the port; ExUnit compares port output to these files).

| Fixture | Result | Notes |
| --- | --- | --- |
| `tier0_ingest_endpoint_event` | parses | |
| `tier0_ingest_network_event` | parses | |
| `tier0_standing_query` | parses | |
| `tier0_enrichment_query` | parses | **Key difference vs decypher 0.6.1:** dotted namespaced call `text.urlencode(...)` parses as written. |
| `construct_dotted_function_name` | parses | `text.urlencode("x")` parses as written (decypher 0.6.1 reported `unexpected token '('`). |
| `construct_parameter_property_access` | parses | `$that.pid` |
| `construct_set_label` | parses | `SET n:Person` |
| `construct_chained_create` | parses | `CREATE (a)-[:R]->(b)-[:R]->(c)` |
| `construct_return_distinct_as` | parses | `RETURN DISTINCT id(n) AS nodeId` |
| `construct_string_plus` | parses | `"a" + ":" + "b"` |

### Error quality

- Parse failures return structured diagnostics (`ParseErrors`/`Diagnostic`) with a primary byte span (`start`/`end`) and rendered message text; the port passes the primary span through as `error.span`. (Compared to decypher 0.6.1, which also provides byte spans; message formats differ.)

### Comparison / M5b recommendation (evidence)

- **decypher 0.6.1 (PR #71 / `sg-drf/m5a-decypher-spike`):** parses 8/10 fixtures; fails the tier-0 enrichment query and dotted-function construct because `text.urlencode(...)` is not accepted as written. Requires a dialect normalization/alias or parser change per SOURCES options.
- **open-cypher 0.5.0 (this spike):** parses 10/10 tier-0 fixtures as written, including dotted namespaced function calls. AST is serde-serializable (`serde` feature), so the existing Port+JSON golden-fixture approach remains viable.
- **Recommendation for M5b:** prefer evaluating `open-cypher` as the primary parser candidate because it satisfies the ARCHITECTURE tier-0 dotted-function requirement without query rewriting. Keep the parser behind `Cypher.Parser` behaviour, pin an exact version, and keep golden AST fixtures because the crate/AST is young and syntax-only (same risk posture as decypher). Confirm lowering coverage for the full tier-0 AST shape during M5b before committing.
- **Not evaluated here:** Java `opencypher/front-end` (reference/oracle only; heavier JVM/Scala runtime story) and `tm-cypher` (larger front-end/IR stack).
