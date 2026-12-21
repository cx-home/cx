# `cx-platform/sso` — the enterprise-SSO deployment surface: mountable handler verbs

```cx
[module-meta name=sso ring=2 tier=D status=current
  [standard ref='OpenID Connect Core 1.0' title='Authorization Code Flow, ID Token validation']
  [standard ref='RFC 6749' title='The OAuth 2.0 Authorization Framework']
  [standard ref='RFC 7636' title='Proof Key for Code Exchange by OAuth Public Clients']
  [standard ref='RFC 7009' title='OAuth 2.0 Token Revocation']
  [standard ref='RFC 7523' title='JWT Profile for OAuth 2.0 Client Authentication']
  [standard ref='RFC 8628' title='OAuth 2.0 Device Authorization Grant']
  [standard ref='OpenID Connect Front-Channel Logout 1.0' title='Front-channel logout']
  [standard ref='OpenID Connect Back-Channel Logout 1.0' title='Back-channel logout']
  [standard ref='SAML 2.0 Bindings' title='HTTP POST binding, HTTP Redirect binding, RelayState']
  [standard ref='SAML 2.0 Profiles' title='Web Browser SSO, Single Logout']
  [standard ref='SAML 2.0 Metadata' title='md:EntityDescriptor']
  [standard ref='XML Signature Syntax and Processing' title='enveloped signature, exclusive canonicalization']
  [standard ref='RFC 7644' title='System for Cross-domain Identity Management: Protocol']
  [standard ref='RFC 7643' title='System for Cross-domain Identity Management: Core Schema']
  [standard ref='RFC 6750' title='The OAuth 2.0 Authorization Framework: Bearer Token Usage']
  [standard ref='RFC 6265' title='HTTP State Management Mechanism']]
```

