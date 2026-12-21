# Columns: shaped record lists in Arrow's columnar layout, one fused pass, one library (cx-private#1957)

**Status:** WORKING: a design for the owner's review, written under the owner's decision of
2026-10-20 on cx-private#1957 ("one representation, one execution path, one standard library, parity
or better than the competition"). It changes no observable semantics, so it amends no approved
specification. The authority for that is
`cx-core-code:spec/03-approved/core/runtime_representation.md` §2 (L86): representation-transparency
is normative, and the representation itself is quality-of-implementation. Four things that document
makes normative bind this one: the boundary rule (§4), the columnar type lattice (§5, which is
data-bin §3.10.3), column-level copy-on-write (§6) and honest reporting (§7).

**Owner of each part:** the layout (§4) is cx-core-data's, like the record representation since the
extraction (cx-private#1925). The execution (§5) is cx-core-code's evaluator, under the planar algebra
(`cx-core-code:spec/03-approved/core/planar_algebra.md`). The library (§6) is cx-core-code's
`cx-stdlib`. Each part is filed as its own issue (§8) and cross-references this document.

**Every number in this document was measured on box-2** (Apple M3 Ultra, 28 cores, 96 GB). The rows
are x3 interleaved, one process per query, and each process started at load1 < 3.5 and ended at
load1 < 4. The setup is in §9, and the raw rows are in https://github.com/cx-home/cx-private/issues/1957#issuecomment-6299756826 (the
comment that posted this table).

Sections:

- §0: decisions asked
- §1: goals
- §2: what exists today
- §3: terms
- §4: the layout (cx-core-data)
- §5: the execution (cx-core-code)
- §6: the library (cx-stdlib)
- §7: the bars, with the reference table
- §8: the split
- §9: the reference setup
- §10: risks

---

## 0. Decisions asked (options a/b/c; my recommendation marked)

The owner's decision already fixes these inputs, so they are not asked again: the layout is Arrow's
columnar memory layout; CSV, JSON and SQLite rows share it; Arrow goes in and out zero-copy; a
comprehension chain over a columnar input runs as one fused pass, a column at a time, multi-core by
chunk; #1934's native compile emits the same kernels; and the six verbs are join, group-by, pivot,
window, resample and missing values. What follows are the open questions inside those inputs.

**Decided 2026-10-21 (owner):** D1–D8 are built under the recommended option of each (marked **[rec]**).
For D5 (a), the module is named `cx-stdlib/table`, open to the owner's rename at review.

**D1. A record that does not fit the list's shape.**
A shaped record list keeps one shape per chunk. CSV rows always fit their header. A JSON array or a
`yield` can produce a record with an extra key, a missing key, or a value of another kind.
- **(a) [rec]** The shape widens for the chunks that follow. A new key becomes a new column, and
  earlier chunks read it as absent through a presence bitmap; no earlier chunk is rewritten. A
  value of another kind turns that column into data-bin's mixed column (`0x81`, per-row tagged; an
  Arrow dense union at the boundary), and honest reporting names it. Absent and `null` stay two
  notions in memory. At the Arrow boundary both become an Arrow null, and the adapter says so, as
  planar_algebra.md §1 already requires of adapters.
- (b) The list stops being columnar at the first such record. This creates a performance cliff that
  depends on the data, and a program cannot see it.

