# `cx-platform` — bundled platform modules (the platform group)

**Status:** Current — created under RULED: 1427-a/1427-b (`ledger/rulings_2026_09_12_ring_legible_tree_1427.md`, OL-14/OL-15).

Normative reference for the `cx-platform/*` namespace addressable via `[?lib]`. Each module's function-level surface is the subject of its own spec in this directory.

---

## §1. Scope

`cx-platform` is **the platform group** half of the bundled library: the modules that **serve**, or that reach a store or a protocol. A module lives in the ring or group of its highest verb (`core/cx_partition.md` §10), which is what this directory states without a reader opening a file — Ring 1 is [`../stdlib/README.md`](../stdlib/README.md), and a Ring-1 module never imports one of these.

Its modules are addressable via the `cx-platform/` prefix:

```cx
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/http']
```

Loading semantics are defined by [`spec/core/code.md`](../core/code.md) §12.1.

**The ring or group is the module's, not the verb's.** A platform-group module may keep a pure Ring-1 half in `vcx/code` for profile composition; the half is DECLARED in the module's `registry/modules.cxd` row and is not a second surface. The split trigger is the first Ring-1 CONSUMER of such a half — which is how `cx-stdlib/http-client` became a Ring-1 module of its own (1427-e) while `cx-platform/http` kept the name and the serve verbs.

## §2. Bundling rule

`cx-platform`'s bytes are part of the CX binary, exactly as `cx-stdlib`'s are. The lockfile records one `bundled:` row per namespace a program actually imports (RULED: 1427-h):

```cx
[module name="cx-platform" resolved="bundled:0.18.0"]
```

`<version>` matches the CX binary's version. No separate fetch, no integrity hash, no version pin beyond the `bundled:` tag — see [`spec/core/lockfile.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/lockfile.md). A program that imports only Ring-1 modules gets no `cx-platform` row, and a program that imports both gets both.

**Platform version follows the CX binary (ruled; superseded by RS-3, RS-7, RS-10 — see `rulings_2026_09_21_repo_split_1589.md`)** — true of the seven V products; the five CX products are packages pinned by hash (RS-3, RS-7). The D11 sentence moves to RS-10's deferral of per-daemon executables.

## §3. Module index

