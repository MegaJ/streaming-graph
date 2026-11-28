---
name: worktree-cleanup
description: Use when a ticket is landed and its dedicated worktree should be removed — stops dev servers and this worktree's observability containers first, never touches another agent's worktree
---

# Worktree cleanup

Invoke this when the current ticket is committed, closed, and synced, and the
agent that owned the worktree is finished. Removing a worktree with live
servers or containers leaves stale ports and confusing dashboards behind.

> The user invoking this skill is confirmation to remove **this** worktree only.
> Never remove another agent's worktree, and never remove the main checkout.

```mermaid
graph LR
  verify[Verify ticket landed] --> scope[Identify this worktree]
  scope --> stop[Stop owned dev servers]
  stop --> containers[Down scoped observability stack]
  containers --> move[Move session out if needed]
  move --> remove[Remove worktree; leave branch]
```

## 1. Verify the work is landed

From the candidate worktree:

```bash
git rev-parse --show-toplevel
git status --short
git log -1 --oneline
bw prime
bw sync
```

Require a clean working tree, a `HEAD` commit referencing the ticket (for
example `sg-n92.3`), and a closed issue. If any check fails, stop and report it
instead of deleting anything.

## 2. Scope the target

- Derive the absolute worktree path from `git rev-parse --show-toplevel`.
- Compare it with `tools.opencode.worktree_list()`.
- If the path is the main checkout, stop: main is not a disposable worktree.
- If another agent owns the worktree, stop. Only clean up the worktree this
  session is actually in.

The observability project name is derived from this path, so running the down
command from elsewhere will not stop this stack.

## 3. Stop dev servers started for verification

Look for processes whose working directory is inside the target worktree:

```bash
for pid in $(pgrep -f 'mix run|iex -S mix|pnpm|elixir|beam.smp' || true); do
  cwd=$(readlink -f "/proc/$pid/cwd" 2>/dev/null || true)
  case "$cwd" in
    "$WORKTREE"/*) echo "$pid $cwd $(tr '\0' ' ' < /proc/$pid/cmdline)" ;;
  esac
done
```

Stop only those processes. If a listener is unclear, inspect it with `ss -ltnp`
and ask before killing it. Do not kill processes from other worktrees.

## 4. Tear down observability containers

From the target worktree:

```bash
scripts/observability down
```

This uses a compose project scoped to the worktree path, so it removes only
this worktree's Grafana, Prometheus, Loki, and Tempo containers and network.
If the script is absent (early bootstrap), fall back to the project name shown
by `scripts/observability env` with `docker compose --project-name ... down
--volumes --remove-orphans`.

## 5. Move the session, then remove the worktree

If this session's working directory is inside the target worktree, move it out
first with `tools.opencode.session.move({directory: "<main checkout>"})`. Do
not run destination-dependent tools in the same code block as the move.

Then call `tools.opencode.worktree_remove({directory: "<absolute worktree path>"})`.
Use `force: false` first. If git refuses because of untracked artifacts, list
them and ask before using `force: true`; do not discard unknown files.

Leave the branch in place. The ticket's commit is the record of the work.

## 6. Report

State the removed path, the branch left behind, the ticket that was closed, and
whether any containers or dev servers were stopped. Keep it to a few lines.
