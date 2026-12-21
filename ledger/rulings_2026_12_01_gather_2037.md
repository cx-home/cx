# Operator decision 2026-12-01 12:23 ET: the commit leader's gather counts its quarter from the last writer back

**Status: RULED (operator, 2026-12-01 12:23 ET, answering the column-engine seat's BAR-ASK of 11:45 ET on https://github.com/cx-home/cx-private/issues/2037). GATHER-2037 (b).**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt` (the line that begins `RULING GATHER-2037 (b) (OPERATOR, 12:23 ET 12-01)`), where the seat read it:

"(b): the gather's quarter is counted from the LAST WRITER BACK (a writer that does not come back still costs one quarter), the whole gather bounded by one flush's time, ceiling 8 ms. CONDITIONS before merge: (1) W=1 and W=16 rate and p99 not worse than store main, measured, same run; (2) the same rows on the x86 box (box-d3), to show the rule holds where a flush is fast — not tuned to box-2's F_FULLFSYNC; (3) the ceiling is a per-store open option (default 8 ms), its trade stated once in store.md §10.1. Land column-engine/2037-gather with those. Write it on the ledger before any commit cites it."

The ask it answers, as the seat wrote it: store.md §10.1 "A leader gathers before it stages" bounds the gather at a quarter of the last flush's time (at most 2 ms) counted from the flush's end; (a) keep the text, or (b) count the quarter from the last writer back, with the whole gather bounded by one flush's time, at most 8 ms.

## GATHER-2037 (b) — the gather's quarter is counted from the last writer back; the whole gather lasts at most one flush's time, at most the store's `gather-max-ms` (8 ms by default)

What was measured before the ask (box-2, native, 64 writers on one journal handle, 64 x 400 appends, one binary with the bound set by hand; https://github.com/cx-home/cx-private/issues/2037#issuecomment-7319515813):

| gather bound | appends/s |
|---|---|
| none | 5,965 / 5,981 |
| a quarter of the flush, at most 2 ms, from the flush's end (store.md §10.1 before this) | 6,229 / 6,653 |
| 3 ms | 7,112 / 7,735 |
| 6 ms | 7,602 / 7,897 |

64 writers stage through one handle in turn, about 3 ms in all; a quarter counted from the flush's end closed the batch at 1.2 ms with 38 of the 64 in it nearly every cycle, the device idle a fifth of each cycle.

Decided:

- The leader waits for the puts and scopes the last flush answered until a quarter of that flush's time (at most 2 ms) has passed with none of them coming back — counted from the flush's end or from the last one that queued or staged, whichever is later.
- The whole gather lasts at most that flush's time, and at most the store's `gather-max-ms` open option: 8 ms by default, a whole number 0 to 1000, `0` never gathers.
- A writer that does not come back costs the others one quarter, as before.

The three conditions stand before the change reaches cx-platform-store main: W=1 and W=16 rate and p99 not worse than main in one run; the same rows on box-d3; the open option with its trade stated in store.md §10.1. The change is cut as cx-platform-store branch `column-engine/2037-gather` (23050f82 test, 8d3c906e; a86968b8 test, e572d60c the option). It closes nothing by itself: https://github.com/cx-home/cx-private/issues/2037 closes on its bar rows.
