# Glossary

Working definitions for terms that come up while reading the standing-query
evaluator and its reviews. This file is the quick lookup; the short table in
[`ARCHITECTURE.md` section 3](ARCHITECTURE.md#3-glossary) stays the source of
truth for the project-wide vocabulary, and sections 8.2 to 8.5 describe the
data structures and algorithm these terms come from.

Entries are alphabetical. Names in `code font` are the real identifiers in
`lib/streaming_graph/standing_query/` and `lib/streaming_graph/`.

All four terms below describe what one node does while it evaluates a
subpattern. The running example is the exfiltration pattern from section 8.2,
rooted at the `file` node, with child requirements for incoming `"EVENT"`
edges from a write event, a read event and a delete event.

---

## Candidate neighbor

A neighbor of this node that **could** satisfy one of the subpattern's child
requirements, judged only by the shape of the edge.

A neighbor is a candidate for a child requirement when this node holds a
half-edge whose direction and edge type match that requirement's `direction`
and `edge_type`. `Evaluator.neighbor_ids/3` finds them by looking through
`half_edges`. The result is grouped per child requirement, keyed by
`child_subpattern_id`, as a set of neighbor ids.

Being a candidate says nothing about whether the neighbor satisfies the child
subpattern. It only means the node knows enough to ask. The answer comes back
later in a `:subpattern_answer_changed` message and is stored in
`answers_received`.

One neighbor can be a candidate for several child requirements at once. In the
example, a file with three incoming `"EVENT"` neighbors has all three as
candidates for the write, read and delete requirements, so each neighbor is
asked about all three child subpatterns.

Related: [subscription target](#subscription-target),
[candidates to subscribe to](#candidates-to-subscribe-to).

---

## Child subpattern

A subpattern that a parent subpattern points to through a child requirement.
It is the part of the query that a **neighbor** node, not this node, has to
satisfy.

Parent and child are relative. Every subpattern except the root is a child of
exactly one other subpattern. A subpattern can be a parent and a child at the
same time. In the example, the process subpattern is the child of the delete
event subpattern and the parent of the send event subpattern.

In code:

- `ChildSubpatternRequirement` is the edge between parent and child. It holds
  `direction`, `edge_type` and `child_subpattern_id`. The direction is written
  from the **parent node's** point of view, so `:incoming` means the edge points
  from the child's node into the parent's node.
- `StandingQuery.parent_subpattern_ids` maps `child_subpattern_id` back to the
  parent subpattern. A node uses it when an answer arrives, to find which
  subpattern to re-evaluate.

Questions travel down the tree (a subscription names a child subpattern) and
answers travel up (`:subpattern_answer_changed` carries a child subpattern id).

Related: [candidate neighbor](#candidate-neighbor).

---

## Subscription target

A `%NodeSubpattern{node_id: neighbor_id, subpattern_id: child_subpattern_id}`
that this node has **already subscribed to**: it has recorded, and returned a
message for, the question "do you satisfy this child subpattern?" to that
neighbor.

These entries live in `SubpatternState.subscribed_to`, a set kept per standing
query and per subpattern on this node. The set exists so the same question is
never asked twice.

Things a subscription target is **not**:

- Not an answer. A subscription target may not have replied, or may have
  answered false. Answers live in `answers_received`, and a missing answer
  counts as false.
- Not a subscriber. A subscriber is the node that asked **this** node a
  question (`SubpatternState.subscribers`). A subscription target is the
  reverse: a node **this** node asked.

Related: [candidate neighbor](#candidate-neighbor),
[candidates to subscribe to](#candidates-to-subscribe-to).

---

## Candidates to subscribe to

Candidate neighbors that this node has not subscribed to yet. Concretely, a
`%NodeSubpattern{}` for a [candidate neighbor](#candidate-neighbor) that is
**absent** from `subscribed_to`.

Each time the node evaluates a subpattern (after a write, an incoming message,
or registration), `Evaluator.subscribe_to_candidates` finds these pairs and
does two things in one step:

1. Adds each entry to `subscribed_to`, so it counts as subscribed from now on.
2. Returns one `:subscribe_to_subpattern` message per entry. The message names
   the neighbor's child subpattern and carries `required_half_edge`, the
   **reverse** of the child requirement. For an incoming `"EVENT"` requirement,
   the neighbor must hold `{:outgoing, "EVENT", this_node_id}` before it may
   answer true.

The function itself sends nothing. `Node.dispatch_messages/1` sends what it
returns. So these are the candidates for which no subscription has been
recorded yet, not candidates for which no message has been delivered yet.

New candidates appear when something creates a new candidate neighbor, most
often an `add_half_edge` write. Because nothing is subscribed twice, evaluating
again with no new candidates sends no messages.

Related: [candidate neighbor](#candidate-neighbor),
[subscription target](#subscription-target).

---

## How the four fit together

```
child requirement ──(direction + edge type)──▶ candidate neighbors
                                                  │
                             not in subscribed_to?
                                                  │
                                 yes: candidate to subscribe to
                                                  │
                          record in subscribed_to, send
                          {:subscribe_to_subpattern, ..., child_subpattern_id, ...}
                                                  │
                                    now a subscription target
                                                  │
                          neighbor replies :subpattern_answer_changed
                                                  │
                                    stored in answers_received
```

A child requirement holds when at least one of its candidate neighbors has
answered true for the child subpattern. A candidate that is not subscribed to
yet, or subscribed but silent, counts as false.
