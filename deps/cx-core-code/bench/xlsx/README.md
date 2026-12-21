# bench/xlsx — the cx-stdlib/xlsx measurement and cross-check

The measured competitors and the external oracles of `cx-stdlib/xlsx`
(`spec/03-approved/stdlib/xlsx.md` §6, §8; cx-core-code#157). The tooling that runs
them is cx: `scripts/xlsx_bench.cx` and `scripts/xlsx_crosscheck.cx`. The programs
here are Python and Go only because they are the libraries being measured or consulted.

## The bar

From the owner, on #157: time and peak RSS at or better than python-calamine on
READ and XlsxWriter on WRITE. The comparison is interpreted cx against those
Python 3.12 stacks, on one workbook of five sheets of 200,000 rows each (mixed numbers,
text, dates), quiet x3, with the table posted on #157 showing box, load and head.
excelize (Go), openpyxl's read and the multi-core cell are recorded, not judged.

## Running

    make xlsx-bench CX_BIN=vcx/target/cx            # the full size; wants load1 < 12
    make xlsx-bench CX_BIN=vcx/target/cx QUICK=1    # 2,000 rows: a smoke run
    make xlsx-crosscheck CX_BIN=vcx/target/cx

`CX_BIN` is the cx that runs the scripts, and also the cx that is measured and
checked (`--cx PATH` on `xlsx_bench.cx` measures another). It must carry
`cx-stdlib/xlsx`. The table's head line records its `--version`, including the
`build` line. The bar judges an optimized build, such as `vcx/target/cx` from
`make build-vcx`. The developer build (`vcx/target/cx-dev`, `build unoptimized`)
is several times slower, so it proves the harness but does not judge the bar.

Neither target is part of `make check`. On first use they build a venv at
`vcx/target/xlsx-bench/venv` from `python/requirements.txt` (pinned), using
`/opt/homebrew/opt/python@3.12/bin/python3.12`. That interpreter is the Homebrew
PGO+LTO build the parity rule names, and any other interpreter is refused. They also
build `go/` (excelize) into `vcx/target/xlsx-bench/xlsxbench` with the Go on PATH;
without Go, the excelize rows say so.

## xlsx_bench.cx

`--rows N` (200000), `--sheets N` (5), `--rounds N` (3), `--out DIR`
(`vcx/target/xlsx-bench`), `--quick` (2,000 rows), `--cx PATH`.

- **The dataset** is `python/gen_xlsxwriter.py OUT ROWS SHEETS`. Each sheet has a
  header row and then ROWS rows with the columns id (int), amount (float), label
  (10-char text), when (date, `yyyy-mm-dd`) and ok (bool). It is generated once per
  size (`OUT/input-ROWSxSHEETS.xlsx`) and is the input of every reader.
- **The readers**, each printing its row count, and what each cx reader is paired with
  (like for like on memory):
  - cx `parse` (`OUT/cx_read_parse.cx`), which holds the whole workbook, is paired with
    `python/read_calamine.py`. That script keeps every sheet's `to_python()` rows in one
    list until it prints the count.
  - cx `rows` (`OUT/cx_read_rows.cx`) reads a row at a time off a handle. It is paired with
    `python/read_calamine_sheetwise.py` (each sheet's `to_python()`, dropped before the next)
    and with `python/read_openpyxl.py` (`read_only`, a row at a time).
  - `go/` `read` (excelize `Rows`) is recorded.
- **The writers** all write the same rows from the same generator logic:
  - cx `emit` (`OUT/cx_write_emit.cx`) builds the whole workbook map first and then writes
    it with `io:write-file-bytes`. It is paired with `gen_xlsxwriter.py` (XlsxWriter default).
  - The cx streaming writer, `writer` / `write-sheet` / `write-row` / `finish`
    (`OUT/cx_write_stream.cx`), generates rows as it writes them. It is paired with both
    XlsxWriter default and `gen_xlsxwriter.py … constant` (`constant_memory`).
  - `go/` `write` (excelize `StreamWriter`) is recorded.
- **A preflight** runs every competitor once over a 10-row, 2-sheet input. A verb
  that answers `CXER7501 … not implemented` is entered in the table as
  `n/a (not landed)`. Any other failure is entered with its reason, and that
  competitor is not measured.
- **Each run** is its own process under `/usr/bin/time -l`. Before every run, the
  script waits for the 1-minute load to fall below 12, polling every 30 s for up to
  10 minutes; if it does not, the script refuses by name. Wall time is the monotonic
  clock around the process. Peak is the maximum resident set, in MB of 2^20 bytes.
  The rounds are interleaved across the competitors, and each cell is the median.
- **Checked answers.** Every reader's count must equal the dataset's rows. Every
  writer's output, read back by `python/digest_calamine.py`, must have the dataset's
  digest. A competitor that fails either check gets no number.
- **The multi-core cell** runs `hw.ncpu` concurrent copies of the cx `parse` read and
  of the calamine read. It records the batch wall time, the aggregate rows/s and the
  largest copy's peak.
- **The table** goes to stdout and to `OUT/table.md`. Its header block records:
  - the box: hostname, CPU, `hw.ncpu`, memory
  - load1 before the first run and after the last
  - the head (`git rev-parse --short HEAD`, the cx `--version`)
  - the Python version and build
  - the package versions
  - the Go and excelize versions
  - the dataset's rows and bytes

  The header block also names the build that judged the bar.

  The pairs table prints cx / its competitor for time and for peak, for every pair above.
  A ratio at or below 1.00 means cx is at or better than that competitor; reading the bar
  from the pairs is the owner's call.

Exit 0 when measured, 1 when a run failed or a check disagreed, 2 when refused.

## xlsx_crosscheck.cx

Each comparison reads one file twice: once with the Python library, whose dump script
prints canonical JSON, and once with the module. It then compares the two field by
field and prints every difference:

- **cx → openpyxl.** `emit` writes a workbook that exercises every feature of §2:
  every typed cell kind, formulas with and without a cached value, number formats,
  every style key, column widths, merged ranges, defined names (global and
  sheet-local) and two sheets. A second workbook uses the 1904 epoch.
  `python/dump_openpyxl.py` reads both, and so does `parse-with-opts {shape: :cells}`.
- **openpyxl → cx.** `python/write_openpyxl.py` writes the same features, error
  cells included, and the two readers compare as above.
- **ods both ways, values only**: `emit-ods` → `python/dump_pandas_ods.py`, and
  `python/write_pandas_ods.py` → `parse-ods`. pandas reads values only, so numbers
  compare by value.
- **Streaming.** The workbook written by `writer` … `finish` must load in openpyxl
  equal to `emit`'s. `rows` / `rows-with-opts {shape: :cells}` over the
  openpyxl-written file must equal `parse`.

A cell's fields are its value (kind and text, numbers by value), formula, number
format and the §2.5 style keys. A key the cell does not set takes openpyxl's default
for an unstyled cell. An absent alignment reads as Excel's default (§2.5): `align`
is `general` and `valign` is `bottom`, so a written `valign: :bottom` that reads back
as absent agrees. The sheet fields are the sheet names, column widths and merged
ranges, plus the workbook's defined names and epoch. The files are left in
`vcx/target/xlsx-crosscheck`.

Exit 0 only when every comparison ran and agreed. A comparison that could not run,
for example because a verb has not landed, is named and fails the check.
