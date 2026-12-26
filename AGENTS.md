# AGENTS.md — waypoint

This file points to the rules. It is intentionally short (<= 100 lines). Do not
duplicate design detail here; follow the links.

## Source of truth

- **What we build and how:** [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).
  Work milestone by milestone (section 15), run tests after every change, and
  stop to ask when the spec is ambiguous. Clean-room only: never read or fetch
  source from `github.com/thatdot/quine`; record public sources in
  [`SOURCES.md`](SOURCES.md).
- **Public API and module layout:** sections 12 and 13 of the same document.

## Before starting any work

1. Run `bw prime`. Work is tracked with `bw` (beadwork, git-backed issues);
   plans in context do not survive compaction.
2. Ask how the change should land if not already specified. Multi-step work:
   epic + children + dependencies (with a Mermaid diagram), one ticket and one
   worktree per agent. Keep each change to one concern so it becomes one small
   PR. Unrelated work (for example observability) gets its own ticket and PR.
3. Check for a relevant skill before implementing (see Skills below).

## Development rules

- **RED → GREEN → REFACTOR.** Write the failing test first, make it pass with
  the smallest change, then clean up. No implementation without a test.
- **Name functions with verb phrases** — `compute_insertion_points`,
  `build_edge_adjacency`, `scan_unbound` — never noun phrases
  (`placeable_placements`); functional programming names the action.
- Commit and PR slicing discipline: see [`docs/process.md`](docs/process.md).
- Elixir >= 1.20.5 / OTP >= 29. Run `mix ci` before pushing: compile with warnings
  as errors, format check, tests, strict Credo (including Jump checks), ExDNA
  and Reach. Dialyzer is deliberately excluded from this repo.
- Spell out every name (`standing_query`, not `sq`). Typespecs on public
  functions. Pure logic returns `{new_state, messages}`; processes send.
  Details: architecture sections 1.2, 6 and 8.
- Node ids use the canonical `NodeId` encoding, never `:erlang.term_to_binary`.
  Labels, edge types and property keys are strings, never atoms.
- If JavaScript is involved, use `pnpm` and `pnpm dlx` — never `npm` or `npx`.
  Lefthook is installed as a pnpm dev dependency; after cloning run
  `pnpm install` (which runs `lefthook install` via `prepare`).
- The `pre-push` hook runs formatting, Credo and tests. Never skip it with
  `--no-verify`; fix the failure instead.
- Use `mix format`; keep `AGENTS.md` under 100 lines.

## Landing work

- Commit referencing the ticket, `bw close`, `bw sync`, and push the branch or
  `main` as appropriate. Open a PR when a change needs review, then STOP. The
  user normally merges on GitHub; agents never merge locally or on GitHub unless
  explicitly instructed.
- Every PR description must include a fenced Mermaid diagram. Do not bundle
  unrelated concerns into one PR to save time.
- Committing, closing, syncing, pushing a branch or `main`, opening a PR, and
  posting PR comments/reviews need no extra approval. Merging does.

## Tests

- ExUnit plus `stream_data` property tests. The most important test is the
  brute-force standing-query oracle in architecture section 14.2.
- Never download Quine sample data in the default test suite; an opt-in
  `@tag :external_data` is the only exception, and the data is never committed.
- Generate synthetic data locally (`test/support/synthetic_endpoint_data.ex`).

## Observability (local, worktree-safe)

- `scripts/observability up` starts Grafana + Loki + Tempo with host ports
  chosen dynamically by Docker and a compose project scoped to the current
  worktree. `scripts/observability urls` prints the real URLs;
  `down` tears only this worktree's containers down.
- The BEAM app is not wired into the stack; Prometheus/PromEx were removed as
  unused (issue #88). See [`docs/OBSERVABILITY.md`](docs/OBSERVABILITY.md).

## Skills

- `.opencode/skills/worktree-cleanup/SKILL.md` — invoke when work is done: stop
  dev servers, tear down this worktree's observability containers, then remove
  the worktree and delete its merged branch locally and on `origin` (never
  another agent's).
- Other skills live in `.opencode/skills/`; prefer a matching skill over ad hoc
  procedure.

## External actions

Ask before sending email/messages, deploying, or writing to live systems.
Pushing a branch or `main`, opening a PR, and posting PR comments/reviews are
expected workflow steps and do not need approval. Merging is not: wait for
explicit instruction.
