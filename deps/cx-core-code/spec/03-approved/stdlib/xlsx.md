# `cx-stdlib/xlsx` — spreadsheet codec: xlsx and ods

```cx
[module-meta name=xlsx ring=1 tier=A status=current
  [standard ref='ECMA-376' title='Office Open XML File Formats — SpreadsheetML']
  [standard ref='ISO/IEC 26300' title='Open Document Format — spreadsheet documents']]
```

**Status:** Current

Normative reference for the `cx-stdlib/xlsx` sub-package (cx-core-code#157, split from
cx-private#1983; the bar is the owner's comment of 2026-10-20 on #157).

---

## §1. Scope

`cx-stdlib/xlsx` is a spreadsheet **codec**: it converts between the CXDM `bytes` scalar kind and
the two zip-packaged XML spreadsheet formats — OOXML SpreadsheetML (`.xlsx`) and OpenDocument
spreadsheet (`.ods`) — and it reads and writes an `.xlsx` **a row at a time** off an `io` handle,
so a sheet larger than memory streams through `[?for]` and `[?reduce]` as a csv file does
(RULED: STREAM-1, the `csv:rows` precedent). Capability groups:

- Parsing — workbook bytes → a **workbook map** (§2): every sheet, every cell typed, formulas as
  text beside their cached values, number formats and styles, column widths, merged ranges,
  defined names.
- Emitting — a workbook map → workbook bytes, deterministic (§5).
- Streaming — `rows` reads one sheet off a handle a row at a time; `writer` / `write-sheet` /
  `write-row` / `finish` write a workbook to a handle a row at a time, holding no sheet in memory.
- ods — `parse-ods` / `emit-ods` over the same workbook map, at the capability of pandas' `odf`
  engine: typed cell values per sheet, no formulas, no styles.

Pure codec work takes and answers `bytes`; file I/O composes with [`cx-stdlib/io`](io.md), the same
codec/transport split [`zip`](zip.md) draws. The zip container is read and written here, never
through `cx-stdlib/zip`'s public surface: a streaming read needs the entry inflated as it is
scanned, and a streaming write needs the entry deflated as rows arrive, which a whole-archive
codec cannot do.

Distinct from `cx-stdlib/csv`: a csv cell is text until a schema types it; a spreadsheet cell
**carries its type**, so this module types every cell from the file and never infers.

## §2. The workbook map

A workbook is a map (the [`csv`](csv.md) row and [`zip`](zip.md) entry precedent: records are
maps and arrays, never synthesized elements).

```cx
{sheets: ({name: 'Sales',
           rows: ([ 'sku', 'qty', 'when' ],
                  [ 'A-1', 3, 2026-10-20 ],
                  [ 'A-2', 1.5, 2026-10-21T09:30:00 ]),
           columns: ({min: 1, max: 1, width: 14.0}),
           merged: ('A1:C1')}),
 defined-names: ({name: 'Total', refers-to: 'Sales!$B$2:$B$3'}),
 date-system: :epoch-1900}
```

### §2.1. Keys

**Workbook** (`parse` answers every key; `emit` reads the ones present):

| Key | Kind | Meaning |
|---|---|---|
| `sheets` | sequence of sheet maps | In workbook order. At least one on `emit` (`CXER7503` on none). |
| `defined-names` | sequence of maps | `name` (string), `refers-to` (string, the formula text as stored, e.g. `'Sales!$B$2:$B$3'`), and `sheet` (string, present only for a sheet-local name). `()` when none. |
| `date-system` | atom | `:epoch-1900` (default) or `:epoch-1904`: the epoch the file's date serials count from. `parse` reports it; `emit` honors it. |

**Sheet:**

| Key | Kind | Meaning |
|---|---|---|
| `name` | string | 1–31 characters, none of `\ / ? * [ ] :`, unique in the workbook (`CXER7503` otherwise on `emit`). |
| `rows` | sequence of arrays | One array per row from row 1 to the last row with a cell. Each array runs from column 1 to the sheet's last used column, so every row of a sheet has the same length; a cell that is absent in the file is `null`. |
| `columns` | sequence of maps | `min` / `max` (ints, 1-based, inclusive) and `width` (float, in character units as the file stores it). `()` when none. On `emit` and `write-sheet-with-opts` an entry may also carry `locked` (bool): `locked: false` makes the columns' cells unlocked — the `<col>` carries the unlocked format, so the empty cells are open, and a cell written in the columns takes it unless its own style says `locked` (§2.5). `parse` does not report it. |
| `merged` | sequence of strings | Ranges `'A1:C1'`. `()` when none. |
| `protect` | bool | `emit` and `write-sheet-with-opts` only: `true` writes `<sheetProtection sheet="1" objects="1" scenarios="1"/>` in the worksheet part, so Excel and LibreOffice refuse an edit to a locked cell (every cell is locked unless a column or its style says otherwise). No password is written: Excel's legacy sheet-password hash is trivially bypassed, so protection here is a guard against accidental edits — a template's header row and version cell — never security. `parse` and `rows` ignore protection and do not report the key. |

### §2.2. Cell values — the `:values` shape

The default shape. A cell is one CXDM value:

| File cell | Value |
|---|---|
| number whose stored text carries no `.`, `e` or `E` (and fits an int) | `int` |
| number, otherwise | `float` |
| number under a date format (§2.4), integral, the format carrying no time symbol | `date` |
| number under a date format, otherwise | zoneless `datetime` |
| number under a time-only format, `0 ≤ n < 1` | `time` |
| number under an elapsed-time format (`[h]`, `[mm]`, `[ss]`) | `duration` |
| text (shared, inline or a formula's text result) | `string` |
| boolean | `bool` |
| error (`#DIV/0!`, `#N/A`, …) | `string`, the error text |
| ISO date cell (`t="d"`) | `date` or `datetime` by the text |
| a formula cell | its **cached value**, typed by the rows above; `null` when the file caches none |
| absent | `null` |

The number reading is openpyxl's: the file's `<v>1</v>` is the int `1`, `<v>1.5</v>` and
`<v>2.0</v>` floats; every number in a spreadsheet is an IEEE double, so a `decimal` is never
invented. Writing is the inverse: an `int` is written as its digits, a `float` always with a
`.` or an exponent (`2.0`), so a value reads back in the kind it was written; a `decimal` or
`bigint` is written as a double.

### §2.3. Cell maps — the `:cells` shape

Under `parse-with-opts` / `rows-with-opts` `{shape: :cells}` a cell is a map, and an absent cell
is still `null`:

| Key | Kind | Present |
|---|---|---|
| `value` | as §2.2 | always (`null` for a formula with no cached value) |
| `type` | atom | always: `:number`, `:text`, `:bool`, `:date`, `:datetime`, `:time`, `:duration`, `:error`; `:empty` for a formula cell with no cached value |
| `formula` | string | a formula cell: the formula text without the leading `=` |
| `number-format` | string | a cell whose number format is not `General`: the format code (a built-in id's code, or the custom code as stored) |
| `style` | map | a cell whose style differs from the default in any key of §2.5 |

The same map is what `emit` and `write-row` accept in a row beside plain values: a row's item is
either a value (§2.2) or a cell map (`value` optional when `formula` is given). An unknown key
in a cell map is `CXER7503`.

### §2.4. Dates

A date serial counts days from the workbook's epoch — `1899-12-30` under `:epoch-1900`, `1904-01-01`
under `:epoch-1904` — with the day's fraction as the time of day. Reading follows openpyxl's
`from_excel` exactly, so a workbook reads the same here and there: the fraction is rounded to the
millisecond; under `:epoch-1900` a serial `0 < n < 60` is one day later than the epoch arithmetic says
(the 1900 leap-year defect: serials 59 and 60 both read `1900-02-28`); a serial `0 ≤ n < 1` under
a date format is a `time`. Writing is `to_excel`'s inverse: a `date` or `datetime` before
`1900-03-01` under `:epoch-1900` is one serial lower; a `time` is its day fraction; a `duration` is its
length in days.

A cell is a date cell when its number format is one of the built-in date ids (14–22, 27–36,
45–47, 50–58) or a custom code that, after its quoted sections, bracketed sections and escaped
characters are removed, contains a date symbol (`d m y h s`, either case). A format is
time-only when its date symbols are only time symbols (`h m s` beside `h` or `s`, `AM/PM`); it
carries a time symbol when `h`, `s` or `AM/PM` survives the removal. An elapsed format carries
`[h]`, `[mm]` or `[ss]`.

On `emit` and `write-row` a `date` value gets the built-in format `yyyy-mm-dd` (id 14 is
locale-dependent; the custom code is stable), a `datetime` `yyyy-mm-dd hh:mm:ss`, a `time`
`hh:mm:ss`, a `duration` `[h]:mm:ss`, unless the cell map names a `number-format` of its own.

### §2.5. Styles

A `style` map's key set is closed (README §4.1):

| Key | Kind | Values |
|---|---|---|
| `font-name` | string | e.g. `'Calibri'` |
| `font-size` | float or int | points; `parse` answers the file's number by §2.2's rule (`12` as an int, `10.5` as a float) |
| `bold`, `italic`, `strike` | bool | |
| `underline` | atom | `:single`, `:double`, `:none` |
| `font-color` | string | `'RRGGBB'`, six hex digits |
| `fill` | string | `'RRGGBB'` solid fill |
| `align` | atom | `:general`, `:left`, `:center`, `:right`, `:justify` |
| `valign` | atom | `:top`, `:center`, `:bottom` |
| `wrap` | bool | |
| `border` | atom or map | one line style for all four sides — `:thin`, `:medium`, `:thick`, `:dashed`, `:dotted`, `:double`, `:hair`, `:none` — or a map of `top` / `bottom` / `left` / `right` to one |
| `locked` | bool | `emit` and `write-row` only: `false` writes the cell's format with `<protection locked="0"/>`, so the cell stays editable on a sheet with `protect` (§2.1); `true` locks a cell in a column declared `locked: false`. A cell is locked by default, as in Excel. `parse` never reports it: reading ignores protection. A range is unlocked by giving its cells this style (an empty cell as `{value: null, style: {locked: false}}`) |

`parse` reports a key only when the cell's style sets it, in the table's order; a color's alpha
byte is dropped (`FFFF0000` reads `'FF0000'`); a color is reported only when the file states
it as an explicit `rgb` value (a theme or indexed reference is absent, the palette and the
theme part are not resolved); a border style or an alignment outside the table's sets reads as
absent, as does the default vertical alignment; a border whose four sides
share one style reads as the atom, otherwise as the map naming only the sides that are set
(on write, a side given as `:none` is unset). A font size outside 1–409 or a column width
outside 0–255 is `CXER7503`. `emit` dedupes styles into the stylesheet, so a workbook of a
million cells in two styles carries two entries.

### §2.6. The `:records` shape

`{shape: :records}` reads a sheet as `csv:parse` reads a file: the first row is the header, and
every later row is a map keyed by the header's strings verbatim (a header cell that is not text
is keyed by its rendered image; a `null` header cell is keyed by its column letter). Values are
§2.2's. A sheet with no rows is an empty sequence.

## §3. Public function surface

### §3.1. Parsing

```
[?def parse           scope=public pure [returns map]            ($workbook::bytes) ...]
[?def parse-with-opts scope=public pure [returns map]            ($workbook::bytes $opts::map) ...]
[?def sheet-names     scope=public pure [returns [sequence string]] ($workbook::bytes) ...]
```

- `parse` — `parse-with-opts` under `{}`: every sheet, the `:values` shape.
- `parse-with-opts` — `opts` keys (closed): `shape` (`:values` default, `:cells`, `:records`);
  `sheets` (a sequence of sheet names or 1-based positions; default every sheet, in workbook
  order; a name or position no sheet has is `CXER7502`). An unknown key or value is `CXER7503`.
- `sheet-names` — the sheet names in workbook order, read from the workbook part alone; an ods
  answers its table names.

The input is identified by content, never by a name: a zip whose first entry is the ods
`mimetype` is read as ods by `parse` too (and `emit` never writes one).

### §3.2. Emitting

```
[?def emit scope=public pure [returns bytes] ($workbook::map) ...]
```

Writes a complete `.xlsx`: content types, the package and workbook relationships, the workbook
part (sheets, defined names, the date system), one worksheet part per sheet (column widths,
the cells, merged ranges), one shared-strings part (every text cell, deduplicated), one
stylesheet (number formats, fonts, fills, borders and cell formats, deduplicated), and the two
document-properties parts with fixed timestamps (§5). A row's item is a value (§2.2) or a cell
map (§2.3). Rows may be ragged: a short row leaves its remaining cells absent. A formula cell is
written as its formula text and its cached value when one is given.

### §3.3. Streaming read

```
[?def rows           scope=public impure [returns [iterator any]] ($handle::element $sheet::any) ...]
[?def rows-with-opts scope=public impure [returns [iterator any]] ($handle::element $sheet::any $opts::map) ...]
```

Read one sheet of an `.xlsx` off an `io` handle opened for reading (`[$io:open path "r"]`) **a
row at a time**: a lazy `[iterator any]` of the rows `parse` answers for that sheet, so `[?for]`
and `[?reduce]` consume a sheet of any size holding one row. `$sheet` is a name (string) or a
1-based position (int); absent is `CXER7502`. `opts` takes `shape` as §3.1 (the `:records`
header is the first row). The handle must be a seekable file (`CXER7505` for a standard
stream or a pipe): the central directory is read from the end, the shared-strings part is read
whole (it is bounded by the distinct strings), and the worksheet part is inflated and scanned
through a fixed window as rows are pulled — the sheet never sits in memory, inflated or not.
Reading is a `read` effect, charged at each pull as `io:read-line` is. The iterator is a host
pull source, as `csv:rows` is: bounded by the file it reads, never refused by the generator force
budget; single-use (a second walk is `CXER0105`). A malformed row — a row number that goes
backwards included — is that row's item, an `[err]` `CXER7500`, and the walk goes on past it
only if the consumer does. A streamed row's width is the sheet's `dimension` element when the
file carries one and otherwise its own last cell, since the rectangle of §2.1 is known only once
the sheet has been read whole: `rows` may answer ragged rows where `parse` answers rectangular
ones. `rows` over an ods is `CXER7501`; a `$sheet` that is neither a string nor an int is
`CXER7503`.

### §3.4. Streaming write

```
[?def writer                scope=public impure [returns element] ($handle::element) ...]
[?def writer-with-opts      scope=public impure [returns element] ($handle::element $opts::map) ...]
[?def write-sheet           scope=public impure [returns null]    ($writer::element $name::string) ...]
[?def write-sheet-with-opts scope=public impure [returns null]    ($writer::element $name::string $opts::map) ...]
[?def write-row             scope=public impure [returns null]    ($writer::element $row::array) ...]
[?def finish                scope=public impure [returns null]    ($writer::element) ...]
```

Write an `.xlsx` to an `io` handle opened for writing **a row at a time**. `writer` answers an
opaque writer element over the handle; `writer-with-opts` takes `defined-names` and
`date-system` as §2.1. `write-sheet` ends the sheet in progress, if any, and starts the named
one; `write-sheet-with-opts` takes `columns`, `merged` and `protect` as §2.1 (all must be known when
the sheet starts: widths precede the cells in the part, and the merged ranges and the protection
are written when the sheet ends). `write-row` appends one row (values or cell maps, as `emit` takes) to the sheet in
progress. `finish` ends the last sheet, writes the workbook, styles, relationships, properties
and content types, then the zip central directory, and flushes; the handle stays open for the
caller to close, as `csv:rows` leaves its handle. The writer holds the styles seen (deduplicated)
and one zip entry's running CRC and size; text cells are written inline, so no shared-strings
table grows with the rows, and no `dimension` element is written (it cannot be known where it
sits). The handle must be an empty writable file (`CXER7505` otherwise: the package's offsets
count from its first byte). A row refused with `CXER7503` writes nothing and takes no row number.
`finish` with no sheet started is `CXER7503`, as is a defined name whose sheet was never written
(caught at `finish`). Every verb here is a `write` effect. A verb out of order — `write-row`
with no sheet started, anything after `finish`, `finish` twice — is `CXER7504`.

### §3.5. ods

```
[?def parse-ods scope=public pure [returns map]   ($document::bytes) ...]
[?def emit-ods  scope=public pure [returns bytes] ($workbook::map) ...]
```

`parse-ods` answers the workbook map of §2 in the `:values` shape: every table a sheet, cells
typed from `office:value-type` (`float` → int or float by §2.2's rule; `percentage` and
`currency` → float; `string` → string; `boolean` → bool; `date` → date or datetime by
`office:date-value`; `time` → duration by `office:time-value`), repeated rows and columns
expanded, covered (merged-away) cells `null`, `merged` from the spanned cells, `columns` from
the column styles' widths where they are stated. `defined-names` is `()` and `date-system`
`:epoch-1900` (ods carries dates as text). `emit-ods` writes `mimetype` first and stored, the
manifest, `content.xml` with every sheet's typed cells, and minimal `styles.xml` and
`meta.xml`; formulas write their cached values, and styles, widths, merges and protection
(`locked`, `protect`: checked as `emit` checks them) are not written —
the capability pandas' `odf` engine reads and writes, no more. Where ODF says more than pandas
reads, the file is believed: paragraphs of one cell join with a line break, `text:tab` reads
as a tab, a cell with text and no value type is a string, an error cell reads its text. An
empty text cell reads `null` (pandas writes a missing value so). A stated column width (cm, mm,
in, pt, pc or px) is reported in character units, the length in centimeters over 0.1865 to two
decimals. A string holding a control character XML 1.0 cannot carry (other than tab, line feed
and carriage return) is `CXER7503` on `emit-ods`; sheet names follow §2.1's rule. A `time`
of a day or more writes correctly (`PT36H05M00S`) though pandas cannot read it back.

## §4. Edge cases

- **Empty sheet** — `rows` is `()`; `emit` writes an empty `sheetData`.
- **Ragged input** — `emit` / `write-row` accept rows of differing length; `parse` always answers
  rectangular rows (§2.1).
- **Text** — rich-text runs concatenate to one string; `xml:space="preserve"` whitespace is kept;
  a text cell is written inline (`t="inlineStr"`) by the streaming writer and shared (`t="s"`)
  by `emit`; both read everywhere. ECMA-376's `_xHHHH_` escapes decode on read, scanning once
  left to right (`_x005F_x0041_` reads `_x0041_`), and a control character or a literal
  `_xHHHH_` in a value is written with them.
- **Names and ranges** — sheet names are unique ignoring case; a defined name is a valid
  spreadsheet name, unique within its scope; column ranges ascend and do not overlap; a merged
  range covers two or more cells, its top-left corner first, and merged ranges do not overlap;
  a leading `=` on a formula is dropped; a cell map with neither `value` nor `formula`, a NaN or
  an infinity, are refused — every one `CXER7503` naming the fault.
- **Booleans and errors** — `t="b"` and `t="e"` cells; `emit` writes a `bool` as `t="b"`.
- **Shared formulas** — a cell that shares a formula (`t="shared"` with a `si`) reads its own
  formula text when the file stores it; a follower that stores none reads the master's text
  **translated to its own cell** (ECMA-376 Part 1 §18.3.1.40): every relative row and column of
  a cell reference shifts by the follower's offset from the master, a `$`-anchored part stays,
  string literals, quoted sheet names and function names are copied, a whole-column or
  whole-row range shifts too, and a reference moved off the sheet reads `#REF!` — what Excel
  shows and openpyxl reads: with B3's master `A3*2`, B4 reads `A4*2` (cx-core-code#181, RULED:
  IDIOM-1; `xlsx-101-hand-written-package-cells`, test_xlsx_translate_formula_core181).
- **Dimension** — the sheet's `dimension` element is advisory; the rows and columns actually
  present decide the rectangle. A cell element with a style and no value counts as present
  (openpyxl counts it): it reads `null`, and `{value: null, type: :empty, style: …}` under
  `:cells`. A `t="d"` cell holding only a clock reads as a `time`. A `<col>` with no width is
  left out of `columns`.
- **ods through `parse`** — `parse` and `parse-with-opts` read an ods by content (§3.1), and
  `shape` and `sheets` apply to it as to an xlsx; `:cells` cell maps of an ods carry `value`
  and `type` only.
- **1904** — `workbookPr date1904="1"`; `emit` writes it only under `date-system: :epoch-1904`.
- **Encrypted or non-spreadsheet input** — an OLE compound file (an encrypted or legacy `.xls`)
  is `CXER7501`; bytes that are not a zip, or a zip with no workbook part, are `CXER7500`.
- **Limits** — a sheet name over 31 characters, a row above 1,048,576 or a column above 16,384
  is `CXER7503` on write; a text cell over 32,767 characters is written as the file format
  allows and read back whole.

## §5. Determinism

`emit` and `emit-ods` are pure: two emits of equal input are byte-identical. The parts are
written in a fixed order with fixed zip timestamps (the DOS epoch) and fixed document
properties (`created` and `modified` `1970-01-01T00:00:00Z`, no author), and every deflate
stream is this module's own block emitter (fixed Huffman codes over LZ77 matches, a stored block
where that is smaller, independent blocks of at most 64 KiB), a deterministic pure function of
the part's bytes. The streaming writer uses the same emitter block by block as rows arrive, so
`emit` and the writer produce the same stream for the same part bytes. A package past 4 GiB is
`CXER7501`.

