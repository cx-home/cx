# A cx migration project

Written by `cx migration new`. Each integration is one directory, written by
`cx migration new <integration> --like <shape>` from one of five shapes: file-drop, db-cdc,
saas-sync, scheduled-batch, ingestion.

Each integration climbs three rungs, and `cx migration status` says where each one stands:

1. **script** — its programs run under the grants they declare.
2. **integration** — `cx integration check` passes, no todo is left, and the scenario is byte-identical across three runs.
3. **production** — the measure row is recorded at the current pin, and the record is complete.
