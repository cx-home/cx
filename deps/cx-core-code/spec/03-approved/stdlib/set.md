# `cx-stdlib/set` — sets, and the fixed-point closure

```cx
[module-meta name=set ring=1 tier=A status=current]
```

**Status:** Current — created under RULED: 1173-b and 1174-b (the owner's
letters (b), `ledger/rulings_2026_09_17_owner_decisions_0345z.md`), 1174-a's
five pinned points (`ledger/rulings_2026_09_17_integrator_decisions.md`), and
SETB-1 / SETM-1 (`ledger/rulings_2026_09_30_integrator_decisions_l126_l140.md`)
for the error band and the one bound refusal. Issues #1173, #1174.

Normative reference for the `cx-stdlib/set` sub-package.

---

## §1. Scope

`cx-stdlib/set` names set semantics where a reader needs them — graph
traversal, dependency and reachability analysis, state machines, search
frontiers — over surface CX already has: construct and read (`of`,
`contains`, `members`), grow and shrink by one (`add`, `remove`), combine (`union`, `intersection`, `difference`,
`subset`), and the fixed-point `closure` (§4). It is pure and takes no
capability. No language change: a set is a map (§2).

## §2. Value model

**A set IS a map whose values are ignored.** Its members are the map's keys,
under the one CXDM key identity — the pair **(kind, image)**, type-strict, no
numeric widening ([`core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md)
§2.6/§5.1): an `int` member `1` and a `string` member `'1'` are two members.
This is a stated property, not a hazard, and it runs both ways:

- every `cx-stdlib/map` verb works on a set (`map:size` is its cardinality,
  `map:keys` its members);
- every `set:*` verb takes any map as the set of its keys, whatever its values.

Each set a `set:*` verb answers binds every member to `true`, so two sets with
the same members are equal (`=`) and canonicalize identically. Member order is
insertion order, the order `map:keys` answers (§2.6); each verb states its
order rule below.

**Members are admissible key scalars, or compound keys of them** (cxdm
§2.6: never `atom`, never `null`). RULED: CKEY-1 (owner Letter 198 = (a),
cx-private#1809 §10): a sequence or an array of key scalars — a pair, a
board cell `[r, c]`, a state `(a, b)`, nested too — is a member, its identity
the key's canonical bytes (cxdm §2.6.1): `[$set:of ((1, 2), (3, 4))]` holds
two members, `(3, 4)` is not `[3, 4]`, and `set:members` hands each pair back
as the value that built it (set-053-a-pair-is-a-member,
set-054-ckey-sequence-members-dedup-read-back). A member that is an element, a
document, a map, an atom or `null` — or a compound key holding one — refuses
`cx-err:CXER0100` exactly as `map:entry` refuses a non-key, the message naming
the set member and the compound key's offending member
(set-055-ckey-compound-member-names-its-bad-member) — a caller that wants a
set of nodes projects a key from each (an id, a position, a canonical hash)
and keeps the node in a map of its own. Canonical-image keying of NODES is
deliberately not done: it would make two structurally different programs
agree on a member by accident of rendering; a compound key's members are key
scalars, whose canonical image IS their identity.

## §3. Public function surface

```
[?def of           scope=public pure [returns map]  ($members::any) …]
[?def contains     scope=public pure [returns bool] ($s::map $member::any) …]
[?def members      scope=public pure [returns any]  ($s::map) …]
[?def add          scope=public pure [returns map]  ($s::map $member::any) …]
[?def remove       scope=public pure [returns map]  ($s::map $member::any) …]
[?def union        scope=public pure [returns map]  ($a::map $b::map) …]
[?def intersection scope=public pure [returns map]  ($a::map $b::map) …]
[?def difference   scope=public pure [returns map]  ($a::map $b::map) …]
[?def subset       scope=public pure [returns bool] ($a::map $b::map) …]
[?def closure      scope=public pure [returns map]  ($seed::map $step::function $opts::map {}) …]
```

- `of` — the set of a sequence's (or an array's) members; a duplicate is
  dropped, and a member's first occurrence fixes its position. Any value that
  is not a sequence, an array or an iterator is ONE member, so `[$set:of 5]`
  is `{5: true}` and an element given alone refuses (§2) rather than being
  taken apart. `[$set:of ()]` is the empty set `{}`. #1173's `one` is `of`
  over one member.
- `contains` — whether `$member` is in `$s` under key identity. A call costs what a builtin
  call costs, whatever the set's size (cx-private#1820 §4; `set-contains-gap269-builtin-call-cost`).
- `members` — the members in insertion order, each carrying its own kind.
- `add` — the set with one more member (Python's `set.add`): a new member
  goes last, a member already present stays where it is; the natural
  `[using]` step of a fold that collects members (GAPS-1; case set-054-add-gaps,
  set-055-add-remove-identity-order-gaps, gap-263).
- `remove` — the set without `$member` (Python's `set.discard`): an absent
  member answers the set unchanged, as `map:remove` of an absent key does.
  Both refuse a member that is not an admissible key scalar exactly as `of`
  does (§2; case set-056-add-refuses-a-non-key-member-gaps).
- `union` — every member of either: `$a`'s members in `$a`'s order, then
  `$b`'s members not in `$a`, in `$b`'s order. Its cost is that of `$b` when `$a`
  is a set `union` built: a fold that adds one member per step with a singleton
  `$b` is linear, not quadratic (cx-private#1820 §2).
- `intersection` — `$a`'s members that are in `$b`, in `$a`'s order.
- `difference` — `$a`'s members that are not in `$b`, in `$a`'s order.
- `subset` — whether every member of `$a` is in `$b` (so `{}` is a subset of
  every set, and every set is a subset of itself).

Every key-set verb is one pass over each operand (O(|a| + |b|)): the
operations #1173 names would be quadratic spelled as a fold of `map:put`.

## §4. The fixed-point closure

```cx
[$set:closure $seed $step]
[$set:closure $seed $step {max-rounds: N, max-size: M}]
```

From a seed set, repeatedly apply `$step` and add what it answers, stopping
when a round adds no member — the closure of `$seed` under `$step`. 1174-a's
five points, as 1174-b and SETM-1 amend the first:

1. **Termination.** A round runs only while the previous round added members
   (for round 1, while the seed has members), and **`max-rounds` bounds the
   rounds**: it is OPTIONAL with a documented default of **10,000**, so the
   common call is `[$set:closure $seed $step]`. `max-rounds N` admits N
   rounds; a frontier still non-empty after N answers the refusal below
   naming `max-rounds` and N — so a caller learns the knob from the refusal.
   **`max-size`** is optional with no default: when given, a set that would
   exceed it (the seed included) answers the same refusal naming `max-size`
   and its value. Each bound is an `int` ≥ 1; any other value, and any option
   key other than those two, refuses `CXER0100`. Nothing can hang.
2. **Return.** The closed set only.
3. **The step's contract** is `[?fn ($frontier $seen)]`: the members the
   previous round added (the seed, for round 1) and the whole set so far,
   both sets. It answers a set of candidates, and the round adds
   `candidates − seen`. A step answering anything but a set refuses
   `CXER0100`; a step answering an err propagates it as itself.
4. **Determinism.** Insertion order: the seed's members in its order, then
   each round's new members in the order the step answered them.
5. **Purity.** `pure`, no capability. A step performing effects is the
   caller's problem under the existing purity rules.

The loop is written in CX in `stdlib/set.cx`, over the key-set natives; a
round's cost is one pass over the step's answer plus the new set it builds.

## §5. Errors

This module's band is **`CXER7100–CXER7109`** (governance.md §9.6; RULED:
SETB-1), a ten-block beside `cx-platform/secrets`' `CXER7000–7099`, taken by
the `cx-stdlib/fp` precedent (`CXER4400–4409`) for a module this thin.

| Condition | Error |
|---|---|
| The closure reached a bound in force before a fixed point — the message names the bound (`max-rounds` or `max-size`) and its value | `CXER7100` `E_SET_BOUND_REACHED` (RULED: SETM-1 — one code for both bounds) |
| A member that is not an admissible key scalar or a compound key of them (element, document, map, atom, `null`, an absent value; a sequence or array holding one — RULED: CKEY-1) | `CXER0100`, as `map:entry` refuses a non-scalar key (RULED: SETB-1); the message names what the member was (an empty sequence, an element, a map, an atom …) and, for `of`, its 1-based position, with the advice for that kind (GAPS-1; set-053) |
| A set operand that is not a map; a step answer that is not a set; a bound that is not an `int` ≥ 1; an unknown closure option | `CXER0100` (the operand refusal `map`'s verbs answer) |

`CXER7101–CXER7109` are reserved.

## §6. Conformance

`conformance/stdlib/set.cxd` pins the surface: every verb's rows and order
rule, the (kind, image) identity (`1` vs `'1'`), `map:*` on a set and
`set:*` on any map, the closure's fixed point (a cyclic graph, the empty seed,
a step that adds nothing), each bound breached — `max-rounds` given, the
10,000 default, and `max-size` — with the refusal's message, an invalid bound,
and the non-scalar member refused by `of` and `contains`.

## §7. Cross-references

- [`map.md`](map.md) — the map verbs a set shares, and `map:entry`'s key
  refusal this module's member refusal is defined by.
- [`core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md)
  §2.6 — map key identity and the admissible key scalars.
- [`core/code.md`](../core/code.md) §8.15 — `[?loop]`, the trampolined loop
  `closure` is written with.
