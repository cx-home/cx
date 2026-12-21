# The deployment — one service, twenty-one routes, no glue

```sh
cd examples/platform/sso/deployment && CX=cx sh run.sh
```

This is the half of enterprise SSO that **receives**. Until
[#1394](../../../../spec/03-approved/platform/sso.md) landed, nothing in this
tree did: `cx-stdlib/oidc` was a relying party with no callback,
`cx-stdlib/saml` a service provider with no Assertion Consumer Service,
`cx-stdlib/scim` provisioning semantics with no route, and `cx-platform/session`
held the result of a login that nothing started. Three correct deferrals and
one unowned remainder.

## What to read first

[`deployment.cx`](deployment.cx), and specifically the right-hand column of
its `[resource]` lines:

```cx
[resource [get '/auth/login']    [?rate-limit max=30 per=1m name='sso-login'    [$sso:login       $request $c]]]
[resource [get '/auth/callback'] [?rate-limit max=60 per=1m name='sso-callback' [$sso:callback    $request $c]]]
[resource [post '/saml/acs']     [?rate-limit max=60 per=1m name='sso-acs'      [$sso:acs         $request $c]]]
[resource [post '/auth/token']   [?rate-limit max=60 per=1m name='sso-token'    [$sso:token       $request $c]]]
[resource [get '/operator/sessions'] [?rate-limit max=30 per=1m name='sso-operator-list'
                                       [$sso:list-sessions $request $c]]]
```

(`$c` above stands in for the one configuration map every route is handed;
the file writes it out.) The `[?rate-limit]` on each mount is **not**
decoration: [`sso.md`](../../../../spec/03-approved/platform/sso.md) §3.7
makes the bounds normative, and `make test-sso-interop-lane` reads this file
and fails its `deploy-template-limits` row when a route is unmounted or
unbounded — a template without them is not the graded deployment.

There is no logic there at all. Every route is one call to a public stdlib
verb with the **same** configuration map, because every verb in
`cx-platform/sso` is a function from the `code.md` §10.3.3 `[request …]` to a
`[response …]`. That is the property RULED 1394-a was chosen for: the
graded deployment and a customer's deployment are the **same code**. Copy
this file, change the settings at the top, and you have a relying party, a
SAML service provider, and a SCIM endpoint set.

The guard on the SCIM routes is worth a second look:

```cx
[resource [post '/scim/Users'] [auth [$sso:bearer-ok $request [$cfg …]]] …]
```

`[auth EXPR]` (code.md §10.3.2) consumes a value: `null` admits, an `[err]`
becomes the §10.3.6 `401`. `bearer-ok` compares the presented bearer against
the configured one in **constant time**, built out of HMAC rather than a new
native — the tags are 32 bytes whatever the tokens' lengths, under a key
minted fresh per call, so the length of a matching prefix is not observable.
An unset `scim-token` is not open; it refuses everything.

## What `run.sh` measures, and what it deliberately does not

`run.sh` boots this program on `127.0.0.1:8795` and drives it with `curl`.
**No identity provider is running**, and that is the point of the run: a
relying party holding its provider's metadata from configuration needs one
only to *finish* a login, never to *serve*. So the transcript covers
everything that does not need the provider —

- `/health`, and `/saml/metadata`, the document an identity provider imports
  to learn about us;
- `/auth/login`, which generates `state`, `nonce` and the PKCE verifier
  together, parks them in the session store seam, and answers a `302` to the
  provider (`authorize-url` is pure, so this needs no provider at all);
- the **open redirect** in both spellings that matter — `https://evil.example`
  and the protocol-relative `//evil.example` a naive prefix test accepts;
- a callback carrying a `state` this deployment never minted;
- a `RelayState` open redirect at the ACS, refused before the document is
  looked at;
- the SCIM route set with no bearer, a wrong bearer and the right one,
  including a real provisioning `POST` and the read-back;
- the front-channel logout for an `(iss, sid)` bound to nothing, and the
  logout that clears the cookie even with no session to clear.

Only **status codes and stable prefixes** are printed. The session id, the
CSRF token, the `state` and the PKCE verifier are CSPRNG; a transcript
pinning them would pin randomness.

The two legs that genuinely dial — `complete`'s token exchange and RFC 7009
revocation — are graded by **`make test-sso-interop-lane`**, which boots this
same file against [`scripts/sso_interop/idp.cx`](../../../../scripts/sso_interop/idp.cx)
in a second process and drives it from a third
([`deploy_drive.cx`](../../../../scripts/sso_interop/deploy_drive.cx)) as an
ordinary HTTP client with no knowledge of CX. That lane measures the whole
dance: the `302` out, the provider's authorization response, the callback
redeeming the code over a real socket, the cookie, the session it resolves
to, the **replayed** callback refused because the take deleted the row, and
the logout.

## The one thing this cannot show, and why

The SAML ACS's **accept** path is not reachable over the wire in-tree.
`cx-stdlib/saml` is a verify core with no impure verb and **no signer**
(RULED: S-6), so nothing here can mint a freshly-dated, correctly-addressed
signed assertion; the in-tree provider serves a fixture whose conditions
window closed in September 2026. The accept path is therefore graded
**offline**, with that same real signed document and a supplied `now`, by
`conformance/platform/sso.cxd`'s `sso-016` — which runs the whole ACS, form
body and base64 and signature and conditions and audience and recipient
included, and ends with a `302` carrying the session cookie.

That split is stated here rather than left to be discovered: what the socket
rows measure is that the route exists, that a real
`application/x-www-form-urlencoded` POST reaches it, that the body is read
and the base64 decoded, and that a stale foreign assertion earns the refusal
the session layer gives it.

## Capabilities, exactly

`net` (the listener, the token exchange, the JWKS fetch), `clock` (every
check runs against `now`), `random` (`state`, `nonce`, the PKCE verifier, the
session id, the CSRF token) and `env` (the settings). **No `read` and no
`write`**, because the store is `mem://` — per-process, dropped on restart.
A deployment that must survive a restart sets `CX_SSO_STORE` to a `file://`
or `cx-store://` URL and grants exactly what *that* store needs;
[`session.md`](../../../../spec/03-approved/platform/session.md) §3.1 says
which, and the denial is store's own `CXER0271` at store's own effect point,
never remapped.

The store is **opened once, at boot, and the handle is what every route
gets** — look for `[= $store [$store:open …]]`. That is not a performance
choice: `[$store:open "mem://"]` answers a *new, private* store on every
call, so a configuration that named the URL would file a session's
`(iss, sid)` binding where the next request cannot see it, and provision a
SCIM resource nobody can read back. `session.md` §3.1's url-OR-handle
widening exists for exactly this.
