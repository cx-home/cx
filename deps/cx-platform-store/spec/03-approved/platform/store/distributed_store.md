# Distributed store (stream 9)

```cx
[module-meta name=distributed_store ring=2 kind=design tier=C status=current]
```

**Status:** APPROVED — graduated 2026-08-20 by owner ruling SPR-1 (G3; ledger/rulings_2026_08_20_spec_tree_reshape.md). Prior status: working draft (stream 9, issue #681). Replicated references, causal history, offline synchronization, conflict-representation-as- values; the M5 offline replica is the live consumer. Builds on stream 4 (the profile is the wire). Normative once approved; implementation at I5 after stream 4.

**Worked example (M5):** a clerk takes orders on a disconnected tablet.
Seed: `changes-since` at a signed head-set (a filtered, authorized
replica — the seed is a query). Offline: orders append to a
REPLICA-LOCAL stream with `valid-from` in the payload. Sync: objects and
entries transfer byte-identical (content addressing — solved); the
replica stream ingests as a disjoint aggregate (order-independent
composition — no sequencer touched); refs reconcile per-ref under
`expect-pos` CAS; the two refs that both moved come back as inspectable
`[conflict]` values with base/ours/theirs diffs; resolutions re-enter on
the next sync as an input table. Reading the synced order at
`{at-seq: post-sync, valid-at: Aug 1}` shows VT preceding TX by four
days — the honest picture, not an anomaly. Every entry hash verifies
against a signed chain.

## §1. Findings

1. **The immutable plane is solved; the mutable plane is untouched:**
   clone/push/pull/fetch move objects + content-addressed doc-refs
   (conflict-free by construction) and deliberately skip
   aliases/branches — the only plane where divergence is expressible.
   `pull` ≡ `fetch` today; results are bare counters; zero divergence
   fixtures exist anywhere.
2. **`status`'s spec'd ahead/behind does not exist in the
   implementation** — the one field the ruled replica profile requires
   (#719).
3. **E3 made store.md's "no parent-linked structure" claim stale in the
   narrow direction:** a per-ref lineage IS a parent-linked chain; what
   is missing is a merge NODE, not parentage. The common base is
   recoverable with no new metadata: the greatest position at which two
   lineages share an entry hash.
4. **A replica structurally cannot append to an origin stream** — three
   independent grounds (declared single-writer exclusivity; re-append
   assigns new seq/ts/prev-hash so the entry hash cannot survive; the
   #521 sequencer deferral).
5. `cx:merge` is spec'd, unimplemented, and its error-on-conflict
   posture (raise) predates the conflicts-as-values mandate (#719).
6. Replication is Phase-3+/#521-deferred everywhere it appears; the
   nearest live prior art is vc.md 3b's federation journal-sync claim —
   which this stream makes true.

## §2. The architecture (L173)

**Offline writes land in replica-local streams; sync is ingestion of
disjoint aggregates plus per-ref reconciliation.** Ingestion requires no
ordering decision — tenant state is the order-independent composition of
per-stream folds, so a new stream joins by composition; entry hashes are
byte-preserved (object transfer); chains verify unchanged; attribution
survives. Re-appending replica entries into origin streams is REFUSED on
the record (the three grounds above). Ref reconciliation runs per-ref
under `expect-pos` CAS (CXER1114, the ONE vocabulary), batch semantics
inheriting validate-then-apply all-or-nothing.

## §3. Causal history: merge-as-an-entry (L174)

The lineage stays LINEAR; **a reconciliation is an ordinary ref advance
whose payload records the join** — both parent tips and the base, as
locator triples (`stream`,`seq`,`hash` — the #717 rule). This satisfies
the no-commit-object sentence literally while making the join fully
recorded, hashed, and inspectable. store.md §6.3's sentence is amended
to the narrower truth (parentage exists via E3; the merge NODE is what
the model declines to keep). The commit-graph/DAG alternative is
REFUSED with trade-offs on the record (it reopens compaction, retention,
verify density, and the identity story for a structure the merge-entry
makes unnecessary). The **common base rule is normative**: greatest
position at which both lineages record the same entry hash.
`:causal` does NOT become a consistency token (the closed-set ruling
stands — this stream builds causal history, not a causal-consistency
claim).

## §4. The conflict value (L175 — the ONE shape, unified with stream 10)

```
[conflict subject="order:o-5521" kind=:diverged-advance
  [base   position=14 hash="sha2-256:…"]
  [ours   position=17 hash="…" [diff [change …]…]]
  [theirs position=16 hash="…" [diff [change …]…]]
  [cas code=CXER1114 expect-pos=14 actual-pos=16]]
```

Assembled entirely from live precedents: the `[conflict]` element + the
**enforcing/reporting agreement law** (sync raises iff sync-report says
`ok=false`); `ours`/`theirs` carrying navigable, patchable
`[diff [change …]]` payloads against the base (`patch(base, ours-diff)
≡ ours` — the shipped law); the CAS coordinates carried AS DATA (never
a second dialect); finding-not-fault. **This is THE conflict shape** —
stream 10's saga case adopts the same slots (`subject`/`kind`/`base`/
`ours`/`theirs` + a `policy` or `cas` child); the cross-stream-
coordination spec's sketch is amended to it (one shape, two consumers,
co-owned as both S4 specs intended). **Conflicts are Ring-0 values**
(parse, canonicalize, hash, navigate, patch in a `data`-profile build);
**sync is a platform-group effect** — that split is what makes
conflicts-are-data true in the strong sense. Resolutions re-enter as an
input table on a later sync — pure, replayable, deterministic
(identical input + identical resolutions ⇒ identical end state).

## §5. Sync surface (L176) and retention (L177)

- **v1 is bidirectional replica↔origin** (M5 needs both directions;
  both engines ship). N replicas are structurally admitted on the entry
  plane (disjoint streams compose); ref reconciliation is spec'd
  pairwise, with N-way named additive behind demand. Replica↔replica
  peering is named additive (no consumer). The `pull`≡`fetch` debt is
  discharged: **fetch = objects + doc-refs only; pull = fetch + ref
  reconciliation.** Sync results are head-set-bearing reports, never
  bare counters.
- **Retention (L177):** a replica MAY register at the origin (buying
  the retention hold under the extended cover rule, at the cost of
  origin-side per-replica state) or stay client-anchored (cheap; a
  cursor below the origin's compacted boundary gets the loud
  `:gapless`-class refusal and re-seeds — never silently). Both are
  spec'd; the deployment chooses. **`status` implements the spec'd
  ahead/behind as a per-stream HEAD-SET** (a staleness scalar is ruled
  insufficient). The replica id does NOT enter the hashed `stream`
  field as topology — stream keys name aggregates; replica provenance
  rides the envelope's actor/authority and Lane-2 claims, so re-homing
  a replica never changes entry identity.

### §5.1 The replica consumer (M5 as a command; cx-private#784 S1, RULED: ORDER-1) — DRAFT, lands with its code

The pieces exist (`fetch`, `ingest-stream`, `register-replica`, the change
feed); the consumer is the one verb that composes them, so an M5 replica is
a program line, not a hand-written loop.

```
[?def replicate scope=public impure [effects [read] [write]] [returns element] ($replica::element $origin::element $opts::map {}) ...]
```

- `$replica` is a writable journal handle (the replica side); `$origin` a
  journal handle or a `cx-store+xsp` remote on the SAME tenant (`CXER4610`
  otherwise). `opts`: `streams:` (a sequence of stream keys; default every
  named stream the origin's stream index holds, less the reserved `cx:*`
  streams, which are never ingest targets — `CXER5052`), `register:` (a replica id: register once at the
  origin, L177's retention hold, and acknowledge the head-set after each
  round), `follow:` (`true`: after the first round, ride the origin's change
  feed at `:complete-ordered` and run one round per delivery until the
  replica handle closes or the call is cancelled; default `false`, one
  round).
- **One round** = `ingest-stream` per listed stream, in the origin's
  stream-index order (payload docs ride along, journal §3.3) →
  `apply-erasures` (the origin's erasure records act on the replica: its own
  shred walk) → (when registered) the acknowledgement. Slice 1 ships the
  round on a local origin handle with `streams:`; `register:`, `follow:`,
  `seed:` and the `cx-store+xsp` origin follow as slices 2–3. Entries re-land byte-identical (journal §3.3); a stream
  already at the origin's head ingests nothing (`ingested=0`, idempotent).
- **Per-stream outcome, never mixed silently** (§5's partial-success rule):
  a divergent stream (`CXER5050`), a refused source chain (`CXER5051`) or a
  cursor below the origin's compacted boundary (the `:gapless`-class retention
  refusal, L177) stops THAT stream for the round and is reported on it; the
  other streams proceed. Nothing re-seeds silently: a re-seed is the caller's
  next `replicate` with `seed: true` for the named stream.
- **Returns** `[replicate-report rounds= streams= ingested= already-present=
  refused= [head-set …] [stream key= ingested= already-present= head= hash=
  refused=?]…]` — `ingested + already-present` per stream equals that
  stream's `ingest-report entries=`; the head-set is the replica's per-stream
  heads after the round (§5: never a bare counter).
- **Shred reach:** a payload shredded at the origin lands its entry with the
  payload absent (`payloads-absent=` on the stream row, as `ingest-stream`
  reports it), and the round's `apply-erasures` runs the replica's own shred
  walk for the origin's `cx:erasure` records (its report is the round's
  `[erasure-sync …]` child).
- **Bar (F1, the design document's row):** bytes on the wire and wall time
  per delta of N entries against `git fetch` of an equal history on the same
  box (Git as the reference; Automerge sync second), measured on the merged
  head (PERF-EVID).
- Corpus (with the code): a fresh replica seeded in one round; a grown
  origin lands only the tail; a re-run lands nothing; a divergent stream
  refuses alone while a sibling lands; a retention-wall refusal names the
  stream; a shredded payload counts `payloads-absent`; `follow:` lands an
  origin append within one feed delivery; registered → the origin's
  retention holds at the acknowledged head-set.

### §5.2 The replication group (cx-private#784 S2; design §4.2–§4.3, HA-1, D2 (a), CONS-1 (a))

§5 is the asynchronous half: replica-local streams, ingestion of disjoint
aggregates, a declared single writer per stream. This section is the
synchronous half the design adds for one aggregate's writes: a **group** of
3 voters on 3 distinct **nodes** replicates every append of the aggregates
its **slot** holds, and an append is acknowledged only once a quorum holds
it durably. Terms are the design's (§3 there): node, aggregate, slot, group,
leaseholder, head-set.

**Membership and log.**
- A group is Raft-shaped: terms, votes, the log up-to-date rule at a vote,
  and joint consensus for every membership change (a voter added, removed
  or replaced passes through the joint configuration; never two disjoint
  majorities). An operator changes the voters with `group-change` (the wire,
  below); one change runs at a time.
- Each node keeps **one write-ahead log shared by all its slot replicas**
  (`group.log` under the node's group directory). A group's log entries are
  the appends of its aggregates, as the leaseholder took them (the event and
  its attribution), plus the group's own no-op and configuration entries.
  One device flush covers every group's entries in a batch, at the node's
  log durability: `full` by default (store.md §10.1); `barrier` when the
  daemon's groups name `log-durability=barrier` (macOS F_BARRIERFSYNC:
  ordered and crash-consistent, the last acknowledged appends may be lost
  if every voter loses power at once; fsync elsewhere). Every group of one
  daemon names the same level, and any other level is refused: the group
  log is the write-ahead log of the voters' store writes, never unflushed
  (decision 95 (a): the setting the comparison rows use to match the
  references' synced writes; `store_group_log_durability_test.v`). The
  records are length- and CRC-framed, and a torn tail is dropped at open.
- Every voter applies the committed entries in log order to its own tenant
  store root, through the single-node append, so each produces the same
  journal entries (§2, journal §2.1). The store writes of one applied entry
  and the group's applied index land in one store batch at `durability:
  none`: the group log is their write-ahead log, and a restarted voter
  re-applies from its applied index.
- A follower's log is the leaseholder's prefix: an entry at an index the
  follower holds with a different term is cut, with every entry after it,
  before the leaseholder's entry is written (the Raft log-matching rule).
- **The resident log** (cx-private#784 M2). The group log on media keeps
  every entry (Backup and restore, below), but a node keeps only its log's
  tail in memory: the newest 4,096 entries and at most 8 MiB of their data,
  never an entry its tenant store has not applied. It lets the prefix go
  from memory once the log holds twice either, so a daemon's memory does
  not grow with the history its groups hold. A peer whose next entry is in
  the released prefix (a voter cut off, or back after a stop, past the
  tail) is sent those entries read back from the leaseholder's log, in
  appends of up to 1,024 entries or 4 MiB; a backup reads them back the
  same way. A read back starts at the nearest checkpoint (the log's record
  of every 1,024th entry; the node keeps one offset per checkpoint) and
  takes, at each index, the record with the term the committed entry
  has (the node keeps the released prefix's terms as runs), so an index the
  log holds more than once — cut, then written again by a later
  leaseholder — answers its committed entry. A node opened on its log
  replays it whole and keeps the tail; the log is not rewritten while it
  holds a released prefix. A group whose state machine sends images
  (cx-platform-store#18) compacts instead and releases nothing — and a
  daemon's journal groups send images (Compaction, below), so the released
  prefix is what a log holds only between a daemon's start and its first
  compaction.
- **Compaction** (cx-private#784, decision 179 (a)). A daemon's journal
  group compacts its log from images, keeping a bounded tail, so a voter's
  log on media does not grow with the group's history (a 10 M-entry group
  held its whole log beside its journal on every voter: 22 GB a voter).
  - **The image** of a journal group at index *i* is the head of every
    stream of the group's journal once the voter has applied *i*:
    `[group-image group= tenant= index= [head stream= seq= hash=]…]`. The
    journal is its own history — every entry the log carried through *i*
    is in it, content addressed, `seq` by `seq` — so the image names the
    heads and carries no entry.
  - **The compaction point.** The apply's store batches are at
    `durability: none` (the group log is their write-ahead log), so an
    entry is the store's own only once the store is synced past it. Once
    the log holds twice the tail past its first entry, the voter syncs its
    tenant store (one device flush, at the applied index *a*) and compacts
    its log through *a* less the tail: the newest 4,096 entries and at
    least 8 MiB of their data stay in the log (the resident log's numbers),
    so a peer a little behind is sent entries, not an image. A leaseholder
    compacts no further than the match of a voter or learner behind it
    while its log still holds every entry since that match and its
    resident entries' data is at most `keep-bytes` (64 MiB by default,
    about 100 k journal entries; `[xsp [group keep-bytes=<n>]]`, the
    smallest a node's groups name): that peer is sent the entries, not an
    image (cx-private#2060: at 10 M a voter a few thousand entries past the
    tail never finished installing the next image, and the group ran on two
    voters for hours). A peer farther behind is sent an image. The log is
    rewritten once it is mostly dead (past 4 MiB and twice its live bytes:
    the host's rewrite), so the log on media holds the tail, the snapshot
    record and at most one rewrite's slack.
  - **Catching up from an image.** A voter whose next entry is before the
    leaseholder's log's first entry is sent the image. It installs it by
    taking, for each stream the image names, the entries past its own head
    up to the image's head from the leaseholder's journal (the store wire's
    journal read; entries re-land byte-identical, journal §3.3), checking
    each entry's hash against the chain and the stream's final `seq` and
    hash against the image's head; a stream it holds past the image's head,
    or with a different hash at a `seq` the image covers, refuses
    `CXER5061`, naming the stream. It then records the image's index as
    applied and goes on with the log after it. From group version 6 it
    takes instead the leaseholder's state as it stands: its applied index
    *L* (at or past the image's), the head of every stream at *L*, the
    request ids its window holds at *L*, and its timestamp index at *L*
    (`group-image-now`, read with no apply between them). It takes each
    stream to those heads, records the window, the timestamp index and *L*
    as applied in one store batch, applies no entry at or below *L* again,
    and goes on with the log after *L*. So a voter that caught up from an
    image answers a retry, and a read at a timestamp, as every other voter
    does (cx-private#2073).
  - A daemon restarted on a compacted log opens at the snapshot record and
    replays the tail; its tenant store is at or past the snapshot's index
    (it compacted only past a flush).

**Writing.**
- Only the leaseholder takes an append, and it proposes the append as it
  took it. Every voter applies it through the single-node append, which
  checks the aggregate's `expect-pos` and declared writer (journal §3.2,
  §2.1.1) and assigns the next `seq`. The checks are deterministic, so every
  voter reaches the same result, and a refused append is refused on all of
  them.
- **An append is acknowledged once 2 of the 3 voters have made it durable**
  (the group log, flushed at its log durability) and the leaseholder has applied it. The
  receipt the caller gets is the single-node receipt, unchanged: the same
  `[entry]`, the same `seq` and hash.
- The leaseholder sends an entry to the other voters while it writes its
  own copy (Raft's parallel leader write), so an append costs one flush
  depth, not two. Its own copy counts toward the 2 of 3 only once it is on
  media; a send that changes the term or vote, cuts the log or carries a
  snapshot waits for the flush.
- A voter applies the committed entries it already holds on media before it
  writes its next batch, so an entry that committed while the last batch was
  flushing is answered before the next flush, not after it (a rebalance's
  configuration and placement entries queue behind the appends they
  interleave with). An entry the batch itself brings, one at or past a cut
  the batch makes, and every entry of a batch that installs an image wait
  for the flush (cx-platform-store#18; `store_group_apply_early_test.v`).
- Every voter applies committed entries to its own tenant store root in log
  order. The per-stream chain is byte-identical on every voter: the same
  entry hash, the same `seq`, the same payload address.
- An append carries the client's request id (`rid=`, 128 random bits). A
  client that lost an answer (its daemon died, the connection broke)
  retries the same request, and the group applies it once: each voter
  records the id with the entry it appended, in the same store batch, and
  a later entry with the same id appends nothing and answers the first
  entry's receipt. Every voter decides this the same way, in log order, so
  a retry never doubles an append, and a history with retries stays
  linearizable.
- The request ids a voter holds are a window over the log
  (cx-platform-store#28): the entry at index i names its id by slot
  `i mod 131072`, and the entry that takes the slot next, retry or not,
  drops the id it named, in the same store batch. So a voter holds at most
  131,072 ids however long the group lives, and every voter drops the same
  ids. A client retries a request for at most its deadline (15 s), which
  the window covers at up to about 8,700 appends a second; a retry of an id
  older than the window appends again.
- **A group stream bounded by its tail** (cx-home/cx-platform-fabric#5; xap/fabric.md §10.1's obligation; DRAFT, lands with its code). A stream created to keep only its newest entry (journal.md §3.2, `keep: "newest"` on the append that creates it; §4.5's one exception) keeps it on every voter: the voter's single-node append of each later entry drops the entry before it, its pointer and its entry doc (which holds that entry's payload, journal.md §3.2), in the same store batch as the entry and the applied index. The checks are deterministic and run in log order, so every voter holds the same one entry, and a voter restarted from its applied index re-applies the same drops. A request id applied before answers the first entry's receipt as for any stream while that entry is kept; once a later entry has dropped it, the retry appends nothing and answers `CXER1114` with the stream's head (the first append did commit; the caller reads the head to learn what holds now, as after any conflict). A stream's reads at any voter answer the kept entry (`since 1` included), so a reader that last saw an older head reads the newest record only.
- The group's own bookkeeping on a voter (its applied index and the
  request ids, aliases under `cx-group/`) is that voter's, not the
  store's history: it is not on the store's lineage, so the change feed
  and a `[store-advert]`'s head set never carry it.
- **A delete reaches every voter** (cx-platform-store#179). Every voter
  holds each payload in its own store, so `delete-doc` (the wire's
  `[delete hash=]`) on a mount a data group serves is not run on the
  serving node's store alone: the leaseholder proposes one
  `[payload-delete hash=]` entry into the log of each data group that mount
  serves, and every voter applies it in log order as store-delete-doc on its
  own store (a document's tombstone, or a laned payload's erasure) with the
  group's applied index. A voter that was down applies it when it catches up
  from the log, and a voter that becomes the serving node answers the
  payload erased. The bytes leave each voter's store as they leave a single
  store's (store.md: at the compaction that drops them). The group log's
  own copy goes too: the voter that applies the delete cuts its group log
  through the entry before it (the append that carried the event among
  them; the delete's entry, the address alone, stays) and rewrites the log
  file at once, whatever its size. A voter behind that cut, or behind any
  compaction, catches up from an image: every voter keeps the group's
  deleted addresses (`cx-group/deleted/<group>`, one per delete), the image
  and `group-image-now` carry them, and the install deletes each one the
  voter has not recorded. The answer is the leaseholder's own apply
  (`deleted=true` when its store held the payload), given once its log
  rewrite is on media; a payload its store does not hold answers
  `deleted=false` and proposes nothing, so a retried delete does not grow
  the log. A daemon that is not the leaseholder of every such group refuses
  with `not-leaseholder` and proposes nothing. A backup (Backup and
  point-in-time restore, below) taken before the delete still holds the
  payload until that backup is expired.
- An append sent to a voter that is not the leaseholder refuses with
  `not-leaseholder` and the leaseholder it knows of, if any (the client
  retries there; nothing is forwarded silently). The refusal names it by the
  URL the voters know it by and by its DID; a client that already holds a
  session to that DID, dialed at any URL, retries on that session, and dials
  the URL only when none has proved the DID.

**The lease.**
- The leaseholder holds a lease measured on monotonic clocks from the send
  time of the heartbeat a quorum acknowledged (the check-quorum lease), or,
  for a leaseholder transfer's target, of the vote requests a quorum granted
  (Leaseholder transfer, below). It
  needs a bounded clock rate, never synchronized wall clocks. With every
  clock's rate within 1 ± ρ of real time, the leaseholder trusts a round for
  `lease × (1 − ρ) / (1 + ρ)` on its own clock.
- A voter neither grants a vote nor starts an election until a whole lease
  has passed on its own clock since it last heard from a leaseholder, or
  since it started. So no voter can be elected while a lease may still hold.
- An election starts with a pre-vote, which changes no voter's term: a voter
  raises its term only once a majority would elect it. A voter cut off from
  the group, or removed from it, never forces the others into a new term
  when it comes back.
- Settings, stated per cluster: lease 500 ms, heartbeats every 100 ms,
  elections after a randomized 300–450 ms of silence (and never within the
  lease above), ρ = 1 %. Heartbeats are coalesced per node pair.
- A leaseholder whose lease lapses stops taking appends and serving
  linearizable reads before any other voter can be elected. An entry it
  proposed before is acknowledged once a quorum holds it.
- A leaseholder that no majority has answered for a lease and an election
  timeout steps down.

**Leaseholder transfer** (cx-platform-store#18 window 6). An operator moves a
group's lease to a caught-up voter with no failed request (a rolling upgrade
moves every lease off a node before it stops):
- The leaseholder stops taking appends: one sent meanwhile is refused
  `not-leaseholder` naming the target, and the client retries there (its
  request id makes the retry safe). An append it took before and has not
  answered is answered by its entry's apply, as any append is, and the
  client sends nothing again: the target holds that entry before
  `timeout-now` is sent (below), so it commits under this leader's quorum or
  in the target's first term (cx-platform-store#18: a refusal there cost the
  client a retry behind the target's campaign, ~45 ms on the measured box).
  The waiter stays only while this voter's log holds its entry in the term
  it was proposed in, and for at most an election timeout from the
  transfer's start; then it is answered `not-leaseholder` naming the leader
  this voter knows, as a lapsed lease's waiter is, and the retry's request
  id answers the entry if it committed. It gives up its lease at once, so it
  serves no linearizable read from then on.
- It waits until the target holds every entry of its log, then sends the
  target a `timeout-now` message: the target campaigns at once, without the
  pre-vote, and its vote requests say so (`transfer`). A voter grants such a
  vote by the log up-to-date rule alone: the lease rule (§5.2, The lease) need
  not wait, because the lease it protects was given up before the message
  was sent.
- A voter that grants a transfer vote starts its lease wait over, as if it
  had heard from a leaseholder. So the target holds the lease from its vote
  requests' send time once a majority grants them, and takes appends in the
  step it wins, before any heartbeat round of its own is answered: every
  voter of that majority refuses an ordinary vote for a whole lease after it
  granted, as it would after acknowledging a heartbeat. While it campaigns,
  the target names itself as the leader, so a client sent there asks it
  again rather than another voter, and it holds an append that reaches it,
  for at most an election timeout: the append goes into its log in the step
  it wins, right after its term's no-op, so the two reach media in one flush
  (cx-platform-store#18: an append proposed after that step waited for the
  no-op's flush first), with no refusal and no client sleep. A lost campaign
  answers it the refusal, naming the leader the target knows.
- A transfer that has not completed within an election timeout is
  abandoned: the leaseholder steps down, the group elects as usual, and the
  operator's request answers the failure. It does not take its lease back:
  a lease renewed in its term could overlap the target's, won by a late
  vote request that skipped the lease wait.

**Zones and regions** (cx-platform-store#18 window 6). Each voter names its
zone and its region, and a group names its placement policy, one of two
(CockroachDB's survival goals):
- `survive=zone`: every voter is in one region, and the voters outside any
  one zone are a majority, so the loss of a whole zone leaves a quorum
  (3 voters in 3 zones; 5 in 3 zones as 2, 2 and 1). The group's copies in
  other regions are **learners**: each takes every committed entry, applies
  it to its own tenant store root and serves reads at the replica profile
  and at a head-set (Reads, below), and never votes, campaigns or leads.
  The cross-region RPO this policy declares is the learners' lag behind
  the commit index; it is 0 inside the region.
- `survive=region`: the voters outside any one region are a majority
  (3 voters in 3 regions; 5 in 3 regions as 2, 2 and 1), so the loss of a
  whole region leaves a quorum: RPO 0 across regions, at a commit latency
  of the round trip to the nearest majority, which crosses regions.
- A daemon refuses to start with a group that names a policy its voters
  break, or a voter or learner with no zone or region. `group-change`
  refuses a new configuration that breaks the policy (`CXER5061`, naming
  the rule), and the joint configuration's entry carries each voter's zone
  and region. A group that names no policy has no placement rule.

**Mixed versions and the rolling upgrade** (cx-platform-store#18 window 7).
A build carries its **group protocol version** (this one: 6; 6 brings
`group-image-now`). Daemons at
two versions run in one group while it is upgraded, node by node:
- A daemon answers each `group-step` with `[ok v=<its version>]`; a daemon
  whose answer names no version is taken as version 4 (the builds before
  window 7). The sender keeps the newest version each peer answered, and
  writes no message a peer at its version cannot read: a leaseholder
  transfer goes only to a voter that answered version 4 or more (one that
  has not answered refuses `CXER5061`, naming it).
- **The group's version** is the newest version every voter and learner
  of a settled configuration has answered. Once it passes the version the
  group last recorded, the leaseholder records it: a configuration entry
  with the configuration unchanged and `[group-version v=]` as its data
  (an earlier build applies it as a configuration entry that changes
  nothing). A feature that changes a log or wire format turns on only once
  the group's recorded version reaches the version that brought it.
- A member learns the recorded version by applying its entry, or from its
  log's compacted prefix: a log compacted past the entry keeps the version
  beside the prefix (the snapshot record, read back at a restart; a later
  image never lowers it), and a leaseholder that sends a voter an image at
  or past its newest version entry records the version again after the
  image, so the voter applies it as it catches up (cx-platform-store#54: a
  voter that caught up from an image past the entry stayed at 4 while its
  group read 5).
- The recorded version never goes down: a daemon whose build is older than
  a version its group's log records refuses to start on that group, naming
  both versions.
- **The rolling upgrade**, for each daemon in turn: if it holds the lease,
  transfer the lease to an upgraded voter (to any other voter when none is
  upgraded yet); stop it; start the new build on the same directories; wait
  until it has applied the group's commit index; go on to the next. No
  request fails: an append refused during a transfer or a restart is
  retried at the leaseholder it names, and its request id makes the retry
  safe.

**Backup and point-in-time restore** (cx-platform-store#18 window 8). A
group that names `backup=<store URL>` (object storage: an `s3://` substrate,
or any store URL) is copied there continuously, and restored from it to a
named head-set:
- **The copy.** The backup is a journal (tenant `pitr`, one stream per
  group, the stream named after the group). Every 500 ms the leaseholder,
  while it holds its lease with at least 200 ms of it left, appends one
  **segment**: the group's log entries it has applied since the last
  segment (index, term, kind and the entry's bytes, each exactly as the
  log holds it), and the head of every stream of the group's journal at
  the segment's last index (stream, `seq`, entry hash). A new leaseholder
  reads the backup's last segment and goes on from the index after it.
  Committed entries are the same on every voter, so a segment two
  leaseholders both wrote across a lease change carries the same entries,
  and the restore skips an index it has applied.
- **The restore**, `[$store:group-restore $backup $group $dest $at]`
  (`$backup` the backup's URL, `$dest` an open store with no docs, `$at` a
  head-set `[at [head stream= seq=]…]`): it applies the segments' entries
  in log order to `$dest`'s journal tenant through the same apply the
  voters run, and stops at the first index where every stream `$at` names
  is at its `seq`. A head-set no log prefix meets (a stream passes its
  `seq` before another reaches its own) or one past the backup's end
  refuses `CXER5061`, naming the stream.
- **Byte-identical.** At the end of every whole segment it has applied,
  the restore compares each stream's head (`seq` and entry hash) with the
  one the segment recorded, and at its end it recomputes every entry's
  hash (`$journal:verify`); a difference refuses `CXER5061`, naming the
  stream and both hashes. It answers `[group-restored group= index=
  entries=]` with the head of every stream.
- **An image plus the log after it** (decision 179 (a)). The daemons
  compact their logs (Compaction, above), so a backup is an image and the
  log after it. When the backup's next index is before the leaseholder's
  log's first entry (a backup named on a compacted group, or one that fell
  behind the tail while its store was unreachable), the leaseholder
  appends an **image segment**: `[pitr-image group= tenant= index=]` with
  every entry of every stream of the group's journal through the image's
  heads (stream, `seq`, the entry's bytes exactly as the journal holds
  them), in pieces of at most 4 MiB, the last piece carrying the heads;
  the ordinary segments go on from the index after it. A backup that keeps
  up never needs a second image.
- **Restoring from an image.** The restore lands the image's entries
  stream by stream in `$dest`'s journal tenant as they are (journal §3.3:
  byte-identical), then applies the segments after it as above. The log's
  order across streams before the image's index is not in the backup: a
  head-set every stream of which is at or under the image's heads is met
  stream by stream (each stream stops at its `seq`, no prefix check); a
  head-set with a stream past the image's head takes the whole image and
  then the prefix rule above over the segments. Byte-identical as above:
  after the image each stream's head is compared with the image's head,
  then at every whole segment, then `$journal:verify` at the end.

**The wire** (the XSP store profile, `xsp_store_profile.md`).
- A daemon's groups are configured under its `[xsp …]` section:
  `[group name= node= mount= tenant= dir= survive=? backup=? [voter id=
  url= did= zone=? region=? learner=?]…]`, one section per group. `node` is the
  daemon's own voter id, the same in every group it holds; `dir` holds its
  shared group log; `mount` and `tenant` name the journal the group
  replicates; each voter names its daemon's store-wire URL and its
  identity, and its zone and region when the group names `survive=`
  (Zones and regions, above); `learner=true` makes it a learner of the
  group's first configuration.
- `[group-step b=<hex>]` carries a batch of consensus messages between voter
  daemons and answers `[ok v=<group protocol version>]` (Mixed versions,
  above). A daemon takes it only from a session whose principal is one of
  its groups' voter DIDs; the verb's class is `admin`.
- `[group-transfer group= to=<id>]`, class `admin`, at the leaseholder:
  moves the lease to voter `to` as above and answers `[group-transfer-ok
  group= leader=]` once this daemon follows `to` as the leader; a transfer
  abandoned refuses `CXER5061`, naming why.
- `[group-change group= voters="<id> …" [voter id= url= did= zone=?
  region=?]*]`, class `admin`, changes the voters at the leaseholder (a
  learner named in `voters` is promoted; one not named stays a learner): the joint configuration
  (old and new voters), then the new voters alone; it answers `[group-conf
  group= voters=]` once the new configuration has committed. The joint
  configuration's log entry carries every new voter's id, URL and DID, so
  each daemon learns, from its own log, how to reach and admit a voter it
  was not configured with. A daemon that joins an existing group names
  itself `[voter … joins=true]`: it is not in the group's first
  configuration, so it neither votes nor campaigns until the change that
  adds it reaches its log.
- `[journal-append group= tenant= rid=? [event::bytes …] [attribution::bytes …]
  [opts::bytes …]?]` is the group's append, class `write`. At the
  leaseholder it answers the applied `[entry]`; at any other voter it
  refuses `CXER5060 E_XSP_STORE_NOT_LEASEHOLDER`, naming the leader it knows
  (`leader=` its URL, or `none`). `CXER5061 E_XSP_STORE_GROUP` refuses a
  group the daemon does not hold, or a failed proposal.
- A journal opened with `{group: "<name>"}` on a `cx-store+xsp://` URL sends
  its appends to that daemon and follows a `not-leaseholder` refusal to the
  leader it names; `group-voters` (space-separated URLs) lists the voters it
  tries when a daemon is unreachable (journal.md §2.2).

**Reads** (CONS-1 (a)). A journal read over the wire names the group
(`group=`) and its read rule (`xsp_store_profile.md` §4.3).
- At the leaseholder under a valid lease: linearizable. The read barrier
  takes the leaseholder's commit index as the read index, once an entry of
  its own term (its no-op) has committed, so the index covers every append
  any leaseholder acknowledged before the read began; the read is served
  once the leaseholder's store has applied through it. The lease rules out
  a newer leaseholder at that instant, and every entry up to the index is
  committed, so nothing the read sees can be undone and nothing
  acknowledged before it is missing. No message round is needed beyond
  the lease's own heartbeats. At any other voter the request refuses
  `not-leaseholder` with the leader it knows.
- At any voter: the replica profile of §6
  (`:prefix-consistent :at-seq-pinned :monotonic-reads`).
- At a head-set (`[at [head stream= seq=]…]`): served by any voter that has
  applied every stream the head-set names at or past its position, after a
  bounded wait (`wait-ms=`, 1 s unless stated, at most 10 s); otherwise
  the reply is `CXER5062 E_XSP_STORE_NOT_CAUGHT_UP`, naming the stream it
  lags on and the leader it knows.
- A journal opened with `group` reads by its `group-read` option
  (journal.md §2.2): `replica`, `linearizable`, or `own-writes`, which reads
  at the head-set of the handle's own acknowledged appends (plus any
  `group-at` head-set) from whichever voter it is opened on, following a
  refusal to the leader.
