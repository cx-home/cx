# `cx-platform/smtp` — ESMTP submission client and receive server core

```cx
[module-meta name=smtp ring=2 tier=A status=current
  [standard ref='RFC 5321' title='Simple Mail Transfer Protocol']
  [standard ref='RFC 6409' title='Message Submission for Mail']
  [standard ref='RFC 8314' title='Cleartext Considered Obsolete — implicit TLS']
  [standard ref='RFC 3207' title='SMTP Service Extension for Secure SMTP over TLS (STARTTLS)']
  [standard ref='RFC 4954' title='SMTP Service Extension for Authentication']
  [standard ref='RFC 7628' title='A Set of SASL Mechanisms for OAuth (OAUTHBEARER)']
  [standard ref='RFC 2920' title='SMTP Service Extension for Command Pipelining']
  [standard ref='RFC 1870' title='SMTP Service Extension for Message Size Declaration']
  [standard ref='RFC 6152' title='SMTP Service Extension for 8-bit MIME Transport']
  [standard ref='RFC 6531' title='SMTP Extension for Internationalized Email (SMTPUTF8)']
  [standard ref='RFC 3461' title='SMTP Service Extension for Delivery Status Notifications']
  [standard ref='RFC 3463' title='Enhanced Mail System Status Codes']
  [standard ref='RFC 3030' title='SMTP Service Extensions for Transmission of Large and Binary MIME Messages (CHUNKING/BDAT)']
  [standard ref='RFC 8461' title='SMTP MTA Strict Transport Security (MTA-STS)']]
```

