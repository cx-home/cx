# `cx-platform/authz-store` — the journaled trust store

```cx
[module-meta name=authz-store ring=2 tier=D status=current]
```

**Status:** Current (RULED: RS-13, [`ledger/rulings_2026_09_22_repo_split_followups.md`](../../../ledger/rulings_2026_09_22_repo_split_followups.md)). Tier D — trust.

Normative reference for `cx-platform/authz-store`: opening a **journaled**
authority store, and every verb that WRITES to it. The trust model itself — what
a principal, a capability, a delegation, a guardian grant and an assurance tier
ARE, and the decision function over them — is [`authz.md`](../stdlib/authz.md),
Ring 1, and this page states nothing that page states.

`store` is the DURABLE tier's constructor. The IN-MEMORY tier has its own,
`[$authz:open]`, and it is the decision half's (RULED: RS-23,
[`authz.md`](../stdlib/authz.md) §3.1): it binds no journal, replays nothing and
needs no capability, and it takes the basis it decides over as data. A program
that only decides opens with it and never reaches this module.

---

## §1. Why this is a module of its own

`authz` is not Ring 1 whole. Measured on `5bcf2afa9`, its V half reached the
journal at 20 call sites in 14 functions: the store binds a journal handle and
replays it, and every transition — allocate, debit, delegate, revoke, commit,
grant-guardian, expire — records its attributed [§2.6](../stdlib/authz.md) event
before the in-process state moves. An append is an effect that outlives the
process and is seen by a second party, so by the membership test
([`cx_partition.md`](../core/cx_partition.md) §10) that half is not Ring 1, and a
module lives in the ring of its highest verb.

RS-13 cuts along the RS-6 line rather than holding the whole surface above the
rings: the DECISION half — `check` / `authorize` / `resolve-cap` /
`verify-tier`, delegation parsing and attenuation, the predicate library — is
[`cx-stdlib/authz`](../stdlib/authz.md), so the store server authenticates
through a Ring-1 trust primitive, and everything that appends is here.

