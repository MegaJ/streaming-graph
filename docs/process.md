# Commit and PR slicing discipline

This applies to humans and delegated agents alike. It exists because of the
PR #99 review on the sg-vuu epic (issue #40): a 500+ line multi-graph PR in a
single commit could not be reviewed, was rejected, and had to be redone. The
cost of review is real; slicing is how we pay it down.

## Commit granularity

- One commit per RED-GREEN-REFACTOR unit. When practical, the failing test is
  its own commit; then the minimal implementation that turns it green; then
  the cleanup.
- Tests travel with the code they exercise. A commit that adds or changes
  behavior includes its test in the same commit (or before it).
- Every commit message references its ticket id (e.g. `sg-vuu.2`), so history
  tells the story.
- Never one mega-commit per ticket. A reviewer must be able to follow the
  story commit by commit, reading commit messages plus the tests they carry.

## Plan commits before coding

For delegated work, outline the intended commit sequence in the ticket (`bw
comment`) or the PR description before starting. The slice should be a
decision made up front, not an afterthought discovered by the reviewer.

## PR slicing

- One PR is one concern. Unrelated work gets its own ticket and PR.
- Soft cap: about 300 changed lines. Beyond that, use **stacked PRs**:
  - Branch N+1 branches off branch N.
  - Each PR's diff shows only its own slice.
  - Every branch passes `mix ci` on its own; never a red intermediate branch.
  - Each PR description includes a fenced Mermaid diagram and references its
    ticket and the GitHub issue.

## Context-level slicing

For cross-cutting refactors (like the multi-graph work), slice by
architecture layer or by component:

1. Structs and registries first (the data being threaded through).
2. Then the processes that use them.
3. Then call-site migration.
4. Then cleanup.

Transitional shims (for example, module-name functions delegating to the
default graph) get their own commit and are removed in a later slice. Each
slice keeps the whole suite green.

## Review ergonomics

- Design commits so the reviewer can follow the change by reading commit
  messages and the tests, without reading every line of implementation.
- Merging a stack goes top-down: merge the base branch first, then retarget
  or rebase each dependent branch in order so every diff stays clean.
