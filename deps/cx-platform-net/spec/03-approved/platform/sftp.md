# `cx-platform/sftp` — the SSH file transfer module

```cx
[module-meta name=sftp ring=2 tier=B status=current
  [standard ref='RFC 4251' title='The Secure Shell (SSH) Protocol Architecture']
  [standard ref='RFC 4252' title='The Secure Shell (SSH) Authentication Protocol']
  [standard ref='RFC 4253' title='The Secure Shell (SSH) Transport Layer Protocol']
  [standard ref='RFC 4254' title='The Secure Shell (SSH) Connection Protocol']
  [standard ref='draft-ietf-secsh-filexfer-02' title='SSH File Transfer Protocol, version 3']]
```

**Status:** Current — landed under #1457 (RULED: SSHL-1). Specified as New (integrator, under **RULED: 1430-c** —
[`ledger/rulings_2026_09_14_connector_transports_1430c.md`](../../../ledger/rulings_2026_09_14_connector_transports_1430c.md)
— with **1430-d**, **1430-e**
([`ledger/rulings_2026_09_14_connector_catalog_1430e.md`](../../../ledger/rulings_2026_09_14_connector_catalog_1430e.md))
and **1430-g**
([`ledger/rulings_2026_09_14_connector_ingest_1430g.md`](../../../ledger/rulings_2026_09_14_connector_ingest_1430g.md))),
placed by that ruling's table and by **INT-18**
([`ledger/rulings_2026_09_15_file_surface_placement_int18.md`](../../../ledger/rulings_2026_09_15_file_surface_placement_int18.md)):
The platform group, `cx-stdlib/sftp` → `cx-platform/sftp`, corpus
`conformance/platform/sftp.cxd`, code `vcx/cxnet/stdlib_sftp_notd_wasm32_emcc.v` (its wasm twin `stdlib_sftp_d_wasm32_emcc.v`). Issue #1457.

