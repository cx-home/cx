# Operator decision 2026-12-08 00:32 ET: the sql stdlib gains $sql-exec-many, one statement over many parameter rows

**Status: RULED (operator, 2026-12-08 00:32 ET), answering the connector design seat's (design-connector45d) BAR-ASK of 00:27 ET, which the dispatcher put to him as one lettered decision. The answer was 'a'. It reverses one line of SPEC-1 (operator, 2026-12-07 23:37 ET), which held back "sql exec over a sequence of parameter rows" until cx-platform-db#18 was measured. The measurement is done, and this ruling approves the verb.**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, from the line that begins `RULING (OPERATOR) 00:32 ET 12-08`, where the seats read it:

"SPEC-3 — asked 'a new sql verb sql-exec-many (prepare once, write many rows in the caller's transaction); measured: 100k simple rows cx 120 ms / 9.0 MB with it vs Python executemany 124 ms / 9.6 MB, 149 ms with today's verbs; issue 61 needs it too, plus one more cut: a) approve, b) no' he said 'a'. So: $sql-exec-many is APPROVED as written on pdb18-w1/exec-many (db_access.md §1.1 + §7.5, cases db-048..053)."

## The measurement it rests on

pdb18-w1's rows3 read (box-p, 2026-12-08 00:26 ET, log `/home/build/git-repos/cx/pdb18-run/out/rows3.log`). Both sides wrote 100,000 rows in 500 commits, with page_size 16384, journal=delete, synchronous=FULL and fullfsync off, each side reading its own settings back. The figures are medians of five interleaved rounds.

| Rows of three simple columns | write phase | peak footprint |
|---|---|---|
| one `$sql-exec` a row (today) | 149 ms | 9.88 MB |
| one `$sql-exec` a page over a VALUES list of 200 rows (the best form today) | 179 ms | 12.35 MB |
| `$sql-exec-many` a page | 120 ms | 9.03 MB |
| Python `executemany` | 124 ms | 9.63 MB |

So today's verbs cannot reach Python's time, and the new verb does. On the record shape of cx-platform-db#18 (six columns built from decoded JSON maps), the verb cuts the write from 549 ms to 397 ms against Python's 195 ms. The rest of that gap is the interpreter building each row, which is cx-core-code's and not the db's.

## SPEC-3 — what is approved

`[$sql-exec-many HANDLE SQL ROWS]` answers `[result changes=N last-rowid=M rows=K]`. It is specified in `db_access.md` §1.1 and a new §7.5 of cx-platform-db.

- The statement is prepared once, and each row is bound and stepped in V under one lock.
- Every row is checked before any row runs. A refused row answers `CXER1120` with its §6.1 code and `row=K`, and the rows before it stay as they were.
- The verb opens no transaction of its own. The caller's BEGIN and COMMIT are the unit.

The commits are on cx-platform-db's branch `pdb18-w1/exec-many` (on db main) and its twin `pdb18-w1/exec-many-rel` (on the release pin). The cases are db-048 through db-053, with db-148 and db-248 for the positional and named forms. The commits were written before this ruling, so the commits that board cite `RULED: SPEC-3 (a)`.

https://github.com/cx-home/cx-platform-connector/issues/61's page write calls the verb once a page inside its one transaction. That is necessary for #61's bar but not sufficient: #61 also owes a cut of the kit's per-row planning.

This ruling closes nothing by itself. cx-platform-db#18 and cx-platform-connector#61 each close on their own cases and their BAR READ.

## What #61's page write answers (design seat, 2026-12-08 01:05 ET)

SPEC-1's ledger page records item (1), the kind=db page write, as answering one receipt per row, in order. That is what the kit could answer when it ran one `$sql-exec` a row. Under SPEC-3 the page write makes ONE `$sql-exec-many` call a page, and that call answers one summary, `[result changes=N last-rowid=M rows=K]`. No receipt exists for each row, and making one up would invent a `changes` and a `last-rowid` for every row.

So, as the connector design seat (design-connector45e) ruled at 01:02 ET in the claims file, on pc58-w3's BAR-ASK of 01:01: a kind=db page write answers the verb's one summary for each page. A row that fails answers its err with `index=`, taken from §7.5's `row=`, and the rollback is unchanged. This applies TABLE 2's design that the operator approved under SPEC-1 item (1): "ONE transaction + ONE call a page". It is not a new feature. connector.md's page-write paragraph and the receipts probe of connector-61-001 are re-read as `rows=K`: 200 a call, 10,000 rows present, 50 records.
