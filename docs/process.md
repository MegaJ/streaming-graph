# Commit and PR slicing discipline

Review cost is real: a 500+ line single-commit PR once had to be redone.
Slicing is how we pay it down. Applies to humans and agents alike.

## Commits

- One commit per RED-GREEN-REFACTOR unit; the failing test may be its own
  commit, then minimal implementation, then cleanup.
- Tests travel with the code they exercise.
- Never one mega-commit per ticket: a reviewer follows the story via commit
  messages and the tests they carry.

## Plan the slice first

For delegated work, outline the intended commit sequence in the ticket or PR
description before coding.

## PRs

- One concern per PR; soft cap ~300 changed lines. Beyond that, stack:
  branch N+1 off branch N, each diff showing only its slice, every branch
  green on `mix ci`, merged top-down with dependents retargeted in order.
- Cross-cutting refactors slice by layer: structs/registries, then processes,
  then call-site migration, then cleanup. Transitional shims get their own
  commit and are removed in a later slice. Every slice keeps the suite green.
