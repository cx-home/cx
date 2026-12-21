# `cx-platform/xsp-auth` — XSP-AUTH handshake calculus (catalog entry)

```cx
[module-meta name=xsp-auth ring=2 tier=D status=current]
```

**Status:** Current (owner G3 2026-07-18, #519/#116; a module of its own since
RULED: RS-15, `ledger/rulings_2026_09_22_repo_split_followups.md`)

Catalog entry for `stdlib/xsp-auth.cx` over the `xsp_auth_stdlib_builtin`
dispatch family — the SIGMA-style mutual proof-of-control handshake over XSP
frames: `hello` / `challenge` / `prove` / `confirm` / `finish` /
`transcript` / `keys` / `verify`, plus the per-request `proof` /
`proof-verify` and the rotation-continuity `rotate` / `rotate-verify`. The
normative reference is
[`xap/xap_identity_model.md`](xap_identity_model.md) §4 (handshake),
§5.1 (error registry), §6.3 (rotation); frames are
[`xap/xsp.md`](xsp.md). Conformance:
`conformance/xap/xsp-auth.cxd` (24 enforced offline lanes) plus the
live-channel engine tests (`vcx/tests/xap_host_auth_test.v`).

These thirteen verbs were `[$xsp:auth-*]` on the module then called
`cx-platform/xsp` until RS-15.
Their natives are identity's `vcx/platform/stdlib_xsp_auth.v`, so a Ring-1
`cx-stdlib/xsp` carrying them would have been thirteen verbs that resolve only
when the platform module is linked — the `io:watch` misfiling RS-5 corrected,
created anew. The frame codec is Ring 1 and keeps the name `xsp`; the
handshake is this module, and every call site reads `[$xsp-auth:<verb>]` with
the `auth-` prefix shed.

This file exists because the stdlib-catalog-gate reads module-meta blocks
from `registry/modules.cxd` only — the same thin-pointer pattern as
[`xap.md`](xap_module.md) / [`sql.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/sql.md) / [`redis.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/redis.md). Spec
content lives in the normative reference, not here.
