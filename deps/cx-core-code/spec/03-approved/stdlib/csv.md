# `cx-stdlib/csv` — CSV / TSV parse and emit

```cx
[module-meta name=csv ring=1 tier=A status=current
  [standard ref='RFC 4180' title='CSV']]
```

**Status:** Current

Normative reference for the `cx-stdlib/csv` sub-package.

---

## §1. Scope

`cx-stdlib/csv` provides RFC 4180 + Excel-pragmatic CSV/TSV parsing and emission. The module round-trips between strings and **sequences of record rows** in CXDM — a row is a CXDM **map** (header form) or **array** (positional / headerless). Dialect handling covers delimiter, quote, escape, and line-terminator.

Distinct from [`spec/03-approved/core/conversions.md §8`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md) (the cross-format CLI / Document-level conversion path) — this module is the in-program library form.

## §2. Conceptual model

### §2.1. Rows as records

A CSV row maps to a CXDM map (with header) or positional array (headerless). Never a synthesized element — this mirrors [`cx-stdlib/json`](json.md): data records map to CXDM maps/arrays, not elements.

With header — each row parses to a map whose keys are the header strings **verbatim**:

```cx
{"email": "alice@example.com",
 "first_name": "Alice",
 "score": "87"}
```

Any string is a valid map key, so header names are used verbatim — no normalization. CXDM maps are insertion-ordered. All cell values are strings; type coercion is opt-in via `parse-with-schema`.

Without header — each row parses to a positional array:

```cx
["alice@example.com", "Alice", "Smith", "87"]
```

### §2.2. Dialect

A dialect is an element describing tokenization rules:

```cx
[dialect
  [delimiter ","]
  [quote-char "\""]
  [escape "double"]            # "double" (RFC 4180) | "backslash"
  [line-terminator "auto"]     # "auto" | "crlf" | "lf"
  [header true]
  [skip-empty-lines true]
  [trim-whitespace false]
  [on-error "raise"]]           # "raise" (default) | "collect"
```

**Validity.** A dialect element supplied to `parse-with-dialect` / `emit-with-dialect` MUST be validatable into a complete dialect: the resolved dialect requires `delimiter`, `quote-char`, `escape`, and `line-terminator` (`csv-012`, `csv-016`, `csv-035`). A fully-specified element supplies them directly; a name reference (`[dialect [name "tsv"]]`) inherits them from the named built-in; any field absent from both the element and the resolved built-in inherits the `csv` defaults shown above. The resolved `delimiter` MUST be a single character — the empty string and any multi-character string are invalid (`csv-016`, `csv-041`). An element that resolves to a missing required field, or to an invalid `delimiter`, is rejected with `CXER1502 E_CSV_DIALECT_INVALID`. Validation runs identically and completely before any parsing or emission work begins.

Built-in dialects via `[$csv:dialects-builtin]`:

| Dialect | delimiter | quote | escape | line-terminator | header | description |
|---|---|---|---|---|---|---|
| `csv` (default) | `,` | `"` | `double` | `auto` | `true` | RFC 4180 |
| `tsv` | `\t` | `"` | `double` | `auto` | `true` | Tab-separated |
| `psv` | `\|` | `"` | `double` | `auto` | `true` | Pipe-separated |
| `excel` | `,` | `"` | `double` | `crlf` | `true` | Excel default |
| `excel-tab` | `\t` | `"` | `double` | `crlf` | `true` | Excel TSV |
| `unix` | `,` | `"` | `double` | `lf` | `true` | Unix CSV |
| `headless` | `,` | `"` | `double` | `auto` | `false` | RFC 4180 without header |

## §3. Public function surface

### §3.1. Parsing

```
[?def parse              scope=public pure [returns [sequence any]] ($s::string) ...]
[?def parse-with-dialect scope=public pure [returns [sequence any]] ($s::string $dialect::element) ...]
[?def parse-with-schema  scope=public pure [returns [sequence any]] ($s::string $schema::map) ...]
[?def rows               scope=public impure [returns [iterator any]] ($handle::element $opts::map {}) ...]
[?def rows-with-dialect  scope=public impure [returns [iterator any]] ($handle::element $dialect::element) ...]
[?def rows-with-schema   scope=public impure [returns [iterator any]] ($handle::element $schema::map) ...]
```

