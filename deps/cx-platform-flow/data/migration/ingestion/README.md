# __name__ — a ingestion integration

Written by `cx migration new __name__ --like ingestion` from the reference app `ingestion`
(cx-platform-reference). It does not run as emitted: it runs when no todo is left.
`cx migration status` names each todo; the integration rung refuses while any remains.

## What the ingestion reference proves

| method and path | role | answers |
|---|---|---|
| `POST /api/documents?name=N` (body: the bytes) | ingest | 201 `{"document": D}` stored; 200 the same bytes again; 422 `{"document": D}` quarantined; 422 `name: can't be blank`; 415 `type: is not supported`; 422 empty; 413 |
| `GET /api/documents/:id` | reader | 200 `{"document": D}` (stored only); 404 |
| `GET /api/documents/:id/content` | reader | 200 the bytes as received, `Content-Type` `text/csv`, `application/json`, `application/vnd.openxmlformats-officedocument.spreadsheetml.sheet` or `text/plain; charset=utf-8`; 404 |
| `GET /api/documents/:id/records` | reader | 200 `{"records": [ … ], "count": N}`; 409 `type: has no records` for text; 404 |
| `GET /api/documents?q=T&type=Y` | reader | 200 `{"documents": [D…], "count": N}`, stored only, newest first; both parameters optional |
| `POST /api/sources/inbox/scan` | ingest | 200 `{"scan": {"seen", "stored", "duplicates", "quarantined", "refused"}}` |
| `GET /api/quarantine` | steward | 200 `{"documents": [D…], "count": N}`, quarantined only, newest first |
| `GET /api/quarantine/:id` | steward | 200 `{"document": D}`; 404 |
| `DELETE /api/documents/:id` | steward | 204, stored or quarantined; 404 |
| `GET /api/mail` | steward | 200 `{"sent": N, "sinks": [{"name", "to", "sent"}], "accepted": [{"to", "subject"}]}`: what each mail sink sent and what the relay accepted |

## The decisions this shape leaves

Each one is a `[todo about= why= like=]` row or a `:todo` value in the documents here.

- **source** — the system this integration reads, and how it authenticates. Like: file-drop reads an SFTP and an FTPS drop by password; db-cdc reads a database by its change log; saas-sync calls a REST API with OAuth; scheduled-batch reads a database and an HTTP feed by bearer token; ingestion takes uploads and an inbox directory.
- **engine** — the legacy database engine, postgres or mysql, on the gateway and the service row. Like: db-cdc and bulk-load read postgres; cx-platform-reference#18 runs the same proofs on mysql.
- **schedule** — when the integration runs. Like: file-drop runs nightly on a cron binding; scheduled-batch runs a nightly batch; saas-sync runs on each tick of the change feed.
- **business-key** — the field that identifies one record in both systems. Like: file-drop keys an order by its id; db-cdc keys a row by its primary key; saas-sync keys an invoice by its number.
- **schemas** — the contracts each record is checked against on the way in and on the way out. Like: file-drop checks schemas/drop-file and schemas/order; db-cdc checks change, inventory and orders; saas-sync checks billing and delta.
- **owners** — who owns the integration, and the access group that may run it and read its records. Like: every reference app names a business owner and one access group in its integration record.
- **sinks** — where failures, parked records and reports are mailed. Like: file-drop mails dead letters to data-quality; db-cdc mails drift and parked changes; scheduled-batch mails the report to finance.
- **load** — the measure row: how many records one measured run carries. Like: file-drop measures 10000 records; db-cdc 1000 changes and 2000000 reconciled rows; bulk-load 1000000 orders.

## The ladder

1. **script** — `grants.cxd` declares every program the harness runs, and allows what each one reaches. `run.cx` exits 0 under its grants.
2. **integration** — `cx integration check` passes for every `[flow]` of `integration.cxd`. No todo is left. The scenario is byte-identical across three runs.
3. **production** — the measure row is recorded at the current pin. Every notice sink resolves, the access group is named, and every handle resolves.
