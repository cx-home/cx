# `cx-stdlib/heap` — a persistent priority queue

```cx
[module-meta name=heap ring=1 tier=A status=current]
```

**Status:** Current — created under GAPS-1 (the owner's direction of
2026-10-04, `ledger/rulings_2026_10_05_owner_direction_python_comparison_gaps.md`)
and GAPS-2, for cx-private#1818 section 43 (gap-262, mirrors
cx-home/cx-examples#200): "a persistent priority queue value (push, pop-min,
peek, size) with an optional key".

Normative reference for the `cx-stdlib/heap` sub-package.

---

## §1. Scope

`cx-stdlib/heap` names the priority queue — the least of k candidates in
O(log k), a Dijkstra or best-first frontier, an optimal-merge pattern, a
k-way merge — that Python programs write over `heapq`. It is pure and takes
no capability. No language change: a heap is a map (§2).

## §2. Value model

**A heap is a value**, persistent as every cx value is: `push`, `pop` and
`pop-min` answer a new heap and leave their operand as it was. It is the map
`{heap: TREE, size: N, next: S}` a heap verb answers — TREE a leftist tree
of node maps `{key, serial, item, rank, left, right}` — and a heap verb given
any other value refuses `CXER0100` naming it; the map's layout is the
module's, not a surface to build by hand.

**Order.** Items order by their **key**: the item itself, or what the
optional `{key: FN}` of `of` / `push` answers for it (Python's `key=`,
applied once, at the push). Keys order as `<`, `[$sort]` and `$min` order
values — numbers, durations, strings by code point, arrays and sequences
member by member; a key pair with no order between them refuses `CXER0100`
when it is met, never guessed. **Equal keys leave in push order** (`serial`
is the push count): a stable queue, where `heapq` over `(priority, item)`
tuples would go on to compare the items.

**Cost.** `push`, `pop` and `pop-min` walk, and copy, one right spine of the
leftist tree: O(log n) comparisons and O(log n) new nodes. `peek` and `size`
are O(1); `of` is n pushes, `members` n pops.

## §3. Surface

```cx
[?def empty   scope=public pure [returns map] () …]
[?def of      scope=public pure [returns map] ($items::any $opts::map {}) …]
[?def push    scope=public pure [returns map] ($h::map $x::any $opts::map {}) …]
[?def peek    scope=public pure [returns any] ($h::map) …]
[?def pop     scope=public pure [returns map] ($h::map) …]
[?def pop-min scope=public pure [returns any] ($h::map) …]
[?def size    scope=public pure [returns int] ($h::map) …]
[?def members scope=public pure [returns any] ($h::map) …]
```

- `empty` — the heap with no items.
- `of` — the heap of a sequence's or an array's items, pushed in their order
  (so equal keys keep it); `{key: FN}` as for `push`. A key that answers
  other than one value per item refuses `CXER0100`.
- `push` — a new heap holding `$x` besides `h`'s items. `{key: FN}` orders
  `$x` by `FN`'s answer for it; the options key set is closed (`key` only),
  another key refuses `CXER0100`, as does a `key` that is not callable.
- `peek` — the least item (the earliest pushed among equal keys), or
  **absence** `()` for an empty heap, the one not-found answer of the lookup
  verbs, so `[?else [$heap:peek $h] d]` supplies a default.
- `pop` — the heap without its least item; an empty heap refuses `CXER0100`
  (`heappop` of an empty heap raises; `peek` and `size` test first).
- `pop-min` — the pair `(least item, the heap without it)`, `heappop` as a
  value; an empty heap refuses `CXER0100`.
- `size` — the number of items.
- `members` — every item, least first, equal keys in push order.

An `[err]` operand, item or key is the answer, unchanged (§9.2 of code.md).

## §4. Errors

| Code | When |
|---|---|
| `CXER0100` | an operand no heap verb answered; a pop of an empty heap; a key pair with no order; an options key other than `key`, or a `key` that is not callable; a key answering other than one value per item in `of` |

## §5. Conformance

`conformance/stdlib/heap.cxd` (cases `heap-001-priority-queue-gaps` — the
letter's case — through `heap-007`; the fn-doc examples of `stdlib/heap.cx`
are rows there verbatim).
