# `cx-platform/migration` — the migration kit: a scaffold, a ladder, status as a query

```cx
[module-meta name=migration ring=1 tier=D status=current]
```

**Status:** Current. Authored for **cx-private#1990** under **RULED: 1990-q1a, 1990-q2a, 1990-q3a,
1990-q4a**. The module ships in this repository beside `cx-platform/flow` (`stdlib/migration.cx`),
and its normative text is [flow.md](flow.md) §4.32.
This page is the module's catalog entry: what it is, what it answers, and what it owes each module
it touches. Where this page and flow.md §4.32 differ, §4.32 governs.

## §1. Scope

`cx-platform/migration` gives a cx migration project one shape. It writes a new integration from
one of five shapes (`file-drop`, `db-cdc`, `saas-sync`, `scheduled-batch`, `ingestion`), lists the
decisions a scaffold leaves open, and answers where each integration directory stands on the ladder
as a query over its files. It also carries the project's harness — run, measure, manifests, pin,
check — as the kit's verbs, so a project imports them instead of keeping its own copy.

It is not an engine. A run is a flow (flow.md §4), the record is the integration record
(flow.md §4.30), and every check the ladder reads is one `cx-platform/flow` already answers.

## §2. The surface

| def | section | what it answers |
|---|---|---|
| `shapes` | §4.32.1 | the five shapes, in the order the primer walks them |
| `skeleton-of`, `scaffold`, `scaffold-project` | §4.32.1, §4.32.2 | a shape's files as data, with the name in place; the project's own files |
| `todos-in`, `todos` | §4.32.3 | every `[todo about= why= like=]` row and `:todo` value left in a project's CX documents |
| `status` | §4.32.4–§4.32.6 | each directory's highest rung whose every check holds, the next failing check, the stage's proof |
| `cli-new`, `cli-status`, `cli-scenarios`, `cli-measure-check`, `cli-manifests`, `cli-pin`, `cli-check` | §4.32.7 | the `cx migration` command line (cx-core-code cli.md §3.14) |

A refusal is `CXER4965` (`E_COORD_ARG_INVALID`), naming what was given and what is accepted.

## §3. Integration map — what this module owes each neighbor

| module | what migration uses | what it owes |
|---|---|---|
| `cx-platform/flow` | `integration-catalog`, `integration-check`, `pipeline-check`, `job-check`, `job-readout`, `retry-now`, the integration record (flow.md §4.30) | reads them; never re-implements a check the ladder reads |
| `cx-stdlib/io`, `path`, `env`, `process` | the project's files, the harness's subprocesses | each charged to the capability the program was granted; nothing written outside the project directory |
| `cx-stdlib/yaml` (codec) | the generated deploy manifests | the manifests are derived from `services.cxd`, never edited by hand |
| `cx-stdlib/hash` | the sha-256 of what a project's measured figures depend on (`measure-check`) | a figure is stale when that digest changes |
| `cx-stdlib/diagram` | the effect graph of a program (diagram.md §11, full level) | the capabilities `status` compares with the grants, read, never re-derived |

## §4. Conformance

`conformance/platform/flow.cxd` flow-241 (the scaffold), flow-242 (the todo scan) and flow-243
(status), as flow.md §4.32.9 lists them with the rest.
