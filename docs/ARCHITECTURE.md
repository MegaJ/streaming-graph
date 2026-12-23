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
- Dependencies: `jason` (JSON), `stream_data` (property tests, test only), plus the existing Elixir Vibe quality stack (`mix ci`; Dialyzer excluded). A Rust toolchain is needed to build the parser Port (section 10).
- No persistence in the MVP. Everything is in memory.

---

## 2. Scope

### 2.1 MVP: in

- Nodes as processes with properties, labels, and directed typed edges, all in memory.
- Deterministic node identity via an `idFrom` function.
- A Cypher subset (grown in tiers, section 10), parsed by `decypher` run as a Port.
- **One-shot queries**, including ingest queries and result-enrichment queries.
- **Standing queries** in `DISTINCT_ID` mode over tree-shaped patterns.
- Ingest of newline-delimited JSON files, driven by an ingest query.
- Output of standing-query matches to a callback, optionally after an enrichment query.

### 2.2 MVP: out (do not build yet)

REST API, exploration UI, persistence/journals/snapshots, historical (time-travel) queries, recipes (YAML), Kafka and other ingest sources, clustering, `MULTIPLE_VALUES` mode, atomic property procedures (`int.add` and friends), Gremlin, LLM procedures.

### 2.3 MVP acceptance

A default-suite test ingests synthetic endpoint and network events (section 14.3), registers the exfiltration standing query, and observes **exactly one** match, for the correct file node. The enrichment query then creates `NEXT` edges and returns a URL-shaped string. The same assertion runs against the published sample data behind the opt-in `@tag :external_data`.

---

## 3. Glossary

