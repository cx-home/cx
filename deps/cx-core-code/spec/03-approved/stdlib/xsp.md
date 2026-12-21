# `cx-stdlib/xsp` — XSP frame codec (catalog entry)

```cx
[module-meta name=xsp ring=1 tier=D status=current]
```

**Status:** Current (owner ruling 2026-07-12, #363 item 4(a))

Catalog entry for the `stdlib/xsp.cx` bundle. The normative reference is
[`xap/xsp.md`](https://github.com/cx-home/cx-platform-xsp/blob/main/spec/03-approved/xap/xsp.md) — the XSP frame + session layer v1 and the
profile model (generic since the stream-4 split, #676: the frame carries
negotiated profiles — XAP, STORE — not XAP alone; the frame codec is shipped
and conformance-tested). This file exists because the stdlib-catalog-gate
reads module-meta blocks from `registry/modules.cxd` only — the same
thin-pointer pattern as [`sql.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/sql.md) / [`redis.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/redis.md) (#294).
Spec content lives in the normative reference, not here.

## §1. Integration map — what `xsp` owes each module, and what it refuses

[`composition.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/composition.md) §2 states no seam for this module; a seam is
added there first.