**Specification and corpus first, code after — and the code has landed.**
`stdlib/sftp.cx` carries every decision of §4.1 as a pure def, and
`vcx/cxnet/stdlib_sftp_notd_wasm32_emcc.v` the octets beneath them over the
transport §1.3 records (RULED: SSHL-1); every case of the corpus is enforced
(§7). The corpus was written first, advisory and red by construction, and that
red list was the implementation worklist (the `audit` #1422 and `connector`
#1430 precedent, RULED: S-2).

---

## §1. Scope

This module is **a session and a mapping**. The session is SSH to one peer, with
its host key verified against a bound known-hosts handle and its credential
resolved through the deployment's handle chain. The mapping is the seven-verb
file surface of [`file_surface.md`](file_surface.md), instantiated over the SFTP
subsystem.

Everything the file surface means — what `get` does, what a `[listing]` is, how
a resume is computed, what the bounds are, which error classes exist — is that
page's and **is not restated here** (§3.3). What is here is SSH: the session, the
host key, the authentication, the subsystem's own status codes, and the three
places this protocol makes the contract's rules easier or harder to keep.

### §1.1. Boundaries — what this module owns, and what it does not

| Owned here | Owned elsewhere |
|---|---|
| The SSH session: host-key verification, authentication, the SFTP subsystem, the `[link]` a caller holds | The socket: [`net.md`](net.md) §3.2 dials and §3.4 reads and writes it |
| The mapping of seven verbs onto SFTP operations, and of SFTP status codes onto nine error classes | The verbs' meaning: [`file_surface.md`](file_surface.md) §3, §6 |
| The pure decisions: path resolution, link resolution, host-key comparison, the resume plan, the bound check | The arithmetic those decisions implement: [`file_surface.md`](file_surface.md) §2.1, §4, §5 |
| Nothing about walking, retrying, budgeting or recording | The kit: [`connector.md`](connector.md) §3.13 executes this module as `kind=sftp` |
| Nothing about cryptography | [`crypto.md`](../stdlib/crypto.md) §3.8's primitives, and the transport §1.3 decides |

### §1.2. Invariants

| # | Invariant |
|---|---|
| **S-1** | **The host key is verified before the credential is resolved.** A session whose peer is not the bound one never sees a private key or a password (§2.1). |
| **S-2** | **There is no trust-on-first-use, and no option for one.** A host with no row in the bound known-hosts is refused; the first use is exactly the use an attacker arranges (§2.1). |
| **S-3** | **A rotated key is a binding change, never a re-pin.** A peer whose key rotated legitimately and a peer being impersonated are identical from here, so this module never tells them apart (§2.1). |
| **S-4** | **The credential is a handle.** [`connector.md`](connector.md) §4.2's chain and its three refusals, unchanged and not re-coded (§2.2). |
| **S-5** | **Every decision is pure.** Path resolution, link resolution, host-key comparison, status classification, the resume plan and the bound check are functions of their arguments, and `$now` is one of them (§4.2). |
| **S-6** | **This module implements none of [`file_surface.md`](file_surface.md) twice.** It maps; it does not restate (§3.3). |

### §1.3. The SSH transport (RULED: SSHL-1)

**Taken: option (a)** (owner, letter 4 (a), RULED: 1457-a; recorded as SSHL-1).
The transport is **libssh2 behind the V fork** — `thirdparty/libssh2` and
`vlib/net/ssh2`, recorded with a `v_fork_register.cxd` row — with the fork's
own **mbedTLS** as its crypto backend: one crypto stack, and no second TLS or
crypto implementation. The module stays out of the wasm builds: there every verb
keeps its capability check and a granted call is refused `CXER6700`, so the wasm
linker sees no libssh2 symbol and the stub headers gain none. The rest of this
section is the record of the choice as it was put to the owner.

**Host-key algorithms.** The client reads `ecdsa-sha2-nistp256`, `-nistp384`
and `-nistp521`, `ssh-ed25519`, and `rsa-sha2-512` / `rsa-sha2-256` / `ssh-rsa`
host keys, offered in that order and narrowed by `open` to the algorithms the
bound known-hosts rows pin. mbedTLS carries no Ed25519, so an `ssh-ed25519`
host-key signature is checked by [`crypto.md`](../stdlib/crypto.md) §3.8's
Ed25519 inside the same build (`vlib/net/ssh2` exports the check libssh2's
mbedTLS backend calls) — one crypto stack still, and VERIFICATION only:
ed25519 key exchange, ed25519 user keys and ed25519 host certificates are not
offered (cx-private#1746, the owner's ruling (a)). A server whose only host key
is `ssh-ed25519` is served; before this it was refused `CXER6704`.

**V's fork carries no SSH client.** Every other platform-group protocol module in this
tree reached its wire through something already in the build — `http` over
[`net.md`](net.md) with the fork's **mbedTLS**, `imap` and `smtp` the same. SSH
has no such thing, so the code phase of this issue begins with an addition that
is a decision and not an implementation detail. **The owner takes it; this
section states the two options, the trade-off, and a recommendation.**

**Option (a) — a vetted C library behind the fork, the mbedTLS precedent.**
The candidate is **libssh2**: BSD-licensed, C89, no dependency of its own beyond
a crypto backend, and able to use **mbedTLS** as that backend — which this fork
already carries and already stubs. Adopting it costs exactly what mbedTLS cost:
a `third_party/v` pin bump recorded with a `v_fork_register.cxd` row, and **every
symbol the fork code names defined** in
`scripts/wasm/stubs/mbedtls/_cx_stub_common.h`'s sibling for the new library, so
the wasm profile still links (the wasm stub rule). Its SFTP layer implements the
v3 subsystem, which is the version this module specifies (§3.1).

**Option (b) — SSH in V, over [`net.md`](net.md) and
[`crypto.md`](../stdlib/crypto.md).** Four layers, written and reviewed here:
the **transport** (RFC 4253 — binary packet protocol, key exchange, the
negotiated MAC or AEAD, rekeying), the **host key** (RFC 4253's algorithms, and
S-1's verification), the **authentication** (RFC 4252 — `publickey` and
`password`), the **connection** layer (RFC 4254 — one session channel), and on
top of them the **SFTP subsystem v3** itself. The primitives all exist in
[`crypto.md`](../stdlib/crypto.md) §3.8 (Ed25519, X25519) — what does not exist
is the protocol around them.

| | (a) a vetted C library behind the fork | (b) SSH written in V |
|---|---|---|
| What is written here | the binding, the stub list, a pin row | four RFCs of protocol, plus the subsystem |
| What is reviewed here | a binding and a version pin | a key exchange, a MAC, a rekey and an auth state machine |
| Failure mode of a mistake | the library's, and it is public and fixed upstream | **silent** — a KEX or MAC defect does not fail a test, it fails a threat model, and nobody outside this tree is looking |
| Attack surface added | a C dependency in the address space | a new protocol implementation, in a memory-safe language |
| The wasm profile | a stub list per the existing rule; the profile links and refuses at run time | no stubs needed |
| A CVE | upstream publishes and fixes; the cost here is a pin bump | ours to find and ours to fix, with no upstream |
| Crypto agility | the library's roster, which tracks the ecosystem | ours, and it must be tracked deliberately |
| Time to a working `get` | short | long, and the long part is the part that must not be rushed |
| 1085-e ("CX owns the protocols") | satisfied: this module owns the SEMANTICS, the surface and the confinement; the library carries octets | satisfied more literally, at the cost above |

**Recommendation: (a), libssh2 over the fork's mbedTLS.** Three reasons, in
order. First, the failure mode: everything in column (b) that can go wrong goes
wrong *quietly*, and a transport whose defects are invisible to a corpus is the
worst thing to write from scratch in a release whose evidence is fixtures.
Second, precedent inside this tree: `soap` assembles WS-Security over
[`saml.md`](../stdlib/saml.md)'s shipped canonicalizer and signer rather than
becoming a second signer, and `http` reaches TLS through mbedTLS rather than
writing TLS in V — "CX owns the protocols" has consistently meant the semantics,
the surface and the refusals, never the primitives. Third, the cost of (a) is a
cost this tree already pays and already has a rule for: a pin, a register row and
a stub list.

**What the recommendation does not settle, and the owner should weigh:** (a) puts
a second C library in the address space of every deployment that binds an `sftp`
gateway, and the wasm profile gains a second stub surface to keep honest. If that
is the line, (b) is the alternative and its cost is the table's — and in that
case the transport should be its own issue with its own corpus, because it is a
larger piece of work than everything else in #1457 put together.

**Nothing below depends on which is taken.** §3, §4, §5 and §6 are the module's
surface and its decisions; both options sit beneath §4.2's four impure defs.

### §1.4. Named landings — spec'd here, unbuilt elsewhere, with their consumer

| Landing | Where it lands | Consumer |
|---|---|---|
| the SSH transport of §1.3 | `third_party/v`: `thirdparty/libssh2` and `vlib/net/ssh2` (SSHL-1) | this module's `open` |
| `kind=sftp`'s adapter | [`connector.md`](connector.md) §3.13, the `kind=sftp` row and arms of the kit's `stdlib/connector.cx` (the kit carries no V code, RULED: RS-25) | the kit |
| a drop directory as a `sync` source | [`sync.md`](sync.md) §3.2, over the `listing` style | a connector feature with a nightly drop |

### §1.5. The consumers, and why this is a module and not code inside the adapter

The `kind=sftp` adapter is not the only caller. A feature that reads a partner's
drop without the kit, a `sync` capture over a directory, and an operator verb
that puts one file all reach the same session — and each of them needs the same
confinement, the same host-key discipline and the same bounds. Written inside the
adapter, those would be reachable only through a gateway, and the second caller
would write them again.

---

## §2. The conceptual model

### §2.1. The session — the host key before everything

`open` performs, in this order and no other:

1. **dial** the bound host and port ([`net.md`](net.md) §3.2);
2. **verify the host key** against the bound known-hosts handle — the row is
   keyed by **host and port** and carries an **algorithm** and a **fingerprint**,
   and all three must agree;
3. **authenticate** with the credential the deployment bound;
4. **start the SFTP subsystem** and confine the session to the bound root.

Step 2 before step 3 is **S-1**, and it is the whole reason the order is
normative: a session that authenticated first would hand a private key or a
password to whoever answered the port.

Three refusals live in step 2, and they are **three** because the operator's next
action differs each time:

- the host has **no row** → the known-hosts refusal. Not an incident: a binding
  nobody wrote. **There is no trust-on-first-use** (S-2), and a bound-and-empty
  known-hosts handle is not "no policy" — it is a policy that trusts nothing.
- the row exists and the **fingerprint differs** → the mismatch refusal, naming
  both fingerprints so an operator can compare them against what the peer's owner
  published. **Never a re-pin** (S-3).
- the row exists and the **algorithm differs** → the same refusal: the algorithm
  is part of the pin, and negotiating down to an algorithm the host has no row
  for is the host-key half of a downgrade.

`open` is **idempotent per binding**: a second `open` of the same
`(deployment, feature, tenant, gateway)` answers the same `[link]`, which is what
makes a retry after a lost session re-establish rather than leave a second
session on the peer. `close` is idempotent, the `io`/`net` posture.

### §2.2. The credential chain

`auth=` names a scheme and a **handle**, never a value (**S-4**). Two schemes:

| Scheme | What the deployment binds |
|---|---|
| `public-key` | a private-key handle, and a passphrase handle where the key has one |
| `password` | a password handle |

The three refusals are [`connector.md`](connector.md) §4.2's — a value in a
declaration, a value rendered into a record, a scheme with no binding — **raised
with that module's codes and not re-coded in this band**. One refusal, one code,
whichever layer counted; the chain is scheme, handle, binding, one session, and
this module is not exempt from it.

The known-hosts handle is bound the same way and is **not a credential**: it is
public data whose integrity matters and whose secrecy does not, which is why it
is named separately (§2.3) and why its absence is its own code.

### §2.3. The binding — what a deployment supplies

| Field | What it is |
|---|---|
| `host=`, `port=` | the peer. Deployment data: the partner's test drop in one deployment and the real one in another (I-2) |
| `root=` | the bound root ([`file_surface.md`](file_surface.md) §2.1). **Required** — there is no default and no "the peer's home directory", and a session with no root has no confinement |
| `known-hosts=` | the handle whose content is the pinned rows |
| the credential handles | §2.2 |
| the bounds tightening | [`file_surface.md`](file_surface.md) §5's ceilings, lowered and never raised |

---

## §3. Semantics

### §3.1. Determinism, purity and the ring

The platform group: this module opens a socket. But **every decision it makes is pure**
(S-5) — twelve of its twenty-one defs take their arguments and answer, with no
clock, no capability and no handle, and `$now` is an argument wherever time
enters. That is what makes the whole of §5's attack corpus gradeable with no peer
and no listener, and it is the same split [`connector.md`](connector.md) §6 rests
on.

The subsystem version is **SFTP v3** (`draft-ietf-secsh-filexfer-02`), which is
what essentially every deployed server speaks. A peer offering only a lower
version is `:protocol`; a peer offering a higher one is spoken to at v3.

### §3.2. What this module decides, and what it reports

It **decides**: whether a path is inside the root, whether a link's target is,
whether a host key is the bound one, whether a name is a name, whether a plan is
a safe resume, whether an observation is inside a bound, and which error class a
status is.

It **reports**, and decides nothing about: whether to retry, how long to wait,
how many pages to walk, what to record. Those are the kit's, once, for every kind
(I-4, [`connector.md`](connector.md) §3.9.2) — and they are equally the caller's
where there is no kit.

### §3.3. The file surface — the instantiation of `file_surface.md`

[`file_surface.md`](file_surface.md) §7's section, for this module. The verbs'
semantics, the `[listing]` and `[entry]` elements, the resume arithmetic, the
bounds and the nine classes are **that page's** and are not restated.

| Verb | Carried by | Note |
|---|---|---|
| `list` | `SSH_FXP_OPENDIR` / `SSH_FXP_READDIR` until `SSH_FX_EOF`, then `SSH_FXP_CLOSE` | the subsystem answers **name and attributes together**, so an entry's four facts come back without a second call |
| `stat` | `SSH_FXP_LSTAT` | `LSTAT` and never `STAT`: `stat` answers what the entry **is** ([`file_surface.md`](file_surface.md) §3.2), and `STAT` follows a link — which would make the link refusal unreachable through this verb |
| `get` | `SSH_FXP_OPEN` (read), `SSH_FXP_READ` at an offset, `SSH_FXP_CLOSE` | the offset is a **parameter of every read**, which is why a resume costs nothing extra here |
| `put` | `SSH_FXP_OPEN` (write), `SSH_FXP_WRITE` at an offset, `SSH_FXP_CLOSE` | the same; `put` opens without truncation, so a resume appends at the offset the plan computed |
| `rename` | `SSH_FXP_RENAME` | both paths resolved ([`file_surface.md`](file_surface.md) §3.5) |
| `delete` | `SSH_FXP_REMOVE` for a file, `SSH_FXP_RMDIR` for an empty directory | the kind decides which, from `stat`'s answer; neither is recursive |
| `mkdir` | `SSH_FXP_MKDIR` | one segment |

**The three deltas** ([`file_surface.md`](file_surface.md) §7 item 3):

- **Easier to keep than elsewhere:** the transfer is offset-addressed by
  construction, so §4's resume is the protocol's own idiom rather than an
  extension of it; and a listing arrives with attributes, so an entry needs no
  second round trip whose answer could differ.
- **Harder:** the subsystem has a **symbolic-link verb** and servers use it, so
  the link escape of [`file_surface.md`](file_surface.md) F-1 is not theoretical
  here — `SSH_FXP_READLINK`'s answer is resolved against the root and refused
  before it is followed, and the entry is **not silently dropped from the
  listing** (a listing that quietly omitted it would hide the peer's state).
- **Cannot do at all:** SFTP states **no wait** on a transient failure, so
  `:busy` carries no `retry-after=` and this module invents none.

### §3.4. Classification — the SFTP status codes onto the nine classes

[`file_surface.md`](file_surface.md) §6's closed set. This module names which of
its statuses lands where; it adds no class, and a status it does not classify is
`:protocol` and **not retryable, never "unknown"**.

| SFTP status | Class | This module's code | Retryable |
|---|---|---|---|
| `SSH_FX_OK` | — | — | a completion |
| `SSH_FX_EOF` | — | — | a completion: end of directory, end of file |
| `SSH_FX_NO_SUCH_FILE` | `:not-found` | `CXER6708` | no |
| `SSH_FX_PERMISSION_DENIED` | `:denied` | `CXER6709` | no |
| `SSH_FX_FILE_ALREADY_EXISTS` | `:exists` | `CXER6710` | no |
| `SSH_FX_DIR_NOT_EMPTY` | `:not-empty` | `CXER6711` | no |
| `SSH_FX_FAILURE` | `:busy` | `CXER6712` | **yes** |
| `SSH_FX_CONNECTION_LOST`, `SSH_FX_NO_CONNECTION` | `:unavailable` | `CXER6700` | **yes** |
| `SSH_FX_OP_UNSUPPORTED`, `SSH_FX_BAD_MESSAGE`, anything unclassified | `:protocol` | `CXER6704` | no |

`SSH_FX_FAILURE` is the one status whose retry can succeed: it is the
subsystem's own word for "my end could not do it **this time**" — a lock, a
quota, a full disk — which is [`connector.md`](connector.md) §3.3's 5xx
reasoning read at the layer that knows. `:unavailable` is retryable for the
opposite reason: the session is gone, so the operation **did not happen**.

The peer's own message is carried nowhere until it has passed the name check:
CR, LF or NUL in it is refused (`CXER6707`), because the record and the log line
it would reach are the same two places a filename reaches.

---

## §4. The public function surface

### §4.1. The twenty-one defs

**The nine file-surface and session verbs** (the platform group, impure):
`open`, `close`, `list`, `stat`, `get`, `put`, `rename`, `delete`, `mkdir`.

**The twelve decisions** (Ring 1, pure):

| Def | Answers |
|---|---|
| `resolve` (`$root $path`) | the resolved absolute path beneath the root, or `CXER6705` |
| `resolve-pair` (`$root $from $to`) | both, resolved; `rename`'s two-path form |
| `link-target` (`$root $entry`) | the entry's target resolved beneath the root, or `CXER6706` |
| `verify-host-key` (`$known-hosts $host $port $key`) | `true`, or `CXER6701` / `CXER6702` — fail-closed, `true`-or-raise ([`crypto.md`](../stdlib/crypto.md) §3.6's contract) |
| `check-binding` (`$binding`) | the findings of §2.3, **reported and not refused** |
| `check-name` (`$name`) | the name, or `CXER6707` |
| `check-bounds` (`$bounds $observed [$now]`) | `true`, or the bound's refusal |
| `bind-bounds` (`$ceiling $bounds`) | the effective bounds, or `CXER6713` on a raise |
| `classify` (`$status`) | the class and this module's code, with `retryable=` |
| `plan-transfer` (`$request $partial`) | the `[transfer]` of [`file_surface.md`](file_surface.md) §4.1, or `CXER6716` |
| `read-listing` (`$root $names`) | the `[listing]` of [`file_surface.md`](file_surface.md) §2.2 |
| `read-entry` (`$root $path $attrs`) | one `[entry]` |

### §4.2. Ring, purity, capability and effects

| Defs | Ring | Purity | Capability | Effects |
|---|---|---|---|---|
| the twelve above | 1 | pure | none, on any profile | none |
| `open`, `close` | 2 | impure | `net` | dials, holds and drops a session |
| the seven verbs | 2 | impure | `net` | one or more subsystem round trips |

**No `read` and no `write`.** The octets a `get` answers and a `put` sends go to
and from a sink or source **the caller supplies** ([`file_surface.md`](file_surface.md)
§2.3), so the local capability is the caller's and this module asks for none.
A module that took `write` to save a file for you would be deciding where your
data lands.

### §4.3. The `opts` every impure def takes

`timeout=` and the transport map are [`net.md`](net.md)'s and are passed through
unchanged; `bounds=` tightens §5 for one call beneath what the binding bound.
Nothing else: an option that changed a semantic would be a second contract beside
[`file_surface.md`](file_surface.md).

### §4.4. Verbs deliberately absent

`symlink` and `readlink` as **public** verbs (this module resolves links to
refuse them, and a caller that could create one could create the escape F-1
refuses); `chmod`, `chown`, `setstat`; a recursive `list`, `delete` or `put`; a
`copy`; a `watch`. [`file_surface.md`](file_surface.md) §3.8 says why for each,
and this module adds no exception.

---

## §5. Bounds, and the attack surface the corpus carries

The bounds are [`file_surface.md`](file_surface.md) §5's — entries per listing,
octets per transfer, seconds per transfer, the stall floor — **unchanged, not
restated, and lowered by a deployment but never raised**. This module adds no
bound of its own: a protocol that needed a fifth number would be a protocol whose
contract was written for something else.

### §5.1. The ten attack classes the corpus grades

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A path escaping the bound root** — `..` above it, and an absolute path that is not a way around it | `CXER6705` | `sftp-001`, `sftp-002` |
| 2 | **A symlink out of the root** — the escape the caller cannot commit and the peer can | `CXER6706`, **its own code** because the party an operator acts on is different | `sftp-003` |
| 3 | **A host-key mismatch, and an unknown host** — the two shapes of "this is not the peer we bound", and the second is the one that matters: no trust-on-first-use | `CXER6701`, `CXER6702` | `sftp-004`, `sftp-005` |
| 4 | **A listing over the bound** — a directory with ten million entries is one call | `CXER6713` | `sftp-006` |
| 5 | **A transfer over the octet bound** — measured on what has been SEEN, never on what the peer announced | `CXER6714` | `sftp-007` |
| 6 | **A transfer that never ends** — one octet a minute reaches no octet bound and never finishes; the stall floor is what closes it | `CXER6715` | `sftp-008` |
| 7 | **Control bytes in a filename** — the value that travels from the peer into a log line, a record, a local path and the next call | `CXER6707` | `sftp-009`, `sftp-032`, `sftp-077` |
| 8 | **A resume whose partial disagrees** — the second half of a new file on the first half of an old one passes every byte count | `CXER6716` | `sftp-010`, `sftp-052`, `sftp-053` |
| 9 | **A credential value in a binding** | `CXER6310`, [`connector.md`](connector.md)'s, re-raised | `sftp-025` |
| 10 | **A session with no bound root** — no confinement, refused at binding time and not defaulted | `CXER6717` | `sftp-027` |

---

## §6. Error codes

Band **`CXER6700–CXER6799`**, registered in
[`governance.md`](../process/governance.md) §9.6 **with this specification** —
the `audit` precedent of #1422 and the `connector` precedent of #1430, because
every code below is asserted by a conformance case that exists now. Allocated
`6700–6717`; reserved `6718–6799`.

Blame is two-handed: a code is either the **deployment's** (a binding that is
wrong or absent) or the **peer's** (an answer this module will not take). The
CALLER's own refusals — a credential in a declaration, a capability denial — are
other modules' codes and are re-raised, never re-coded.

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6700` | `E_SFTP_SESSION` | the session cannot be established, or is lost mid-operation (`:unavailable`; retryable) |
| `CXER6701` | `E_SFTP_HOST_KEY` | the peer's key differs from the bound row in fingerprint or algorithm; carries both fingerprints |
| `CXER6702` | `E_SFTP_KNOWN_HOSTS` | no row for this host and port; the handle is unbound, unreadable or empty. **Never a first-use pin** |
| `CXER6703` | `E_SFTP_AUTH` | the authentication exchange failed under the bound credential |
| `CXER6704` | `E_SFTP_PROTOCOL` | a message this client cannot read, an unsupported operation, a version below v3, or an unclassified status (`:protocol`) |
| `CXER6705` | `E_SFTP_PATH_ESCAPE` | a path that resolves outside the bound root (`:escape`, the caller's) |
| `CXER6706` | `E_SFTP_LINK_ESCAPE` | a link whose target resolves outside the bound root (`:escape`, the peer's) |
| `CXER6707` | `E_SFTP_NAME_INVALID` | a name or a peer message carrying a path separator, CR, LF or NUL |
| `CXER6708` | `E_SFTP_NOT_FOUND` | `:not-found` |
| `CXER6709` | `E_SFTP_DENIED` | `:denied` |
| `CXER6710` | `E_SFTP_EXISTS` | `:exists` |
| `CXER6711` | `E_SFTP_NOT_EMPTY` | `:not-empty` |
| `CXER6712` | `E_SFTP_BUSY` | `:busy`; retryable, and carries **no wait** — SFTP states none |
| `CXER6713` | `E_SFTP_LISTING_BOUND` | a listing over the entry bound, or a deployment raising a bound |
| `CXER6714` | `E_SFTP_TRANSFER_BOUND` | a transfer over the octet bound |
| `CXER6715` | `E_SFTP_TRANSFER_TIME` | a transfer over the duration bound, or with no progress for longer than the stall floor |
| `CXER6716` | `E_SFTP_RESUME` | a partial that disagrees with the source, is longer than it, or cannot be compared |
| `CXER6717` | `E_SFTP_ROOT_UNBOUND` | a binding with no `root=` |

Codes this module does **not** define, because another module owns them:
`CXER0271` (a capability refusal), `CXER45xx` ([`net.md`](net.md)'s socket and
TLS refusals), `CXER37xx` ([`crypto.md`](../stdlib/crypto.md)'s), and
`CXER6310` / `CXER6309` / `CXER6311` ([`connector.md`](connector.md)'s
credential chain) — re-raised unchanged rather than re-coded here.

---

## §7. Conformance

`conformance/platform/sftp.cxd`, **59 cases**, every one enforced since the module
landed (they were written first, advisory and red by construction). The round trips
the hermetic corpus cannot reach — the order of `open` against a live peer, the seven
verbs over a session, the attack classes and a truncated transfer resumed — are
`vcx/tests/sftp_real_socket_test.v`, against an in-process SSH/SFTP test server
on loopback (`vcx/cxnet/sftp_test_server_notd_wasm32_emcc.v`).

| Band | Count | What |
|---|---|---|
| `sftp-001 … 011` | 11 | §5.1's ten attack classes, **first in the file because they were written first**, and a truncated transfer resumed from the partial it left |
| `sftp-020 … 027` | 8 | the session: the host key before the credential, the three verification refusals, the binding |
| `sftp-030 … 043` | 14 | §3.3's seven verbs instantiated |
| `sftp-050 … 055` | 6 | the resume arithmetic and its idempotency statement |
| `sftp-060 … 066` | 7 | the bounds, their inclusive edges and the deployment's tightening |
| `sftp-070 … 077` | 8 | §3.4's classification table |
| `sftp-080 … 084` | 5 | the platform-group capability lane — `CXER0271` under the empty grant |

**Hermetic.** No case carries a `grant=`, a port, a key file or a store URL, and
`$now` is always an argument. The impure half is present as its capability-denial
lane only (the #1028 lesson: a deny case never reaches the shape it names), and
the round trips against a real peer belong in a live lane written with the code.

**The twin rule.** `sftp-050 … 066` grade
[`file_surface.md`](file_surface.md)'s own decisions and carry the **same inputs
and the same expected answers** as `ftp-050 … 066` in
`conformance/platform/ftp.cxd` — one contract, two instantiations, and a
reviewer diffing the two files is reading the contract.

---

## §8. Capabilities

| Capability | Defs | Note |
|---|---|---|
| `net` | `open`, `close`, and the seven verbs | checked at the effect point. A bare `--allow-net` does not reach loopback or a private range ([`net.md`](net.md) §4.5), so a deployment pointing this module at an internal drop scopes the grant to it |
| — | the twelve pure defs | none, on any profile |

No `read` and no `write` (§4.2): the local side is the caller's.

---

## §9. Integration map — what `sftp` owes each module, and what it refuses

| Module / spec | What this module uses | What it must NOT do |
|---|---|---|
| [`file_surface.md`](file_surface.md) | the seven verbs, the two elements, the resume arithmetic, the bounds, the nine classes | restate a semantic of its §3, raise a bound of its §5, or add a class to its §6 |
| [`net.md`](net.md) | `dial`, the stream I/O of §3.4, the timeout mechanisms of §2.4, the SSRF guard of §4.5 | build a second socket layer, or reach an address the grant does not cover |
| [`crypto.md`](../stdlib/crypto.md) | §3.8's Ed25519 and X25519 primitives, and §3.6's fail-closed verification contract | hold a key beyond one session, or implement a primitive |
| [`connector.md`](connector.md) | nothing — the kit calls **this** module (§3.13), never the reverse | walk, retry, budget, record or wait: every one of those is the kit's, once (I-4) |
| [`sync.md`](sync.md) | nothing — a capture is written over this module's `list` | own a watermark or a cadence |
| [`audit.md`](audit.md) | nothing directly — the record is the caller's | write a record of its own |
| `third_party/v` (SSHL-1, §1.3) | the SSH transport — libssh2 over the fork's mbedTLS — pinned with a `v_fork_register.cxd` row; the wasm build compiles none of it | bump a pin without the row, or name a libssh2 symbol from a file the wasm build compiles |

---

## §10. Decisions, collected

| Id | What it settles here |
|---|---|
| **1430-c** | `sftp` is a new platform-group protocol module, and the kit executes it as the fifth transport of the order http → db → graphql → soap → sftp |
| **1430-d** | the adapter declares; the engine enforces. Everything in §3.2's "reports" column is this module's half of that split |
| **1430-e** | one file-surface contract shared with `ftp` — §3.3 is the instantiation, and §7's twin rule is how it stays one |
| **1430-g** | the ingest of a kind whose description describes no operations — [`connector.md`](connector.md) §3.13.9, not this page |
| **INT-18** | the contract is its own normative page, instantiated here; this module's placement is 1430-c's table |
| **1085-e** | CX owns the protocols and the kit; §1.3's recommendation is that sentence applied to a transport CX does not have |
| **SSHL-1** | §1.3: the transport is libssh2 behind the V fork with the fork's mbedTLS its crypto backend, one crypto stack (the owner's letter 4 (a), 1457-a) |

---

## §11. Completeness checklist

| # | The issue's deliverable | Where |
|---|---|---|
| 1 | the session, host key verified against a bound known-hosts handle, **never trust-on-first-use by default** | §2.1, S-1/S-2/S-3, `sftp-004`, `sftp-005`, `sftp-020 … 024` |
| 2 | password and public-key auth through the handle chain | §2.2, S-4, `sftp-025 … 027` |
| 3 | the file surface — `list`, `stat`, `get`, `put`, `rename`, `delete`, `mkdir` | §3.3, `sftp-030 … 043` |
| 4 | resumable transfers | §4.1 and [`file_surface.md`](file_surface.md) §4, `sftp-050 … 055` |
| 5 | size and time bounds | §5, `sftp-060 … 066` |
| 6 | the `kind=sftp` adapter: a verb is a directory walk or a file transfer; pagination is the directory listing in §2.2's page style; SSH/SFTP status codes into §3.3's closed set; the audit `subject=` the host and path (I-5) | [`connector.md`](connector.md) §3.13, `connector-700 … 749` |
| 7 | attack corpus first: a path escaping the root, a symlink out of it, a host-key mismatch, a listing over the bound, a transfer that never ends, a filename carrying control bytes | §5.1, `sftp-001 … 011` |
| 8 | **V's fork has no SSH client** — which of (a) a vetted C library behind the fork and (b) SSH in V; the owner took (a): libssh2 behind the fork, mbedTLS its crypto backend | **§1.3** (RULED: SSHL-1) |

---

**End of `cx-platform/sftp` §1–§11.**