**Status:** Approved 2026-09-11 (G3 delegated to Fable by the owner
2026-09-09; the owner may send it back on #1354), **revised 2026-09-12 to the
enterprise bar** (RULED: 1394-b; the owner reads this revision before the
branch merges — OL-2). Authored for epic S issue #1394 (S7); recorded before
any implementation, the method RULED 1085-a fixed for every new module.

The decisions this document realizes are **RULED: 1394-a** — the shape (a
module of mountable handler verbs plus one graded in-tree deployment) — and
**RULED: 1394-b** — the completion of that surface for an enterprise security
review. It carries the two logout rows **1409-b** scheduled here, the
`sid`→session binding of #1407 row 4, **1402-b**'s SAML binding layer,
**1405-a**'s replay defense, **1406-b**'s SCIM remainder, **1410-b**'s
configuration-time certificate check, and **1292-a**'s bridge sessions.

### How to read this document

Every section is normative. A sentence or block marked *(illustrative)* is an
example and binds nothing.

Each route, invariant and rule carries a **phase**:

| Phase | Meaning |
|---|---|
| **P1** | landed — the module, corpus, deployment and interop rows on this branch implement it today |
| **P2** | specified here, implemented after the owner's read — the order is `crypto:xml-sign` → saml's emitters signed → the in-tree identity provider mints live assertions → the sso routes → the interop rows |

A P2 sentence is as normative as a P1 one; it is not yet honored, and §13
names every one of them in one table so nothing is honored by accident.

---

## §1. Scope

`cx-platform/sso` is **the half of enterprise SSO that receives a request**.
[`oidc`](../stdlib/oidc.md) is a relying party with no callback, [`saml`](../stdlib/saml.md) is a
service provider with no Assertion Consumer Service, [`scim`](../stdlib/scim.md) is
provisioning semantics with no route, and [`session`](session.md) holds the
result of a login that nothing starts. Each of those four deferred its
transport half correctly and in isolation; this module is the remainder they
left, written once.

It is a module of **mountable handler verbs**. Every verb takes the
[`code.md`](../core/code.md) §10.3.3 `[request …]` and a `$cfg::map`, and
answers a §10.3.3 `[response …]`. It therefore mounts unchanged on a
`[?http-service]` `[resource]` (§10.3.2), on [`http`](http.md)'s
`serve`/`respond` loop, and on the XAP host's route surface (#1292) — one
request/response shape, so a handler verb runs on all of them.

The point of that shape, and the reason 1394-a chose it over a
`cx sso serve` subcommand, is that **the graded in-tree deployment and the
customer's deployment are the same code**. `examples/platform/sso/deployment/`
mounts every verb in this module on its own `[?http-service]`, and
`make test-sso-interop-lane` drives that deployment over real sockets from a
second process. A customer copies the file.

### §1.1. Boundaries — what this module does not own, and who does

These are **ownership rows, not deferrals**. Nothing below is scheduled to
move here, and a trigger would be meaningless: the work is somewhere else on
purpose.

| Not owned here | Owned by | The boundary, stated |
|---|---|---|
| **The identity provider** | the customer's IdP, integrated | `xap.md` §22.1 is unchanged: the IdP is **integrated, never built**. `scripts/sso_interop/idp.cx` is a test double for the interop step and is not part of this module or of any deployment. |
| **Credential verification** | [`oidc`](../stdlib/oidc.md) and [`saml`](../stdlib/saml.md) | An ID token is verified by `oidc:complete` / `validate-id-token`; an assertion by `saml:verify → assertion → validate → claims`. This module reaches both **through** a `session:attach-*` verb that runs them in-path, so no route ever holds an unverified claim set (§1.2, N-SESSION-1). |
| **Authorization policy** | [`authz`](authz.md) | Who may do what is a `[$authz:check]` at the PEP. This module maps claims to **grant names** (§3.10) and hands them over; it decides nothing. |
| **Provisioning semantics** | [`scim`](../stdlib/scim.md) | Schemas, filters, patch, projection, pagination and the wire error object are scim's (C-1). This module is the **mount** — the routes, the bearer guard, and the store the resources live in. |
| **XML signature production** | [`crypto`](../stdlib/crypto.md) | `crypto:xml-sign` (P2, RULED: 1394-b) is the signer. `saml` stays a verify core (S-6); its emitters call crypto's signer. Nothing in this module produces or checks a signature itself. |
| **The SAML and OIDC wire codecs** | [`saml`](../stdlib/saml.md) §3.2/§3.3 and [`oidc`](../stdlib/oidc.md) §3 | `acs-decode`, `redirect-encode`/`-decode`, `authn-request`, the Single Logout trio, `begin`/`complete`/`refresh`/`client-credentials` — all pure, all theirs. This module parks, routes, binds and audits. |
| **Rate-limit mechanism** | `code.md` §10.2.5 `[?rate-limit]` | The **bounds** are normative here (§3.7); the token bucket is the runtime's. A second implementation inside a handler would be private state nothing could observe. |
| **The session record itself** | [`session`](session.md) | Cookie transport, CSRF synchronizer, the store seam, the pending table, the replay table, `map-claims`. This module supplies the policy values and reads the records back. |

### §1.2. Invariants

These hold across every route, every tenant and every phase. An
implementation that cannot hold one of them is wrong, not configurable.

1. **No second query parser.** An `application/x-www-form-urlencoded` body
   **is** a query string; `url:query-parse` reads it (RULED: 1394-a rider 3).
   No parser is written here and none is added to the listener. **P1**
2. **No verb attaches a claim set it did not verify.** N-SESSION-1 holds
   across this module: every login path goes through a `session:attach-*`
   verb that runs the verification in-path (§6.1). **P1**
3. **No fail-open switch on any guard.** There is no `cfg` key that turns off
   the bearer check, the `return-to` allow-list, the body ceiling, the replay
   table, the tenant check or the rate limits. An operator reaching for one
   during an outage is the failure mode these exist for. **P1**
4. **A new session id at every attach.** `callback`, `acs`, `token`, a
   completed `device` poll, and every step-up re-authentication mint a
   **fresh** session id; no identifier a client held before the login is ever
   promoted to an authenticated one. This is the session-fixation invariant,
   and it is why a login always answers a `Set-Cookie` and never reuses one.
   **P2** (session mints the id; the routes must not carry one across)
5. **No unaudited break-glass.** A local login path exists only when the
   deployment configured one, and **every** use — admitted or refused —
   writes a journal entry with the actor, the authority basis, the reason the
   operator supplied and the session it minted (§3.12). A break-glass path
   that is not audited is refused at configuration, not at use. **P2**
6. **Every refusal is answered, never raised** — except the two that are not
   request-shaped (§2.2). **P1**
7. **Every decision is a record.** Login, refusal, logout, revocation,
   rotation, metadata refresh, linking and break-glass each write one journal
   entry (§3.13). Nothing in this module reports only to a log line. **P2**
8. **No credential is ever written to a record.** Not the bearer, the
   authorization code, the assertion bytes, the ID token, the client secret,
   the CSRF token or the session cookie value. A session id appears in a
   record only as its hash (§3.13). **P2**

### §1.3. Deferred, with the trigger that reopens each

A deferral with no trigger is a gap pretending to be a decision. Each row
below names the condition that makes it work, and nothing else is deferred.

| Deferred | Trigger that reopens it |
|---|---|
| **PAR / JAR / DPoP / FAPI** (RFC 9126, RFC 9101, RFC 9449, the FAPI profiles) | the first FAPI-profile tenant |
| **ID-token encryption (JWE)** | the first tenant that will not send a plaintext ID token over TLS — the mirror of `saml.md` §1.1's XML-Encryption trigger |
| **SAML Artifact binding** | the first tenant that cannot POST (an artifact resolution service is a back-channel SOAP call; every named IdP does POST) |
| **WS-Federation** | the first tenant that can do neither SAML nor OIDC — ADFS does both, which is why this is not scheduled |
| **Kerberos / Integrated Windows Authentication** | the first on-network single-sign-on requirement (a desktop-trust mechanism, not a web one) |
| **CIBA** (Client-Initiated Backchannel Authentication) | the first decoupled-authentication tenant |
| **A session-cookie-bearing SCIM route** | none foreseen. SCIM is machine-to-machine and the guard is a bearer, deliberately: a provisioning endpoint reachable with a browser cookie is a CSRF surface. |
| **A metadata *signature* verifier** | the first federation deployment. Inherited from `saml.md` §1.1 (RULED: 1402-a) — the trust anchor for a metadata signer is a federation concept; single-tenant Entra / Okta / Ping / ADFS deployments obtain the document from an administrator over TLS. |

Everything the previous revision of this document deferred — SP-initiated
SAML, Single Logout, rate limiting, and the offline grading of the ACS accept
path — is **in** (RULED: 1394-b). Those were the enterprise features.

## §2. Conceptual model

### §2.1. A handler is a function from a request to a response

```cx
[?lib 'cx-platform/sso']
[$sso:login [request method=GET path='/login' [query-params [return-to '/invoices']]] $cfg]
```

answers

```cx
[response status=302
  [headers [header name='Location' value='https://idp.example/authorize?…&state=…']]]
```

There is no hidden state between the two halves of the dance and no
framework: the request goes in, a response comes out, and everything that
must survive the redirect is in the store `cfg.session.store` names.

That is what makes a login **fixturable**. `conformance/platform/sso.cxd`
constructs `[request …]` values as literals and reads the `[response …]`
back, so the CSRF, replay, expiry, open-redirect, smuggling and bearer-timing
refusals are graded offline, at the same purity the rest of the corpus runs
at. Only the legs that genuinely dial need the interop step's second process.

### §2.2. Refusals are answered, never raised

A mounted handler that raises a fault gets a `500` and an opaque body
(code.md §10.3.6 `CXER0165`). That is the wrong answer for every refusal in
this module: a replayed `state` is a `400` with a code an operator can grep,
not an internal error.

So **every request-shaped refusal is a `[response …]`** whose body carries
the `[err …]`, and carries `errs=:permit` — the one spelling (RULED: CO-2)
by which a refusal crosses an effect boundary **deliberately** rather than
silently. That rule exists because a generator must not report success while
its output carries refusals as data; here the refusal **is** the answer, and
saying so on the response is how the boundary can tell the two apart:

```cx
[response status=400 errs=:permit
  [body [err code=cx-err:CXER6001
         message='E_SSO_STATE_NOT_PENDING: the callback state names no takeable pending request']]]
```

The two exceptions are exactly the two that are not request-shaped:

- **`bearer-ok`** returns an `[err …]` **value**, because that is what
  `[auth EXPR]` consumes (code.md §10.3.2): the service turns it into the
  `401`/`CXER0161` §10.3.6 mandates. Returning a `[response]` there would be
  a second, private 401.
- **A `cfg` that cannot serve the route** is `CXER6006` raised as a fault,
  because it is the deployment's own defect and an operator must see it at
  the first request rather than as a `400` a tenant reports.

### §2.3. The parked request, and why it is not in a session

[`oidc.md`](../stdlib/oidc.md) §2.1 told the caller to persist the authorization
request "in the session" across the IdP redirect. There **is** no session
before login (`session.md` §4.1: no ambient session, and all attach paths
require a proof), so the instruction could not be followed with the shipped
stdlib. #1395 answered it: a **pending-request table in the same store the
sessions live in**, keyed by the `state` `pending-put` answers,
**single-use** (the take deletes) and **TTL-bounded** by `cfg.pending-ttl`
(default 10m — the OAuth 2.1 §4.1.2 authorization-code lifetime).

This module is that table's only consumer, and it uses it for four things:

1. the OIDC authorization request between `login` and `callback`,
2. the `return-to` the user asked for before being sent to the IdP —
   parked **with** the request, never carried on the wire, which is why the
   open-redirect surface here is one allow-list check on one value (§7.2)
   rather than a parameter an attacker supplies,
3. the SAML `AuthnRequest` id between `saml-login` and `acs`, whose key
   **is** the `RelayState` that rides the wire (RULED: 1402-b — RelayState is
   a key, never a URL), and **P2**
4. the device-authorization request between `device-begin` and
   `device-poll`, keyed by the device code. **P2**

### §2.4. One refusal band for the login, the specific cause one level down

A relying party catches **one** band per layer:

| Layer | Band | Reaches the operator as |
|---|---|---|
| the request's shape, the allow-lists, the guards, tenancy, linking, rotation, break-glass | `sso`'s `CXER6000–6099` | the `[response]` body, or the `[auth]` err |
| the credential's verification | `session`'s `CXER4801` | with the `oidc` `CXER53xx` or `saml` `CXER54xx` verbatim in `[cause]` |
| the deployment's own misconfiguration of a login | `session`'s `CXER4813` | naming every missing key at once |
| a replayed assertion or logout token | `session`'s `CXER4814` (RULED: 1405-a) | the replay table's refusal, not re-coded here |
| the SAML binding layer | `saml`'s `CXER5415` / `CXER5416` (RULED: 1402-b) | verbatim |
| a rate-limited route | the core `CXER0151` with `retry-after=` | from `[?rate-limit]` at the mount |
| a capability denial | the core `CXER0271` | verbatim from the effect point, never remapped |

Nothing in this module re-codes a fault from a module below it. A
`CXER5305` state mismatch inside `oidc:complete` arrives here as
`CXER4801 [cause [err CXER5305]]` and is answered `400` with that value
intact.

### §2.5. A tenant is a configuration, selected before anything else runs

One deployment serves many tenants. A **tenant** is a named record carrying
its own IdP configuration, its own claims→grants map, its own provisioning
policy, its own link table partition and its own break-glass policy. It is
selected from the request (§3.1) **before any credential is read**, because
every subsequent check — issuer, audience, allowed `tid`, recipient, the
link table — is a check *against that tenant's* configuration and is
meaningless without it.

`session`'s tenant is a hard partition (`session.md` §2.3/§4.2); this
module's tenant selection is what decides which partition a login lands in.
The two are the same word for the same thing, deliberately: a tenant here
becomes `cfg.session.tenant` there.

### §2.6. An identity link is the only thing that makes two logins one person

A person reaches one deployment as an OIDC `(iss, sub)` today, as a SAML
persistent `NameID` after the customer moves to SAML, and as a SCIM
`externalId` in the directory that provisioned them. Those are three opaque
strings from three protocols. **An identity link is the row that says they
name one principal** (§3.8).

Two properties make it a security object rather than a lookup table:

- a link row is written **only** by a provisioning act or an operator act,
  never by a login — a login reads it; and
- an email address is **never** an identifier. An IdP that lets a subject set
  an unverified `email` claim would otherwise be an account-takeover tool.

### §2.7. A service identity is a directory object, not a special case

An agent, a CLI and a batch job authenticate as themselves. A **service
identity** is provisioned by SCIM like a person (RFC 7643 `userType`), holds
grants like a person, appears in the operator view like a person, and is
deprovisioned by setting `active:false` like a person. `token` (client
credentials, §6.5) and `device` (§6.6) mint sessions for one. "What did the
agent do last Tuesday" is then a fold over one actor (RULED: 1292-a), because
the agent **is** an actor and not a mode of one.

### §2.8. An operator record is the view; there is no operator subsystem

Everything an operator needs to see is already a record somewhere: sessions
in the session store, IdP keys and their certificate windows in the tenant
configuration, pending requests in the pending table, refusals and rotations
in the journal. The operator verbs (§5.6) **answer those records**; the view
is CXPath over them. Metrics are the same records counted — this module
introduces no metrics subsystem, no counter registry and no second store.

### §2.9. A rotation window is two valid values and a deadline

Every secret and key this deployment holds — the client secret, the
`private_key_jwt` key, the SP signing key, the SP encryption key, the SCIM
bearer, and the IdP's own signing keys as they roll — has a **rotation
window** in which **two** values are valid: the active one and its
successor. Verification accepts both; production presents `active`;
publication (SP metadata, the SP JWKS) carries both. At the deadline the old
value is retired and a record is written.

Rotation without a window is an outage: a key replaced instantaneously
rejects every message already in flight signed with the old one. That is why
a rotation with no overlap on a **verification** key is refused (`CXER6010`)
rather than performed.

## §3. Enterprise model

This section is what "enterprise-usable" means for this module, stated so it
can be graded. §3.15's interop matrix is its grader.

### §3.1. Multi-tenant: one deployment, many tenants, one selection order

`cfg.tenants` is a map from tenant id to a `[tenant …]` record. A request
selects exactly one, in **this order**, and the order is normative:

1. **Host** — the authority of the deployment's **external base URL** for
   this request (§3.5), matched against each tenant's `hosts` list. First,
   because it is a value the deployment published and, behind a trusted
   proxy, one a client cannot choose.
2. **Path prefix** — a leading segment, matched against each tenant's
   `path-prefix`. Second, because it is also published, but a single host
   serving many tenants by path is the weaker of the two published forms.
3. **`login_hint` domain** — the domain part of a `login_hint` query
   parameter, matched against each tenant's `domains` list. Last, and
   **only on `login` and `saml-login`**: it is user-supplied, so it may
   choose which IdP a user is *sent* to, and it may never choose which
   tenant's configuration a *returning* credential is checked against.

Rules:

- A **callback, ACS, token, device-poll, logout or SLO** request selects by
  host and path prefix only. Its tenant is otherwise taken from the parked
  request (`login`/`saml-login`/`device-begin` recorded it), which is the
  authoritative answer: the tenant that started a login is the tenant that
  finishes it.
- Two rules selecting **different** tenants is `CXER6008`. Never a
  precedence silently applied — a host and a path prefix that disagree is a
  misconfiguration and reads as one.
- No rule matching selects `cfg.default-tenant` when the deployment set one,
  and is `CXER6008` otherwise. There is no implicit single-tenant mode; a
  single-tenant deployment names one tenant and makes it the default.
- A tenant selected for a returning credential whose parked request named a
  **different** tenant is `CXER6008` — the tenant-confusion refusal (§7.6).

**P2.**

### §3.2. Per-tenant IdP configuration, and Entra's templated issuer

A `[tenant …]` record carries its own IdP configuration: *(illustrative
shape; the normative keys are the table below it)*

```
[tenant acme
  [hosts 'acme.example.com'] [path-prefix '/t/acme'] [domains 'acme.com' 'acme.co.uk']
  [oidc [oidc-config …] [client-auth method=:private-key-jwt …]
        [allowed-tids '9188040d-…' 'c0ffee01-…']]
  [saml [sp …] [idp entity-id='https://sts.windows.net/…/' [keys …]] [allow-sha1 false]]
  [provisioning :scim-only]
  [claims-map …]
  [step-up …]
  [break-glass …]]
```

| Key | Default | Meaning |
|---|---|---|
| `hosts` | `()` | the authorities this tenant answers on (§3.1 rule 1) |
| `path-prefix` | — (unset) | the leading path segment this tenant answers under (§3.1 rule 2) |
| `domains` | `()` | the `login_hint` domains that route to this tenant (§3.1 rule 3) |
| `oidc` | — (unset) | the `[oidc-config]`, the `[client-auth]`, and `allowed-tids` |
| `saml` | — (unset) | the `[sp]`, the IdP entity id and keys, the reader bounds, `allow-sha1` |
| `provisioning` | `:scim-only` | §3.9 |
| `claims-map` | — (unset) | §3.10 |
| `step-up` | `()` | §3.6 |
| `break-glass` | — (unset, OFF) | §3.12 |
| `allowed-tids` | `()` | the Entra directory ids this tenant admits — see below |
| `metadata` | — (unset) | the URLs §3.3 refreshes from, and the schedule |
| `rotation` | `{}` | §3.4 |

**Entra's templated issuer is the classic multi-tenant breach, and it is
refused at configuration.** Microsoft Entra ID's multi-tenant discovery
document publishes

```
"issuer": "https://login.microsoftonline.com/{tenantid}/v2.0"
```

— a **template**, not an issuer. A relying party that compares an ID token's
`iss` against that literal string rejects every real token; one that skips
the comparison because the literal never matches accepts a token minted for
**any** Entra directory in the world, which is the breach. The rule here:

1. When a tenant's OIDC issuer contains the `{tenantid}` placeholder, the
   `tid` claim of the presented ID token is substituted into the template and
   the result **MUST** equal the token's `iss`, byte for byte.
2. The `tid` **MUST** appear in that tenant's `allowed-tids`.
3. A tenant whose issuer carries the placeholder and whose `allowed-tids` is
   **empty** is `CXER6006` — raised at the first request, not silently
   permissive. There is no "allow any directory" spelling.
4. A `tid` that fails either check is `CXER6008` (the tenant the credential
   names is not a tenant this deployment serves), audited with the `tid`.

The same substitution rule applies to any provider whose discovery document
publishes a templated issuer; Entra is the named consumer.

**P2.**

### §3.3. Configuration from IdP metadata, with scheduled refresh and two-key rollover

A deployment is configured **from the IdP's own metadata**, not from values
typed twice:

- **SAML** — `saml:metadata` over the IdP's `md:EntityDescriptor`
  (RULED: 1402-a) yields the SSO and SLO endpoints, their bindings, and each
  `KeyDescriptor`'s certificate with its `NotBefore`/`NotAfter`
  (`crypto:certificate-validity`).
- **OIDC** — `oidc:discover` yields the issuer, the endpoints, the JWKS URI
  and the advertised capabilities (`end_session_endpoint`,
  `revocation_endpoint`, `device_authorization_endpoint`,
  `authorization_response_iss_parameter_supported`).

Normative rules:

1. **At boot and on a schedule.** `cfg.metadata-refresh` (default `24h`) per
   tenant; `refresh-metadata` (§5.6) forces one. A refresh failure leaves the
   previous configuration in place and writes a record — a network blip must
   not deconfigure a live deployment.
2. **Two signing keys valid during rollover.** Keys found in a refresh are
   **added** to the tenant's active set. A key that disappears from metadata
   is retained for `cfg.key-retire-after` (default `7d`) and then dropped,
   with a record. This is what makes an IdP-side key roll invisible to users:
   assertions signed with either key verify for the whole window.
3. **Certificate windows are refused at import** (RULED: 1410-b). An expired
   or not-yet-valid certificate is **not configured** — `CXER6009`, naming
   the certificate and its window. Inside 30 days of expiry the import
   succeeds and carries a `[warning]` child. `saml:verify` stays pure and
   clock-free; the check lives where the certificate is read.
4. **A refresh never changes identity.** A document whose `entityID` (SAML)
   or `issuer` (OIDC) differs from the configured one is `CXER6009` and is
   **not** adopted. This is the metadata-poisoning refusal (§7.5): an
   attacker who can serve the metadata URL must not be able to repoint the
   deployment at their own IdP.
5. **The metadata URL is the one an administrator configured**, fetched over
   TLS, and is never taken from a field inside a document this deployment
   fetched.
6. **JWKS rotation re-fetches once** (RULED: 1405-a): a key selection failing
   with `CXER3714` re-fetches the JWKS one time and retries; a second miss is
   the refusal. That behavior is `oidc`'s; this module persists the refreshed
   set onto the tenant's configuration so the next request does not re-fetch.

**P2.**

### §3.4. Rotation with dual validity, for every secret and key

Each rotatable value carries `[rotation active=… next=… overlap=… not-after=…]`.
`rotate` (§5.6) sets `next` and opens the window; the deadline retires
`active`. Every rotation — begun and completed — writes a record (§3.13).

| Value | During the window |
|---|---|
| **client secret** | the deployment presents `active`; `next` is presented only after the IdP confirms it holds both. Rotating the presented value before the IdP does is the outage this ordering prevents. |
| **`private_key_jwt` key** | assertions are signed with `active`; the SP's published JWKS carries **both** public keys, so the IdP accepts either |
| **SP signing key** | the `AuthnRequest`, `LogoutRequest` and SP metadata are signed with `active`; SP metadata publishes both certificates with `use="signing"` (P2 — it needs `crypto:xml-sign`) |
| **SP encryption key** | SP metadata publishes both with `use="encryption"`; decryption tries **both**, in `active`-first order |
| **SCIM bearer** | `bearer-ok` compares the presented token against **both**, each in constant time, with the same total work either way (§7.9) |
| **IdP signing keys** | §3.3 rule 2 — added by refresh, retired after `key-retire-after` |

Refusals: a rotation with no overlap on a value this deployment **verifies**
against is `CXER6010`; one that would retire the last valid value is
`CXER6010`; one naming a value already past `not-after` is `CXER6010`.
Rotation of a value the deployment only **presents** (the client secret) may
name a zero overlap, because the IdP, not this deployment, holds both.

**P2.**

### §3.5. Reverse-proxy awareness: one external base URL, one trusted-proxy list

Enterprise deployments sit behind a load balancer or an ingress. The URLs
this module must get right — `redirect_uri`, the ACS URL, the SP entity id,
the SLO endpoints and every URL in published metadata — are the URLs the
**browser** sees, not the ones the listener bound.

- `cfg.external-base-url` is the authority and scheme every generated URL is
  built from. When the deployment is behind a proxy it is **required**;
  absent, the listener's own view is used and a deployment that is in fact
  proxied will publish URLs that do not resolve.
- `cfg.trusted-proxies` is a list of addresses and CIDR ranges.
  `X-Forwarded-Proto`, `X-Forwarded-Host` and `X-Forwarded-For` are read
  **only** when the immediate peer is in that list, and then only the
  **last** hop of each — the hop the trusted proxy itself wrote. Values from
  an untrusted peer are **ignored entirely**, not sanitized and not merged.
- An `external-base-url` whose scheme is not `https`, without
  `cfg.session.allow-insecure`, is `CXER6006`: a `__Host-` cookie cannot be
  issued over plaintext, so the login could not stick and the deployment must
  learn that at boot.
- The **client address** the rate limits (§3.7) and the audit records (§3.13)
  key on is the last `X-Forwarded-For` hop from a trusted proxy, else the
  peer address. A deployment that trusts the wrong proxy rate-limits every
  user as one client, which is why the list is explicit.

**P2.**

### §3.6. Cookie policy and session policy

**Cookies.** `session` owns the transport (`session.md` §2.8); this module
pins the values a login deployment must use, and they are not opts:

| Directive | Value | Why it is not configurable down |
|---|---|---|
| name | `__Host-` prefixed (`__Host-cxsid`) | the prefix binds the cookie to the exact host with `Path=/`, no `Domain` — a sibling subdomain cannot set or overwrite it |
| `Secure` | on | the credential never crosses plaintext (§2.4 of session, N-SESSION-3) |
| `HttpOnly` | on | an XSS bug cannot read the session id |
| `SameSite` | `Lax` | the callback and the ACS are **top-level navigations**, which `Lax` permits and `Strict` would break; the CSRF synchronizer (`session.md` §2.9) is the actual CSRF defense and is still required |
| `Path` | `/` | forced by the `__Host-` prefix |

The CSRF companion cookie is readable by script and `__Host-` prefixed too.
A login answers **two** `Set-Cookie` header fields and the listener
**repeats** rather than folds them (RFC 6265 §3, §7.10). **P1.**

**Sessions.** Per tenant, with defaults:

| Policy | Default | Rule |
|---|---|---|
| fixation | — | a **new** session id at every attach (§1.2 invariant 4); no identifier survives a login |
| `idle-ttl` | `30m` | no request on the session within the window retires it |
| `absolute-ttl` | `12h` | the session ends at `created + absolute-ttl` however active it is |
| effective expiry | — | the **earliest** of: the credential's `exp`, the IdP's SAML `SessionNotOnOrAfter` (projected as `exp` by RULED 1404-a), `idle-ttl` and `absolute-ttl` |
| `max-sessions-per-principal` | `10` | a new attach past the bound **retires the oldest** and records it; it does not refuse the login, because refusing locks a person out of the deployment by opening tabs |
| `step-up` | `()` | §3.6.1 |

**P2** for idle, absolute, the concurrency bound and step-up; the effective
expiry from `exp` is **P1** through session.

#### §3.6.1. Step-up per resource, and the re-authentication path

`tenant.step-up` is a list of `[step-up over=<CXPath or path prefix>
acr=<value> max-age=<duration>]` rows. When a request selects a resource a
row names and the session's `acr` does not satisfy it, or the session's
`auth_time` is older than `max-age`, the deployment re-authenticates rather
than refusing:

- **OIDC** — a fresh `login` carrying `acr_values` = the required `acr` and
  `max_age` = the row's, with the current return-to parked. `oidc`'s
  `validate-id-token` checks the returned `acr` against the request
  (RULED 1409-b row "acr/amr policy").
- **SAML** — a fresh `saml-login` whose `AuthnRequest` carries
  `ForceAuthn="true"` and a `RequestedAuthnContext` naming the required class
  (`saml:authn-request` `opts.force-authn`, RULED: 1402-b).

The return leg mints a **new** session id (invariant 4), records the elevated
`acr` and the new `auth_time`, and writes a `step-up-completed` record. An
IdP that answers with an `acr` weaker than the one requested is **not**
accepted — the re-authentication failed, and the resource stays refused by
`authz`, which is where the decision belongs.

**P2.**

### §3.7. Rate limits are normative in the deployment template

`[?rate-limit]` (code.md §10.2.5) at the mount is the mechanism; these are
the bounds. **A deployment template that does not carry them is not the
graded deployment** — the interop step reads the template and fails the row
when a route is unmounted or unbounded.

| Route | `max` | `per` | keyed by |
|---|---|---|---|
| `login`, `saml-login` | 30 | `1m` | client address + tenant |
| `callback`, `acs` | 60 | `1m` | client address + tenant |
| `token` | 60 | `1m` | client id |
| `device-begin` | 10 | `1m` | client address + tenant |
| `device-poll` | 1 | the advertised `interval` (default `5s`) | the device code — RFC 8628 `slow_down`, enforced here as `CXER6011` |
| `logout`, `slo`, `front-channel-logout`, `back-channel-logout` | 60 | `1m` | client address |
| the SCIM route set | 120 | `1m` | the presented bearer's identity |
| `bearer-ok` **refusals** | 10 | `1m` | client address |
| the operator verbs | 30 | `1m` | the operator's principal |
| `metadata`, `health`, `ready` | 600 | `1m` | client address |

Two notes that are part of the rule. The `bearer-ok` **refusal** row is what
makes a bearer brute force cost more than it earns; it is keyed on refusals,
not requests, so a busy correct integration is never throttled. And a
rate-limited route answers the core `CXER0151` with `retry-after=` — this
module does not re-code it, and does not hide it behind a `404`.

**P2.**

### §3.8. Identity linking: three identifiers, one principal, one table

| Protocol | The identifier | Never |
|---|---|---|
| OIDC | `(iss, sub)` — both, because `sub` is unique **per issuer** | `email`, `preferred_username`, `upn` |
| SAML | the persistent `NameID` with its `Format` and `NameQualifier`; when the IdP emits `unspecified`, the attribute named by `tenant.saml.name-id-attribute` | `NameID` of format `transient` (it changes per login by definition), `emailAddress` |
| SCIM | `externalId` — the directory's own id for the resource | `userName` (mutable) |

The link table lives in the session store, partitioned by tenant:
`sso:link:<tenant>:<kind>:<value>` → the principal id, with the reverse index
`sso:principal:<tenant>:<principal>` → the set of that principal's links.

Normative rules — these are the link-table-takeover defense (§7.7):

1. **A login never writes a link row.** It reads one. Writes come from a SCIM
   provisioning act, an operator act, or a JIT login under `:jit` (§3.9) —
   all three of which are themselves recorded.
2. **A link value already bound to a principal may not be re-bound** to a
   second one: `CXER6013`, no write, audited with both principals.
3. **A principal may hold at most one link of each kind** unless the tenant
   sets `multi-link: true` (the two-IdPs-of-one-protocol case). A second is
   `CXER6013`.
4. **Matching by email address is refused**, everywhere, with no opt-in.
5. **Unlinking is an operator act**, audited, and it does not delete the
   principal.
6. A verified login whose identifier resolves to **no** link row is §3.9's
   decision, not an error of this table.

**P2.**

### §3.9. JIT versus SCIM-only, per tenant, default SCIM-only

`tenant.provisioning` is `:scim-only` (default) or `:jit`.

- **`:scim-only`** — a verified login whose identifier is in no link row is
  refused with `CXER6012`, and the refusal writes a record naming the
  identifier and the tenant so an operator can provision it. It is **not** a
  silent create. This is the default because the directory, not the IdP
  assertion, is the enterprise's record of who exists; a deployment that
  creates a principal on first login has moved that decision to whoever
  controls the IdP.
- **`:jit`** — the login creates the directory resource and its link row in
  one act, attributed to the IdP that asserted it, and the claims→grants map
  (§3.10) decides its grants. A `:jit` tenant **must** set
  `jit-default-grants` explicitly; the empty sequence is a valid value and
  means "a principal with no grants". Omitting the key is `CXER6006`, so a
  JIT tenant can never inherit an administrative default by silence.

Either way, deprovisioning is SCIM's: `active:false` on the directory
resource revokes the principal's live sessions (§5.6 `revoke` is called with
the principal) and leaves the link rows in place, so a reactivation is the
same person rather than a new one.

