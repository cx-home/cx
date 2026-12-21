# `cx-platform/sync` — incremental sync: the cursor/watermark contract, and the three ways a source is captured

```cx
[module-meta name=sync tier=D status=current ring=1
  [standard ref='RFC 3339' title='Date and Time on the Internet: Timestamps (every instant a watermark records, and the only ordering an instant cursor has)']
  [standard ref='RFC 9110' title='HTTP Semantics (the conditional-request vocabulary a polling source offers, read through http and never re-parsed here)']
  [standard ref='RFC 7162' title='IMAP CONDSTORE/QRESYNC (the worked shape of a provider delta: an epoch plus a monotone ordinal, expressed THROUGH this contract by a consumer)']
  [standard ref='RFC 6902' title='JSON Patch (named to be refused: a delta here is a STATE, never a patch — I-3)']]
```

**Status:** Current. Authored 2026-09-13 for **#1434** (#728 component 3) under **RULED: 1434-a**
(`ledger/rulings_2026_09_13_incremental_sync_1434.md`), with **RULED: 1085-e** decision 2
(`ledger/rulings_2026_09_13_mail_hosting_deferred_connector_line_1085e.md`) and **RULED: 728-CK-1 …
728-CK-10** (`ledger/rulings_2026_09_06_connector_is_a_feature_728.md`,
`ledger/rulings_2026_09_06_connector_open_items_728.md`) as the inherited line. Every decision was
recorded before this document existed.

