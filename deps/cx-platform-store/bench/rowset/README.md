# bench/rowset — row-set workload regression guards

Guards the three algorithmic fixes from the 2026-08-28 row-set performance
campaign (CSV rows → per-row regex projection, group-by, multi-key
order-by):

- **#1080** — `re:` ops compiled the RE2 program once per MATCH iteration
  (k matches = k+1 compiles). Fixed: one cache-hit per op via the shim's
  process-wide compiled-handle LRU (`vcx/cx/regex_re2_cache.v`) + the
  span-direct replace path.
- **#1081** — `[order-by]` used an O(n²) insertion sort, and each chained
  clause was a separate full re-sort. Fixed: stable bottom-up merge sort;
  consecutive clauses collapse into one multi-key sort (last clause =
  primary — the sequential-stable-sort equivalence, pinned by
  `program-for-order-014/015` in `conformance/code.cxd`).
- **#1082** — `[group-by]` partitioned by linear `nodes_equal` scan over
  all keys, O(n·k). Fixed: hash-assisted partition for type-strict scalar
  keys, degrading to the structural scan on any exotic key
  (decimal/bigint/sequence/element — pinned by `program-for-group-015/016`).

- **#1250** (RULED 1250-b) — an ordinary in-evaluator `[?for]` never saw the
  σ-placement pass, so a filter written after a generator it does not need
  paid the whole late-filtered product (`code.md` §7.2). Fixed:
  `eval_for_comp` runs the same `planar_place_filters` the planar consumers
  run, gated by the same `planar_established_total`. Guarded as the ratio of
  the late spelling to the hand-hoisted one at n = 1k / 4k / 16k — bounded at
  4×, against ~20× unplaced and ~1× placed
  (`ledger/rulings_2026_09_17_totality_audit_1250.md`).

`guard.cx` asserts **in-run scaling ratios**, never absolute times, so it
holds on loaded machines: same-length subjects with 0 vs 200 regex matches,
and 1000→8000-row (8×) growth for sort and group. Bounds sit ~2× above the
fixed behavior's measured ceiling and far below the defect signatures
(135× / ~64× / ~20×). Measured at landing (3 runs, darwin-arm64):
re 11.2±0.1 / 1.5, sort 10.0±0.3, group 15.7±0.2 — bounds 25 / 5 / 24 / 24.

Run:

```
./run.sh            # or: cx --allow-clock bench/rowset/guard.cx
```

Exit 0 = all guards green; a violated bound produces a failed `[guard]`
wrapped in an `[err]`, which propagates and exits 1 (red-proven at
landing by tightening a bound to 1.0).

Absolute reference numbers (quiet darwin-arm64, 2026-08-28, post-fix):
`re:replace` ~6µs/call at 0 matches and ~8µs at 8 matches (was 19/78µs);
n=4000 single-key order-by ~13ms total of which ~2.4ms is the plain
comprehension floor (was 101ms); n=2000 distinct-key group-by ~3-9ms (was
43ms); n=8000 group ~24ms (the old scan would be ~170ms+).