| Term | Meaning |
|---|---|
| node | A graph vertex, backed by one process. Always "exists" logically; state is created on first write. |
| node id | 16-byte binary derived from data by `idFrom`. String form is UUID-style. |
| half-edge | One endpoint's record of an edge: `{direction, edge_type, other_node_id}`. An edge is two half-edges, one on each endpoint. |
| write operation | An idempotent change to one node's state (`set_property`, `add_label`, `add_half_edge`). |
| standing query | A registered, persistent pattern. Reports a match whenever the graph newly satisfies it. |
| subpattern | The part of a compiled standing query that one node is asked to satisfy. |
| child requirement | "Be connected by an edge of this direction and type to a node that satisfies this child subpattern." |
| root subpattern | The subpattern at the top of the tree. Its answer is the standing query's answer. |
| subscription | A node asking a neighbor to keep it informed of that neighbor's answer to a subpattern. |
| one-shot query | An ad hoc query that runs once and returns rows. |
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
├── StreamingGraph.NodeRegistry          (Registry, unique keys: node_id)
├── StreamingGraph.NodeSupervisor        (DynamicSupervisor, restart: :temporary)
├── StreamingGraph.StandingQueryRegistry (ETS table, read-only for nodes)
├── StreamingGraph.StandingQueryManager  (GenServer)
├── StreamingGraph.InFlightCounter       (:counters ref, for quiescence)
└── StreamingGraph.IngestSupervisor      (Task.Supervisor)
```

- **One GenServer per node**, started lazily on first message by `NodeRouter`. Starting races are handled by `start_link` returning `{:error, {:already_started, pid}}`.
- **`NodeRouter.send_to_node(node_id, message)`** is the only way to address a node. It looks up or starts the process and does a `GenServer.cast`.
- Mailbox ordering is guaranteed only between one sender and one receiver. **The algorithm must be correct under any interleaving.** Never rely on global ordering.
- Node processes are `:temporary`. If one crashes, its state is lost; let tests fail loudly. (Persistence later makes this recoverable.)
- A `GenServer.call` is used only for reads (`:get_node_snapshot`) and for **direct** write batches from the executor, which returns `:ok` once the writes are applied (not once standing-query cascades finish). Propagated/cascade messages stay casts.

### 5.1 Quiescence (test support)

`InFlightCounter` is incremented when any protocol message is sent and decremented after the receiving node has finished handling it (including queueing its own outgoing messages first). `StreamingGraph.Testing.wait_for_quiescence/1` polls until it reads zero.

### 5.2 Graph instances

One BEAM application can host multiple independent graph instances. Each instance owns a separate set of node processes and registries, its own standing-query ETS table, its own `StandingQuery.Manager`, and its own in-flight counter; nothing mutable is shared between them. The plan for this lives in GitHub issue #40 (agreed-plan comment, 2026-12-23).

Motivation:

- **Test isolation by construction.** Every suite that touches graph state starts a private instance and never sees another suite's nodes, standing queries, or in-flight messages. Standing-query suites can then run with `async: true` instead of the current `clear_live_nodes` / `InFlightCounter.reset` cross-suite discipline.
- **Clean dynamic lifecycle.** `StreamingGraph.stop_graph/1` kills everything an instance owns at once, so teardown is one call rather than a per-suite cleanup convention that every suite must remember (see the leak described in issue #40).
- **Embedding.** A host application can run two independent graphs side by side (separate tenants or workloads).

#### Context struct

When a graph instance starts, the system builds one `%StreamingGraph.Graph.Context{}` struct holding:

- `graph_id`
- the node registry (`NodeRegistry`)
- the node supervisor (`NodeSupervisor`)
- the standing-query ETS table reference
- the in-flight `:counters` reference
- the `StandingQuery.Manager` pid

The context struct is internal. Every public entry point takes the **graph id as its first argument**; the implementation resolves the graph id to its context through a `StreamingGraph.Graphs` process that maps `graph_id -> context`.

#### Lifecycle

`StreamingGraph.start_graph/1` and `StreamingGraph.stop_graph/1` start and stop graph instances dynamically under the application supervisor. The application starts one **default graph** at boot so the singleton path keeps working while the migration is in progress. Stopping a graph kills its supervisor: the graph's ETS table, its `:counters` reference, and every node process it owns die with it.

#### Per graph vs shared

- **Per graph:** `NodeRegistry`, `NodeSupervisor`, `StandingQuery.Registry` (an unnamed `:public` ETS table owned by the per-graph registry process), `StandingQuery.Manager`, `InFlightCounter`.
- **Shared across graphs:** the stateless decypher port (a single named server).

Per-graph components are **never** registered under dynamic atoms. Component names route through the graphs registry (via tuples) or through resolved pids and references stored in the context.

#### Ref resolution (phase 1)

ETS and counter references are resolved through the graph context on each use; nothing is cached long-term. Per-graph child restarts are therefore trivially safe: a restarted component re-creates its state and the next lookup sees the fresh reference.

Phase 2 is deliberately deferred (issue #40): a `:heir` plus `:ets.give_away/3` hand-back handshake so table references stay stable across registry restarts. It lands only after the test migration is complete and the standing-query suites run with `async: true`.

#### Node ids

Node ids are unchanged by scoping. Scoping happens at the registry, so two graphs can hold the same node id independently without interference.

#### Tests

Suites that touch graph state start a private instance with `ExUnit.start_supervised!` and pass its graph id to every entry point they call. `StreamingGraph.Testing.wait_for_quiescence/1` takes the graph id and reads that graph's in-flight counter. Module-name conveniences that delegate to the default graph exist only as transitional shims during the migration and are removed once all suites have migrated.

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

---

## 7. Values

Cypher values map to Elixir terms: `null` is `nil`, booleans, integers, floats, strings (binaries), lists, maps (string keys). A node reference in a query binding is its 16-byte node id. `id(node)` returns the node id; `strId(node)` returns its string form. JSON input (via `Jason`) already yields maps with string keys, which is the shape of `$that`.

Comparisons follow Cypher semantics where practical: comparing against `null` yields `null`; strings compare lexicographically; numbers numerically. The sample time fields may be numbers or ISO strings. **Inspect the generated data and make `<` work for both before building on it** (see open question in section 16).

---

## 8. Standing queries

### 8.1 What is supported (MVP, `DISTINCT_ID` mode)

- Pattern must be **tree-shaped or linear**. No cycles.
- Edges must be directed, have exactly one type, not be aliased to a variable, and not be variable-length.
- `WHERE` supports only: comparisons of a property to a literal (`=`; extend to the others later), `IS NULL`, `IS NOT NULL`, regex match, and label checks from the pattern. Anything else is rejected with `{:error, {:unsupported_in_standing_query, description}}`.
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

# Key of SubpatternState.subscribed_to.
%NodeSubpattern{node_id: node_id, subpattern_id: subpattern_id}

defmodule StreamingGraph.SubpatternState do
  defstruct [
    # who asked this node about this subpattern -> half-edge this node must hold back to them (nil = none required)
    subscribers: %{},
    # %NodeSubpattern{} entries this node has already asked
    subscribed_to: MapSet.new(),
    # answers grouped per child requirement:
    # %{child_subpattern_id => %{true => MapSet<neighbor_id>, false => MapSet<neighbor_id>}}
    neighbors_by_answer: %{},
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

The receiver of `:subpattern_answer_changed` finds the parent subpattern via `standing_query.parent_subpattern_ids[subpattern_id]`, moves `answering_node_id` into that child requirement's `true` or `false` bucket (and out of the other), then re-evaluates the parent.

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

  # (3) Ask every candidate neighbor we have not asked yet. Recording a
  # subscription seeds that {child_subpattern_id, neighbor_id} in the false
  # bucket until the neighbor answers.
  {node_state, subscription_messages} =
    build_subscription_messages(node_state, %{
      subpattern_reference: subpattern_reference,
      candidate_neighbors: candidate_neighbors
    })

  # (4) Does every child requirement have a candidate neighbor whose latest
  # answer is true? (checked against live candidates, stored in buckets)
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

- `register_standing_query/1` stores the compiled query in `StandingQueryRegistry` (ETS) and sends `{:register_standing_query, standing_query}` to every live node (enumerate `NodeRegistry`).
- A node starting later reads all registered queries in `init/1` and evaluates the root subpattern.
- The root subpattern may have no local predicates (the file node in the exfiltration pattern has none). Then **every** node tries the root, subscribing to all of its neighbors for each child requirement. This is correct but wasteful. See section 16.

### 8.8 Known limits

- Monotonic by design for the MVP. Overwriting a property can flip an answer `true -> false`; the notification code already sends changes in both directions, but retraction of already-emitted matches is not specified. Do not build features that rely on it yet.
- Hub nodes (huge numbers of edges) cause many subscriptions. Out of scope.

---

## 9. One-shot queries

Same parse and plan front end as standing queries (section 10), different executor.

### 9.1 Model

**Pull-based and stateless**: start at anchor nodes, expand along edges by asking nodes for their snapshot, build rows of variable bindings, then run the remaining clauses over the rows.

Shared with the standing-query engine (put these in one module): `predicate_holds?/2` and `neighbor_ids/3`. Everything else differs.

### 9.2 Anchoring

- **Anchored:** a vertex constrained by `id(variable) = <expression>` (typically `idFrom(...)` or a parameter). Fast.
- **Unanchored:** a vertex with no id constraint requires scanning every live node (`Registry.select/2`). Allowed, but emit a `Logger.warning` and note that it does not scale.
- `CALL recentNodes(count)` and `CALL recentNodeIds(count)` (sample recently touched nodes) are later work; they matter for the UI.

### 9.3 Operators (IR to execution)

| Operator | Behavior |
|---|---|
| `Anchor` | Bind a variable to the node id(s) computed from an expression, or to every node (scan). |
| `Expand` | From a bound variable, follow half-edges of a given direction and type to bind another variable. |
| `CheckEdge` | Both endpoints already bound: verify the half-edge exists. (This is how cycles work in one-shot queries.) |
| `Filter` | Evaluate a boolean expression per row. Cross-variable predicates such as `e1.time < e2.time` run here. |
| `SetProperty` / `SetLabel` | Emit write operations to nodes. |
| `CreateEdge` | Emit two `add_half_edge` operations per edge. Idempotent. |
| `With` / `Return` / `Distinct` | Project rows, evaluate expressions, deduplicate. |

A multi-node `MATCH (a), (b), (c) WHERE id(a) = ... AND id(b) = ... AND id(c) = ...` is three independent anchors producing a cartesian product of single-node bindings.

### 9.4 Semantics to follow

- Reads in a `MATCH` see the state when the node was bound; later `SET`s in the same query are not guaranteed visible. (The public docs describe this; one release note suggests newer versions behave differently. Not needed for the MVP. See section 16.)
- `CREATE` of an edge between two **bound** nodes is idempotent set-add. `CREATE (n)` of an unbound node picks a random id each time; support it later.
- `MERGE` is out of scope. Quine-style code addresses nodes with `idFrom` instead.

### 9.5 Writes during a query

**Direct** write operations from the executor are batched per node and sent with `GenServer.call`, so the executor knows they were applied before it returns. The ack also confirms that any cascades the writes triggered have been registered. Standing-query cascades themselves are cast-based and continue asynchronously; they are never part of the executor's call tree.

---

## 10. Cypher front end

Goal: be compatible with the dialect Quine documents (openCypher v9 plus its documented differences), not invent a new language.

Checked against Quine's public Cypher pages (differences, enhancements, functions, procedures) and release notes: every Quine extension is a function, a procedure, a data-type or storage difference (maps and lists as property values), or a semantic rule. We found **no new grammar**. The one syntax-adjacent item is access to duration units (`duration.unit` and `duration["unit"]`), which uses ordinary property and subscript syntax. Bare relationship patterns used as booleans are, as far as we know, already part of openCypher's expression grammar; Quine's pages describe them as semantic support.

So we prefer an **existing parser** to produce the AST, and we write only the lowering from its output into our own AST structs. Keep `Cypher.Parser` a behaviour so implementations are swappable. Decision (M5a spike, landed): use **`decypher`** (github.com/sunsided/decypher): a Rust parser with a typed AST, source spans for errors, optional `serde` support, and an explicit "unsupported production" error instead of a panic. It is triple-licensed (EUPL-1.2, MIT, Apache-2.0); we use it under MIT. It is young and its AST is documented as unstable, so pin an exact version and keep golden-file tests. Run it as a Port that prints the AST as JSON. If `decypher` ever becomes unworkable, fallback candidates: `open_cypher` or `libcypher-parser` (C, Apache-2.0, beta). Avoid NIFs for parsing: a crash would take down the VM. Parsing is cheap and happens once per query, so Port overhead does not matter.

### 10.1 Pipeline

```
query text
  -> Cypher.Parser (behaviour, see M5a) -> AST            (our own structs)
  -> Cypher.Planner                     -> IR             (normalized: pattern graph + predicates + projections)
  -> StandingQuery.Compiler             -> compiled tree  (section 8)
  -> OneShot.Executor                   -> rows           (section 9)
