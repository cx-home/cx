# `cx-platform` — the file surface: one contract, instantiated by every module that carries a file drop

**Status:** New (integrator, under **RULED: 1430-e** —
[`ledger/rulings_2026_09_14_connector_catalog_1430e.md`](../../../ledger/rulings_2026_09_14_connector_catalog_1430e.md)),
placed by **INT-18**
([`ledger/rulings_2026_09_15_file_surface_placement_int18.md`](../../../ledger/rulings_2026_09_15_file_surface_placement_int18.md)).

1430-e asked for **one file-surface contract shared with `sftp`**, "so a connector
feature written against a drop directory does not care which of the two carries
it". This page is that contract, stated once. `sftp` ([`sftp.md`](sftp.md),
#1457) and `ftp` ([`ftp.md`](ftp.md), #1458) each **instantiate** it; a later
object-storage kind instantiates the same page (1430-e's catalog, #1464).

A module that instantiates this page states its own **mapping** — which protocol
operation carries each verb, which protocol code lands in which error class —
and **restates none of the semantics below**. A reader who wants to know what
`get` means reads this page; a reader who wants to know which packet carries it
reads the module's.

---

## §0. Placement — what this page is, and what it is not

This page is **not a module**. It declares no `[?lib]` surface, has no
namespace, no source file, no corpus of its own and **no `[module]` row in
[`registry/modules.cxd`](../../../registry/modules.cxd)** — the
[`composition.md`](composition.md) §0 precedent exactly (OL-15: placement is
decided before the specification is written, and INT-18 placed this page in the
platform group's specification directory beside the modules that instantiate it rather
than in the module index it sits next to).

It carries one registry line and only one: a `[catalog ring=2]` row naming its
path, so `make placement-gate` reads it as a claimed page rather than an
unclaimed specification (RULED: 1427-a, 1427-g). A catalog row is not a module
row — it claims a page that no surface can claim.

**Why a page and not a module.** A module is a namespace with a public surface,
a corpus and code. This contract has none of those and must not: its whole
content is *what two other modules must agree about*. Made a module, it would
need a namespace nobody imports, an implementation with no protocol beneath it,
and a corpus grading a surface that never runs — and each instantiation would
then be a wrapper around it rather than an instantiation of it. Made a section
of `sftp.md`, it would be `ftp` depending on `sftp` for a contract neither owns,
which is the divergence 1430-d was written against.

---

## §1. Scope

### §1.1. What this contract fixes, and what it leaves to the module

| Fixed here | The module's |
|---|---|
| The seven verbs, their names, their parameter lists and their answers (§3) | Which protocol operation carries each one, and what it costs |
| The `[listing]` and `[entry]` elements, and the four facts an entry carries (§2.2) | How those facts are read off the protocol's own reply |
| The bound root, and that no path and no link escapes it (§2.1) | Where the root comes from — a binding field, a gateway attribute — and how a path is written on the wire |
| The resume arithmetic, and the idempotency statement it buys (§4) | Which command asks for an offset, and whether the peer supports one |
| The three bounds and the stall floor (§5) | Nothing — a module may lower them and may not raise them |
| The nine error classes, and which are retryable (§6) | Which of its protocol's codes lands in which class |
| That a transfer's plan carries no octets and no credential (§4.4) | — |

### §1.2. Invariants

Numbered, so an instantiation can cite them and a reviewer can check them.

| # | Invariant |
|---|---|
| **F-1** | **The root is bound, and nothing leaves it.** Every path a verb takes is resolved against the session's bound root; a path that resolves outside it is refused, and so is a link on the far side whose target resolves outside it. There is no default root and no "the peer's home directory" (§2.1). |
| **F-2** | **A listing is complete, or it is a refusal.** There is no state in which a caller holds part of a directory and cannot tell (§3.1). |
| **F-3** | **An entry carries four facts and no protocol.** Name, kind, size, modified — the same element from every instantiation (§2.2). |
| **F-4** | **A transfer is resumable by an offset and an address, or it is not resumable.** A resume whose partial does not agree with the source is refused and never restarted silently (§4). |
| **F-5** | **A verb answers the outcome it had.** "Already there", "not there", "not empty" and "not allowed" are four different answers, not one (§6). |
| **F-6** | **A name is one path segment.** A name carrying a separator, CR, LF or NUL is refused where it enters, in both directions (§2.2). |
| **F-7** | **Nothing recursive, nothing implicit.** No recursive delete, no implicit parent directories, no automatic overwrite. Each is a loop inside a verb whose refusals nobody can see (§3.8). |
| **F-8** | **The plan is not the payload.** What a transfer decides — the path, the offset, the remainder, the address — is safe to record; the octets and the credential are neither carried in it nor recorded (§4.4). |

---

## §2. The conceptual model

### §2.1. The bound root — the one thing a session is confined to

A session is opened against a **root**: an absolute path on the peer beneath
which every path of that session resolves. The root is **deployment data** and
is bound, never defaulted — a session with no bound root is refused at binding
time, because a session with no root is a session with no confinement and every
path beneath it would be every path on the peer.

Resolution is **lexical and normalizing**, and it is performed by the module
before anything is written on the wire:

- a relative path is joined to the root and normalized;
- an absolute path is resolved **against the root** exactly as a relative one
  is — an absolute path is not a way around the root, and a module that treated
  one as "already resolved" would have a root any caller steps over by typing a
  leading slash;
- a path that resolves outside the root is **refused**, for where it *resolves*
  and never for the characters it contains;
- a **link on the far side** whose target resolves outside the root is refused
  too, with **a code of its own** — the blame is different (a path escape is the
  caller's, a link escape is the peer's filesystem), and an operator who reads
  one and acts on the other acts on the wrong party.

A verb taking **two** paths resolves **both** (§3.5). A deployment may **narrow**
the root and may not widen it.

### §2.2. An entry, and a listing

```cx
[listing path='/srv/drop/in' complete=true
  [entry name='orders-1.csv' kind=:file size=2048 modified='2026-09-14T09:00:00Z']
  [entry name='orders-2.csv' kind=:file size=4096 modified='2026-09-14T09:05:00Z']
  [entry name='archive' kind=:dir modified='2026-09-01T00:00:00Z']]
```

`kind=` is the closed set `:file`, `:dir`, `:link`, `:other`. `size=` is absent
for a kind that has none. `modified=` is the peer's own instant, recorded as it
was given and never adjusted against a local clock. An `:link` entry carries
`target=` as the peer stated it, **already resolved against the root** — which
is where F-1's link refusal happens.

**A name is one path segment** (F-6). A name carrying a path separator, CR, LF or
NUL is refused **where it enters** rather than escaped at each of the four places
it would otherwise reach — a log line, an audit record, a local path and the next
call's request. This is not only a hygiene rule: on a line-oriented protocol a CR
inside a name is a second command.

`complete=` says whether this listing is the whole of the directory (F-2). A
paged listing carries `complete=false` and the caller continues; a listing that
could not be completed is a refusal and never a short answer.

### §2.3. A transfer

A transfer moves octets between the peer and a **sink or source the caller
supplies**. This contract never names the local side: whether the bytes land in
a file, a store document or a stream is the caller's, and so is the capability
that costs. What the contract fixes is the **plan** — where the transfer starts,
how much is left, and what must agree for a resume to be safe (§4).

---

## §3. The seven verbs

Every verb takes the session and a path resolved per §2.1. A verb's **answer** is
a value or a refusal from §6's classes; there is no third outcome and no partial.

### §3.1. `list` — the members of one directory

Answers a `[listing]` (§2.2) of **one** directory. Not recursive (F-7): a caller
that wants a tree walks it, and each level is a resolution that can be refused on
its own.

A listing is bounded by §5's entry count and is **complete or a refusal** (F-2).
Where a peer pages a directory, the continuation is the **last entry name** of
the page — the only value a directory offers that a second call can resume from,
and the one that still means something when the directory changed between the two
calls. It is not a cursor the peer minted and it is not an offset.

An **empty directory is an ordinary completion**, not an error: for a drop
directory it is the normal state on a day nobody wrote to it.

### §3.2. `stat` — one entry

Answers the `[entry]` of §2.2 for one path — `list` of one member, the same
element with the same four facts, because a caller that had to read two shapes
for one fact would be reading two contracts.

`stat` answers **what the entry is** and never what it points at: a `:link` is a
`:link`, and a caller that wants the target reads `target=`. A `stat` that
silently followed would make F-1's link refusal unreachable through this verb.

### §3.3. `get` — octets from the peer

Takes the path and a sink; answers a `[transfer]` (§4). Resumable (§4). Bounded
by §5's byte count, duration and stall floor. `get` of a directory is a refusal
in the class the peer's own answer lands in, never a listing.

### §3.4. `put` — octets to the peer

Takes the path and a source; answers a `[transfer]`. Resumable by the **same
arithmetic** in the other direction: the offset is what the far side already
holds, and the address that must agree is the one of the bytes already written.
One computation, two verbs.

`put` **never overwrites implicitly** (F-7). A `put` onto an existing path whose
partial does not continue it is the `:exists` class, and a caller that means to
replace says so by deleting first — which is a call an operator can see in the
record.

### §3.5. `rename` — one path to another

Takes two paths and resolves **both** against the root (§2.1). This is the verb
where a confinement written for a single path leaks: a module that checked only
the source would let one call move a file out of the bound tree.

`rename` is the only move this surface has. There is no copy: a copy is a `get`
and a `put`, and stating it as two verbs is what lets the bounds of §5 see it.

### §3.6. `delete` — one path

Removes one file, or one **empty** directory. Not recursive (F-7) — a verb that
erased a tree from one call is the verb every file-drop incident is written
about — and a non-empty directory is its own class (§6), not a flavour of
"denied", because the operator's next action differs.

`delete` of an absent path answers `:not-found` and **does not swallow it into a
success**. A delete that reported success for a path it never saw would look
idempotent while hiding the one fact — the drop was never there — that tells an
operator a run did nothing.

### §3.7. `mkdir` — one directory

Makes **one** directory (F-7). There is no `parents=` and no implicit tree: a
caller that wants three levels writes three calls, each a resolution that can be
refused on its own. An existing directory is the `:exists` class.

### §3.8. What is deliberately absent, and why

| Absent | Why |
|---|---|
| a recursive `list` or `delete` | a loop inside a verb whose per-level refusals nobody can see (F-7) |
| a `copy` | a `get` and a `put`; stated as two verbs, the bounds of §5 see both halves |
| an implicit `overwrite` | a replacement an operator cannot find in the record |
| `chmod`, `chown`, a permission model | this is a drop contract, not a filesystem; a permission is the peer's and shows up here only as `:denied` |
| a watch or a notification | a change feed is a capture mode, and it belongs to [`sync.md`](sync.md) over whichever module carries the drop |
| a text/binary mode | a mode that rewrote octets in flight would make two peers disagree about a file's content address (§4). Every transfer is octets |
| a local path, a local capability | the local side is the caller's, and so is what it costs (§2.3) |

---

## §4. The resumable transfer

### §4.1. The plan

```cx
[transfer path='in/orders-1.csv' offset=1024 remaining=1024
          address='sha2-256:ab12cd34' resumed=true complete=false]
```

Computed **purely**, from the request and whatever partial the caller already
holds, before anything is transferred:

- `offset` = the partial's byte count;
- `remaining` = `size` − `offset`;
- `resumed` = whether `offset` is non-zero;
- `complete` = `remaining` is zero.

### §4.2. The three refusals

1. **The partial disagrees with the source.** The partial's content address is
   checked against the address the plan is made under. A resume that appended the
   second half of a *new* file onto the first half of an *old* one produces a
   file that never existed anywhere and passes every byte count — the one
   corruption a size check cannot see.
2. **The partial is longer than the source.** Not a transfer that is nearly done:
   a source that shrank, or a partial from a different file. Neither is
   resumable, and the refusal says so rather than computing a negative remainder.
3. **There is nothing to compare, or the peer cannot resume.** A source the peer
   offers no way to address, or a peer that refuses an offset, is **refused** and
   **not silently restarted from zero** — a restart is a second full transfer the
   caller did not ask for and no budget planned.

The mirror of (3): with **no** partial there is nothing to compare, so a source
that cannot be addressed is transferred whole. An address is a requirement of
*resuming*, not of *transferring*.

### §4.3. The idempotency statement

A transfer whose partial already holds every byte under the same address
**transfers nothing and answers complete**. That is the whole of what makes `get`
and `put` safe to repeat after a crash in the window between the last octet and
the record of it — and it is a statement about this contract, not a claim about
any peer: a `put` is idempotent *under this arithmetic*, and a caller that skips
the arithmetic gets a protocol's own semantics instead.

### §4.4. The plan is not the payload (F-8)

The plan carries the path, the offset, the remainder and the address. It carries
**no octets** and **nothing from the credential chain**, which is what makes it
safe for an instantiation's caller to record — and it is exactly the set of
fields the connector kit's audit detail is built from
([`connector.md`](connector.md) §3.13.4, §3.14.4).

---

## §5. The bounds

Every bound is a **ceiling** a deployment may lower and may not raise. A value
outside its bound is a refusal naming the bound, never a truncation.

| Bound | Ceiling | Class (§6) |
|---|---|---|
| entries per listing | 10 000 | `:bound` |
| octets per transfer | 4 GiB | `:bound` |
| seconds per transfer | 3 600 | `:bound` |
| the **stall floor** — the longest interval with no progress | 60 s | `:bound` |

Every bound is **inclusive**: a directory of exactly the entry bound is a
complete answer and not a refusal. The edge is stated because an off-by-one here
is a drop that works for a year and fails on the day a partner adds one more
file.

**Why a stall floor and not only a duration.** A peer sending one octet a minute
never reaches the octet bound and never finishes. Two numbers close it — a total
duration and the longest interval with **no progress** — and the second is the
one that matters, because a slow transfer that is progressing is ordinary (a
partner on a bad link is not an attack) and a stopped one is not. The floor
measures the interval, never the rate.

**`$now` is an argument.** Every bound decision is a pure function of the request,
the observation and an instant the caller supplies — which is why a stalled
transfer is graded with no clock and no peer.

---

## §6. The error classes — the closed set every instantiation maps onto

Nine classes. An instantiation names **which of its protocol's codes lands in
which class**; it adds no class, and a code it does not classify lands in
`:protocol` and is **not retryable, never "unknown"** — the safe default is the
one that spends nothing ([`connector.md`](connector.md) §3.9.3 row 3).

| Class | Meaning | Retryable |
|---|---|---|
| `:not-found` | the path is not there | no — it will not appear because we asked again |
| `:denied` | the peer refuses this operation for this credential | no — the credential is bound, so the same credential fails the same way |
| `:exists` | the target is already there and this verb does not replace | no |
| `:not-empty` | a directory delete over a directory with members | no |
| `:busy` | the peer could not do it **this time** — a lock, a quota, a full disk | **yes** |
| `:unavailable` | the session is gone; the operation did not happen | **yes** |
| `:bound` | a bound of §5 was reached | no |
| `:escape` | the resolved path, or a link's target, leaves the bound root | no |
| `:protocol` | the peer answered something this instantiation cannot read, or does not carry this operation | no |

**Two classes are retryable and seven are not**, and the two that are share one
property: the peer has stated that it did **not** do the thing. That is the same
reasoning [`connector.md`](connector.md) §3.3's 5xx row rests on, read at the
layer that actually knows.

**An instantiation raises a code of its own band per class** — the classes are
this page's, the codes are the module's, so an operator reading `CXER6708` and
`CXER6808` reads "not found, over SFTP" and "not found, over FTP" without this
page owning a band it could not assert a case for.

**One exception: [`s3.md`](s3.md).** `cx-platform/s3` is `cx-stdlib/io`'s own
object carrier, not a separate client, so it raises io's codes (`CXER3401` …
`CXER3423`, the S3 error code as `cause=`) and has no band of its own — one
situation keeps one code whether it is reached through the module or through
`[$io:read-file "s3://…"]` (DESIGN-2125,
[cx-private#2125](https://github.com/cx-home/cx-private/issues/2125)).

**The peer's own message is not carried into the class.** A message carrying CR,
LF or NUL is refused for the same reason a name is (F-6), rather than escaped at
each place that renders it.

---

## §7. Instantiating this page — what a module owes it

A module that carries a file drop instantiates this page by writing **one
section**, named *"The file surface — the instantiation of `file_surface.md`"*,
containing exactly:

1. **A verb table** — the seven verbs in one column, the protocol operation that
   carries each in the other, and the answer where it differs from §3's.
2. **A class table** — this protocol's codes in one column, §6's nine classes in
   the other, and this module's own code per class.
3. **The three deltas, if it has any** — what this protocol makes *easier* to get
   wrong (the section says so), what it cannot do at all (the section says so
   rather than pretending), and what it adds that this page does not have.

And it owes the rest of this page **nothing**: it does not restate a semantic, a
bound, the resume arithmetic or a class meaning. A sentence here that reappears
in a module page is a sentence that will diverge.

**Its corpus owes the twin cases.** Where two instantiations exist, the cases
that grade *this page's* decisions — the resume arithmetic and the bounds —
carry the **same inputs and the same expected answers** in both corpora, with
aligned case numbers, so a reviewer comparing the two files is comparing one
contract (`conformance/platform/sftp.cxd` `sftp-050 … 066`,
`conformance/platform/ftp.cxd` `ftp-050 … 066`).

---

## §8. Integration map — what this page owes each module, and what it refuses

This page calls nothing and is called by nothing: it is instantiated. The rows
below are therefore what each neighbour may take **from an instantiation of this
contract**, and what the contract refuses to let it take.

| Module / spec | What it takes from an instantiation | What it must NOT do |
|---|---|---|
| [`sftp.md`](sftp.md) (#1457) | the seven verbs, the `[listing]`/`[entry]` elements, the resume arithmetic, the bounds and the nine classes — instantiated over the SFTP subsystem | restate a semantic of §3, raise a bound of §5, add a class to §6, or make its mapping a second contract |
| [`ftp.md`](ftp.md) (#1458) | the same, instantiated over RFC 959 and its data connections | the same three refusals — and in particular, never let a protocol mode (`TYPE A`) rewrite octets beneath §4's address |
| [`connector.md`](connector.md) (#1430) | a `kind=` adapter over either instantiation: a verb is a directory walk or a file transfer, the listing is the `listing` pagination style's page, and the plan of §4.1 is the audit detail's field set | see a protocol's octets (I-13), hold a socket outside the `[link]` the adapter opened, or flatten the plan's fields into a generic `option=` (RULED: 1430-d) |
| [`sync.md`](sync.md) (#1434) | a drop directory walked as a source: the last entry name is the continuation a watermark persists, and an entry's `modified=` is a version | invent a second walk, or treat a listing that refused as a listing that ended |
| [`net.md`](net.md) | nothing directly — the sockets are the instantiating module's | — |
| an object-storage kind (#1464's catalog) | this same page, instantiated a third time | — |

**The refused direction.** This page never depends on an instantiation: a
sentence here that is true only of SSH, or only of RFC 959, is a sentence in the
wrong file. That is the check §7's "owes the rest of this page nothing" is the
other half of.

---

## §9. Decisions, collected

| Id | What it settles, and where it is normative here |
|---|---|
| **1430-e** | one file-surface contract shared by `sftp` and `ftp`, "so a connector feature written against a drop directory does not care which of the two carries it" — this whole page, and §7 is how a third instantiation joins |
| **1430-c** | `sftp` is a platform-group protocol module and the connector kit executes it as a `kind=` adapter — §8's `connector` row |
| **1430-d** | the engine owns the loop invariants and the adapter declares everything kind-specific; the details of a connection stay first-class — §8's "never flatten" refusal |
| **INT-18** | this page's placement: a normative page in the platform group's specification directory, no module row, one `[catalog]` row, with an integration map — §0 |
| **OL-15** | placement is decided before the specification is written — §0 |
| **COMP-1** | every page under the platform group's specification directory states its own seams — §8 |

---

**End of `cx-platform` file surface §0–§9.**
