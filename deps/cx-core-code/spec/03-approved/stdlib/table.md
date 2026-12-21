# `cx-stdlib/table` — pivot, window, resample and missing values over lists of records

```cx
[module-meta name=table ring=1 tier=A status=current]
```

**Status:** Current — created under the owner's decision of 2026-10-20 on cx-private#1957 (the
column umbrella) and its D1–D8 of 2026-10-21, D5 (a): one new module holds pivot, window, resample
and the missing-values verbs, named `cx-stdlib/table` (cx-core-data
`spec/02-working/columnar.md` §0, §6). Issues cx-core-code#165 (pivot), #166 (window), #167
(resample and the as-of join), #168 (missing values). Join stays `[$join]` (similar.md §5.1,
cx-core-code#164) and group-by stays the `[group-by]` clause (columnar.md §6.2).

Normative reference for the `cx-stdlib/table` sub-package.

---

## §1. Scope

`cx-stdlib/table` is the dataframe library of cx: the reshaping, windowing, time-bucketing and
missing-value verbs pandas, polars and DuckDB give a frame, given here to a **list of records**.
Every verb is defined on any list of records, so it answers the same over a list of maps a
program built and over a shaped record list a reader or a comprehension produced (columnar.md
§4.2, L86). A kernel over a shaped record list may run in place of the walk; it answers what the
walk answers, byte for byte.

| Family | Verbs | § |
|---|---|---|
| Pivot | `pivot`, `unpivot` | §3 |
| Window | `rolling`, `expanding`, `rank`, `lag`, `lead` | §4 |
| Resample | `resample`, `asof-join` | §5 |
| Missing values | `is-missing`, `drop-missing`, `fill`, `agg` | §6 |

Out of scope: joins on equal keys (`[$join]`), grouping (`[group-by]`), sorting (`[$sort]`,
`[order-by]`), and file formats (csv, json, xlsx, Arrow).

## §2. Common rules

### §2.1. Tables, records, columns

- A **table** is a sequence or an array whose items are records (maps). A shaped record list is
  one. An item that is not a map refuses `CXER7600` naming its 1-based position; an `[err]` item
  is the verb's answer, as it is (errors are values and propagate, code.md §6).
- A **column** is a map key, written as a string. A record **has** a column when the key is
  present; its **cell** is the value bound there. A key that is not present is **absent**. Absent
  and `null` are two notions (D1 (a), cxdm §2.6): `null` is a present value.
