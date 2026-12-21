# `cx-stdlib/parquet` — a result's rows to a Parquet file

```cx
[module-meta name=parquet ring=1 tier=A status=current]
```

**Status:** Current — created for cx pivots (the owner's name for the column feature, 11-13),
cx-core-code#256: "writing a result out — rows to CSV or Parquet in one call". CSV out is
`csv:write` (csv.md §3.2) and the terminal table `table:print` (table.md §6a); this module is the
Parquet half.

Normative reference for the `cx-stdlib/parquet` sub-package.

---

## §1. Scope

`cx-stdlib/parquet` writes a list of records to a Parquet file in one call, so a cx pivots result
leaves the program in the format DuckDB, polars and pandas read. Reading a Parquet file back into
a table block is `cx table load --from=parquet` (cli.md). The writer is the columnar library's —
the Arrow C++ Parquet writer behind cx-core-data's `arrow` module — so the call writes where cx
is built with that library (`-d cx_arrow_files`: cx-columnar, `make columnar-cx`) and, in a cx
built without it, answers an error that says so.

## §2. Surface

```
[?def write scope=public impure [returns null] ($rows::[sequence any] $path::string $opts::map {}) ...]
```

`[$parquet:write rows path {columns: (…)}]` writes `rows` to the Parquet file at `path` and answers
`null`.

- **Rows** are records (maps): a list of maps, or a shaped record list (table.md §2.1). An item
  that is not a record is `CXER7600`.
- **Columns** are the union of the row keys in first-seen order, or the `columns:` listed, in that
  order (a column or a list of columns, as table.md §2.2 reads them). Another option key is
  `CXER7601`; rows with no column at all are `CXER7600`.
- **Types**: each column takes one Parquet type from its cells that are not null — every one an
  int: `int64`; every one an int or a float, a float among them: `float64` (an int widened);
  every one a bool: `boolean`; anything else: `utf8`, a decimal's digits as written, text as
  itself, any other value its cx text. A decimal keeps its digits as text because the writer
  carries no decimal type. A column whose every cell is null is `utf8`.
- **Nulls**: a `null` cell or a missing key is a null cell of its column.
- **Effect**: the call is security.md §2.1's `write` effect point (`table-parquet-write`): the
  write grant and the write roots are charged before anything else is done, so without the grant
  it is `CXER0271` and nothing is written. A path that cannot be opened is `CXER3401` (or
  `CXER3402`) naming it.
- **Without the library**: in a cx built without `-d cx_arrow_files` the call answers `CXER0136`
  (`E_NO_CALLABLE`) naming the columnar library and cx-columnar, after the grant is charged, and
  writes no file.

## §3. Errors

Reused, never re-coded: `CXER7600` / `CXER7601` (table.md §7), `CXER0100` (a path that is not a
string), `CXER0136` (no Parquet writer in this cx), `CXER0271` (no write grant), `CXER3401` /
`CXER3402` (the path).

## §4. Conformance

`conformance/stdlib/parquet.cxd` runs on the plain cx: the error that names the library and
writes no file, the refusals, and the grant. The round trip — each column in the type its cells
give, every null kept, read back by the same library — is
`vcx/code/stdlib_parquet_write_test.v` under `-d cx_arrow_files` (the front door's
`test-vcx-columnar` step); without the flag that test grades the error instead.
