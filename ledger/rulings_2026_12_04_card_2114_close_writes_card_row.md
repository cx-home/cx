# RULED: CARD-2114 — a close on a measured bar writes its row to the report card

**Status: a landed rule, recorded here 2026-12-14 by merge-512; it is not a new decision.** The id `CARD-2114` is cited in two commit subjects on `release/0.18`, both landed by TRAIN 511 (`109056200`):

- `c1d67ce73` card: st199 served run footprint an entry (https://github.com/cx-home/cx-platform-store/issues/199) (RULED: CARD-2114)
- `403d4d0f5` card: st200 staged blobs put get delete (https://github.com/cx-home/cx-platform-store/issues/200) (RULED: CARD-2114)

Neither commit had a page behind the id. `make ledger-index-check` refused TRAIN 512 on 74468291b for that reason. The check reads `release/0.18`, which held these two subjects only after TRAIN 511 landed. This page gives the id its page. The rule it points to is the one below.

## Where the rule comes from

https://github.com/cx-home/cx-private/issues/2114, "Report card: a close on a measured bar writes its row to the card". It was designed by its seat of record, card-rows1a, as DESIGN-2114 (2026-12-04 04:24 UTC on the issue). It was built on branch `card-rows1a/2114-rows` and landed in two steps:

- TRAIN 419: card2114b `3845ed2f3`, merged `12528c734`.
- TRAIN 421: card2114c `830450faa`, merged `b6e69f64e`.

The issue was closed on release/0.18 `3c374e7e9` with close-check OK on 2026-12-04 at 13:34 UTC.

## The rule

The issue's done-when 1: a bar read that closes an issue writes its row or rows into the card's source, `docs-src/site/report-card.cxd`, in the same step as the close. `make close-check` refuses a close whose bar read is a measured number and has no current card row citing that read (run, box, build sha, log path).

A card commit that adds a row for such a close cites `CARD-2114` as the rule it follows. It is not citing an operator ruling, and no operator ruling with this id exists.
