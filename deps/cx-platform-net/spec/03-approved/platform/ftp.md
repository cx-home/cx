# `cx-platform/ftp` — the FTP and FTPS module

```cx
[module-meta name=ftp ring=2 tier=B status=current
  [standard ref='RFC 959' title='File Transfer Protocol (FTP)']
  [standard ref='RFC 4217' title='Securing FTP with TLS']
  [standard ref='RFC 2428' title='FTP Extensions for IPv6 and NATs']
  [standard ref='RFC 3659' title='Extensions to FTP']]
```

**Status:** Current — landed under #1458 (RULED: 1430-e). Specified as New (integrator, under **RULED: 1430-e** —
[`ledger/rulings_2026_09_14_connector_catalog_1430e.md`](../../../ledger/rulings_2026_09_14_connector_catalog_1430e.md),
which names this module, its ring, its namespace, its spec, its corpus and its
code — with **1430-c**, **1430-d**
([`ledger/rulings_2026_09_14_connector_transports_1430c.md`](../../../ledger/rulings_2026_09_14_connector_transports_1430c.md))
and **1430-g**
([`ledger/rulings_2026_09_14_connector_ingest_1430g.md`](../../../ledger/rulings_2026_09_14_connector_ingest_1430g.md))),
placed by that ruling and by **INT-18**
([`ledger/rulings_2026_09_15_file_surface_placement_int18.md`](../../../ledger/rulings_2026_09_15_file_surface_placement_int18.md)):
The platform group, `cx-stdlib/ftp` → `cx-platform/ftp`, corpus
`conformance/platform/ftp.cxd`, code `vcx/cxnet/stdlib_ftp_notd_wasm32_emcc.v` (its wasm twin `stdlib_ftp_d_wasm32_emcc.v`). Issue #1458.

**Specification and corpus first, code after — and the code has landed.**
`stdlib/ftp.cx` carries §4.1's fourteen decisions as pure defs, and
`vcx/cxnet/stdlib_ftp_notd_wasm32_emcc.v` the lines and octets beneath them over
[`net.md`](net.md)'s sockets and TLS; every case of the corpus is enforced (§7).
The corpus was written first, advisory and red by construction, and that red
list was the implementation worklist (RULED: S-2).

