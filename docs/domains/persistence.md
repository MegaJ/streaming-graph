# Persistence domain

Design for persisting node state, node metadata, and compiled standing_query
plans. Agreed in the architecture discussion of 2026-12 (ticket `sg-k4j`).
**Status: design only — nothing here is implemented yet.** Section 14 breaks
the work into tickets.

The MVP keeps everything in memory (`docs/ARCHITECTURE.md` section 2.2). This
domain doc defines what replaces that, without changing the protocol model:
every node is still a process, writes still flow per-node through
`NodeRouter`, and mailbox-order independence still holds. Persistence adds
two behaviors the MVP never had: state survives crashes, and state can leave
memory and come back on demand.

---

## 1. Goals and decisions

| Decision | Choice |
| --- | --- |
| Durability contract | WAL before ack: a write batch is durable before its caller learns it applied |
| Standing_query delivery | At-least-once: duplicates after crash/redelivery are acceptable; silent drops are not |
| Store scope v1 | `Persistence.Store` behaviour; adapters `Store.RocksDB` (real) and `Store.Memory` (tests) |
| Later stores | Scylla/Cassandra on the roadmap; the behaviour contract is written for them now (section 10.3) |
| Serialization | JSON codec v1 behind a versioned, checksummed envelope (section 9) |
| Eviction | v1: idle → hibernate only (safe). Kill path (pressure) is **deferred**, with its open issues recorded in section 7.4 |
| Floats | NaN/Inf are an error at the write boundary. The BEAM does not produce them; if user data carries one, reject it |
| Restore | Load materialized state + replay the journal tail. Same path for crash recovery and deliberate eviction |

Non-goals for v1: historical (time-travel) queries (the journal accommodates
them later, section 4.4), swapping the store under a live graph (future, like
any full-store migration), multi-node clustering, and an automatic memory
governor process (explicit eviction API first).

## 2. Process topology: the node process is the write serializer

The node GenServer exists for exactly one reason: **to serialize writes and
standing_query transitions for its node.** From the API user's perspective
the node is always there — that is an invariant. No caller can ever observe
whether a process is alive.

```
caller ──ETS lookup (node table)──▶ alive? ──yes──▶ call/cast the node process
                                              └──no──▶ read state from the store; no process
write  ──ETS lookup──▶ not alive? ──▶ spawn process ──▶ load state from store ──▶ apply
```

- **Cold reads never spawn a process.** A snapshot read of a dead or
  never-written node is a store point-get, decoded in the caller. A
  standing_query evaluator walking a neighborhood of evicted nodes does N
  lookups and starts zero processes.
- **Writes spawn and load.** `NodeRouter.send_to_node/3` for a cold node
  starts the process, which loads its persisted state before applying the
  first message.
- **Reads of a node while it persists wait in its mailbox.** The node's state
  is mid-transition during batch handling; a concurrent reader would race.
  The wait is the persist time itself (section 11). Reads of every other
  node are untouched — they are other processes.