```

Parse results are `{:ok, ast}` or `{:error, %Cypher.ParseError{line: ..., column: ..., message: ...}}`. Unsupported grammar must fail with `{:error, {:unsupported_syntax, description}}`, never silently misparse. **Parse once, cache the plan.** Ingest queries run per record; never re-parse per record.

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
     "http://localhost/#" + text.urlencode("id(file)='" + strId(file) + "'") AS url
RETURN url
```

Construct checklist for tier 0:

- Clauses: `MATCH` (comma-separated patterns, unlabeled nodes, directed typed edges in both directions, chains), `WHERE` (`AND`, `=`, `<`, `IS NULL`), `SET` (comma-separated property and label items), `CREATE` (edge chains between bound variables), `WITH`, `RETURN [DISTINCT] ... [AS alias]`.
- Expressions: string and number literals, `$parameter`, property access (`$that.pid`, `event.type`), nested property access on parameters, string/number `+`, function calls with dotted names (`text.urlencode`), comparison operators, `id(variable)`, `strId(variable)`, `idFrom(...)`, `id(variable) = "uuid-string"`.
- Case-insensitive keywords; whitespace and line breaks anywhere between tokens.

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

---

## 11. Ingest and outputs

### 11.1 Ingest

```elixir
StreamingGraph.ingest_ndjson_file(path, ingest_query_text, options)
```

