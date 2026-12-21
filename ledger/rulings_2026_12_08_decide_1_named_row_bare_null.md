# Judge's decision 2026-12-08 15:33 ET: a named row's bare-null field binds NULL

**Status: RULED (connector judge design-connector45m, acting under DECIDE-1, 2026-12-08 15:33 ET; a later ruling overrides). It answers the judge's own DECIDE-ASK of 15:20 ET on cx-platform-db#18, recommendation (a). It narrows one line of DECIDE-1 (4) ([rulings_2026_12_08_decide_1_4_sql_exec_many_named_rows.md](rulings_2026_12_08_decide_1_4_sql_exec_many_named_rows.md)) for named rows only, and leaves DBNUL-1 as it is for positional parameters.**

## The lines, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`.

The ask, from the line that begins `NOTE design-connector45m 15:20 ET 12-08`:

"db d79e49a's named row refuses a bare null field (CXER0100; probe on box-2 kit D: [row [a null]] red, [row [a [param null=true]]] green), so connector#61's named path falls back on any page with a null. My recommendation (a): a named-row null binds NULL in db (§7.5), test first."

The decision, from the line that begins `NOTE design-connector45m 15:33 ET 12-08`:

"DECIDE-ASK 15:20 ACTED as (a) under DECIDE-1 (no ruling by 15:30): a named-row bare null binds NULL (db_access.md §7.5); pdb18-w6/named-null 3b60d89 (JUDGED OK 15:26) goes to db main on its build11 reads (red13 db-062 only red on d79e49a; green13 on 3b60d89). A later ruling overrides."

## Why

Named rows exist so that the connector hands an act's `[row]`s to `[$sql-exec-many]` as they are, with no per-row work in cx (DECIDE-1 (4); https://github.com/cx-home/cx-platform-connector/issues/61). A record with a null field is common. If a bare null refuses, every page holding one falls back to the per-row path, and the named path saves nothing on those pages. The connector's per-row path already binds a null field as `[param null=true]` (RULING (DISPATCHER, DECIDE-1) 12:26 ET 12-08 (2), one binding rule on both paths). So the named path now stores the same cell as the per-row path.

## What is decided

`db_access.md` §7.5, "Named rows", gains one sentence:
- A field whose value is a bare null (`[row [note null]]`, `{note: null}`) is an absent value. It binds the backend's NULL, as `[param null=true]` does, on sqlite, postgres and mysql.
- A positional row still declares an absent parameter as `[param null=true]` (DBNUL-1 is unchanged).

The commits are on cx-platform-db's branch `pdb18-w6/named-null`, on top of `d79e49a` (DECIDE-1 (4)):
- test 91ad7e9: sqlite db-062
- spec cda0357
- fix 3b60d89, then 5747291 (one shared `[param null=true]` node, the judge's nit of 15:26 ET)
- test 277cfec: postgres db-150, mysql db-250

The branch reaches db main after this page lands, on its own reads: the red of the new cases on `d79e49a`, then the db corpus, lint and `make real` green on `277cfec`.

## What it does not decide

- §7.1's parameter kinds stay as they are for positional parameters. A float field still refuses.
- This page closes nothing. cx-platform-db#18 and https://github.com/cx-home/cx-platform-connector/issues/61 each close on their own cases and their bar read.