**This module and [`sftp.md`](sftp.md) instantiate ONE contract**
([`file_surface.md`](file_surface.md), RULED: 1430-e), "so a connector feature
written against a drop directory does not care which of the two carries it". The
two specifications are deliberately parallel: where this page says something
[`sftp.md`](sftp.md) does not, that difference is FTP's and is called out as
such (§3.3's deltas, §2.2, §2.3).

---

## §1. Scope

An RFC 959 **control channel** over [`net.md`](net.md), its **data connections**,
the **FTPS** postures, and the seven-verb file surface of
[`file_surface.md`](file_surface.md) instantiated over them.

Everything the file surface means is that page's and **is not restated here**
(§3.3). What is here is FTP: the reply grammar, the second connection and who
says where it goes, the two TLS postures, the two transfer modes, and the mapping
of reply codes onto nine error classes.

### §1.1. Boundaries — what this module owns, and what it does not

| Owned here | Owned elsewhere |
|---|---|
| The control channel: RFC 959's commands and replies, the multiline form, the session state | The socket and the TLS: [`net.md`](net.md) §3.2, §3.4, §3.6 — the same upgrade `http` uses, never a second one |
| The data connection: passive by default, the declared active opt-in, and **where it may be dialed** (§2.2) | — |
| The mapping of seven verbs onto FTP commands, and of reply codes onto nine error classes | The verbs' meaning: [`file_surface.md`](file_surface.md) §3, §6 |
| The pure decisions: reply reading, listing reading, path resolution, the data-endpoint check, the TLS posture check, the resume plan, the bound check | The arithmetic they implement: [`file_surface.md`](file_surface.md) §2.1, §4, §5 |
| Nothing about walking, retrying, budgeting or recording | The kit: [`connector.md`](connector.md) §3.14 executes this module as `kind=ftp` |

### §1.2. Invariants

| # | Invariant |
|---|---|
| **P-1** | **A data connection is dialed at the control connection's peer, and nowhere else.** Only the port comes from the reply (§2.2). |
| **P-2** | **Passive is the default and the only mode a session gets for free.** Active mode is a declared opt-in, never a posture a server can ask for (§2.3). |
| **P-3** | **There is no opportunistic TLS.** A declared posture is required, both channels are protected, and a refused `AUTH TLS` is a failed session and not a cleartext fallback (§2.4). |
| **P-4** | **Every transfer is octets.** `TYPE A` rewrites line endings in flight and is never used (§3.3). |
| **P-5** | **The reply's CODE decides; its text is never parsed for meaning** (§2.1). |
| **P-6** | **The credential is a handle**, and anonymous is a **declared scheme** and not an absent binding (§2.5). |
| **P-7** | **This module tracks the resolved path itself** and never trusts a server-side current directory (§3.3). |

### §1.3. Named landings — spec'd here, unbuilt elsewhere, with their consumer

| Landing | Where it lands | Consumer |
|---|---|---|
| `kind=ftp`'s adapter | [`connector.md`](connector.md) §3.14, `vcx/platform/stdlib_connector_ftp.v` | the kit |
| a drop directory as a `sync` source | [`sync.md`](sync.md) §3.2, over the `listing` style | a connector feature with a nightly drop |

Nothing else: unlike [`sftp.md`](sftp.md) §1.3, this module's transport already
exists. TLS is [`net.md`](net.md) §3.6's mbedTLS upgrade — the one `http` uses —
and the control channel is text over a socket.

### §1.4. The consumers, and why this is a module and not code inside the adapter

The same argument [`sftp.md`](sftp.md) §1.5 makes: the `kind=ftp` adapter is not
the only caller, and the confinement, the bounds and the bounce refusal must not
be reachable only through a gateway.

---

## §2. The conceptual model

### §2.1. The control channel, and what a reply is

One socket, line-oriented, carrying commands out and **replies** back. A reply is
a three-digit code and its text; the **code decides** and the text is never
parsed for meaning (**P-5**) — a client that read the text would be a client one
vendor's wording change breaks.

RFC 959's **multiline** form: the first line carries the code and a hyphen, and
the reply ends at the line carrying the **same code and a space**. A reader that
ended at the first line beginning with three digits ends inside a reply whose
text a *peer* chose — which is how one reply becomes two and a client loses count
of which command it is reading. A multiline reply whose closing line never
arrives is `:protocol` and is refused rather than read forever.

The channel is line-oriented, which is why
[`file_surface.md`](file_surface.md) F-6's name check is not merely hygiene here:
**a CR inside a filename is a second command.**

### §2.2. The data connection, and the bounce (**P-1**)

Every transfer and every listing opens a **second** connection. In passive mode
the client dials, and the server's `227` (PASV) reply names an address — which
means a reply is **data from the peer that names an address this client is about
to dial**.

**Only the port is taken from the reply. The host is the control connection's
peer.** A client that dialed what the reply said is the FTP bounce, and it turns
a connector into a port scanner, or into a courier delivering a tenant's file to
a third party.

`EPSV` (RFC 2428) answers a **port and nothing else**, which closes this at the
protocol level rather than by a client's discipline — so this module **prefers
`EPSV`** and falls back to `PASV` only where a peer refuses it, with the fallback
still checked by the rule above.

### §2.3. The mode (**P-2**)

| `mode=` | What it is |
|---|---|
| `:passive` | the default. The client dials the data connection |
| `:active` | **a declared opt-in.** The client listens and the server dials it |

Active mode puts a listening socket on the client's side of every firewall for
the duration of every transfer. That is a posture a deployment may want and must
therefore **declare**; it is never one that arrives because a server asked for
it, and a session that would use it without the declaration is refused.

### §2.4. The TLS posture (**P-3**)

| `tls=` | What it is |
|---|---|
| `:explicit` | the session opens in the clear and issues `AUTH TLS`; the control channel upgrades ([`net.md`](net.md) §3.6) |
| `:implicit` | the session is TLS from the first octet and there is no `AUTH` command |

Both are **declared**, never discovered: a client that tried one and then the
other would be a client whose confidentiality depends on which attempt a
middlebox answered.

**The two connections are protected separately.** `PROT P` is a command of its
own, so "the session is encrypted" is not a fact about the octets — and the
quiet shape of a downgrade is a TLS control channel whose password never crosses
in the clear beside a **cleartext data channel carrying the file**. A gateway
declaring a posture requires **both**, and the check happens where the posture is
read rather than where the transfer starts.

**There is no `:opportunistic` and there will not be one.** A refused `AUTH TLS`
is a failed session, because an attacker on the path forces the fallback by
rewriting one reply.

**One TLS session across both channels.** A server may require every data
channel's handshake to **resume** the control channel's TLS session — vsftpd's
`require_ssl_reuse=YES`, its default — and refuses any other with
`522 SSL connection failed: session reuse required`. So the client keeps the
control channel's session (TLS 1.2: the negotiated session; TLS 1.3: the newest
ticket the server sent) and offers it on **every** data dial, taken again per
dial so a server that rotates tickets is offered its newest one. A server that
gave no session gets a fresh data handshake, as before. A `522` on a data
channel is the TLS posture's `CXER6801` naming session reuse (§3.5), never an
unclassified reply. Both ftps clients in this repository — this module's natives
and `io`'s `ftps://` carrier — take the data channel through the one helper
(`vcx/cxnet/ftps_data_tls_notd_wasm32_emcc.v`), so they cannot drift
(cx-platform-net#30).

### §2.5. The credential chain (**P-6**)

| Scheme | What the deployment binds |
|---|---|
| `basic` | a user handle and a password handle — [`connector.md`](connector.md) §4.2's chain, with that module's three refusals re-raised unchanged |
| `anonymous` | **nothing**, and that is the point: anonymous is a scheme an operator can read off the declaration |

A module that treated "no credential bound" as anonymous would make a forgotten
binding indistinguishable from a deliberate one, and `CXER6309` unreachable.

### §2.6. The binding — what a deployment supplies

`host=` and `port=` (deployment data, I-2), the bound `root=`
([`file_surface.md`](file_surface.md) §2.1, **required**), the credential
handles, the transport map ([`net.md`](net.md)'s TLS, timeout and proxy — the
same row `http` binds), a **narrowing** of the declared posture and mode, and the
bounds tightening. A deployment may make a posture stricter and never looser.

---

## §3. Semantics

### §3.1. Determinism, purity and the ring

The platform group: this module opens sockets. But **fourteen of its twenty-three defs are
pure** — the reply reader, the listing reader, the path and pair resolution, the
link target, the data-endpoint check, the TLS posture check, the name check, the
two bound checks, the binding check, the classification and the resume plan — and
`$now` is an argument wherever time enters. That is what makes §5's whole attack
corpus gradeable with no peer.

### §3.2. What this module decides, and what it reports

It **decides**: whether a path is inside the root, whether a listing entry's
target is, where a data connection may be dialed, whether the observed TLS
matches the declared posture, whether a name is a name, whether a plan is a safe
resume, whether an observation is inside a bound, and which error class a reply
code is.

It **reports**, and decides nothing about: retrying, waiting, walking, recording
(I-4, [`connector.md`](connector.md) §3.9.2).

### §3.3. The file surface — the instantiation of `file_surface.md`

[`file_surface.md`](file_surface.md) §7's section, for this module.

| Verb | Carried by | Note |
|---|---|---|
| `list` | `MLSD` on the data connection, `LIST` as the fallback | `MLSD` is preferred because it is **specified** (§3.4) |
| `stat` | `MLST` on the control channel | no data connection: `MLST` answers one fact line |
| `get` | `TYPE I`, `REST` where resuming, `RETR` on the data connection | the file ends when the connection closes (§5.1 class 6) |
| `put` | `TYPE I`, `REST` where resuming, `STOR` | `REST`+`STOR` and **not `APPE`**: `APPE` appends to whatever the file now holds, which is not "continue from octet 1024" and cannot be checked against an address |
| `rename` | `RNFR` then `RNTO` | **two commands**, and a module that resolved the first and passed the second through would move a file out of the bound tree in one exchange |
| `delete` | `DELE` for a file, `RMD` for an empty directory | neither is recursive |
| `mkdir` | `MKD` | one segment |

Every path is resolved by this module and sent whole (**P-7**): FTP has a
server-side **current directory**, so a `CWD` to an absolute path moves the whole
session, and a module that tracked the peer's cursor would be trusting the peer
for its own confinement.

**The three deltas** ([`file_surface.md`](file_surface.md) §7 item 3):

- **Harder to keep than elsewhere, in three places.** (1) The **second
  connection** and the bounce (§2.2) — a class [`sftp.md`](sftp.md) does not have
  at all. (2) **Negotiated confidentiality** (§2.4) — SSH is encrypted or it is
  not a session; FTP is encrypted if both channels were told to be. (3) The
  **line-oriented control channel** — a CR in a name is a second command, not
  only a log injection.
- **Cannot do at all:** FTP states **no wait** on a transient failure, so
  `:busy` carries no `retry-after=`; and a plain `LIST` output is whatever the
  server's directory lister prints, so it is read only where this module
  recognizes the shape and is `:protocol` otherwise (§3.4) — never guessed at,
  because a guess produces a **size** and a **date** that are then written into a
  record.
- **Adds, that the contract does not have:** two declared postures (`mode=`,
  `tls=`) and a transfer type that is not a setting (**P-4**). `TYPE A` rewrites
  line endings in flight, so a file's octets and its content address would differ
  between two servers for reasons no caller declared — which would break
  [`file_surface.md`](file_surface.md) §4's resume at its foundation. Every
  transfer is `TYPE I`.

### §3.4. Reading a listing

`MLSD` (RFC 3659) is a **specified** format: facts as `name=value;` pairs, then
the entry's name. Its `type`, `size` and `modify` facts are exactly the four
facts an `[entry]` carries ([`file_surface.md`](file_surface.md) §2.2), and a
`type=OS.unix=slink:<target>` fact is a `:link` whose target is resolved against
the root and refused where it escapes.

`LIST` has **no specification**: its output is a directory listing meant for a
person. This module reads the two shapes it recognizes and answers `:protocol`
for anything else (`CXER6819`) — it does **not** half-read one. A client that
guessed at a column would be guessing at a size and a date it then hands to a
caller as facts.

### §3.5. Classification — FTP reply codes onto the nine classes

[`file_surface.md`](file_surface.md) §6's closed set.

| Reply | Class | This module's code | Retryable |
|---|---|---|---|
| `2xx` on the verb's own command | — | — | a completion (`226` is the one statement FTP makes that a transfer finished) |
| `550` on a read of a path a listing named | `:not-found` | `CXER6808` | no |
| `550` on a delete of a directory with members | `:not-empty` | `CXER6811` | no |
| `550` on a `MKD` or a non-replacing `STOR` | `:exists` | `CXER6810` | no |
| `550` otherwise, `532` | `:denied` | `CXER6809` | no |
| `530` | `:denied` | `CXER6809` | no — the credential is bound, so a retry walks a partner's account into a lockout |
| `450`, `451`, `452` | `:busy` | `CXER6812` | **yes** |
| `421`, `425`, `426` | `:unavailable` | `CXER6800` | **yes** |
| `522` — the data channel did not resume the control channel's TLS session (§2.4) | `:protocol` | `CXER6801` | no — the same handshake is refused the same way |
| `500`, `501`, `502`, `504`, and anything unclassified | `:protocol` | `CXER6804` | no |

**`550` is the coarsest reply in the protocol** — "File unavailable" for four
different reasons — which is why `classify` takes the **verb** beside the code.
The text is not parsed to refine it (**P-5**).

**A digit is not a rule.** RFC 959 calls the whole `4xx` family "transient", so a
module could classify every unknown `4xx` retryable from the leading digit alone.
It does not: [`connector.md`](connector.md) §3.9.3 row 3 is a closed **table**,
and the safe default is the one that spends nothing.

---

## §4. The public function surface

### §4.1. The twenty-three defs

**The nine file-surface and session verbs** (the platform group, impure):
`open`, `close`, `list`, `stat`, `get`, `put`, `rename`, `delete`, `mkdir`.

**The fourteen decisions** (Ring 1, pure): the eleven
[`sftp.md`](sftp.md) §4.1 also has — `resolve`, `resolve-pair`, `link-target`,
`check-binding`, `check-name`, `check-bounds`, `bind-bounds`, `classify`,
`plan-transfer`, `read-listing`, `read-entry` — and **three of this protocol's
own**:

| Def | Answers |
|---|---|
| `read-reply` (`$text`) | the `[reply code= text=]` of §2.1, multiline form included, or `CXER6804` |
| `check-data-endpoint` (`$control-peer $reply`) | the endpoint to dial — **the peer's host, the reply's port** — or `CXER6802` (§2.2) |
| `check-tls` (`$posture $observed`) | `true`, or `CXER6801` (§2.4) |

`verify-host-key` has no counterpart here: FTPS authenticates its peer with a
certificate chain, which is [`net.md`](net.md) §3.6's and not this module's.

### §4.2. Ring, purity, capability and effects

| Defs | Ring | Purity | Capability | Effects |
|---|---|---|---|---|
| the fourteen above | 1 | pure | none, on any profile | none |
| `open`, `close` | 2 | impure | `net` | dials, holds and drops the control connection |
| the seven verbs | 2 | impure | `net` | commands, and a data connection where the verb needs one |

No `read` and no `write`: the local side is the caller's
([`file_surface.md`](file_surface.md) §2.3).

### §4.3. The `opts` every impure def takes

`timeout=` and the transport map ([`net.md`](net.md)'s), and `bounds=` tightening
§5 for one call. Nothing that changes a semantic, and in particular **no
`type=`** (**P-4**).

### §4.4. Verbs deliberately absent

`site`, `quote` or any raw-command escape hatch — a verb that sent an arbitrary
command would put every refusal in this page out of reach in one call;
`chmod`; a recursive `list`, `delete` or `put`; a `copy`; a `watch`.
[`file_surface.md`](file_surface.md) §3.8 says why for each.

---

## §5. Bounds, and the attack surface the corpus carries

The bounds are [`file_surface.md`](file_surface.md) §5's — entries per listing,
octets per transfer, seconds per transfer, the stall floor — unchanged, not
restated, lowered by a deployment and never raised. This module adds none.

The stall floor carries **more weight here than for SFTP**: an FTP data
connection has no framing at all, so "the file is finished" **is** the connection
closing. A peer that never closes is a transfer with no end and no error, and the
floor is the only thing that ends it.

### §5.1. The ten attack classes the corpus grades

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A path escaping the bound root** — and FTP makes it a single `CWD` | `CXER6805` | `ftp-001`, `ftp-002` |
| 2 | **A listing entry pointing out of the root** | `CXER6806` | `ftp-003` |
| 3 | **A PASV reply naming a third host — the bounce** | `CXER6802` | `ftp-004` |
| 4 | **A refused `AUTH TLS` read as a cleartext fallback** | `CXER6801` | `ftp-005` |
| 5 | **A cleartext data channel under a protected control channel** — the downgrade that looks secure in every log | `CXER6801` | `ftp-006` |
| 6 | **A listing over the bound** | `CXER6813` | `ftp-007` |
| 7 | **A transfer that never ends** | `CXER6815` | `ftp-008` |
| 8 | **Control bytes in a filename** — on this protocol, a second command | `CXER6807` | `ftp-009`, `ftp-077` |
| 9 | **Active mode with no declared opt-in** | `CXER6818` | `ftp-010` |
| 10 | **A resume the peer cannot honor, read as a restart from zero** | `CXER6816` | `ftp-052`, `ftp-053` |

---

## §6. Error codes

Band **`CXER6800–CXER6899`**, registered in
[`governance.md`](../process/governance.md) §9.6 **with this specification** (the
`audit` #1422 and `connector` #1430 precedent — every code below is asserted by a
conformance case that exists now). Allocated `6800–6819`; reserved `6820–6899`.

**The last two digits are aligned with [`sftp.md`](sftp.md) §6's** wherever the
class is the same, so an operator reading `CXER6708` and `CXER6808` reads "not
found, over SFTP" and "not found, over FTP" — one contract, two bands.

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6800` | `E_FTP_SESSION` | the control connection cannot be established, or is closed mid-operation (`:unavailable`; retryable) |
| `CXER6801` | `E_FTP_TLS` | `AUTH TLS` refused where the posture requires it; a data channel unprotected under a protected control channel; a posture a deployment loosened; a data channel the peer refused for not resuming the control channel's TLS session (`522`, §2.4) |
| `CXER6802` | `E_FTP_PASV` | a `227`/`229` reply naming a host that is not the control connection's peer, or one this module cannot read — **the bounce** |
| `CXER6803` | `E_FTP_AUTH` | the `USER`/`PASS` exchange failed under the bound credential |
| `CXER6804` | `E_FTP_PROTOCOL` | a reply this client cannot read, a multiline reply that never terminates, or an unclassified code (`:protocol`) |
| `CXER6805` | `E_FTP_PATH_ESCAPE` | a path that resolves outside the bound root (`:escape`, the caller's) |
| `CXER6806` | `E_FTP_LINK_ESCAPE` | a listing entry whose target resolves outside the bound root (`:escape`, the peer's) |
| `CXER6807` | `E_FTP_NAME_INVALID` | a name or a reply text carrying a path separator, CR, LF or NUL |
| `CXER6808` | `E_FTP_NOT_FOUND` | `:not-found` |
| `CXER6809` | `E_FTP_DENIED` | `:denied` |
| `CXER6810` | `E_FTP_EXISTS` | `:exists` |
| `CXER6811` | `E_FTP_NOT_EMPTY` | `:not-empty` |
| `CXER6812` | `E_FTP_BUSY` | `:busy`; retryable, and carries **no wait** — FTP states none |
| `CXER6813` | `E_FTP_LISTING_BOUND` | a listing over the entry bound, or a deployment raising a bound |
| `CXER6814` | `E_FTP_TRANSFER_BOUND` | a transfer over the octet bound |
| `CXER6815` | `E_FTP_TRANSFER_TIME` | a transfer over the duration bound, or with no progress for longer than the stall floor |
| `CXER6816` | `E_FTP_RESUME` | a partial that disagrees with the source, is longer than it, cannot be compared, or a peer that refuses `REST` |
| `CXER6817` | `E_FTP_ROOT_UNBOUND` | a binding with no `root=` |
| `CXER6818` | `E_FTP_MODE` | active mode with no declared opt-in; a data connection the client did not initiate under `:passive` |
| `CXER6819` | `E_FTP_LISTING_UNREADABLE` | a `LIST` output this module does not recognize and no `MLSD` available |

Codes this module does **not** define: `CXER0271`, `CXER45xx`
([`net.md`](net.md)'s, TLS included), and `CXER6310` / `CXER6309` / `CXER6311`
([`connector.md`](connector.md)'s credential chain) — re-raised unchanged.

---

## §7. Conformance

`conformance/platform/ftp.cxd`, **59 cases**, every one enforced since the module
landed (they were written first, advisory and red by construction). The round trips
the hermetic corpus cannot reach are `vcx/tests/ftp_real_socket_test.v`, against the
in-process FTPS test server on loopback — including its `require-reuse` posture
(vsftpd's `require_ssl_reuse=YES`): both postures x read, write, update, list
resume the control channel's session, and a client with none to offer reads
`CXER6801`.

| Band | Count | What |
|---|---|---|
| `ftp-001 … 010` | 10 | §5.1's ten attack classes, **first in the file** |
| `ftp-020 … 027` | 8 | the control channel, the data endpoint, the two postures, anonymous |
| `ftp-030 … 043` | 14 | §3.3's seven verbs instantiated |
| `ftp-050 … 055` | 6 | the resume arithmetic over `REST` |
| `ftp-060 … 066` | 7 | the bounds |
| `ftp-070 … 078` | 9 | §3.5's classification table (`ftp-078`: `522`, session reuse, has no `sftp` twin) |
| `ftp-080 … 084` | 5 | the platform-group capability lane |

**Hermetic**, and **twinned**: `ftp-050 … 066` carry the **same inputs and the
same expected answers** as `sftp-050 … 066`, and every other case whose twin
exists shares its last two digits. A reviewer diffing
`conformance/platform/ftp.cxd` against `conformance/platform/sftp.cxd` is reading
[`file_surface.md`](file_surface.md).

---

## §8. Capabilities

| Capability | Defs | Note |
|---|---|---|
| `net` | `open`, `close`, and the seven verbs | checked at the effect point, for **both** connections — the data connection is a dial like any other and the grant covers it or it does not ([`net.md`](net.md) §4.5) |
| — | the fourteen pure defs | none, on any profile |

---

## §9. Integration map — what `ftp` owes each module, and what it refuses

| Module / spec | What this module uses | What it must NOT do |
|---|---|---|
| [`file_surface.md`](file_surface.md) | the seven verbs, the two elements, the resume arithmetic, the bounds, the nine classes | restate a semantic of its §3, raise a bound of its §5, add a class to its §6, or let `TYPE A` rewrite octets beneath its §4 address |
| [`net.md`](net.md) | `dial` for both connections, the stream I/O of §3.4, the **TLS upgrade of §3.6** — the same one `http` uses — and the SSRF guard of §4.5 | implement TLS, build a second socket layer, or dial an address the reply named (§2.2) |
| [`connector.md`](connector.md) | nothing — the kit calls **this** module (§3.14), never the reverse | walk, retry, budget, record or wait (I-4) |
| [`sync.md`](sync.md) | nothing — a capture is written over this module's `list` | own a watermark or a cadence |
| [`sftp.md`](sftp.md) | **nothing.** The two modules share a contract, not a dependency | reach into the other, or take a default from it — a shared page is the seam, and a call between them would be a second one |
| [`crypto.md`](../stdlib/crypto.md) | nothing directly — the certificate chain is [`net.md`](net.md)'s | verify a chain itself |

---

## §10. Decisions, collected

| Id | What it settles here |
|---|---|
| **1430-e** | this module exists, its ring, namespace, spec, corpus and code path; and **one file-surface contract shared with `sftp`** — §3.3, and §7's twin rule is how it stays one |
| **1430-c** | the kit executes every connection type with a protocol module; §3.2's "reports" column is this module's half |
| **1430-d** | the adapter declares and the engine enforces; `mode=` and `tls=` are first-class in the declaration and in the record, never flattened ([`connector.md`](connector.md) §3.14.1, §3.14.4) |
| **1430-g** | the ingest of a kind whose description describes no operations — [`connector.md`](connector.md) §3.14.9 |
| **INT-18** | the contract is its own normative page, instantiated here |

---

## §11. Completeness checklist

| # | The issue's deliverable | Where |
|---|---|---|
| 1 | RFC 959 control channel over `net` | §2.1, §4.1's `read-reply`, `ftp-020 … 022` |
| 2 | **passive mode only by default; active mode a declared opt-in** | §2.3, P-2, `ftp-010`, `ftp-023`, `ftp-024` |
| 3 | FTPS explicit (`AUTH TLS`) and implicit, TLS through the fork's mbedTLS like `http` | §2.4, §9's `net` row, `ftp-025`, `ftp-026` |
| 4 | auth `basic` through the handle chain, plus **anonymous as a declared scheme** | §2.5, P-6, `ftp-027` |
| 5 | the `kind=ftp` adapter per [`connector.md`](connector.md) §3.9: the gateway fragment `mode=`, `tls=`, `root=`; a directory listing as its pagination style; reply codes into §3.3's closed set; the audit `subject=` the host and path | [`connector.md`](connector.md) §3.14, `connector-800 … 849` |
| 6 | attack corpus first: a path escaping the root, a listing over the bound, **a PASV reply pointing at a third host (the bounce)**, a transfer that never ends, a TLS downgrade, control bytes in a filename | §5.1, `ftp-001 … 010` |
| 7 | one file-surface contract specified once and instantiated by both modules | [`file_surface.md`](file_surface.md), and §3.3 here |

---

**End of `cx-platform/ftp` §1–§11.**
