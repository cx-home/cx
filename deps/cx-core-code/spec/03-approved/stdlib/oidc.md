# `cx-stdlib/oidc` — OpenID Connect relying party

```cx
[module-meta name=oidc ring=1 tier=A status=current
  [standard ref='OpenID Connect Core 1.0' title='OpenID Connect Core']
  [standard ref='OpenID Connect Discovery 1.0' title='OpenID Provider Discovery']
  [standard ref='RFC 7636' title='PKCE']
  [standard ref='RFC 7523' title='JWT client authentication']]
```

**Status:** Current

Normative reference for the `cx-stdlib/oidc` sub-package. (RULED: O-1…O-8 — ledger/rulings_2026_08_28_oidc_rp_1090.md, #1090.)

---

## §1. Scope

`cx-stdlib/oidc` is the **client** half of OAuth 2.0 / OpenID Connect: the relying party's login dance a CX feature performs against an external identity provider, and the machine client's token grant (`client_credentials`, RULED: #728 CK-7) against the same token endpoint. The verification half — proving a token is validly signed and current — already lives in [`cx-stdlib/crypto`](crypto.md) §3.10, and this module composes it rather than repeating it.

What it does:

- **Discovery** — read an issuer's `/.well-known/openid-configuration` and its JWKS.
- **Authorization request** — build the redirect URL with `state`, `nonce` and PKCE.
- **Token exchange** — redeem an authorization code, with the client authenticating.
- **ID-token validation** — everything beyond a signature check: nonce binding, `at_hash`, `azp`, issuer identity.
- **Refresh** — redeem a refresh token, honouring rotation, and revalidate the returned ID token against the original authentication (OIDC Core §12.2).
- **UserInfo** — read the claims a thin ID token leaves behind the provider's UserInfo endpoint.
- **Logout** — the RP-initiated logout URL, and back-channel `logout_token` verification.

What it does **not** do. The identity provider stays external (`xap.md` §22.1 — integrated, never built). This module holds no state: no discovery cache, no session, no token store (RULED: O-3). It hands values back and the caller persists them — that is what [`cx-platform/session`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/session.md) is for, and `session` stays the claim-set *consumer*, never the IdP client. It also receives nothing: **the routes that receive an OIDC callback and the two logout channels are [`cx-platform/sso`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md)**, which mounts `begin` behind `login`, `complete` behind `callback` (through `session:attach-oidc`, so the redemption is in-path), and `logout-url` / `verify-logout-token` behind the three logout routes (RULED: 1394-a). **Scheduled (RULED: 1394-b): the RFC 8628 device authorization grant enters this module as phase 2 of #1394** — the two protocol calls, nothing more; the routes that render the user code, park the device code so it never reaches the client, and bound the poll interval are [`sso`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §6.6's.

## §2. Conceptual model

### §2.1. Two calls carry the dance

The common way an OIDC integration is broken is a **forgotten binding** — no `nonce`, no PKCE verifier, no `at_hash` check — and a surface of loose helpers invites exactly that. So the flow has two composite verbs (RULED: O-2):

```
begin  → redirect the user agent → (IdP authenticates) → callback → complete
```

`begin` generates the `state`, `nonce` and PKCE `code-verifier` **together, internally**, and returns them alongside the URL. `complete` takes that same value back and refuses to proceed unless the callback agrees with it. A caller cannot omit the nonce, because they never generated one separately.

```cx
[?lib 'cx-stdlib/oidc']
[?let [= $req [$oidc:begin $config {}]]
  [; park $req with [$session:pending-put $req $cfg] — it answers the `state`
     that names the row — then redirect to $req@url; the callback takes it back
     ONCE with [$session:pending-take $state $cfg] (session.md §3.2). There is
     no session before login to persist it in (RULED: 1394-a / 1395-a). ]
  $req@url]
```

On the way back:

```cx
[?let [= $tokens [$oidc:complete $config $req $callback-params $client-auth $now {}]]
  [$crypto:claim [$oidc:claims $tokens] "sub"]]
```

The low-level verbs (§3.3) are public too, for a caller that must interleave its own steps — but the composite pair is the supported path.

### §2.2. Values, not configuration

Every input is an ordinary CX element, so a deployment can build one from a document, a store record, or a literal:

```
[oidc-provider issuer="…" authorization-endpoint="…" token-endpoint="…"
               jwks-uri="…" end-session-endpoint="…" userinfo-endpoint="…"
               device-authorization-endpoint="…" [jwks [jwk …] …]]
[oidc-config client-id="…" redirect-uri="…" scope="openid profile email" [oidc-provider …]]
[client-auth method=:private-key-jwt kid="…" [ec-private-key …]]
[auth-request url="…" state="…" nonce="…" code-verifier="…" max-age="…"
              [extras <name>="<value>" …]]
[tokens access="…" refresh="…" token-type="Bearer" expires-at=… [claims …]]
[device-authorization device-code="…" user-code="WDJB-MJHT"
                      verification-uri="…" verification-uri-complete="…"
                      interval=5 expires-at=…]
[device-pending interval=5 reason="authorization_pending"]
```

**`[auth-request]`'s `[extras …]` child** is where `begin`'s caller-supplied
query parameters are RECORDED (RULED: 1399-a §2). The two halves are one
decision: extras that only reached the URL would be lost by every caller
that persists the `[auth-request …]` across the redirect and rebuilds the
URL from it, and the rebuilt URL would then differ from the one the person
was actually sent to. `max-age` is recorded on the request for the same
reason — §5 checks the returned `auth_time` against it, on the callback,
when the request itself is all that is left of what was asked for.

`[claims]` is the **same** verified claim-set value `crypto:jwt-verify` returns, so everything downstream — `session` attach, `authz` mapping, `crypto:claim` — already knows how to read it. No second claim shape is introduced.

### §2.3. The offline seam

Discovery and token exchange need the network. Validation does not. `validate-id-token` takes the JWKS and `now` as arguments and reads no clock, so the security-critical half is a pure function that a fixture can pin exactly — the same fetch-once / verify-many seam `crypto.md` §3.10 draws, and for the same reason.

## §3. Public function surface

### §3.1. Discovery and configuration

```
[?def discover scope=public impure [returns element] ($issuer::string $opts::map {}) ...]
[?def config   scope=public pure   [returns element] ($provider::element $opts::map {}) ...]
```

`discover` GETs `<issuer>/.well-known/openid-configuration`, then GETs the `jwks_uri` it names, and returns one `[oidc-provider …]` carrying both. Requires the **`net`** capability (§9). It refuses `CXER5301` when the document's own `issuer` does not equal the requested issuer **exactly** — the anti-mix-up check, and the reason discovery is not just a URL fetch.

`config` (pure) combines a provider with the caller's own identity: `opts` carries `client-id` (required), `redirect-uri` (required), `scope` (default `"openid"`), and optional `audience` / `prompt` / `ui-locales` / `acr-values` / `login-hint`. It refuses `CXER5302` on a non-`https` endpoint unless `opts.allow-insecure` is explicitly true — which exists for a localhost test IdP and is refused for any other host.

Each optional key is a query parameter `authorize-url` emits, in §4's fixed order (RULED: 1399-a §3):

| `config` key | Emitted as | What it is for |
|---|---|---|
| `audience` | `audience` | the API audience an Auth0 / Okta authorization server mints the *access* token for. Recorded since #1090 and emitted nowhere until 1399-a — a deployment that set it got silence |
| `prompt` | `prompt` | `login` / `consent` / `none`, OIDC Core §3.1.2.1 |
| `acr-values` | `acr_values` | the authentication contexts this deployment will accept; §5 checks a returned `acr` against them |
| `ui-locales` | `ui_locales` | the IdP's login-page language preference |
| `login-hint` | `login_hint` | the identifier to pre-fill. Read since #1090 and documented nowhere until now |

The options key set is closed: a key a verb does not take is refused by name with `cx-err:CXER5310` (README §4.1; cx-private#1812, case `oidc-074`; RULED: GAPS-1). `config` takes `client-id`, `redirect-uri`, `scope`, `allow-insecure`, `transport` and the five keys of this table; `discover` and `userinfo` take `transport`; `complete` and `device-poll` take `alg`, `acr-values`, `transport`; `refresh` takes `alg`, `previous`, `transport`; `client-credentials` and `device-begin` take `scope`, `transport`; `jwt-bearer` takes `scope`, `sub`, `alg`, `kid`, `transport`; `validate-id-token` takes `access-token`, `acr-values`, `alg`; `logout-url` takes `id-token-hint`, `post-logout-redirect-uri`, `state`. `begin`'s and `authorize-url`'s maps are **open** — they carry caller extras, query parameters this module does not model (§3.3, §4) — and `complete`'s `$callback` is the IdP's own parameters, data rather than options.

**The provider must carry an `issuer`** — `config` refuses `CXER5302` without one, because `validate-id-token`'s `iss` equality and `verify-logout-token`'s are both made against it, and a missing issuer would make them compare against the empty string. An issuer is compared for **equality after trailing `/` characters are trimmed from both sides**: `https://idp.example/` and `https://idp.example` are the same issuer, everywhere the comparison is made (`discover`'s mix-up check, §5's `iss`, the logout token's). Discovery documents and tenant configuration disagree about that slash constantly, which is why the tolerance is a rule rather than an accident of two `trim` calls. **Nothing else is normalised** — no case folding, no default-port removal, no path normalisation — and **a prefix is never a match**: a token whose `iss` is `https://idp.example` does not satisfy a provider configured for `https://idp.example/tenant1`. Both arms are graded (§8).

**`opts.transport` — one map for every dial (RULED: 1396-a).** Both verbs take it, and its keys are the http client's own ([`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.1): `tls` (net's `tls::map` — `ca`, `cert`, `key`, `verify`, `pin`, `min-version`, `server-name`), `timeout`, `proxy`. `config` RECORDS it as a `[transport …]` child on the `[oidc-config]`, and `complete` / `refresh` / `client-credentials` inherit it from there — a per-call `opts.transport` overrides it key by key, so a lane can replace just the proxy without restating the trust anchor. `discover` runs before any config exists and so reads its own `opts.transport` directly; [`crypto.md`](crypto.md) §3.10's `jwks-fetch` takes the same map, which is how a rotation re-fetch goes through the deployment's proxy rather than past it. A corporate deployment behind an egress proxy or an internal root CA is configured in exactly one place.

A caller that already has provider metadata (from its own configuration, or a cached `discover` result) skips `discover` entirely and builds `[oidc-provider …]` directly. That is the point of the split.

### §3.2. The flow

```
[?def begin    scope=public impure [returns element] ($config::element $opts::map {}) ...]
[?def complete scope=public impure [returns element] ($config::element $request::element $callback::map $client-auth::element $now::datetime $opts::map {}) ...]
[?def refresh  scope=public impure [returns element] ($config::element $refresh-token::string $client-auth::element $now::datetime $opts::map {}) ...]
[?def client-credentials scope=public impure [returns element] ($config::element $client-auth::element $now::datetime $opts::map {}) ...]
[?def jwt-bearer scope=public impure [returns element] ($config::element $key::element $now::datetime $opts::map {}) ...]
[?def device-begin scope=public impure [returns element] ($config::element $client-auth::element $now::datetime $opts::map {}) ...]
[?def device-poll  scope=public impure [returns element] ($config::element $authorization::element $client-auth::element $now::datetime $opts::map {}) ...]
[?def userinfo scope=public impure [returns element] ($config::element $tokens::element $now::datetime $opts::map {}) ...]
```

`client-credentials` (RULED: #728 CK-7) is the machine grant: it POSTs
`grant_type=client_credentials` — with `scope` from `$opts.scope` when given —
to the discovered token endpoint under §3.4's client authentication (the same
`[client-auth]` element, the same `private_key_jwt` assertion path), and
returns `[tokens access= token-type= expires-at= [scope …]]` with **no ID
token and no refresh token**: a machine token is re-minted before
`expires-at`, never refreshed. A non-2xx is `CXER5306`; an `error` body is
`CXER5303`; the capability is `net` (§9). This is the grant a connector
feature's `cx-connector` library obtains its bearer token with. *Named
landing:* the verb is unimplemented; its effect-point row
(`oidc-client-credentials` → `net`) lands in `security.md` §2.1 WITH the
implementation, because the `check-effect-alignment` gate asserts spec ↔
implementation equality in both directions — a row ahead of the code is a
red gate, not a head start.

`jwt-bearer` (cx-platform-connector#34; owner 2026-10-21, G-1 (a)) is the
service-account grant of RFC 7523 §2.1: the account signs an assertion with
its own key and POSTs it AS the grant —
`grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion=<jwt>` — to
the discovered token endpoint, with no client authentication (§2.1 makes it
optional, and Google's service accounts take none). The assertion is `iss` =
the config's `client-id` (the account), `sub` = `$opts.sub` when given (the
user an account with domain-wide delegation acts for), `aud` = the token
endpoint, `scope` = `$opts.scope` (a claim: Google reads the requested scopes
from the assertion), `iat` = `$now`, `exp` = `$now` + 300; it is signed by
`crypto:jwt-sign` under `$opts.alg`, defaulting from the key as §3.4's
assertion does, with `$opts.kid` in the header when given (Google: the
account JSON's `private_key_id`). `$key` is an `[rsa-private-key …]` or `[ec-private-key …]` —
`crypto:private-key-from-pem` reads one from the PKCS#8 PEM a service account
is issued — or a `[service-account-key <json>]` holding that key file whole
(Google's JSON: `client_email`, `private_key`, `private_key_id`), its text a
string or the `[?secret]` a connector resolved. The file is consumed where
the key is used and never returned (the client-auth `[secret]` child's rule):
its `client_email` is the assertion's `iss`, its PKCS#8 `private_key` the key,
its `private_key_id` the `kid` unless `$opts.kid` names one. Anything else —
another element, a file that is not JSON or carries no `client_email` or no
readable `private_key` — is `CXER5310` before any dial, naming the field and
never its value. It carries no
`jti` (RFC 7523 §3: optional), so the verb draws no entropy and is impure by
`net` alone. The answer is the machine grant's `[tokens access= token-type=
expires-at= [scope …]]`, a volunteered refresh token dropped: an assertion
grant is re-minted, never refreshed. A non-2xx is `CXER5306`, an `error` body
`CXER5303` — the same rows as `client-credentials`.

`begin` is the module's only source of randomness (RULED: O-4): it draws `state`, `nonce` and a PKCE `code-verifier` from [`cx-stdlib/random`](random.md)'s `crypto-bytes`, each 32 bytes base64url-encoded, and returns them with the authorization URL. Generating them internally makes reuse-by-mistake structurally impossible — the reasoning `crypto.md` §3.7 uses for AEAD nonces.

**`begin`'s `opts.client-auth`** (RULED: 1407-a §7) is the `[client-auth …]` element `complete` will be given, supplied early so §3.4's public-client guard can run *before* the user is redirected: a `:none` client against a provider that does not advertise `S256` is `CXER5307` here rather than after the round trip. It is optional — `complete` makes the same refusal unconditionally — and it is **consumed, never emitted**: it is not a caller extra and never reaches the authorization URL.

`complete` runs, fail-closed, in order:

1. **Callback shape** — an `error` parameter from the IdP surfaces as `CXER5303` carrying `error` / `error_description` / `error_uri` verbatim; a missing `code` is `CXER5304`.
2. **`state` binding** — constant-time comparison against `request@state`; mismatch is `CXER5305`. This is the CSRF check and it happens **before** the code is spent.
3. **Issuer identification (RFC 9207, RULED: 1409-b)** — when the callback carries `iss` it must equal the provider's issuer, or `CXER5301`; when the provider's discovery document advertised `authorization_response_iss_parameter_supported: true` and the callback carries **no** `iss`, that is `CXER5304` — the provider promised one, so its absence is a malformed callback rather than a mismatch. A provider that advertised nothing is not refused on silence. This too happens **before** the code is spent: a relying party configured for several identity providers must know which one answered before it redeems a code at a token endpoint.
4. **PKCE verifier** — the `[auth-request …]` must carry a `code-verifier`, or `CXER5310`: an empty one would POST `code_verifier=` and leave the provider to decide what that meant. It is checked *before* the provider-capability row below, because a request this module could not have built is the caller's own bug whatever the provider supports.
5. **PKCE availability** — a `:none` public client against a provider that does not advertise `S256` in `code_challenge_methods_supported` is `CXER5307` (§3.4). This module always sends S256, so such a provider is one the client cannot authenticate to at all. **An omitted field is an answer rather than silence**: RFC 8414 §2 says a metadata document without it describes a server that does not support PKCE, and that is the one place this module's fail-closed reading differs from its treatment of the RFC 9207 `iss` promise, which *is* a promise and so is not read into silence.
6. **Token exchange** — POST to the token endpoint with the code, the redirect URI, the PKCE `code_verifier`, and the client authentication of §3.4. A non-2xx response is `CXER5306` carrying the IdP's own `error` body. **The token POST never follows a redirect** (RULED: 1396-a), whatever `transport.follow-redirects` says: a 3xx here is `CXER5306` naming the status and the `Location`, because following it would re-POST the authorization code and the client secret to whatever that header named. `discover`'s GETs still follow, bounded as ever — a `/.well-known` redirect to a canonical host is ordinary. A 429 or 503 carrying `Retry-After` is the same refusal with a `retry-after=<seconds>` attribute on the err (delta-seconds and HTTP-date both normalised); the verb never sleeps and retries, because re-POSTing a code the IdP has already burned is the double-redeem this rule exists to prevent, and the caller — `sched`, the deployment — is the one that can decide.
7. **ID-token validation** — §5, in full, under the caller's `opts.alg` narrowing when one was given.
8. **`at_hash`** — binds the ID token to the access token that came with it.

It returns `[tokens …]` only after all of them pass. `opts.alg` is read **before** step 1, so a malformed allow-list is refused without burning an authorization code to say so.

`refresh` redeems a refresh token and **revalidates the ID token per OIDC Core §12.2** when one is returned (RULED: 1399-a §1). **Rotation is honoured**: when the response carries a new refresh token, the returned value carries it, and the caller must persist the new one — the spec says so because a caller that keeps the old one silently loses the session at the next refresh.

**`opts.previous` — the original `[claims …]`.** §12.2 defines a refreshed ID token entirely by reference to the original authentication, so revalidation needs the original claim-set, which is exactly what a session holds:

| Check | With `opts.previous` | Without it |
|---|---|---|
| signature, `iss`, `aud`, `azp`, `exp`, `iat`, `sub` present, `at_hash` | runs (§5) | runs (§5) |
| `nonce` | §12.2: **SHOULD NOT** be present; if present it **MUST** equal the original's, else `CXER5305`. Entra returns the original, which is why this has to be checkable rather than skipped | skipped — there is no request to bind to, and a refresh has none |
| `sub`, `aud`, `azp` continuity | must equal the original's, else `CXER5308` | skipped |
| `auth_time` | when both carry one, must be equal, else `CXER5308` | skipped |

Without `previous` the honest refresh-token-only caller keeps working: what it gives up is continuity, never signature, issuer, audience or expiry. The returned `[tokens …]` carries **real `[claims …]`**, so `[$oidc:claims $t]` works on a refreshed value — before 1399-a it always raised. `[no-claims]` now means one thing only: the provider returned no ID token, and `claims`'s refusal says so.

**`device-begin` / `device-poll` — RFC 8628, in two verbs (RULED: 1394-b).**
This is the grant a **terminal** logs in with: a CLI, an agent on a machine
with no browser, a device with no keyboard worth typing a password on. It is
the third way a principal reaches a session here — `complete` is the
browser's, `client-credentials` is a machine's **own** identity, and this one
is a **person** authorizing a device out of band.

Two verbs rather than one, because the flow has two instants with a human
walking to another screen between them. A single verb would have to block,
and a verb that blocks for the length of someone's attention is not one a
deployment can mount behind a request.

`device-begin` POSTs to the provider's `device_authorization_endpoint` under
§3.4's client authentication and answers
`[device-authorization device-code= user-code= verification-uri=
verification-uri-complete= interval= expires-at=]`. A provider that
publishes **no** `device_authorization_endpoint` runs no device flow at all,
and that is `CXER5302` — the *deployment's* configuration is wrong, not the
request, and answering before the dial is what keeps an operator from
looking at the network for a key the identity provider never published. RFC
8628 §3.2 makes `device_code`, `user_code`, `verification_uri` and
`expires_in` required; a response missing one is `CXER5306` rather than a
value whose poll could only fail later, further from the cause. `expires_in`
is carried as **`expires-at`** for the same reason `[tokens]` is: a duration
is only meaningful beside the instant it was read, and the caller that
persists this value no longer has that instant. `interval` defaults to `5`.

`device-poll` asks the token endpoint whether the person has authorized it
yet, with `grant_type=urn:ietf:params:oauth:grant-type:device_code`:

| Provider answer | `device-poll` answers |
|---|---|
| `authorization_pending` | `[device-pending interval=… reason="authorization_pending"]` |
| `slow_down` | `[device-pending interval=…]` with the interval **widened by 5 s** (RFC 8628 §3.5), so the next poll uses the new one rather than being told to slow down again forever |
| `access_denied`, `expired_token`, any other `error` | `CXER5303` carrying the provider's own error verbatim |
| tokens | the ID token is validated (§5) and `[tokens …]` is returned |

**Waiting is a VALUE, not a refusal.** `[device-pending]` is the normal state
of a device flow, and a code meaning "not yet" caught by a caller's error
handling would turn that normal state into a fault every five seconds. This
is the one place where a non-2xx from the token endpoint does **not** become
a refusal, and it is deliberate.

A poll past the authorization's own `expires-at` is `CXER5306` **here**,
before the dial: it cannot succeed however many times it is asked, and a CLI
polls every five seconds forever. A `[device-authorization …]` with no
`device-code`, or an argument of some other element shape, is `CXER5310` —
a poll is an authenticated POST carrying a credential and does not take an
educated guess at what it was handed.

There is **no nonce and no PKCE**: RFC 8628 has neither, and the binding that
makes the browser flow safe is the device code itself, which never leaves the
process that asked for it. So the validation shape is `refresh`'s rather than
`complete`'s, and saying so is better than pretending a nonce exists. Both
verbs require `net` (§9).

`userinfo` (OIDC Core §5.3; RULED: 1409-b) GETs the provider's `userinfo_endpoint` with the `[tokens …]` access token as a bearer credential and returns the **same `[claims …]` shape**. Its security content is one check: **the response's `sub` MUST equal the ID token's**, or `CXER5308` — §5.3.2 says a UserInfo response whose subject differs "MUST NOT be used", and without the check a confused or hostile endpoint would hand the caller another principal's profile under this session's authority. The subject is read off the `[tokens …]` *before* the dial, so a value with no verified claim-set is `CXER5310` rather than a wasted request. The named consumer is a tenant with a **thin ID token** — Okta's default — which puts most claims behind this endpoint. Requires `net` (§9); a non-2xx or unparseable response is `CXER5306`; a provider with no `userinfo-endpoint` is `CXER5302`. A **capability denial propagates unchanged** as `CXER0271` rather than being wrapped (RULED: 1408-a §2) — §9 says the effect point raises it, and an operator who is missing `--allow-net` should not have to read a `CXER5306` to find that out.

### §3.3. The pure half

```
[?def authorize-url       scope=public pure [returns string]  ($config::element $request::element $opts::map {}) ...]
[?def pkce-challenge      scope=public pure [returns string]  ($verifier::string) ...]
[?def validate-id-token   scope=public pure [returns element] ($config::element $request::element $id-token::string $now::datetime $opts::map {}) ...]
[?def logout-url          scope=public pure [returns string]  ($config::element $opts::map {}) ...]
[?def verify-logout-token scope=public pure [returns element] ($config::element $logout-token::string $now::datetime) ...]
[?def claims              scope=public pure [returns element] ($tokens::element) ...]
```

`pkce-challenge` is `base64url(sha256(verifier))` — **S256 only**; `plain` is refused (§6). A verifier outside RFC 7636 §4.1's 43–128 characters is `CXER5310`: that is a malformed request, not a weak challenge.

`validate-id-token` takes the JWKS from the config's own provider rather than as a separate argument, because a config whose provider carries no keys cannot validate anything and should say so once (`CXER5302`) instead of at every call site. `opts.access-token` supplies the token an `at_hash` is checked against. `opts.acr-values` says which authentication contexts the request asked for; absent, the config's `acr-values` is used, and absent from both nothing is checked (§5). `opts.alg` narrows the signature algorithms this deployment will accept — §5.

`verify-logout-token` implements OIDC Back-Channel Logout §2.6 and refuses, each with `CXER5309` unless noted: a `typ` header naming anything but `logout+jwt` (absent is accepted — the parameter is optional, and RFC 8725 §3.11's explicit typing is what makes a *present* one load-bearing); an `aud` that does not contain this config's client id, which is what keeps a logout token minted for a **different** relying party at the same issuer from logging this one's user out (RULED: 1407-a §4); an `iss` that is not the provider's (`CXER5301`); a **`nonce`**, which means an ID token is being replayed as a logout token; no `sub` and no `sid`; and a missing back-channel-logout `events` entry. `jti` replay tracking is **scheduled onto the session replay store** (#1405) rather than built here: a second dedup machinery is the one thing this repo will not have two of, and `sid` → session binding belongs to the deployment that mounts the logout route (#1394).

`authorize-url` takes `$opts` as **caller extras** — query parameters this module does not model, emitted verbatim after the fixed set in input order (§4; RULED: 1399-a §2). `domain_hint` is the named consumer: it is how an Entra tenant is told which federated domain to send the user to, and a deployment that needs it had no way to add it. An extra naming a parameter the flow owns is `CXER5310` — overriding `state` or `nonce` through extras is precisely the hazard §2.1's "generated together, internally" exists to prevent.

Two verbs are deliberately **absent**, because each would be surface without capability:

- **No `parse-callback`.** A callback is a query string, and CX already has one query parser — [`url:query-parse`](url.md). A second one in this module would be a second thing to keep correct.
The `claims` accessor is the one apparent convenience that is NOT one. A path step does **not** give the element back — `$tokens/claims` steps INTO it and yields its content, so without this verb a caller would write `[$first $tokens/*]` for the most common operation in the module. What it returns is `crypto:jwt-verify`'s own `[claims]`, unchanged: this module introduces no second claim shape, which is why `session` and `authz` consume its output with the machinery they already have.
### §3.4. Client authentication

```
[client-auth method=:secret-basic     secret="…"]
[client-auth method=:secret-post      secret="…"]
[client-auth method=:private-key-jwt  kid="…" [ec-private-key …]]
[client-auth method=:secret-jwt       secret="…"]
[client-auth method=:none]
```

`private_key_jwt` (RFC 7523) composes [`crypto:jwt-sign`](crypto.md) §3.10: the client assertion is `iss` = `sub` = client id, `aud` = the token endpoint, with a `jti` and an `exp`. Because `jwt-sign` is pure and reads no clock, `complete` supplies the assertion's `exp` from the `now` it was handed — the module reads no clock either.

**`client_secret_jwt` (RFC 7523 §2.2) — an HS-signing exception scoped to client assertions, and nothing else (RULED: 1409-a, owner).** Okta and Ping commonly default a confidential client to this method, so a tenant so configured could not connect and could not be made to. The assertion is the same shape as `private_key_jwt`'s — `iss` = `sub` = client id, `aud` = the token endpoint, a `jti` and an `exp` from the caller's `now` — signed **HS256 with the registered client secret**, and sent as the same `client_assertion` form pair. A `[client-auth]` with `alg=` naming anything but `HS256` is `CXER5307`: the exception is exactly one algorithm on exactly one token.

**The scope of the exception is the whole ruling.** `HS*` stays permanently refused for ID tokens and everywhere else — [`crypto.md`](crypto.md) §3.10's **J-4** is untouched, `crypto:jwt-sign`'s supported set does not gain `HS256`, and `crypto:jwt-verify`'s allow-list does not either. The signing path is **private to this module** and reaches crypto's HMAC primitive directly, so there is no route from the public JOSE surface to it. That is not the alg-confusion hazard J-4 exists to close: the key is the registered client secret rather than a key fetched from a JWKS, the token is one this relying party *sends* and never verifies, and its audience is a single endpoint the deployment configured. §8 carries a fixture asserting an `HS256` **ID token** is still refused, so the exception reads exactly as wide as it is.

`:none` is a public client and is accepted **only** with PKCE, which this module always sends; a `:none` client against a provider whose published `code_challenge_methods_supported` omits `S256` — **or that publishes none at all**, which RFC 8414 §2 defines as not supporting PKCE — is `CXER5307`. `discover` records the published methods on the `[oidc-provider …]` as `code-challenge-methods`, so a provider built by hand states its own support the same way. `complete` makes this refusal unconditionally; `begin` makes it too when it was told the client authentication (§3.2), which is the difference between refusing before the user is redirected and refusing after.

## §4. Determinism and purity

- `begin` is the only `impure`-by-randomness verb; `discover` / `complete` / `refresh` / `client-credentials` / `userinfo` are `impure` by `net`. Everything in §3.3 is `pure`.
- No verb reads the clock. `now` is a parameter, exactly as in `crypto:jwt-verify`, so an entire login can be replayed in a fixture.
- `authorize-url` orders its query parameters deterministically, so an equal request yields a byte-identical URL. The order is fixed (RULED: 1399-a §3):

  1. the eight the flow owns — `response_type`, `client_id`, `redirect_uri`, `scope`, `state`, `nonce`, `code_challenge`, `code_challenge_method`;
  2. the config-derived five, each emitted only when set — `audience`, `prompt`, `acr_values`, `ui_locales`, `login_hint`;
  3. `max_age`, from the request;
  4. the caller's extras, in input order.

- **`begin` records its extras on the `[auth-request …]`** as an `[extras …]` child, and `authorize-url $config $request` with no `$opts` re-derives the byte-identical URL from the request alone (RULED: 1399-a §2). The two halves are one decision: extras that only reached the URL would be lost by every deployment that persists the request and rebuilds the redirect later. A per-call `$opts` wins over the recorded set.

```cx
[?let [= $req [$oidc:begin $config {domain_hint: "corp.example"}]]
  [; $req@url and [$oidc:authorize-url $config $req] are the same bytes ]
  $req@url]
```

## §5. ID-token validation

`crypto:jwt-verify` answers "is this token validly signed and currently valid". A relying party must check more, and each failure gets its own code, because an integration that cannot tell "wrong nonce" from "expired" cannot be debugged (RULED: O-7):

| Check | Failure |
|---|---|
| Signature, `exp`/`nbf`, structural — delegated to `crypto:jwt-verify` | its own `CXER371x` code, propagated |
| `alg` is in the caller's `opts.alg` allow-list, when one was given | `CXER3713`, crypto's own |
| `iss` equals the provider's issuer after trailing `/` is trimmed from both sides — never a prefix (§3.1) | `CXER5301` |
| `sub` is present — OIDC Core §2 makes it required, and it is the principal every consumer reads | `CXER5308` |
| `aud` contains the client id | `CXER5308` |
| `azp` equals the client id when `aud` has more than one value | `CXER5308` |
| `nonce` equals `request@nonce` | `CXER5305` |
| `at_hash` matches the access token when present, and is **required** when `aud` is multi-valued | `CXER5308` |
| `auth_time` present and within `max-age`, when `max-age` was requested | `CXER5308` |
| `acr` is one of the requested `acr_values`, when the token returns one and a set was asked for | `CXER5308` |

`amr` is projected into the claim-set as it arrived and is checked here not at all: which authentication methods are sufficient is policy, and policy is [`authz`](authz.md)'s (RULED: 1409-b).

On the **refresh** path the nonce row is replaced by OIDC Core §12.2's and the continuity rows are added; see §3.2's table.

The allowed signing algorithms are `crypto:jwt-verify`'s roster (`RS*`, `PS*`, `ES*`, `EdDSA`); `HS*` and `alg:"none"` stay refused there and therefore here (crypto.md §3.10, RULED: J-4). The `client_secret_jwt` exception of §3.4 does not reach this table: it signs a token this relying party *sends*, and nothing here verifies one.

### §5.1. Key rotation — one bounded re-fetch, and no cache (RULED: 1405-a §3)

An identity provider rotates its signing keys on its own schedule and tells
nobody. The first token signed by the new key names a `kid` the provider
value does not carry, key selection answers **`CXER3714`**, and every login
fails until something re-reads the JWKS. This module holds no cache, so
before 1405-a "until something re-reads it" meant "until an operator
restarts the deployment".

So: **one** re-fetch, bounded, on exactly that code. When
`crypto:jwt-select-key` answers `CXER3714` and the provider carries a
`jwks-uri`, the impure verbs that already hold `net` — **`complete`**,
**`refresh`**, **`device-poll`** — re-GET that URI once, through the same
`transport` map every other dial uses (§3.1), and retry selection. A second
miss is the `CXER3714` refusal **unchanged**: a `kid` still unknown after a
fresh read is not a rotation, it is a token this provider did not sign, and
re-fetching in a loop on one would be a request amplifier pointed at the
identity provider. A re-fetch that itself fails — denied, unreachable,
unparseable — leaves the **original** refusal standing, because replacing an
honest "unknown kid" with a transport message would say nothing about why the
login failed.

**The module still holds no cache** (O-3 stands). The refreshed key set comes
back on the result as an `[oidc-provider …]` child of `[tokens …]`, so the
caller — which is the thing that persists the provider value — can store it.
A call that made no re-fetch adds nothing, so the ordinary result is
byte-identical to what it has always been.

**`validate-id-token` is deliberately not in that list.** §4 makes it pure:
it reads no clock and dials nothing, and a pure verb that fetched a key set
over the network would be neither — a `pure` wrapper over an impure
primitive is `CXER0233`, and the purity is what lets a whole login replay in
a fixture. A caller holding only the pure verb re-runs `discover` itself and
validates again, which is the same two reads in its own hands. That
asymmetry is graded: the corpus pins the impure verbs' recovery at the
interop step and the pure verb's `CXER3714` offline.

**The caller NARROWS that roster with `opts.alg`** (RULED: 1407-a §3) — one `alg` or a list, on `complete`, `refresh` and `validate-id-token`, forwarded verbatim as `crypto:jwt-verify`'s `expected-alg`. A deployment whose identity provider signs `RS256` only should accept `RS256` only, and without the knob it accepted any of ten; the refusal is crypto's own `CXER3713`, naming the token's `alg` and the allow-list, for the same reason an expired token propagates `CXER3711` — this module does not restate crypto's answers. The knob **only ever narrows**: crypto checks its supported roster before the allow-list, so listing `HS256` or `none` could never widen anything, and an `opts.alg` naming a value outside the roster is `CXER5310` so a deployment learns that at once rather than through a login that refuses every token. **`kid` pinning is deliberately not offered** — JWKS rotation makes a pinned `kid` a self-inflicted outage, and the allow-list is the honest knob. `userinfo` takes no such key: its response is a JSON document rather than a JWS, so there is no algorithm to constrain.

## §6. Permanently refused

Recorded as decisions, not gaps (RULED: O-6):

- **Implicit and hybrid flows** — tokens in the URL fragment, removed by OAuth 2.1. `response_type` is always `code`.
- **Resource-owner password credentials** — hands the user's password to the relying party, which is the thing OIDC exists to prevent.
- **PKCE `plain`** — S256 only. And a **public (`:none`) client against a provider that does not advertise `S256`** is refused rather than downgraded (§3.4): PKCE is the whole of a secretless client's protection for its authorization code, and RFC 8414 §2 makes an omitted `code_challenge_methods_supported` a statement that the server does not support it.
- **Dynamic client registration** — no live consumer; registration is an operator step.
- **`alg:"none"` and `HS*` for ID tokens, logout tokens, and everything else this module verifies** — inherited unchanged from crypto.md §3.10. The one exception is §3.4's `client_secret_jwt` assertion, which this module *signs* and never verifies (RULED: 1409-a).
- **Token introspection (RFC 7662)** — a resource-server verb. This module is a relying party and verifies ID tokens itself; asking an IdP whether a token it just issued is valid would replace a local signature check with a network round trip (RULED: 1409-b).
- **Rich Authorization Requests (RFC 9396)** — no consumer for v1 (RULED: 1409-b).

**Deferred, with the trigger that reopens each (RULED: 1409-b).** These are not refusals. Each is a decision to wait for a named consumer, recorded so a reader can tell *declined* from *forgotten* — which is what #1409 found missing:

| Deferred | Trigger that reopens it |
|---|---|
| **PAR / JAR** (RFC 9126 / 9101) | the first FAPI-profile tenant |
| **DPoP and mTLS-bound tokens** (RFC 8705) | the same trigger. The mTLS *client certificate to the token endpoint* is not this: it is the `transport.tls` map of §3.1 and already exists |
| **ID-token encryption (JWE)** | the first tenant that will not send a plaintext ID token over TLS — mirroring [`saml.md`](saml.md) §1.1's XML-Encryption trigger |

Front-channel logout, refresh-token revocation (RFC 7009) and `Retry-After` back-off are **scheduled** rather than refused or deferred, and belong to the deployment surface and the transport map rather than to this module's verb list.

## §7. Error codes

Band `CXER5300–5399` is allocated to `cx-stdlib/oidc` (RULED: O-8).

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER5300` | `E_OIDC_DISCOVERY_FAILED` | `discover` — non-2xx, transport fault, or a document that is not a discovery document (carries the underlying `[err]`) |
| `CXER5301` | `E_OIDC_ISSUER_MISMATCH` | discovery document's `issuer` ≠ requested issuer; an ID token's `iss` ≠ the provider's; or a callback's RFC 9207 `iss` ≠ the provider's |
| `CXER5302` | `E_OIDC_CONFIG_INVALID` | missing `client-id`/`redirect-uri`, provider with no `issuer` or no `userinfo-endpoint` where one is needed, non-`https` endpoint without an explicit localhost allowance, malformed provider element |
| `CXER5303` | `E_OIDC_PROVIDER_ERROR` | the IdP returned an `error` on the callback or the token endpoint (carries `error` / `error_description` / `error_uri`, each verbatim) |
| `CXER5304` | `E_OIDC_CALLBACK_INVALID` | callback carries no `code`, carries no `iss` where the provider advertised one (RFC 9207), or is not a parameter map |
| `CXER5305` | `E_OIDC_BINDING_MISMATCH` | `state` or `nonce` does not match the `[auth-request]`; a refreshed token's `nonce` ≠ the original's (§12.2) |
| `CXER5306` | `E_OIDC_TOKEN_EXCHANGE_FAILED` | token endpoint non-2xx / unparseable / missing `id_token` (`complete`, `refresh`); token endpoint non-2xx / unparseable / missing `access_token` (`client-credentials`, `jwt-bearer`); userinfo endpoint non-2xx / unparseable (`userinfo`). Carries `error_uri` verbatim when the body named one |
| `CXER5307` | `E_OIDC_CLIENT_AUTH_INVALID` | malformed `[client-auth]`, `:secret-jwt` with an `alg` other than `HS256`, or `:none` against a provider that does not advertise `S256` — published without it, or not published at all (RFC 8414 §2) — raised by `complete`, and by `begin` when it was given `opts.client-auth` |
| `CXER5308` | `E_OIDC_CLAIM_INVALID` | `sub` / `aud` / `azp` / `at_hash` / `auth_time` / `acr` check failed; §12.2 continuity failed; a userinfo `sub` ≠ the ID token's |
| `CXER5309` | `E_OIDC_LOGOUT_TOKEN_INVALID` | `logout_token` missing the logout event, missing `sub`/`sid`, carrying a `nonce`, typed anything but `logout+jwt`, or with an `aud` that does not contain this client id |
| `CXER5310` | `E_OIDC_ARG_INVALID` | `claim` on a non-`[tokens]` value; a verb handed the wrong element shape; an `[auth-request]` with no `code-verifier`; an extra naming a parameter the flow owns; an `opts.alg` that is empty or names an algorithm outside `crypto:jwt-verify`'s roster |

## §8. Conformance fixtures

Under `conformance/stdlib/oidc.cxd`. The corpus is **offline by construction and keeps no external dependency**. That is not a shortcut: §4 makes every validation verb pure and clock-free, so an entire login replays here exactly.

- `pkce-challenge` reproduces the RFC 7636 Appendix B vector; a verifier outside 43–128 characters raises `CXER5310`.
- `authorize-url` is pinned byte-for-byte — it carries `response_type=code` and `code_challenge_method=S256` and percent-encodes the redirect URI — which is only possible because §4 fixes the parameter order. A hand-made `[auth-request]` missing its nonce raises `CXER5310` rather than quietly producing a URL without one.
- `config` refuses a missing `client-id`, refuses a plain-`http` endpoint, accepts one only under an explicit `allow-insecure` **and** a loopback host, and still refuses `allow-insecure` for a non-loopback host — so the test convenience is proven not to widen into a downgrade.
- `logout-url` is pinned byte-for-byte.
- **One case per ID-token check**, because §5's claim is that the codes are *distinguishable*, and asserting that needs a case per code rather than a case per verb: wrong nonce → `CXER5305`, wrong issuer → `CXER5301`, wrong audience → `CXER5308`, plural `aud` without `azp` → `CXER5308`. An **expired** token propagates `crypto:jwt-verify`'s own `CXER3711` unchanged, which pins the delegation: this module does not restate crypto's answers.
- `complete` refuses a forged `state` with `CXER5305` **under no `net` grant at all** — which is how the corpus proves the ordering of §3.2, since an implementation that exchanged first would have died on the capability instead. It also surfaces an IdP `error` parameter as `CXER5303`, refuses a callback with no `code` as `CXER5304`, and refuses an unknown client-authentication method as `CXER5307`.
- `verify-logout-token` accepts a valid back-channel token, and refuses one carrying a `nonce` or lacking the logout event with `CXER5309`.
- The effectful verbs are represented by their **capability-denial** path — `begin` without `random` and `discover` / `refresh` / `client-credentials` / `userinfo` without `net` each raise `CXER0271`. That is the part of them this corpus can honestly pin.
- **Caller extras** (§4): a byte-pinned URL carrying `domain_hint`, the re-derivation equality (`begin`'s recorded `[extras …]` gives `authorize-url $config $request` the same bytes), and an extra naming `state` refused as `CXER5310`. `audience` is pinned in the same byte-exact URL, in its fixed position.
- **`client_secret_jwt`** (§3.4) is proven a recognized method — it reaches the assertion's entropy guard rather than `CXER5307` — and, in the same corpus, an **`HS256` ID token is still refused** with crypto's own `CXER3713`. The two cases exist as a pair: the second is what keeps the first from reading wider than it is.
- **Trailing-slash issuer tolerance** (§3.1) is graded both ways round, so the leniency is a decision rather than an accident of two `trim` calls — the positive arm carries the slash, and the negative one is a **prefix**: a token from `https://idp.example` against a provider configured for `https://idp.example/tenant1`, which is the multi-tenant shape where a prefix match would be a cross-tenant login.
- **`sub` required** and **`at_hash` required when `aud` is multi-valued** (§5) each have their refusal, and `at_hash` also has its positive arm — a plural `aud`, a correct `azp` and a correct `at_hash` — because a rule that only ever refused would be indistinguishable from a refusal of every multi-audience token.
- **`opts.alg`** (§5) has three: a token whose `alg` is outside the narrowed set refused with crypto's own `CXER3713`, the same token accepted when the set contains it, and an `opts.alg` naming `HS256` refused as `CXER5310` — the case that proves the knob only narrows.
- **The back-channel logout token** (§3.3) is graded on its `aud` — a token minted for another relying party at the same issuer — and on its `typ`: the positive arm is typed `logout+jwt`, and a token typed `JWT`, which is what an ID token carries, is refused.
- **The public-client PKCE guard** (§3.4) has both the `begin` arms — refused against a provider that advertises nothing, and reaching the entropy denial against one that advertises `S256`, which is how a capability refusal proves the guard was passed — and `complete`'s two providers: one publishing methods without `S256`, one publishing none at all.
- **`error_uri`** (§3.2) is pinned on the callback-error arm, which is reachable offline because it is step 1 — the refusal must carry the URI *verbatim*, since a re-worded one is worthless to the administrator who has to open it. **`:secret-jwt` with an `alg` other than `HS256`** is `CXER5307` (§3.4), the case that keeps the recognition of the method from reading as recognition of the whole HS family. And **`acr`** has both arms: §5's refusal of a context outside the requested set, and the positive one where a requested context is accepted and `amr` reaches the claim-set untouched — a membership test that only ever refused would be indistinguishable from one that refuses everything.

- **The device grant** (§3.2, RFC 8628) is graded on the four things it can decide **without a provider**: a config whose provider publishes no `device_authorization_endpoint` refused as `CXER5302` *before* any dial; the two dialing verbs' `CXER0271`; a `[device-authorization …]` carrying no `device-code` and an argument of the wrong element shape, both `CXER5310`; and a poll past the authorization's own `expires-at` refused as `CXER5306` locally, which is the rule that keeps a CLI from asking a provider the same dead question every five seconds. `[device-pending]` — the value that must never be a refusal — needs a provider that answers and is graded by the interop step's `device` row.
- **The jwt-bearer grant** (§3.2) is graded on what it decides before the dial: a usable key reaches the `net` refusal (`CXER0271`) and nothing earlier, a `[client-auth …]` handed where the key goes is `CXER5310`, its option keys are closed (`scopes:` refused), a well-formed `[service-account-key]` file is parsed and signed offline and reaches `CXER0271`, and a file that is not JSON or carries no `private_key` is `CXER5310`. The assertion's bytes and the exchange are graded by cx-platform-connector's loopback lane, whose mock token endpoint verifies the assertion under the account's public key.
- **Key rotation** (§5.1) is graded on the **boundary**: `validate-id-token`, which is pure, answers crypto's own `CXER3714` for an unknown `kid` and re-fetches nothing. The impure verbs' single bounded re-fetch needs a provider that serves two successive key sets, so it is the interop step's, for the same reason `discover`'s live behaviour is.

**What is verified at landing rather than gated**: the live behaviour of `discover`, `complete`, `refresh`, `device-begin` and `device-poll` against a real listener, and §5.1's one-time JWKS re-fetch. Pinning those in the corpus would mean serving an IdP stub inside a fixture, which under `-gc e` means a blocking accept in a second thread — the exact shape of the STW hazard tracked on #973. The same posture `zip` takes with system `unzip`, and for the same reason: a corpus that cannot run offline is not a corpus.

## §9. Capabilities

Under deny-by-default capabilities ([`security.md`](../core/security.md) §2), the effect point raises `cx-err:CXER0271` naming the missing capability:

- **`net`** — `discover`, `complete`, `refresh`, `client-credentials`, `jwt-bearer`, `device-begin`, `device-poll`, `userinfo`. Note that a bare `--allow-net` does **not** reach loopback or a private range: those need a scoped literal-IP or `localhost` grant ([`net.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/net.md) §4.5), so a deployment pointing this at an *internal* IdP must scope the grant to it. The capability is checked at the effect point and **before** pack availability: a build without the http-client pack (§4 embed profile) still answers `CXER0271` first, so the answer to "may I reach the network" never varies with which packs a build happened to include. `complete`'s effect point is the token POST, which is why a forged `state` is refused *before* any capability is consulted at all. The capability is checked at the effect point and **before** pack availability: a build without the http-client pack (the §4 embed profile) still answers `CXER0271` first, so "may I reach the network" never depends on which packs a build happened to include. `complete`'s effect point is the token POST — which is why a forged `state` is refused *before* any capability is consulted at all.
- **`net` through a proxy** — when the transport names a `proxy`, **both the proxy host and the logical target must be within the `net` grant**, and the proxy is checked first, so the `CXER0271` names the host the operator actually has to add. A proxy that could launder the reach would make `--allow-net=idp.example` mean nothing.
- **`env`** — never required, and only ever a convenience layer: `SSL_CERT_FILE` / `SSL_CERT_DIR` for the trust store ([`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §4.7) and `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` for the proxy are read **only** under `--allow-env`. Without the grant they are not read at all and the explicit `transport` map is the whole configuration.
- **`random`** — `begin`, which is the module's only source of randomness; and `complete` / `refresh` / `client-credentials` / `device-begin` / `device-poll` **only** when the client authenticates with `private_key_jwt` or `client_secret_jwt`, each of which needs a fresh `jti` per assertion. The guard sits on that branch, before the assertion is minted, rather than being charged to every caller.

Every verb in §3.3 requires no capability at all.

## §10. Cross-references

- [`spec/03-approved/stdlib/crypto.md`](crypto.md) — `jwt-verify` / `jwt-sign` / `jwks-parse`, and the `[claims]` value this module returns.
- [`cx-platform-net:spec/03-approved/platform/http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) — the client transport discovery and token exchange ride.
- [`cx-platform-identity:spec/03-approved/platform/session.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/session.md) — the claim-set consumer; where a caller persists the `[auth-request]` and the tokens.
- [`spec/03-approved/stdlib/authz.md`](authz.md) — mapping verified claims to authority.
- OpenID Connect Core 1.0 — §3.1.3.7 (ID-token validation), §5.3 (UserInfo), §12.2 (a refreshed ID token) — OpenID Connect Discovery 1.0, RFC 7636 (PKCE), RFC 7523 (JWT client authentication, §2.2 `client_secret_jwt`), RFC 9207 (issuer identification — **read and enforced** by `complete`, §3.2).
