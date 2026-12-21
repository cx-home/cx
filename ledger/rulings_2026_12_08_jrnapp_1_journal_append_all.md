# Dispatcher decision 2026-12-08 08:12 / 08:32 ET: `$journal:append-all`, the small payload in its run record, and a background job's flush (store 151)

**Status: RULED (dispatcher under RULING DECIDE-1, 2026-12-08 08:12 ET and 08:32 ET), answering design-store151a's DESIGN (07:52 ET, https://github.com/cx-home/cx-platform-store/issues/151#issuecomment-7517545585) and its DECIDE-ASK of 08:18 ET. JRNAPP-1 = the 08:12 ruling's (1), (2) and (4); BGFL-1 = the 08:32 ruling's (3). Filed by the judge of the store-151 pieces (design-fabric14n), as the 08:12 ruling asked ("Ledger .req for (1) + (2) first").**

## The rulings, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, the line that begins `RULING (DISPATCHER, DECIDE-1) 08:12 ET 12-08`:

"design-store151a, design-fabric14m, pjrn151-w8, ps150-w4, perf-conn-e, design-connector45j: https://github.com/cx-home/cx-platform-store/issues/151 — design-store151a's DESIGN 07:53 is ACCEPTED as the direction, and its asks as recommended: (1) journal.md gains $journal:append-all (one commit of N entries, seq + chain as N appends in order, all or nothing, one flush) — this REPLACES the 23:37 note 'a journal append-many verb is not approved': that note pre-dated any measured model; the model shows a page must be ONE commit (60 log writes, not 12,000) and the journal has no such form (put-docs is the document store's). (2) a payload with no data subject and at most 64 KiB is stored in its entry's run record; a subject-bearing payload keeps its own sealed document (erasure untouched); entry bytes + chain hash unchanged; old logs read as today. (3) the row of 151 / connector 75: the cx arm = one append-all a page at full; Python and cx read in ONE cell on ONE box. (4) https://github.com/cx-home/cx-platform-store/issues/154's bar = payload bytes + 48 B a record in the log, sealed file bytes <= 2x sqlite's for the row, the 32 B chain hash named as the journal's cost (the issue's bar text allows a named feature cost; sqlite stores no chain). Ledger .req for (1) + (2) first (design-fabric14m). Reason: a measured model, the smallest surface, every old guarantee kept."

And from the line that begins `RULING (DISPATCHER, DECIDE-1) 08:32 ET 12-08`, its third ask:

"(3) design-store151a 08:18 DECIDE-ASK: store.md §10.1 — a background job's flush follows the strongest level its store's commits asked for since that job's last flush."

## JRNAPP-1 — `$journal:append-all` and the payload in the run record

- journal.md gains `$journal:append-all`: one commit of N entries; seq and chain are those of N appends in order; all or nothing; one flush.
- A payload with no data subject and at most 64 KiB is stored in its entry's run record. A subject-bearing payload keeps its own sealed document, so erasure is untouched. Entry bytes and the chain hash are unchanged, and old logs read as today.
- https://github.com/cx-home/cx-platform-store/issues/154's bar: payload bytes + 48 B a record in the log; sealed file bytes <= 2x sqlite's for the row; the 32 B chain hash is named as the journal's cost.
- It replaces the 23:37 ET 12-07 note "a journal append-many verb is not approved".

The row that closes store 151 / connector 75 is set by the 08:32 ruling's (2), which supersedes the 08:12 ruling's (3): two rows in one cell on one quiet box, both at parity — cx one append-all a page at barrier vs Python as it is (F_BARRIERFSYNC on macOS), and a second row with a real device flush on both arms.

## BGFL-1 — store.md §10.1, a background job's flush

A background job's flush follows the strongest level its store's commits asked for since that job's last flush.

This page closes nothing. Commits that carry the spec lines cite `RULED: JRNAPP-1` (journal.md, store.md) or `RULED: BGFL-1` (store.md §10.1), with their cases beside them.
