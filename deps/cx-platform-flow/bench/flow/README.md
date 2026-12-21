# bench/flow — the cx-platform/flow performance and scale step

§9 of [`spec/03-approved/platform/flow.md`](../../spec/03-approved/platform/flow.md)
(**RULED: WF-14**), landed with #1265 W1 packet C. First measurements, the
machine and the binary they came off:
[`ledger/bench_flow_first_measurement_2026_09_04.md`](../../ledger/bench_flow_first_measurement_2026_09_04.md).
Re-measured and re-pinned by **W1-E, the snapshot-anchored reader** (RULED:
1265-PC-2):
[`ledger/bench_flow_w1e_anchored_reader_2026_09_06.md`](../../ledger/bench_flow_w1e_anchored_reader_2026_09_06.md).

```
make bench-flow                     # or: bench/flow/run.sh
CX_FLOW_BENCH_QUIET=1 bench/flow/run.sh
```

**NOT in `TEST_TARGETS`** — see "Why this step is not in `make test`".

## What it measures

| Row | §9 row | Program | W1 (09-04) | W1-E (09-06) | Pinned |
|---|---|---|---|---|---|
| transitions/s, ONE stream (a 20-step run, 42 transitions) | transitions/s on one stream | `throughput.cx` | 14 tr/s | **24 tr/s** | ≥ 8 |
| transitions/s, N streams of 4-step runs, N ∈ {1, 8, 64} | linear scaling across streams | `throughput.cx` | 146 / 133 / 124 tr/s | 160 / 176 / 169 tr/s | ≥ 53 / 58 / 56 |
| `start` → first effect (a one-step run, so the effect and the terminal append are in it) | the runner law's constant | `latency.cx` | 44.2 ms | 50.1 ms | ≤ 150 ms |
| `advance` latency at run length 10 / 1 000 / 10 000 | **flat past the snapshot interval** | `latency.cx` | 27.6 / 1446 ms / n.m. | **24.0 / 10.4 / 10.8 ms** | ≤ 90 / 40 / 45 ms |
| the same, COLD (an un-anchored history, folded from genesis) | reported, never gated | `latency.cx` | — | 8.5 / 1304.9 / 16757.2 ms | — |
| `advance` FLATNESS, length 10 000 ÷ length 1 000 | **W1-E's exit row** | `latency.cx` | — | **1.04×** | ≤ 4× |
| a `map` of 40 / 200 items, `max-parallel` 10 | wall time | `map.cx` | 7.88 s / n.m. | 3.43 s / 36.0 s | ≤ 12 s / ≤ 110 s |
| a `map` of 1 000 items (`CX_FLOW_BENCH_LONG=1`) | §11's row, **reached** | `map.cx` | out of reach | **574 s** | ≤ 1800 s |
| the same maps' **parent-stream cost per item**, at every size | parent cost per child O(1) | `map.cx` | **2 transitions**, **918 bytes** | **2**, 920 / 875 / 868 bytes | ≤ 2 / ≤ 1100 |
| racing advancers, 8 real processes, one effect per step | one effect, no lost transition | `real/racing_advancers.cx` | 1 effect per step | unchanged | asserted |

The mem store, through the real verbs: every row runs a real `start` /
`advance` over real command defs and real journal entries — no test double, no
private entry point.

## Counts and times are different instruments

**The two COUNT rows are the ones §4.12 makes a claim about**, and they are
machine-independent: what the parent stream carries per child is a fixed-size
row — a claim (`cursor=`/`started=`) and a completion (`done=`/`failed=`) —
never the child's own steps, results or effects, which live in the child's own
stream. Those are asserted tight (≤ 2 transitions, ≤ 1100 bytes per item; the
byte figure is whole journal entries, envelopes and hash chain included).

**They also say, in numbers, where §4.12's own prose overshoots.** The spec
says "the parent stream carries O(1) transitions per map"; the measured cost is
**2N + 2** fixed-size transitions for a set of N — one claim and one completion
per item, exactly as the same paragraph's "thereafter only count transitions"
and "each child's terminal transition is a correlated act into the parent"
require. The wave REPORTS that sentence rather than editing approved text
without a ruling; the ledger carries the arithmetic and the options.

The TIME rows are ordinary wall clock. They are pinned at the first measurement
with **3× headroom**, which catches an order-of-magnitude regression and
tolerates a busy laptop.

## Why this step is not in `make test`