- **MVP change:** `get_node_snapshot/2` on a never-written node stops
  spawning an empty node process (architecture section on reads creating
  empty nodes, GitHub #69). With persistence, a cold miss is an empty
  snapshot from the store: no process, no side effect.

The store handle is a shared resource (a RocksDB NIF resource; later a
connection pool). Nodes call it directly from their own handling. There is
**no persistence GenServer on the write path** — the only call is the
existing `NodeRouter.apply_write_operations/3` round trip.

**Not in v1 (revisit only if benchmarks demand it):** a per-batch worker
process could let the node keep answering reads while the disk write runs,
merging the result when the write lands. The idea is technically sound — it
shares the seam that section 4.5's async mode moves through — but it buys
read concurrency only when persist latency actually starves readers
(µs–sub-ms in v1), at the cost of a memory-ahead-of-disk window, an ack path
that must still wait for durability, and the ordering control moving to the
writer anyway. If the sg-r9y benchmarks show read waits behind fsync p99,
this revisits; until then, the node writes on its own.

One store instance serves one graph instance, matching the per-graph
component model (`Graphs.fetch_component/2`).

## 3. Durability model

### 3.1 The durability unit is one node's write batch

Per handled batch, in order:

| Step | Blocking? | Notes |
| --- | --- | --- |
| 1. Apply write operations to in-memory state | — | as today |
| 2. Persist (journal record + materialized node state) | yes, inline | direct store call, µs–sub-ms in v1 |
| 3. Evaluate standing queries against the new state | — | |
| 4. Deliver matches / send cascades | — | **at-least-once boundary — step 5 comes after** |
| 5. Persist standing_query state deltas | yes, inline | see section 5 |

Steps 2 and 5 are two store writes of one process's own state; they may be
issued as one write when no notification intervenes. Steps 4 and 5 must not
swap: if the standing_query deltas were durable *before* the notification
was sent, a crash between the two would restore a state that already claims
the match was handled — while the match was never delivered. The worst case
under the chosen order is a duplicate on replay (section 5), never a silent
drop.

### 3.2 Why this ordering

With WAL-before-ack the store is never behind the process for *acked*
writes. The process state is a materialized cache of durable state; it is
more up to date only for in-flight, unacked work — exactly the work a crash
loses anyway. That is what makes eviction trivial (kill = exit, no
checkpoint step) and cold reads sound.

### 3.3 Batch writes: the shim we do not have to build

RocksDB's write path group-commits concurrent writers' records into shared
WAL/memtable writes. Per-node synchronous writes therefore amortize fsync
without our own batching layer. A RocksDB group commit may cover records
from many logical batches at once; that is irrelevant to recovery —
**durability and recovery are per-record**, and RocksDB's batch boundaries
are never our boundaries.

### 3.4 Sequences and the journal

- A per-graph `graph_seq` (an `:atomics` counter) is stamped when the
  executor creates a write batch. On boot it initializes to
  `max(seq in journal) + 1`, never from a stale in-memory value:
  monotonicity across restarts comes from the journal.
- **Journal record:** `{graph_seq, node_id, [write_ops], source, timestamp}`
  (section 4.2). Keyed by `graph_seq`; records appear in arrival order, not
  seq order, and readers tolerate that.
- **Node-state record carries `last_seq`** — the highest `graph_seq` that
  node has persisted. This is the per-node watermark that scopes tail
  replay exactly (section 6).
- **Every state mutation goes through step 2.** A mutation outside the
  apply-persist path is invisible to crash recovery and to eviction. This is
  the invariant to enforce in review.

## 4. Watermarks: three, not to be confused

### 4.1 RocksDB's internal sequence

Never ours, never consulted. WAL record granularity is what matters; internal
flush/compaction bookkeeping cannot lose a WAL-committed record.

### 4.2 `graph_seq`

Per-node journal ordering, used by tail replay (section 6) and journal
retention (section 8.2).

### 4.3 The ingest watermark (per stream)

**"Journaling" a batch means appending its record to the `journal` table and
waiting for the store write to return.** It is save/persist — for RocksDB,
durable on disk (WAL fsync) by the time the call returns — with an ordering
guarantee attached: per node, journal order matches processing order.

The **ingest watermark marker** is a specific kind of journal record,
`{:ingest_watermark, stream_id, offset}` — the engine's own durable
statement that everything derived from ingest records up to that offset is
durable.

The watermark definition itself: "every write batch derived from ingest
records up to offset O of stream S is durably journaled." This is a
distributed fact spanning many nodes; no single node knows it, so it has an
owner: **the ingest stream's coordinator process.** In v1 the tracking
mechanism is already there — the executor's write path is synchronous calls
that return after the node journaled the batch:

```
Kafka batch K consumed
  → executor submits write batches, one per node touched (each call returns after journal write)
  → all calls returned ⟹ every node batch derived from K is durable, by construction
  → coordinator appends one journal record: {:ingest_watermark, S, offset_high}
  → only now commit offsets to Kafka
```

Spelled out with one Kafka batch: batch `B_0` contains records whose writes
touch nodes `N_0 … N_n`. Node `N_i` receives its writes as one subset batch
`N_i_0`, applies them, journals that batch, and the executor's call returns.
When the coordinator has seen every such call for `B_0` return, it journals
the marker for `B_0`'s offset range and commits Kafka offsets. There is no
bigger cross-node write anywhere in this: each node batch is independently
durable, and the marker is bookkeeping *about* them, written afterwards.

Journal records carry `source: [{stream_id, offset_range}]` — for debugging
today, and the time axis for historical queries later.

### 4.4 Crash windows around the marker

- **Crash after node batches journaled, before the marker** (diagram:
  section 12.2): the node batches are durable but no marker covers them.
  Resume point is the last marker (or Kafka's committed offsets); Kafka
  redelivers; write batches regenerate and reapply. Safe because node-state
  operations are idempotent by construction — properties, labels, and
  half-edges are maps and sets, so replaying a write operation never changes
  the resulting state. Standing_query transitions may re-fire: duplicates,
  covered by section 5.
- **Crash after marker, before Kafka offset commit** (diagram: section
  12.3): Kafka resumes from its own committed offsets and redelivers; same
  idempotent reapply.

The boundary is always Kafka's committed offsets. The marker's job is to
guarantee that everything before that boundary is engine-durable, to give
boot a reconciliation check (marker behind Kafka's committed offset is an
alarm; the ordering above makes it impossible), and to answer "where do I
resume" if Kafka offsets are ever lost or reset.

### 4.5 The async future (network stores)

When writes go async (Cassandra/Scylla, where a round trip costs 2–10 ms),
call returns stop being the ack. Then each node batch is tagged with the
ingest batch ids it came from; nodes ack after journaling; the coordinator
keeps an outstanding-set per in-flight batch and writes the marker only when
the set drains. The marker record and its ordering invariants are identical
in both modes — designing the marker now does not paint us into the async
corner.

```mermaid
sequenceDiagram
    participant K as Kafka
    participant C as Stream coordinator
    participant N as Node processes
    participant S as Store
    K->>C: batch B1 (records w, x, y)
    C->>N: write batches, tagged with B1 (async, no call return)
    N->>S: journal each batch, then ack progress
    N-->>C: ack (node, batch id)
    Note over C: outstanding-set drains when every node that B1 touched has acked
    C->>S: journal marker (ingest_watermark, stream_id, offset)
    C->>K: commit offsets
```

## 5. Standing_query delivery: at-least-once (decided)

If standing_query state deltas were persisted *before* notifications fire, a
crash in that window would restore a node whose standing_query state says
"already processed" while the match was never delivered — and the triggering
data never re-arrives. That is a **silent permanent drop**, which the
standing_query contract cannot have.

So the deltas are persisted **after** notifications (section 3.1, step 5),
and restore replays the journal tail to re-derive anything not yet reflected
in the snapshot (section 6). A crash can then cause a **duplicate** match;
it can never cause a silent miss. Consumers of standing_query matches must
tolerate duplicate delivery — this goes in the public API documentation.

## 6. Restore protocol

Restore is the same path whether the node crashed or was deliberately
evicted: there is no "restart from hibernation" distinction and no
checkpoint step — with WAL-before-ack the node is always already durable.

On spawn (write arrives):

1. Load the materialized state record (properties, labels, half-edges,
   standing_query states, `last_seq`).
2. Replay the journal tail: records with `seq > last_seq` for this
   `node_id`, applied in seq order. Gaps are tolerated — a missing record
   was never acked.
3. Re-emit standing_query matches and cascades the snapshot did not reflect.
   **Duplicates possible, drops not** (section 5).

On boot (whole graph):

1. Open the store; initialize the `graph_seq` counter from the journal.
2. Load compiled standing_query plans (section 8.3) and re-register them —
   reload, not recompile.
3. Read the latest `{:ingest_watermark, S, offset}` per stream and reconcile
   against the ingest sources (section 4.4).
4. Nodes restore lazily, as writes and reads touch them.

## 7. Eviction: hibernate first, kill only under pressure

Two layers, because killing has one real hazard and hibernation has none:

- **Idle → hibernate** (short idle, default 5 s, configurable). The process
  never dies, so no message can be dropped. The timer resets on writes and
  standing_query transitions — **not on reads**: reads bypass the process by
  design, so a node that is only being read has no reason to exist.
- **Deeper pressure → kill — DEFERRED, not in v1.** The kill path
  (`evict_node/2`, the tombstone drain protocol) is designed below so the
  analysis survives, but it is explicitly **not scheduled and not to be
  implemented** until the issues in section 7.4 are resolved. In v1, memory
  pressure is the host's problem, and the host's lever is a full
  `stop_graph` / `start_graph` cycle — which is safe *today* because every
  node restores from the store on demand (section 6).

### 7.1 The kill path's drain protocol (deferred design — do not implement yet)

Order matters, and it is stated once here — section 7.2 walks the residual
race, section 7.4 lists the open issues, section 12.4 draws it:

1. The eviction request travels through the mailbox like an ordinary
   message. When the node processes it, it **atomically replaces its
   node-table entry with a `:draining` tombstone** — one ETS operation.
   From that instant, fresh resolutions never return the old pid, and
   **spawn-on-write is blocked while the tombstone stands**.
2. **Drain:** process every message already in the mailbox — exactly the
   ones senders resolved before the tombstone went up. The node is still
   the *sole writer* for its node through the whole drain, so every batch
   applies and persists normally, call replies go out, and per-batch
   durability (section 3.1) is undisturbed.
3. Clear the tombstone and exit. No final checkpoint is needed (section
   3.2): every drained batch already persisted itself.

**Why the tombstone is load-bearing.** Deleting the table entry and *then*
draining — the ordering an earlier draft of this section literally
described — is strictly worse than the documented race: a plain delete
lets a sender resolve a miss and spawn a *new* process while the old one is
still applying and persisting queued writes. That is two writers for one
node, and the old process's late persist can overwrite acked state with a
lower `last_seq` (data regression, not just a lost message). The tombstone
closes that: a spawn can only start once the tombstone clears, which is
after the old writer is gone. The cost: a caller resolving onto a tombstone
retries with short bounded backoff (the drain is bounded by the
pre-tombstone queue) and then falls back to a cold read from the store,
which never blocks on the draining node.

The **node table** here is the per-graph registry ETS owned by
`NodeRegistry`: a `:public` table mapping `node_id` to the live node pid
(architecture section 5, phase-1 ref resolution). Every `NodeRouter`
addressing step reads it — one ETS lookup, then a direct send to the
resolved pid. There is no GenServer hop.

### 7.2 The documented race (deferred path): who sends, who receives, what gets lost

Actors, concretely:

- **Sender:** any process that has already resolved node B's pid from the
  node table. For executor writes and snapshot reads, that sender is the
  executor, using a `GenServer.call`. For standing_query propagation, the
  sender is *another node process* (node A, whose evaluator just matched)
  sending a propagated/cascade **cast** to node B.
- **Receiver:** node B — the process being evicted.
- **Evictor:** whoever calls `StreamingGraph.evict_node/2` (the host, later
  a memory governor).

The race, step by step (consistent with the tombstone protocol in 7.1) —
including the case where the sender reads the pid *just* before the
tombstone lands, which is the canonical stale-pid window:

1. Node A resolves B's pid from the node table and casts to it. The read
   and the tombstone swap race: whichever way it goes, A holds a pid that
   is valid *now* and stale *soon*.
2. The evictor's `:evict` message lands in B's mailbox (it is an ordinary
   message, so it is processed in order with everything already queued).
3. B swaps its node-table entry for the `:draining` tombstone, drains its
   mailbox — still the sole writer — clears the tombstone, and exits. Its
   state is already durable; every batch the drain applied persisted
   itself.
4. A's in-flight cast is addressed to the old pid, and **its outcome
   depends only on when it arrives**:
   - *before the drain finishes* → processed normally: sole writer, batch
     applies and persists, replies go out. No harm.
   - *between the drain's last queue-empty check and the exit* → silently
     discarded. This is **the** documented race; note the tombstone does
     not shrink this window — what it guarantees is only that no second
     writer exists.
   - *after the exit* → silently discarded.
   - A *call* in the same window recovers in every case (dead-pid exit →
     re-resolve). A cast cannot detect anything.
5. The stale cast can never alias the *next* incarnation: a respawned node
   has a fresh pid and BEAM pids are not reused in practice, so the worst
   outcome is a lost message — never a message delivered to the wrong
   writer. Senders that resolved *after* the tombstone never reached B at
   all (retry or cold read), and no second writer ever started.

The same loss class exists for a crash (the MVP accepts it and lets tests
fail loudly), but eviction would make it routine rather than exceptional.
The two sender classes differ in what they can do about it:

- **Calls** (executor writes, snapshot reads) detect the dead pid — the
  caller gets an exit — and recover by re-resolving: cold read from the
  store, or spawn-and-load on write. Safe.
- **Casts** (node-to-node standing_query propagation) cannot detect a dead
  destination. This is the exposed class: a dropped cascade can silently
  miss a standing_query update.

```mermaid
sequenceDiagram
    participant A as Node A (sender)
    participant B as Node B (victim)
    participant G as Node table (ETS, node_registry)
    participant R as Evictor (evict_node/2)
    A->>G: resolve node B id to pid
    A-->>B: cast (standing_query propagation, in flight)
    R->>B: evict (ordinary mailbox message, processed in order)
    B->>G: replace entry with :draining tombstone
    Note over A: later resolutions see the tombstone and retry or cold-read<br/>spawn-on-write is blocked, so there is never a second writer
    B->>B: drain mailbox (only messages queued before the tombstone,<br/>still the sole writer, each batch persists)
    B->>G: clear tombstone
    B->>B: exit
    Note over A,B: the in-flight cast that resolved before the tombstone can<br/>still land after exit and is silently dropped<br/>(same class of loss as a crash, documented above)
```

Known principled fixes, both deferred (not smuggled into v1):

1. durable per-sender sequence counters so casts become at-least-once
   redeliverable, or
2. cascade redelivery via journal replay.

Known principled fixes, both deferred (not smuggled into v1):

1. durable per-sender sequence counters so casts become at-least-once
   redeliverable, or
2. cascade redelivery via journal replay.

### 7.3 Eviction tests

**v1 (hibernate only, ticket `sg-595.8`):**

- After the idle timeout, an idle node's process is hibernating; a write or
  read that arrives hibernates-it-back transparently, with state identical
  to before (roundtrip through the persist path).
- Hibernation resets on writes and standing_query transitions and *not* on
  reads-only traffic, per section 7's policy.

**Deferred kill path (carry over with the deferral):**

Two hammer tests, both running one node while `evict_node/2` loops:

1. **Eviction hammer with write calls (kill-path gate).** Drive executor
   write *calls* at the node while evicting it in a loop. Assert: every
   call's write landed (the final materialized state contains the union of
   all acked writes — no regression to a lower `last_seq`), and the graph's
   in-flight counter returns to zero. Calls detect death and re-resolve, so
   this must pass once the kill path exists; it is the regression test for
   the two-writer hazard (section 7.1).
2. **Eviction hammer with casts (acceptance gate for the deferred fix).**
   The same loop with standing_query casts. Until fix 1 or 2 above lands,
   the documented race makes a pre-tombstone-resolved cast droppable, so
   the assertion is bounded behavior: in-flight counter returns to zero,
   state equals the union of acked writes, nothing crashes. When the
   at-least-once cast fix lands, this test tightens to "every cast landed"
   and becomes its acceptance test.

### 7.4 Deferred kill-path issues (open, listed so they survive)

The kill path is deferred; these are the issues anyone picking it up must
resolve first. They are the reason for the deferral, in roughly descending
order of severity:

1. **Stale-pid drop window (unresolved by the tombstone).** A sender that
   reads the pid just before the tombstone swap holds a pid whose in-flight
   cast lands processed, dropped-mid-drain, or dropped-after-exit
   depending on arrival timing (section 7.2, step 4). The tombstone
   guarantees *no second writer*; it does **not** shrink this window.
   Closing it requires the at-least-once cast fix (per-sender sequence
   counters or cascade redelivery). Until then, kill is a mechanism that
   can silently lose standing_query propagation.
2. **Drain termination under sustained arrivals.** "Drain to empty" can
   livelock if senders keep messaging during the drain; the tombstone is
   what bounds it (post-tombstone sends never reach the old process). Any
   implementation without the tombstone — or with a cleared-too-early
   tombstone — reintroduces both livelock and the two-writer hazard.
3. **Tombstone ownership and crash cleanup.** Who sets and clears the
   tombstone? If the victim clears it on exit and the victim *crashes*
   mid-drain instead, the tombstone leaks and the node becomes
   unreachable (spawn blocked) until manual repair. Needs an owner with a
   monitor (the evictor, or the registry process), or a boot-time sweep
   that clears stale tombstones.
4. **Tombstone retention policy after exit.** Clearing at exit keeps
   spawns fast but leaves the pre-exit retry window tight; a lingering
   grace tombstone widens safety at the cost of spawn latency. Needs a
   policy and the hammer tests of 7.3 to tune it.
5. **Quiescence before exit.** Whether the drain should also verify the
   graph's in-flight counter is zero for this node before exiting, or exit
   regardless, is unresolved.
6. **Policy inputs missing.** When hibernation stops being enough (state
   size vs. node count vs. RSS), and what the kill thresholds are, need
   the sg-r9y benchmark data that does not exist yet.

With the kill path deferred, **hibernate is the only v1 eviction policy**,
and memory pressure in v1 is the host's problem — whose lever is a full
`stop_graph` / `start_graph` cycle, safe today because every node restores
from the store on demand (section 6). An automatic memory-governor process
is a later ticket on top of the (resolved) kill-path primitives.

## 8. Tables

Four adapter-neutral tables per graph. On RocksDB these are column families;
the `Store.Memory` adapter backs them with ETS.

### 8.1 `node_state` — the materialized graph

| | |
| --- | --- |
| Key | `node_id` (16 bytes, canonical encoding) |
| Value | `{last_seq, encoded NodeState}` — properties, labels, half-edges, standing_query states, in the envelope (section 9) |
| Written by | node processes (steps 2 and 5 of section 3.1) |
| Read by | cold snapshot reads; node restore; scans |
| Retention | never pruned — this is the graph |

This is also the **node metadata store**: "all the nodes in the graph" means
every `node_id` ever written lives here, and graph-wide scans read from it
instead of the process registry. Scan support is best-effort per adapter
(section 10.3) and does not create nodes for un-reified ids (GitHub #96
remains the documented blind spot).

### 8.2 `journal` — the ordered log of applied write batches

| | |
| --- | --- |
| Key | `graph_seq` (8-byte big-endian) |
| Value | `{:batch, node_id, ops, source, timestamp}` or `{:ingest_watermark, stream_id, offset}` |
| Written by | node processes; stream coordinators (markers) |
| Read by | tail replay (restore); boot reconciliation; retention pruning |
| Retention | capped at 100 MB by default; prune oldest only behind the committed watermark floor. Revisit when historical queries arrive |

Not "total persistence": node states, standing_query plans, and meta are
separate. Only the journal is prunable, and only behind watermarks.

### 8.3 `standing_query` — compiled plans

| | |
| --- | --- |
| Key | standing_query id |
| Value | the compiled execution plan (already translated from the Cypher AST), envelope-wrapped |
| Written by | `StandingQuery.Manager` at registration |
| Read by | boot re-registration (reload instead of recompile) |
| Retention | deleted when the query is unregistered |

Placement: the plan lives in the `Store` behaviour rather than a
`StandingQuery`-owned module — for now. Every adapter needs a persistent
home for exactly this shape of data, and one contract keeps them all honest;
if the standing_query registry grows store needs of its own, this revisits.

Deletion semantics: `delete_standing_query/2` returns `:ok`, and a later
`get` returns `:not_found`. On RocksDB the delete is an LSM tombstone — the
LSM tree never reclaims the space until compaction. That is an
implementation detail the adapter absorbs; callers only ever see the
behaviour contract above.

### 8.4 `meta` — graph-level bookkeeping

| | |
| --- | --- |
| Key | name (`format_version`, `seq_high_water`, `watermark_checkpoint`, …) |
| Value | small scalars |
| Written by | boot, coordinators |
| Retention | n/a |

`meta` entries are hints; the journal scan remains the authority for
anything a hint could disagree with.

## 9. Serialization: envelope and codec are different layers

The distinction does real work — it is what makes codec swaps version bumps
instead of rewrites:

```mermaid
flowchart LR
    subgraph envelope["Envelope: codec-agnostic, never changes shape"]
        M["magic bytes: a few fixed header bytes"] --> V["format version u8"] --> F["flags u16"] --> K["checksum u32"] --> P["payload"]
    end
    P -- "v1" --> J["JSON payload (Codec.Json)"]
    P -- "future" --> B["whitelisted binary payload"]
```

Two terms in that diagram worth unpacking:

- **Magic bytes** — a file-format convention: a few fixed bytes at the front
  of every payload so a reader can tell "ours" from garbage before parsing
  anything. The exact bytes are arbitrary; a recognizable placeholder such
  as `SGPV` (Streaming Graph Persistence Value) is fine — the constant gets
  pinned when the codec ticket lands, and its only job is to be *ours* and
  stable.
- **CRC32C** — the 32-bit cyclic redundancy check using the Castagnoli
  polynomial: a checksum with hardware acceleration (SSE4.2/ARM CRC
  instructions) that storage systems (RocksDB included) use for exactly
  this job. It detects bit rot and torn writes; RocksDB's own block
  checksums are the floor, the envelope checksum is the belt-and-suspenders
  layer at our payload boundary.

- **Codec** = how the payload itself is encoded: the JSON structure of a
  node state or plan. This evolves across versions and is governed by the
  declarative schema and migration chain (section 9.3).
- **Envelope** = the transport wrapper around whatever payload the codec
  produced. Read time: unknown magic/version or failed checksum →
  `{:error, :corrupt}` — never a legacy decode attempt.

### 9.1 Rules that hold regardless of codec

1. Node ids stay on the canonical `NodeId` encoding — never
   `term_to_binary`, per architecture section 4.1.
2. Decode is total: `{:ok, value} | {:error, :corrupt | :too_large |
   :unsupported_version}` — never raises. Property-tested with `stream_data`:
   roundtrip identity on generated values, plus thousands of
   mutated/truncated/malformed inputs asserting decode never raises or
   hangs.
3. For a future network-facing store (Scylla/Cassandra), the envelope
   checksum upgrades to a **keyed MAC over the payload** — the OTP
   documentation's own recommendation for values crossing untrusted
   boundaries. HMAC-SHA256 is the draft default; the requirement is "a MAC
   chosen at upgrade time", and the choice stays open — SHA-2 cryptanalysis
   is a live topic and the envelope's version field is what lets the MAC
   change without a payload migration.

### 9.2 Security: why not `binary_to_term` on persisted data (decided)

Plain `binary_to_term/1` — even with `[:safe]` — is not acceptable for
values read back from the store. The ETF decoder had five separate
VM-aborting advisories published in 2026 alone (zero-length references →
heap overrun, nested funs → C-stack exhaustion, `FLOAT_EXT` heap overrun,
`LARGE_TUPLE_EXT` heap-pointer corruption, `BIT_BINARY_EXT` crash). The abort
takes down the whole node, and neither supervision, `try/catch`, nor the
`[:safe]` option can intercept it; `[:safe]` only prevents new atom/fun
creation, not the crash class, and there is no decoded-size cap (documented
compressed-ETF amplifications reached 256 MiB from 260 KB against code
already using `:safe`). Sources and advisory identifiers are recorded in
`SOURCES.md` (section "Persistence design", sg-k4j).

JSON first is accepted **as the mitigation** — the decoder is pure Elixir
over a whitelisted shape, architecturally immune to the crash class. If a
codec without that property is ever proposed, the rule above stands.

### 9.3 Codec v1: JSON

Declared in one module as data — per-version field/type specs — with the
versioning and migration strategy of section 9.4 applying to it from day
one. Payload rules:

- Map keys decode as strings only — never atoms (Jason's `keys: :atoms` is
  a runtime atom-creation DoS vector).
- Node ids: canonical hex via `NodeId.to_string/1` — self-describing and
  debuggable on disk.
- `MapSet` → JSON array; structs → tagged maps (e.g. `{"__t": "half_edge",
  ...}`); integers stay arbitrary-precision JSON numbers.
- Floats: NaN/Inf are an **error at the write boundary**. The BEAM does not
  produce them; a value that somehow carries one is corrupt input, not data
  to represent.
- Known cost, accepted for v1: JSON is roughly 2–5× slower to encode/decode
  and 2–3× larger than a purpose-built binary codec. Measuring that cost for
  real is GitHub issue #188 (bw `sg-r9y.7`); when a binary candidate — a
  whitelisted hand-rolled codec mirroring the `NodeId` encoder, or protobuf
  via `protox` — earns its ticket, the envelope makes that a version bump
  and a migration, not an architectural change.

### 9.4 Codec versioning and migration (first-class, for every codec)

The codec layer is built for encoding churn, because it is certain to
happen: JSON v1 today, a binary/protobuf/thrift candidate later, schema
changes along the way. Strategy, applying to **any** codec:

- Every codec version declares its schema **as data** in one module:
  per-version field/type specs. The active version is recorded in the
  envelope (and mirrored in `meta.format_version`).
- Migration is a chain of declared converters `v(n) → v(n+1)`, driven by the
  same declarative definitions — a reader decoding an older version walks
  the chain to the active version. Adding a version = adding one spec and
  one converter, not scattered code.
- Writing always encodes the **active** version; old versions are readable
  until their data is rewritten (lazily on node rewrite, or by a background
  compaction pass for `node_state` records).
- A codec swap (JSON → binary) is a *new codec at a new envelope version*
  with a bridge converter from the last JSON version — the same machinery,
  exercised once for a schema change before it is exercised for a codec
  change.

## 10. Store behaviour and adapters

### 10.1 `StreamingGraph.Persistence.Store` (behaviour)

```elixir
# Lifecycle — the store is a supervised, per-graph component
@callback child_spec(graph_id, opts) :: :supervisor.child_spec()
@callback stop(store) :: :ok

# Data operations — direct calls on the resolved handle, no process hop
@callback put_node_state(store, node_id, record) :: :ok
@callback get_node_state(store, node_id) :: {:ok, record} | :not_found
@callback get_node_states(store, node_ids) :: [record_or_missing]   # multi-get
@callback delete_node_state(store, node_id) :: :ok
@callback append_journal(store, record) :: :ok
@callback journal_tail(store, node_id | :all, after_seq) :: [record]
@callback latest_ingest_watermark(store, stream_id) :: {:ok, offset} | :none
@callback highest_seq(store) :: non_neg_integer()
@callback put_standing_query(store, standing_query_id, compiled_plan) :: :ok
@callback get_standing_query(store, standing_query_id) :: {:ok, compiled_plan} | :not_found
@callback list_standing_queries(store) :: [{standing_query_id, compiled_plan}]
@callback delete_standing_query(store, standing_query_id) :: :ok
@callback scan_node_ids(store) :: Enumerable.t()  # best-effort, adapter-dependent
@callback prune_journal(store, before_seq) :: :ok
```

### 10.1.1 Store lifecycle

The store needs a start strategy — Cassandra/Scylla will need connection-pool
startup, RocksDB needs to open and close DB handles — so the abstraction
exists from day one, shaped exactly like the other per-graph components:

- **The store is a supervised child of the graph's ownership tree.** A host
  starting a graph (`Graph.Supervisor`, declaratively or via
  `StreamingGraph.start_graph/1`) includes `Store.child_spec(graph_id, opts)`
  among its children; the store registers itself in `Graphs` under
  `{graph_id, :persistence_store}` like `NodeRegistry`'s ETS table ref does.
  Stopping the graph stops the store: RocksDB closes its DB handle (flush
  then close), Memory releases its ETS tables.
- **The store process owns the handle; callers never message it.** Its
  GenServer exists for lifecycle only — opening the DB (or the connection
  pool) in `init`, closing it in `terminate`. Data operations are direct
  function calls on the handle, resolved by the caller with
  `Graphs.fetch_component(graph_id, :persistence_store)` on each use, the
  same pattern as every other component ref. So the "no persistence
  GenServer on the write path" invariant (section 2) holds: the store
  process is not on the write path; it is the owner of the resource the
  write path uses.
- **Restart semantics:** the store child is `permanent` under the graph
  supervisor — a crashed store takes its graph down with it and both come
  back together, rather than a store re-opening against node processes that
  still hold the old handle.
- **Tests own their topology.** `Store.Memory` in a suite is started under
  the *test* supervisor (or standalone), not the graph's — that is how the
  kill-the-graph-and-restore-from-the-surviving-table test works (section
  10.2, requirement 2): the store outlives the graph it served because the
  test, not the graph, owns its lifecycle.
- **Boot order:** the store child starts before any node process or the
  `StandingQuery.Manager` in that graph (they resolve the handle lazily on
  first use, so ordering is not enforced by supervision — but `Graph.Supervisor`
  lists the store first anyway, and boot-time steps in section 6 read it
  directly).

Concurrency model: no data callback serializes callers through a process —
the node calls the store with the resolved handle from its own handling
(section 2).

### 10.2 v1 adapters

- **`Store.RocksDB`** — one store per graph instance (directory named by
  graph id); column families per section 8; synchronous writes (`sync:
  true`); `MultiGet` for `get_node_states`; iterators for scans and the
  journal tail. Binding: the Erlang `rocksdb` NIF (hex package `rocksdb`) —
  the only actively maintained RocksDB binding on the BEAM (open question in
  section 15).
- **`Store.Memory`** — ETS-backed, implements the identical contract
  *including the journal and retention*, so property tests exercise the
  restore path in every suite at memory-only speed. Three requirements keep
  it an honest stand-in rather than a shortcut:

  1. **It stores encoded bytes** through the same envelope and codec as
     RocksDB — never raw Elixir terms. A table of live terms would let
     tests pass on data that would not survive a JSON round trip, which is
     exactly the bug class the codec exists to catch.
  2. **The ETS tables are owned outside the graph's supervision tree**
     (per-test or per-graph-suite owner process), so stopping a graph does
     not destroy its store, and the test can kill the graph and restore
     from the surviving table.
  3. **The same contract test suite runs against `Store.RocksDB` in a temp
     directory.** One suite, two adapters, so no RocksDB-specific assumption
     can leak into the `Store` before Cassandra/Scylla — or, say, DynamoDB —
     shows up behind the same behaviour.

### 10.3 Constraints inherited from the multi-node roadmap

Scylla/Cassandra is real (Quine supports it), so the behaviour assumes
nothing Cassandra cannot do:

- **No cross-node-id transactions.** Each node's batch is independently
  durable — which matches the existing architecture (per-node write batches;
  edges are two independent half-edge writes). No design path may
  atomically write two nodes.
- **Keys shard by node id.** All keys are `(graph_id, node_id, …)`-shaped so
  a Cassandra adapter maps `node_id` to a partition cleanly.
- **Scans are best-effort.** A Cassandra adapter cannot offer RocksDB-style
  full-graph iterators; the contract says so, not silently degrades.
- **`get_node_states/2` exists from day one** — the Cassandra `IN`-per-shard
  batching story is exactly the callback the cold read path wants.

### 10.4 Candidate stores and criteria

Held against: single-key atomicity, batch writes, range scans, sharding by
node id, MVCC-ish sequence support.

| Store | Status |
| --- | --- |
| RocksDB (embedded, Erlang NIF) | v1 |
| Scylla/Cassandra | roadmap (matches Quine's supported stores) |
| PostgreSQL | candidate (strong ops story) |

Ruled out or not evaluated: **SQLite** — single-writer at its core, while
this design has many concurrent per-node writers; not supported. **LMDB**
and **FoundationDB** — not evaluated (no team experience with either); both
would need to clear the criteria list above before earning a ticket.
RocksDB's LSM shape is the fit for v1: concurrent writers, WAL, range
iterators, no server process to run.

## 11. Expected costs (estimates — replaced by benchmarks)

| Path | Estimate | Notes |
| --- | --- | --- |
| Node batch persist, RocksDB WAL | +0.05–0.5 ms per batch | NVMe; group commit amortizes fsync; p99 worse under pressure |
| Edge ingest (2 endpoints + cascades) | +0.2–2 ms total | each cascade hop adds its own persist |
| Live node read | unchanged (~µs) | same call round-trip as today |
| Cold node read, RocksDB | 0.1–1 ms | point get 0.02–0.2 ms warm cache, ≤1 ms cold disk, + JSON decode ~10–100 µs |
| Cold read, Scylla (future) | 0.5–5 ms per node (in-DC) | snapshot cache + parallel fetch + `get_node_states/2` get tens of nodes into ~5–20 ms |
| Sync write, Scylla (future) | ~5–30 ms per edge | untenable per-node-synchronous → async + watermark ledger becomes load-bearing (section 4.5) |

Benchmark before/after against the memory-only baseline (sg-r9y epic).

## 12. Failure-case recoveries

### 12.1 Standing_query notification window — duplicate, never a drop

```mermaid
sequenceDiagram
    participant E as Executor
    participant N as Node A
    participant S as Store
    participant M as Match consumer
    E->>N: write batch (call)
    N->>S: persist data write (WAL, returns durable)
    N->>M: deliver match / cascade
    Note over N: crash here: before standing_query deltas persist
    Note over S: journal tail has the data write<br/>node_state has stale standing_query state
    E->>N: next write (node respawns)
    N->>S: load node_state, replay journal tail (seq > last_seq)
    N->>M: re-emit match (DUPLICATE, acceptable per section 5)
```

### 12.2 Crash before the ingest watermark marker

```mermaid
sequenceDiagram
    participant K as Kafka
    participant C as Stream coordinator
    participant N as Node processes
    participant S as Store
    K->>C: batch K1 (records x, y)
    C->>N: write batches via executor (calls return after journal write)
    N->>S: journal records durable
    Note over C: crash here: marker never written
    Note over S: x and y are durable, no marker record covers them
    K->>C: redelivery from last committed offset (x, y again)
    C->>N: reapply (idempotent: maps and sets)
    C->>S: journal ingest watermark marker for K1's offsets
    C->>K: commit offsets
```

### 12.3 Crash after the marker, before the Kafka offset commit

```mermaid
sequenceDiagram
    participant K as Kafka
    participant C as Stream coordinator
    participant S as Store
    K->>C: batch K2
    C->>S: node batches journaled, marker written
    Note over C: crash here: offsets not committed
    K->>C: resume from Kafka's committed offsets (redelivers K2)
    C->>S: reapply K2 (idempotent), marker rewritten
    C->>K: commit offsets
```

### 12.4 Eviction kill (deferred path): tombstone, drain, and the documented race

```mermaid
sequenceDiagram
    participant A as Node A (sender)
    participant B as Node B (victim)
    participant G as Node table (ETS, node_registry)
    participant R as Evictor (evict_node/2)
    A->>G: resolve node B id to pid
    A-->>B: cast (standing_query propagation, in flight)
    R->>B: evict (ordinary mailbox message, processed in order)
    B->>G: replace entry with :draining tombstone
    Note over A: later resolutions see the tombstone and retry or cold-read<br/>spawn-on-write is blocked, so there is never a second writer
    B->>B: drain mailbox (only messages queued before the tombstone,<br/>still the sole writer, each batch persists)
    B->>G: clear tombstone
    B->>B: exit
    Note over A,B: the in-flight cast that resolved before the tombstone can<br/>still land after exit and is silently dropped<br/>(same class of loss as a crash, section 7.2)
```

The sender that loses the race then re-resolves: the node table has no
entry, so the read goes to the store (cold) and the next write spawns and
loads. What is *not* recoverable is the dropped cast itself — that is the
section 7.2 hazard, and why kill stays the exception while hibernate is the
default. The tests that pin this protocol are in section 7.3: the
calls-hammer must pass in v1 (no two writers, no lost acked writes), the
casts-hammer tightens to "every cast landed" once the at-least-once cast fix
lands.

## 13. Invariants summary

1. A write batch is durable before its caller learns it applied.
2. Every state mutation goes through the apply-persist path.
3. Standing_query deltas persist after their notifications (at-least-once).
4. The journal is the authority for sequence continuity and watermarks;
   `meta` entries are hints only.
5. The node process is a write serializer; reads bypass it when it is cold.
6. The user-visible node is always there; process aliveness is never
   observable through the API.
7. No cross-node-id atomicity anywhere.
8. `binary_to_term` never touches persisted data; the envelope guards every
   payload.

## 14. Implementation breakdown

One concern per ticket, one PR each, stacked per `docs/process.md`. Tracked
in `bw` as epic **`sg-595`** with child tickets `sg-595.1`, `sg-595.3` …
`sg-595.9` (ids are sequential per epic, not per milestone) and the
dependency edges below.

```mermaid
graph TD
    T1["1. Store behaviour + lifecycle + Memory adapter + Envelope + JSON codec (property tests)"]
    T2["2. Journal + node_state on the Node write path (inline persist, last_seq)"]
    T3["3. Restore protocol (load + tail replay, at-least-once re-emit)"]
    T4["4. Cold read path (snapshot fallback, no empty-node spawn)"]
    T5["5. RocksDB adapter"]
    T6["6. Ingest watermark coordinator + markers + Kafka commit ordering"]
    T7["7. Eviction: idle -> hibernate policy (v1); kill path deferred (section 7.4)"]
    T8["8. standing_query plan persistence (reload instead of recompile)"]
    T1 --> T2
    T1 --> T4
    T2 --> T3
    T1 --> T5
    T2 --> T6
    T2 --> T7
    T2 --> T8
```

### 14.1 Milestones

Implementation is grouped into three milestones, each with an explicit
"done when". These are the persistence slice of the architecture's M7
(`docs/ARCHITECTURE.md` section 15); nothing blocks the M6 in-flight work.

| Milestone | Tickets | Done when |
| --- | --- | --- |
| **P1 — Durable store foundation** | 1 (`sg-595.1`), 5 (`sg-595.6`) | the shared contract suite passes against `Store.Memory` and `Store.RocksDB` in a temp dir; envelope + JSON codec survive roundtrip and malformed-input fuzz (decode never raises); store lifecycle works under the graph supervisor and standalone (section 10.1.1) |
| **P2 — Durable writes and restore** | 2 (`sg-595.3`), 3 (`sg-595.4`), 4 (`sg-595.5`), 8 (`sg-595.9`) | the ordering invariant (section 3.1) is property-tested; killing a node mid-stream and respawning it yields the same state as from-scratch replay (oracle test, at-least-once re-emit included); cold reads never spawn and never-written nodes spawn nothing; plans reload instead of recompile |
| **P3 — Streams and eviction** | 6 (`sg-595.7`), 7 (`sg-595.8`) | Kafka offsets commit only after the marker, only after all constituent calls returned (ordering test); crash windows 12.2/12.3 replay idempotently; idle nodes hibernate and revive transparently with identical state. The kill path stays deferred (section 7.4) |

Each milestone lands as its own stack of small PRs; a milestone is not
"done" until its done-when suite is green on `mix ci`.

Ticket notes:

- **1** is the foundation and lands with the fuzz/roundtrip property tests.
- **2** carries the ordering invariant (section 3.1) and the idempotence
  tests.
- **3** depends on 2; its brute-force oracle test replays the journal
  against a from-scratch replay and asserts equality.
- **4** depends on 1 (codec) and touches the reads-create-empty-nodes
  behavior.
- **5** depends on 1; benchmark harness (sg-r9y) measures before/after.
- **6** depends on 2; integrates with ingest (sg-zhn epic).
- **7** depends on 2; documents the race in module docs.
- **8** depends on 2.

## 15. Open questions

- **RocksDB binding** (ticket 5): the Erlang `rocksdb` NIF (hex package
  `rocksdb`) is the only actively maintained RocksDB binding on the BEAM
  (`ex_rock` exists but looks unmaintained) — accepted, with the cost that
  it compiles RocksDB from source and needs CMake at build time. That is a
  build-time cost only; runtime needs no CMake. Per-worktree strategy:
  stores are just directories under a root the adapter takes as config, so
  tests and worktrees point their graphs at a temp directory scoped to the
  test or worktree (same worktree-safety approach as `scripts/observability`),
  and no store path is ever fixed or shared.
- **Hibernate timeout default**: 5 s proposed; tune with benchmarks. Kill
  thresholds are deferred with the kill path (section 7.4).
- **Journal cap**: 100 MB default (section 8.2); revisit with historical
  queries.
- **Scan contract shape**: paging vs. lazy enumerable across adapters.
