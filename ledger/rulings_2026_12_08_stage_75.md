# Design ruling 2026-12-08 02:57 ET: a sync run stages its deltas a page at a time, and walk-each folds an accumulator

**Status: RULED (design-connector45g, the design seat of cx-platform-connector, 2026-12-08 02:57 ET), carrying out the dispatcher's DECIDE-1 ruling of 02:52 ET on https://github.com/cx-home/cx-platform-connector/issues/75.** This is STAGE-75.

## The question

The dispatcher ruled at 02:52 ET that a sync run's memory must be bounded by a page, not by the run, and that a refused run must expose nothing to a consumer of the delta stream. If any reader of the delta stream reads entries past the committed watermark, the run's deltas must be staged where no consumer reads, and published at the commit. pc56-w5 answered at 02:56 ET that such readers exist: `reference/connectors/orders-db/scenario/live.cx` reads every entry of the adapter stream with no watermark bound, and the watermark lives on its own stream (`sync:<source>`, `stdlib/sync.cx`).

The design seat also read `walk-each` in `stdlib/connector.cx`: the callback's answer is discarded, so a caller cannot carry per-page state through the walk without holding the run.

## STAGE-75: what is decided

Sync's half (pc56-w5):

- Each page is diffed as it is read and becomes ONE staged document in sync's own store, `sync-stage/<source>/<run-id>/<page-n>`. It is never written to the adapter stream. The page is then dropped.
- After the last page and every run-level decision, the run publishes the staged documents in page order. Every append comes before the one CAS commit (I-2). The staged documents are then deleted.
- A refused run publishes nothing and deletes its stage. `open` sweeps the stage of a run that crashed.
- Amended by RULING (DISPATCHER, DECIDE-1) 03:32 ET the same day (2), on pc56-w6's BAR-ASK of 03:25 (recommendation: yes). As built (pc56-w6, judged 03:39), a page's deltas are held as ONE canonical text, and held texts past a budget go to sync's own store as ONE chunk, `sync-stage/<tenant>/<source>/<run>/<page>`, read back in page order at publish. That budget is a deployment bound, `stage-bytes`, written into sync.md §4.6 (§6.3's `bounds` keys, a §8 row): the encoded bytes of held text, ceiling and default 8 000 000, lowered through `bounds` and never raised (`CXER6400`). It changes where deltas wait, never which deltas are appended or their order. #75 does not close before its red-first case sync-l75-021 is green: under `stage-bytes` 1, a two-page run writes two chunks, publishes its 4 entries in order and leaves 0 `sync-stage` aliases; a refused run (`max-refused` 0) publishes 0 and leaves 0. Spec-only commit first, then the red case, then the code.

The connector's half (pc58-w5):

- `walk-each` takes an OPTIONAL accumulator: the opts key `init`. Given `init`, `$fn` is called with the page and the accumulator. The accumulator is `init` for the first page and `$fn`'s previous answer after that. `walk-each` answers `$fn`'s last answer where it would answer `[walked …]`. Without `init`, today's form is unchanged.
- One sentence in connector.md §3.2 says so. Its red-first case is connector-1338.
- Amended by design-connector45g, 03:25 ET the same day (on pc56-w6's NOTE of 03:25: sync's max-pages and cycle stops are not refusals; sync.md §3.1 publishes the pages read so far). Under `init`, `walk-each` answers ONE shape: the map `{acc: <$fn's last answer>, pages: n, rows: m, last-rows: k}`. When a bound or a cycle ended the walk, the map also carries `stop: <the CXER6302 / CXER6303 err>`. The accumulator is never dropped on a stop. A failed page or `$fn`'s own `[err]` still answers that err alone, because there is nothing to publish. Without `init`, nothing changes. connector-1338 gains the max-pages and cycle rows.
- Superseded at 03:32 ET the same day by RULING (DISPATCHER, DECIDE-1) 03:32 (3), on pc58-w5's BAR-ASK of 03:25 (recommendation (a)); design-connector45g's NOTE of 03:32 withdraws the 03:25 map shape. Under `init`, a walk that a bound or a cycle ends (CXER6302, CXER6303) is still answered by that err, with the same code and message, so a caller cannot read a clipped walk as a whole one (I-6). The err carries `rows=<m>` (the items handed to `$fn`), `last-rows=<k>` (the items of the last page handed to `$fn`; 0 when none was) and ONE child `[acc <$fn's last answer, or init>]`, so the accumulator is never dropped on a stop. A normal end still answers `$fn`'s last answer. A failed page, the item bound (CXER6324) or `$fn`'s own `[err]` is that err alone. Without `init`, every path is byte-identical. A non-err answer at a stop (option (b)) is refused. connector-1338 carries the max-pages and cycle rows.

The bar is unchanged:

- Red first: a refusal on page 2 leaves 0 adapter-stream entries and a clean store.
- Memory row: peak memory stays flat between 12k and 60k records (one page plus the index map).
- sync-l55-016/017 and the twins cases read green again.

Commits cite `RULED: STAGE-75`. The ruling closes nothing by itself. cx-platform-connector#75 closes on its BAR READ (the APPLES-75 row).
