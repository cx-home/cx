# Ruling 2026-10-23: cx-stdlib/table lands its surface ahead of its rows (TABLE-1)

**Status: RULED (the owner, via the integrator on STREAMS/state/claims.txt, RULING TABLE-1 of 2026-10-23T01:30:30Z; recorded by core-data-epic).** The question was core-data-epic's ASK on claims of 2026-10-23: cx-core-code#164 #165 #166 #167 #168 each close on a conformance corpus and a 1e7-row performance row, and the owner's ruling of 2026-10-22 had stopped performance work until surface, soundness, core and bugs are done.

> RULING owner 2026-10-23T01:30:30Z (via integrator): TABLE-1 — cx-core-code#164 #165 #166 #167 #168 = (a): land the surface (spec, both paths, corpus, docs) now; the five stay open on their 1e7-row rows until performance resumes.

## TABLE-1 — the decision

- **(a).** The surface lands now: cx-core-code `spec/03-approved/stdlib/table.md` (the module cx-private#1957's D5 (a) of 2026-10-21 named `cx-stdlib/table`: pivot and unpivot, rolling, expanding, rank, lag and lead, resample and the as-of join, is-missing, drop-missing, fill and the `{nulls: :skip}` aggregate; band `CXER7600–7609`), `similar.md` §5.1's `[$join]` types, keys and records, both paths (a list of maps and a shaped record list answer alike), `conformance/stdlib/table.cxd`, the fn-docs.
- The five issues stay open on their performance rows (each issue's 1e7-row row at or below pandas and the best of DuckDB and polars); no measurement is queued until performance work resumes.

Where it lands: the cx-private pin of cx-core-code that carries `stdlib/table.cx` and its registry and governance rows.

Cites: cx-core-code#164, #165, #166, #167, #168; cx-private#1957.
