# Architecture diagrams

Visual companion to [`docs/ARCHITECTURE.md`](ARCHITECTURE.md). Every diagram below is derived from that document and cites the section it summarizes; nothing here adds behavior. Clean-room note: only sources already recorded in [`SOURCES.md`](../SOURCES.md) were used.

## 1. Overall system shape and MVP scope

Source: [`ARCHITECTURE.md` §2 (scope)](ARCHITECTURE.md#2-scope), [§5 (process architecture)](ARCHITECTURE.md#5-process-architecture), [§8 (standing queries)](ARCHITECTURE.md#8-standing-queries), [§9 (one-shot queries)](ARCHITECTURE.md#9-one-shot-queries), [§11 (ingest and outputs)](ARCHITECTURE.md#11-ingest-and-outputs).

```mermaid
flowchart LR
  cypher["Cypher text<br/>(§10)"]
  plan["Parser + planner<br/>AST -> IR (§10.1)"]
  standing["StandingQuery.Compiler<br/> StandingQueryManager (§8)"]
  oneshot["OneShot.Executor<br/>(§9)"]
  ingest["NDJSON ingest<br/>(§11.1)"]
  writes["Write operations<br/>(§6)"]
  nodes["In-memory graph of<br/>node processes (§5)"]
  rows["One-shot rows<br/>(§9)"]
  output["Output callback with optional<br/>enrichment query (§11.2)"]

  cypher --> plan
  plan --> standing
  plan --> oneshot
  ingest --> oneshot
  oneshot --> writes
  writes --> nodes
  nodes --> standing
  standing --> nodes
  standing --> output
  oneshot --> rows
```

MVP boundaries (§2.1-2.3):

```mermaid
flowchart LR
  subgraph MVP_IN["MVP in (§2.1)"]
    i1["Nodes as processes:<br/>properties, labels, typed directed edges"]
    i2["Deterministic idFrom identity"]
    i3["Cypher subset, parsed with nimble_parsec"]
    i4["One-shot queries,<br/>including ingest and enrichment"]
    i5["Standing queries in DISTINCT_ID mode<br/>over tree-shaped patterns"]
    i6["NDJSON ingest + callback output"]
  end

  subgraph MVP_OUT["Not in MVP (§2.2)"]
    o1["REST API, exploration UI"]
    o2["Persistence, journals, snapshots,<br/>historical queries"]
    o3["Recipes, Kafka and other ingest sources"]
    o4["Clustering, MULTIPLE_VALUES mode"]
    o5["Gremlin, LLM procedures,<br/>atomic property procedures"]
  end
```

## 2. Process tree

Source: [`ARCHITECTURE.md` §5](ARCHITECTURE.md#5-process-architecture) and [§5.1](ARCHITECTURE.md#51-quiescence-test-support). `NodeRouter` addresses nodes but is not itself a child in the application tree.

```mermaid
flowchart TB
  app["StreamingGraph.Application"]
  registry["NodeRegistry<br/>Registry, unique node_id"]
  supervisor["NodeSupervisor<br/>DynamicSupervisor, restart: :temporary"]
  sq_registry["StandingQueryRegistry<br/>ETS, read-only for nodes"]
  sq_manager["StandingQueryManager<br/>GenServer"]
  counter["InFlightCounter<br/>:counters ref, for quiescence"]
  ingest_supervisor["IngestSupervisor<br/>Task.Supervisor"]
  node["Node GenServers<br/>one per node, started lazily"]
  router["NodeRouter.send_to_node/2<br/>lookup/start + GenServer.cast"]

  app --> registry
  app --> supervisor
  app --> sq_registry
  app --> sq_manager
  app --> counter
  app --> ingest_supervisor
  supervisor --> node
  router -.-> node
```

## 3. Data and write flow

Source: [`ARCHITECTURE.md` §6](ARCHITECTURE.md#6-node-state-and-write-operations) and [§8.6](ARCHITECTURE.md#86-when-to-call-evaluate_subpattern). Writes are idempotent; only a real state change triggers standing-query work.

```mermaid
flowchart LR
  operation["Write operation (§6)<br/>set_property | add_label | add_half_edge"]
  apply["apply_write_operation/2"]
  changed{"Changed?"}
  state["NodeState (§6)<br/>properties, labels, half_edges"]
  idle["No standing-query work"]
  evaluate["Re-evaluate participated<br/>standing queries (§8.6)"]

  operation --> apply --> changed
  changed -->|yes| state --> evaluate
  changed -->|no| idle
```

Creating one edge sends two independent operations (§6.1). There is no cross-node transaction, so the two half-edges can land in either order.

```mermaid
sequenceDiagram
  participant Executor as Executor (§6.1)
  participant Router as NodeRouter
  participant NodeA as Node a
  participant NodeB as Node b

  Executor->>Router: add_half_edge(outgoing, EVENT, b_id)
  Router->>NodeA: cast write operation
  Executor->>Router: add_half_edge(incoming, EVENT, a_id)
  Router->>NodeB: cast write operation
  Note over NodeA,NodeB: One half-edge can arrive before the other, see section 8.4
```

## 4. Standing queries

### 4.1 Protocol message flow

Source: [`ARCHITECTURE.md` §8.4](ARCHITECTURE.md#84-protocol-messages-the-entire-vocabulary). The manager is a subscriber whose required half-edge is `nil`; root answers become matches only on a `false -> true` transition.

```mermaid
sequenceDiagram
  participant Manager as StandingQueryManager
  participant Parent as Parent node
  participant Child as Child neighbor

  Manager->>Parent: register_standing_query
  Parent->>Child: subscribe_to_subpattern(standing_query_id, subpattern_id, parent_id, required_half_edge)
  Child-->>Parent: subpattern_answer_changed(standing_query_id, subpattern_id, child_id, boolean)
  Parent->>Parent: Store answer and re-evaluate parent subpattern
  Parent->>Manager: standing_query_matched(standing_query_id, root_id)
  Note over Parent,Child: A yes answer needs local predicates, child answers, and the reciprocal half-edge, see section 8.4
```

### 4.2 Evaluation loop

Source: [`ARCHITECTURE.md` §8.5](ARCHITECTURE.md#85-evaluation-algorithm). This is a pure function returning `{new_state, messages}`; processes do the sending.

```mermaid
flowchart TB
  start["evaluate_subpattern(node_state, standing_query, subpattern_id)"]
  local["1. Check local predicates on properties and labels"]
  candidates["2. Find candidate neighbors by direction and edge type"]
  subscribe["3. Subscribe to unasked neighbors"]
  children["4. Every child requirement has a neighbor that answered yes?"]
  combine["5. matches = local predicates AND child answers"]
  notify["6. Notify each subscriber if its gated answer changed"]
  result["Return new state and outgoing messages"]

  start --> local --> candidates --> subscribe --> children --> combine --> notify --> result
```

## 5. One-shot query pipeline

Source: [`ARCHITECTURE.md` §9](ARCHITECTURE.md#9-one-shot-queries). Pull-based and stateless: start at anchors, expand along half-edges, build rows, then apply remaining clauses. `predicate_holds?/2` and `neighbor_ids/3` are shared with the standing-query engine (§9.1).

```mermaid
flowchart LR
  plan["IR plan (from §10)"]
  anchor["Anchor<br/>id(variable) expression or full scan (§9.2)"]
  expand["Expand / CheckEdge<br/>follow or verify half-edges (§9.3)"]
  filter["Filter<br/>per-row boolean expressions"]
  writes["SetProperty / SetLabel / CreateEdge<br/>write operations (§9.3)"]
  batch["Batch writes per node;<br/>GenServer.call returns after apply (§9.5)"]
  project["With / Return / Distinct<br/>project and deduplicate rows"]
  rows["Rows"]

  plan --> anchor --> expand --> filter --> project --> rows
  filter --> writes --> batch
```

## 6. Cypher parser and planner pipeline

Source: [`ARCHITECTURE.md` §10.1](ARCHITECTURE.md#101-pipeline), [§10.5](ARCHITECTURE.md#105-planner-rules-dialect-behavior-to-implement). Parse once and cache the plan; ingest queries run per record and must not be re-parsed.

```mermaid
flowchart LR
  text["query text"]
  parser["Cypher.Parser<br/>nimble_parsec (§10.4)"]
  ast["AST<br/>mirrors syntax"]
  planner["Cypher.Planner<br/>WHERE conjuncts -> local predicates or Filter (§10.5)"]
  ir["IR<br/>pattern graph + predicates + projections"]
  compiler["StandingQuery.Compiler<br/>(§8.2)"]
  executor["OneShot.Executor<br/>(§9)"]
  tree["compiled standing-query tree"]
  rows["query rows"]

  text --> parser --> ast --> planner --> ir
  ir --> compiler --> tree
  ir --> executor --> rows
```

Unsupported grammar fails with `unsupported_syntax`; parser failures carry line, column, and message (§10.1). Both executors consume the same IR, not each other's state.

## 7. Ingest and output flow

Source: [`ARCHITECTURE.md` §11.1](ARCHITECTURE.md#111-ingest) and [§11.2](ARCHITECTURE.md#112-standing-query-outputs).

Ingest: parse the query once, stream NDJSON unordered, and return after all writes are applied (§11.1). Tests then wait for quiescence (§5.1).

```mermaid
flowchart LR
  file["NDJSON file"]
  stream["Task.async_stream<br/>max_concurrency, ordered: false"]
  decode["Jason decode per line"]
  malformed["Count and log malformed lines; continue"]
  plan["Cached ingest plan<br/>$that bound to decoded record"]
  writes["Write operations (§6)"]
  nodes["Node processes (§5)"]
  done["All writes applied"]

  file --> stream --> decode
  decode -->|malformed| malformed
  decode -->|ok| plan --> writes --> nodes --> done
```

Output: on a match, build the result row, optionally enrich it, then send each row to its destination (§11.2).

```mermaid
flowchart LR
  match["standing_query_matched (§8.4)"]
  row["Row: result_column_name -> root_node_id"]
  enrichment["Optional enrichment query<br/>bound to the parameter (§11.2)"]
  destination["Destination callback"]
  cascade["Enrichment writes (§6)"]

  match --> row --> enrichment --> destination
  enrichment --> cascade
```

## 8. Module map

Source: [`ARCHITECTURE.md` §13](ARCHITECTURE.md#13-module-layout) and [§12](ARCHITECTURE.md#12-public-api-mvp). Split into two views to keep each readable.

Public API and graph core:

```mermaid
flowchart LR
  api["lib/streaming_graph.ex<br/>public API (§12)"]
  app["lib/streaming_graph/application.ex"]
  node_id["lib/streaming_graph/node_id.ex<br/>idFrom, encoding, string form (§4.1)"]
  router["lib/streaming_graph/node_router.ex"]
  node["lib/streaming_graph/node.ex<br/>GenServer (§5)"]
  node_state["lib/streaming_graph/node_state.ex"]
  writes["lib/streaming_graph/write_operations.ex"]
  ingest_supervisor["lib/streaming_graph/ingest.ex<br/>(§11.1)"]
  testing["lib/streaming_graph/testing.ex<br/>quiescence (§5.1)"]

  api --> app
  api --> node_id
  api --> router
  api --> ingest_supervisor
  app --> node
  router --> node
  node --> node_state
  node_state --> writes
```

Cypher front end and query engines:

```mermaid
flowchart LR
  lexical["cypher/lexical.ex"]
  parser["cypher/parser.ex<br/>nimble_parsec"]
  ast["cypher/ast.ex"]
  planner["cypher/planner.ex<br/>AST -> IR"]
  functions["cypher/functions.ex<br/>idFrom, id, strId, text.urlencode"]

  standing["standing_query.ex + compiler.ex<br/>+ evaluator.ex + manager.ex + registry.ex (§8)"]
  one_shot["one_shot/executor.ex<br/>+ expression.ex (§9)"]

  lexical --> parser --> ast --> planner
  planner --> functions
  planner --> standing
  planner --> one_shot
```

## 9. Milestone dependency graph

Source: [`ARCHITECTURE.md` §15](ARCHITECTURE.md#15-milestones-and-acceptance-criteria). Work proceeds milestone by milestone; M7 is explicitly post-MVP.

```mermaid
flowchart LR
  m0["M0 Skeleton<br/>mix project, CI, SOURCES.md"]
  m1["M1 Node identity<br/>NodeId + unit tests (§14.1)"]
  m2["M2 Node processes and writes<br/>router, state, half-edges, quiescence"]
  m3["M3 Pattern IR and oracle<br/>hand-built exfiltration IR (§8.2, §14.2)"]
  m4["M4 Incremental standing-query engine<br/>oracle property test, one synthetic match"]
  m5["M5 Cypher parser tier 0 + planner<br/>four example queries (§10.2)"]
  m6["M6 One-shot executor and ingest<br/>MVP acceptance end to end (§2.3)"]
  m7["M7 Post-MVP<br/>parser tiers, persistence, API, MULTIPLE_VALUES"]

  m0 --> m1 --> m2 --> m3 --> m4 --> m5 --> m6 --> m7
```
