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
| `jason`, `stream_data` documentation | Toolchain choices (architecture section 1.3) |
| https://hex.pm/packages/jump_credo_checks | Opinionated Credo checks in `.credo.exs` |
| https://lefthook.dev/ | Pre-push hook manager configuration |

## M6 value semantics (sg-zhn)

| Source | Used for |
| --- | --- |
| https://neo4j.com/docs/cypher-manual/25/expressions/string-operators | `+` implicitly converts a non-string operand with `toString()` when the other operand is a string (`docs/ARCHITECTURE.md` section 7). Quine's public pages do not state this behavior; confirm against a local run when one is available. |
| https://quine.io/reference/cypher/cypher-functions | `text.urlencode` percent-encodes quotes as well as reserved characters, and `toString` converts numbers and booleans; our `text.urlencode` uses `URI.encode_www_form/1` |

## Deliberately not adopted yet

- **Ash** — the MVP has an in-memory, process-per-node data model and no
  persistence (`docs/ARCHITECTURE.md` sections 2.2 and 5). Revisit when the
  persistence milestone lands.
- **Dialyzer** — explicitly excluded from the Elixir Vibe stack for this repo.

## M5a parser spike (sg-drf)

| Source | Used for |
| --- | --- |
| https://github.com/sunsided/decypher (decypher 0.6.1, licensed `EUPL-1.2 OR MIT OR Apache-2.0`; this repo uses it under the MIT option; pinned in `tools/cypher_ast_port/Cargo.toml`) | Rust Cypher parser used by the spike port; AST serialized with `serde` feature |
| https://crates.io/crates/decypher/0.6.1 | Version/feature/rust-version confirmation (edition 2024, rustc 1.94) |
| `docs/ARCHITECTURE.md` section 10.2 / 15 (M5a) | Tier-0 query fixtures and construct checklist |

### Build / install

- Port: `tools/cypher_ast_port/` (`cypher_ast_port` binary). Toolchain follows stable (`rustc stable`, minimal profile plus `rustfmt`) in `tools/cypher_ast_port/rust-toolchain.toml`.
- Build: `cargo build --manifest-path tools/cypher_ast_port/Cargo.toml` (debug binary at `tools/cypher_ast_port/target/debug/cypher_ast_port`).
- Protocol: 4-byte big-endian length-prefixed request/response frames over stdin/stdout (`Port.open({:spawn_executable, path}, [:binary, packet: 4])` shape). Requests are JSON objects: `{"op":"parse","query":"..."}` or `{"op":"analyze","query":"...","catalog":{"strict":true,"functions":[{"name":"id","min_args":1,"max_args":1}]}}`. Responses: `{"ok":true,"ast":...}` for parse, `{"ok":true}` for analyze, or `{"ok":false,"error":{"kind":"syntax|unsupported|semantic|internal|invalid_utf8","message":"...","span":{"start":N,"end":M},"diagnostics":[...]}}` (`span` and `diagnostics` are optional; semantic errors carry the analyzer diagnostics in `diagnostics`).

### Tier-0 fixture results (decypher 0.6.1)

Golden JSON: `test/fixtures/cypher_ast_port/*.json` (generated via the port; test compares port output to these files).

| Fixture | Result | Notes |
| --- | --- | --- |
| `tier0_ingest_endpoint_event` | parses | `MATCH`/`WHERE`/`AND`/`id()`/`idFrom()`/`$that.*`/`SET` property+label/`CREATE` chained edge |
| `tier0_ingest_network_event` | parses | string `+` inside `idFrom(...)` and in `SET` |
| `tier0_standing_query` | parses | comma-separated patterns, both edge directions, chains, `RETURN DISTINCT ... AS` |
| `tier0_enrichment_query` | parses | updated to use backticked `` `text.urlencode`(...) `` (unquoted dotted form still does not parse in decypher 0.6.1) |
| `construct_parameter_property_access` | parses | `$that.pid` |
| `construct_set_label` | parses | `SET n:Person` |
| `construct_chained_create` | parses | `CREATE (a)-[:R]->(b)-[:R]->(c)` |
| `construct_return_distinct_as` | parses | `RETURN DISTINCT id(n) AS nodeId` |
| `construct_string_plus` | parses | `"a" + ":" + "b"` |
| `construct_dotted_function_name` | parses | uses backticked `` `text.urlencode`("x") ``; unquoted dotted and plain `urlencode("x")` behavior noted below |

