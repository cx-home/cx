# `cx-stdlib/array` — array operations

```cx
[module-meta name=array ring=1 tier=A status=current
  [standard ref='XPath 3.1 F&O §17.3' title='Arrays']]
```

**Status:** Current — created under RULED: PYE-1
(`ledger/rulings_2026_08_22_python_eradication.md`, named spec
authorization). G3 owner review rides the bug-campaign close-out package.

Normative reference for the `cx-stdlib/array` sub-package.

---

## §1. Scope

`cx-stdlib/array` covers operations over CXDM Arrays ([`core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md)
§2.5): read (`size`, `get`, `head`, `tail`, `last`, `pop`), construct (`append`, `put`,
`remove`, `insert-before`, `reverse`, `subarray`, `flatten`, `join`, `sort`),
and traverse (`filter`, `for-each`, `fold-left`, `fold-right`), plus the
combine-and-runs verbs of §3.1 (RULED: GAPS-1). The seventeen
function names follow XPath 3.1 F&O §17.3, adapted to CXDM value semantics;
`last` and `pop` (the stack pair, GAPS-1) are `head` and `tail` at the other end.

Arrays are immutable values: every constructor returns a NEW array. Item
order is identity-bearing (canonical.md §2.1) and every function states its
order rule.

## §2. Index model

Positions are **1-based**, matching the language's readers (`[$nth $a 1]` is
the first item) and XPath. An out-of-range position on `get`, `put`,
`remove`, or `insert-before` REFUSES loudly (`CXER0100
E_ARRAY_INDEX_OUT_OF_RANGE` shape) — never an invented value, never a silent
no-op (`array-003`, `array-004`, `array-124`, `array-125`, `array-126`). `insert-before` admits `size + 1` (append position).

## §3. Public function surface

```
[?def size          scope=public pure [returns int]   ($a::array) …]
[?def get           scope=public pure [returns any]   ($a::array $i::int) …]
[?def append        scope=public pure [returns array] ($a::array $v::any) …]
[?def head          scope=public pure [returns any]   ($a::array) …]
[?def tail          scope=public pure [returns array] ($a::array) …]
[?def last          scope=public pure [returns any]   ($a::array) …]
[?def pop           scope=public pure [returns array] ($a::array) …]
[?def reverse       scope=public pure [returns array] ($a::array) …]
[?def subarray      scope=public pure [returns array] ($a::array $start::int $len::int) …]
[?def put           scope=public pure [returns array] ($a::array $i::int $v::any) …]
[?def remove        scope=public pure [returns array] ($a::array $i::int) …]
[?def insert-before scope=public pure [returns array] ($a::array $i::int $v::any) …]
[?def flatten       scope=public pure [returns any]   ($a::any) …]
[?def join          scope=public pure [returns array] ($arrays::any) …]
[?def filter        scope=public pure [returns array] ($a::array $fn::function) …]
[?def bisect-left   scope=public pure [returns int]   ($a::array $x::any $opts::map {}) …]
[?def bisect-right  scope=public pure [returns int]   ($a::array $x::any $opts::map {}) …]
[?def for-each      scope=public pure [returns array] ($a::array $fn::function) …]
[?def fold-left     scope=public pure [returns any]   ($a::array $init::any $fn::function) …]
[?def fold-right    scope=public pure [returns any]   ($a::array $init::any $fn::function) …]
[?def sort          scope=public pure [returns array] ($a::array *$opts) …]
[?def combinations  scope=public pure [returns array] ($a::array $k::int) …]
[?def permutations  scope=public pure [returns array] ($a::array) …]
[?def k-permutations scope=public pure [returns array] ($a::array $k::int) …]
[?def windows       scope=public pure [returns array] ($a::array $k::int) …]
[?def partition-by  scope=public pure [returns array] ($a::array $fn::function) …]
```

- `size` — item count.
- `get` — the item at 1-based `$i`; out of range refuses (§2).
- `append` — a new array with `$v` as the last item. Its cost is amortized O(1): n appends
  that grow an array one item per step cost O(n), never a copy of the array per step, and the
  array appended to is unchanged — a second append to it answers its own new array
  (cx-private#1820 §1; `array-append-gap266-amortized-growth`).
- `head` — the first item; the empty array yields the empty sequence
  (absence, #584), matching the language reader `[$head]`.
- `tail` — everything after the first item; the empty array's tail is `[]`.
- `last` — the last item (the top of a stack): `last([1, 2, 3])` is `3`. The
  empty array yields the empty sequence (absence, #584), as `head` does.
- `pop` — everything before the last item (the stack with its top dropped):
  `pop([1, 2, 3])` is `[1, 2]`. The empty array's pop is `[]`, as its `tail`
  is — `last`/`pop` are `head`/`tail` at the other end, so an empty array
  answers absence from the reader and `[]` from the constructor at both ends,
  never a refusal (GAPS-1, cx-private#1813 §5; cases array-129, array-130,
  array-131, array-doc-last-gaps, array-doc-pop-gaps, gap-036-array-last-pop).
- `reverse` — items in reverse order.
- `subarray` — `$len` items starting at `$start`. `$start` must address the
  array (1 ≤ start ≤ size + 1) and `$len ≥ 0`; the window is clamped to the
  array's end. `subarray([], 1, 0)` is `[]`.
- `put` — a new array with position `$i` replaced by `$v`. Its cost is O(log₃₂ n): the
  path to the item's leaf is copied and every other node is shared with the operand, which is
  unchanged (cxdm.md §2.5a; cx-core-data#44, cx-private#1836 (a); `array-put-persistent-20k`,
  `array-put-persistent-200k`).
- `remove` — a new array without position `$i`.

  On an array of 32 items or more, `tail`, `pop`, `subarray`, `remove`, `insert-before` and
  `join` cost O(log₃₂ n) each: the array is a persistent vector and the result shares every node
  off the cut or the seam with its operands (RRB slicing and concatenation; cxdm.md §2.5a,
  cx-core-data#44, cx-private#1836 (a); `array-tail-persistent-200k`,
  `array-pop-append-persistent-200k`, `array-join-persistent-200k`). The first such update of a
  flat array builds its vector once, O(n).
- `insert-before` — a new array with `$v` inserted before position `$i`;
  `$i = size + 1` appends.
- `flatten` — the SEQUENCE of leaf items with every nested array (and boxed
  sequence) expanded, depth-first, per XPath `array:flatten` (whose result
  is a sequence, not an array).
- `join` — a sequence (or array) of arrays concatenated left-to-right into
  one array. An array whose every item is an array is an array of arrays and
  is concatenated; an array holding no array joins to itself; an array or
  sequence holding a non-array item among arrays refuses `CXER0100`, naming
  the item (GAPS-1; array-127, array-128). An `[err]` member is the answer,
  unchanged, with its own code — never the kind refusal a non-array member
  gets (GAPS-1; case `array-127-join-propagates-an-err-member`, gap-124).
- `filter` — items for which `$fn` (one-parameter) answers `true`, order
  preserved; a non-bool answer refuses.
- `bisect-left` / `bisect-right` — binary search over an ascending array
  (Python's `bisect.bisect_left` / `bisect_right`), O(log n) comparisons:
  `bisect-left` answers the first 1-based position whose item is `$x` or
  more, `bisect-right` the first whose item is more than `$x` — the position
  `insert-before` keeps the order at, `size + 1` past the end
  (`[$array:bisect-left [1, 3, 5] 4]` is `3`). Items order as `<` and
  `[$sort]` order them; an optional `{key: FN}` reads each item, never `$x`,
  as Python's `key=` does; a pair with no order, or another options key,
  refuses `CXER0100` (GAPS-1; case array-bisect-left-gaps,
  array-bisect-left-right-and-key-gaps, gap-260).
- `for-each` — a new array of `$fn` applied to each item, order preserved
  (result stays an ARRAY, unlike map:for-each's sequence — XPath draws the
  same distinction).
- `fold-left` — `$fn($fn($init, a1), a2)…`; `fold-right` —
  `$fn(a1, $fn(a2, … $init))`. `$fn` takes (accumulator, item) /
  (item, accumulator) respectively, XPath argument order.
- `sort` — ascending by the language's ONE sort arrangement: the `[$sort]`
  comparator (deterministic kind-class order, then value within a kind),
  boxed back into an array — `array:sort` and `[$sort]` can never disagree. Array or
  sequence members order lexicographically, member by member (GAPS-1;
  `program-gap1809-125-sort-compound`, gap-125). An options map after the array,
  `{order: :desc}`, sorts descending, read exactly as `[$sort]` reads it (GAPS-1;
  `program-gap1809-108b-sort-order-key-every-surface`, gap-108).
  cxdm §5.5 defines a TOTAL order only within one numeric/temporal kind;
  the cross-kind arrangement is a deterministic ordering convenience, not a
  §5.5 total-order claim. A key parameter is deliberately NOT taken (a
  future ruling may add one). The core `[$sort]` it mirrors takes an options map whose key set is
  closed — `by:`, `order:`, `dir:` — and refuses any other key, and a non-map second
  argument, by name under `cx-err:CXER0100` (stdlib README §4.1, similar.md
  §7; cx-private#1812, cases `similar-115`, `similar-116`; RULED: GAPS-1).
  `array:sort`'s own options map is closed the same way — `order:` and its
  older spelling `dir:` (GAPS-1; case `array-sort-options-closed-gaps`).

### §3.1 Combine and runs (cx-private#1809, RULED: GAPS-1)

The verbs below answer a NEW array of NEW arrays; each inner array holds the
items in their array order. A combinatoric verb that would answer more than
1 000 000 arrays refuses `CXER0100` (`E_ARRAY_TOO_MANY`) naming the count,
rather than build an answer no memory holds.

- `combinations` — the `$k`-element combinations (Python
  `itertools.combinations`), in lexicographic order of positions; `$k = 0`
  answers `[[]]`, `$k` past the size answers `[]`, a negative `$k` refuses
  (array-combinations-001, array-combinations-002, array-combinations-003).
- `permutations` — every ordering of the items (Python
  `itertools.permutations`), in lexicographic order of positions; the empty
  array has the one empty ordering `[[]]`. `k-permutations` — every ordering
  of `$k` of them; `$k = 0` answers `[[]]`, `$k` past the size answers `[]`,
  a negative `$k` refuses (array-permutations-001, array-permutations-002).
- `windows` — the overlapping runs of `$k` adjacent items in order (Rust
  `windows`, Kotlin `windowed`): `size - $k + 1` windows, none when `$k` is
  past the size; `$k < 1` refuses (array-windows-001, array-windows-002,
  array-windows-003).
- `partition-by` — the runs of consecutive items whose key (the
  one-parameter `$fn` of the item) is equal under value equality, in order
  (Clojure `partition-by`, Python `itertools.groupby`); a key recurring after
  another starts a new run, unlike `[?group-by]`, which partitions the whole
  input; an err key is the answer; the empty array has no runs
  (array-partition-by-001, array-partition-by-002).

- `zip` — the pairs of two arrays of EQUAL size, in order, as an array of
  2-item arrays (`[$array:zip [a, b] [1, 2]]` answers `[[a, 1], [b, 2]]`; two
  empty arrays answer `[]`). Arrays of different sizes refuse `CXER0100`
  (`E_ARRAY_ZIP_MISMATCH`) naming both sizes: two arrays meant to correspond
  that do not are a failure, never a silent truncation — a caller who means
  to truncate takes the `subarray` of the longer first (cx-private#1534,
  RULED: STREAM-1; array-zip-001, array-zip-002).

## §4. Errors

| Condition | Error |
|---|---|
| Non-array operand | `CXER0290` (typed-parameter refusal) |
| Index out of range (`get`/`put`/`remove`/`insert-before`) | `CXER0100` refusal naming the index and the size |
| Non-function `$fn` | the evaluator's not-callable refusal |
| `filter` predicate answering non-bool | `CXER0290` refusal |

Nothing here takes a capability grant: every function is pure.

## §5. Conformance

`conformance/stdlib/array.cxd` pins the surface: every function's happy row,
the 1-based boundary rows (1, size, size + 1, 0, size + 2), empty-array
rows, `flatten` depth rows, fold order rows (left vs right on a non-
commutative fn), and the sort arrangement row. `[?lib 'cx-stdlib/array']`
MUST resolve the module — the registered-but-sourceless state this spec
closes was #925 (`array-001`).
