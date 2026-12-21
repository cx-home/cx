# Operator decision 2026-12-08 00:27 ET: the connector's CXER6307 symbol is renamed E_CONNECTOR_REFUSED; the wire code stays

**Status: RULED (operator, 2026-12-08 00:27 ET), answering the connector design seat's (design-connector45d) BAR-ASK of 23:53 ET 2026-12-07, which the dispatcher put to him as one lettered decision. The answer was 'a) Rename'. It follows HOLD-1 (operator, 2026-12-07 23:24 ET) and SPEC-1 (operator, 2026-12-07 23:37 ET), under which https://github.com/cx-home/cx-platform-connector/issues/64 is in the release.**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, from the line that begins `RULING (OPERATOR) 00:27 ET 12-08`, where the seats read it:

"SPEC-2 — asked 'issue 64: a remote 401 or 500 reads E_CONNECTOR_BUDGET_EXHAUSTED today: a) rename the symbol to E_CONNECTOR_REFUSED, the code CXER6307 stays; b) a new code for remote failures, about 73 test cases move; c) no change' he said 'a) Rename'. So: SPEC-2 (a) as design-connector45d wrote it 23:53 (1 spec row + 4 kit sites + 6 reference strings + the README line; wire code unchanged)."

## Why it was asked

`spec/03-approved/platform/connector.md` of cx-platform-connector registers `CXER6307` in §9 as `E_CONNECTOR_BUDGET_EXHAUSTED`, meaning "the vendor or the tenant window refuses". But §3.3 and the classification table of every kind (db, graphql, soap, sftp, ftp, ws, imap, smtp, kafka) give `CXER6307` to every failure the remote system answers: a 401, a 500, a SQL constraint violation, a SOAP fault. The kit starts each message with the registered symbol, so a 401 read "E_CONNECTOR_BUDGET_EXHAUSTED: the remote system answered 401". The seat checked this in the spec and the kit on the connector trunk `31d6766` before asking.

## SPEC-2 (a) — what changes

The wire code `CXER6307` does not change, so no test case that asserts the code moves.

- **The spec row.** §9's row for `CXER6307` names `E_CONNECTOR_REFUSED`, meaning "the remote system answered a failure that §3.3 or the kind's table classifies, or the vendor or the tenant window refused; it carries `status=` or `retry-after=`, and `scope=`".
- **The kit.** The four places in `stdlib/connector.cx` that write the symbol write `E_CONNECTOR_REFUSED`.
- **The references.** The six reference strings (the crm-rest and order-pipeline tests and their expected transcripts) and the line in `reference/connectors/README.md` that names the symbol.

The spec sentence is the writer's own spec-only commit and comes first. The kit and reference rename follows it in a second commit. Both commits cite `RULED: SPEC-2 (a)`. The writer is pc63-w1's successor, and the commits are held on the branch `pc63-w1/code-word-a2`.

Not chosen: (b) a new code for remote failures, with `CXER6307` kept for budget windows only. That would move about 73 test cases and every kind's classification table in a held release. Also not chosen: (c) no change, which keeps the wrong name on every remote failure.

This ruling closes nothing by itself. The code half of https://github.com/cx-home/cx-platform-connector/issues/64 closes on its own case, where a 401's message names the 401 and never reads as a spent budget, and on its BAR READ.
