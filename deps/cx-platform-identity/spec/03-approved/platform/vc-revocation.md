# `cx-platform/vc-revocation` — revoking a verifiable credential

```cx
[module-meta name=vc-revocation ring=2 tier=D status=current
  [standard ref='W3C VC Data Model 2.0' title='Verifiable Credentials']]
```

**Status:** Current (RULED: RS-14, [`ledger/rulings_2026_09_22_repo_split_followups.md`](../../../ledger/rulings_2026_09_22_repo_split_followups.md)). Tier D — trust.

Normative reference for the `cx-platform/vc-revocation` module: the durable half
of credential lifecycle. Issuing, verifying and presenting a credential is
signature arithmetic over CX values and holds offline, which is why
[`vc.md`](../stdlib/vc.md) is Ring 1. A REVOCATION is not: it is a fact that must
outlive the process and be visible to a second party, so it is an append to a
journal and a fold over one — the platform group by the membership test
([`cx_partition.md`](../core/cx_partition.md) §10), and its own module rather
than two verbs inside a Ring-1 one that resolve only when the platform module
happens to be linked.

---

## §1. Scope

Two verbs over a [`journal`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md): record that a credential id is
revoked, and read back the set. Nothing here knows what a credential IS — the
shape, the proof and the verification statuses are [`vc.md`](../stdlib/vc.md)'s,
unchanged.

**The seam between the halves is DATA, not a call.** `[$vc:verify]` and
`[$vc:valid]` take the revoked set through `opts.revoked` (vc.md §5), so the
Ring-1 half is never the thing that asks, and an air-gapped verifier works
exactly as a connected one does. This module is where that set comes from when a
deployment keeps one.

## §2. Surface

Both bodies bottom out in the `vc-revocation-*` native primitives (see
`vcx/platform/stdlib_vc_revocation.v`).

```cx
[?lib 'cx-platform/vc-revocation']

# Append an attributed [revoke vc-id=…] event to a journal. `opts` carries the
# journal attribution {actor, authority}: the revoker must be attributed,
# because the journal forbids an anonymous append.
[?def revoke      scope=public impure [returns element] ($journal::element $vc-id::string $opts::map {})
  [$vc-revocation-revoke $journal $vc-id $opts]]

# Fold the journal's revoke events into [revoked-set [id …]…] — the value a
# verifier reads through opts.revoked.
[?def revoked-set scope=public impure [returns element] ($journal::element)
  [$vc-revocation-revoked-set $journal]]
```

## §3. Revocation (vc.md decision #3)

A VC is offline-verifiable, so revoking a *still-unexpired* VC is the cert-revocation problem. The model:

- **`revoke`** appends a `[revoke vc-id=… at=…]` **event** to a journal — revocation is *data in the log*, not mutable state.
- **`revoked-set`** folds those events into the id set; **`verify`** rejects any VC whose id is in `opts.revoked` (status `revoked`).

**(3a — implemented now): single-runtime, journal-backed.** Correct and complete for one runtime; `verify` enforces against the local fold.

**(3b — documented, forward-compatible): cross-runtime propagation.** Because revocation is a journaled *event*, fleet-wide revocation across the [§9.2](../../_archived/xap_architecture.md) load-balanced workers / federated peers / vessels is **just** letting `revoke` events ride the same federation journal-sync that carries every other event — `verify`'s logic is unchanged; only how `revoked-set` is populated changes. Eventual-consistency, offline-tolerant (a verifier enforces on its last-synced view). This is a [§28.3](../xap/xap.md) **D5 open decision** (revocation propagation across N runtimes; trust-domain honor-list) — the federation sync transport itself is out of scope here (relates to the XSP RFC #31). The day-one event model means adopting (3b) needs **no redesign** of issue/verify.

## §4. Purity & effects

| Function | Purity | Effect |
|---|---|---|
| `revoke` | **impure** | journal write (attributed append) |
| `revoked-set` | **impure** | journal read (a fold over the stream) |

Both effects are the journal's own, gated by the journal's capability model —
this module adds no capability of its own, the `audit` / `flow` posture.

## §5. Errors

A fault reaching the journal is the journal's err, propagated unchanged: it
already names what to fix. An append with no attribution is the journal's
refusal, not a second vocabulary for the same rule. `revoked-set` over a journal
with no revoke events is an empty `[revoked-set]`, not an absence — "nothing has
been revoked" is an answer.

## §6. Cross-references

- [vc.md](../stdlib/vc.md) — the Ring-1 module: credential shape, proof, verification statuses, and `opts.revoked`.
- [journal.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) — the append-only substrate, its attribution rule and its capability model.
- [did-web.md](did-web.md) — the other half RS-14 split out, on the identity side of the same trust stack.
- [xap.md](../xap/xap.md) §28.3 D5 — revocation propagation across N runtimes; the honor-list.

## §7. Integration map — what `vc-revocation` owes each module, and what it refuses

[`composition.md`](composition.md) §2 states no seam for this module; a seam is
added there first. It reaches [`journal`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) and nothing else, and it is
reached by nothing: a verifier is handed the folded set as data
([`vc.md`](../stdlib/vc.md) §5), never wired to this module.
