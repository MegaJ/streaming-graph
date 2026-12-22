# Local observability

Grafana, Loki, and Tempo run in Docker with **host ports assigned dynamically**,
so several worktrees can each have their own stack without colliding. The
compose project is named from a hash of the worktree path, so `down` only stops
this worktree's containers.

```mermaid
graph LR
  loki --> grafana
  tempo --> grafana
  script[scripts/observability] -->|scoped compose project| docker[Docker]
```

The BEAM app is **not** wired into this stack. `StreamingGraph.Telemetry`
emits `:telemetry` events, but there is no metrics or tracing export yet;
Prometheus and PromEx were removed as unused (see issue #88). Loki and Tempo
are provisioned as Grafana data sources for when log and trace shipping land.

## Start

```bash
scripts/observability up
scripts/observability urls
```

The `urls` command prints the real mapped ports, for example
`Grafana: http://localhost:32771`. Grafana's default credentials are
`admin` / `admin`; change the password after first login if you keep the stack
around.

`scripts/observability env` prints `COMPOSE_PROJECT_NAME`. The name is derived
from the worktree path, so two worktrees get different compose projects.

## Stop

```bash
scripts/observability down
```

This removes only this worktree's containers, network, and their anonymous
volumes.

## Commands

| Command | Purpose |
| --- | --- |
| `up` | Start the stack and print its URLs |
| `down` | Tear down only this worktree's stack |
| `urls` | Print actual mapped URLs without restarting anything |
| `env` | Print shell exports for `COMPOSE_PROJECT_NAME` |
| `help` | Show usage |

## Tests

`test/scripts/observability_test.exs` verifies the per-worktree naming and the
dynamic-port compose configuration. It does not require Docker. The default
test suite never downloads external data.
