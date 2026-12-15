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

## M5a parser spike (sg-drf)

| Source | Used for |
| --- | --- |
| https://github.com/sunsided/decypher (decypher 0.6.1, MIT/EUPL-1.2/Apache-2.0; pinned in `tools/cypher_ast_port/Cargo.toml`) | Rust Cypher parser used by the spike port; AST serialized with `serde` feature |
| https://crates.io/crates/decypher/0.6.1 | Version/feature/rust-version confirmation (edition 2024, rustc 1.94) |
| `docs/ARCHITECTURE.md` section 10.2 / 15 (M5a) | Tier-0 query fixtures and construct checklist |

### Build / install

- Port: `tools/cypher_ast_port/` (`cypher_ast_port` binary). Pinned toolchain `rustc 1.94.0` (`tools/cypher_ast_port/rust-toolchain.toml`).
- Build: `cargo build --manifest-path tools/cypher_ast_port/Cargo.toml` (debug binary at `tools/cypher_ast_port/target/debug/cypher_ast_port`).
- Protocol: 4-byte big-endian length-prefixed request/response frames over stdin/stdout (`Port.open({:spawn_executable, path}, [:binary, packet: 4])` shape). Response JSON: `{"ok":true,"ast":...}` or `{"ok":false,"error":{"kind":"syntax|unsupported|internal|invalid_utf8","message":"...","span":{"start":N,"end":M}}}`.

### Tier-0 fixture results (decypher 0.6.1)

Golden JSON: `test/fixtures/cypher_ast_port/*.json` (generated via the port; test compares port output to these files).

| Fixture | Result | Notes |
| --- | --- | --- |
| `tier0_ingest_endpoint_event` | parses | `MATCH`/`WHERE`/`AND`/`id()`/`idFrom()`/`$that.*`/`SET` property+label/`CREATE` chained edge |
| `tier0_ingest_network_event` | parses | string `+` inside `idFrom(...)` and in `SET` |
| `tier0_standing_query` | parses | comma-separated patterns, both edge directions, chains, `RETURN DISTINCT ... AS` |
| `tier0_enrichment_query` | **fails** | fails on dotted function call `text.urlencode(...)` (`unexpected token '('`, expected clause at the call paren) |
| `construct_parameter_property_access` | parses | `$that.pid` |
| `construct_set_label` | parses | `SET n:Person` |
| `construct_chained_create` | parses | `CREATE (a)-[:R]->(b)-[:R]->(c)` |
| `construct_return_distinct_as` | parses | `RETURN DISTINCT id(n) AS nodeId` |
| `construct_string_plus` | parses | `"a" + ":" + "b"` |
| `construct_dotted_function_name` | **fails** | `text.urlencode("x")` fails same as above; plain `urlencode("x")` parses; backticked `` `text.urlencode`("x") `` parses |

### Error quality

- Syntax errors include a message and byte span (`start`/`end`) in the decypher error; the port passes span through. Example: dotted-call failure reports `unexpected token '(' , expected clause` with a precise span at `(`. Good enough for diagnostics, but message text is parser-internal.

### Fallback decision (M5a not fully passing)

M5a acceptance requires every tier-0 construct to parse. The dotted function-name form used by tier 0 (`text.urlencode(...)`) does **not** parse in decypher 0.6.1 (namespaced calls are not accepted as unquoted dotted identifiers in this position). This blocks the tier-0 enrichment query as written.

Options for M5b (decision needed before M5b implementation):
1. **Adapt query form**: use backticked namespaced calls `` `text.urlencode`(...) `` (parses today) or plain `urlencode(...)` and keep dotted-name support as a lowering alias. Requires confirming Quine-compatible dialect expectations.
2. **Patch/wrap parser**: pre-rewrite `text.urlencode(` / `text.urldecode(` etc. to a parseable form before sending to decypher, or carry a small fork/patch. Keeps external parser but adds a normalization layer.
3. **Fallback parser**: evaluate `open_cypher` / `libcypher-parser` / `nimble_parsec` per ARCHITECTURE section 10.

No new parser dependency added in this spike; decision recorded here for M5b.