- No order across aggregates is promised (journal §2.1.1, unchanged).

**Properties the code is graded on** (the design's §4.3, as tests):
1. Per aggregate, the acknowledged appends and the leaseholder's reads are
   linearizable — a history checker written in cx, run over histories taken
   under leaseholder kills, partitions and clock-rate skew within the bound.
2. A read at head-set H sees, for every stream H names, a prefix at least as
   long as H's position; a client that wrote at H and reads at H sees its
   writes from any voter.
3. No acknowledged append is lost when one voter of three is killed (kill -9)
   or its power is cut with its acknowledged flushes honoured.

**Status.** Built: membership and the shared log, with `group-change`
for voter changes; writing; the lease; leaseholder transfer
(`group-transfer`); zones and regions with both placement policies and
learners; mixed versions and the rolling upgrade; backup and
point-in-time restore; the three reads; and the wire above. Graded by:
- `store_group_core_test.v`: a deterministic simulation of election, lease
  and state-machine safety, leader completeness and no lost acknowledgement
  under kill -9, partitions, loss, duplication and clock-rate skew. For
  property 1 it records the history a client sees (appends to two
  aggregates, and reads sent to random voters, which only the leaseholder
  answers after its barrier) under the same faults, and
  `tooling/lincheck.cx`, the history checker written in cx, grades it. The
  same histories with reads served at any voter without the barrier are
  refused, so the checker is not vacuous.
- `store_group_host_test.v`: the host's log and transport.
- `store_group_test.v`, three daemons on one box: property 3 under kill -9
  of the leaseholder; property 1 on a writer's and a linearizable
  reader's history across a leaseholder kill -9, graded by
  `tooling/lincheck.cx` (the history's times are on a clock that never
  steps: each process reads the wall clock once, at its start, and adds its
  monotonic clock; a wall clock the OS sets back would order an operation
  before one that ran first, cx-platform-store#46); property 2
  (`own-writes` reads at each voter see the handle's own appends, and a
  head-set no voter has applied refuses `not-caught-up`); and a voter
  change that adds a fourth daemon and removes one of the three, after
  which the new voter holds the same chain.
- Leaseholder transfer: `store_group_core_test.v` moves the lease and
  abandons a transfer to a cut-off voter (the old leaseholder steps down),
  shows the target naming itself while it campaigns and holding the lease in
  the step it wins its votes, and starts transfers at random moments under the faults above, with
  every safety property checked at each step; the host simulation's
  `host-leaseholder-transfer` rows do the same through the whole host and
  its wire; `store_group_test.v` moves the lease on three daemons while a
  writer appends, and a transfer to a stopped voter refuses `CXER5061`;
  the multi-process part's `proc-leaseholder-transfer` rows fail no append.
- Zones and regions: `store_group_place_test.v` grades the placement rule
  and the config reader's refusals; the host simulation's `host-zone-loss`
  (survive=zone, a learner in another region, its lag printed) and
  `host-region-loss` (survive=region) rows lose a whole zone or region
  under load, with the latencies across zones and regions; the
  multi-process part's `proc-zone-loss` and `proc-region-loss` rows kill -9
  every daemon of a zone or a region together.
- Mixed versions: the host simulation's mixed-version test (no version
  recorded and no transfer to a voter answering an older version; the
  version recorded once every voter answers it, and kept across a restart
  of every node); `store_group_host_test.v` reads the recorded versions
  back from a group log; the multi-process part's `proc-rolling-upgrade`
  rows start three daemons on the N-1 build and upgrade them one by one
  under a writer: no append fails, and every daemon applies the version
  entry.
- Backup and point-in-time restore: `store_group_test.v` copies group g on
  three daemons across a leaseholder kill and restores it to three
  head-sets over two streams, each hash for hash the live journal up to the
  head-set, and refuses a head-set no prefix meets and one past the end;
  the multi-process part's `proc-pitr-restore` rows restore after ten
  leaseholder kills to three head-sets, each the live chain's prefix.
- Compaction (decision 179 (a)): `store_group_compact_test.v` applies 100,000
  journal appends through one voter: its log on media stays under the tail
  plus one rewrite's slack while its journal holds every entry; a voter cut
  off past the tail catches up from the image, each stream hash for hash;
  and a backup named on the compacted group restores from its image plus
  the log after it, hash for hash the live journal (`$journal:verify`).

**Bars** (the design's §7 rows, measured on the merged head, PERF-EVID):
W4 (append p50/p99 and writes/s on 3 nodes against FoundationDB triple
redundancy and CockroachDB's 3-node `kv`), M3 (kill -9 of the leaseholder
under load: a new leaseholder accepting writes at p99 < 1 s, zero
acknowledged appends lost), D1 (crash consistency at quorum), R4 (a
head-set read's wait p99 at a follower against CockroachDB follower reads).

### §5.3 Multi-partition transactions (cx-platform-store#18; T-1 = (a), STORE18-T1) — DRAFT, lands with its code

§5.2 replicates one aggregate's appends through its group, and no order
across aggregates is promised (journal §2.1.1). A **transaction** appends to
streams held by different groups, and reads the streams it decides from,
atomically and serializably: every append it made is applied, on every voter
of every group it touched, at one commit timestamp, or none is. Transactions
are opt-in. An append outside a transaction keeps §5.2's one-group path, its
per-stream chain and its `seq`. The design is CockroachDB's clock-ordered
commit — a transaction record, write intents, a hybrid logical clock and a
declared maximum clock offset — on the groups of §5.2.

**The clock.**
- Every daemon keeps a **hybrid logical clock** (HLC). A timestamp is a wall
  time (nanoseconds since the Unix epoch, from the daemon's wall clock) and a
  logical counter, ordered by wall time, then counter. Each timestamp the
  daemon assigns is above every one it has assigned or received: it takes the
  larger of its last timestamp and its wall clock, and on a tie it raises the
  counter. Every `group-step` batch and every transaction message carries its
  sender's HLC, and a receiver moves its own forward to it.
- The **declared maximum offset**, `max-offset`, bounds how far apart any two
  daemons' wall clocks may be: 500 ms unless stated. It is a cluster setting:
  every daemon declares it in its `[xsp …]` section (`max-offset-ms=`), and a
  `group-step` batch from a daemon that declares another value is refused with
  `CXER5061`, naming both. Only transactions use it. A lease (§5.2) still
  assumes only clock rates within 1 ± ρ and never reads a wall clock.
- **The offset monitor.** Each `group-step` batch carries its send time on its
  sender's wall clock, and echoes the send time and the receive time (on its
  own wall clock) of the newest batch it took from the daemon it is sent to:
  NTP's four timestamps. A daemon sends every peer it has sent nothing for a
  heartbeat interval an empty batch, its head alone, so every pair of daemons
  exchanges samples (a group's followers otherwise send each other nothing).
  From them a daemon estimates each peer's offset and
  the round trip, and bounds the offset within ± half the round trip. A peer
  is **out of bound** when that whole interval lies beyond 0.8 × max-offset,
  and **within** when it lies inside; a sample that straddles the bound (one
  taken across a clock jump, its round trip spanning the jump) decides
  nothing and is dropped, and the peer's last deciding sample stands.
  A daemon's peers are the daemons it shares a group with, and a sample older
  than one second (of the daemon's monotonic clock) is dropped.
- **The fence.** A daemon for which more than half of its peers have a fresh
  sample out of bound **stops serving**. Every group it holds gives up its
  lease and its leadership, and it neither campaigns nor takes a lease. It
  refuses every append, read and transaction message with
  `CXER5063 E_XSP_STORE_CLOCK_OFFSET`, naming its offsets and the bound. It
  keeps voting and replicating, so its groups keep their quorum. It serves
  again once more than half of its peers have a fresh sample within the
  bound. The monitor decides at every tick of the daemon's clock (10 ms), and
  every batch a peer sends that echoes one of the daemon's own gives a sample
  (one whose two halves straddle the jump bounds nothing, by its own round
  trip), so while its groups exchange heartbeats the fence trips within two
  heartbeat intervals and two round trips of a clock jump past the bound (the
  **monitor interval**). When no majority of a group's daemons agree within
  the bound (two of three clocks jump in opposite directions), no daemon of
  it serves.

**Transactions.**
- **The handles.** A transaction runs over journal handles opened with
  `group` (journal.md §2.2), one per group it may touch. Each stream it reads
  or appends to is held by the group of the handle it names. The daemon of the
  first handle is the transaction's **coordinator**.
- **The timestamp.** A transaction takes its timestamp T from the
  coordinator's HLC. Every group log entry carries the timestamp its
  leaseholder assigned when it proposed the entry (a transaction's intent
  carries the transaction's). A stream's applied entries are in timestamp
  order: a leaseholder assigns rising timestamps, and the timestamp cache
  below keeps every write above the reads it could invalidate (a pushed write
  moves the leaseholder's HLC with it, so a stream's stamps rise with its
  `seq`).
  The stamp rides in the log entry, ahead of the append it stamps; the
  journal entry itself is unchanged (its `ts` stays journal §4.3's metadata).
- **The timestamp index.** Each voter keeps, off the store's lineage (as the
  request ids are), the stamp of each stream's newest entry and the stamps
  of the group's newest 131,072 entries by stream and `seq`, in slots
  `index mod 131072` as the request-id window holds its ids: the entry that
  takes a slot drops the stamp it named, in the same store batch. A read of a
  stream at T takes the whole stream when its newest stamp is at or below T;
  otherwise it searches the stream's entries in the window, an entry older
  than the window counting as below T. The voter keeps the highest stamp the
  window has dropped (a resolved transaction's appends carry its commit
  timestamp, so the stamps need not rise with the log index); a read whose T
  is below it cannot tell such an entry's side and refuses `CXER5064`,
  `reason=too-old`.
- **The record.** A transaction's record is held by the group of its first
  append (the **anchor group**) and written through that group's log. It
  holds the transaction's id (128 random bits), its status (`pending`,
  `staging`, `committed`, `aborted`), its timestamp, the intents it wrote
  (once `staging`) and its **heartbeat**: the stamp of the record's latest
  write. A transaction that appends more than once in some group: the
  coordinator writes it `pending` before its first intent and writes it
  again (`pending`) when a second has passed since. One that appends once
  in each group it touches writes no record before its intents (Commit
  below): a pusher that meets one of them finds no record, and aborts the
  transaction only once the intent's own stamp is two seconds old
  (Conflicts). A record's status moves pending → staging → committed, any
  of the first two → aborted, and a final status never changes.
- **Intents.** Each append is written as an **intent** through the log of the
  group that holds its stream: the event and its attribution, the stream, the
  transaction's id and its anchor group. A voter keeps the intent beside the
  stream, unapplied: it has no `seq` and no chain entry yet. A stream holds at
  most one intent at a time.
- **Applying them.** An intent, a record and a resolution are group log
  entries, and every voter applies them as it applies an append (§5.2): the
  entry's store writes and the group's applied index land in one store batch
  at `durability: none`, the group log (flushed `full`) being their
  write-ahead log, and a restarted voter re-applies from its applied index.
  So each step of a commit costs one group-log flush depth, as an append
  does, and no store flush. An ownership move's steps (§5.4) and an entry
  whose request id was applied before apply the same way.
- **Commit.** The coordinator writes the record `pending`, then every intent,
  then the record `staging` with the intents listed at the commit timestamp
  (the highest of T and the intents' stamps, the reads refreshed at it when
  it rose). With the `staging` record held, the coordinator writes it
  `committed`: a transaction is committed when its record says so — written
  by its coordinator, or by a recovery that found every intent the `staging`
  record lists held at a timestamp no higher than the record's. The first
  final status written stands, and every party (the coordinator aborting, a
  pusher recovering) resolves the intents by the status the record holds.
  The coordinator answers the caller, and every intent is **resolved**: applied through the single-node append
  (journal §2.1, taking the stream's next `seq`, the chain unchanged) by every
  voter of its group, at the commit timestamp. An aborted transaction's
  intents are dropped. Resolved at the anchor (last), the record keeps its
  final status and drops its intent list, so a coordinator that comes back
  after a pusher decided its transaction cannot write the record again.
- **Commit, once per group.** A transaction that appends exactly once in
  each group it touches commits in three round trips, whatever the number
  of groups: the coordinator writes every group's intent at once (no record
  before them); with every intent held, it sends the anchor one
  `txn-resolve commit=true` at the commit timestamp with every intent
  listed, one log entry that writes the record `committed` and resolves the
  anchor's own intent — the transaction is committed when that entry
  applies — and the record keeps the other groups' intents listed, so a
  pusher that meets one resolves it; then every other group resolves its
  intent at once, and the coordinator answers the caller with every
  receipt. A record already `aborted` (a pusher found an intent two seconds
  old and no record) refuses the commit, and the coordinator drops its
  intents. The record is never `staging`, so recovery never has one of
  these to decide: it is committed, aborted, or absent (aborted by the push
  rule).
- **Commit in one round trip** (DRAFT, cx-platform-store#18 lever 1; lands
  with its code). A transaction that appends once in each group commits in
  the round trip that writes its intents. The coordinator picks the
  **staging timestamp** S: the anchor leaseholder's wall clock at
  `txn-begin` (its `wall=`) plus the stage lead (20 ms unless stated, at
  most 0.2 × max-offset); one microsecond of wall above T when T is at or
  above that (a new lease's floor runs the HLC ahead of the wall clock); and
  one microsecond of wall above the highest owed resolution its intents
  carry (below) when that is higher still — each intent is stamped above the resolutions it
  carries, so an S at or below one would hold no intent. The step is the
  least one, not another lead: back-to-back transactions whose round trips
  are shorter than the lead walk S ahead of the wall clock by a microsecond
  each at most, never by the lead each (cx-platform-store#18,
  `store_group_txn_test.v`
  `test_back_to_back_commits_from_a_new_lease_stay_at_s_without_clock_drift`). A transaction that read anything first
  reads its read set again at S (the timestamp cache then keeps every write
  to those streams above S); one that read nothing goes straight on. Then
  the anchor's intent carries the record: one log entry at the anchor writes
  its intent and the record `staging` at S, listing every group's intent
  (`stage=` and the `[intent group= stream=]` list on that `txn-intent`);
  every other group's intent goes at once, as now. Each intent's answer
  carries the entry its resolution will apply (`[entry …]`, its `seq` and
  hash): no other append reaches a stream an intent holds, so the intent
  fixes the stream's next entry. The transaction is **committed at S** when
  every intent the record lists is held at a stamp at or below S — the rule
  recovery already applies to a `staging` record — so the coordinator
  answers the caller as soon as every intent's answer is back at or below
  S, with the receipts those answers carried. A read that starts after that
  answer has S within its uncertainty interval (the lead is at most
  0.2 × max-offset and the fence holds the clocks within 0.8 × max-offset),
  so it restarts at S and sees the commit. An intent written above S (the
  timestamp cache pushed it) commits no transaction by itself: the
  coordinator refreshes its reads at the highest stamp and commits as
  **Commit, once per group** does (`commit=true` at the anchor, at that
  stamp), answering after that entry applies. A record already `aborted`
  refuses the anchor's intent, and the coordinator drops the others. The
  anchor's leaseholder refuses a `stage=` more than 0.2 × max-offset above
  its own HLC (`CXER5064 reason=stage ts=`, naming that HLC; the lead bound above holds whatever
  timestamp the coordinator started from): the coordinator sends the
  anchor's intent again without `stage=` and commits once per group.
- **What the coordinator owes after the answer.** The explicit `committed`
  record and the resolutions, each **owed** to its group until it lands.
  Every request the coordinator sends a group while one is owed — an
  intent, a plain append — carries it (`[owed txn= status=committed ts=]`),
  and its answer lands it. A resolution is carried from the moment a request
  carrying it is sent until that request is answered: while a request carries
  it, it is not also sent on its own (each copy would be an entry of its own
  in the group's log, and a flush on every voter, ahead of the next
  transaction's intents); a carrying request that is refused or lost leaves
  it owed. One that no request carried within the owed delay
  (10 ms), or whose carrier was refused or lost, is sent on its own (`txn-resolve commit=true` at the anchor,
  `txn-resolve` elsewhere), without the caller waiting, through a session of
  its own to the group's leaseholder (the same identity, one beside each
  session the coordinator sends through): a session runs one exchange at a
  time, and a resolution sent on the caller's session held the next
  transaction's intents until it was answered, so the leaseholder stamped
  them above the staging timestamp and the commit fell back to once per
  group. A program that ends lands every owed resolution before it exits. Another group's
  resolution may land before the anchor's, and a recovery that then found
  its intent gone could not tell it from one never written: so that group,
  applying an owed resolution (carried, or sent alone with `early=true`),
  first notes the intents it resolves, stream and stamp, and `txn-check`
  answers `held=true` for a noted intent at a stamp at or below `ts=`. The
  note goes with a `[forget txn=]` the coordinator carries to the group once
  the anchor's resolution has landed (sent alone at exit if no request
  carried it), or with any later resolution of the transaction there (a
  recovery's, once the record is final). A request that carries one
  has the group's leaseholder apply the owed resolution in the same log entry,
  ahead of the request, when the intent it resolves is still held. So the
  next transaction's intent on a stream never meets its own coordinator's
  committed intent. A coordinator that dies owing a resolution leaves a
  `staging` record whose intents are all held: committed, and the next
  reader or pusher resolves it (below, and Recovery).
- **Reads that meet an intent.** A linearizable read (`read=linearizable`,
  at the leaseholder, after its read barrier) of a stream an intent holds is
  refused `CXER5064 reason=push`, naming the holder and its anchor group, as
  an append is: the reader pushes it (Conflicts) and reads again, waiting
  out a live holder. So a read that starts after a transaction's caller was
  answered never answers without its append: the read waits about one round
  trip, while the coordinator's owed resolution lands, or the push resolves
  the transaction once its record is final or has expired. A head-set read
  (`[at [head stream= seq=]…]`) waits for the named `seq`, which an owed
  resolution applies.
- **Reads at T.** A read of a stream at T returns the entries applied at or
  below T, and the transaction's own appends. An intent of another
  transaction at or below T is resolved through its record before the read
  answers: committed, its entry counts; aborted, it does not; pending, the
  reader pushes it (below). An entry or intent in (T, T + max-offset] may have
  been written before the read began in real time: the read **restarts** at
  its timestamp (the uncertainty restart). Above T + max-offset, it is in the
  read's future.
- **The timestamp cache.** A leaseholder keeps, in memory, per stream, the
  highest timestamp a read has seen, and below them a floor for its lease: a
  new leaseholder has no record of what an earlier one served, so it writes
  above its HLC at the lease's first write plus max-offset, which no read an
  earlier leaseholder served can pass. An append or intent at or below it is written
  above it instead: a plain append takes the higher timestamp, and a
  transaction's commit timestamp rises to the highest of its intents'.
- **Refresh.** A transaction whose timestamp rose above T reads its read set
  again at the new timestamp before it commits. If any read changed, it
  retries (`CXER5064`, `reason=refresh`).
- **Conflicts.** A reader or writer that meets another transaction's intent
  (writing the same stream, or reading within its uncertainty limit) is
  refused `CXER5064 reason=push`, naming the holder and its anchor group, and
  **pushes** it: `txn-push` at the anchor group's leaseholder answers the
  holder's record. A committed or aborted holder is resolved by the pusher
  (`txn-resolve` at the intent's group, with the record's status). A
  `pending` holder — or one with no record yet — whose heartbeat (or, with
  no record, its intent's stamp) is older than two seconds is **aborted** by
  the push. A live holder is waited out: a transaction whose intent meets a
  live one drops the intents it wrote and runs again after a randomized
  backoff, and a reader or a plain append retries after one. No transaction
  waits while it holds intents, so no cycle of waits forms: of two
  transactions that write two streams in opposite orders, one runs again
  and neither waits forever.
- **Recovery.** A transaction whose coordinator died leaves its record and its
  intents, and the first pusher that finds its heartbeat expired recovers
  it. A `pending` record (or none) is aborted. A `staging` record is
  committed if every intent it lists is held at a timestamp no higher than
  the record's: the pusher asks each intent's group (`txn-check`), which
  first raises the stream's timestamp cache above the record's timestamp, so
  an intent still in flight lands above it and can never count later.
  Otherwise the record is aborted. The pusher then resolves the intents with
  the record's final status.
- **Isolation.** The transactions are serializable: their histories, with
  the plain appends, have no G0, G1 or G2 cycle (Adya's anomalies, Elle's
  checks). A single-aggregate append outside a transaction is linearizable,
  as §5.2 states.

**The surface.**

```
[$journal:txn ($j1 $j2 …) [fn ($t) …] {retries: 10}]
```

- Inside the body, `[$journal:txn-read $t $j <stream>?]` answers the
  stream's entries at the transaction's timestamp, then the transaction's own
  appends to it as `[pending …]` elements, and
  `[$journal:txn-append $t $j <event> <attribution>]` adds an append (the
  attribution as `append`'s, its `stream` key naming the stream; no opts),
  buffered by the program until the commit, which writes it as an intent. An
  append with no actor or authority refuses at once (`CXER4610`); one the
  stream would refuse (the `:all` key, another principal than its declared
  writer) refuses at its intent, before anything commits, so a committed
  transaction's resolution is never refused.
- A plain `append` to a stream a transaction's intent holds waits for the
  intent's resolution (it is retried, with the same request id, within the
  append's deadline).
- When the body returns, the transaction commits. The answer is
  `[txn-commit id= ts= [entry …]…]`: one receipt per append, in append order,
  each with its `seq`.
- A `CXER5064` runs the body again from the start, at most `retries` times
  (10 unless stated), and answers the last refusal after that. Any other
  refusal, or an error the body raises, aborts the transaction and answers
  that refusal or error.

**Refusals.**
- `CXER5063 E_XSP_STORE_CLOCK_OFFSET`: the daemon is fenced (above). It
  names its offsets (`offsets=`, milliseconds per peer) and the bound
  (`max-offset=`).
- `CXER5064 E_XSP_STORE_TXN_RETRY`: the transaction left nothing behind and
  may run again. `reason=` is `uncertainty`, `refresh`, `push` (another
  transaction's intent; `txn=` and `anchor=` name it) or `too-old` (its
  timestamp is below the timestamp index's window), with the timestamp to
  retry at (`ts=`).
- `CXER5065 E_XSP_STORE_TXN_ABORTED`: the transaction was aborted and runs
  no further: `reason=` is `body` (the body raised), `recovered` (a recovery
  aborted it) or `refused` (an append's own check refused it: its
  `expect-pos`, its declared writer).
- `CXER5066 E_XSP_STORE_FROZEN`: an append's aggregate is frozen for an
  ownership move (§5.4), naming the target group; the transaction is
  aborted and answers it.

**The wire** (the XSP store profile; every verb names `group=`, the daemon
answers only for a group it holds, and only its leaseholder answers, as for
`journal-append`; class `write` unless stated):
- `[txn-begin group=]` (class `read`, any voter): the daemon's HLC (`ts=`)
  and its wall clock (`wall=`, ns); at the
  group's leaseholder, first moved to the lease's floor (the timestamp
  cache, above): a T below it would put S under the stamp of every intent
  of the lease's first max-offset, and each such transaction would commit
  once per group (cx-platform-store#18).
- `[txn-read group= stream= ts= txn=?]` (class `read`): the stream's last
  `seq` at or below `ts`; `CXER5064 reason=uncertainty ts=` names the
  timestamp to restart at.
- `[txn-intent group= txn= anchor= n= stage=? [intent group= stream=]* [owed txn= status= ts=]* [event::bytes …] [attribution::bytes …]]`
  (DRAFT, lever 1: `stage=S` at the anchor writes the record `staging` at
  S listing the `[intent …]`s in the same entry; each `[owed …]` is
  resolved first; the answer carries the `[entry …]` the intent's
  resolution will apply):
  `[txn-intent-ok ts=]`, the timestamp the intent was written at; `n` is the
  append's ordinal in the transaction, and an intent sent again (its answer
  lost) is applied once.
- `[txn-record group= txn= status= ts= [intent group= stream= ts=]*]`: writes
  the record (`pending`, `staging`, `committed`, `aborted`) and answers
  `[txn-record-ok status= ts= heartbeat=]`, the record as it now stands.
- `[txn-push group= txn= intent-ts=]`: at the anchor group, the holder's
  record after the push — aborted when its heartbeat (with no record, the
  intent's stamp `intent-ts`) is older than two seconds; a `staging` one
  with its intents.
- `[txn-check group= txn= stream= ts=]`: whether the group holds the
  transaction's intent on the stream at a stamp at or below `ts`
  (`[txn-check-ok held=true|false]`), after raising the stream's timestamp
  cache above `ts`.
- `[txn-resolve group= txn= status= ts= commit=true? [intent group= stream= ts=]*]`:
  applies or drops the group's intents of the transaction. With
  `commit=true` (at the anchor, `status=committed`) the same entry first
  writes the record `committed` at `ts`, listing the intents of the other
  groups; a record already `aborted` refuses it, `CXER5065 reason=recovered`.

**Properties the code is graded on** (continuing §5.2's; store#18's design
document §4–§6):
4. Serializability: every history of transactions and plain appends, under
   kills, partitions, clock-rate skew and wall-clock offsets within 0.8 ×
   max-offset, passes a cycle check for G0, G1 and G2 written in cx; a
   planted write skew is refused, so the check is not vacuous.
5. Atomicity: transfers across 2 to 5 groups conserve their total, and a
   transaction whose coordinator dies in `pending` or in `staging` is
   resolved by readers or by recovery, with no lost or doubled append.
6. The fence: a daemon whose wall clock jumps past max-offset stops serving
   within the monitor interval, serves no read while past it, and serves
   again once back within the bound.
7. No transaction waits forever: a transaction whose coordinator died in
   `pending` or `staging` is recovered by the next pusher once its heartbeat
   has expired, and two transactions writing two streams in opposite orders
   both finish.

**Status.** store#18 window 9 builds it in this order. Built: the HLC, the
offset monitor and its fence, graded by `store_group_clock_test.v` and the
host simulation's `host-txn-offset-past-bound`; the stamps and the
timestamp index, intents, records, the commit (pending, intents, staging,
committed) and resolution, reads at T with the uncertainty restart, the
timestamp cache and refresh, the surface, push and recovery, graded by
`store_group_txn_test.v` (the apply, the read at T, the push of an
abandoned or staging transaction, the check at an intent's group) and
`store_group_test.v` (a transaction over two groups on three daemons; two
programs writing two streams in opposite orders, every transfer
committed; the bank — three programs transferring between accounts on two
groups while the daemon leading one is killed -9, and again with one
program killed -9 mid-run — every transfer whole and the history passing
`tooling/txncheck.cx`, the cycle checker for G0, G1a, G1c and G2, itself
graded by `store_group_txncheck_test.v` on planted anomalies), and the
simulation's transaction scenarios (`store_group_txn_sim_test.v`, rows of
`tooling/group_faults.cx`): `host-txn-bank` (2 to 5 groups under leaseholder
kills, partitions, loss and clock-rate skew), `host-txn-offset-in-bound`,
`host-txn-abandoned` (clients that die in `pending` and in `staging`, and,
committing once per group, between their intents and with their commit in
flight) and
`host-txn-deadlock`, each run whole-transfer- and txncheck-graded. A
commit of a transaction that appends once in each group (the commit at the
anchor writing the record and resolving the anchor's intent in one entry,
the record listing the others' intents, an aborted record refusing it) is
graded by `store_group_txn_test.v`
`test_a_commit_at_the_anchor_writes_the_record_and_resolves_its_intent`
and by the three-daemon and simulated transfers above. A
transaction's intents carry their ordinal (`n=`), so a resent intent is
applied once. The ≥ 10,000-seed runs per scenario are the bar's. The
multi-process part's `proc-txn-commit-latency` rows are the measured side of
the commit-latency bar: three daemons, groups g (tenant t) and h (tenant u)
on all three, and one client that runs 100 plain appends to g, then 200
transfers one after another, each a transaction over the two groups that
appends a debit to g and a credit to h, with no read. Every transfer
commits, and each committed transfer's debit is in g's stream and its credit
in h's, once each, read back linearizably through the group; the row carries the transfers'
commit latency (p50, p99, max), the same client's plain-append latency (p50,
p99) and the daemons' peak RSS.

**Bars** (the design document's §6 rows, PERF-EVID): isolation (zero
anomalies over ≥ 10,000 seeds per scenario, against Jepsen's CockroachDB
analysis and Elle), clock fencing (against CockroachDB's `--max-offset`
self-termination: the row prints the monitor interval), and multi-partition
commit latency (p50 and p99 at or under CockroachDB's 3-node `kv` with
2-range transactions, RSS beside).

### §5.4 Placement, routing and moves (cx-private#784 S3–S5; cx-platform-store#18 window 10) — DRAFT, lands with its code

§5.2 gives each group whole tenants. This section spreads a tenant's
aggregates over groups and moves them while they take writes (#784's
design, §4.1 and §4.4–§4.6 there; D3 (a), D6 (a)). Terms as #784's: slot,
override, placement journal.

**Slots.** An aggregate's slot is the first 8 bytes of SHA-256 over its
tenant, a 0x00 byte and its stream key, read big-endian, modulo 2^b. The
slot is computed, never stored: stream keys and content addresses carry no
placement (journal §2.1.1, the address-covers-plaintext ruling). `b` is the
placement's and only grows (a split, below).

**The placement journal.** Stream `cx:placement` of tenant `system`,
replicated by the group named `placement`, which every daemon of the
cluster holds as a voter or a learner. Each entry is attributed and
appended with `expect-pos` on the stream (a compare-and-set):
- `[slot-map b= [range from= to= group=]… [group name= voters=]…]` — the
  whole map: every slot in exactly one range, and each group's voters'
  store-wire URLs; it replaces the one before.
- `[override tenant= stream= group=]` and `[override-drop tenant= stream=]`
  — one aggregate pinned to a group other than its slot's (a move in
  flight or a hot aggregate), and the pin removed.
- `[move id= kind= tenant= stream= from= to= step=]` — each step of a move
  (below), so an interrupted move resumes from its last step.

A daemon's placement is the placement journal as its own replica has
applied it; its position is that stream's `seq`. An entry that routes an aggregate
holding entries to another group is written only by a move (below): the
move freezes the aggregate in its group's own log first, so no daemon that
has not yet applied the entry can take an append for it.

**Routing.** A request for (tenant, stream) that names no `group=` goes to
the override's group when the placement holds one, else to the group of
the aggregate's slot. A group the slot map or an override routes to takes
only the aggregates the placement routes to it: its leaseholder refuses
any other append `CXER5061`, naming the group the aggregate is routed to
and `placement=` the position it decided at. A journal opened with
`{placement: true}` on a `cx-store+xsp://` URL reads the placement from
the placement group's leaseholder, routes each append and read by it to
the group's voters the slot map names, and on that refusal reads the
placement again and retries once. A refusal decided at a position older
than the one the journal has read comes from a leaseholder whose replica
has not yet applied the entry that routes the aggregate to its group: the
journal sends the append there again, a few milliseconds apart, until that
replica catches up or the client deadline runs out. A group outside the
slot map takes whole tenants (§5.2).

**Ownership move** (PLACE-2's path; #784 S3): an aggregate leaves its
group for another while it takes writes. (1) pre-copy: the target group
ingests the aggregate as a replica (byte-identical), read at the source
group's leaseholder in windows of at most 1,024 entries (`journal-slice`),
so no read of a long aggregate holds the leaseholder for the whole of it
or waits past the client's idle budget for its first entry; each window is
ingested before the next is read, so the mover holds one window, never the
aggregate. A round of the pre-copy reads to a window shorter than the
window (the head as it stood then), then carries the request ids of the
entries it copied (`group-rids` at the source's leaseholder); another round
copies from there while a round copied more than one step (at most four
rounds), so the freeze below holds the aggregate for about one step's tail;
(2) freeze: a
`move-freeze` entry in the source group's own log, after which every voter
refuses the aggregate's appends and transaction intents `CXER5066
E_XSP_STORE_FROZEN` naming the target, in log order (a retry of an append
the group applied before still answers its entry); a `{placement: true}`
journal waits, reads the placement again and sends the append to the group
it routes to; (3) tail: the target ingests to the frozen head; (4) flip:
the override appended to the placement journal, after which the target
takes the aggregate's appends; (5) thaw: a `move-thaw` entry in the
target's log ends a freeze an earlier move away left there (a move back),
after the flip so no voter of it takes an append the placement does not
route to it. The source's freeze stays. A freeze waits while a
transaction's intent holds the stream (`CXER5064 reason=push`, retried by
the move), since the intent's resolution would land behind the frozen
head. The ingest is a `move-ingest` entry in the target group's log
carrying the entries, which every target voter lands byte for byte (an
entry it holds is checked hash for hash; a different chain refuses
`CXER5050`); a step carries at most 256 entries and at most 256 request
ids, so no step is a log entry of megabytes (one carrying 100,000 request
ids lapsed the target leaseholder's lease on every retry, cx-private#784
M2). The mover sends every request of a move to a voter
over one session it holds to that voter (one per voter and identity in
the process, reused by every step and every move), so a pre-copy of n
steps holds one connection at the target's leaseholder, not n (a session
per step left a connection, its two threads and its buffers there for
every step until the mover exited: ~13 KB per pre-copied entry at 20,000,
cx-private#784 M2). The freeze answers the frozen head, the aggregate's newest
stamp (§5.3) and the request ids of its entries the source's window holds
past the seq the pre-copy carried them to (`rids-after=`);
the tail carries both to the target, so a retry of an append the source
applied answers that entry at the target, and a read below the stamp there
is too old (`CXER5064 reason=too-old`). A daemon voting in both groups over
one store holds one chain of the aggregate: entries an ingest writes there
ahead of the source's own apply are the source's, and that apply decides
each of its appends against the source's own head of the aggregate — the
same entry, byte for byte, or the same refusal — without moving the
stream's head back. `[$store:group-move $store $tenant $stream $to]` runs
the steps, each recorded in the placement journal (`[move … step=]`) and
idempotent: an interrupted move is run again to the same target and
resumes; a move to another target refuses `CXER5061` while it is in
flight. Its records (`[move id= kind=ownership …]`, `id` the position
its first record takes) and its flip are, like every placement entry,
compare-and-set appends on the placement's position, read again on a stale
one, so two moves of one aggregate never interleave. On the wire, `[group-ingest group= from= tenant= stream= stamp=?
[entry …]… [rid id= seq=]…]`, `[group-freeze group= tenant= stream= to=
rids-after=?]`, `[group-thaw group= tenant= stream=]` and `[group-rids group=
tenant= stream= after= upto=]` (answered `[group-rids stream= [rid id=
seq=]…]`: the aggregate's request ids with a seq in (after, upto] the
window holds) (class `admin`) go to the group's leaseholder. So does
`[group-image-now group= tenant=]` (answered `[group-image group= tenant=
index= w= [head stream= seq= hash=]… [rid-window …]]`, with the timestamp
index); an answer longer than one page comes as `[group-image-paged token=
parts= size=]`, and its parts are fetched one by one with
`[group-image-part group= tenant= token= part=]`.

**Replica move and split** (#784 S5): a replica move is a membership
change of one group while it takes writes — (1) a learner on the target
node (one configuration entry carrying its address, no quorum change),
(2) the lease moved off the leaving voter when it holds it (§5.2
Leaseholder transfer), to a voter that stays, never to the target, which
has only just caught up and to which no client holds a session yet,
(3) the leaving voter replaced by the target in one joint change once the
target has caught up (a learner more than one batch behind the log is
refused `not-caught-up` and the change is retried): the joint
configuration is the old voters and the new ones, a quorum of each is the
leaseholder and one voter that stays, so no append waits on a quorum of
four voters as it would between a promotion and a removal
(cx-platform-store#18), (4) the slot map appended again naming the group's
new voters — each step
recorded in the placement journal (`[move id= kind=replica group= from=
to= step=]`, `id` the position its first record takes) and each run again
when the move is, so an interrupted move is run again to finish it; another
replica move of the group refuses `CXER5061` while one is in flight. A
group whose only voter leaves has no voter that stays: the target is
promoted by joint consensus, the lease moves to it, and the leaving voter
is removed by joint consensus. The
target node's daemon names the group in its configuration with `[voter …
joins=true]`. `[$store:group-replica-move $store $group $from $to]` runs it
(`$to` the target's `[voter id= url= did= zone=? region=?]`). A split
raises `b` by one: every slot `s` becomes `s` and `s + 2^b`, both in `s`'s
group; it changes no data. `[$store:placement-split $store]` appends that
slot map.

**The rebalancer** (#784 §4.6): `[$store:rebalance $store $opts]` reads
the cluster's nodes from the placement
group's status (every daemon is its voter) and each group's members and
size from its status, and plans replica moves that bring every node within
a tolerance of the mean: a node's load is the size of the groups it holds
a voter of; while the heaviest node is above the mean by more than the
tolerance (default 0.1 of it), the plan moves its group that leaves it
nearest the mean to the lightest node that does not hold it — in the
leaving node's zone and region when the group names `survive=` — while
that lowers the heavier of the two, within the budget (`bytes`, `moves`;
`time-s` bounds the run). It answers `[rebalance-plan mean= tolerance=
applied= bytes= moves= [node id= load= planned=]… [move group= from= to=
bytes= result=?]…]`. With `{apply: "true"}` it runs the plan's moves one at
a time, each recorded as above; a run that stopped finishes the moves it
left in flight before it plans again.

**Group status.** `[group-status group=]` (class `read`, any daemon holding
the group) answers `[group-status group= node= leader= leaseholder= term=
commit= applied= settled= voters= learners= survive= size= writes= reads=
[voter id= url= did= zone= region=]…]`: `size` the bytes of the log
entries this daemon has applied for the group (an estimate a restart may
count one entry twice in), `writes` and `reads` those of the last minute
here, and every voter this daemon knows the address of. `[group-change
group= learner=<id> [voter id= url= did= zone=? region=?]]` (class `admin`,
at the leaseholder) adds a learner and answers `[group-conf group= voters=
learners=]` once its entry has committed.

### §5.5 A document store over groups, and the query that spans them (cx-platform-store#45) — DRAFT, lands with its code

§5.4 spreads a tenant's journal aggregates over groups. This section spreads
a document store (store.md §3: documents by content address, insertion
order, aliases, the derived indexes of §6.5–§6.8) the same way, and answers
a path, text or range query over the whole store by asking every group that
holds part of it (scatter) and merging their rows (gather). The planner is
cx's own, over the store wire; docs-src/canonical/cxstore/plan.md's open
choice of a query engine for the multi-node phase is taken this way because
the rows must be the single-group store's, row for row (the bar of #45).

**Where a document lives.** A store opened with `{placement: true}` on a
`cx-store+xsp://` URL places each document as an aggregate of its own: its
slot is §5.4's over the tenant, a 0x00 byte and `doc:` followed by the
document's content address. The same content always lands in the same
group, so store.md §5's logical dedup holds store-wide; an alias is the
aggregate `alias:` + its name, placed the same way. Routing, overrides,
moves and splits are §5.4's, unchanged: a document is never in two groups
except during a move, and a query asks the group the placement routes it
to.

**A group's documents.** A put on a placed store is an append to the
tenant's journal (journal §2) on stream `doc:` + the document's content
address (the address store-put-doc answers for it), sent to the group the
placement routes that stream to (§5.4 Routing, its refusal and retry
included). Its event is `[doc-put <the document>]`. Each voter applies it
in log order, the same way:

- The address must be the document's own: the content address of its
  canonical text. Any other refuses `CXER5061` naming the stream and the
  document's address, and appends nothing.
- A put the store itself refuses (store.md: a document carrying an `[err]`,
  an undeclared label, §6.7) refuses here the same way, and appends nothing.
- A stream whose newest entry is a put holds the document already: the
  put appends nothing and answers that entry, which is store.md §5's dedup
  (a second put of the same content, from any handle, answers the first).
- Otherwise (the stream is empty, or its newest entry is a delete) the
  voter appends `[doc-put stamp="<the log entry's stamp>" <the document>]`
  — the stamp the leaseholder put on the log entry (§5.3) — and answers
  the appended entry.

A delete is `[doc-delete]` on the same stream: appended as `[doc-delete
stamp="<the log entry's stamp>"]`, and answered with its entry, only when
the stream's newest entry is a put; otherwise it
appends nothing and answers `false`, as store-delete-doc does for a
document the store does not hold. An alias set is `[alias-set
target=<address>]` on stream `alias:` + its name, an alias removed
`[alias-delete]` on the same stream; each is appended and answered with its
entry. A group's streams named `doc:` … and `alias:` … are the
document store's: an entry of any other form on them refuses `CXER5061` and
appends nothing. Each voter applies what it appended, in its group's log order, to
the group's document view: a store (store.md §3) per tenant on that voter,
holding the group's documents and aliases, each document with the stamp of
the put that holds it, its declared indexes (§6.5–§6.8, the store's own
declarations, sent with the open) built there as on one node. The view is
derived like any index and never authority: when it is missing it is
rebuilt from the replica's journal — every `doc:` stream whose newest entry
is a put, taken in (stamp, content address) order, then every `alias:`
stream whose newest entry is a set. Since every put and delete carries
its stamp, the group answers the documents it held at any T: for each
`doc:` stream, its newest entry stamped at or below T, when that is a put —
in (stamp, content address) order. A move (§5.4) moves the stream, so its
document leaves one view and enters the other at the flip.

**Insertion order is the stamp order.** Each group's leaseholder stamps a
put with its HLC (§5.3), the stamp riding in the put's log entry. The
store's insertion order is (stamp, content address): within one group it is
the log order, since a leaseholder's stamps rise. A store handle carries
the newest stamp of every put and read it has seen, and sends it with each
request; a leaseholder raises its HLC past it before it stamps (§5.3's rule
for a received timestamp). So the puts one handle makes one after another
are ordered as they were made, whichever groups take them, and the store
over three groups answers the order one group would.

**The query.** `[$store:query]`, `[$store:source]`, `[$ft:search-store]` and
`explain-query` on such a store take a timestamp T from the handle's HLC
and send the query, with T, to the leaseholder of every group in the slot
map (in parallel, one request each). Each group answers its rows at T — the
documents whose put is stamped at or below T and not deleted at or below T,
read through its own indexes (§6.5–§6.8 seek per group as on one node) —
each row carrying its document's stamp. The handle merges the rows by
(stamp, content address), then document order within one document. The
answer is a snapshot at T: every put acknowledged before the query began
is in it, every put stamped after T is not, and the rows are the rows the
single-group store answers over the same documents. A group whose read at
T refuses `CXER5064 reason=too-old` or does not answer within the request
deadline fails the whole query with that error, naming the group: never a
partial answer.

**Ranked text.** A `$ft:search-store` score (ft.md §2–5: BM25 over the
store) reads store-wide statistics — the number of documents, the mean
length, each term's document frequency. The scatter is then two rounds: the
first asks each group for its statistics at T; the handle sums them; the
second sends the sums with the query, and each group scores its documents
with them. The scores, and so the order and the top-k cut, are the
single-group store's. A `limit` (or a `top-k`) is sent to each group, which
answers at most that many rows; the merge keeps the first `limit`.

**Aggregates.** A count, sum, min, max or group-by over the answer runs on
the merged rows (one pass, after the gather); a count with no other clause
is the sum of the groups' counts.

**`explain-query` names the groups.** Over a placed store it answers
`[query-plan path= at= [scatter groups=N [group name= rows=? [seek …]|[scan]]…]]`:
T, and per group its own plan (the §6.5–§6.8 seek or the scan) and, after a
run, the rows it answered.

**Graded by** (#45's bar): the path, text and range corpora (store.md §12,
ft.md, store.md §6.5) answered on a three-group store and on a one-group store over
the same puts — identical rows, scores and order; the query's time at most
1.5 times the slowest group's own time for its share; `explain-query`
naming the three groups.

## §6. Requirements on stream 4, filed formally (L178)

Ref-advance notifications carry **E3 positions** (ahead/behind is
computable, not inferred); the object wire (`objects-have/get/put`,
`refs`) is a first-class profile op family with its own spec section;
the profile handshake advert carries the **signed head-set coordinate +
the guarantee set**, generation-bound; batch ref-set =
validate-then-apply all-or-nothing. (Discharge CORRECTED 2026-08-05,
audit C6: the original "(discharged by the stream-4 spec's §4–§5)"
parenthetical was false — two of the four requirements appeared nowhere
in that spec. NOW discharged for real: the stream-4 spec's §7a carries
the object-wire op family AND the generation-bound signed-head-set +
guarantee-set advert — the latter simultaneously satisfying stream 7's
F3 MUST, which had been dangling from both sides; E3-position
notifications and all-or-nothing batch ref-set live in §4/§5/§7a.)

**Replica declaration profile — ADOPTED (audit M8; previously stream
7's §8 handoff had no receiving text here):** a replica surface
declares from the consistency vocabulary exactly per stream 7's replica
profile — it CAN declare `:prefix-consistent` (chain-checkable),
`:at-seq-pinned` up to its synced head, and `:monotonic-reads`; it
**MUST refuse `:read-your-writes` and `:linearizable-ref`** (offline
ref advance is precisely where this spec's conflict values land); and
it MUST advertise its signed head-set and per-stream ahead/behind
through status. These are wiring-time refusals on the declaration
floor, not runtime surprises.

**Shred reach to replicas — RECEIVED (stream 20's handoff, #692; the
joint requirement its §11 files here):** destroying a subject's SEK at
the origin does not reach replicas — plaintext a replica already holds
is outside the origin's key custody. A shred therefore propagates as
**journal data on the same feed a revocation rides**: the journaled
shred-request (the reserved `cx:erasure` stream) replicates like any
entry, and the store-profile feed already carries the attributed
`[erase plane=docs …]` act (stream 4's spec, §7b). On ingesting a
shred record, a replica executes its **own local shred walk** and
emits its own balanced shred report (the erasure spec's §9 shape);
ingestion is idempotent under the record's (subject, request-token)
dedup key, and fleet-wide completion is the collection of per-replica
reports — never an origin-side assumption. Until the sync engines
implement that consumption, custody holds the line the store spec
already enforces: subject-keyed docs do not ride the transfer verbs
(`push` refuses `CXER1144`), so no replica can hold subject plaintext
a shred cannot reach. Erasure spanning multiple origin stores remains
stream 10's saga vocabulary, not a replication concern.

## §7. Corpus handoff (stream 14; M5 substrate; L180)

Seed round-trip + tampered-anchor negative (CXER4615); the mandated
VT-precedes-TX sync fixture with all four quadrants; the ref
reconciliation discriminator pair (fast-forward applies / diverged
returns the conflict value and applies nothing — partial success
reported, never mixed silently); conflict-value round-trip
(parse/canonicalize/hash/navigate + the patch law); the
enforcing/reporting agreement law; the replica declaration-profile
pairs (refusals name token+surface+actual set); the head-set
ahead/behind advert (before/after sync differs by exactly the
transferred set); the retention wall refusal; replica-stream ingestion
(hash byte-identity + tenant-fold order-independence pinned);
idempotent re-sync (nothing new, no second conflict); resolution-resume
determinism.

## §8. Rulings ledger — RULED

Letters 173–180 **ruled (a) 2026-08-05 under the standing acceptance
ruling** (each verified against the long-term-best bar; two
cross-spec corrections applied: the conflict shape UNIFIED with stream
10's — ours/theirs slots, one vocabulary; the band moved to
**CXER5050–5069** since the sweep's 4950–4969 proposal was allocated to
stream 10 in the same wave): replica-local streams + ingestion + CAS
reconciliation, re-append refused on three grounds (173);
merge-as-an-entry, the DAG refused with trade-offs, the common-base
rule (174); the ONE Ring-0 conflict value + agreement law + resume
seam (175); bidirectional v1, pairwise reconciliation, fetch/pull
split, additive N-way and peering (176); register-or-refuse retention
+ head-set status + no-topology-in-stream-keys (177); the stream-4
requirements discharged in-wave (178); Ring/naming/band (179); the
corpus program + the demo one-liner (180). Recorded in the campaign
decision log. Spec-edit map: store.md (§6.3 porcelain semantics,
status head-sets, the amended merge sentence), journal.md (ingestion
§, stream-key naming note), cross_stream_coordination.md §4 (the
unified conflict shape — applied), modules/cx.md (cx:merge's conflict
posture aligned to values, #719), consistency/live/bitemporal
cross-refs, stream-20 handoff (shredding a replicated subject reaches
replicas via the same feed).

## §9. Integration map — what `distributed_store` owes each module, and what it refuses

[`composition.md`](../composition.md) §2 states no seam for this module; a seam
is added there first.

## Identity-epoch membership (audit C9)

**ADDITIVE — this stream owns no I1 manifest row and joins no epoch.**
Replication consumes the I1-frozen entry/snapshot preimages UNCHANGED:
objects and entries transfer byte-identical because content addressing
already holds; re-append deliberately assigns new seq/ts/prev-hash (an
entry hash MUST NOT survive re-append — that is the design, not a
migration); head-sets, sync reports, and `[conflict]` values are new
value shapes. This stream adds NO entry form (stream 20's
detached-payload form rode I1; stream 21's reserved `fold-id?` slot
fills with no new epoch) and touches no Tier-1/Tier-2 spelling.
