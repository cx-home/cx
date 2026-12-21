# Operator decision 2026-12-08 01:17 ET: a connector run's audit records are flushed in groups

**Status: RULED (operator, 2026-12-08 01:17 ET). This answers the connector design seat's (design-connector45e) BAR-ASK of 00:54 ET, which the dispatcher put to him as one lettered decision. The answer was 'a'.**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, from the line that begins `RULING (OPERATOR) 01:17 ET 12-08`, where the seats read it:

"AUDIT-FLUSH — asked 'issue 55: 7.4-8.8 ms a publish with the audit record flushed to the device each time, 1.74 ms with no flush: a) audit records flush in groups (at the run's end, or every N records, or every 10 ms); a crash loses only the unflushed audit tail, never data; one new spec line; b) keep one full flush per record' he said 'a) Group flush'. So: BAR-ASK design-connector45e 00:54 (a) is APPROVED as written (connector.md §4.4 + journal.md; journal:open gains the durability key)."

## The measurement it rests on

pc47-p1xd's read for https://github.com/cx-home/cx-platform-connector/issues/55, taken on box-2 at 00:40 ET on 2026-12-08. The logs are in `STREAMS/state/tmp-pc47p1xc/` (`durab.out`, `durab2.out`, `jprobe.sh`). The connector loop sent 5,000 served bus publishes of 1 KB each, with the audit going to a `file://` journal. The audit-alone loop made 5,000 `audit:emit` calls on the same journal, with no connector and no fabric.

| Store durability | connector loop, a publish | audit alone, an emit |
|---|---|---|
| full (the store default) | 7.4–8.8 ms | 6.3 ms |
| barrier | 2.7–2.9 ms | 1.13 ms |
| none | 1.74 ms (the `mem://` record's figure) | 0.32 ms |

Between the arms, CPU time moves by about 0.3 ms a publish. The remaining ~6 ms is the device flush of the per-record §4.4 audit record. The audit-alone loop shows the same difference between full and none, 6.0 ms.

## AUDIT-FLUSH — what is approved

- The §4.4 audit records of a connector run may be **flushed in groups** rather than one device flush per record. A group is flushed at the run's end, after every N records, or after every 10 ms, whichever comes first.
- A crash loses at most the unflushed tail of **audit** records. It never loses data, a watermark or a commit, because those keep their own durability.
- The spec text is one line in connector.md §4.4 and the matching line in journal.md.
- `journal:open` gains the `durability` key. Today journal.md §3.1's opts table forwards only the at-rest and identity keys, so the level can only be set by opening the store with the same root first.

Commits that carry this cite `RULED: AUDIT-FLUSH (a)`. The ruling closes nothing by itself. cx-platform-connector#55 closes on its own cases and on its BAR READ, the APPLES-75 row.
