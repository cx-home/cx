# `cx-fabric` — platform eventing (catalog entry)

```cx
[module-meta name=fabric ring=2 tier=D status=current]
```

**Status:** Catalog entry Current (P0–P3 shipped: embedded + served tiers,
coord migration, adapters — #518/#531, closed); the normative design spec is
[`spec/03-approved/xap/fabric.md`](../xap/fabric.md) (03-approved, graduated
by owner ruling 2026-07-22).

Catalog entry for the `stdlib/fabric.cx` bundle and the
`fabric_stdlib_builtin` dispatch family — its OWN bundled package
(`[?lib 'cx-platform/fabric' as=fabric]`, the cx-xap shape), NOT a `cx-stdlib`
module. One subscribe/emit surface, two planes: **durable**
(`publish`/`subscribe`/`receive`/`ack` — a fabric stream IS a journal
stream; delivery + consumer groups + store-persisted cumulative offsets,
at-least-once; group subscriptions may carry the §9.1 redelivery policy —
`max-deliveries` + `dlq` — dead-lettering a poison head to an ordinary
stream; a durable stream may declare its schema — §9.3's `declare`/`declared`,
each version recorded on the stream, `publish` admitting recorded versions
only and `subscribe`/`observe` taking an `upcast` chain) and **transient**
(`emit`/`read` — latest-wins channels, no
history; plus the §12.1 request-reply call convention —
`respond`/`request`/`serve`). Patterns are `bus.md` §2.2 reused verbatim.
Band CXER4920–4949. No capability of its own — persistence authority is the
underlying journal/store's. Conformance: `conformance/platform/fabric.cxd`
(36 enforced offline lanes over a mem:// journal).

This file exists because the stdlib-catalog-gate reads module-meta blocks
from `registry/modules.cxd` only — the same thin-pointer pattern as
[`xap_module.md`](../xap/xap_module.md) / [`xsp-auth.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/xap/xsp-auth.md) / [`sql.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/sql.md). Spec
content lives in the normative reference, not here.

## §1. Integration map — what `fabric` owes each module, and what it refuses

This section RESTATES the rows of [`composition.md`](composition.md) §2 that
name `fabric`, and `composition.md` §2 is normative for every relation below.

| Module | Owes | Refuses | Carrier | Rows |
|---|---|---|---|---|
| [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) | `flow` → `fabric`: intent bindings as one of the five binding kinds that START a run; `:peer` steps reaching non-CX systems through its adapters; its dead-letter precedent | invent a second delivery or durability story, and never carry the trigger INSIDE the document | XSP XAP (the deployment's fabric URL) | S-3 |
| [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) | `sync` → `fabric`: the dead-letter stream a refused record lands on | build a second dead-letter queue | XSP XAP (the deployment's fabric URL) | S-19 |
| [`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) | `fabric` → `journal`: the durable plane IS the journal point served | invent anything below itself — fabric is the delivery layer | XSP STORE (`fabric.service.cx`'s mount) | S-23 |
| [`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) | `fabric` → `store`: consumer groups and cumulative offsets are store-persisted | invent anything below itself — fabric is the delivery layer | XSP STORE (`fabric.service.cx`'s mount) | S-23 |