**P2.**

### §3.10. Claims → grants, per tenant, as a value

The mapping from a verified claim set to the grant names `authz` reasons
about is a **per-tenant value**, evaluated by `session:map-claims`
(`session.md` §3.4) and handed to `authz` as the session's authority basis.
It is normative **here** because it is the point at which an enterprise's
directory groups become this deployment's permissions.

*(illustrative)*

```
[claims-map tenant=acme
  [grant when-claim=groups when-value='S-1-5-21-1004336348-1177238915-682003330-512' name=admin]
  [grant when-claim=roles  when-value='billing.read'  name=billing-read]
  [grant when-claim=acr    when-value='urn:oasis:names:tc:SAML:2.0:ac:classes:MultiFactor' name=step-up]
  [grant when-claim=tid    when-value='9188040d-6c67-4c5b-b112-36a304b66dad' name=home-tenant]]
```

Rules:

1. The map is a **value**, never code. A deployment that needs a computation
   writes a pure `[?def]` and names it in `tenant.claims-map-fn` — the same
   escape `session.md` §3.1 gives `tenant-map`/`principal-map` — and that
   function is pure, so the mapping is replayable in a fixture.
2. A claim value naming no `[grant]` row **contributes nothing** and is not
   an error. A directory has groups the deployment has never heard of; that
   is normal and must not refuse a login.
3. A `[grant]` naming a grant `authz` does not hold is `CXER6006` **at
   configuration**, not at login: a typo in a grant name must not be
   discovered as a silently under-privileged user.
4. **Group claims fail closed on an overage** (RULED: 1406-b). Entra omits
   `groups` and sends `_claim_names`/`_claim_sources` when a subject is in
   too many groups; `map-claims` answers `[groups-overage source=…]` and
   **no** `[groups]`, so no group-derived grant is issued. This module writes
   a `groups-overage` record so the operator sees *why* a login has fewer
   grants than expected, and the remedy — a directory read, or a reduced
   group set — is the deployment's.
5. The resulting grant set is recorded on the session and appears in the
   operator view (§3.14), so "why can this person do that" is answerable
   without re-running a login.

**P2** for the per-tenant map and the overage record; `map-claims` and the
overage behavior are **P1** in session.

### §3.11. Service identities are provisioned by SCIM

An agent is a directory object:

- SCIM creates it as a `User` with `userType` = `"service"` (RFC 7643
  §4.1.1), or as a `ServiceIdentity`-shaped resource when the IdP publishes
  one; its `externalId` is the link value, and for an OAuth client it is the
  **client id**.
- `token` (§6.5) resolves the authenticated client id through the same link
  table to that principal, so a service identity's grants come from the same
  claims→grants map and the same `authz` store a person's do.
- `active:false` deprovisions it and revokes its sessions, exactly as for a
  person. An agent that must be stopped is stopped in the directory, in one
  place, by the same operator action.
- A service identity **may not** be created by JIT, in any tenant: a machine
  credential that provisions its own principal on first use is a
  self-issuing authority.

**P2.**

### §3.12. Break-glass: default off, authz-gated, time-boxed, audited

An IdP outage that locks every operator out of a deployment is how
deployments grow unaudited back doors. So there is a local login path, and
every property of it is a refusal by default. *(illustrative shape)*

```
[break-glass enabled=true
  [principal 'ops-root']
  [credential [argon2id '$argon2id$v=19$…']]
  [window from=2026-09-12T00:00:00Z until=2026-09-19T00:00:00Z]
  [max-uses 3]
  [requires-grant 'sso.break-glass']
  [session-ttl 1h]]
```

| Rule | |
|---|---|
| **default OFF** | an absent `break-glass` record means the route answers `CXER6014` for every request; there is no build in which it is on by default |
| **authz-gated** | admission requires `[$authz:check]` against `requires-grant`, so break-glass is **inside** the PEP, not a way around it |
| **time-boxed** | a record with no `window`, or an unbounded one, is `CXER6014` at configuration; a use outside the window is `CXER6014` |
| **bounded uses** | `max-uses` within the window, then `CXER6014` |
| **reason required** | the request carries an operator-supplied reason string; without it, `CXER6014` |
| **audited** | every use *and every refusal* writes a record with the actor, the authority basis, the reason and the minted session's id hash (invariant 5) |
| **marked and short** | the minted session carries `[break-glass]`, gets `session-ttl` (default `1h`) as its absolute lifetime, and is shown as break-glass in the operator view |
| **hashed credential** | Argon2id via `crypto:password-hash`; a plaintext credential in a configuration is `CXER6014` |
| **no provisioning** | a break-glass login neither creates a directory object nor writes a link row |

**P2.**

### §3.13. Audit: every decision is a record

Each decision writes one `journal:append` entry on the `sso` stream,
tenant-scoped, with the attribution map (`session.md` §4.4 — actor and
authority basis, the same shape an in-process emit writes, RULED: 1292-a).
The actor is the principal the decision is about — the event's `actor=` (an
operator verb) or `principal=` (a completed login) — and `sso:<tenant>`, the
module acting for the tenant, when it names neither (a login begun, a
refusal); the authority is the module's own audit basis,
`cx-platform/sso:audit` (`sso-230`; cx-home/cx-private#1729; RULED:
STREAM-1).

| Event | Carries |
|---|---|
| `login-begun` | tenant, route, protocol, the `state`/request id hash, client address, the `login_hint` domain when one selected the tenant |
| `login-completed` | tenant, principal, session id **hash**, `acr`, `auth_time`, the grant names issued, the identifier kind |
| `login-refused` | tenant, route, the `CXER` code, the identifier when one was reached (never the credential) |
| `step-up-required` / `step-up-completed` | the resource, the required `acr`, the achieved `acr` |
| `logout` / `slo-received` / `slo-sent` | tenant, session id hash, direction, whether the IdP was notified |
| `session-revoked` | who revoked, which sessions, why |
| `metadata-refreshed` | tenant, source URL, keys added and retired, each certificate's window, warnings |
| `rotation-begun` / `rotation-completed` | the value rotated, the window, the operator |
| `link-created` / `link-refused` | tenant, kind, the identifier, the principal(s) |
| `provisioning-refused` | tenant, the identifier, the policy that refused it |
| `replay-refused` | tenant, the `jti`, the route |
| `break-glass-used` | §3.12 |

**Never recorded** (invariant 8): the bearer, the authorization code, the
assertion XML, the ID token, the logout token, the client secret, the CSRF
token, the session cookie value. A session id appears only as a hash, so an
operator can correlate two records without holding a credential.

A deployment with no journal configured still serves; the records are then
the deployment's loss, and `ready` (§5.5) reports it, so "we had no audit
trail" is a condition the deployment can see rather than discover.

**P2.**

### §3.14. The operator view is a set of records

| The question | The records | Read by |
|---|---|---|
| which tenants and IdPs are configured, with which keys and windows | `refresh-metadata` with `dry-run: true` | CXPath over `[idp-record …]` |
| who is signed in, since when, with what grants | `list-sessions` | CXPath over `[session-record …]` |
| which rotations are open, and when they close | `rotate` with `dry-run: true` | CXPath over `[rotation-record …]` |
| how many logins, refusals, replays, overages | the `sso` journal stream | `journal:query` / `journal:since` with a CXPath |
| is this deployment serving, and is it configured | `health` / `ready` | the response body |

A `[session-record]` carries the session id **hash**, principal, tenant,
`via` (cookie / bearer / service / break-glass), created, last-seen,
expires, `acr`, the grant names, the client count and the break-glass mark.
It does not carry the session id, the cookie, or any token.

**P2.**

### §3.15. The interop matrix — the grader of "enterprise-usable"

The in-tree identity provider (`scripts/sso_interop/idp.cx`) is configured
into **four profiles**, drawn from each vendor's published metadata and
behavior. The interop step runs every row against every profile, over real
sockets, from a second process.

| Profile | What the profile reproduces |
|---|---|
| **Entra** | templated multi-tenant issuer with `{tenantid}`, `tid` claim, group **overage** via `_claim_names`/`_claim_sources`, SAML that signs the **Assertion only**, unsigned `AuthnRequest` accepted, SLO offered, `private_key_jwt`, device authorization |
| **Okta** | per-application **signed-request** toggle (both states graded), `private_key_jwt`, a **thin ID token** whose remaining claims sit behind UserInfo, SLO, device authorization |
| **Ping** | **signed requests required** (the common PingFederate template), SAML SLO both directions, OIDC with a conventional issuer |
| **ADFS** | SAML **and** OIDC from one server, `rsa-sha1` signing (the legacy field reality — accepted only under the per-tenant `allow-sha1` opt, RULED: 1410-a, logged at every use), SLO, no device authorization |

The matrix rows, per profile:

| Row | Entra | Okta | Ping | ADFS |
|---|---|---|---|---|
| `oidc-login` → `oidc-callback` (PKCE, `state`, `nonce`) | ✅ | ✅ | ✅ | ✅ |
| templated issuer + `tid` admitted / a foreign `tid` refused | ✅ | — | — | — |
| thin ID token completed through UserInfo | — | ✅ | — | — |
| `token` (client credentials, `private_key_jwt`) | ✅ | ✅ | ✅ | ✅ |
| `device-begin` → `device-poll` | ✅ | ✅ | ✅ | ❌ (not offered) |
| `saml-login` with an **unsigned** `AuthnRequest` | ✅ | ✅ | ❌ (refused by profile) | ✅ |
| `saml-login` with a **signed** `AuthnRequest` | ✅ | ✅ | ✅ | ✅ |
| `acs` **accept** — a live, correctly-dated signed assertion | ✅ | ✅ | ✅ | ✅ (`allow-sha1`) |
| `acs` replay refused (`CXER4814`) | ✅ | ✅ | ✅ | ✅ |
| `slo` IdP-initiated (POST and Redirect) → `LogoutResponse` | ✅ | ✅ | ✅ | ✅ |
| `slo` SP-initiated from `logout` | ✅ | ✅ | ✅ | ✅ |
| OIDC front-channel and back-channel logout | ✅ | ✅ | ✅ | ✅ |
| metadata **import** (endpoints, keys, windows) | ✅ | ✅ | ✅ | ✅ |
| metadata **publish** (SP descriptor the IdP re-imports) | ✅ | ✅ | ✅ | ✅ |
| key **rollover** — both keys verify inside the window | ✅ | ✅ | ✅ | ✅ |
| SCIM provisioning of a person and of a **service identity** | ✅ | ✅ | ✅ | ❌ (no SCIM) |
| claims → grants, including the **overage** fail-closed | ✅ | ✅ | ✅ | ✅ |

A `❌` row is a **profile fact**, not a gap here: ADFS publishes no SCIM
service provider and no device authorization endpoint, and a Ping template
that requires signed requests refuses an unsigned one by design. Each `❌`
row is still graded — as the refusal it should be.

**What this matrix does not claim.** It grades this module against four
faithful profiles, not against four vendors' production tenants. A
deployment against a real tenant still checks, by hand and once: the
administrator-supplied metadata URL, the `allowed-tids` list, the SP
certificate the IdP imported, the SCIM bearer, and the group-to-grant names.
Saying so is the point — a matrix that implied otherwise would be the
"graded against a stale fixture" failure this revision exists to end.

**P2** except the `deploy-*` rows named in §9.3, which are **P1**.

## §4. Agent model

### §4.1. Agents and CLIs are principals, and they log in

There is no "machine mode" in this module. An agent gets a session the same
way a person does, through one of two routes:

- **`token`** (§6.5) — OAuth 2.0 client credentials, authenticated with
  `client_secret_basic`/`_post`, `private_key_jwt` (RFC 7523) or
  `client_secret_jwt`, through `oidc:client-credentials`. It mints a session
  for a **service identity** (§3.11). This is the agent path of RULED 1292-a.
- **`device`** (§6.6) — the RFC 8628 device authorization grant.
  `device-begin` answers the user code and verification URL; `device-poll`
  completes and mints a session. This is how the terminal face and a CLI
  agent log a **person** in on a machine with no browser.

Both mint a fresh session id (invariant 4) and both answer a session that is
indistinguishable, to every consumer, from a browser login's — except in its
`via` and its grants.

**P2.**

### §4.2. A session carries scoped grants, and the scope is the grant set

The session's authority basis is the grant set §3.10 produced. An agent's
grants are narrower than a person's because its directory object is granted
less, not because a different code path serves it. `authz` attenuation
(`authz.md` §4.2) then makes a delegation from that session structurally
incapable of exceeding it.