The corpus was written **before the implementation** — `conformance/platform/sync.cxd` existed and
was red by construction while §1–§15 fixed every value (§10). `status=new` flipped to `current` —
already reflected in the module-meta above — across SYNC waves 1, 2a and 2b (`974212654`,
`9188a7012`, `290e9e492`), which landed `stdlib/sync.cx`'s thirteen Ring 1 defs, its seven
platform-group verbs and the host's `[sync]` boot arm in turn (RULED: SYNC-1, SYNC-2, SYNC-3,
SYNC-4, SYNC-5, SYNC-6, SYNC-7, SYNC-8, SYNC-9) — the `audit` precedent of #1422 and the
`connector` precedent of #1430 (RULED: SYNCT-1). SYNC-7, which kept log-based capture out of the
first phase, was REVERSED by the owner for v0.18 (cx-platform-connector#27, RULED: STREAM-1):
`mode=log` executes over a sqlite change table (§3.4.1) and over postgres's logical decoding
(§3.4.2) and over mysql's binary log (§3.4.3).

**Placement, stated before the spec rather than discovered after it (OL-15).** The platform group, pure
CX in the connector package (`repo=cx-platform-connector`) — the module reaches `store`, `journal`,
`sched` and the connector engine. Namespace `cx-platform/sync`, `ring=1`; #1427's rename already
landed, so no normative sentence names the `cx-stdlib/` prefix, and the prefix appears only inside
`[?lib …]` examples. `code=none`, source `stdlib/sync.cx`, corpus `conformance/platform/sync.cxd`
(`ring=1`), band `CXER6400–6499`; the granted round trips are `vcx/tests/sync_live_test.v` in this
repository, run by the front door's `test-connector-real-lanes` the way it runs
`connector_live_test.v` (RULED: SYNC-1). That placement is not prose here: it is this module's row in
`registry/modules.cxd` — `ring=1 ns=cx-platform`, spec and corpus present, `code=none` — and `make
placement-gate` refuses a tree where any of the dimensions disagrees with it (RULED: 1427-f, OL-15,
1434-a, SYNC-1).

Siblings: [`connector.md`](connector.md), whose engine pages every polled source and whose
`[gateway]` row this module's `[capture]` declaration is a child of — the kit owns one call and one
walk, this module owns the loop around them across time; [`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md), which owns the
watermark's and the dedup index's durability and owns every content address this module compares;
[`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md), which owns the stream captured changes land on, its chain, its order and
its retention; [`sched.md`](../stdlib/sched.md), which owns every cadence and from which this module takes
none of its own; [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md), which records every capture run (§4.4);
[`live.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/live.md) §8, which owns the closed rung ladder a gateway declares and the ingest
dedup-key rule this module implements rather than restates; [`db_access.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/core/db_access.md)
and [`sql.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/sql.md), the backends a log-based capture reads a position from; and
[`code.md`](../core/code.md) §10.2, whose resilience directives are the retry, backoff, rate limit
and timeout of every call this module makes — it writes none of them.

**How to read a normative sentence here.** Every sentence in §1–§9 is a claim a conformance case can
fail, and §10 names the family that grades it; §15 holds the two together and is itself gradeable —
a capability, a bound or an error code with no section or no case family is a **defect in this
document**, not a note. A paragraph or block marked **(illustrative)** is not graded and states a
rationale, a comparison or an example.

---

## §1. Scope

`cx-platform/sync` is the **contract that makes a source incremental**: a per-source, resumable,
durable cursor; the three ways a change is captured; and the arithmetic that makes a restart replay
without double-counting. It is what turns a consumer's surface from *polled whole* into *updated in
place*, with the journal as the record of every change taken.

A sync is not a new kind of thing. It is a **connector feature's ingest** (`connector.md` §1.4
consumer 2) given durable state: the same engine, on the deployment's cadence, appending to the
feature's adapter stream, with a watermark in the store so the next run starts where the last one
stopped. There is no sync document, no sync package kind and no sync catalog.

### §1.1. Boundaries — what this module owns, what it does not, and the line 1085-e drew

| Owned here | Owned elsewhere |
|---|---|
| The watermark: its shape, its monotonicity, its persistence contract (§2.4, §3.5) | The durability: `store` writes it and `journal` holds the changes |
| The three capture modes and their algorithms (§3.2, §3.3, §3.4) | The call and the walk: `connector` pages the source (`connector.md` §3.1, §3.2) |
| The dedup key, as a content address over a declared identity (§2.5) | The address: `store` computes every `sha2-256:` content address (`store.md` §11) |
| What a restart replays and what it never replays (§4.7) | The chain and the order: `journal` §4.2, §4.3, §4.4 |
| The refusal when a source's epoch changed under a watermark (§3.7) | The provider's epoch itself: a consumer declares where to read it |
| Per-source budgets, the cadence FLOOR and the delta bound (§4.3, §8) | The cadence: `sched`'s `every` / `cron`, driven by the deployment |
| The record of every capture run (§4.4) | The sink: `audit` owns the record shape, `journal` its durability |
| The vocabulary a connector declares so the engine knows which mode a source supports (§2.1) | The schema that carries it: `feature.cxs` (§1.3, a named landing) |

**The line (RULED: 1085-e decision 2).** CX owns the **contract** — the cursor, the watermark, the
dedup key, the three capture modes, the refusals — and the **polling-diff baseline** every connector
gets for free. A provider's specific delta mechanism is the **consumer's**: a directory graph's
delta links, a CRM's modification stamps, a mailbox's `UIDVALIDITY`/`MODSEQ`. This is not a deferral
and is not a gap: it is invariant **I-9** below, stated as a guarantee the contract owes rather than
a list CX declined to write. A consumer expresses a provider mechanism by declaring, in its own
connector feature, *where* the token lives, *how* it is compared and *what* invalidates it — and the
engine carries, persists, resumes, dedups, journals and audits it without knowing whose it is.

**What CX needs internally, by grep (2026-09-13).** Nothing in the tree is a synced source waiting
for this module. The one external API the tooling speaks to is the issue tracker, through the `gh`
CLI as a subprocess; the registries a build reads are git remotes and the store, not incrementally
synced endpoints. **No internal sync is named by this document**, and one that later becomes
necessary arrives as an ordinary feature under the same rules as a consumer's.

### §1.2. Invariants

- **I-1 — the watermark is the only thing that carries state between runs.** It is small, it is one
  element, it is serializable, it is persisted in `store`, and nothing else a run produced is
  required to start the next one. A sync that needed a warm cache to be correct would be a sync that
  is wrong after the first restart.
- **I-2 — the journal append precedes the watermark commit, always.** A run appends every delta it
  decided, and only then commits the advanced watermark. The crash window therefore **duplicates**
  and never **loses**, and the duplicate is absorbed by I-4. The reverse order loses changes
  silently, which is the single most common defect in the field and is unrepresentable here (§3.5).
- **I-3 — a delta names a STATE, never a difference.** `op=:change` carries the record and its
  content address, not a patch against a prior version. A patch is order-dependent and
  replay-sensitive; a state is idempotent under every fold that reads the latest per identity, which
  is what makes I-2's duplicate harmless and §7.3's guarantee provable rather than hoped for.
- **I-4 — dedup is by CONTENT ADDRESS over a DECLARED identity, and by nothing else.** The key is
  `(source, identity, address)` where `identity` is the `key=` CXPath's value over the decoded
  record and `address` is the `store` content address of that record's canonical bytes (`store.md`
  §11) — the `live.md` §8 ingest dedup rule, implemented here rather than restated. No timestamp
  heuristic, no field-subset comparison, no "looks the same" is ever a dedup decision.
- **I-5 — a watermark never moves backwards, and never moves past an unappended delta.** An advance
  that would regress the cursor under its `kind=`'s own ordering refuses `CXER6404`; an advance
  attempted before the run's deltas are on the journal is unrepresentable, because `advance` is pure
  and `run` calls it only after the append returned (§3.1 step 7).
- **I-6 — a mode is never silently downgraded.** A `mode=log` declaration against a backend this
  engine reads no log from refuses `CXER6401` at open — in v0.18 every backend but sqlite, whose
  log is the change table §3.4.1 installs, and postgres, whose log is its WAL read through the
  replication slot §3.4.2 makes, and mysql, whose log is its binary log read as a replica reads it
  (§3.4.3) — and a log that lost a position refuses `CXER6413`
  rather than read on past the gap (§3.4); a `mode=provider-delta` with no declared token path
  refuses `CXER6400`. Falling back to polling would answer a consumer's `:complete-ordered`
  requirement with `:snapshot-diff` data, which is `live.md` §8's refuse-to-lie rule and its
  `CXER5077` reason.
- **I-7 — this module holds no credential and opens no socket of its own.** Every byte it reads
  from a source travels through a `connector` handle the deployment bound, so `connector.md` §4.2's
  custody chain is the whole of this module's credential story and this document adds nothing to it
  and weakens nothing in it. A credential value in a `[capture]` declaration, a watermark, a delta,
  an audit record or a status refuses `CXER6310` — `connector`'s code, not a second one.
- **I-8 — deletion is observable only where the mode can see absence.** A polling-diff over an
  unfiltered page set can see that an identity is gone; a polling-diff filtered by a `since-param=`
  cannot, and neither can a provider delta that reports only what changed. `deletes=observable` on a
  mode that cannot see absence refuses `CXER6417` at open — a refusal rather than a sync that simply
  never emits a delete and looks healthy for a year.
- **I-9 — the contract is complete without CX writing a provider's delta mechanism.** A consumer can
  make any source incremental — one CX has never heard of — using only the `[capture]` vocabulary
  (§2), this module's twenty verbs (§6), the connector kit and the deployment binding (§4): no CX
  change, no CX release, no CX permission. §15's checklist is the proof obligation for that sentence
  and §13 is its worked demonstration (RULED: 1085-e, 1434-a).
- **I-10 — a sync never depends on `flow`.** It runs on the deployment's or the runner's cadence
  with no run in existence, exactly as a connector's ingest does. Flow depends on features; a
  feature's ingest never depends on flow (RULED: CK-6, §12.3).
- **I-11 — one source, one advancing writer.** Two runners advancing one source's watermark
  concurrently produce a cursor that is neither's; `run` takes a per-source lease and a second
  holder refuses `CXER6414`. This is the `live.md` §8 adapter-is-only-client posture at the
  watermark rather than at the stream.
- **I-12 — a sync's reach is its connector's.** This module adds no capability and narrows none: a
  run executes inside the deny narrowing the deployment computed for the feature whose gateway it
  reads (CK-10, `connector.md` §4.5), and a run that reached another feature's host would be
  refused there, by `CXER0271`, before this module saw a byte.

### §1.3. Named landings — spec'd here, unbuilt elsewhere, each with its consumer

These are not deferrals of this document's own work. Each is a sentence this document depends on
that is written in ANOTHER spec and not yet in the tree; each names where it lands and what this
module does meanwhile. A named landing that acquires no consumer is a defect.

| Landing | Where it is written | State on this tree (grep, 2026-09-13) | What this module does until then |
|---|---|---|---|
| `[capture]` as a child of `[gateway]` and of `[verb]` | `feature.cxs` — the schema that already carries `[gateway]`, `[paginate]` and `[verb via=]` (RULED: CK-2, CK-9) | ABSENT: `feature.cxs` carries `[elem paginate [card "0..1"]]` on both and no `capture` element | §2.1 is the normative shape and `validate` (§6.1) reports every finding against it, so an author and a gate read the same verdict the schema will enforce; the schema row is a one-element addition with no attribute change to `[gateway]` itself (§14.3, FLAG) |
| A `sync` row in `audit.md` §11's closed module registry | `audit.md` §11 — "a specification sentence that says audit with no row here is a defect in that specification" | ABSENT for `sync`, and ABSENT for `connector` too | §4.4 fixes the record shape and the `[capture-run]` detail element completely, so the row is transcription rather than design; until it exists `audit:emit` would answer `CXER6201` on `module=sync`, which is the fail-closed behavior and not a silent write (§14.3, FLAG) |
| `[?retry]` honors `retry-after=` on the err | `code.md` §10.2.1 (RULED: CK-8) | the backoff computation landed (#1331 CLOSED); the `retry-after=` read did not | inherited unchanged from `connector.md` §1.3 — this module declares the envelope and reads none of it |
| The secret-handle-as-capability slice | #728 component 6 | unstarted | I-7: the credential is the connector's, reached through the deployment binding, and never enters this module |
| Static lineage over a captured stream | #728 component 4 | unstarted | §4.4's run record carries the source, the mode, the counts and both watermarks, which is the provenance this module can honestly hold today |

### §1.4. The consumers, and why this is a module and not a loop inside each connector

Four readers, today:

1. **A connector feature's `ingest`** — the one caller of `run`. This is the whole point: `ingest`
   is two lines, and every hard thing (the resume, the diff, the dedup, the crash window, the
   ordering, the record) is here.
2. **The deployment's cadence** — `sched`'s `every` or `cron` calls the same `run`, which is why
   this module owns no cadence of its own (§2.6).
3. **An operator** — through `status` and the audit stream: what is this source's lag, when did it
   last complete, how many runs have advanced nothing (§5.2, §4.4).
4. **An agent** — through the feature's own verbs and the projected `status` read, never through
   `reseed` (§5.3, §5.4).

Three copies of a watermark loop in three connector packages is three crash windows, three dedup
rules and three opinions about what a restart replays. One module, one corpus, one attack surface —
CK-5's reasoning, one component along.

---

## §2. The declaration — what a source says about how it changes

### §2.1. `[capture]` — one source's incrementality, declared once

`[capture]` is a child of `[gateway]` (the gateway's default) and may be overridden by a `[capture]`
child of a `[verb]` (that verb's capture) — the `[paginate]` rule of CK-9, for the same reason: a
feature whose contacts page by cursor and whose events arrive by log has two captures and one
gateway each.

A gateway's `[capture]` is a default that each of its observe verbs inherits. It is not one
watermark that the verbs share. Two verbs read two record sets, so each verb keeps its own
watermark, whichever `[capture]` it reads under, and the qualified source always names the verb
(§2.4).

Keyed by the gateway alone, a sync of the second verb read the first verb's cursor. Its next run
refused `CXER6404` (cx-platform-connector#26).

```cx
[source
 [gateway name=acme-api kind=http priority=1 auth=client-credentials rung=snapshot-diff
   [paginate style=cursor max-pages=50 path='/next_cursor' param=cursor]
   [capture mode=polling-diff kind=instant key='/id' version='/updated_at'
            since-param=updated-since overlap=5m deletes=unobservable]]]
```

| Attribute | Required | Meaning |
|---|---|---|
| `mode=` | yes | the capture mode, a CLOSED enum: `polling-diff`, `provider-delta`, `log` (§2.2). A value outside it refuses `CXER6400` |
| `kind=` | yes | how two cursors are COMPARED, a CLOSED enum: `opaque`, `instant`, `ordinal`, `content` (§2.3). A value outside it refuses `CXER6400` |
| `key=` | yes | a CXPath over one DECODED record yielding its identity — the external record's identity tuple (`live.md` §8). A path yielding no node, a non-scalar, or two equal values within one page refuses `CXER6408` |
| `version=` | no | a CXPath yielding the record's own version or modification stamp. Absent means the content address IS the version, which is always available and never wrong. On `kind=instant` a record whose `version=` yields a node that is no RFC 3339 instant is refused `CXER6418`, that record alone (§9) |
| `since-param=` | no | the `[intent]` slot of the verb the watermark is carried in, on `mode=polling-diff` with `kind=instant` or `kind=ordinal`. Its absence means the source is polled unfiltered, which is legal and is what makes `deletes=observable` available |
| `cursor-path=` | on `mode=provider-delta` | a CXPath over the decoded response yielding the provider's own delta token. Absent refuses `CXER6400` |
| `epoch-path=` | no | a CXPath over the decoded response yielding the source's identity epoch (§3.7). Absent means the source declares no epoch and only an explicit `reseed` invalidates a watermark |
| `identities=` | no | how identities survive an epoch change, a CLOSED enum: `stable` (default) or `epoch-scoped`. It is the one input to `reseed-plan`'s keep-or-clear decision (§3.7): `stable` keeps the dedup index across a reseed (the delta-link case), `epoch-scoped` clears it (the `UIDVALIDITY` case). A value outside the enum refuses `CXER6400`, and the attribute is meaningless — and refused — where no `epoch-path=` is declared |
| `overlap=` | on `kind=instant` | the duration subtracted from an advancing instant cursor (§3.6). Absent or zero on `kind=instant` refuses `CXER6409` |
| `log=` | on `mode=log` | the backend log surface this capture reads a position from (§3.4). Absent refuses `CXER6400`. On a `kind=db backend=sqlite` gateway it names the CHANGE TABLE — one SQL identifier — that the kit installs and maintains from this declaration (§3.4.1); the captured table is the verb's `target=` and `key=` names its identity column as `'/<column>'`. On a `kind=db backend=postgres` gateway it names the REPLICATION SLOT and the PUBLICATION — one slot name, `[a-z_][a-z0-9_]*`, at most 63 — that the kit makes from this declaration (§3.4.2), over the same `target=` and `key=` |
| `deletes=` | no | `observable` or `unobservable`, default `unobservable`. `observable` against a mode or a filter that cannot see absence refuses `CXER6417` (I-8) |
| `doc=` | no | the authoring note: what the vendor documents about this source's change semantics |

**The attribute set above is CLOSED.** An attribute this table does not name refuses `CXER6400` and
is never ignored, for the reason every closed vocabulary in this document is closed: a declaration
whose unknown attribute is silently dropped is a source an author believes is configured one way and
the engine runs another. Two of the refusals have their own code because their intent is specific:
an attribute that names a cadence (`every=`, `cron=`, `interval=`) refuses `CXER6416` (§2.6), and an
attribute that would turn dedup off (`dedup=`) refuses `CXER6400` — exactly-once-effective is not a
setting (§5.3, §7.3).

**A capture declares no schedule, no budget and no endpoint.** There is no `every=`, no `max=` and
no `base-url=` attribute and there will not be one: cadence is the deployment's through `sched`
(§2.6), the budget is the tenant's (§4.3), and the endpoint is the connector binding's
(`connector.md` §4.6, I-2 there). A declaration that carried one could not be deployed twice.

**`[capture]` and `rung=` must agree.** The gateway's `rung=` is what its ingestion DECLARES about
its guarantee, from `live.md` §8's closed atoms, and the mode is what it can actually deliver:

| `mode=` | The rung it supports | A stronger `rung=` |
|---|---|---|
| `polling-diff` | `snapshot-diff` | refuses `CXER6402` |
| `provider-delta` | `coalesced-rescan`, or `complete-ordered` where the provider's own contract is ordered and gap-free | refuses `CXER6402` |
| `log` | `complete-ordered` | — |

A weaker `rung=` than the mode supports is legal — under-claiming is honest. Over-claiming is the
refusal, at open, for `live.md` §8's own reason: a consumer that wired a `:complete-ordered`
requirement and received poll results has been lied to at a seam that cannot be checked downstream.

### §2.2. The three capture modes

| `mode=` | What it is | Who supplies it |
|---|---|---|
| `polling-diff` | the **portable baseline every connector gets from the kit's engine**: page the source through `connector:walk`, diff each page against the last watermark's index, emit the delta. It needs nothing of the source but the ability to be read | CX, in full |
| `provider-delta` | the source has its own delta mechanism and hands back a token. CX carries, persists, resumes, compares, dedups, journals and audits the token; CX never interprets it | the CONTRACT is CX's; the MECHANISM is the consumer's (I-9) |
| `log` | a `db_access` backend exposes a change log — a logical replication slot, a binlog position, a change table — and the cursor is a position in it | CX owns the contract and the position's persistence; the backend owns the log |

**Why exactly three, and why the enum is closed.** They are the three answers to "how does this
source tell me what changed": *it does not* (poll and compare), *it tells me in its own words*
(carry a token), *it has a log* (read a position). A fourth would be a mode the engine cannot
execute, which is not an extension point but a sync that silently captures nothing. A source whose
mechanism is none of these is served as `provider-delta` with the consumer's own code behind the
contract — CK-1's rung 4, one component along, and it says so in code rather than in an attribute
nobody implements.

### §2.3. Cursor kinds — the cursor is always a string; `kind=` is how two are compared

A watermark's `cursor=` is **always an opaque string**, whatever the source offered. `kind=` names
the ordering used to decide whether an advance is forward (I-5):

| `kind=` | Compared by | The advance is forward when | Typical source |
|---|---|---|---|
| `opaque` | equality only | the new cursor is present and is not one already seen in this run | a vendor page/delta token |
| `instant` | RFC 3339 instant order | the new instant is `>` the old, after the `overlap=` subtraction (§3.6) | a modification stamp |
| `ordinal` | integer order over a non-negative decimal string | the new ordinal is `>` the old | a MODSEQ, an SCN, a log position |
| `content` | the content address of the run's full record set | the address differs from the old | a source with no cursor at all |

`kind=opaque` has **no ordering**, and that is the honest statement: a vendor token cannot be
compared for direction, so I-5's regression refusal for it is the cycle rule — an opaque cursor the
run has already walked is `CXER6404` rather than an advance, which is exactly `connector.md` §3.2's
`[seen]` memory raised from one walk to the whole sync.

`kind=content` is the last resort and is bounded like the rest: the address is computed over the
canonical bytes of the run's record set, so a source that serves an unchanged snapshot advances
nothing and every record dedups (§7.3), and a source too large for one run's record bound refuses
`CXER6407` rather than half-capturing.

### §2.4. The watermark record

```cx
[watermark source='acme/contacts' tenant='tenant-17' mode=:polling-diff kind=:instant
           cursor='2026-09-13T09:59:11Z' epoch='7' seq=41 stalled-runs=0 status=:complete
           host='api.example.test' at='2026-09-13T10:04:11Z' run='r-41'
  [horizon count=8817 from='2026-08-14T10:04:11Z']]
```

| Member | Meaning |
|---|---|
| `source=` | the qualified source name, `<feature>/<gateway>/<verb>`. The verb is the one the sync reads through, whether its capture is its own or the gateway's default (§2.1) |
| `tenant=` | the tenant this watermark belongs to. A watermark read under another tenant refuses `CXER6412` |
| `mode=`, `kind=` | copied from the effective `[capture]` at the run that wrote it; a disagreement with today's declaration refuses `CXER6403` rather than being reinterpreted |
| `cursor=` | the source's token, as a string (§2.3) |
| `epoch=` | the source's identity epoch at the run that wrote it, or absent where none is declared (§3.7) |
| `seq=` | the count of completed runs — a monotone counter this module owns, used by the stall bound (§8) and by nothing else |
| `stalled-runs=` | the count of CONSECUTIVE completed runs that advanced no cursor, reset to zero by any advance. It is here and not recomputed because I-1 makes the watermark the only thing that carries state between runs: a stall counter a restart forgot would make §8's stalled-run bound unreachable across exactly the restarts it must survive. `advance` refuses `CXER6406` at the bound (§7.2) and `status-of` reports it (§5.1) |
| `host=` | the scheme, host and port the gateway's binding resolved to at the run that wrote this watermark. It is here so `advance` can refuse an off-host continuation (`CXER6319`, §3.3) as a PURE decision rather than at the socket: a watermark whose cursor is a URL is a persisted redirect, and the check belongs where the fixture can reach it |
| `status=` | `:complete`, `:in-flight` or `:paused` (§4.7) |
| `at=` | when the run that wrote it ended (RFC 3339 with an offset) |
| `run=` | the id of that run, so an operator reads a watermark back to an audit record |
| `[horizon]` | the dedup index's bound as it stood: how many entries and from when (§2.5) |

The watermark is **one element and is small** (I-1, the `[sync-state]` shape of `imap.md` §2.4 made
general): it is the entire thing a deployment must persist between runs. It is written to `store`
under the deployment's own binding, and its durability, encryption and erasure posture are the
store's, un-re-specified here.

It persists on a per-source stream, `sync:<deployment>/<feature>/<gateway>/<verb>`†, in the
tenant's journal, committed by exactly one compare-and-swap `journal:append` per run; the `[index]`
(§2.5) is a `store` document the watermark names by address; and a run's `[delta]` records land as
`delta-record` events on the adapter stream the deployment binds (§4.6) (RULED: SYNC-4, case
sync-l55-004).

### §2.5. Identity, the content address, and the dedup key

One record's key is:

```cx
[dedup-key source='acme/contacts' identity='c-17' address='sha2-256:9f2c0b11']
```

- **`identity`** is the `key=` CXPath's value over the decoded record, rendered as a string. It is
  the external record's identity tuple (`live.md` §8) and it is the source's, never invented here.
- **`address`** is the `store` content address of that record's canonical bytes (`store.md` §11,
  `core/canonical.md` §§1.2, 4) — self-describing, tagged, one registry. It is the SAME address the
  journal computes when the delta's payload is stored as its own document (`store.md` §11, "journal
  payload docs"), so the key costs no second hash and cannot disagree with what was recorded.

The dedup **index** is the bounded memory of keys already emitted:

```cx
[index source='acme/contacts' count=3 from='2026-08-14T10:04:11Z'
  [at identity='c-17' address='sha2-256:9f2c0b11' at='2026-09-13T10:04:11Z']
  [at identity='c-18' address='sha2-256:44b1d072' at='2026-09-13T10:04:11Z']
  [at identity='c-19' address='sha2-256:7e30aa58' at='2026-09-13T10:04:11Z']]
```

The index is persisted beside the watermark, bounded by §8's horizon (a count AND a duration,
whichever binds first), and pruned by `horizon-prune` (§6.1) — pure, so the prune is a fixture and
not an operational surprise. §7.3 states exactly what the bound costs and exactly what it does not.

**The persisted shape is segments and a manifest** (cx-platform-connector#75, DESIGN-75 rev 2
S6a). The index above is what a run decides against and what `horizon-prune` answers; a run's
commit persists it as segment documents of at most 256 entries, in index order, and one manifest —
the document the watermark's `index=` names:

```cx
[segment count=256 form=text 'c-17 sha2-256:9f2c0b11 2026-09-13T10:04:11Z|…']
[index source='acme/contacts' count=12000 from='2026-08-14T10:04:11Z'
  [seg address='sha2-256:5d0e…' count=256] … [seg address='sha2-256:b71a…' count=224]]
```

- A segment carries its entries as ONE text (`form=text`): `identity address at` an entry, entries
  joined by `|`, the identity with `%`, space and `|` percent-escaped (`%25`, `%20`, `%7C`). Every
  element is a store object of its own, so 256 `[at]` children were 257 objects a segment; the text
  is one (cx-platform-connector#75, cx-platform-store#212). The commit writes `form=text` segments
  only. A read takes both shapes: a segment of `[at]` children (an index written before
  `form=text`) answers the same entries in the same order as the text form of the same segment.
- The commit builds one segment, puts it and drops it before it builds the next, then puts the
  manifest; no run holds its index as one element. The entries kept are exactly `horizon-prune`'s
  over the same entries (the same decision, not a second one); the manifest's `count=` and `from=`
  are the pruned index's.
- Segments and manifest are unreferenced until the one watermark append commits (§2.4, §3.5): a
  crash before it leaves documents no watermark names, as the one document did.
- A run reads the manifest and each segment in order into the index it decides against — the map of
  identity to address its walk keeps, each segment dropped once folded in, so no run holds its index
  as one element; a segment the store does not hold is the watermark naming what the store does not
  hold (`CXER6403`).
- A watermark that names an older one-document `[index]` (its `[at]` entries inline, no `[seg]`) is
  read as it is; the next commit writes it in segments. A manifest of no entries is the empty
  `[index source= count=0]`, the same document in both shapes.

**Identity is the source's and is untrusted.** A record whose `key=` yields nothing, yields a
non-scalar, or collides with another record in the same page refuses `CXER6408` — a collision is
either a declaration defect (the wrong path) or an attack (a record crafted to overwrite another's
state), and both must stop the page rather than pick a winner.

### §2.6. Cadence is declared nowhere here

A `[capture]` says how a source changes, never how often it is asked. The cadence is `sched`'s
`every` / `cron` and the deployment's configuration (`connector.md` §2.7, one component along).
What this module owns is a **floor**: a source polled faster than §8's cadence floor refuses
`CXER6416` at open, because a one-second poll of a vendor API is a denial of service a deployment
can configure by accident and a budget alone will not stop politely.

### §2.7. What a capture declaration is NOT

- Not a schedule, a budget or a concurrency bound (§2.6, §4.3).
- Not an endpoint, a credential or a token (I-7, `connector.md` §2.7).
- Not a retry policy (I-4 of `connector.md`; the envelope is the deployment's).
- Not a transform. What a record MEANS is the feature's nouns and its `readout`; a delta carries the
  record as the source served it, decoded and canonicalized and nothing more.
- Not a schema. What a record looks like is discovered (`connector.md` §3.6) or declared by the
  feature's nouns.

---

## §3. The engine — the loops, stated as algorithms

### §3.1. One run

`run` (§6.2) executes exactly this, in this order, and the order is normative:

1. **Take the lease** for this `(deployment, source, tenant)`. A lease already held refuses
   `CXER6414` and the run is never started (I-11).
2. **Load** the watermark and its index from `store`. Absent means a first run and `watermark-init`
   (§6.1) supplies the baseline; a watermark whose `mode=`/`kind=` disagrees with today's
   declaration refuses `CXER6403`; a watermark of another tenant refuses `CXER6412`.
3. **Check the epoch** where one is declared. An epoch is a value the SOURCE serves, so it is read
   by `epoch-of` from the run's FIRST response and from nothing else — there is no epoch before a
   byte is read, and this document does not invent a second probe to pretend otherwise. What is
   normative is where the check falls relative to the work: the epoch is compared against the
   watermark's **before any delta is diffed, emitted or appended**, and a difference refuses
   `CXER6405` (§3.7) with nothing captured. `advance` re-checks it against `[observed]`'s `epoch=`
   (§3.1.1), so the refusal is a pure decision a fixture reaches and not a property of the order a
   process happened to run in. Nothing is captured against a source that is no longer the one the
   watermark describes.
4. **Plan** — `plan-poll` (pure) turns the watermark and the `[capture]` into the verb's `[intent]`,
   carrying the incremental argument in the declared `since-param=` where there is one.
5. **Read**, through the connector kit: `connector:walk` for a paged source, `connector:run` for a
   single request, the backend's log read for `mode=log`. Every resilience directive, every budget,
   every audit record of an outbound call is the kit's and this module adds none of them.
6. **Diff** — `diff-page` (pure) over each page: the declared identity, the content address, the
   index, out come the `[delta]`s and the next index. Suppressed records are counted and not
   emitted.
7. **Append** every delta to the feature's journal stream, in page order, under the gateway's
   declared rung. **This completes before step 8 begins** (I-2).
8. **Advance** — `advance` (pure) over the watermark, the run's observations and the walk's stop
   reason, answering the next watermark or refusing (`CXER6404`, `CXER6406`, `CXER6409`).
9. **Commit** the advanced watermark and the pruned index to `store`, as one write.
10. **Record** — one `audit` record per run (§4.4), emitted on the completion path, the refusal path
    and the failure path alike.
11. **Release the lease.**

The order is load-bearing and is graded: the epoch check before any read (so a reseed is never
computed against a mixed source), the append before the advance (I-2), the advance before the
commit (so a refused advance leaves the watermark where it was), and the record last but
unconditional (so a refused run is as visible as a completed one).

### §3.1.1. The three values the engine produces — `[delta]`, `[observed]`, `[stop]`

`[capture]` (§2.1), `[watermark]` (§2.4) and `[index]` (§2.5) are the values that persist. These
three are the values ONE run produces and `advance` reads, and they are specified here because
`advance` is the function this module's soundness rests on (§6.1) and a shape its arguments did not
fix would be a shape three implementations fixed three ways.

```cx
[delta source='acme/contacts' op=:change identity='c-17'
       address='sha2-256:9f2c0b11' prior='sha2-256:11a0ffee'
       observed-at='2026-09-13T10:04:11Z'
  [record [contact id='c-17' email='ada@example.test' name='Ada']]]

[observed cursor='2026-09-13T10:04:11Z' max-version='2026-09-13T10:04:11Z' epoch='7'
          records=412 refused=0 earliest='2026-09-13T09:54:11Z'
          run='r-41' tenant='tenant-17' at='2026-09-13T10:04:11Z']

[stop reason=:absent pages=3]
```

| Value | Member | Meaning |
|---|---|---|
| `[delta]` | `source=` | the qualified source name, as the watermark's (§2.4) |
| | `op=` | the CLOSED four: `:create`, `:change`, `:delete`, `:refused` (§3.2's table). A value outside it is not a delta |
| | `identity=` | the `key=` CXPath's value (§2.5); the source's, never invented |
| | `address=` | the `store` content address of the record's canonical bytes (§2.5) |
| | `prior=` | the address this identity carried in the index, on `op=:change` only. Equal to `address=` is a change of zero and is legal (§7.3) |
| | `observed-at=` | the `$now` the diff was computed against — an argument, never a clock read (§6.1) |
| | `[record]` | the record as the source served it, decoded and canonicalized. **One `[record]` and never a `[patch]`** — I-3, and `delta-record` carries it through unchanged |
| `[observed]` | `cursor=` | the cursor the source offered this run: the provider's token on `mode=provider-delta`, the log position on `mode=log`, the content address on `kind=content`, absent on a filtered poll where `max-version=` is the advance |
| | `max-version=` | the maximum of the `version=` CXPath over the observed record set, under `kind=`'s ordering. This — never `$now` and never the request time — is what an `instant` advance subtracts `overlap=` from (§3.6) |
| | `epoch=` | the epoch `epoch-of` read from the run's first response, or absent where none is declared. `advance` refuses `CXER6405` on a difference (§3.1 step 3) |
| | `latest=` | on `mode=log` only: the newest position the backend ever issued. Behind the watermark's cursor, the log was reset under the source and `advance` refuses `CXER6413` (§3.4) |
| | `records=` | how many records the run observed. **Zero is load-bearing**: an empty run advances no instant cursor at all (§3.6) |
| | `refused=` | how many records were dead-lettered (§4.5); at §8's poison bound the run refuses `CXER6407` |
| | `earliest=` | the minimum version observed, carried for the audit record and for an operator reading a window; it is never an advance. On `mode=log` it is the oldest position the backend can still resume FROM — every entry after it is held — and past the watermark's cursor `advance` refuses `CXER6413` (§3.4) |
| | `lost=` | on `mode=log` only: the backend's own word that it holds NO position for this source — a postgres replication slot that is gone, or whose WAL the server removed (`wal_status=lost`), or a TRUNCATE the log carries no rows for (§3.4.2). Present, `advance` refuses `CXER6413` naming it before any comparison and whatever the cursor (§3.4) |
| | `run=`, `tenant=`, `at=` | the run's id, its tenant and when it ended — the three the audit record of §4.4 needs and the only reason they are here |
| `[stop]` | `reason=` | `connector.md` §2.2's closed four: `:absent`, `:empty`, `:cycle`, `:max-pages`. The first two complete; the last two do not |
| | `pages=` | how many pages the walk read |
| | `code=` | the kit's err code on a non-completing stop (`CXER6302`, `CXER6303`), moved verbatim and never reinterpreted |
| | `status=` | the source's last HTTP status where the kit reported one, for the audit record's detail |

Every member above is DATA this module compares, persists and records. None of them becomes a
header, a host or a capability — that is `connector.md` I-7 inherited, and §3.3 is where the one
member a source fully controls (`cursor=`) is refused.

**A run advances the watermark only on a completing stop.** `connector.md` §2.2's four stop reasons
divide here: `:absent` and `:empty` are completions and the watermark advances; `:cycle` and
`:max-pages` carry an err, the run's status is `:in-flight`, and the watermark advances **only to
the last page whose deltas were appended and only when `kind=` can express a partial position**
(`opaque` and `ordinal` can; `instant` and `content` cannot, and for those the watermark does not
move and the next run re-reads the pages — which the dedup index makes free). A walk that hit its
bound has not seen the whole change set, and a watermark that pretended otherwise would skip
everything past the bound forever.

### §3.2. Polling-diff — the portable baseline

Three shapes, and the difference between them is exactly what `deletes=` can say:

**(a) Filtered poll** (`since-param=` declared). The intent carries the watermark's cursor; the
source returns only records at or after it. The advance is `max(version over the page set)` under
`kind=`'s ordering, minus `overlap=` for `kind=instant` (§3.6). Deletes are **unobservable** (I-8):
absence from a filtered result means "did not change", not "is gone".

**(b) Unfiltered poll** (`since-param=` absent, `deletes=observable` legal). Every page is read;
the diff is against the whole index. An identity in the index and absent from the full read is a
`[delta op=:delete]`. This costs a full read per run and is correct; it is the mode for a small
source with no change vocabulary at all. `run` decides it over the **whole** read, after every page
is diffed — never per page, because an identity absent from one page may be on the next — and only
for a read that completed (a bound or a cycle stops the run as a refusal first); each delete carries
`prior=` and the identity leaves the index (RULED: GAPS-1, GAPS-2; cx-private#1814 §8,
`sync-gap1814-044`). A drop directory listed whole is this shape: a file that disappeared is a
delete.

**(c) Content poll** (`kind=content`). The cursor is the content address of the run's full record
set; a run whose address equals the watermark's emits nothing and advances `seq=` alone. It is (b)
with one cheap early exit, and it is the only mode in which "nothing changed" is a single
comparison.

The diff itself, for every shape:

| The record's `(identity, address)` | The index says | The delta |
|---|---|---|
| identity unknown | — | `[delta op=:create]` |
| identity known, address differs | a prior address | `[delta op=:change]` carrying `prior=` |
| identity known, address equal | the same address | **suppressed** — counted, not emitted |
| identity in the index, absent from an unfiltered read | present | `[delta op=:delete]` (shape (b) and (c) only) |
| a record over §8's record bound | — | `[delta op=:refused]` to the dead-letter stream, counted, and the run continues up to the poison bound (§4.5) |

### §3.3. Provider-delta — the consumer's mechanism, expressed through this contract

The source hands back a token; `cursor-path=` says where it is; `kind=` says how it is compared;
`epoch-path=` says what invalidates it. That is the whole of the contract, and it is enough for
every provider mechanism the inventory named:

| A consumer's provider mechanism (illustrative) | Declared as |
|---|---|
| a directory graph's delta link | `mode=provider-delta kind=opaque cursor-path='/@odata.deltaLink' deletes=observable` — the graph reports removals, so absence is not the signal and `deletes=observable` is honest |
| a CRM's modification stamp | `mode=polling-diff kind=instant version='/SystemModstamp' since-param=modified-since overlap=2m` — a provider *stamp* is a filtered poll, not a delta feed, and saying so is the point |
| a mailbox's `(UIDVALIDITY, MODSEQ)` | `mode=provider-delta kind=ordinal cursor-path='/highest-modseq' epoch-path='/uidvalidity'` — the epoch is what `imap.md` §2.4 refuses on (`CXER5813`), reaching this contract as `CXER6405` |

None of those three is CX code. Each is three attributes in a consumer's own feature document, and
the engine does the resume, the dedup, the ordering, the journal and the audit for all of them
identically. **That is I-9 stated concretely**, and §15 row 4 is its proof obligation.

The engine's one rule about the token: it is **DATA** and never becomes a header, a host or a
capability (`connector.md` I-7). A delta token that would change the request's host refuses
`CXER6319`; one carrying CR, LF or NUL refuses `CXER6311`; one over the cursor length bound refuses
`CXER6304`. They are the KIT's codes, re-raised and never re-coded, because they name the same three
facts about the same three bytes wherever the bytes are read — and an operator who has learned what
`CXER6319` means must not have to learn a second code for it.

They are raised **here, purely, by `advance`**, against the watermark's `host=` (§2.4) and §8's
cursor-length bound, and not only by the kit at the moment a continuation is built. The reason is
the crash window: a provider token is PERSISTED between runs, so a token that escapes its host is
refused at the boundary where it would be written rather than one run later where it would be
dialed, and the refusal is reachable by a fixture with no socket in it (§7.1). The kit's own check
at build time stands unchanged and unweakened; this is the same refusal moved earlier, never a
second opinion about it.

### §3.4. Log-based capture — a per-engine capability

Where a `db_access` backend exposes a change log, `log=` names it, `kind=ordinal` is the position,
and the run reads forward from the watermark's position. What CX owns is unchanged: the declaration,
the watermark, the resume, the dedup, the journal landing and the audit record. What CX does not own
is any backend's log protocol — a replication slot's wire format, a binlog's events, a change
table's retention. A log position has exactly one comparison, so `mode=log` with any `kind=` but
`ordinal` refuses `CXER6400` (§2.3).

A run reads the log's entries past the cursor IN LOG ORDER and decides each against the state its
identity had just before it — the previous entry of the same identity in this read, else the
index. That is what a polling-diff cannot do and a log can: two changes to one row between reads
are two `[delta op=:change]`s in order, each its own state and each carrying as `prior=` the
address the one before it left; a DELETE is a `[delta op=:delete]` carrying `prior=`, and the
identity leaves the index; a change the application stamped no version on is seen like any other.
Deletes are observable on `mode=log` (I-8), and the deltas land in the order the source committed
them, which is the rung (`complete-ordered`, §2.1).

Two refusals hold the mode honest:

- A backend this engine reads no log from refuses `CXER6401` **at open**, never at the first run,
  and never by falling back to polling (I-6). In v0.18 the engine reads sqlite's change table
  (§3.4.1), postgres's WAL through logical decoding — a replication slot, pgoutput, the LSN as
  the ordinal (§3.4.2) — and mysql's binary log through the replication protocol, the file
  sequence × 2^32 + offset as the ordinal (§3.4.3); a backend with no log at all (redis), or a
  gateway kind that is not a `db_access` backend, is refused as one.
- A position the backend no longer holds — a pruned WAL, a rotated binlog, a change table pruned
  past the cursor — refuses `CXER6413` and names a reseed as the only correct next step (§3.7). So
  does a log RESET under the source (its newest issued position behind the cursor: the log the
  cursor named is gone), an entry missing INSIDE a read of a dense log (sqlite's change table:
  the read past the cursor is the ordinals cursor+1, cursor+2, … with none missing), and a backend
  that says outright it holds no position (`lost=`: a postgres slot that is gone or whose WAL is
  lost, §3.4.2). Each is judged before anything is diffed or appended, and `advance` re-judges
  the first two and the third from `[observed]`'s `earliest=`, `latest=` and `lost=` (§3.1.1). Reading from the backend's *earliest* position instead would silently re-emit history
  as if it were new, and reading from its *latest* would silently skip everything between.

`mode=log` is the only mode that supports `rung=complete-ordered`, and it supports it because the
backend's log is ordered and gap-free by construction — which is also why `CXER6413` must refuse
rather than paper over a gap.

#### §3.4.1. sqlite: the change table (cx-platform-connector#27; RULED: STREAM-1)

sqlite keeps no change log of its own, so on a `kind=db backend=sqlite` gateway `log=` names a
CHANGE TABLE and the connector kit installs it — `connector.md` §3.8.10, `log-install` — at `open`,
from the declaration, idempotently:

```cx
[gateway name=order-store kind=db backend=sqlite isolation=serializable schema=main rung=complete-ordered
  [capture mode=log kind=ordinal key='/id' log=orders_log deletes=observable]
  …]
[verb name=list-orders effect=observe via=order-store statement=list-orders target='main.orders' …]
```

| What is installed | Its shape |
|---|---|
| the change table `orders_log` | `cx_seq INTEGER PRIMARY KEY AUTOINCREMENT`, `cx_op TEXT NOT NULL`, then every column of the captured table (the verb's `target=`), in its column order |
| three `AFTER` triggers on the captured table | `orders_log_cx_insert` and `orders_log_cx_update` log NEW's row with `cx_op` `insert` / `update`; `orders_log_cx_delete` logs OLD's row with `delete` — the delete's identity is read from that image, which is then not emitted (a delete carries no record, §3.1.1) |
| the baseline | one `cx_op='baseline'` marker row and, after it, one `insert` row per row the captured table holds — one statement, so atomic — written once, where no marker is held yet |

**Why CX installs it rather than requiring it declared.** A hand-written trigger set is the easiest
place to lose a change silently: a missing DELETE trigger, an `UPDATE OF` column list, a column
left out of the image — each looks healthy for a year and is exactly the "sync that captures
nothing and looks healthy" §8 exists to refuse. Derived from the declaration and the backend's own
catalog, "every insert, update and delete, with every column" is structural, not reviewed. The
install then reads back the text sqlite stores for the table and each trigger and refuses
`CXER6300` (the kit's) naming the object that differs, so a captured table that GAINED A COLUMN
after the install is a boot refusal rather than a log quietly narrower than its table; the remedy
is to drop the change table and its triggers and reseed. It is also the shape every later slice
takes: the declaration is what CX installs from — a replication slot and a publication on postgres
— and never a second artifact an author keeps in step by hand.

**Why `cx_seq` is a position.** The triggers run in the writer's own transaction, so a change and its
log row commit or roll back together; `AUTOINCREMENT` never reuses an ordinal; and sqlite admits one
writer at a time and numbers inside the write, so the ordinals are gap-free in commit order. A
missing ordinal is therefore a LOST change, never a transaction still in flight — which is what lets
`CXER6413` refuse on a gap inside a read without ever refusing a healthy log.

**The read.** `log-read` probes the positions the table holds — its lowest `cx_seq`, its newest
baseline marker, the highest `sqlite_sequence` ever issued it — and walks `cx_seq > cursor` in
ordinal order, 500 entries a page, under the walk's own bounds; a partial walk (`:max-pages`)
advances to the last entry appended, which an ordinal can express (§3.1.1). The marker is a
position and never a record. A source never read — and a reseeded one — starts just before the
newest baseline, so its first run is the table's state followed by every change after it; on
`mode=log` a reseed writes a FRESH baseline first (§3.7), which is what makes "a reseed is the next
step" after `CXER6413` a step that works.

**Retention is the operator's.** CX never deletes from the change table. A retention job deletes
below the slowest sync's committed cursor; one that outruns a sync is that sync's `CXER6413`, never
its silent skip.

**Stated limit.** Dropping and re-creating the change table is a log reset. The engine refuses it
`CXER6413` while the new log's newest position is behind the cursor; once the new log has grown past
the cursor it cannot be told from the old one, so the operator's step after dropping the change
table is a reseed of every source reading it — the same step the drift refusal above names.

#### §3.4.2. postgres: logical decoding through a replication slot (cx-platform-connector#27; RULED: STREAM-1)

postgres keeps a change log of its own — the WAL — and LOGICAL DECODING reads it as committed row
changes. On a `kind=db backend=postgres` gateway `log=` names, by one name, a PUBLICATION of the
captured table and a logical REPLICATION SLOT decoded by `pgoutput` (proto_version 1), and the kit
makes both — `connector.md` §3.8.10, `log-install` — at `open`, from the declaration, idempotently:

```cx
[gateway name=order-store kind=db backend=postgres isolation=serializable schema=public rung=complete-ordered
  [capture mode=log kind=ordinal key='/id' log=orders_log deletes=observable]
  …]
[verb name=list-orders effect=observe via=order-store statement=list-orders target='public.orders' …]
```

| What is made | Its shape |
|---|---|
| the captured table's replica identity | `REPLICA IDENTITY FULL`, set once where it is not: a DELETE then carries the whole prior row (its identity read from it) and an UPDATE the whole old row, from which an unchanged TOASTed value — which `pgoutput` leaves out of the new row — is filled |
| the publication `orders_log` | `CREATE PUBLICATION orders_log FOR TABLE public.orders` — every column, every row, insert, update, delete and truncate — where none is held |
| the slot `orders_log` | `pg_create_logical_replication_slot('orders_log', 'pgoutput')` where none is held |

The server must run `wal_level=logical`, which is the operator's (cx-platform-db's real-server step
starts its postgres so). The install then READS BACK the catalog — the slot's plugin, type and
database, the publication's tables, column list, row filter and operations, the table's identity
— and refuses `CXER6300` (the kit's) naming the object that differs: a publication later narrowed
to a column list or a row filter, or a slot under the name with another plugin, would decode a log
quietly narrower than its table. It is §3.4.1's argument on another engine: the declaration is what
CX makes from, never a second artifact an author keeps in step by hand.

**The position is an LSN, and a change's position is its transaction's.** A position is the LSN as
its decimal (`pg_lsn - '0/0'`), an ordinal like any other (§2.3). A slot resumes only at a
transaction boundary — it emits every transaction whose commit lies past its confirmed position —
so the position of a change is its transaction's COMMIT end LSN, shared by every change of the
transaction, and a cursor is always a boundary. The positions are SPARSE, unlike a change table's,
so there is no in-read gap to find (§3.4): a lost position is the backend's to say, and it says it
— a slot that is gone, or `wal_status=lost` (the server removed WAL the slot held,
`max_slot_wal_keep_size` outran the sync), answers `lost=` and the run refuses `CXER6413` naming it.
So does a TRUNCATE of the captured table, which the log carries with no row images: what left
cannot be said, and a reseed rebuilds from the table. The probe answers `earliest=` (the slot's
`confirmed_flush_lsn`) and `latest=` (the server's flushed WAL), and §3.4's earliest-past and
latest-behind refusals read them unchanged — a slot re-made under the source has a confirmed
position past every old cursor.

**At least once, by construction (I-4).** A read only PEEKS the slot
(`pg_logical_slot_peek_binary_changes`); the slot is ADVANCED (`pg_replication_slot_advance`) only to
a position sync has COMMITTED, at the start of the read that follows the commit, and never past it.
A run that dies between its read and its commit therefore leaves every change it read in the slot,
and the next run reads them again; the index absorbs the second sighting (§3.5). A read is whole
transactions, at most 10 000 decoded messages past the position, and a read that reached the end of
the flushed WAL commits that end as its cursor even when it carried no change of this table, so a
quiet table never pins the server's WAL behind it.

**The baseline.** A source never read — and a reseeded one — starts from the table's state: one
statement reads its rows, ordered by key, under one snapshot, with that snapshot
(`pg_current_snapshot()`) and the flushed LSN it saw; the slot is then read up to that LSN and every
transaction the snapshot already saw is dropped by its xid. The baseline and the log meet exactly —
no committed change is in neither, none is in both — with no table of CX's own in the customer's
database: the baseline is read, never written, so `log-install` reports `baseline=0`. On a reseed the
kit first drops a slot whose WAL is lost and makes it anew (§3.7).

**pgoutput is decoded in CX.** `B` (begin), `R` (relation: the column names, the latest one before a
change naming its columns), `I`, `U`, `D` (TupleData, text columns — the same text a query of the
table answers, so a baseline row and a logged row of one state have one address), `C` (commit: the
end LSN), `T` (truncate). No statement text comes from a caller: every identifier is the
declaration's, checked, or the catalog's, quoted; the slot, the positions and the snapshot's LSN are
BOUND parameters.

**Stated limit.** A slot holds the server's WAL from its confirmed position on. A source that is
closed and never run again keeps that WAL until an operator drops the slot or the server's
`max_slot_wal_keep_size` marks it lost — the second is this source's `CXER6413` and a reseed, never a
silent skip.

#### §3.4.3. mysql: the binary log, read as a replica reads it (cx-platform-connector#27; RULED: STREAM-1, MYSQLCDC-1)

mysql keeps a change log of its own — the BINARY LOG — and with row-based logging it carries every
committed change as row images. On a `kind=db backend=mysql` gateway the kit reads it the way a replica
does: the engine's `CX BINLOG` statement (`db_access.md`, the mysql engine) dumps it through
libmysqlclient's binary-log interface (`COM_BINLOG_DUMP`, non-blocking: the dump ends at the end of the
log) on a connection of its own, and the kit decodes the events in CX. `log=` names nothing to make:
the log is the server's. `log-install` makes nothing either — it READS BACK the server's logging
variables and refuses `CXER6300` (the kit's) naming the one that differs:

| Variable | Must read | Why |
|---|---|---|
| `log_bin` | `ON` | no binary log, nothing to read |
| `binlog_format` | `ROW` | a statement-based log carries SQL, not the rows it changed |
| `binlog_row_image` | `FULL` | a DELETE's identity and an UPDATE's whole new row are read from the images |
| `binlog_row_metadata` | `FULL` | the table map then names every column and its signedness, charset, ENUM/SET values — the decode reads the log alone, never the catalog at read time |

All four are the operator's (cx-platform-db's real-server step starts its mysql so); the reading user
needs `REPLICATION SLAVE` and `REPLICATION CLIENT`.

**The position.** A binlog position is a file and an offset; the ordinal is the file's sequence number
× 2^32 + the offset — `binlog.000002` at 4315 is 8589938907 — so positions compare as integers across
a rotation (§2.3). A change's position is its transaction's END: the position past its `XID` event,
shared by every change of the transaction, so a cursor is always a transaction boundary and a read
resumes there. The positions are sparse; a lost position is the server's to say: a cursor whose file
`SHOW BINARY LOGS` no longer lists (purged — `binlog_expire_logs_seconds` outran the sync) answers
`lost=` and the run refuses `CXER6413`. `earliest=` is the first listed file's start and `latest=` the
server's current position (`SHOW BINARY LOG STATUS`), and §3.4's earliest-past and latest-behind
refusals read them unchanged. A `TRUNCATE` of the captured table reaches the log as a statement with
no row images; it refuses `CXER6413` as on postgres.

**The decode.** `FORMAT_DESCRIPTION` (its checksum algorithm: a `CRC32` footer is read past), `ROTATE`
(the file the log continues in), `TABLE_MAP` (table id → schema, table, column types and metadata,
and the FULL optional metadata: names, signedness, charsets, ENUM/SET values), `WRITE_ROWS`,
`UPDATE_ROWS`, `DELETE_ROWS` (v2: one image, before and after images, one image), `XID` (the
transaction's end). A row image's values read as the text a query of the table answers — integers
(unsigned where the metadata says so), `DECIMAL`, `FLOAT`/`DOUBLE` in positional notation, `CHAR`,
`VARCHAR` and `TEXT` as UTF-8, a `binary` collation's bytes as `0x…`, `ENUM`/`SET` by their values,
`BIT` as its integer, `DATE`, `TIME`, `DATETIME` and `TIMESTAMP` (as UTC) with their fractional
seconds, `YEAR`, `JSON` as compact JSON text — so a baseline row and a logged row of one state have
one address. Changes of other tables are read past. A column type the decode does not read refuses
the run naming it, never a silent default.

**At least once, by construction (I-4).** A read dumps from the cursor and never acknowledges
anything to the server: a run that dies between its read and its commit reads the same changes
again, and the index absorbs them (§3.5). A read is whole transactions, at most 10 000 events past
the position; a read that reached the end of the log commits that end as its cursor.

**The baseline.** A source never read — and a reseeded one — starts from the table's state, read
ordered by key at `time_zone='+00:00'` with the binlog position that read stands at, in ONE call:
the engine's `CX SNAPSHOT <table> FOR <select>` (`db_access.md`, the mysql engine) takes
`LOCK TABLES <table> READ`, reads `SHOW BINARY LOG STATUS` into two session variables the select
names, runs the select and unlocks. The read lock waits for every open write of the table to end —
a write's binlog event is written at its commit, before its lock is released — and admits none until
the read is done, so no change of the table at or before the position is missing from the rows and
none after it is in them: the baseline and the log meet exactly, and nothing is written into the
customer's database. The lock holds the table's WRITERS for the length of one ordered read; readers
are not held. (`START TRANSACTION WITH CONSISTENT SNAPSHOT` with `Binlog_snapshot_file` /
`Binlog_snapshot_position` would hold nothing, but those two variables are MariaDB's and Percona
Server's — Oracle MySQL 8.4 does not answer them — and the kit opens one connection per call, so a
transaction cannot span the calls.) The reading user also needs `LOCK TABLES` on the table.

**Stated limit.** The server keeps its binary log for `binlog_expire_logs_seconds`; a source that is
not run for longer is that source's `CXER6413` and a reseed, never a silent skip.

### §3.5. The crash window, and why the order is what it is

Between step 7 (append) and step 9 (commit) a process may die. What survives:

| Crash at | On restart |
|---|---|
| before any append | the watermark is unchanged; the run re-reads and re-diffs; every record dedups against the index; nothing is emitted twice |
| mid-append | the deltas appended are on the journal and the watermark is unchanged; the run re-reads, and the already-appended deltas are **suppressed by the index only if the index was committed** — it was not, so they are re-appended as `op=:change` with an address equal to the prior one, and every fold is unchanged (§7.3) |
| after append, before commit | the same as mid-append, for the whole run |
| after commit | the watermark is `:complete`; the next run starts from it |

The reverse order — commit then append — has a fourth row: *after commit, before append*, in which
the changes between the old and the new cursor are gone and no fold, no verify and no audit record
can show it. I-2 exists so that row cannot be written.

**`status=:in-flight`** is how a watermark says a run started and did not finish. A restart reading
one resumes from that watermark's cursor (which is the last COMPLETE position, since step 9 is the
only writer) and never from a page cursor it did not commit. The in-flight marker is therefore
advisory for the operator and for the stall bound, and never a resume position.

### §3.6. Out-of-order arrival, clock skew, and the overlap window

An `instant` cursor is the one that loses data if it is naive, and the loss is silent. Two facts
make it so: a source's records become *visible* after their stamp is set, and two records stamped
within the same instant may commit in either order.

The arithmetic, normative:

- The advance is `max(version over the observed record set) − overlap`, **never `$now`** and never
  the request time. Advancing to `$now` discards every record that was committed during the run with
  an earlier stamp, forever.
- `overlap=` is REQUIRED on `kind=instant` (`CXER6409`) because its correct value is a property of
  the source that nobody can guess and zero is never it.
- A run that observed NO records does not advance an instant cursor at all. Advancing an empty run's
  cursor to `now − overlap` walks the watermark past a window the source had not yet made visible.
- The overlap is bounded above (§8, 24 h): an overlap larger than the bound is a full re-read on
  every run wearing a watermark's clothes.

The records the overlap re-serves are **exactly** what the dedup index absorbs — which is why I-4's
key is a content address and not a stamp comparison: re-reading is the correctness mechanism, and it
is only free because re-reading costs nothing.

`kind=ordinal` needs no overlap when the source's ordinal is assigned at commit; it needs one
expressed as an ordinal gap when the ordinal is assigned at write. This document does not guess
which a source does: `overlap=` is accepted on `kind=ordinal` as a count and is optional there,
because an ordinal source that needs one says so in its own documentation.

### §3.7. Epoch, reseed, and what a reseed costs

An **epoch** is the source's own statement that its identities have been renumbered — `UIDVALIDITY`
is the canonical instance, a re-created replication slot and an expired delta link are others.
`epoch-path=` names where it is read. When it differs from the watermark's, `run` refuses
`CXER6405` and captures nothing: computing a delta against a source whose identities no longer mean
what the index thinks is worse than stopping, and `imap.md` §2.4 says so about the same fact —
"that refusal *is* the safety property".

`reseed` (§6.2) is how a deployment answers it. `reseed-plan` (§6.1) is the pure decision of what a
reseed invalidates:

- the watermark's cursor and epoch: replaced by a fresh baseline;
- the dedup index: **kept**, not cleared, when identities are stable across the epoch (the delta-link
  case), and cleared when they are not (the `UIDVALIDITY` case). The declaration says which, and a
  reseed that cleared a still-valid index would re-emit the whole source as `op=:create`;
- `seq=`: preserved, so a source's run history is continuous across a reseed;
- nothing on the journal: **a reseed never rewrites history.** The stream is append-only
  (`journal.md` §4.5) and the record of what was captured under the old epoch stands.

On `mode=log` the fresh baseline is the LOG's as well as the watermark's: a reseed has the kit write
a new baseline into the change table first (§3.4.1) — the marker and every row's current state —
and the reseeded source's next run starts there, so a source refused `CXER6413` for a lost position
resumes from the table's state rather than from a position the log no longer holds. With the index
kept, every row that did not move dedups; an identity deleted INSIDE the lost window stays in a kept
index (nothing in the log says it went), which is what `identities=epoch-scoped` — the cleared index
— is for. On postgres the fresh baseline is read rather than written (§3.4.2): the reseeded source's
next run reads the table under one snapshot, and the reseed first drops a slot whose WAL is lost and
makes it anew, so a slot that was gone or lost is a slot again.

A reseed is capability-gated, audited, and never an agent's own decision (§5.4). A reseed with no
capability, no reason, or requested through an agent's face refuses `CXER6410`.

### §3.8. Failure isolation between sources

Four mechanisms, and this document claims exactly these and no more:

1. **The lease** — per `(deployment, source, tenant)`, so one source's long run blocks only its own
   next run (I-11).
2. **The budget** — per source and per tenant (§4.3): one source's backfill cannot spend another's
   window, and one tenant's cannot spend another tenant's.
3. **The bounds** — §8's per-run record and byte bounds, so a delta storm refuses its own run
   (`CXER6407`) instead of exhausting the process.
4. **The dead letter** — a record this module refuses is dead-lettered and counted rather than
   wedging its source forever (§4.5), bounded by the poison bound.

What this document does NOT claim: memory isolation, CPU isolation, or that one source cannot
exhaust the process. Those are the host's and the operating system's, and a sync contract that
claimed them would be claiming something no one implemented (`connector.md` §14.2 row 4, inherited).

---

## §4. The enterprise model

### §4.1. Who operates a sync

A sync is operated by a **deployment**, on behalf of a **tenant**, over a source that belongs to a
connector feature. Concretely, for one `acme` feature serving forty tenants: one sealed package, one
pinned version, forty credential bindings, forty **watermarks**, forty **dedup indexes**, forty
leases, forty cadences, one audit stream, one `[capture]` declaration.

This is the ordinary XAP deployment model with one element added to the deployment's state, and the
kit's model is otherwise unchanged — which is the point of I-1 and of `connector.md` I-1 beneath it.
An operator who can run a connector can run a sync.

### §4.2. The source's credential, through the kit

This module holds no credential and dials nothing (I-7). Every read travels through a `connector`
handle the deployment bound, so the chain is `connector.md` §4.2's verbatim: the feature declares a
scheme and a handle, the deployment binds the handle, the value is resolved at the effect point and
exists for the duration of one request.

What this module adds is one place the chain could have leaked and does not: a watermark, a dedup
index, a delta, a run record and a status are all **persisted or exported**, and a credential value
in any of them refuses `CXER6310` — the kit's code, at the moment the value would be written, so the
refusal names the same thing an operator already knows how to read. A `cursor=` is the one field a
source controls completely, and it is the reason that check is at write and not only at declare: a
vendor that puts an access token in its own delta link must not have it persisted into a deployment's
store.

### §4.3. Per-source budgets

Three limits, never conflated:

- **The vendor's**, per gateway across every tenant — the kit's, spent by the walk
  (`connector.md` §4.3), unchanged here.
- **The tenant's**, per gateway per tenant — the kit's, unchanged here.
- **The source's**, per `(feature, gateway, tenant)` per run: §8's record count, byte total, page
  count and poison bound. This is the one this module adds, and it exists because a walk that is
  within budget can still produce a run that is not: forty thousand small pages inside the vendor's
  rate limit is a delta storm the rate limit has no opinion about.

A run over the source bound refuses `CXER6407` **after appending what it had** and leaves the
watermark at the last completed position, so the next run continues rather than restarting — a
backfill of a large source is a sequence of bounded runs by construction, and the operator sees each
one in the audit stream.

`max=0` records admits nothing and is how a deployment stops one source without unbinding it or
losing its watermark — the `connector.md` §3.4 posture, one component along.

### §4.4. What the audit sink records for every capture run

One `audit` record per RUN — per run, not per delta, with the counts carried — emitted on the
completion path, the refusal path and the failure path alike:

```cx
[audit module=sync action=:capture
       actor='service:acme-sync' authority='binding:acme/prod/tenant-17'
       subject='acme/acme-api/list-contacts'
       decision=:announced at='2026-09-13T10:04:11Z'
  [capture-run run='r-41' mode=:polling-diff kind=:instant tenant='tenant-17'
               pages=3 records=412 suppressed=394 stop=:absent
               cursor-before='2026-09-13T09:54:11Z' cursor-after='2026-09-13T09:59:11Z'
               epoch='7' seq=41 reseed=false bytes=41062
    [counts create=11 change=7 delete=0 refused=0]]]
```

Normative content:

- `module=sync`, `action=:capture` (a run) or `:reseed` (a reseed), and the closed-five `decision=`
  per `audit.md` §2.2: `:announced` for a run that completed, `:refused` for one this module
  refused, `:denied` for a capability refusal.
- `subject=` is the **qualified source name** — feature, gateway and verb. It is not a URL: the URL
  is the kit's audit record's, one per outbound call, and duplicating it here would double-count
  every walk in the one stream an operator queries.
- The `[capture-run]` detail is this module's own vocabulary, moved verbatim by `audit` and never
  parsed by it (`audit.md` §2.3): the run id, the mode and kind, the tenant, the page and record
  counts, the suppression count, the stop reason, the cursor **before and after**, the epoch, the
  run sequence, whether a reseed occurred, and the byte total. The run's byte total (`bytes=`) is
  the sum, over every record the run read, of that record's canonical bytes — the bytes §2.5's
  address hashes and the per-record bound measures — never the layout of the page that carried
  them.
- **The record carries no record content and no cursor a credential could hide in.** Counts, not
  payloads; and `cursor-before=`/`cursor-after=` are subject to §4.2's write-time refusal exactly as
  the watermark is.
- `audit:require` (`audit.md` §5.1) is called at `open`: a deployment that runs syncs with no audit
  sink bound refuses at BOOT, not at the first run.

The two cursors in one record are what make an operator's hardest question answerable from the audit
stream alone: *did this source move, and to where* — without reading the store and without trusting
a status endpoint that reads the same value it reports.

### §4.5. Failure isolation, dead letters, and the poison bound

A record this module refuses — over the byte bound, or whose identity refuses `CXER6408` — is
written to the feature's dead-letter stream as `[delta op=:refused]` carrying the identity, the
address and the refusal code, counted in the run record, and **the run continues**. The stream is
`fabric`'s DLQ (the inventory's row 31 answer), not a second durability story.

The exception is bounded. Beyond §8's poison bound of refused records in one run, the run itself
refuses `CXER6407`: a source that is refusing most of what it serves is a source whose declaration
or whose vendor changed, and advancing past it silently would lose exactly the records an operator
needs to see.

The watermark **does** advance past a dead-lettered record. That is a deliberate, audited exception
to "never advance past an unemitted delta" (I-5): the alternative is a source stuck forever on one
malformed record, which is the failure mode dead-letter queues exist to prevent. The refusal is on
the DLQ, in the run record and in the audit stream — three places, none of them silent.

### §4.6. The deployment binding

The binding is deployment data and carries exactly:

| Bound | Why it is here and not in the declaration |
|---|---|
| the cadence (`every` / `cron`, through `sched`) | how often a vendor tolerates being asked is an operational fact (§2.6) |
| the store URL the watermark and index live in | one package, two deployments |
| the journal and the stream captured changes land on | the same |
| the dead-letter stream | the same |
| the per-source budget: records, bytes, pages, poison | §4.3 |
| the dedup horizon, where a deployment tightens it | §8 |
| the lease duration | §8 |
| `enabled` / `paused` per source per tenant | §5.2 — an operator stops one source without unbinding it |
| the bounds of §8, where a deployment tightens them | a ceiling may be lowered by a deployment, never raised |

A deployment may TIGHTEN any bound in §8 and may not loosen one: the spec'd value is the ceiling. An
attempt to raise one refuses `CXER6400` at open, naming the bound.

**The staged run's held text, `stage-bytes`** (cx-platform-connector#75; RULED: STAGE-75, RULING
(DISPATCHER, DECIDE-1) 03:32 ET 2026-12-08 (2)). A run that stages (§3.1 steps 6-7 held apart: every
page decided before any delta reaches the adapter stream) keeps each decided page's deltas as ONE
canonical text and holds those texts in memory up to `stage-bytes` — the sum of their UTF-8 bytes.
The page that takes the held total past `stage-bytes` sends every held text, in page order, to the
sync's own store as ONE chunk: its own document, named by the alias
`sync-stage/<tenant>/<source>/<run>/<page>`. The publish reads the chunks in order, then the texts
still held, appending each page's deltas before the next page is parsed and before the one commit
(I-2); after the commit the run deletes its chunks once. A refused run publishes nothing and leaves
no `sync-stage/` alias; `open` sweeps the chunks of a run that died. `stage-bytes` is a §8 bound like
any other: its ceiling is 8 000 000 and is the default, a deployment lowers it through `bounds`
(§6.3) to bound a run's memory tighter — the smallest, 0 or 1, spills every page that carries a
delta — and a value above the ceiling refuses `CXER6400`. It moves where the deltas wait, never
which deltas are appended or in what order: a run's adapter stream and its watermark are the same
for every value of `stage-bytes`.

**A page's deltas are appended as ONE batch** (cx-platform-connector#75, design-conn58a §3 C3):
the publish hands each page's deltas to the adapter stream by `journal:append-all` (`journal.md`
§3.2): one commit, the head moved once, each entry byte-equal to the same delta appended alone; a run
that holds its whole read (§3.1, a dry run aside) appends its deltas the same way, at most 65 536 a
batch. A page the journal refuses therefore appends NONE of its deltas (before, it appended every
delta but the refused one), and the run refuses with the code the journal answers, the code the
page's first refused delta would have answered when appended alone. Pages appended before or after
it stay in the stream uncommitted: the run commits nothing, and the next run reads them again as
after a crash (§7.3). A journal handle that refuses `append-all` (`CXER4610`: a replication group or
placement, a store mounted over the wire, a keep-newest stream) is appended one delta at a time, as
before.

### §4.7. What a restart replays, and what it never replays

| | Replayed | Never replayed |
|---|---|---|
| below the last committed watermark | nothing | every record at or below it — the cursor is where the next read starts |
| within the dedup horizon | re-read and **suppressed**: counted, no journal entry | — |
| beyond the dedup horizon, unchanged | re-read and appended as `op=:change` with `address` equal to `prior` — a change of zero, every fold identical (§7.3) | — |
| a run that crashed mid-append | its whole page set, absorbed by the two rows above | — |
| a completed delta's downstream effect | — | never: the journal append IS the effect, the stream is append-only, and a fold over a repeated state is the same fold |
| history under a previous epoch | — | never: a reseed takes a new baseline and rewrites nothing (§3.7) |

A `:paused` watermark is resumed by `resume` and by nothing else: a restart does not un-pause a
source, because "it came back after the deploy" is not an operator's decision.

### §4.8. The rows that grade "enterprise-usable"

An enterprise reviewer reads for these eight, and each has a section and a case family:

| # | The question | Answered in | Graded by |
|---|---|---|---|
| 1 | Can a crash lose a change? | I-2, §3.5 | crash-window family |
| 2 | Can a restart double-count one? | I-3, I-4, §7.3 | dedup + replay families |
| 3 | Can a source push a watermark backwards, or make us re-pull everything? | I-5, §3.7 | attack: watermark rollback, epoch forgery |
| 4 | Can one source's storm starve another's cadence? | §4.3, §4.5, §3.8 | budget + isolation families |
| 5 | Can a sync report healthy while capturing nothing? | I-6, I-8, §3.6, §8's stall bound | `CXER6401`, `CXER6406`, `CXER6417` families |
| 6 | Is every run recorded, with what moved and by how much? | §4.4 | audit family |
| 7 | Can a credential reach the store, the journal or the audit stream? | I-7, §4.2 | custody family |
| 8 | Can an operator tell which failure happened, and what to do next? | §9, §4.4, §4.5 | the error-code families |

---

## §5. The agent model

### §5.1. What an agent sees

An agent never sees a watermark, a cursor, an index or a lease. It sees the connector feature's
verbs as tool descriptors (`connector.md` §5.1, `x/tools.md` §2–§3) over data that is *already
current*, which is the entire consumer-visible value of this module: the surface an agent reads is
live because a sync updated it in place, and the agent does not know that a sync exists.

Where an agent is given the operator's face, it sees exactly one read:

```cx
[sync-status source='acme/acme-api/list-contacts' tenant='tenant-17'
             mode=:polling-diff kind=:instant state=:running
             cursor='2026-09-13T09:59:11Z' epoch='7' seq=41
             last-complete-at='2026-09-13T10:04:11Z' lag=5m0s
             stalled-runs=0 horizon=8817]
```

`status-of` (§6.1) is pure over a watermark and `$now`, so what an agent is shown and what an
operator reads are the same value computed the same way — there is no second health view to drift.

### §5.2. Starting, inspecting, pausing and resuming

| An agent wants to | It does | The capability |
|---|---|---|
| know whether a source is current | `status` (§6.2) — or the projected read of it | `read` |
| ask for a source to be captured now | emit the feature's own ingest verb through the PEP; the deployment's `run` follows | the verb's own grant |
| stop a source | `pause` — the watermark stands, the lease is released, runs are refused until `resume` | `write` **and** the deployment's pause grant |
| start it again | `resume` | the same |
| take a new baseline | it does **not** — `reseed` is §5.4 | — |

`pause` and `resume` are the operator verbs an agent may hold, because both are reversible and
neither loses a position: a paused source's watermark is exactly where it was, and the changes it
did not capture are still at the source. That is the test this document applies to what an agent may
be given.

### §5.3. What an agent may not do

- **Move a watermark.** Not forward (skipping changes that are then never captured) and not backward
  (re-emitting every downstream effect). `CXER6404` is the refusal and it does not care who asked.
- **Reseed.** §5.4.
- **Raise a bound**, widen a horizon, lengthen an overlap or lower a cadence floor. §4.6 — an agent
  operates inside the deployment's ceilings and cannot argue with them.
- **Disable dedup.** There is no verb, no opt and no bound that turns it off; exactly-once-effective
  is not a setting (§7.3).
- **Read another tenant's watermark, index or status.** `CXER6412`.
- **Write its own audit record.** `audit.md` §4.4; the record of what an agent caused through a sync
  is written by this module.

### §5.4. A reseed rests on a person

A reseed re-baselines a source: depending on what changed, it can re-emit the entire source as
creates, and every downstream fold, surface, notification and act that reads the stream sees them.
That is an operational decision with a blast radius, and it is never inferred — not from an epoch
change (which refuses, §3.7, and waits), not from a stalled cursor, not from an agent's judgment
that the data looks wrong.

`reseed` therefore requires the deployment's reseed grant, a `reason` argument that is recorded, and
an audit record with `action=:reseed`; absent any of the three it refuses `CXER6410`. An agent that
believes a reseed is needed reports the `[sync-status]` and the refusal, which is the thing a person
needs in order to decide.

The deployment's reseed grant is `sync:reseed`, its own `authz` capability checked over the
qualified source — not folded into `net` or `write` — because a deployment may grant every other
platform-group verb and still withhold reseed alone (RULED: SYNCT-1, case sync-l55-014).

---

## §6. The public function surface

Twenty verbs: thirteen Ring 1 and pure, seven in the platform group. The split is the corpus's foundation — every
decision this module makes is in the pure half, so the corpus grades decisions rather than stores
(the `connector` shape of #1430 and the `smtp`/`imap` shape of #1085).

### §6.1. Ring 1 — the pure half: no store, no journal, no clock, no capability

```cx
[?def validate      scope=public pure [returns element] ($source::element $opts::map {}) ...]
[?def capture-of    scope=public pure [returns any]     ($gateway::element $verb::element) ...]
[?def watermark-init scope=public pure [returns element] ($capture::element $source::string $tenant::string) ...]
[?def plan-poll     scope=public pure [returns element] ($capture::element $watermark::element $intent::element) ...]
[?def dedup-key     scope=public pure [returns element] ($capture::element $record::any) ...]
[?def diff-page     scope=public pure [returns element] ($capture::element $index::element $page::element $now::datetime $opts::map {}) ...]
[?def advance       scope=public pure [returns element] ($capture::element $watermark::element $observed::element $stop::element) ...]
[?def epoch-of      scope=public pure [returns any]     ($capture::element $response::element) ...]
[?def reseed-plan   scope=public pure [returns element] ($capture::element $watermark::element $reason::string $opts::map {}) ...]
[?def horizon-prune scope=public pure [returns element] ($index::element $now::datetime $bounds::map {}) ...]
[?def delta-record  scope=public pure [returns element] ($capture::element $delta::element $facts::map {}) ...]
[?def audit-record  scope=public pure [returns element] ($run::element $outcome $facts::map {}) ...]
[?def status-of     scope=public pure [returns element] ($watermark::element $now::datetime) ...]
```

- **`validate`** — a `[capture]`, a `[gateway]` carrying one, or a whole `[feature]` document in;
  `[findings [finding code= where= …]…]` out. By default it REPORTS and never refuses — the
  checker's answer is data an author or a step reads; the refusals happen at `open` (§6.2). The
  `connector:validate` and `audit:validate` posture, for the same reason. `{strict: true}` (§6.3)
  raises the FIRST finding as its own err instead, which is the mode a gate and `open` itself run
  it in: one function decides what is wrong, and the caller decides whether being wrong is fatal —
  the alternative is a checker and an opener that can disagree.
  The `strict` choice is about the SUBJECT and never about the ARGUMENTS. An `opts` value that is
  itself invalid — a `bounds` key naming no §8 bound, or a `max-records` above §8's ceiling, which
  is a deployment trying to raise one (§4.6) — refuses `CXER6400` whatever `strict` says, because a
  checker told to check against an impossible bound has no honest finding to report, and reporting
  one would make a raised ceiling look disapproved of rather than refused.
- **`capture-of`** — the EFFECTIVE `[capture]` for one verb: the verb's own child where it carries
  one, otherwise the gateway's, otherwise `()` — the absence channel, because a verb with no capture
  anywhere is an ordinary non-incremental verb and not an error (`connector:paginate-of`'s rule, and
  resolved in one place so three callers cannot resolve it three ways).
- **`watermark-init`** — the baseline `[watermark]` for a first run: `seq=0`, `status=:complete`, no
  cursor, no epoch, an empty `[horizon]`. A first run therefore costs one read and produces creates,
  which is the correct and the only honest baseline — `imap.md` §2.4's "with no state at all it
  returns a baseline", generalized.
- **`plan-poll`** — the `[intent]` for the next read: the committed act in its one canonical form,
  `[do 'acme/list-contacts' [updated-since '2026-09-13T09:54:11Z']]` (RULED: #1260 CA-1), with the
  watermark's cursor placed in the declared `since-param=` slot and nothing else changed. A capture
  with no `since-param=` answers the intent unchanged, which is shape (b) of §3.2.
  On a baseline run the slot stays empty, and the kit binds an empty `since-param=` slot on a
  `kind=db` call as `db_access.md` §7.1's absent parameter, `[param name=since null=true]` — SQL's
  NULL, not `''` — so `coalesce(:since, '')` reads the whole source and `:since IS NULL` is true
  (RULED: DBNUL-1, SYNC-4; `sync-134`, `sync-135`).
- **`dedup-key`** — §2.5. The identity from `key=`, the address from the record's canonical bytes.
  Pure, so an identity collision is a fixture rather than a production overwrite.
- **`diff-page`** — §3.2's table: `[diff [delta …]… [index …] suppressed=N]`. `$now` is an argument
  because the delta's `observed-at=` is relative to it and this module reads no clock. `$opts`
  carries `known` — the identities an unfiltered read must account for, without which a delete
  cannot be emitted (§3.2 shape (b)) — and a `max-records` tightening (§6.3). It reads each element
  CHILD of the `$page` it is handed as one record, so the kit's own page shape (`[rows [row …]]` for
  `kind=db`, the decoded body for `http`) is passed in unchanged (RULED: SYNC-2, case sync-l55-002).
  **A kit OUTCOME is read as the records it carries** (RULED: STREAM-1, GAPS-1; cx-private#1814
  gap-041, `sync-gap1814-041`…`043`): a `kind=db` outcome's `[rows]`; a `kind=sftp` or `kind=ftp`
  outcome's `[listing]`, each `[entry name= kind= size= modified=]` one record (`file_surface.md`
  §2.2); a `kind=http` `[response]`'s DECODED BODY — the members of a top-level array, else of the
  body's largest array member (the reading `connector.md` §2.2's EMPTY test makes), each JSON object
  a `[record]` with one child element per key, so `key=` and `version=` step into it by name. `run`
  reads every page through the same function, and `open` admits `mode=polling-diff` on a `kind=db`,
  `sftp`, `ftp` or `http` gateway — the portable baseline §3.2 promises every connector; any other
  kind still refuses `CXER6401` at open, never downgraded (I-6).
- **`advance`** — §3.1 step 8 and §3.6's arithmetic, over the `[observed]` and `[stop]` of §3.1.1:
  the next `[watermark]`, or an err value — `CXER6404` on a regression or a re-walked opaque cursor,
  `CXER6405` on an epoch that differs from the watermark's, `CXER6406` on a stall past §8's bound,
  `CXER6407` past the run's record, byte or poison bound, `CXER6409` on an instant advance with no
  overlap or computed from a clock, and the kit's `CXER6319` / `CXER6311` / `CXER6304` on a provider
  cursor that escapes the watermark's `host=`, carries CR/LF/NUL, or is over the cursor bound
  (§3.3). **This is the function the whole module's soundness rests on, and it is pure**, which is
  why a crash-window fixture needs no crash and why every refusal above is reachable with no socket.
- **`epoch-of`** — the source's epoch from `epoch-path=` over one `[response]`, or `()` where none
  is declared. Separate from `diff-page` because it is read from the run's FIRST response and
  compared before any delta is diffed or appended (§3.1 step 3) — the earliest point at which a
  value the source has to send can be compared at all.
- **`reseed-plan`** — §3.7's decision: what a reseed invalidates and what it keeps, as
  `[reseed cursor=:reset epoch=:reset index=:keep|:clear seq=:preserve reason='…']`, the
  `index=` arm taken from `identities=` (§2.1). It REFUSES `CXER6410` on an empty `reason`, and on
  an `$opts` `actor` that is an `agent:` principal — §5.4's "a reseed rests on a person" decided
  purely, so the refusal is a fixture rather than a review of a call site.
- **`horizon-prune`** — §2.5's bounded index, pruned by count and by age, oldest first.
- **`delta-record`** — the journal event value for one delta (§2.5's shapes), with the record
  canonicalized and the address computed.
- **`audit-record`** — the `[audit]` record for one run (§4.4), with the `decision=` derived from the
  outcome and the `[capture-run]` detail from `$facts`. Pure, so "a credential never reaches the
  record" is a fixture and not a review.
- **`status-of`** — §5.1's `[sync-status]`, including `lag=` computed against `$now`.

### §6.2. The platform group — the executing half

```cx
[?def open   scope=public impure [effects [read] [net]]                 [returns element] ($host::element $source::string $opts::map {}) ...]
[?def close  scope=public impure [effects [read] [net]]                 [returns null]    ($sync::element) ...]
[?def run    scope=public impure [effects [read] [write] [net] [clock]] [returns element] ($sync::element $opts::map {}) ...]
[?def status scope=public impure [effects [read] [net] [clock]]         [returns element] ($sync::element $opts::map {}) ...]
[?def pause  scope=public impure [effects [read] [write] [net] [clock]] [returns element] ($sync::element $opts::map {}) ...]
[?def resume scope=public impure [effects [read] [write] [net] [clock]] [returns element] ($sync::element $opts::map {}) ...]
[?def reseed scope=public impure [effects [read] [write] [net] [clock]] [returns element] ($sync::element $reason::string $opts::map {}) ...]
```

Every verb that reads or moves the host journal's watermark declares `[net]`: a served or placed store is reached over the network, and a head read the verb's effects do not admit is a refusal the verb ANSWERS with its code — never an empty watermark (`cursor='' seq=0`) (cx-platform-connector#56).

- **`open`** — resolves the source in `$host`, opens the connector handle it reads through, binds the
  store, the journal and the dead-letter stream, and answers a `[sync source= tenant= …]` handle. It
  is **idempotent per `(deployment, source, tenant)`**. On `mode=log` over sqlite it installs the
  change table through the kit (§3.4.1), over postgres the publication and the replication slot
  (§3.4.2), so a second `open` installs nothing. Every boot refusal
  happens here: `CXER6400`
  (an invalid declaration, or a deployment raising a bound), `CXER6401` (a mode the engine or the
  backend cannot execute — `mode=log` over any backend but sqlite and postgres, §3.4), `CXER6402` (a rung the mode does not support), `CXER6409` (an instant
  kind with no overlap), `CXER6411` (no store or no journal bound), `CXER6416` (a cadence below the
  floor), `CXER6417` (`deletes=observable` where absence is invisible), and the `audit:require`
  refusal of §4.4. A boot refusal is a deployment the operator fixes before a customer sees it. The
  shipped `open` carries `env`, `clock` and `write` beside `[read] [net]` above, wider than this
  illustrative list — the host resolution, the handle's timestamps and the boot-time journal/store
  bind of §4.6 read and write them (RULED: SYNCT-1, case sync-l55-008).
- **`close`** — releases the handle, its lease and its connector. Idempotent: closing a closed handle
  is `null`, never an error (the `io`/`net`/`connector` posture).
- **`run`** — §3.1. One run, one audit record, one lease. The shipped `run` carries `env` beside
  `[read] [write] [net] [clock]` above, wider than this illustrative list (RULED: SYNCT-1, case
  sync-l55-009).
- **`status`** — the persisted watermark read back through `status-of`. The one verb an operator
  face and an agent face share.
- **`pause`** / **`resume`** — §5.2. `pause` releases the lease and refuses subsequent runs
  (`CXER6414` names the pause rather than a holder); `resume` admits them. Neither writes an audit
  record — both commit the watermark's status straight to the journal, the way `open` and `run` do —
  and neither moves a cursor (RULED: SYNCT-1, case sync-l55-013).
- **`reseed`** — §3.7 and §5.4. Capability-gated, `reason` required and recorded.

### §6.3. The `opts` every verb takes

| Key | Verbs | Meaning |
|---|---|---|
| `tenant` | `open` | the tenant this handle serves; absent means the deployment's single tenant |
| `verb` | `open` | the feature verb whose `[capture]` override applies; absent means the gateway's |
| `stream` | `open` | the journal stream a delta lands on, bound as the handle's `deltas` attribute; absent means the qualified source name (RULED: SYNCT-1, case sync-l55-008) |
| `strict` | `validate` | when true, the first finding is raised as its own err instead of reported — the mode `open` and a gate run the checker in (§6.1) |
| `bounds` | `open`, `diff-page`, `horizon-prune` | a deployment's tightening of §8, never a loosening. Its keys are the bounds' own names — `max-records`, `max-bytes`, `max-refused`, `max-entries`, `max-age`, `stage-bytes` — and a key naming no §8 bound, or a value above its ceiling, refuses `CXER6400` |
| `max-records` | `run`, `validate`, `diff-page` | a tightening of the record bound, never above the deployment's — a page or run past it refuses `CXER6407`. A value ABOVE §8's ceiling is a deployment raising a bound (§4.6) and refuses `CXER6400` at every one of the three, `strict` or not (§6.1) |
| `max-entries`, `max-age` | `horizon-prune` | §8's two horizon bounds, passed as the `$bounds` map; whichever binds first prunes, oldest entry first (§2.5) |
| `known` | `diff-page` | the identities the index holds for this source, so an unfiltered read can emit `op=:delete` for one that is absent (§3.2 shape (b)). Absent means the read was filtered and absence is not a signal (I-8) |
| `actor` | `reseed-plan`, `reseed` | the principal asking, in `audit.md` §2.2's three shapes. An `agent:` principal refuses `CXER6410` (§5.4) |
| `pace` | `run` | a duration, handed unchanged to the one walk the run makes — the staged run's `connector:walk-each` and the held run's `connector:walk` alike (`connector.md` §3.4, §6.4; cx-platform-connector#83, DESIGN-70 §4.7). A spent budget window is waited out instead of refused; the bounds stay the connector's (5 minutes a wait, 1 hour a call, the deployment's `[bounds max-pace=]`), and the walk's one connector record says `paced=`. A run still refused answers the walk's err as without it — `CXER6307` with `waited=` and its `[resume]` child. Absent means today's walk: a spent window refuses at once |
| `dry-run` | `run` | decide everything, append nothing, commit nothing, and answer the `[run]` record that would have been written — the `journal:dry-run` posture, and the safe way to answer "what would a reseed emit" |
| `index` | `reseed` | `:keep` or `:clear`, overriding `reseed-plan`'s default with an audited choice |
| `at` | `status` | the instant `lag=` is computed against; absent means `$now` |

### §6.4. Verbs deliberately absent

- **No `every`, `cron`, `schedule` or `poll-forever`.** Cadence is `sched`'s and the deployment's
  (§2.6). A sync module that owned a scheduler would be a second scheduler to verify.
- **No `get`, `walk`, `paginate` or `classify`.** The kit has them, and a second walk here would be
  the second implementation CK-5 refused.
- **No `append`, `fold`, `snapshot` or `verify`.** They are `journal`'s. This module appends through
  `journal:append` and folds nothing.
- **No `put-doc`, `get-doc` or `address`.** They are `store`'s, and the address this module compares
  is the one the store computed.
- **No `transform`, `map-fields` or `upsert`.** A record's meaning is the feature's nouns; an
  upsert-by-external-id is an endpoint's property and not the engine's (`connector.md` §7.5,
  inventory row 29).
- **No `rewind`, `set-watermark` or `skip`.** Moving a cursor by hand is `reseed` with a reason and
  a grant, or it is nothing (§5.3, §5.4).
- **No `diff-record`.** A record is diffed by content address, and a field-level difference is
  `#728` component 4's lineage question, not this contract's.

### §6.5. Ring, capability and effects of every verb

| Verb | Ring | Purity | `[effects]` | Capability |
|---|---|---|---|---|
| `validate` | 1 | pure | — | none |
| `capture-of` | 1 | pure | — | none |
| `watermark-init` | 1 | pure | — | none |
| `plan-poll` | 1 | pure | — | none |
| `dedup-key` | 1 | pure | — | none |
| `diff-page` | 1 | pure | — | none |
| `advance` | 1 | pure | — | none |
| `epoch-of` | 1 | pure | — | none |
| `reseed-plan` | 1 | pure | — | none |
| `horizon-prune` | 1 | pure | — | none |
| `delta-record` | 1 | pure | — | none |
| `audit-record` | 1 | pure | — | none |
| `status-of` | 1 | pure | — | none |
| `open` | 2 | impure | `[read] [net]` | `net` (the connector handle is opened here, so a mis-granted deployment fails at boot) |
| `close` | 2 | impure | `[read]` | none |
| `run` | 2 | impure | `[read] [write] [net] [clock]` | `net`; `write` is the journal's, the store's and the audit record's; `clock` is the `$now` the diff, the overlap and the lag read |
| `status` | 2 | impure | `[read] [clock]` | `read` |
| `pause` | 2 | impure | `[read] [write] [clock]` | `write` |
| `resume` | 2 | impure | `[read] [write] [clock]` | `write` |
| `reseed` | 2 | impure | `[read] [write] [net] [clock]` | `net`, `write`, and the deployment's reseed grant (§5.4) |

The capability is checked at the effect point and BEFORE pack availability: a build without the
http-client pack still answers `CXER0271` first, so "may I reach the network" never varies with
which packs a build included (the `oidc.md` §9 and `connector.md` §6.6 rule, for the same reason).

---

## §7. Semantics

### §7.1. Determinism, purity and the two rings

Every Ring 1 verb is a function of its arguments alone. None reads a clock — `$now` is always an
argument — none reads a store, none reads a binding, and none is capability-gated. Two calls with
equal arguments answer equal values, byte for byte, on every profile.

That is what makes the corpus possible before the implementation and hermetic after it: an advance
against a watermark of `'2026-09-13T09:54:11Z'`, an overlap of `5m` and an observed maximum of
`'2026-09-13T10:04:11Z'` is graded with a `$now` the case supplies, and the answer is the same in
2026 and in 2046.

### §7.2. The watermark is monotone under its own ordering

`advance` never answers a watermark whose cursor is behind its input's under `kind=`'s ordering
(§2.3), never answers one whose `seq=` is lower, and never answers one whose `epoch=` differs from
the input's without a `[reseed]` having been applied. A source that serves an older cursor, an older
stamp or a lower ordinal is a source replaying itself, and `CXER6404` is how it presents here
instead of as a silent re-capture.

The one legal non-advance is `seq=` alone: an empty run, a run whose every record was suppressed and
a run under `kind=content` with an unchanged address all increment `seq=` and move no cursor. The
stall bound (§8) is what makes the difference between "nothing is changing" and "the cursor is
stuck" observable: §8's stalled-run bound refuses `CXER6406`, which an operator reads as *this
source has not moved in a hundred runs and that is not normal*.

### §7.3. Exactly-once-effective, stated precisely

> For every record a source serves, the journal's fold over this source's stream yields the same
> value it would yield if the record had been captured exactly once, however many times it arrived.

Three things make it hold, and all three are graded:

1. **The key is a content address over a declared identity** (I-4), so "the same record" is a
   byte-level fact and never a heuristic.
2. **A delta is a state, never a difference** (I-3), so a repeated delta is idempotent under every
   fold that reads the latest per identity.
3. **The append precedes the commit** (I-2), so the crash window duplicates rather than loses, and
   (1) and (2) absorb the duplicate.

And what it does **not** claim, stated as plainly:

- It is **not exactly-once-appended.** Within the dedup horizon a duplicate is SUPPRESSED and no
  entry is written. Beyond the horizon it is APPENDED, as `op=:change` whose `address` equals its
  `prior` — a change of zero. The entry exists; the fold is identical. A deployment that needs the
  entry count itself to be exact widens the horizon, and §8's ceiling is the honest limit of what
  bounded memory can promise.
- It is **not exactly-once-delivered downstream.** What a consumer does with a journal entry is the
  consumer's; this module guarantees the stream's fold, which is the thing a journal makes
  guaranteeable.
- It says nothing about records the source never served. A source that hides a change hides it from
  the fold too, and no cursor contract can see what was not sent.

### §7.4. Refusal semantics

This module distinguishes three things and never conflates them:

- A **refusal** — the run did not happen, or did not complete, by this module's decision: the lease
  (`CXER6414`), the epoch (`CXER6405`), a bound (`CXER6407`), a regression (`CXER6404`), a
  declaration (`CXER64xx` at open). The audit record's `decision=` is `:refused` or `:denied`. What
  was already appended stands; the watermark is where the last completed run left it.
- A **failure** — the source or the transport failed, and the kit's `classify` answered an err
  (`connector.md` §3.3). The audit record's `decision=` is `:announced` with the failure in the
  detail: something DID leave the process.
- A **stop** — the run ended normally. `:absent` and `:empty` advance the watermark; `:cycle` and
  `:max-pages` carry the kit's err and advance only as §3.1 allows.

The distinction is graded: a fixture that expects a refusal and receives a failure is a case that
failed, not a case that rounded.

### §7.5. Deletion, and the honest limit of absence

A delete is emitted only where absence is a signal (I-8). This document states the three shapes in
§3.2 and refuses `CXER6417` on a declaration that claims otherwise, because the alternative — a
`deletes=observable` declaration on a filtered poll — produces a sync that is correct about creates
and changes and silently wrong about deletes for as long as it runs, and nothing downstream can tell.

A consumer whose source reports removals in its own vocabulary (a graph's `@removed` annotation, a
tombstone record, a soft-delete flag) declares `deletes=observable` with `mode=provider-delta` and
expresses the removal as a record whose identity is present — the contract carries it, and no CX
change is needed. That is I-9 at the one place it is most tempting to write provider code.

---

## §8. Bounds, and the attack surface the corpus carries

Every bound is a spec'd ceiling a deployment may lower and may not raise (§4.6). A value outside its
bound is a refusal naming the bound, never a truncation and never a clamp.

| Bound | Ceiling | Refusal |
|---|---|---|
| records per run | 1 000 000 | `CXER6407` carrying `records=` |
| bytes per run | 1 GiB | `CXER6407` carrying `bytes=` |
| bytes per record | 16 MiB | `CXER6415` |
| pages per run | the `[paginate]` declaration's `max-pages=` | `connector`'s `CXER6302` |
| records per page | 100 000 | `connector`'s `CXER6324` |
| refused (dead-lettered) records per run | 1 000 | `CXER6407` carrying `refused=` |
| staged held text per run, UTF-8 bytes (`stage-bytes`, §4.6) | 8 000 000 | — (past it the held text spills to the stage as one chunk; never a refusal) |
| dedup horizon, entries per source | 1 000 000 | — (the horizon is the bound; §7.3 states its cost) |
| dedup horizon, age | 30 days | — (the same) |
| watermark bytes | 64 KiB | `CXER6403` |
| cursor length | 4 KiB | `connector`'s `CXER6304` |
| identity length | 1 KiB | `CXER6408` |
| `overlap=` | 24 hours | `CXER6409` |
| cadence floor, per source | 1 second | `CXER6416` |
| consecutive runs with no cursor advance | 100 | `CXER6406` |
| lease duration | 1 hour | `CXER6414` (a run past it has lost the lease) |
| sources per deployment | 10 000 | `CXER6400` |

The run's byte total (`bytes=`) is the sum, over every record the run read, of that record's
canonical bytes — the bytes §2.5's address hashes and the per-record bound measures — never the
layout of the page that carried them.

### The eight attack classes the corpus grades

1. **Watermark rollback and replay** — a source that serves an older instant, a lower ordinal, or an
   opaque cursor already walked; a persisted watermark edited under the store; a `mode=`/`kind=`
   that disagrees with the declaration. `CXER6404`, `CXER6403`, and I-5.
2. **A source that re-serves old pages, and a cursor that never advances** — the same page forever;
   a cursor echoed back unchanged; a hundred consecutive runs with no advance. The dedup index
   absorbs the records, `CXER6406` names the stall, and a healthy-looking sync that captures nothing
   is unrepresentable.
3. **Delta storms** — a million records in one run; a run whose bytes exceed the total bound; one
   record over the record bound; a thousand refused records. `CXER6407`, `CXER6415`, and §4.5's
   poison bound.
4. **Dedup-key collisions and attacker-chosen identity** — two records with one identity in a page;
   an identity that is an empty string, a non-scalar, or 4 KiB of padding; an identity crafted to
   collide with another tenant's. `CXER6408`, `CXER6412`.
5. **The crash window** — a restart after an append and before a commit; a restart mid-page; a
   restart reading a `:in-flight` watermark; two runners racing one source. §3.5, §7.3, and
   `CXER6414`.
6. **Epoch forgery and reseed abuse** — a source that flips its epoch every run (a full re-pull
   ordered by the remote system); a reseed with no reason; a reseed requested through an agent's
   face; a reseed that would clear a still-valid index. `CXER6405`, `CXER6410`, §3.7.
7. **Out-of-order arrival and clock skew** — a record stamped before the watermark arriving after
   it; a source clock ahead of ours; an empty run that would advance to `$now`; an overlap of zero
   and an overlap of a year. `CXER6409`, §3.6's arithmetic.
8. **Crossing a boundary** — a watermark read under another tenant; a delta appended to another
   feature's stream; a cursor carrying CR, LF or NUL; a delta token that would change the request's
   host; a credential value in a cursor, a watermark or an audit record. `CXER6412`, and the kit's
   `CXER6311`, `CXER6319`, `CXER6310`.

---

## §9. Error codes

Band **`CXER6400–CXER6499`**, registered in `governance.md` §9.6 with this spec — the `audit`
precedent of #1422 and the `connector` precedent of #1430, because every code below is asserted by a
conformance case that exists before the implementation. Allocated: `6400–6417`. Reserved:
`6418–6499`.

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6400` | `E_SYNC_CAPTURE_INVALID` | a `[capture]` whose `mode=`, `kind=` or `identities=` is outside its enum, whose required attributes are absent, or that carries an attribute outside §2.1's closed set (`dedup=` among them — dedup is not a setting); a deployment raising a §8 bound, or an `opts` `bounds` key naming no bound; the source-count bound |
| `CXER6401` | `E_SYNC_MODE_UNSUPPORTED` | `mode=log` against a backend this engine reads no log from — every backend but sqlite, postgres and mysql in v0.18 (§3.4); `mode=provider-delta` the engine cannot execute for this gateway kind. Refused at open, never downgraded (I-6) |
| `CXER6402` | `E_SYNC_RUNG_DISAGREES` | the gateway's `rung=` claims a stronger guarantee than `mode=` supports (§2.1) |
| `CXER6403` | `E_SYNC_WATERMARK_INVALID` | a persisted watermark that does not validate, is over the byte bound, or whose `mode=`/`kind=` disagrees with today's declaration |
| `CXER6404` | `E_SYNC_WATERMARK_REGRESSED` | an advance that would move the cursor backwards under `kind=`'s ordering, or to an opaque cursor already walked |
| `CXER6405` | `E_SYNC_EPOCH_CHANGED` | the source's epoch differs from the watermark's: the watermark is invalid and a reseed is the next step. Nothing is captured |
| `CXER6406` | `E_SYNC_CURSOR_STALLED` | the cursor advanced in none of the last N runs, N being §8's stalled-run bound |
| `CXER6407` | `E_SYNC_RUN_BOUND` | a run over the record, byte or refused-record bound; carries which bound and its count |
| `CXER6408` | `E_SYNC_IDENTITY_INVALID` | the declared `key=` yields no node, a non-scalar, an over-long value, or two equal identities within one page |
| `CXER6409` | `E_SYNC_OVERLAP_INVALID` | `overlap=` absent or zero on `kind=instant`, or over the overlap ceiling; an instant advance computed from a clock rather than from an observation |
| `CXER6410` | `E_SYNC_RESEED_REFUSED` | a reseed with no deployment grant, no `reason`, or requested through an agent's face |
| `CXER6411` | `E_SYNC_UNBOUND` | `open` with no store, no journal or no dead-letter stream bound for this source. At BOOT, never at the first run |
| `CXER6412` | `E_SYNC_TENANT` | a watermark, index, delta or status crossing a tenant partition |
| `CXER6413` | `E_SYNC_LOG_POSITION` | a log position the backend no longer holds — a pruned WAL, a rotated binlog, a change table pruned past the cursor, a postgres slot that is gone or whose WAL is lost (`lost=`, §3.4.2) — a log reset behind the cursor, or an entry missing inside a read (§3.4). A reseed is named, never assumed |
| `CXER6414` | `E_SYNC_LEASE` | a second runner advancing one source's watermark; a run past the lease duration; a run against a paused source |
| `CXER6415` | `E_SYNC_RECORD_BOUND` | one record over the byte bound; dead-lettered and counted (§4.5) |
| `CXER6416` | `E_SYNC_CADENCE` | a cadence below the per-source floor; a `[capture]` that names a cadence at all |
| `CXER6417` | `E_SYNC_DELETES_UNOBSERVABLE` | `deletes=observable` on a mode or a filtered poll in which absence is not a signal (I-8) |
| `CXER6418` | `E_SYNC_VERSION_INVALID` | on `kind=instant`, a record whose `version=` yields a node that is no RFC 3339 instant (a word, an empty value, a non-scalar): that record is refused (dead-lettered and counted like any refused record, §4.5), its identity named, and its version stays out of the greatest version the advance reads; the run goes on. A `version=` that yields no node is not refused (cx-platform-connector#86) |

Codes this module does NOT define, because another module already owns them: `CXER0271` (every
capability refusal, including the CK-10 narrowing), `CXER63xx` (every connector refusal — the walk's
bound and cycle, the header injection, the host escape, the inline credential, the budget),
`CXER45xx` (every HTTP refusal), `CXER46xx` (every journal refusal — a read-only journal at append
is `CXER4603`, a closed one `CXER4612`), `CXER11xx` (every store refusal, among them the
concurrent-append conflict `CXER1114` a commit retries — it is a store ref-conflict and not a
journal code, and `audit.md` §8 draws the same line), `CXER62xx` (the audit sink's), `CXER497x` (the
scheduler's), `CXER5077` (the `live` rung refusal a consumer's wiring raises).

---

## §10. Conformance

`conformance/platform/sync.cxd`, `[test-suite name=sync ring=2]`. Case ids `sync-NNN`; the families
below are the sections they grade, and the ATTACK families come first in the file because they were
written first.

| Family | Section | What it pins |
|---|---|---|
| attack: watermark rollback and replay | §8.1, I-5, §7.2 | an older instant, a lower ordinal, a walked opaque cursor, a `kind=` disagreement |
| attack: a stalled cursor and re-served pages | §8.2, §7.2 | the same page forever, an echoed cursor, the stalled-run bound |
| attack: delta storms | §8.3, §4.3, §4.5 | the record, byte, record-size and poison bounds |
| attack: dedup-key collisions | §8.4, §2.5 | two identities in a page, an empty one, a non-scalar, an over-long one |
| attack: the crash window | §8.5, §3.5, I-2 | append-then-commit, mid-page resume, `:in-flight`, the lease |
| attack: epoch forgery and reseed abuse | §8.6, §3.7, §5.4 | a flipped epoch, a reasonless reseed, an agent-requested one, an index cleared wrongly |
| attack: out-of-order arrival | §8.7, §3.6 | a late record, an empty run, a zero overlap, an over-ceiling overlap |
| attack: crossing a boundary | §8.8, §4.2 | another tenant's watermark, a CR in a cursor, a credential in a persisted field |
| the capture declaration | §2.1, §2.2, §2.3 | every required attribute, every closed enum, the rung agreement, `capture-of`'s override |
| the watermark and the index | §2.4, §2.5, §6.1 | `watermark-init`'s baseline, `dedup-key`, `horizon-prune`'s two bounds |
| polling-diff | §3.2 | the three shapes and the five diff outcomes |
| provider-delta | §3.3 | the token carried, compared, resumed and never interpreted; the three illustrative declarations |
| log-based | §3.4 | the position, the open refusal, the pruned-position refusal |
| the advance arithmetic | §3.1, §3.6, §7.2 | each `kind=`'s ordering, the overlap subtraction, the empty run, `seq=` |
| exactly-once-effective | §7.3 | suppression inside the horizon, the zero-change append beyond it |
| the run record and the audit record | §4.4, §6.1 | both cursors, the counts, the stripped content, the three `decision=` paths |
| the agent and operator faces | §5.1, §5.2, §6.2 | `status-of`'s lag, pause and resume, the refusals of §5.3 |
| the platform-group capability lane | §11 | each platform-group verb answering `CXER0271` under the empty grant, and the Ring 1 half answering under the same one |
| the example | §13 | the `acme` connector gaining a sync: declaration, first run, second run, a restart, a 429 mid-walk |

**The module is implemented.** SYNC waves 1, 2a and 2b landed `stdlib/sync.cx` whole, and every case
in `conformance/platform/sync.cxd` runs `enforced` (RULED: SYNCT-1).

**The corpus is mostly hermetic, with a named granted lane.** Thirteen of the twenty verbs are Ring 1
and pure (§6.1), and EVERY decision this module makes lives in that half — the diff, the advance, the
dedup, the prune, the reseed plan, the status, the record shapes. 135 of the 145 cases carry no
`grant=`, no port, no store URL and no `--manual-clock`; `$now` is always an argument (§7.1). The
remaining ten (`sync-l55-004`, `008`–`014`, `sync-133`) carry `grant='read write env random
subprocess clock net'` and are the granted round trips against the `orders-db` package's real sqlite
source over one `file://` journal, run for real — not `gate=pending` — through the front door's
`make test-connector-real-lanes`, `vcx/tests/sync_live_test.v` naming the same round trip across
PROCESSES with a restart (RULED: SYNC-9, SYNCT-1). Every DECISION those ten cases exercise is already
graded hermetically above; what they add is the wiring — the host, the kit and a real store and
journal — that the hermetic half cannot reach.

---

## §11. Capabilities

| Capability | Verbs | Note |
|---|---|---|
| `net` | `open`, `run`, `reseed` | the connector handle's; checked at the effect point and before pack availability. The narrowing of CK-10 applies around the FEATURE's ingest, so a sync reaches exactly the hosts its own feature's gateways are bound to and no others (I-12) |
| `write` | `run`, `pause`, `resume`, `reseed` | the journal append, the store commit, the dead-letter write and the audit record; never the caller's data |
| `read` | every platform-group verb | the deployment binding, the watermark and the index |
| `clock` | `run`, `status`, `pause`, `resume`, `reseed` | `$now` for the diff's `observed-at`, the overlap arithmetic, the lease and the lag. The Ring 1 half takes `$now` as an argument and charges nothing |
| — | every Ring 1 verb | no capability, on any profile |

The reseed grant of §5.4 is a **deployment** grant reached through `authz`, not a capability this
module defines: a module that defined its own authority would be deciding it, which is the inversion
`security.md` forbids.

---

## §12. Integration map — every module this contract touches, and what it owes each

| Module / spec | What this module uses | What it must NOT do |
|---|---|---|
| [`connector`](connector.md) | `open`, `run`, `walk`, and the `[gateway]`/`[paginate]` declaration its `[capture]` is a child of; `classify`'s err for a failed read | build a second walk, a second retry loop or a second credential story; re-parse a `[response]` the kit parsed |
| [`store`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) | `put-doc`/`get-doc` for the watermark and the index; §11's content address for every dedup key | invent a second address; hold a document the journal owns |
| [`journal`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) | `append` for every delta, on the feature's adapter stream under the gateway's declared rung; the stream partition of §2.1.1 | fold, snapshot, verify, prune or rewrite anything; invent a second durability story |
| [`sched`](../stdlib/sched.md) | nothing directly — the deployment schedules `run` with `every` or `cron` | own a cadence (§2.6) |
| [`audit`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) | `record`, `emit`, `require` — §4.4 | write to `cx:audit` directly; emit per delta rather than per run |
| [`live`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/live.md) §8 | the closed rung atoms, and the ingest dedup-key rule this module implements | invent a fifth rung; weaken the refuse-to-lie rule into a downgrade |
| [`db_access`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/core/db_access.md), [`sql`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/platform/store/sql.md) | a backend's change-log position, where one is exposed (§3.4) | implement a log protocol; read a backend's log format |
| [`fabric`](fabric.md) | the dead-letter stream a refused record lands on (§4.5) | build a second dead-letter queue |
| [`code.md`](../core/code.md) §10.2 | `[?retry]`, `[?rate-limit]`, `[?timeout]` — declared around the kit's call, never here | implement any of them |
| [`feature.cxs`](../xap/xap_schemas/feature.cxs) | `[gateway]`, `[verb]`, and the `[capture]` child §1.3 lands | add an attribute without a decision |
| [distribution spec](../xap/xap_feature_distribution_market.md) | §6.3.1 deployment data — the cadence, the bindings, the budgets | seal, sign, pin or install anything itself |
| [`imap`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) §2.4 | nothing — but its `[sync-state]` is the worked precedent this contract generalizes, and its `CXER5813` is what `CXER6405` is | speak any provider's protocol |

### §12.1. `authz` and the PEP

A verb whose emission causes a run reaches the PEP like any verb: ρ resolves it, the runtime admits
the emit, and only then does the feature's `ingest` run. This module is never the decision point for
whether a verb may be emitted; the one authority question it answers is the mechanical one of §5.4's
reseed grant, and it answers it by ASKING `authz` rather than by deciding.

### §12.2. `x/tools` and the agent face

§5.1. What projects is the feature's grammar and the `status` read; a watermark, an index and a
cursor project nothing, because there is no agent question they answer that `[sync-status]` does not.

### §12.3. Why there is NO dependency on `flow` (RULED: CK-6, I-10)

A sync runs on the deployment's or the runner's cadence with no run in existence, appends to a
stream, and is read by the feature's `readout` like any feature's data. **Flow depends on features;
a feature's ingest never depends on flow.** A read-only synced source feeding a dashboard must not
require a workflow engine it never calls.

**What a flow-driven consumer does instead.** Nothing different, and that is the point: a consumer
that wants "sync, then reconcile, then notify" writes a flow whose steps name the feature's own
verbs, and each of those verbs stands alone without it. The ordering, the approval, the retry ladder
and the compensation are the flow's; the capture is this module's; and a consumer without flow
orders them from `sched` or from a script. The backfill pattern — reseed, then a sequence of bounded
runs until the source is current — is the clearest case, and it is `reseed` plus `run` in an `until`
whose bound is `attempts=` (WF-18), with nothing here that needs a runner to exist.

---

## §13. The example — the `acme` connector gaining a sync

`connector.md` §13's example connector, end to end, made incremental. It is a demonstration of the
contract, not a connector CX operates: the system it speaks to is the same in-tree mock.

### §13.1. The declaration — one element added

```cx
[source
 [gateway name=acme-api kind=http priority=1 auth=client-credentials rung=snapshot-diff
   [paginate style=cursor max-pages=50 path='/next_cursor' param=cursor]
   [capture mode=polling-diff kind=instant key='/id' version='/updated_at'
            since-param=updated-since overlap=5m deletes=unobservable
            doc='the vendor stamps updated_at at commit and documents up to four minutes of visibility lag']]
 [gateway name=acme-events kind=http priority=2 auth=bearer rung=snapshot-diff
   [paginate style=link max-pages=50]]]
```

The verb it rides on is `connector.md` §13.2's `list-contacts`, unchanged: its `[intent]` already
carries `[updated-since]`, which is what `since-param=updated-since` names. **That is the whole
declaration**: one element, nine attributes, no new verb and no code.

### §13.2. The feature's `ingest` — two lines

```cx
[?lib 'cx-platform/sync' as=sync]

[?def ingest scope=public impure [effects [read] [write] [net] [clock]] [returns element]
     ($host::element)
  [$sync:run [$sync:open $host 'acme/acme-api' {verb: 'list-contacts'}]]]
```

`open` is idempotent per `(deployment, source, tenant)`, so `ingest` opens on every cadence tick and
pays for it once — the `apply` posture of `connector.md` §13.2. The deployment schedules it:

```cx
[$sched:every 5m [?def [] [$acme:ingest $host]]]
```

That is the deliverable of this contract stated as code: **a sync is one declared element and one
delegating def.** The resume, the diff, the dedup, the crash window, the ordering, the bounds, the
dead letter and the record are the engine's.

### §13.3. Three runs, told as values (illustrative)

| Run | What the source served | What the engine did |
|---|---|---|
| 1 (baseline) | `watermark-init` gives no cursor, so the intent carries no `updated-since`; three pages, 412 contacts | 412 `op=:create` deltas appended; the index holds 412 keys; the cursor advances to `max(updated_at) − 5m` |
| 2 | the intent carries `updated-since='2026-09-13T09:59:11Z'`; one page, 18 contacts, of which 7 are re-served by the overlap | 7 suppressed by address, 4 `op=:change` (a differing address), 7 `op=:create`; the cursor advances; `seq=2` |
| 3 (after a crash between the append and the commit of run 2) | the same page as run 2 | every record of run 2 re-read; the 11 emitted in run 2 were appended but the index was not committed, so they re-append as `op=:change` with `address` equal to `prior` — the fold is identical (§7.3) — and the cursor then advances as run 2's would have |

### §13.4. What the corpus grades against it

| Mechanism | Hermetic case (Ring 1, `enforced` once the module lands) | Live case (`gate=pending`, `sync_live_test.v`) |
|---|---|---|
| The baseline | `watermark-init` over the §13.1 capture: `seq=0`, no cursor, empty horizon | the first run against the mock |
| The filtered poll | `plan-poll` places the cursor in `updated-since` and changes nothing else | the intent as the mock receives it |
| The diff | `diff-page` over a recorded page and an index: creates, changes, suppressions | the same page over the socket |
| The overlap | `advance` with `overlap=5m` over an observed maximum | the mock's re-served window |
| The crash window | run 2's deltas replayed against a stale index: appended, `address == prior` | a killed process between append and commit |
| A 429 mid-walk | the kit's `classify` err reaching `advance` as a non-completing stop; the cursor does not move | the mock's 429 with `Retry-After: 2` |
| The audit record | `audit-record` over a `[run]`: both cursors, the counts, no content | the record on the sink |

---

## §14. Decisions, collected

### §14.1. Decisions already ruled, and where each is normative here

| Decision | Where it is normative in this document |
|---|---|
| **1434-a** the module is `sync`, in the platform group, with its four dimensions fixed before the spec | the placement paragraph, §9's band, §10's corpus, the registry row |
| **1085-e** decision 2 — CX owns the protocols and the foundation, not the system connectors | I-9, §1.1, §3.3, §15 |
| **CK-1** a connector IS a feature package | §1, §1.4 — a sync is that feature's ingest and never a second kind of thing |
| **CK-2** the shape is in the feature, the binding is in the deployment | §2.1, §2.6, §4.6 |
| **CK-5** the engine is one module a feature delegates to; the resilience directives are not its code | §1.4, §6.4, §12 |
| **CK-6** a connector feature does not depend on `flow` | I-10, §12.3 |
| **CK-9** `[paginate]`'s four styles and one stop rule | §3.1's stop division, §3.2 |
| **CK-10** per-feature network reach by the deny narrowing | I-12, §11 |
| **1422-a** the audit record's fixed core plus one module-owned detail | §4.4 |
| **SYNC-7 reversed** (owner, cx-platform-connector#27; RULED: STREAM-1) — log-based capture is in v0.18 | §3.4, §3.4.1, §3.4.2, I-6, §9's `CXER6401` and `CXER6413` rows; sqlite's change table first, then postgres's logical decoding (a slot, pgoutput, the LSN), then mysql's binary log (§3.4.3: the replication protocol, the ROW events decoded in CX, file sequence × 2^32 + offset) |

### §14.2. The questions this document had to answer, the answer taken, and the trigger

| # | Question | Answer taken here | Trigger to revisit |
|---|---|---|---|
| 1 | Is a delta a state or a patch? | a STATE (I-3). A patch is order-dependent and replay-sensitive, and the whole of §7.3 rests on a repeated delta being harmless | a consumer whose records are too large to carry whole and whose source emits real patches — which would need a patch identity and its own ordering guarantee, not a flag on this one |
| 2 | Append then commit, or commit then append? | APPEND then COMMIT (I-2): duplicate rather than lose, and absorb the duplicate by content address | nothing. A trigger here would be a request to lose data quietly |
| 3 | Is the dedup horizon unbounded? | no (§8), and §7.3 states exactly what the bound costs: beyond it a duplicate is a zero-change append, never a wrong fold | a store that makes an unbounded set cheap, which changes the ceiling and not the contract |
| 4 | Does a reseed clear the dedup index? | it depends on whether identities survive the epoch, and the DECLARATION says which (§3.7); `reseed-plan` decides it purely and the choice is audited | a provider whose epoch semantics are neither |
| 5 | Does the watermark advance past a dead-lettered record? | yes, audited, bounded (§4.5) — the alternative is a source wedged forever on one malformed record | a consumer for whom no record may ever be skipped, who sets the poison bound to zero, which the existing bound already expresses |
| 6 | Is `sync` a section of `connector.md`? | no (1434-a): the kit owns one call and one walk and has no store dependency; a sync is a stateful loop around it | a decision that the kit should own durable state |
| 7 | Where does the cadence live? | `sched` and the deployment (§2.6); this module owns only a floor | a source whose vendor documents a cadence as part of its protocol rather than its operations |

### §14.3. What this document does NOT change, and flags instead

- **`feature.cxs` now has a `[capture]` element.** §2.1 is the normative shape and §1.3 names the
  landing. `[capture]` is one core element on `[gateway]` and on `[verb]`, the same for every kind;
  §2.1 of this document is its attribute set, and `[elem capture [card "0..1"]]` on `[gateway]` and
  on `[verb]`, with the type block for its attributes, landed with SYNC wave 1 — graded by case
  sync-l55-003, and live in this repository's own `reference/connectors/orders-db/orders-db.feature.cxd`
  (RULED: SYNC-1, SYNC-3, SYNCT-1).
- **`audit.md` §11's closed module registry has no `sync` row — and no `connector` row either.**
  §4.4 fixes the record and the `[capture-run]` detail completely, so both rows are transcription;
  writing them is a spec edit outside this decision, and until they exist `audit:emit` refuses
  `CXER6201` on either `module=`, which is fail-closed and not a silent write.
- **`connector.md` §6.5 ("Verbs deliberately absent") and §15 row 30 both already name this
  document.** The "filed as its own issue and sequenced after this one" wording this bullet used to
  point at is gone: §6.5's "No `sync`, `watermark` or `since`" entry now reads "Incremental sync is
  #728 component 3, specified in `sync.md` (#1434, RULED: 1434-a) … its code follows this kit's
  (1085-e addendum, letter 2(a); RULED: 1434-c)", and §15 row 30 ("Incremental sync by watermark")
  reads `S → S` with this spec named, exactly as predicted — both landed under RULED: 1434-c, not a
  pending edit (RULED: SYNCT-1).
- **`connector.md` §9's `CXER6310`, `CXER6319`, `CXER6311` and `CXER6304` rows are already widened.**
  Each now carries this document's re-raise beside the kit's own, under RULED: 1434-c: `CXER6304`
  "re-raised unchanged by `sync` where a persisted cursor would be written or read back (`sync.md`
  §3.3)"; `CXER6310` "in any persisted artifact or audit detail the kit or `sync` would write
  (`sync.md` §4.2)"; `CXER6311` "a persisted cursor carrying CR, LF or NUL, refused purely by
  `sync`'s `advance` before it is written (`sync.md` §3.3)"; `CXER6319` "a persisted watermark whose
  `host=` is not the binding's at the run that reads it, refused purely by `sync`'s `advance`
  (`sync.md` §3.3)". Not a documentation gap; the operator already gets one code for one fact
  (RULED: SYNCT-1).
- **`live.md` §8's "No time-keyed cursors at v1 (#712)"** is about the FABRIC adapter's egress and
  ingest tokens, not about a polled source's modification stamp. This document's `kind=instant` is a
  time-keyed cursor by that sentence's words, and §3.6 is why it is safe here — an overlap window
  and a content-address dedup that the adapter contract's cursor mapping does not have. Whether that
  sentence should be narrowed to say so is a decision this document does not have.

---

## §15. Completeness checklist — #728 §3's scope, row by row

#728 §3 states the scope, the builds-on and the exit shape in eleven clauses. Each is checked
against this document, and a clause with no section and no case family is a defect here.

| # | #728 §3's clause | Answered in | Graded by |
|---|---|---|---|
| 1 | a cursor/watermark contract, **per source** | §2.1, §2.4 — the watermark is keyed by `(source, tenant)` and a source is `<feature>/<gateway>/<verb>` | the capture-declaration and watermark families |
| 2 | **resumable** | §2.4 (the watermark is the whole state), §3.5, §4.7 | the crash-window family |
| 3 | **exactly-once-effective via content-address dedup** | I-3, I-4, §2.5, §7.3 — stated as a guarantee AND as what it does not claim | the dedup and exactly-once families |
| 4 | **polling-diff capture as the portable baseline** | §3.2's three shapes and five diff outcomes; §13 is the worked run | the polling-diff family |
| 5 | **log-based capture as a per-engine capability** | §3.4, with `CXER6401` at open and `CXER6413` on a lost position — never a silent downgrade (I-6) | the log-based family |
| 6 | the **vocabulary** a connector declares so the engine knows which mode a source supports | §2.1's `[capture]`, §2.2's closed mode enum, §2.3's closed kind enum, and the `rung=` agreement | the capture-declaration family |
| 7 | provider deltas stay the **consumer's**, expressed THROUGH the contract | I-9, §3.3's three illustrative declarations, §7.5 | the provider-delta family |
| 8 | builds on **journal** — the landing zone for captured changes | §3.1 step 7, §12; one append per delta, on the feature's stream, under the gateway's rung | the run-record family |
| 9 | builds on **store** — cursor/watermark persistence | §2.4, §2.5, §3.1 step 9, §12 | the watermark and index families |
| 10 | builds on **`db_access` engines** — log-based capture where the backend exposes it | §3.4, §12 | the log-based family |
| 11 | builds on **sched** — poll cadence | §2.6, §4.6, §13.2; this module owns a floor and nothing else | `CXER6416`'s family |
| E1 | exit shape: **resume-after-crash** | §3.5's four rows, §4.7's six | attack class 5 |
| E2 | exit shape: **duplicate suppression** | §7.3, §2.5's bounded index | attack class 2, the dedup family |
| E3 | exit shape: **out-of-order arrival** | §3.6's arithmetic and its four refusals | attack class 7 |

**And the two rows this contract closes in `connector.md` §15's own inventory:** row 30
("Incremental sync by watermark", `S`) is answered here with a named module, a specified contract, a
band and a case family; row 23 ("Async bulk export") is unchanged — it is a flow over three ordinary
verbs and is not a sync, and saying so here keeps the two from being conflated by a reader who sees
"poll" in both.

**No clause of #728 §3 is unanswered**, and every clause names the section that carries it and the
family that grades it.

---

**End of `cx-platform/sync` §1–§15.**
