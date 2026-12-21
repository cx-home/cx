# `cx-stdlib/map` — map operations

```cx
[module-meta name=map ring=1 tier=A status=current
  [standard ref='XPath 3.1 F&O §17.1' title='Maps']]
```

**Status:** Current — created under RULED: PYE-1
(`ledger/rulings_2026_08_22_python_eradication.md`, named spec
authorization). G3 owner review rides the bug-campaign close-out package.

Normative reference for the `cx-stdlib/map` sub-package.

---

## §1. Scope

`cx-stdlib/map` covers operations over CXDM Maps ([`core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md)
§2.6): read (`get`, `keys`, `values`, `entries`, `size`, `contains`), construct (`put`, `entry`,
`merge`, `remove`), and traverse (`for-each`). The function names follow
XPath 3.1 F&O §17.1, adapted to CXDM value semantics.

Maps are immutable values: every constructor returns a NEW map; no function
mutates its operand. Runtime entry order is insertion order (§2.6);
constructors state their order rule explicitly below.

## §2. Key model

Key identity is the CXDM rule — the pair **(kind, image)**, type-strict, no
numeric widening (§2.6/§5.1; RULED: 777-1a, MSS-3 item 5): an `int` key `1`
and a `string` key `'1'` are two keys. `get`, `contains`, `remove`, and `put`
all compare keys under that one rule. The admissible key kinds are cxdm
§2.6's (never `atom`, never `null`) — and, RULED: CKEY-1, a **compound key**:
a sequence or an array of admissible keys, whose identity is its canonical
bytes (cxdm §2.6.1). `get`, `contains`, `put`, `remove` and `entry` take one;
`keys` and `for-each` hand it back as the value that built it
(map-ckey-001-literal-and-get, map-ckey-002-contains-put-remove-entry,
map-ckey-003-keys-and-for-each-read-back, map-ckey-009-non-key-member-refuses).

Computed member access `$m.$k` (grammar [135a] computed steps, RULED:
PYE-1a/PYE-1b) is the language-level read this module's `get` mirrors; the
two MUST agree on every (map, key) pair (`map-013`, `map-110`).

## §3. Public function surface

```
[?def get       scope=public pure [returns any]  ($m::map $k::any) …]
[?def put       scope=public pure [returns map]  ($m::map $k::any $v::any) …]
[?def keys      scope=public pure [returns any]  ($m::map) …]
[?def values    scope=public pure [returns any]  ($m::map) …]
[?def entries   scope=public pure [returns any]  ($m::map) …]
[?def size      scope=public pure [returns int]  ($m::map) …]
[?def contains  scope=public pure [returns bool] ($m::map $k::any) …]
[?def entry     scope=public pure [returns map]  ($k::any $v::any) …]
[?def merge     scope=public pure [returns map]  ($maps::any) …]
[?def remove    scope=public pure [returns map]  ($m::map $k::any) …]
[?def for-each  scope=public pure [returns any]  ($m::map $fn::function) …]
```

- `get` — the value bound to `$k`, or the **empty sequence** when the key is
  absent (#584 presence semantics: absence, never an invented `null`). A
  declaration-only entry (`{k: ::T}`, MSS-4) has an ABSENT value: `get`
  returns the empty sequence for it while `contains` answers `true`.
  `$k` is an ordinary expression, so `get` **is** the computed-key read: a
  key held in a binding, returned by a call, or read off a token stream
  looks the same as a literal one. A non-scalar `$k` refuses
  (`cxdm.md` §2.6 admissible key scalars) rather than silently missing.
- `put` — a new map: `$m` with `$k` bound to `$v` (replacing an existing
  binding of the same (kind, image) key in place — entry order preserved —
  or appended as the LAST entry when new). Appending a new key costs amortized
  O(1): n puts of new keys that grow a map one entry per step cost O(n), and the
  map put into is unchanged (cx-private#1820 §2; `map-put-gap267-amortized-growth`).
- `keys` — the sequence of keys in runtime (insertion) order, each carrying
  its own kind. The order is part of the map as built, so two maps `=` calls
  equal (key identity, order-free) may answer different `keys`; an
  order-free reading is `[$sort [$map:keys $m]]` (code.md §6.5.1;
  `map-016-033-equal-maps-traverse-their-own-insertion-order`) *(STREAM-1,
  cx-core-code#33)*.
- `values` — the sequence of values in the same order as `keys` (Python
  `d.values()`); a declaration-only entry binds no value and contributes
  none (map-values-001, map-values-002) *(RULED: GAPS-1)*.
- `entries` — the sequence of `(key, value)` pairs in the same order as `keys`
  (Python `d.items()`), so a map walks as pairs:
  `[?for [in ($k, $v) [$map:entries $m]] …]` (a map itself, as a generator
  source, binds its keys — code.md §8); a declaration-only entry contributes
  none, as for `values` (cx-core-code#197; map-core197-entries-walk-as-pairs).
- `size` — the entry count, declarations included (matching `count`).
- `contains` — whether `$k` (under key identity) is bound, declarations
  included. A call costs what a builtin call costs (cx-private#1820 §4).
- `entry` — the single-entry map `{$k: $v}`; refuses invalid key kinds
  exactly as the literal reader does (CXERMAP-BADKEY).
- `merge` — a sequence (or array) of maps folded left-to-right into one map:
  **later bindings win** on key collision (the `put` rule applied per entry;
  first occurrence fixes an entry's position). An empty operand yields `{}`.
  Its cost is that of the entries merged: merging a few entries into a map built
  by `put` / `merge` does not copy it (cx-private#1820 §2).
- `remove` — a new map without `$k`; a miss is the identity (no error), per
  XPath `map:remove`.
- `for-each` — applies `$fn` (a two-parameter function value) to each
  (key, value) pair in runtime order and returns the SEQUENCE of results
  (flattened per cxdm §1.2, as `[?for]/[yield]` flattens).

## §4. Errors

| Condition | Error |
|---|---|
| Non-map first operand (`get`/`put`/…) | `CXER0290` (typed-parameter refusal, the [?def] ascription) |
| Invalid key kind on `put`/`entry` | `CXERMAP-DUPKEY` family / `CXERMAP-BADKEY`, matching the literal reader |
| Non-key `$k` to `get` / `put` / `remove` / `contains` (an element, a map, an atom, `null`; a sequence or array holding one — CKEY-1) | `CXER0100`, "KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)", naming the compound key's offending member |
| Non-function `$fn` to `for-each` | the evaluator's not-callable refusal |

**`get` vs the computed member step.** The core language's `$m.$k`
([`spec/03-approved/core/code.md`](../core/code.md), path access) reads the same entry
with the same key identity but the opposite miss flavor: the step **fails
loud** (`cx-err:CXER0001`, "no member") while `get` answers the absence
channel. Take the step where an absent key is a bug at that line; take `get`
where a default is the point (`[?else [$map:get $m $k] DEFAULT]`). This is
what makes an operator table — a map of the core language's operator values,
`{'+': [+ _ _]}` — readable by a runtime token.

Nothing here takes a capability grant: every function is pure.

## §5. Conformance

`conformance/stdlib/map.cxd` pins the surface: read/construct rows, the
key-kind identity rows (`{1: x}` vs `{'1': x}` through `get`/`contains`/
`remove`), declaration-entry rows, `merge` collision order, and `for-each`
result shape. `[?lib 'cx-stdlib/map']` MUST resolve the module — the
registered-but-sourceless state this spec closes was #925 (`map-001`).