**Status:** Approved 2026-09-11 (G3 delegated to Fable by the owner
2026-09-09; the owner may send it back on #1354). `status=current` as of the
implementation landing (RULED: 1085-a, 1085-b). Authored 2026-09-11 for Lane M
item M1 (#1085); recorded before any implementation.

This document is the design the steward implements against. Its five open
choices — R-SMTP-1 … R-SMTP-5 — were **all decided by RULED: 1085-b**
(`ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md`); every one of them is
now normative text at the point it was asked, and §12 collects them. The one
approved sentence it touches is [`email.md`](../stdlib/email.md) §1's former
*"transport is out of scope — … future `[?smtp-client]`"*, which this module
is the realization of and which was amended in the graduation commit
(RULED: 1085-a); nothing else here amends an approved specification.

R-SMTP-1 (a) moved authentication out of this file: the credential value and
the mechanism framing are [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md)'s, and §3.3 keeps only the
SMTP-side preference and downgrade policy.

---

## §1. Scope

`cx-platform/smtp` is **both halves of ESMTP on one wire grammar**: the
submission client a CX program sends mail with (RFC 6409), and the receive
server core a CX program accepts mail with (RFC 5321 §4). It is a *transport*.
The message it carries is [`cx-stdlib/email`](../stdlib/email.md)'s
`[message]` element, unchanged and never re-shaped — this module introduces no
second message value, exactly as `oidc` introduces no second claim shape.

Owning both halves in one module is the point, not a convenience. A client and
a server written against two separate readings of RFC 5321 disagree at exactly
the places that matter — line-length limits, dot-stuffing, bare LF, the
enhanced-status grammar — and the disagreement is invisible until a third
party's mail is silently corrupted. Here there is **one command/response codec
and one strictness policy**, and #1417's two-process lane drives our client
against our server so the agreement is measured per commit, not assumed.

What it does:

- **Client submission** — implicit TLS (RFC 8314, port 465) or STARTTLS
  (RFC 3207, port 587), `EHLO` capability negotiation, `AUTH`
  PLAIN / LOGIN / OAUTHBEARER / XOAUTH2, `PIPELINING`, `SIZE`, `8BITMIME`,
  `SMTPUTF8`, `DSN`, and the enhanced status code of a refusal surfaced
  verbatim.
- **Server receive core** — the ESMTP state machine as a **pure** fold over
  octets, driven by a `serve`-style verb that hands a handler the parsed
  envelope and `[message]` and takes back accept / defer / reject.
- **Strictness as a value** — CRLF, dot-stuffing, line-length, message-size and
  connection bounds are a `[smtp-policy]` element with a named refusal code per
  bound, the reader-bounds discipline `saml` established.

### §1.1. What is out of v1, and why

Each deferral names the trigger that reopens it. A deferral with no trigger is
a gap pretending to be a decision.

- **Relay, the outbound queue, and MX selection** — #1414. This module submits
  to *one named host* and receives on *one named bind*; it never chooses a next
  hop, never retries a schedule, never spools. `net:resolve` cannot answer MX
  today (`net.md` §3.1 — addresses only), which is #1415's. **Revisit trigger:**
  none — this is a permanent seam, not a deferral. A relay built on this module
  is #1414's saga.
- **DKIM signing and SPF/DMARC/ARC evaluation** — #1415. The world-class bar
  says *DKIM-signed outbound by default*; that default is expressed where the
  message is composed for delivery (#1414's spool, #1416's `send` intent), and
  this module carries whatever headers it is handed. **Revisit trigger:** none
  — permanent seam. §6.4 pins the one thing this module must do to keep a
  signature valid: never rewrite a header or a body octet.
- **MTA-STS policy *fetch*** — #1415. This module consumes an **already-fetched**
  policy as `opts.tls-policy` (§6.3), because a fetch is HTTPS + DNS and this
  module is neither. **Revisit trigger:** none — permanent seam.
- **Client-side `CHUNKING` / `BDAT` (RFC 3030)** — the *server* accepts
  `BDAT`; the *client* never sends it (§4.4, RULED: 1085-b). **Revisit
  trigger:** the first message a deployment must send whose line length
  exceeds 998 octets, or a smarthost that refuses `DATA`.
- **`LMTP` (RFC 2033)** — a different protocol with a different per-recipient
  response model, wanted by a local delivery agent this platform does not have.
  **Revisit trigger:** #1414's delivery queue choosing an LMTP hand-off to the
  mailbox store instead of an in-process call.
- **`BURL` (RFC 4468), `FUTURERELEASE` / `DELIVERBY` / `MT-PRIORITY`, `ETRN`,
  `ATRN`** — no consumer. `schedule-send` (#1416) is a saga timer on our own
  spool, not a `FUTURERELEASE` request to someone else's server, and that is
  the better answer while we own the spool. **Revisit trigger:** a deployment
  submitting through a third-party smarthost that offers one of these and
  charges for the alternative.
- **`REQUIRETLS` (RFC 8689)** — the per-message TLS demand. **Revisit trigger:**
  the first deployment with a regulatory no-cleartext-ever requirement that
  MTA-STS does not already satisfy.
- **SMTP over QUIC, and SMTP proxy-protocol headers** — no consumer.
  **Revisit trigger:** a load-balanced server deployment losing the client IP
  (proxy protocol); an IETF standards-track SMTP/QUIC document (QUIC).
- **Spam / reputation / content classification** — deliberately not a built-in.
  1085-a §3: inbound classification is a `flow` binding on the `mail/received`
  intent, so it is an *agent*, replaceable, journaled and gated. **Revisit
  trigger:** none — this is the agent-readiness thesis, not a gap.
- **Sieve (RFC 5228) filtering** — rules are #1416's `rule-create` intent over
  the store, as CX values, not a second scripting language inside mail.
  **Revisit trigger:** a deployment importing an existing Sieve corpus.

### §1.2. Permanently refused

Decisions, not gaps. Each is refused with a code, never silently unimplemented.

- **`AUTH CRAM-MD5`, `DIGEST-MD5`, `NTLM`, `GSSAPI`** — `CXER5709`. CRAM-MD5
  requires the server to hold a password-equivalent secret in a reversible
  form, which is the opposite of everything `crypto:password-hash` exists for;
  the other three are unmaintainable surface with no consumer. PLAIN and LOGIN
  over TLS, and OAUTHBEARER/XOAUTH2, cover every provider in #1417's matrix.
  The refusal itself is the registry's — [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md) §5's
  `CXER5901`, carried here as `[cause]` (§8) — so it is decided once for both
  transports rather than twice.
- **`AUTH` over cleartext** — `CXER5706`. Both halves: the client will not send
  `AUTH` on an unprotected connection, and the server does not advertise it on
  one. `opts.allow-cleartext-auth` does **not** exist; the loud opt-out of §6.2
  turns off TLS *requirement*, and even then `AUTH` stays refused (§6.2's
  table).
- **`VRFY` and `EXPN`** — the server answers `252` and `502` respectively and
  never discloses. Address enumeration is the reconnaissance step of every
  mail attack, and a "configurable" `VRFY` is a switch someone eventually
  flips.
- **Bare `LF` as a line terminator** — `CXER5703`, in *both* directions
  (§5.3). This is the CRLF-smuggling class and it is refused rather than
  normalized, because normalizing is precisely how the sender and the receiver
  come to disagree about where a message ends.
- **Open relay** — the server core has no forwarding path at all. There is
  nothing to misconfigure: `serve` delivers to its handler and the handler is
  the only onward route.
- **TLS below 1.2, and `SSLv3`** — inherited from `net.md` §3.6's
  `min-version`, never re-decided here.

## §2. Conceptual model

### §2.1. One grammar, two drivers

ESMTP is a line-oriented request/response dialogue with one escape into a
byte-stuffed body. Everything that decides *meaning* — what a reply line means,
whether a command line is well-formed, where the body ends — is **pure**.
Everything that touches a socket is **impure** and does nothing but move octets
between the pure core and `net`.

```
                pure                              impure
  ┌───────────────────────────────┐   ┌──────────────────────────┐
  │ parse-reply · parse-ehlo      │   │ connect · send · submit  │ client
  │ format-command · dot-stuff    │◄──┤ quit                     │
  │ dot-unstuff · enhanced-status │   ├──────────────────────────┤
  │ server-init · server-step     │◄──┤ serve · listen           │ server
  └───────────────────────────────┘   │ accept-iter · respond    │
                                      └──────────────────────────┘
```

This is `oidc`'s offline seam (`oidc.md` §2.3) applied to a wire protocol, and
it is what makes §9's attack corpus possible: **every hostile input in that
corpus is a `bytes` argument to `server-step`, with no listener, no port and no
capability.** A corpus that needs a socket is not a corpus.

### §2.2. Values, not configuration

```
[smtp-policy tls=:required max-message-bytes=… max-line-bytes=… max-rcpt=…
             max-commands=… max-errors=… hostname="…" [smtputf8 true] …]
[sasl-auth mechanism=:oauthbearer authcid="…" token="…" host="…" port=…]  ; sasl.md §2
[smtp-caps size=… [ext name="PIPELINING"] [ext name="STARTTLS"] [ext name="8BITMIME"]
           [ext name="AUTH" [mech "PLAIN"] [mech "OAUTHBEARER"]] …]
[envelope [mail-from "…" [param name="SIZE" value="…"] [param name="BODY" value="8BITMIME"]]
          [rcpt-to "…" [param name="NOTIFY" value="FAILURE,DELAY"] [param name="ORCPT" value="rfc822;…"]]
          …]
[smtp-reply code=250 enhanced="2.0.0" [line "OK"] [line "queued as ABC"]]
[smtp-verdict disposition=:accept   id="…"]
[smtp-verdict disposition=:defer    code=451 enhanced="4.3.0" text="…"]
[smtp-verdict disposition=:reject   code=550 enhanced="5.7.1" text="…"]
[delivery [peer …] [tls …] [auth …] [envelope …] [received "…"]
          [message …] [body <bytes>]]
[smtp-result accepted=true [reply …] [envelope …]]
```

A deployment builds any of these from a document, a `store` record, or a
literal. Nothing in this module reads a file, an environment variable, or a
clock.

### §2.3. The message is `email`'s, in both directions

`submit` takes an `[message]` element and emits it with
`[$email:emit]`; `serve` parses the received body with `[$email:parse]` and
hands the handler that same element as the `[delivery]`'s `[message]` child.
There is no `smtp` message shape and no re-encoding step in between: what
`[$email:emit]` produced is what goes on the wire, byte for byte, after
dot-stuffing and nothing else (§6.4).

The `[delivery]` carries that element **and** the exact octets, as
`[body <bytes>]` (RULED: 1085-d). Those are not two message models — there is
still exactly one, `email`'s. They are one message plus the bytes it arrived
as, and both are needed: §6.4's no-modification invariant is stated over
octets, and a relay (#1414) or a DKIM verifier (#1415) must forward precisely
what arrived, because re-emitting a signed message from its parse breaks the
signature. The parse is done **once, by the server core**, not by each
handler — a handler that parsed for itself would be a second place where
"what this message says" is decided, which is the disagreement §2.1 exists to
prevent. A message whose header block `[$email:parse]` rejects carries no
`[message]` child at all: the octets are still exact and the handler may
still refuse, and synthesizing a message shape for input the parser rejected
would be exactly the "helpful" transformation §6.4 forbids.

A caller that must send octets it already holds — a spool file, a relayed
message, a DKIM-signed body it must not disturb — passes `bytes` instead of an
element (§3.1). That path exists precisely because re-emitting a signed
message breaks its signature.

### §2.4. The envelope is not the headers

`[envelope]` carries `MAIL FROM` / `RCPT TO` and their ESMTP parameters, and it
is **independent of the message's `From` / `To` headers**. The module never
derives one from the other: a bounce has a null return-path and a non-empty
`From`, a mailing list has an envelope sender nothing in the headers names, and
a `Bcc` recipient is in the envelope and in no header at all. A transport that
"helpfully" synthesizes the envelope from the headers leaks `Bcc`.
`submit` requires an explicit `[envelope]` or an explicit `opts.envelope-from`
plus `opts.rcpt-to`; it refuses `CXER5710` rather than guessing.

## §3. Public function surface

### §3.1. Client — the composite path

```
[?def submit  scope=public impure [returns element] ($url::string $envelope::element $msg $auth::element {} $opts::map {}) ...]
```

`submit` is the supported client path and it is **one call** on purpose, for
the reason `oidc:begin`/`complete` are composites (`oidc.md` §2.1): the common
way an SMTP client is broken is a *forgotten step* — `EHLO` not re-issued after
`STARTTLS`, `AUTH` attempted before the upgrade, the `SIZE` advertisement not
checked, `QUIT` never sent so the server counts a dropped connection against
the sender's reputation. `submit` does the whole dialogue:

1. dial (§6.1 chooses implicit TLS or cleartext-then-upgrade from the scheme),
2. read the greeting; a `4xx`/`5xx` greeting is the server refusing the
   connection and is surfaced, not retried,
3. `EHLO` with `opts.hostname` (default: the policy's `hostname`; absent →
   `CXER5710` — a client that sends `EHLO localhost` to a real MTA is
   greylisted and cannot be debugged),
4. `STARTTLS` + a **second** `EHLO` when the transport is not already secure
   (§6.2: under the default `tls=:required`, a server that did not advertise
   it is refused `CXER5706`),
5. `AUTH` with §3.3's mechanism selection, when `$auth` is present,
6. `MAIL FROM` / `RCPT TO` / `DATA` (or `BDAT`, §4.4) with the message,
7. `QUIT`, and close.

**`$auth` is optional** — `$auth::element {}`, the `flow.md` §3
`$event::element {}` spelling for an optional element argument — because an
unauthenticated submission is a real and ordinary case, not a degenerate one:
MX-to-MX delivery on port 25 never authenticates (there is no account to
authenticate *as*), and that is the path #1414's relay takes. A `submit` or
`connect` with no `$auth` simply omits step 5, and §4.1's table already says
what happens when the server advertised `AUTH` and no credential was supplied:
proceed. Supplying `$auth` to a server that did not advertise `AUTH` remains
`CXER5709` — the asymmetry is deliberate, since the caller that passed a
credential asked for it to be used. `imap:connect`'s `$auth` is **required**
by contrast (`imap.md` §3.1): IMAP has no unauthenticated delivery path, and a
`PREAUTH` greeting is refused rather than treated as one.

`$msg` is an `[message]` **or** `bytes`. Bytes are transmitted verbatim
(dot-stuffed, never re-wrapped, never re-encoded) — that is the DKIM-safe path
of §2.3. An element is emitted with `[$email:emit]` first.

It returns `[smtp-result accepted=true [reply …] [envelope …]]`, where `[reply]`
is the server's own final `250` with its text verbatim, because the queue id an
MTA returns there is the only handle a sender has for a later trace.

Partial acceptance is a **value, not an exception**: when some `RCPT TO`
succeed and some are refused, the result carries a per-recipient
`[rcpt address=… code=… enhanced=… text=…]` for every recipient, and
`accepted` reports whether the `DATA` was taken. A transport that raised on the
first bad recipient would make "send to 200 people, 1 of whom has left the
company" undeliverable — and would make the agent surface (#1416's `send`)
unable to report *who* did not get it.

### §3.2. Client — the session path

```
[?def connect      scope=public impure [returns element] ($url::string $auth::element {} $opts::map {}) ...]
[?def send         scope=public impure [returns element] ($session::element $envelope::element $msg $opts::map {}) ...]
[?def reset        scope=public impure [returns null]    ($session::element) ...]
[?def quit         scope=public impure [returns null]    ($session::element) ...]
[?def capabilities scope=public pure   [returns element] ($session::element) ...]
```

For a caller sending many messages to one host — #1414's queue drain, a
newsletter — `connect` performs steps 1–5 above once and `send` performs 6 per
message with a `RSET` between. `capabilities` is **pure**: the `[smtp-caps]`
was read at `EHLO` time and lives on the session value, so a caller branching
on `PIPELINING` does not touch the socket to ask.

There is deliberately **no `starttls` verb**. The upgrade is `connect`'s,
because a verb a caller can forget to call is a downgrade with a public API.
Likewise there is **no `auth` verb**: authentication is an argument to
`connect`, evaluated after the upgrade, so "authenticate before TLS" is not
expressible.

### §3.3. Client — authentication rides `[sasl-auth]`

**The credential and the framing are [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md)'s, not this
module's** (**R-SMTP-1 (a)**, RULED: 1085-b). This module defines no
authentication element of its own: `$auth`, **when one is supplied** (§3.1 —
it is optional), is a `[sasl-auth …]`
(`sasl.md` §2), the initial response is `[$sasl:initial-response $auth]`, and
each `334` challenge is answered by `[$sasl:step $auth $challenge]`. RFC 4954's
`AUTH <MECH> <initial-response>` line and its `334` continuations are this
module's; the octets inside them are not. The reason the registry is shared
rather than
written twice is that the RFC 7628 `gs2-header` and RFC 4616's NUL placement
are one-line-wrong-forever details, and #1085's other half needs the identical
encodings — so they get exactly one implementation and one attack corpus, the
`saml`/`oidc`-share-`crypto` precedent.

```cx
[sasl-auth mechanism=:oauthbearer authcid="…" token="…" host="…" port=…]
```

The `token` for `:oauthbearer` (RFC 7628) and `:xoauth2` is an OAuth 2 access
token, and where it comes from is **already built**: `oidc:client-credentials`
for a machine sender, or `oidc:refresh` for a delegated mailbox
(`oidc.md` §3.2) — with the RFC 8628 device-code grant that a browserless agent
needs scheduled on #1409 by #1417. Neither this module nor `sasl` mints,
refreshes, caches or introspects a token. A `401`-equivalent (`535` with
`5.7.8`) is returned to the caller so the caller can refresh and retry,
because the caller is the only party that knows how; the RFC 7628 failure
detail rides it as `sasl`'s `CXER5903` (`sasl.md` §3.2), which is what lets a
caller tell "token expired" from "wrong scope".

**What stays here is SMTP-side policy, and only that:**

- **Where the mechanism list comes from** — the `[ext name="AUTH" [mech …]]`
  children of the `[smtp-caps]` parsed from the *post-`STARTTLS`* `EHLO`
  (§4.1), never the pre-upgrade one.
- **The choice itself is `[$sasl:mechanisms $advertised $auth]`**
  (`sasl.md` §3.3) — deterministic, strongest-first within the credential's
  class (`OAUTHBEARER` > `XOAUTH2`, `PLAIN` > `LOGIN`) and **never across
  classes**. `opts.mechanism` pins one exactly by setting the credential's
  `mechanism=`.
- **The downgrade refusal is not negotiable here.** A pinned mechanism the
  server did not advertise, or a bearer credential against a server offering
  only password mechanisms, is `sasl`'s `CXER5901` and surfaces as this
  module's `CXER5709` carrying it as `[cause]` (§8) — never a silent
  fall-back. A client that silently falls back from OAUTHBEARER to PLAIN has
  just sent a password where it meant to send a token.
- **`AUTH` never crosses an unprotected connection**, under every `tls=`
  setting (§1.2). That refusal is this module's, because `sasl` cannot see a
  connection (`sasl.md` §5).
- **`max-auth-attempts`** (§5.2) is the server half's brute-force wall and is
  likewise SMTP's, not the registry's.

### §3.4. Client — the pure codec

```
[?def parse-reply      scope=public pure [returns element] ($bytes::bytes) ...]
[?def format-command   scope=public pure [returns bytes]   ($verb::string $arg::string $opts::map {}) ...]
[?def parse-ehlo       scope=public pure [returns element] ($reply::element) ...]
[?def enhanced-status  scope=public pure [returns element] ($reply::element) ...]
[?def dot-stuff        scope=public pure [returns bytes]   ($body::bytes) ...]
[?def dot-unstuff      scope=public pure [returns bytes]   ($body::bytes) ...]
```

`parse-reply` reads one complete reply — a single `250 text` line or a
`250-…`/`250 …` multiline group — into `[smtp-reply code= enhanced= [line …]]`.
It refuses a code outside `200–599`, a continuation whose code differs from the
group's, a line over the §5.2 length bound, and a bare `LF`: each with its own
code (§8), because "the server said something unparseable" and "the server said
`421`" are different facts and only the second is the server's own refusal.

`enhanced-status` lifts RFC 3463's `class.subject.detail` out of the first text
word when the server advertised `ENHANCEDSTATUSCODES`, and yields the absence
channel when it did not. **The enhanced code rides every refusal this module
raises** (§8) alongside the three-digit code, because `550 5.1.1` (no such
user) and `550 5.7.1` (policy) are the same three digits and completely
different operational answers.

`dot-stuff` / `dot-unstuff` are public, and that is deliberate: RFC 5321 §4.5.2
transparency is one of the two places (with CRLF) where a client and a server
disagree fatally, so §9 pins the transformation directly rather than only
through a session.

### §3.5. Server — the pure state machine

```
[?def server-init scope=public pure [returns element] ($policy::element $opts::map {}) ...]
[?def server-step scope=public pure [returns element] ($state::element $octets::bytes) ...]
```

This is the module's centre of gravity. `server-step` consumes octets and
returns

```
[smtp-step [state …] [reply …] [emit …] [delivery …] action=:continue|:upgrade-tls|:close]
```

— the new state, the reply to write (possibly none, while a pipelined batch is
still being read; possibly several, when it is being answered), a completed
`[delivery]` when `DATA` ended, and an `action` telling the driver to do the one
thing a pure function cannot: upgrade the socket, or close it.

Every property §5 asserts is a property of **this function**: the command
grammar, the state ordering, the bounds, the strictness, the pipelining
discipline. It reads no clock (`opts.now` when a policy needs one), touches no
socket, and needs no capability. Therefore the whole of §9's attack corpus is
`[$smtp:server-step $state $hostile-bytes]` with no port and no grant — and an
implementation that moved any check into the driver would be caught by the
corpus failing to see it.

Octets are fed incrementally and may split a line, a literal, or a `CRLF` pair.
Partial input yields a state and no reply; this is the only way a streaming
parser can be pinned against a *fragmentation* attack, which is a real class
(§9).

### §3.6. Server — the serve loop

```
[?def serve             scope=public impure [returns element]            ($url::string $handler $opts::map {}) ...]
[?def listen            scope=public impure [returns element]            ($url::string $opts::map {}) ...]
[?def accept-iter       scope=public impure [returns [iterator element]] ($server::element) ...]
[?def exchange-delivery scope=public impure [returns element]            ($exchange::element) ...]
[?def respond           scope=public impure [returns null]               ($exchange::element $verdict::element) ...]
[?def stop              scope=public impure [returns null]               ($server::element) ...]
```

Shaped exactly as [`http.md`](http.md) §3.5, because a
CX programmer who has written an HTTP service should not have to learn a second
server idiom, and because the `[?http-service]` lock's defaults were argued
once already.

**Bind URLs are net transport URLs**, not `smtp://`: `tcp://0.0.0.0:25` for the
MX port with `STARTTLS` offered, `tls://0.0.0.0:465` for implicit-TLS
submission, `tcp://0.0.0.0:587` for STARTTLS submission. A `tls://` bind
requires `opts.tls` with `cert`/`key` — `net` raises `CXER4514` if absent
(`net.md` §3.6). This module adds no TLS surface of its own.

- **High-level `serve`** binds a listener, drives `server-step` per connection,
  and calls `$handler` with the completed `[delivery]`. The handler returns an
  `[smtp-verdict]`. **Handler-output validation is fail-closed to a `451`
  defer**, never an accept: a returned `[err]`, a `!` panic, a non-verdict
  value, or a verdict with a code outside its disposition's class all produce
  `451 4.3.0` stamped `CXER5714`, and the message is *not* delivered. HTTP's
  equivalent synthesizes a `500`; mail's equivalent must synthesize a
  **temporary** failure, because a permanent one destroys the message while a
  temporary one asks the sender to try again — and a handler crash is not
  evidence that the mail is undeliverable.
  The `[delivery]` the handler receives carries **both** `[message …]` — the
  `[$email:parse]` element of §2.3, parsed once by the server core so no
  handler parses it again — and `[body <bytes>]`, the exact octets, because
  §6.4's byte-equality is stated over octets and a relay or a DKIM verifier
  must forward what arrived rather than a re-emission of it (RULED: 1085-d).
- **Low-level** `listen` → `[smtp-server]`; `accept-iter` → an iterator of
  `[smtp-exchange]` handles, one per completed `DATA` (not per connection — a
  connection can carry several messages). `exchange-delivery` reads the
  `[delivery]`; `respond` writes the verdict and marks the exchange answered;
  a second `respond` is `CXER5710`.
- `stop` drains: existing sessions finish their current transaction, new
  connections are answered `421 4.3.2 Service shutting down` and closed —
  the correct SMTP shutdown, which tells the sender to retry elsewhere rather
  than dropping the TCP connection and looking like a network fault.

`opts`, with the `http.md` §3.5 lock as the precedent for having defaults at
all:

| Key | Default | Why |
|---|---|---|
| `policy` | `[smtp-policy]` §5.2 defaults | every bound in one value |
| `read-timeout` / `write-timeout` | `5m` / `5m` | RFC 5321 §4.5.3.2 minimums — an SMTP timeout is minutes, not HTTP's 30s |
| `data-timeout` | `10m` | RFC 5321 §4.5.3.2 `DATA` termination |
| `grace-period` | `30s` | drain window for `stop` |
| `max-connections` | `1000` | http's lock |
| `max-connections-per-peer` | `10` | §5.5 |
| `block` | `false` | as `http:serve` |
| `tls` | — | required for `tls://`. A `tcp://` bind is `CXER5706` unless the policy says `tls=:none` — below |
| `rcpt-handler` | — | the per-`RCPT` verdict, below |
| `policy`'s `[credential authcid= secret=]` children | — | who the server may authenticate, below |

#### The per-`RCPT` verdict — `opts.rcpt-handler` (RULED: 1085-b, R-SMTP-2 (a))

**`opts.rcpt-handler` is an optional second handler,
`([envelope-so-far], [peer]) → [smtp-verdict]`, called once per `RCPT TO`
before any body octet is read.** The end-of-`DATA` handler is unchanged, and a
`serve` that supplies no `rcpt-handler` behaves exactly as if this option did
not exist — the addition is purely additive.

It exists because a server that accepts every `RCPT TO` optimistically, takes
the message, and *then* discovers the recipient does not exist has only one
remaining move: send a bounce to an envelope sender who is usually forged.
That is backscatter, and the server generating it is the one at fault.
**Refusing an unknown recipient `550 5.1.1` inside the dialogue is the only
refusal that generates no bounce at all**, and it is not optional behavior for
a public MX — which makes this the difference between a server that can face
the internet and one that can only face a trusted sender.

A returned verdict is validated exactly as the `DATA` handler's is: a
disposition/code-class mismatch, an `[err]`, a panic or a non-verdict is
`CXER5714` and a `451 4.3.0` *for that recipient*, never an accept. A `:reject`
refuses the one recipient and the transaction continues; the client may still
`DATA` for the recipients that were accepted, which is what `submit`'s
partial-acceptance result (§3.1) reports back on the other side of the wire.

#### Server-side `STARTTLS` — offered on a `tcp://` bind that carries an identity (RULED: 1085-c, 1421-a)

**A `tcp://` bind whose policy is not `tls=:none` advertises `250-STARTTLS`,
accepts the command, and performs the upgrade** — `net:tls-accept`, the
server-role handshake over the already-accepted socket (net.md §3.6). It
**must carry `opts.tls.cert` + `opts.tls.key`**, the identity the upgrade
presents, and is refused at bind with `CXER5706` when it does not: a server
that advertised `250-STARTTLS` and then could not perform the upgrade would be
strictly worse than one that never advertised it, because the client has
already committed by the time the failure is visible and §6.2 says a *failed*
upgrade never falls back to cleartext. So the one refusal left is at bind,
where the operator sees it, and an advertised upgrade is always one this
listener can perform. `tls=:none` remains the explicitly cleartext posture: it
advertises no `STARTTLS` and refuses the command.

After the handshake the driver **resumes the session** with a fresh
`server-init` under `{upgraded: true}` plus the negotiated `[tls …]`. That is
how RFC 3207 §4.2's "the server MUST discard knowledge obtained from the
client before the TLS handshake" is implemented — by construction rather than
by remembering to forget — and the resumed session does **not** re-greet: the
client is waiting to send its second `EHLO`, not for a second banner, so the
session resumes in the `ehlo` phase. `tls://` (implicit TLS, RFC 8314) is
unaffected and remains the protected-server path with no upgrade step;
**client** `STARTTLS` and client implicit TLS are unaffected.

#### Who the server may authenticate — `[credential]` on the policy (RULED: 1085-c)

The server half verifies `AUTH` against **`[credential authcid="…" secret="…"]`
children of the `[smtp-policy]`** — a *value*, not a callback, so §7.1's
"value in, value out" holds and an authenticating session replays in a
fixture with no store and no socket. `server-step` compares the SASL-decoded
`authcid`/`secret` against them; a match answers `235 2.7.0` and stamps the
identity onto the `[delivery]`'s `[auth]` child and §5.6's `Received: … with
ESMTPSA`, and a mismatch answers `535 5.7.8` and counts against
`max-auth-attempts`.

**A policy declaring no `[credential]` authenticates nobody**: `AUTH` is not
advertised and is answered `535 5.7.8` if attempted. That is the safe
default — a server whose credential list is empty because the operator has
not configured one must not accept mail as authenticated.

Store-backed verification — a credential read from the mailbox store, with
`crypto:password-hash` verification and per-account policy — is **#1413**'s
and **#1416**'s, not this module's: a transport that reaches into an account
store is a transport that cannot be tested offline.

### §3.8. The in-process test server (cx-platform-mail#7)

`[$smtp:test-server]` boots this module's own server — the same bind, the same
accept loop, the same pure fold per connection (§3.5, §3.6) — on `127.0.0.1`
and a port the OS picks, with the handler replaced by a recorder: every
message is **accepted** (`250 2.0.0 OK test-N`) and its `[delivery …]` kept in
arrival order. It answers `[smtp-test-server handle= port= url=]`;
`[$smtp:test-server-messages $t]` is the deliveries, `[$smtp:test-server-stop
$t]` drains and closes it. It is **cleartext** (`tls=:none`, audited as any
cleartext listener), so a client submits to it with `{policy: [smtp-policy
tls=:none]}`; it needs `net` scoped to loopback (§10). It exists for what sftp
and ftp's test servers exist for: a scenario asserts the mail it sent. It is
never a server for anything but a test.

### §3.9. The mail event sink (cx-platform-mail#7)

Events reach mail through a declared row, not through code in each flow:

```
[mail-sink name="ops" stream="jobs" pattern="job-failed"
           from="etl@example.test" to="ops@example.test" subject="[etl]"
           url="smtps://smtp.example.test:465"]
```

`[$smtp:pump-sink $fabric $sink $opts]` drains what arrived on `stream=`
(matching `pattern=`, the subscription vocabulary; every event when absent)
since the last pump, as a **consumer group named for the sink**, so each event
is mailed once and an outage redelivers rather than loses. Each event is
rendered to a message — `Subject: <subject> — <event head> (<stream> #<seq>)`,
a body naming the stream, seq, actor and time and carrying the event's
canonical text — submitted through §3.1 with `opts.auth` (a `[sasl-auth …]`
whose secret may be a `[?secret]` handle, sasl.md §2) and `opts.submit`,
**recorded** as `[mail-sent sink= stream= seq= to=]` on the sink's record
stream (`opts.record-stream`, default `mail-sink.<name>`, attributed to
`mail-sink:<name>`), and acked. A submission that fails answers
`[mail-failed sink= stream= seq= code= …]`, stops the pump and is **not**
acked — the next pump mails it again (at-least-once, the fabric contract).
What pumps is the deployment's: a sched timer or a runner binding; the pump
holds no thread of its own.

**The recipient may be the event's (cx-platform-mail#10).** `to=` is the
row's one address, or `to="@ATTR"`: the address the EVENT carries in its
attribute `ATTR`, so an event that concerns a person — a day-before reminder
naming the hire's manager, a decision naming its requester — reaches that
person through the declared row rather than through a `submit` in each flow.
It is a reading, not a mapping: the attribute's value is the address
(`[reminder hire=E-1001 manager="mike@acme.example"]` with `to="@manager"`),
the envelope's `rcpt-to`, the `To:` header and `[mail-sent … to=]` all carry
it, and an event that names none is recorded `[mail-skipped sink= stream=
seq= reason=:no-recipient to=]` and acked — never mailed to a guess, never a
pump stalled on it.

### §3.7. Verbs that are deliberately absent

- **No `verify-address`.** `VRFY` is refused (§1.2); a verb named for it would
  be a request to re-enable it.
- **No `relay` / `forward` / `deliver`.** #1414. A transport module with a
  forwarding verb is an open relay with extra steps.
- **No `parse-message` / `emit-message`.** `email:parse` and `email:emit`
  (`email.md` §3.1). One message shape.
- **No `resolve-mx`.** `net:resolve` grows record types in #1415; a private
  resolver here would be a second one to keep correct.
- **No `retry` / `schedule`.** #1414's saga, which has retries, compensation
  and dedup already (`flow`).

## §4. Determinism and purity

- Everything in §3.4 and §3.5 is `pure`: no I/O, no clock, no capability, no
  randomness. An entire hostile SMTP session replays in a fixture.
- Everything in §3.1, §3.2 and §3.6 is `impure` by `net` and by nothing else.
  This module has no `random` effect: `submit` does not generate a
  `Message-ID` (that is `email:build`'s) and does not generate a boundary (that
  is `mime`'s).
- No verb reads the clock. Where a policy is time-dependent — a rate window, a
  greylist decision — `now` is an `opts` key, as in `crypto:jwt-verify` and
  `saml:validate`.
- `format-command` orders ESMTP parameters deterministically (`SIZE`, `BODY`,
  `SMTPUTF8`, `RET`, `ENVID` on `MAIL`; `NOTIFY`, `ORCPT` on `RCPT`, then
  caller extras in input order), so an equal envelope yields byte-identical
  command lines and §9 can pin them.

### §4.1. Capability negotiation

`parse-ehlo` yields `[smtp-caps]` and **the client's behavior is a pure
function of it**: no extension is used that was not advertised, and no
extension's absence is worked around silently.

| Extension | Present | Absent |
|---|---|---|
| `STARTTLS` | upgrade, then re-`EHLO` | §6.2: refused `CXER5706` under `:required`, proceed under `:opportunistic` |
| `AUTH` | §3.3 mechanism selection, via `sasl:mechanisms` | `$auth` supplied → `CXER5709`; absent → proceed |
| `SIZE n` | refuse locally (`CXER5711`) before sending a message over `n` | send; the server may still refuse `552` |
| `PIPELINING` | §4.3 | one command per round trip |
| `8BITMIME` | `BODY=8BITMIME` when the message has 8-bit content | §4.5: refuse `CXER5712`, never transfer-encode |
| `SMTPUTF8` | `SMTPUTF8` on `MAIL FROM`; UTF-8 addresses allowed | §4.5: refuse `CXER5712`, never downgrade |
| `DSN` | `NOTIFY` / `ORCPT` / `RET` / `ENVID` from the envelope | DSN params dropped **and reported** in the result, never sent to a server that will reject them |
| `ENHANCEDSTATUSCODES` | `enhanced=` populated on every reply | `enhanced=` is the absence channel |
| `CHUNKING` | §4.4: the client still uses `DATA` | `DATA` |

**Refusing locally before sending** is the `SIZE` rule and it matters: a client
that streams 40 MB to a server advertising `SIZE 10485760` wastes the bandwidth
and gets a `552` after the body, which on a shared IP is a reputation event.

### §4.2. The DSN round trip

`submit` writes RFC 3461 `NOTIFY=` / `ORCPT=` / `RET=` / `ENVID=` from the
envelope's `[param]` children, and that is the whole of this module's DSN
involvement on the sending side. When the notification comes back — hours
later, as a separate inbound message — it is `email:parse-dsn`'s
(`email.md` §3.8), reached through this module's *server* half or #1414's
queue. The two halves already fit: `[$email:parse-dsn]` reads
`multipart/report` into `[dsn [recipient … status="5.1.1" …]]`, and
`is-hard-bounce` is the predicate #1414's bounce handling folds over. **This
module adds no DSN parsing**, and §9 pins the round trip by feeding a
`submit`-generated `ORCPT`/`ENVID` pair through the server half into
`email:parse-dsn`.

### §4.3. Pipelining (RFC 2920)

When the server advertises `PIPELINING`, the client sends
`MAIL`+`RCPT`*+`DATA` as one write and reads the replies as a group. The rules
are pinned here because a desynchronized pipeline is a
**response-confusion vulnerability**, not a performance bug:

- Replies are matched to commands **by position in the group**, never by code.
  A group of 5 commands that yields 4 replies is `CXER5702`; 6 replies is
  `CXER5702`. This is the check that makes reply-injection (a server, or a
  man-in-the-middle before TLS, emitting an extra reply to shift the alignment)
  a refusal instead of a silent mis-attribution of a `250` to the wrong
  recipient.
- The client **never** pipelines across a synchronization point: `EHLO`,
  `STARTTLS`, `AUTH`, `DATA`'s `354`, and `QUIT` are each read to completion
  before the next write. RFC 2920 §3.1 requires it; the reason it is restated
  here is that pipelining across `STARTTLS` is the *command-injection*
  vulnerability (CVE-2011-0411's class): octets the client sent before the
  handshake get replayed inside it.
- The **server** likewise discards any buffered input at `STARTTLS`, `AUTH`
  and end-of-`DATA` acceptance. Buffered plaintext that arrives before an
  upgrade is not carried across it — it is discarded and, if non-empty,
  the session is refused `CXER5706`. §9 pins exactly this.
- `opts.pipelining` = `:auto` (default — use it when advertised) / `:never` /
  `:always` (for a lane that must drive the path against a server that under-
  advertises). `:always` against a server that did not advertise it is allowed
  and is the caller's decision, because that is what the option is for.

### §4.4. `CHUNKING` / `BDAT` — the server accepts it, the client never sends it

**The server advertises `CHUNKING` and implements `BDAT` / `BDAT LAST`; the
client always uses `DATA`** (**R-SMTP-3 (a)**, RULED: 1085-b).

Receive it because real senders send it: Microsoft Exchange *prefers* `BDAT`
when it is offered, so a server that did not accept it would fail an
Exchange-fronted sender to our MX — a compatibility row in #1417's matrix.
Do not send it because `DATA` is universally supported, so every octet of
client-side `BDAT` is surface we would have to defend for no reachable
benefit — and a `BDAT` chunk-length integer is an allocation primitive, the
size-bomb class, which §9.1 therefore pins on the *server* path.

Our own server accepting both is what keeps #1417's two-process lane able to
drive both paths.

**Revisit trigger for the client half:** the first message a deployment must
send whose line length exceeds 998 octets, or a smarthost that refuses `DATA`.

### §4.5. Internationalization: `SMTPUTF8` and `8BITMIME`

`SMTPUTF8` (RFC 6531) is on the world-class bar, and this module implements it
in both halves: the client sends `MAIL FROM:<…> SMTPUTF8` when the envelope or
the headers need it, and the server advertises and accepts it. UTF-8 in the
envelope address' local part and domain is normal, not exceptional.

**A UTF-8 message toward a server with no `SMTPUTF8` is refused `CXER5712`
before anything is sent** (**R-SMTP-4 (a)**, RULED: 1085-b). The caller is told
exactly which address or header cannot cross, and decides.

It is the only answer that never modifies the message, which §6.4 requires for
a DKIM signature to survive: an unrequested RFC 6530/6532 downgrade to
encoded-words is a silent modification of a signed message, and "always send
`SMTPUTF8` and let the server refuse" produces a `500 Syntax error` from
servers that do not parse the parameter — indistinguishable from a real syntax
bug. The refusal also gives the agent surface (#1416) something it can act on:
"this recipient's server cannot accept this address" is a fact worth telling a
user.

Note that the *headers* case largely does not arise: `email:emit` already
encodes non-ASCII headers as RFC 2047 encoded-words (`email.md` §4.1), so only
a genuinely non-ASCII **envelope** address or an explicitly 8-bit header
reaches this decision.

`8BITMIME` (RFC 6152) is the narrower question of whether the *body* may carry
octets above 127. When advertised, `BODY=8BITMIME` is sent and the body goes as
`email:emit` produced it. When not advertised and the body is 8-bit, the same
rule holds for the same reason: refuse `CXER5712` rather than transfer-encode a
message that may be signed.

## §5. The ESMTP state machine (server semantics)

### §5.1. States and the ordering rule

```
greeting → ehlo ⇄ (starttls → ehlo) → (auth → ehlo-or-mail)
         → mail → rcpt+ → data → [body] → mail | quit
```

Every command is refused `503 5.5.1` (`CXER5701`) outside its state, and the
ordering is checked **before** the argument is parsed. That ordering matters:
a `MAIL FROM` with a malformed address before `EHLO` is a state error, not a
syntax error, and a server that parses first tells an unauthenticated peer
which of its addresses parse.

`RSET` returns to `ehlo` from anywhere but `data`. `NOOP` and `QUIT` are legal
in every state. `HELO` (RFC 821) is accepted and yields no extensions — an
ancient client still gets its mail delivered, with no extension it did not ask
for.

### §5.2. Bounds, each with its own code

The `saml` reader-bounds discipline: every limit is named, defaulted, and
refused with a distinct code, so an operator reading a log knows which wall was
hit. Defaults are RFC 5321 §4.5.3.1's minimums or larger.

| `[smtp-policy]` key | Default | Exceeded → | RFC |
|---|---|---|---|
| `max-line-bytes` | `1000` (incl. CRLF) | `500 5.5.2` / `CXER5702` | §4.5.3.1.6 |
| `max-command-bytes` | `512` | `500 5.5.2` / `CXER5702` | §4.5.3.1.4 |
| `max-path-bytes` | `256` | `501 5.1.3` / `CXER5702` | §4.5.3.1.3 |
| `max-rcpt` | `100` | `452 4.5.3` / `CXER5713` | §4.5.3.1.8 |
| `max-message-bytes` | `26214400` (25 MiB) | `552 5.3.4` / `CXER5711` | RFC 1870 |
| `max-header-bytes` | `1048576` (1 MiB) | `552 5.3.4` / `CXER5711` | — (a header block that large is an attack) |
| `max-headers` | `1000` | `552 5.3.4` / `CXER5711` | — |
| `max-commands` | `1000` per session | `421 4.7.0` / `CXER5713` | — |
| `max-errors` | `10` per session | `421 4.7.0` / `CXER5713` | — (the brute-force wall) |
| `max-auth-attempts` | `3` per session | `421 4.7.0` / `CXER5713` | — |
| `max-null-commands` | `10` per session | `421 4.7.0` / `CXER5713` | — (bare-CRLF flood) |

`max-message-bytes` is advertised as `SIZE`, and it is enforced **twice**: at
`MAIL FROM:<…> SIZE=n` (refused before a byte of body is read, which is the
whole value of the extension) and again by counting, because `SIZE=` is a
claim by the sender and a claim is not a bound.

Every counter is checked against the octets **as received**, before
dot-unstuffing, so a body that expands under unstuffing cannot slip a bound.

A bound that refuses a transaction mid-message answers **once**: the refusal
is the transaction's reply, and the rest of the message the sender is still
streaming — DATA lines through their `CRLF.CRLF` terminator, or a refused
`BDAT` chunk's declared octets (RFC 3030 §2) — is read and dropped, never
parsed as commands, in this step or a later one (RFC 5321 §4.1.1.4: the data
gets one reply). The session is back in the mail phase after it.

### §5.3. CRLF and dot-stuffing strictness

This subsection is the CRLF-smuggling defense and it is stated as rules a
fixture can check one by one.

1. A command line ends with `CRLF`. A bare `LF` terminating a command is
   `CXER5703` and the session is closed — not normalized. A bare `CR` inside a
   command is `CXER5703`.
2. Inside `DATA`, a bare `LF` or a bare `CR` is `CXER5703`. This is stricter
   than "be liberal in what you accept", and deliberately: the *entire*
   SMTP-smuggling class (2023's disclosure against several major MTAs) is two
   implementations disagreeing about which byte sequence ends a message. A
   sender whose messages contain bare LF is broken, and telling it so is the
   service.
3. End-of-`DATA` is `CRLF.CRLF` and **only** that sequence. `\n.\n`,
   `\r\n.\r`, `\r.\r\n` and `<LF>.<CRLF>` are not terminators; each is a
   §9 corpus case.
4. A `DATA` line beginning with `.` is unstuffed by removing exactly one `.`
   (RFC 5321 §4.5.2). A line consisting of `..` becomes `.`; a line consisting
   of `.` alone is the terminator, never an empty line.
5. The dot-unstuffed body is what the handler sees; the **received octets** are
   what the counters of §5.2 measured.
6. `[$smtp:dot-stuff]` is the exact inverse for any input containing no bare
   CR/LF, and §9 pins the round trip over the corpus.

### §5.4. `MAIL FROM` / `RCPT TO` path parsing

The path grammar is RFC 5321 §4.1.2, not RFC 5322's address grammar, and they
are **not** the same language — this is a place where reusing
`email:parse-address` would be wrong. A reverse-path may be empty (`<>`, the
null sender of a bounce, which must be accepted); a forward-path may not. The
source route (`@a,@b:user@c`) is parsed and **discarded** per RFC 5321 §3.6.1
with the final hop kept. `postmaster` without a domain is accepted as a
forward-path per §4.1.1.3.

A path containing a `CR`, an `LF`, a `NUL`, or an unbalanced angle bracket is
`CXER5702`, refused before it is stored anywhere — because a `RCPT TO` value
that reaches a log, a `Received:` header or a DSN carrying a newline is header
injection with a different entry point.

### §5.5. Rate and connection limits

`max-connections-per-peer` (default `10`), `max-connections` (default `1000`),
and an optional `[rate window=… max=…]` child on the policy checked against
`opts.now`. Refusal is `421 4.7.0` with `CXER5713` — a *temporary* refusal,
because a rate limit is a statement about now, and answering `5xx` would tell a
legitimate sender to give up permanently.

Greylisting is **not** built in: it is a handler returning `:defer`, which is
the shape everything policy-ish takes here.

### §5.6. `Received:` is the server's one header

The server core prepends exactly one `Received:` header per RFC 5321 §4.4, and
nothing else. It records `from` (the `EHLO` name and the peer's literal
address), `by` (`policy@hostname`), `with` (`ESMTPS`/`ESMTPSA`/`ESMTP` per
RFC 3848), the TLS version and cipher, the authenticated identity when there is
one, `for` the single recipient when there is exactly one, and `opts.now`.
Every value that came from the peer is validated to contain no CR/LF before it
is written (§5.4) — a `Received:` header is the classic injection sink.

**No other header is added, removed, or rewritten.** See §6.4.

## §6. TLS

### §6.1. Transport selection is the URL's

| Client URL | Behavior | Default port |
|---|---|---|
| `smtps://host` | implicit TLS, handshake before the greeting (RFC 8314) | 465 |
| `smtp://host` | cleartext connect, then `STARTTLS` per §6.2 | 587 (submission) |
| `smtp://host:25` | as above; port 25 is the MX port and is #1414's concern, not submission's | 25 |

**The client takes `smtp://` and `smtps://` and nothing else; the `serve` bind
takes net transport URLs (`tcp://`, `tls://`, §3.6)** (**R-SMTP-5 (a)**,
RULED: 1085-b).

They are different questions and the split is `http.md`'s, already made once:
a **client** URL names a *service*, and its scheme implies a default port and
a TLS discipline (`https://`, `smtps://`); a **bind** URL names a *socket*
(`tcp://`, `tls://`). Accepting both spellings on the client side would be two
spellings for one thing, which `crypto.md`'s RULED 1287-Q2 ("no dual shapes
for one key") argues against on principle. A `tcp://`/`tls://` URL handed to
`submit` or `connect` is `CXER5710`; an `smtp://`/`smtps://` URL handed to
`serve` or `listen` is the same.

### §6.2. TLS 1.2+ required by default, with one loud opt-out

**Default: `[smtp-policy tls=:required]`.** Both halves:

| `tls=` | Client | Server |
|---|---|---|
| `:required` (default) | a server not advertising `STARTTLS` on a cleartext connection → `CXER5706`, before any credential or message octet leaves | `MAIL FROM` before `STARTTLS` → `530 5.7.0` / `CXER5706`; `AUTH` likewise |
| `:opportunistic` | upgrade when advertised, proceed in cleartext when not — and the result's `[tls]` child says which happened | advertise `STARTTLS`, accept mail either way |
| `:none` | never upgrade | never advertise |

`min-version` is `"1.2"` and comes from `net.md` §3.6; `"1.0"`/`"1.1"` are not
expressible.

**The opt-out is loud, and here is what "loud" means concretely** (the bar
says it must be named in the spec, so it is named here rather than left to an
implementation's judgment):

1. It is spelled `tls=:opportunistic` or `tls=:none` in the policy **value** —
   there is no `opts.insecure` boolean, no environment variable, and no
   build flag.
2. `:none` and `:opportunistic` emit a **startup audit event** on the
   **effects-trace witness channel under an `audit:` prefix** naming the
   module, the URL or bind, and the setting — once per server or per session,
   not per message. That channel is the one process-global, ordered,
   observable record of what a program did that this tree has, and the
   `audit:` prefix is deliberately **not** a capability name, so the event can
   never be read as a charge against the capability mirror
   `check-effect-alignment` folds over. A dedicated audit sink — durable,
   queryable, with its own retention — is **#1422** and is not this module's
   (RULED: 1085-c; `security.md` §2 is the capability *category* table and
   names no audit channel, which is the gap that ruling closed).
3. `AUTH` remains refused on an unprotected connection under **every** setting
   (§1.2). Turning off the TLS requirement does not turn on cleartext
   passwords.
4. The `[smtp-result]` and the `[delivery]` both carry a `[tls]` child (or its
   absence), so a caller — and #1416's journal — records per message whether
   it crossed protected. "We turned it off in 2024 and forgot" is then a fold,
   not an archaeology exercise.
5. #1417's compatibility matrix has a column for it and every real-provider
   row must read `:required`.

**STARTTLS stripping is refused, not detected-and-warned.** Under `:required`,
a `250-STARTTLS` absent from the `EHLO` response is `CXER5706` — which is the
whole defense, since the stripping attack works by deleting that line. Under
`:opportunistic` the attack succeeds by design, which is why `:opportunistic`
is an opt-out and not a default. A `STARTTLS` that is advertised and then
fails at `220` or at the handshake is `CXER5706` under both `:required` and
`:opportunistic` — a *failed* upgrade never falls back to cleartext, because
that fallback is the downgrade.

### §6.3. MTA-STS is a policy value, not a fetch

`opts.tls-policy` takes an already-fetched RFC 8461 policy as
`[mta-sts mode=:enforce max-age=… [mx "*.example.com"] …]`. When present and
`mode=:enforce`, the client requires TLS, requires a valid certificate chain,
and requires the certificate to match one of the `[mx]` patterns — refusing
`CXER5707` otherwise. Fetching the policy (an HTTPS GET of
`https://mta-sts.<domain>/.well-known/mta-sts.txt`, gated on a `_mta-sts` TXT
record) is #1415's, because it is DNS and HTTP and this module is neither.
DANE/TLSA is likewise #1415's.

### §6.4. The module never modifies a message

This is short and it is load-bearing for the whole DKIM story (#1415):

**Between `email:emit` (or the caller's `bytes`) and the wire, the only
transformation is dot-stuffing. Between the wire and the handler, the only
transformation is dot-unstuffing and the single prepended `Received:` header of
§5.6.** No header reordering, no whitespace folding, no re-encoding, no line
rewrapping, no charset conversion, no `Message-ID` synthesis, no `Date`
synthesis. Any of those invalidates a DKIM signature, and a transport that
invalidates signatures makes deliverability unfixable.

§9 pins this with a byte-equality case across the two-process lane: the octets
`submit` wrote and the octets the handler received are equal but for the one
`Received:` line.

## §7. Agent-readiness

The ledger's principle (1085-a §"What agent-ready MEANS here") is that the
agent surface is **not** here. This module is the wire. #1416's `mail` feature
is the agent surface, and it inherits agent parity, the PEP, approval acts and
journaled attribution from XAP rather than inventing them. Two concrete
obligations fall on *this* module to make that true, and they are requirements,
not aspirations:

1. **Value in, value out.** Every verb but `serve`'s handler takes values and
   returns values. There are no callbacks, no listeners, no registries, no
   module-level state, no connection pool. An intent that calls `submit` is
   therefore a function of (envelope, message, auth, opts) — which is what
   makes it replayable from the journal, gradable in a fixture, and safe for
   an agent to be granted.
2. **The one callback is the server handler, and it is a pure-shaped
   contract**: `[delivery] → [smtp-verdict]`. It is not a plugin API. The
   `mail/received` intent emission of #1414 is the **caller's**: a handler
   that commits `mail/received` and returns `:accept` is four lines, and it
   is written in #1414, not here. This module names the seam and stops.

§11 maps each of #1416's intents onto the verb it rides.

## §8. Error codes

**Proposed band: `CXER5700–CXER5799`** for `cx-platform/smtp` (`E_SMTP_*`).

**Band scan, 2026-09-11** (`governance.md` §9.6 is the registry; this is a
convenience view of a registration that lands *with the implementation*, per
the `oidc:client-credentials` precedent that a row ahead of the code reds
`check-effect-alignment`). The registry's highest allocation is
`CXER5600–5699` (`cx-stdlib/scim`, #1092); `5700–5799` is the next free
hundred-block. `grep -rn 'CXER5[789][0-9][0-9]'` over the whole tree returns
**nothing** — no spec, no `.v`, no `.cx`, no `.cxd`, no header. The band is
free and is proposed, not registered.

Blame is three-handed, the #1100 rule as `scim` and `saml` draw it: the peer
sent something broken, the peer asked for something we decline on policy, or
the CX caller misused a verb.

| Code | Name | Whose fault |
|---|---|---|
| `5700` | `E_SMTP_GREETING_INVALID` | peer — the server's opening reply is not a `220`, or is unparseable; carries the reply verbatim |
| `5701` | `E_SMTP_SEQUENCE` | peer — a command out of state (client: a reply that cannot occur here; server: `503 5.5.1`) |
| `5702` | `E_SMTP_SYNTAX` | peer — an unparseable command or reply, a malformed path, a bound of §5.2's *syntax* rows, or a pipelining reply/command count mismatch (§4.3) |
| `5703` | `E_SMTP_LINE_ENDING` | peer — a bare `LF` or bare `CR`, or a body terminated by anything but `CRLF.CRLF` (§5.3). Its own code because it is the smuggling class and an operator must be able to grep for it |
| `5704` | `E_SMTP_REFUSED` | peer — a well-formed `4xx`/`5xx` refusal of a command, surfaced verbatim with its `code`, `enhanced` and text (the counterpart of oidc's `5303` and saml's `5409`); `[reply]` rides the err |
| `5705` | `E_SMTP_CONNECTION_LOST` | peer — the connection closed mid-transaction; carries `net`'s own `[err]` as `[cause]`, never re-coded |
| `5706` | `E_SMTP_TLS_REQUIRED` | declined — `STARTTLS` not advertised / not completed under `tls=:required`; `AUTH` attempted on an unprotected connection; buffered plaintext across an upgrade (§4.3) |
| `5707` | `E_SMTP_TLS_POLICY` | declined — an MTA-STS `:enforce` policy the peer's certificate does not satisfy (§6.3) |
| `5708` | `E_SMTP_AUTH_FAILED` | peer — the server rejected the credential (`535`); carries the reply so a caller can distinguish "bad password" from "token expired, refresh and retry", and carries `sasl`'s `CXER5903` as `[cause]` when the RFC 7628 error JSON said which (`sasl.md` §3.2) |
| `5709` | `E_SMTP_AUTH_UNAVAILABLE` | declined — no acceptable mechanism: `AUTH` unadvertised while a credential was supplied, a pinned mechanism unadvertised, a class mismatch, or a §1.2-refused mechanism named. The registry's own refusal is `sasl`'s `CXER5901` and rides this one as `[cause]` (§3.3) |
| `5710` | `E_SMTP_ARG_INVALID` | the CX caller — a verb handed the wrong element shape, `submit` with no envelope and no `envelope-from`, no `EHLO` hostname, a second `respond` on one exchange |
| `5711` | `E_SMTP_SIZE_EXCEEDED` | split by direction: client-side, the caller's message exceeds the advertised `SIZE` (a local refusal before transmission); server-side, the peer exceeded `max-message-bytes` / `max-header-bytes` / `max-headers` |
| `5712` | `E_SMTP_UTF8_UNSUPPORTED` | declined — a UTF-8 envelope address or 8-bit body toward a server advertising neither `SMTPUTF8` nor `8BITMIME` (§4.5) |
| `5713` | `E_SMTP_LIMIT` | declined — a *rate* or *count* bound of §5.2/§5.5: `max-rcpt`, `max-commands`, `max-errors`, `max-auth-attempts`, `max-connections*`, the rate window. Distinct from `5711` because a size bound is about one message and a limit is about a peer's behavior, and only the second is a reputation signal |
| `5714` | `E_SMTP_HANDLER_FAILED` | the CX caller — a `serve` handler returned an `[err]`, panicked, or returned a non-verdict; the peer sees `451 4.3.0` and the message is **not** delivered (§3.6) |

Reused, never re-coded: a capability denial is `CXER0271` at the effect point;
every socket, DNS and TLS fault stays `net`'s `CXER45xx` and propagates as
`[cause]` unchanged; a message that will not parse is `email`'s `CXER1300`, and
a DSN that is not one is `email`'s `CXER1306`; every SASL credential, framing
and mechanism-selection fault stays [`sasl`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md)'s `CXER59xx`
(`5900`–`5903`) and rides `5708`/`5709` as `[cause]` (§3.3).

`5715–5799` reserved. **R-SMTP-1 (a) moved no code out of this band** — the
authentication *encoding* left, the SMTP-side policy codes stayed — so this
table is the same fifteen rows (`5700`–`5714`) it was before 1085-b, and the
band's reserved tail is unchanged.

**The `[smtp-reply]` is a value this module returns, not a competing code
space** — the same posture `scim` takes toward the SCIM error object (C-8).
Three-digit and enhanced codes cross the wire; CXER codes do not.

## §9. Conformance fixtures

`conformance/platform/smtp.cxd`, and — this is the sequencing that matters —
**the attack corpus is written BEFORE the parser**, the `zip` hostile-container
and `saml` XSW precedent (RULED: S-2). These cases exist and fail before any
`server-step` code lands.

### §9.1. The attack corpus (written first)

Every case is `[$smtp:server-step $state $bytes]` or
`[$smtp:parse-reply $bytes]` — **offline, no listener, no port, no capability**
(§2.1), which is why it can be written first at all.

| Class | Cases |
|---|---|
| **CRLF / smuggling** | `\n.\n` as a terminator; `\r\n.\r`; `\r.\r\n`; `<LF>.<CRLF>`; a bare `LF` inside a command; a bare `CR` inside a path; `CRLF.CRLF` split across three `server-step` feeds (the fragmentation case — it MUST still terminate exactly once) |
| **Header / path injection** | `RCPT TO:<a@b%0d%0aRCPT TO:<c@d>>`; a `MAIL FROM` whose display text carries `\r\nX-Injected:`; an `EHLO` name with a CRLF (it reaches `Received:`, §5.6); a `NUL` in a path |
| **Dot-stuffing** | a body line that is exactly `.`; one that is `..`; one that is `...`; a body whose final line is `.` with no preceding CRLF; `dot-stuff`∘`dot-unstuff` identity over the whole corpus |
| **Oversized** | a command line at 512, 513, 1000 and 1001 octets; a path at 256/257; 101 `RCPT TO`; a header block over 1 MiB; 1001 headers; a body one octet over `SIZE` with `SIZE=` under it (the *claim is not a bound* case) |
| **`SIZE` overflow** | `MAIL FROM:<a@b> SIZE=99999999999999999999` (integer overflow); `SIZE=-1`; `SIZE=0x10`; a `BDAT` chunk length of the same shapes on the **server** path (§4.4) |
| **AUTH downgrade** | `AUTH PLAIN` on a cleartext connection → `CXER5706` under **every** `tls=` setting; a server advertising only `AUTH CRAM-MD5` → `CXER5709` carrying `sasl`'s `CXER5901` as `[cause]`; `opts.mechanism=:plain` against a server advertising only `OAUTHBEARER` → the same (never a silent fallback); 4 failed `AUTH` attempts → `CXER5713`. The *framing* cases — gs2, NUL placement, base64 padding — are `sasl.md` §7.1's and are **not** duplicated here; what this corpus pins is that this module surfaces them rather than swallowing them |
| **STARTTLS stripping** | an `EHLO` response with `250-STARTTLS` deleted → `CXER5706` under `:required`; `STARTTLS` advertised then answered `454` → `CXER5706` under `:required` **and** `:opportunistic`; a handshake failure → the same |
| **STARTTLS command injection** | octets sent after `STARTTLS` and before the `220` are discarded and the session refused `CXER5706` — the CVE-2011-0411 class, pinned as a `server-step` case |
| **Pipelining desync** | 5 commands / 4 replies → `CXER5702`; 5 commands / 6 replies → `CXER5702`; a reply group whose continuation code changes mid-group → `CXER5702`; an unsolicited reply before any command |
| **Response spoofing** | a reply line with a leading space; `250` with no space and no hyphen; a 4-digit code; `2500`; a code below 200 or above 599; a multiline group ended by a different code |
| **Resource** | 11 bare `CRLF`s (`max-null-commands`); 1001 `NOOP`s; 11 failed commands; a `DATA` that never terminates (the driver's `data-timeout`, pinned at the driver level since it is the one thing `server-step` cannot see) |

### §9.2. The ordinary lanes

- **Byte-pinned command emission** — `format-command` over an envelope with
  every ESMTP parameter, pinned exactly, which §4's deterministic ordering
  makes possible.
- **`parse-ehlo`** over the real `EHLO` responses of Gmail, Microsoft 365,
  Fastmail and Postfix, captured as fixture bytes. Capability parsing is where
  a client quietly loses an extension, and a captured response is the only
  honest test of it.
- **One case per §8 code.** The claim in §8 is that the codes are
  *distinguishable*; asserting that needs a case per code.
- **The full `submit` dialogue** replayed against a scripted server transcript
  through `server-step` — no socket — including the second `EHLO` after
  `STARTTLS`, the `SIZE` pre-check refusal, partial `RCPT` acceptance, and the
  verbatim enhanced status on a `550 5.1.1`.
- **The DSN round trip** (§4.2): `submit` writes `NOTIFY=FAILURE ORCPT=…
  ENVID=…`; a scripted bounce comes back through the server half; it parses
  with `email:parse-dsn` to `[dsn]` and `is-hard-bounce` is true.
- **The no-modification invariant** (§6.4): a byte-equality case over the
  corpus — emitted octets vs received octets, differing by exactly one
  `Received:` line.
- **Capability denial**: `submit` and `serve` without `net` raise `CXER0271`
  at the effect point, before any parse.
- **Every verb in §3.4 and §3.5 with no grant at all** — the corpus runs under
  an empty capability set, which is how it proves the purity claim of §4
  rather than asserting it.

### §9.3. What is verified at landing, and by whom

The live socket behavior of `submit`, `connect` and `serve` is **#1417's**, not
this corpus's, for the reason `oidc.md` §8 gives: a fixture that serves a
listener under `-gc e` is the #973 STW hazard, and a corpus that cannot run
offline is not a corpus.

#1417 owns two measured layers, and both are named here so the bar is
falsifiable:

1. **`test-mail-interop-lane`, per commit** — our `serve` and our `submit` in
   two real processes on their own port band, driving submit / partial-RCPT /
   SIZE refusal / STARTTLS upgrade / implicit TLS / AUTH PLAIN / pipelined
   batch / DSN request / the §6.4 byte-equality invariant. Exit 2 if the port
   band is held; never a skip.
2. **Real-provider rows, release-verify** — `tools/mail_interop_real.sh` against
   **Gmail** (`smtp.gmail.com:587`, XOAUTH2), **Microsoft 365**
   (`smtp.office365.com:587`, XOAUTH2/OAUTHBEARER) and **Fastmail**
   (`smtp.fastmail.com:465`, implicit TLS, OAUTHBEARER), each row recording
   the negotiated TLS version, the advertised extension set, and the accepted
   `SIZE`. Every row reads **NOT YET VERIFIED** until measured, and the
   release-verify gate fails while any does — the S2 discipline (#1403).

## §10. Capabilities

Deny-by-default (`security.md` §2); the effect point raises
`cx-err:CXER0271` naming the missing capability.

- **`net`** — `submit`, `connect`, `send`, `reset`, `quit`, `serve`, `listen`,
  `accept-iter`, `exchange-delivery`, `respond`, `stop`. A bare `--allow-net`
  does **not** reach loopback or a private range (`net.md` §4.5), so a
  deployment submitting to an internal smarthost must scope the grant to it —
  and #1417's lane, which binds loopback, must scope it too.
- **Nothing else.** No `fs` (no spool — #1414's), no `random` (no
  `Message-ID`, no boundary — `email`'s and `mime`'s), no `time` (every clock
  value is `opts.now`), no `env`.
- Every verb in §3.4 and §3.5 requires **no capability at all**, which is the
  property §9.1's corpus depends on.

The capability is checked at the effect point and **before** pack availability,
so "may I reach the network" never varies with which packs a build includes —
the `oidc.md` §9 rule, inherited.

## §11. Cross-references

### §11.1. Which verb each `mail` intent (#1416) rides on

The ledger's agent-readiness principle requires this mapping to be written
down, so that "agents plug in" is a table and not a claim.

| #1416 intent | SMTP verb | Notes |
|---|---|---|
| `compose` | — | `email:build` only; nothing transport-side |
| `send` | `smtp:submit` (direct) or #1414's spool saga (queued) | the spool path is the default once #1414 lands; the direct path is what a single-user client uses |
| `reply` / `forward` | `email:reply` / `email:forward` → `smtp:submit` | threading is `email`'s |
| `schedule-send` | #1414's saga timer → `smtp:submit` | **not** `FUTURERELEASE` (§1.1) |
| `unsubscribe` | `smtp:submit` for a `mailto:` `List-Unsubscribe`; `http` for an HTTPS one | `email:list-unsubscribe` supplies the URIs |
| `triage` / `label` / `archive` / `snooze` / `search` / `rule-create` | — | IMAP/store side; see [`imap.md`](imap.md) §11.1 |
| — (inbound) | `smtp:serve`'s handler | the handler commits #1414's `mail/received` intent; the `[on kind=intent intent="mail/received" …]` binding is where a server-side agent attaches |

### §11.2. Modules

- [`email.md`](../stdlib/email.md) — the `[message]` element this
  module carries in both directions, `emit`/`parse`, and `parse-dsn` (§4.2).
  Its §1 former "transport is out of scope" sentence now names this module
  and [`imap.md`](imap.md) as the transports, amended in the graduation
  commit (RULED: 1085-a).
- [`net.md`](net.md) — §3.2 dial, §3.3 listen/accept,
  §3.6 TLS and `min-version`. Every socket fault is net's code, propagated.
- [`http.md`](http.md) — §3.5, the `serve` / `listen` /
  `accept-iter` / `respond` shape §3.6 mirrors.
- [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md) — **the credential value and the mechanism framing**
  §3.3 rides: §2's `[sasl-auth]`, §3.1's `initial-response`, §3.2's `step`,
  §3.3's `mechanisms` and its downgrade refusal, §6's `CXER5900–5999`. Created
  by R-SMTP-1 (a).
- [`oidc.md`](../stdlib/oidc.md) — where an OAUTHBEARER token comes
  from (`client-credentials`, `refresh`); §2.3's offline seam, the argument
  §2.1 reuses.
- [`crypto.md`](../stdlib/crypto.md) — §3.10, the JOSE stack under
  the token; no crypto is done in this module.
- [`saml.md`](../stdlib/saml.md) — the reader-bounds and
  attack-corpus-first discipline §5.2/§9 inherit.
- [`imap.md`](imap.md) — the other half of #1085; shares `sasl.md`, the purity
  split, the TLS opt-out discipline and #1417's two-process lane.
- [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) — #1414's saga substrate; the
  retries, compensation and dedup this module deliberately does not have.
- [`governance.md`](../process/governance.md) §9.6 — where
  `CXER5700–5799` is registered, with the implementation.
- `ledger/rulings_2026_09_11_email_world_class_agentic_1085.md` — RULED 1085-a.
- `ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md` — **RULED 1085-b**,
  R-SMTP-1 … R-SMTP-5, the five decisions §12 collects.
- Issues: **#1085** (this module, `imap` and `sasl`), #1413 (the mailbox
  store), #1414 (the delivery queue and relay, and the `mail/received`
  intent), #1415 (DKIM/SPF/DMARC/ARC, the `net:resolve` record types, and
  the MTA-STS policy fetch), #1416 (the `mail` XAP feature — the agent
  surface), #1417 (the mail interop lane and the provider matrix).

## §12. Rulings, collected

All five are **decided**. The record is
`ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md` (**RULED: 1085-b**,
Fable 2026-09-11 under the owner's delegation of 2026-09-09; the owner may
override on #1354). Nothing in this document is open.

| Id | Question | Decision | Where it is normative |
|---|---|---|---|
| R-SMTP-1 | Where does SASL live? | **(a)** a shared `cx-stdlib/sasl` — one registry, one framing, one `[sasl-auth]`; the per-module auth element deleted | §3.3, and [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md) |
| R-SMTP-2 | Per-`RCPT` verdict, or end-of-`DATA` only? | **(a)** an optional `opts.rcpt-handler` — additive, and the only refusal that generates no backscatter | §3.6 |
| R-SMTP-3 | Is `BDAT` in v1? | **(a)** the server accepts it, the client never sends it. **Revisit trigger:** a line over 998 octets that must be sent, or a smarthost refusing `DATA` | §1.1, §4.4 |
| R-SMTP-4 | UTF-8 message, no `SMTPUTF8`? | **(a)** refuse `CXER5712` before sending — the module never modifies a message, so DKIM survives | §4.5, §6.4 |
| R-SMTP-5 | Client URL schemes? | **(a)** `smtp://`/`smtps://` for the client, net transport URLs for the bind — the `http.md` split | §3.6, §6.1 |

`imap.md` §12 collects the five `R-IMAP-*` decisions of the same record, and
R-SMTP-1 and R-SMTP-5 appear there too because both halves of #1085 obey them.

## §13. Integration map — what `smtp` owes each module, and what it refuses

[`composition.md`](composition.md) §2 is the authority for every row below; this
table restates its `smtp` rows from this side and introduces no seam of its own.

| Module | What it may take from `smtp` | What it must NOT do |
|---|---|---|
| [`connector`](connector.md) | the SESSION and the submission behind a `kind=smtp` gateway (S-39): `send` and `submit` as the bytes one delivery is made of, the `[envelope]` that is independent of the message's headers (§2.4), the `[smtp-reply]` the kit's 4xx/5xx classification reads, the `EHLO` answer its discovery and its ingest share, and this page's `CXER5700–CXER5714` re-raised unchanged — §5.3's line-ending strictness among them, which is the one place where a second opinion would BE the vulnerability | walk, retry, budget, record, confine or wait — every one of those is the kit's, once; own a send queue or a cadence; know that a connector exists |
| [`email`](../stdlib/email.md) | the message, in both directions, and nothing else (§2.3) | derive an envelope from a message's headers — that is how a `Bcc` leaks (§2.4) |
