# Egress

Egress is how results leave the streaming graph: standing-query matches,
optionally enriched with a Cypher query, delivered to one or more destinations.
This document is the design of record for egress behaviour, delivery
semantics, adapters, and milestones.

Ingest (data entering the graph) is the mirror-image domain and is out of scope
here. A graph change feed (every write streamed out) is also out of scope:
egress delivers standing-query results, matching Quine's output model.

## 1. Scope

In scope:

- standing-query output delivery: enrichment rows, fan-out, retries
- destination adapters (stdout, file, webhook, brokers, pub/sub)
- the result read surface (SSE, WebSocket) in the optional web layer
- delivery observability and failure handling

Out of scope for now:

- durable delivery across restarts (needs the persistence milestone)
- user-supplied transforms running in a Port (deferred, section 9)
- ingest sources
- a REST management API for standing queries (separate API milestone)

## 2. Model

```mermaid
flowchart LR
  M[StandingQuery.Manager] -->|match| O["Output task<br/>(one per output)"]
  O -->|"enrichment query, run once"| R[rows]
  R --> W1["DeliveryWorker<br/>destination A"]
  R --> W2["DeliveryWorker<br/>destination B"]
  W1 -->|ack| A1[delivered]
  W1 -->|error| T1[retry timer]
  T1 --> W1
  W1 -->|exhausted| D1[dead-letter]
```

Terms:

| Term | Meaning |
| --- | --- |
| **Match** | A standing-query result: `%{result_name => root_node_id}` on a `false -> true` root transition. |
| **Output** | A named entry on a standing query: optional enrichment query plus one or more destinations. |
| **Enrichment** | A one-shot Cypher query run with the match bound to `parameter_name` (default `"that"`). Produces zero or more rows. |
| **Event** | The unit of delivery: the envelope in section 3 carrying an output's rows. |
| **Destination** | A sink that accepts events: stdout, file, webhook, Kafka, pub/sub, or a user module. |
| **Delivery** | One attempt to hand an event to a destination. |
| **Ack** | The destination reported success; the event is removed from the queue. |

Flow: the manager invokes the registration callback on a match. The callback
starts one output task per output. The task runs the enrichment query once,
builds one event per destination, and enqueues each event into that
destination's delivery worker. Workers own retries and acknowledgement, so the
manager and the output tasks never wait on a slow sink.

**Fan-out.** One enrichment feeds every destination of its output. A standing
query with several outputs runs each output's enrichment separately, which is
the Quine-compatible shape (one destination per output). The fan-out form is a
convenience on top:

```elixir
outputs: [
  %{
    name: "notify",
    enrichment_query: "...",
    destinations: [{:webhook, url}, {:kafka, topic: "alerts"}]
  }
]
```

`destination:` (singular) stays valid and means a one-element list. A later
transform hook may sit between enrichment and each destination (section 9).

## 3. Event envelope

`StreamingGraph.Egress.Event`:

```elixir
%StreamingGraph.Egress.Event{
  schema: 1,
  event_id: String.t(),
  graph_id: String.t(),
  standing_query: String.t(),
  output: String.t(),
  result_name: String.t(),
  root_node_id: StreamingGraph.NodeId.t(),
  rows: [map()],
  emitted_at: DateTime.t()
}
```

- `event_id` is assigned once when the event is created and is reused by every
  retry of that event, so consumers can deduplicate at-least-once deliveries.
- `rows` use the same Cypher value encoding as query results (architecture
  section 9.1): a node value is its 16-byte node id. The JSON encoding renders
  node ids through `NodeId.StringForm` and rows through the shared value
  encoder, with `Jason`.
- `schema` versions the envelope; consumers should tolerate added fields.
- The envelope carries no destination name: one event fans out to every
  destination of its output. Dead-letter records add `destination` (the
  configured name, or the index in `destinations` when unnamed), `error`, and
  `attempts`.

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

Configuration forms:

