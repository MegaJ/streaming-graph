# Egress

Egress is what a pipeline's **destination steps** do: rows that reach a
destination leave the engine through a sink. The pipeline is the composition
unit, not a kind of egress: a graph has Sources and many pipelines, and a
pipeline may compute without delivering anything.

This document owns destination steps, sink adapters, delivery semantics,
cross-pipeline composition, and the result read surface. The pipeline shape
itself is owned by `docs/ARCHITECTURE.md` section 11.2 (in flight in PR #183);
egress is written against that model.

Terminology: never "egress pipeline". Say "a pipeline's destination steps" or
"the egress side of a pipeline".

## 1. Scope

In scope:

- destination steps and their consume modes
- sink adapters (stdout, file, webhook, brokers, pub/sub, SSE)
- delivery semantics: at-least-once, retries, dead-lettering, backpressure
- cross-pipeline composition
- the result read surface in the optional web layer

Out of scope for now:

- standing-query evaluation and enrichment lowering (sections 8-11 of
  `docs/ARCHITECTURE.md`)
- Sources and ingest (the entry side)
- function steps (reserved vocabulary, unbuilt)
- durable delivery across restarts (needs the persistence milestone)
- a graph change feed (egress delivers pipeline results, not every write)

## 2. Where egress sits

A graph has **Sources** (ingest entry points) and many **pipelines**. A
pipeline is a tree of **steps** rooted at exactly one standing query, the only
place a standing query may appear. Steps after the root are:

- **enrichment**: a one-shot query that may `CREATE`, and may branch to
  several children;
- **destination**: a terminal callback, or a real sink;
- **function**: host-code transformation, reserved but unbuilt.

Every step after the root declares how it consumes its input rows:

| Mode | Meaning |
| --- | --- |
| `:each_row` | Runs once per row, with that row bound under `parameter_name`. |
| `:all_rows` | Runs once, with the rows bound as a list. |

A path may end at an enrichment with no destination: the pipeline computes (and
may write) but delivers nothing. A destination is always a leaf.

```mermaid
flowchart TD
  SQ[Standing query root] --> E1[Enrichment :each_row]
  E1 --> E2[Enrichment :all_rows]
  E1 --> D1[Destination webhook :each_row]
  E2 --> D2[Destination kafka :all_rows]
  E2 --> D3[Destination no-op :all_rows]
```

The egress contract starts where a destination step is reached. Standing-query
matching, enrichment execution, and tree walking belong to the pipeline
execution core.

## 3. Destination step contract

A destination step is pipeline data:

```elixir
%{
  type: :destination,
  name: "alert-webhook",     # unique within the pipeline
  consume: :each_row,        # required after the root
  destination: {:webhook, url: "https://example.test/alert"}
}
```

- `name` identifies the step in events, logs, telemetry, and dead-letter
  records. It is not the sink type, and it is the sink instance's identity.
- `destination` is a sink type plus options, normalized at registration into
  the `DestinationConfig` of section 5.
- Fan-out is a property of the tree: an enrichment may have several destination
  children, and each child receives the enrichment's rows. There is no separate
  `destinations:` list.
- `:noop` is a legal sink type: it accepts rows and discards them. It keeps a
  tree uniform when a destination is optional, and it is useful in tests.
- Each destination step gets its own delivery worker. Two steps with identical
  sink configuration have independent queues, retries, and metrics.

### The delivery event

Every destination invocation becomes one `StreamingGraph.Egress.Event`:

```elixir
%StreamingGraph.Egress.Event{
  schema: 1,
  event_id: String.t(),
  graph_id: String.t(),
  pipeline: String.t(),
  step: String.t(),
  consume: :each_row | :all_rows,
  match: %{String.t() => StreamingGraph.NodeId.t()},
  rows: [map()],
  emitted_at: DateTime.t()
}
```

- `:each_row` produces one event per row; `:all_rows` produces one event with
  the whole list. Retry granularity is therefore one destination invocation,
  never a partially delivered batch.
- `rows` is always a list. `match` is the standing-query result that rooted the
  execution.
- `event_id` is assigned once and reused by every retry, so consumers can
  deduplicate at-least-once deliveries.
- Rows use the same Cypher value encoding as query results (architecture
  section 9.1): a node value is its 16-byte node id. JSON renders node ids
  through `NodeId.StringForm` and rows through the shared value encoder, with
  `Jason`.
- The sink adapter identity is not in the envelope. Dead-letter records add
  `destination` (the sink type), `error`, and `attempts`.
- `schema` versions the envelope; consumers should tolerate added fields.

The `{:callback, fun}` sink is in-process and receives rows in the consume
shape: `fun.(row)` for `:each_row`, `fun.(rows)` for `:all_rows`. External sinks
receive the event.

## 4. Destination behaviour

```elixir
defmodule StreamingGraph.Egress.Destination do
  @type state :: term()

  @callback init(options :: keyword()) :: {:ok, state} | {:error, term()}
  @callback deliver(event :: StreamingGraph.Egress.Event.t(), state) ::
              :ok | {:error, :retryable | :permanent, term()}
  @callback close(state) :: :ok
end
```

Rules:

- `init/1` runs once when the delivery worker starts; a bad configuration fails
  fast at registration.
- `deliver/2` returns `:ok` only when the sink acknowledged the event.
  `:retryable` covers timeouts, connection failures, HTTP 408/425/429 and 5xx,
  and broker throttling; `:permanent` covers other 4xx, serialization errors,
  and invalid configuration.
- A destination that raises or exits is treated as a retryable error by the
  worker; the exception is logged and telemetry is emitted.
- `close/1` flushes and releases resources on shutdown.

Sink types:

```elixir
{:callback, fun}                    # in-process rows, tests and embedding
{:stdout, options}
{:file, path}                       # NDJSON, one event per line
{:webhook, options}
{:pubsub, name}                     # backs SSE and other subscribers
{:kafka, options}
:noop                               # accepts and discards
{MyDestination, options}            # user module implementing the behaviour
```

## 5. Configuration spec

The pipeline definition shape belongs to architecture section 11.2. This
section defines only the destination payload inside a step, and its validation.
A destination is written as a shorthand tuple and normalized once at
registration.

```elixir
%{
  type: :destination,
  name: "alert-webhook",
  consume: :each_row,
  destination: {:webhook,
    url: "https://example.test/alert",
    parallelism: 2,
    retry: [max_attempts: 5],
    dead_letter: {:file, "/var/log/egress-dead-letter.ndjson"}}
}
```

Normalized structs:

```elixir
%StreamingGraph.Egress.DestinationConfig{
  sink: module(),          # implements StreamingGraph.Egress.Destination
  options: keyword(),      # sink-specific, see the table below
  parallelism: 1,          # 1 preserves order
  retry: %StreamingGraph.Egress.Retry{},
  queue: %StreamingGraph.Egress.Queue{},
  dead_letter:
    {:file, Path.t()} | {:callback, (map() -> term())} | :none
}

%StreamingGraph.Egress.Retry{
  max_attempts: 8,         # positive integer; :infinity not allowed until E7
  backoff_base: 100,       # ms
  backoff_factor: 2.0,
  backoff_max: 30_000,     # ms
  jitter: :full           # :full | :none | float in 0..1
}

%StreamingGraph.Egress.Queue{
  max_events: 1_000,
  enqueue_timeout: 5_000   # ms
}
```

Dead-letter default: `{:file, "egress-dead-letter-#{graph_id}.ndjson"}`, relative
to the host's working directory and created lazily. `:none` opts out (log and
telemetry only).

