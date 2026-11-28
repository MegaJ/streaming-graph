# Local observability

Grafana, Prometheus, Loki, and Tempo run in Docker with **host ports assigned
dynamically**, so several worktrees can each have their own stack without
colliding. The compose project is named from a hash of the worktree path, so
`down` only stops this worktree's containers.

```mermaid
graph LR
  beam[BEAM app on PROMEX_PORT] -->|scrape| prometheus
  prometheus --> grafana
  loki --> grafana
  tempo --> grafana
  script[scripts/observability] -->|scoped compose project| docker[Docker]
```

## Start

```bash
scripts/observability up
scripts/observability urls
```

The `urls` command prints the real mapped ports, for example
`Grafana: http://localhost:32771`. Grafana's default credentials are
`admin` / `admin`; change the password after first login if you keep the stack
around.

The BEAM app is not containerized. Expose its metrics port from the same shell
that runs the app:

```bash
eval "$(scripts/observability env)"
PROMEX_PORT="$PROMEX_PORT" mix run --no-halt
```

`scripts/observability env` prints `COMPOSE_PROJECT_NAME` and `PROMEX_PORT`.
The port is derived from the worktree path, so two worktrees get different
ports. Override it with `OBSERVABILITY_PROMEX_PORT` if the derived one is busy;
`up` prints a warning when that happens. `config/config.exs` reads `PROMEX_PORT`
and Prometheus scrapes `host.docker.internal:${PROMEX_PORT}` from inside
Docker.

## Stop

```bash
scripts/observability down
```

This removes only this worktree's containers, network, and their anonymous
volumes. The rendered Prometheus config lives under
`/tmp/opencode/observability/<project>/` and is overwritten on each `up`.

## Commands

| Command | Purpose |
| --- | --- |
| `up` | Start the stack and print its URLs |
| `down` | Tear down only this worktree's stack |
| `urls` | Print actual mapped URLs without restarting anything |
| `env` | Print shell exports for `COMPOSE_PROJECT_NAME` and `PROMEX_PORT` |
| `help` | Show usage |

## Tests

`test/scripts/observability_test.exs` verifies the per-worktree naming, the
deterministic `PROMEX_PORT`, and the dynamic-port compose configuration. It
does not require Docker. The default test suite never downloads external data.
