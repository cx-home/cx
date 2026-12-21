# The migration kit — a primer

This is the path a new cx migration project walks, from an empty directory to an integration at
the **production** rung. Every step names the command that proves it and the document it changes.
The scaffold leaves a `[todo]` row at each decision, and each row's `why=` is the first sentence of
that decision's section below, so the documents and this primer say the same thing (flow.md §4.32).

`cx migration status` is the map: one row per integration, its rung, its stage, and `next=`, the
first check of the next rung that does not hold. Run it after every step.

## 1. Start the project

```
cx migration new --allow-all
```

writes the project shape into the working directory: a `Makefile` whose targets are the kit's
verbs, `pins.cxd` with the cx row left as a todo, `devbox.json`, an empty `measure.cxd` and
`grants.cxd`. Pin the cx the project runs on (`pins.cxd`, then `make pin`); every later check is
taken on that pin. The cx row's `sha=` is the commit, in full or abbreviated as `cx --version`
prints it (at least 7 digits): either spelling names the same pin, and a row `measure-check`
recorded at one holds for the other.

## 2. Scaffold an integration

```
cx migration new orders --like file-drop --allow-all
```

writes `orders/` from one of the five reference shapes. Each shape is a working app in
cx-platform-reference, reduced to its signatures and its decisions:

| shape | from | started by |
|---|---|---|
| `file-drop` | cx-platform-reference's `file-drop/` | file |
| `db-cdc` | cx-platform-reference's `db-cdc/` | schedule |
| `saas-sync` | cx-platform-reference's `saas-sync/` | schedule |
| `scheduled-batch` | cx-platform-reference's `scheduled-batch/` | schedule |
| `ingestion` | cx-platform-reference's `ingestion/` | file |

## 3. The decisions the scaffold leaves

`cx migration status` names every todo left (the integration rung refuses while any remains); the
rows are in the record and in the declarations, never in prose. A todo's body is learned from four
places: the row's `why=` and its section below; `like=`'s app in cx-platform-reference; the run
library's and the flow module's own documents (`cx stdlib source cx-platform/migration`,
`cx stdlib source cx-platform/flow`); and the language (`cx primer`). Each decision below is one row's
`why=`, followed by how the reference apps decided it:

### source

The system this integration reads, and how it authenticates.

Like: file-drop reads an SFTP and an FTPS drop by password; db-cdc reads a database by its change log; saas-sync calls a REST API with OAuth; scheduled-batch reads a database and an HTTP feed by bearer token; ingestion takes uploads and an inbox directory.

In the documents: `gateway kind=`, `gateway auth=`, `gateway host=`, `gateway user=`, `gateway base-url=`, `gateway url=`

### engine

The legacy database engine, postgres or mysql, on the gateway and the service row.

Like: db-cdc and bulk-load read postgres; cx-platform-reference#18 runs the same proofs on mysql.

In the documents: `gateway backend=`, `service image=`

### schedule

When the integration runs.

Like: file-drop runs nightly on a cron binding; scheduled-batch runs a nightly batch; saas-sync runs on each tick of the change feed.

In the documents: `on cron=`, `on every=`, `on at=`

### business-key

The field that identifies one record in both systems.

Like: file-drop keys an order by its id; db-cdc keys a row by its primary key; saas-sync keys an invoice by its number.

In the documents: `noun identity=`

### schemas

The contracts each record is checked against on the way in and on the way out.

Like: file-drop checks schemas/drop-file and schemas/order; db-cdc checks change, inventory and orders; saas-sync checks billing and delta.

### owners

Who owns the integration, and the access group that may run it and read its records.

Like: every reference app names a business owner and one access group in its integration record.

In the documents: `owners business=`, `owners report=`, `owners escalation=`, `access group=`

### sinks

Where failures, parked records and reports are mailed.

Like: file-drop mails dead letters to data-quality; db-cdc mails drift and parked changes; scheduled-batch mails the report to finance.

In the documents: `mail-sink to=`, `mail-sink from=`

### load

The measure row: how many records one measured run carries.

Like: file-drop measures 10000 records; db-cdc 1000 changes and 2000000 reconciled rows; bulk-load 1000000 orders.

### The programs

