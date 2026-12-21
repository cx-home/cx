# `cx-stdlib/xlsx` — spreadsheets as values, and a row at a time

Two runnable scenarios, each a directory with a `run.sh` and an `expected.txt`;
run the driver from inside its directory and compare its whole output:

```sh
cd examples/xlsx/roundtrip && CX=cx sh run.sh
cd examples/xlsx/stream && CX=cx sh run.sh
```

| Scenario | What it shows |
| -------- | ------------- |
| [`roundtrip/`](roundtrip/) | A workbook built as a map — typed cells, a formula with its cached value, a number format, a style, column widths, a merged range, a defined name, two sheets — emitted as `.xlsx` and read back as values, as cell maps and as records keyed by the header; the same workbook as `.ods`. |
| [`stream/`](stream/) | 100,000 rows written through `writer` / `write-sheet` / `write-row` / `finish` and read back through `rows` under a `[?reduce]`, holding one row in hand; the first three rows pulled with `[take 3]`. |

The codec verbs (`parse`, `emit`, `parse-ods`, `emit-ods`, `sheet-names`) are pure: bytes
in, a value out, no capability. Only reading and writing the files needs `--allow-read`
and `--allow-write`, and only the handle verbs (`rows`, the writer) read or write as they
go. The spec is [`spec/03-approved/stdlib/xlsx.md`](../../spec/03-approved/stdlib/xlsx.md);
every verb's documented example is a case in
[`conformance/stdlib/xlsx.cxd`](../../conformance/stdlib/xlsx.cxd).
