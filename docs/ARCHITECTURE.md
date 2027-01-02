# ARCHITECTURE.md

Working title: **StreamingGraph** (rename freely; do not use the name "Quine").

An Elixir/BEAM streaming graph engine. Data arrives as a stream, is written into a graph where every node is a lightweight process, and *standing queries* (persistent graph patterns) fire as soon as a pattern completes, regardless of arrival order. Ad hoc ("one-shot") queries run against the same graph.

This document is written for a coding agent. Work milestone by milestone (section 15). Run the tests after every change. When something here is ambiguous, stop and ask rather than guessing.

---

## 1. Ground rules

### 1.1 Legal and clean-room

- The project is licensed **MIT**. Every source file is original work or comes from a permissively licensed dependency.
- The design is inspired by Quine (thatDot), which is MIT with the Commons Clause. We do **not** copy its code, structure, UI, recipes, or sample data.
- **Do not fetch or read source code from `github.com/thatdot/quine`.** Design from the public documentation only (section 17).
- Do not copy recipe YAML into the repository; write our own queries. The published sample data (the endpoint and network JSON files linked from the APT detection recipe page) is the best acceptance test and **should be used**: fetch it explicitly with `mix streaming_graph.fetch_sample_data` (URLs taken from the recipe page) into the git-ignored `tmp/sample_data/` directory. Tests that consume it must be opt-in with `@tag :external_data` and excluded from the default test suite (section 14.3). We found no license statement for that data, so never commit it or ship it in the package. Also keep a synthetic generator for CI runs without network access.
- Keep a `SOURCES.md` listing every public document each design decision came from.
- Material copied from the openCypher project (grammar, TCK scenarios) is Apache-2.0. Keep its license notice next to anything copied.
- Do not use the trademark "Quine" in names, package names, or UI.

### 1.2 Naming and style

- **Spell out every name.** No abbreviations in variable, function, module, or message names. Write `standing_query`, `subpattern`, `neighbor_id`, `node_state`, never `sq`, `sub`, `nbr`, `ns`.
- Every function has a function comment. Public functions use `@doc` (examples are optional but helpful when they clarify behavior). Private functions (`defp`) start with a `#` comment that explains what it does and why, in the style of John Ousterhout's deep-module comments; `@doc` is not used on private functions, so the comment must carry the explanation.
- Message tags are fully descriptive atoms, e.g. `:subpattern_answer_changed`.
- Edge types, labels, and property keys are **strings**, never atoms, because they come from user input (atoms are never garbage collected).
- Pure functions return `{new_state, outgoing_messages}`; processes do the sending. Keep logic out of `handle_*` callbacks.
- Typespecs on every public function. `mix format` clean and `mix ci` green (compile with warnings as errors, format check, tests, strict Credo, ExDNA, Reach). Dialyzer is deliberately excluded from this repo.

### 1.3 Toolchain

