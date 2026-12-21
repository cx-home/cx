# `cx-platform/session` — `(principal, tenant)` sessions

```cx
[module-meta name=session ring=2 tier=D status=current
  [standard ref='OIDC' title='Identity']
  [standard ref='JWT' title='Tokens']
  [standard ref='JWKS' title='Key discovery']
  [standard ref='RFC 6265' title='Cookies']
  [standard ref='TLS' title='Transport']]
```

**Status:** Current

Normative reference (on graduation) for the `cx-platform/session` sub-package: the
session layer of the XAP web stack — it sits **above** the L7 `cx-platform/http`
engine ([`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md), in review) and **above** the
`crypto` JWT/JWKS verify surface ([`crypto.md`](../stdlib/crypto.md) §3.10 — the former
`stdlib_crypto_jwt_amendment.md`, since folded into `crypto.md`),
and **below** `authz` ([`authz.md`](../stdlib/authz.md), the PEP)
and `xap` ([`xap_module.md`](../xap/xap_module.md), the orchestrator):

```
net (L4) → http (L7) → [?http-service] routing
  → session  (attach: verify token → (principal, tenant) bound over TLS)   THIS SPEC
    → authz  (PEP reads the session's actor-principal)                     authz.md
      → xap  (orchestrates the §2 cascade)                                 xap.md
```

## §0. Consistency with the in-review amendments (normative dependency)

Authored to be consistent with the same amendments `http` and `authz` align to. On
their approval the cited semantics are load-bearing here. If any is rejected or
changed at G3, the marked clauses are revisited.

| Amendment | What session relies on |
|---|---|
| [`crypto.md`](../stdlib/crypto.md) §3.10 — **`crypto` JWT / JWKS verify** (the former `stdlib_crypto_jwt_amendment.md`, since folded into `crypto.md`) | the **sole** token-verification primitive. `attach` delegates *all* cryptography — signature verification against the IdP JWKS, `exp`/`nbf`/`iat`/`aud`/`iss` validation — to `[$crypto:jwt-verify …]`; session **adds no crypto of its own** (§2.2). **This holds for the cookie adapter too** (§2.8): a cookie session is *established* by the same verified token — the cookie carries an **opaque session id**, never the raw token, and `jwt-verify` still runs at attach. The IdP is **integrated, not built**: session never issues, signs, or refreshes an IdP token; it consumes a *verified claim-set* and maps it to a principal (§2.3). This is the load-bearing identity decision ([`xap_module.md`](../xap/xap_module.md) §22.1). |
| [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) — **the transport that carries attach** | attach is driven by a server-form `[request]` yielded by `[$http:serve]`/`accept-iter` (§3.2); the bearer token is read from its `Authorization` header, the session cookie from its `Cookie` header, and the response cookie written via `Set-Cookie` (`http` §3.4 `header`/response). session **never opens a socket** — it reads an already-parsed request and inherits `http`/`net`'s TLS posture (§2.4 TLS guarantee). |
| `code.md` §9.1.2 — **four-channel model** | a **missing / unattached** session rides the **absence channel** (empty node-set), *not* `null` and *not* a fault — `[$session:of …]` on an unknown handle yields the empty node-set (§2.5). A **rejected attach** (bad/expired/wrong-audience token) is a **failure** on the `[err]` channel (§2.6). An **established session** is a present `[session]` **value** that flows. No-conflation guard. |
| SAP §2 — **`[?try]`/`[catch]` retirement** | attach faults are handled with `[?match]` / `[?else]` / `[?fallback]` only; this spec never uses `[?try]`. Canonical call form is `[$session:attach …]` (`[head …]`), never an infix. |
| SAP §5 — **closeable contract + cancellation** | a `[session]` satisfies the `[?with-open]` closeable contract; `detach` is its `on-close`. Cancellation surfaces the core `CXER0260`, not a session code (§4.5). |
| `spec-authoring-guide.md` §3 / SAP §0.2 — **orthogonality guard** | the §7 Applicability Matrix + `UNIFORM` gate are mandatory. |

session does **not** re-specify JWT/JWKS verification (that is the crypto
amendment), HTTP/TLS transport (that is `http`/`net`), authorization decisions
(that is `authz`'s PEP, §6), or the event log (that is `journal`). It composes
them.

---

## §1. Scope

`cx-platform/session` provides the **server-held session** for a XAP app-role
runtime ([`xap_module.md`](../xap/xap_module.md) §14.1): a small, durable association between a
**verified external identity** and a **tenant-scoped principal**, established by
`attach`, looked up by `of`, torn down by `detach`, and capable of carrying
**multiple concurrent clients** (mirrored attach — the tmux model, [`xap_module.md`](../xap/xap_module.md)
§16) while **surviving the death of any individual client**.

**Layering (decision — XAP thin-module model).** session is a *thin stdlib
module*, **not** a framework and **not** a piece of `http`. It is the seam between
authentication (external IdP → verified token, done by `crypto`) and authorization
(the `authz` PEP, which reads the session's actor-principal, §6). The architecture
is: **`http` (transport) + `crypto` (token verify) → `session` (this spec) →
`authz` (PEP) → `xap` (orchestrator)**.

| Surface | Home | Role |
|---|---|---|
| **`cx-platform/session` module** (this spec) | `[?lib 'cx-platform/session']` | establishes & resolves the `(principal, tenant)` session; the attach paths (Bearer §2.2, cookie §2.8, `attach-did` / `attach-xsp` §2.10, `attach-guest` §2.11) + **CSRF** defense (§2.9); the mirrored-attach lifecycle + attach selectors (§2.10) |
| `[$crypto:jwt-verify …]` | [`crypto.md`](../stdlib/crypto.md) §3.10 | verifies the token; emits a claim-set |
| `[$authz:check …]` | [`authz.md`](../stdlib/authz.md) | reads the session's principal/tenant; decides intents |

**One session model, several attach paths (amended at the identity-model G3,
2026-07-18 — the original v1 decision said "two attach transports"; amended
again 2026-08-20, GA-1/#857 — the anonymous floor gains its transport).** A
`(principal, tenant)` session is established by one of three verifications —
a **verified IdP token** (§2.2), a **verified DID proof** (`attach-did`,
[`did.md`](../stdlib/did.md) §7), or a **completed XSP-AUTH handshake** (`attach-xsp`,
[identity model](../xap/xap_identity_model.md) §4) — **or, where the
deployment's attach policy admits it, by no verification at all** at the
deployment's **anonymous floor** (`attach-guest`, §2.11 — the identity
model's §4.7 principal, on the plain-HTTP/cookie transport). The *transport*
that carries the proof-of-session on subsequent requests is client-shaped:

- **Bearer** (§2.2) — for **agents, channels, and service clients** that hold a token
  and send it in `Authorization: Bearer …` on every request. No ambient credential, so
  **no CSRF surface** (§2.9).
- **Cookie session** (§2.8) — for **browser human clients** (the
  HUMAN principal of [`xap_module.md`](../xap/xap_module.md) §16 attaches via a browser). On attach, session
  issues an **`HttpOnly; Secure; SameSite` cookie carrying an opaque server-issued
  session id** (never the raw token); subsequent requests resolve via the cookie.
  Because the cookie is an **ambient credential the browser attaches automatically**,
  this transport **requires CSRF protection** (§2.9) on state-changing intents.
- **XSP channel** (§2.10) — for **DID-proven peers on a live XSP stream**: the
  session binds to the handshake-proven channel, and subsequent requests carry
  **per-request proofs** derived from the handshake keys ([identity model](../xap/xap_identity_model.md)
  §4.8). No ambient credential; no CSRF surface.
- **Guest** (§2.11) — for **browser visitors before login**, at the deployment's
  **anonymous floor** ([identity model](../xap/xap_identity_model.md) §4.7). Rides
  the **same cookie adapter** as the cookie transport above (same posture, same
  CSRF requirement — the guest's only credential is the ambient cookie), and the
  session id **remints on the login transition** (§2.11). Refused entirely where
  the policy admits no floor — the production default (`CXER4812`).

All paths converge on the **same** `[session]` model (§2.1) and the **same**
`(principal, tenant)` binding — they are doors into one session, and a human's
browser (cookie), their agent (Bearer), and a DID-proven peer (XSP) can
mirror-attach to it (§2.7, §2.10).

Out of scope (and where it lives instead):

| Concern | Owner |
|---|---|
| Token signature / `exp`/`nbf`/`aud`/`iss` verification, and the JWKS **fetch** | `crypto` JWT/JWKS surface ([`crypto.md`](../stdlib/crypto.md) §3.10) |
| Key **rotation** — deciding when a key set is stale and re-reading it | `cx-stdlib/oidc` ([`oidc.md`](../stdlib/oidc.md) §5.1, RULED: 1405-a §3): the impure verbs re-fetch **once** on an unknown `kid` and hand the refreshed set back to the caller that persists it. No module caches a key set |
| **Identity issuance** — login UI, password/credential storage, token *minting*, refresh, logout-at-IdP | the **external IdP** (OIDC/SAML) — XAP integrates, never builds it ([`xap_module.md`](../xap/xap_module.md) §22.1) |
| TCP/TLS sockets, the HTTP request/response transport | `cx-platform/net` / `cx-platform/http` |
| Authorization decisions (capabilities, delegations, guardian grants, the PEP) | `cx-stdlib/authz` ([`authz.md`](../stdlib/authz.md)) — session only *carries* the principal it checks (§6) |
| The append-only event log + audit chain | `cx-platform/journal` ([`xap_module.md`](../xap/xap_module.md) §25.1) — session emits attach/detach **as** events into it (§4.4) but does not own the log |
| The raw `Set-Cookie`/`Cookie` **header wire format** (attribute serialization, parsing, `__Host-` prefix rules) | `cx-stdlib/http-client` — the message CODEC half (`http` §3.4, RULED: 1427-e); session *composes* it (writes/reads named cookies, §2.8); it does not re-implement cookie header (de)serialization |
| Step-up / re-authentication (`acr`/`amr` elevation for high-risk intents) | **noted future revision** (§13) — v1 rotates the session id on a privilege change (§2.8.4) but does not orchestrate an IdP step-up flow |
| The per-tenant process topology / worker supervision | the control-plane / gateway ([`xap_module.md`](../xap/xap_module.md) §14.1, §22.7) — session names the tenant a request routes to (§2.3), it does not spawn workers |
| Cross-channel session continuity (email/chat/voice channels as clients) | the channel adapters ([`xap_module.md`](../xap/xap_module.md) §16) — they attach as clients (§3.3); session treats every client uniformly |

`cx-platform/session` is **Tier-B runtime — necessarily impure**: `attach` reaches
the network (through `crypto`'s JWKS fetch and inherits its `net` need), and all
session lookups/mutations touch shared server-held state. It introduces **no new
capability** — it requires the **`net`** capability transitively via the JWKS fetch
(§5) and nothing more. Pure claim-mapping and the read-only accessors
(`principal`/`tenant`/`clients`/`valid`) are **pure** and capability-free.

## §2. Conceptual model

### §2.1. The `[session]` handle, ownership, and lifecycle

One impure handle kind wraps the server-held session state:

```cx
[session id="s-7b3f…" state="attached"            # the session — server-held; id doubles as the opaque cookie value (§2.8)
  on-close="session/detach"
  [principal id="dana" [tenant acme]]             # the bound (principal, tenant) — IMMUTABLE for the session's life (§2.3)
  [established-at "2026-06-06T18:04:11Z"]
  [clients                                        # ZERO-or-more attached clients (mirrored attach, §2.7)
    [client id="c-web-1"   channel=http via=cookie attached-at="…" last-seen="…"]   # browser, cookie transport (§2.8) → CSRF-guarded (§2.9)
    [client id="c-agent-1" channel=cx   via=bearer attached-at="…" last-seen="…"]]  # agent, Bearer transport (§2.2) → CSRF-exempt
  [csrf-token "…opaque server-held secret…"]]     # per-session synchronizer CSRF token (§2.9); present once any cookie client attaches
```

The per-client **`via`** marker records the attach transport (`bearer` §2.2 / `cookie`
§2.8 / `did`/`xsp` §2.10 / `guest` §2.11) — it is what keys the CSRF exemption
(N-SESSION-7; `guest` classifies as cookie-shaped and is never exempt), never a
client-supplied flag.
The `[csrf-token …]` is server-held session state (§2.9); it is **not** the same as the
opaque session id (the cookie value) and is never `HttpOnly` (the front-end must read it
to echo it back).

Ownership model (the load-bearing concurrency contract):

- A **`[session]` is server-held and concurrency-safe**: multiple workers MAY read
  it (`of`, `principal`, `tenant`, `clients`, `valid`) and MAY attach/detach
  *clients* to it simultaneously; the handle wraps state under internal
  synchronization. The session is **not** single-owner — that is the whole point of
  mirrored attach (§2.7).
- The **`(principal, tenant)` binding is immutable** for the session's life: it is
  fixed at the first `attach` and **never re-bound** — a later attach with a token
  resolving to a *different* `(principal, tenant)` is **rejected**, not a re-bind
  (`CXER4805`, §2.7). Re-keying the subject means a *new* session.
- **`state`** ∈ `"attached" | "detached" | "expired"`:
  - `"attached"` — ≥ 0 clients *may* be present and the binding is live within the
    token's validity window. **A session with zero clients is still `"attached"`**
    (it survives client death, §2.7) until it `detach`es or `expire`s.
  - `"detached"` — torn down by `detach` (the whole session, §3.2); terminal.
  - `"expired"` — the token validity window lapsed (§2.6); terminal. An op on an
    expired/detached session → `cx-err:CXER4804 E_SESSION_INVALID`.
- A `[session]` carries the **closeable contract** (`on-close="session/detach"`,
  [`code.md`](../core/code.md) §8.10.7): it is `[?with-open]`-able and never raises
  `CXER0108`; close = full `detach` (§3.2). `detach` is **idempotent**.
- **There is no ambient "current session."** A session is always reached
  explicitly by handle or by `of` over a request/connection (§3.3) — never an
  implicit global. (This keeps the per-tenant process model honest: the resolver
  cannot accidentally read another tenant's session, §10.6.)

### §2.2. `attach` verifies a token; it does not mint one (IdP integrated, not built)

A principal is established from a **verified IdP token** — a **JWT** via
[`crypto.md`](../stdlib/crypto.md) §3.10, or a **SAML assertion** via
[`saml.md`](../stdlib/saml.md) §4 (RULED: 1360-b). `attach` takes a bearer token (a
signed JWT from the external IdP) and a **verification config** (the IdP's
issuer + audience + JWKS source), and produces a session **iff the token
verifies**. The hard rule:

> **N-SESSION-1 (token verification is delegated; identity is never issued here).**
> `attach` performs **no cryptography itself**. It calls
> `[$crypto:jwt-verify $token $verify-cfg]` (the JWT/JWKS amendment) and acts only
> on the *result*: a verified claim-set, or a verification fault. session **never**
> mints, signs, refreshes, or stores a credential — the IdP owns identity issuance
> ([`xap_module.md`](../xap/xap_module.md) §22.1). session owns only the *mapping* of a verified subject
> to a tenant-scoped principal (§2.3) and the *lifecycle* of the resulting session.

So the trust chain is: **IdP signs → `crypto` verifies → `session` maps & binds →
`authz` authorizes**. session is exactly the third link and nothing more.

*(Scope note, identity-model G3: this section is the IdP-token path. The DID
paths establish the same session by **proof of control** instead of a token —
`attach-did` verifies a one-shot DID proof ([`did.md`](../stdlib/did.md) §7) and
`attach-xsp` consumes a completed XSP-AUTH handshake ([identity
model](../xap/xap_identity_model.md) §4.9) — with the identical mapping and
lifecycle from §2.3 on. `attach-saml` is the IdP-token path again, for an
enterprise IdP whose token is a signed **assertion** rather than a JWT: it
runs `saml:verify → assertion → validate → claims` ([`saml.md`](../stdlib/saml.md) §4)
and joins the same mapping at §2.3. `attach-oidc` (RULED: 1394-a rider 2) is
the same path once more, for an OpenID Connect relying party that holds an
authorization **code** rather than a token: it runs
[`oidc:complete`](../stdlib/oidc.md) **in-path** — which redeems the code and validates
the returned ID token in full — then `oidc:claims`, and joins the same
mapping at §2.3. N-SESSION-1 holds unchanged on every
path: session performs no cryptography of its own; it acts only on a
verification result. It is also **why** there is no `attach-claims`: a verb
that took a claim set it had not verified would be the one entry point a
fabricated one walks through, so the OIDC redemption lives here rather than
in the caller that mounts the callback route.)*

A token that fails verification (bad signature, expired, wrong `aud`/`iss`,
malformed) surfaces as a **failure** (`CXER4801`, §2.6), carrying the underlying
`crypto` fault as a child for diagnostics — never a partially-established session.

### §2.3. Subject → tenant-scoped principal mapping; tenant is a hard partition

A verified claim-set names an **external subject** (e.g. the OIDC `sub` + `iss`).
session maps it to a **tenant-scoped principal** via a caller-supplied
**claim-mapping** (part of the attach config, §3.1):

- **tenant resolution** — which tenant this subject belongs to, derived from a
  claim (e.g. a `tid`/`org` claim, or the `iss`) per the mapping. The resolved
  tenant is **load-bearing**: it selects the per-tenant worker the request routes
  to ([`xap_module.md`](../xap/xap_module.md) §14.1) and roots every state slice ([`xap_module.md`](../xap/xap_module.md)
  §22.6).
- **principal resolution** — the stable tenant-scoped principal id for the subject
  (e.g. `sub` namespaced under the tenant).

> **N-SESSION-2 (tenant is a hard partition; binding is exact).** A session is
> bound to **exactly one** `(principal, tenant)` pair. There is no cross-tenant
> session and no multi-tenant session: the tenant is fixed at attach and the slice
> namespace is tenant-rooted, so a session **structurally cannot** read or act
> across tenants ([`xap_module.md`](../xap/xap_module.md) §22.6). A claim-set that resolves to **no
> tenant**, or to a tenant the runtime does not host, → `cx-err:CXER4802
> E_SESSION_TENANT_UNRESOLVED`. A claim-set that resolves to **no principal**
> (subject present, mapping yields nothing) → `cx-err:CXER4803
> E_SESSION_PRINCIPAL_UNRESOLVED`.

The mapping is **pure data + a pure transform** ([$session:map-claims …], §3.4):
the same claim-set always maps to the same `(principal, tenant)` — so the mapping
is independently testable without a live IdP.

### §2.4. The session is bound over TLS (a transport guarantee, inherited)

> **N-SESSION-3 (TLS-bound attach).** A session **MUST** be established over a TLS
> transport. session does not implement TLS — it **requires** that the carrying
> `[$http:serve]` listener bound a `tls://` URL ([`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md)
> §3.5) (or that the control-plane gateway terminated TLS upstream and attests it).
> `attach` over a non-TLS request → `cx-err:CXER4806 E_SESSION_INSECURE_TRANSPORT`
> (off only under an explicit dev-mode opt, `allow-insecure=true`, §3.1 — never the
> default). The bearer token is a credential; carrying it in clear is a
> bright-line refusal.

This is the [`xap_module.md`](../xap/xap_module.md) §22.1 "*a session bound to (principal, tenant) over
TLS*" guarantee, realized as an attach-time precondition on the inherited transport
posture. session adds no TLS code — it **refuses** to attach when the inherited
posture is insecure.

### §2.5. Absence vs present — the empty session is not `null` (SAP §1)

`of` resolves the session for a request/connection. When **no session is
established** for it, `of` returns the **absence channel (empty node-set)**, which
flows inertly — **not** `null` and **not** a fault. An unattached request is a
*normal, expected* state (the principal has not authenticated yet), distinct from a
*broken* one. So:

```cx
[?match [$session:of $req]
  [case []   [$http:respond $ex [response status=401]]]   # absence → not yet authenticated
  [case $s   [authorized-work session=$s]]]               # present → a [session] value
```

There is **no `principal-or-null` accessor**: the principal is reached through a
present session, and the absence of a session is the absence of a principal,
carried structurally by the empty node-set (no conflation).

### §2.6. A verification/expiry failure is a fault; an unauthenticated request is not

The two "no session" outcomes are distinct channels (SAP §1):

- **No session yet** (the request carried no token, or `of` finds none) → **absence**
  (§2.5). This is `[$session:of …]` returning empty; it is **not** an error. The
  caller decides the response (typically 401).
- **A token was presented but is invalid** → **fault** on the `[err]` channel:
  - signature / `exp` / `nbf` / `aud` / `iss` / malformed-token → `cx-err:CXER4801
    E_SESSION_TOKEN_REJECTED`, carrying the verbatim `crypto` JWT fault as a child;
  - no resolvable tenant → `CXER4802`; no resolvable principal → `CXER4803` (§2.3);
  - insecure transport → `CXER4806` (§2.4).

An **established session whose token validity window later lapses** transitions to
`state="expired"` (§2.1); a subsequent op on it → `cx-err:CXER4804
E_SESSION_INVALID`. Expiry is evaluated against the verified claim `exp` at attach
and re-checked lazily on each `of`/accessor (no background sweeper is required;
§4.3).

**Valid-time note (stream 8, bitemporal.md L115).** The token's `nbf`/`exp`
claims are a **valid-time window** — a per-module instance of the reserved
half-open vocabulary ([`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) §2.9): `nbf` from-inclusive,
`exp` to-exclusive, evaluated against a decision instant. The JWT spellings are
the IdP's and keep their shipped names; the concept is the same.

### §2.7. Mirrored attach — many clients, one session, survives client death (the tmux model)

This is the [`xap_module.md`](../xap/xap_module.md) §16 contract, realized here:

- **A session is established once** (the first `attach` mints the `[session]` and
  binds `(principal, tenant)`). Subsequent `attach`es for the **same** subject
  **add a client** to the existing session rather than minting a new one — *iff* the
  re-presented token resolves to the **same** `(principal, tenant)` (else
  `CXER4805`, §2.1). This is **mirrored attach**: a human's browser and their agent
  attach to **one** session and see the **same** surface ([`xap_module.md`](../xap/xap_module.md) §21
  over-the-shoulder collaboration). attach returns the (possibly pre-existing)
  `[session]` plus the new `[client]` id (§3.2).
- **Client identity is separate from session identity.** Each attached client gets
  a `[client id=… channel=… …]` entry (§2.1). `detach-client` removes one client;
  `detach` tears down the whole session (§3.2). The client id is minted from the
  **same ≥128-bit CSPRNG the session id is** (§2.8, RULED: 1395-a) — never a
  per-process counter: two workers sharing one session store cannot share a
  counter (they would both mint the same id for different clients and collide on
  the index), and `by-client` is an admin read keyed by that id, so a guessable
  one is a weakness the in-process design merely never exposed. `by-client`'s
  **meaning** is unchanged.
- **The session survives the death of any client.** A client's transport dropping
  (connection close, missed heartbeat) removes *that client* from `clients` but
  **does not** detach the session — `state` stays `"attached"` with the remaining
  (possibly zero) clients. A returning client **re-attaches to the same live
  session** (presenting a token that resolves to the same `(principal, tenant)`).
  This is the tmux invariant: the server owns the state; clients are ephemeral
  views onto it.

> **N-SESSION-4 (session ⊥ client lifetime).** Session lifetime is governed by the
> token validity window + explicit `detach`, **never** by client liveness. Zero
> attached clients is a valid `"attached"` state. Reaping a dead session is a
> *separate* concern from reaping a dead client (§4.3).

The **`session-lost`** incapacity predicate of [`xap_module.md`](../xap/xap_module.md) §22.8 reads
*this* model: "session dropped / no heartbeat" is evaluated over the session's
client set + last-seen marks, and is falsifiable-by-presence (a client re-attaching
makes it immediately false). session exposes the read-model (`clients`, last-seen)
the predicate folds over; the predicate itself lives in `authz`'s library, not here.

### §2.8. The cookie-session adapter — opaque session id for browser human clients (NEW)

Bearer attach (§2.2) suits clients that hold and send a token. A **browser** does not:
the HUMAN principal of [`xap_module.md`](../xap/xap_module.md) §16 authenticates once and the browser must
carry the proof-of-session on every subsequent request **without** JavaScript holding a
token (an XSS-exfiltratable design). The cookie adapter is the v1 mechanism for this
client shape; it **complements** Bearer, it does not replace it (§1, two transports).

> **N-SESSION-5 (the cookie carries an opaque session id, never the token).** On a
> cookie-mode `attach`, after the **same** `[$crypto:jwt-verify]`-backed verification
> and `(principal, tenant)` binding as Bearer (§2.2 — the cookie adapter adds **no** new
> identity path), session mints an **opaque, high-entropy session id** (≥128 bits CSPRNG,
> server-side; it is the `[session] id`) and writes it to the response as a
> **`Set-Cookie`**. The **raw IdP token is NEVER placed in a cookie** — the cookie is a
> *reference* to server-held session state (§2.1), not a self-contained credential.
> Compromising the cookie yields a session-id handle (revocable by `detach`/expiry,
> §2.8.4), not a replayable signed token. The server-side state is the
> tenant-rooted session store (§3.1 `store`, §9); the cookie is just its key.
> The **client id** (§2.7) comes from the **same generator** (RULED: 1395-a) — a
> per-process counter cannot be shared by two workers that share one store, and
> `by-client` is a lookup keyed by it.

**Cookie default flags (and why).** The issued cookie carries, by default:

| Attribute | Default | Why (security rationale) |
|---|---|---|
| `HttpOnly` | **on** | the session id is unreadable from JavaScript — an XSS bug cannot exfiltrate it. Non-negotiable for a session credential; turning it off is **refused** (`CXER4811`, §2.8.3). |
| `Secure` | **on** | the cookie is only ever sent over TLS — consistent with the TLS-bound attach (§2.4, N-SESSION-3). A cookie attach attempted over a non-TLS request → `CXER4806` (same bright-line as Bearer); issuing a `Secure` cookie in a non-TLS context → `CXER4810` (§2.8.3). |
| `SameSite` | **`Lax`** | the browser withholds the cookie on **cross-site state-changing** (POST/PUT/DELETE) navigations — the first-line CSRF mitigation — while still sending it on top-level GET navigations (so a user following a link into the app stays logged in). `Strict` is available (a config opt) and recommended for pure-API/no-inbound-link deployments, but `Lax` is the default because it preserves normal link-in UX; `None` requires `Secure` and is refused unless an explicit cross-site embedding opt is set (`CXER4811`). **`SameSite` is defense-in-depth, not the whole defense** — the synchronizer CSRF token (§2.9) is still required, because `Lax` still permits same-site forgery and older browsers under-enforce `SameSite`. |
| `Path` | `/` | scope to the app root (config-overridable). |
| `Max-Age` | the verified token's remaining `exp` window | the cookie's browser-side lifetime tracks the session validity window (§2.6) so a stale cookie does not outlive its session; server-side expiry (§2.6) is authoritative regardless. |
| name | `__Host-cxsid` | the `__Host-` prefix (requires `Secure`, `Path=/`, no `Domain`) hardens against subdomain cookie-injection — the attack double-submit CSRF is vulnerable to (§2.9). Config-overridable for deployments that cannot meet the prefix's constraints, which then fall back to a plain `cxsid` name. |

The wire (de)serialization of these attributes is `http`'s (§1 out-of-scope row); session
*chooses* the attributes and hands `http` a named cookie to write.

#### §2.8.1. Cookie attach — `attach-cookie`
`attach-cookie $req $cfg` runs the **identical** verify → map → bind → mirror-attach
pipeline as `attach` (§2.2/§2.7) — same token source (a one-time bearer/credential on
the auth route, or the IdP redirect's code-exchange result the integration supplies),
same `[$crypto:jwt-verify]`, same `(principal,tenant)`, same `CXER4801`–`CXER4806`
faults — and then **additionally**: (a) mints the opaque session id (N-SESSION-5),
(b) returns the `[session]` paired with the `Set-Cookie` directive to write (the session
cookie **and** a readable CSRF cookie/token, §2.9), via `set-cookie` (§3.5). The
attaching client is recorded with `channel=http` (a browser client, §2.1).

#### §2.8.2. Cookie resolve — `from-cookie`
`from-cookie $req` reads the session-id cookie from the request's `Cookie` header,
looks up the live `[session]` by that id (the `by-id` path, §3.3), and returns it — or
the **absence channel (empty)** when the cookie is missing, unknown, or names an
expired/detached session (§2.5; an unauthenticated browser request is *normal*, not a
fault — exactly the §2.6 split). It is the cookie-transport analogue of `of` (§3.3) and
is what the request pipeline calls for a browser client. Like `of`, it never re-binds and
performs no effect beyond an internal `touch`.

#### §2.8.3. Insecure-cookie refusals (bright lines)
Mirroring the TLS bright line (§2.4), the cookie adapter **refuses** to issue an
unsafe cookie:

- issuing the session cookie over a **non-TLS** request (so `Secure` could not be
  honored end-to-end) → `cx-err:CXER4810 E_SESSION_COOKIE_INSECURE_CONTEXT` (unless the
  same `allow-insecure=true` dev opt, §3.1, which also relaxes §2.4);
- a config that would drop `HttpOnly`, or set `SameSite=None` without the explicit
  cross-site embedding opt → `cx-err:CXER4811 E_SESSION_COOKIE_UNSAFE_FLAGS` (the adapter
  will not mint a session credential a script can read or a foreign site can ambiently
  send).

#### §2.8.4. Cookie lifecycle — rotation, expiry, secure invalidation
- **Rotation on privilege change (session fixation defense).** Whenever the session's
  effective authority changes — re-authentication, an `acr`/`amr` elevation, or any
  privilege-level transition the integration signals via `rotate` (§3.5) — session mints
  a **new** opaque session id, writes the new `Set-Cookie`, and invalidates the old id
  server-side. The `(principal, tenant)` binding is **unchanged** (it is immutable,
  §2.3/N-SESSION-2) — only the *cookie credential* rotates. This defeats session
  **fixation** (an attacker who planted a pre-auth cookie value cannot ride it post-auth)
  and is the standard rotate-on-elevation hygiene. Rotation also re-issues the CSRF token
  (§2.9). A rotation on a non-cookie (Bearer-only) session is a no-op.
- **Expiry.** The cookie's `Max-Age` tracks the token `exp` window (table above), but the
  **server-side** session expiry (§2.6) is authoritative: a request bearing a cookie for
  an `expired`/`detached` session resolves to **absence** via `from-cookie` (§2.8.2) — the
  client is treated as unauthenticated, and the pipeline issues a clearing `Set-Cookie`
  (below). Lazy expiry (§4.3) applies unchanged.
- **Secure invalidation on detach.** `detach` (§3.2) tears down server-held state
  **and** emits a **clearing `Set-Cookie`** (empty value, `Max-Age=0`, same name/`Path`/
  `Secure`/`HttpOnly`) so the browser drops the cookie immediately; the server-side id is
  invalidated regardless of whether the client honors the clear (server state is
  authoritative — a stolen cookie cannot outlive `detach`). `clear-cookie` (§3.5) is the
  standalone form. As with all detach, true IdP logout is the IdP's concern (§1).

### §2.9. CSRF protection — synchronizer token bound to the session (NEW)

A cookie is an **ambient credential**: the browser attaches it to *every* request to the
origin, including requests a malicious third-party page forges (a cross-site form POST,
an image GET). That is the cross-site request forgery (CSRF) problem, and it exists
**only** for cookie-ambient credentials. Bearer clients (§2.2) send their token
explicitly per request — a foreign page cannot read or set another origin's
`Authorization` header — so **Bearer attach is structurally CSRF-exempt** (N-SESSION-7).
CSRF defense is therefore scoped to the cookie transport.

> **N-SESSION-6 (CSRF: the synchronizer-token pattern, bound to the session).** session
> uses the **synchronizer-token** pattern (a server-issued, per-session secret stored in
> the session state, §2.1), **not** stateless double-submit-cookie. On a cookie `attach`
> (§2.8.1) session mints a high-entropy CSRF token, **stores it in the server-held
> session**, and exposes it to the trusted front-end (a non-`HttpOnly` companion cookie
> and/or a `[$session:csrf-token]` read for embedding in a page/meta tag, §3.5). Every
> **state-changing intent** from a **cookie-authenticated** client MUST carry that token
> (in an `X-CSRF-Token` header or a form field); `csrf-verify` (§3.5) **constant-time**
> compares the submitted value against the session-stored one. A missing token →
> `cx-err:CXER4808 E_SESSION_CSRF_MISSING`; a present-but-wrong one → `cx-err:CXER4809
> E_SESSION_CSRF_MISMATCH`. Read-only/safe intents (the GET/HEAD/OPTIONS equivalents) do
> not require it.

**Why synchronizer-token, not double-submit (justification).** Double-submit stores the
CSRF secret only in a second cookie and trusts that a forger cannot *read* it to echo it
back. That assumption breaks under (a) **subdomain cookie injection** (a compromised or
attacker-controlled sibling subdomain can *write* a cookie onto the parent domain,
letting the attacker fix both halves of the double-submit), and (b) any cookie-tossing /
prefix-confusion variant. The synchronizer token avoids both because the authoritative
copy lives in **server-held session state** the attacker cannot write — and session
**already holds** that state (§2.1), so the pattern costs nothing extra here and is
strictly stronger. (The `__Host-` cookie prefix, §2.8, further hardens against the
injection vector, but the server-stored token is the actual guarantee.) The CSRF token
is bound to the **session**, so it is naturally tenant-scoped and dies with the session.

> **N-SESSION-7 (Bearer is CSRF-exempt; the exemption is by credential shape, not a
> bypass).** `csrf-verify` (§3.5) is a **no-op pass** for a session attached via Bearer
> (§2.2): the absence of an ambient cookie credential means there is nothing for a
> cross-site page to ride. The exemption is keyed on **how the session authenticated**
> (Bearer vs cookie, recorded on the `[session]`), never on a client-supplied flag — a
> cookie-authenticated request cannot opt out of CSRF by claiming to be Bearer. A
> request presenting **both** a session cookie and a Bearer token is treated as
> **cookie-authenticated** for CSRF purposes (the ambient credential is present), the
> safe default.

**Lifecycle.** The CSRF token is issued with the session, **rotated together with the
session id** on a privilege change (§2.8.4 — a rotated session gets a fresh CSRF token),
and invalidated on `detach`/expiry (it lives in the session state, so it dies with it).
It is **not** retained across sessions.

### §2.10. DID attach paths, attach selectors & session multiplicity (identity-model G3; closes #24)

The [identity model](../xap/xap_identity_model.md) is normative for this
surface; this section catalogs it as part of session's public contract.

**DID attach paths.** `attach-did` establishes a session from a verified
one-shot DID proof ([`did.md`](../stdlib/did.md) §7); `attach-xsp` establishes (or
selects, below) a session from a completed XSP-AUTH handshake, binding the
proven DID as the principal (identity model §4.9). Both paths reuse the §2.3
mapping, the §2.4–§2.7 lifecycle, and the §6 authz hand-off unchanged.

**Attach selectors (the #24 multiplicity surface).** An attach names which
session it binds to (identity model §4.9–§4.11):

| Selector | Meaning |
|---|---|
| `mirror` *(default)* | join the principal's existing session as another client (§2.7) |
| `new [name=…]?` | mint an **independent session** for the same `(principal, tenant)` — its own client set, composition, context, and **authority basis** (N-IDENT-4); `name` is unique per `(principal, tenant)` |
| `id` | bind to an explicit session id |
| `name` | bind to a previously named session |

A selector that would **rebind an established session to a different
principal is refused** (`CXER4805` semantics — a fault, never a silent
rebind). `list` enumerates a principal's live sessions; `by-name` resolves a
named one.

**VC presentation.** `present-vc` compiles a verified credential's
delegations into **this session's** authority basis (identity model §5) —
subject-bound, tenant-guarded, clamped by every envelope, consumed by the
unchanged `authz` PEP as ordinary delegation records. Session stores no
credential; it stores the compiled records' provenance.

### §2.11. Guest attach — the anonymous floor (GA-1; closes #857)

Every transport above requires a proof. The [identity
model](../xap/xap_identity_model.md) §4.7 already names the principal you get
when you prove **nothing**: the deployment's **anonymous floor** — and any
public web surface has state before it has a login (a basket, a saved search,
a partially-filled form). That state belongs to a *session* (authority
compiles per session, N-IDENT-4), so the floor gets a session-establishing
act on the plain-HTTP transport:

```
[?def attach-guest scope=public impure [returns element] ($req::element $cfg::map) ...]
```

`$cfg` carries the floor principal (`anonymous-floor`) and the `tenant`
(§3.1). **The presence of `anonymous-floor` in the cfg IS the deployment's
policy admission** — mirroring `attach-xsp`'s existing cfg key and §4.7's
"the attach policy either refuses or maps the channel to the floor".
`attach-guest` mints the **same `[session]` value** (§2.1) through the **same
cookie adapter** (§2.8: same `HttpOnly; Secure; SameSite` posture and
`CXER4810`/`CXER4811` refusals, same opaque id, same per-session CSRF
synchronizer §2.9, same `attached | detached | expired` states), registered
in the session registry so `of`/`from-cookie`/`by-id` resolve it like any
other. The minted `[session]` carries `guest="true"` and its client records
`via=guest`; for the ambient-credential classification (CSRF gating
N-SESSION-7, `rotate`) **`guest` is cookie-shaped** — a guest session is
never CSRF-exempt.

> **N-SESSION-8 (the guest floor — three normative properties, from identity
> model §4.7).**
> 1. **Remint on privilege transition.** An anonymous session that logs in
>    does **not** keep its pre-login id: a proven attach
>    (`attach`/`attach-cookie`) over a request whose cookie names a live
>    guest session **invalidates the guest session server-side** and
>    establishes the proven session under a **freshly minted id** (the
>    §2.8.4 fixation machinery applied at the anonymous→proven seam).
>    Fail-closed ordering: the guest session is retired only **after** the
>    new proof verifies — a failed login leaves the guest session (and the
>    pre-login state it anchors) intact.
> 2. **The floor is a real `(principal, tenant)` and the PEP gates it like
>    any other** — there is no anonymous *commit* by default; the floor
>    principal's grants define the entire anonymous attack surface (identity
>    model §10 item 12: keep them observe-only).
> 3. **Refusal is the common case.** Where the deployment's policy admits no
>    anonymous floor — the production default per §4.7 — `attach-guest`
>    refuses **cleanly** with the typed `cx-err:CXER4812
>    E_SESSION_ANONYMOUS_REFUSED`, naming the policy (the session-band
>    analogue of `CXER-XSP-AUTH-ANONYMOUS-REFUSED`).

**Per-visitor independence.** Guest sessions never mirror: N visitors share
the one floor `(principal, tenant)` but **never one session**. A guest attach
always mints an independent session and never becomes the floor subject's
default (mirror) session — the §2.7 mirrored-attach model applies to *proven*
subjects, where the subject *is* the client's identity.

**Idempotence and no-downgrade (GA-1a).** `attach-guest` over a request whose
cookie names a live guest session for the same `(floor, tenant)` returns that
session (resolve, not a second mint — the visitor's state survives a
re-attach). Over a live **proven** session cookie it refuses (`CXER4805`
semantics — the binding is immutable and never downgrades to anonymous).

A surface that mints its own visitor cookie beside this transport is in
violation of the one-session-model rule (#787 P0-76) — `attach-guest` exists
precisely so no parallel visitor-cookie model is ever needed.

### §2.12. The identity-link table — three identifiers, one principal (RULED: 1394-b)

A person reaches a deployment through an OIDC provider on Monday, a SAML
federation on Tuesday, and appears in the directory as a SCIM resource the
whole time. Nothing in any of those three protocols says they are the same
person. **The link table is the thing that says so**, and it is the only
thing that does.

It lives in `cfg.store`, beside the sessions, because a second store is a
second thing to configure and a second thing to lose. It is partitioned by
`cfg.tenant` exactly as the session keys are (N-SESSION-2), and the
partition is **structural**: the tenant is part of every key, so a read
that names none cannot form a key at all and is refused (`CXER4802`)
rather than answered out of some default partition.

| Kind | The identifier | Never |
|---|---|---|
| `oidc` | the `(iss, sub)` pair — both, because `sub` is unique **per issuer** | `email`, `preferred_username`, `upn` |
| `saml` | the **persistent** `NameID` with its `Format` | a `transient` `NameID` (it changes per login *by definition*), `emailAddress` |
| `scim` | `externalId` — the directory's own id for the resource | `userName` (mutable) |

Four refusals, all `CXER4815`, and together they are the link-table-takeover
defense:

1. **A value already bound to a principal may not be re-bound** to a second
   one. Whoever could re-point an existing row would inherit every grant the
   principal behind it holds; that is the whole attack, and it is refused
   with no opt.
2. **A principal holds at most one link of each kind**, unless the tenant
   sets `multi-link` (the two-identity-providers-of-one-protocol case). A
   second one silently accepted is how one person becomes two — or two
   people become one.
3. **Matching by email address is refused, everywhere, with no opt-in.**
   "Same address, therefore same person" is the merge this table exists to
   refuse: an address is re-assignable by whoever runs the directory and
   merely *asserted* by the identity provider. `upn`, `preferred-username`
   and `username` are the same value under other names and are refused with
   it.
4. **An unknown kind is refused rather than stored.** A misspelled kind
   written anyway is a row no read will ever find, and a deployment would
   meet it as "the link I made does nothing".

Writing the **same** row again is idempotent — a SCIM sync re-reading one
directory page, or an operator clicking twice, is not a takeover, and
refusing it would make every re-sync an incident.

**A login never writes a row. It reads one.** Writes come from a
provisioning act, an operator act, or a just-in-time login — all three of
which are themselves recorded. An identifier no row names is the **absence
channel** (§2.5), and what that absence *means* is the deployment's
provisioning policy, not this module's: under SCIM-only provisioning
[`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §3.9 refuses the login with its own `CXER6012`; under
just-in-time it provisions and then calls `link`. `unlink` is the operator
act, and it removes the row without touching the principal, so everything
provisioned against it survives to be re-linked.

### §2.13. Lifetimes — idle, absolute, and the earliest-of rule (RULED: 1394-b)

A session's **effective expiry** is the **earliest** of the bounds that are
actually stated:

| Bound | Anchor | Default |
|---|---|---|
| the credential's own `exp` | the verified claim-set, plus the `leeway` in force at attach | — |
| `created + absolute-ttl` | the attach instant | `12h` |
| `seen + idle-ttl` | the last **request** on the session | `30m` |

A bound with **no input** contributes nothing rather than expiring
everything: a token with no `exp` claim, a deployment that pinned no clock,
a ttl explicitly set to `0`. The rule is a minimum over the bounds that
exist, which is what lets a deployment turn one off by naming `0` without
turning the session into a credential with no expiry by accident.

The two anchors are different on purpose. `absolute-ttl` is the bound
**activity cannot extend** — a login that never has to be made again is a
credential with no expiry, whatever the IdP thinks. `idle-ttl` is the one
activity *does* extend, and only through the **request** paths (`of`,
`from-cookie`, `touch`). The administrative reads (`by-id`, `by-client`,
`list`) deliberately do **not** move it: an operator listing a person's
sessions must not keep them alive by looking at them.

A lapsed session is **released on the read**, not left for the sweep. A read
that answered absence while the document stayed takeable would be exactly
the fail-quiet shape the store seam was filed about, and `reap` (§4.3)
judges by the same rule, so a session the sweep leaves is one a read would
still answer.

### §2.14. The concurrent-sessions bound (RULED: 1394-b)

`max-sessions-per-principal` (default `10`) bounds the live sessions one
`(principal, tenant)` holds. An attach past the bound **retires the oldest
and records it** — it does **not** refuse the login. Refusing locks a person
out of a deployment by having tabs open, which operators then work around by
raising the bound to a number that means nothing, and the bound stops
bounding anything.

The retired session keeps its **document** with `state="retired"`, the
reason and the instant, so the operator view reads a record rather than a
hole where a session used to be. It resolves to **absence** from that moment
(every read requires `attached`), and `reap` deletes it when its own window
lapses. The session the attach just established is never the one retired.

### §2.15. Service identities are principals (RULED: 1292-a, 1394-b)

An agent or a CLI is not a machine **mode**: it is a principal with a
session, minted from the machine credential it holds — the access token an
OAuth client-credentials grant answered
([`oidc.md`](../stdlib/oidc.md) §3.2 `client-credentials`), or any other JWT the
identity provider issued it.

**N-SESSION-1 is unchanged.** `attach-service` runs the same
`[$crypto:jwt-verify]` every other attach runs, and there is still no verb
that attaches a claim set it did not verify. §2.4's TLS bright line reaches
it unchanged too (`CXER4806`): a machine client has no browser, which is
exactly why it is tempting to treat its transport as somebody else's
problem, and a bearer token read off a plaintext socket is a bearer token
everyone on the path holds.

What the path adds is the principal **shape**. The binding is
`service:<id>` or `agent:<id>` (`cfg.service-kind`), so "what did this agent
do last Tuesday" is a fold over one actor rather than a grep, and an
authorization rule can name the whole class. The id is the registered
**client** id: `cfg.service-id`, else the verified token's `azp` /
`client_id` / `sub`, in that order — and when the identity-link table
(§2.12) holds a `scim` row for it, the **directory's** principal wins, which
is how a machine credential and a directory object become one principal and
how SCIM deprovisions an agent the same way it deprovisions a person. The
principal is **fixed here** rather than mapped out of the claims, so a
machine token whose `sub` happens to spell a person's id can never bind to
that person's session.

The client is recorded `via=service`: no cookie, no CSRF synchronizer, and
CSRF-exempt by credential shape exactly as a `Bearer` client is (§2.9) — a
machine client has no browser and must not be handed one.

### §2.16. Fixation — a new session id at every attach (RULED: 1394-b)

No identifier survives a login. A freshly minted session has a fresh
id by construction; a **mirror** attach (§2.7) lands on a session that
existed *before* this login, and answering its id would hand the caller a
cookie value some client already held — which is precisely the session
fixation attack: plant an id, wait for the victim to log in on it.

So the cookie mirror case **rotates**: a new opaque id and a fresh CSRF
synchronizer, the same `(principal, tenant)` and the same clients. The
consequence is deliberate and is not configurable down — the other cookie
clients of that session hold an id that no longer resolves, and log in
again.

## §3. Public function surface

Signature notation matches [`cx-stdlib/io`](../stdlib/io.md) and
[`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md). `::map` is an options/claim record;
`::element` is a `[session]` handle, a `[request]`, or a claim-set value; an optional
read that may be absent is typed `[returns element]` and yields the **absence
channel** (empty) when nothing is present (§2.5). The defaulted trailing
`$opts::map {}` is a **defaulted positional parameter** (`grammar.ebnf [153b]` — a
bare space-separated VALUE after the type, exactly as `http` §3.1), so the caller
MAY omit it.

### §3.1. Attach config (the verify + mapping record)

`attach` takes a config `::map` (built once per IdP integration, reused per
request) with these keys:

| Key | Default | Meaning |
|---|---|---|
| `issuer` | — (required) | expected IdP `iss`; passed to `[$crypto:jwt-verify]` |
| `audience` | — (required) | expected `aud`; passed to `[$crypto:jwt-verify]` |
| `jwks` | — (required) | the JWKS source the crypto amendment fetches keys from (a URL, or a literal key-set); reaches the network via `net` (§5) |
| `tenant-claim` | `"tid"` | claim naming the tenant (§2.3); a `[?def]` mapping fn MAY override (`tenant-map`) |
| `principal-claim` | `"sub"` | claim naming the subject → principal id (§2.3) |
| `tenant-map` | identity | optional pure `[?def]` `claim-set → tenant-id` (overrides `tenant-claim`) |
| `principal-map` | identity | optional pure `[?def]` `claim-set → principal-id` (overrides `principal-claim`) |
| `leeway` | `60s` | clock-skew leeway forwarded to whichever verifier the attach path uses — `[$crypto:jwt-verify]` for `exp`/`nbf`, or `saml:validate` for `Conditions`/`SubjectConfirmationData` (supplied into `cfg.saml` when that map names none; an explicit `saml.leeway`, `0` included, wins) |
| `allow-insecure` | `false` | dev-only: permit attach over a non-TLS transport (§2.4) **and** issue a cookie in a non-TLS context (§2.8.3); **never true in app-role** |
| `cookie-name` | `"__Host-cxsid"` | the session cookie name (§2.8); falls back to `"cxsid"` if the `__Host-` constraints are not met |
| `cookie-same-site` | `"Lax"` | `"Lax"` \| `"Strict"` \| `"None"`; `"None"` requires the cross-site embedding opt or `CXER4811` (§2.8/§2.8.3) |
| `cookie-path` | `"/"` | the session cookie `Path` (§2.8) |
| `csrf-cookie-name` | `"cx-csrf"` | the **non-`HttpOnly`** companion cookie carrying the CSRF token for the front-end to echo (§2.9) |
| `csrf-header` | `"X-CSRF-Token"` | the request header `csrf-verify` reads the submitted token from (§2.9) |
| `allow-cross-site-cookie` | `false` | explicit opt permitting `SameSite=None` (third-party embedding); otherwise `SameSite=None` → `CXER4811` (§2.8.3) |
| `anonymous-floor` | — (unset) | **`attach-guest` only** (§2.11): the deployment's anonymous-floor principal id (identity model §4.7); its **presence is the policy admission** — unset means the policy refuses guests (`CXER4812`). Same key `attach-xsp` reads for an anonymous peer (§2.10) |
| `tenant` | — (required for `attach-guest`/`attach-did`) | the tenant the proofless/DID session binds to — the floor is a real `(principal, tenant)` (§2.11); missing → `CXER4802` |
| `store` | `mem://` | **where the sessions live** (§9, RULED: 1395-a): a [`store`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) URL string, **or** an open `[store]` handle (the url-OR-handle widening of RULED 1271-b1 — one meaning, named two ways). `mem://` is per-process and reset at the start of every program, so a restart or a second replica drops every login; `file://` and `cx-store://` survive both, and a cookie minted by one worker resolves at the other. **Capabilities are the store's** ([`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) §15): `mem://` is capability-free, a `file://` store needs `read` **and** `write` (`--allow-read --allow-write`), a remote one needs `net`. A denial surfaces as the core `cx-err:CXER0271` from store's own effect point, **verbatim** — never remapped into a `CXER48xx` and never swallowed into "no session". The **same** key names the store the pending table lives in. |
| `pending-ttl` | `10m` | how long a `pending-put` row stays takeable (§3.2; RULED: 1394-a): the authorization-code lifetime [OAuth 2.1] §4.1.2 bounds at 10 minutes. Checked against `now` on the **take**, the same clock attach reads. |
| `replay` | **`true`** | the replay table (§2.12, §3.2.1; RULED: 1405-a) is **on by default**. `false` is admitted **only** with a `store` that is not the per-process `mem://` default — a table that is empty at every start is not a replay defense, so opting out of one while running on it is refused with `CXER4816`. A deployment that opts out says so in its configuration, in the open |
| `leeway` (replay) | the top-level `leeway` | the same clock-skew value bounds how long a replay row is kept: a row is live until the credential's own `exp` plus the leeway in force, and `reap` drops it after |
| `idle-ttl` | `30m` | §2.13: no request on the session inside the window retires it. `0` is a deliberate "no idle bound", not an absent key |
| `absolute-ttl` | `12h` | §2.13: the session ends at `created + absolute-ttl` however active it is. `0` is a deliberate "no absolute bound" |
| `max-sessions-per-principal` | `10` | §2.14: the bound on the live sessions one `(principal, tenant)` holds. An attach past the bound **retires the oldest** and records it; it does not refuse the login. `0` is "no bound" |
| `tenant` (link table) | — (**required** for `link` / `linked-principal` / `unlink`) | the identity-link table (§2.12) is partitioned by tenant exactly as the session keys are, and a read that names no tenant cannot form a key at all → `CXER4802` |
| `multi-link` | `false` | §2.12: the explicit admission that this tenant runs **two identity providers of one protocol**, so a principal may hold more than one link of a kind. Without it a second is `CXER4815` |
| `service-kind` | `"service"` | **`attach-service` only** (§2.15): `"service"` or `"agent"`, the two principal shapes a machine identity binds as (`service:<id>` / `agent:<id>`). Anything else is `CXER4803` — a principal shape invented per deployment is one an authorization rule cannot name |
| `service-id` | — (unset) | **`attach-service` only** (§2.15): the registered client id to bind. Unset, the verified token's `azp` / `client_id` / `sub` are read in that order; none of them → `CXER4803` |
| `saml` | — (unset) | **`attach-saml` only** (§2.2, RULED: 1360-b): the map handed to the `saml` verbs. session does not interpret its semantics (RULED: 1360-b) — but it **requires** the keys a login cannot be honest without, supplies its own `leeway` default into it when the map names none (RULED: 1398-a), and always sets `strict: true` in it (RULED: 1397-a). Its keys, and which are required: |
| ⤷ `saml.now` | — (**required**) | the instant the whole pipeline is checked against; `validate` reads no clock of its own ([`saml.md`](../stdlib/saml.md) §4.5). Missing → `CXER4813` |
| ⤷ `saml.issuer` | — (**required**) | the IdP entity id the signed `Assertion` `Issuer` must equal. Missing → `CXER4813` |
| ⤷ `saml.audience` | — (**required**) | this SP's entity id, matched against `AudienceRestriction/Audience`. Missing → `CXER4813` |
| ⤷ `saml.recipient` | — (**required**) | this SP's ACS URL, matched against the signed `SubjectConfirmationData/@Recipient`. Every deployment knows its own ACS URL. Missing → `CXER4813` |
| ⤷ `saml.in-response-to` | — (**required**, unless `idp-initiated`) | the id of the `AuthnRequest` this document answers, matched against the signed `SubjectConfirmationData/@InResponseTo`. Missing **and** no `idp-initiated: true` → `CXER4813` |
| ⤷ `saml.idp-initiated` | `false` | the deployment declaring that no `AuthnRequest` was sent, which is the only honest alternative to `in-response-to`. It must be set **explicitly**, because the default has to be the shape that binds the response to a request this SP made; under `strict` a document that answers a request anyway is refused (`CXER5407`, [`saml.md`](../stdlib/saml.md) §4.5) |
| ⤷ `saml.destination` | — (unset) | the ACS URL the `Response` `Destination` must equal. **Not required**, because `Destination` exists only on the `Response` and most IdPs sign the **Assertion only** — and for the same reason, supplying it against a document whose `Response` is unsigned is **refused** (`CXER5408`, [`saml.md`](../stdlib/saml.md) §4.4) rather than silently ignored: sign the `Response`, or drop the key knowingly |
| ⤷ `saml.leeway` | the top-level `leeway`, else `60s` | clock skew for the assertion's windows. An explicit value here — `0` included — wins over the top-level one; the default fills an **absent** key and never overrides a deployment's choice (RULED: 1398-a) |
| ⤷ `saml.attrs` | — (unset) | the IdP attribute → claim projection `saml:claims` applies ([`saml.md`](../stdlib/saml.md) §4.6) |
| ⤷ `saml.strict` | **always `true`** | set by this path and **not overridable** (§2.2, RULED: 1397-a). A value written here is discarded |

### §3.2. Lifecycle — attach / detach (impure)

```
[?def attach        scope=public impure [returns element] ($req::element $cfg::map) ...]
[?def attach-token  scope=public impure [returns element] ($token::string $cfg::map $client::map {}) ...]
[?def attach-cookie scope=public impure [returns element] ($req::element $cfg::map) ...]
[?def attach-guest  scope=public impure [returns element] ($req::element $cfg::map) ...]
[?def attach-saml   scope=public impure [returns element] ($xml::string $keys::[sequence element] $cfg::map $client::map {}) ...]
[?def attach-oidc   scope=public impure [returns element] ($config::element $request::element $callback::map $client-auth::element $now::datetime $cfg::map $client::map {}) ...]
[?def attach-service scope=public impure [returns element] ($token::string $cfg::map $client::map {}) ...]
[?def detach        scope=public impure [returns null]    ($session::element $cfg::map {}) ...]
[?def detach-client scope=public impure [returns element] ($session::element $client-id::string $cfg::map {}) ...]
[?def touch         scope=public impure [returns element] ($session::element $client-id::string $cfg::map {}) ...]
[?def reap          scope=public impure [returns int]     ($cfg::map $now::datetime) ...]
[?def pending-put   scope=public impure [returns string]  ($req::element $cfg::map) ...]
[?def pending-take  scope=public impure [returns element] ($state::string $cfg::map) ...]
[?def replay-claim  scope=public impure [returns element] ($jti::string $exp::int $cfg::map {}) ...]
[?def link              scope=public impure [returns element] ($kind::string $value::string $principal::string $cfg::map {}) ...]
[?def linked-principal  scope=public impure [returns element] ($kind::string $value::string $cfg::map {}) ...]
[?def unlink            scope=public impure [returns element] ($kind::string $value::string $cfg::map {}) ...]
```

Every verb that reads or writes server-held state takes the **same** `$cfg::map`,
because `cfg.store` (§3.1) is what says **where that state lives**. The lifecycle
and resolve verbs that previously took none gained it as a **defaulted trailing
positional** (`{}` → the `mem://` default → the pre-`store` behaviour), so every
existing caller is untouched: this is a widening, not a second surface.

- **`attach $req $cfg`** — the high-level path. Reads the bearer token from `$req`'s
  `Authorization: Bearer …` header (`[$http:header $req 'Authorization']`, §0
  transport dependency), checks the transport is TLS (§2.4), verifies via
  `[$crypto:jwt-verify]`, maps the claim-set to `(principal, tenant)` (§2.3), and
  **mirror-attaches** (§2.7): mints a new `[session]` on first attach for the
  subject, or adds a client to the existing one. Returns the `[session]` (whose
  freshly-added `[client …]` is the last entry of `clients`). A missing/blank
  `Authorization` header → **absence** is *not* returned here (attach is an
  affirmative act); instead it is `cx-err:CXER4807 E_SESSION_NO_TOKEN` — callers who
  want the "no token = unauthenticated, not an error" posture call `of` first (§2.5),
  and only call `attach` once a token is present. Faults per §2.6.
- **`attach-token $token $cfg $client`** — the low-level path (channels/tests that
  hold the raw token, not an `[http]` `[request]`): same semantics minus the header
  read; `$client` is an optional `{channel: …, id: …}` record describing the
  attaching client (defaults: an impl-assigned id, `channel=cx`). The TLS
  precondition (§2.4) is the caller's attestation here (`$cfg.allow-insecure` or a
  transport-attested flag), since there is no `[request]` to inspect.
- **`attach-cookie $req $cfg`** — the **browser** path (§2.8). Runs the **identical**
  verify → map → bind → mirror-attach pipeline as `attach` (same `[$crypto:jwt-verify]`,
  same `(principal,tenant)`, same `CXER4801`–`CXER4807` faults), then mints the opaque
  session id (N-SESSION-5) and the per-session CSRF token (§2.9), records the client with
  `via=cookie`, and returns the `[session]` **paired with the `Set-Cookie` directives** to
  write (the `HttpOnly; Secure; SameSite` session cookie + the readable CSRF companion
  cookie). Refuses an insecure cookie context → `CXER4810`; refuses unsafe flags →
  `CXER4811` (§2.8.3). TLS precondition is `attach`'s (§2.4 → `CXER4806`).
- **`attach-guest $req $cfg`** — the **anonymous-floor** path (§2.11, GA-1). No
  proof to verify: the policy gate runs first (`anonymous-floor` unset →
  `CXER4812`, the production-default refusal), then the same cookie-side
  refusals as `attach-cookie` (non-TLS → `CXER4810`; unsafe flags →
  `CXER4811`), then mints an **independent** per-visitor `[session]` at the
  floor `(principal, tenant)` with the CSRF synchronizer, returning it
  **paired with the same `Set-Cookie` directives**. Idempotent over the live
  guest cookie; refuses over a live proven cookie (`CXER4805` — no
  downgrade). The pre-login id is retired by the next proven attach
  (N-SESSION-8 property 1).
- **`attach-saml $xml $keys $cfg $client`** — the **enterprise SAML SP** path
  (§2.2, RULED: 1360-b). An IdP that speaks only SAML ends its flow with a
  signed **assertion**, not a JWT, so verification is a pipeline rather than
  one call: `[$saml:verify $xml $keys]` → `[$saml:assertion]` →
  `[$saml:validate]` → `[$saml:claims]` ([`saml.md`](../stdlib/saml.md) §4), then the
  **identical** mapping, binding and mirror-attach every other path runs
  (§2.3, §2.7). Verification is **in-path and fail-closed**: it refuses at
  the **first** fault and mints nothing. A saml fault is **wrapped** as
  `CXER4801` carrying the saml fault verbatim in `[cause]` — its own
  `CXER5400`…`CXER5411` code and message intact — **exactly** the shape
  `attach-token` gives a `crypto:jwt-verify` fault (§2.6). That parity is
  deliberate (RULED: 1360-b): a client of this surface catches **one**
  refusal band across all six attach paths and never has to know which IdP
  format was behind the token, while the operator still reads the specific
  cause one level down. Faults arising in session's own half — non-TLS
  (`CXER4806`), unresolved tenant (`CXER4802`) or principal (`CXER4803`) —
  carry their own `CXER48xx`. `$cfg.saml` supplies the
  verbs' options (§3.1) and `$cfg.tenant-claim` keeps its meaning, pointing
  at whatever claim `saml.attrs` mapped the tenant into. **Replay defense is
  the deployment's** ([`saml.md`](../stdlib/saml.md) §9): this path validates an
  assertion, it does not remember one.

  **This path is STRICT, and there is no opt-out (RULED: 1397-a).** The saml
  verbs are a codec: a check whose `opts` key is absent is not run, and
  neither is a check whose document carries nothing to check. That is the
  right reading for a codec and the wrong one for a **login** — it is how a
  `cfg.saml` naming only `now` and `audience` minted a session whose
  `Recipient`, `Issuer` and request binding nothing ever checked, green, on
  a real assertion. So:

  1. **The envelope is required before the pipeline runs.** `$cfg.saml` must
     name `issuer`, `audience`, `recipient`, `now`, and either
     `in-response-to` or an explicit `idp-initiated: true` (§3.1). Otherwise
     `attach-saml` refuses with **`CXER4813`**, naming **every** missing key
     at once, and runs nothing. This refusal is the **caller's** fault, not
     the token's, which is why it is not wrapped as `CXER4801` and carries no
     `[cause]`: there is no saml fault, because no document was read.
     `destination` is not required (§3.1), and `Status` stays unread on an
     unsigned envelope ([`saml.md`](../stdlib/saml.md) §4.2).
  2. **`strict: true` always reaches the verbs.** `attach-saml` sets it in
     the map it hands `assertion` and `validate`, discarding whatever the
     caller wrote there. Under it the saml module refuses the document
     shapes that leave a required check unrunnable — no
     `Conditions/@NotOnOrAfter` (`CXER5406`), a bearer `SubjectConfirmation`
     with no `SubjectConfirmationData` or one with no `Recipient`
     (`CXER5407`), an `idp-initiated` document that answers a request
     (`CXER5407`), and a supplied option the signature placement cannot
     honour (`CXER5408`) — instead of skipping them
     ([`saml.md`](../stdlib/saml.md) §2.3/§4.4/§4.5). Each reaches this caller wrapped
     as `CXER4801` with the `CXER54xx` in `[cause]`, exactly as every other
     saml fault on this path does.

  There is **no `strict: false`**. An opt-out is the fail-open knob on a
  product surface, one line from an operator under time pressure during an
  outage; the pure verbs already exist for a caller that wants lenient
  composition, and a login has no honest use for lenient. The requirement
  that `Conditions/@NotOnOrAfter` be present also means `saml:claims` always
  carries an `exp` here, so §2.6's own expiry logic always has its input.

  There is deliberately **no** verb that attaches a pre-verified claim set. A
  generic `attach-claims` was refused (RULED: 1360-b) because it deletes
  N-SESSION-1 — attach **runs** verify — and would be the one entry point a
  fabricated `[claims …]` could walk through.
- **`pending-put $req $cfg`** — parks a value across an IdP redirect and
  answers the `state` that names the row. The key is the parked element's
  **own** `state` attribute when it carries a non-empty one, and a freshly
  minted CSPRNG value otherwise (RULED: 1394-a). That split is the whole of
  it: an OIDC `state` is minted by `[$oidc:begin]`, put on the authorization
  URL, and **checked** by `[$oidc:complete]` against the request it parked —
  so a second key minted here would leave the callback carrying one value
  while the parked request held another, and every legitimate login would be
  refused at the state check. A SAML `AuthnRequest` id, or any other value
  parked with no `state` of its own, still gets one minted.
- **`pending-take $state $cfg`** — gives the parked value back **once**. The
  take deletes, so a replay is absence; a row past `cfg.pending-ttl` is
  absence **and** is deleted. Absence, never a fault, in all three cases.
- **`attach-oidc $config $request $callback $client-auth $now $cfg $client`** —
  the **OpenID Connect relying party** path, the sixth attach transport
  (RULED: 1394-a rider 2). An OIDC callback arrives with an authorization
  **code**, not a token: redeeming it is a round trip to the provider's
  token endpoint and the ID token that comes back must be validated in full
  before anything is bound. So this path runs
  `[$oidc:complete $config $request $callback $client-auth $now]`
  **in-path** — exactly as `attach-saml` runs the saml pipeline in-path —
  then `[$oidc:claims]`, then the **identical** mapping, binding and
  mirror-attach every other path runs (§2.3, §2.7). `$request` is the
  `[auth-request …]` `oidc:begin` minted and the caller parked
  (`pending-put`, §3.2); `$callback` is the callback's query parameters as a
  map. Verification is **in-path and fail-closed**: an `oidc` fault is
  **wrapped** as `CXER4801` carrying the `CXER5300`…`CXER5399` code and
  message verbatim in `[cause]` — the same shape `attach-token` gives a
  `crypto:jwt-verify` fault and `attach-saml` gives a `CXER54xx` — so a
  client of this surface still catches **one** band across all six paths.
  Faults in session's own half (non-TLS `CXER4806`, unresolved tenant
  `CXER4802` or principal `CXER4803`) keep their own `CXER48xx`. The
  `state` mismatch a forged callback produces is refused by `oidc:complete`
  **before the code is spent** (`CXER5305`) and arrives here wrapped like
  any other. `$cfg.tenant-claim` / `$cfg.principal-claim` keep their
  meaning over the ID token's claims. The route that calls this verb is
  [`sso`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §6.1's `callback`; this is where the redemption lives so
  that no verb anywhere attaches a claim set it did not verify.
  **The same `cfg.store` also holds sso's identity **link table** and the
  principals of its **service identities** (RULED: 1394-b).** A link row binds
  an OIDC `(iss, sub)`, a SAML persistent `NameID` or a SCIM `externalId` to
  one principal, and a service identity is an ordinary `(principal, tenant)`
  whose directory object carries a service `userType` — so neither needs a
  session verb of its own: `map-claims`, `attach-*`, `list` and `detach` read
  and retire them exactly as they do a person's. The rows and their refusals
  are specified at [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §3.8 and §3.11.
- **`detach $session`** — tears the **whole** session down: removes all clients,
  sets `state="detached"` (terminal), releases server-held state, **emits a clearing
  `Set-Cookie` for any cookie-transport client** (§2.8.4 secure invalidation), emits the
  detach event (§4.4). **Idempotent**; the `[?with-open]` `on-close`. Detaching at the IdP
  (true logout) is the IdP's concern (§1) — `detach` ends the *local* session only.
- **`detach-client $session $client-id`** — removes **one** client (mirrored-attach
  teardown of a single view); the session survives if other clients remain, and
  **survives even at zero clients** (§2.7, N-SESSION-4). Returns the updated
  `[session]`. Unknown `client-id` → **absence** (idempotent removal), not a fault.
- **`touch $session $client-id`** — refreshes a client's `last-seen` mark (heartbeat
  liveness, feeding the `session-lost` read-model, §2.7). Returns the updated
  `[session]`; unknown client → absence.
- **`reap $cfg $now`** — the **sweep a deployment schedules** (§4.3, RULED:
  1395-a). Deletes every session document whose `exp + leeway` is past `$now`,
  and every pending row (below) past its TTL; answers the **count of sessions
  reaped**. Lazy expiry on access is unchanged and remains sufficient — the
  model is correct with **no** sweep at all. What the sweep adds is a bound on
  a **durable** table's growth, which an in-process map reset every program
  never needed.
- **`pending-put $req $cfg`** — parks a **pre-login** authorization request in
  the session store and answers the opaque `state` that names it (RULED:
  1394-a). This is the home [`oidc.md`](../stdlib/oidc.md) §2.1 needs: there is no
  session before login (§4.1 — no ambient session, no auto-login) and a guest
  session (§2.11) needs an `anonymous-floor` policy not every deployment
  admits, so the `state`/`nonce`/`code-verifier` that must survive the IdP
  redirect live **here**, in the same store the sessions will live in — one
  backend, one configuration key. The `state` is the **same CSPRNG** the
  session id is (§2.8); OAuth 2.1's CSRF defense rests on its
  unguessability. The SAML `AuthnRequest` id parks in the same table.
- **`pending-take $state $cfg`** — takes the parked request back, **once**.
  **Single-use**: the take deletes the row, so a replayed callback is inert.
  **TTL-bounded**: a take past `cfg.pending-ttl` (§3.1) yields **absence**
  *and* removes the row — an expired authorization request is not one the
  deployment may still complete. Unknown `state`, already-taken `state`, and
  expired `state` are all the **absence channel** (§2.5), never a fault and
  never distinguishable from one another by the caller: telling them apart is
  an oracle an attacker probing `state` values would use.

#### §3.2.1. `replay-claim $jti $exp $cfg` — the replay table (RULED: 1405-a)

A signed SAML assertion, an OIDC ID token and a back-channel `logout_token`
are all **bearer credentials inside their own validity window**: whoever
holds the bytes can present them, and a second presentation is only refused
if something **remembers** the first. Every one of them carries an
identifier — the assertion's `@ID`, projected as `jti` by
[`saml:claims`](../stdlib/saml.md) §3, and the JWT `jti` (REQUIRED on a logout token
by the Back-Channel Logout spec) — so **one** table in this store seam
defends all three.

`replay-claim` records `$jti` until `$exp` plus the leeway in force and
refuses a second presentation inside that window with **`CXER4814`**. The
refusal carries **no `[cause]`**: nothing in the document failed. The
document is valid, which is exactly what makes it dangerous; it is the
**presentation** that is refused, and that distinction is why this is not
`CXER4801` — sending an operator to read the IdP's logs would waste the
one piece of information the refusal carries.

`attach-saml` calls it itself, with the assertion's own `@ID`, **after** the
document has proved itself and **before** anything binds, so a replayed
assertion mints nothing. `attach-oidc` (the deployment path,
[`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §6.1) and the logout handling call it on their own
tokens. `reap` (§4.3) drops the rows past their window: a `jti` nobody may
present again needs no row, and a durable table that only grows is the thing
the sweep exists for.

**On by default.** `cfg.replay` defaults to `true`. `false` is admitted
**only** with a `store` that is not the per-process `mem://` default
(`CXER4816`): a table that is empty at every start is not a replay defense,
so a deployment that opts out of one *while running on it* is a
configuration that says one thing and does another. The refusal is the
caller's, not the credential's, and carries no `[cause]` either.

A `jti` this module was handed as the empty string is **not** a refusal —
it is a path that carries no identifier, and saying so is the caller's job,
not this table's.

#### §3.2.2. `link` / `linked-principal` / `unlink` — the identity-link table

§2.12 is the whole semantics; the surface is three verbs. `link` writes,
answering `[link kind=… value=… principal=… tenant=…]`; `linked-principal`
reads, answering the `[principal …]` or **absence**; `unlink` removes,
answering the row it took or absence. All three require `cfg.tenant`
(`CXER4802`) and all three refuse a kind outside `oidc` / `saml` / `scim`
with `CXER4815`.

#### §3.2.3. `attach-service $token $cfg $client` — the machine login

§2.15 is the whole semantics. It is `attach-token` with the binding
**supplied** rather than mapped: the same verify, the same store, the same
concurrency bound and the same record — only the resolution of "who is
this" differs, which is the whole of the service-identity case.

### §3.3. Resolve — `of` (impure read of server state)

```
[?def of        scope=public impure [returns element] ($req-or-conn::element $cfg::map {}) ...]
[?def by-id     scope=public impure [returns element] ($session-id::string $cfg::map {}) ...]
[?def by-client scope=public impure [returns element] ($client-id::string $cfg::map {}) ...]
[?def list      scope=public impure [returns element] ($principal::string $tenant::string $cfg::map {}) ...]
[?def by-name   scope=public impure [returns element] ($principal::string $tenant::string $name::string $cfg::map {}) ...]
```

**`of` IS the served bridge's resolve seam (RULED: 1292-a).** `[$xap:serve]`
with a `session:` configuration calls exactly this verb on every
`POST /intent/…`, and the session it answers becomes the actor of the durable
journal entry ([`xap.md`](../xap/xap.md) §3.1.1). No second verb was added for
it: "cookie or bearer → the session record" is what `of` already is, and a
synonym would be two spellings of one resolution for callers to choose wrongly
between. Two of its properties are what make it safe there and are therefore
normative for that caller too: `of` **resolves and never establishes** — a
forged or unknown bearer answers absence rather than the subject it claims,
because the match is against the one-way fingerprint index a verified `attach`
populated — and a store that cannot be opened is a **fault**, which the bridge
surfaces rather than reading as "everyone is logged out".

Each read goes to the **document** in `cfg.store` **on the call** (RULED: 1395-a):
correct first — on a `cx-store://` store that is a network hop per request, and a
read-through cache is an optimisation nobody has measured a need for. `cfg.tenant`,
when named, makes the read **strictly** tenant-scoped: `by-id`/`by-client` for
another tenant's session answer absence even given its id, because the reader never
names that tenant's key (§9).

**A store that cannot be OPENED is a fault, not absence** (§3.1, RULED: 1395-a).
The distinction is load-bearing on the read verbs, whose natural answer *is*
absence: a store that opens and simply does not hold the key is the **absence
channel** (§2.5), but a store that cannot be opened at all — a capability denial
(`cx-err:CXER0271`) or a malformed URL (`CXER1100`) — propagates that `[err]`
**verbatim** out of `of` / `by-id` / `by-client` / `from-cookie` / `list` /
`by-name` / `detach` / `detach-client` / `touch` / `pending-take`, exactly as it
does out of `attach`. Swallowing it would log every user out of a deployment that
merely forgot `--allow-read`, silently and with no diagnostic anywhere — the same
fail-quiet shape #1395 was filed about.

- **`of $req-or-conn`** — the resolver the request pipeline calls: given a
  server-form `[request]` (or a connection/exchange handle), returns the established
  `[session]` for it, or the **absence channel (empty)** when none is established
  (§2.5). Resolution is by the request's session reference — the bearer token's
  verified subject (re-verified or matched against a live session), or an opaque
  session id the transport carries; the binding mechanism is impl-internal but the
  result is exactly "the `[session]` for this request, or absence." It does **not**
  attach (no side effect on the client set beyond an internal `touch`); to establish
  a session, call `attach` (§3.2).
- **`by-id` / `by-client`** — direct lookups by session id or client id (for
  admin/audit surfaces and the resolver); absence when unknown. `of` is the request
  path; these are the explicit-id paths.

`of`/`by-id`/`by-client` are **impure** (they read mutable server-held state) but
**effect-free** beyond an internal last-seen `touch`; they require **no
capability** (§5).

### §3.4. Accessors (pure)

```
[?def principal   scope=public pure [returns element]            ($session::element) ...]
[?def tenant      scope=public pure [returns element]            ($session::element) ...]
[?def clients     scope=public pure [returns [sequence element]] ($session::element) ...]
[?def valid       scope=public pure [returns bool]               ($session::element $cfg::map {}) ...]
[?def claims      scope=public pure [returns element]            ($session::element $cfg::map {}) ...]
[?def map-claims  scope=public pure [returns element]            ($claim-set::element $cfg::map) ...]
```

All operate on the materialized `[session]` / claim-set value — **pure**, no
capability, referentially transparent.

- **`principal`** — the bound `[principal id=… [tenant …]]` element. **This is the
  actor-principal the `authz` PEP reads** (§6). On a `[session]` only.
- **`tenant`** — the bound `[tenant …]` element (the hard-partition key, §2.3).
- **`clients`** — the `[client …]` set in attach order (the mirrored-attach
  read-model + the `session-lost` predicate's input, §2.7); empty sequence for a
  zero-client session (present-empty, not absence — the session *has* a client set,
  it is just empty).
- **`valid`** — `true` iff `state="attached"` **and** the token validity window has
  not lapsed (re-checks `exp` against the clock + `leeway`, §2.6). `false` for
  expired/detached. Total; never faults.
- **`claims`** — the verified claim-set captured at attach (read-only; for the
  resolver/audit). Carries **no secret** — the raw token is **not** retained (§10.6
  hygiene).
- **`map-claims $claim-set $cfg`** — the **pure** subject→`(principal, tenant)`
  mapping (§2.3), exposed standalone so the mapping is testable without a live IdP
  or a session. Returns `[principal id=… [tenant …]]`, or raises `CXER4802`/`CXER4803`
  on an unresolvable claim-set (the same mapping `attach` runs internally).

### §3.5. Cookie transport + CSRF (the browser surface, NEW)

```
[?def from-cookie  scope=public impure [returns element] ($req::element $cfg::map {}) ...]
[?def set-cookie   scope=public impure [returns element] ($session::element $cfg::map {}) ...]
[?def clear-cookie scope=public pure   [returns element] ($cfg::map {}) ...]
[?def rotate       scope=public impure [returns element] ($session::element $cfg::map {}) ...]
[?def csrf-token   scope=public pure   [returns string]  ($session::element) ...]
[?def csrf-verify  scope=public impure [returns element] ($req::element $session::element $cfg::map {}) ...]
```

- **`from-cookie $req $cfg`** (§2.8.2) — the cookie-transport resolver: reads the
  session-id cookie from `$req`'s `Cookie` header, returns the live `[session]` by that id,
  or the **absence channel (empty)** when the cookie is missing/unknown/expired/detached
  (§2.5). The cookie analogue of `of` (§3.3); never re-binds, never faults on a missing
  cookie. Impure (reads server state) but capability-free.
- **`set-cookie $session $cfg`** — produces the **`Set-Cookie` directive(s)** for the
  session (the `HttpOnly; Secure; SameSite` session cookie + the readable CSRF companion
  cookie, §2.8/§2.9) to hand to `[$http:respond …]`. Issued automatically by
  `attach-cookie`; exposed standalone for pipelines that write the response separately.
  Refuses an insecure context → `CXER4810`, unsafe flags → `CXER4811` (§2.8.3).
- **`clear-cookie $cfg`** — produces a **clearing `Set-Cookie`** (empty value,
  `Max-Age=0`, matching name/`Path`/`Secure`/`HttpOnly`) for the detach/expiry path
  (§2.8.4). **Pure** — it builds a directive from config only (no session, no state).
- **`rotate $session`** (§2.8.4) — mints a **new** opaque session id (session-fixation
  defense) **and** a fresh CSRF token, invalidates the old id server-side, leaves the
  `(principal, tenant)` binding **unchanged** (§2.3), and returns the updated `[session]`
  (whose new `set-cookie` the caller writes). A no-op on a Bearer-only session.
- **`csrf-token $session`** (§2.9) — the **pure** read of the session's synchronizer CSRF
  token, for the front-end to embed in a page/meta tag/header. On a `[session]` only;
  absence (empty) for a Bearer-only session that never minted one.
- **`csrf-verify $req $session $cfg`** (§2.9) — **constant-time** compares the
  CSRF token submitted on `$req` (the `csrf-header`, default `X-CSRF-Token`, or a form
  field) against the session-stored one. Returns the `[session]` (a present value) on a
  pass; raises `cx-err:CXER4808 E_SESSION_CSRF_MISSING` (no token) / `cx-err:CXER4809
  E_SESSION_CSRF_MISMATCH` (wrong token). A **no-op pass for a Bearer-authenticated
  session** (N-SESSION-7 — keyed on the session's `via`, never a client flag). Impure
  (reads server-held session state).

## §4. Semantics & guarantees (soundness)

### §4.1. Deny-by-default; no identity issuance; no ambient session
No session exists until an `attach` verifies a token (§2.2); there is no
auto-login, no anonymous principal, no ambient "current session" (§2.1). A request
with no token resolves to **absence** (§2.5), never a default principal.

### §4.2. The binding is exact and immutable (hard partition)
`(principal, tenant)` is fixed at first attach and never re-bound (§2.1/§2.3);
the tenant is a hard partition (N-SESSION-2). A mirrored attach that resolves to a
*different* binding is `CXER4805`, not a silent re-key.

### §4.3. Expiry & reaping (lazy; client-independent)

**The effective expiry is §2.13's earliest-of rule** (RULED: 1394-b): the
verified token `exp` plus `leeway`, `created + absolute-ttl`, and
`seen + idle-ttl`, whichever comes first among the bounds that actually
exist. Everything in this section that says "the token `exp`" means that
minimum; the token's own `exp` is one of its three inputs and was the only
one before the ttls existed. `reap` judges by the **same** rule, so a
session the sweep leaves is exactly one a read would still answer, and it
additionally drops the **replay rows** (§3.2.1) whose windows have passed
and the **retired** sessions (§2.14) past theirs.

Session validity is bounded by the **verified token `exp`** (plus `leeway`), checked
lazily on `of`/`valid`/accessors — an expired session reports `valid=false` and ops
raise `CXER4804` (§2.6). **Reaping is two independent concerns** (N-SESSION-4):
(a) a **dead client** is removed from `clients` by the transport's
disconnect/heartbeat-miss (a `touch` lapse) — the session is untouched; (b) an
**expired/detached session**'s server state is released on its terminal transition
(`detach`) or on the first post-`exp` access (lazy), or by an explicit
**`reap`** (§3.2) — but **never** triggered by clients reaching zero. There is no
required background timer; the model is correct under pure lazy evaluation.

**`reap` is a verb, not a daemon** (RULED: 1395-a). Earlier text promised "an
optional impl background sweep"; no such sweep existed, and under a **durable**
session store (§3.1 `store`) its absence is not merely untidy — an expired row
that nothing ever reads is never released, so the table grows without bound.
`[$session:reap $cfg $now]` deletes every session whose `exp + leeway` is past
`$now` plus every expired pending row, answers the count, and is scheduled by the
deployment (`sched`) at whatever period it wants. Lazy expiry is unchanged and
still sufficient for correctness: `reap` bounds growth, it does not decide
validity.

**What `mem://` does not survive, plainly.** The default store is `mem://`: it is
in-process state, allocated on first use and dropped at the start of every
evaluated program. Concretely — a process restart drops **every** session, and
every user is logged out; two processes, or two replicas behind a load balancer,
hold **disjoint** tables, so a cookie minted by one is `CXER4804` at the other;
and nothing persists a pending authorization request across the IdP redirect if
the redirect returns to a different worker. **None of that is a property of
sessions** — it is a property of the store a deployment chose. A deployment that
needs a login to survive a restart or a second replica names a durable store:
`{store: "file:///var/lib/app/sessions/"}` for one host, or a `cx-store://` URL
(or the HC-1 `[store]` handle the XAP deployment context already carries) for a
shared one. The `[session]` surface, its faults and its guarantees are
**identical** on all three.

### §4.4. attach/detach are auditable events (into `journal`, not owned here)
Every `attach` / `detach` / `detach-client` is emitted as an event into the XAP
`journal` ([`xap_module.md`](../xap/xap_module.md) §25.1, §22.6), carrying `:actor` (the resolved
principal), `:tenant`, and the client id — so "who attached when, from what client"
is in the hash-chained audit trail for free. session **produces** these events; it
does **not** own the log (no double-implementation of the journal). When run
outside a XAP `journal` context (e.g. a bare unit test), emission is a no-op
(the events have nowhere to go) — the session semantics are unchanged.

### §4.5. Cancellation & closeable contract
A `[session]` satisfies the `[?with-open]` closeable contract (§2.1); its
`on-close` is `detach` (idempotent). An `attach` cancelled mid-JWKS-fetch by a
wrapping `[?timeout]`/`[?cancel]` surfaces the **core `cx-err:CXER0260`** (SAP
§5.2), not a session code; no half-session is established (attach is all-or-nothing,
§2.2). A raw effect after cancel hits `CXER0271` (the `net` effect point, §5).

### §4.6. Token & claim hygiene
The **raw token is never retained** on the `[session]` (only the verified claim-set
is, via `claims`, §3.4) — minimizing credential blast-radius if a session value is
logged or serialized. The `claims` element MUST NOT surface a secret claim; an
integration that needs to strip claims does so in its `principal-map`/`tenant-map`.
A serialized `[session]` is safe to put in the journal (§4.4) precisely because it
carries no live credential.

### §4.7. Cookie credential hygiene + CSRF soundness
The session cookie carries an **opaque session id, never the IdP token** (N-SESSION-5):
a leaked cookie is a revocable handle to server state (killed by `detach`/expiry/`rotate`,
§2.8.4), not a self-contained replayable credential. `HttpOnly` keeps it out of script
reach; `Secure` keeps it off the wire in clear (the §2.4 TLS bright line, extended to the
cookie by `CXER4810`). The CSRF synchronizer token (N-SESSION-6) lives in **server-held
session state** — not derivable from a cookie a forger can write — so cross-site forgery
is defeated even under subdomain cookie-injection (§2.9 justification). **CSRF and
session-auth are orthogonal channels:** a valid session cookie with a missing/wrong CSRF
token is a `CXER4808`/`CXER4809` *fault* (the request is authenticated but unauthorized
to mutate), distinct from an unauthenticated request (absence, §2.5) — no conflation.
Bearer sessions are CSRF-exempt by credential shape (N-SESSION-7), not by a bypass flag.

**Secrets at rest** (RULED: 1395-a). The session record the store holds carries the
CSRF synchronizer secret and, as an index key, the **sha256 fingerprint** of the
bearer token that established the session — **never** a bearer token, **never** an
ID token, **never** a refresh token (§4.6 is the same rule, now stated for a
durable substrate). The fingerprint is one-way: it lets `of` recognise the genuine
token a verify already accepted, and yields nothing to a reader of the table. The
CSRF secret, however, **is** a live secret: a durable session store **SHOULD**
therefore be an encrypted one ([`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) §9 encryption-at-rest —
`{store: "file:///…?encrypt-key-id=…"}`), and an operator who declines that accepts
that anyone who can read the store's bytes can forge a CSRF token for a live
session. `mem://` has no at-rest bytes and so no at-rest posture to choose.

### §4.8. Group claims, and the overage that is not an empty set (RULED: 1406-b)

`map-claims` reads a group claim — `groups-claim` in cfg, default `groups` — and
the binding it returns carries `[groups [group id=…]…]` when the claim is there.
Nothing read a `groups` claim before #1406, so there was no code path on which its
**absence** could be noticed at all.

**Entra ID withholds the claim above a threshold.** Rather than emit a large
`groups` array it sends `_claim_names` / `_claim_sources` naming a Microsoft Graph
endpoint. Read naively that token says the user is in **no** groups — so a tenant
whose users are in many groups authorizes as though they were in none, which is the
fail-open direction on the one claim a deployment typically maps to authority.

Absence and **indeterminacy** are therefore different values:

| the claim set carries | the binding carries |
|---|---|
| a `groups` claim | `[groups [group id=…]…]` |
| `_claim_names`/`_claim_sources` naming `groups` | `[groups-overage source=…]` and **no** `[groups]` |
| neither | neither child |

`source` is the `_claim_sources` endpoint when the second hop resolves and the
source id otherwise: a marker that says *which* source is still a marker, and
dropping the child because the endpoint was missing would turn indeterminacy back
into absence.

**The marker refuses.** A `cx-stdlib/authz` decision taken over a binding carrying
`[groups-overage …]` answers `[deny [reason :groups-indeterminate] [source …]]` —
a value, because `authz.md` §3.4 makes the decision layer total — checked before
the grant scan, since what the decision does not know it does not authorize over.
It is never an empty allow, and it is never a denial that reads as "not a member".
A binding with no marker is unaffected.

**Resolving the source is the deployment's step, deferred with a trigger.** An
authenticated Graph call is not something a pure claim mapping can make, and
building one here would put an outbound HTTP dependency inside `map-claims`. The
trigger for building it is the first Entra tenant in the compatibility matrix over
the overage threshold; until then the fail-closed refusal is the whole behavior,
and it is recorded in the matrix cell rather than left as silence.

## §5. Capability integration

Gated transitively by the existing **`net`** capability
([`security.md`](../core/security.md) §2–§4) — **no new capability**, consistent
with `http` ([`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §5).

| Operation | Capability | Resource matched |
|---|---|---|
| `attach` / `attach-token` / `attach-cookie` / `attach-service` | `net` (transitive, when the caller fetched the key set) | the **JWKS source host:port**. session takes `cfg.jwks` as a **value** — a literal key-set costs no grant at all, and fetching one is the CALLER's act at the caller's own effect point: for an OIDC deployment that is [`oidc.md`](../stdlib/oidc.md) §3.1 `discover`, which holds `net`, and §5's one-time re-fetch on a rotated `kid` (RULED: 1405-a §3) is oidc's too. The cookie adapter (§2.8) adds **no** network reach — the cookie/CSRF state is server-held. |
| `detach` / `detach-client` / `touch` / `rotate` | — | server-held state only (no network); `detach` additionally builds a clearing `Set-Cookie` (no I/O of its own) |
| `of` / `by-id` / `by-client` / `from-cookie` / `set-cookie` / `csrf-verify` | — | read/write of server-held session state (no network); cookie (de)serialization is `http`'s |
| `principal` / `tenant` / `clients` / `valid` / `claims` / `map-claims` / `csrf-token` / `clear-cookie` | — | **pure** (§3.4/§3.5) |

A `cfg.store` (§3.1) naming anything but the default `mem://` reaches
[`store`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md)'s effect point, and `store`'s capability model (§15 there)
applies **unchanged**: a `file://` session store needs `read` **and** `write`
(`cx --allow-read --allow-write FILE`), a remote one needs `net`. session adds no
capability of its own for it and remaps nothing — a denial is the core
`cx-err:CXER0271` from the store, **verbatim**, and it refuses the attach rather
than establishing a half-session (§2.2 fail-closed) — and refuses the READS the
same way (§3.3), rather than answering one more "no session".

> **Grant flags precede the file.** The CLI is `cx [flags] FILE.cx [args…]`:
> everything **after** `FILE` is the *program's* argv, so `cx FILE --allow-write`
> grants nothing and fails closed with no usage error. Write
> `cx --allow-write FILE`.

session adds **nothing** to the capability model: the only network reach of its own
is the JWKS fetch, which is `crypto`'s effect point under `net`. A denial there raises
`cx-err:CXER0271 E_CAP_DENIED` naming the missing `net` grant + the JWKS host:port,
exactly as `http`/`crypto` surface it. CLI:
`cx --allow-net=idp.example.com:443 FILE`. **Cancellation + revocation** follow
`net` / SAP §5.2 (§4.5).

> **session never gains a capability the IdP/crypto layer does not already need.**
> If the JWKS is supplied as a literal key-set (the air-gapped / test posture),
> attach is capability-free — there is no socket to gate.

## §6. Composition with the integration layer

Canonical call form is `[$session:VERB …]` (`[head …]`); this module uses no infix.
The composition with the rest of the XAP stack:

**session feeds `authz` the actor-principal.** The `authz` PEP ([`xap_module.md`](../xap/xap_module.md)
§22.3, [`authz.md`](../stdlib/authz.md)) decides every intent by checking the
**actor-principal's** authority over a slice in a tenant. That principal comes from
**this module**: the request pipeline resolves the session, reads its principal, and
hands it to the PEP.

```cx
[?match [$session:of $req]
  [case []  [response status=401]]                                 # not attached → absence (§2.5)
  [case $s
    [?match [$authz:check                                          # the PEP reads session's principal/tenant
              {actor:    [$session:principal $s]
               tenant:   [$session:tenant $s]
               intent:   $do
               over:     $slice}]
      [case [err @code='cx-err:CXER4810'] [response status=403]]  # authz denial (its band)
      [case $grant [commit-intent grant=$grant]]]]]
```

- **session : authz :: identity : authorization.** session establishes *who*
  (verified, tenant-scoped); authz decides *what they may do*. The two are separate
  modules with separate error bands — session never makes an authorization decision
  (the §6 example's 403 is `authz`'s `CXER48xx` code, not session's).
- **`xap` orchestrates.** The `[$xap:serve]` request pipeline ([`xap_module.md`](../xap/xap_module.md)
  §25.1) wires `attach`/`of` into the cascade: terminate TLS (gateway) → `of` (or
  `attach` on the auth route) → `authz:check` at the bus PEP → commit. session is a
  step in that pipeline, not the driver.
- **Mirrored attach + collaboration.** A human client and an agent client attach to
  one session (§2.7); both read the same surface ([`xap_module.md`](../xap/xap_module.md) §21). The
  agent's `[do …]` intents and the human's are authorized against the **same**
  session principal — agent-parity holds at the identity layer too.
- **Browser pipeline (cookie + CSRF).** A browser human client resolves via
  `from-cookie` (§3.5); a state-changing intent then passes `csrf-verify` (a no-op for a
  Bearer client, N-SESSION-7) before the `authz` PEP runs:

```cx
[?match [$session:from-cookie $req]
  [case []  [response status=401]]                                # no/invalid cookie → absence (§2.8.2)
  [case $s
    [?match [$session:csrf-verify $req $s]                        # CSRF gate (cookie clients; no-op for Bearer)
      [case [err @code='cx-err:CXER4808'] [response status=403]] # missing CSRF token
      [case [err @code='cx-err:CXER4809'] [response status=403]] # CSRF mismatch
      [case $s2
        [?match [$authz:check {actor: [$session:principal $s2]}] # then the usual PEP (§6)
          [case $grant [commit-intent grant=$grant]]]]]]]
```

- **Resilience / lifecycle.** A wrapping `[?timeout]` over `attach` cancels
  cooperatively → `CXER0260` (§4.5); `[?with-open] [session …] $s … ` auto-`detach`es,
  emitting the clearing `Set-Cookie` for a cookie client (§2.8.4).
- **Recovery is `[?else]`/`[?fallback]`/`[?match]`** (SAP §2) — never `[?try]`. A
  rejected token (`CXER4801`) is a *fault* handled by shape; an unattached request
  (absence) is *not* a fault and flows to a 401 by the caller's choice (§2.5/§2.6).

## §7. Applicability matrix (UNIFORM gate — authoring-guide §3 / SAP §0.2)

✅ supported; ❌ deliberately unsupported (rationale); — not applicable.

| Operation | TLS transport | non-TLS transport | literal JWKS (no net) |
|---|:--:|:--:|:--:|
| `attach` / `attach-token` / `attach-cookie` | ✅ | ❌ ¹ | ✅ ² |
| `attach-saml` | ✅ | ❌ ¹ | ✅ ¹⁴ |
| `attach-service` | ✅ | ❌ ¹ | ✅ ² |
| `replay-claim` / `link` / `linked-principal` / `unlink` | ✅ | ✅ ³ | ✅ |
| `of` / `by-id` / `by-client` / `from-cookie` | ✅ | ✅ ³ | ✅ |
| `detach` / `detach-client` / `touch` / `rotate` / `set-cookie` / `clear-cookie` | ✅ | ✅ ³ | ✅ |
| `principal` / `tenant` / `clients` / `valid` / `claims` / `map-claims` / `csrf-token` | ✅ | — ⁴ | — ⁴ |

| Attach shape | first attach (mint) | mirrored attach (add client) | rebind to different `(principal,tenant)` |
|---|:--:|:--:|:--:|
| same subject, same binding | ✅ (new `[session]`) | ✅ (add `[client]`) | — |
| different binding | — | — | ❌ ⁵ |

| Token outcome | verified | expired/bad-sig/wrong-aud | no token presented |
|---|:--:|:--:|:--:|
| `attach` | ✅ session | ❌ ⁶ `CXER4801` | ❌ ⁷ `CXER4807` |
| `of` (resolve only) | ✅ session | — ⁸ | — ⁸ (absence, §2.5) |

| Identity concern | session | external IdP |
|---|:--:|:--:|
| token *verify* | ✅ (delegated to `crypto`) | — |
| token *mint* / login / refresh / IdP-logout | ❌ ⁹ | ✅ |

| Attach transport | session cookie issued | CSRF token issued | `csrf-verify` on state-changing intent |
|---|:--:|:--:|:--:|
| **cookie** (`attach-cookie`, browser §2.8) | ✅ (`HttpOnly; Secure; SameSite=Lax`) | ✅ (synchronizer, §2.9) | ✅ required (`CXER4808`/`CXER4809` on miss/mismatch) |
| **guest** (`attach-guest`, anonymous floor §2.11) | ✅ (same adapter, same posture) | ✅ (synchronizer, §2.9) | ✅ required (cookie-shaped, N-SESSION-8 — never exempt) |
| **Bearer** (`attach`/`attach-token`, agent §2.2) | — ¹⁰ | — ¹⁰ | ✅ no-op pass ¹¹ (CSRF-exempt, N-SESSION-7) |

| Cookie issuance context | TLS + safe flags | non-TLS | `HttpOnly` off / `SameSite=None` (no opt) |
|---|:--:|:--:|:--:|
| `attach-cookie` / `attach-guest` / `set-cookie` | ✅ | ❌ ¹² `CXER4810` | ❌ ¹³ `CXER4811` |

| Replay table (§3.2.1) | first presentation | second, inside the window | after the window |
|---|:--:|:--:|:--:|
| `replay-claim`, `cfg.replay` default `true` | ✅ recorded | ❌ `CXER4814` | ✅ recorded afresh ¹⁵ |
| `replay: false`, durable `store` | ✅ nothing recorded ¹⁶ | ✅ nothing recorded ¹⁶ | ✅ nothing recorded ¹⁶ |
| `replay: false`, the `mem://` default | ❌ `CXER4816` | ❌ `CXER4816` | ❌ `CXER4816` |

| Identity-link write (§2.12) | new value | same row again | value bound elsewhere | a second of its kind |
|---|:--:|:--:|:--:|:--:|
| `link`, kind `oidc` / `saml` / `scim` | ✅ | ✅ idempotent | ❌ `CXER4815` | ❌ `CXER4815` ¹⁷ |
| `link`, kind `email` / `upn` / `preferred-username` | ❌ `CXER4815` ¹⁸ | ❌ | ❌ | ❌ |
| `link`, any other kind | ❌ `CXER4815` | ❌ | ❌ | ❌ |
| any of the three, `cfg` naming no tenant | ❌ `CXER4802` | ❌ | ❌ | ❌ |

| Session lifetime (§2.13) | inside every bound | past `idle-ttl` | past `absolute-ttl` | past the credential's `exp` |
|---|:--:|:--:|:--:|:--:|
| a read through `of` / `from-cookie` / `by-id` | ✅ session | — ¹⁹ absence | — ¹⁹ absence | — ¹⁹ absence |
| a ttl explicitly `0` | ✅ | ✅ ²⁰ | ✅ ²⁰ | — ¹⁹ absence |

Footnotes: **1** non-TLS attach → `CXER4806` (§2.4); only `allow-insecure=true`
dev-mode bypasses, never the app-role default — pinned by a negative fixture.
**2** a literal in-memory JWKS needs no `net` grant (§5) — the air-gapped/test
posture. **3** resolve/detach/touch read or release already-held state; they need no
secure transport (the *attach* that established it did). **4** pure accessors over a
materialized value — transport-independent. **5** a mirrored attach resolving to a
different `(principal, tenant)` → `CXER4805` (§2.1/§4.2); the binding is immutable,
never re-keyed. **6** verification fault → `CXER4801` carrying the `crypto` fault
(§2.6). **7** `attach` with no `Authorization` token → `CXER4807` (attach is
affirmative; callers gate on `of` first, §3.2/§2.5). **8** `of` never faults on a
missing/bad token — it returns **absence** (§2.5); only the affirmative `attach`
faults. **9** identity issuance is the IdP's, never session's (N-SESSION-1, §1).
**10** a Bearer client sends its token per request and holds no ambient cookie, so no
session cookie / CSRF token is issued for it (§2.2/§2.9). **11** `csrf-verify` is a
no-op pass for a Bearer-authenticated session — the exemption is keyed on the session's
`via` marker (§2.1), never a client-supplied flag (N-SESSION-7); a cookie request cannot
opt out by claiming Bearer, and a request with **both** is treated as cookie-auth (the
safe default). **12** issuing a `Secure` cookie over a non-TLS request → `CXER4810`
(§2.8.3), the cookie-side of the §2.4 TLS bright line; only `allow-insecure=true`
dev-mode bypasses. **13** dropping `HttpOnly` or setting `SameSite=None` without the
explicit cross-site embedding opt → `CXER4811` (§2.8.3) — the adapter refuses to mint a
script-readable or ambiently-cross-site session credential. **14** the SAML SP
path takes its verification keys as an argument (`$keys`), so it needs no `net`
grant either — a literal key set is the air-gapped/test posture, and the whole
exchange replays in a fixture ([`saml.md`](../stdlib/saml.md) §3). **15** the table
defends a **window**, not eternity: once the credential's own `exp` plus the
leeway has passed, nothing may present it successfully anyway, so the row is
dead weight and the same identifier turning up later is recorded afresh
rather than refused (§3.2.1). **16** the deployment opted out, in the open,
against a store that survives a restart — the verb answers `recorded=false`,
which says out loud that it wrote nothing. **17** unless the tenant set
`multi-link`, the two-identity-providers-of-one-protocol case (§2.12).
**18** with **no opt-in**, anywhere: "same address, therefore same person"
is the merge the table exists to refuse. **19** a lapsed session resolves to
the **absence channel** (§2.5) exactly as an expired one always has, and the
document is released on the read rather than left takeable (§2.13).
**20** a bound set to `0` is a deliberate "no bound" and contributes nothing
to the earliest-of rule; a bound with no *input* — no `exp` claim, no pinned
clock — contributes nothing either (§2.13).

Cognate-coverage: every lifecycle verb ships for the `[request]`-driven
(`attach`/`of`), raw-token (`attach-token`/`by-id`), **browser-cookie**
(`attach-cookie`/`from-cookie`) **and enterprise-SAML** (`attach-saml`) paths; every accessor works on a materialized
`[session]`; the cookie transport ships its full lifecycle (issue `set-cookie`, resolve
`from-cookie`, rotate `rotate`, clear `clear-cookie`) and its CSRF pair
(`csrf-token`/`csrf-verify`). The intentional asymmetries (non-TLS attach refused,
insecure/unsafe cookie refused, Bearer CSRF-exempt by credential shape, no identity
issuance, no rebind) are justified above and each is a **documented guarantee of this
revision**, pinned by a negative fixture — not an open cell.

## §8. Error codes — `CXER4800–CXER4849` band (proposed allocation)

`CXER4800–CXER4849` is the **proposed allocation** for `cx-platform/session` in the
governance registry ([`governance.md`](../process/governance.md) §9.6) — the next
free block above `cx-platform/http`'s `CXER4525–4543` (this draft does **not** edit
the registry; the allocation is reserved at graduation, §11). All values use
`cx-err:` notation; symbolic↔wire is 1:1 (governance invariant). **Cancellation is
the core `CXER0260`, not a session code** (§4.5); **capability denial is the core
`CXER0271`** (§5).

| Code | Symbol | Raised when |
|---|---|---|
| `cx-err:CXER4801` | `E_SESSION_TOKEN_REJECTED` | the presented token failed its verification — for a JWT, `[$crypto:jwt-verify]` (bad signature / `exp` / `nbf` / `aud` / `iss` / malformed); for a SAML assertion, any step of `saml:verify → assertion → validate → claims` (`attach-saml`, §2.2). Carries the verbatim underlying fault — the `crypto` JWT fault or the `CXER54xx` saml fault — as a `[cause]` child (§2.2/§2.6) |
| `cx-err:CXER4802` | `E_SESSION_TENANT_UNRESOLVED` | a verified claim-set resolves to no tenant, or a tenant the runtime does not host (§2.3) |
| `cx-err:CXER4803` | `E_SESSION_PRINCIPAL_UNRESOLVED` | a verified claim-set resolves to no principal (§2.3) |
| `cx-err:CXER4804` | `E_SESSION_INVALID` | an op on an `expired` or `detached` session (§2.1/§2.6) |
| `cx-err:CXER4805` | `E_SESSION_REBIND_REFUSED` | a mirrored attach whose token resolves to a *different* `(principal, tenant)` than the live session's immutable binding (§2.1/§2.7/§4.2) |
| `cx-err:CXER4806` | `E_SESSION_INSECURE_TRANSPORT` | `attach` over a non-TLS transport without `allow-insecure=true` (§2.4, N-SESSION-3) |
| `cx-err:CXER4807` | `E_SESSION_NO_TOKEN` | `attach $req …` with no `Authorization: Bearer` token (affirmative attach; the no-token=unauthenticated posture is `of`'s **absence**, not this fault — §2.5/§3.2) |
| `cx-err:CXER4808` | `E_SESSION_CSRF_MISSING` | a state-changing intent from a **cookie-authenticated** client carries **no** CSRF token (`csrf-verify`, §2.9/N-SESSION-6) |
| `cx-err:CXER4809` | `E_SESSION_CSRF_MISMATCH` | the submitted CSRF token does not match the session-stored synchronizer token (constant-time compare, §2.9) |
| `cx-err:CXER4810` | `E_SESSION_COOKIE_INSECURE_CONTEXT` | issuing the session cookie over a **non-TLS** request (so `Secure` cannot be honored) without `allow-insecure=true` (§2.8.3, the cookie-side of the §2.4 TLS bright line) |
| `cx-err:CXER4811` | `E_SESSION_COOKIE_UNSAFE_FLAGS` | a cookie config that would drop `HttpOnly`, or set `SameSite=None` without the explicit `allow-cross-site-cookie` opt (§2.8.3) — refusing a script-readable / ambiently-cross-site session credential |
| `cx-err:CXER4812` | `E_SESSION_ANONYMOUS_REFUSED` | `attach-guest` where the deployment's attach policy admits **no anonymous floor** — no `anonymous-floor` principal configured, the production default (§2.11, identity model §4.7); the typed refusal names the policy |
| `cx-err:CXER4813` | `E_SESSION_ATTACH_UNDERSPECIFIED` | `attach-saml` where `cfg.saml` does not name `issuer`, `audience`, `recipient`, `now`, and either `in-response-to` or an explicit `idp-initiated: true` (§2.2, RULED: 1397-a). **The caller's fault, not the token's** — so deliberately NOT `CXER4801`, which would send an operator to read the IdP's logs — and it carries no `[cause]`, because nothing in the document failed. The message names **every** missing key at once |

| `cx-err:CXER4814` | `E_SESSION_REPLAY` | the credential identified by `jti` has **already been presented** inside its validity window (§2.12, §3.2.1, RULED: 1405-a) — the SAML assertion `@ID`, an ID token's `jti`, a back-channel `logout_token`'s. It carries **no `[cause]`**: nothing in the document failed, and the document being valid is exactly what makes the second presentation an attack |
| `cx-err:CXER4815` | `E_SESSION_LINK_REFUSED` | an identity-link write the table refuses (§2.12, RULED: 1394-b): a value already linked to **another** principal (the link-table takeover), a **second** link of one kind without `multi-link`, an **email address** (`email` / `mail` / `upn` / `preferred-username` / `username`) with no opt-in, or an **unknown** kind. No write happens, and the message names which of the four it was |
| `cx-err:CXER4816` | `E_SESSION_REPLAY_OPTOUT_REFUSED` | `cfg.replay: false` over the per-process `mem://` store (§3.2.1, RULED: 1405-a). The **caller's** fault, so deliberately not `CXER4814`, and it carries no `[cause]` — name a durable `store`, or leave the table on |

`CXER4800` is **reserved** as the band's `E_SESSION_*` anchor (unused this revision,
held for a future generic session fault). `CXER4817–CXER4849` are **unallocated**
(reserved for the band; e.g. a future step-up / re-authentication flow, §13).

**Shared/core codes session surfaces (not in its band):** `cx-err:CXER0271`
(capability denial on the JWKS fetch, §5); `cx-err:CXER0260` (cancellation, §4.5);
`cx-err:CXER0108` never raised (the session is closeable, §2.1). **Inherited faults
(propagate as-is, not remapped):** the **`crypto` JWT verify** fault wrapped inside
`CXER4801` (its own `CXER37xx` band, per [`crypto.md`](../stdlib/crypto.md) §5);
**`net` transport faults** from the JWKS fetch (`CXER45xx`, via `crypto`/`http`);
**`authz`** denials (`CXER48xx` in its own band — the PEP's, §6, never session's).

session owns **identity-session** faults only; it raises **no** authorization fault
(that is `authz`'s, §6) and **no** transport/crypto fault (those are inherited,
above) — the band stays thin, matching the thin module.

## §9. Implementation notes (non-normative) — composing crypto + http + journal

| session surface | Building block | Note |
|---|---|---|
| `attach`/`attach-token` token verify | `[$crypto:jwt-verify $token $cfg]` ([`crypto.md`](../stdlib/crypto.md) §3.10) | the **only** crypto. The **JWKS fetch** is `crypto`'s `jwks-fetch` (§3.10), gated by `net`; **key rotation is `oidc`'s** — the one bounded re-fetch on an unknown `kid` ([`oidc.md`](../stdlib/oidc.md) §5.1, RULED: 1405-a §3) — and **nothing caches a key set**: `crypto` GETs and parses, `oidc` holds no cache (O-3), and this module takes `cfg.jwks` as a value (§5) |
| token read from request | `[$http:header $req 'Authorization']` (`http` §3.4) + `Bearer ` strip | latin-1 header value, single header; obs-fold already rejected by `http` |
| TLS precondition (§2.4) | inspect the carrying `[$http:serve]` listener's bind scheme (`tls://`) or a gateway TLS-attested marker | session reads the posture; it never wraps TLS |
| session store (server-held state) | a [`store`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md)-backed document table, `mem://` by default, named by `cfg.store` (§3.1) as a URL or an open `[store]` handle ([`xap_module.md`](../xap/xap_module.md) §14.1/§22.7) | documents at `session/<tenant>/<id>` carry the binding, the mirrored-attach client set, `established`, `exp`/`now`/`leeway`, the claim-set and the CSRF secret; indexes are content-addressed **aliases** — `sid/<id>` (the bare-id locator), `subject/<tenant>/<principal>` (the §2.7 default session), `name/<tenant>/<principal>/<name>`, `client/<client-id>`, `token/<sha256-hex>`; the pending table (§3.2) is `pending/<state>`. `touch` rewrites the document's last-seen |
| tenant partition (N-SESSION-2) | every key is tenant-prefixed; on `cx-store://` the XSP-AUTH tenant of the store connection scopes what a worker may read at all | the partition stays **structural**, now as a namespace rather than a per-worker map: a reader that names `tenant` never forms another tenant's key, so it cannot resolve that tenant's session even holding its id |
| mirrored attach under two writers | re-read `subject/<tenant>/<principal>` after writing it; the loser **adopts** the winner's session and deletes its orphan | the alias plane is LWW single-writer ([`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) §6.2), so two replicas attaching one subject at the same instant can both mint. The session documents are content-addressed and never conflict; the subject alias is the only race, and it resolves to the §2.7 invariant — same subject, same session — with **no** new consistency machinery |
| opaque session id (§2.8) + CSRF token (§2.9) | ≥128-bit CSPRNG via `cx-stdlib/crypto` random bytes → base64url | the id is the cookie value + store key; the CSRF token is a sibling secret held in the session record (not `HttpOnly`-restricted on the wire — the front-end reads it) |
| session/CSRF cookie wire | `cx-platform/http` `Set-Cookie`/`Cookie` (de)serialization (`http` §3.4) | session chooses the attributes (`HttpOnly; Secure; SameSite; __Host-`); http serializes; `from-cookie` parses the named cookie out of the request |
| `csrf-verify` compare | `cx-stdlib/crypto` constant-time `bytes` compare | gated on the session's `via=cookie`; a `via=bearer` session is a no-op pass (N-SESSION-7) |
| expiry / reaping (§4.3) | lazy `exp` check on access; `[$session:reap $cfg $now]` (§3.2) for the scheduled sweep | no required timer; the sweep bounds a durable table's growth, it does not decide validity. Client-reap is the transport's heartbeat, independent of session reap |
| attach/detach audit events (§4.4) | emit into `cx-platform/journal` `[$journal:append …]` | no-op when no journal context; session does not own the log |
| `session-lost` read-model (§2.7) | expose `clients` + last-seen | the predicate itself is `authz`'s signed library ([`xap_module.md`](../xap/xap_module.md) §22.8), not here |

Spec is implementation-agnostic; only surface + guarantees are normative. The
tenant-prefixed key space is what makes the tenant hard partition (N-SESSION-2)
structural rather than checked: a tenant-scoped reader has no key for another
tenant's sessions to form to begin with, and on a served store the connection's
own XSP-AUTH tenant bounds what it may read at all ([`xap_module.md`](../xap/xap_module.md)
§22.6/§22.7).

## §10. Conformance fixtures (to author on graduation)

Hermetic, loopback-only (a test IdP signing a JWT with a local key; a literal JWKS
key-set so most fixtures need **no** `net`). **Every matrix ✅ has ≥1 positive
fixture; every justified ❌ a negative fixture.**

Positives: a valid token → `attach` mints a `[session]` bound to the mapped
`(principal, tenant)`; `principal`/`tenant`/`valid`/`claims` read back the binding;
`map-claims` is **pure** (same claim-set → same `(principal, tenant)`, no IdP);
**`of` on an attached request returns the `[session]` value**, **`of` on an
unattached request returns absence (empty node-set), NOT `null` and NOT an error**
(§2.5); **mirrored attach** — a second `attach` for the **same** subject adds a
`[client]` to the **same** session (not a new one) and `clients` lists both in
order; **session survives client death** — `detach-client` (or a transport drop)
removes one client, the session stays `"attached"` at one and then **zero** clients,
and a re-attach lands on the **same** live session; `detach` tears the whole session
down (terminal `"detached"`), idempotent; `touch` updates last-seen; `[?with-open]`
auto-`detach`; **literal JWKS attach is capability-free** (no `net` grant needed);
attach/detach **emit journal events** carrying `:actor`/`:tenant`/client-id (when a
journal context is present).

**Cookie transport (§2.8):** a valid token → `attach-cookie` mints a `[session]` bound
to the mapped `(principal,tenant)` **and** returns a `Set-Cookie` carrying an **opaque id
(NOT the raw token)** with the default `HttpOnly; Secure; SameSite=Lax; __Host-cxsid`
flags; **`from-cookie` on a request carrying that cookie returns the same `[session]`**,
and **`from-cookie` with no/unknown/expired cookie returns absence (empty), NOT `null`
and NOT an error**; `rotate` mints a **new** id (old id no longer resolves) while
`principal`/`tenant` are **unchanged** (binding immutable); `detach` emits a **clearing
`Set-Cookie`** (`Max-Age=0`) and the old id no longer resolves; a browser cookie client
and a Bearer agent **mirror-attach to the same session** (§2.7) with distinct `via`
markers.

**CSRF (§2.9):** a cookie-authenticated state-changing intent with a **matching** CSRF
token (in `X-CSRF-Token`) → `csrf-verify` **passes** (returns the `[session]`); the
`csrf-token` read returns the embeddable token; rotation re-issues it (old token no
longer verifies). **Bearer-exempt:** a Bearer-authenticated session → `csrf-verify` is a
**no-op pass** even with **no** CSRF token present (N-SESSION-7), and a request carrying
both a cookie and a Bearer token is treated as cookie-auth (CSRF required).

Negatives: bad-signature / expired (`exp` past) / wrong-`aud` / wrong-`iss` /
malformed token → **`CXER4801` carrying the verbatim `crypto` JWT fault**;
claim-set with no resolvable tenant → `CXER4802`; with no resolvable principal →
`CXER4803`; op on an **expired** session (token window lapsed) → `CXER4804` +
`valid=false`; op on a **detached** session → `CXER4804`; **mirrored attach
resolving to a different `(principal, tenant)`** → **`CXER4805`** (binding immutable,
no silent re-key); **non-TLS attach** without `allow-insecure` → **`CXER4806`**;
**Enterprise SAML (§2.2, `attach-saml`):** the corpus's canonical signed SAML
Response and a literal key set (so this path, too, needs **no** `net`) →
`attach-saml` mints a `[session]` bound to the mapped `(principal, tenant)`,
with a multi-valued IdP attribute read back off the claim-set as a
**sequence**. Negatives, each proving **no session is minted**: a
`Conditions/@NotOnOrAfter` already past; an `AudienceRestriction` that does
not include the configured audience; an **unsigned** assertion, refused by
`verify` before anything else runs. All three surface as **`CXER4801`
carrying the saml fault in `[cause]`** — the expiry and conditions code
(`CXER5406`) and the missing-signature code (`CXER5401`) respectively — and a
case records the wrapped pair, code and cause code together, so the parity
with the JWT path is pinned rather than asserted. These pin the fail-closed
pipeline, not just the mapping: the refusal must come from the FIRST failing
step, and `of` on the same client must still answer absence.

**The strict SAML login (§2.2, RULED: 1397-a)** adds a set of arms in the
**signed-Assertion-only** shape — the one most identity providers send, and
the one the corpus had none of. The under-configured `cfg.saml` that used to
mint a session is `CXER4813` with no `[cause]`, and a case reads the
diagnostic back to pin that it names **every** missing key at once; an
explicit `idp-initiated: true` mints where a bare missing `in-response-to`
refuses; and the four document-shape refusals the strict flag reaches — a
missing `Conditions/@NotOnOrAfter`, a bearer confirmation with no data, a
confirmation with no `Recipient`, and an `idp-initiated` document that
answers a request — each record the wrapped pair, `CXER4801` over the
`CXER54xx`, together with the `destination`-on-an-unsigned-`Response`
refusal. Two positive arms, SP-initiated and IdP-initiated, prove the
strictness refuses **misconfiguration** and not logins.

**`attach` with no `Authorization` token** → `CXER4807` (and contrast: `of` with no
token → **absence**, not a fault); **JWKS fetch with no `net` grant** → `CXER0271`
naming the IdP host:port; `[?timeout]` cancellation mid-attach → inner `CXER0260`
(no half-session established). Inherited transport negatives (JWKS host unreachable
`CXER45xx`) exercised through `net`/`crypto`. **Cookie/CSRF negatives:** a
cookie-authenticated state-changing intent with **no** CSRF token → **`CXER4808`**; with
a **wrong** CSRF token → **`CXER4809`** (and contrast a *matching* token → pass);
`attach-cookie` over a **non-TLS** request without `allow-insecure` → **`CXER4810`**; a
cookie config dropping `HttpOnly` or setting `SameSite=None` without
`allow-cross-site-cookie` → **`CXER4811`**.

## §11. Graduation checklist (executor → user G3)

- [ ] **Governance registry** ([`governance.md`](../process/governance.md) §9.6):
      add `CXER4800–CXER4849 | cx-platform/session | spec/03-approved/platform/session.md` (the
      next free block above http's `CXER4525–4543`); re-run the band scan (confirm
      no overlap with http's band or `authz`'s allocation).
- [ ] **Module index + count.** Add a `session` row to
      [`spec/03-approved/stdlib/README.md`](../stdlib/README.md) §3 (Tier-B) and bump the
      module count by **+1 on the then-current count** (order-independent with the
      other in-review XAP modules — `bus`/`journal`/`authz`/`xap` — and with
      `net`/`fp`/`http`; each graduation applies +1 to whatever the count is then).
      Add `'cx-platform/session'` to the skeleton test
      (`vcx/tests/stdlib_skeleton_test.v`) bundled-name list + bump its assert.
- [ ] **Add the stub / real bodies** for the full §3 surface:
      `attach`/`attach-token`/**`attach-cookie`**/`detach`/`detach-client`/`touch`;
      `of`/`by-id`/`by-client`/**`from-cookie`**; `principal`/`tenant`/`clients`/`valid`/
      `claims`/`map-claims`; **`set-cookie`/`clear-cookie`/`rotate`/`csrf-token`/
      `csrf-verify`** (the cookie + CSRF surface, §3.5).
- [ ] **Cookie/CSRF dependencies:** confirm `cx-platform/http` exposes `Set-Cookie`/`Cookie`
      header (de)serialization (incl. `__Host-` prefix attributes) for `set-cookie`/
      `from-cookie` to compose (§2.8), and that `cx-stdlib/crypto` exposes CSPRNG bytes
      (opaque id + CSRF token, §9) and a constant-time `bytes` compare (`csrf-verify`,
      §2.9). The cookie adapter adds **no new capability** (server-held state only, §5).
- [ ] Confirm session's reliance on the §0 in-review amendments survived their G3
      (the **`crypto` JWT/JWKS amendment** — hard dependency; the four-channel model
      incl. **absence-vs-fault**; `[?try]` retirement; `CXER0260` cancellation;
      orthogonality-guard home).
- [ ] **`cx-stdlib/crypto` JWT/JWKS amendment must graduate first** (hard dependency
      — `attach` is meaningless without it) — as must **`cx-platform/http`** (transport)
      and **`cx-platform/net`** (capability layer).
- [ ] Coordinate with **`cx-stdlib/authz`** ([`authz.md`](../stdlib/authz.md)):
      confirm the PEP reads `[$session:principal]`/`[$session:tenant]` as its
      actor/tenant inputs (§6), and that the `session-lost` incapacity predicate
      ([`xap_module.md`](../xap/xap_module.md) §22.8) folds over this module's `clients`/last-seen
      read-model.
- [ ] Coordinate with **`cx-platform/journal`**: attach/detach event shape (§4.4) +
      no-op-without-context behavior.
- [ ] Author §10 fixtures; wire into the gate.
- [ ] Validate repo-relative cross-references render (note: several siblings —
      `crypto.md` (which absorbed the former `stdlib_crypto_jwt_amendment.md`),
      `authz.md`, `xap.md` — were in-review when this was authored; all have
      since landed beside this spec).
- [ ] Move `spec/02-inprogress/xap/session.md` → `spec/03-approved/platform/session.md`
      (user-only).

## §12. Module-count reconciliation (normative for the count; no edits made here)

This section states how `session` affects the module count; per Rule G3 it makes
**no edits**.

`session` is one of the **five new thin XAP modules** ([`xap_module.md`](../xap/xap_module.md) §25.1) —
a genuine **+1** to the bundled-name surface at its graduation (unlike `http`, which
was already a bundled name and is a *reconciliation*; [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md)
§12). It is **not yet bundled** (absent from the skeleton test's expected list
today), so at graduation it adds its name to
`vcx/tests/stdlib_skeleton_test.v`'s list **and** bumps that test's assert by 1,
and adds a README §3 Tier-B row + bumps the README intro/frozen-surface counts — all
+1 on whatever the count is at that moment (order-independent with the other XAP
modules and the in-review `net`/`fp`). **No edits are made by this draft** (G3) — the
graduation PR (§11) applies them.

## §13. Noted future revision — step-up / re-authentication (NOT this revision)

**Step-up authentication** (forcing a fresh, higher-assurance re-auth — a second factor,
a recent-login check — before a high-risk intent, surfaced via the OIDC `acr`/`amr`
claims) is a **noted future revision**, not in v1. The v1 hook that makes it cheap to
add later already exists: `rotate` (§2.8.4) re-keys the session id + CSRF token on a
privilege change, so a step-up flow would (a) drive an IdP re-auth (the IdP's job, §1),
(b) re-`attach`/`attach-cookie` with the elevated token, and (c) `rotate`. What v1 does
**not** do is *orchestrate* the IdP step-up handshake or carry an `acr`/`amr` policy
gate — that is the integration's / a future revision's concern, reserving
`CXER4813–CXER4849` (§8; `CXER4812` was allocated to `attach-guest`'s
anonymous-refused, §2.11/GA-1). v1 ships the **session-fixation** half
(rotate-on-elevation) without the IdP-flow half.

---

## §14. Integration map — what `session` owes each module, and what it refuses

This section RESTATES the rows of [`composition.md`](composition.md) §2 that
name `session`, and `composition.md` §2 is normative for every relation below.

| Module | Owes | Refuses | Carrier | Rows |
|---|---|---|---|---|
| [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) | `sso` → `session`: the grant names as a session's authority basis | decide anything or hold policy — that module decides nothing and holds no policy, and there is no metrics subsystem | in-process | S-21 |

### Review questions — RESOLVED (user G3, 2026-06-07)

**All resolved (a) as drafted:** (1) a no-token `attach` faults `CXER4807` while `of` returns absence — keep the act-vs-query split; (2) the Bearer→live-session mechanism stays impl-internal (the cookie path is already settled to an opaque server-issued id); (3) the `session-lost` *predicate* stays in `authz`'s one signed library, session exposes only the `clients`/last-seen read-model; (4) CSRF uses the **synchronizer-token** pattern (server-stored, constant-time); (5) the session cookie defaults to `SameSite=Lax` with `Strict` available via `cookie-same-site`. Rationale for each below.


1. **`attach` no-token: fault vs absence (`CXER4807` vs empty).** This draft makes
   the **affirmative `attach`** raise `CXER4807` when no `Authorization` token is
   present, while **`of`** returns absence (§2.5/§3.2) — the split being "`of` is a
   *query* (no token = not-yet-authenticated = absence), `attach` is an *act* (you
   asked to attach but gave nothing = a usage fault)." (a) **Keep the split** (a
   no-token `attach` is a fault; callers gate on `of` first) — *recommended*, it
   keeps `attach` an unambiguous affirmative and reserves the absence channel for the
   query path, matching `http`'s "an affirmative op faults; the inspect path flows."
   (b) Make `attach` *also* return absence on no-token (drop `CXER4807`) — simpler
   one-call pipelines but conflates "you didn't authenticate" with "you called attach
   wrong," and weakens the §2.5 no-conflation guard. **Recommend (a).**

2. **`of` (Bearer) resolution mechanism — token re-verify vs opaque session id.** §3.3
   leaves *how* a **Bearer** request maps to its live session impl-internal (re-verify
   the bearer token each request, or carry an opaque server-issued session id). (Note:
   the **cookie** transport is now settled — `from-cookie` resolves via the opaque
   server-issued session id, §2.8; this question is only about the Bearer path.) (a)
   **Leave the Bearer mechanism impl-internal** (this draft) — *recommended*; the surface
   guarantee ("`of` → the `[session]` or absence") is stable either way, and pinning it
   now pre-empts the `authz`/`xap` pipeline design. (b) Mandate re-verify-per-request
   (stateless-ish, no server session id) — strong revocation story but taxes every
   request with a crypto verify and complicates mirrored-attach client tracking. (c)
   Mandate an opaque session id for Bearer too (header-carried) — cheap per-request and
   symmetric with the cookie path, but loses Bearer's stateless-verify option.
   **Recommend (a)** and let the `xap` pipeline spec settle it.

4. **CSRF pattern — synchronizer-token (this draft) vs double-submit-cookie.** §2.9
   adopts the **synchronizer-token** pattern (server-stored CSRF secret, constant-time
   compared) over stateless double-submit. (a) **Synchronizer-token** (this draft) —
   *recommended*; session already holds server-side state (§2.1), so the authoritative
   CSRF copy lives where a forger cannot write it, defeating subdomain cookie-injection
   that breaks double-submit (§2.9 justification); zero extra infra here. (b)
   Double-submit-cookie — stateless and simpler for a stateless backend, but session is
   *not* stateless (it holds the session store), and double-submit's read-the-cookie
   assumption fails under cookie-tossing / sibling-subdomain injection. **Recommend (a).**

5. **CSRF `SameSite` default — `Lax` (this draft) vs `Strict`.** §2.8 defaults the
   session cookie to `SameSite=Lax`. (a) **`Lax`** (this draft) — *recommended*; it
   blocks cross-site state-changing requests (the CSRF vector) while preserving
   top-level link-in UX (a user following a link into the app stays logged in), and the
   synchronizer token (§2.9) is the actual guarantee regardless. (b) **`Strict`** —
   marginally stronger (withholds the cookie even on top-level inbound navigation) but
   breaks the common "click a link in an email → land logged-in" flow; offered as a
   per-deployment opt (`cookie-same-site`), recommended for pure-API origins.
   **Recommend (a)** with `Strict` available by config.

3. **`session-lost` read-model ownership.** §2.7/§9 put the `clients`+last-seen
   *read-model* here and the `session-lost` *predicate* in `authz`'s signed library
   ([`xap_module.md`](../xap/xap_module.md) §22.8). Confirm that division at G3 — (a) **as drafted**
   (session exposes data, authz owns the predicate) — *recommended*, it keeps the
   safety-critical predicate in the one signed/vetted library per `xap.md` §22.8 and
   session thin. (b) Move the predicate evaluation into session — rejected: it would
   split the incapacity-predicate trusted surface across two modules, against
   `xap.md` §22.8's "one signed library." **Recommend (a).**
