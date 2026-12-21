# `cx-stdlib/sasl` — the SASL mechanism registry and framing

```cx
[module-meta name=sasl ring=1 tier=A status=current
  [standard ref='RFC 4422' title='Simple Authentication and Security Layer (SASL)']
  [standard ref='RFC 4616' title='The PLAIN Simple Authentication and Security Layer (SASL) Mechanism']
  [standard ref='RFC 7628' title='A Set of Simple Authentication and Security Layer (SASL) Mechanisms for OAuth (OAUTHBEARER)']
  [standard ref='RFC 4648' title='The Base16, Base32, and Base64 Data Encodings (via cx-stdlib/bytes)']
  [standard ref='RFC 4954' title='SMTP Service Extension for Authentication (the SMTP profile — smtp.md §3.3)']
  [standard ref='RFC 4959' title='IMAP Extension for SASL Initial Client Response (the IMAP profile — imap.md §3.2)']
  [standard ref='RFC 7677' title='SCRAM-SHA-256 (reference only — see §1.1)']]
```

**Status:** Approved 2026-09-11 (G3 delegated to Fable by the owner
2026-09-09; the owner may send it back on #1354). `status=new` until the
implementation lands (RULED: 1085-a, 1085-b). Authored 2026-09-11 for Lane M
item M1 (#1085); recorded before any implementation.

**RULED: 1085-b** (`ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md`,
#1085) created this module by ruling **R-SMTP-1 (a)** — *"a shared
`cx-stdlib/sasl`: one mechanism registry, one gs2/base64 framing, one
`[sasl-auth]` credential value"* — and by deleting the per-module
`[smtp-auth]` / `[imap-auth]` elements the two transport drafts carried.
It amends no approved specification.

Siblings: [`smtp.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) §3.3 and [`imap.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) §3.2, the two
consumers that exist today. The three documents share a purity split, an
attack-corpus-first discipline, and #1417's two-process lane.

---

## §1. Scope

`cx-stdlib/sasl` is **a mechanism registry and a framing codec, and nothing
else**. It answers three questions and no others: *which mechanism should be
used, given what the server offered and what credential I hold*; *what octets
are the initial client response*; and *what octets answer this challenge*.
Every verb is **pure** (§4). There is no socket, no clock, no randomness, no
capability, and no state that outlives a call.

**It is not an OAuth flow.** The bearer token a `:oauthbearer` or `:xoauth2`
credential carries comes from [`cx-stdlib/oidc`](oidc.md)
— `oidc:client-credentials` for a machine sender, `oidc:refresh` for a
delegated mailbox, and the RFC 8628 device-code grant a browserless agent needs
scheduled on #1409. This module does not mint, refresh, cache, introspect or
validate a token; it puts the one it was handed into the mechanism's framing.
That boundary is `crypto.md` §3.10's, restated one layer out: *"this surface
does not run OAuth flows."*

It exists because the alternative is two of it. RFC 7628's `gs2-header` and its
`%x01` separators, and RFC 4616's NUL placement, are the kind of
one-line-wrong-forever detail that must have **exactly one implementation and
exactly one attack corpus** — the `saml`/`oidc`-share-`crypto` precedent. Two
consumers exist today (`smtp`, `imap`), a third authenticates both of them from
one credential (#1416), and #1417's provider rows drive the same encoding
against three vendors.

The **mechanisms in v1** are:

| Mechanism | Source | Class | Notes |
|---|---|---|---|
| `PLAIN` | RFC 4616 | secret | `authzid NUL authcid NUL passwd`, base64 |
| `LOGIN` | no RFC — a deployed vendor mechanism | secret | two base64 challenges (`Username:`, `Password:`); kept only because servers in #1417's matrix still offer it as the sole alternative to `PLAIN` |
| `OAUTHBEARER` | RFC 7628 | token | the standards-track OAuth mechanism; gs2 header + `%x01`-separated key/value pairs |
| `XOAUTH2` | no RFC — Google's, adopted by Microsoft | token | recorded as non-standard **in this table** so no reader mistakes it for one; it is in v1 because Gmail and Microsoft 365 are in #1417's matrix |

That two of the four have no RFC is a fact about deployed mail, not a
lowering of the bar; each is named as such here rather than blurred into the
standards list above.

### §1.1. What is out of v1, and why

Every deferral names the trigger that reopens it. A deferral with no trigger is
a gap pretending to be a decision.

- **`SCRAM-SHA-256` / `SCRAM-SHA-256-PLUS` (RFC 7677)** — the right answer for
  a password that must not cross as a password, and the one mechanism in this
  list worth adding later. It is out of v1 because no provider row in #1417's
  matrix requires it, and because it is the only mechanism here that needs
  `crypto` (PBKDF2/HMAC, and channel binding for `-PLUS`) — which would turn
  this module from a pure framing codec into a keyed one. **Revisit trigger:**
  the first provider row in #1417's matrix that requires SCRAM, or a
  self-hosted deployment whose server refuses `PLAIN` over TLS.
- **`GSSAPI` / `GS2-KRB5` and `NTLM`** — **refused**, not deferred (§5). A
  Kerberos or NTLM mechanism drags in a credential cache, a keytab, a realm
  configuration and a platform-specific security library, all to authenticate
  to a mail server that also accepts a bearer token. There is no consumer and
  no trigger: this is a decision.
- **`CRAM-MD5` / `DIGEST-MD5`** — **permanently refused** (§5), and deprecated
  by their own standards bodies: RFC 6331 moved DIGEST-MD5 to Historic, and
  CRAM-MD5's specification never left Historic status. **Revisit trigger:**
  none.
- **A SASL security layer** (the RFC 4422 §3.7 `wrap`/`unwrap` integrity or
  confidentiality layer negotiated by GSSAPI and DIGEST-MD5). TLS is the
  security layer on this platform, it is required by default in both
  transports, and a second one underneath it is surface with no consumer.
  **Revisit trigger:** none — permanent.
- **Channel binding** (`tls-unique`, `tls-exporter`; the `-PLUS` variants) —
  needs a TLS exporter `net.md` does not expose today. **Revisit trigger:**
  SCRAM-SHA-256-PLUS arriving under the trigger above, which is the only
  mechanism here that would use it.
- **The SASL *server* half** — a mechanism registry that *verifies* a
  credential rather than presenting one. `imap.md` §3.6's store contract
  already routes `[op kind=:authenticate [sasl-auth …]]` to #1413, which is
  where a verified identity comes from, and `smtp.md`'s server half does the
  same. What this module would add is the **parsing** side of the same
  framing. **Revisit trigger:** #1413 or #1417 finding that both server halves
  have written the same gs2/NUL parser twice — at which point the parsing
  direction lands here beside the emitting one, which is exactly why §3's
  verbs are named for the direction they take.
- **Base64** — not deferred, **already built**: `bytes:to-base64` /
  `bytes:from-base64` (`bytes.md` §3, RFC 4648 §4, padded). This module does
  not define an encoder of its own (§3.4).

## §2. The credential value

One value, for both transports and for anything later that speaks SASL
(XMPP, LDAP, AMQP). It is shaped to rhyme with
[`oidc.md`](oidc.md) §3.4's `[client-auth method=…]`:
a discriminating attribute naming the method, and only the members that method
actually needs.

```cx
[sasl-auth mechanism=:plain       authcid="…" authzid="…" secret="…"]
[sasl-auth mechanism=:login       authcid="…"             secret="…"]
[sasl-auth mechanism=:oauthbearer authcid="…" authzid="…" token="…" host="…" port=…]
[sasl-auth mechanism=:xoauth2     authcid="…"             token="…"]
[sasl-auth                        authcid="…"             secret="…"]
```

| Member | Required for | Meaning |
|---|---|---|
| `mechanism=` | never | `:plain` / `:login` / `:oauthbearer` / `:xoauth2`. **Present, it is a pin** (§3.3). **Absent**, the credential's *material* selects the class and §3.3's preference order picks within it |
| `authcid=` | every mechanism | the authentication identity — the account the credential proves. **Required and non-empty** (RFC 4616 §2: `authcid = 1*SAFE`); absent or empty is `CXER5900`. The `user=` of the deleted `[smtp-auth]`/`[imap-auth]`, renamed to RFC 4422's own term because `authzid` exists and "user" does not say which one it is |
| `authzid=` | never | the authorization identity, when it differs from `authcid` — the delegated-mailbox case (`admin` acting as `alice@example.com`). Absent is the common case and is **not** the same as empty: absent emits no `a=` in the gs2 header and an empty first field in PLAIN |
| `secret=` | `:plain`, `:login` | the password. Never logged, never echoed in an `[err]` (§6) |
| `token=` | `:oauthbearer`, `:xoauth2` | the OAuth 2 access token, from `oidc` (§1) |
| `host=` / `port=` | `:oauthbearer` | the RFC 7628 `host` / `port` key-value pairs, which name the service the token is being presented to. The transport supplies them from the URL it dialed; a `:oauthbearer` credential without them is `CXER5900`, because a bearer token presented with no statement of *where* is a token an interposed server can replay elsewhere |

A `secret=` credential and a `token=` credential are **different classes** and
this module never converts between them (§3.3). A value carrying both, or
neither, is `CXER5900`.

Nothing in this module reads a file, an environment variable, or a clock; a
deployment builds this value from a document, a `store` record, or a literal.

## §3. Public function surface

```
[?def initial-response scope=public pure [returns bytes]   ($auth::element) ...]
[?def step             scope=public pure [returns element] ($auth::element $challenge::bytes) ...]
[?def mechanisms       scope=public pure [returns string]  ($advertised::[sequence string] $auth::element) ...]
```

Three verbs, and the surface is deliberately this small: a fourth verb would be
a place for a caller to forget a step, and there are only three questions
(§1).

### §3.1. `initial-response`

Returns the **base64 octets** a transport puts after `AUTH <MECH>`
(RFC 4954) or `AUTHENTICATE <MECH>` (RFC 4959's SASL-IR), for the mechanism the
credential names or `mechanisms` chose.

| Mechanism | Cleartext framing before base64 |
|---|---|
| `:plain` | `authzid NUL authcid NUL secret` — RFC 4616 §2. `authzid` absent → an empty first field, so the octets begin with a NUL |
| `:login` | **none.** LOGIN has no initial response; `initial-response` yields the absence channel and the exchange is driven entirely by `step` (§3.2) |
| `:oauthbearer` | `"n,"` + (`"a=" authzid`, or empty) + `","` + `%x01` + `host=<host>` `%x01` + `port=<port>` `%x01` + `auth=Bearer <token>` `%x01` `%x01` — RFC 7628 §3.1's gs2 header and kvsep grammar. The `p=` channel-binding flag is never emitted (§1.1) |
| `:xoauth2` | `user=<authcid>` `%x01` `auth=Bearer <token>` `%x01` `%x01` |

Both token mechanisms have a **failure** path as well as this success framing,
and the two are the same shape: the server answers a failed exchange with a
challenge carrying a JSON error object, and §3.2 surfaces it as `CXER5903`
together with the continuation that mechanism requires — a single `%x01` for
`:oauthbearer`, an **empty** response for `:xoauth2`. Neither is swallowed,
and neither is the other's.

It **refuses** (`CXER5900`) before it encodes anything: a `NUL` anywhere in
`authcid`, `authzid` or `secret` (RFC 4616 §2 forbids it, and a NUL inside
`authcid` is the field-splitting attack — it makes one credential parse as a
different one on the far side); a `,` or a `%x01` in an `authzid` reaching a
gs2 header; a `CR` or `LF` anywhere in any member; a `:oauthbearer` credential
missing `host=`/`port=`; a value carrying both `secret=` and `token=`; a
`token` containing a character outside the RFC 6750 `b64token` grammar.

These refusals are the whole reason this verb is not four lines of string
concatenation in two transports.

### §3.2. `step`

Answers one server challenge. `$challenge` is the **decoded** octets of the
server's continuation (the transport strips `334 ` / `+ ` and hands the
base64-decoded bytes; a challenge that will not base64-decode is
`bytes`' own `CXER2302`, propagated unchanged). It returns

```cx
[sasl-step response=<bytes> done=false]
[sasl-step done=true]
```

— `response=` being the base64 octets to write back, and `done=true` meaning
the mechanism has nothing further to say and the transport should read the
outcome line.

| Mechanism | Sequence |
|---|---|
| `:plain` | the initial response completes the exchange; a challenge at all yields `done=true` with no response (the server is signalling failure and the outcome line carries it) |
| `:login` | challenge 1 (conventionally base64 `Username:`) → `response=` base64 `authcid`; challenge 2 (`Password:`) → `response=` base64 `secret`; a third challenge is `CXER5902` |
| `:oauthbearer` | a challenge after a successful initial response is the RFC 7628 §3.2.2 **error JSON**, and it is surfaced — see below |
| `:xoauth2` | **the same failure shape as `:oauthbearer`**: a challenge after a successful initial response is the vendor status JSON, and it is surfaced as `CXER5903` — with an *empty* continuation rather than a `%x01` one — see below |

**The OAUTHBEARER error JSON is surfaced, not swallowed.** RFC 7628 §3.2.2 has
the server answer a failed bearer exchange with a JSON object
(`{"status":"invalid_token","scope":"…","openid-configuration":"…"}`) and
*requires the client to send a single `%x01`* so the server can fail the
exchange cleanly rather than the client dropping the connection. `step` does
both jobs at once: it raises **`CXER5903`**, and the `[err]` carries

```cx
[err code=CXER5903 [server-error status="invalid_token" scope="…" openid-configuration="…"]
                   [continuation <the single %x01 octet, base64>]]
```

so the transport writes `[continuation]`, reads the server's final refusal, and
surfaces its own auth-failed code (`smtp`'s `CXER5708`, `imap`'s `CXER5808`)
with this `[err]` as `[cause]`. That is the difference between "token expired,
refresh and retry" and "wrong scope, re-consent" reaching the caller as
different facts — which is the only reason a caller can act on either.

**XOAUTH2's failure path is the same shape, and is surfaced the same way.**
Google's mechanism has no RFC (§1), but its failure is not therefore
undocumented or unshaped: a failed `XOAUTH2` exchange is answered with a
base64 challenge carrying a JSON status object —

```
{"status":"400","schemes":"Bearer","scope":"https://mail.google.com/"}
```

— and the server expects the client's continuation to be an **empty line**
(a bare `CRLF`, zero octets of response) before it writes the outcome line.
Swallowing that challenge would throw away the one field that says whether the
token expired or the scope was wrong — the same loss §3.2 refuses for
OAUTHBEARER — so `step` treats it identically: it raises **`CXER5903`** and
the `[err]` carries

```cx
[err code=CXER5903 [server-error status="400" schemes="Bearer" scope="https://mail.google.com/"]
                   [continuation <zero octets — the empty response>]]
```

The `[continuation]` is present and **empty**, which is the XOAUTH2
counterpart of OAUTHBEARER's single `%x01`: the transport writes it (an
`AUTH`/`AUTHENTICATE` continuation line with no base64 at all), reads the
server's final refusal, and surfaces `smtp`'s `CXER5708` / `imap`'s `CXER5808`
with this `[err]` as `[cause]`. An empty `[continuation]` is therefore **not**
the absence of one, and §7.1 pins the distinction as two byte strings.

`schemes=` is XOAUTH2's own field and is carried verbatim beside `status=` and
`scope=`; a field this module has never heard of is carried too, not dropped.
A `:xoauth2` challenge that is **not** JSON — the non-JSON failure line some
servers still send — is `CXER5902`, not `CXER5903`, because a challenge we
cannot read is not a peer error report.

A challenge that is not valid UTF-8, not JSON, JSON that is not an object, or
a `:login` challenge arriving out of sequence is `CXER5902`.

### §3.3. `mechanisms` — preference, and the downgrade refusal

Takes the mechanism names the server advertised — `smtp`'s
`[ext name="AUTH" [mech …]]` children, `imap`'s `AUTH=…` capabilities — and the
credential, and returns **the one mechanism name to use**. It is the only place
in the platform where that choice is made.

**Preference is strongest-first within the credential's class, never across
it:**

```
token  class:  OAUTHBEARER  >  XOAUTH2
secret class:  PLAIN        >  LOGIN
```

`OAUTHBEARER` outranks `XOAUTH2` because it is the standards-track mechanism
and carries `host`/`port`; `PLAIN` outranks `LOGIN` because it is specified,
carries an `authzid`, and completes in one round trip.

**The classes do not mix, and that is the downgrade refusal.** A credential
holding a bearer token is **never** presented as a password, and a credential
holding a password is never dressed as a bearer token. Concretely, each of
these is `CXER5901` and **never a silent fall-back**:

- a `token=` credential against a server advertising only `PLAIN` / `LOGIN` —
  a client that silently fell back here has just sent *nothing usable*, or
  worse, sent a token into a password field where it lands in a log;
- a `secret=` credential against a server advertising only `OAUTHBEARER` /
  `XOAUTH2`;
- a **pinned** `mechanism=` the server did not advertise — including the
  strictly-weaker-sibling case: `mechanism=:oauthbearer` against a server
  offering only `XOAUTH2`, and `mechanism=:plain` against a server offering
  only `LOGIN`. A pin is a caller's instruction, not a hint;
- an empty advertised set, or one containing only mechanisms §5 refuses.

The refusal names both sides — what was offered and what the credential
supports — because "no acceptable mechanism" with neither list in it is an
error report an operator cannot act on.

`mechanisms` reads no policy and holds no configuration: a deployment that
wants a different order pins with `mechanism=`.

### §3.4. Base64 is `bytes`', and is not redefined here

`bytes:to-base64` / `bytes:from-base64` (`bytes.md` §3 — RFC 4648 §4, standard
alphabet, padded) are the encoder and decoder every verb above uses, and
**this module defines no `encode-b64` / `decode-b64` of its own**. A second
base64 in the tree is the duplication this module was created to prevent; it
would be an odd thing to create on the way in. A malformed base64 challenge is
therefore `bytes`' `CXER2302`, propagated unchanged (§6).

### §3.5. Verbs that are deliberately absent

- **No `authenticate`.** A verb that drives a whole exchange needs a socket,
  and this module has none (§4). The transports own the dialogue; this module
  owns the octets.
- **No `verify` / `check-credential`.** The SASL *server* half is §1.1's
  deferral, and a half-built one would read as a whole one.
- **No `parse-*`.** Same deferral. Every verb here emits; none parses a peer's
  initial response.
- **No `encode-b64` / `decode-b64`.** §3.4.

## §4. Determinism and purity

**Every verb in §3 is `pure`.** No I/O, no clock, no randomness, no capability,
no module-level state, no cache. Identical inputs give byte-identical outputs,
which is what lets §7's corpus be the whole of this module's grading and lets
an entire hostile exchange replay offline.

This is stronger than the purity split `smtp` and `imap` draw, because there is
no impure half at all to split from: this module has **no effect point**, the
`saml` v1 posture (RULED: S-6). A verb that needed one would be a verb that
belonged in a transport.

`initial-response` emits the RFC 7628 key-value pairs in a fixed order
(`host`, `port`, `auth`), so an equal credential yields byte-identical octets
and §7 can pin them — the `oidc:authorize-url` and `smtp:format-command`
discipline.

## §5. Permanently refused

Decisions, not gaps. Each is refused with a code, never silently unimplemented,
and the refusal message names the mechanism and the reason.

- **`CRAM-MD5`** — `CXER5901`. It requires the **server** to hold a
  password-equivalent secret in a reversible form, which is the opposite of
  everything `crypto:password-hash` exists for: a server database breach hands
  the attacker every password directly. Its own specification never advanced
  past Historic.
- **`DIGEST-MD5`** — `CXER5901`. Moved to **Historic** by RFC 6331, which
  names its own reasons: an unimplementable-in-agreement specification, a
  broken hash, and a security layer nobody uses correctly. Refusing a
  mechanism its own standards body withdrew is not a gap.
- **`GSSAPI` / `GS2-KRB5` / `NTLM`** — `CXER5901`. §1.1's reasoning: a
  platform-specific credential cache and realm configuration to reach a server
  that also takes a bearer token. Unmaintainable surface with no consumer.
- **Any mechanism over an unprotected connection** — this module cannot see a
  connection, so the refusal is the *transports'* and is stated in both
  (`smtp.md` §1.2 `CXER5706`, `imap.md` §1.2 `CXER5806`), under **every** TLS
  setting. It is restated here only so that no reader concludes the registry
  is the place to relax it: there is no `allow-cleartext` member on
  `[sasl-auth]`, and adding one would be a change to both transports, not to
  this file.
- **Silent mechanism downgrade** — §3.3. Not a mechanism, but refused with the
  same finality and the same code.

## §6. Error codes

**Proposed band: `CXER5900–CXER5999`** for `cx-stdlib/sasl` (`E_SASL_*`).

**Band scan, 2026-09-11** (`governance.md` §9.6 is the registry; the
registration lands *with* the implementation, per the `oidc:client-credentials`
precedent — a row ahead of the code reds `check-effect-alignment`). The
registry's highest allocation is `CXER5600–5699` (`cx-stdlib/scim`, #1092);
`smtp.md` §8 proposes `5700–5799` and `imap.md` §8 proposes `5800–5899`, so
this module proposes the next block. `grep -rn 'CXER59[0-9][0-9]'` over the
whole tree returns **nothing** outside the ledger record that named the band —
no spec, no `.v`, no `.cx`, no `.cxd`, no header. The band is free and is
proposed, not registered.

Blame is three-handed, the #1100 rule as `scim`, `saml`, `smtp` and `imap`
draw it: the peer sent something broken, the peer asked for something we
decline on policy, or the CX caller misused a verb.

| Code | Name | Whose fault |
|---|---|---|
| `5900` | `E_SASL_CREDENTIAL_INVALID` | the CX caller — a `[sasl-auth]` this module cannot use: a `NUL`, `CR` or `LF` in `authcid` / `authzid` / `secret`; a `,` or `%x01` in an `authzid`; both `secret=` and `token=`, or neither; `:oauthbearer` without `host=`/`port=`; a `token` outside the RFC 6750 `b64token` grammar; a `mechanism=` that is not one of the four. **The `[err]` never echoes `secret` or `token`** — it names the member, not the value |
| `5901` | `E_SASL_MECHANISM_UNAVAILABLE` | declined — no acceptable mechanism (§3.3): a class mismatch between the credential and the advertised set, a pinned mechanism the server did not advertise, an empty advertised set, or a §5-refused mechanism named or offered alone. Carries **both** lists — what was offered and what the credential supports — and, on the downgrade case, says which it refused to fall back to |
| `5902` | `E_SASL_CHALLENGE_INVALID` | peer — a challenge this mechanism cannot be in a position to receive, or cannot read: a third `:login` challenge, a challenge that is not valid UTF-8, an OAUTHBEARER **or XOAUTH2** challenge that is not a JSON object, a continuation for a mechanism that expects none |
| `5903` | `E_SASL_SERVER_ERROR` | peer — a token mechanism's own error JSON, surfaced verbatim as a `[server-error …]` child together with the `[continuation]` that mechanism requires the client to send next (§3.2): RFC 7628 §3.2.2's `[server-error status= scope= openid-configuration=]` with a single-`%x01` continuation for `:oauthbearer`, and XOAUTH2's `[server-error status= schemes= scope=]` with an **empty** continuation for `:xoauth2`. The counterpart of `oidc`'s `5303` and `saml`'s `5409`: the peer's own refusal, carried rather than re-worded |

`5904–5999` reserved.

Reused, never re-coded: a malformed base64 challenge is `bytes`' `CXER2302`
(`E_BYTES_INVALID_BASE64`), propagated unchanged — this module adds no second
answer for it. There is no capability code here at all, because there is no
effect point (§4, §8).

**What the transports do with these.** `smtp` and `imap` keep their own
`AUTH_UNAVAILABLE` / `AUTH_FAILED` codes, which are statements about *their*
dialogue, and carry this module's `[err]` as `[cause]` rather than restating
it: a `CXER5901` from `mechanisms` rides `smtp`'s `CXER5709` / `imap`'s
`CXER5809`, and a `CXER5903` from `step` rides `smtp`'s `CXER5708` /
`imap`'s `CXER5808`. No code moved out of either band and neither §8 table
changed; one was added to this one.

## §7. Conformance fixtures

`conformance/stdlib/sasl.cxd`, and — this is the sequencing that matters —
**the attack corpus is written BEFORE the encoder**, the `zip`
hostile-container and `saml` XSW precedent (RULED: S-2), restated in 1085-a's
bar and inherited by both transports. These cases exist and fail before any
`initial-response` code lands.

Because §4 leaves this module with no effect point, the corpus is not merely
*able* to run offline — it is the **entire** grading surface for `sasl`. There
is no "verified at landing" half here the way `smtp.md` §9.3 and `imap.md` §9.3
have one; what #1417's lane adds is the *transports* using these octets on a
real socket, not a second grading of the octets themselves.

### §7.1. The attack corpus (written first)

Every case is `[$sasl:initial-response $auth]`, `[$sasl:step $auth $bytes]` or
`[$sasl:mechanisms $advertised $auth]` — **offline, no listener, no port, no
capability**, which is why it can be written first at all.

| Class | Cases |
|---|---|
| **Malformed gs2 header** | an `authzid` containing `,` → `CXER5900`; one containing `%x01` → `CXER5900`; one containing `=` (which RFC 5801 §4 requires to be escaped as `=3D`, and which this module refuses rather than escapes); an absent `authzid` emitting `n,,` with **no** `a=` and an *empty* one emitting `n,a=,` — pinned as two distinct byte strings, because conflating them is the bug; a `:oauthbearer` credential with `host=`/`port=` absent → `CXER5900`; the `p=` channel-binding flag never appearing in any emitted header (an emission-side assertion over the whole corpus) |
| **NUL placement in PLAIN** | a `NUL` **inside `authcid`** → `CXER5900` (the field-splitting case: `a\0b` must not parse as two fields on the far side); a `NUL` inside `secret` → `CXER5900`; a `NUL` inside `authzid` → `CXER5900`; an **absent** `authzid` producing octets that begin with exactly one `NUL`, and an **empty** one producing the same — pinned so the two agree here, where RFC 4616 says they must; a `secret` that is empty (legal, and pinned); exactly two NULs in the emitted cleartext and never three |
| **Base64 padding variants** | a challenge with the padding stripped, and one with doubled padding — both DECODE, because `bytes.md` §3.4 has both decoders auto-detect padded or unpadded input, and this module amends no approved spec: the cases pin the decode succeeding and `step`'s answer over the decoded octets; a challenge with an embedded `CRLF`, with a `-`/`_` URL-alphabet character (this surface is RFC 4648 §4, not §5), and with a non-alphabet byte — each `CXER2302` from `bytes` ("malformed input raises `CXER2302`", `bytes.md` §3.4), propagated **unchanged** and never re-coded as a `sasl` code; and the emitted side padded exactly per §4 over every credential in the corpus |
| **Mechanism downgrade** | `("PLAIN" "LOGIN")` with a `token=` credential → `CXER5901`; `("OAUTHBEARER")` with a `secret=` credential → `CXER5901`; `("XOAUTH2")` with `mechanism=:oauthbearer` pinned → `CXER5901`; `("LOGIN")` with `mechanism=:plain` pinned → `CXER5901`; `("CRAM-MD5")` alone → `CXER5901`; `()` → `CXER5901`; and the positive controls — `("PLAIN" "LOGIN")` + a `secret=` credential → `"PLAIN"`, `("XOAUTH2" "OAUTHBEARER" "PLAIN")` + a `token=` credential → `"OAUTHBEARER"` — because a refusal corpus with no accept case proves only that the verb refuses |
| **OAUTHBEARER / XOAUTH2 server error** | the RFC 7628 §3.2.2 error JSON → `CXER5903` with `status`, `scope` and `openid-configuration` surfaced **and** a `[continuation]` carrying the single `%x01`; the XOAUTH2 status JSON (`{"status":"400","schemes":"Bearer","scope":"https://mail.google.com/"}`) → `CXER5903` with `status`, `schemes` and `scope` surfaced **and** a `[continuation]` of **zero octets**, pinned as a byte string distinct from OAUTHBEARER's one-octet one and from an *absent* continuation; an error JSON that is not an object → `CXER5902`, for **both** mechanisms; one that is not UTF-8 → `CXER5902`, for both; a non-JSON `:xoauth2` challenge → `CXER5902`, never `CXER5903`; a `status` this module has never heard of, and a field it has never heard of, carried verbatim rather than normalized or dropped |
| **Sequence** | a third `:login` challenge → `CXER5902`; a challenge to `:plain` → `done=true` with no response; a challenge to `:xoauth2` → `CXER5903`, **not** `done=true` (the row that changed when XOAUTH2's failure path was given OAUTHBEARER's shape); `initial-response` on `:login` → the absence channel, not an empty `bytes` |
| **Secret hygiene** | every `[err]` this module raises, over the whole corpus, rendered and asserted to contain **neither** the `secret` **nor** the `token` value — a single fold over the corpus, which is the only way that claim in §6 is measured rather than asserted |

### §7.2. The published vectors

- **RFC 4616 §4** — the specification's own PLAIN examples (`tim`, and
  `Ursel`/`Kurt` with an `authzid`), byte-exact in both directions: the
  cleartext framing and its base64.
- **RFC 7628 §4.1** — the successful OAUTHBEARER exchange, including the gs2
  header with its `a=` `authzid` (the delegated-mailbox case #1416 needs, and
  the one place an implementation most often emits `n,,` by mistake), the
  `host`/`port`/`auth` ordering §4 fixes, and the trailing `%x01%x01`.
  (RFC 7628 §4.2 is the OAuth 1.0a example and is not a vector here.)
- **RFC 7628 §4.3** — the **failed** exchange: the error JSON, the client's
  single-`%x01` continuation, and the server's final refusal. This is the
  vector that pins §3.2's whole `CXER5903` shape against the standard rather
  than against our reading of it.

### §7.3. The ordinary lanes

- **Byte-pinned emission** — `initial-response` over one credential per
  mechanism, pinned exactly, which §4's fixed ordering makes possible.
- **One case per §6 code**, because §6's claim is that the four codes are
  *distinguishable*, and asserting that needs a case per code.
- **Every verb under an empty capability set** — which is how §4's purity
  claim is proven rather than asserted. There is no capability-denial case to
  write, because there is no effect point to deny (§8).
- **Cross-transport agreement** — the octets `smtp.md` §3.3 sends for a
  credential and the octets `imap.md` §3.2 sends for the *same* credential are
  the same octets. One case, and it is the whole justification for this module
  existing: if the two ever diverged, this fixture is where it would show.

## §8. Capabilities

**None.** Every verb in §3 is pure (§4), so no verb has an effect point, and
`cx-err:CXER0271` is therefore not reachable from this module at all — the
`saml` v1 posture (RULED: S-6), which is available here for the same reason: a
codec that touches nothing needs nothing.

This is a property §7.1's corpus depends on and §7.3 measures: the whole corpus
runs under an empty capability set.

The transports' `net` grants are theirs (`smtp.md` §10, `imap.md` §10) and this
module neither widens nor narrows them.

## §9. Cross-references

- [`smtp.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) §3.3 — the first consumer: `AUTH` mechanism selection
  and the RFC 4954 profile (`AUTH <MECH> <initial-response>`, `334` challenge
  lines). `smtp.md` §8's `CXER5708` / `CXER5709` carry this module's `[err]`
  as `[cause]` (§6).
- [`imap.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) §3.2 — the second consumer: `AUTHENTICATE` mechanism
  selection and the RFC 4959 SASL-IR profile (`+ ` challenge lines).
  `imap.md` §8's `CXER5808` / `CXER5809` carry this module's `[err]` as
  `[cause]` (§6). Its §3.6 store contract routes
  `[op kind=:authenticate [sasl-auth …]]` — the server-side seam §1.1 defers.
- [`oidc.md`](oidc.md) — **where the token comes from**:
  `client-credentials` for a machine sender, `refresh` for a delegated
  mailbox, the RFC 8628 device-code grant scheduled on #1409 for a browserless
  agent. §3.4's `[client-auth method=…]` is the value shape §2 rhymes with.
  This module mints, refreshes and validates nothing (§1).
- [`bytes.md`](bytes.md) §3 — `to-base64` /
  `from-base64`, RFC 4648 §4. The encoder this module uses and does **not**
  redefine (§3.4); `CXER2302` propagates unchanged (§6).
- [`crypto.md`](crypto.md) — deliberately **not** a
  dependency in v1: no mechanism here is keyed. §1.1's SCRAM deferral is the
  one thing that would add it, and §3.10's "this surface does not run OAuth
  flows" is the boundary §1 restates.
- [`saml.md`](saml.md) — the attack-corpus-first and
  no-effect-point discipline §7 and §8 inherit (RULED: S-2, S-6).
- [`governance.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/03-approved/process/governance.md) §9.6 — where
  `CXER5900–5999` is registered, with the implementation.
- `ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md` — **RULED: 1085-b**,
  R-SMTP-1 (a), which created this module.
- `ledger/rulings_2026_09_11_email_world_class_agentic_1085.md` — RULED
  1085-a, the world-class bar this module is measured against.
- Issues: **#1085** (this module and the two transports it serves), #1413
  (the mailbox store), #1414 (the delivery queue and relay, and the
  `mail/received` intent), #1415 (DKIM/SPF/DMARC/ARC, the `net:resolve`
  record types, and the MTA-STS policy fetch), #1416 (the `mail` XAP feature
  — the agent surface), #1417 (the mail interop lane and the provider
  matrix). #1413 is the server-side verification seam §1.1 defers; **#1416**
  holds **the one credential both transports share**, under the PEP; #1417
  is where OAUTHBEARER and XOAUTH2 meet Gmail, Microsoft 365 and Fastmail.
