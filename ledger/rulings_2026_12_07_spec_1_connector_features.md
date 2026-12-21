# Operator decision 2026-12-07 23:37 ET: five connector features join the release, each with its spec sentence

**Status: RULED (operator, 2026-12-07 23:37 ET), answering the connector design seat's (design-connector45c) BAR-ASK of 23:26 ET, items 3 to 7, which the dispatcher put to him as one lettered decision. The answer was '2a': all five. It follows HOLD-1 (operator, 2026-12-07 23:24 ET), under which the release waits for these features and no connector issue moves to a later milestone.**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, from the line that begins `RULING (OPERATOR) 23:37 ET` of 2026-12-07, where the seats read it:

"SPEC-1 — asked 'new spec text for five connector features: (1) a kind=db write verb takes a page of rows in one transaction (61); (2) auth=refresh-token + one re-mint and re-send on a 401 invalid_token + connector:token {force: true} (64, 72); (3) three http paging styles next-url / body-cursor / header-cursor (71); (4) [resume at=] on every walked page, walk / walk-each take {from:} (66); (5) the pace= opt (70, DESIGN-70): a) all five, b) all but the ones you name, c) none' he said '2a'. So: all five are APPROVED as designed in TABLE 2 23:26 (BAR-ASK SPEC-1 items 3-7)."

Not approved and not asked: a journal append-many verb, and sql exec over a sequence of parameter rows. cx-platform-connector#75 goes by the journal's existing per-append durability levels instead: each delta at `none` plus one `full` commit a run. cx-platform-db#18 is measured first.

## SPEC-1 — the five features, as designed

Each item is a sentence in `spec/03-approved/platform/connector.md` of cx-platform-connector, together with its cases. A commit that carries one cites `RULED: SPEC-1 (<n>)`, where n is the item's number below.

**(1) A kind=db write verb takes a page of rows (https://github.com/cx-home/cx-platform-connector/issues/61).** A kind=db verb with `op=write` accepts a sequence of rows in one call. The rows are written in ONE transaction on the link, all or none, and the answer is one receipt per row in order. When a row fails, the transaction rolls back and the answer is that row's err, with its index. Today the kit opens one transaction per call (§3.8, the transaction that `open-link` begins and `perform` commits), so 10,000 records are 10,000 commits. Cases: 10,000 rows in pages of 200 on sqlite and Postgres, 50 commits, every row present; a failing row in page 3 leaves pages 1 and 2 committed and nothing of page 3; the time and peak-memory row against Python's executemany at the same commit count.

**(2) auth=refresh-token; one re-mint on a 401 invalid_token; a forced mint (https://github.com/cx-home/cx-platform-connector/issues/64, https://github.com/cx-home/cx-platform-connector/issues/72).** §2.5 gains `refresh-token`. It mints through `oidc:refresh` from a bound refresh token. When the vendor rotates the refresh token, the new one is written back to the deployment's secret binding BEFORE the new access token is used, so a crash never loses the only valid refresh token. For every minting scheme (`client-credentials`, `jwt-bearer`, `refresh-token`), a 401 whose `WWW-Authenticate` names `error=invalid_token` drops the cached token, mints once, and sends that attempt again once. That re-send is not charged to `[retry]`. A second 401 refuses `CXER6313`, naming the status, and the err never reads as a spent budget. `connector:token` takes `{force: true}` and mints now. Cases: the vendor invalidates the token at page 13 of 60, and the walk reads 60 pages with 2 mints; a second 401 is refused; 30-minute tokens over a two-hour mock clock with rotation on every mint; a kill between rotation and use resumes with the stored token.

**(3) Three http paging styles (https://github.com/cx-home/cx-platform-connector/issues/71).** §2.2's http row gains three styles:
- `next-url`: `path=` names a body field that holds the next page's URL or path. The walk refuses `CXER6320` when that URL leaves the gateway's origin.
- `body-cursor`: `path=` names the response's cursor and `into=` names the pointer in the request body where it goes, for POST verbs.
- `header-cursor`: `header=` names the response header that carries the cursor and `param=` names the query parameter it goes into.

The stop rule is unchanged. Cases are the vendor shapes the sample connector met (Salesforce `nextRecordsUrl`, Microsoft Graph `@odata.nextLink`, Gong's POST-body cursor, Salesforce Bulk 2.0's `Sforce-Locator` header), 12,000 records each, none handed to the callback twice.

**(4) A resume point on every walked page (https://github.com/cx-home/cx-platform-connector/issues/66).** Every page that `walk` or `walk-each` yields carries `[resume at=<opaque>]`: the state of the next request, for every style (cursor value, offset, page number, link URL, db key). `walk` and `walk-each` take `{from: <resume>}` to start there. The value's shape is the one DESIGN-70 §4.6 fixes (https://github.com/cx-home/cx-platform-connector/issues/70#issuecomment-7505843620). Case: kill at page 20 of 60 for each style (cursor, offset, page, link, db), then resume from the last committed page's value. The walk reads 40 pages, re-reads 0 and hands 0 twice.

**(5) The pace= opt (https://github.com/cx-home/cx-platform-connector/issues/70).** `run`, `walk` and `walk-each` take `pace` (§6.4): the most this one call may spend waiting for the deployment's budget windows in total. When it is absent or `0s`, today's refusal is unchanged. The waiting is the evaluator's, through the shipped `[?retry]` directive with `delay=` taken from the refusal's `retry-after=`. The kit keeps no sleep and no token bucket of its own. The design and its cases are DESIGN-70 and its amendment 1 (https://github.com/cx-home/cx-platform-connector/issues/70#issuecomment-7505843620, https://github.com/cx-home/cx-platform-connector/issues/70#issuecomment-7505875025).

This ruling closes nothing by itself. Each issue closes on its own cases and its BAR READ.
