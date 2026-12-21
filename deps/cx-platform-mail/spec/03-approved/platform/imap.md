# `cx-platform/imap` — IMAP4rev2 client and mailbox server core

```cx
[module-meta name=imap ring=2 tier=A status=current
  [standard ref='RFC 9051' title='Internet Message Access Protocol (IMAP) — Version 4rev2']
  [standard ref='RFC 3501' title='IMAP4rev1 (the compatibility wire dialect only)']
  [standard ref='RFC 2177' title='IMAP4 IDLE command']
  [standard ref='RFC 7162' title='IMAP Extensions: Quick Flag Changes Resynchronization (CONDSTORE) and Quick Mailbox Resynchronization (QRESYNC)']
  [standard ref='RFC 7888' title='IMAP4 Non-synchronizing Literals (LITERAL-)']
  [standard ref='RFC 6855' title='IMAP Support for UTF-8 (UTF8=ACCEPT)']
  [standard ref='RFC 4959' title='IMAP Extension for SASL Initial Client Response (SASL-IR)']
  [standard ref='RFC 7628' title='A Set of SASL Mechanisms for OAuth (OAUTHBEARER)']
  [standard ref='RFC 4315' title='IMAP UIDPLUS extension']
  [standard ref='RFC 5256' title='IMAP SORT and THREAD extensions (reference only — see §1.1)']
  [standard ref='RFC 6154' title='IMAP LIST extension for Special-Use mailboxes']]
```