Sink options:

| Sink | Options |
| --- | --- |
| `:callback` | `fun` (1-arity) |
| `:stdout` | `device: :stdio \| :stderr` (default `:stdio`) |
| `:file` | `path` (required), `sync: boolean` (default `false`) |
| `:webhook` | `url` (required), `headers`, `timeout`, `http_client` |
| `:pubsub` | `name` (required) |
| `:kafka` | `brokers`, `topic`, client and producer options |

Validation rules:

- A missing or empty step `name`, a missing `consume`, a destination step
  without a sink, duplicate step names within a pipeline, an unknown sink, a
  missing required sink option, and non-positive retry or queue values all
  return `{:error, {:invalid_definition, description}}`.
- `max_attempts: :infinity` is rejected until E7; without a durable queue,
  infinite retries only grow the queue.
- Unknown options are rejected rather than ignored, so a typo fails at
  registration.

## 6. Delivery

Each destination step has one supervised `DeliveryWorker` GenServer. The worker
owns:

- a **bounded FIFO queue** of events (default 1,000, configurable);
- **`parallelism` in-flight deliveries** (default 1, ordered);
- **retry state** for each in-flight event;
- counters for delivered, retried, dead-lettered, and overflowed events.

Retries are scheduled with a timer, never a `sleep`: while an event waits for
its next attempt it keeps its place, and with `parallelism: 1` later events
wait behind it. This preserves per-destination ordering. Higher parallelism
allows concurrent attempts at the cost of ordering, mirroring Quine's webhook
output.