`bench/repr` sits in `TEST_TARGETS` because its quantity is a **ratio** of live
bytes — identical under eight saturating CPU burners and on an idle machine.
Half of this step's rows are **durations**, and `make test` runs its targets
under `-j`: a wall-clock floor there reds on a loaded machine rather than on a
regression, which is how a gate stops being believed. So `make bench-flow`
exists as its own target and is run deliberately — before a release, and at
every wave exit of #1265, whose ledger row re-pins what it improved.

The load-insensitive halves are already gated elsewhere: the two COUNT rows are
also asserted as exact numbers in `conformance/platform/flow.cxd`
(`flow-040-map-child-runs` pins the parent's transition and entry counts for a
three-item map), and the racing-advancer count is asserted in
`real/racing_advancers.cx`, which `make real` (in `make check`) runs
(RULED: RS-31, D54c).
When a wave gives this step a ratio-shaped row, that row can join `TEST_TARGETS`
on its own.

## The two W1 findings, and what W1-E did to them

W1's first measurement recorded two findings rather than papering over them.
W1-E is the wave that answers both.

1. **`advance` was not flat in run length.** 27.6 ms at length 10 against
   1446 ms at length 1000 — roughly linear, because `fold-record`'s reader
   read the run's transitions from position 1 on every call, while §4.11 says
   a run of a million transitions is read *from the last snapshot*.
   **ANSWERED.** The snapshot-anchored reader makes the steady-state advance
   10.4 ms at 1 000 and 10.8 ms at 10 000 — a ratio of 1.04, which is the row
   this step now asserts. The COLD column is kept and printed beside it: an
   un-anchored history still costs 16.8 s to read once at 10 000, and that is
   real and worth seeing. 10⁵ is opt-in (`CX_FLOW_BENCH_LONG=1`); 10⁶ is
   still unmeasured.
2. **The map's wall time grew faster than its item count** — 0.57 s at 4
   items, 1.08 s at 10, 2.19 s at 20, 7.88 s at 40, 52.9 s at 100, 290 s at
   200 at W1, because each of the N advances that drive the fan-out re-folded
   the parent's growing stream. **ANSWERED IN PART.** A/B on one binary at
   200 items: 81.4 s with anchoring off against 35.3 s with it on, and §11's
   1 000-item row — out of reach at W1 — now finishes in 574 s and is pinned
   here. The growth is not linear yet (40 → 1 000 is 165× for 25× the items);
   what changed is that the row exists. §9's 10⁵-item row still does not.

Both numbers, the interval sweep behind them, and the two defects fixed in
the W1-E work-in-progress before any of it could be measured are in
[`ledger/bench_flow_w1e_anchored_reader_2026_09_06.md`](../../ledger/bench_flow_w1e_anchored_reader_2026_09_06.md).

## Re-pin protocol

A wave that improves a row edits the floor in `run.sh`'s ratchet block **in the
same commit** that lands the improvement, and records the new number here and
in the #1265 wave row. A floor is never raised without a ruling — the ratchet
is not loosened to accommodate a regression.

Red-proven at landing: `CEIL_MAP_TRANSITIONS_PER_ITEM=1` produces
`FAIL — map parent transitions per item (COUNT) rose to 2 tr, over the pinned
ceiling 1`, RC=1, with every other row still reported.

Red-proven again at W1-E: `CEIL_ADV_FLATNESS=1` produces `FAIL — advance
FLATNESS, 10 000 / 1 000 (W1-E exit) rose to 1.06 x, over the pinned ceiling
1`, RC=1, with every other row still reported — the exit row fails loud when
the advance stops being flat.

## Rows §9 names that are NOT here yet

| §9 row | Why not | Where it lands |
|---|---|---|
| the `file://` substrate and a served store beside `mem://` | `sqlite://` is NOT a store location (`store.md`, cx-platform-store#144) and is not a target; `file://` and the served store are — the step would measure a backend the dev build does not carry | with the durable-profile wave |
| transitions/s at N = 512 streams | 64 already costs ~5 s of interpreter time; 512 would dominate the step without changing what it says | when the per-advance cost drops (finding 1) |
| `advance` at run length 10⁵ / 10⁶ | 10⁵ is opt-in behind `CX_FLOW_BENCH_LONG=1` (the COLD half of that row is the expensive one); 10⁶ is unmeasured | a wave that measures the cold read once and caches it |
| a `map` of 10⁵ items, `max-parallel` 10³ | 1 000 items is 574 s after W1-E; 10⁵ extrapolates to days at this growth | when the map's own growth is linear |
| racing advancers at 64 processes | the `file://` root admits ONE writer + N read-only readers (`journal.md` §3.3, CXER1143); 8 and 64 SIMULTANEOUS writers need a served backend | with the remote-store profile |
| `fleet` over 10⁵ runs | `fleet` is W4 | W4 |