**D2. A record source larger than memory.**
`csv:rows` already reads a file one record at a time (cx-core-code#95). That is what took
csv-aggregate from 2,345 MB to about 20 MB.
- **(a) [rec]** The readers yield **chunks** (65,536 rows each) instead of records. A fused pass
  consumes one chunk at a time, so peak memory is one chunk per core plus the group-by or join state.
  `csv:parse` and `json:parse` return the materialized list made of the same chunks.
- (b) Columns only for a list that is already in memory. Streaming stays row-at-a-time, so the
  CSV/JSON/SQLite rows of #1869 and #1925 never reach the kernels.

**D3. Float aggregates under multi-core.**
A sum over floats depends on the order of its additions. A chunked, multi-core sum would then give
results that change with the core count, which breaks L86 (the result must not depend on the path)
and EV-* determinism.
- **(a) [rec]** The chunk is the unit of combination, fixed by the data and never by the core count.
  Each aggregate folds left within a chunk of 65,536 input positions, and the per-chunk partials
  combine left to right in chunk order. Partials for `avg`, `std` and `corr` are mean/M2 states
  (Welford/Chan). The walker computes `[$sum …]` over any sequence of more than 65,536 items with
  the same rule, so a result is a function of the data alone. The visible change is in the last bits
  of a float sum of more than 65,536 items. Decimal and int sums are exact and unchanged.
- (b) Correctly rounded float sums (the `math.fsum` contract) on both paths: exact, but about 2x the
  cost of the sum kernel, and `std`/`corr` still need (a).
- (c) Let float results vary with the core count. This is ruled out by L86 and EV-*.
- **Decided 2026-10-21 (owner, on cx-core-code#162): neither (a) nor (b).** The exact left fold stays (the
  option put to the owner as (c) for that issue, not this list's (c)): each group's
  aggregate folds its values left to right in row order, as the walker folds them today. The workers
  scan chunk ranges and keep each group's values unfolded; the merge appends them in chunk order,
  and the groups fold in parallel, one group per task. No result changes, and none depends on the
  core count. This replaces (a) for D3; the rest of §0 stands.

**D4. `null` in aggregates and arithmetic.**
pandas skips missing values by default (`skipna`) and SQL ignores NULL in aggregates. In cx, `null`
is a present value and the language's rules say what `[+ 1 null]` and `[$sum (1, null)]` answer.
- **(a) [rec]** The columnar path answers exactly what the walker answers, so the existing rules
  stand. The missing-values verbs (§6.6) are how a program says what pandas assumes: drop, fill, or
  skip in one aggregate (`{nulls: :skip}`).
- (b) Aggregates skip `null`, matching SQL. This is an observable language change and would need its
  own ruling.

**D5. Where the verbs live.**
- **(a) [rec]** One new `cx-stdlib` module holds pivot, window, resample and the missing-values
  verbs. Join and group-by keep the spellings that already exist (`[$join a b {on: …}]` from
  `similar.md` §3.1, and the `[group-by]` clause). **Decided 2026-10-21: (a).** The owner asked
  for a name to be proposed and kept the rename for review; the module is `cx-stdlib/table`.
- (b) The verbs are spread over the existing `array`, `map` and `time` modules. That needs no new
  name, but it gives one family six homes.

**D6. The first-appearance order of groups (L94).**
L94 pins the order of group output to the first appearance of each key. DuckDB and polars give no
order unless asked.
- **(a) [rec]** Keep L94. A multi-core group-by keeps each group's first row index and sorts the
  groups by it at the end. The cost is one sort over the group count (1e7 groups in the worst row,
  H2O q10), and that cost is inside the bar.
- (b) Amend L94 so the order is unspecified without `[order-by]`. This is an observable change.

**D7. What the kernels are written in.**
- **(a) [rec]** V, in cx-core-code, compiled with cx at -O2/PGO. These are the same kernels that
  #1934's native compile calls (§5.7), so cx keeps one toolchain and one gate.
- (b) Vendored C (Arrow C++ compute, or a C hash table library). That adds a second toolchain and
  supply chain for code the gate cannot read as cx.

**D8. The order of slices.** **(a) [rec]** the order in §8, where each slice closes on its own
measured rows. (b) Library first, then the layout. Every verb would then be written twice, once over
maps and once over columns.

---

## 1. Goals

The owner's goal for cx-private#1957 is tables without a second language. A table is a list of records
that share a shape. The program sees and writes records, and the runtime stores and runs them as
columns. The bar is parity or better than the competition on time **and** peak memory ("performance
never at memory's cost", the issue's own rule):

- **polars and DuckDB:** Arrow-layout columnar, vectorized, multi-threaded, with a lazy plan. They
  are measured on the H2O.ai db-benchmark group-by and join sets (1e7 rows) and on TPC-H at scale
  factor 1.
- **pandas:** the Python cell, measured on the same group-by and join sets.

A cx program meets a row when its time and peak RSS are each at or below the best of DuckDB and polars
on that row. It meets the Python cell when both are at or below pandas. Exceptions are named in §7 and
ruled by the owner (the PARITY-1 shape).

What pandas does not offer stays part of the goal. Flat and nested data use the same language, since
a column may hold lists and maps (Arrow list and struct). Decimals are exact by default, through
decimal128 columns. Capabilities, schemas and versioned edits apply to tables as to any value.

---

## 2. What exists today

- **Shaped maps** (cx-private#1925 slice 1; `vcx/cx/ast.v` `MapShape`). A CSV row read by
  `csv:rows` is a map whose key vector is shared by every row of the file. Its values are still one
  boxed `Node` per cell, row-major. csv-aggregate (2M rows): 20.31 MB against Python's 14.11 MB, and
  2.48 s against 2.70 s (cx-private#1925, 10-19).
- **The `:table` construct and data-bin's chunked tables** (`spec/03-approved/misc/table-api.md`;
  `spec/03-approved/core/data-bin.md` §3.10). These define the columnar type lattice (fixed-width,
  bool bitmaps, the `0x80` nullable wrapper, `0x62` dictionary columns, the `0x81` mixed column).
  Under L89 that lattice is the in-memory lattice too. Table rows are not CXDM children (D22): the
  columnar seam already ships.
- **Arrow in and out by copy** (`spec/03-approved/core/abi.md` §2.11, `libcx_arrow`). Export and import
  go through data-bin bytes, so each crossing is an encode plus a decode. The Arrow IPC reader of
  cx-private#1096 decodes into maps.
- **The planar algebra** (L93–L95). It defines a plan address, group-by as a hash partition with
  first-appearance order, and a closed clause vocabulary with pure predicates. The fragment is
  exactly what may be vectorized, reordered and run on many cores.
- **Multi-core** (cx-private#1923): workers and the MP rows.
- **Native** (cx-private#1934): the resolution IR and `cx build`.
- **No kernel runs a column at a time.** Every `[?for]` runs the walker, one record and one boxed
  value at a time.

**Today's end-to-end row** is the one H2O query cx can run now. It reads the group-by CSV (1e7 rows,
486 MB) and answers q1 (sum v1 by id1):

| q | DuckDB | polars | pandas | cx today |
|---|---|---|---|---|
| q1 | 162.0 ms / 426 MB | 190.5 ms / 773 MB | 1.56 s / 355 MB | 6.60 s / 20 MB |

cx today is `cx` at 2ab6b70b8 (cx-private#1977 + #1978), the walker, one core, reading by `csv:rows` with one row live (the program is in the #1957 comment). DuckDB is `read_csv` + GROUP BY, polars is `scan_csv` + group_by, and pandas is `read_csv` (id1 categorical) + groupby. cx is **41x** slower than DuckDB and holds **18–39x** less memory than the three references: the stream holds one row and the references hold the file's columns. The columnar path has to close the time gap without giving up that memory.

---

## 3. Terms

This document uses only words that are already in the specifications, or that the owner used in the
decision:

- **shaped record list**: the owner's phrase.
- **shape**: the `MapShape` of cx-private#1925.
- **column**, **chunk** and **dictionary column**: data-bin §3.10.
- **plan**: planar_algebra.md §2 (L93).
- **fused pass**: the owner's phrase.
- **kernel**: the owner's word.
- **walker**: the evaluator that runs today.
- **honest reporting**: runtime_representation.md §7.

The new module of D5 is `cx-stdlib/table` (D5 (a), 2026-10-21; the name is open to the owner's rename at review).

---

## 4. The layout (cx-core-data)

### 4.1 A shaped record list

A shaped record list is a sequence of **chunks**. Each chunk has:

- one **shape**: the key vector, in key order, which doubles as the Arrow schema's field names;
- one **column** per key;
- a row count of at most 65,536.

Each column is an Arrow array, buffer for buffer:

| Column | Kind | Buffers |
|---|---|---|
| fixed width | `:int` (i8…i64, u8…u64 per §5's declared widths), `:float` (f16/f32/f64), `:date`, `:datetime`, `:duration`, `:instant` | values |
| bool | `:bool` | one bit per row |
| string | `:string` | i32 offsets + UTF-8 bytes (large: i64 offsets) |
| dictionary | atoms, by construction (L89); low-cardinality strings, chosen by the reader | indices + a dictionary column |
| decimal | `:decimal` | decimal128(p, s) with the scale per column. A value beyond 38 digits makes the column mixed (§D1 (a)), so exactness is never lost. |
| bytes | `:bytes` | offsets + bytes |
| nested | a cell that is an array or a map | Arrow list or struct, recursively. Flat and nested data are one language. |
| mixed | `0x81`, per row tagged | an Arrow dense union |

**Validity and presence.** Every column may carry a validity bitmap, set where the cell is not
`null`. A column created by D1 (a) also carries a presence bitmap, set where the record has the key.
Buffers are 64-byte aligned and padded to 64 bytes, as Arrow recommends, so a kernel reads them
without a scalar tail and a consumer may use SIMD on them. A new buffer reads zero in every byte, its
padding included, until it is written, and each byte is zeroed once: the allocator's zero fill is
the buffer's (cx-core-code#164).

### 4.2 Records

`[in $r $xs]` over a shaped record list binds `$r` to a shaped map. Its shape is the chunk's, and its
values are read from the chunk's columns at the row: `$r.v1` is one load from a column. Node form is
built only at the boundary of runtime_representation.md §4: emitters, CXPath into the value,
`[?match]`, quasiquotation and `[?meta]`. It is built through the existing `mat` view, once per
record. Identity and hashing go through canonical text. A direct column-to-canonical-bytes emitter is
admitted only with byte-identical pair fixtures (`ttp-001`).

### 4.3 Values are immutable

Building a list is the job of a **builder**:

- a reader's builder;
- a `[yield]` whose records share a shape;
- a verb's output.

A builder appends to the open chunk and seals it at 65,536 rows. A sealed chunk never changes. An
update to a cell copies one column of one chunk (L90's column-level copy-on-write). The other columns
and chunks are shared.

### 4.4 Readers

- **CSV.** `csv:rows` and `csv:parse` fill chunks, not maps. A large file is split into byte ranges at
  record boundaries, so several cores parse one file. Each range has its own builder, so its own
  dictionary for a text column. The ranges' dictionaries are then united in range order, the first
  range's entries first, and the other ranges' columns are re-indexed into the union, so every
  chunk of the list reads one dictionary (§4.1). A field the program only casts is parsed from the
  text straight into its number column: the reader answers each row's kept cells as their places in
  the piece's text (`csv_plain_cells`), only the fields kept as text are built as text columns, and
  a cast field's text is never copied: the load holds its answer's columns and one piece of text per
  core. Columns are strings unless the program or a
  schema declares a kind, and a `[cast …]` in the comprehension is a kernel over the string column.
  Row errors (`CXER1500`, `CXER1503`) remain that row's `[err]` item, carried in the mixed column of
  a one-column chunk, so the order of rows and errors is kept.
- **CSV under a declared shape** (`csv:rows-with-schema`, cx-core-data#83 row 4; the surface is
  cx-stdlib csv.md §3.1). The schema names each declared column's form: its kind, whether an empty
  field is `null` (`missing: null`), a pattern its whole text matches, and for `:date` the patterns
  a day may be written in. The reader checks each declared field where it reads it and builds its
  column of that kind: an int field is parsed into its number column, an empty field under
  `missing: null` clears the cell's validity bit, a pattern is matched on the field's bytes and the
  text column keeps them, and a day in any of its patterns is written as its ISO text in a `:date`
  column. A field outside its form ends the load: the rows before it stand, that row is one `[err]`
  (`CXER1504`) naming the row and the column, and no record after it is read. So a load that
  succeeds holds every declared value exactly as declared (an int is never a float, a five-digit
  text keeps its leading zeros, a day written two ways reads one way), and a load that refuses says
  where.
- **JSON.** An array of objects fills chunks. Object keys follow D1 (a), and nested objects and
  arrays become struct and list columns.
- **SQLite** (cx-platform-db's row reader). Each declared column type maps to its kind, and a value
  of another kind makes that column mixed. A result set fills chunks.
- **Arrow IPC.** The format is this layout, so a file is mapped and its buffers become the columns
  without a copy.

### 4.5 Arrow in and out, zero-copy

Arrow's C Data Interface describes exactly the buffers of §4.1.

- **Export** hands an `ArrowArray` whose buffers point into the chunk, together with a release
  callback that holds the chunk.
- **Import** wraps the foreign buffers and keeps the producer's release callback until the last cx
  value that reads them is collected.

The new entry points live in `libcx_arrow`, as §2.11's do. Core libcx and its frozen ABI do not
change. The data-bin route stays for bytes on a wire.

### 4.6 Memory

Column buffers hold no pointers. They are allocated outside the collector's scanned heap: an
uncollectable allocation that the chunk owns, freed when the chunk is collected. A list of 1e7 rows
therefore adds no work to a mark. That matters for peak RSS and for the residency rows (v#56). The
cost model per row of the H2O group-by set is:

- 3 dictionary columns at 4 B each;
- 5 i32 columns at 4 B each;
- 1 f64 column at 8 B;
- the validity bitmaps.

That makes about 40 B per row, so about 400 MB for 1e7 rows plus 2 MB of dictionaries. The
references' load-only peaks are rows L in §7. Today's shaped maps cost about 150 B per record plus
the boxed values.

**A reader's pass is bounded in all, not per core.** A fused pass over a file (§4.4, §5.2) reads it in
pieces, one piece per core at a time, and each piece becomes its chunks of the columns the plan reads.
The pieces and their chunks together stay within the pass's **budget, whatever the core count**: 512 KiB,
or 1/256 of the bytes the pass reads when that is more. Each of `t` cores reads pieces of budget / (2t)
bytes, and never less than 64 KiB, so the pass reads on at most budget / 128 KiB cores — 4 up to a
file of 128 MiB, one more for each further 32 MiB — and uses fewer cores before it uses more memory.
(4 MiB until 2026-10-26: its live set was about 1.5x the budget, 6–7 MB marked at any core count,
cx-private#1978. 512 KiB at any size until 2026-10-27: on the end-to-end row of §2 the pass read the
486 MB file on 4 cores and answered q1 in about 0.32 s against DuckDB's 0.16 s at 18 MB, while each
further core costs the pass about a megabyte — cx-core-data#77.) A large file's cores are paid for in
proportion to it: a core per 32 MiB, each holding its pieces and about a megabyte of span caches
(below), keeps the pass's peak near 3 % of the file it reads, where the references hold the file's
columns. The builder a core reads its pieces into is kept for its range, and a column's
dictionary is carried from piece to piece only while it has at most 1,024 entries; past that the
column reads plain strings for the rest of the range, so a column of many distinct values neither
holds a dictionary for the whole range nor builds one per piece. A line longer than a piece leaves the file to
the walker. D2 (a)'s "one chunk per
core" is the most a pass may hold, not what it must hold. With this bound the pass's peak stays within
a few megabytes of the program's start, as the record-at-a-time reader's does, and the reader keeps the
memory rows of cx-private#1925 that the record-at-a-time reader reached (csv-aggregate at about 20 MB,
against the 2,345 MB of the whole file in maps).

**A small file reads on one core.** A file under **128 MiB** is read on one core. Each extra reader
thread keeps about a megabyte resident at the peak for the whole pass — its span caches, one per size
class a CSV pass touches, mostly garbage by the peak — and on csv-aggregate 100 MB that was the whole
of the excess over Python 3.12's peak (17.6 MB on four cores against 14.0; 14.0 on one core, at about
four times Python's speed; cx-private#1978). The cores buy time a file of that size does not need at
memory its row cannot afford. From 128 MiB the pass reads on the cores the budget holds, as above. A
count set explicitly (`CX_FUSED_WORKERS`, a test's override) is kept whatever the size, so the
core-count corpus (§5.6) still runs its small files on 1 to 28 workers. No answer depends on the
count (§5.6). The collector's own lever — a worker's cached spans for a heap under the live floor —
is cx-home/v#56's and lifts the bound when it lands.

### 4.8 A table at rest in the store (cx-core-data#83 row 5; DRAFT, joint with cx-platform-store's store.md)

**Why.** An old version of a 1e6-row table read back from the store took 5.7 s and 2.25 GB against
pandas' 11 ms and 137 MB (cx-core-data#83 row 5). A profile of the read: about 3/4 is the store
re-checking the document against its address — the whole text put back into canonical form and
hashed (store.md §11) — and 1/4 is parsing the text into 1e6 records. The stored text keeps map key
order, so its bytes are not the hashed bytes, and a hash of the stored bytes cannot stand for the
address. Cutting both costs in half leaves the read about 100x pandas.

**The rule.** A **table document** is one whose value holds a shaped record list (§4.1) as a field
value, at any depth (`{rows: $t}`). When it is put, the store writes, as today, its canonical text,
whose hash is its address (store.md §11: identity unchanged on every substrate). Beside the text it
writes its shaped record lists as **columns**: one column object per document (store.md §11.1
says where it lives), holding each list's chunks in the Arrow IPC layout of §4.1 / §4.5, one Arrow
IPC file (§4.5's writer) per list, in the order the lists occur in the text. It records at put a
**digest** of the column bytes (sha2-256 unless store.md names another algorithm of its registry)
and, for each list, the byte span of its text in the canonical text. A read of the document at any
version — the as-of read of a tagged revision included — checks the digest over the column bytes it
reads and maps the columns back as the shaped record list, with no parse and no canonical pass: the
buffers are the file's pages (§4.5's import; §4.6's uncollectable allocation is the mapping), and
the document's other fields are parsed from the text with each list's span skipped. A digest that
does not match is the read's refusal (`CXER1120`, as a text that does not hash to its address is
today).

**The column object.** Its bytes, little-endian:

| bytes | what |
|---|---|
| 8 | the magic `CXCOL1` and two zero bytes |
| 4 | N, the number of lists |
| 4 | zero |
| 32 × N | per list, in text order: the start and the end (exclusive) of its span in the stored text, and the offset and the length of its IPC file in this object (four u64) |
| … | the IPC files, each starting at a multiple of 8 |

Spans are byte offsets into the text the store writes for the document; they do not overlap and
each is the list's whole text (`(` … `)`). A list is taken when every column is a kind §4.5's IPC
writer maps (Int, Float64, Utf8, Bool, a Utf8 dictionary) and the list read back from its IPC file
emits its span byte for byte — both checked at put; any other list stays text only and is parsed
as today. A document none of whose lists is taken stores no column object. A reader refuses an
object whose magic, count, spans or offsets do not hold as above (`CXER1120`, as a digest that does
not match).

**What holds the columns to the text.** Both are written at put from the one value: the text by the
canonical emitter, the columns by the list's chunks. The invariant is that the list mapped back from
the columns equals the list parsed from its span of the text — `nodes_equal`, and the canonical text
emitted from the mapped list is the span byte for byte (§4.2's pair-fixture discipline, `ttp-001`).
A property test holds every put of the corpus to it (every column kind of §4.1, nulls, dictionaries,
nested cells, mixed columns, empty lists, a list of one chunk and of many). A read that asks for the
text (`get-doc` as text, a clone, a push, a migrate, `verify`) re-hashes the text against the
address as store.md §11 says; only the read of a table's value through its columns trusts the
digest. Columns the store cannot read (an older store, a substrate that keeps none) mean the read
parses the text as today.

**The text outside the lists.** The read parses only the text outside the lists' spans, so a store
that keeps the document's text beside its columns (store.md §11.1 names where) keeps that text
alone: the **outside text**, the stored text with each taken list's span cut down to its opening
byte (`(` or `[`). The spans in the column object stay offsets into the whole text; in the outside
text a list's opening byte stands at its span's start less the bytes cut from the spans before it.
The read takes the text between the lists from the outside text and each list from its columns,
as it does from the whole text. An outside text a span does not fit (an opening byte past its end, or not `(` or
`[`) is the read's refusal (`CXER1120`), as a malformed object is. The outside text of a 1e6-row
table is a few bytes; the whole text is ~33 MB, and a digest over it would be most of the read.

**The budget.** The read's work is the digest over the column bytes (1e6 rows of three int64
columns: 24 MB) and a parse of the text outside the lists; its peak is the mapped columns. The bar
is cx-core-data#83 row 5's as written: the as-of read at or under pandas' time and peak RSS, the
report byte for byte the first report.

**Split.** cx-core-data: the column stream writer and reader of a shaped record list (§4.5's export
and import over a mapped file), the span-skipping parse, the property test. cx-platform-store
(store.md, store-epic): where the columns and the digest live on each substrate (on cxpack, §10.1),
the read-verification rule text of store.md §11 for a table document, `gc` and erasure of the
columns with their document, and which substrates keep columns at all.

### 4.7 Invariants

These hold at every slice and are taken from `cx-decisions:spec/02-working/cxdm_representation.md`
§2:

- canonical identity and `nodes_equal` are unchanged;
- the libcx ABI is unchanged;
- wire formats are unchanged;
- EV-*, EBV and equality are unchanged;
- vgc soundness does not regress;
- the extraction gate's transcript is byte-identical.

---

## 5. The execution (cx-core-code)

### 5.1 Where it applies

A comprehension takes the columnar path when it is in the planar fragment (L95) and its generator
sources are shaped record lists. Purity, the closed clause vocabulary and the absence of order
observers are what make it safe to:

- run a column at a time;
- reorder the plan;
- split the work by chunk.

Outside the fragment, the walker runs over the same chunks through §4.2's records, with no copy.
There is one representation, and the walker is the fallback. Honest reporting (§5.8) says which path
ran.

### 5.2 One fused pass

The plan (L93's canonical form) splits into passes at the steps that need all of their input before
they can emit:

- group-by;
- order-by;
- distinct;
- the build side of a join.

Within a pass, each chunk goes through every clause before the next chunk is read:

- `[where …]` produces a selection vector;
- `[= $y E]` evaluates `E`'s pure expression tree as kernels over columns (arithmetic, comparison,
  cast, string and time functions), producing a new column;
- `[yield …]` writes the output builders.

A comprehension whose source is another planar comprehension fuses with it, so a chain never
materializes its intermediate lists. This is the lazy plan polars and DuckDB have, reached through the
comprehension a program already writes. Only the columns the plan reads are decoded: the CSV reader
skips the bytes of an unread column. A pure `def` with no kernel runs through the walker for each
selected row of that chunk. The reporting calls this a row kernel, and it keeps the pass fused.

A `[$sum …]` of a comprehension over a shaped record list whose clauses are only `[where …]`, each an
ordered comparison (`<`, `<=`, `>`, `>=`) of one field with a literal, and whose `[yield …]` is an int or
decimal field or the product of two decimal fields, sums the kept rows on the columns: a text field is
compared once per dictionary entry in code point order, a decimal at its column's scale, and a product
at the sum of the scales. The chunks split among the workers in row order, each sums in a checked
64-bit integer, and the ranges' sums are added in order, so the answer is the walker's while no term is
negative; a negative term sums the rows again in order on one thread. Any other clause or yield, a
float, a null or absent cell, chunks of different kinds or scales, or a sum past 64 bits takes the
call's own path (cx-core-code#163; core fused_sum_filter.v).

### 5.3 Group-by

Group-by is a hash partition (L94). Keys hash a column at a time, and each aggregate keeps one state
column per group. A one-part int key whose values span few values (at most 65,536) finds a row's
group at its value less the least value instead, with no hash; a chunk that widens the span past
that goes on by hash. A partition whose key still opens a group on most of its first rows (a
near-unique key) sizes its group table once, for the groups its other rows open at that rate,
instead of doubling the table as they arrive. The aggregates:

- `$count`;
- `sum`, `min`, `max`, `avg`;
- `std` and `median`, through a per-group sample buffer;
- `distinct`.

`$group` is materialized only when it is used other than through an aggregate. Top-k within a group
(H2O q8) is recognized as an order-by and a take inside a nested planar comprehension over `$group`.
Output follows first appearance (D6 (a)), and float combination follows D3 (a).

A text key reads its dictionary indices as codes while every chunk shares one dictionary. A text
key whose column holds plain strings in some chunk (a column of many distinct values leaves its
dictionary, §4.6) or whose chunks keep dictionaries that are not prefixes of one another is
interned instead. One worker codes the strings in first-appearance order; on more than one, each
worker hashes its chunk range's strings and lists its rows by hash partition (the hash modulo the
worker count), and each partition then belongs to one worker, which codes the partition's strings
in row order; every row reads its string's code. Two rows share a group exactly when their strings
are equal, as the walker groups them; the codes are never in the answer (a key reads its group's
first row), so the answer is the walker's on any worker count (cx-private#1957, H2O group-by q3, q7
and q10). When that key is the whole key and the groups are many (the partitioned pass, §5.6), the
intern's partitions are the groups' partitions, and no row is coded in row order: the pass that
lists a worker's rows by hash partition carries each row's hash and the cells the aggregates read
into its partition's run, read from the chunk in row order, and each partition's one walk over its
run finds the row's group by its string (the one read by partition entry) and folds the row's cells
from the run — the rows are not hashed, listed or gathered a second time.

### 5.4 Joins

The algebra spells a join as two generators and a `[where]` equality. Over shaped record lists the plan
runs a hash join: the smaller side builds and the other side probes, a chunk at a time. `[$join a b {on:
…}]` (similar.md §3.1, exact form) runs the same kernel. The library adds `type:` values for left, outer,
semi and anti joins (§6.1), since the algebra has no outer join of its own.

### 5.5 Order-by

τ is stable, so order-by is a stable sort of row indices: a parallel merge sort by chunk, with the
columns gathered once at the end.

### 5.6 Multi-core by chunk (cx-private#1923)

- **Passes:** chunks go to #1923's workers, and every worker keeps its own partial group or join state.
- **Group-by and order-by:** the merges combine the partials in chunk order (D3).
- **Joins:** the build side is partitioned by key hash, and the probe runs a chunk per worker.
- **Ownership:** chunks are immutable (§4.3), so workers share them without copies or locks.

No result depends on the core count. That is the soundness bar #1923 sets and the one the stress
corpus checks.

### 5.7 Native (cx-private#1934)

`cx build` compiles the same plan to calls into the same kernels. Within a pass it may fuse
expression kernels into one loop per chunk. The interpreted program and the compiled program run the
same kernels, so the bars of §7 are the same rows for both cells. The walker remains the fallback in
both.

### 5.8 Honest reporting (runtime_representation.md §7)

Every columnar comprehension reports:

- its plan address;
- its passes;
- for each clause, the kernel or the row kernel that ran;
- the columns it read;
- its mixed columns;
- the cores it used.

The surface (the owner's decision of 2026-10-23) is cx-core-code's `cx:plan-report` beside
`cx:plan-address` (`spec/03-approved/stdlib/cx.md`), and the `--plans` flag of the run surface
(`spec/03-approved/misc/cli.md`) for the CLI:

- Each evaluation of a comprehension whose first generator walks a binding holding a shaped record
  list or a reader's rows not yet read leaves one `[plan …]` record when it finishes. The record
  carries `address=` (the plan address with the let-bound source kept as a named input, code.md
  §7.9; the owner's decision of 2026-10-23), `path=` (`:fused` or `:walker`), `source=`, `sink=`, `passes=`, `cores=`,
  one `[clause … ran=… kernel=…]` per clause and the yield, `[columns …]` and `[mixed …]`.
- A comprehension the walker runs reports `path=:walker`, with every clause `ran=:walker`. A
  comprehension a fused pass declines therefore shows that it was declined, and the conformance
  cases check which kernel ran each clause.
- The run keeps its last 64 records for `cx:plan-report`, numbered by `seq=`. `--plans` writes
  every record to STDERR as it is made.

A program's performance can then be read without reading the engine: the #1957 rows cite the plan
records of the comprehensions they measure.

---

## 6. The library (cx-stdlib, over the layout)

Every verb is defined on lists of records, so the walker runs it on any list, and it has a kernel
over shaped record lists. Both give the same answer (L86).

### 6.1 Join

`[$join a b {on: "k"}]` is the exact form that already exists. It gains:

- `type:` with the values `:inner`, `:left`, `:right`, `:outer`, `:semi` and `:anti`;
- `on:` as a list of keys, or a left/right pair of keys;
- suffixes for key collisions.

It runs the kernel of §5.4. As-of join (nearest key at or before) is part of the time-series family
in §6.5.

### 6.2 Group-by

Group-by is the `[group-by]` clause (§5.3). `[$group-by xs {by: …}]` stays the clustering verb of
similar.md.

### 6.3 Pivot

- **Long to wide:** an index, a column whose values become keys, and an aggregate for duplicates.
- **Wide to long:** the inverse.

The output shape follows D1 (a).

### 6.4 Window

- rolling (by count or by duration over a time column);
- expanding;
- rank (dense, min, ordinal);
- lag and lead;
- cumulative sum, min and max.

Each of these runs within an optional partition, in a stated order. Windows are the run-grouping that
L94 left to windowing.

### 6.5 Resample

Resample buckets a time column by a duration, aggregates each bucket, and upsamples with a fill rule.
It also provides the as-of join of §6.1. Time zones follow `cx-stdlib/time`.

### 6.6 Missing values

- is-missing (absent or null, each nameable);
- drop rows by a column set;
- fill: a constant, forward, backward or interpolated value;
- the `{nulls: :skip}` aggregate option of D4.

Over a shaped record list the verbs read the columns, not the records. A missing cell is the
column's presence bit (absent) or validity bit (null), and the rows a verb keeps are gathered column
by column into the answer's chunks, so the answer is a shaped record list. Drop is the first verb
read this way (cx-core-code#168). A list of maps, or a list whose columns hold mixed or nested
values, is read record by record. Both readings answer the same records.

---

## 7. The bars: the reference table

**Every row follows one discipline:**

- box-2, x3 interleaved, one process per query;
- each process started at load1 < 3.5 and ended at load1 < 4;
- times are the median over the three rounds of the faster of each process's two runs;
- peak RSS is the maximum over the three rounds, for the whole process including its loaded data;
- the load (rows L) is untimed and measured separately.

The references use their own best surface:

- the DuckDB CLI with an in-memory database built from Parquet;
- polars' lazy API (its SQL interface for TPC-H, which accepted all 22 queries);
- pandas from a pickle, in the db-benchmark query forms, with id1–id3 categorical on the group-by
  set.

The cx column is filled by each slice as it lands, measured the same way. **pass** = cx at or below
the best of DuckDB and polars on time and on peak RSS. **pandas cell** = cx at or below pandas on
both.

**H2O group-by, 1e7 rows (G1_1e7_1e2_0_0)** (time / peak RSS)

| q | DuckDB | polars | pandas | best of DuckDB, polars (each metric) | cx |
|---|---|---|---|---|---|
| L (load) | 76.0 ms / 1,095 MB | 229.0 ms / 1,230 MB | 211.0 ms / 399 MB | 76.0 ms / 1,095 MB | not yet |
| q1 | 9.0 ms / 1,114 MB | 4.4 ms / 1,240 MB | 59.4 ms / 571 MB | 4.4 ms / 1,114 MB | not yet |
| q2 | 13.0 ms / 1,129 MB | 13.3 ms / 1,326 MB | 147.3 ms / 756 MB | 13.0 ms / 1,129 MB | not yet |
| q3 | 29.0 ms / 1,806 MB | 14.9 ms / 1,324 MB | 171.9 ms / 609 MB | 14.9 ms / 1,324 MB | not yet |
| q4 | 4.0 ms / 1,110 MB | 5.1 ms / 1,237 MB | 70.3 ms / 562 MB | 4.0 ms / 1,110 MB | not yet |
| q5 | 29.0 ms / 1,867 MB | 17.7 ms / 1,323 MB | 175.5 ms / 566 MB | 17.7 ms / 1,323 MB | not yet |
| q6 | 51.0 ms / 1,656 MB | 55.8 ms / 2,039 MB | 241.1 ms / 823 MB | 51.0 ms / 1,656 MB | not yet |
| q7 | 29.0 ms / 1,626 MB | 14.1 ms / 1,314 MB | 125.8 ms / 531 MB | 14.1 ms / 1,314 MB | not yet |
| q8 | 40.0 ms / 1,866 MB | 151.0 ms / 1,546 MB | 1.49 s / 1,111 MB | 40.0 ms / 1,546 MB | not yet |
| q9 | 14.0 ms / 1,143 MB | 19.0 ms / 1,338 MB | 1.15 s / 1,026 MB | 14.0 ms / 1,143 MB | not yet |
| q10 | 139.0 ms / 3,159 MB | 73.6 ms / 2,415 MB | 1.03 s / 2,301 MB | 73.6 ms / 2,415 MB | not yet |

**H2O join, 1e7 rows (J1_1e7_NA_0_0)** (time / peak RSS)

| q | DuckDB | polars | pandas | best of DuckDB, polars (each metric) | cx |
|---|---|---|---|---|---|
| L (load) | 141.0 ms / 1,931 MB | 122.0 ms / 2,168 MB | 1.93 s / 4,902 MB | 122.0 ms / 1,931 MB | not yet |
| q1 | 70.0 ms / 3,650 MB | 23.5 ms / 3,245 MB | 271.4 ms / 7,331 MB | 23.5 ms / 3,245 MB | not yet |
| q2 | 88.0 ms / 4,051 MB | 25.7 ms / 3,487 MB | 325.3 ms / 7,490 MB | 25.7 ms / 3,487 MB | not yet |
| q3 | 102.0 ms / 4,339 MB | 38.0 ms / 3,573 MB | 247.7 ms / 5,244 MB | 38.0 ms / 3,573 MB | not yet |
| q4 | 82.0 ms / 4,014 MB | 34.2 ms / 3,445 MB | 614.7 ms / 5,449 MB | 34.2 ms / 3,445 MB | not yet |
| q5 | 158.0 ms / 5,269 MB | 175.0 ms / 4,810 MB | 1.35 s / 8,202 MB | 158.0 ms / 4,810 MB | not yet |

**TPC-H SF1** (time / peak RSS)

| q | DuckDB | polars | best of DuckDB, polars (each metric) | cx |
|---|---|---|---|---|
| L (load) | 205.0 ms / 1,836 MB | 110.0 ms / 2,290 MB | 110.0 ms / 1,836 MB | not yet |
| q1 | 11.0 ms / 1,846 MB | 15.6 ms / 2,422 MB | 11.0 ms / 1,846 MB | not yet |
| q2 | 5.0 ms / 1,868 MB | 11.8 ms / 2,280 MB | 5.0 ms / 1,868 MB | not yet |
| q3 | 9.0 ms / 1,876 MB | 11.0 ms / 2,337 MB | 9.0 ms / 1,876 MB | not yet |
| q4 | 9.0 ms / 1,872 MB | 8.8 ms / 2,273 MB | 8.8 ms / 1,872 MB | not yet |
| q5 | 8.0 ms / 1,878 MB | 161.5 ms / 5,031 MB | 8.0 ms / 1,878 MB | not yet |
| q6 | 2.0 ms / 1,846 MB | 1.7 ms / 2,271 MB | 1.7 ms / 1,846 MB | not yet |
| q7 | 9.0 ms / 1,862 MB | 16.1 ms / 2,311 MB | 9.0 ms / 1,862 MB | not yet |
| q8 | 9.0 ms / 1,860 MB | 16.9 ms / 2,327 MB | 9.0 ms / 1,860 MB | not yet |
| q9 | 23.0 ms / 2,023 MB | 21.6 ms / 2,437 MB | 21.6 ms / 2,023 MB | not yet |
| q10 | 15.0 ms / 1,933 MB | 16.4 ms / 2,342 MB | 15.0 ms / 1,933 MB | not yet |
| q11 | 3.0 ms / 1,843 MB | 7.5 ms / 2,275 MB | 3.0 ms / 1,843 MB | not yet |
| q12 | 9.0 ms / 1,861 MB | 7.3 ms / 2,267 MB | 7.3 ms / 1,861 MB | not yet |
| q13 | 19.0 ms / 1,898 MB | 13.5 ms / 2,286 MB | 13.5 ms / 1,898 MB | not yet |
| q14 | 6.0 ms / 1,863 MB | 3.1 ms / 2,275 MB | 3.1 ms / 1,863 MB | not yet |
| q15 | 4.0 ms / 1,862 MB | 8.3 ms / 2,280 MB | 4.0 ms / 1,862 MB | not yet |
| q16 | 12.0 ms / 1,879 MB | 15.6 ms / 2,304 MB | 12.0 ms / 1,879 MB | not yet |
| q17 | 9.0 ms / 1,893 MB | 12.1 ms / 2,311 MB | 9.0 ms / 1,893 MB | not yet |
| q18 | 14.0 ms / 1,979 MB | 20.9 ms / 2,390 MB | 14.0 ms / 1,979 MB | not yet |
| q19 | 17.0 ms / 1,869 MB | 8.2 ms / 2,269 MB | 8.2 ms / 1,869 MB | not yet |
| q20 | 8.0 ms / 1,879 MB | 15.8 ms / 2,271 MB | 8.0 ms / 1,879 MB | not yet |
| q21 | 27.0 ms / 1,925 MB | 29.9 ms / 2,383 MB | 27.0 ms / 1,925 MB | not yet |
| q22 | 11.0 ms / 1,852 MB | 8.3 ms / 2,284 MB | 8.3 ms / 1,852 MB | not yet |

load1 over every process start and end: 2.44–3.53; processes: 303 (each process's own start and end readings; 4 processes were rerun for an end reading at or above 4). Rows L are the load alone: Parquet (DuckDB, polars) or a pickle (pandas) into memory, untimed in the query rows. The "best" column takes each metric's best separately, so a pass is at or below both references on both metrics.

**What pandas does not offer, against pandas (cx-core-data#83)** (time / peak RSS; cx interpreted vs
Python 3.12 + pandas, x3, one process per run; **pass** = the row's checks hold and cx is at or below
pandas on time and on peak RSS — a correct row that is slower or larger is not a pass)

| row | check | cx | pandas | cell |
|---|---|---|---|---|
| 1 exact money (1e7 decimal amounts, overall and per group of 1e3) | exact total, equal to pandas' `decimal.Decimal` total; pandas' float64 total is off by 0.00001953125 | 178.0 ms / 678 MB | 1,330.6 ms / 2,488 MB (object dtype of `Decimal`) | pass |
| 2 nested without flattening (1e6 orders, 1–10 lines each) | the same revenue per order and per product; cx holds 1,000,000 records against pandas' 5,493,845 exploded rows; total shipping 1,498,678,649, pandas after the explode 8,234,661,022 (the double count) | 6,154.4 ms / 4,666 MB | 14,094.7 ms / 5,047 MB (`explode` / `json_normalize`) | pass |
| 3 capabilities (H2O group-by q1, 1e8 rows) | the same 100 groups under `--allow-read=<input>` and under every grant, 1,737.7 vs 1,731.2 ms (+0.38 %, inside ± 2 %); the line that writes to a URL is refused under `--allow-read`, 0 bytes reach the listener | 1,737.7 ms / 37 MB | 93,989.0 ms / 12,269 MB | pass |
| 4 schemas at load (1e6 rows, `csv:rows-with-schema`) | every whole number kept exactly (100,356 missing left missing), every leading-zero ZIP kept (299,962), both date formats read as dates, a bad value refused naming its row and column; pandas' `read_csv` makes n float64 (7,830 of 899,644 kept exactly), zip int64 (0 leading zeros kept), d text | load 0.04–0.05 s / 108–111 MB; load + checks 1.02–1.06 s / 181–194 MB | 0.40 s / 159 MB; 1.20–1.22 s / 377 MB | pass |
| 5 versioned edits (1e6 rows in the store, a report, 1e4 edits, the as-of read) | the as-of report reproduces the first report byte for byte on every run; current read 1.56 ms / 63.2 MB (pandas 2.77 ms / 136.6 MB) | as-of read 1.64 ms / 93.1 MB | 2.79 ms / 136.8 MB | pass |

Measured: row 1 on box-1 (bars-83, release build of cx-private 742ee618e,
https://github.com/cx-home/cx-core-data/issues/83#issuecomment-6618719021); rows 2 and 3 on box-1 (bars-83 and
bars-83b, https://github.com/cx-home/cx-core-data/issues/83#issuecomment-6567892558); row 4 on box-2
(core-data-epic-79, https://github.com/cx-home/cx-core-data/issues/83#issuecomment-6604182592); row 5 on box-2
(core-data-epic-c83q on cx-private 7dc7438bb, the read timed alone,
https://github.com/cx-home/cx-core-data/issues/83#issuecomment-6666154533).

---

## 8. The split (D8 (a)), each slice closing on its own rows

1. **cx-core-data: the layout.** §4.1–§4.3 and §4.6: chunks, columns, validity and presence, the
   dictionary, decimal and nested columns, shaped-map records over a chunk, builders, column-level
   copy-on-write, uncollectable buffers, and node form at the boundary. Closes on: the conformance of
   records read from columns equal to maps (every existing table, CSV and JSON fixture through both
   paths); load peak RSS at or below rows L.
2. **cx-core-data: CSV, JSON and SQLite rows in the layout** (§4.4; cx-platform-db's row reader for
   SQLite; cx-stdlib/csv and cx-stdlib/json for the readers' surface). Closes on: #1925's memory rows
   (csv-aggregate, json 1 MB, sql-roundtrips) at or below Python, and the end-to-end row of §2 against
   the references.
3. **cx-core-data: Arrow in and out, zero-copy** (§4.5; IPC mapped and C Data Interface). Closes on:
   a round trip with no buffer copy (pointer equality across the boundary in the test), plus the
   existing data-bin-arrow suite.
4. **cx-core-code: the fused pass** (§5.1–§5.5, §5.8; D3, D6). Closes on: H2O group-by q1–q10 and
   join q1–q5 single-core rows, recorded, and the walker/kernel differential corpus byte-identical.
5. **cx-core-code: multi-core by chunk** (§5.6, under cx-private#1923). Closes on: H2O group-by and
   join at or below the best of DuckDB and polars, and the core-count invariance corpus.
6. **cx-core-code: TPC-H in cx.** The 22 queries as cx comprehensions over the SF1 tables, the
   kernels they need (decimal arithmetic, date, LIKE-shaped string predicates, correlated
   subqueries as nested comprehensions), and the bars harness written in cx (LANG-1). Closes on: TPC-H
   q1–q22 at or below the best of DuckDB and polars.
7. **cx-stdlib: join verbs** (§6.1).
8. **cx-stdlib: pivot** (§6.3).
9. **cx-stdlib: window** (§6.4).
10. **cx-stdlib: resample** (§6.5).
11. **cx-stdlib: missing values** (§6.6; D4).

Slices 7–11 each close on a conformance corpus run through both paths, plus a pandas-cell row for the
verb (the db-benchmark has none, so the row is a 1e7-row case measured as in §7).

12. **cx-core-code: native emits the same kernels** (§5.7, under cx-private#1934). Closes on: the
    compiled cell of every row of §7.

---

## 9. Reference setup

- **Box.** box-2: Apple M3 Ultra, 28 cores, macOS 26.5.1. The references use all 28 cores (their
  default), and pandas uses one.
- **Tools.** DuckDB 1.5.6 (CLI, Homebrew) and its `tpch` extension (dbgen). polars 2.0.0, pandas 3.0.6
  and numpy 2.5.4 on CPython 3.12.15, in a venv in the bench scratch.
- **Data.**
  - The H2O.ai db-benchmark group-by set G1_1e7_1e2_0_0 (1e7 rows, K = 100, no NA, unsorted). The
    join set J1_1e7_NA_0_0 with its small (1e1), medium (1e4) and big (1e7) sides.
  - Both are generated in DuckDB SQL after the benchmark's R generators (`groupby-datagen.R`,
    `join-datagen.R`) and written to CSV, then to Parquet for loading.
  - TPC-H SF1 comes from `CALL dbgen(sf=1)`, exported to Parquet. The query texts are the extension's
    `tpch_queries()`.
- **Harness.** Recorded in the cx-private#1957 comment. One process per query, so each peak RSS
  belongs to that query alone. A load-only process per tool and set gives rows L. Each query runs
  twice in its process.

---

## 10. Risks

1. **The collector and large buffers.** Uncollectable buffers must be freed exactly when their chunk
   dies. A finalizer that the collector runs late keeps peak RSS high (v#56's residency). Slice 1
   measures load and drop cycles.
2. **First-appearance order (D6 (a))** costs a sort over the groups. On q10 that is 1e7 groups.
3. **CSV parse speed.** DuckDB reads the 486 MB group-by CSV and answers q1 in 162 ms (§2's end-to-end row);
   only a parse split by byte ranges across cores gets there.
4. **The row-kernel cliff.** A pure def without a kernel runs at walker speed for each row. §5.8's
   report makes that visible, and the kernel set grows from the corpus.
5. **TPC-H breadth.** Correlated subqueries (q2, q4, q17, q20–q22) need nested comprehensions to
   decorrelate into joins, or they run as row kernels at walker speed.
6. **Strings.** Offsets plus bytes is the IPC format. A string column built by a group-by output
   copies bytes. An Arrow string view layout is the follow-up if the rows show the copy.