**The cut in `AuthzStore`** ([`authz.md`](../stdlib/authz.md) §3.1/§5). The
struct is the decision half's: tenant, open-state, the delegations in receive
order, and the registry `id` the `[authz-store id=N]` handle carries. WHICH
JOURNAL a store is bound to is this module's, a side table keyed by that id. So
a Ring-1 program that only decides holds no journal handle at all and cannot
acquire one by reaching through the store value it was given; and the four
authority-basis mutation entry points (#997) stay the only way a store's basis
changes, reached from here.

A consumer that DECIDES and MUTATES imports both modules. The verb names do not
collide, because the halves share none.

## §2. Public function surface

```cx
[?lib 'cx-platform/authz-store']
```

### §2.1. Authority store construction (the trust-state backend)

```
[?def store    scope=public impure [returns element] ($opts::map {}) ...]
[?def close    scope=public impure [returns null]    ($handle::element) ...]
```

`store` opens an **authority store** for one **tenant** (the tenant is a hard
partition, [`authz.md`](../stdlib/authz.md) §4.6). It carries the **`store`**
`caps`-capability requirement to its backend; `close` is **idempotent** and
carries the closeable contract (`[?with-open]`-able, never raises `CXER0108`).
The `opts` table is [`authz.md`](../stdlib/authz.md) §3.1's, unchanged — it is
stated there because it is the handle every decision verb takes.

`opts.journal` selects the tier. **Unbound** is the in-process per-program
registry: no journal, no capability, the decision half's own state.
**Bound** is the durable tier this module exists for — the binding is recorded
here, keyed by the store's registry id, and reopening a store on the same
journal REPLAYS the `authz` stream to rebuild trust state.

### §2.2. Issue + revoke a delegation (the dial)

```
[?def delegate scope=public impure [returns element] ($store::element $delegation::element $opts::map {}) ...]
[?def revoke   scope=public impure [returns element] ($store::element $id $opts::map {}) ...]
```

Semantics — attenuation, the escalation refusal, the cascade, idempotence — are
[`authz.md`](../stdlib/authz.md) §3.2's, unchanged. They are stated there, once,
with the model they belong to; what this page adds is that the verbs are here.

### §2.3. Issue a guardian grant (the conditional pre-issued delegation)

```
[?def grant-guardian scope=public impure [returns element] ($store::element $grant::element $opts::map {}) ...]
```

The two-validator check, the bright-line type constraint on the `[gate …]` and
the falsifiable-by-presence contract are [`authz.md`](../stdlib/authz.md) §3.3
and §4.4's.

### §2.4. Budgets — meter-as-fold + the commit-point debit

```
[?def meters scope=public impure [returns element] ($store::element $opts::map {}) ...]
[?def debit  scope=public impure [returns element] ($store::element $id::string $opts::map {}) ...]
[?def allocate            scope=public impure [effects [write]] [returns element] ($store::element $alloc-id::string $opts::map) ...]
[?def allocation-expire   scope=public impure [effects [write]] [returns element] ($store::element $alloc-id::string $opts::map {}) ...]
```

The meter kinds, the token-bucket replay, the UTC-Z window arithmetic and the
`[deny …]` an exhausted meter yields are [`authz.md`](../stdlib/authz.md) §3.8's.
What is this module's is that all four verbs need the journal-bound tier and
refuse `E_AUTHZ_STORE_FAULT` without it: a meter that resets on restart is not a
budget.

### §2.5. Propose-mode disposition — `approve` / `commit`

```
[?def approve     scope=public impure [returns element] ($store::element $proposal::element $opts::map {}) ...]
[?def commit      scope=public impure [returns element] ($store::element $proposal::element $approval::element $command::function $opts::map {}) ...]
```

The fail-closed disposition chain — address binding, tier verification,
propose-only screening, `[requires …]` re-resolution, version binding,
precondition re-check, the debit under the commit lock, the journaled
transition — is [`authz.md`](../stdlib/authz.md) §3.10's. `resolve-cap` is NOT
here: resolving a `cap:` reference against the live registry only READS the
basis, so it stayed with the decision half.

## §3. The journal-first, fail-closed order

Every verb above appends the [§2.6](../stdlib/authz.md) attributed transition
event to the journal's named `authz` stream BEFORE it mutates in-process state.
An append fault is `CXER4710 E_AUTHZ_STORE_FAULT` **with the mutation not
applied**: live trust state never runs ahead of its log. That order, the replay
contract and the capability model are stated once, in
[`authz.md`](../stdlib/authz.md) §5, on the side of the line that performs them —
this module.

`commit` and the budget verbs additionally need the durable tier by construction:
a commit point with no trust log is refused (`E_AUTHZ_STORE_FAULT`, §3.9 there),
because there is nowhere to record what was committed.

## §4. Error codes

This module answers for one half of one surface and mints no vocabulary of its
own: the band is authz's `CXER4700–CXER4799`
([`authz.md`](../stdlib/authz.md) §8). A journal fault reaching these verbs is
`CXER4710`; a fault the journal raises for itself — an unattributed append, say —
propagates unchanged, because it already names what to fix.

## §5. Cross-references

- [authz.md](../stdlib/authz.md) — the trust model and the decision function; everything this page does not restate.
- [journal.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) — the append-only substrate, its attribution rule and its capability model.
- [store.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) — the backend the `store` capability is carried to.
- [composition.md](composition.md) §2 — the platform seam table.

## §6. Integration map — what `authz-store` owes each module, and what it refuses

[`composition.md`](composition.md) §2 states no seam for this module; a seam is
added there first. It reaches [`journal`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) and is reached by
[`authz`](../stdlib/authz.md)'s consumers when they mutate; it never decides —
a decision over the basis it records is
[`authz.md`](../stdlib/authz.md) §3.4's, and this module refuses to duplicate it.
