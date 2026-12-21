# Deployment sizing — standardized scenarios (t-shirt tiers)

Capacity planning for production-shaped deployments (fabric-serve daemon +
xap host/pump + adapter ingest + interactive clients), anchored to
**measured** bench numbers, not folklore. The scenario parameters are **locked** so every future
`make bench-xap` snapshot compares against the same yardstick; re-derive the
hardware column whenever the measured basis moves, and append a dated row to
the snapshot log at the bottom.

Everything here derives from three groups of facts: the measured basis
(§2), the workload model (§3), and the derivation formulas (§4). Change a
number only by re-measuring (basis) or by an explicit parameter re-lock
(model) — never by editing a conclusion in place.

## §1. Scenario ladder (locked parameters)

One "event" = one durable journal entry (a human intent OR one adapter-
ingested record from an integrated external system). The per-user budget is
the locked modeling constant: **1,000 events/user/day** (≈100 human intents
+ ≈900 adapter events; use the ×3 "adapter-heavy" variant when an
integration fans out raw activity). Tracked entities ≈ 50 per user. Seed
corpus (initial backfill from an external system of record) ≈ 20 events per
entity (measured reference world: 400 entities → ~7,000 events).

| Tier | Users | Entities | Events/day | Peak sustained | Seed backfill | 30-day live set | `hot=` (30d) |
|---|---|---|---|---|---|---|---|
| **S** (pilot team) | 10 | 500 | 10k | ~2/s | 10k events | 300k events | 300,000 |
| **M** (department) | 50 | 2,500 | 50k | ~9/s | 50k | 1.5M | 1,500,000 |
| **L** (org) | 250 | 12,500 | 250k | ~44/s | 250k | 7.5M | 7,500,000 |
| **XL** (enterprise) | 1,000 | 50,000 | 1M | ~175/s | 1M | 30M | 30,000,000 |

Peak factor: daily volume concentrated into an 8-hour workday (×3) with
burst clustering (×5) → **peak eps ≈ events/day × 15 / 86,400**.

