# Dispatcher decision 2026-12-08 08:32 ET: [$sql-exec-many] takes named rows, bound by name in the engine

**Status: RULED (dispatcher, DECIDE-1 (4), 2026-12-08 08:32 ET). It answers pc47-p1xi's BAR-ASK of 08:24 ET on https://github.com/cx-home/cx-platform-connector/issues/61, which the connector judge (design-connector45j, 08:25 ET) recommended. It extends SPEC-3 (a) (operator, 2026-12-08 00:32 ET; [rulings_2026_12_08_spec_3_sql_exec_many.md](rulings_2026_12_08_spec_3_sql_exec_many.md)), and changes nothing SPEC-3 approved.**

## The ruling, as written in the claims file

Transcribed from `STREAMS/state/claims.txt`, from the line that begins `RULING (DISPATCHER, DECIDE-1) 08:32 ET 12-08`, item (4):

"(4) pc47-p1xi 08:24: db_access.md §7.5 gains the BY-NAME row form bound in the engine (owner cx-platform-db, pdb18-w3; tests db-054+; ledger .req first)."

## The measurement it rests on

pc47-p1xi measured the kit's page write for connector#61 (`kind=db`, one `[$sql-exec-many]` a page):
- The work left a row is reading the row in cx: about 500 K instructions a row, which is about ten interpreted operations at 15-20 K each.
- Deciding the shape once a page took only 0.3 G of exec-many's 1.72 G a 10k-row page.
- design-core371a's floor for #61 is 0.5 M instructions a kit page (2.5 K a row). No per-row cx work can meet it.

pdb18-w3's profile of the record shape points the same way (cx-platform-db#18; https://github.com/cx-home/cx-core-code/issues/384). Building six-field positional rows from decoded records costs 2.85 µs a row in cx against 0.08 µs in Python. Most of that is the `$map-get` calls. Named rows remove that build: the connector hands its records to the verb as they are.

## DECIDE-1 (4) — what is decided

`db_access.md` §7.5 gains a paragraph, "Named rows".
- **What a named row is.** Either an element whose children are its fields, each `[NAME VALUE]` (the element's own name is not read), or a map. Each VALUE is a §7.1 parameter.
- **How it binds.** Each field binds the statement's `:NAME` placeholder, wherever that placeholder stands and however often it appears, in any field order.
- **One form a call.** Every row of one call takes the first row's form. A row of the other form refuses `CXER0100`, naming it.
- **Named placeholders only.** A statement with a positional placeholder (`?`, `?N`, or a postgres `$N`) beside named rows refuses `CXER0100`, naming the placeholder's position.
- **Checks first.** These run over every row before any row runs, and each refusal is `CXER0100` naming the row:
  - a placeholder the row has no field for;
  - a field that no placeholder names (a misspelt name is never dropped);
  - a field named twice;
  - a value that §7.1 refuses (a float, for one), named by the field.
- A map's declaration-only entry is no field.
- **How each engine binds.** On sqlite, through the prepared statement's own parameter names. On postgres and mysql, the `:name` placeholders are read once a call and rewritten to the engine's own: `$k` for each distinct name on postgres, `?` for each occurrence on mysql. The read skips quoted strings, quoted identifiers, comments, postgres dollar quotes and the `::` of a cast.
- **What stays as SPEC-3 made it.** The answer, a refused row (`CXER1120`, `row=K`) and the transaction (the caller's `BEGIN … COMMIT`).

The commits are on cx-platform-db's branch `pdb18-w3/exec-many-by-name`, on db main 8b8de5d:
- spec 2bc40b9
- tests f0446a6: sqlite db-054 … db-061, postgres db-149, mysql db-249
- feat d79e49a

Each commit cites `RULED: DECIDE-1 (4)`. The branch reaches db main after this page lands, on its own green read: db corpus, plus `make real` for db-149 and db-249.

## What it does not decide

- §7.1's parameter kinds stay as they are. A float field refuses as a float parameter does; that needs its own ruling.
- This page closes nothing. https://github.com/cx-home/cx-platform-connector/issues/61 and cx-platform-db#18 each close on their own cases and their bar read.
