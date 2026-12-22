# cypher_ast_port

Small Rust bridge used by `StreamingGraph.Cypher.Parser.DecypherPort`.

It is **not** a network service. Elixir spawns it as a local OS process and
talks to it over stdio using Erlang/Elixir port framing:

- request: 4-byte big-endian length + UTF-8 JSON payload
- response: 4-byte big-endian length + UTF-8 JSON payload

The process handles requests in a loop until stdin is closed (EOF), so a single
OS process can be reused for multiple parse/analyze calls.

## Operations

### `parse` (default)

Request:

```json
{"op":"parse","query":"MATCH (n) RETURN n"}
```

Success response:

```json
{"ok":true,"ast":{ "...": "decypher AST JSON" }}
```

### `analyze`

Request:

```json
{
  "op": "analyze",
  "query": "RETURN strId(\"x\")",
  "catalog": {
    "strict": true,
    "functions": [{"name":"strId","min_args":1,"max_args":1}]
  }
}
```

Success response:

```json
{"ok":true}
```

## Errors

Errors are returned as structured JSON (not crashes), for example:

```json
{
  "ok": false,
  "error": {
    "kind": "syntax",
    "message": "...",
    "span": {"start": 7, "end": 8}
  }
}
```

`kind` is one of: `syntax`, `unsupported`, `semantic`, `invalid_utf8`, `internal` (plus the
Elixir side may classify transport failures as `port`).

## Build

```bash
cargo build --manifest-path tools/cypher_ast_port/Cargo.toml
```

The debug binary is expected at `tools/cypher_ast_port/target/debug/cypher_ast_port`.
