---
name: worktree-cleanup
description: Use when a ticket is landed and its worktree plus merged branch should be removed — stops dev servers and this worktree's observability containers, checks for unsaved work, removes the worktree, then deletes the local and remote branch only after confirming the PR merged; never touches another agent's worktree
---

# Worktree cleanup

Invoke this when the current ticket is committed, closed, and synced, and its
PR is **merged** (or the work landed directly on `main`). Removing a worktree
with live servers or containers leaves stale ports and confusing dashboards
behind. Deleting a branch whose PR is not merged loses work.

A merged branch is recoverable: its commits are in `main`, and GitHub keeps
`refs/pull/<number>/head` after the branch is deleted (see §Recovery).

> The user invoking this skill is confirmation to clean up the worktree(s) they
> named. Never remove the main checkout. Do not remove another agent's worktree
> unless the user explicitly names it.

```mermaid
graph LR
  verify[Verify landed + clean] --> scope["Scope target(s)"]
  scope --> stop[Stop owned dev servers]
  stop --> containers[Down scoped observability]
  containers --> unsaved[Check unsaved work]
  unsaved --> move[Move session out]
  move --> remove[Remove worktree]
  remove --> local[Delete local branch]
  local --> remote[Delete remote branch]
  remote --> prune[Prune + report]
```

## 1. Verify the work landed

From the candidate worktree:

```bash
git rev-parse --show-toplevel
git status --short
git log -1 --oneline
bw sync
bw show <ticket-id>
gh pr list --head <branch> --state all --json number,state,mergedAt,headRefOid,url
```

Require all of:

- **Clean tree** — `git status --short` prints nothing.
- **Ticket commit** — `HEAD`'s subject references the ticket (for example
  `sg-n92.3`).
- **Closed ticket** — `bw show` starts with `# ✓`.
- **Merged PR** — `state` is `MERGED` and `mergedAt` is set. If there is no PR
  (work pushed straight to `main`), require
  `git merge-base --is-ancestor HEAD origin/main`.

Stop and report if the PR is `OPEN`, or `CLOSED` without `mergedAt`, or the
tree is dirty. Do not delete a branch whose PR was closed unmerged.

Also compare the branch tip with the PR's `headRefOid`. If the local or remote
tip has commits the PR never saw, deleting the branch would lose them: stop and
ask.

## 2. Scope the target(s)

- Derive the absolute worktree path from `git rev-parse --show-toplevel`.
- Never target the main checkout.
- Use `git worktree list` as the source of truth.
  `tools.opencode.worktree_list()` only reports worktrees that OpenCode created;
  these were created with plain `git worktree add`, so it may list only the main
  checkout. Fall back to git.
- When the user names several worktrees, process each independently: one target
  failing its checks does not authorize skipping the checks for the others.

The observability project name is derived from the worktree path, so run the
down command from inside that worktree.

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

From each target worktree:

```bash
scripts/observability down
```

This uses a compose project scoped to the worktree path, so it removes only
that worktree's Grafana, Prometheus, Loki, and Tempo containers and network.
Run it once per target. If the script is absent (early bootstrap), fall back to
the project name shown by `scripts/observability env` with
`docker compose --project-name ... down --volumes --remove-orphans`.

## 5. Check for unsaved work

`git status --short` catches tracked/untracked changes; it does not catch a
modified editor buffer whose file is already saved or open elsewhere.

- **Untracked artifacts** (editor locks, autosave links, build output): list
  them and ask before `--force` removal. Never discard unknown files
  silently.
- **Emacs buffers**: if `emacsclient` answers, list buffers visiting a file
  under the worktree and their modification state:

  ```bash
  emacsclient -e "(mapcar (lambda (b) (list (buffer-file-name b) (buffer-modified-p b)))
    (seq-filter (lambda (b) (let ((f (buffer-file-name b)))
      (and f (string-prefix-p \"$WORKTREE/\" f)))) (buffer-list)))"
  ```

  `nil` is clean; `t` or `autosaved` is unsaved work. Show the diff or the
  autosave path and ask before removing the worktree. Auto-save files live
  under `~/.emacs.d/.auto-save/` and survive worktree removal.
- A file like `lib/foo/.#file.ex` is an Emacs lock symlink. It breaks
  `mix format` and the `pre-push` hook, so a dirty tree may be this alone —
  still treat it as an artifact to report, not delete without asking.

## 6. Move the session, then remove the worktree

If this session's working directory is inside the target worktree, move it out
first with `tools.opencode.session.move({directory: "<main checkout>"})`. Do
not run destination-dependent tools in the same code block as the move.

Then try `tools.opencode.worktree_remove({directory: "<absolute worktree path>"})`.
If it reports "not a worktree of this project" (worktree created outside
OpenCode), use git:

```bash
git worktree remove "<absolute worktree path>"
git worktree remove --force "<absolute worktree path>"   # only after §5
git worktree prune
```

Use `force: false` / plain `remove` first. `--force` is only for artifacts the
user approved discarding.

## 7. Delete the local branch

Only after §1 confirms the PR merged:

```bash
git branch -d <branch>
```

Use `git branch -D <branch>` only when the PR is merged but `-d` refuses
because the merge was squashed (the tip is not an ancestor of `main`). Never
delete `main`.

## 8. Delete the remote branch

```bash
git push origin --delete <branch>
git fetch --prune origin
```

- `remote ref does not exist` means GitHub already deleted it (auto-delete on
  merge): treat as success.
- A protection rule or non-fast-forward rejection means stop and report. Do not
  force.

## 9. Report

State, per target: the removed path, the ticket that was closed, the local and
remote branch deleted (or why not), the PR number/URL, and any containers or
dev servers stopped. Keep it to a few lines.

## Recovery

If a branch had to be restored after deletion:

```bash
# GitHub keeps pull refs after the branch is deleted.
gh pr view <number> --json headRefName,headRefOid,mergedAt
git fetch origin refs/pull/<number>/head:<branch>

# Or recreate it from the merge commit that is already in main.
git branch <branch> <merge-commit>
```

The PR page also offers "Restore branch" while the pull ref exists. On the
machine that had the branch, `git reflog` may still have the old tip.