The **live set** is the journal window the daemon keeps hot (in the store's
in-memory object graph). 30 days is the default retention lock; it is a
POLICY parameter, not a platform limit — recalibrate when deployment
age-access telemetry lands (#606 thread).

**The `hot=` column is the primary cost dial** (#636 retention, shipped): it
is the per-stream entry window a `[retention [stream name=… hot=N …]]` policy
keeps live, and everything below scales with it — RSS ≈ 3× the hot set's
on-disk size + ~30MB, boot ≈ O(hot) load + O(suffix) replay, per-op cost
tracks the hot window rather than lifetime volume. The values above are
`events/day × 30`; **divide the window, divide the memory** — a deployment
that only needs 7 days of hot history sets `hot=` to a quarter of the tier
value and pays a quarter of the RAM. History that falls out of the window is
not lost: it seals into a segment the retention policy archives (or drops
with its chain anchor retained), reachable through the segment index.

## §2. Measured basis (2026-07-24, macOS arm64 M-series, dev build, post-#603/#613/#620/#624/#625/#627/#628)

| Metric | Value | Source |
|---|---|---|
| Durable publish, embedded file journal | p50 **2.5ms** flat vs journal size (avg 2.5–14ms incl. amortized tier folds); p99 25ms | commit-latency rows; #603 sweep at 0/2k/8k entries |
| Embedded ingest (source pump → fold → journal) | **1,141 events/s** (K=500, boot incl.) | ingest embedded row |
| Remote (xsp daemon) receive+fold, steady | **642/s** ≈ 1.8× embedded | #617 K=2000 split |
| Remote + journal write-back, steady | **266/s** (≈70ms per 32-event publish-batch; #617 open) | #617 K=2000 split |
| Boot replay, 500 entries | full **165ms** / checkpointed **28ms** | boot-replay rows |
| Render | warm **~190µs**, cold ~8.7ms; SSE deltas coalesced 25ms | render-cost row |
| Idle daemon CPU (3 live idle subscribers, 8k store) | **0.0%** | #603 idle rig |
| On-disk journal | **~2KB/event** (band 0.6–2KB; 8k events ≈ 16MB incl. tier folds) | seeded stores; reference world 7k ≈ 8.7MB |
| RSS, journal open | **~3× live on-disk size + ~30MB** fixed (marginal ~6KB/event) | RSS probe: empty 27MB; 2k/3.9MB→99MB; 8k/15.8MB→136MB |
| Crash consistency | kill-at-any-point 0/40 corrupt; fsync'd receipts | #624 harness |

Platform notes that shape the math:

- **Memory, not CPU, is the binding constraint.** The store holds the live
  object graph in RAM; CPU idles at 0% and warm renders are µs-scale.
- Journal appends serialize **per stream** (independent per-stream commit
  locks) — per-team/region streams shard write throughput for free.
- Bulk import should ride `publish-batch` / bundled entries (a reference
  boot feed bundled 25 lifecycles/entry: 7k events → 16 entries,
  12min → 20s).
- macOS `fsync(2)` flushes to the drive cache; on Linux NVMe expect real
  per-commit fsync ~0.1–2ms — group commit amortizes it per batch, so the
  throughput picture holds (single-stream sequential floor ~150–400
  commits/s, far above per-stream need at every tier).
- Tier-folds rewrite each object O(log N) times over its life → disk WRITE
  volume ≈ 10–15× data volume/year. Capacity math below already uses data
  volume; endurance is a non-issue for NVMe at these scales.

## §3. What each tier demands of the platform

| Tier | Peak eps vs measured | Required platform posture |
|---|---|---|
| S | 2/s vs 266/s (>100× headroom) | Today's platform as-is. Checkpoints optional (boot is sub-second). |
| M | 9/s (30×) | Checkpoints on (boot); single stream fine. |
| L | 44/s (6×) | Checkpoints **required**; per-team streams recommended; a retention/archival policy required (live set 7.5M events ≈ 15GB disk / ~45GB RAM). |
| XL | 175/s (1.5× — thin) | #617 closed (write-back cadence) **or** ≥4-way stream sharding; adapter ingest batched; retention enforced; **lazy/partitioned store load** (see boot row) or multi-node sharding by team. |

Boot time scales with live-set load (~16MB/s measured on the small end):
S seconds, M ~3min, L ~15min, XL ~1h on one node — checkpointed FOLD replay
is already O(suffix), but the store's object-graph load is O(live set).
That, plus RAM ≈ 3× live set, is why L/XL want either an enforced retention
window or the lazy segment-load work before production.

## §4. Derivations

- peak eps = events/day × 15 / 86,400
- disk/year = events/day × 365 × 2KB
- live disk = events/day × retention_days × 2KB
- RAM (daemon) = 3 × live disk + 30MB; add OS/page-cache headroom ×1.5
- seed backfill wall-clock = seed_events / 266 (worst case, unbatched) —
  always bundle imports: bundled ≈ minutes at any tier
- boot = live disk / 16MB/s (+ checkpointed fold suffix, negligible)

## §5. Hardware t-shirts (single-node, Linux NVMe, whole stack co-located)

| Tier | vCPU | RAM | NVMe | Yearly disk growth | Boot (30d live) | Notes |
|---|---|---|---|---|---|---|
| **S** | 2 | **8GB** | 100GB | ~7GB | seconds | any small VM; dev laptop class |
| **M** | 4 | **16GB** | 250GB | ~37GB | ~3min | one modest instance |
| **L** | 8 | **64GB** | 1TB | ~180GB | ~15min | retention policy + per-team streams |
| **XL** | 16 | **192–256GB** | 2–4TB | ~730GB | ~1h → unacceptable: needs lazy load or sharding | prefer 2–4 nodes sharded by team (each node = an L) once multi-node lands |

Interactive serving never drives the sizing: 1 SSE fd per user, warm
renders ~190µs, deltas coalesced — 1,000 concurrent users is trivial for
one node.

## §6. Re-measurement procedure

1. `make bench-xap` (K=500) — commit-latency, boot-replay, render, embedded
   + remote ingest rows.
2. Steady-state remote split (K=2000, boot amortized): the #617 comment of
   2026-07-24 documents the exact daemon/seed/run commands.
3. RSS probe: open a seeded journal, `ps -o rss=` after settle, at 2k and
   8k entries; record marginal KB/event.
4. Append a row to §7 with the date, commit, and any basis metric that
   moved; re-derive §5 only from §4 — never edit conclusions directly.

## §7. Snapshot log

| Date | Commit | Publish p50 | Embedded ingest | Remote steady (recv / +journal) | RSS marginal | Notes |
|---|---|---|---|---|---|---|
| 2026-07-24 | c210c544 | 2.5ms (flat vs N) | 1,141/s | 642/s / 266/s | ~6KB/event (3× disk) | first standardized snapshot; #617 open (write-back cadence) |
| 2026-10-08 | 4c719a4 | — | — | — | — | cx-private#1837 boot at 10^6: a `notes` feature, 10^6 `create` commits over 100 identities through `[$xap:run]` with a `file://` journal, `checkpoint-every: 4096`, `rotate-every: 65536` (seed 10,407 s wall, peak footprint 5.5 GB). A fresh process booting it and answering `[$count [$xap:state $rt "/note"]]` (= 100): **0.34 s wall, 0.27 s user, peak footprint 204 MB** — the checkpoint plus the hot window, whatever the stream's age. Unrotated, the same 10^6 appends as one `file://` journal store: `[$store:open]` 40.2 s / 6.5 GB footprint with the refs checkpoint alone (store fa69337), 2.9 s user / 0.76 GB after cx-platform-store#15 (cold refs, lineage seal, block CRCs; packs written before the stamped-pack flags) |
| 2026-10-08 | store 168580f | — | — | — | — | cx-platform-store#15 at 10^6, unrotated: one `file://` journal store holding 10^6 `[$journal:append]`s over 100 identities (one writer, 10,354 s; its own footprint is cx-platform-store#16), opened by a fresh process: **0.28 s wall, 0.26 s user, peak footprint 24 MB** (40,000 appends: 0.02 s / 11 MB; 200,000: 0.08 s / 12.7 MB). The refs are a stack of levels over a cold base, the lineage seals in segments, cold images are CRC-checked in 4 KiB blocks on first touch, and a stamped pack opens with its footer as a view; against 40.2 s / 6.5 GB for the same history before #15 |
