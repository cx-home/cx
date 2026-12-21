# bench/name_index — the element-name index's speed gate (cx-platform-store#43)

The store plan (`docs-src/canonical/cxstore/plan.md`, phase 1) gates the secondary indexes and the query rewriter
against BaseX on fixed tree workloads. This is that gate for the element-name index (store.md §6.5a): the same
records, the same name-step queries, cx's store against BaseX on the same machine.

- `name_index_bench.cx N DIR RUNS` — N records in a `file://` store opened with `name-index`, each query RUNS times
  indexed, then on a handle without the index (the scan).
- `basex_bench.sh N RUNS BASEX_ZIP` — the same records as N documents of one BaseX database (`basex_create.xq`),
  BaseX's own release run inside the official Java container image (removed at the end), each query RUNS times with
  its answer serialized.

The queries: `//alert` (0.1 % of the documents), `//flag` (1 %), `//flag/@v`, `//rec[= $_/flag/@v 'on']`,
`//alert/@level`, `//kind` (every document). The gate: each query's indexed time at or under BaseX's, on a quiet
machine, at N = 1,000,000.