### At-least-once

An event leaves the queue only after an ack or a dead-letter decision. This is a
promise against silent loss, not a promise of eventual reachability: when an
external service cannot be delivered to, attempts exhaust and the event is
dead-lettered with its error. A crash between a successful delivery and the
queue update, an ambiguous timeout, or a retry after a partial write can all
duplicate an event; consumers deduplicate on `event_id`. Delivery is
at-least-once for the lifetime of the process: with an in-memory queue it does
not survive a BEAM restart. Durable at-least-once is milestone E7, tied to the
persistence milestone.

### Backpressure and overflow

The queue is bounded so a stalled sink cannot grow memory without limit. When
it is full, the enqueue call blocks up to `enqueue_timeout`; if space still does
not appear, the event is dead-lettered with reason `:queue_full` and an overflow
counter is incremented. Silent drops are never allowed.

This is containment, not end-to-end backpressure. The manager must never block,
so a full queue ultimately pushes waiting into pipeline tasks or the manager's
mailbox, both unbounded. True backpressure needs flow control in the
subscription protocol (nodes stop notifying until the manager acknowledges) and
is a separate architecture item.

`InFlightCounter` covers a pipeline execution from its start until every
destination event is acked or dead-lettered, so
`StreamingGraph.Testing.wait_for_quiescence/2` returns only when retries have
settled or exhausted.

### Retry policy

| Option | Default | Meaning |
| --- | --- | --- |
| `max_attempts` | 8 | Attempts before dead-lettering. Must be finite until E7. |
| `backoff_base` | 100 ms | First retry delay. |
| `backoff_factor` | 2 | Exponential growth. |
| `backoff_max` | 30 s | Delay cap. |
| `jitter` | `:full` | Randomization to avoid synchronized retries. |

All options are configurable per destination.

### Dead-lettering

When attempts are exhausted, the error is permanent, or the queue overflows,
the event and its last error go to the configured dead-letter sink. The default
strategy is a file:

- `{:file, path}`: NDJSON, one record per line with the envelope plus
  `destination`, `error`, and `attempts`;
- later strategies: `{:callback, fun}`, a broker's native dead-letter topic,
  and others;
- `:none` opts out (log and telemetry only).

A dead-lettered event is removed from the queue; poison events never block a
destination forever. A `{:callback, fun}` sink cannot be replayed across a
restart even with a durable queue, because the closure is not serializable;
durable delivery applies to serializable sinks.

## 7. Cross-pipeline composition

A pipeline can influence another pipeline in two ways, and only one is
supported:

1. **Through the graph (supported).** An enrichment step may `CREATE` nodes or
   edges. Another pipeline's standing query observes the new state and fires.
   This is the only cross-pipeline mechanism in v1: it keeps every pipeline
   rooted at a standing query and keeps graph state the single source of truth.
2. **Direct row handoff (not supported).** A destination that injects its rows
   into another pipeline's input would need the target to accept rows outside
   its standing query, contradicting the root invariant. It would also bypass
   graph state, raise ordering and reentrancy questions, and make backpressure
   between pipelines a new problem. If it is ever needed, it should be an
   explicit input step type and a pipeline mode, not a destination side effect.

How this interacts with Sources and egress:

- **Source**: outside the graph -> into the graph (ingest entry point).
- **Egress destination**: a pipeline -> outside the graph (or to a subscriber).
- **Cross-pipeline**: inside the graph -> inside the graph, through a standing
  query, never through a destination.

Pipelines can also compose *outside* the graph: pipeline A sends to Kafka, and
pipeline B ingests from Kafka once a Kafka Source exists. Egress and Sources
meet at the external system; this is composition by architecture, not by an
in-process handoff.

A destination callback can of course call back into the graph with
`run_query/4`, but that is graph-mediated composition with extra steps; an
enrichment step is the supported way to write.

Direct pipeline input remains an open question (section 11).

## 8. Web layer and SSE

SSE is a destination-backed read path. The `{:pubsub, name}` sink publishes
events to in-process subscribers, and the optional web layer exposes an HTTP
SSE endpoint over it. Quine similarly exposes standing-query results over SSE
while treating the actual destinations as stdout, webhook, Kafka, Kinesis,
Slack, SNS, reactive streams, Cypher, and file.

