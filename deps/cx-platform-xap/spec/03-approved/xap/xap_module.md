# `cx-xap` — XAP experience layer (catalog entry)

```cx
[module-meta name=xap ring=2 tier=D status=current]
```

**Status:** Current (owner ruling 2026-07-12, #363 item 3(a))

Catalog entry for the `stdlib/xap.cx` bundle and the `xap_stdlib_builtin`
dispatch family. The normative reference is
[`xap/xap.md`](../xap/xap.md) — the XAP paradigm and orchestrator:
component/surface/view-tree constructors, intent registration + the committed
cascade, journal-folded state, the resolver hook, content-negotiated render,
the dial/RACI delegation wrappers, `[$xap:serve]`, and `[$xap:init]`. The
design is frozen there; the empirical resolver-accuracy gate (§20/§26) remains
open and is unaffected by this catalog linkage.

This file exists because the stdlib-catalog-gate reads module-meta blocks
from `registry/modules.cxd` only — the same thin-pointer pattern as
[`sql.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/sql.md) / [`redis.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/redis.md) (#294). Spec content lives in the
normative reference, not here.