- Parse the ingest query once. Stream the file, decode each line with `Jason`, run the plan with `%{"that" => decoded_record}`.
- Use `Task.async_stream/3` with `max_concurrency` and `ordered: false`. Correctness must not depend on record order.
- The call returns after every record's writes have been applied. Use `wait_for_quiescence/1` in tests to wait for standing-query cascades.
- Malformed JSON lines are counted and logged, not fatal.

### 11.2 Standing query outputs

```elixir
StreamingGraph.register_standing_query(%{
  name: "exfiltration-detection",
  query: standing_query_text,
  mode: :distinct_id,
  outputs: [
    %{
      name: "stolen-data",
      enrichment_query: enrichment_query_text,   # optional
      parameter_name: "that",                    # optional, default "that"
      destination: {:callback, fn row -> ... end}
    }
  ]
})
```

On a match: build `%{"fileId" => node_id}`, run the enrichment query (if any) with it bound to `parameter_name`, and send each resulting row to the destination.

---

## 12. Public API (MVP)

```elixir
StreamingGraph.start_link(options \\ [])
StreamingGraph.run_query(query_text, parameters \\ %{}, options \\ []) :: {:ok, [row]} | {:error, reason}
StreamingGraph.register_standing_query(definition) :: {:ok, standing_query_id} | {:error, reason}
StreamingGraph.ingest_ndjson_file(path, ingest_query_text, options \\ [])
StreamingGraph.Testing.wait_for_quiescence(timeout_in_milliseconds \\ 5_000)
```