The web layer is Plug-based, so a host mounts it under Bandit or Phoenix. Each
connected subscriber has its own bounded queue and delivery worker, so a slow
client cannot stall the graph. Delivery to a subscriber is at-most-once unless
the subscriber acknowledges; an SSE connection that dies mid-send may miss an
event, which is acceptable for a UI stream and not for a sink.

- SSE: `GET /api/v1/query/standing/:name/results` (provisional; exact path and
  payload follow the API shape study, sg-jm8).
- WebSocket: the same result stream, added later.
- Authentication, TLS, and authorization belong to the host application.

Bandit is the intended server for the eventual bundled UI (query console,
saved last query and results), but that UI is outside this document.

## 9. Function steps and user transforms

Function steps are reserved in the step vocabulary but unbuilt. A function step
is host-code transformation of rows between steps; it is not a destination and
does not deliver.

The strategy is unsettled:

| Option | Strength | Cost |
| --- | --- | --- |
| Elixir closure | Fast, in-process, no extra runtime | Not serializable; cannot survive persistence or cross a node boundary |
| Hosted interpreter | Sandboxable, serializable | Needs a runtime (Lua, WASM, ...) and a policy for what it may touch |
| Port process | Language-agnostic, crash-isolated | Slower, one OS process per transform, IO encoding |

A Port-based transform is the deferred E8 candidate: event JSON in, transformed
payload out. The destination contract does not change either way; a function
step would sit before a destination, not replace it.

## 10. Self-triggering pipelines

An enrichment's `CREATE` can produce state that makes the pipeline's own
standing query match again, so the pipeline can run forever. Registration-time
detection is future work (architecture section 16). No guard ships in v1.

Mitigations to consider when it is designed: pattern discipline (the
exfiltration query matches `EVENT` edges while its enrichment writes `NEXT`
edges), a per-pipeline in-flight cap, deduplication of identical matches, or an
execution-depth limit. The interaction with `DISTINCT_ID` re-emission semantics
(architecture section 16) and with at-least-once duplicates must be settled
together.

## 11. Failure isolation

- Enrichment errors are logged with the pipeline and step names; sibling paths
  continue (architecture section 11.2).
- A destination error is contained by its worker. One destination failing never
  stops another destination of the same pipeline.
- A `DeliveryWorker` crash is restarted by its supervisor; its in-memory queue
  is lost until E7. This is a known limitation, not hidden.
- Permanent errors are dead-lettered instead of retried forever.

Telemetry under `[:streaming_graph, :egress, ...]`: delivery start/stop, retry,
dead-letter, overflow, and queue depth.

## 12. Adapters and packaging

Everything stays in this package for now. Adapters live under
`lib/streaming_graph/egress/destination/` and compile only when their optional
dependency is present (`Code.ensure_loaded?/1`). `mix.exs` declares those
dependencies with `optional: true`, so a host installs only what it uses and the
core keeps zero new runtime dependencies.

| Adapter | Extra dependency | Milestone |
| --- | --- | --- |
| callback, stdout, file, noop | none | E1 |
| webhook | none (`:httpc`), or injected client | E2 |
| pub/sub and SSE | none (`Registry`/`pg`) | E5 |
| Kafka producer | `brod` or `kaffe` | E4 |
| Redis Streams | `redix` | E6 |
| RabbitMQ | `amqp_client` | E6 |
| SQS / SNS | AWS client | E6 |
| Slack | webhook preset | E6 |
| Kinesis | AWS client | E6 |

The `Destination` behaviour is the extraction boundary: when package management
becomes worthwhile, adapters move to `packages/streaming_graph_<name>` in this
repo (plain nested Mix projects with path deps, or an umbrella) without
changing core. A Kafka adapter package would eventually carry both egress
(producer) and ingest (consumer) sides; they are independent modules sharing one
client dependency.

Size is tracked as three numbers: the Hex tarball (`mix hex.build`), the
compiled beams (`du -sh _build/prod/lib/streaming_graph/ebin`), and a release's
runtime closure (`du -sh _build/prod/rel/*/lib`). Optional deps keep the first
and third small for hosts that use few adapters.

### HTTP client

Webhook delivery needs an HTTP client, not a server.
`StreamingGraph.Egress.HTTPClient` is a small behaviour with an `:httpc`
implementation as the zero-dependency default; a host can inject Finch or Req.
`:inets` and `:ssl` are started only when the webhook adapter is used.

## 13. Milestones

