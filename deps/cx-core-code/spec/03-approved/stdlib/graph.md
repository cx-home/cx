# `cx-stdlib/graph` — triples, joins and bounded traversal

```cx
[module-meta name=graph ring=1 tier=A status=current]
```

**Status:** Current

Normative reference for the `cx-stdlib/graph` sub-package (cx-platform-store#41).

---

## §1. Scope

A graph is CXDM data — no new value kind. A **triple** is the element
`[t s=… p=… o=…]`: subject, predicate, object. This module answers the three
questions a graph is asked, over any value that holds triples:

- **Pattern match** — the triples with any one, two, all or none of `s`, `p`,
  `o` bound (§3.1).
- **Joins** — chains of two, three or more triples where each object is the
  next subject, every hop its own pattern (§3.2).
- **Bounded traversal** — the nodes reachable from a node in at most N hops
  along the triples a pattern admits, each once, at its least depth (§3.3).

The verbs here are the definition. Across a store, `cx-platform-store`
answers the same three forms from its triple index — the `-store` verbs of
`cx-platform-store:spec/03-approved/platform/store.md` §6.10 — and answers
**exactly** what these verbs answer over the store's documents in insertion
order (rows, order, and refusals).

## §2. Representation

### §2.1. A triple

An element named `t` carrying the three attributes `s`, `p` and `o`. Each
position reads as the attribute value's **text** (its canonical scalar
spelling: `[t s=d1 p=cites o=d2]` and `[t s="d1" p="cites" o="d2"]` are the
same triple). Other attributes and any content are kept on the element and
never read. An element named `t` missing any of `s`, `p`, `o` is **not a
triple**: it is not read and never matches.

### §2.2. The triples of a value

The triples of `TRIPLES` are every triple at any depth of it, in document
order: an element or a document is walked depth-first, its own `t` (when it
is one) before its descendants; a sequence or an array contributes its
members' triples, member by member. A scalar, a map, or absence holds none.
A triple nested inside another `t` element is read too. The answers of every
verb are the triple **elements themselves** (not copies with positions
changed), so `$t@s`, `$t/..` and every other navigation reads them as data.

### §2.3. A pattern

```cx
[t s=? p=? o=?]
```

An element named `t` whose attributes are among `s`, `p`, `o`; each present
attribute **binds** that position to its text; an absent one leaves it free.
`[t]` binds nothing and matches every triple. A pattern not named `t`, an
attribute other than `s`, `p`, `o`, or a pattern that is not an element is
refused with the operand-kind error `CXER0100` naming the verb and the slot,
before any triple is read.

## §3. Verbs

### §3.1. Pattern match

```
[?def match scope=public pure [returns [sequence element]] ($triples::any $pattern::element) ...]
```

The triples of `$triples` (§2.2) whose bound positions equal the pattern's
(§2.3), in order. `[$graph:match $g [t s=Alice]]` is every statement about
`Alice`; `[t p=knows o=Bob]` every subject that knows `Bob`;
`[t s=Alice p=knows o=Bob]` the statement itself when present; `[t]` every
triple. No match answers the empty sequence.

### §3.2. Joins

```
[?def join scope=public pure [returns [sequence element]] ($triples::any $patterns::any) ...]
```

`$patterns` is a sequence or an array of k ≥ 1 patterns. The answer is every
chain of k triples `t1 … tk` with `ti` matching the i-th pattern and, for
each i < k, the object of `ti` equal to the subject of `t(i+1)` — one
`[chain t1 … tk]` element per chain (each `ti` the triple element itself).
Chains are answered in the order of a nested loop over the triples:
`t1` in triple order, and for each, `t2` in triple order, and so on. A chain
may visit a node twice (it is a join, not a path search). Two hops:
`[$graph:join $g ([t s=Alice p=knows], [t p=likes])]` is what the people
Alice knows like; three hops add a third pattern. An empty `$patterns`, or a
member that is no pattern, is refused `CXER0100` naming the slot.

### §3.3. Bounded traversal

```
[?def reach scope=public pure [returns [sequence element]] ($triples::any $from::string $edge::element $max::int) ...]
```

The nodes reachable from the node `$from` in 1 to `$max` hops, where a hop
from node `n` follows a triple matching the pattern `$edge` (§2.3) whose
subject is `n`, to its object. Breadth-first: depth 1 is the objects of the
edges leaving `$from`; depth d+1 the objects of the edges leaving the nodes
first reached at depth d. Each node is answered **once**, at the least depth
it is reached, as `[node id=… depth=D]`, ordered by depth and, within a
depth, in the order first reached (the edges leaving a node in triple order,
the nodes of the previous depth in their own order). `$from` itself is never
answered (it is reached at depth 0). A pattern that binds `s` admits only
the edges leaving that subject. `$max` < 1, or `$edge` no pattern, is
refused `CXER0100` naming the slot.

`[$graph:reach $g "Alice" [t p=knows] 2]` is everyone Alice knows and
everyone they know, Alice excluded.

### §3.4. Across a store

```
[?def match-store scope=public impure [returns [sequence element]] ($store::element $pattern::any) ...]
[?def join-store  scope=public impure [returns [sequence element]] ($store::element $patterns::any) ...]
[?def reach-store scope=public impure [returns [sequence element]] ($store::element $from::any $edge::any $max::any) ...]
```

Each answers **exactly** what its in-memory verb answers over the store's
documents in insertion order (`[$store:iter-docs]`, structured documents
only): `[$graph:match-store S P]` ≡ `[$graph:match DOCS P]`, and so on —
rows, order and refusals. They are cx-platform-store's (ring 2), which
answers them from its triple index when the store keeps one
(`cx-platform-store:spec/03-approved/platform/store.md` §6.10), locally and
on a `cx-store://` handle.

## §4. Edge cases

- Positions compare as text, exactly (no case folding, no numeric
  equivalence): `[t s=1]` does not match `[t s=1.0]`.
- A `t` element missing a position is not a triple (§2.1) — for every verb,
  including as an edge in `reach`.
- Duplicate triples (two elements with the same three texts) are two
  triples: `match` answers both; a `join` counts each; `reach` reaches the
  node once.
- A cycle back to `$from` or to a node already reached adds nothing.

## §5. Error codes

| Code | Name | When |
|---|---|---|
| `CXER0100` | (operand kind) | a pattern that is not `[t …]` with attributes among `s`, `p`, `o`; `join` with no pattern; `reach` with `$max` < 1 — named by verb and slot, before any triple is read |

## §6. Conformance fixtures

Under `conformance/stdlib/graph.cxd`: `match` with none, one (each of `s`,
`p`, `o`), two and three positions bound; a `t` missing a position never
matches; nested and sequence sources; `join` at two and three hops with the
nested-loop order and a revisited node; `reach` at bounds 1, 2 and 3 with a
cycle back to the start and a duplicate edge; each refusal.

## §7. Cross-references

- `cx-platform-store:spec/03-approved/platform/store.md` §6.10 — the same
  three forms across a store, from its triple index.
- [`spec/03-approved/stdlib/ft.md`](ft.md) — the same split: the in-memory
  verb is the definition, the store's verb answers it from an index.
