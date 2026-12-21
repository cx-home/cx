# Enterprise SSO — login, provisioning, and the deployment that serves them

Four runnable scenarios: three that replay the ACCEPTING half of a login
offline, one that **binds a port and serves**, plus the mock identity
provider the offline three reach.

```sh
cd examples/platform/sso/oidc-auth-code-pkce && CX=cx sh run.sh
```

| Scenario | What it shows |
| -------- | ------------- |
| [`oidc-auth-code-pkce/`](oidc-auth-code-pkce/) | A full authorization-code + PKCE login, and the five wrong tokens the same relying party refuses |
| [`saml-assertion-session/`](saml-assertion-session/) | A signed SAML assertion becomes a tenant-scoped session, and the four tamperings the same service provider refuses |
| [`scim-provisioning/`](scim-provisioning/) | Create, patch, echo, deprovision, page — and the credential the echo must not carry |
| [`deployment/`](deployment/) | **The deployment.** One `[?http-service]` mounting every `cx-platform/sso` handler verb — the OIDC login and callback, the SAML ACS and metadata, the three logout channels, and the SCIM route set behind a constant-time bearer guard |
| [`mock-idp/`](mock-idp/idp.cx) | The identity provider: its OpenID Connect metadata, its JWKS, its signing key, the minting of an ID token — and, in [`mock-idp/saml/`](mock-idp/saml/), the signed SAML response it posts |

The first three bind nothing. The one grant they type is a READ of the mock
identity provider beside them: each imports it with `[?lib '../mock-idp/idp.cx']`
and reading a module off disk charges `read`, judged by the granted roots
(#1539, RULED: 1061-a (5)) — so their commands pass `--allow-read=..`, scoped to
this directory and nothing wider. Nothing reaches a socket, a clock or an
environment variable.
[`deployment/`](deployment/) is the exception, and it is the point of
[#1394](../../../spec/03-approved/platform/sso.md): until it landed, nothing
in this tree received an OIDC callback, a SAML POST or a SCIM request, and
the pending authorization request had nowhere to live. It needs `net`,
`clock`, `random` and `env`, and `make test-sso-interop-lane` drives it over
real sockets against `scripts/sso_interop/idp.cx` in a second process.

Read the two halves together: the offline three show that the
security-critical checks are pure and replayable, and the deployment shows
that the same checks are what a served request actually runs. The verbs are
the same verbs.

## The mock IdP is documents, not a listener — and that is deliberate

From a relying party's point of view an identity provider IS four
documents: the discovery metadata, the JWKS it publishes, the ID token it
mints, and the assertion it posts back. `mock-idp/idp.cx` is those documents
plus the minting, so a whole login replays exactly and replays offline.

That is not a shortcut around the hard part — it is the hard part. The
security-critical half of OpenID Connect is pure by construction:
`authorize-url`, `pkce-challenge` and `validate-id-token` take the provider
metadata, the request and `now` as ARGUMENTS and read no clock and no
socket. `spec/03-approved/stdlib/oidc.md` §2.3 calls this "the offline
seam" and draws it on purpose: *discovery and token exchange need the
network; validation does not.* So an IdP that answers as data reaches every
check that decides whether a login is accepted, and every one of those
checks here is the real implementation.

**What these scenarios therefore do NOT exercise** — and it is stated here
rather than left to be discovered:

- `discover`'s metadata GET and `complete`'s token POST, the two legs that
  genuinely dial. A relying party holding provider metadata from its own
  configuration skips `discover` entirely, which is why `[oidc-provider …]`
  is built directly here; but the HTTP ride itself is not run in-tree. The
  same spec section records why a served IdP stub is not put inside a
  gated lane: under this collector a blocking accept in a second thread is
  a known stop-the-world hazard.
Nothing in the SAML leg is held back for the same reason: `cx-stdlib/saml`
has no impure verb at all, so a signed assertion reaches a tenant-scoped
session with no network in the picture, and `saml-assertion-session/` runs
the whole exchange.

## Key material: the standards' own test vectors

The P-256 key in `mock-idp/idp.cx` is the **published example key of
RFC 7515 Appendix A.3**, and the PKCE code verifier is the **published
example of RFC 7636 Appendix B**. Neither is a secret and neither was
generated here. Two consequences worth having:

- This example carries no credential-shaped material of its own.
- The transcript is checkable by hand. `pkce-challenge` answers
  `E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM` — the value RFC 7636
  prints. A reader can verify that against the RFC without trusting this
  repository.

## The refusals are the example

A login that accepts the right token is not evidence of anything on its own;
the same code path accepting a tampered one would be the hole. So
`refusals.cx` mints five WRONG tokens from the same IdP and reads back the
code each is refused with — a nonce from another request, an issuer that
only looks right, an audience belonging to another client, an expiry already
past, and a signature by a key the provider does not publish. Five distinct
codes, and each refusal is a plain value with a `@code` a relying party can
log without a branch per outcome.

The last one is the one to look at twice: it is the substitution a JWKS
lookup exists to defeat, and it is refused even though every other field in
the token is perfect.

## SAML: one refusal band, four distinct causes — and one honest boundary

`saml-assertion-session/tampering.cx` does the same job for the other front
door: it takes the identity provider's own signed response and changes
exactly one thing per row.

Every refusal comes back as the session layer's single verification band,
`cx-err:CXER4801`, with the specific SAML fault intact one level down in
`[cause]`. That is deliberate and it is worth knowing before you write the
error handling: a client of the session surface catches ONE band across
every attach transport and never has to know which identity format was
behind the credential, while an operator still reads the real cause —
`CXER5402` a bad signature, `CXER5406` a condition (an expired window, a
foreign audience), `CXER5403` a subtree the signature does not cover.

**The fifth row is ACCEPTED, and that is the correct answer.** This identity
provider signs the ASSERTION, not the Response envelope — which is what most
of them do — so the Response's `Status` is bytes no signature covers, and
the spec says outright that an unsigned Response's `Status`, `Destination`
and `InResponseTo` are not read. Refusing on them would be theatre: it
rejects the attacker who flips one field and accepts the one who flips it
back. An identity provider that signs the RESPONSE is the other case, and
there the check is real — a non-Success status refuses `CXER5409` carrying
the provider's own code verbatim.

Read that row as a boundary rather than a gap: what a deployment may rely on
is exactly what the signature covers.

## Provisioning is the other half, and it is where accounts outlive people

Login says who someone is. Provisioning is how the directory's view of them
arrives before they ever log in and how it is kept current. Getting the
login right and the provisioning wrong is how a departed account stays live.

`scim-provisioning/` walks the four messages a deployment actually handles —
create, patch, echo, deprovision — plus the tenant's page. Two booleans in
the middle of its output carry the point:
`patched-map-holds-password` is **true** and
`response-echo-holds-password` is **false**. The patched resource holds the
credential because the patch set it; the response goes through
`[$scim:project … {}]` and does not. `examples/platform/scim/` has the
projection rules themselves.