---

## 13. Module layout

```
lib/streaming_graph.ex                         public API
lib/streaming_graph/application.ex
lib/streaming_graph/node_id.ex                 idFrom, canonical encoding, string form
lib/streaming_graph/node.ex                    GenServer
lib/streaming_graph/node_state.ex
lib/streaming_graph/node_router.ex
lib/streaming_graph/write_operations.ex        apply_write_operation/2
lib/streaming_graph/standing_query.ex          structs
lib/streaming_graph/standing_query/compiler.ex
lib/streaming_graph/standing_query/evaluator.ex   evaluate_subpattern/3, build_notification_messages/3
lib/streaming_graph/standing_query/manager.ex
lib/streaming_graph/standing_query/registry.ex
lib/streaming_graph/cypher/parser.ex           Cypher.Parser behaviour; decypher Port implementation
lib/streaming_graph/cypher/ast.ex
lib/streaming_graph/cypher/planner.ex          AST -> IR
lib/streaming_graph/cypher/functions.ex        idFrom, id, strId, text.urlencode, ...
lib/streaming_graph/one_shot/executor.ex
lib/streaming_graph/one_shot/expression.ex     expression evaluation
lib/streaming_graph/ingest.ex
lib/streaming_graph/testing.ex                 quiescence, helpers
test/support/batch_matcher.ex                  brute-force oracle (section 14.2)
test/support/synthetic_endpoint_data.ex        data generator (section 14.3)
SOURCES.md
LICENSE                                        MIT
```

---

## 14. Testing strategy

### 14.1 Unit tests

- `NodeId`: determinism, argument-order sensitivity, type sensitivity (`1`, `1.0`, `"1"`), map key order independence, 16-argument limit, string round trip.
- Write operations: idempotence, and property tests that any permutation and any duplication of an operation list yields the same state.
- Parser: one test per construct in section 10.2, asserting the AST. Planner: assert the IR and the compiled standing-query tree for the exfiltration pattern (the structure in section 8.2).
- Standing-query validation: each unsupported construct returns the documented error.

### 14.2 Correctness oracle for standing queries

Write a **brute-force batch matcher** (`BatchMatcher`) over a plain in-memory map graph that finds all root nodes satisfying a compiled pattern. Then, with `StreamData`:

1. Generate a random small graph (nodes with a `type` property, edges with types) and a random tree pattern.
2. Feed the graph's operations to the engine in a **random order, with random duplicates**.
3. `wait_for_quiescence`.
4. Assert the set of matched root ids equals the oracle's result.