| ID | Milestone | Depends on | Done when |
| --- | --- | --- | --- |
| **E1** | Destination step core and simple sinks | Pipeline core (PR #183) | `Destination` behaviour, `Event` envelope and JSON encoding, `DeliveryWorker` with a bounded queue, ack, retry timer, `max_attempts`, dead-letter hook, and telemetry; callback/stdout/file/noop sinks; destination steps work at `:each_row` and `:all_rows`; a failing sink retries then dead-letters; one failing destination does not affect another; quiescence covers delivery; file output is valid NDJSON. |
| **E2** | Webhook destination | E1 | `HTTPClient` behaviour with `:httpc`; per-destination `parallelism`; status classification (2xx ack, 408/425/429/5xx retryable, other 4xx permanent); configurable timeout, backoff, attempts, dead-letter file; tests against a local HTTP test server. |
| **E3** | Cross-pipeline composition | E1 | The graph-mediated rule is documented and tested: an enrichment write in pipeline A triggers pipeline B's standing query; a direct destination handoff is explicitly rejected. If direct input is later approved, it gets its own design. |
| **E4** | Kafka egress adapter | E1 | Optional `brod` dependency; producer sink with JSON encoding and broker acks; a client behaviour makes tests broker-free; the adapter is absent (and the package still compiles) when the dependency is missing. |
| **E5** | Pub/sub and SSE web layer | E1 | `{:pubsub, name}` sink; optional Plug endpoint streaming results as SSE under Bandit (or mounted in Phoenix); slow subscribers are isolated; WebSocket follows. |
| **E6** | Additional adapters | E2, E4 | Redis Streams, RabbitMQ, SQS/SNS, Slack preset, each optional and tested. |
| **E7** | Durable delivery queue | E1, persistence milestone | Pending events and attempt state survive a restart for serializable sinks; at-least-once holds across restarts; dedupe remains the consumer's job via `event_id`. |
| **E8** | Port transform hook | E2, E3 | A function step can run a user Port transform between an enrichment and a destination; a crashing Port is isolated and retried or dead-lettered per policy. Deferred until the function-step strategy is decided. |

```mermaid
graph LR
  P["Pipeline core (PR #183)"] --> E1
  E1 --> E2
  E1 --> E3
  E1 --> E4
  E1 --> E5
  E1 --> E6
  E2 --> E6
  E1 --> E7
  E2 --> E8
  E3 --> E8
```

E1 is the foundation; E2, E3, E4, and E5 can run in parallel once it lands.
E7 depends on the persistence milestone, not on E2/E3.

## 14. Open questions

1. Function steps: Elixir closures, a hosted interpreter, or Port processes
   (section 9)?
2. Self-triggering pipeline detection and mitigation (section 10).
3. Direct pipeline input: ever, and if so as an explicit input step type
   (section 7)?
4. Exact SSE path and payload shape, pending the API shape study (sg-jm8).
5. Final pipeline definition shape (owned by architecture section 11.2, in
   flight in PR #183).

## 15. Decisions recorded

- The pipeline is the composition unit; egress is what its destination steps
  do. "Egress pipeline" is retired as a term.
- A destination is a terminal step. `{:callback, fun}` is the MVP sink, real
  sinks plug in as destination types, and `:noop` is legal.
- One event per destination invocation: `:each_row` per row, `:all_rows` per
  batch, so retries never redeliver half a batch.
- Delivery is at-least-once with ack-based completion; the first queue is
  in-memory and durability is a later milestone. Unreachable external services
  exhaust their attempts and are dead-lettered, never silently lost.
- `max_attempts` is configurable (default 8) and retries use exponential
  backoff with jitter; the backoff parameters are configurable too. Infinite
  attempts are rejected until the durable queue exists (E7).
- Exhausted retries and queue overflow both dead-letter. The default strategy
  is an NDJSON file (`egress-dead-letter-<graph_id>.ndjson` in the working
  directory); `{:callback, fun}` and broker-native dead-letter topics follow.
- Per-destination `parallelism` mirrors Quine's output setting: ordered at 1,
  relaxed above it.
- The event envelope names the pipeline and step; the sink adapter identity
  appears only in dead-letter records.
- Pub/sub delivery is at-most-once per subscriber; ack-based at-least-once
  applies to sinks that can acknowledge.
- Cross-pipeline composition is graph-mediated only in v1: enrichments write,
  standing queries observe. Destinations never feed another pipeline directly.
- Adapters stay in this package with optional dependencies; extraction into
  separate packages waits until cross-package versioning is worth it.
- SSE/WebSocket are web-layer read paths over the pub/sub sink, not sinks
  themselves.
- A Kafka adapter will cover egress first, then ingest.
- The Port-based user transform is deferred until the function-step strategy is
  decided.