**Status:** Approved 2026-09-11 (G3 delegated to Fable by the owner
2026-09-09; the owner may send it back on #1354). `status=current` since the
implementation landed 2026-09-11 (RULED: 1085-a, 1085-b). Authored 2026-09-11
for Lane M item M1 (#1085); recorded before any implementation.

This document is the design the steward implements against. Its five open
choices — R-IMAP-1 … R-IMAP-5 — and the two `smtp.md` rulings that bind both
halves (R-SMTP-1, R-SMTP-5) were **all decided by RULED: 1085-b**
(`ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md`); every one of them is
now normative text at the point it was asked, and §12 collects them. It amends
no approved specification.

Siblings: [`smtp.md`](smtp.md), the other half of #1085, and
[`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md), the shared mechanism registry R-SMTP-1 (a) created. The
three share a purity split, an attack-corpus-first discipline, the TLS
opt-out discipline and #1417's two-process lane.

---

## §1. Scope

`cx-platform/imap` is **both halves of IMAP4rev2**: the client an agent or a
human client reads a mailbox with, and the server core a CX process serves a
mailbox from. The messages it moves are
[`cx-stdlib/email`](../stdlib/email.md)'s `[message]` elements —
one message shape, never a second. The mailbox it serves *from* is **#1413's**
store-backed model (UID / UIDVALIDITY / MODSEQ / flags / threading / search
index over the `store` S6 seam); this module owns the **protocol**, and #1413
owns the **state**. The seam between them is §3.6's store contract, and it is
named rather than absorbed.

**RFC 9051 (IMAP4rev2), not RFC 3501 (IMAP4rev1)** — this is on the
world-class bar and it is a statement about what this module *implements*.
What it *speaks* to a server that offers only rev1 is §5.6's thin enumerated
wire shim, which keeps rev2 as the single internal vocabulary
(RULED: 1085-b, R-IMAP-1 (a)).

Why rev2 rather than "rev1 plus the extensions everybody uses": rev1 plus
extensions is a negotiation matrix, and a client that must ask "does this
server have MOVE, UIDPLUS, ESEARCH, LIST-EXTENDED, SPECIAL-USE, LITERAL-…"
has twelve code paths and tests three of them. rev2 folds all of those in as
*mandatory*, so the vocabulary is fixed and the only variable is the wire
dialect.

### §1.1. What is out of v1, and why

Every deferral names its revisit trigger.

- **The mailbox state itself** — #1413. No UID allocation policy, no flag
  storage, no threading algorithm, no search index lives here. §3.6's handler
  contract is the whole seam. **Revisit trigger:** none — permanent.
- **Delivery into the mailbox** — #1414. An IMAP server does not receive mail;
  `smtp:serve`'s handler does, and #1414's queue writes the store. This module
  learns about it through §3.7's `notify`. **Revisit trigger:** none —
  permanent.
- **`SORT` and `THREAD` (RFC 5256)** — server-side sorting and threading are
  computations over the store, and #1413 owns threading (`email.md` §5's
  materials). This module would only be the wire form. **Revisit trigger:**
  #1413 landing a thread index plus a client that cannot sort locally — a
  mobile face over a 200 000-message mailbox is the realistic one.
- **`NOTIFY` (RFC 5465) and server-side filtering** — `IDLE` covers the
  selected mailbox, which is what a client and an agent need; `NOTIFY` extends
  push across mailboxes. **Revisit trigger:** #1416's agent surface wanting
  push on a mailbox it has not selected (a triage agent watching Inbox while
  working in Archive).
- **`OBJECTID` (RFC 8474), `REPLACE` (RFC 8508), `SAVEDATE` (RFC 8514),
  `PREVIEW` (RFC 8970), `METADATA` (RFC 5464), `ACL` (RFC 4314),
  `QUOTA` (RFC 9208), `COMPRESS` (RFC 4978)** — no consumer. Authority is
  `authz`'s in this platform (#1416's PEP), not `ACL`'s; a preview is a fold
  over the store. **Revisit trigger, `ACL`/`QUOTA`:** a deployment serving
  mailboxes to a third-party client that manages sharing through IMAP rather
  than through our own surface. **Revisit trigger, `COMPRESS`:** a measured
  bandwidth problem on the mobile face.
- **`BINARY` `APPEND`/`FETCH` of literal8** — rev2 mandates `BINARY` *fetch*
  of a decoded section, which is in; `APPEND` of a `literal8` is not, because
  `email:emit` produces MIME-encoded octets and there is nothing to send
  binary. **Revisit trigger:** a client that appends binary-clean.
- **`UTF8=ONLY`, and IMAP over QUIC** — no consumer, no standard respectively.
- **IMAP as a *relay* into another server** — there is no proxying verb, the
  way `smtp.md` has no relay verb, and for the same reason.

### §1.2. Permanently refused

- **`LOGIN` over an unprotected connection** — `CXER5806`, both halves, under
  every TLS setting (the `smtp.md` §1.2 rule, identically). RFC 9051 §4 and
  RFC 8314 both require it; this module does not make it configurable.
- **`AUTHENTICATE CRAM-MD5` / `DIGEST-MD5` / `NTLM` / `GSSAPI`** —
  `CXER5809`. Same reasoning as `smtp.md` §1.2: CRAM-MD5 requires a
  reversible server-side secret. PLAIN and OAUTHBEARER/XOAUTH2 over TLS cover
  every provider in #1417's matrix. The refusal itself is the registry's —
  [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md) §5's `CXER5901`, carried here as `[cause]` (§8) — so it
  is decided once for both transports rather than twice.
- **`LSUB`, `CHECK`, and the `\Recent` flag with its `RECENT` response** —
  removed by RFC 9051. The server never emits them; §5.5 states what the
  client does when a rev1 server does (tolerate and discard).
- **Synchronizing literals from *our client*** — we always send `LITERAL-`
  non-synchronizing literals (RFC 7888, ≤ 4096 octets) or fall back to a
  synchronizing literal only when the server advertises neither `LITERAL+` nor
  `LITERAL-`. The server half accepts all three forms, because senders exist.
- **Unbounded literals** — `CXER5811`. A literal length is an allocation
  primitive and every bound in §5.3 is enforced **before** the octets are read,
  not after.
- **TLS below 1.2** — inherited from `net.md` §3.6.

## §2. Conceptual model

### §2.1. One grammar, two drivers — the same split as `smtp`

IMAP is a tagged-command protocol with untagged server data that can arrive at
any time, plus literals that make it *not* line-oriented. The split is
`smtp.md` §2.1's, verbatim in shape:

```
                pure                                impure
  ┌──────────────────────────────────┐   ┌───────────────────────────┐
  │ parse-response · format-command  │   │ connect · logout          │ client
  │ parse-bodystructure              │◄──┤ select · fetch · search   │
  │ sequence-set · search-query      │   │ store · move · sync · idle│
  │ mailbox-encode / -decode         │   ├───────────────────────────┤
  │ server-init · server-step        │◄──┤ serve · listen            │ server
  └──────────────────────────────────┘   │ accept-iter · respond     │
                                         │ notify · stop             │
                                         └───────────────────────────┘
```

The whole of §9's attack corpus — literal bombs, unterminated literals, tag
confusion, sequence-set explosions, malformed `BODYSTRUCTURE` — is a `bytes`
argument to `parse-response` or `server-step`, **with no socket, no port and
no capability**. That is the property that lets the corpus be written first.

### §2.2. Values

```
[imap-policy tls=:required max-literal-bytes=… max-line-bytes=… max-set-cardinality=…
             max-commands=… max-errors=… max-untagged-queue=… …]
[imap-caps rev2=true [cap "IMAP4rev2"] [cap "CONDSTORE"] [cap "QRESYNC"]
           [cap "AUTH=OAUTHBEARER"] [cap "LITERAL-"] [cap "UTF8=ACCEPT"] …]
[sasl-auth mechanism=:oauthbearer authcid="…" token="…" host="…" port=…]  ; sasl.md §2
[mailbox name="INBOX" [attr "\\HasNoChildren"] [attr "\\Inbox"] delimiter="/"
         uidvalidity=… uidnext=… highest-modseq=… exists=… size=…
         [flag "\\Seen"] [permanent-flag "\\*"]]
[sync-state mailbox="INBOX" uidvalidity=… uidnext=… modseq=…]
[changes [vanished uid=…] … [changed uid=… modseq=… [flag "\\Seen"] …] … [sync-state …]]
[msg uid=… modseq=… [flag "\\Seen"] [flag "$label-work"] internal-date=… size=…
     [envelope …] [bodystructure …] [message …]]
[bodystructure type="multipart" subtype="mixed"
  [part section="1" type="text" subtype="plain" encoding="quoted-printable" size=… lines=…]
  [part section="2" type="application" subtype="pdf" size=… [param name="name" value="…"]]]
[search [and [from "acme.com"] [since "2026-09-01"] [not [flag "\\Seen"]]]]
[imap-response tag="A003" status=:ok code=:appenduid [text "…"] [data …]]
```

### §2.3. UIDs, not sequence numbers

A message is addressed by `(UIDVALIDITY, UID)` — a pair that is stable for the
life of the mailbox — and a `MODSEQ` orders changes to it. Sequence numbers are
positional, they renumber on every `EXPUNGE`, and the renumbering race is the
oldest bug class in IMAP clients: an agent that computed a sequence set,
received an untagged `EXPUNGE`, and then acted on the set has acted on the
wrong messages. The **client surface is therefore UID-only**, while the
**server half speaks both** because the protocol requires it — §5.6 states it
normatively (RULED: 1085-b, R-IMAP-4 (a)).

### §2.4. The mailbox is a value the client can resynchronize to

`[sync-state mailbox= uidvalidity= uidnext= modseq=]` is small, serializable,
and is the *entire* thing an agent must persist between runs. `sync` (§3.4)
takes one and returns the changes plus the next one — and with **no** state at
all it returns a *baseline*: the next state and no changes, so a first run
costs one `SELECT` rather than a whole mailbox (§3.4). This is CONDSTORE/QRESYNC
(RFC 7162) expressed as a value rather than as a protocol dance, and it is the
single most important verb in this module for the agent story: without it, a
triage agent's only options are "re-fetch everything" or "trust a local cache
with no invalidation".

A `UIDVALIDITY` change invalidates the state, and `sync` says so
(`CXER5813`) rather than returning changes computed against a mailbox that no
longer exists. That refusal *is* the safety property.

### §2.5. What a parsed message is

`[$imap:fetch]` with a `BODY[]` item yields an `[msg]` carrying
`[message …]` — parsed by `[$email:parse]`, the same element `smtp:serve`'s
handler receives and the same element `email:build` produces. There is no
IMAP message shape. A `FETCH` of `BODYSTRUCTURE` alone yields
`[bodystructure]` with no `[message]`, because that is the point of
`BODYSTRUCTURE`: to decide what to download without downloading it.

## §3. Public function surface

### §3.1. Client — connection and authentication

```
[?def connect      scope=public impure [returns element] ($url::string $auth::element $opts::map {}) ...]
[?def logout       scope=public impure [returns null]    ($session::element) ...]
[?def capabilities scope=public pure   [returns element] ($session::element) ...]
```

`connect` is a composite for the reason `oidc:begin`/`complete` and
`smtp:submit` are (`oidc.md` §2.1): the forgettable steps are the dangerous
ones. It performs, in order:

1. dial — implicit TLS on `imaps://` (993), cleartext then `STARTTLS` on
   `imap://` (143), per §6;
2. read the greeting; a `* BYE` greeting is the server refusing and is
   surfaced verbatim, and a `* PREAUTH` greeting on an unprotected connection
   is **refused** (`CXER5806`) — a pre-authenticated cleartext session is an
   authentication the client never performed;
3. `CAPABILITY` (or the greeting's capability code);
4. `STARTTLS` + a **second** `CAPABILITY`, per §6.2;
5. `AUTHENTICATE` with §3.2's mechanism selection and a SASL-IR initial
   response (RFC 4959), or `LOGIN` only when the server offers no
   `AUTHENTICATE` mechanism we accept **and** the connection is protected;
6. `ENABLE IMAP4rev2` — and `CONDSTORE` / `QRESYNC` / `UTF8=ACCEPT` when
   advertised — because rev2 behavior is **opt-in** on the wire (RFC 9051
   §6.3.1) and a client that skips `ENABLE` gets rev1 semantics from a rev2
   server and does not notice.

**`$auth` is required here**, and that is the one place this module's shape
differs from `smtp:connect`'s, whose `$auth` is optional (`smtp.md` §3.1).
SMTP has an unauthenticated delivery path — MX-to-MX on port 25 — and IMAP
has none: every command past `CAPABILITY` / `NOOP` / `LOGOUT` needs the
authenticated state (§5.1), and the one greeting that would hand a client that
state without a credential, `* PREAUTH`, is refused on an unprotected
connection (step 2). A `connect` with no credential would therefore be a
session with nothing it may do.

There is deliberately **no `starttls` verb, no `login` verb and no `enable`
verb**: each would be a step a caller can forget, and forgetting any of the
three is a silent downgrade. `capabilities` is **pure** — the `[imap-caps]`
was read at step 3/4 and lives on the session value.

`logout` sends `LOGOUT`, reads the `* BYE`, and closes. A session dropped
without `LOGOUT` costs the server a timeout slot, and on a provider that
counts them it costs the account.

### §3.2. Client — authentication rides `[sasl-auth]`

**The credential and the framing are [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md)'s, not this
module's** (**R-SMTP-1 (a)**, RULED: 1085-b). This module defines no
authentication element of its own: `$auth` is a `[sasl-auth …]`
(`sasl.md` §2), the RFC 4959 SASL-IR initial response is
`[$sasl:initial-response $auth]`, and each `+ ` continuation is answered by
`[$sasl:step $auth $challenge]`. The `AUTHENTICATE <MECH> <initial-response>`
line and its continuations are this module's; the octets inside them are not,
and they are byte-identical to the ones `smtp.md` §3.3 sends for the same
credential — `sasl.md` §7.3 pins exactly that.

```cx
[sasl-auth mechanism=:oauthbearer authcid="…" token="…" host="…" port=…]
```

The token comes from the `oidc` stack (`oidc:client-credentials` for a
machine, `oidc:refresh` for a delegated mailbox, the RFC 8628 device-code
grant scheduled on #1409 for a browserless agent); neither this module nor
`sasl` mints, refreshes, caches or introspects one.

**What stays here is IMAP-side policy, and only that:**

- **Where the mechanism list comes from** — the `AUTH=…` entries of the
  `[imap-caps]` read from the *post-`STARTTLS`* `CAPABILITY` (§5.1), never the
  pre-upgrade one.
- **The choice itself is `[$sasl:mechanisms $advertised $auth]`**
  (`sasl.md` §3.3) — deterministic, strongest-first within the credential's
  class (`OAUTHBEARER` > `XOAUTH2`, `PLAIN` > `LOGIN`) and **never across
  classes**. `opts.mechanism` pins one exactly by setting the credential's
  `mechanism=`; an unadvertised pin, or a bearer credential against a server
  offering only password mechanisms, is `sasl`'s `CXER5901` surfacing as this
  module's `CXER5809` with it as `[cause]` (§8) — never a fall-back.
- **`LOGIN` is the last resort, and only on a protected connection** — the
  IMAP `LOGIN` *command* (not the `LOGIN` SASL mechanism) is used only when
  the server offers no `AUTHENTICATE` mechanism we accept, per §3.1 step 5,
  and never in cleartext under any `tls=` setting (§1.2). That refusal is this
  module's, because `sasl` cannot see a connection (`sasl.md` §5).
- **`max-auth-attempts`** (§5.3) is the server half's brute-force wall and is
  likewise IMAP's, not the registry's.

A failed `AUTHENTICATE` surfaces the server's own `NO`/`BAD` text and, when
present, the RFC 7628 `OAUTHBEARER` JSON failure detail — which reaches the
caller as `sasl`'s `CXER5903` riding `CXER5808` as `[cause]`
(`sasl.md` §3.2) — because "token expired, refresh and retry" and "wrong
scope, re-consent" are different answers and only the server knows which.

### §3.3. Client — mailboxes

```
[?def list      scope=public impure [returns [sequence element]] ($session::element $pattern::string $opts::map {}) ...]
[?def select    scope=public impure [returns element]            ($session::element $mailbox::string $opts::map {}) ...]
[?def unselect  scope=public impure [returns null]               ($session::element) ...]
[?def status    scope=public impure [returns element]            ($session::element $mailbox::string $opts::map {}) ...]
[?def create    scope=public impure [returns element]            ($session::element $mailbox::string $opts::map {}) ...]
[?def delete    scope=public impure [returns null]               ($session::element $mailbox::string) ...]
[?def rename    scope=public impure [returns null]               ($session::element $from::string $to::string) ...]
[?def subscribe scope=public impure [returns null]               ($session::element $mailbox::string $opts::map {}) ...]
```

`list` is rev2's `LIST` with `LIST-EXTENDED` and `LIST-STATUS` folded in:
`opts.subscribed` selects subscriptions (rev2 removed `LSUB`),
`opts.special-use` requests `\Drafts` / `\Sent` / `\Junk` / `\Trash` /
`\Archive` / `\All` / `\Flagged` attributes (RFC 6154), and `opts.status`
names `STATUS` items returned in the same round trip. Special-use attributes
are how an agent finds the Trash folder without guessing its name in the user's
language, which is a real failure mode of naive mail agents.

`select` returns `[mailbox …]` carrying `uidvalidity`, `uidnext`,
`highest-modseq`, `exists`, the applicable flags and the permanent flags.
`opts.read-only` issues `EXAMINE` — a distinction an agent under a
"may read, may not modify" grant (#1416's policy ladder) should be *structurally*
held to, not merely trusted with. `opts.qresync` supplies a `[sync-state]` and
turns the `SELECT` into the QRESYNC form; `sync` (§3.4) is the composite that
does this properly and is the supported path.

`unselect` is rev2's `UNSELECT`: leave the mailbox **without** the implicit
expunge `CLOSE` performs. There is no `close` verb, because `CLOSE`'s implicit
"and permanently delete everything flagged `\Deleted`" is the most surprising
side effect in IMAP and no verb of ours will carry it silently. Expunging is
`expunge`, which says so in its name.

`delete` and `rename` are the destructive pair; note that under #1416 they sit
behind the PEP as intents, and an agent granted `label` is not granted
`delete`. Nothing here weakens that: this module has no notion of authority at
all, which is the point — authority is `authz`'s, once, in one place.

### §3.4. Client — messages

```
[?def fetch   scope=public impure [returns [iterator element]] ($session::element $uids::element $items::element $opts::map {}) ...]
[?def search  scope=public impure [returns element]            ($session::element $query::element $opts::map {}) ...]
[?def store   scope=public impure [returns [sequence element]] ($session::element $uids::element $op::element $opts::map {}) ...]
[?def copy    scope=public impure [returns element]            ($session::element $uids::element $mailbox::string $opts::map {}) ...]
[?def move    scope=public impure [returns element]            ($session::element $uids::element $mailbox::string $opts::map {}) ...]
[?def expunge scope=public impure [returns [sequence int]]     ($session::element $opts::map {}) ...]
[?def append  scope=public impure [returns element]            ($session::element $mailbox::string $msg $opts::map {}) ...]
[?def sync    scope=public impure [returns element]            ($session::element $state::element {} $opts::map {}) ...]
[?def idle    scope=public impure [returns [iterator element]] ($session::element $opts::map {}) ...]
[?def noop    scope=public impure [returns [sequence element]] ($session::element) ...]
```

`fetch` takes a `[uid-set]` (§3.5) and an `[items]` element naming what to
retrieve: `:envelope`, `:flags`, `:internal-date`, `:size`, `:bodystructure`,
`:uid`, `:modseq`, a whole message `[body]`, a section
`[body section="2.1"]`, a **partial** `[body section="1" offset=0 length=65536]`
(RFC 9051 §6.4.5's `<p.n>`), a header subset
`[body section="HEADER.FIELDS" [field "Subject"] [field "From"]]`, and
`[binary section="2"]` for rev2's decoded fetch. `opts.peek` uses
`BODY.PEEK[…]` and is the **default** — a fetch that silently sets `\Seen` is
the single most-complained-about bug in mail agents, and an agent triaging an
inbox must not mark it read as a side effect of looking. `opts.changed-since`
supplies a `MODSEQ` (CONDSTORE).

It returns an **iterator** because a `FETCH 1:*` over a large mailbox is
unbounded server data, and materializing it is how a client is OOM-killed by
its own mailbox.

**A body section comes back in memory, as `bytes` on the `[msg]`, bounded by
`policy.max-fetch-bytes` (default 64 MiB, mirroring `net`'s `read-all`
default); over the bound the fetch refuses `CXER5811`** (**R-IMAP-5 (a)**,
RULED: 1085-b). There is no stream handle.

It keeps every verb a function of values, which §7's first agent obligation
requires and which is what lets a fetch be replayed from a fixture at all; a
stream handle would introduce a second lifetime to manage inside an iterator
that already has one. Nothing is lost: `[body section="…" offset= length=]`
(RFC 9051 §6.4.5's `<p.n>`) is the standard, portable answer to an attachment
larger than the bound, so the capability is not removed — only made explicit,
at the one place where a size bomb lands.

**Revisit trigger:** a deployment whose working set is legitimately larger
than memory — a mail-archive exporter is the realistic one, and it belongs in
#1414's tooling anyway.

`search` returns rev2's `ESEARCH` result — `[search-result [uid …] … min= max=
count= modseq=]` — and takes a `[search …]` **AST**, not a string (§3.5).
`opts.save` uses `SEARCHRES` (`$`) so a search result can feed a `store` or a
`move` without the UIDs making a round trip through the client; that is both
faster and race-free, since the server evaluates the set atomically with the
command.

`store` takes `[flags-add …]` / `[flags-remove …]` / `[flags-set …]` and
`opts.unchanged-since` (CONDSTORE's conditional store, which is how two agents
editing one mailbox do not clobber each other — the failed UIDs come back in
the result rather than being silently overwritten).

`move` is rev2's atomic `MOVE`. There is no copy-then-store-`\Deleted`-then-
expunge fallback in this module against a server without it: that sequence is
not atomic, it loses messages on a disconnect, and a "move" verb that
sometimes duplicates and sometimes deletes is worse than a refusal
(`CXER5810`). Real rev1 servers in #1417's matrix all have `MOVE`.

`append` takes an `[message]` or `bytes` (the `bytes` path for the same
DKIM-preserving reason as `smtp.md` §2.3), plus `opts.flags` and
`opts.internal-date`, and returns UIDPLUS's `[appenduid uidvalidity= uid=]` —
so the caller knows what it just created without searching for it.

**`sync` is the agent verb.** Given a `[sync-state]` from the last run it
issues `SELECT … (QRESYNC (…))` plus `FETCH … (CHANGEDSINCE … VANISHED)` and
returns

```
[changes [vanished uid=…] … [changed uid=… modseq=… [flag …] …] … [sync-state …]]
```

— everything that happened since, and the state to persist for next time. On a
`UIDVALIDITY` change it refuses `CXER5813` (§2.4). Against a server without
QRESYNC it degrades to a CONDSTORE `FETCH 1:* (FLAGS) (CHANGEDSINCE …)` plus a
UID-set difference for vanished messages, and the returned `[changes]` carries
`degraded=true` so the caller knows the vanished set was computed rather than
reported.

**A first run establishes a baseline; it does not materialize the mailbox.**
When `$state` is absent or empty — the first run of an agent against a mailbox
it has never seen — `sync` performs **only** `SELECT … (QRESYNC …)` /
`(CONDSTORE)` and returns

```
[changes [sync-state mailbox= uidvalidity= uidnext= modseq=]]
```

with **no `[changed]` and no `[vanished]` children at all**. It is a baseline:
the state to persist, and the statement that nothing is known to have changed
*since* it. The caller lists what is already in the mailbox through `fetch`
(§3.4), whose iterator is bounded by construction and whose `[items]` decide
how much of each message comes back — which is the only way a 200 000-message
mailbox is read without the read being a size bomb.

The alternative — a first `sync` that returns every message as a `[changed]`
— would make the *size of a return value* depend on the size of a mailbox, and
would do it on exactly the call an agent makes first and least defensively. It
would also make the verb mean two different things: "what changed" on every
run but the first, and "everything there is" on that one.

**A `[changes]` value is therefore bounded by the store's change volume since
the state, never by mailbox size**, and the bound is named on both sides:
`max-untagged-queue` (§5.3, default `4096`) caps what the *server* half will
queue for a client that is not reading, and **`policy.max-sync-changes`
(default `100000`, `CXER5811`)** caps what the *client* half will accumulate
from one `sync` — a server that answers a `CHANGEDSINCE` with more changed
UIDs than that is refused rather than materialized, and the caller's answer is
to discard its state and take a fresh baseline, which is the same move
`CXER5813` already asks of it.

`idle` (RFC 2177) returns an iterator of untagged updates and re-issues
`DONE`/`IDLE` before the 29-minute limit RFC 2177 §3 advises. The period is
`opts.reissue`, default `25m` — 25 rather than 29 leaves room for a slow round
trip on a loaded link — and it is an opt rather than a constant for two
reasons: the re-issue can then be **measured on a wire** at a short period
instead of asserted from the source, and a deployment behind a middlebox with
a shorter idle cut can shorten it. The iterator terminates on `unselect`,
`logout`, or the caller dropping it.

`noop` is the poll for a caller that will not hold a connection idle; it
returns the untagged updates that had queued.

### §3.5. Client — the pure codec

```
[?def parse-response      scope=public pure [returns element] ($octets::bytes) ...]
[?def format-command      scope=public pure [returns bytes]   ($tag::string $verb::string $args::element $opts::map {}) ...]
[?def parse-bodystructure scope=public pure [returns element] ($resp::element) ...]
[?def sequence-set        scope=public pure [returns element] ($spec::string) ...]
[?def format-sequence-set scope=public pure [returns string]  ($set::element) ...]
[?def search-query        scope=public pure [returns element] ($q::map) ...]
[?def mailbox-encode      scope=public pure [returns string]  ($name::string $opts::map {}) ...]
[?def mailbox-decode      scope=public pure [returns string]  ($wire::string $opts::map {}) ...]
```

`parse-response` reads one complete server response — tagged or untagged,
literals included — from octets, and yields the absence channel on a partial
feed rather than guessing. Its refusals are §8's, one per class, because "the
server sent a malformed `BODYSTRUCTURE`" and "the server said `NO`" are
different facts.

`sequence-set` / `format-sequence-set` are an inverse pair and they are public
for the same reason `smtp:dot-stuff` is: the sequence-set grammar is one of the
two places (with literals) where an IMAP implementation is attacked.
`sequence-set` **refuses**, before expansion: a range whose low exceeds its
high, a `*` in a UID set where the caller's context forbids it, a set whose
expanded cardinality exceeds `policy.max-set-cardinality` (default `100000`),
and a set whose *textual* length exceeds `policy.max-set-bytes` (default
`8192`). `1:4294967295` is refused by cardinality, not expanded and then
counted — which is the whole defense, since expanding it is the attack.

`search-query` builds a `[search …]` AST from a map, and `format-command`
renders it. A **string** query is not accepted anywhere in this module: a
string search key composed from user input is IMAP's injection vector (a
literal or a quoted-string break lets the caller append commands), and the
cure is the same one `scim` applies to filters (`scim.md` §2.2 — "a filter and
a path are elements, because they are trees"). Every string that reaches the
wire from an AST leaf is quoted or sent as a literal by `format-command`; it is
never concatenated.

`mailbox-encode` / `mailbox-decode` convert between a CX string and the wire
form: **UTF-8 directly** when `UTF8=ACCEPT` was enabled (rev2's default), and
modified UTF-7 (RFC 3501 §5.1.3) only for a rev1 server that did not enable it.
They refuse a name containing `CR`, `LF`, `NUL`, or the `%`/`*` wildcards
outside a `list` pattern (`CXER5802`) — the CRLF-injection-in-a-mailbox-name
class, which reaches a `CREATE`, a `Received:`-equivalent log line, and a
`LIST` response.

### §3.6. Server — the pure state machine and the store contract

```
[?def server-init scope=public pure [returns element] ($policy::element $opts::map {}) ...]
[?def server-step scope=public pure [returns element] ($state::element $octets::bytes) ...]
```

`server-step` consumes octets and returns

```
[imap-step [state …] [write …] [op …] action=:continue|:upgrade-tls|:close]
```

— the new connection state, the octets to write, an `[op]` when the command
needs the mailbox store to answer, and the one action a pure function cannot
perform. Command grammar, tag discipline, literal bounds, sequence-set bounds,
state ordering (§5.1) and the untagged-data rules are all properties of *this*
function, which is what makes §9's corpus offline and complete.

**`DONE` ends an `IDLE` (RFC 9051 §6.3.13).** It carries no tag, so the fold
reads it before the tag scan and completes the `IDLE` command's own tag —
`A3 IDLE` → `+ idling` → `DONE` → `A3 OK IDLE terminated` — clearing `idling`,
which returns the connection to §3.7's `read-timeout`, and leaving the session
otherwise untouched. A `DONE` arriving outside an `IDLE` completes nothing and
is `BAD` (`CXER5802`).

#### The store contract is a store-OPERATION contract (RULED: 1085-b, R-IMAP-2 (b))

**The handler #1413 implements is a named-operation contract, `[op …]` in and
a value out, and this module renders every wire byte:**

```cx
[op kind=:fetch mailbox="INBOX" changed-since=… [uid-set …] [items …]]
[op kind=:store …]      [op kind=:search [search …]]     [op kind=:append …]
[op kind=:expunge …]    [op kind=:list …]                [op kind=:select …]
[op kind=:create …]     [op kind=:delete …]              [op kind=:rename …]     [op kind=:subscribe …]
[op kind=:authenticate [sasl-auth …]]
```

It is the split 1085-a already drew — *"this module owns the protocol, #1413
owns the state"* — made concrete. The alternative, a low-level
`[imap-command] → [imap-response]` handler, would hand every store
implementation the job of emitting `BODYSTRUCTURE` and framing literals
itself: the exact duplication this module exists to prevent. Keeping the wire
renderer **singular** is also what makes #1417's two-process lane meaningful,
since every byte our server emits then came from one place, and it is what
makes #1413 implementable and gradable as pure functions over `store`
documents with no IMAP knowledge at all.

There is deliberately **no escape hatch** to a raw command handler in v1. One
can be added later if an operation turns out to be unexpressible — adding it
is additive, and removing it would not be.

`serve` calls the handler with each `[op]` and the handler answers
`[op-result …]` or an `[err]`; an `[err]` becomes a tagged `NO` with the store's
own code as text, and a *panic* becomes a tagged `NO` stamped `CXER5814` with
the operation not performed — never a `BAD`, because `BAD` tells the client its
command was malformed and invites it to retry differently, which is a lie when
the fault is ours.

### §3.7. Server — the serve loop and push

```
[?def serve       scope=public impure [returns element]            ($url::string $handler $opts::map {}) ...]
[?def listen      scope=public impure [returns element]            ($url::string $opts::map {}) ...]
[?def accept-iter scope=public impure [returns [iterator element]] ($server::element) ...]
[?def exchange-op scope=public impure [returns element]            ($exchange::element) ...]
[?def respond     scope=public impure [returns null]               ($exchange::element $result::element) ...]
[?def notify      scope=public impure [returns null]               ($server::element $event::element) ...]
[?def stop        scope=public impure [returns null]               ($server::element) ...]
```

Shaped as [`http.md`](http.md) §3.5 and `smtp.md` §3.6,
for the same reason: one server idiom on this platform. Bind URLs are **net
transport URLs** — `tls://0.0.0.0:993` for implicit TLS, `tcp://0.0.0.0:143`
for STARTTLS; a `tls://` bind requires `opts.tls` with `cert`/`key`
(`net.md` §3.6, `CXER4514`), and so does a `tcp://` bind whose policy is not
`tls=:none`, because that listener advertises `STARTTLS` and the upgrade
presents the same identity — without it the bind is refused `CXER5806`
(RULED: 1421-a).

**`notify` is the push seam, and it is named here so #1414 has something to
call.** When the delivery queue writes a message into a mailbox — or when any
other writer changes it — it calls
`[$imap:notify $server [mailbox-changed name="INBOX" uidnext=… highest-modseq=…]]`,
and every session that has that mailbox selected receives untagged `EXISTS` /
`FETCH` / `VANISHED` data: immediately if it is in `IDLE`, at its next command
otherwise. This module does not poll the store, does not subscribe to it, and
does not know it is a `store` at all. The alternative — an IMAP server that
polls — is the design that makes IDLE useless and the store hot.

`opts`:

| Key | Default | Why |
|---|---|---|
| `policy` | §5.3 defaults | every bound in one value |
| `read-timeout` | `30m` | RFC 9051 §5.4: a server MUST NOT time out an authenticated session in under 30 minutes |
| `idle-timeout` | `29m` | under the RFC 2177 §3 advisory, so we end the `IDLE` rather than the peer ending the session |
| `pre-auth-timeout` | `1m` | an unauthenticated session gets no 30-minute grace |
| `grace-period` | `30s` | drain for `stop` |
| `max-connections` | `1000` | `http.md`'s lock |
| `max-connections-per-user` | `10` | §5.4 |
| `block` | `false` | as `http:serve` |
| `tls` | — | required for `tls://`; `cert`/`key` for `STARTTLS` on `tcp://` |

`stop` drains: selected sessions are sent `* BYE Server shutting down` and
closed after the grace period, which is the orderly IMAP shutdown and lets a
client reconnect rather than treating the drop as an error.

#### Which timeout governs, and what a timed-out peer is told

The three timeouts are not three budgets running at once: exactly one governs
a served connection at any moment, and **which one is a property of the
session state the fold last reported**:

| The session is | The budget is |
|---|---|
| `idling` | `idle-timeout` |
| `greeting` or `not-authenticated` | `pre-auth-timeout` |
| `authenticated` or `selected` | `read-timeout` |

`idle-timeout` is **clamped to 29 minutes**: RFC 2177 §3's advisory is a
ceiling, not a target, and a server that lets an `IDLE` stand longer than that
has handed the peer the job of ending the session — the drop this opt exists
to avoid. A longer configured value is clamped rather than refused, because a
deployment that asked for an hour wants a long `IDLE`, not a dead bind.

The budget is armed **per command, not per read**. A peer that trickles one
octet just inside each budget would otherwise renew its grace forever, which
is exactly the "a command not completed in time" case this section is about;
so the deadline is re-armed only when a fold left no partial command in the
session buffer.

A lapsed budget closes the connection with an **untagged `BYE` naming the opt
that lapsed** — RFC 9051 §5.4's own wording:

```
* BYE Autologout; no command completed within read-timeout 30m
* BYE Autologout; IDLE not renewed within idle-timeout 29m
* BYE Autologout; not authenticated within pre-auth-timeout 1m
```

— never a silent close, for §5.4's reason: a client that is told why it was
closed reconnects correctly, and a client that sees a bare TCP reset
reconnects immediately and forever. Each close also leaves one journal line
on the `audit:` witness channel §6.2's opt-out uses (RULED: 1085-c-2), naming
the opt, the budget and the peer, because a connection dropped with no record
is a connection an operator cannot tell from a network fault.

Both served entry points — `serve` and `accept-iter` — apply all three. A
bound only one of them honors is a bound a deployment steps around by
choosing the other verb.

### §3.8. Verbs that are deliberately absent

- **No `close`.** `CLOSE`'s implicit expunge is too surprising to hide
  (§3.3). `unselect` + `expunge` says what it does.
- **No `thread` / `sort`.** §1.1; #1413's index.
- **No `raw` / `command` escape hatch on the client.** A verb that sends
  arbitrary command text is the injection vector this module's AST-only
  design (§3.5) exists to close, and it is the verb every "just this once"
  ends up using.
- **No `parse-message` / `emit-message`.** `email`'s (`email.md` §3.1).
- **No mailbox-state verbs.** No `uid-next`, no `set-flags-locally`, no cache.
  #1413.

## §4. Determinism and purity

- Everything in §3.5 and §3.6 is `pure`: no I/O, no clock, no capability, no
  randomness. A hostile IMAP session replays in a fixture.
- Everything in §3.1, §3.3, §3.4 and §3.7 is `impure` by `net` and nothing
  else. No `random`: command tags are a **deterministic counter** on the
  session (`A0001`, `A0002`, …), not random, because a random tag buys nothing
  — the connection is already a private channel — and costs reproducibility in
  every fixture and every #1417 transcript.
- No verb reads the clock. `INTERNALDATE`, `SINCE`/`BEFORE` search keys and
  any rate window take `opts.now`.
- `format-command` renders arguments in a fixed order and chooses
  atom / quoted-string / literal by a fixed rule (atom when the value is an
  IMAP `atom`; quoted when it is 7-bit, ≤ 1024 octets and free of `"`/`\`/CR/LF;
  literal otherwise), so an equal command yields byte-identical octets and §9
  can pin them.

## §5. Protocol semantics

### §5.1. States

```
not-authenticated ──(STARTTLS)──▶ not-authenticated
        │ AUTHENTICATE / LOGIN
        ▼
  authenticated ⇄ selected ──(LOGOUT | BYE)──▶ logout
```

Every command is refused `BAD` (`CXER5801`) outside its state, checked
**before** the arguments are parsed — the `smtp.md` §5.1 rule, and for the same
reason: a server that parses first tells an unauthenticated peer which of its
mailbox names exist.

`CAPABILITY`, `NOOP` and `LOGOUT` are legal in every state. The capability list
is re-sent after `STARTTLS` and after authentication, and the client **uses the
new list**, discarding the pre-TLS one entirely — a capability advertised
before the handshake was advertised by whoever was in the middle.

### §5.2. Tag discipline

- A client tag is unique within a session; the server echoes it exactly. A
  tagged response whose tag the client never sent is `CXER5804`; a tag the
  client has already seen completed is `CXER5804`. This is the **tag-confusion**
  class: a response mis-attributed to the wrong command is a `NO` read as an
  `OK`.
- A **server** receiving a duplicate in-flight tag answers `BAD` and counts an
  error against `max-errors`.
- Untagged data is *not* a response to anything. The client accumulates it
  against the selected mailbox and never treats it as a command result — so an
  injected `* OK [CAPABILITY …]` or a forged untagged `OK` cannot complete a
  command. Only the tagged line completes a command, and only the matching tag.
- `+` continuation requests are expected **only** where the protocol places
  them (a synchronizing literal, an `AUTHENTICATE` challenge, `IDLE`). One
  anywhere else is `CXER5804`.

### §5.3. Bounds, each with its own code

The `saml` reader-bounds discipline. Every limit is a `[imap-policy]` key with
a default and a distinct refusal.

| Key | Default | Exceeded → |
|---|---|---|
| `max-line-bytes` | `8192` | `CXER5802` (a non-literal line that long is an attack) |
| `max-literal-bytes` | `26214400` (25 MiB) | `CXER5811` — checked **at the `{n}` announcement**, before a byte is read or allocated |
| `max-literals-per-command` | `16` | `CXER5811` |
| `max-command-bytes` | `max-literal-bytes` + `65536` | `CXER5811` (the sum of a command's parts, so 16 literals just under the bound cannot add up) |
| `max-set-cardinality` | `100000` | `CXER5802` — the expanded count, refused **before** expansion |
| `max-set-bytes` | `8192` | `CXER5802` — the textual set length |
| `max-search-depth` | `32` | `CXER5802` — nested `OR`/`NOT` (the query-bomb class) |
| `max-search-keys` | `256` | `CXER5802` |
| `max-fetch-bytes` | `67108864` (64 MiB) | `CXER5811` — §3.4's in-memory fetch bound |
| `max-sync-changes` | `100000` | `CXER5811` — the client-side cap on the `[changed]`/`[vanished]` children one `sync` will accumulate (§3.4); the counterpart of `max-untagged-queue` on the server side |
| `max-mailbox-name-bytes` | `512` | `CXER5802` |
| `max-commands` | `10000` per session | `CXER5812` |
| `max-errors` | `10` per session | `CXER5812` |
| `max-auth-attempts` | `3` per session | `CXER5812` |
| `max-untagged-queue` | `4096` | `CXER5812` — a client that never reads while the mailbox churns |

**A literal's length is validated before it is honored, and that is the single
most important line in this section.** `A001 LOGIN {4294967295}` must cost one
refusal, not four gigabytes of allocation. The same applies to the server's
own emission: nothing this module writes announces a literal whose octets it
does not have.

### §5.4. Rate and connection limits

`max-connections-per-user` (default `10`, which is what a phone + a laptop +
an agent actually need; Gmail's own limit is 15) and `max-connections`
(default `1000`), plus an optional `[rate window=… max=…]` on the policy
checked against `opts.now`. Refusal is `* BYE` with `CXER5812` — and a `BYE`,
not a silent close, because a client that is told to back off does, and a
client that sees a TCP reset reconnects immediately.

`max` counts **commands** per connection per window, and the split between the
two halves is §4's: the **count and the refusal are `server-step`'s**, so the
bound is a property of a pure function and a fixture can grade it with no
socket; the **clock is the driver's**, because no verb here reads one. The
count rides the session state as `rate-commands`, and the serve loop rolls it
to zero when the window has elapsed against its own `now`. A window with no
`max` is not a bound — a count of zero refuses nothing — and the policy
renders the window back as the `[rate …]` **child it was authored as**, so a
bound survives every fold rather than exactly one.

This is `smtp.md` §5.5's rate window, one module over, with the same refusal
class and the same count/clock split. The two modules should read the same
way.

### §5.5. `\Recent`, `UNSEEN`, and the other rev2 removals

RFC 9051 removed the `\Recent` flag, the `RECENT` untagged response, and the
`[UNSEEN n]` `SELECT` response code. Our server is rev2 and emits none of
them. What our **client** does when a rev1 server sends them — which every
rev1 server does on every `SELECT` — is:

**Tolerate and discard: parse it, do not surface it, do not error**
(**R-IMAP-3 (a)**, RULED: 1085-b). **The `[mailbox]` value has no `recent`
attribute in any dialect**, so no caller can come to depend on one. `[UNSEEN
n]` is discarded the same way.

Surfacing it as a `recent=` attribute only when a rev1 server sends it would
be worse than not having it: a caller writes `if recent`, it works against
Gmail, and it silently stops working the day that provider ships rev2 — a
field whose presence depends on the peer's dialect is a field that will be
depended on wrongly. Refusing on encountering it would delete compatibility
with most of #1417's matrix and is not viable.

`\Recent` was removed because it was never implementable correctly: it means
"new since some other session last looked", which is unanswerable with
concurrent sessions. An agent wants "unseen" or "since this MODSEQ", and both
are expressible and portable — `status` with `:unseen`, `search` with
`[not [flag "\\Seen"]]`, or `sync` (§3.4).

Keywords (`$label-work`, `$Forwarded`, `$MDNSent`, `\Flagged`) are the
*supported* mechanism for everything `\Recent` was misused for, and #1416's
`label` intent rides `store` with a `[flags-add]` of a keyword. The server
answers `PERMANENTFLAGS` including `\*` when the store accepts arbitrary
keywords, and a `store` of a keyword the mailbox refuses comes back in the
result rather than being silently dropped.

### §5.6. rev1 compatibility: one vocabulary, a thin enumerated wire shim

Measured against #1417's matrix as of this drafting: **Fastmail** offers
`IMAP4rev2`; **Gmail** and **Microsoft 365** offer `IMAP4rev1` plus most of
the extensions rev2 folded in. The world-class bar says "RFC 9051 IMAP4rev2,
not IMAP4rev1", and a literal reading of it would fail two of three provider
rows on day one.

**rev2 is the single internal vocabulary, and a thin wire shim speaks rev1
when the server did not advertise rev2** (**R-IMAP-1 (a)**, RULED: 1085-b).
The bar's intent is "implement the current standard, do not build a rev1
client in 2026", and this does exactly that: one vocabulary, one value model,
one set of semantics, with a dialect adapter at the byte layer — what every
serious rev2 client does. Refusing a rev1-only server outright would delete
Gmail and Microsoft 365 from #1417's matrix, which is the compatibility
evidence the bar is measured *by*; two full client implementations would cost
a second code path, a second corpus, and the divergence that follows.

**The shim is ENUMERATED, and this list is exhaustive.** Every arm is a named
fixture in §9.2, so "thin" is measured rather than asserted, and an arm not on
this list is not in the shim:

| rev2 form | rev1 arm, used when… | Fixture |
|---|---|---|
| `LIST (SUBSCRIBED)` | `LIST-EXTENDED` absent → send `LSUB` | `LSUB` vs `LIST (SUBSCRIBED)` |
| `ESEARCH` result | `ESEARCH` absent → accept the rev1 untagged `SEARCH` response | rev1 `SEARCH` vs `ESEARCH` |
| UTF-8 mailbox names | `UTF8=ACCEPT` absent → modified UTF-7 (RFC 3501 §5.1.3) | modified UTF-7 vs UTF-8 names |
| no `RECENT`/`\Recent`/`[UNSEEN n]` | a rev1 server sends them → tolerate and discard (§5.5) | `RECENT`/`\Recent`/`[UNSEEN n]` |
| `LIST … RETURN (STATUS …)` | `LIST-STATUS` absent → a separate `STATUS` | `STATUS` vs `LIST-STATUS` |

**Where a rev2-*mandatory* capability has no rev1 equivalent the server
offers, the client refuses `CXER5810`** rather than emulating it. `MOVE` and
`UIDPLUS` are the two that matter — §3.4 already states why a non-atomic
copy-then-delete "move" is worse than a refusal — and all three providers in
the matrix have both.

**Revisit trigger for removing the shim entirely:** every row in #1417's
matrix advertising `IMAP4rev2`.

Our **server** offers `IMAP4rev2` and nothing else in the rev1 direction
beyond what rev2 itself requires for interop (it accepts `LOGIN`, synchronizing
literals, and sequence-number-addressed commands, all of which rev2 keeps).

#### The client surface is UID-only (RULED: 1085-b, R-IMAP-4 (a))

**Every client verb takes and returns UIDs; a sequence number never appears in
a value this module hands a caller**, and there is no way to issue a
sequence-numbered command from the client surface. Untagged sequence-numbered
`EXPUNGE` data is translated to UIDs internally against the session's known
set — which QRESYNC's `VANISHED` gives us directly when it is available.

The whole reason `sync` and `[sync-state]` exist is that an agent needs stable
addresses across runs, and a sequence number is not one (§2.3's renumbering
race). Offering both, discriminated by a `[seq-set]` vs `[uid-set]` element,
would cost every downstream consumer a discrimination they will get wrong
once.

The **server** half necessarily speaks both — the protocol requires it and
rev1 clients use sequence numbers — so nothing is lost in interop. This is a
statement about our client's *value model*, not about the wire.

## §6. TLS

### §6.1. Transport selection

| Client URL | Behavior | Default port |
|---|---|---|
| `imaps://host` | implicit TLS before the greeting (RFC 8314) | 993 |
| `imap://host` | cleartext connect, then `STARTTLS` per §6.2 | 143 |

**The client takes `imap://` and `imaps://` and nothing else; the `serve` bind
takes net transport URLs (`tcp://`, `tls://`, §3.7)** — `imap`/`imaps` follow
the split ruled for `smtp`/`smtps` on `smtp.md` §6.1 (**R-SMTP-5 (a)**,
RULED: 1085-b): a *client* URL names a service, whose scheme implies a default
port and a TLS discipline; a *bind* URL names a socket. A `tcp://`/`tls://`
URL handed to `connect` is `CXER5815`; an `imap://`/`imaps://` URL handed to
`serve` or `listen` is the same.

### §6.2. TLS 1.2+ required by default, with one loud opt-out

**Default: `[imap-policy tls=:required]`**, `min-version` `"1.2"` from
`net.md` §3.6. The opt-out is `tls=:opportunistic` or `tls=:none` **in the
policy value** — no boolean opt, no environment variable, no build flag — and
"loud" means the same five concrete things `smtp.md` §6.2 enumerates:

1. it is spelled in the policy value and nowhere else;
2. it emits a startup audit event (`security.md` §2) naming module, URL and
   setting;
3. `LOGIN` and `AUTHENTICATE` remain refused on an unprotected connection
   under **every** setting (§1.2) — turning off the TLS requirement does not
   turn on cleartext credentials, which for IMAP means the opt-out is only
   usable for an anonymous or pre-authenticated session;
4. the session value and every `[msg]` provenance carry a `[tls]` child (or
   its absence), so #1416's journal records per operation whether it crossed
   protected;
5. #1417's matrix has a column for it and every real-provider row must read
   `:required`.

**STARTTLS stripping is refused, not warned:** under `:required`, a
`CAPABILITY` response without `STARTTLS` on a cleartext connection is
`CXER5806`, and a `STARTTLS` that is advertised and then fails is `CXER5806`
under `:required` **and** `:opportunistic` — a failed upgrade never falls back.
Both halves discard any buffered plaintext across the upgrade and refuse the
session if it was non-empty (the pre-handshake command-injection class, pinned
in §9).

**The server half of `STARTTLS` (RULED: 1421-a).** A listener whose policy is
not `tls=:none` advertises `STARTTLS` in the capability list it sends on an
unprotected connection, answers the command with a tagged `OK` — the last
cleartext octets on that connection — and performs the upgrade with
`net:tls-accept` (`net.md` §3.6). Octets pipelined behind the command refuse
the session (`* BYE`, `CXER5806`) rather than being silently discarded, and a
connection that is already protected is answered `BAD` `CXER5801`: there is
nothing to upgrade, and a second TLS layer is a caller bug. On upgrade the
session is **resumed from scratch** — RFC 9051 §6.2.1's "the server MUST
discard any knowledge obtained from the client" — and it does **not** greet
again, because a second `* OK` would be read as a second connection; the
resumed session is in *not authenticated* with the full capability list, and
the client's next `CAPABILITY` is the only one it may trust. A `tls=:none`
listener advertises no `STARTTLS` and refuses the command `CXER5806`.

`LOGINDISABLED` is advertised by our server on any unprotected connection, and
honored by our client.

## §7. Agent-readiness

1085-a's principle: the agent surface is **#1416's**, not this module's. This
module is the wire, and it owes the agent story exactly two things:

1. **Value in, value out.** Every verb but the `serve` handler is a function of
   values. No callbacks, no registries, no module-level state, no connection
   pool, no cache. `[sync-state]` in → `[changes]` + `[sync-state]` out is the
   shape that lets #1416's `triage` intent be replayable from the journal,
   gradable in a fixture, and safe to grant to an agent.
2. **The one callback is the server handler, and it is a value contract**
   (`[op] → [op-result]`, §3.6). It is not a plugin API. The store
   behind it is #1413's; the authority in front of it is `authz`'s through
   #1416's PEP. This module has no notion of a principal beyond the SASL
   identity it hands the handler, and that is deliberate: authority decided in
   two places is authority decided nowhere.

`opts.read-only` on `select` (§3.3) deserves one sentence of its own here,
because it is where the policy ladder becomes structural: an agent holding a
"may read, may not modify" grant issues `EXAMINE`, and the *server* then
refuses a `STORE` — so the restriction is enforced by the protocol as well as
by the PEP, and a bug in one does not defeat the other.

## §8. Error codes

**Proposed band: `CXER5800–CXER5899`** for `cx-platform/imap` (`E_IMAP_*`).

**Band scan, 2026-09-11** (`governance.md` §9.6 is the registry; the
registration lands *with* the implementation, per the
`oidc:client-credentials` precedent — a row ahead of the code reds
`check-effect-alignment`). The registry's highest allocation is
`CXER5600–5699` (`cx-stdlib/scim`, #1092); `smtp.md` §8 proposes `5700–5799`
and this module proposes the next block. `grep -rn 'CXER5[789][0-9][0-9]'` over
the whole tree returns **nothing** — no spec, no `.v`, no `.cx`, no `.cxd`, no
header. Both bands are free; both are proposed, not registered.

Blame is three-handed (#1100): the peer sent something broken, the peer asked
for something we decline on policy, or the CX caller misused a verb.

| Code | Name | Whose fault |
|---|---|---|
| `5800` | `E_IMAP_GREETING_INVALID` | peer — the greeting is not `OK`/`PREAUTH`, or is unparseable; a `PREAUTH` on an unprotected connection (§3.1) |
| `5801` | `E_IMAP_SEQUENCE` | peer — a command in the wrong state (server: `BAD`), or a response that cannot occur here |
| `5802` | `E_IMAP_SYNTAX` | peer — an unparseable command or response; a malformed sequence set, search key, mailbox name or flag; a §5.3 *syntax* bound; a CR/LF/NUL in a mailbox name |
| `5803` | `E_IMAP_BODYSTRUCTURE_INVALID` | peer — a `BODYSTRUCTURE` that does not parse, or whose part numbering is inconsistent with its nesting. Its own code because it is the one response a client parses recursively and therefore the one where depth and arity attacks land |
| `5804` | `E_IMAP_TAG_INVALID` | peer — an unknown tag, a re-used tag, a tagged response for a completed command, or a `+` continuation where none was expected (§5.2) |
| `5805` | `E_IMAP_REFUSED` | peer — a well-formed `NO`/`BAD`/`BYE`, surfaced verbatim with its response code (`[ALERT]`, `[TRYCREATE]`, `[OVERQUOTA]`, `[AUTHENTICATIONFAILED]`, …) and text. The counterpart of `smtp`'s `5704`, oidc's `5303`, saml's `5409` |
| `5806` | `E_IMAP_TLS_REQUIRED` | declined — `STARTTLS` unadvertised or failed under `tls=:required`; credentials on an unprotected connection; buffered plaintext across the upgrade |
| `5807` | `E_IMAP_CONNECTION_LOST` | peer — closed mid-command; carries `net`'s `[err]` as `[cause]`, never re-coded |
| `5808` | `E_IMAP_AUTH_FAILED` | peer — the credential was rejected; carries the server text and any RFC 7628 failure detail so a caller can distinguish expiry from scope |
| `5809` | `E_IMAP_AUTH_UNAVAILABLE` | declined — no acceptable mechanism, a pinned mechanism unadvertised, or a §1.2-refused mechanism named |
| `5810` | `E_IMAP_CAPABILITY_MISSING` | declined — a rev2-**mandatory** capability with no rev1 equivalent the server offers (§5.6): `MOVE` and `UIDPLUS` are the two that matter. **Not** raised for a rev1-only server as such — §5.6's shim speaks rev1. Distinct from `5805` because the server did not refuse anything — it simply cannot do this, and the caller's fix is a different server, not a retry |
| `5811` | `E_IMAP_SIZE_EXCEEDED` | split by direction: a literal, fetch or command over a §5.3 *size* bound from the peer; or, client-side, a caller's `append` over the server's announced limit — a local refusal before transmission |
| `5812` | `E_IMAP_LIMIT` | declined — a *count* or *rate* bound: `max-commands`, `max-errors`, `max-auth-attempts`, `max-connections*`, `max-untagged-queue`, the rate window. Distinct from `5811` for `smtp.md` §8's reason: a size bound is about one message, a limit is about a peer's behavior |
| `5813` | `E_IMAP_UIDVALIDITY_CHANGED` | peer — the mailbox's `UIDVALIDITY` differs from the `[sync-state]`'s, so every cached UID is meaningless (§2.4). Its own code, and not an argument error, because it is a *normal* event a correct client must handle by discarding its cache and resynchronizing from scratch |
| `5814` | `E_IMAP_HANDLER_FAILED` | the CX caller — a `serve` handler returned an `[err]`, panicked, or returned a non-result; the client sees a tagged `NO` and the operation was not performed (§3.6) |
| `5815` | `E_IMAP_ARG_INVALID` | the CX caller — a verb handed the wrong element shape, a `[search]` that is not one, a sequence set where a UID set is required, `respond` twice on one exchange |

Reused, never re-coded: a capability denial is `CXER0271` at the effect point;
every socket and TLS fault stays `net`'s `CXER45xx` and propagates as
`[cause]`; a body that will not parse as a message is `email`'s `CXER1300`;
every SASL credential, framing and mechanism-selection fault stays
[`sasl`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md)'s `CXER59xx` (`5900`–`5903`) and rides `5808`/`5809` as
`[cause]` (§3.2).

`5816–5899` reserved. **R-SMTP-1 (a) moved no code out of this band** — the
authentication *encoding* left, the IMAP-side policy codes stayed — so this
table is the same sixteen rows (`5800`–`5815`) it was before 1085-b, and the
band's reserved tail is unchanged.

The wire-facing IMAP response code (`[TRYCREATE]`, `[OVERQUOTA]`,
`[AUTHENTICATIONFAILED]`, `[UNAVAILABLE]`, …) is **a value this module
returns**, not a competing code space — the `scim` C-8 posture and
`smtp.md` §8's.

## §9. Conformance fixtures

`conformance/platform/imap.cxd`. **The attack corpus is written BEFORE the
parser** — the `zip` hostile-container and `saml` XSW precedent (RULED: S-2),
restated in 1085-a's own bar. These cases exist and fail before any
`parse-response` or `server-step` code lands.

### §9.1. The attack corpus (written first)

Every case is `[$imap:parse-response $bytes]`, `[$imap:server-step $state
$bytes]` or `[$imap:sequence-set $spec]` — **offline, no listener, no port, no
capability** (§2.1).

| Class | Cases |
|---|---|
| **Literal size bombs** | `A1 LOGIN {4294967295}`; `{18446744073709551616}` (u64 overflow); `{-1}`; `{0x10}`; `{1000000000+}` (non-sync, over `LITERAL-`'s 4096); 17 literals each just under `max-literal-bytes` in one command (the `max-command-bytes` sum case); a literal announcing `{100}` followed by 10 octets and end-of-stream |
| **Unterminated literals** | a `{100}` whose octets never arrive (partial feed — MUST yield a state and no response, never a hang and never a guess); a literal terminated early by a CRLF that is *inside* the announced length (it is data, not a terminator); a `{n}` with no closing `}`; a `{n+}` non-sync literal from a server that never advertised `LITERAL+`/`LITERAL-` |
| **Sequence-set explosions** | `1:4294967295` → `CXER5802` by cardinality, **not expanded**; `1,1,1,…` ×200 000 → by `max-set-bytes`; `*:1`; `5:1` (inverted, which is legal per RFC and must normalize, not refuse); `1:*` in a context with no `*`; a set with 10 000 comma-separated singletons; `0` (not a valid message number) |
| **Malformed `BODYSTRUCTURE`** | 64-deep nesting → `CXER5803` by `max-search-depth`'s sibling bound; a `multipart` with zero parts; a part count disagreeing with the section numbering; a truncated parenthesized list; an unbalanced quote inside a parameter; a NIL where a required list stands; a parameter list of odd length |
| **Tag confusion** | a tagged response for a tag never sent; a tag completed twice; a tag matching an untagged marker (`*`, `+`); a tag of 256 octets; a forged untagged `OK [CAPABILITY IMAP4rev1]` mid-command (MUST NOT complete the command, §5.2); a `+` continuation with no pending literal or `AUTHENTICATE` |
| **CRLF injection in names** | `CREATE "a\r\nA2 DELETE INBOX"`; a mailbox name with a bare LF; one with a NUL; one with `%`/`*` outside a `list` pattern; a `LIST` response carrying a name with a CR (the inbound direction — our *client* must refuse it too) |
| **Search bombs** | 64-deep `OR (OR (OR …))` → `CXER5802`; 1 000 search keys; a `SEARCH` with a literal-carrying `TEXT` key at `max-literal-bytes`; a `[search]` AST leaf whose string contains `"` and `\` (it MUST be quoted or sent as a literal, never concatenated — the injection case) |
| **STARTTLS injection** | octets sent after `STARTTLS` and before the `OK` are discarded and the session refused `CXER5806`; a `CAPABILITY` response with `STARTTLS` deleted → `CXER5806` under `:required`; `LOGIN` on cleartext under **every** `tls=` setting → `CXER5806`; a `* PREAUTH` greeting on cleartext → `CXER5800` |
| **Resource** | 10 001 commands; 11 failed commands; 4 failed `AUTHENTICATE`s; 4 097 queued untagged responses; an `IDLE` held past `idle-timeout` (driver-level, since `server-step` cannot see a clock) |

### §9.2. The ordinary lanes

- **Byte-pinned command emission** — `format-command` over every verb's
  arguments, pinned exactly, which §4's fixed ordering and literal-choice rule
  make possible. Including: a mailbox name that must be a literal, one that
  must be quoted, and one that is an atom.
- **`parse-response`** over captured real responses — Gmail, Microsoft 365,
  Fastmail and Dovecot `CAPABILITY`, `SELECT`, `LIST`, `FETCH` and `ESEARCH`
  responses as fixture bytes. Capability parsing is where a client quietly
  loses an extension.
- **`sequence-set` ↔ `format-sequence-set`** round trip over the corpus,
  including normalization of `5:1` and coalescing of `1,2,3` → `1:3`.
- **`parse-bodystructure`** over the RFC 9051 §6.4.5 examples plus a
  five-level nested `multipart/mixed(multipart/alternative(…), message/rfc822(…))`,
  with the part **section numbers** pinned — because section numbering of a
  `message/rfc822` part is the corner every implementation gets wrong.
- **The §5.6 rev1 shim arms, one fixture each** (so "thin" is measured):
  `LSUB` vs `LIST (SUBSCRIBED)`; rev1 `SEARCH` vs `ESEARCH`; modified UTF-7 vs
  UTF-8 mailbox names (including the RFC 3501 §5.1.3 `~peter/mail/&U,BTFw-/&ZeVnLIqe-`
  vector); `STATUS` vs `LIST-STATUS`; `RECENT`/`\Recent`/`[UNSEEN n]`
  tolerated and discarded (§5.5). The table in §5.6 is exhaustive, so this
  list and that one are the same five arms — an arm in neither is not in the
  shim.
- **`sync`**: a scripted QRESYNC transcript yielding `[changes]` with vanished
  and changed sets and a new `[sync-state]`; the CONDSTORE-only degraded path
  with `degraded=true`; and a `UIDVALIDITY` change refusing `CXER5813` **with
  no changes returned at all**, which is the property §2.4 claims.
- **`sync` on a first run** — no `$state` (and, as a second case, an empty
  one) against a mailbox with 1 000 messages: the emitted commands are a
  `SELECT` and nothing else (**no `FETCH`, no `CHANGEDSINCE`**), and the
  returned `[changes]` carries a `[sync-state]` and **zero** `[changed]` /
  `[vanished]` children. The case that makes §3.4's baseline measurable rather
  than asserted, and the one that would fail the day an implementation
  "helpfully" enumerated the mailbox. Its companion: a `sync` whose server
  answers with more changed UIDs than `max-sync-changes` → `CXER5811`.
- **`fetch` peek**: the default fetch does **not** set `\Seen` — pinned against
  the server half, since it is a claim about what command we emit.
- **One case per §8 code.**
- **Every verb in §3.5 and §3.6 under an empty capability set**, which is how
  the purity claim of §4 is proven rather than asserted; and `connect` /
  `serve` without `net` raising `CXER0271` at the effect point.

### §9.3. What is verified at landing, and by whom

Live socket behavior is **#1417's**, for `oidc.md` §8's reason: a fixture that
serves a listener under `-gc e` is the #973 STW hazard, and a corpus that
cannot run offline is not a corpus.

1. **`test-mail-interop-lane`, per commit** — our `serve` and our client in two
   real processes on their own port band: `connect` over implicit TLS and over
   `STARTTLS`, `AUTHENTICATE PLAIN` and `OAUTHBEARER`, `list` with special-use,
   `select`, `append` → `[appenduid]`, `fetch` of `BODYSTRUCTURE` and of a
   partial section, `search` with `SEARCHRES`, `store` with
   `UNCHANGEDSINCE` (including a *conflicting* store returning the failed
   UIDs), `move`, `expunge`, `sync` across a delivery, and `idle` receiving a
   push driven by `notify`. Exit 2 if the port band is held; never a skip.
2. **Real-provider rows, release-verify** — `tools/mail_interop_real.sh`
   against **Gmail** (`imap.gmail.com:993`, XOAUTH2), **Microsoft 365**
   (`outlook.office365.com:993`, XOAUTH2/OAUTHBEARER) and **Fastmail**
   (`imap.fastmail.com:993`, OAUTHBEARER), each row recording the advertised
   capability set, whether `IMAP4rev2` was offered, whether
   CONDSTORE/QRESYNC were available, and the negotiated TLS version. Every row
   reads **NOT YET VERIFIED** until measured, and the release-verify gate
   fails while any does — the S2 discipline (#1403).

## §10. Capabilities

Deny-by-default (`security.md` §2); the effect point raises `CXER0271` naming
the missing capability.

- **`net`** — `connect`, `logout`, and every verb in §3.3, §3.4 and §3.7. A
  bare `--allow-net` does not reach loopback or a private range
  (`net.md` §4.5), so #1417's lane must scope its grant, and so must a
  deployment pointing this at an internal IMAP server.
- **Nothing else.** No `fs` (no local cache, no maildir — #1413's store), no
  `random` (tags are a counter, §4), no `time` (`opts.now`), no `env`.
- Every verb in §3.5 and §3.6 requires **no capability at all** — the property
  §9.1's corpus depends on.

Checked at the effect point and **before** pack availability, so "may I reach
the network" never varies with which packs a build includes (`oidc.md` §9).

## §11. Cross-references

### §11.1. Which verb each `mail` intent (#1416) rides on

1085-a requires this mapping to be written down, so "agents plug in" is a
table and not a claim. Every intent below is gated by the PEP
(`xap.md` §4.2) and journaled with `actor`/`authority` before it reaches any
verb here; this table is only the transport leg.

| #1416 intent | IMAP verb | Notes |
|---|---|---|
| `search` | `imap:search` (+ `opts.save` → `SEARCHRES`) | the `[search]` AST, never a string (§3.5) |
| `triage` | `imap:sync` → `imap:fetch` (peek) → `imap:store` / `imap:move` | `sync` is what makes it incremental; peek is what stops triage marking mail read |
| `label` | `imap:store` with `[flags-add [flag "$label-…"]]` | keywords, §5.5; `opts.unchanged-since` so two agents do not clobber |
| `archive` | `imap:move` to the `\Archive` special-use mailbox | found by `list` with `opts.special-use`, not by name |
| `snooze` | `imap:move` to a snooze mailbox + #1414's saga timer + `imap:move` back | the timer is `flow`'s; neither move is special |
| `compose` (draft) | `imap:append` to `\Drafts` with `[flag "\\Draft"]` | `[appenduid]` gives the draft a stable address immediately |
| `rule-create` | — | #1413's store + a `flow` binding; no IMAP verb |
| `send` / `reply` / `forward` / `schedule-send` / `unsubscribe` | — | SMTP side; see [`smtp.md`](smtp.md) §11.1 |
| — (push) | `imap:notify` ← #1414 | how a delivery becomes an `IDLE` update, and how a client-side agent learns of new mail without polling |

### §11.2. Modules

- [`email.md`](../stdlib/email.md) — the `[message]` element this
  module carries; `parse`/`emit`; §5's threading materials, which #1413's
  index is built from.
- [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md) — **the credential value and the mechanism framing**
  §3.2 rides: §2's `[sasl-auth]`, §3.1's `initial-response`, §3.2's `step`,
  §3.3's `mechanisms` and its downgrade refusal, §6's `CXER5900–5999`. Its
  §7.3 pins that this module and `smtp` send byte-identical octets for one
  credential. Created by R-SMTP-1 (a).
- [`smtp.md`](smtp.md) — the other half of #1085; the shared purity split, the
  shared `sasl.md` registry and the shared TLS opt-out discipline.
- [`net.md`](net.md) — §3.2 dial, §3.3 listen/accept,
  §3.6 TLS and `min-version`; every socket fault is net's code, propagated.
- [`http.md`](http.md) — §3.5, the `serve` / `listen` /
  `accept-iter` / `respond` shape §3.7 mirrors.
- [`oidc.md`](../stdlib/oidc.md) — where an OAUTHBEARER token
  comes from; §2.3's offline seam, the argument §2.1 reuses.
- [`crypto.md`](../stdlib/crypto.md) — §3.10, the JOSE stack under
  the token.
- [`scim.md`](../stdlib/scim.md) — §2.2's "a filter is an
  element, because it is a tree", which §3.5's AST-only search follows.
- [`saml.md`](../stdlib/saml.md) — the reader-bounds and
  attack-corpus-first discipline §5.3/§9 inherit.
- [`store.md`](store.md) — the S6 seam #1413's mailbox
  model sits on, and which this module never touches directly.
- [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) — #1414's saga substrate;
  `snooze`'s timer and the `mail/received` binding.
- [`xap.md`](../xap/xap.md) — §2.5 agent parity, §4.2 the PEP,
  §21.1 the initiative ladder; all of it #1416's, none of it this module's.
- [`governance.md`](../process/governance.md) §9.6 — where
  `CXER5800–5899` is registered, with the implementation.
- `ledger/rulings_2026_09_11_email_world_class_agentic_1085.md` — RULED 1085-a.
- `ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md` — **RULED 1085-b**,
  R-IMAP-1 … R-IMAP-5 plus R-SMTP-1 and R-SMTP-5, the seven decisions §12
  collects.
- Issues: **#1085** (this module, `smtp` and `sasl`), #1413 (the mailbox
  store), #1414 (the delivery queue and relay, and the `mail/received`
  intent), #1415 (DKIM/SPF/DMARC/ARC, the `net:resolve` record types, and
  the MTA-STS policy fetch), #1416 (the `mail` XAP feature — the agent
  surface), #1417 (the mail interop lane and the provider matrix). #1413 is
  §3.6's handler on its other side, and #1414 is `notify`'s caller (§3.7).

## §12. Rulings, collected

All seven are **decided**. The record is
`ledger/rulings_2026_09_11_smtp_imap_drafts_1085b.md` (**RULED: 1085-b**,
Fable 2026-09-11 under the owner's delegation of 2026-09-09; the owner may
override on #1354). Nothing in this document is open.

| Id | Question | Decision | Where it is normative |
|---|---|---|---|
| R-IMAP-1 | What does the client speak to a rev1-only server? | **(a)** rev2 as the single vocabulary plus a thin **enumerated** rev1 wire shim, every arm a named fixture; `CXER5810` when a rev2-mandatory capability has no rev1 equivalent offered. **Revisit trigger:** every matrix row advertising rev2 | §5.6, §9.2 |
| R-IMAP-2 | What shape is the server handler? | **(b)** a store-OPERATION contract (`[op kind=…] →` a value); this module renders every wire byte, so #1413's store knows no IMAP syntax. No raw-command escape hatch in v1 | §3.6, §7 |
| R-IMAP-3 | What happens to `\Recent`? | **(a)** tolerate and discard — `[mailbox]` has no `recent` attribute in any dialect; `status :unseen`, `search [not [flag "\\Seen"]]` and `sync` are the portable answers | §1.2, §5.5 |
| R-IMAP-4 | Is the client surface UID-only? | **(a)** yes — stable addresses across runs are what an agent needs; the **server** half speaks both because the protocol requires it | §2.3, §5.6 |
| R-IMAP-5 | How does a large body section come back? | **(a)** in memory, bounded by `max-fetch-bytes` (64 MiB), partial fetch as the escape — every verb stays value-in/value-out. **Revisit trigger:** a mail-archive exporter (#1414's tooling) | §3.4, §5.3 |
| R-SMTP-1 | Where does SASL live? | **(a)** a shared `cx-stdlib/sasl` — one registry, one framing, one `[sasl-auth]`; the per-module auth element deleted | §3.2, and [`sasl.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/sasl.md) |
| R-SMTP-5 | Client URL schemes? | **(a)** `imap://`/`imaps://` for the client, net transport URLs for the bind — the `http.md` split | §3.7, §6.1 |

[`smtp.md`](smtp.md) §12 collects the five `R-SMTP-*` decisions of the same
record; R-SMTP-1 and R-SMTP-5 appear in both because both halves of #1085
obey them.

## §13. Integration map — what `imap` owes each module, and what it refuses

[`composition.md`](composition.md) §2 is the authority for every row below; this
table restates its `imap` rows from this side and introduces no seam of its own.

| Module | What it may take from `imap` | What it must NOT do |
|---|---|---|
| [`connector`](connector.md) | the SESSION and the mailbox behind a `kind=imap` gateway (S-38): `select`, `search`, `fetch` and `sync` as the bytes a page is read with, the `(UIDVALIDITY, UID)` addressing the kit's UID-range page is a range of, the `MODSEQ` its resume point reads and the `UIDNEXT` it degrades to, the folder list its discovery and its ingest share, and this page's `CXER5800–CXER5815` re-raised unchanged — `CXER5813` among them, which is the one refusal that kit's walk answers directly | walk, paginate, retry, budget, record, confine or wait — every one of those is the kit's, once, and this module owns none of them; know that a connector exists |
| [`sync`](sync.md) | nothing directly — §3.3's illustrative declaration expresses this mailbox's `(UIDVALIDITY, MODSEQ)` as `mode=provider-delta kind=ordinal`, and §2.4's `CXER5813` reaches that contract as its `CXER6405` | persist a watermark, compare a cursor or reseed anything itself |