A deployment that wants an agent to act **on behalf of** a person issues an
`authz` delegation from that person to the agent's principal; the agent's
session is still its own, and the record says both — the actor is the agent,
the authority basis names the delegation (`xap.md` §21.1's "what I did and
why", annotated with its authority basis).

**P2.**

### §4.3. Every act is attributed, and the audit folds per principal

Because an agent is a principal, "what did this agent do" is a fold over one
actor across the `sso` stream and the deployment's own journal — not a
grep. That is the whole of RULED 1292-a's second case, and it needs no
feature here beyond invariant 7: every decision is a record, and every record
carries an actor.

A bridge request with no session on a bound runtime answers **401** naming
the login route, never `403` (RULED: 1292-a); a bound runtime served without
a session configuration refuses **at boot**. Those are `xap`'s rows; this
module supplies the routes the 401 names.

**P2.**

### §4.4. The operator verbs project as agent tools, behind the PEP

The four operator verbs (§5.6) project into the agent tool set by the
ordinary mechanism (RULED: 1352): `[$xap:emits-of]` over the feature's act
and observe verbs, one `[tool …]` per verb, read-only for the observes,
destructive for the acts. Three rules make that safe:

1. **The PEP is not bypassed.** A projected tool call is an intent; it is
   admitted by `[$authz:check]` exactly as a human's click is, under the
   agent's own grants (§4.2). There is no tool path around the decision
   function (`xap.md` §4.2).
2. **The initiative ladder decides what needs a human** (`xap.md` §21.1).
   `list-sessions` and the `dry-run` forms of `refresh-metadata`/`rotate` are
   **observes** — safe at every rung. `revoke`, a live `refresh-metadata` and
   a live `rotate` are **acts**: at *turn-by-turn* and *semi-auto* the agent
   proposes and a person commits; at *full-auto* the agent commits and the
   handoff brief carries what it did with its authority basis. A deployment
   that has not set the dial gets turn-by-turn.
3. **A destructive operator act is never the only record of itself.** Every
   projected act writes the same §3.13 record a human's would, naming the
   agent as the actor.

**P2.**

### §4.5. An agent writing a deployment

An agent writing a deployment against this module needs four facts, and all
four are in the shapes rather than in prose:

1. **One signature.** Every route is `($request::element $cfg::map) → element`.
   There is no order in which they must be called, no handle to thread, and
   no initialization.
2. **One config.** The same `$cfg` goes to every route; a route ignores what
   it does not read. An agent cannot wire the OIDC half correctly and the
   SAML half wrongly, because there is one map.
3. **One refusal shape.** `[$http:status $r]` is the answer, and
   `$r/body/err@code` is why. An agent's error handling is one branch.
4. **The deployment is in the tree.** `examples/platform/sso/deployment/`
   mounts every verb and is graded over real sockets. An agent copies a file
   that is known to work rather than assembling one from a table.

**P1.**

## §5. Public surface

```
[?def login                scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def callback             scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def acs                  scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def metadata             scope=public pure   [returns element] ($cfg::map) ...]
[?def logout               scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def front-channel-logout scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def back-channel-logout  scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def scim-route           scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def bearer-ok            scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def form                 scope=public pure   [returns map]     ($request::element $cfg::map {}) ...]
[?def saml-login           scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def slo                  scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def token                scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def device-begin         scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def device-poll          scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def health               scope=public pure   [returns element] ($request::element $cfg::map) ...]
[?def ready                scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def list-sessions        scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def revoke               scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def refresh-metadata     scope=public impure [returns element] ($request::element $cfg::map) ...]
[?def rotate               scope=public impure [returns element] ($request::element $cfg::map) ...]
```

Twenty-one verbs: eighteen are routes, one is the `[auth]` guard they share
(`bearer-ok`), one is the form-body reader invariant 1 requires them all to
use (`form`), and one is pure metadata.

The last column names the cases **written** in
`conformance/platform/sso.cxd` today, not the reserved range each sits in:
§9.2 reserves the families, and a reserved id that names no case would make
this table a plan rather than a reading of the corpus.

| Verb | Ring | Phase | Cases |
|---|---|---|---|
| `login` | 2 | P1 | `sso-001`…`sso-004` |
| `callback` | 2 | P1 | `sso-005`…`sso-009` |
| `acs` | 2 | P1 | `sso-010`…`sso-016` |
| `metadata` | 1 | P1 | `sso-017`…`sso-019` |
| `logout` | 2 | P1 | `sso-034` |
| `front-channel-logout` | 2 | P1 | `sso-031` |
| `back-channel-logout` | 2 | P1 | `sso-032`, `sso-033` |
| `scim-route` | 2 | P1 | `sso-025`…`sso-030` |
| `bearer-ok` | 2 | P1 | `sso-020`…`sso-024` |
| `form` | 1 | P1 | `sso-035`, `sso-036` |
| `saml-login` | 2 | **P2** | `sso-180`…`sso-189` |
| `slo` | 2 | **P2** | `sso-190`…`sso-193` |
| `token` | 2 | **P2** | `sso-130`…`sso-134` |
| `device-begin` / `device-poll` | 2 | **P2** | `sso-140`…`sso-144` |
| `health` | 1 | **P2** | `sso-210`, `sso-211` |
| `ready` | 2 | **P2** | `sso-213`…`sso-217` |
| `list-sessions` | 2 | **P2** | `sso-170` |
| `revoke` | 2 | **P2** | `sso-171` |
| `refresh-metadata` | 2 | **P2** | `sso-172` |
| `rotate` | 2 | **P2** | `sso-173` |

### §5.1. Deployment config

One `$cfg::map`, built once per deployment and handed to every verb. Keys a
route does not read are ignored, so a deployment configures its SSO **once**
rather than per route.

| Key | Default | Phase | Meaning |
|---|---|---|---|
| `config` | — (required by the OIDC routes) | P1 | the `[oidc-config …]` value ([`oidc.md`](../stdlib/oidc.md) §3.1) — provider metadata plus this client's identity. In a multi-tenant deployment it is the tenant's (§3.2) and this key is the default tenant's |
| `client-auth` | `[client-auth method=:none]` | P1 | how the token, revocation and client-credentials endpoints are authenticated ([`oidc.md`](../stdlib/oidc.md) §3.4) |
| `now` | — (required by every impure route) | P1 | the instant every check runs against. Supplied rather than read, so a whole login replays in a fixture |
| `session` | `{}` | P1 | the [`session`](session.md) §3.1 config: `store`, `pending-ttl`, `issuer`, `audience`, `jwks`, `leeway`, `tenant`, `replay`, the cookie keys, `saml` |
| `return-to-allow` | `('/')` | P1 | the path prefixes a parked `return-to` may name. A value outside it → `CXER6002` (§7.2) |
| `return-to` | `'/'` | P1 | where `callback`/`acs` redirect when the request parked none |
| `sp` | — (required by `metadata`) | P1 | the `[sp …]` element `saml:sp-metadata` renders ([`saml.md`](../stdlib/saml.md) §3.1) |
| `saml-keys` | `()` | P1 | the IdP signing keys `acs` verifies the assertion against |
| `scim-token` | — (required by the SCIM routes) | P1 | the bearer `bearer-ok` compares against, in constant time (§7.9). **Absent is not open**: every SCIM request is then `CXER6004` |
| `directory` | `cfg.session.store` | P1 | the store the SCIM route set reads and writes provisioned resources in |
| `max-body-bytes` | `1048576` | P1 | the ceiling on a form body, enforced **before** base64 decoding (§7.3) → `CXER6003` |
| `revoke` | `true` | P1 | RFC 7009 revocation on `logout` when the provider advertises `revocation_endpoint` (§6.4) |
| `post-logout-redirect-uri` | — (unset) | P1 | passed to `oidc:logout-url` |
| `tenants` | `{}` | **P2** | tenant id → `[tenant …]` (§3.2) |
| `default-tenant` | — (unset) | **P2** | the tenant selected when no rule matches (§3.1) |
| `external-base-url` | — (unset) | **P2** | the scheme + authority every generated URL is built from (§3.5) |
| `trusted-proxies` | `()` | **P2** | the addresses and CIDRs whose `X-Forwarded-*` are read (§3.5) |
| `metadata-refresh` | `24h` | **P2** | the IdP-metadata refresh interval (§3.3) |
| `key-retire-after` | `7d` | **P2** | how long a key that has left metadata stays valid (§3.3) |
| `idle-ttl` | `30m` | **P2** | §3.6 |
| `absolute-ttl` | `12h` | **P2** | §3.6 |
| `max-sessions-per-principal` | `10` | **P2** | §3.6 |
| `journal` | — (unset) | **P2** | the journal the audit records are appended to (§3.13); unset means no audit trail, and `ready` says so |
| `operator-grant` | `'sso.operate'` | **P2** | the `authz` grant the operator verbs require (§5.6) |

**`cfg.session.store` must be a HANDLE, not a `mem://` URL, whenever
anything must survive from one request to the next.** `[$store:open "mem://"]`
answers a **new, private** store on every call — measured, not assumed — so a
route that opened one per request would file the `(iss, sid)` binding into a
store the next request cannot see, and provision a SCIM resource nobody can
read back. [`session`](session.md) gets away with the URL because its own
native half caches the handle per URL inside the process, and CX has no
module-level state with which to do the same. A durable URL (`file://`,
`cx-store://`) does share across opens, so it is the one spelling that works
either way; the handle works for all of them, and is what
`examples/platform/sso/deployment/` passes.

### §5.2. The OIDC pair — `login` and `callback`

*(illustrative)*

```
[$sso:login [request method=GET path='/auth/login'
              [query-params [return-to '/invoices']]] $cfg]
→ [response status=302 [headers [header name='Location' value='https://idp…&state=…']]]

[$sso:callback [request method=GET path='/auth/callback'
                 [query-params [code '…'] [state '…']]] $cfg]
→ [response status=302 [headers [header name='Location' value='/invoices']
                                [header name='Set-Cookie' value='__Host-cxsid=…']
                                [header name='Set-Cookie' value='__Host-cx-csrf=…']]]
```

Semantics are §6.1. **P1** for the pair; the tenant selection that precedes
both, and the step-up parameters `login` passes through, are **P2**.

### §5.3. The SAML routes — `saml-login`, `acs`, `metadata`, `slo`

*(illustrative)*

```
[$sso:saml-login [request method=GET path='/saml/login'
                   [query-params [return-to '/invoices']]] $cfg]
→ [response status=302 [headers [header name='Location'
     value='https://idp…/sso?SAMLRequest=…&RelayState=…']]]

[$sso:slo [request method=POST path='/saml/slo'
            [headers [header name='Content-Type' value='application/x-www-form-urlencoded']]
            [body 'SAMLRequest=…&RelayState=…']] $cfg]
→ [response status=302 [headers [header name='Location'
     value='https://idp…/slo?SAMLResponse=…']
                                [header name='Set-Cookie' value='__Host-cxsid=; Max-Age=0']]]
```

`acs` and `metadata` are unchanged from **P1**; `saml-login` and `slo` are
**P2**. Semantics are §6.2 and §6.3.

### §5.4. The machine routes — `token` and `device`

*(illustrative)*

```
[$sso:token [request method=POST path='/auth/token'
              [body 'grant_type=client_credentials&scope=orders.read']] $cfg]
→ [response status=200 [body [session-issued [session …] [expires-in 3600]]]]

[$sso:device-begin [request method=POST path='/auth/device'] $cfg]
→ [response status=200 [body [device-authorization
     user-code='WDJB-MJHT' verification-uri='https://idp…/device'
     verification-uri-complete='https://idp…/device?user_code=WDJB-MJHT'
     interval=5 expires-in=600 device-code-ref='…']]]

[$sso:device-poll [request method=POST path='/auth/device/poll'
                    [body 'device_code_ref=…']] $cfg]
→ [response status=202 [body [device-pending]]]        ; still waiting
→ [response status=200 [body [session-issued [session …]]]]  ; authorized
```

**The device code never leaves this deployment.** `device-begin` parks the
provider's `device_code` in the pending table and answers an opaque
`device-code-ref`; `device-poll` takes it by that reference. A CLI that
holds the provider's own device code could poll the provider directly and
bypass every policy this module applies — the tenant check, the link table,
the rate limit and the audit record.

`device-pending` is a **`202` value, not a refusal**: waiting is the normal
state of a device flow, and a code that means "not yet" must not be caught by
error handling. A poll inside the advertised `interval` is `CXER6011` (RFC
8628 `slow_down`); an expired or denied authorization is `oidc`'s own
`CXER53xx`, answered `400` and not re-coded.

**P2.** Semantics are §6.5 and §6.6.

### §5.5. The deployment routes — `health` and `ready`

Both are **capability-free** and neither reads a credential; they exist for a
load balancer and for an operator.

- **`health`** — pure. Answers `200` with `[health ok=true]` when the process
  is serving. It reads no store, dials nothing and depends on no tenant, so
  a load balancer removing a node never depends on an IdP being reachable.
- **`ready`** — answers `200` with `[ready ok=true [tenant …]…]` when every
  configured tenant has a usable IdP configuration (metadata imported,
  at least one unexpired signing key, the store reachable), and `503` with
  `[ready ok=false [reason …]…]` otherwise. The reasons are named: no
  metadata yet, every key expired, the store unreachable, **no journal
  configured** (§3.13).

Neither route ever carries a tenant's secrets, a key, or a count that would
let an unauthenticated caller size the deployment.

**P2.**

### §5.6. The operator verbs

All four sit behind `[$authz:check]` against `cfg.operator-grant`, are
rate-limited per operator principal (§3.7), and write a record (§3.13). A
denial is `authz`'s `[deny]` rendered `403` — not an sso code, because the
decision was not this module's.

| Verb | Method + path | Answers |
|---|---|---|
| `list-sessions` | `GET /operator/sessions?principal=&tenant=&via=` | `[sessions [session-record …]…]` (§3.14) |
| `revoke` | `POST /operator/revoke` naming a session id, a principal, or a tenant | detaches each, answers `[revoked count=…]`, records who and why |
| `refresh-metadata` | `POST /operator/refresh-metadata` naming a tenant (or all), `dry-run` optional | `[idp-record …]` per IdP with keys, windows and warnings; `CXER6009` on an identity change or an expired certificate |
| `rotate` | `POST /operator/rotate` naming the value, the successor and the overlap, `dry-run` optional | `[rotation-record …]`; `CXER6010` on a window that is not one |

`revoke` is the deprovisioning hook: SCIM setting `active:false` on a
directory resource calls it with that principal, so a directory action and an
operator action retire sessions through one path.

**P2.**

### §5.7. `form` — the one body reader

```
[?def form scope=public pure [returns map] ($request::element $cfg::map {}) ...]
```

`[$url:query-parse]` over the request's body text, because an
`application/x-www-form-urlencoded` body **is** a query string (invariant 1).
It refuses a body past `cfg.max-body-bytes` with `CXER6003` and a non-string
body with `CXER6000`, and it is the **only** place in this module that reads
a body. A deployment that wants the raw octets calls `[$http:body-bytes]`
itself; nothing here hand-rolls a second decoder, and nothing is added to the
listener. **P1.**

### §5.8. Verbs that are deliberately absent

- **`mount`** — `[resource]` children are directive syntax, not values
  (code.md §10.3.2); a verb that "returns the routes" could not be spliced
  into a service and would be a shape with no consumer. The deployment
  writes the `[resource]` lines, and they are readable.
- **`session-of`** — [`session`](session.md) `of` / `from-cookie` already
  resolve a session from a request. A wrapper here would be a second name
  for one thing.
- **`csrf`** — `session:csrf-token` / `csrf-verify` are the synchronizer
  (session.md §2.9) and apply to every route a deployment writes, not only
  these.
- **`metrics`** — the records are the metrics (§2.8). A counter registry
  would be a second store of the same truth, and the one that goes stale.

## §6. Semantics

### §6.1. The OIDC login, end to end

**`login`** reads an optional `return-to` query parameter and checks it
against `cfg.return-to-allow` **before it reads any config of its own**, so
the cheapest refusal is also the earliest. It then selects the tenant (§3.1),
runs `[$oidc:begin …]` — which generates `state`, `nonce` and the PKCE
verifier together, so none can be omitted — and parks

```
[sso-login state=… tenant=… return-to=… [auth-request …]]
```

via `[$session:pending-put … $cfg.session]`, answering a `302` to the
authorization URL.

Two things about that parked value are load-bearing.

**The `state` the row is keyed by is the `state` on the URL** — one value,
generated once, in one place. `pending-put` mints a key only when the parked
element carries none; when it carries a `state`, that **is** the key
([`session.md`](session.md) §3.2). A second key minted here would leave the
callback carrying one value while the parked request held another, and
`oidc:complete`'s own state check — the one that runs before the code is
spent — would refuse every legitimate login.

**The `return-to` rides the wrapper, not the `[auth-request …]`**, so what
reaches `oidc:complete` on the way back is the *unmodified* value `begin`
minted. The wrapper is also why the `return-to` never appears on the wire at
all (§7.2), and it is where the **tenant** is recorded so the callback cannot
be steered to a different one (§7.6).

**`callback`** — the return leg, in this order, refusing at the first step
that fails:

1. `state` present on the query string, else `CXER6000`.
2. `[$session:pending-take $state $cfg.session]` — **absence** (unknown,
   already taken, or past `pending-ttl`) is `CXER6001`. The three are one
   code deliberately (§6.7).
3. the parked tenant is compared with the tenant the request selects by host
   and path; a disagreement is `CXER6008`. **P2**
4. `[$session:attach-oidc …]` — the sixth attach path. It runs
   `oidc:complete` in-path; a fault arrives as `CXER4801` with the `oidc`
   code in `[cause]` and is answered `400`. The Entra templated-issuer and
   `tid` checks (§3.2) run here, on the verified claim set. **P2**
5. the ID token's `jti`, when present, is presented to
   `[$session:replay-claim …]` (RULED: 1405-a); a second presentation inside
   the window is `CXER4814`. **P2**
6. the identifier is resolved through the link table (§3.8); an unlinked
   identity is §3.9's decision. **P2**
7. the claims→grants map runs (§3.10) and the grants are recorded on the
   session. **P2**
8. the parked `return-to` is re-checked against `cfg.return-to-allow`
   (§7.2), because the allow-list may have narrowed since the park.
9. the `sid` claim, when the ID token carries one, is bound to the session
   id in the store (§6.7.1).
10. answers `302` to the `return-to` **with the session's `Set-Cookie`
    directives** on it — the ones `attach-oidc` returned, unmodified — and
    with a **new** session id (invariant 4).

**`session:attach-oidc` — the sixth attach path.** RULED: 1394-a rider 2,
normative for [`session.md`](session.md) §3.2:

```
[?def attach-oidc scope=public impure [returns element]
  ($config::element $request::element $callback::map $client-auth::element
   $now::datetime $cfg::map $client::map {}) ...]
```

It runs `[$oidc:complete …]` **in-path**, exactly as `attach-saml` runs the
saml pipeline, then `oidc:claims` and the **identical** mapping, binding and
mirror-attach every other path runs. An `oidc` fault is **wrapped** as
`CXER4801` carrying the `CXER53xx` verbatim in `[cause]`.

It answers `[oidc-attached [session …] [tokens …]]` — the `attach-xsp` shape
(`session.md` §2.10) — because the caller needs **both** halves: the session
to set a cookie from, and the tokens, whose `refresh` is what RFC 7009
revocation revokes at logout (§6.4). Returning only the session would have
made the revocation unimplementable without a second round trip to the
provider it is trying to revoke at. **Read the two children by name**, not by
a path step: `$att/session` steps *through* the session and answers its
first child.

Why it is a `session` verb and not an `sso` one: **no verb attaches a claim
set it did not verify** (invariant 2). If `sso` called `oidc:complete` and
then handed the claims to some `attach-claims`, that verb would be the one
entry point a fabricated claim set walks through — which is why
`attach-claims` was refused at #1360 and why it is not introduced here.

### §6.2. SP-initiated SAML: the request is parked, RelayState is the key

**`saml-login`** — the state machine, in order:

1. select the tenant (§3.1); `return-to` checked against
   `cfg.return-to-allow` first, as in `login`.
2. `[$saml:authn-request $tenant.saml $opts]` with `opts.id` drawn fresh and
   `opts.issue-instant` = `cfg.now`. When the resource needs a step-up
   (§3.6.1), `opts.force-authn` is `true` and the `RequestedAuthnContext`
   names the required class.
3. when the tenant's SP is configured `authn-requests-signed=true` — which is
   what Ping and federation deployments require, and what lets SP metadata
   say so truthfully — the request is signed with `crypto:xml-sign` through
   `saml`'s emitter. **P2, and it is the phase-2 dependency the rest of this
   section rests on.**
4. **park the request id**: `[$session:pending-put [sso-saml id=… tenant=…
   return-to=…] …]`, whose key is the `AuthnRequest` id.
5. `[$saml:redirect-encode …]` produces the `SAMLRequest` query string;
   **`RelayState` carries the parked key and nothing else** (RULED: 1402-b).
   It is ≤ 80 bytes by the binding spec's own limit, and it is opaque.
6. answer `302` to the IdP's SSO endpoint.

**`acs`** — in order:

1. the body is read with `form` (§5.7): a `POST`, an
   `application/x-www-form-urlencoded` body, within `cfg.max-body-bytes` —
   else `CXER6000` / `CXER6003`.
2. a field the body carries **twice** is `CXER6000` before either value is
   read — `url:query-parse` answers both as a sequence rather than choosing,
   and picking a side in a disagreement the deployment cannot see is the
   smuggling bet itself.
3. `[$saml:acs-decode …]` yields the `Response` octets and the `RelayState`
   (`CXER5415` on a bad base64, an over-long `RelayState` or a malformed
   body — `saml`'s code, not re-coded here). **P2**; today the route
   base64-decodes with `bytes` directly.
4. **`RelayState` is a key**: present, it is taken from the pending table,
   and one that names no parked row is `CXER6001`. The **parked**
   `return-to` is then checked against `cfg.return-to-allow` (§7.2). Absent,
   the response is the IdP-initiated shape and the redirect target is
   `cfg.return-to`; a tenant that does not permit IdP-initiated logins
   (`saml.idp-initiated: false`) refuses it with `CXER6000`. **P2** — today
   `RelayState` is treated as a path and allow-listed directly (§7.2), which
   is a weaker rule that the key rule strictly replaces.
5. `[$session:attach-saml …]` — strict with no opt-out (RULED: 1397-a),
   refusing an under-configured `cfg.session.saml` with `CXER4813` before
   running anything, and binding `in-response-to` to the parked
   `AuthnRequest` id for a solicited login.
6. the assertion's `jti` (its `@ID`, RULED: 1404-a/1405-a) is presented to
   the replay table; a second presentation inside the window is `CXER4814`.
   **P2**
7. the link table, the provisioning policy and the claims→grants map, as in
   §6.1 steps 6–7. **P2**
8. answers `302` with the session's `Set-Cookie` directives and a **new**
   session id.

**`metadata`** — pure, answers this service provider's own
`md:EntityDescriptor` byte-deterministically (RULED: 1402-a), so an IdP that
re-imports it sees no diff unless the deployment changed. During a key
rotation it publishes **both** certificates (§3.4). When the SP signs its
requests, the document says `AuthnRequestsSigned="true"` **and that is true**
— which is the reason the signer had to land before this sentence could be
written. **P2** for the rotation and the signed-metadata parts.

### §6.3. Single Logout, both directions

**IdP-initiated** (`slo`): a `LogoutRequest` arrives by POST or Redirect.

1. `[$saml:logout-parse …]` verifies its signature against the tenant's IdP
   keys. An **unsigned** `LogoutRequest` is refused (`CXER5416`, RULED:
   1402-b): anyone who learns a `NameID` could otherwise log that user out at
   will.
2. the session is matched by `SessionIndex` first, `NameID` second — the
   `SessionIndex` is what makes it a logout of **that** session rather than
   of every session that subject ever had. No match is `CXER6005`, and it is
   still answered with a `LogoutResponse`, because an SP that stops answering
   tells the IdP nothing and leaves the user's other SPs signed in.
3. matched sessions are detached, recorded, and their `sid` bindings deleted.
4. answers a signed `LogoutResponse` (`saml:logout-response`) on the binding
   the request arrived by, and a clearing `Set-Cookie`.

**SP-initiated**: `logout` (§6.4), when the tenant's IdP advertises an SLO
endpoint, additionally emits a `LogoutRequest` naming the session's
`SessionIndex` and `NameID` and redirects to the IdP's SLO endpoint; the
IdP's `LogoutResponse` returns to `slo`, which verifies it and answers `302`
to `cfg.return-to`. A `LogoutResponse` carrying a non-`Success` `Status` is
**accepted** — the local session is already gone, and the IdP reporting a
partial logout of *other* SPs is information, recorded, not a reason to leave
this deployment signed in.

**P2.**

### §6.4. Logout and revocation

**`logout`** — RP-initiated. Resolves the session from the request's cookie,
`[$session:detach]`es it, **revokes** the refresh token under RFC 7009 when
`cfg.revoke` is true and the provider advertises a `revocation_endpoint`,
clears the session cookie, emits the SAML `LogoutRequest` when the tenant is
SAML and the IdP advertises SLO (§6.3), and answers `302` to
`[$oidc:logout-url …]` — or to `cfg.return-to` when the provider advertises
no `end_session_endpoint`.

**Revocation is best-effort, and it never fails the logout.** `logout`
detaches **first**, then revokes. If the provider advertises no
`revocation_endpoint`, or the revocation call fails, or the capability for it
is denied, the logout still answers its `302` and the session is still gone:
a logout that fails because the IdP is unreachable is a logout that leaves a
live session behind, which is the opposite of what the user asked for. The
revocation's outcome is reported in the response body's `[revoked …]` child
(`true` / `false` with the `[err]` when it failed), so a deployment that must
audit it can.

**`front-channel-logout`** — OpenID Connect Front-Channel Logout 1.0 §3. A
`GET` carrying `sid` and `iss`; it clears **the session those two name**
(§6.7.1) and answers `200` with an empty body, which is what the IdP's hidden
iframe expects. A `sid`/`iss` pair binding nothing is `CXER6005` answered
`200` as well — the iframe has no way to act on a refusal.

**`back-channel-logout`** — a `POST` whose
`application/x-www-form-urlencoded` body carries `logout_token`, verified
with `[$oidc:verify-logout-token …]`, which refuses one carrying a `nonce`,
one typed as anything but `logout+jwt`, and one whose `aud` is not this
client (#1407). The verified token's `jti` goes to the replay table
(RULED: 1405-a) and its `sid` — with its `iss` — names the session to clear.
**Replay is inert twice over**: the binding is deleted when the session is
cleared, so a re-posted token finds nothing; and the replay table refuses it
before that. **P1** except the replay-table presentation, which is **P2**.

### §6.5. `token` — client credentials become a service-identity session

1. the body is read with `form`; `grant_type` **must** be
   `client_credentials`, else `CXER6000`.
2. the client authenticates by the tenant's `[client-auth]` —
   `client_secret_basic`/`_post`, `private_key_jwt` (RFC 7523) or
   `client_secret_jwt` (RULED: 1409-a/1409-c, `HS256` only, scoped to client
   assertions). The credential is compared or the assertion verified by
   `oidc`; this module compares nothing itself.
3. `[$oidc:client-credentials …]` exchanges at the token endpoint.
4. the **client id** is resolved through the link table (§3.8) to a service
   identity; an unlinked client id under `:scim-only` is `CXER6012`.
5. a session is minted for that principal with `via=service`, the grants the
   claims→grants map produced, and an absolute lifetime that is the
   **earlier** of the access token's `exp` and `cfg.absolute-ttl`.
6. answers `200` with `[session-issued [session …] [expires-in …]]` — a
   bearer the caller presents on subsequent requests, **not** a cookie: a
   machine client has no browser and must not be handed one.

**P2.**

### §6.6. `device` — RFC 8628, in two routes

**`device-begin`**: select the tenant; refuse when the tenant's provider
advertises no `device_authorization_endpoint` (`CXER6006` — it is the
deployment's configuration that is wrong, not the request); POST to that
endpoint; **park the provider's `device_code`** in the pending table with a
TTL of the provider's `expires_in`, keyed by a fresh opaque reference;
answer the `user_code`, both verification URIs, the `interval`, `expires_in`
and the reference.

**`device-poll`**: take the parked row **without deleting it** (a poll is
repeated by design — this is the one read of the pending table that is not a
take-and-delete, and the row is deleted on success, denial or expiry); refuse
a poll inside `interval` with `CXER6011`; POST the device code to the token
endpoint; then

| Provider answer | This route answers |
|---|---|
| `authorization_pending` | `202` `[device-pending]` — a value, not a refusal |
| `slow_down` | `202` `[device-pending interval=…]` with the widened interval recorded |
| `access_denied` | `400` with `oidc`'s code; the row is deleted |
| `expired_token` | `400` with `oidc`'s code; the row is deleted |
| tokens | the ID token is validated, the identity linked, the session minted; the row is deleted; `200` `[session-issued …]` |

**P2.**

### §6.7. `state` is single-use, and the three ways it fails are one code

`pending-take` deletes the row it answers. So a callback replayed with the
same `state` — the classic authorization-code replay — finds nothing, and so
does one whose row aged past `pending-ttl`, and so does one whose `state` was
never issued at all. All three are **absence**, and all three are `CXER6001`.

That is a decision, not an accident of implementation. A code per cause
would tell an attacker probing `state` values which of "never existed",
"already used" and "expired" a guess hit, and the relying party has nothing
different to do in the three cases: refuse and start a new login. The
operator sees the distinction in the records (§3.13), not in a code handed to
the caller. The same rule covers a `RelayState` that names no parked row and
a `device-code-ref` that names none.

A `state` that is present but does not match the parked request's is not this
module's refusal at all — `oidc:complete` checks it **before the code is
spent** and refuses `CXER5305`, which arrives wrapped as `CXER4801`.

#### §6.7.1. The `sid`→session binding

OpenID Connect's two logout channels name a session by `(iss, sid)` — the
IdP's identifier for it — and the RP must find its **own** session from that
pair. Nothing bound them (#1407 row 4), so neither logout channel could clear
anything.

`callback` writes the binding when the ID token carries a `sid`: an entry in
the **same store the sessions live in**, named `sso:sid:<iss>:<sid>`, whose
value is the opaque session id. `logout`, `front-channel-logout` and
`back-channel-logout` read it, clear the session it names, and **delete the
binding**. Deleting it is what makes a replayed `logout_token` inert.

The refresh token RFC 7009 revocation needs is filed the same way, keyed by
the session id (`sso:rt:<session-id>`), and removed with it.

A deployment whose IdP issues no `sid` loses the two IdP-initiated channels
and keeps `logout`; that is the IdP's choice and it is visible, because no
binding is written. The SAML equivalent is the `SessionIndex` (§6.3), filed
as `sso:slo:<tenant>:<session-index>`. **P1** for the OIDC half, **P2** for
the SAML half.

### §6.8. Two cookies, two header fields

A completed login sets **two** cookies — the `HttpOnly` session cookie and
the readable CSRF companion `session` mints beside it (`session.md` §2.9) —
and `Set-Cookie` is the one header a server must **repeat** rather than fold
(RFC 6265 §3). `[?http-service]` folded every repeated header to the last
one, so the callback's `302` reached the wire carrying only the companion and
the login did not stick; that is fixed in the listener and stated at
[`code.md`](../core/code.md) §10.3.3 (RULED: 1394-a, flagged for the owner).

It is recorded here because it is the shape of the whole issue in one line:
three modules each deferred their transport half correctly, and the transport
turned out not to carry what they hand it. **P1.**

### §6.9. Determinism

Every verb reads its clock from `cfg.now` and never from the system. The only
nondeterminism in the module is what `oidc:begin` mints (`state`, `nonce`,
the PKCE verifier), the `AuthnRequest` id, the device-code reference and the
HMAC key of §7.9 — all from `random`, none compared across calls. This is why
the corpus can grade a complete park→take→refuse cycle, a whole rotation
window and a whole device flow as fixtures. **P1.**

## §7. Bounds and the attack surface

Each row states the attack, the bound, and where it is graded.

### §7.1. The SCIM route set is bearer-only

SCIM is machine-to-machine; the guard is a bearer and never a cookie. A
provisioning endpoint reachable with a browser cookie is a CSRF surface that
creates administrators. **P1.**

### §7.2. `return-to` is allow-listed and never carried; `RelayState` is a key

The open redirect is the classic SSO defect: a login link with
`?return-to=https://evil.example` sends a freshly authenticated user, with a
freshly minted cookie, to an attacker's page.

1. **The value never rides the round trip.** `login` and `saml-login` park it
   with the request, in our own store, keyed by a value the attacker would
   have to forge. There is no `return-to` parameter on the callback for
   anyone to supply.
2. **It is checked against `cfg.return-to-allow` twice** — at park and at
   redirect — as a **path-prefix** match against a list that defaults to
   `('/')`. A value with a scheme, an authority, a backslash, a newline, or a
   leading `//` is refused outright before the prefix test, so
   `//evil.example` — a protocol-relative URL that a browser treats as
   absolute and a naive prefix test accepts — is `CXER6002`.
3. **`RelayState` carries a parked key, never a URL** (RULED: 1402-b). The
   open redirect is then closed *by construction*: there is no attacker-
   supplied string in the redirect at all. A `RelayState` naming no parked
   row is `CXER6001`. **P2**; today `RelayState` is allow-listed as a path
   (rule 2), which the key rule strictly replaces.

**P1** for rules 1–2, **P2** for rule 3.

### §7.3. The ACS is unauthenticated, so it is bounded first

An Assertion Consumer Service is reachable by anyone who can find it. Every
bound is checked **before** the work it governs:

- `cfg.max-body-bytes` (default 1 MiB) before the form is parsed, and so
  before base64 decoding — an oversized `SAMLResponse` costs a length
  comparison, not a decode.
- the base64 decode before the XML reader.
- [`saml`](../stdlib/saml.md)'s own reader bounds (`max-bytes`, `max-depth`,
  `max-attributes`, `max-text-bytes`, RULED: 1410-c) before the parse tree is
  allocated — configured through `cfg.session.saml`, refused `CXER5414`.
- for a Redirect-binding message, the **inflated** length bound
  (`bytes:inflate-raw`, default 1 MiB, RULED: 1402-b) — a compression ratio
  is not a size the sender chooses. **P2**

**P1** except the inflate bound.

### §7.4. Replay

| Replayed | Refused by |
|---|---|
| an authorization `code` (via `state`) | the pending table's single-use take → `CXER6001` — **P1** |
| a SAML assertion | the replay table on its `@ID` as `jti` → `CXER4814` (RULED: 1405-a) — **P2** |
| an OIDC ID token carrying a `jti` | the same table — **P2** |
| a back-channel `logout_token` | the same table, and the deleted `sid` binding — **P2** |
| a message from **inside a rotation window** | §7.10 |

The replay table is **on by default** (`cfg.session.replay` defaults true);
turning it off is permitted only with a store that is not the per-process
`mem://` default, so a deployment that opts out says so in its configuration,
in the open (RULED: 1405-a).

### §7.5. Metadata poisoning

An attacker who can answer the metadata URL — by DNS, by a compromised CDN,
by a proxy — would otherwise repoint the deployment at their own IdP and mint
any identity. Three rules:

1. the URL is the one an administrator configured, fetched over TLS, and is
   never taken from a field inside a fetched document (§3.3 rule 5);
2. a document whose `entityID`/`issuer` differs from the configured one is
   `CXER6009` and is **not** adopted (§3.3 rule 4);
3. a failed refresh leaves the previous configuration in place (§3.3 rule 1)
   — so denying the metadata endpoint cannot deconfigure a deployment either.

Key material is additive within one identity, which is the only change a
refresh may make silently. **P2.**

### §7.6. Tenant confusion

A multi-tenant deployment's own hazard: a credential minted for tenant A
accepted as tenant B's. Four rules close it:

1. the tenant is selected **before** any credential is read (§2.5);
2. a returning credential's tenant comes from the **parked request**, and a
   disagreement with the request's own selection is `CXER6008` (§3.1);
3. `login_hint` — the one user-supplied selector — never selects for a
   returning credential (§3.1 rule 3);
4. the Entra `tid` is substituted into the templated issuer and checked
   against `allowed-tids`; an empty list on a templated issuer is a
   configuration refusal, not a permissive default (§3.2).

`session`'s tenant partition (`session.md` §4.2) then makes the binding
immutable once the session exists. **P2.**

### §7.7. Link-table takeover

The attack: an attacker gets their own IdP identity linked to someone else's
principal, and inherits their grants. The defenses are §3.8's rules —
a login never writes a link; an already-bound value may not be re-bound
(`CXER6013`); email is never an identifier; unlinking is an audited operator
act. The attack that these specifically refuse is the "same email, therefore
same person" merge, which is why rule 4 has no opt-in. **P2.**

### §7.8. Brute force — bearers, device codes, user codes

| Surface | Bound |
|---|---|
| the SCIM bearer | constant-time comparison (§7.9) **and** the refusal-keyed rate limit (§3.7) |
| a device **user code** | the provider's, not ours — but `device-begin` is rate-limited per address so a deployment is not a free code-minting oracle |
| a **device code** | never leaves this deployment; the client holds an opaque reference, and `device-poll` is limited to one poll per `interval` per reference (§5.4) |
| a `state` / `RelayState` | 128 bits from `random`, single-use, TTL-bounded; a guess is `CXER6001` and is recorded |
| break-glass | `max-uses` within a bounded window, authz-gated, every attempt recorded (§3.12) |

**P1** for the constant-time comparison; the rest **P2**.

### §7.9. The bearer check is constant-time, and it is built out of HMAC

A byte-by-byte string comparison of a bearer token leaks the length of the
matching prefix through timing, which is enough to recover a token one byte
at a time. CX has no constant-time string equality verb, and this module adds
**no** native code — so the comparison is the standard HMAC construction:

```
k := [$random:crypto-bytes 32]                       ; fresh per call
[$crypto:hmac-verify 'sha256' k <presented-bytes>
  [$crypto:hmac-sha256 k <configured-bytes>]]
```

`hmac-verify` answers the `CXER3701` refusal on a mismatch rather than
`false` — it is a verifier, and a verifier that returned a boolean would be
one a caller could forget to read — so the guard binds the result and asks
whether it is a refusal, which is also what keeps the two arms the same
amount of work. It compares tags with the runtime's own constant-time
comparison (`crypto_ct_equal`), and the tags are 32 bytes whatever the
tokens' lengths are — so neither the length nor the content of the presented
token is observable in the timing. The key is fresh per call, so the tags are
not even stable across two probes of the same token.

An absent, malformed or non-`Bearer` `Authorization` header is refused on the
same path, with the same work done, so "no token" and "wrong token" do not
differ in timing either. **During a rotation window both accepted values are
compared, always both**, so the timing does not reveal which one matched.

**P1**; the both-values rule is **P2**.

### §7.10. Rotation-window replay, and forced logout

**Rotation-window replay.** A window in which two values verify is a window
in which a message captured under the old value still verifies. That is the
point — but it must be bounded and visible: `overlap` defaults to `48h`, the
window's open and close are records (§3.13), and the replay table (§7.4)
still refuses a *replayed* message inside it. What the window permits is a
first presentation signed with a retiring key, which is exactly the
in-flight message rollover exists for.

**SLO forced logout.** An unsigned `LogoutRequest` would let anyone who
learns a `NameID` — an email address at most deployments — log that user out
at will, with no credential and no trace at the IdP. `saml:logout-parse`
requires a signature on **every** `LogoutRequest` and every
`LogoutResponse`, with no lenient mode (RULED: 1402-b refusal (d)). An
unmatched but validly signed logout is `CXER6005` and is still answered, so
the IdP's own state stays correct.

**Break-glass abuse.** §3.12: default off, authz-gated, time-boxed,
use-bounded, reason-required, fully recorded, short-lived and marked. Each
of those is a separate refusal so that disabling one does not disable the
rest.

**P2.**

## §8. Error codes — `CXER6000–CXER6099`

Registered in [`governance.md`](../process/governance.md) §9.6 with this
document. Band scan at registration returned nothing anywhere in the tree for
`CXER60xx` — no spec, no `.v`, no `.cx`, no `.cxd`, no header — and
`6000–6099` is the next free hundred-block above `sasl`'s `5900–5999`
(`5800–5899` is [`imap.md`](imap.md) §8's reservation).

Blame is two-handed here rather than three: this module has no peer to blame.
Either **the request is not what this route serves**, or **the deployment
configured the route in a way that cannot serve any request**.

| Code | Symbolic | When | Answered | Phase |
|---|---|---|---|---|
| `CXER6000` | `E_SSO_REQUEST_INVALID` | the request is not this route's shape: no `state` on the callback, no `SAMLResponse` on the ACS, no `logout_token` on the back channel, a `grant_type` the token route does not serve, a body that is not a string, a method the route does not take, an IdP-initiated response at a tenant that refuses them | `400` | P1 |
| `CXER6001` | `E_SSO_STATE_NOT_PENDING` | a `state`, a `RelayState` or a device-code reference names no takeable pending row — never issued, already taken, or past `pending-ttl`. **One code for all three** (§6.7) | `400` | P1 |
| `CXER6002` | `E_SSO_RETURN_TO_REFUSED` | a `return-to` outside `cfg.return-to-allow`, or carrying a scheme, an authority, a `//` prefix, a backslash or a control character (§7.2) | `400` | P1 |
| `CXER6003` | `E_SSO_BODY_TOO_LARGE` | a form body past `cfg.max-body-bytes`, refused **before** it is parsed or decoded (§7.3) | `413` | P1 |
| `CXER6004` | `E_SSO_UNAUTHORIZED` | `bearer-ok` refused: no `Authorization: Bearer`, a token that matches neither accepted value in constant time, or no `cfg.scim-token` configured at all — the fail-closed default (§7.9) | `401`, via `[auth]`'s own `CXER0161` | P1 |
| `CXER6005` | `E_SSO_LOGOUT_UNBOUND` | a front- or back-channel logout whose `(iss, sid)` — or a SAML `LogoutRequest` whose `SessionIndex`/`NameID` — binds no session here (§6.3, §6.7.1). Carried in a `200` body on the front channel, because an iframe cannot act on a status | `200` / `400` | P1 |
| `CXER6006` | `E_SSO_CONFIG_INVALID` | the deployment's `cfg` cannot serve this route — `config`, `sp`, `scim-token`, `directory`, `now`, a templated issuer with an empty `allowed-tids`, a `:jit` tenant with no `jit-default-grants`, a `[grant]` naming a grant `authz` does not hold, a non-`https` `external-base-url`, a device route at a provider with no device endpoint — **named all at once**, and **raised as a fault**, because it is our defect and not a tenant's (§2.2) | raised | P1 |
| `CXER6007` | `E_SSO_ROUTE_UNKNOWN` | `scim-route` was handed a method+path pair it does not serve (§5.1) | `404` | P1 |
| `CXER6008` | `E_SSO_TENANT_UNRESOLVED` | no selection rule matched and no `default-tenant` is set; two rules selected different tenants; a returning credential's parked tenant disagrees with the request's; an Entra `tid` outside the tenant's `allowed-tids`, or one whose substitution into the templated issuer does not equal the token's `iss` (§3.1, §3.2, §7.6) | `400` | **P2** |
| `CXER6009` | `E_SSO_METADATA_REFUSED` | an IdP metadata import or refresh that cannot be configured: an expired or not-yet-valid certificate (RULED: 1410-b), a changed `entityID`/`issuer`, a document with no usable signing key, or a fetch the deployment did not configure (§3.3, §7.5) | `409` on the operator route; the previous configuration stands | **P2** |
| `CXER6010` | `E_SSO_ROTATION_REFUSED` | a rotation with no overlap on a value this deployment verifies against, one that would retire the last valid value, or one naming a value already past `not-after` (§3.4) | `409` | **P2** |
| `CXER6011` | `E_SSO_DEVICE_POLL_TOO_FAST` | a device poll inside the advertised `interval` — RFC 8628 `slow_down`, enforced at the route so the provider is not the one that has to (§5.4, §6.6) | `400` with `retry-after=` | **P2** |
| `CXER6012` | `E_SSO_IDENTITY_UNPROVISIONED` | a verified login whose identifier is in no link row, at a tenant whose `provisioning` is `:scim-only` — the default. **A refusal, never a silent create** (§3.9) | `403` | **P2** |
| `CXER6013` | `E_SSO_LINK_CONFLICT` | a link that would bind an already-bound identifier to a second principal, or a second identifier of one kind to a principal without `multi-link` (§3.8, §7.7) | `409` | **P2** |
| `CXER6014` | `E_SSO_BREAK_GLASS_REFUSED` | break-glass not configured (the default), outside its window, past `max-uses`, with no reason supplied, not granted by `authz`, or configured with an unbounded window or a plaintext credential (§3.12) | `403` | **P2** |

`6015–6099` reserved.

**Reused, never re-coded.** Every OIDC fault stays [`oidc`](../stdlib/oidc.md)'s
`CXER53xx`; every SAML fault stays [`saml`](../stdlib/saml.md)'s `CXER54xx` — including
the binding layer's `CXER5415`/`CXER5416` (RULED: 1402-b); both reach a caller
wrapped by [`session`](session.md) as `CXER4801` with the original verbatim
in `[cause]`, an under-configured login is `session`'s `CXER4813`, and a
replay is `session`'s `CXER4814` (RULED: 1405-a). Every SCIM semantic fault
stays [`scim`](../stdlib/scim.md)'s `CXER56xx` and is rendered beside the wire SCIM
error object. A malformed base64 `SAMLResponse` is [`bytes`](../stdlib/bytes.md)'
`CXER2302`. A rate-limited route is the core `CXER0151`. A capability denial
is the core `CXER0271` at the effect point. A store fault is
[`store`](store.md)'s `CXER11xx`. An `authz` denial is a `[deny]` value, not
a code.

## §9. Conformance

Every section above has a case family with reserved ids. A section without
one is a defect (§13).

### §9.1. The attack corpus, written first

`conformance/platform/sso.cxd` was authored **before** the implementation, the
discipline `saml`, `sasl` and `smtp` established. It opens with the attacks,
because those are the cases a handler surface exists to refuse.

| The attack | Graded as | Family |
|---|---|---|
| a callback whose `state` was never issued | `CXER6001` | `sso-006` |
| a callback replaying a `state` already taken | `CXER6001` on the second take | `sso-007` |
| a callback whose pending row is past `pending-ttl` (advanced through `cfg.now`, not a sleep) | `CXER6001` | `sso-008` |
| `return-to=https://evil.example` at `login` | `CXER6002` | `sso-001` |
| `return-to=//evil.example` — the protocol-relative URL a prefix test accepts | `CXER6002` | `sso-002` |
| `return-to` carrying a `\r\n` — response-splitting into the `Location` header | `CXER6002` | `sso-003` |
| `RelayState=https://evil.example` at the ACS | `CXER6002` | `sso-012` |
| a `SAMLResponse` that is not base64 | `bytes`' own code, unmodified | `sso-013` |
| a `SAMLResponse` past `cfg.max-body-bytes` | `CXER6003`, body never decoded | `sso-014` |
| a form body smuggling a second `SAMLResponse=` | both values as a sequence, refused by name | `sso-015`, `sso-015b` |
| a SCIM request with no bearer / a wrong bearer / a **prefix** of the bearer / no `scim-token` at all | `CXER6004` four ways | `sso-020`…`sso-023` |
| a front-channel logout whose `sid`/`iss` binds nothing | `CXER6005` | `sso-031` |
| a back-channel `logout_token` replayed after the session was cleared | `200`, nothing cleared, nothing raised | `sso-033` |
| `scim-route` handed `DELETE /Schemas` | `CXER6007` | `sso-025` |

Plus **one case per public verb** backing its `[fn-doc]` example, which
`make guide-check` enforces verbatim. **P1.**

### §9.2. The reserved families

| Family | Section | What it grades | Phase |
|---|---|---|---|
| `sso-001`…`sso-036` | §5.2, §6.1, §6.4, §7.2, §7.3, §7.9 | the ten landed routes and their refusals | P1 |
| `sso-040`…`sso-049` | §3.1, §7.6 | tenant selection order; two rules disagreeing; no match with and without a default; a returning credential whose parked tenant differs; `login_hint` refused as a selector on a callback | P2 |
| `sso-050`…`sso-059` | §3.3, §7.5 | metadata import; a scheduled refresh adding a key; a key retired after the window; an expired certificate refused; a 30-day warning; a changed `entityID` refused; a failed refresh leaving configuration intact | P2 |
| `sso-060`…`sso-069` | §3.4, §7.10 | each rotatable value across a window: both verify, `active` is presented, both are published, the deadline retires one, a zero-overlap verification rotation refused, a last-value retirement refused | P2 |
| `sso-070`…`sso-079` | §3.5 | generated URLs from `external-base-url`; `X-Forwarded-*` honored from a trusted peer and **ignored** from an untrusted one; the last hop only; a non-`https` base URL refused | P2 |
| `sso-080`…`sso-089` | §3.6, §1.2 invariant 4 | a new session id at every attach; idle and absolute expiry; the earliest-of rule; the concurrency bound retiring the oldest; step-up over OIDC (`acr_values`+`max_age`) and over SAML (`ForceAuthn`), including a weaker returned `acr` refused | P2 |
| `sso-090`…`sso-099` | §3.7 | each rate-limit row: the bound answers `CXER0151` with `retry-after=`; the refusal-keyed bearer row; the template-carries-them row | P2 |
| `sso-100`…`sso-109` | §3.8, §7.7 | a login reading a link; a login **not** writing one; re-binding refused; a second same-kind link refused and permitted under `multi-link`; email refused as an identifier; unlink as an operator act | P2 |
| `sso-110`…`sso-119` | §3.9 | `:scim-only` refusing an unlinked identity with a record; `:jit` creating one with explicit grants; a `:jit` tenant with no `jit-default-grants` refused at configuration; `active:false` revoking sessions and keeping links | P2 |
| `sso-120`…`sso-129` | §3.10 | the map as a value; an unknown claim value contributing nothing; an unknown grant name refused at configuration; the **groups overage** yielding no grants and a record | P2 |
| `sso-130`…`sso-139` | §3.11, §6.5 | `token` with each client-auth method; a service identity resolved through the link table; an unlinked client id refused; a service identity refused by JIT; the bearer answer and its lifetime | P2 |
| `sso-140`…`sso-149` | §5.4, §6.6 | `device-begin`; the device code never leaving; `device-pending` as a `202` value; `slow_down` as `CXER6011`; denial and expiry deleting the row; the completed poll minting a session | P2 |
| `sso-150`…`sso-159` | §3.12 | every break-glass refusal separately, the admitted use, the record, the mark and the short lifetime | P2 |
| `sso-160`…`sso-169` | §3.13 | one case per event kind: the record is written, carries the actor and the authority basis, and carries **no** credential; the session id is a hash | P2 |
| `sso-170`…`sso-179` | §5.6, §3.14 | each operator verb admitted, denied by the PEP, and its `dry-run`; `revoke` from a SCIM deprovisioning | P2 |
| `sso-180`…`sso-189` | §6.2 | `saml-login` unsigned and signed; the id parked; `RelayState` as the key; an unknown `RelayState`; `ForceAuthn` for a step-up; the ACS accept path with a live assertion | P2 |
| `sso-190`…`sso-199` | §6.3 | `slo` in both directions and both bindings; an unsigned `LogoutRequest` refused; `SessionIndex` matching one session; an unmatched request still answered; a non-`Success` `LogoutResponse` accepted and recorded | P2 |
| `sso-200`…`sso-209` | §7.4, §6.7.1 | a replayed assertion, ID token and logout token; the SAML `SessionIndex` binding; replay-off refused on a `mem://` store | P2 |
| `sso-210`…`sso-219` | §5.5 | `health` with no store and no IdP; `ready` green; `ready` `503` for each named reason, including no journal | P2 |
| `entra-*`, `okta-*`, `ping-*`, `adfs-*` | §3.15 | the interop matrix, one row per cell, over real sockets | P2 |

### §9.3. Ring and profile

The suite is `ring=2`: every route reaches `store` through `session`, and
`store:open` is the profile step's own ring-2 probe. The pure verbs' cases
carry `ring=1` per-case, the `http.cxd` idiom, so they are graded at every
profile. **P1.**

### §9.4. The accept path is graded live — the plan, not an admission

The previous revision recorded that the SAML ACS **accept** path could not be
reached over the wire in-tree, because `saml` is a verify core with no signer
and nothing here could mint a freshly-dated, correctly-addressed signed
assertion. The accept path was therefore graded offline by `sso-016`, against
a real signed document with a supplied `now`.

**That is a plan with a date, not a standing property.** RULED 1394-b orders
the work:

1. `crypto:xml-sign` lands in [`crypto`](../stdlib/crypto.md) — enveloped XML-DSig,
   the exclusive canonicalization the verifier already implements,
   RSA-SHA256 and ECDSA-SHA256, `KeyInfo` by reference — with its **own**
   corpus first;
2. `saml`'s emitters (`authn-request`, `logout-request`, `logout-response`,
   `sp-metadata`) call it, and `saml.md`'s S-6 sentence is amended to say the
   verify core stays a verify core and the signer is crypto's;
3. the in-tree identity provider mints **live, correctly-dated** assertions
   per profile;
4. `deploy-acs` becomes an **accept** row and the `entra-*`/`okta-*`/`ping-*`/
   `adfs-*` accept rows join it;
5. `sso-016` stays, as the offline pin of one known-good document.

**All five landed.** `deploy-acs` is an accept row: `/saml/login` parks a
request, the in-tree provider mints an assertion addressed to that
deployment and answering that request id, the document arrives as a real
form POST carrying the RelayState the deployment itself issued, and the
answer graded is the `302` to the parked return-to **with a session cookie
on it** — a document that verified, validated and BOUND, rather than one
that merely reached a route. `deploy-acs-foreign` keeps the refusal on the
same route, because a route that answers every document the same way proves
nothing either direction. The `saml-live-entra` / `-okta` / `-ping` /
`-adfs` rows grade the four vendor profiles, and `saml-live-wrong-request`
grades an assertion minted for a request this relying party never sent. No
admission remains in this section. **P2, done.**

### §9.5. The interop step

`make test-sso-interop-lane` boots `scripts/sso_interop/idp.cx` and the
in-tree deployment as **two processes** and drives them over real sockets.

| Row | What it measures | Phase |
|---|---|---|
| `deploy-health` / `deploy-metadata` | the deployment serves, and `/saml/metadata` answers the byte-deterministic `md:EntityDescriptor` | P1 |
| `deploy-login` | `/auth/login` answers a `302` carrying a `state` and a PKCE challenge | P1 |
| `deploy-open-redirect` / `deploy-acs-open-redirect` | an absolute `return-to`, and an absolute `RelayState`, refused `400` over the wire | P1 |
| `deploy-unknown-state` | a callback carrying a `state` this deployment never minted | P1 |
| `deploy-callback` | the token exchange over the socket, the session, the cookie | P1 |
| `deploy-session` | that cookie resolves to a live session on a **later** request | P1 |
| `deploy-replay` | the same authorization response twice: the second is `400` | P1 |
| `deploy-logout` / `deploy-front-channel` | the logout retires the session; the front channel answers `200` for an unbound pair | P1 |
| `deploy-acs` | the whole SP-initiated login over sockets: `/saml/login` parks a request, the provider mints an assertion addressed to this deployment answering that request id, a real form POST carries it back under the deployment's own RelayState, and the `302` to the parked return-to carries a **session cookie** (§9.4 step 4) | P2 |
| `deploy-acs-foreign` | the same route, the recording: a window that closed and an audience that is another service reach the session layer and are refused there — one band, the `saml` fault one level down | P1 |
| `deploy-scim-*` | `401` with no bearer and with a wrong one, `201` and a read-back with the right one, and the discovery document | P1 |
| `deploy-template-limits` | the deployment template carries every `[?rate-limit]` row of §3.7, at the stated bounds — read from the template **file**, because "this route is mounted and bounded" is a property of the file and not of any response | P2 |
| `deploy-ready` | `ready` answers `200` when the deployment is configured; the `503`-per-reason arms are `sso-213`…`sso-217`, which can construct a shortfall a serving deployment cannot | P2 |
| `deploy-saml-login` | `/saml/login` answers a `302` carrying `SAMLRequest` and an **opaque** `RelayState`, with the `return-to` nowhere on the wire | P2 |
| `deploy-saml-login-open-redirect` | an absolute `return-to` at `/saml/login`, refused `400` over the wire | P2 |
| `deploy-acs-unknown-relay-state` | a `RelayState` that names no parked row is the absence refusal, over the wire | P2 |
| `deploy-slo-empty` / `deploy-slo-unsigned` | `/saml/slo` on both bindings: neither parameter is `400`, and an **unsigned** `LogoutRequest` earns `saml`'s signature refusal — the forced-logout attack of §7.10 | P2 |
| `deploy-token-wrong-grant` | `/auth/token` serves the client-credentials grant and no other | P2 |
| `deploy-operator-closed` | all four operator verbs answer `403` until a principal is delegated the operator grant — closed by default | P2 |
| `deploy-token` (the exchange), `deploy-device-*`, `deploy-slo-roundtrip`, `deploy-operator-admitted` | still **owed**, and the reason is no longer the provider: it mints now (§9.4 step 3). What is missing is the provider half each one needs — a client-credentials and a device-authorization endpoint registered to the deployment's own client, and a provider that ACCEPTS a `LogoutRequest` — plus a principal delegated `sso.operate` for the admitted operator row | **owed** |
| `saml-live-entra` / `-okta` / `-ping` / `-adfs` | §3.15's four profiles, each minted live and verified from the provider's own metadata: the Assertion signed (RSA), the Response signed (RSA), the Assertion signed with an **EC** key, and a transient `NameID` | P2 |
| `saml-live-wrong-request` | an assertion minted for a request this relying party never sent — `CXER5407`, which only a live minting provider can pose | P2 |

A row that passes is a statement about **the module**, not the harness: the
driver is an ordinary HTTP client with no knowledge of CX, and the deployment
is the file a customer copies.

## §10. Capabilities

`sso` introduces **no capability of its own** and has no effect point. Every
effect is a module below it, gated where it already was:

| Reached through | Capability | Gated at |
|---|---|---|
| the pending table, the replay table, the link table, the session store, the directory | the **store**'s: none for `mem://`, `read`+`write` for `file://`, `net` for remote | [`store.md`](store.md) §15 |
| `oidc:complete` / `discover` / `client-credentials` / `userinfo`, RFC 7009 revocation, the device endpoints | `net` | [`oidc.md`](../stdlib/oidc.md) §9 |
| `oidc:begin`, the §7.9 HMAC key, the `AuthnRequest` id, the device-code reference | `random` | [`random.md`](../stdlib/random.md) §5 |
| the JWKS fetch inside `crypto:jwt-verify` / `crypto:jwks-fetch` | `net` | [`crypto.md`](../stdlib/crypto.md) §7 |
| the IdP metadata fetch (§3.3) | `net` | [`http.md`](http.md) |
| the audit records (§3.13) | the **journal**'s | [`journal.md`](journal.md) |

A denial surfaces as the core `cx-err:CXER0271` from that module's own effect
point, **verbatim** — never remapped into a `CXER60xx`, never swallowed into
a `404`. The module is therefore in the same posture as `session`: no
`effect_alignment` row, no new grant to teach an operator, and a deployment's
grant list is exactly the union of what its store, its journal and its IdP
reach need.

A deployment pointing at an **internal** IdP scopes its `net` grant to that
host: a bare `--allow-net` does not reach loopback or a private range
([`net.md`](net.md) §4.5).

### §10.1. Applicability matrix (UNIFORM gate — authoring-guide §3)

| Aspect | Applies | Notes |
|---|---|---|
| Purity | partial | `metadata`, `form` and `health` are pure; every other route is impure through `session`, `store`, `journal` and `oidc` |
| Capabilities | inherited | none of its own (§10) |
| Determinism | yes, given `cfg.now` | §6.9 |
| Absence vs fault | absence for a missing pending row, link row or session (`CXER6001`/`CXER6012`/`CXER6005` are *answers*); fault only for `CXER6006` | §2.2 |
| Cancellation | inherited | a route is a function call; the service's own `grace-period` governs |
| Streaming | no | bodies are bounded by `cfg.max-body-bytes`, and an inflated message by its own bound |
| Concurrency | safe | no module-level state; all state is the store's and the journal's |
| Multi-tenancy | yes | §3.1; the tenant is selected before any credential is read |
| Wire format | HTTP | the §10.3.3 shapes, the wire SCIM error object, the SAML bindings |
| Agent parity | yes | §4 — an agent is a principal and the operator verbs project as tools behind the PEP |

## §11. Integration map

One normative row per component, each with the case that grades the seam.

| Component | The seam, normatively | Graded by |
|---|---|---|
| [`session`](session.md) | the store seam (`store`, `pending-ttl`, `replay`), the pending table, the replay table (`replay-claim`), the cookie and CSRF transport, `map-claims`, `list`/`by-id`/`detach` for the operator verbs, and the **sixth attach path** `attach-oidc` (§6.1). The link table and the service-identity principal live in the same store. | `sso-005`…`sso-009`, `sso-080`…`sso-089`, `sso-100`…`sso-109`, `sso-200`…`sso-209` |
| [`oidc`](../stdlib/oidc.md) | `begin` behind `login`; `complete` behind `callback` **through** `attach-oidc`, so the redemption is in-path; `logout-url` and `verify-logout-token` behind the logout routes; `client-credentials` behind `token`; the device authorization pair behind `device` (**P2**, new in oidc); `userinfo` for a thin ID token. | `sso-001`…`sso-009`, `sso-130`…`sso-149`, `okta-*` |
| [`saml`](../stdlib/saml.md) | `acs-decode` behind `acs`; `authn-request` + `redirect-encode` behind `saml-login`; the Single Logout trio behind `slo`; `sp-metadata` behind `metadata`; `metadata`/`keys` behind `refresh-metadata`; the verify core through `attach-saml`. Signing is crypto's, called by saml's emitters. | `sso-010`…`sso-019`, `sso-180`…`sso-199` |
| [`scim`](../stdlib/scim.md) | the semantics module stays unmounted (C-1); **this is the mount**. The route set serves `/Users`, `/Groups`, `/ServiceProviderConfig`, `/Schemas`, `/ResourceTypes` with scim's own filter, patch, projection, pagination and ETag behavior (RULED: 1406-b), and `active:false` calls `revoke` (§5.6). A resource is stored as its JSON **bytes**, in a blob, and parsed on the way out. | `sso-025`…`sso-030`, `sso-110`…`sso-119` |
| [`authz`](authz.md) | the grant names §3.10 produces are the session's authority basis; the operator verbs and the break-glass path are `[$authz:check]` decisions; an agent's tool call is an intent at the same PEP. This module decides nothing and holds no policy. | `sso-120`…`sso-129`, `sso-150`…`sso-179` |
| [`xap`](../xap/xap.md) (#1292) | `[$xap:serve]`'s `session:` configuration reads the cookie these routes set; a bridge request with no session answers **401 naming the login route**; a bound runtime served without `session:` refuses at boot; the §22.1 localhost floor is unbound-only. The operator verbs project as agent tools under the §21.1 ladder (§4.4). | the xap serve corpus + `sso-170`…`sso-179` |
| [`flow`](flow.md) | a login is **not** a flow; a *rotation* and a *provisioning* sequence are — each is a flow document whose steps are this module's operator verbs, so a half-finished rotation is a resumable run rather than a wedged deployment. | `sso-060`…`sso-069` |
| [`journal`](journal.md) | every §3.13 record is one `journal:append` on the `sso` stream with the attribution map; the operator's counts are `journal:query` folds. No metrics subsystem. | `sso-160`…`sso-169` |
| [`store`](store.md) | one store holds sessions, the pending table, the replay table, the link table, the `sid`/`SessionIndex` bindings and the SCIM directory. A **handle**, not a `mem://` URL, whenever anything must survive a request (§5.1). | `sso-028`, `sso-100`…`sso-109` |
| [`crypto`](../stdlib/crypto.md) | `hmac-sha256`/`hmac-verify` for the constant-time bearer check; `certificate-key` and `certificate-validity` for metadata import; `password-hash` for the break-glass credential; `jwt-verify` through oidc; and **`crypto:xml-sign`** (**P2**, RULED: 1394-b) for every signature this deployment produces. | `sso-020`…`sso-024`, `sso-050`…`sso-059`, `sso-150`…`sso-159`, `sso-180`…`sso-189` |
| [`http`](http.md) | the `[request]`/`[response]` message model, `[?http-service]`'s `[resource]` and `[auth]`, the **repeated** `Set-Cookie` (§6.8), `[?rate-limit]` at every mount (§3.7), and the client that fetches IdP metadata. | `sso-090`…`sso-099`, `deploy-*` |
| [`net`](net.md) | the TLS the IdP reach runs over, the trust anchors and proxy an enterprise configures once through `opts.transport` (RULED: 1396-a), and the scoped grant an internal IdP needs. | `deploy-*`, the profile rows |
| [`url`](../stdlib/url.md) | `query-parse` — the one body reader (invariant 1) and the one query reader. | `sso-035`, `sso-036` |
| [`bytes`](../stdlib/bytes.md) | base64 for `SAMLResponse`; `inflate-raw` under its bound for the Redirect binding (RULED: 1402-b). | `sso-013`, `sso-180`…`sso-189` |

## §12. Decisions collected, and the questions this document answers

### §12.1. Decisions of record

| Id | What it fixed |
|---|---|
| **1394-a** | the module is mountable handler verbs plus one graded in-tree deployment; the pending request lives in session's store seam; `attach-oidc` is the sixth attach path; the ACS body is read with `url:query-parse`; the SCIM route set is a mount of the semantics module |
| **1394-b** | this revision: the signer in crypto, SP-initiated SAML and SLO as routes, `token`/`device`/`health`/`ready`/the operator verbs, multi-tenant and rotation first-class, identity linking and grant mapping normative, break-glass audited, deferrals with honest triggers, and the accept path graded live |
| **1397-a** | `attach-saml` is strict with no opt-out; `CXER4813` names every missing key |
| **1398-a** | session supplies its `leeway` default into `cfg.saml` |
| **1402-a** | metadata exchange: `metadata`, `keys`, `sp-metadata`, byte-deterministic |
| **1402-b** | the binding layer: `acs-decode`, the Redirect binding, `authn-request`, the Single Logout trio; **RelayState is a key, never a URL**; unsigned logout refused |
| **1404-a** | an unrecognized `Conditions` child invalidates; `AuthnStatement` projects to `exp`/`auth_time`/`acr`; the assertion `@ID` becomes `jti` |
| **1405-a** | replay defense in session's store seam, on by default; JWKS rotation re-fetches once |
| **1406-b** | SCIM pagination, ETag/`If-Match`, the `DELETE` refusal; the Entra groups overage fails closed |
| **1409-b** | front-channel logout, token revocation, RFC 9207 `iss`, UserInfo, `acr`/`amr` policy — each with its owner |
| **1409-a/c** | `client_secret_jwt`, `HS256` only, scoped to client assertions |
| **1410-a** | `allow-sha1` as a per-deployment decision, logged at every use |
| **1410-b** | certificate expiry is a configuration-time check, never a verify-time one |
| **1292-a** | the bridge resolves every request's session; agents are principals; a bound runtime with no session configuration refuses at boot |
| **1352** | the agent-tool projection of the operator verbs |
| **OL-2** | the owner reads this document before the branch merges |

### §12.2. Open questions, answered here, flagged for the owner ⚑

Each row gives the answer taken, the alternative refused, and the trigger
that would reopen it.

**⚑ Q1 — Should the SP sign its `AuthnRequest` by default?**
**Answered: no; signed when the tenant's SP record says `authn-requests-signed=true`.**
Alternative: sign always. Refused because a signed request obliges the IdP to
hold and rotate our certificate, which is onboarding cost at Entra, Okta and
ADFS, all of which accept unsigned by default. Ping is the named consumer of
the signing path and it is a per-tenant flag, not a default.
**Trigger to revisit:** a majority of onboarded tenants requiring signatures.

**⚑ Q2 — What happens to the concurrency bound when a person opens an
eleventh session?** **Answered: retire the oldest and record it.**
Alternative: refuse the login. Refused because refusing locks a person out of
a deployment by having tabs open, which operators then work around by raising
the bound to a number that means nothing.
**Trigger:** a tenant with a regulatory requirement to refuse.

**⚑ Q3 — Is JIT provisioning ever the default?** **Answered: no, `:scim-only`
is the default and an unlinked identity is `CXER6012`.** Alternative: JIT by
default, as most SSO products ship. Refused because it moves "who exists in
this deployment" to whoever controls the IdP, and because the refusal is
recoverable in seconds (provision the user) while a silently created
principal is not detectable at all.
**Trigger:** none foreseen; a tenant that wants JIT sets it per tenant.

**⚑ Q4 — Does break-glass ship enabled with a generated credential?**
**Answered: no. Absent configuration means the route refuses.** Alternative:
a generated credential printed at first boot. Refused because a credential
the deployment minted is one nobody rotated, and because an enabled-by-default
local login is exactly the back door invariant 5 exists to prevent.
**Trigger:** none.

**⚑ Q5 — Should the deployment cache IdP metadata across restarts?**
**Answered: the tenant configuration holds the imported values, in the same
store the sessions live in, so a restart does not re-fetch — but a refresh is
scheduled and a failed refresh keeps the previous values.** Alternative: a
TTL cache inside oidc or saml. Refused: both modules hold no state by design
(O-3, S-6), and a cache with a TTL is the thing that goes stale silently.
**Trigger:** a deployment whose store round trip per request is measured to
matter.

**⚑ Q6 — Should `ready` report which tenants are unconfigured to an
unauthenticated caller?** **Answered: it names the reason kind, never the
tenant's secrets, keys or counts.** Alternative: a fully detailed readiness
document. Refused: a load balancer needs a status and a reason kind; an
operator has `refresh-metadata --dry-run` behind the PEP for the rest.
**Trigger:** none.

**⚑ Q7 — Does the device flow belong in `oidc` or here?** **Answered: the
protocol verbs are oidc's (P2, new there); the two routes, the parked device
code and the poll bound are here.** Alternative: the whole flow here.
Refused: it would be the second place in the tree that speaks a token
endpoint, and `oidc` is the relying party.
**Trigger:** none.

**⚑ Q8 — Should an unmatched SAML `LogoutRequest` be refused rather than
answered?** **Answered: answered with a `LogoutResponse`, and recorded as
`CXER6005`.** Alternative: a `400`. Refused: an SP that stops answering
leaves the IdP unable to complete a logout at the user's other service
providers, which turns one stale session here into several everywhere.
**Trigger:** none.

## §13. Completeness checklist

Every item RULED 1394-b names, the section that specifies it, the case family
that grades it, and its status against
[`readiness-rubric.md`](../process/readiness-rubric.md). **A row missing
either a section or a family is a defect**, and there are none.

| 1394-b item | Section | Case family | Rubric |
|---|---|---|---|
| 1. XML signer enters `crypto` (`crypto:xml-sign`) | §1.1, §9.4, §11 crypto | crypto's own corpus first, then `sso-180`…`sso-189` | ✅ (`71d167bbc`) |
| 1. the in-tree IdP mints live assertions; §9.4's admission disappears | §9.4, §9.5 | `deploy-acs` (accept), `deploy-acs-foreign`, `saml-live-entra`/`-okta`/`-ping`/`-adfs`, `saml-live-wrong-request` | ✅ |
| 1. `saml.md` S-6 amended — the signer is crypto's | §1.1, §9.4 step 2 | the saml corpus | ✅ (`71d167bbc`) |
| 2. `saml-login` (SP-initiated, `ForceAuthn`, `RequestedAuthnContext`, id parked, RelayState = key) | §5.3, §6.2 | `sso-180`…`sso-189` | ✅ |
| 2. `slo` both directions, both bindings | §5.3, §6.3 | `sso-190`…`sso-199` | ✅ / 🚧 |
| 2. `token` (client credentials / `private_key_jwt` → a service-identity session) | §5.4, §6.5 | `sso-130`…`sso-139` | ✅ / 🚧 |
| 2. `device` begin + poll (RFC 8628) | §5.4, §6.6 | `sso-140`…`sso-149` | ✅ / 🚧 |
| 2. `health` and `ready`, capability-free | §5.5 | `sso-210`…`sso-219` | ✅ |
| 2. the operator verbs, and their agent-tool projection behind the PEP and the §21.1 ladder | §5.6, §4.4, §3.14 | `sso-170`…`sso-179` | ✅ / 🚧 |
| 3. multi-tenant: host / path / `login_hint`, order fixed | §3.1, §7.6 | `sso-040`…`sso-049` **reserved and not yet written**; the selection is exercised today only through `sso-215` and the `deploy-*` rows' single tenant | 🚧 |
| 3. per-tenant IdP configuration | §3.2 | `sso-040`…`sso-049` | ✅ / 🚧 |
| 3. Entra templated issuer + allowed-`tid` | §3.2, §7.6 | `sso-040`…`sso-049`, `entra-*` | ✅ / 🚧 |
| 4. configuration from metadata, scheduled refresh, two-key rollover | §3.3 | `sso-050`…`sso-059` | 🚧 |
| 4. certificate windows refused at import (1410-b) | §3.3 rule 3 | `sso-050`…`sso-059` | 🚧 |
| 4. JWKS re-fetch once (1405-a) | §3.3 rule 6 | oidc's corpus + `sso-050`…`sso-059` | 🚧 |
| 5. dual-validity rotation for every secret and key | §3.4, §2.9, §7.10 | `sso-060`…`sso-069` | ✅ / 🚧 |
| 6. reverse-proxy awareness: external base URL, trusted proxies | §3.5 | `sso-070`…`sso-079` | ✅ / 🚧 |
| 7. cookie policy (`__Host-`, Secure, HttpOnly, SameSite=Lax) | §3.6 | `sso-080`…`sso-089` | ✅ (session) |
| 7. session fixation — a new id at every attach | §1.2 inv. 4, §3.6 | `sso-080`…`sso-089` | 🚧 |
| 7. idle and absolute lifetimes, earliest-of | §3.6 | `sso-080`…`sso-089` | 🚧 |
| 7. concurrency bound per principal | §3.6 | `sso-080`…`sso-089` | 🚧 |
| 7. step-up per resource (`acr` / `max_age` / `ForceAuthn`) and the re-auth path | §3.6.1 | `sso-080`…`sso-089` | ✅ / 🚧 |
| 8. normative rate limits in the deployment template | §3.7 | `sso-090`…`sso-099`, `deploy-template-limits` | ✅ |
| 9. identity linking — OIDC `iss`+`sub`, SAML persistent `NameID`, SCIM `externalId` → one principal | §3.8, §2.6 | `sso-100`…`sso-109` | ✅ / 🚧 |
| 9. JIT vs SCIM-only, default SCIM-only | §3.9 | `sso-110`…`sso-119` | ✅ / 🚧 |
| 9. claims → grants per tenant, normative | §3.10 | `sso-120`…`sso-129` | 🚧 |
| 9. the Entra groups overage fails closed | §3.10 rule 4 | `sso-120`…`sso-129` | ✅ (session, 1406-b) |
| 9. SCIM provisions service identities | §3.11, §2.7 | `sso-130`…`sso-139` | 🚧 |
| 10. break-glass: off, authz-gated, time-boxed, audited | §3.12, §1.2 inv. 5 | `sso-150`…`sso-159` | 🚧 |
| 11. audit records for every decision | §3.13, §1.2 inv. 7–8 | `sso-160`…`sso-169` **reserved and not yet written**; what is graded today is that a deployment with no journal SAYS so (`sso-213`) and that no record carries a secret (`sso-217`) | 🚧 |
| 11. the operator view as records; metrics are records | §3.14, §2.8 | `sso-170`…`sso-179` | ✅ / 🚧 |
| 12. boundaries as ownership rows | §1.1 | — (prose; graded by the rows it points at) | ✅ |
| 12. invariants, not refusals | §1.2 | invariants 1–3 P1 families; 4–8 P2 families | 🚧 |
| 12. deferrals with honest triggers only | §1.3 | — (each row names a trigger) | ✅ |
| 13. integration map, one normative row each | §11 | each row names its family | 🚧 |
| 13. the interop matrix over every route incl. SLO and signed requests | §3.15, §9.5 | `saml-live-entra`/`-okta`/`-ping`/`-adfs` — the four profiles over the wire; SLO is `deploy-slo-empty`/`-unsigned`, and the round trip still needs a provider that ACCEPTS a LogoutRequest | ✅ / 🚧 |
| 13. this checklist | §13 | — | ✅ |
| — the ten landed routes and their refusals | §5, §6, §7 | `sso-001`…`sso-036`, `deploy-*` | ✅ |
| — replay defense (1405-a) | §7.4, §6.1 step 5 | `session-097`…`session-103` — the table is `session`'s and so is its corpus — plus `deploy-replay` and `saml-replay-refused` over the wire | ✅ |
| — the `sid` / `SessionIndex` binding | §6.7.1 | `sso-031`…`sso-033`, `session-097`…`session-103` | ✅ / 🚧 |

Legend: ✅ shipped · ✅ / 🚧 the code is here and its refusals are graded,
but one half of the row is not yet **measured over the wire** · 🚧 specified
here, implementation in flight as phase 2. No row is 📋, ❌ or ⚠: every
capability RULED 1394-b names is either landed or ordered.

**What the ✅ / 🚧 rows are still owed, named rather than implied.** Every
one of them waits on the same thing: the in-tree identity provider that mints
live, correctly-dated assertions and serves the SAML SSO and SLO endpoints,
the client-credentials grant and the device-authorization endpoint (§9.4 step
3). Until it lands, `slo`'s signed round trip, `token`'s exchange, the device
flow's `slow_down` and its completed poll, and the **admitted** (rather than
denied) operator verb are graded by their refusal halves alone —
`sso-130`…`sso-144`, `sso-170`…`sso-173`, `sso-190`…`sso-193`, and the
`deploy-*` rows §9.5 lists. The enterprise rows — tenant selection, the
templated issuer, rotation, the reverse-proxy base URL, linking and the
provisioning policy, the audit stream — are implemented and are exercised
through the routes that call them, and their own `sso-040`…`sso-129`
families are owed with the live provider that can drive them end to end.

**Replay defense (1405-a) is complete on both paths.** `attach-saml`
presented the assertion's `@ID` already, and `attach-oidc` now presents the
ID token's `jti` to the same table — after the token proves itself and
**before** anything binds, so a replayed callback mints nothing. An ID token
carrying no `jti` records nothing and is not refused: the claim is OPTIONAL
in OpenID Connect Core, the pending table's single-use `state` take is the
defense on that path, and inventing an identifier would be inventing a fact.

## §14. Cross-references

- [`oidc.md`](../stdlib/oidc.md) — the relying party this module mounts (§2.1's parking
  sentence, §3.2's `complete` and `client-credentials`, §3.3's `logout-url`
  and `verify-logout-token`, and the device authorization pair scheduled as
  phase 2 of #1394).
- [`saml.md`](../stdlib/saml.md) — the service-provider verify core, the binding layer
  (RULED: 1402-b) and `sp-metadata` (RULED: 1402-a). Its S-6 sentence is
  amended by RULED 1394-b: the verify core stays a verify core, and the
  signer is [`crypto`](../stdlib/crypto.md)'s, called by saml's emitters.
- [`scim.md`](../stdlib/scim.md) — the provisioning semantics. C-1 (*"It is not a
  mounted service"*) is untouched: **this** is the mount.
- [`session.md`](session.md) — §3.1's `store` / `pending-ttl` / `replay`,
  §3.2's pending table and the sixth attach path `attach-oidc` (§6.1), §3.3's
  `list` for the operator verbs, §3.4's `map-claims`. The link table and the
  service-identity principals live in the same store.
- [`authz.md`](authz.md) — the PEP every operator verb, every agent tool call
  and the break-glass path passes through.
- [`crypto.md`](../stdlib/crypto.md) — the constant-time comparison, the certificate
  reader and its validity window, the password hash, and `xml-sign` as phase
  2 of #1394 (RULED: 1394-b).
- [`journal.md`](journal.md) — the audit records (§3.13).
- [`store.md`](store.md) — the one store every table lives in.
- [`url.md`](../stdlib/url.md) — `query-parse`, the one body reader (invariant 1).
- [`http.md`](http.md) — the message model the `[request]`/`[response]`
  shapes come from, and the metadata client.
- [`net.md`](net.md) — TLS, trust anchors, the proxy, and the scoped grant an
  internal IdP needs.
- [`xap.md`](../xap/xap.md) §21.1 / §22.1 — the initiative ladder the
  projected operator tools obey, and the rule that the IdP is integrated,
  never built. #1292's bridge sessions read the cookie these routes set.
- [`code.md`](../core/code.md) §10.2.5 / §10.3 — `[?rate-limit]`,
  `[?http-service]`, `[resource]`, `[auth]`, and the request/response shapes
  every verb speaks.
- [`governance.md`](../process/governance.md) §9.6 — the `CXER6000–6099`
  allocation.
- [`readiness-rubric.md`](../process/readiness-rubric.md) — §13 grades
  against it.
- [`delivery-grammar.md`](../process/delivery-grammar.md) — the words this
  document's process sentences use.