- Elixir >= 1.20.5, OTP >= 29.
- Dependencies: `jason` (JSON), `stream_data` (property tests, test only), plus the existing Elixir Vibe quality stack (`mix ci`; Dialyzer excluded). A Rust toolchain is needed to build the `decypher` parser Port (section 10). `decypher` is the only parser; the `Cypher.Parser` behaviour is the seam for replacing it, and no fallback parser is maintained (GitHub #88).
- No persistence in the MVP. Everything is in memory.

---

## 2. Scope

### 2.1 MVP: in

- Nodes as processes with properties, labels, and directed typed edges, all in memory.
- Deterministic node identity via an `idFrom` function.
- A Cypher subset (grown in tiers, section 10), parsed by `decypher` run as a Port.
- **One-shot queries**, including ingest queries and result-enrichment queries.
- **Standing queries** in `DISTINCT_ID` mode over tree-shaped patterns.
- Ingest driven by an ingest query through source strategies (NDJSON file in M6; other file formats and stream sources later).
- Output of standing-query matches to a callback, optionally after an enrichment query.

### 2.2 MVP: out (do not build yet)

REST API, exploration UI, persistence/journals/snapshots, historical (time-travel) queries, recipes (YAML), Kafka and other ingest sources, clustering, `MULTIPLE_VALUES` mode, atomic property procedures (`int.add` and friends), Gremlin, LLM procedures.

### 2.3 MVP acceptance

A default-suite test ingests synthetic endpoint and network events (section 14.3), registers the exfiltration standing query, and observes **exactly one** match, for the correct file node. The enrichment query then creates `NEXT` edges and returns a URL-shaped string. The same assertion may be run manually against the published sample data as a local sanity check; the sample data is never downloaded by the default suite or committed.

---

## 3. Glossary

| Term | Meaning |
|---|---|
| node | A graph vertex, backed by one process. Always "exists" logically; state is created on first write. |
| node id | 16-byte binary derived from data by `idFrom`. String form is UUID-style. |
| half-edge | One endpoint's record of an edge: `{direction, edge_type, other_node_id}`. An edge is two half-edges, one on each endpoint. |
| physical graph | The stored data: nodes (processes) holding properties, labels, and half-edges. Contrast with the subscription graph, which is superimposed on it. |
| edge creation | Writing two half-edge records, one per endpoint, into the physical graph (section 6.1). A data change made by a caller — the query executor, an ingest, or an application. Not the same event as constructing the subscription graph. |
| subscription graph | The communication structure standing queries build on top of the physical graph: nodes create their own subscriptions by asking neighbors to keep them informed (`:subscribe_to_subpattern` casts, section 8.4). Never stored as graph data; it exists only as subscription state inside node processes and changes as queries register and answers change. |
| write operation | An idempotent change to one node's state (`set_property`, `add_label`, `add_half_edge`). |
| standing query | A registered, persistent pattern. Reports a match whenever the graph newly satisfies it. |
| subpattern | The part of a compiled standing query that one node is asked to satisfy. |
| child requirement | "Be connected by an edge of this direction and type to a node that satisfies this child subpattern." |
| root subpattern | The subpattern at the top of the tree. Its answer is the standing query's answer. |
| subscription | A node asking a neighbor to keep it informed of that neighbor's answer to a subpattern. |
| one-shot query | Any query served by the one-shot executor (section 9): lowered into a plan and run centrally, as opposed to a standing query, which is registered and evaluated incrementally by the nodes (section 8). The uses differ in how often they run: ad hoc queries are run and discarded; ingest queries run once per record of a stream; enrichment queries run once per match. All three are lowered once per invocation, and the plan is reused. |
| plan | The lowered form of a one-shot query: an ordered list of steps that transform bindings (section 9.3). |
| binding | One assignment of query variables to node ids while a query runs (section 9.1). The executor's currency between steps; bindings are transient and discarded when the query ends. |
| row | A result row: the `%{column => value}` map a projection hands to the caller (section 9.1). Nothing in the graph stores rows; state lives in nodes. |
| part | One slice of a query's clauses between `WITH` boundaries, as decypher splits them: a single-part query's full clause list; in a multi-part query an intermediate part ends in `WITH`, the final part in `RETURN`. |
| multi-part query | A query with two or more parts joined by `WITH`. A query with several `MATCH` clauses but no `WITH` is still one part. |
| anchor | The node id a variable is bound to before any expansion, from an `id(v) = ...` conjunct, or every live node (a scan). |
| conjunct | One of the `AND`-joined conditions of a `WHERE` clause. `WHERE a = 1 AND b = 2` has two conjuncts. |
| IR | Intermediate representation: normalized data between the parsed AST and the executors. |
| quiescence | No protocol message is in flight or being handled anywhere. Used by tests. |

---

## 4. Data model and node identity

- Property graph: nodes have **labels** (a set of strings), **properties** (string keys to values), and **directed, typed edges**.
- **Edges have no properties and no ids.** An edge is identified by (direction, edge type, endpoints). Creating the same edge twice is a no-op. There is at most one edge per (source, type, target). Data that belongs "on" an edge is modeled as an intermediate node (e.g. an event node between a process and a file).
- **There are no indexes.** Looking up a node by property value requires a scan. Nodes are found by computing their id.
- **Labels are not indexed either.** Matching by label alone is a scan.

### 4.1 `idFrom`

`idFrom(arg1, ..., argN)` accepts 1 to 16 arguments of any Cypher value and returns a node id. Same arguments, same id, always, on any machine.

Canonical encoding (a stable, version-independent format we define ourselves; do **not** use `:erlang.term_to_binary`):

- Prefix with the argument count.
- Each argument is a type tag byte followed by its payload: `null`, `true`, `false`, integer (tag + 8-byte big-endian signed, or a length-prefixed decimal string for big values), float (tag + 8-byte IEEE-754), string (tag + 4-byte length + UTF-8 bytes), list (tag + count + encoded elements), map (tag + count + entries **sorted by key bytes**).
- `1` and `1.0` and `"1"` therefore produce different ids.
- Hash with SHA-256 and keep the first 16 bytes.

String form: lowercase hex in 8-4-4-4-12 groups. Provide `NodeId.to_string/1` and `NodeId.parse/1`. Queries must accept a string-form id wherever a node id is compared, e.g. `id(n) = "1ca87b55-..."`.

Our ids will not equal Quine's. Never try to match them.

### 4.2 Modeling guidance (for writing queries and tests)

- Always pass a **type string first**: `idFrom("process", $that.pid)`, not `idFrom($that.pid)`, so different entity types never collide.
- Use identical type strings and fields across all streams that refer to the same entity.
- Never include values that change over time in an id.
- Model events as nodes. Hash the whole record to get duplicate-safe ingestion: `idFrom("endpoint_event", $that)`.

---

## 5. Process architecture

```
StreamingGraph.Application
├── StreamingGraph.Graphs                         (Registry: {graph_id, component} -> live resource)
└── StreamingGraph.Cypher.Parser.DecypherPort     (optional, configured; Cypher parser Port)

StreamingGraph.Graph.Supervisor (one per graph id; started by the host)
├── StreamingGraph.NodeRegistry                   (Registry, unique keys: node_id)
├── StreamingGraph.NodeSupervisor                 (DynamicSupervisor, restart: :temporary)
├── StreamingGraph.TaskSupervisor                 (DynamicSupervisor for the graph's delivery tasks)
├── StreamingGraph.StandingQuery.Registry         (ETS table, read-only for nodes)
├── StreamingGraph.StandingQuery.Manager          (GenServer)
└── StreamingGraph.InFlightCounter                (:atomics ref, for quiescence)
```

- **One GenServer per node**, started lazily on first message by `NodeRouter`. Starting races are handled by `start_link` returning `{:error, {:already_started, pid}}`.
- **`NodeRouter.send_to_node(graph_id, node_id, message)`** is the only way to address a node. It looks up or starts the process and does a `GenServer.cast`.
- Mailbox ordering is guaranteed only between one sender and one receiver. **The algorithm must be correct under any interleaving.** Never rely on global ordering.
- Node processes are `:temporary`. If one crashes, its state is lost; let tests fail loudly. (Persistence later makes this recoverable.)
- A `GenServer.call` is used only for reads (`:get_node_snapshot`) and for **direct** write batches from the executor, which returns `:ok` once the writes are applied (not once standing-query cascades finish). Propagated/cascade messages stay casts.

### 5.1 Quiescence (test support)

`InFlightCounter` is incremented when any protocol message is sent and decremented after the receiving node has finished handling it (including queueing its own outgoing messages first). `StreamingGraph.Testing.wait_for_quiescence/2` takes the graph id and polls that graph's counter until it reads zero.

### 5.2 Graph instances

One BEAM application can host multiple independent graph instances. Each instance owns a separate set of node processes and registries, its own standing-query ETS table, its own `StandingQuery.Manager`, and its own in-flight counter; nothing mutable is shared between them. The plan for this lives in GitHub issue #40 (agreed-plan comment, 2026-12-23).

Motivation:

- **Test isolation by construction.** Every suite that touches graph state starts a private instance and never sees another suite's nodes, standing queries, or in-flight messages. Standing-query suites then run with `async: true` instead of cross-suite cleanup.
- **Clean dynamic lifecycle.** `StreamingGraph.stop_graph/1` kills everything an instance owns at once, so teardown is one call rather than a per-suite cleanup convention that every suite must remember (see the leak described in issue #40).
- **Embedding.** A host application can run two independent graphs side by side (separate tenants or workloads).

#### Component lookup

`StreamingGraph.Graphs` is one atom-named `Registry` process mapping `{graph_id, component}` to that component's live resource (a pid, an ETS table ref, or an `:atomics` ref). Every public entry point takes the **graph id as its first argument**; callers resolve only the component they need through `Graphs.fetch_component/2` on each use and never store a resource in long-lived state. `Graphs.fetch_context/1` resolves all components into a `StreamingGraph.Graph.Context` struct from live registrations on each call, for whole-graph inspection and debugging. Per-graph processes are named with `:via` tuples built by `Graphs.via_tuple/2`, so no dynamic atoms are needed and `graph_id` can be any caller-supplied string (a UUID or display name).

#### Lifecycle

The library application starts no graph at boot: `StreamingGraph.Application` starts only `StreamingGraph.Graphs` (plus the optional configured `DecypherPort`). A host decides when a graph starts:

- **Dynamically:** `StreamingGraph.start_graph/1` starts a `StreamingGraph.Graph.Supervisor` under `StreamingGraph.Supervisor`, and `StreamingGraph.stop_graph/1` stops it. Starting an id that is already running — including one owned by a host supervision tree — returns `{:error, {:already_started, graph_supervisor_pid}}`. Stopping an unknown id returns `{:error, :not_running}`.
- **Declaratively:** the host puts `{StreamingGraph.Graph.Supervisor, graph_id}` in its own supervision tree; the host supervisor starts, restarts, and stops that graph. `StreamingGraph.stop_graph/1` does not reach into another supervisor and returns `{:error, :not_managed}` for such a graph, leaving it running.

Stopping a managed graph kills its supervisor: the graph's ETS table, its `:atomics` reference, and every node process it owns die with it.

#### Per graph vs shared

- **Per graph:** `NodeRegistry` (a registry process owning an unnamed `:public` ETS table keyed by `node_id` only, implementing the `:via` callbacks for node processes), `NodeSupervisor`, `TaskSupervisor` (the graph's delivery tasks run under it, so stopping a graph takes its in-flight deliveries down with it and graphs never share one task pool), `StandingQuery.Registry` (an unnamed `:public` ETS table owned by the per-graph registry process), `StandingQuery.Manager`, `InFlightCounter`, all supervised by that graph's `StreamingGraph.Graph.Supervisor`.
- **Shared across graphs:** `StreamingGraph.Graphs` (the atom-named directory registry) and the stateless decypher port (a single named server).

Per-graph processes are **never** registered under dynamic atoms. `NodeRegistry` is named `{:via, Registry, {StreamingGraph.Graphs, {graph_id, :node_registry}}}`, and its ETS table ref is registered in `Graphs` under `{graph_id, :node_table}`. Each node process is then named `{:via, StreamingGraph.NodeRegistry, {node_table, node_id}}`, so node keys are just `node_id`.

#### Ref resolution (phase 1)

Resolving one node pid takes two local ETS reads in the caller: one `Registry.lookup/2` in `StreamingGraph.Graphs` for `{graph_id, :node_table}`, then one `:ets.lookup/2` in that graph's node table for `node_id`. There is no GenServer hop on the hot path: the caller sends its message directly to the resolved pid. Nothing is cached long-term, so per-graph child restarts are trivially safe: a restarted component re-creates its state and the next lookup sees the fresh reference.

Phase 2 is deliberately deferred (issue #40): a `:heir` plus `:ets.give_away/3` hand-back handshake so table references stay stable across registry restarts. It lands only after the test migration is complete and the standing-query suites run with `async: true`.

#### Node ids

Node ids are unchanged by scoping. Each graph owns its own node-registry ETS table keyed by `node_id` alone, so two graphs can hold the same node id independently without interference.

#### Tests

Suites that touch graph state start a private instance with `ExUnit.start_supervised!` and pass its graph id to every entry point they call. `StreamingGraph.Testing.PrivateGraph` generates a graph id from a fixed per-suite prefix plus a random hash and starts the graph under ExUnit's per-test supervisor, so every test gets a fresh graph that dies with it and suites run with `async: true`. Only the application supervision test stays `async: false`. No default graph is started by the application or by `test/test_helper.exs`. `StreamingGraph.Testing.wait_for_quiescence/2` takes the graph id and reads that graph's in-flight counter.

---

## 6. Node state and write operations

```elixir
defmodule StreamingGraph.NodeState do
  @type node_id :: <<_::128>>
  @type direction :: :outgoing | :incoming
  @type half_edge :: {direction(), edge_type :: String.t(), other_node_id :: node_id()}

  defstruct [
    :node_id,
    properties: %{},                 # %{String.t() => value}
    labels: MapSet.new(),            # MapSet of String.t()
    half_edges: MapSet.new(),        # MapSet of half_edge()
    standing_query_states: %{}       # %{SubpatternReference.t() => SubpatternState}
  ]
end
```

Write operations (all idempotent, all return `:changed` or `:unchanged`):

```elixir
{:set_property, property_key, value}
{:add_label, label}
{:add_half_edge, {direction, edge_type, other_node_id}}
# later: {:remove_property, key}, {:remove_label, label}
```

Rules:

1. Apply an operation with `apply_write_operation(node_state, operation) :: {:changed, new_state} | :unchanged`.
2. **Only when the state actually changed**, re-evaluate standing queries (section 8). A replayed record that changes nothing must trigger no work.
3. Adding a half-edge that already exists is `:unchanged`. This is what makes edge creation idempotent.
4. `set_property` with the same value is `:unchanged`. Last write wins otherwise. (Mutable properties that can be overwritten with stale replays need versioning; out of scope for the MVP, document the limitation.)

Because operations are set-like (add to a map, add to a set), applying them in any order, any number of times, converges to the same state. This is the foundation for at-least-once ingestion.

### 6.1 Creating an edge

`CREATE (a)-[:EVENT]->(b)` sends two operations:

- to `a`: `{:add_half_edge, {:outgoing, "EVENT", b_id}}`
- to `b`: `{:add_half_edge, {:incoming, "EVENT", a_id}}`

There is no cross-node transaction. For a short time only one endpoint may hold its half-edge. Section 8.4 explains why standing queries stay correct anyway.

Creating an edge changes the **physical graph**: two half-edge records land in two node states, and any caller — the query executor, an ingest, an application — can make that change. It must not be conflated with constructing the **subscription graph** (section 8), which is superimposed on the physical graph and built by a distributed algorithm in which nodes create their own subscriptions through `:subscribe_to_subpattern` casts. Edge creation writes data; subscription construction only changes which protocol messages nodes send each other. "A standing query fired" and "an edge was created" are therefore independent events: a standing query observes the physical graph through the subscription graph, and creating an edge never constructs a subscription by itself.

One entry point delivers these operations:

- `NodeRouter.apply_edge(graph_id, {source_id, edge_type, target_id})` is synchronous: each half-edge is a direct write batch sent with `GenServer.call`, and the function returns `:ok` only after both endpoints applied theirs. The one-shot executor uses it, so a query (and therefore an ingest) returns only after its edges exist. Callers that do not need to know when the edge exists send the two `{:add_half_edge, _}` casts themselves through `send_to_node/3`, which stays asynchronous.

---

## 7. Values

Cypher values map to Elixir terms: `null` is `nil`, booleans, integers, floats, strings (binaries), lists, maps (string keys). A node reference in a query binding is its 16-byte node id. `id(node)` returns the node id; `strId(node)` returns its string form. JSON input (via `Jason`) already yields maps with string keys, which is the shape of `$that`.

Evaluation rules, implemented in `Cypher.Values` and `OneShot.Expression` (sections 9 and 10.6):

- **Missing property** is `null`. **Missing parameter** is an error, not data: the evaluator returns `{:error, {:missing_parameter, name}}`.
- **Three-valued logic.** A comparison or arithmetic operation with `null` yields `null`. `AND`, `OR`, `XOR`, and `NOT` follow Cypher: `null AND false` is `false`, `null OR true` is `true`, otherwise `null` propagates. `WHERE` keeps a binding only when the predicate is `true`.
- **Comparisons** (`=`, `<>`, `<`, `<=`, `>`, `>=`): two numbers compare numerically (integers and floats are interchangeable), two strings lexicographically, two booleans with `false < true`. Any other combination of types yields `null`, never an error.
- **Node ids.** A 16-byte node id equals its string form under `=` and `<>`: the string is parsed with `NodeId.parse/1`, and a string that is not a node id is simply not equal.
- **`+`**: two numbers add; two strings concatenate; a string and a number or boolean concatenate using the operand's text form (Neo4j's manual documents the same implicit `toString()` conversion); anything with `null` is `null`. Other arithmetic operators are tier 2.
- **Time values.** Sample `time` fields may be numbers or ISO-8601 strings. The comparison rules make `<` work for either, as long as one ingest stream uses one type consistently. Synthetic data uses integers.

---

## 8. Standing queries

The subscription protocol never writes graph data: nodes create their own subscriptions and exchange answers about the physical graph. (A standing query's outputs may later run an enrichment query, section 11, which writes edges through the executor like any other caller — that is a caller creating an edge, not the subscription protocol writing.) The distinction from edge creation is in section 6.1 and the glossary.

### 8.1 What is supported (MVP, `DISTINCT_ID` mode)

- Pattern must be **tree-shaped or linear**. No cycles.
- Edges must be directed, have exactly one type, not be aliased to a variable, and not be variable-length.
- `WHERE` supports only: comparisons of a property to a literal (`=`; extend to the others later), `IS NULL`, `IS NOT NULL`, regex match, and label checks from the pattern. Anything else is rejected with `{:error, %Cypher.Error{kind: :unsupported, message: description}}` (errors are described in section 10.1).
- Must `RETURN DISTINCT id(variable)` (or `strId(variable)`) of exactly one variable. That variable is the **root** of the compiled tree.

### 8.2 Compiled form

```elixir
defmodule StreamingGraph.StandingQuery do
  defstruct [
    :standing_query_id,
    :name,
    :root_subpattern_id,
    :result_name,                        # e.g. "fileId"
    subpatterns: %{},                    # %{subpattern_id => Subpattern}
    parent_subpattern_ids: %{}           # %{child_subpattern_id => parent_subpattern_id}
  ]
end

defmodule StreamingGraph.StandingQuery.Subpattern do
  defstruct [:subpattern_id, local_predicates: [], child_requirements: []]
end

defmodule StreamingGraph.StandingQuery.ChildSubpatternRequirement do
  defstruct [:direction, :edge_type, :child_subpattern_id]
end
```

Local predicates:

```elixir
{:property_equals, key, literal}
{:property_is_null, key}
{:property_is_not_null, key}
{:property_matches_regex, key, compiled_regex}
{:has_label, label}
```

Compilation steps: take the pattern graph (IR), choose the root (the variable named in `RETURN`), build a rooted tree by traversal, reject cycles, convert each vertex to a `Subpattern`, convert each pattern edge to a `ChildSubpatternRequirement` on the parent, with `direction` expressed **from the parent node's point of view** (`:incoming` means the edge points from the child into the parent).

Example (exfiltration pattern, rooted at `file`):

```
file
├─ incoming "EVENT" from write_event   (type = "WRITE")
├─ incoming "EVENT" from read_event    (type = "READ")
└─ incoming "EVENT" from delete_event  (type = "DELETE")
      └─ incoming "EVENT" from process
            └─ outgoing "EVENT" to send_event   (type = "SEND")
```

### 8.3 Per-node standing-query state

```elixir
# Key of NodeState.standing_query_states.
%SubpatternReference{standing_query_id: standing_query_id, subpattern_id: subpattern_id}

# Key of SubpatternState.subscribed_to and SubpatternState.answers_received.
%NodeSubpattern{node_id: node_id, subpattern_id: subpattern_id}

defmodule StreamingGraph.SubpatternState do
  defstruct [
    # who asked this node about this subpattern -> half-edge this node must hold back to them (nil = none required)
    subscribers: %{},
    # %NodeSubpattern{} entries this node has already asked
    subscribed_to: MapSet.new(),
    # latest answers received: %{%NodeSubpattern{} => boolean}
    answers_received: %{},
    # last answer this node sent to each subscriber: %{subscriber_id => boolean}
    last_answers_sent: %{}
  ]
end
```

### 8.4 Protocol messages (the entire vocabulary)

```elixir
{:register_standing_query, standing_query}

{:subscribe_to_subpattern,
 standing_query_id, subpattern_id, subscriber_id, required_half_edge_or_nil}
# "Tell me whether you satisfy subpattern_id, and keep telling me when it changes.
#  You only count as satisfying it if you hold required_half_edge pointing back at me."

{:subpattern_answer_changed,
 standing_query_id, subpattern_id, answering_node_id, satisfied?}
# "As of now my answer to your question is satisfied?."

{:standing_query_matched, standing_query_id, root_node_id}
# sent to the StandingQueryManager, which is a subscriber with required_half_edge nil
```

The receiver of `:subpattern_answer_changed` finds the parent subpattern via `standing_query.parent_subpattern_ids[subpattern_id]`, stores the answer under `{subpattern_id, answering_node_id}`, and re-evaluates the parent.

**Why half-edge timing does not matter.** A node answers "yes" to a subscriber only if its own local conditions hold, its child requirements are met, *and* it holds the reciprocal half-edge pointing back at the subscriber. If that half-edge has not arrived yet the answer is "no" (and nothing is sent, since "no" is the default). When the half-edge arrives later, the node's state changed, so it re-evaluates and sends "yes". The match fires when the last required piece lands, in whatever order the pieces arrive. This works because the logic is monotonic (facts are only added).

### 8.5 Evaluation algorithm

This is the core. It is a pure function: it takes node state and returns new node state plus messages to send.

```elixir
def evaluate_subpattern(node_state, standing_query, subpattern_id) do
  subpattern = Map.fetch!(standing_query.subpatterns, subpattern_id)

  subpattern_reference = %SubpatternReference{
    standing_query_id: standing_query.standing_query_id,
    subpattern_id: subpattern_id
  }

  # (1) Do this node's own properties and labels satisfy the subpattern?
  if local_predicates_hold?(node_state, subpattern) do
    evaluate_locally_matching_subpatterns(node_state, %{
      subpattern_reference: subpattern_reference,
      subpattern: subpattern
    })
  else
    # Local predicates do not hold, so children cannot satisfy this subpattern.
    # Still build notifications so a previous `true` answer can retract.
    build_notification_messages(node_state, subpattern_reference, false)
  end
end

defp evaluate_locally_matching_subpatterns(node_state, ctx) do
  %{subpattern_reference: subpattern_reference, subpattern: subpattern} = ctx

  # (2) Which neighbors could satisfy each child requirement?
  candidate_neighbors = candidate_neighbors(node_state, subpattern)

  # (3) Build subscription messages for candidate neighbors not asked before.
  {node_state, subscription_messages} =
    build_subscription_messages(node_state, %{
      subpattern_reference: subpattern_reference,
      candidate_neighbors: candidate_neighbors
    })

  # (4) Does every child requirement have a candidate whose latest answer is true?
  child_requirements_satisfied? =
    child_requirements_satisfied?(node_state, subpattern_reference, candidate_neighbors)

  # (5,6) Build answer-change messages for subscribers whose gated answer changed.
  {node_state, notification_messages} =
    build_notification_messages(node_state, subpattern_reference, child_requirements_satisfied?)

  {node_state, subscription_messages ++ notification_messages}
end
```

`build_notification_messages/3`:

```elixir
def build_notification_messages(node_state, subpattern_reference, subpattern_matches?) do
  %SubpatternReference{standing_query_id: standing_query_id, subpattern_id: subpattern_id} =
    subpattern_reference

  subpattern_state = fetch_subpattern_state(node_state, subpattern_reference)

  {updated_answers_sent, messages} =
    Enum.reduce(
      subpattern_state.subscribers,
      {subpattern_state.last_answers_sent, []},
      fn {subscriber_id, required_half_edge}, {answers_sent, messages} ->
        answer_for_subscriber =
          subpattern_matches? and half_edge_requirement_met?(node_state, required_half_edge)

        previously_sent_answer = Map.get(answers_sent, subscriber_id, false)

        if answer_for_subscriber == previously_sent_answer do
          {answers_sent, messages}
        else
          updated_messages =
            prepend_subscriber_answer(messages, %{
              subscriber_id: subscriber_id,
              standing_query_id: standing_query_id,
              subpattern_id: subpattern_id,
              root_node_id: node_state.node_id,
              answer_for_subscriber: answer_for_subscriber
            })

          {Map.put(answers_sent, subscriber_id, answer_for_subscriber), updated_messages}
        end
      end
    )

  {put_last_answers_sent(node_state, standing_query_id, subpattern_id, updated_answers_sent), messages}
end
```

Notes for implementers:

- "Never sent" is treated as `false`, so an unchanged `false` costs nothing.
- `half_edge_requirement_met?(node_state, nil)` is `true`. The manager is a subscriber with no requirement.
- `required_half_edge` in a subscription is the **reverse** of the child requirement: if the parent's requirement is `:incoming "EVENT"` from the neighbor, the neighbor must hold `{:outgoing, "EVENT", parent_node_id}`.
- The manager emits `{:standing_query_matched, ...}` handling: on each `false -> true` transition of the root answer, call the output callback once with `%{result_name => root_node_id}`. Open question: whether a later `true -> false -> true` should emit again (section 16).

### 8.6 When to call `evaluate_subpattern`

A node re-evaluates **only when its inputs changed**:

1. After any write operation returned `:changed`: for every `%SubpatternReference{}` the node participates in.
2. After storing an incoming `:subpattern_answer_changed`: for the parent subpattern.
3. After recording a new subscriber from `:subscribe_to_subpattern`: for that subpattern.
4. On `:register_standing_query` and on node start: for the root subpattern.

A node "participates" in its root subpattern always, and in any other subpattern only once someone has subscribed to it. Nodes nobody has asked about do no work.

### 8.7 Registration and existing data

- `StandingQuery.Manager.register/2` (the public `register_standing_query/2` calls it) stores the compiled query in `StandingQueryRegistry` (ETS) and sends `{:register_standing_query, standing_query}` to every live node (enumerate `NodeRegistry`).
- A node starting later reads all registered queries in `init/1` and evaluates the root subpattern.
- The root subpattern may have no local predicates (the file node in the exfiltration pattern has none). Then **every** node tries the root, subscribing to all of its neighbors for each child requirement. This is correct but wasteful. See section 16.

### 8.8 Known limits

- Monotonic by design for the MVP. Overwriting a property can flip an answer `true -> false`; the notification code already sends changes in both directions, but retraction of already-emitted matches is not specified. Do not build features that rely on it yet.
- Hub nodes (huge numbers of edges) cause many subscriptions. Out of scope.

---

## 9. One-shot queries

One-shot queries use the same parser as standing queries (section 10), but they have their own lowering, IR, and executor. The lowering reads the decypher AST and emits two different things:

- **`Expression` structs (section 10.6)** are the IR for a single scalar value: `$that.pid`, `n.time < 5`, `` `text.urlencode`(...) ``. They know nothing about bindings or steps.
- **The plan (section 9.3)** is the IR for the whole query: which variables bind to which node ids, which pattern edges must exist between bound nodes, which predicates hold, and what is written. Its `filter` and write steps contain `Expression` structs; the relationship goes one way.

The decypher AST is neither of those: it is the parser's output, and only the lowering modules read it. The standing-query normalizer emits `StandingQuery` structs for the distributed evaluator (section 8) instead. What the two lowerings share is the parser and the path, node, and relationship lowering (sg-zhn.4) — not the expression lowering.

### 9.1 Model

**Pull-based and stateless.** The executor's currency is the **binding**: one assignment of query variables to node ids, a plain map like `%{"file" => id, "write_event" => id}`. Execution starts from one empty binding — no variables bound — and builds bindings up: anchoring binds a variable to a node id, expanding binds a neighbor along a half-edge, filtering drops bindings whose expressions are not `true`, and the final **projection** turns each surviving binding into the output the caller sees, one result row (`%{column => value}`) per answer. Rows exist only at that boundary: nothing in the graph stores rows, because state lives in nodes — a binding is a transient value the executor carries between steps and discards when the query ends. (Cypher's specification calls these intermediate results records; we say bindings.)

Worked example, the enrichment query of section 10.2 with one match. Anchoring produces the single binding `%{"file" => <matched file id>}`. Expanding along the file's `EVENT` half-edges binds `write_event`, `read_event`, and `delete_event`; each expansion extends every binding once per matching half-edge, so the binding set becomes the cartesian product of the choices, and the chain through `process` and `send_event` extends each binding further. The time filters drop the combinations that do not hold, the `CREATE` writes the `NEXT` edges of each surviving binding, and the projection yields one `%{"url" => ...}` result row per surviving binding.

Every step maps each input binding to zero or more output bindings, so anchors and expands can produce cartesian products.

Node state is read with `NodeRouter.get_node_snapshot/2` through a **per-query snapshot cache**: the first read of a node in a query fetches its state, later reads in the same query reuse it, and each write the query issues refreshes the entry (section 9.4). Anchoring computes an id and reads nothing; a node process starts on the first read or write. Shared with the standing-query engine: `Evaluator.predicate_holds?/2` and `Evaluator.neighbor_ids/3` are the only functions that interpret `NodeState`.

### 9.2 Anchoring

- **Anchored:** a `WHERE` conjunct `id(variable) = <expression>` (either operand order) binds the variable to the node id the expression evaluates to. The expression may yield a 16-byte id or a string-form id.
- **Multiple anchors.** Every id-conjunct becomes its own anchor step (section 10.5), so a query can anchor any number of variables, and anchors on different variables accumulate into the same binding. Both ingest queries anchor three variables (section 10.2); the enrichment query anchors one.
- **Unanchored:** a variable with no id conjunct is bound by expanding from an already-bound neighbor along a pattern edge (section 10.5). A variable that is neither anchored nor reachable this way is a **scan**: every live node id from `NodeRegistry.list_node_ids/0` is bound in turn. Scans are allowed but log one `Logger.warning` per query execution, because they do not scale. (A scan covers only reified nodes; GitHub #96 tracks extending it to ids that should logically exist but have no node process yet.)
- `CALL recentNodes(count)` and `CALL recentNodeIds(count)` are later work.

### 9.3 Plan IR and operators

```elixir
defmodule StreamingGraph.OneShot.Plan do
  @moduledoc false
  defstruct steps: [], columns: []

  @type binding :: %{optional(String.t()) => term()}
  @type anchor :: {:node_id, StreamingGraph.Cypher.Expression.t()} | :scan

  @type step ::
          {:anchor, variable :: String.t(), anchor()}
          | {:expand, from_variable :: String.t(), direction, edge_type :: String.t(),
             to_variable :: String.t()}
          | {:filter, StreamingGraph.Cypher.Expression.t()}
          | {:set_property, variable :: String.t(), property_key :: String.t(),
             StreamingGraph.Cypher.Expression.t()}
          | {:set_label, variable :: String.t(), label :: String.t()}
          | {:create_edge, source_variable :: String.t(), edge_type :: String.t(),
             target_variable :: String.t()}
          | {:project, [{alias :: String.t() | nil, StreamingGraph.Cypher.Expression.t()}],
             distinct? :: boolean()}
end
```

| Step | Behavior |
|---|---|
| `anchor` | Evaluate the id expression once; every binding gains the variable, and anchors on different variables accumulate into one binding. A `:scan` anchor produces one binding per live node id and logs a warning. |
| `expand` | For each binding, read the `from_variable` snapshot and follow half-edges of the given direction and type (direction is from `from_variable`'s point of view). If `to_variable` is unbound, emit one binding per neighbor; if it is already bound, keep the binding only when the half-edge to that node exists. That second case is the cycle check. |
| `filter` | Keep the bindings where the expression evaluates to `true`. State-level structs (`Property`, `HasLabel`) read through the context's node-snapshot lookup; only `Function` structs dispatch to the pure catalog (section 10.6). |
| `set_property`, `set_label` | Write operations applied per section 9.5. Bindings are unchanged. |
| `create_edge` | For each binding, create the edge with `NodeRouter.apply_edge/2`. Bindings are unchanged. |
| `project` | Turn each binding into a result row: evaluate every item and pair it with its column name. A node value stays a 16-byte node id. `distinct?` removes duplicate rows. |

`columns` lists the output column names in order: the alias when present, otherwise the variable name, otherwise the expression's source text.

For an ingest query (section 10.2), where every variable is anchored, the plan reduces to a declarative mapping from record to writes. The endpoint ingest query lowers to, in shorthand (`idFrom(...)` and `$that.pid` here stand for the `Expression` structs of section 10.6):

```
%{
  bindings: %{
    "process" => idFrom("process", $that.pid),
    "event" => idFrom("endpoint_event", $that),
    "object" => idFrom("object", $that.object)
  },
  writes: [
    %{node: "process", labels: ["Process"], properties: %{"pid" => $that.pid}},
    %{node: "event", labels: ["EndpointEvent"],
      properties: %{"type" => $that.event_type, "time" => $that.time}},
    %{node: "object", labels: [], properties: %{"data" => $that.object}}
  ],
  edges: [
    {:create_edge, "process", "EVENT", "event"},
    {:create_edge, "event", "EVENT", "object"}
  ]
}
```

The struct is built once from the query text; the executor's fixed algorithm turns each binding into an id computation and each write into `NodeRouter.apply_write_operations/3` or `apply_edge/2` calls, once per record. Nothing is generated per record. The same plan struct also serves ad hoc queries, where walking order matters and the `expand` steps carry it.

### 9.4 Semantics

- Reads follow the Cypher visibility rule: a read observes every write the query issued before it, and never a write issued after it. The per-query snapshot cache holds the latest state the query has observed for each node — the first read fetches it, and each write the query issues (each per-node write batch, each applied edge) refreshes the entry. (The public docs describe the same rule; see section 16.)
- `CREATE` of an edge between two **bound** variables is an idempotent set-add. `CREATE` of a node (a pattern node that is not a bound variable, or one carrying labels or a property map) is rejected as unsupported in tier 0.
- Result-row order is unspecified; callers must not depend on it.
- Relationship uniqueness (Cypher forbids matching one relationship twice in a row) is not enforced: one edge may serve two `expand` steps of the same binding. Tree-shaped tier-0 queries are unaffected.
- Self-loops are allowed, as in standing queries.

### 9.5 Writes during a query

Each `set_property` or `set_label` step first evaluates its expression for every binding (reads). Consecutive `set_property` and `set_label` steps are then merged, so one `SET` clause costs one batch per node instead of one per item. The executor groups the resulting operations by node id **in binding order** and sends one direct write batch per node with `NodeRouter.apply_write_operations/3`. The executor continues once every batch is applied. The ack confirms that any standing-query cascades the writes triggered have been dispatched. Cascades are casts and continue asynchronously; they are never part of the executor's call tree. `create_edge` steps call `NodeRouter.apply_edge/2` once per binding, which is also synchronous.

---

## 10. Cypher front end

Goal: be compatible with the dialect Quine documents (openCypher v9 plus its documented differences), not invent a new language.

Checked against Quine's public Cypher pages (differences, enhancements, functions, procedures) and release notes: every Quine extension is a function, a procedure, a data-type or storage difference (maps and lists as property values), or a semantic rule. We found **no new grammar**. The one syntax-adjacent item is access to duration units (`duration.unit` and `duration["unit"]`), which uses ordinary property and subscript syntax. Bare relationship patterns used as booleans are, as far as we know, already part of openCypher's expression grammar; Quine's pages describe them as semantic support.

So we prefer an **existing parser** to produce the AST, and we write only the lowering from its output into our own AST structs. Keep `Cypher.Parser` a behaviour so implementations are swappable. Decision (M5a spike, landed): use **`decypher`** (github.com/sunsided/decypher): a Rust parser with a typed AST, source spans for errors, optional `serde` support, and an explicit "unsupported production" error instead of a panic. It is triple-licensed (EUPL-1.2, MIT, Apache-2.0); we use it under MIT. It is young and its AST is documented as unstable, so pin an exact version and keep golden-file tests. Run it as a Port that prints the AST as JSON. If `decypher` ever becomes unworkable, fallback candidates: `open_cypher` or `libcypher-parser` (C, Apache-2.0, beta). Avoid NIFs for parsing: a crash would take down the VM. Parsing is cheap and happens once per query, so Port overhead does not matter.

### 10.1 Pipeline

We do not define a complete Cypher AST of our own. The parser adapter returns the parser-native AST (`%Cypher.Parsed{}` holds the decypher JSON AST), and small lowering modules read exactly the shapes tier 0 needs and emit **our IR structs**. Anything a lowering module cannot represent must fail with `kind: :unsupported`; silently dropping a construct is a bug.

```
query text
  -> Cypher.parse/2                            -> %Cypher.Parsed{}    (decypher AST via the Port)
  -> Cypher.parse_and_lower_standing_query/2   -> %StandingQuery{}    (section 8)
  -> Cypher.parse_and_lower_one_shot_query/2   -> %OneShot.Plan{}     (sections 9.3 and 10.5)
  -> StandingQuery.Manager.register/2          (section 8.7)
  -> OneShot.Executor.run/3                    -> rows (section 9)
```

Every failure is `{:error, %Cypher.Error{}}`. `kind` is `:syntax` (the parser, with a byte span), `:semantic` (the parser's analysis against the function catalog, or a runtime error such as a missing parameter or an unknown function), `:unsupported` (lowering or execution met a construct outside the supported tier), `:port`, `:invalid_utf8`, or `:internal`. **Lower once, reuse the result.** Ingest lowers its query once per call and enrichment queries are lowered once at registration; `run_query/4` lowers on every call.

Each lowering module maps one AST kind to one IR kind: `Normalizer.Decypher.Expression` (expressions), `Normalizer.Decypher.Pattern` (paths, nodes, relationships), `Normalizer.Decypher` (standing queries), and `Normalizer.Decypher.OneShot` (plans). CI rejects duplicated code (`ex_dna --max-clones 0`), so new lowering reuses these modules instead of copying them.

### 10.2 Tier 0: the syntax the MVP needs

Three query shapes, written here in our own words (do not copy recipe text).

Ingest query, run once per record with `$that` bound:

```cypher
MATCH (process), (event), (object)
WHERE id(process) = idFrom("process", $that.pid)
  AND id(event) = idFrom("endpoint_event", $that)
  AND id(object) = idFrom("object", $that.object)
SET process:Process, process.pid = $that.pid,
    event:EndpointEvent, event.type = $that.event_type, event.time = $that.time,
    object.data = $that.object
CREATE (process)-[:EVENT]->(event)-[:EVENT]->(object)
```

A second ingest query uses string concatenation inside `idFrom`:

```cypher
MATCH (source), (destination), (event)
WHERE id(source) = idFrom("endpoint", $that.src_ip + ":" + $that.src_port)
  AND id(destination) = idFrom("endpoint", $that.dst_ip + ":" + $that.dst_port)
  AND id(event) = idFrom("network_event", $that)
SET source.address = $that.src_ip + ":" + $that.src_port, source:Endpoint,
    destination.address = $that.dst_ip + ":" + $that.dst_port, destination:Endpoint,
    event.proto = $that.proto, event.time = $that.time, event.detail = $that.detail,
    event:NetworkTraffic
CREATE (source)-[:NET_TRAFFIC]->(event)-[:NET_TRAFFIC]->(destination)
```

Standing query:

```cypher
MATCH (write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event),
      (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)
WHERE write_event.type = "WRITE" AND read_event.type = "READ"
  AND delete_event.type = "DELETE" AND send_event.type = "SEND"
RETURN DISTINCT id(file) AS fileId
```

Enrichment query, run once per match with the match bound to a parameter (named `that` by default, configurable):

```cypher
MATCH (writer)-[:EVENT]->(write_event)-[:EVENT]->(file)<-[:EVENT]-(read_event)<-[:EVENT]-(process),
      (file)<-[:EVENT]-(delete_event)<-[:EVENT]-(process)-[:EVENT]->(send_event)-[:EVENT]->(destination)
WHERE id(file) = $that.fileId
  AND write_event.type = "WRITE" AND read_event.type = "READ"
  AND delete_event.type = "DELETE" AND send_event.type = "SEND"
  AND write_event.time < read_event.time
  AND read_event.time < delete_event.time
  AND read_event.time < send_event.time
CREATE (write_event)-[:NEXT]->(read_event)-[:NEXT]->(send_event)-[:NEXT]->(delete_event)
WITH file, process, destination,
     "http://localhost/#" + `text.urlencode`("id(file)='" + strId(file) + "'") AS url
RETURN url
```

Construct checklist for tier 0:

- Clauses: `MATCH` (comma-separated patterns, unlabeled nodes, directed typed edges in both directions, chains), `WHERE` (`AND`, `=`, `<`, `IS NULL`), `SET` (comma-separated property and label items), `CREATE` (edge chains between bound variables), `WITH`, `RETURN [DISTINCT] ... [AS alias]`.
- Expressions: string and number literals, `$parameter`, property access (`$that.pid`, `event.type`), nested property access on parameters, string/number `+`, function calls with dotted names (`text.urlencode`), comparison operators, `id(variable)`, `strId(variable)`, `idFrom(...)`, `id(variable) = "uuid-string"`.
- Case-insensitive keywords; whitespace and line breaks anywhere between tokens.

Two notes on the checklist. First, decypher 0.6.1 parses a dotted function name only in its backtick-quoted form (`` `text.urlencode`(...) ``); the unquoted form is tracked as GitHub #75, so tier-0 queries and fixtures use the backticks. Second, `idFrom` accepts 1 to 16 arguments (section 4.1), and the default function catalog must declare exactly that arity.

### 10.3 Tiers after tier 0

- **Tier 1:** `OPTIONAL MATCH`, `UNWIND`, `ORDER BY`, `SKIP`, `LIMIT`, `REMOVE`, `DELETE`, `CALL ... YIELD`.
- **Tier 2:** list and map literals, comprehensions, `CASE`, `IN`, `=~`, `STARTS WITH`/`ENDS WITH`/`CONTAINS`, arithmetic, `AND`/`OR`/`XOR`/`NOT`, pattern predicates, aggregation.
- **Tier 3:** the rest of openCypher v9. Use the official grammar as a checklist and the openCypher TCK scenarios as conformance tests.

Quine-specific features are almost entirely **function and procedure names** (`idFrom`, `strId`, `text.urlencode`, `recentNodes`, ...), which parse as ordinary calls. The dialect differences live in the planner and executors, not in the grammar.

### 10.4 Planner rules (dialect behavior to implement)

- `WHERE` conjuncts that reference one variable become **local predicates** on that vertex. Conjuncts referencing several variables stay as `Filter` expressions (one-shot only; rejected in standing queries).
- A comma-separated `MATCH` forms one pattern graph with possibly several connected components.
- `SET x:Label` and `SET x.key = value` become write operations.
- Parameters `$name` are resolved from the `parameters` map passed to the executor.

### 10.5 Lowering rules for one-shot queries

The one-shot lowering (`Normalizer.Decypher.OneShot`) turns one query into a `OneShot.Plan` deterministically:

1. **Clause order.** decypher 0.6.1 splits a query's clauses into **parts** at `WITH` boundaries. A query with no `WITH` is one part, however many `MATCH`/`SET`/`CREATE` clauses it strings together — consecutive reading clauses are simply clauses of the same part, not "multi-part". **Multi-part** means two or more parts joined by `WITH`, each intermediate part ending in its `WITH`, the final part in `RETURN`. Lowering walks the clauses in source order, appending steps as it goes: a write clause first flushes the pending `MATCH` material (rules 5 and 6), a later `MATCH` contributes pending material again, and both shapes — one part, or `WITH`-joined parts — lower into one plan. Each `WITH` and the `RETURN` become one `project` step; a `WITH`'s `WHERE` becomes a `filter` after it. (decypher 0.6.1 rejects a `RETURN` anywhere but the end of a query, and a query that ends on a read clause with no `RETURN`; the lowering never sees either shape.) Worked examples for both shapes are in the `Normalizer.Decypher.OneShot` moduledoc and in the one-shot normalizer tests.

2. **Supported clauses.** `MATCH` (not `OPTIONAL`), `WHERE` on `MATCH` and on `WITH`, `SET`, `CREATE`, `WITH`, and `RETURN [DISTINCT]`. Every other clause (`UNWIND`, `MERGE`, `DELETE`, `REMOVE`, `CALL`, `ORDER BY`, `SKIP`, `LIMIT`, `RETURN *`, `FOREACH`, unions) is `:unsupported`.
3. **Patterns.** Every node in a `MATCH` or `CREATE` pattern must be named; an anonymous node is `:unsupported`. Labels in a `MATCH` pattern (`(n:Process)`) become the filter expression `%Expression.HasLabel{variable: "n", label: "Process"}` — a dedicated struct, not a catalog-function call (section 10.6). Property maps in patterns (`(n {a: 1})`), relationship variables, untyped or undirected relationships, and variable-length relationships are `:unsupported`. Each relationship becomes an edge `{left, right, direction_from_left, edge_type}` in the text order of its path.
4. **Anchors.** The `WHERE` conjuncts of a `MATCH` are split: each conjunct `id(v) = expr` or `expr = id(v)` whose variable `v` has no anchor yet becomes `{:anchor, v, {:node_id, expr}}`. All remaining conjuncts become `filter` steps.
5. **Expand order.** After the anchors, lowering runs a breadth-first search (BFS) over the not-yet-lowered edges: the queue starts with the edges adjacent to the anchors in pattern-text order, and each level dequeues every queued edge exactly once — with one bound endpoint the step discovers the other endpoint's binding (one binding per matching half-edge); with both endpoints bound it only checks the edge. Each outer pass visits one level: the inner loop drains the current level while building the next level, and each binding event enqueues the newly bound variable's ready edges, in text order, into that next level. Each edge enters the queue exactly once, so the search is linear in the edges (GitHub issue #128). When a level empties while unbound variables remain, the first one in pattern order gets `{:anchor, variable, :scan}`, its edges join the queue, and the search continues.
6. **Filter placement.** Each `filter` is placed immediately after the step that binds the last variable it references. A filter that references no variable is placed before the first anchor.
7. **SET.** `SET v:Label` becomes `{:set_label, v, "Label"}` and `SET v.key = expr` becomes `{:set_property, v, "key", expr}`. Any other `SET` form is `:unsupported`.
8. **CREATE.** Every node must already be bound. Each relationship becomes `{:create_edge, source, edge_type, target}` in path order.
9. **Projections.** The items of a `WITH` or `RETURN` become one `project` step; `DISTINCT` sets `distinct?`. Expressions outside section 10.2 are `:unsupported`.

Worked example, the enrichment query (it exercises every rule below: anchoring on a parameter, multi-hop expands, cross-variable filters, `CREATE`, and projection; section 16 item 13 covers how its lowered form is used): `file` is anchored by `id(file) = $that.fileId`. Level 1 drains the edges adjacent to `file` in text order, and `write_event`, `read_event`, and `delete_event` discover their bindings from `file`'s half-edges. Each discovery enqueues that variable's other edges — the edge to `writer` (E1) when `write_event` binds, the edge to `process` (E4) when `read_event` binds — and those edges form level 2, while the `process`→`delete_event` edge (E6) drains with both endpoints bound and is only checked. `process` then discovers its binding from `read_event`, and `send_event` and `destination` follow from `process` one level each. No edge is visited twice. The time predicates become filters attached right after the expand that binds their last variable, the `CREATE` becomes three `create_edge` steps, and the `WITH` plus `RETURN` become two `project` steps.

The pattern with edges numbered in text order:

```text
                    E2                       E3
 (write_event) ---------> (file) <----------------- (read_event)
     ^                     ^                        ^
     | E1                  | E5                     | E4
     |                     |                        |
 (writer)            (delete_event)          (process) --E7--> (send_event) --E8--> (destination)
                            ^                     |
                            | E6                  |
                            +---------------------+
```

Rule 5's BFS over that pattern, with `file` anchored:

```text
+-----------------------------------------------------------------------------+
| BOUND = {file}                    (anchor: id(file) = $that.fileId)          |
+-----------------------------------------------------------------------------+
| LEVEL 1 (queue = [E2, E3, E5], 3 edges):                                    |
|   E2  write_event->file     file bound           -> EXPAND  binds write_event|
|   E3  read_event->file      file bound           -> EXPAND  binds read_event |
|   E5  delete_event->file    file bound           -> EXPAND  binds delete_ev. |
| LEVEL 2 (queue = [E1, E4, E6], 3 edges):                                    |
|   E1  writer->write_event   write_event bound    -> EXPAND  binds writer     |
|   E4  process->read_event   read_event bound     -> EXPAND  binds process  * |
|   E6  process->delete_event BOTH bound           -> CHECK                    |
| LEVEL 3 (queue = [E7], 1 edge):                                             |
|   E7  process->send_event   process bound        -> EXPAND  binds send_event |
| LEVEL 4 (queue = [E8], 1 edge):                                             |
|   E8  send_event->destin.   send_event bound     -> EXPAND  binds destination|
| LEVEL 5: empty queue, every variable bound -> done                          |
+-----------------------------------------------------------------------------+
```

`*` — E4 joined the queue when `read_event` bound during level 1, before E6 joined when `delete_event` bound, so E4 dequeues first in level 2 and E6 becomes the check.

### 10.6 Expression IR

Lowering turns decypher expression nodes into these structs — the value layer of the one-shot IR; the plan (section 9.3) is the query layer that embeds them in its filter and write steps:

```elixir
defmodule StreamingGraph.Cypher.Expression do
  @moduledoc false

  @type t ::
          __MODULE__.Literal.t()
          | __MODULE__.Parameter.t()
          | __MODULE__.Variable.t()
          | __MODULE__.Property.t()
          | __MODULE__.HasLabel.t()
          | __MODULE__.Function.t()
          | __MODULE__.Binary.t()
          | __MODULE__.Not.t()
          | __MODULE__.IsNull.t()
end

%Expression.Literal{value: term()}                # string, number, boolean, null
%Expression.Parameter{name: String.t()}            # $that
%Expression.Variable{name: String.t()}             # file
%Expression.Property{base: t(), key: String.t()}   # $that.pid, event.time
%Expression.HasLabel{variable: String.t(), label: String.t()}   # (n:Process)
%Expression.Function{name: String.t(), arguments: [t()]}
%Expression.Binary{operator: operator, left: t(), right: t()}
%Expression.Not{operand: t()}
%Expression.IsNull{operand: t(), negated: boolean()}

# operator: :add | :and | :or | :xor | :eq | :neq | :lt | :lte | :gt | :gte
```

Rules: a chained comparison (`a < b < c`) is `:unsupported` in tier 0. `IS NULL` lowers to `IsNull` with `negated: false` and `IS NOT NULL` to `negated: true`. A property lookup whose base is a variable reads that node's property (missing is `null`); one whose base is a parameter or another property reads the map. Function names are spelled as written, dots included (`text.urlencode`).

**Value-level and state-level constructs.** Every `Function` struct names a catalog function (`Cypher.Functions.call/2`): a pure computation over its evaluated arguments (`id`, `strId`, `idFrom`, `text.urlencode`) with no access to the graph. Constructs that read node state get dedicated structs instead — `Property` (a variable's property) and `HasLabel` (a variable's labels), later joined by the tier-2+ built-ins (`labels`, `properties`, `keys`) — which the evaluator resolves through the context's node-snapshot lookup. This keeps the catalog meaning "a function a user could call by name" and keeps evaluation free of process communication: every state read goes through the per-query snapshot cache (section 9.4), which the executor's lookup fills lazily on first read of each node. User-defined functions (post-MVP) that want to read state must go through the same snapshot lookup, never address nodes directly mid-evaluation.

---

## 11. Ingest and outputs

### 11.1 Ingest

```elixir
StreamingGraph.ingest_records(graph_id, source, ingest_query_text, options \\ []) ::
  {:ok, StreamingGraph.Ingest.summary()} | {:error, StreamingGraph.Cypher.Error.t() | term()}
```

- `source` is an ingest strategy struct that owns format/source concerns and yields decoded records. The core lowers the ingest query **once per invocation**, then runs the plan once per decoded record — one invocation serves one ingest stream. Every record of the stream reuses the plan (section 9.3): nothing is lowered per record, and the plan depends only on the query text, never on the records' shape. The library keeps no plan cache, so an application that runs the same ingest against many streams lowers once per stream; an application that wants to lower once and reuse the plan across streams holds the plan itself and passes it to a records-based entry point (milestone not settled). Each decoded record is run with `%{parameter_name => record}` as the parameters; `parameter_name` defaults to `"that"`. Returned rows are discarded.
- The first strategy is `%StreamingGraph.Ingest.NDJSONFile{path: path}` (newline-delimited JSON). It reads the file in 64 KiB raw binary chunks, splits on newlines, carries the trailing partial line into the next read, and still yields a final line without a trailing newline. Future strategies cover other file formats (CSV, Apache/Nginx logs, etc.) and stream sources (Kafka, SSE, SQS, Redis streams, MQTT, etc.); they plug into the same core and are not implemented in the MVP.
- Records are processed with `Task.async_stream/3` (`ordered: false`; `:max_concurrency` defaults to `System.schedulers_online/0`). Correctness must not depend on record order: for duplicate-safe, monotone writes (each node's property writes agree on the value and edges are additive), write operations are set-like (section 6), so any order and any number of duplicates converge to the same state. A stream that writes conflicting values to the same property is inherently order-dependent and is not a convergence case.
- Options: `:max_concurrency`, `:parameter_name`, and the `Cypher` injection options (`:parser`, `:normalizer`, `:catalog`).
- **Many streams at once.** Concurrent calls are independent callers that lower their own queries and send write batches to the addressed graph, so calls with different sources or different queries interleave safely. Standing queries are global to the graph, so one match may be completed by records from several streams.
- **Per-stream state.** In M6 the library keeps none: one call is one complete pass over one source, and the only recovery is running it again — correct, because write operations are set-like (section 6), so a replay converges to the same state. A stream that must resume rather than replay needs per-stream state (at least a read pointer): a Kafka consumer tracks its watermark so it knows where to read after a restart, a file follower starts at a byte offset. In M6 the caller owns that state. A library-owned stateful source is a later milestone, together with non-file sources themselves.
- The call returns only after every record's writes have been applied, because the executor's writes are synchronous (section 9.5). Standing-query cascades may still be running; `Testing.wait_for_quiescence/2` waits for them.
- Blank NDJSON lines are skipped. Malformed source items (for example malformed JSON lines) are counted and logged with their origin; they are not fatal. A record whose plan fails (a missing parameter, for example) is logged with its origin and counted as failed; it does not abort the ingest.
- The summary is `%{records: n, applied: n, malformed_lines: n, failed: n}`: `records` counts decoded records, `applied` the records whose plan ran without error, `malformed_lines` counts source items that could not be decoded into records.
### 11.2 Standing query outputs

```elixir
{:ok, standing_query_id} =
  StreamingGraph.register_standing_query(%{
    name: "exfiltration-detection",
    query: standing_query_text,
    mode: :distinct_id,
    enrichment_query: enrichment_query_text,     # optional, one per standing query
    parameter_name: "that",                      # optional, default "that"
    outputs: [
      %{
        name: "stolen-data",
        destination: {:callback, fn row -> ... end}
      }
    ]
  })
```

- `query` is lowered once with `Cypher.parse_and_lower_standing_query/2` at registration. The optional `enrichment_query` is also lowered once at registration, into the shared `Expression` IR (section 10.6) plus the pattern, filters, and projections it needs. **Enrichment is compute, and there is one enrichment per standing query**: it derives rows from a match (and writes any `CREATE`-produced edges) once, and the rows fan out to every output's destination. A standing query that needs several enrichments bundles them in the same Cypher query today; a composable enrichment/destination pipeline is future work, designed in `docs/domains/egress.md` (issue #189). `mode` must be `:distinct_id`. The `standing_query_id` is the query's `name` (a stable id provider is tracked separately as sg-jj9).
- The graph id is the first argument (`StreamingGraph.register_standing_query(graph_id, definition)`), matching every graph-scoped entry point (section 5.2); the single-argument form `register_standing_query(definition)` reads a `:graph_id` key from the definition.
- On a match the manager records it and invokes its `on_match` callback; `register_standing_query/2` builds that callback from the compiled enrichment plan and the outputs. **Enrichment and delivery never run in the manager process.** The callback starts one task per match under the graph's `TaskSupervisor` that increments `InFlightCounter` (so `Testing.wait_for_quiescence/2` covers delivery), then runs the enrichment query centrally with the match bound to `parameter_name`: the task is the only caller, holds the matched node ids, collects the remaining bindings by asking `NodeRouter` for snapshots along the pattern's edges, applies the filters, evaluates the projections with the shared expression evaluator, and writes any `CREATE`-produced edges with the same `NodeRouter` operations as any other caller. Without an enrichment query the match row is the only row. The task fans every row to every output destination and decrements the counter in an `after` block.
- An error in the enrichment query or in a destination callback is logged with the standing-query and output names. It never crashes the manager and never stops the other outputs.
- `{:callback, fun}` is the only destination in the MVP; the shape leaves room for others.

---

## 12. Public API (MVP)

```elixir
StreamingGraph.run_query(graph_id, query_text, parameters \\ %{}, options \\ []) ::
  {:ok, [row]} | {:error, StreamingGraph.Cypher.Error.t()}
StreamingGraph.register_standing_query(graph_id, definition) ::
  {:ok, StandingQuery.standing_query_id()}
  | {:error, StreamingGraph.Cypher.Error.t() | {:invalid_definition, description}}
StreamingGraph.register_standing_query(definition) ::
  {:ok, StandingQuery.standing_query_id()}
  | {:error, StreamingGraph.Cypher.Error.t() | {:invalid_definition, description}}
StreamingGraph.ingest_records(graph_id, source, ingest_query_text, options \\ []) ::
  {:ok, StreamingGraph.Ingest.summary()} | {:error, StreamingGraph.Cypher.Error.t() | term()}
StreamingGraph.Testing.wait_for_quiescence(graph_id, timeout_in_milliseconds \\ 5_000)
```

- A `row` is a map of column name to Cypher value (section 9.1); a node value is its 16-byte node id.
- `parameters` is a map of `String.t() => term()`. `options` are the `Cypher` injection options (`:parser`, `:normalizer`, `:catalog`).
- `definition` is the map shown in section 11.2. A malformed definition (an unknown mode, a missing name, or an output without a destination) returns `{:error, {:invalid_definition, description}}`.
- `source` is an ingest strategy struct (section 11.1), e.g. `%StreamingGraph.Ingest.NDJSONFile{path: path}`.
- The application supervision tree starts only the shared `StreamingGraph.Graphs` registry and the optional parser port; hosts start graphs with `StreamingGraph.start_graph/1` or a `StreamingGraph.Graph.Supervisor` child (section 5.2).
- Every graph-scoped entry point takes the graph id as its first argument.

---

## 13. Module layout

Modules marked *M6* are added by the M6 slices (section 15); the rest exist.

```
lib/streaming_graph.ex                         public API (section 12)
lib/streaming_graph/application.ex
lib/streaming_graph/node_id.ex                 idFrom values, canonical encoding, string form
lib/streaming_graph/node.ex                    GenServer
lib/streaming_graph/node_state.ex
lib/streaming_graph/node_registry.ex
lib/streaming_graph/node_router.ex             send_to_node/3, get_node_snapshot/2, apply_write_operations/3, apply_edge/2 (M6)
lib/streaming_graph/half_edge.ex
lib/streaming_graph/write_operations.ex        apply_write_operation/2
lib/streaming_graph/standing_query.ex          structs
lib/streaming_graph/standing_query/evaluator.ex   evaluate_subpattern/3, build_notification_messages/3, predicate_holds?/2, neighbor_ids/3
lib/streaming_graph/standing_query/manager.ex
lib/streaming_graph/standing_query/registry.ex
lib/streaming_graph/standing_query/patterns.ex hand-built patterns for tests
lib/streaming_graph/standing_query/enrichment.ex  run one enrichment plan per match (M6, section 11.2)
lib/streaming_graph/standing_query/output.ex   per-match delivery to destinations (M6, section 11.2)
lib/streaming_graph/task_supervisor.ex         per-graph delivery-task supervisor (M6, section 5)
lib/streaming_graph/cypher.ex                  parse, validate, parse_and_lower_standing_query/2, parse_and_lower_one_shot_query/2 (M6), default catalog
lib/streaming_graph/cypher/parser.ex           Cypher.Parser behaviour
lib/streaming_graph/cypher/parser/decypher_port.ex   Port adapter for tools/cypher_ast_port
lib/streaming_graph/cypher/parsed.ex
lib/streaming_graph/cypher/error.ex
lib/streaming_graph/cypher/expression.ex       expression IR structs (M6, section 10.6)
lib/streaming_graph/cypher/values.ex           comparison, `+`, three-valued logic (M6, section 7)
lib/streaming_graph/cypher/functions.ex        id, strId, idFrom, text.urlencode (M6)
lib/streaming_graph/cypher/normalizer/standing_query.ex   Normalizer.StandingQuery behaviour
lib/streaming_graph/cypher/normalizer/one_shot.ex         Normalizer.OneShot behaviour (M6)
lib/streaming_graph/cypher/normalizer/decypher.ex                 standing-query lowering
lib/streaming_graph/cypher/normalizer/decypher/expression.ex      expression lowering (M6)
lib/streaming_graph/cypher/normalizer/decypher/pattern.ex         path, node, and relationship lowering (M6)
lib/streaming_graph/cypher/normalizer/decypher/bfs.ex           BFS expansion drain (M6, section 10.5)
lib/streaming_graph/cypher/normalizer/decypher/one_shot.ex        plan lowering (M6, section 10.5)
lib/streaming_graph/one_shot/plan.ex           plan IR (M6, section 9.3)
lib/streaming_graph/one_shot/expression.ex     expression evaluation against a binding (M6)
lib/streaming_graph/one_shot/executor.ex       step execution (M6, section 9)
lib/streaming_graph/ingest.ex                  ingest core (M6, section 11.1)
lib/streaming_graph/ingest/source.ex          ingest source behaviour (M6)
lib/streaming_graph/ingest/ndjson_file.ex      NDJSON file strategy (M6)
lib/streaming_graph/testing.ex                 quiescence helper
test/support/private_graph.ex                  private per-test graph ids and startuptest/support/batch_matcher.ex                  brute-force oracle (section 14.2)
test/support/synthetic_apt_data.ex             write-operation fixture generator (M3 and M4 tests)
test/support/synthetic_apt_records.ex          NDJSON record generator (M6, section 14.3)
SOURCES.md
LICENSE                                        MIT
```

---

## 14. Testing strategy

### 14.1 Unit tests

- `NodeId`: determinism, argument-order sensitivity, type sensitivity (`1`, `1.0`, `"1"`), map key order independence, 16-argument limit, string round trip.
- Write operations: idempotence, and property tests that any permutation and any duplication of an operation list yields the same state.
- Expression lowering: one test per construct in section 10.2 asserting the `Expression` struct, and one per rejected construct.
- Values: `stream_data` property tests for every rule in section 7.
- Lowering: the standing-query lowering produces the exfiltration tree of section 8.2, and the one-shot lowering produces the exact plans for the three one-shot queries of section 10.2.
- Executor, ingest, and outputs: one test per rule in sections 9, 11.1, and 11.2 (anchor, scan, expand, cycle check, filter placement, write batching, order independence, malformed lines, enrichment, callback isolation).
- Standing-query validation: each unsupported construct returns the documented error.

### 14.2 Correctness oracle for standing queries

Write a **brute-force batch matcher** (`BatchMatcher`) over a plain in-memory map graph that finds all root nodes satisfying a compiled pattern. Then, with `StreamData`:

1. Generate a random small graph (nodes with a `type` property, edges with types) and a random tree pattern.
2. Feed the graph's operations to the engine in a **random order, with random duplicates**.
3. `wait_for_quiescence(graph_id)`.
4. Assert the set of matched root ids equals the oracle's result.

This one property covers half-edge races, duplicate delivery, and lost updates. It is the most important test in the project.

Runtime sizing is configurable so CI can stress more cases without slowing local loops: `STREAMING_GRAPH_ORACLE_MAX_RUNS` (default `100` locally, CI `1000`) and `STREAMING_GRAPH_ORACLE_MAX_NODES` (default `5`; CI currently also `5`).

### 14.3 APT acceptance data

The published sample data is the primary end-to-end acceptance fixture, but it is opt-in: fetch it into git-ignored `tmp/sample_data/` with `mix streaming_graph.fetch_sample_data` and tag those tests `@tag :external_data` so the default suite never downloads it. For CI without network access, generate synthetic data in the same shape:

- Endpoint events: `pid`, `event_type` in {WRITE, READ, DELETE, SEND, SPAWN, RECEIVE}, `time`, `object` (a file path or an address).
- Network events: `src_ip`, `src_port`, `dst_ip`, `dst_port`, `proto`, `time`, `detail`.
- Mostly benign noise, plus **one** planted exfiltration sequence (write by one process, read by another, delete by the reader, send by the reader), in shuffled positions.

The default suite gets its records from the committed NDJSON fixtures under `test/fixtures/apt_detection/` (`endpoint.ndjson`, `network.ndjson`), which replay deterministically. The generator `StreamingGraph.Testing.SyntheticAptRecords` (test/support) produces varied endpoint and network records in that shape (a random seed per run, optional `seed:` for reproduction), guarantees one planted exfiltration sequence plus near-misses, and renders NDJSON; determinism comes from the committed fixture files, not the generator. Regenerate the fixtures explicitly with `mix test --only regenerate_fixtures` (or `mix fixtures`, which regenerates and then runs the suite against the new fixtures). `SyntheticAptData` (write operations) stays for the M3 and M4 tests.

Assertions: exactly one match (for the synthetic data, the planted file); the enrichment output contains the expected `NEXT` edges and a URL string. Run the same assertion against the fetched published sample data (`@tag :external_data`, excluded by default, needs network) and expect exactly one match.

### 14.4 Parser conformance

Adopt openCypher TCK scenarios per tier, starting with those exercising the tier 0 constructs.

### 14.5 Optional differential testing

A manual, uncommitted script may run a locally installed Quine against the same data and compare results by structure and properties (not by node id). Never commit its binaries or code.

---

## 15. Milestones and acceptance criteria

**M0. Skeleton.** `mix new streaming_graph --sup`; deps added; CI runs format and tests; `LICENSE` (MIT); `SOURCES.md` started. *Done when:* `mix test` passes on an empty suite.

**M1. Node identity.** `NodeId` with canonical encoding and string form. *Done when:* the unit tests in 14.1 pass.

**M2. Node processes and writes.** Application tree, `NodeRouter`, `Node`, write operations, half-edge creation, in-flight counter. *Done when:* idempotence and permutation property tests pass; `get_node_snapshot` works.

**M3. Pattern IR and oracle.** IR structs; the exfiltration pattern built **by hand** as IR; `BatchMatcher`. *Done when:* the oracle finds the planted file in a hand-built graph.

**M4. Incremental standing-query engine.** Compiler from IR, evaluator (section 8), manager, registration, quiescence. *Done when:* the oracle property test (14.2) passes at 1,000+ generated cases, and the synthetic APT data produces exactly one match, **using hand-built IR (no Cypher yet)**.

**M5a. Parser spike (timeboxed, about one day).** Build a small Rust command-line program (`cypher_ast_port`) that depends on `decypher` with its `serde` feature, reads one query per request on standard input (4-byte big-endian length prefix), and writes the AST as JSON, or the error with its span, on standard output with the same framing. Drive it from Elixir with an Erlang Port (`Port.open({:spawn_executable, path}, [:binary, packet: 4])`). Feed it the four tier-0 queries in section 10.2 and the tier-0 construct checklist (dotted function names such as `text.urlencode`, property access on parameters such as `$that.pid`, `SET x:Label`, chained `CREATE`, `RETURN DISTINCT ... AS`, string `+`). Record what parses, what the JSON looks like, the build and install story, and error quality. *Done when:* every tier-0 construct parses and the JSON for each fixture is saved as a golden file; or the failures are listed and a fallback decision is recorded in `SOURCES.md`.

**M5b. Cypher front end tier 0 and planner.** `Cypher.Parser` behaviour with the selected implementation; lowering into our own AST structs; planner producing the same IR as M3/M4. *Done when:* all four example queries parse; the compiled standing query equals the hand-built one from M3.

**M6. One-shot executor and ingest.** The MVP acceptance in section 2.3 passes end to end from Cypher text. It lands as small steps, one pull request each; the design is in sections 7, 9, 10, and 11.

- **M6.1. Spec.** This document extended for one-shot plans, values, ingest, and outputs.
- **M6.2. Expression IR and lowering.** `Cypher.Expression` structs and `Normalizer.Decypher.Expression`. *Done when:* every tier-0 expression construct lowers to the documented struct and each rejected construct returns `kind: :unsupported`.
- **M6.3. Values, functions, evaluator.** `Cypher.Values`, `Cypher.Functions`, `OneShot.Expression`, and the `idFrom` catalog arity. *Done when:* the property tests for section 7 pass and the enrichment query's `url` expression evaluates against a hand-built binding.
- **M6.4. Shared pattern lowering.** Path, node, and relationship lowering moved into `Normalizer.Decypher.Pattern` with no behavior change. *Done when:* the existing standing-query tests pass unchanged.
- **M6.5. Plan IR and read-only lowering.** `OneShot.Plan`, the `Normalizer.OneShot` behaviour, and the lowering of `MATCH`, `WHERE`, and `RETURN`. *Done when:* anchoring, scan, expand order, cycle check, filter placement, and projection each have a test.
- **M6.6. Write clauses and multi-part lowering.** `SET`, `CREATE`, and `WITH`. *Done when:* both ingest queries and the enrichment query lower to the exact documented plans.
- **M6.7. Executor read path.** Anchor, expand, filter, and project steps, and `run_query/4`. *Done when:* queries against a hand-written graph return the expected rows and scans warn.
- **M6.8. Executor write path.** `anchor`, `filter`, the write steps, and `NodeRouter.apply_edge/2`. *Done when:* one record of each ingest query builds the expected graph and a second run changes nothing.
- **M6.9. Ingest.** `ingest_records/4` with the `NDJSONFile` strategy. *Done when:* shuffled and duplicated lines produce the same graph, malformed lines are counted, and the query is lowered once per call.
- **M6.10. Outputs with enrichment.** `register_standing_query/1`, `StandingQuery.Output`, and `TaskSupervisor`. *Done when:* a match runs the enrichment query and delivers its rows outside the manager process, and callback errors are isolated.
- **M6.11. Acceptance from Cypher text.** Synthetic NDJSON records and the section 2.3 test in the default suite.
- **M6.12. Published sample data (deferred).** Optional local/manual validation against the published APT sample data; no default-suite download and no committed sample data.

The ingest path does not depend on the read path: M6.8 is gated by M6.6 alone, M6.9 (ingest) by M6.8, and M6.7 (read path) runs in parallel with M6.6/M6.8 or later. M6.10 needs both M6.7 and M6.9.

```mermaid
graph LR
  s["M6.1 spec"] --> e["M6.2 expression IR"]
  s --> p["M6.4 pattern lowering"]
  e --> v["M6.3 values + evaluator"]
  v --> r["M6.5 plan IR + read lowering"]
  p --> r
  r --> w["M6.6 write + multipart lowering"]
  r --> x["M6.7 executor read path"]
  w --> y["M6.8 executor write path"]
  y --> i["M6.9 ingest"]
  i --> o["M6.10 outputs + enrichment"]
  x --> o
  o --> a["M6.11 acceptance from Cypher"]
  a --> f["M6.12 sample data (deferrable)"]
```

**M7 (post-MVP).** Tiers 1-3 of the parser, persistence, historical queries, an HTTP API compatible with a graph exploration UI, `MULTIPLE_VALUES` mode.

---

## 16. Risks and open questions

1. **Root with no local predicates.** In the exfiltration pattern the root (file) has no predicate, so every node subscribes to all its neighbors. Mitigations to evaluate later: root the tree at the most selective vertex and route the result back to the returned variable; cache neighbor properties; skip subscriptions whose child predicates obviously fail.
2. **Re-emission semantics.** Should a root that flips `true -> false -> true` emit a second match? Check the public standing-query docs and decide; document it.
3. **Same-query visibility.** Resolved by review (M6.8, PR #156): a read observes every write the query issued before it and never a write issued after it — the Cypher clause-composition rule ("a clause can never observe writes made by a later clause, and will observe all writes done by the previous clauses", Neo4j Cypher 25 manual). Implemented as write-refreshes-cache; section 9.4 and the public docs describe the rule.
4. **String `+` number.** Section 7 converts the non-string operand to text, matching the Neo4j manual. Quine's public pages do not state the behavior; confirm against a local run when one is available and record the result in `SOURCES.md`.
5. **Memory growth.** No eviction without persistence. Acceptable for the MVP; a node-sleep design is needed before real workloads.
6. **Stale property overwrites.** Last-write-wins can be regressed by replays of older records for mutable properties. Not an issue for the immutable data in the MVP.
7. **Relationship uniqueness.** Cypher forbids reusing one relationship twice within a match; neither the one-shot executor nor existence-checking subscriptions enforce it. Irrelevant for tree-shaped patterns, but write a test documenting the difference.
8. **Self-loops.** Allowed. A node may hold a half-edge to itself, and a candidate neighbor may be the same node as the subscriber/parent when local half-edges make it one; the protocol does not special-case this (Quine allows self-loops). Keep it in mind for evaluation/witness tests.
9. **Non-monotonic changes.** Property overwrites and (later) deletions can retract answers; retraction of emitted matches is unspecified.
10. **Scans are expensive.** A scan visits every live node on each execution, so an unanchored variable costs work proportional to the graph. Ingest queries anchor every variable; ad hoc queries should too.
11. **Reads can create empty nodes.** Reading a node that was never written starts an empty node process for it, the same effect as the snapshot loop in GitHub #69. A query does this whenever it reads an anchored node that does not exist yet, for example `MATCH (n) WHERE id(n) = idFrom("process", 1) RETURN n.pid`. A scan does not, because it visits only live nodes. Empty node processes hold no data but stay registered until they exit. The mirror image is a scan's blind spot (GitHub #96): an id that should logically exist — a future record will write to it, but nothing has reified it yet — is invisible to a scan until a node process exists. For the MVP a scan covers the reified nodes the registry knows; extending scans to un-reified ids is future work.
12. **Ingest completion.** `ingest_records/4` returns when the records' writes are applied, but standing-query cascades are only observable through the global in-flight counter. Batch-scoped completion (sg-3gj) replaces that counter later; the ingest API shape does not depend on it.
13. **Enrichment IR.** The enrichment task reuses the executor's step vocabulary (anchors, expands, filters, projections, section 9.3) and the shared `Expression` IR, but it is a single fan-out read from the matched node, not a general query execution. Settled in sg-zhn.10: the enrichment query lowers once into an `OneShot.Plan`, and the output task runs it through `OneShot.Executor.run/3` (the same mechanism as any other one-shot query, including `CREATE` and projections).

---

## 17. Allowed sources

Design from public documentation only. Record each use in `SOURCES.md`.

- Quine documentation site (`quine.io`): the Cypher-vs-Neo4j differences, Cypher enhancements, functions, and procedures pages, standing queries, ingest streams, core concepts (architecture, indexing / id provider, delivery guarantees, data modeling), and the APT detection recipe page (for behavior and scenario only; do not copy its YAML).
- Quine public REST API reference: https://quine.io/reference/rest-api/?av=v2#/ (API shape only; REST API is out of MVP scope).
- The openCypher project: language specification, grammar (EBNF/XML), and TCK, under Apache-2.0.
- `jason` and `stream_data` documentation.

Forbidden: any source code from `github.com/thatdot/quine`.