- `parse` — default dialect (`csv`, with header). Returns `[sequence map]` keyed by header strings; cell values are strings. Empty input → empty sequence. Strict mode raises `CXER1500 E_CSV_MALFORMED` with row+column diagnostics.
- `parse-with-dialect` — dialect element may name a built-in (`[dialect [name "tsv"]]`) or be fully-specified; missing fields inherit `csv` defaults. Shape follows `header`: with header → `[sequence map]`; without → `[sequence array]`.
- `parse-with-schema` — `schema` maps column-name → type atom (`:int` / `:float` / `:decimal` / `:bool` / `:string` / `:date` / `:datetime`); the type may equally be written as a string (`'int'`, `'decimal'`). Cells in the schema are coerced; absent columns stay strings. `:decimal` reads a numeral cell (digits, an optional sign, at most one `.` with digits after it) as an exact `decimal`, its digits kept — `0.10` is `0.10`, never the float `1.0e-1`. The type set is closed: a schema naming any other type, in either spelling (`'nonsense'`, `:Int`), or a value that is not a type name, is refused at the call — before any row is read, on empty input too — with `CXER1505 E_CSV_SCHEMA_INVALID` naming the column and the type (csv-043, csv-044, csv-045, csv-046; GAPS-1, cx-private#1813 §11). Coercion failure raises `CXER1504 E_CSV_COERCION_FAILED` (strict) or is collected (lenient). Types are never auto-inferred without a schema.

- `rows` / `rows-with-dialect` — read a CSV file off an `io` handle (`[$io:open path "r"]`) **a record at a time**: a lazy `[iterator any]` of the same row values `parse` / `parse-with-dialect` answer — the header read once, a record spanning lines while a quoted field holds a line break, blank lines skipped per `skip-empty-lines` — so `[?for]` and `[?reduce]` consume a file of any size holding one row (RULED: STREAM-1, cx-core-code#95). A record that is malformed (`CXER1500`) or whose field count differs from the header's (`CXER1503`) is **that row's item**, an `[err]`, naming its row as `parse` does; `on-error` does not apply (the consumer decides whether to go on). Reading is a `read` effect, charged at each pull as `io:read-line` is. The iterator is a host pull source, as `io:line-iter` is: it is bounded by the file it reads, so the generator force budget (EV-BUDGET) never refuses it for its length. It is single-use: a second walk is `CXER0105`, since a handle is read once (RULED: STREAM-1, cx-core-code#131). `rows` is `rows-with-dialect` under the default `csv` dialect.


- `rows` with `{types: T}` — **typed loading** (cx pivots, cx-core-code#253): the walk `rows` makes, with the columns `T` names cast as each row is read, so the yielded row already holds typed values (what pandas' `read_csv(dtype=…)` does). `T` is a map of column name to type (`{types: {qty: :int, price: :decimal}}`), a list of types in header order (`{types: (:int, :decimal, :text)}`; the columns past the list stay text), or `:infer`. A type is one of `rows-with-schema`'s (an atom or a string), with `:text` the same as `:string`; a column `T` does not name, and a `:text` column, stays text. An empty cell in a typed column is `null`, not an error. A cell that does not cast is the walk's **last item**, `CXER1504 E_CSV_COERCION_FAILED` naming the row — numbered from 1 at the first row after the header, the header not counted — and the column and quoting the cell; the rows before it stand. `:infer` reads the file once to its end and gives each column the narrowest of `:int`, `:decimal` and text that holds every non-empty cell of it — never `:float`, so a cell written `1e5` makes its column text — and a column with no non-empty cell stays text; the walk then starts at the first row after the header (a standard stream, which cannot be read twice, is refused). An option other than `types`, a type outside the closed set, a column the header does not name, a list longer than the header, or a `types` value that is none of the three forms is refused at the call with `CXER1505 E_CSV_SCHEMA_INVALID` (csv-253-typed-rows-cast-the-named-columns, csv-253-typed-rows-a-list-in-header-order, csv-253-typed-rows-a-bad-cell-names-row-and-column, csv-253-typed-rows-infer, csv-253-typed-rows-refuse-at-the-call). `rows` without options is untyped, as above.
- `rows-with-schema` — read a CSV file off an `io` handle a record at a time, as `rows` does (the default `csv` dialect, the header read once, a `read` effect at each pull, single-use), under a declared shape: each row is the map `rows` answers with every declared column's field checked and converted, and the first row outside the shape **ends the load** (cx-core-data#83 row 4; columnar.md §4.4). The schema maps a column name to its form:
  - a type, as `parse-with-schema` takes it (`:int` `:float` `:decimal` `:bool` `:string` `:date` `:datetime`, an atom or a string);
  - or a map `{type: T, missing: null, pattern: P, formats: (F …)}`, where only `type` is required. `missing: null` reads an empty field as `null`; without it an empty field is outside the shape for every type but `:string`. `pattern` is an RE2 pattern (cx-stdlib re) the field's whole text must match before it is converted, as `re:matches` answers. `formats`, for `:date` only, lists the ICU/LDML date patterns (time.md §3.7: `yyyy`, `MM`, `M`, `dd`, `d`; every other character stands for itself) a field may be written in; the field is read under the first that fits it, must name a real day, and is kept as the ISO `date` (`yyyy-MM-dd`). Without `formats` a `:date` field is `yyyy-MM-dd`.

  An `:int` field is an optional sign and digits within the 64-bit range; the other types convert as `parse-with-schema` converts them. A column the schema does not name stays text. The schema is checked at the call, before any row is read: a type outside the closed set, a key other than those four, a `missing` other than `null`, a `pattern` that does not compile, `formats` on a type other than `:date` or a format with another letter, and a declared column the header does not name are each refused with `CXER1505 E_CSV_SCHEMA_INVALID` naming the column. A field outside its column's form is that row's item, `CXER1504 E_CSV_COERCION_FAILED` naming the row (the header is row 1, as `parse` counts) and the column and quoting the field; a malformed record (`CXER1500`) or a field count unlike the header's (`CXER1503`) is that row's item as under `rows`. Unlike `rows`, the walk ends at that item: the rows before it stand, no record after it is read, and a program that keeps the rows holds the `[err]` that says where the file left its shape.

CSV is never auto-typed — leading-zero IDs, ZIP codes, and ambiguous dates make inference a footgun. `rows`' `{types: :infer}` is the one inference, and only when the program asks for it by name; it never picks a float or a date.

**The ingest auto-typing split (stream 16, L67 — deliberate).** This
module's no-auto-typing default is one half of a deliberate boundary:
the **conversion lane** (whole-document import — `cx --from=csv`, the
`cx_from_*` C ABI; spec/03-approved/core/conversions.md §8.2) DOES auto-type with
column narrowing, as a documented inference step with caller-schema
precedence and quoted-fields-stay-strings. A programmatic parsing
primitive must never guess; a whole-document importer must be useful
without ceremony. Different jobs, different defaults; both normative.

The `[returns [sequence any]]` clause covers both cases since the element shape depends on `header`.

**Lenient mode.** A dialect `[on-error "collect"]` (default `"raise"`) returns a `[csv-result …]` element instead of raising:

```cx
[csv-result
  [rows [sequence …]]
  [errors [sequence
    [error row=12 message="unterminated quoted field"]
    [error row=40 message="score: cannot coerce \"n/a\" to :int"]]]]
```

### §3.2. Emitting

```
[?def emit              scope=public pure [returns string] ($rows::[sequence any]) ...]
[?def emit-with-dialect scope=public pure [returns string] ($rows::[sequence any] $dialect::element) ...]
```

For map rows the column set is the **union of all rows' keys, in first-seen order**; a row missing a column emits empty string (heterogeneous rows are not an error). For array rows columns are positional; ragged arrays pad to the longest row. Cells containing the delimiter, quote, or newline are quoted-and-escaped per RFC 4180.

Pin column set/order via `[columns [sequence …]]` inside the dialect element. Listed-only keys are emitted; unlisted keys are dropped.

```
[?def write scope=public impure [returns null] ($rows::[sequence any] $path::string $opts::map {}) ...]
```

`[$csv:write rows path {columns: (…)}]` (cx pivots, cx-core-code#256) writes `emit`'s text to the file at `path` in one call and answers `null`: the columns are the union of the row keys in first-seen order, or the `columns:` listed (as `[columns …]` pins them); cells are quoted as the reader reads them, so `[$csv:rows [$io:open path "r"]]` gives the same rows back — text for text, a decimal keeping its digits, `null` an empty cell. It is security.md §2.1's `write` effect point: the write grant and roots are charged before any byte is written (`CXER0271` without the grant); an option other than `columns` is `CXER0100`; a path that cannot be opened is the io error (`CXER3401`, `CXER3402`, …) naming the path. With io compiled out it is not callable.

### §3.3. Built-in dialects

```
[?def dialects-builtin scope=public pure [returns map] () ...]
```

Returns the seven built-in dialects keyed by name:

```cx
[?let [= $dialects [$csv:dialects-builtin]]
      [= $tsv-dialect $dialects/tsv]
  [$csv:parse-with-dialect $bytes $tsv-dialect]]
```

## §4. Edge cases

- **Quoting** — fields containing the delimiter, quote, or newline MUST be quoted on emit (`csv-026`, `csv-027`, `csv-042`). Doubled-quote escape is the default (`"He said ""hi"""`); backslash escape is opt-in via `escape: "backslash"`.
- **Line terminators** — `"auto"` accepts CRLF/LF/CR on input and emits LF; `"crlf"` and `"lf"` are strict. Trailing newline optional on input; always present on output.
- **Whitespace** — preserved by default in unquoted fields. `trim-whitespace: true` strips. Quoted fields are never trimmed.
- **Empty lines and rows** — `skip-empty-lines: true` (default) ignores blank lines; a row of only delimiters is non-empty with empty cells.
- **Unicode** — UTF-8 throughout. BOM at input start is silently consumed; output never emits BOM.
- **Header names verbatim** — `"First Name"` becomes the map key `"First Name"`; no normalization.
- **Type coercion** — strings by default; typed cells opt-in via `parse-with-schema`. Coercion failure raises `CXER1504` (strict) or is collected (lenient).

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER1500` | `E_CSV_MALFORMED` | `parse` / `parse-with-dialect` on unparseable input (strict mode) |
| `CXER1501` | — | Reserved for future CSV encoding-class error (e.g. invalid UTF-8) |
| `CXER1502` | `E_CSV_DIALECT_INVALID` | `parse-with-dialect` / `emit-with-dialect` when the supplied dialect resolves to a missing required field (`delimiter`, `quote-char`, `escape`, `line-terminator`) or to an invalid `delimiter` (empty string, or more than one character) — see §2.2 *Validity*. Validation runs identically before any parse or emit work. |
| `CXER1503` | `E_CSV_FIELD_COUNT_MISMATCH` | row has different field count than header |
| `CXER1504` | `E_CSV_COERCION_FAILED` | `parse-with-schema` cell coercion failure (strict mode); `rows-with-schema`'s row outside the shape (that row's item, the last) |
| `CXER1505` | `E_CSV_SCHEMA_INVALID` | `parse-with-schema` / `rows-with-schema` when the schema names a type outside the closed set of §3.1 (an unknown name as an atom or a string, or a value that is not a type name); raised at the call, before any row is read (cx-private#1813 §11) |

Under `[on-error "collect"]`, `CXER1500` / `CXER1504` are collected into the `[csv-result]` error list instead of raised.

## §6. Conformance fixtures

Under `conformance/stdlib/csv.cxd`:

- RFC 4180 §2 round-trip across 10 example shapes.
- With-header round-trip: `parse` of headered input yields `[sequence map]` keyed by header strings.
- Headerless round-trip: `header:false` yields `[sequence array]` of positional cells.
- Quoted fields with delimiter, newline, and doubled-quote / backslash-quote escape.
- TSV / PSV / Excel-CRLF dialect parsing.
- Header verbatim: `"First Name"` and `"e-mail"` survive as exact map keys.
- Union-of-keys emit: heterogeneous map rows infer columns first-seen-union; missing columns emit empty cell.
- Ragged headerless arrays pad to longest row.
- Pinned `[columns [sequence …]]` uses exact column set/order.
- `write` round-trips through `rows`, pins `{columns: (…)}`, names an unopenable path and is refused without the write grant (`csv-256-*`).
- Schema-typed parse coerces `:int` / `:float` / `:decimal` (exact) / `:bool` / `:date`; uncoercible raises `CXER1504` (strict) or collects (lenient); an unknown schema type raises `CXER1505` at the call.
- `rows-with-schema` keeps an int-or-missing column, a five-digit text column's leading zeros and a day written in two patterns exactly, ends the walk at the first row outside the shape naming the row and the column, and refuses an invalid schema at the call.
- `rows` with `{types: …}` casts the named columns (a map, a list in header order, or `:infer`), reads an empty typed cell as `null`, ends the walk at a cell that does not cast naming its row (the header not counted) and column, and refuses an invalid option at the call.
- Strict raises `CXER1500`; `[on-error "collect"]` yields `[csv-result [rows …] [errors …]]`.
- BOM stripping; empty input → empty sequence; trailing newline optional.

## §7. Cross-references

- [`spec/03-approved/core/conversions.md §8`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md) — cross-format CSV conversion (CLI / Document-level); this module is the in-program library form.
- [`spec/03-approved/stdlib/README.md`](README.md) — sub-package surface enumeration.
- RFC 4180 — CSV format.