### Error quality

- Syntax errors include a message and byte span (`start`/`end`) in the decypher error; the port passes span through. Example: dotted-call failure reports `unexpected token '(' , expected clause` with a precise span at `(`. Good enough for diagnostics, but message text is parser-internal.

### M5a decision (backtick form)

- For the decypher parse path, accept backticked namespaced calls now: `` `text.urlencode`(...) `` is used in the tier-0 enrichment query and in the `construct_dotted_function_name` fixture/query.
- Unquoted dotted `text.urlencode(...)` is **not** parsed by decypher 0.6.1; this is tracked in [#75](https://github.com/MegaJ/streaming-graph/issues/75). No pre-parse shim was added in this spike.
- **Validation candidate (not adopted in spike):** decypher `sema::analyze_with` / catalog-based semantic validation is the intended direction for later work; this spike only validates parse + golden AST shape via the port.

### Fallback decision (historical note)

Earlier M5a exploration showed unquoted dotted calls failing; the adopted spike path uses backticks as above. If a future parser requires different forms, revisit normalization in M5b with an explicit decision recorded here.

## Persistence design (sg-k4j, `docs/domains/persistence.md`)

Public sources behind the serialization-security decision (never
`binary_to_term/2` on persisted data; JSON codec v1 behind a versioned,
checksummed envelope):

| Source | Used for |
| --- | --- |
| https://www.erlang.org/doc/system/secure_coding.html — Secure Coding Guidelines DSG-003 (atom exhaustion), DSG-011 (avoid `binary_to_term` on untrusted data even with `[:safe]`) | The rule that persisted payloads never go through the ETF decoder |
| https://www.erlang.org/doc/man/erlang.html (`binary_to_term/2`) | `[:safe]` semantics: prevents new atom/fun creation only; no decoded-size cap; "consider cryptographically signing it" for stored values |
| https://security.erlef.org/ — EEF Security Working Group, *Preventing atom exhaustion* and *Serialisation and deserialisation* | Best-practice framing for the persistence/envelope design |
| OTP ETF decoder advisory cluster published 2026 (EEF CNA): CVE-2026-116293 (`NEW(ER)_REFERENCE_EXT` heap overrun), CVE-2026-117642 (nested-fun stack exhaustion), CVE-2026-120961 (`FLOAT_EXT` OOB), CVE-2026-55737 (`LARGE_TUPLE_EXT` heap-pointer corruption), GHSA-54pw-5645-jh86 (`BIT_BINARY_EXT` crash) | VM-abort class that supervision/`try`/`[:safe]` cannot intercept; basis for excluding ETF decode of stored values |
| GHSA-grp7-v8xh-rj7h (elixir-grpc), GHSA-xxp9-7hp4-rqwp (elixir-grpc), GHSA-7c4r-cgf9-9jmq (hex_core) | Documented atom exhaustion, fun-materialization RCE, and compressed-ETF amplification (260 KB → 256 MiB) against code already using `[:safe]` |
| https://github.com/rabbitmq/rabbitmq-server — `rabbit_term_decoding` | Production precedent for bounded, whitelisted decoding of ETF-shaped payloads |
| https://hexdocs.pm/jason — `:keys` option warning | Atom-key decode as a runtime atom-creation DoS vector (JSON codec rules) |
| RocksDB documentation (https://rocksdb.org/) — WAL semantics, group commit, MultiGet, column families | Write-path durability model and adapter feature mapping (persistence.md sections 3.3, 10.2) |
| Quine documentation (quine.io) — supported store providers (RocksDB, Cassandra/Scylla) | Candidate store list (persistence.md section 10.4); behaviour only, no source read |
