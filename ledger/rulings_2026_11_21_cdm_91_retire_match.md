# Operator decision 2026-11-21 17:18 ET — retire the report-card match json-parse-bytes-slim

**Status: RULED (operator, 2026-11-21 17:18 ET, to the dispatcher's ask CD91-MATCH on https://github.com/cx-home/cx-core-data/issues/91). CDM-91.**

## The operator's words, verbatim

"a" — to the ask "(a) Retire that one comparison from the report card, with a note saying the plan was
ruled out; the issue can then close on its remaining rows if they pass".

## CDM-91 — a report-card match whose bar a ruling ruled out is retired, named with that ruling, and enters no count

The match json-parse-bytes-slim measured the JSON slimming plan of https://github.com/cx-home/cx-core-data/issues/91
(parse at most 3,700 B after step D2, 3,330 B after D3). The dispatcher's ruling JSON-REPR-91 (b), 18:27 ET 11-20,
kept the parsed-JSON representation as it is; https://github.com/cx-home/cx-private/issues/1923's k >= 8 cause read
as no allocation-volume defect (bytes per unit flat in k), so the plan does not return and its bar cannot be met.

A match marked retired="<ruling id>" with a retired-note= saying why is out of the graded set: it prints in the
card's 'Retired comparisons' list with its ruling and note, enters no summary box, score, furthest, shines or
levers list, and `make close-check` cites it for no issue. A retired match with no ruling id (2–6 capital
letters, a dash, digits) or no note is refused by `make report-card-check`. The issue closes on its remaining
rows only if `make close-check` reads OK on the merged head.