## §6. Performance

The bar (owner, 2026-10-20, #157): time and peak RSS at or better than python-calamine on
read and XlsxWriter on write, interpreted cx against those Python 3.12 stacks, on one workbook
of five sheets with 200,000 rows each (mixed numbers, text and dates), quiet ×3, the table on
#157 with box, load and head; excelize (Go) and the multi-core cell recorded, not judged.
`scripts/xlsx_bench.cx` is the rerunnable measurement; `scripts/xlsx_crosscheck.cx` is the
Python cross-check (a workbook written here reads identically in openpyxl, and the reverse; an
ods likewise with pandas).

## §7. Error codes

Band `CXER7500–CXER7599` is allocated to `cx-stdlib/xlsx` (the governance.md §9.6 row lands
with this module's pin).

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER7500` | `E_XLSX_MALFORMED` | Bytes that are not a zip, a zip with no workbook or content part, a part that is not well-formed XML, a cell reference or range that does not parse, a sheet entry the workbook names but the package lacks; as a `rows` item, a row that cannot be read |
| `CXER7501` | `E_XLSX_UNSUPPORTED` | Input that is valid and this codec declines: an OLE compound file (encrypted, or a legacy `.xls`), a zip entry with a compression method other than store or deflate, an encrypted zip entry |
| `CXER7502` | `E_XLSX_SHEET_NOT_FOUND` | `parse-with-opts` `sheets`, `rows` naming a sheet the workbook lacks |
| `CXER7503` | `E_XLSX_INVALID` | An ill-formed workbook map, sheet, row item, cell map, style, name or range on `emit` / `write-*`; an unknown option key or value; a sheet name that is empty, too long, carries a reserved character or repeats |
| `CXER7504` | `E_XLSX_WRITER_STATE` | A streaming-write verb out of order (§3.4) |
| `CXER7505` | `E_XLSX_HANDLE` | `rows` / `writer` over a handle that is not a seekable file, or opened in the wrong mode |

A handle closed under a walk or a writer is `io`'s `CXER3409`.

## §8. Conformance fixtures

Under `conformance/stdlib/xlsx.cxd` (the codec cases pure: a workbook emitted in the case, or a
reference workbook carried as base64 and decoded with `bytes:from-base64`; the handle verbs'
cases run under `grant='read write' packs=io` over a file the case writes first; the
memory-bounded streaming of a large sheet is the V unit lane `vcx/tests/xlsx_stream_test.v`):

- `emit` → `parse` round-trip: sheet names and order, every typed cell kind of §2.2, `null` for
  absent cells, rectangular rows, a formula with and without a cached value, number formats, every
  style key, column widths, merged ranges, defined names, the 1904 date system.
- `parse` of reference workbooks written by openpyxl, XlsxWriter, Excel and LibreOffice: shared
  and inline strings, rich text, booleans, errors, ISO date cells, shared formulas, built-in and
  custom date formats, a time-only and an elapsed format, theme and indexed colors.
- `:cells` and `:records` shapes; `sheets` selection by name and position; `sheet-names`.
- Determinism: two emits of equal input compare equal (`bytes:equals`).
- Protection: a workbook emitted with one protected sheet and an unlocked column reads back
  through `parse` exactly as the same workbook without them does, its worksheet part carries
  `<sheetProtection` and its stylesheet
  `<protection locked="0"/>`; a cell's `locked` overrides its column's; the same through the
  streaming writer; `emit-ods` checks both and writes neither; a `protect` or `locked` that is
  not a bool is `CXER7503`.
- The date rules of §2.4 at the edges: serials 1, 59, 60, 61, a fraction, `0 ≤ n < 1`.
- `parse-ods` of a reference document written by pandas and by LibreOffice; `emit-ods` →
  `parse-ods` round-trip; `emit-ods` → pandas reads it (the cross-check script).
- Refusals: every code of §7 from the pure verbs; the handle and state codes in the V lane.

## §9. Cross-references

- [`spec/03-approved/stdlib/zip.md`](zip.md) — the zip container and the deflate emitter.
- [`spec/03-approved/stdlib/io.md`](io.md) — the handles `rows` and `writer` take.
- [`spec/03-approved/stdlib/csv.md`](csv.md) — the row shapes and the `rows` precedent.
- [`spec/03-approved/stdlib/time.md`](time.md) — the date, datetime, time and duration kinds.
- ECMA-376 Part 1 §18 (SpreadsheetML); ISO/IEC 26300 (OpenDocument).