The decisions above are rows in the record and the declarations. The programs the scaffold
writes keep the reference app's signatures and its comments, and each def's body is a
`[todo about=<def> ...]` row (a value only the integration knows, such as a cron, is a `:todo`):
`status` names them one at a time, as
`next='integration: todo: <file> line <n> <def>'`. Write a program after every program of the
integration it imports (`[?lib './...']`), and a `run.cx` (a scenario, which the script rung runs)
and `measure.cx` (the measure row, which the production rung reads) last. A body is learned from its
file's header comment, which says what each def does, and from the modules the file imports
(`cx stdlib source <module>`); `like=`'s app in cx-platform-reference has every body written.

**file-drop**: 98 todo bodies in 7 programs

| program | todo bodies | its first, as `status` names it |
|---|---|---|
| `job.flow.cx` | 2 | `todo: job.flow.cx line 2 cron` |
| `runner.cx` | 1 | `todo: runner.cx line 20 cron` |
| `transform.cx` | 12 | `todo: transform.cx line 35 kind-of` |
| `drop.cx` | 44 | `todo: drop.cx line 68 actor-id` |
| `job.cx` | 34 | `todo: job.cx line 5 cron` |
| `run.cx` | 3 | `todo: run.cx line 32 step` |
| `measure.cx` | 2 | `todo: measure.cx line 14 or-minus-one` |

**db-cdc**: 160 todo bodies in 11 programs

| program | todo bodies | its first, as `status` names it |
|---|---|---|
| `apps.cx` | 14 | `todo: apps.cx line 25 inventory-url` |
| `job.flow.cx` | 2 | `todo: job.flow.cx line 35 flow` |
| `measure_store.cx` | 2 | `todo: measure_store.cx line 22 row-of` |
| `reconcile.cx` | 26 | `todo: reconcile.cx line 28 tables` |
| `transform.cx` | 15 | `todo: transform.cx line 30 numeric-fields` |
| `job.cx` | 87 | `todo: job.cx line 91 features-file` |
| `measure_publish.cx` | 1 | `todo: measure_publish.cx line 18 main` |
| `mysql/run.cx` | 2 | `todo: mysql/run.cx line 26 step` |
| `run.cx` | 3 | `todo: run.cx line 51 step` |
| `measure.cx` | 7 | `todo: measure.cx line 49 cycle-row` |
| `mysql/measure.cx` | 1 | `todo: mysql/measure.cx line 11 main` |

**saas-sync**: 83 todo bodies in 6 programs

| program | todo bodies | its first, as `status` names it |
|---|---|---|
| `job.flow.cx` | 1 | `todo: job.flow.cx line 24 flow` |
| `mock/ledgerly.cx` | 15 | `todo: mock/ledgerly.cx line 29 path-of` |
| `transform.cx` | 7 | `todo: transform.cx line 22 number-or-text` |
| `job.cx` | 57 | `todo: job.cx line 59 doc-at` |
| `run.cx` | 2 | `todo: run.cx line 33 main` |
| `measure.cx` | 1 | `todo: measure.cx line 16 main` |

**scheduled-batch**: 115 todo bodies in 12 programs

| program | todo bodies | its first, as `status` names it |
|---|---|---|
| `apps.cx` | 4 | `todo: apps.cx line 15 product` |
| `job.decl.cx` | 4 | `todo: job.decl.cx line 7 flow` |
| `job.flow.cx` | 4 | `todo: job.flow.cx line 3 cron` |
| `mail-sinks.cx` | 2 | `todo: mail-sinks.cx line 11 from` |
| `mock/fx.cx` | 2 | `todo: mock/fx.cx line 9 header-of` |
| `pipeline.decl.cx` | 9 | `todo: pipeline.decl.cx line 16 flow` |
| `runner.cx` | 1 | `todo: runner.cx line 21 cron` |
| `transform.cx` | 8 | `todo: transform.cx line 23 int-or-text` |
| `batch.cx` | 42 | `todo: batch.cx line 48 doc-at` |
| `job.cx` | 36 | `todo: job.cx line 7 cron` |
| `run.cx` | 2 | `todo: run.cx line 9 cron` |
| `measure.cx` | 1 | `todo: measure.cx line 19 main` |

**ingestion**: 59 todo bodies in 4 programs