```elixir
{:callback, fun}                    # tests and embedding
{:stdout, options}
{:file, path}                       # NDJSON, one event per line
{:webhook, options}
{:pubsub, name}
{:kafka, options}
{MyDestination, options}            # user module implementing the behaviour
```

### 4.1 Configuration spec

The public definition keeps the map shape from architecture section 11.2. A
destination may be written as a shorthand tuple; registration normalizes it into
the structs below and validates everything once.

```elixir
%{
  name: "exfiltration-detection",       # required, unique per graph
  query: "...",
  mode: :distinct_id,
  outputs: [
    %{
      name: "stolen-data",              # required, unique within the query
      enrichment_query: "...",         # optional
      parameter_name: "that",          # optional, default "that"
      destinations: [
        {:webhook, url: "https://example.test/alert", retry: [max_attempts: 5]},
        {:file, path: "/var/log/egress.ndjson"}
      ]
    }
  ]
}
```

`destination:` (singular) and `destinations:` (plural) are mutually exclusive;
exactly one is required, and the list must be non-empty.

Normalized structs:

```elixir
%StreamingGraph.Egress.DestinationConfig{
  name: String.t(),        # default "<adapter>-<index>", unique per output
  adapter: module(),       # implements StreamingGraph.Egress.Destination
  options: keyword(),      # adapter-specific, see the table below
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

Adapter options:

| Adapter | Options |
| --- | --- |
| `:callback` | `fun` (1-arity) |
| `:stdout` | `device: :stdio \| :stderr` (default `:stdio`) |
| `:file` | `path` (required), `sync: boolean` (default `false`) |
| `:webhook` | `url` (required), `headers`, `timeout`, `http_client` |
| `:pubsub` | `name` (required) |
| `:kafka` | `brokers`, `topic`, client and producer options |

Validation rules:

- A missing or empty `name`/`outputs`, an unknown `mode`, a destination without
  an adapter, both or neither of `destination`/`destinations`, duplicate
  destination names within an output, an unknown adapter, a missing required
  adapter option, and non-positive retry or queue values all return
  `{:error, {:invalid_definition, description}}`.
- `max_attempts: :infinity` is rejected until E7; without a durable queue,
  infinite retries only grow the queue.
- Unknown options are rejected rather than ignored, so a typo fails at
  registration.

## 5. Delivery

Each destination instance (standing query + output + destination) has one
supervised `DeliveryWorker` GenServer. The worker owns:

- a **bounded FIFO queue** of events (default 1,000, configurable);
- **one in-flight delivery** at a time, preserving order per destination;
- **retry state** for the event at the head of the queue;
- counters for delivered, retried, dead-lettered, and overflowed events.

Retries are scheduled with a timer, never a `sleep`: while an event waits for
its next attempt it stays at the head, and later events wait behind it. This
keeps per-destination ordering. A per-destination `parallelism` option mirrors
Quine's webhook output: the default is 1 (ordered delivery), and values above 1
allow concurrent attempts at the cost of ordering.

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
it is full, the enqueue call blocks up to `enqueue_timeout`; if space still
does not appear, the event is dead-lettered with reason `:queue_full` and an
overflow counter is incremented. Silent drops are never allowed.

This is containment, not end-to-end backpressure. The manager must never
block, so a full queue ultimately pushes waiting into the output tasks or the
manager's mailbox, both unbounded. True backpressure needs flow control in the
subscription protocol (nodes stop notifying until the manager acknowledges) and
is a separate architecture item.

`InFlightCounter` covers an event from enqueue until ack or dead-letter, so
`StreamingGraph.Testing.wait_for_quiescence/2` returns only when retries have
settled or exhausted.

### Retry policy

| Option | Default | Meaning |
| --- | --- | --- |
| `max_attempts` | 8 | Attempts before dead-lettering. Must be finite until E7 (durable queue). |
| `backoff_base` | 100 ms | First retry delay. |
| `backoff_factor` | 2 | Exponential growth. |
| `backoff_max` | 30 s | Delay cap. |
| `jitter` | `:full` | Randomization to avoid synchronized retries. |

All options are configurable per destination; the table shows the defaults.

### Dead-lettering

When attempts are exhausted, the error is permanent, or the queue overflows,
the event and its last error go to the configured dead-letter sink. The first
strategy is a file:

- `{:file, path}`: NDJSON, one record per line with the envelope plus
  `destination`, `error`, and `attempts`; this is the default,
  `"egress-dead-letter-#{graph_id}.ndjson"` in the working directory;
- later strategies: `{:callback, fun}`, a broker's native dead-letter topic,
  and others;
- `:none` opts out (log and telemetry only).

A dead-lettered event is removed from the queue; poison events never block a
destination forever.

## 6. Adapters and packaging

Everything stays in this package for now. Adapters live under
`lib/streaming_graph/egress/destination/` and compile only when their optional
dependency is present (`Code.ensure_loaded?/1`). `mix.exs` declares those
dependencies with `optional: true`, so a host installs only what it uses and
the core keeps zero new runtime dependencies.

| Adapter | Extra dependency | Milestone |
| --- | --- | --- |
| callback, stdout, file | none | E1 |
| webhook | none (`:httpc`), or injected client | E2 |
| pub/sub (internal fan-out) | none (`Registry`/`pg`) | E5 |
| Kafka producer | `brod` or `kaffe` | E4 |
| Redis Streams | `redix` | E6 |
| RabbitMQ | `amqp_client` | E6 |
| SQS / SNS | AWS client | E6 |
| Slack | webhook preset | E6 |
| Kinesis | AWS client | E6 |

The `Destination` behaviour is the extraction boundary: when package management
becomes worthwhile, adapters move to `packages/streaming_graph_<name>` in this
repo (plain nested Mix projects with path deps, or an umbrella) without changing
core. A Kafka adapter package would eventually carry both egress (producer) and
ingest (consumer) sides; they are independent modules sharing one client
dependency.

Size is tracked as three numbers: the Hex tarball (`mix hex.build`), the
compiled beams (`du -sh _build/prod/lib/streaming_graph/ebin`), and a release's
runtime closure (`du -sh _build/prod/rel/*/lib`). Optional deps keep the first
and third small for hosts that use few adapters.

### HTTP client

Webhook delivery needs an HTTP client, not a server. `StreamingGraph.Egress.HTTPClient`
is a small behaviour with an `:httpc` implementation as the zero-dependency
default; a host can inject Finch or Req. `:inets` and `:ssl` are started only
when the webhook adapter is used.

## 7. Web layer

SSE and WebSocket are **read paths**, not destinations, mirroring Quine: Quine
exposes standing-query results over SSE and the exploration UI over WebSocket,
while its destinations are stdout, webhook, Kafka, Kinesis, Slack, SNS,
reactive streams, Cypher, and file.

The web layer is optional and Plug-based, so a host mounts it under Bandit or
Phoenix. It is backed by the pub/sub destination: each connected subscriber has
its own bounded queue and delivery worker, and slow clients cannot stall the
graph. Delivery to a subscriber is at-most-once unless the subscriber
acknowledges; an SSE connection that dies mid-send may miss an event, which is
acceptable for a UI stream and not for a sink.

- SSE: `GET /api/v1/query/standing/:name/results` (provisional; the exact path
  and payload follow the API shape study, sg-jm8).
- WebSocket: the same result stream, added later.
- Authentication, TLS, and authorization belong to the host application.

Bandit is the intended server for the eventual bundled UI (query console,
saved last query and results), but that UI is outside this document.

## 8. Failure isolation

- Enrichment errors are logged with the standing-query and output names; other
  outputs continue (architecture section 11.2).
- A destination error is contained by its worker. One destination failing
  never stops another destination of the same output.
- A `DeliveryWorker` crash is restarted by its supervisor; its in-memory queue
  is lost until E7. This is recorded as a known limitation, not hidden.
- Permanent errors are dead-lettered instead of retried forever.

Telemetry under `[:streaming_graph, :egress, ...]`: delivery start/stop,
retry, dead-letter, overflow, and queue depth.

## 9. Deferred: user transforms

A destination may eventually run a user-supplied transform between enrichment
and delivery: a Port process receiving the event JSON and returning the
payload to deliver. That would let users reshape or redact data without
writing a destination module. It is explicitly deferred; the Port-based design
is recorded here so the destination contract can accommodate it later. v1
ships only the built-in adapters.

## 10. Milestones

| ID | Milestone | Depends on | Done when |
| --- | --- | --- | --- |
| **E1** | Destination core and simple sinks | - | `Destination` behaviour, `Event` envelope and JSON encoding, `DeliveryWorker` with a bounded queue, ack, retry timer, `max_attempts`, dead-letter hook, and telemetry; callback/stdout/file adapters; an injected failing destination retries then dead-letters; one failing destination does not affect another; quiescence covers delivery; file output is valid NDJSON. |
| **E2** | Webhook destination | E1 | `HTTPClient` behaviour with `:httpc`; per-destination `parallelism` (default 1, mirroring Quine's webhook option); status classification (2xx ack, 408/425/429/5xx retryable, other 4xx permanent); configurable timeout, backoff, attempts, dead-letter file; tests against a local HTTP test server. |
| **E3** | Multi-destination fan-out | E1 | `destinations:` list per output; enrichment runs once per output even with several destinations; each destination keeps its own queue, retries, and metrics; `destination:` singular still works. |
| **E4** | Kafka egress adapter | E1 | Optional `brod` dependency; producer adapter with JSON encoding and broker acks; a client behaviour makes tests broker-free; the adapter is absent (and the package still compiles) when the dependency is missing. |
| **E5** | Pub/sub and SSE web layer | E1, E3 | Internal pub/sub destination; optional Plug endpoint streaming standing-query results as SSE under Bandit (or mounted in Phoenix); slow subscribers are isolated; WebSocket follows. |
| **E6** | Additional adapters | E1, E2 | Redis Streams, RabbitMQ, SQS/SNS, Slack preset, each as an optional adapter with its own tests. |
| **E7** | Durable delivery queue | E1, persistence milestone | Pending events and attempt state survive a restart; at-least-once holds across restarts; dedupe remains the consumer's job via `event_id`. |
| **E8** | Port transform hook | E2, E3 | A destination can run a user Port transform on the event before delivery; a crashing Port is isolated and retried or dead-lettered per policy. Deferred until E1-E3 are stable. |

```mermaid
graph LR
  E1 --> E2
  E1 --> E3
  E1 --> E4
  E1 --> E5
  E3 --> E5
  E1 --> E6
  E2 --> E6
  E1 --> E7
  E2 --> E8
  E3 --> E8
```

E1 is the foundation; E2 and E3 can run in parallel. E5 waits for the fan-out
shape so subscribers and sinks share one destination model. E7 depends on the
persistence milestone, not on E2/E3.

## 11. Open questions

1. Exact SSE path and payload shape, pending the API shape study (sg-jm8).

## 12. Decisions recorded

- Egress delivers standing-query matches and enrichment rows, not a graph
  change feed.
- One enrichment per output; its rows fan out to every destination of that
  output. Multiple outputs remain supported for different enrichments.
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
- The event envelope omits the destination name; dead-letter records include
  it.
- Pub/sub delivery is at-most-once per subscriber; ack-based at-least-once
  applies to sinks that can acknowledge.
- `destinations:` lands with E3 (multi-destination fan-out).
- The SSE path and payload stay open until the API shape study.
- Queue overflow is handled by bounded backpressure with an explicit
  dead-letter outcome, never a silent drop. End-to-end backpressure needs
  subscription flow control and is tracked separately.
- Adapters stay in this package with optional dependencies; extraction into
  separate packages waits until cross-package versioning is worth it.
- SSE/WebSocket are web-layer read paths, not destinations (Quine's shape).
- A Kafka adapter will cover egress first, then ingest.
- The Port-based user transform is deferred.