The eighteen platform-group modules, in informative groups (`connector` and `sync` are `status=new` — specced by #1430 and #1434, not yet implemented, and their registry rows say so with `status=planned`). A group is a reading aid; the RING is the declaration, and it is stated once, in `registry/modules.cxd`, and mirrored in each spec's `[module-meta … ring=2 …]` header.

### Transport & serving

The wire: an L4 socket surface, the L7 server above it, the two mail protocols that own both halves of their wire, and the connector kit every outbound integration runs on (specced, implementation pending — #1430).

| Module | Purpose | Spec |
|---|---|---|
| `net` | L4 networking — TCP/UDP/Unix/TLS/DTLS dial, listen, accept-iter, stream + datagram I/O | [net.md](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/net.md) |
| `http` | L7 HTTP/1.1 client + server + SSE/streaming, atop `net` | [http.md](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) |
| `smtp` | ESMTP submission client and receive server core — one wire grammar for both halves, the state machine a pure fold over octets | [smtp.md](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) |
| `imap` | IMAP4rev2 client and mailbox server core — one token grammar for both halves, a UID-only client surface, the server a pure fold over octets | [imap.md](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) |
| `connector` | The connector kit — one engine every connector feature runs on: the `[gateway]`/`[paginate]` vocabulary, the walk with its one stop rule, `Retry-After`-aware classification, per-tenant budgets, the machine-token cadence, declarative signing, bounded schema discovery, and OpenAPI → feature-package ingestion. **`status=new`** — specced, not yet implemented (#1430), so it is not in the frozen count | [connector.md](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) |

### Coordination & trust

The event-sourced coordination and trust primitives a deployment composes: ordered dispatch, the hash-chained log under it, the decision function over it, and the identity, session, workflow and audit surfaces that rest on all four.

| Module | Purpose | Spec |
|---|---|---|
| `journal` | Append-only, hash-chained, per-aggregate-stream event log + fold→state + replay/verify/snapshot | [journal.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) |
| `authz-store` | The journaled trust store — opening one over a journal and every verb that appends: issue / revoke a delegation, mint a guardian grant, allocate / debit a budget meter, approve and commit a proposal (RULED: RS-13; deciding on that basis is Ring 1) | [authz-store.md](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/authz-store.md) |
| `session` | `(principal, tenant)` sessions — attach (JWT bearer **or** DID proof-of-control), token verify, mirrored-attach | [session.md](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/session.md) |
| `xsp-auth` | The XSP-AUTH mutual proof-of-control handshake calculus over XSP frames — `hello`/`challenge`/`prove`/`confirm`/`finish`, the key schedule, the per-request possession proof and the rotation-continuity proof; every verb pure, all randomness injected (RULED: RS-15) | [../xap/xsp-auth.md](https://github.com/cx-home/cx-platform-xsp/blob/main/spec/03-approved/xap/xsp-auth.md) |
| `did-web` | Resolving a `did:web` — the one DID verb that dials: a net-gated HTTPS GET of the `did.json`, validated against the DID that was asked for (RULED: RS-14; the rest of `did` is Ring 1) | [did-web.md](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/did-web.md) |
| `vc-revocation` | Revoking a verifiable credential — the attributed journal append and the fold back into the revoked set a verifier is handed (RULED: RS-14; issue / verify / present are Ring 1) | [vc-revocation.md](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/vc-revocation.md) |
| `sso` | The enterprise-SSO **deployment surface** — mountable handler verbs in the `code.md` §10.3.3 request→response shapes: the OIDC login/callback pair over the pending-request table, SP-initiated SAML with the ACS, metadata and Single Logout, the machine routes (client credentials, device flow), the three OIDC logout channels, the SCIM route set behind a constant-time bearer guard, and the operator verbs; multi-tenant, rotation, identity linking and audit are first-class | [sso.md](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) |
| `flow` | General workflow on the saga substrate — flows as content-addressed documents (nine words), a pure runner law, code / principal / agent / peer steps, `map` fan-out, migration, fleet readouts; no engine process | [flow.md](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) |
| `audit` | The audit sink — the one durable, attributed, append-only, queryable record of what the platform did, who asked, under whose authority and what was decided; a closed-core `[audit]` record with a module-owned detail element on the reserved `cx:audit` journal stream, with retention, tamper-evidence and export all the journal's | [audit.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) |
| `secrets` | The minimal keystore — a credential is a handle `handle:<provider>/<path>`, reached through one internal resolve seam that answers a `secret`-typed value for one operation, every resolution an `authz check` on `secrets:resolve <handle>` and an audit record that never carries the value; providers are deployment rows (`kind=sealed`, `kind=env`), each later custody rung another provider row (RULED: SEC-1; its own repository, cx-home/cx-platform-secrets) | [secrets.md](https://github.com/cx-home/cx-platform-secrets/blob/main/spec/03-approved/platform/secrets.md) |
| `live` | Live modes over the one planar comprehension — `changes-since` / `observe` / `materialize` (∂ sets, head-set cursors, maintained folds) | [live.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/live.md) |

### Storage

The content-addressed object store, the engines it dispatches to (`store/redis.md`, `store/sql.md`, and the two design texts under `store/`), and the incremental-sync contract that fills it from an outside source without re-reading it (specced, implementation pending — #1434).

| Module | Purpose | Spec |
|---|---|---|
| `store` | Content-addressed object store with URL-dispatched backends | [store.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) |
| `sync` | Incremental sync — the per-source, resumable cursor/watermark contract, the three capture modes (polling-diff, provider-delta, log), content-address dedup, the append-before-commit crash window and the overlap arithmetic that keeps out-of-order arrivals. **`status=new`** — specced, not yet implemented (#1434), so it is not in the frozen count | [sync.md](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) |
### §3.1. What is NOT here

Two bundled packages are in the platform group and are imported under `cx-platform/` like every module above — their namespaces of their own, `cx-fabric` and `cx-xap`, are retired and refuse (RULED: RS-4) — but they are addressed as whole packages and are not rows above:

| Package | Import | Spec |
|---|---|---|
| `cx-fabric` | `[?lib 'cx-platform/fabric']` | [fabric.md](fabric.md) |
| `cx-xap` | `[?lib 'cx-platform/xap' as=xap]` | [../xap/xap_module.md](../xap/xap_module.md) |

The catalog entries for the external engines the store dispatches to (`redis`, `sql`) and the two approved design texts behind it (`distributed_store`, `erasure_compliance`) live under [`store/`](https://github.com/cx-home/cx-platform-store/tree/main/spec/03-approved/platform/store) — they are not `[?lib]` surfaces and carry `kind=` in their headers to say so.

### §3.2. Frozen-surface discipline

Adding a module here requires the same gating discipline as a Ring-1 addition, and the DECISION states its ring and its directory before any spec or code is written (OL-15). `make placement-gate` refuses a tree where a module's declared ring, spec directory, corpus directory, code directory and namespace disagree.

The modules in this directory were `cx-stdlib/*` until #1427; the record of each one's addition — dates, issues and decision ids — is kept with the rest of the growth history in [`../stdlib/README.md`](../stdlib/README.md) §3.2, which is where it was written.

## §4. Loading semantics

Bundled platform modules participate in the same two-pass module load as any other `[?lib]` target ([`spec/core/code.md`](../core/code.md) §12.5), with the same three special cases as `cx-stdlib`: no HTTPS fetch, no SRI verification, no transitive lockfile gate.

## §5. Cross-references

- [`../stdlib/README.md`](../stdlib/README.md) — the Ring-1 half of the bundled library.
- [`spec/core/cx_partition.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/03-approved/core/cx_partition.md) §10 — the membership test that decides a module's ring.
- [`spec/core/code.md`](../core/code.md) §12 — module system surface; `[?lib]`, packages, sub-paths, manifest gating.
- [`spec/core/lockfile.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/lockfile.md) — `cx.lock` shape and the `bundled:` `resolved=` form, one row per bundled namespace used.
- [`registry/modules.cxd`](../../../registry/modules.cxd) — the one place a surface's ring is declared.
