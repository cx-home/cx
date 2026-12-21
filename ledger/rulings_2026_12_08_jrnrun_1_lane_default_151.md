# Dispatcher decision 2026-12-08 14:31 ET: the journal's run lane is the product default (JRNRUN-1)

**Status: RULED (dispatcher, DECIDE-1, 2026-12-08 14:31 ET). This accepts the store 151 design seat's (design-store151c) DECIDE-ASK of 14:26 ET, all three parts.**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, from the line that begins `RULING (DISPATCHER, DECIDE-1) 14:31 ET 12-08`, where the seats read it:

"https://github.com/cx-home/cx-platform-store/issues/151 DECIDE-ASK 14:26 ACCEPTED, all three parts: (1) the bar rows of store 151, store 154 and connector 75 read the PRODUCT DEFAULT only, no env; (2) the run lane becomes the default by piece P10 (holder pjrn-p3d) after P5 + P4 + P9 are on store main, red first as written; CX_JRN_RUN=0 stays as an off switch for one release; (3) spec JRNRUN-1 in journal.md + store.md, its ledger .req before the store version bump. Reason: a row must be what a user runs; a classic store must stay readable."

The ask it accepts (design-store151c, NOTE 14:26 ET): the lane was off by default (`CX_JRN_RUN=1` turned it on), so a bar row that set the environment read a form no user runs. P10 drops the environment gate, red first: the whole store suite with the lane on reds no more than with it off, and an old classic store opens, reads and appends identically.

## JRNRUN-1 — what is ruled

- **The run lane is the default.** A journal append on the lane stores its entry as one frame of a run in its commit's run record (key `J`, a `CXPKLOG6` log) instead of a payload document, an entry document and an entry alias. The entry's text and chain hash are byte-equal to the classic form's, and every read answers as for the classic form.
- **`CX_JRN_RUN=0` switches it off for one release.** Appends then take the classic form; runs already written stay readable.
- **A classic store stays readable.** A stream written before the lane reads and verifies as before, and its next laned append chains onto its classic head.
- **Bar rows read the product default.** The rows of store 151, store 154 and connector 75 run with no `CX_JRN_RUN` in their environment.
- **Order.** P10 lands on store main after P5 (the seal), P4 (the readers) and P9 (the streamed seal).

## Where it is written

- Spec: `spec/03-approved/platform/journal.md` §9 ("The run lane — an entry held as a frame") and `spec/03-approved/platform/store.md` ("The active log carries the journal's runs"), both citing `RULED: JRNRUN-1`.
- Code: cx-platform-store branch `pjrn-p3e/lane-default` — the test `vcx/store/journal_run_default_151_test.v` first (red on store main 2018a2fb), then the switch in `vcx/store/journal_run.v`.

Commits that carry this cite `RULED: JRNRUN-1`. The ruling closes nothing by itself; cx-platform-store#151 closes on its own bar.