| program | todo bodies | its first, as `status` names it |
|---|---|---|
| `acceptance/sheets.cx` | 1 | `todo: acceptance/sheets.cx line 11 book` |
| `server.cx` | 52 | `todo: server.cx line 60 doc-at` |
| `run.cx` | 4 | `todo: run.cx line 19 start` |
| `measure.cx` | 2 | `todo: measure.cx line 19 one` |

## 4. The ladder

A rung holds when every check on it and below it holds. The checks, in the order `next=` names
them:

**script**

- the directory has an integration record (`integration.cxd`)
- it has a scenario: `run.cx` and `expected.txt`
- `grants.cxd` has a `[program name='run.cx']` row allowing every capability the program's effect graph reaches (a granted capability it does not reach is a finding, not a failure)
- the scenario passes under those grants (`cx migration scenarios NAME`)

**integration**

- `cx integration check` holds for every `[flow]` of the record: its pipeline or job, their flow documents, the acts the resolver carries, the schedule
- no todo is left in the directory's documents
- the scenario is byte-identical across three runs, each on fresh services (`cx migration scenarios --runs 3 NAME`)

**production**

- `measure.cxd` has a row for the integration at the current pin (`cx migration measure-check`)
- the record has a `[notice sink=]` row and an `[access group=]` row
- every sink, group and handle the record names resolves: a declared mail sink, a group of the roster, a handle the PEP resolves

A `[finding]` under a status row names a granted capability the program's effect graph does
not reach. It never holds a rung back, and it stays on the row at production. Act on it only to
narrow a grant the program does not need; keep a grant the graph cannot see (what a subprocess,
or a library the graph cannot resolve, reaches).

## 5. The stage, and its proof

The record's `status=` is the integration's stage (`:planned`, `:loaded`, `:captured`,
`:cut-over`). A stage past `:planned` is proved by a line `stage-proof=<stage>` in the
scenario's `expected.txt`: `status` reads it as `proof=held` when the scenario is green, `red` when
it is not, `missing` when no such line is there, and `declared` for a planned stage.

A person writes `status=` when the domain reaches the stage, and the scenario's `stage-proof=`
line proves it. The rungs do not read the stage: an integration at production with
`stage=':planned' proof=declared` is at the ladder's top, and the stage is the migration's own
progress past it, from the first load to the cut-over.

## 6. The firsts, in the order a team meets them

- **The first refusal.** A program reaches a capability its `grants.cxd` row does not allow, and
  cx refuses it at the effect point. The script rung's grants check names the program and the
  capability; widen the row by exactly that word, never `--allow-all`.
- **The first handle.** A credential is a handle in the deployment (`handle:<provider>/<name>`),
  sealed with `cx secrets put HANDLE --deployment FILE`, never a value in a document. The
  production rung's integration check refuses a handle that does not resolve under the PEP.
- **The first crash and resume.** A run is a journaled flow: a step that failed is retried or
  resumed from the journal (`cx flow` — flow.md §4.21), not re-run from the start; a scenario
  that crashes a run and resumes it shows the resumed steps in its `expected.txt`.
- **The first dead-letter.** A record the pipeline cannot land is parked with its reasons, never
  dropped; the record's `[notice sink=]` rows name who is mailed. The production rung refuses a
  record with no notice sink.
- **The first measure row.** `cx migration measure-check` runs each project's `measure.cx` three
  times at the pin and records the medians of time and peak RSS in `measure.cxd`; a row worse by
  more than 10% than the last pin's is confirmed side by side before it is a regression. The
  production rung needs this row at the current pin.

## 7. The kit's verbs

| verb | does |
|---|---|
| `cx migration new [NAME --like SHAPE]` | the project shape, or one integration directory |
| `cx migration status [DIR]` | every integration's rung, stage, proof and next check |
| `cx migration scenarios [--runs N] [NAME…]` | each scenario on fresh services, compared with `expected.txt`; N runs must be identical |
| `cx migration measure-check` | the re-pin's measurement: three runs, medians, the 10% rule |
| `cx migration manifests` | the deploy manifests generated from each `services.cxd` |
| `cx migration pin SHA` | the pinned cx built into `.pin/` |
| `cx migration check` | the gate: manifests unchanged, every scenario green, the skeletons equal to the kit's, no todo past `:planned`, no credential in a tracked file |