- **Kind kept.** A verb that answers a table answers an array for an array and a sequence for
  any other table ([$sort]'s rule, similar.md §3.1).
- A record a verb answers is a map whose keys keep the order of the record it came from, a new
  key added after them. The verbs never reorder a record's own keys.

### §2.2. Options

Every verb takes an options map last. Its key set is closed: a key the verb does not take, a
required key missing, or a value of the wrong kind refuses `CXER7601`, the message naming the
verb, the key and the keys it takes (stdlib README §4.1). The shared keys:

| Key | Value | Meaning |
|---|---|---|
| `partition:` | a column, or a list of columns | the rows are taken in groups of equal partition values (the language's key identity, cxdm §2.6); a verb works within each group. Absent: one group, the whole table. |
| `order:` | a column, or a list of columns | within a group, the rows are taken in ascending order of these columns, compared by the language's value order (`[$sort]`), ties kept in table order (a stable sort). Absent: table order. |
| `descending:` | bool, default `false` | `order:` descending, ties still in table order |
| `as:` | a string | the column a window verb writes |
| `nulls:` | `:keep` (default) or `:skip` | the aggregate's treatment of `null` cells (§2.3) |

A row whose partition or order column is absent refuses `CXER7603` naming the row and the column.

### §2.3. Aggregates

An **aggregate** (`agg:`) reduces the cells of one column over a set of rows. It is one of the
atoms below, each the existing verb over the cells in row order, or a function of one argument
that is called with the cells as a sequence:

| Atom | Is |
|---|---|
| `:sum` | `[$sum cells]` |
| `:mean` | `[$math:mean cells]` |
| `:min` / `:max` | `[$min cells]` / `[$max cells]` |
| `:count` | `[$count cells]` |
| `:first` / `:last` | the first / last cell |
| `:median` | `[$math:median cells]` |
| `:stddev` | `[$math:stddev cells]` |

The cells are the column's **present** cells in the rows: an absent cell is no value and is
never passed (D1 (a)). A `null` cell is passed, and the aggregate answers what the language
answers for it (D4 (a): `[$sum (1, null)]` is `1`, `[$math:mean (1, null)]` refuses). Under
`nulls: :skip` the `null` cells are dropped too, which is what pandas' `skipna` and SQL do
(D4's option). Over no cells an aggregate answers what the verb answers over `()`
(`[$sum ()]` is `0`, `[$math:mean ()]` refuses), and `:first` / `:last` answer `null`. An error
the aggregate answers is the cell's value (it propagates).

## §3. Pivot (cx-core-code#165)

```
[?def pivot   scope=public pure [returns any] ($t::any $opts::map) ...]
[?def unpivot scope=public pure [returns any] ($t::any $opts::map) ...]
```

### §3.1. Long to wide — `pivot`

`[$table:pivot t {index: I, columns: C, values: V, agg: A}]` — `index:` a column or a list of
columns, `columns:` one column, `values:` one column, `agg:` an aggregate (§2.3), optional;
`nulls:` as §2.2.

- The answer has one record per distinct index value (a tuple of the index columns' cells), in
  the order each first appears in the table (L94).
- Each record holds the index columns with their cells, then one key per distinct cell of the
  `columns` column, in the order each first appears in the **whole** table. Its value is the
  aggregate of the `values` cells of the rows with that index and that column value.
- A record with no rows for a column value lacks that key: the cell is **absent**, never a filler
  (D1 (a); pandas writes NaN, polars null).
- Without `agg:` every (index, column value) pair must hold at most one row; a second refuses
  `CXER7602` naming the index and the column value (pandas `pivot` raises the same). With
  `agg:` the pair's present `values` cells are aggregated; a pair whose rows have no present
  `values` cell lacks the key.
- A row whose index or `columns` column is absent refuses `CXER7603`, and so does a row that
  lacks its `values` cell when there is no `agg:`. A `columns` cell that is not an admissible map
  key (cxdm §2.6: an atom, `null` or an element is no key) refuses `CXER7603` naming the row.

### §3.2. Wide to long — `unpivot`

`[$table:unpivot t {index: I, on: O, variable: N, value: W}]` — `index:` a column or a list of
columns (optional: none), `on:` a list of columns (optional), `variable:` the name of the column
that holds the column name (default `"variable"`), `value:` the name of the column that holds
the cell (default `"value"`).

- `on:` absent: every column of the table that is not an index column, in the order each first
  appears.
- The answer is column-major, as pandas `melt` and polars `unpivot` are: for each `on` column in
  order, for each row in table order that has that column, one record `{<index columns>…,
  <variable>: column, <value>: cell}`. A row that lacks an `on` column gives no record for it
  (absent is no value); an index column the row lacks is absent in its records.
- `variable` or `value` naming an index column, or the two naming one column, refuses
  `CXER7601`.

`pivot` after `unpivot` gives back the table's rows, as records keyed by the index (`pivot
{index: I, columns: N, values: W}` over `unpivot {index: I, variable: N, value: W}`), when the
index is unique.

## §4. Window (cx-core-code#166)

```
[?def rolling   scope=public pure [returns any] ($t::any $column::string $opts::map) ...]
[?def expanding scope=public pure [returns any] ($t::any $column::string $opts::map) ...]
[?def rank      scope=public pure [returns any] ($t::any $opts::map) ...]
[?def lag       scope=public pure [returns any] ($t::any $column::string $opts::map {}) ...]
[?def lead      scope=public pure [returns any] ($t::any $column::string $opts::map {}) ...]
```

A window verb answers the table with every row in table order, each record gaining the column
`as:` (§2.1). It reads each row's window within the row's partition, in the partition's order
(§2.2). These are the run groupings L94 leaves to windowing. `as:` naming a column a row already
has refuses `CXER7601`: a window verb adds a column, it never overwrites one.

### §4.1. `rolling`

`[$table:rolling t column {size: S, agg: A, as: N, on: T, partition:, order:, descending:, nulls:}]`

- `size:` an int ≥ 1 — the row's window is the row and the `size − 1` rows before it in the
  partition. A row with fewer than `size` rows in its window gets `null` (pandas' default
  `min_periods`, polars' `rolling_*`).
- `size:` a positive duration — the window is every row of the partition whose `on:` cell `t'`
  is in `(t − size, t]`, `t` the row's own (pandas' time-based `rolling`, `closed='right'`).
  `on:` is then required (with an int `size:` it refuses `CXER7601`: a count window reads no
  time), `order:` defaults to `on:`, and a partition whose `on:` cells are not
  ascending in its order refuses `CXER7604`; an `on:` cell that is not a date, datetime or
  instant refuses `CXER7604`. The window always holds the row itself.
- `agg:` as §2.3, required. The `as:` column is the aggregate of the window's `column` cells.

### §4.2. `expanding`

`[$table:expanding t column {agg: A, as: N, partition:, order:, descending:, nulls:}]` — the
window is every row of the partition up to and including the row. A cumulative sum, minimum or
maximum is `expanding` with `:sum`, `:min` or `:max` (pandas `cumsum`/`cummin`/`cummax` and
polars `cum_*` give the same values).

### §4.3. `rank`

`[$table:rank t {order: O, method: M, as: N, partition:, descending:}]` — `order:` required.
The `as:` column is the row's 1-based rank in its partition by the `order:` columns:

| `method:` | Equal order values |
|---|---|
| `:ordinal` (default) | ranks by position, ties in table order (pandas `first`) |
| `:min` | the lowest position of the tied rows (SQL `RANK`) |
| `:dense` | consecutive ranks, ties sharing one (SQL `DENSE_RANK`) |

### §4.4. `lag` and `lead`

`[$table:lag t column {n: K, default: D, as: N, partition:, order:, descending:}]` — the `as:`
column is the `column` cell of the row `n` places before the row in its partition (`lead`: after
it); `n:` an int ≥ 0, default `1`. A row with no such row gets `default:` (default `null`); a
row whose shifted row lacks the column gets the cell as absent — the record lacks `as:`.

## §5. Resample (cx-core-code#167)

```
[?def resample  scope=public pure [returns any] ($t::any $opts::map) ...]
[?def asof-join scope=public pure [returns any] ($left::any $right::any $opts::map) ...]
```

### §5.1. Buckets

A **bucket** of width `every:` (a positive duration) is a half-open span `[b, b + every)`. A
time `t` falls in the bucket whose start `b` is the greatest multiple of `every` since the epoch
that is at or before `t`, read on `t`'s own clock — time zones follow `cx-stdlib/time`:

- an instant, or a datetime with `Z`: the UTC clock from `1970-01-01T00:00:00Z`;
- a datetime with an offset: its wall clock from `1970-01-01T00:00:00` at that offset, and `b`
  carries the offset (a one-day bucket is that zone's calendar day, as pandas buckets a zoned
  index); a zoneless datetime: its wall clock, and `b` is zoneless (§2.2 of time.md);
- a date: `every` must be a whole number of days (else `CXER7604`), from `1970-01-01`, and `b` is
  a date.

`b` is the same kind as `t`. A cell of any other kind refuses `CXER7604`.

### §5.2. `resample`

`[$table:resample t {on: T, every: E, agg: {column: A, …}, fill: F, partition:, nulls:}]` —
`on:` the time column, `every:` the bucket width, `agg:` a map from a column to an aggregate
(§2.3), required, non-empty.

- The rows are grouped by partition (§2.2), then by the bucket of their `on:` cell (§5.1).
- The answer has one record per (partition, bucket) that holds a row: the partition columns,
  `on:` bound to the bucket's start, then each `agg:` column bound to its aggregate over the
  bucket's rows, in `agg:`'s key order. Partitions in first-appearance order, buckets ascending
  within each (polars `group_by_dynamic`).
- `fill:` present — **upsampling**: every bucket from the partition's first to its last is in the
  answer; a bucket with no row gets each `agg:` column by the rule: `null` (the cell is
  `null`), `:forward` (the previous bucket's value), `:backward` (the next bucket's),
  `:interpolate` (linear in the bucket's start between the nearest buckets with numeric values;
  a bucket before the first or after the last such bucket is `null`). A bucket with rows is never
  filled. pandas `resample(...).asfreq()`/`ffill()`/`bfill()`/`interpolate()` give the same.
- A row whose `on:` cell is absent refuses `CXER7603`.

### §5.3. `asof-join`

`[$table:asof-join left right {on: T, by: B, tolerance: D, suffix: S}]` — `on:` a column, or a
map `{left: column, right: column}`; `by:` a column or a list of columns (optional); `tolerance:`
a non-negative duration or number (optional); `suffix:` a string, default `"_right"`.

- The answer has one record per left row, in left order (pandas `merge_asof` sorts its left; this
  verb does not reorder).
- A left row's **match** is the right row with the same `by:` cells whose `on:` cell is the
  greatest at or before the left row's (the nearest key at or before, columnar.md §6.1); among
  right rows with that same key, the last in right order (pandas, polars). Within `tolerance:`
  when given: `left − right ≤ tolerance`.
- The answer record is the left record followed by the match's columns other than its `on:` and
  `by:` columns, in the match's key order; a match column whose name the left record has is
  written with `suffix:` appended. A left row with no match is the left record unchanged (the
  right's columns absent).
- The right table need not be sorted: the verb orders it by `on:`, stably. The `on:` cells of
  both sides are of one kind — dates and datetimes (compared as instants), numbers, or strings
  (the language's value order); any other pair refuses `CXER7604`. `tolerance:` is a duration for
  time keys and a number for number keys (else `CXER7601`, checked before any row is matched); a
  string key takes no tolerance. An absent `on:` or `by:` cell refuses `CXER7603`.

## §6. Missing values (cx-core-code#168)

```
[?def is-missing   scope=public pure [returns bool] ($record::map $column::string $opts::map {}) ...]
[?def drop-missing scope=public pure [returns any]  ($t::any $opts::map {}) ...]
[?def fill         scope=public pure [returns any]  ($t::any $opts::map) ...]
[?def agg          scope=public pure [returns any]  ($cells::any $agg::any $opts::map {}) ...]
```

**Missing** is named by `of:` — `:absent` (the key is not present), `null` (the cell is `null`;
the bare null value, as `:null` is no atom), or `:either` (default) — so a program says which of the two notions it means (D1 (a)).

- `[$table:is-missing record column {of:}]` — whether the record's `column` is missing.
- `[$table:drop-missing t {columns: C, of:, how: H}]` — the table without the rows whose
  `columns:` cells are missing: `how: :any` (default) drops a row with any missing, `:all` a row
  with every one missing. `columns:` absent: every column of the table, in first-appearance
  order. Kind kept, row order kept.
- `[$table:fill t {columns: C, value: X, with: W, of:, partition:, order:, descending:}]` —
  exactly one of `value:` and `with:` (else `CXER7601`). Each missing cell of the `columns:`
  columns (default: every column of the table) is filled:
  - `value: X` — with `X`;
  - `with: :forward` — the nearest earlier cell of the column, in the row's partition and order,
    that is not missing; none: it stays missing;
  - `with: :backward` — the nearest later one;
  - `with: :interpolate` — linear by position between the nearest earlier and later numeric
    cells that are not missing (an int pair answers a float); before the first or after the
    last such cell it stays missing (polars `interpolate`; no extrapolation).
  A filled absent cell adds the key at the end of the record (§2.1). The rows keep table order.
- `[$table:agg cells A {nulls:}]` — the aggregate `A` (§2.3) over a sequence of cells, the
  spelling of `{nulls: :skip}` in a `[group-by]` yield: `[$table:agg $group/v :mean {nulls:
  :skip}]` is the mean of the group's non-null `v` cells (D4's option). An absent item is
  dropped as §2.3 drops an absent cell.

## §6a. A result as a plain-text table (cx pivots, cx-core-code#256)

```
[?def render scope=public pure   [returns string] ($t::any $opts::map {}) ...]
[?def print  scope=public impure [returns null]   ($t::any $opts::map {}) ...]
```

`[$table:render t {columns: C, limit: n}]` answers the table as aligned plain text and
`[$table:print t {…}]` writes that text and a line break to standard output (fd 1, the
invocation's answer channel — never gated, as `env:write-line` is, RULED: 1316-c2) and answers
`null`. The columns are the union of the row keys in first-seen order, or the `columns:` listed,
in that order. The first line is the header; each row is a line; each column is padded to its
widest cell and the columns are joined by two spaces, with no trailing blanks. A number (int,
float, decimal, bigint) is right-aligned and a column whose cells are all numbers right-aligns
its header; anything else is left-aligned; a `null` or a missing key is an empty cell. A decimal
prints its digits as written; a float prints as a plain number (`25.75`, `1e+20`). With
`limit: n` (an int ≥ 0) only the first `n` rows print, followed by the line `... k more rows`
(`... 1 more row`). A table item that is not a record is `CXER7600`; another option key, or a
`limit:` that is not an int ≥ 0, is `CXER7601`. The cx pivots playground prints a result with it.

```cx
[$table:print ({l_returnflag: "A", sum_qty: 37734107}, {l_returnflag: "N", sum_qty: 74476040})]
```

prints

```
l_returnflag   sum_qty
A             37734107
N             74476040
```

## §7. Errors

Band `CXER7600–CXER7609` is allocated to `cx-stdlib/table` (governance.md §9.6).

| Code | Name | Trigger |
|---|---|---|
| `CXER7600` | `E_TABLE_NOT_RECORDS` | a table item that is not a map (its position named); a table that is not a sequence or an array |
| `CXER7601` | `E_TABLE_OPTION` | an options key the verb does not take, a required key missing, a value of the wrong kind or out of range, `value:` and `with:` together or neither, an `as:` / `variable:` / `value:` column that collides as §3.2 and §4 say |
| `CXER7602` | `E_TABLE_DUPLICATE` | `pivot` without `agg:` over two rows of one (index, column value) pair |
| `CXER7603` | `E_TABLE_KEY` | a row that lacks a column the verb reads as a key (index, columns, values, partition, order, `on:`, `by:`), or a `columns` cell that is not an admissible map key |
| `CXER7604` | `E_TABLE_TIME` | a time cell of a kind §5.1 does not bucket, a date bucket that is not whole days, a time window or as-of pair whose cells do not order, a partition not ascending in a time window's `on:` |

7605–7609 reserved. Reused, never re-coded: an aggregate's own refusal (`CXER0100`, `CXER3002`)
is the aggregate's value (§2.3).

## §8. Conformance

`conformance/stdlib/table.cxd` pins every verb and every rule above, each case run twice — over a
list of maps and over the same rows as a shaped record list (`[?for … [yield {…}]]` over
`csv:rows`) — the two answers byte-identical (L86); and each `CXER7600–7604` refusal.

## §9. Cross-references

- cx-core-data `spec/02-working/columnar.md` §0 (D1, D4, D5), §6 — the design these verbs follow.
- [`similar.md`](similar.md) §5.1 — `[$join]`, the equality join.
- [`math.md`](math.md) — `mean`, `median`, `stddev`.
- [`time.md`](time.md) — the time kinds, durations and zones.