This one property covers half-edge races, duplicate delivery, and lost updates. It is the most important test in the project.

Runtime sizing is configurable so CI can stress more cases without slowing local loops: `STREAMING_GRAPH_ORACLE_MAX_RUNS` (default `100` locally, CI `1000`) and `STREAMING_GRAPH_ORACLE_MAX_NODES` (default `5`; CI currently also `5`).

### 14.3 APT acceptance data

The published sample data is the primary end-to-end acceptance fixture, but it is opt-in: fetch it into git-ignored `tmp/sample_data/` with `mix streaming_graph.fetch_sample_data` and tag those tests `@tag :external_data` so the default suite never downloads it. For CI without network access, generate synthetic data in the same shape:

- Endpoint events: `pid`, `event_type` in {WRITE, READ, DELETE, SEND, SPAWN, RECEIVE}, `time`, `object` (a file path or an address).
- Network events: `src_ip`, `src_port`, `dst_ip`, `dst_port`, `proto`, `time`, `detail`.
- Mostly benign noise, plus **one** planted exfiltration sequence (write by one process, read by another, delete by the reader, send by the reader), in shuffled positions.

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

**M6. One-shot executor and ingest.** Anchors, expand, filter, set, create, with, return; `ingest_ndjson_file`; outputs with enrichment. *Done when:* the MVP acceptance in section 2.3 passes end to end from Cypher text.

**M7 (post-MVP).** Tiers 1-3 of the parser, persistence, historical queries, an HTTP API compatible with a graph exploration UI, `MULTIPLE_VALUES` mode.

---

## 16. Risks and open questions

1. **Root with no local predicates.** In the exfiltration pattern the root (file) has no predicate, so every node subscribes to all its neighbors. Mitigations to evaluate later: root the tree at the most selective vertex and route the result back to the returned variable; cache neighbor properties; skip subscriptions whose child predicates obviously fail.
2. **Re-emission semantics.** Should a root that flips `true -> false -> true` emit a second match? Check the public standing-query docs and decide; document it.
3. **Same-query visibility.** The public Cypher-differences page says `MATCH` does not see later updates in the same query; an older release note says ad hoc queries now reflect `SET`/`REMOVE` made during the query. Decide per the newest docs and verify against a local run if possible. Not needed for the MVP.
4. **Time values.** Determine whether sample `time` fields are numbers or ISO strings and implement comparison accordingly.
5. **Memory growth.** No eviction without persistence. Acceptable for the MVP; a node-sleep design is needed before real workloads.
6. **Stale property overwrites.** Last-write-wins can be regressed by replays of older records for mutable properties. Not an issue for the immutable data in the MVP.
7. **Relationship uniqueness.** Cypher forbids reusing one relationship twice within a match; existence-checking subscriptions are looser. Irrelevant for the exfiltration pattern, but write a test documenting the difference.
8. **Self-loops.** Allowed. A node may hold a half-edge to itself, and a candidate neighbor may be the same node as the subscriber/parent when local half-edges make it one; the protocol does not special-case this (Quine allows self-loops). Keep it in mind for evaluation/witness tests.
8. **Non-monotonic changes.** Property overwrites and (later) deletions can retract answers; retraction of emitted matches is unspecified.

---

## 17. Allowed sources

Design from public documentation only. Record each use in `SOURCES.md`.

- Quine documentation site (`quine.io`): the Cypher-vs-Neo4j differences, Cypher enhancements, functions, and procedures pages, standing queries, ingest streams, core concepts (architecture, indexing / id provider, delivery guarantees, data modeling), and the APT detection recipe page (for behavior and scenario only; do not copy its YAML).
- Quine public REST API reference: https://quine.io/reference/rest-api/?av=v2#/ (API shape only; REST API is out of MVP scope).
- The openCypher project: language specification, grammar (EBNF/XML), and TCK, under Apache-2.0.
- `jason` and `stream_data` documentation.

Forbidden: any source code from `github.com/thatdot/quine`.
