# Dispatcher decision 2026-12-08 02:08 ET: a sync run's bytes= counts its records' canonical bytes

**Status: RULED (dispatcher, DECIDE-1, 2026-12-08 02:08 ET).** This answers pc56-w4's BAR-ASK of 01:58 ET on cx-platform-connector#75. The judge, design-connector45f, concurred at 01:58 with three conditions. The dispatcher did not object within the ten minutes, so under DECIDE-1 (operator ruling, 01:24 ET) the recommendation became the decision at 02:08.

## The question

sync.md §4.4 (the capture-run `bytes=`) and §8 (the 1 GiB per-run bound, CXER6407 carrying `bytes=`) did not say what is counted, and no test pinned a computed value. sync.cx summed the canonical text of each PAGE element. That sum included the printer's layout: 12,000 six-field records read 2,002,860 bytes against 1,810,200 for the records themselves, +10.6 %. It also canonicalized every record a second time, about 120 ms of the 12k row.

## BYTES-75: what is decided

- A run's byte total is the sum, over every record the run read, of that record's canonical bytes. These are the bytes that §2.5's address hashes and §8's 16 MiB per-record bound already measure. The layout of the page that carried the records is never counted.
- The same sentence goes in §4.4 (capture-run `bytes=`) and under the §8 table (the run bound and CXER6407 `bytes=`), in one spec-only commit.
- Red-first cases: sync-l55-015 (bytes= is the canonical sum of known records) and sync-l55-016 (a bound one under the total refuses CXER6407 naming bytes= and appends nothing; a bound equal to the total completes).
- Everything else is byte-identical: sync.cxd WHOLE gives the trunk's set.

Carried on cx-platform-connector `pc56-w4/run-bytes` (17557f4 spec-only < 7abec50 test < 197dee7 feat). Commits cite `RULED: BYTES-75`. The decision closes nothing by itself. cx-platform-connector#75 closes on its BAR READ (the APPLES-75 row).
