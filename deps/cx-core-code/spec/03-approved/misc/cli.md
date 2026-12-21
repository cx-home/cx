# CX Command-Line Interface

**Status:** Current

The CX CLI (`cx`) is the one user-facing binary over the V core — the
same parser, canonicalizer, and evaluator that back `libcx` (per
[`core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md)) and every host-language binding. The
CLI adds only CLI concerns: argv parsing, file I/O, exit-code mapping,
and diagnostic rendering. This spec is normative for the argv grammar,
exit codes, and stdout / stderr framing.

The CLI is the single user-facing tool across all platforms;
binding-specific REPLs and scripts SHOULD shell out to `cx` rather
than re-implement subcommand behaviour, so that exit codes and
diagnostic formatting stay uniform.

Subcommand dispatch, the `cx --help` catalog, and every
per-subcommand `--help` body are generated from ONE registry
(`vcx/cmd/main.v`, the `SubcommandSpec` table): a subcommand cannot
exist without being documented, and help can never drift from
dispatch.

---

## 1 — Global invocation

```
cx [RUN FLAGS] FILE.cx [ARGS...]      # run a CX resource (the default action,
                                      # §3.7); ARGS are the PROGRAM's argv
cx [RUN FLAGS] - [ARGS...]            # run a program from stdin (a pipe into
                                      # bare `cx` with no FILE also evaluates
                                      # stdin)
cx [RUN FLAGS] -e 'PROGRAM' [ARGS...] # run an inline program (also
                                      # --expression)
cx --from=FMT [CONVERT FLAGS] [FILE]  # convert a data document (the data
                                      # reading)
cx SUBCOMMAND [ARGS]                  # one of the subcommands in §2
```

The bare surface (no subcommand token) has two readings, selected by
the flags — the **run** surface (the program reading, §3.7) and the
**convert** surface (the data reading; an explicit `--from=…`, a
structural projection, `--compact`, or `--lossless` selects it). A
bare `cx` with no input and a TTY on stdin prints usage and exits
non-zero.

**Flags bind before the resource** (RULED: PYE-2, #926 — the
interpreter convention: python/node/ruby). On the run surface, flag
parsing stops at the program resource (the `FILE` positional, `-e
'PROGRAM'`, or `-`); everything after it is the **program's** argument
vector, delivered verbatim through `$env:argv`
([`stdlib/env.md`](../stdlib/env.md) §3.2). There is no `--`
separator and no passthrough flag; a cx flag written after the
resource is a program argument, not a cx flag.

Unknown flags before the resource on the bare surface are a **hard
usage error** (exit 2) naming the flag — never a silent no-op (§3.7).
Subcommands likewise reject argv they do not understand with exit 2.

### 1.1 Global options

| Option | Meaning |
|---|---|
| `--help` / `-h` | Print help; exit 0. Uniform on every surface: `cx --help` prints the catalog, `cx SUBCOMMAND --help` (or `-h`) prints that subcommand's usage. |
| `--version` / `-v` | Print expanded version / build info (version, commit, build date, GC model, V-fork gitlink); exit 0. Also available as the `cx version` verb — a registry subcommand, so the bare word can never fall through to the run surface and evaluate a `./VERSION` file on a case-insensitive filesystem. |

### 1.2 Exit codes

| Code | Meaning |
|---|---|
| `0` | Success. |
| `1` | Error (parse failure, runtime error, I/O error) — or the subcommand's **meaningful negative**: `cx eq` / `cx diff` inputs differ, `cx lint` / `cx validate` findings at or above the `--fail-on` threshold, `cx select` empty match set, `cx lock --check` drift. |
| `2` | Usage error (bad argv, unknown flag, missing required argument, unknown subcommand). Some inspection subcommands also map unreadable input to 2. |

Exit codes `0–9` are reserved for CX-defined semantics. Bindings that
embed `cx` programmatically SHOULD map non-zero exits to their host's
exception hierarchy and never silently collapse a non-zero exit into
zero. Which of `1` / `2` a given subcommand emits for which condition
is normative per subcommand in §3 and summarised in §5.

### 1.3 Environment variables

The CLI itself is flag-driven; the few environment variables it
consults belong to specific subsystems:

| Variable | Effect |
|---|---|
| `CX_WORKER_THREADS` | Worker-pool sizing for the concurrency directives ([`core/code.md`](../core/code.md) §10.4). Sizing only — no value of this variable may change spawn semantics (`code.md` rule EV-ASYNC-SPAWN: eager spawn, fire-and-forget completion guaranteed). The historical `=0` reading that selected a lazy evaluate-on-await substrate is non-conforming; its reconciliation in the reference implementation is tracked (#707) for the stream-implementation phase. |
| `CX_STORE_KEK_<ID>` | Key-encryption keys for `cx store-rotate-kek` (§2.6). |
| `CX_ARROW_LIB` | Path to `libcx_arrow` for `cx table` Parquet / Arrow I/O. |

Command-line flags always override environment variables.

---

## 2 — Subcommand registry

The full dispatch surface — every verb below answers
`cx <verb> --help` with its usage. The tables group the registry by
concern; the registry itself (one table in `vcx/cmd/main.v`) is the
single source of truth.

### 2.1 Parse, format, canonical, lint, validate

| Subcommand | Effect |
|---|---|
| `cx fmt [FILE]` | Lossless canonical formatter (per [`core/canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md), lossless canonical): preserves comments / anchors, normalizes whitespace, quoting and layout to the `canonical` profile ([`core/formatting.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/formatting.md) §2). Also hosts the parser-based migration sweeps (`--migrate-predicates`, `--collapse-lets`) and the layout-preserving code mode for programs (`--code`, §3.1). |
| `cx canonical [FILE]` | Strict canonical text (per [`core/canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md), strict canonical): strips presentation; output is data-equivalent. |
| `cx hash [FILE]` | SHA-256 hex of the strict-canonical bytes — the content address of the document. |
| `cx eq A B` | Exit 0 iff `strict-canonical(A) == strict-canonical(B)`; exit 1 if they differ. |
| `cx diff [FLAGS] A B` | Semantic diff over the strict-canonical forms; exit 1 on a non-empty diff (§3.4). |
| `cx lint [FLAGS] [FILE]` | Style + correctness warnings; exit 1 at/above `--fail-on` (§3.5). |
| `cx imports [--fix [-w] \| --check] FILE...` | The import tooling: list a file's `[?lib]` imports against what it calls; `--fix` adds the missing `cx-stdlib` imports, removes the unused ones and sorts the block, rewriting only the `[?lib]` lines; `--check` exits 1 when `--fix` would change a file (§3.12). |
| `cx validate FILE --schema=SCHEMA.cxs [FLAGS]` | Schema validation per [`core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md); exit 1 at/above `--fail-on` (§3.6). |
| `cx corpus [FLAGS] FILE...` | Grade module conformance corpus files — `[case …]` documents carrying `[in-code …]` programs — with this binary; exit 1 on an enforced failure, 2 on a suite this lane cannot judge (§3.11). |

`FILE` is optional where bracketed — those subcommands read stdin when
it is absent (§4).

### 2.2 Conversion (the bare convert surface)

Conversion is a bare-surface flag set, not a subcommand family:

```
cx --from=FMT [--to=FMT] [--compact] [--lossless] [--include-root=DIR] [FILE]
cx --ast|--cx|--xml|--json|--yaml|--toml|--md|--csv|--tsv|--psv|--cxcol [FILE]
```

- `--from` / `--to` name any codec in the registry
  ([`core/codec.md`](../core/codec.md)); the accepted text-format set
  is `cx xml json yaml toml md csv tsv psv`, and an unknown name exits
  non-zero with the registry error (never silently folds to `cx`).
- Non-CX input files auto-detect their format from the extension
  (`.xml` / `.json` / `.yaml` / `.yml` / `.toml` / `.md`) and stay on
  the convert surface.
- The projection shorthands (`--json` etc.) pick the output form of a
  single input; `--ast` emits the AST JSON, `--cxcol` the binary
  columnar form (§4).
- `--ast` projects the document's OWN reading: the data reading, or the
  program reading when only the program reader accepts the bytes
  (RULED: 1536-a).
- `--lossless` requests type-preserving output per
  [`core/conversions.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md) §0.2 and is accepted
  only by lanes whose emitter implements a lossless image (`cx`,
  `xml`, `json`, `yaml` — read from the codec registry's capability
  flag); every other lane rejects the flag loudly (exit 2).
- `--include-root=DIR` resolves `[?cx include=…]` directives against
  `DIR` before conversion (include resolution is opt-in per
  [`core/code.md`](../core/code.md) §13).

### 2.3 Code evaluation

| Surface | Effect |
|---|---|
| `cx [--data=INPUT] [FLAGS] FILE.cx [ARGS...]` | The **default action** (the run surface, §3.7): parse and evaluate the resource per [`core/code.md`](../core/code.md) §1.3. A pure-data document evaluates to itself. `ARGS` are the program's argv (§3.7). |
| `cx eval [--data=INPUT] [FLAGS] PROGRAM.cx [ARGS...]` | Documented alias of the default action (prefer the plain `cx FILE.cx` spelling). Adds the inline forms `-e 'PROGRAM'` / `-d 'INPUT'` and `--target=FMT`. Same positional rule as the run surface. |
| `cx select 'PATH' [FILE]` | CXPath query over a document; matches print in canonical CX (§3.8). |

The debug surface (`cx dap`, `cx debug attach`, `cx debug replay`) is
specified in [`debug.md`](debug.md) but is **not yet shipped** — the
verbs are not in the registry and dispatch as usage errors until that
spec's implementation lands.

The retired narrow CXPath ABI (`cx_select` / `cx_select_all`, see
[`core/abi.md §2.7`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md)) is NOT re-exposed by the CLI;
`cx select` evaluates a CXPath value expression through the one
program evaluator and inherits its semantics (§3.8).

### 2.4 Inspection and visualisation

| Subcommand | Effect |
|---|---|
| `cx diagram PROGRAM.cx [--format=mermaid\|svg\|png] [-o OUT] [--allow-subprocess]` | Render a CX program as a diagram; every format embeds the source bytes, so the diagram reverse-parses to the same AST. `svg`/`png` render through graphviz `dot` and therefore REQUIRE the `subprocess` grant (`--allow-common` / `--allow-all` also carry it); without it the command refuses with `CXER0271` naming the flag, never substituting the dot-less envelope. With the grant but no `dot` on PATH the dot-less envelope is emitted, and still reverse-parses. `mermaid` needs no capability. |
| `cx test [PATH…] [--allow-<cap>…]` | test.md §2.3's runner: every `[?def test-NAME …]` of each `*_test.cx` (a directory PATH, default `.`, searched recursively) runs and reports PASS / FAIL naming the err, a `[?const test-NAME-cases (…)]` runs it once per `[case …]` (test-NAME[i]), and the run exits 1 when any test fails; it grants nothing (cx-private#1552, RULED: STREAM-1). |
| `cx code-diagram [FILE\|-] [--level=min\|compact\|full] [--view=auto\|erd\|cfg\|seq\|effects\|instance]` | Mermaid emitter: `auto` infers flowchart / erDiagram / sequenceDiagram; a forced view draws that subject or refuses `CXER0282` by name (`diagram.md` §11.1, RULED: 1377-a); `instance` draws the occurrence graph the playground draws — one box per element / directive occurrence under its container, attributes as a name/value table, an operator head as `head arg arg` (cx-private#987). |
| `cx code-tree [FILE\|-]` | Tree View JSON rendering of a CX source. |
| `cx demo` | Self-contained showcase (no file I/O, no network, < 1 s). |
| `cx scaffold KIND` | Typed, commented skeleton on stdout (`config` / `data` / `doc` / `log` / `table`). |
| `cx version` | Version / build info — identical output to `-v` / `--version` (§1.1). |
| `cx stdlib list [--synthesized\|--codecs]` / `cx stdlib source MODULE` | The modules the loader registers, one per line as `<resolver>\t<origin>`, and a module's registered source. A module the RUNNING build does not wholly contain carries a third column naming the build that does — `not in this build: cli profile` for a module whose local-effect pack the build compiles out, `clock reads not in this build: cli profile` for `cx-stdlib/time` (the `time` pack is its clock reads alone, RULED: TIMEP-1), `platform natives not in this build: platform profile` for a `cx-platform/` module off the platform build — read off the same `-d` gates that compile the natives out; the platform build contains every module and prints two columns. A program's (or a user module's) `[?lib]` of a module whose pack the build compiles out refuses AT THE IMPORT with `cx-err:CXER0213` naming the module, the pack and the cli and platform profiles that carry it, not at the first call; a bundled module importing it answers at its own composition point (RULED: SPF-1), and a `cx-platform/` module's pure surface stays importable (RULED: PNAT-1) (GAPS-1, cx-private#1813 §21; `stdlib_build_test.v`). |

### 2.5 Tabular

| Subcommand | Effect |
|---|---|
| `cx table info FILE` | Column / row counts, types, byte size of a `[table[…]]` block. |
| `cx table dump FILE [--to=cx\|parquet\|arrow] [--output=FILE]` | Export a table block. |
| `cx table load FILE [--from=cx\|parquet\|arrow] [--to=cx] [--output=FILE]` | Import to a table block. |

`FILE` may be omitted to read stdin. Parquet / Arrow I/O requires
`libcx_arrow` (built with `-d cx_arrow_files`; located via
`CX_ARROW_LIB`).

### 2.6 Project and service

| Subcommand | Effect |
|---|---|
| `cx lock [FLAGS] [FILE...]` | Generate / verify `cx.lock` from `[?lib]` directives (per [`core/lockfile.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/lockfile.md)); `--check` exits 1 on drift. |
| `cx lsp [--verbose]` | The CX language server on stdio. |
| `cx flow run FLOW.cx --env ENV.cx [--docs DIR] [--journal URL \| --ephemeral] [--<arg>=VALUE]... [--actor=ID] [--authority=ID] [--stream=NAME]` | Run a flow document to terminal or to its parked step (§3.10): `validate` → `start` → advance-until-parked. Exit 0 on a terminal `:done` run; 1 on a parked or failed one, with the record printed. |
| `cx flow validate FLOW.cx --env ENV.cx [--docs DIR]` | Validate a flow document against `--env`'s module tree; no journal (§3.10). Exit 1 on a refusal. |
| `cx flow simulate FLOW.cx RESULTS.cx [--env ENV.cx] [--docs DIR] [--<arg>=VALUE]...` | Run the runner law over a supplied result table; no journal (§3.10). Exit 1 on a refusal. |
| `cx flow status --journal URL RUN-ID [--stream=NAME]` | The run record for `RUN-ID`. Exit 1 when the id is unknown. |
| `cx flow serve RUNNER.cx [--for DURATION]` | Run the standalone runner a `[runner …]` document describes (§3.10): boot `rearm`, the ingress, and the courier ticking its `[on …]` bindings. Runs until stopped, or for `--for`. Exit 1 on a malformed `[runner]` document (`CXER4965`) and on a boot that refuses — an ingress that cannot be bound (`CXER4539`) has not started, so it is never a stopped report at exit 0. |
| `cx xap scaffold NAME [--dir DIR] [--answers FILE --as PRINCIPAL]` | Emit one composition pattern ([`composition.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/composition.md) §3.1–§3.7) or automation skeleton (§3.10) as its declaration skeleton and README, into `DIR` (default `./NAME`); pure — no network, no clock, nothing read from the tree but `FILE` (§3.9, RULED: COMP-1). A `NAME` outside the closed set exits 2 naming the seven patterns and the four skeletons. `--answers FILE`, for a skeleton, calls `fill` over the skeleton and `FILE`'s `[answers …]` document and emits the flow document and its `[on …]` row with no slot open, or `fill`'s one refusal naming every unanswered or wrongly-typed slot; it never writes into a deployment document (RULED: AA-3). `--answers` requires `--as PRINCIPAL` and refuses without it; the emitted `as=` is that principal, as `cx flow run` names its actor (RULED: AA-8). |
| `cx integration check\|runs\|drift\|map\|page\|field\|compile ARGS…` | The integration record of cx-platform/flow (§3.13): one routing row to the module's defs; exit 1 on defects, 2 on a malformed input. |
| `cx migration new\|status\|check\|scenarios\|measure-check\|manifests\|pin ARGS…` | The migration kit (§3.14): one routing row to the kit module's defs; exit 1 on defects, 2 on a malformed input. |
| `cx secrets put HANDLE --deployment FILE [--from-env VAR]` | Store a value under `HANDLE` in its sealed provider ([`secrets.md`](https://github.com/cx-home/cx-platform-secrets/blob/main/spec/03-approved/platform/secrets.md) §4, RULED: SEC-1). The value is read from stdin, or from `VAR`; a value given as an argument is usage (exit 2). Prints the `[put …]` receipt, never the value. |
| `cx secrets rotate HANDLE --deployment FILE [--overlap DURATION] [--from-env VAR]` | Set `HANDLE`'s next value and open its rotation window inside the provider; prints the window, never a value. |
| `cx secrets list PROVIDER --deployment FILE` | The handles a sealed provider holds, one per line — handles only. |
| `cx store-serve --config PATH [--allow-*]` | Run the CX store service daemon. |
| `cx store-health --url READY_URL` | Store readiness probe; exit 0 iff accepting. |
| `cx store-rotate-kek --url URL --encrypt-key-id OLD --new-key-id NEW` | Rotate a store key-encryption key. |
| `cx store-mint-principal --id NAME --seed-file PATH --caps CLASSES [--for grant\|identity] [--force]` | Mint an XSP-AUTH principal offline; write the seed 0600 and print its `[grant …]` (or `[identity …]`) stanza. |
| `cx store-operator [--allow-*]` | Run the cx store operator inside a Kubernetes cluster: each interval it reads the `CxStoreCluster` named by `CX_STORE_RELEASE`, its StatefulSet, Pods and each node's store status, and takes the next step (join, drain, restart, decommission, rereplicate, rotate-cert), one node out of service at a time. Unset `CX_STORE_RELEASE` exits 2 naming it (cx-private#2036 row O3). |

`cx store-token` (mint a store bearer token + config stanza) was **retired**
with the store-wire bearer/RBAC plane and is not in the registry in any profile.
Store credentials are XSP-AUTH principals — `[xsp [grants …]]` is the only
grant table and client identity rides the `xsp-did` / `xsp-seed-env`
open-opts (see [`cxstore-grpc.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/misc/cxstore-grpc.md) §4) — and the
`[auth …]` config section is a hard config error. Its **successor is
`cx store-mint-principal`** (§3.9), which mints an identity rather than a
credential: it never issues a bearer, never contacts a daemon, and grants
nothing by itself. The retired word itself is kept answerable — `cx
store-token` reports its own retirement and names this successor, rather
than reading as an unknown subcommand or a missing file.

---

## 3 — Subcommand details

This section adds normative detail for surfaces whose flag set or
exit semantics need more than the registry tables in §2.

### 3.1 `cx fmt`

- Formatted bytes go to stdout; rewriting a file is explicit
  redirection (`cx fmt f.cx > f.fmt.cx && mv f.fmt.cx f.cx`).
- Lossless canonical applies: comments, anchors and the data itself
  are preserved; whitespace, quoting and LAYOUT are normalised to the
  `canonical` profile of [`core/formatting.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/formatting.md)
  §2 — `indent=spaces=2  children=wrap=80  max-width=80`, so a form
  too wide to fit is broken across lines with its closers glued to the
  last child. `--profile=idiomatic` is the profile whose layout axes
  preserve the author's own layout (formatting.md §3).
- The migration sweeps (`--migrate-predicates`, `--collapse-lets`) are
  parser-based (never regex) and fail-closed per file; `-w` writes
  changed files in place and is required for multiple `FILE`s.
- `--code` is the **code mode** for a CX program (GAPS-1, cx-private#1813
  §26): the canonical profile above stays the default, and `--code` keeps
  the author's layout instead — every line break the author wrote is kept;
  each line is indented two spaces per bracket still open at its first
  token (a line opening with closers counts them closed), the canonical
  layout's indent + 2; closers are glued to what they close and trailing
  whitespace is removed; blank lines are kept where they stand, between
  top-level definitions and elsewhere, a run collapsed to one and none at
  the file's edges; and a line wider than 80 columns is broken before its
  rightmost opening bracket that starts within the width (else its
  rightmost token preceded by whitespace), the new line indented by the
  same rule, until each line fits or has no break site (a single
  unbreakable token is the exception, as in the canonical layout). Only
  whitespace between tokens changes — nothing inside a string, a raw span
  or a comment — and the result must read as the same program carrying the
  same comments, or the file is refused unchanged (exit `1`); a closer is
  left unglued where gluing would change the program, and a width break
  that would is not taken. `--code` is idempotent; `-w` writes in place
  (`test_fmt_code_keeps_the_layout_by_form_and_glues_closers`,
  `test_fmt_code_keeps_blank_lines_between_definitions_and_reindents`,
  `test_fmt_code_breaks_a_line_wider_than_80`,
  `test_fmt_code_preserves_comments_and_writes_in_place`,
  `test_fmt_code_refuses_what_is_not_a_program`).

### 3.2 `cx canonical`

- Strict canonical applies: no comments, single representation per
  value, sorted attribute order.
- No in-place mode; canonical-form rewrite is a destructive operation
  that drops comments, so explicit redirection is required.

### 3.3 `cx hash`

- Output format: lowercase hex, 64 chars, single line terminated by LF.
- Hash is computed over the strict-canonical bytes per §3.2 — the same
  bytes `cx canonical FILE` would emit.
- Identical to the `Doc.hash()` method in [`misc/api.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/misc/api.md).

### 3.4 `cx eq` / `cx diff`

- Both compare strict-canonical forms — semantic equality, not
  byte-for-byte source equality.
- `cx eq` is silent: exit 0 on equal inputs, exit 1 on differing
  inputs, exit 2 on error; use `cx diff` when you need to see WHAT
  changed.
- `cx diff` flags: `--format=unified|json|summary` (default
  `unified`), `--no-color`, `--color[=always|never|auto]` (default
  `auto`: color on a TTY only). Exit 0 on an empty diff, 1 on a
  non-empty diff, 2 on error.
- The unified rendering is human-oriented; the `json` rendering is the
  stable machine shape.

### 3.5 `cx lint`

- Flags: `--format=text|json|summary` (default `text`),
  `--fail-on=info|warn|error|none` (default `error`),
  `--disable=ID1,ID2`, `--only=ID`, `--config=PATH` / `--no-config`.
- When neither `--config` nor `--no-config` is given, the nearest
  `.cxlint.cx` (walking up from the input file's directory, or the
  cwd for stdin) is auto-discovered and merged into the active
  options.
- Exit 0 when no finding is at/above the `--fail-on` threshold, 1
  when any is, 2 on error. `--fail-on=none` always exits 0.

**`CX-L006` — a nested `[?let]` (GAPS-1; cx-private#1813 §19).**
`[?let]` takes every binding in one flat list, each seeing the ones before it
(`code.md` §8.5), so a `[?let]` whose body is directly another `[?let]` is a
`let*` written the verbose way. The lint reports such a nesting from **two**
levels — 1170-c's cascade, "a `[?let]` directive that has another `[?let]`
directive as a DIRECT child" — as `info`, once, at the outermost `[?let]` of
the chain, and names `cx fmt --collapse-lets`, which rewrites it to one flat
`[?let]`. A link is the shape that sweep collapses: binding clauses (one or
more) then a body that is the next link. A `[?let]` reached through anything
but the body — an `[?if]` branch, a binding's value, an `[?fn]` body — is a
scope of its own and is not nested (`130-l006-two-level-nested-let-is-flagged`,
`131-l006-flat-let-is-silent`, `132-l006-multi-binding-outer-let-still-nests`,
`133-l006-let-inside-a-binding-value-is-not-nested`).

**`CX-L009` — `[?match]` exhaustiveness (RULED: EN-1 P2/P3/P17).**
A `[?match]` carrying an `[of TypeName]` clause (`code.md` §8.2) is
checked against the type's declared member set. Two findings, both
naming names:

| condition | severity | message shape |
| --- | --- | --- |
| a declared member no arm covers | `warn` | `[?match] over [of status] misses :pending` |
| an arm literal outside the declared set | `warn` | `arm :not-fuond is not a member of status — unreachable` |
| the type cannot be resolved here | `info` | `… is unresolvable here — exhaustiveness not checked` |

`[else …]`, an unguarded `_`, and an unguarded bind-only `$x` are
catch-alls and satisfy coverage. `[where …]`-guarded arms and
`[when …]` arms never contribute — a predicate can fail, so coverage
is structural.

Under **`--strict`** the same finding becomes a **load-time refusal**
rather than a report; the `info`-level unresolvable degrade stays
advisory even then, since an unreachable schema is a fact about the
environment rather than a defect in the program.

Schema resolution for the check happens in the CLI lane, which hands
the resolved bytes to the Ring-0 checker; an inline
`[?cx schema-inline …]` needs no resolution at all. A path that does
not resolve produces the `info` degrade, never silence — so linting a
checkout without its schemas still runs and says what it could not
check.

**`CX-L010` — `[$exists …]` over a single node (RULED: 1262-a, #1262).**
`exists(seq)` is `count(seq) > 0` (`code.md` §6.5): over a SINGLE element it
answers that element's child count, so an attribute-only element that
`[$first …]` just returned reads **false** — the silent-wrong-answer class.
The lint flags `[$exists X]` where `X` is a single node **by construction** —
a one-item call (`[$first …]`, `[$last …]`, `[$nth …]`, `[$find …]`,
`[$head …]`, `[$cx:parse …]`, `[$store:get-doc …]`) or an element literal —
as `warn`, and suggests `[$present …]` for presence. A bare `$binding` or a
path is not flagged: either may hold a sequence, and `[$exists $_@name]` is
the documented attribute-existence test.

**`CX-L012` — a `[?def]` that shadows a builtin (GAPS-1; cx-private#1812).**
A `[?def NAME]` whose `NAME` is a builtin rebinds `$NAME` for the whole
program or module, so every `[$NAME …]` there — the def's own body included —
calls the def (`code.md` §6.3). The lint reports it as `warn`, says so when the
body itself calls `NAME`, and suggests `[$builtin:NAME …]`, the spelling that
always reaches the builtin (`cx-186-gap-183-lint-flags-a-def-shadowing-a-builtin`).
The builtin names are the evaluator's §6.5.x set, registered with the Ring-0
lint core at init; a build without the evaluator reports nothing here.

**`CX-L013` — a `[?def]` body reads a variable nothing binds (GAPS-2; cx-private#1821 §13).**
A def body sees its parameters, the binders around each read and its module's
consts and defs, nothing else (`code.md` §12.2.2), so a `$name` none of them
binds is refused when the def is called (CXER0001 "unbound variable"). The lint
reports it as `warn`, once per def and name, at the read, naming the def. The
scope is over-approximated so that a legal program is never flagged: a binding
form's binders cover its whole subtree; a directive the check does not model
binds every name written inside it; the reserved `$_`-family, qualified names,
the implicitly bound names (`$doc`, `$input`, `$err`, `$key`, `$count`,
`$group`, and the platform's `$request`, `$test-target`, `$store`) and every
name the evaluator resolves as a function value (a bare `$floor`) count as
bound. The function-value rule is the evaluator's, registered with the Ring-0
lint core at init; a build without the evaluator reports nothing here
(`cx-189-gap-289-lint-names-an-unbound-variable-in-a-def-body`).

**`CX-L014` — an operator head given an operand count it refuses (GAPS-2; cx-private#1821 §14).**
A reserved operator head (`code.md` §6.5) written as an element in program
position — no attributes, no `_` hole, no spread among its operands — with an
operand count its row refuses (`[= $a 0 0]`, `[not P Q]`, `[+]`) is reported as
`warn`, with the refusal the run would raise (`[=] wrong arity — expected
exactly two operand(s)`). The counts are the evaluator's own table
(`cx.operator_arity`, which `eval_operator_element` refuses by), so lint and
the run cannot disagree; `[<= a b c]` is a chain and is not flagged. The
program body and every `[?def]` body are read; quoted templates (except their
holes), patterns and data documents are not
(`cx-190-gap-290-lint-flags-an-operator-given-too-many-operands`).

**`CX-L015` — a `[?lib]` import nothing in the file uses (GAPS-2; cx-private#1821 §15, and GAPS-1; cx-private#1813 §25 — the two letters' one rule).**
Imports stay explicit and the tools carry the burden (the owner's ruling on
cx-home/cx-examples#19). An import's bound name (its `as=` / `:as` alias, else
the resolver's last segment, `code.md` §12.1.1) is the only way to reach the
module, so an import whose prefix the file never spells as `prefix:member` — no
`[$prefix:verb …]` call, no bare `$prefix:verb` value or `$prefix:CONST`, no
bare head `[prefix:verb …]` — is reported as `info`, at the directive, naming
the resolver and suggesting `cx imports --fix` (§3.12). The scan reads the
program's tokens, the one scan `cx imports` reads, so the finding and the
rewrite never disagree: a name inside a comment or a string is not a use, a
`[?def]` body's is; a prefix that is not a plain name is not checked. Info,
because an import with no use is legal and loading a module can be a file's
purpose (`cx-191-gap-291-lint-names-an-unused-import`,
`134-l013-unused-import-is-flagged`,
`135-l013-import-called-in-a-def-body-is-used`,
`136-l013-default-prefix-used-as-a-value-is-used`,
`137-l013-a-name-in-a-string-or-comment-is-not-a-use`).

**`CX-L016` — an unknown kind name after `::` (GAPS-2; cx-private#1821 §1).**
A value-kind test in a pattern (`$x::T`, `_::T`, `@a::T`) and a `::T` parameter
annotation on a `[?def]` or `[?fn]` are read by the one type reader
(`parse_type_expr`), whose lowercase names are the `[157]` kind names (`code.md`
§12.7.1 — the vocabulary `[cast … :kind]` shares). A lowercase word that is not
one of them (`::integer`, `::numeric`, `::nubmer`) is not a kind, and a test
the reader refuses admits every value; the lint reports it as `warn`, naming
the word and the known kinds. A capitalized name is an element-name type and is
not checked here (`cx-192-gap-277-lint-flags-an-unknown-kind-after-double-colon`).

**`CX-L017` — a parameter-list entry without its `$` (GAPS-2; cx-private#1821 §7).**
Every parameter carries the `$` sigil (`code.md` §12.2.4). In `($x
alphabet='ab')` the entry `alphabet='ab'` is not a parameter: the reader takes
a whitespace-separated value after `$x` as `$x`'s positional default, so no
`$alphabet` is declared, a call's `alphabet=` is ignored and the body's
`$alphabet` is unbound. A positional default whose source reads `name=…` is that
shape (a default value never is); the lint reports it as `warn` on `[?def]` and
`[?fn]` parameter lists, naming the entry and the `$name=default` spelling
(`cx-193-gap-283-lint-flags-a-parameter-entry-without-its-sigil`).

**`CX-L018` — a bare attribute value that names a declared constant (cx-core-code#42; cx-core-data#39).**
A sigil-free attribute value is text (ATTRU-1): with `[?const BOX-W 168]` in
scope, `[rect width=BOX-W]` writes the string `BOX-W`, never 168 — the value is
`width=$BOX-W`. When the text of a bare attribute value equals the name of a
`[?const]` or a `[?def]` the program declares, the lint reports it as `warn`,
naming the attribute and both spellings (`a=$BOX-W` for the value, `a='BOX-W'`
to keep the string). A quoted value, a bare value naming nothing declared and
an attribute inside `[?quote]` are clean
(`138-l018-bare-attr-naming-a-const-is-flagged`,
`139-l018-bare-attr-naming-a-def-in-a-def-body-is-flagged`,
`140-l018-quoted-or-undeclared-attr-is-clean` in cx-core-data's `conformance/lint.cxd`).

**`CX-L019` — a parameter called as a head that a `[?def]` or a builtin also names (RULED: STREAM-1; cx-private#1843 §2).**
A binding that holds a non-callable value never captures a call (code.md §6.1,
#1135): in `[?def f ($m) [* $m 10]] [?def g ($f) ($f, [$f 2])]` the same `$f`
reads as the parameter's value and `[$f 2]` calls the def. When a `[?def]`'s
parameter — or a parameter of a `[?fn]` inside its body — is written as a call
head and a `[?def]` of the file or a builtin has that name, the lint reports it
as `warn`, naming the parameter and what the call reaches; the suggestion is a
rename. A parameter called as a head that names nothing else is clean
(`142-l019-param-call-head-naming-a-def-is-flagged`,
`143-l019-fn-param-call-head-naming-a-def-is-flagged`, `cx-200-gap-302-lint-names-a-parameter-call-head-a-builtin-names` in cx-core-code's `conformance/stdlib/cx.cxd`,
`144-l019-param-call-head-naming-nothing-is-clean` in cx-core-data's
`conformance/lint.cxd`).

**`CX-L020` — a pure `[?def]` whose body calls an impure builtin or def (cx-core-code#195).** A `[?def]` is pure unless it says `impure` (or declares `[effects]`), and the run refuses a pure def whose body reaches an impure builtin or an impure sibling def when the def is registered (`CXER0233 E_PURITY_VIOLATION`, code.md §6.5.x). The lint asks the same static check before the program runs and reports it as `error`, naming the def, whether it is pure by default or by its spelling, and the impure call; the suggestion is `[?def NAME impure (…) …]`. The check is the evaluator's, registered at start-up as `CX-L012`'s builtin names are, so a Ring-0 build without the evaluator reports nothing (`cx-core195-lint-names-a-pure-def-calling-an-impure-builtin` in cx-core-code's `conformance/stdlib/cx.cxd`).

### 3.6 `cx validate`

- `--schema=SCHEMA.cxs` is required.
- Flags: `--fail-on=info|warn|error|none` (default `error`),
  `--mode=open|strict|closed` (overrides the schema-mode directive),
  `--apply-defaults` (insert schema-default attribute values).
- Exit 0 when no diagnostic is at/above `--fail-on`, 1 when any is,
  2 on I/O / schema-load failure. Schema semantics and codes are
  normative in [`core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md).

### 3.7 The run surface (bare `cx`)

The **default action**: `cx [FLAGS] FILE.cx [ARGS...]` (or `cx [FLAGS]
- [ARGS...]`, `cx [FLAGS] -e 'PROGRAM' [ARGS...]`, or a pipe into bare
`cx`) selects the **program reading** of
[`core/code.md`](../core/code.md) §1.3 — parse and evaluate. A
pure-data resource evaluates to itself, and the §1.3 data-reading
fallback (with its program-intent guards) applies. `cx eval` is the
documented alias of this action.

- **The positional rule** (RULED: PYE-2, #926): cx's own flags bind
  **before** the program resource; flag parsing stops at the resource
  token (the first bare positional, `-e 'PROGRAM'`, or `-`), and
  **everything after it is the program's argument vector** — delivered
  verbatim, uninterpreted, through `$env:argv`
  ([`stdlib/env.md`](../stdlib/env.md) §3.2) as
  `[resource, ...program-args]` (the `sys.argv` shape). There is no
  `--` separator and no passthrough flag. This is the interpreter
  convention (`python -O script.py --verbose`, node, ruby, perl), and
  it is the only grammar under which `cx tool.cx a b` and the shebang
  spelling `./tool.cx a b` behave identically — the kernel hands cx
  exactly `tool.cx a b` either way. The **convert** surface has no
  program to receive trailing arguments, so arguments after the input
  `FILE` there are a usage error (exit 2) — never silently swallowed
  (the #415 rule).
- **argv[0] names the resource being run**: the `FILE` path as given
  for file programs (shebang included); the conventional placeholder
  `-e` for an inline program; `stdin` for a stdin-fed program (both
  explicit `-` and the pipe fall-through). **Invariant: a program's
  view of its arguments is independent of how it was launched** — the
  same program sees the same `[resource, ...args]` shape under
  `cx FILE`, shebang, `-e`, and stdin.
- **Reading program args takes no capability grant** (RULED: PYE-3,
  #926): `$env:argv` and `$env:parse-args` over the program args are
  ungated — the caller already exercised the authority by typing them
  at the invocation site, exactly as the `FILE` path itself is
  supplied without a grant. Environment reads (`$env:var` and
  friends) remain behind `--allow-env`: those are ambient process
  state, the distinction the capability model exists to draw.
- **Separate data input — `--data=FILE|-`.** The caller MAY supply a
  data document alongside the program. The input is loaded via the
  **data reading** (respecting `--include-root` when given) and bound
  as `$doc` (and `$input`) before evaluation. Per `core/code.md` §1.3,
  the caller-supplied input **wins**: the program's own data roots
  never rebind `$doc`. Without `--data`, the implicit-`$doc` selection
  of §1.3 applies (first data root, else `$doc` unbound). `--data=-`
  reads the input document from stdin; combining that with a
  program also arriving on stdin is a usage error (exit 2). A missing
  or unreadable `--data` file is a loud error (exit 1) — never a
  silent no-op.
- `--data` belongs to the run surface only: combining it with the
  convert surface (an explicit `--from=…`, an auto-detected non-CX
  input, a structural projection such as `--ast` / `--toml` / `--md` /
  `--psv` / `--cxcol`, `--compact`, or `--lossless`) is a usage error
  (exit 2).
- **Result rendering:** the program's final value is rendered to
  stdout in canonical CX by default; `--xml` / `--json` / `--yaml` /
  `--csv` / `--tsv` render the RESULT in that format (they do not
  reroute to the convert surface).
- **Unknown flags before the resource are hard errors.** Any
  pre-resource flag the run surface does not recognise — including a
  misspelled `--allow-*` grant — exits 2 with a diagnostic naming the
  flag and pointing at `cx --help`. A flag that requires a value
  (`--data`, `--from`, `--to`, `--include-root`) given without one is
  the same usage error. The pre-#415 behaviour (silently ignoring
  unknown flags, exit 0) was a defect; nothing on the surface may
  swallow argv. After the resource, nothing is a cx flag: every
  token — flag-shaped or not — is a program argument (the positional
  rule above), so the pre-PYE-2 `unexpected extra argument` refusal is
  gone. **A post-`FILE` token spelled like a cx flag WARNS** (RULED:
  OL-10, #1424): when an argument after the `FILE` resource matches a
  flag name the surface accepts before it (`--allow-*`, `--data`, `--from`,
  `--to`, `--include-root`, `--strict`, `--manual-clock`, `--plans`, a
  projection), the implementation writes ONE line to **stderr** naming
  the argument and the binding order — `cx: '--allow-read' after FILE
  is program argv, not a cx flag — flags bind before FILE (cx [flags]
  FILE [args])`. It is a diagnostic and nothing else: the argument
  still reaches `$env:argv` verbatim, no capability is granted, stdout
  is untouched and the exit status does not move. It is **silent** when
  the program's own `[argspec]`
  ([`stdlib/env.md`](../stdlib/env.md) §3.2) declares that argument
  by name — a program that takes `--strict` on purpose is using its
  argv as designed. The warning is per argument: a declared one stays
  silent while an undeclared one in the same invocation speaks. OL-10
  rules the `FILE` spelling, which is the one the reader types and the
  one the primer's anti-pattern shows; the sourceless launch modes
  (`-`, `-e 'PROGRAM'`) carry the same positional rule and no warning.
- **Capabilities** (deny-by-default,
  [`core/security.md`](../core/security.md)): `--allow-read[=PATH]`,
  `--allow-write[=PATH]`, `--allow-net[=HOST[:PORT]]`, `--allow-env`,
  `--allow-clock`, `--allow-random`, `--allow-subprocess`,
  `--allow-eval`, `--allow-secret-reveal`, `--allow-keychain`,
  `--allow-ffi` ([`stdlib/ffi.md`](../stdlib/ffi.md) §4), and
  `--allow-all` (the explicit opt-out). Three grants take a scope argument: `--allow-net`
  a host[:port] glob, and `--allow-read=PATH` / `--allow-write=PATH` a
  path ROOT (RULED: 1061-a) — repeatable, several roots union, a bare
  grant stays unscoped, and the admission rule is `core/security.md`
  §2's. A suffix on any other capability is a usage error (exit 2):
  ignoring it would grant blanket authority behind a spelling that
  reads as a narrowing. A bare `--allow-net` additionally denies
  private ranges (override with a literal-IP scope or `--allow-all`).
  With no `--allow-*` the capability set is empty (pure-only); a denied
  effect raises `cx-err:CXER0271`, naming the grant to add.
- **`--probe`** (RULED: CXF-6, #1522) is the one grant PRESET: it
  expands to `--allow-read=. --allow-clock` — read the working tree and
  the clock, nothing else — is shown expanded in `cx --help` and in the
  primer, and refuses a write or a network reach with the ordinary
  `cx-err:CXER0271`; it is spelled on the command line like any grant,
  so nothing is granted implicitly.
- **`--plans`** (cx-private#1957, the owner's decision of 2026-10-23)
  writes each **plan record** of the run to STDERR as its comprehension
  finishes: one line of CX text, the `[plan …]` record `cx:plan-report`
  answers ([`stdlib/cx.md`](../stdlib/cx.md) §cx:plan-report). Every
  record of the run is written, with no retention bound. STDOUT, the
  result and the exit status are unchanged, and a run with no
  comprehension over a columnar source writes nothing. It is how the
  CLI shows which pass ran a comprehension and what kernel ran each
  clause (`core/runtime_representation.md` §7).
- **Exit status of the run surface** (RULED: 1099-a, #1099; R5.13): exit 0
  when the program's result is printed and carries no **computed** `[err]`;
  exit 1 when a refusal produced at run time rests anywhere in the result —
  as the result itself, as a collection member, or inside an element at any
  depth — with one STDERR line naming the first one's code and path
  (`the result carries an error value — <code> at <path>`); STDOUT is the
  rendered result either way. A **written** `[err …]` (parsed from source, or
  built by the program's own `[err …]` literal) is data and never moves the
  status. Exit 2 is a usage error. The exit status is not a refusal: refusal
  at a boundary is the effect's own `CXER0275`, independent of how the
  process exits.
- `--include-root=DIR` resolves `[?cx include=…]` in the program (and
  in the `--data` input) before evaluation.
- Runtime errors map to exit 1; the wire code (`CXERnnnn`) is reported
  on stderr.

#### 3.7.1 A top-level `err` result exits 1

A program whose **result** is an `err` has **failed**, and the run
surface exits **1**. The rendered `err` still goes to **stdout** — it is
the program's answer, and this rule changes no output bytes, only the
status.

Without this, a program that refused was indistinguishable from one that
succeeded: CX has no `exit` and no `raise` directive, so declining is
expressed by *returning* an `err`, and returning it exited 0. A `make`
target, a CI step, or a supervisor watching a long-running program read
that as success.

**The discriminator is POSITION, not value** — the same rule as
[`core/code.md`](../core/code.md) §6.4.1, and it is what keeps
`err`-shaped *documents* expressible:

- A **source-literal** `[err …]` written as the program's **own
  top-level form** is DATA. It renders and exits **0**, exactly as a
  literal `[err …]` stays data in element child position.
- **Every other route** to an `err` result is a failure and exits 1 — a
  call, a directive, a binding read, a computed-name construction
  (`[?element 'err' …]`), or an `err` that propagated from any depth.

For a **multi-form** program, ANY top-level form that fails this way
fails the program: a document that refuses halfway has refused. Forms
are classified against their own source spelling, so a literal `err`
form and a computed one may sit in the same document with only the
computed one failing.

An `err` nested inside a surviving structure (`[wrapper [err …]]`) is
not a top-level result and does not affect the status.

This is the run surface only. `cx eq`, `cx diff`, `cx lint` and
`cx validate` keep their own exit contracts (§3.4-§3.6), and an
engine-**raised** error already exits 1 on stderr (above), unchanged.

### 3.8 `cx select`

```
cx select 'PATH' [FILE]
```

CXPath query over one document — a pure read; the subcommand is
capability-neutral (it accepts no `--allow-*` flags and needs none).

- `PATH` is a single CXPath value expression per
  [`core/code.md §5.5`](../core/code.md): `$doc`-anchored
  (`$doc/user@name`), document-rooted (`/users/user`), or descendant
  (`//user[= $_@role 'admin']`). The input document is bound as `$doc`
  (and `$input`); no other binding is in scope. An argument that is
  not a path expression is a usage error (exit 2).
- The document is read from `FILE`, or from stdin when `FILE` is `-`
  or absent, via the **data reading**.
- **Output:** matches print to stdout one per line, in document order,
  in canonical CX. Attribute-axis matches materialize as
  `[name value]` fields; a single-focus plain child-chain attribute
  read prints the attribute's typed scalar value (the `core/code.md`
  §6.2 terminal-attribute unwrap — in canonical CX, so strings print
  quoted). An empty match set prints nothing.
- **Exit codes:** 0 when at least one node matched; 1 when the match
  set is empty; 2 on error (usage, unreadable input, document or path
  parse error).

### 3.9 `cx store-mint-principal`

```
cx store-mint-principal --id NAME --seed-file PATH --caps CLASSES
                        [--for grant|identity] [--force]
```

The clean-state bootstrap for a deny-by-default store or fabric daemon
(platform profile only): it mints one XSP-AUTH **principal** offline. It
is not a credential issuer — the retired `cx store-token` minted a bearer
that was itself authority, whereas this verb mints an *identity* that
authorizes nothing until an operator grants it in config.

- **Offline by construction.** No network access, no store access, no
  daemon contact, no registration of any kind. The Ed25519 seed is
  generated locally and the `did:key` is derived from it locally.
- `--id NAME` names the principal and **derives** the client's seed
  environment variable, `CX_XSP_SEED_<NAME>` (uppercased, `-` → `_`).
  There is no second flag for the env var name. `NAME` must be the
  **canonical** spelling of that variable: `[a-z0-9-]+`. Because the
  derivation upper-cases and folds `-` to `_`, it is many-to-one over a
  wider alphabet — `fleet-ops`, `fleet_ops`, `Fleet-Ops` and `FLEET_OPS`
  all derive `CX_XSP_SEED_FLEET_OPS`, so principals minted under two of
  those spellings would silently share one seed variable and only the
  last exported would work. Restricting the accepted ids to the
  canonical spelling makes the derivation **injective**, so no two
  accepted ids can collide; a non-canonical `NAME` is a usage error
  (exit 2) naming both the canonical id and the shared variable. The
  verb keeps no record of past mints and needs none: the guarantee is a
  property of the derivation, not of a registry.
- `--seed-file PATH` receives the 32-byte seed as lowercase hex plus a
  terminating LF. The file is written through a sibling temporary that is
  chmod-ed `0600` while still empty and then renamed into place, so the
  seed is never on disk at the ambient umask and a replaced seed is only
  destroyed once its successor is fully written. The seed is never
  written to stdout or stderr.
- `--caps CLASSES` is the space-separated capability list stamped into
  the printed grant row, validated against the same v1 grammar the
  daemon config enforces — the capability classes of
  [`xap/xsp_store_profile.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/xap/xsp_store_profile.md) §6.1, the
  one list. It is
  **required** for a grant row and has **no default**: the authority a
  grant carries is an explicit operator choice at mint time, so a
  missing `--caps` is a usage error (exit 2) naming the grammar. It is
  **refused** with `--for identity`, whose row carries no `caps`
  attribute.
- `--for grant|identity` selects which daemon row `[config-stanza]`
  carries; `grant` is the default. `--for identity` emits the daemon's
  own responder row, `[xsp [identity did= seed-env=]]`, instead of a
  grant row — the clean-state bootstrap needs both, and the identity row
  is built from the same attribute list the daemon's config parser
  validates it against, so the two cannot drift.
- `--force` is required to replace an existing `--seed-file`; without it
  an existing path is refused (exit 1), because overwriting a live seed
  orphans any grant already naming its DID.
- **Output** is deterministic. stdout carries exactly one canonical
  `[xsp-principal id= for= did= seed-file= seed-env= …]` element whose
  children are the two copy-paste sources: `[config-stanza [xsp …]]` for
  the daemon config — `[grants [grant did=… caps=…]]` under `--for
  grant`, `[identity did=… seed-env=…]` under `--for identity` — and
  `[client-opts [map xsp-did=… xsp-seed-env=…]]` for the client's
  open-opts. `for=` names the row a consumer is holding without
  inspecting the children. Operator guidance goes to stderr.
- **Exit codes:** 0 on a successful mint; 1 when the seed file cannot be
  created, restricted, or written, or when it exists without `--force`;
  2 on usage error (missing/unknown flag, malformed or non-canonical
  `--id`, missing or unknown capability, `--caps` with `--for identity`,
  unknown `--for` row).

Config remains the sole authority: see
[`cxstore-grpc.md §4`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/misc/cxstore-grpc.md) for the `[xsp [grants …]]` table
and the `xsp-did` / `xsp-seed-env` client identity this verb feeds.

### 3.10 `cx flow`

```
cx flow run      FLOW.cx --env ENV.cx [--docs DIR] [--journal URL | --ephemeral]
                         [--<arg>=VALUE]... [--actor=ID] [--authority=ID] [--stream=NAME]
cx flow validate FLOW.cx --env ENV.cx [--docs DIR]
cx flow simulate FLOW.cx RESULTS.cx [--env ENV.cx] [--docs DIR] [--<arg>=VALUE]...
cx flow status   --journal URL RUN-ID [--stream=NAME]
cx flow serve    RUNNER.cx [--for DURATION]
```

The **local profile** of `cx-platform/flow` — a journal, never a service
(see [`platform/flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md), *The local profile*). There
is no engine to start: a run is a journaled record and the runner is a
pure function this process evaluates. The subcommand adds **no
semantics** — `run` is the module's `start` (which validates, then
advances until the run parks or terminates), and `validate` / `simulate`
/ `status` are those verbs.

- **`--env ENV.cx` is where the acts live.** A flow document is DATA: it
  names its acts by qualified name and carries no `[?lib]` of its own, so
  the command line must be told which program's **module tree** they
  resolve through. `ENV.cx` is an ordinary CX program; its
  `[?lib … as=alias]` imports and its own `[effects]`-bearing `[?def]`s
  ARE that tree. An imported member is named `alias/def`, a def of
  `ENV.cx`'s own is named `def`. Relative `[?lib './x.cx']` paths resolve
  against the working directory, exactly as under `cx ENV.cx`. `run` and
  `validate` require `--env`; without a resolver an act resolves to
  nothing and the answer is the module's `CXER4953`.
- **`--docs DIR`** (`run`, `validate`, `simulate`) is the document source
  a `flow=` step's reference resolves from, mirroring `serve`'s
  `[docs url=…]` (RULED: WF-22): every `.cx` file directly in `DIR` that
  parses to a `[flow …]` joins the resolver under its own content
  address, and without it a `flow=` reference refuses `CXER4967`.
- **`--<arg>=VALUE`** contributes one field of the run's `[args …]`
  record, spelled per the flow's own `[args …]` declaration (a declared
  `::string` is quoted, every other declared type is read as itself). A
  value that does not check against the declaration refuses `CXER4965`;
  the CLI never coerces a wrong value into a right-looking one.
- **The journal** defaults to `file://.cx/flow/` in the working directory
  (gitignored, like a build directory); `--ephemeral` is `mem://`.
  `validate` and `simulate` touch no journal at all.
- **`--actor` / `--authority`** default to `principal:<the OS user>` and
  `cli`: a checkout's own flows run under the runner.
- **The run id is derived, never random.** It is the content address over
  the document, `--actor` and the `[args …]` record, so re-running the
  same command **resumes** an interrupted run at the step it stopped and
  answers `[deduped …]` for a terminal one, while a different argument
  set is a different run.
- **Capabilities** are the program's own, `--allow-*` as for any
  `cx FILE` (deny-by-default per
  [`core/security.md`](../core/security.md)): a `file://` journal needs
  `--allow-read --allow-write`, while `--ephemeral`, `validate` and
  `simulate` need no grant.
- **Output:** the record (or `[valid …]` / `[simulation …]`) in canonical
  CX on stdout; a refusal is the `[err …]` value on **stderr**.
- **Exit codes:** 0 a terminal `:done` run — or valid / simulated /
  found; 1 a run that parked or ended in a failure state (the record is
  still printed), an unknown run id, and every refusal; 2 usage.

#### `cx flow serve` — the standalone runner

`cx flow serve RUNNER.cx` is the long-running form of the SAME law (see
[`platform/flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md), *The standalone runner*): one
process holding ONE journal and running the same `advance` the local
profile evaluates, so that nothing which needs liveness needs a XAP
deployment. It takes no `--env`, no `--journal` and no `--<arg>`: every
one of those is a row of the `[runner …]` document, which is the
reviewable, versionable, addressable statement of what this runner is.

```cx
[runner name="ci"
  [journal url="file:///var/lib/cx/flow"]     # ONE journal
  [docs url="file://./flows"]                 # where a start= address is FETCHED and VERIFIED
  [env 'ci-acts.cx']                          # the module tree the acts resolve through
  [ingress bind="127.0.0.1:8730"]             # never a bare port
  [on kind=webhook  path="/gh/push"          start="sha2-256:9e…" as=principal:did:key:z6Mk…]
  [on kind=schedule every=1d at="02:00"      start="sha2-256:b4…" as=principal:did:key:z6Mk…]
  [on kind=file     glob=".cx/inbox/*.json"  start="sha2-256:c1…" as=principal:did:key:z6Mk…]
  [courier every=30s]]
```

- **Every row is required**, and a malformed `[runner …]` document
  refuses `CXER4965` as the `[err …]` value on stderr with exit 1: an
  unknown row, a missing `[journal]` / `[docs]` / `[env]` / `[ingress]` /
  `[courier]`, a bare-port `bind=`, an `[on …]` row with no `kind=` /
  `start=` / `as=`, a `kind=` outside the closed set, a kind whose
  required attribute is missing, and a `start=` whose fetched bytes do
  not hash to it.
- **`[store url=…]` refuses `CXER4965` naming its landing.** The row is
  admitted vocabulary ([`platform/flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.23,
  RULED: #728 CK-3), required when `[env …]` loads a feature package so a
  feature's projected command defs can be called with a store. That
  projection exists only on the XAP host face; on the program face a
  `pkg:` module resolves to the package's contract module, so no runner
  can carry a feature package and no store handle has a consumer. The row
  lands with the projection it feeds. A runner whose `[env …]` is
  hand-authored defs needs none.
- **Four of the five binding kinds are served** — `schedule`, `intent`,
  `webhook`, `file`. A `fold` binding refuses `CXER4965` **naming its
  landing**: it needs `live`'s `observe` over a quoted planar
  comprehension and a bind map of open source handles, which the
  `[runner …]` document does not carry.
- **The nonce is the content address of the EVENT**, which is why a
  redelivered webhook, a reappearing file and a replayed intent each
  start ONE run and perform one effect per step, with no dedup machinery
  beyond the run record itself.
- **The ingress takes two inputs and no third**, told apart by path: the
  reserved path `/.cx/flow/act` carries a correlated act
  (`[act run= step= …]`, the shape `advance` takes) — an `[on …]` row
  claiming it refuses `CXER4965`; a declared `[on kind=webhook path=…]`
  takes that binding's delivery; anything else is `404`. A delivery's
  BYTES ARE the `[args …]` record — there is no mapping language in a
  binding row — so a body that is not one refuses `CXER4965`.
- **`--for DURATION`** stops the runner after DURATION and answers
  `[runner-stopped ticks=N elapsed-ms=M [runner …]]` on stdout. Without it
  a runner runs until it is stopped, which is what a runner is for; the
  same `[runner …]` boot report — including `rearm`'s
  `[restore-report …]` counts — reaches the log sink at boot either way.
  **`ticks=` is the BUDGET and `elapsed-ms=` is the measurement** (RULED:
  WF-28a): DURATION over `[courier every=D]` is a turn count, and because
  the courier is `:fixed-delay` (`platform/flow.md` §4.23, `sched.md` §2.2)
  those turns take `work + D` each — so a claim about the runner's PERIOD
  is written against `elapsed-ms=`, never against `ticks=`.
- **Capabilities:** the runner holds the `flow` capability to append
  transitions and **nothing else**. It needs `--allow-read
  --allow-write` for a `file://` journal, `--allow-net` for its ingress
  and `--allow-clock` for its cadences. An act needing a grant this
  process was not given is denied at its own effect point (`CXER0271`)
  and recorded in the run — that denial is the acting PROCESS's capability
  gate, which is what admission is in W1. The RUN's recorded basis is the
  **attribution** on every transition the runner appends, never the
  runner's own and never a binding row's, at the courier and at the boot
  `rearm` alike (RULED: 1265-WF-40) — **and** every step whose act declares
  `[requires …]` is ADMITTED at the PEP against that basis before it is
  performed, bus-side, refusing `CXER4700` onto the step when the basis does
  not convey the capability (RULED: 1265-WF-40b, `platform/flow.md` §4.5). The
  serve face reaches that one seam through `advance`, exactly as `cx flow run`
  does, so the two are byte-identical here too.

**One law, N runners.** The same flow and the same acts under `cx flow
run` and under `cx flow serve` produce **byte-identical transitions**;
both faces derive the run's nonce as the content address over the event,
so a `file` delivery whose bytes are the `[args …]` record lands on the
run id `cx flow run` derives for that record.

### 3.11 `cx corpus`

```
cx corpus [--gates=FILE] [--suite=NAME] [--manual-clock[=BOOL]] [--quiet] [--times] FILE...
```

Grades one or more **module corpus files** — conformance suites whose
`[case …]` elements carry an `[in-code …]` program — and prints the
verdict per case. This is the surface a repository that ships a corpus
but no toolchain grades it with: `cx` on `PATH` plus its own `.cxd`.

A case is evaluated and judged on `[out-text …]`, `[out-multiset …]` or
`[out-err …]`, under its own `grant=` (the capability set the host
injects, per [`core/security.md`](../core/security.md) §3), `argv=`,
`tol=` and its `strict-mode` tag. `packs=` is read against the running
binary's own composition: a case declaring a local-effect pack this
profile excludes is **skipped by name**, never graded — grading it would
answer `E_NO_CALLABLE`, which is the pack working rather than the case
failing. One word in `packs=` is not a local-effect pack: `platform` names
the natives only the platform build composes, and the embed and cli
profiles, which lack them, skip a case declaring it by that name (RULED: PNAT-1;
`profile-gate-platform-tag-001`, `profile-gate-platform-tag-002`). A case's gate resolves per-case `gate=` > the `gate=` on the file's
own `[test-suite …]` element (`enforced` or `advisory`, an `advisory` suite
carrying a `reason=`; any other value, or `advisory` with no `reason=`,
refuses the file with exit `2`) > the policy's per-suite default > enforced,
so a suite's status travels with its file (D49a); `--gates=FILE` names the
policy document and, with no flag, one is looked for beside the corpus
file and up to three directories above it. **An absent policy is the empty policy**, so
every case is enforced — deny-by-default, as everywhere else.

A program case may declare the files it reads, each as
`[file name='N' [#TEXT#]]` (any number; the corpus grammar is
cx-core-data's `conformance/fixtures.cxs`): before the program runs, the
lane writes each into a fresh scratch directory under its relative name
`N` and runs the program from that directory, so a relative read finds
it; the directory is removed after the case. A name that is absent,
absolute, climbs out of the directory with a `..` segment or is declared
twice, and a `[file …]` on a document case, refuses the file with exit `2`
by name (RULED: GAPS-1; `io-file-fixture-001`, `io-file-fixture-002`).

A case's relative file-path `[?lib './x.cx']` resolves against the
**corpus file's directory**, which is the module root of every case in
that file — not the directory `cx corpus` was started in — so a corpus
shipped beside the module it grades is graded the same from anywhere. A
relative path that names no file under the corpus file's directory and does
name one under the directory `cx corpus` was started in reads that one, so a
suite that roots its modules at its repository and is run from it grades as
it always has; named in neither, the corpus-rooted path is the one refused.
An absolute path and a registered name are unchanged (GAPS-1,
cx-private#1813 §12, the fallback GAPS-2's union; `corpus-verb-module-root-001-sibling-module`,
`corpus-verb-module-root-002-absent-sibling-refuses`, cx-platform-connector's
`sync-133-open-reads-the-handles-a-host-context-wraps`).

`--manual-clock` selects the deterministic clock the conformance harness
runs ([`stdlib/sched.md`](../stdlib/sched.md) §3.3) and is the
**default**; `--manual-clock=false` runs the wall clock, under which
every clock-advance case answers `CXER4970`. `--quiet` prints only
failures and the summary.

`--ceiling=SPEC` bounds what any case may be granted (cx-private#734): SPEC
is a host grant spec — the `grant=` spelling, `read=/w write=/w`,
`net=host:443`, `all`, and the empty value for the empty set — refused with
exit `2` when the one parser that admits a grant refuses it. Every case's
`grant=` is **narrowed** to the ceiling before it runs: a capability the
ceiling lacks is dropped, a scoped `read` / `write` keeps the roots inside both
(the deeper of two nested roots), a `net` the hosts both name; so an effect
past the bound is the effect point's own `CXER0271` and the case FAILs — it is
never widened and never skipped. An invocation case (`[cli-argv]` /
`[exit-code]`) runs a `cx` process whose argv names its own grants, which no
ceiling bounds, so under any ceiling but `all` it FAILs as refused by name.
The flag is the program lane's — the binary with an evaluator — so the shared
usage line above, which the data binary prints too, does not carry it. It is
what makes a corpus a sound hermetic step: the CI/CD executor
(cx-platform-flow's `flow.md` §4.26) runs `cx corpus --ceiling=` with the
step's work directory, and no case reaches outside it
(`cli_umbrella_test.v`: `test_corpus_verb_ceiling_narrows_every_case_grant`).

`--times` reports what each case cost (GAPS-1, cx-private#1813 §24): every
graded line — `PASS`, `FAIL`, `ADVISORY-RED` — ends with the case's wall
time, ` (<ms> ms)` in milliseconds to one decimal, measured **inside the
process** around that case alone (its environment, parse, evaluation and
judgement; never the binary's start-up, which dominates a timing taken from
outside), in every lane (program, document, and the diff / lint / fmt /
streaming kinds); the summary line ends with the file's total over those
lines, `, <ms> ms in cases`. A `SKIP` or `OTHER-LANE` line was not graded and
carries no time. Without the flag no line changes. No corpus case can observe
the grader's own output, so the flag is graded by the CLI suite
(`cli_umbrella_test.v`: `test_corpus_verb_times_prints_each_case_wall_time_and_the_file_total`,
`test_corpus_verb_times_marks_a_failing_case_and_a_document_case`,
`test_corpus_verb_help_names_times`).

Output is one line per case — `PASS <id>`, `FAIL <id>` followed by the
indented detail, `SKIP <id> (…)`, `ADVISORY-RED <id>`, `OTHER-LANE <id>`
— then one summary line per file:

```
<path>: <N> passed, <M> failed, <K> skipped[, <A> advisory-red][, <O> other-lane][, <T> ms in cases]
```

An **advisory** case is the spec-first frontier: its failures are run and
reported and do NOT set the exit status. It names the open issue its red is tracked by,
`issue='<owner>/<repo>#<n>'`, its own or its `[test-suite]` element's, and a file
with an advisory case naming none, or an `issue=` that is not such a reference,
is refused with exit `2`, every such case named (RULED: QUAL-1 (b);
`corpus-verb-adv-issue-002-advisory-without-issue`); a case made advisory by
the policy's per-suite default alone and naming none is not granted the status
and is graded enforced (`corpus-verb-adv-issue-006-policy-advisory-without-issue`).

A case with no `[in-code …]` is a **document** case, graded by the same
core as the in-tree document runner — its input parsed through its codec
and judged on `[out-cx …]`, `[out-ast …]`, `[out-canonical …]`,
`[out-hash …]`, `[out-hash-eq …]` and that runner's other sections — and a
file holding a document case that core cannot judge (a section it does not
read, or no expectation it checks) is REFUSED with exit `2`, naming the
file, the case and the runner that owns it, rather than reported as a
column of passes. A green grade and a skipped grade must not look alike.

Four more document-case kinds have lanes of their own (RULED: RS-31,
D55c): the `cx diff` pair (`[in-a …]`/`[in-b …]` judged on
`[expected-unified …]`/`[expected-summary …]`), the `cx lint` input
(`[expected-check-count …]`, `[expected-check …]`, `[expected-severity …]`,
`[expected-refusal …]`), the `cx fmt` battery (`[out-fmt …]` with
`formatting.md` §1 purity and §7 idempotence, or the fail-closed
`[out-err …]`) and the streaming writer's
script (`[format …]`/`[events …]` judged on `[expect-ok …]`,
`[expect-ok-contains …]` or `[expect-err …]`). A file whose cases carry one
of those kinds' sections is graded, whole, by that lane, with the core its
in-tree runner uses; a file naming two of them, a case carrying a section
its lane does not read, or one with no expectation the lane checks, is
REFUSED with exit `2`. The Arrow shape (its runner links a C library the
binary does not carry) and the shapes the CX-program graders own —
namespace migration, XPath parity, the code diagram, each run with
`cx <script>` — stay refused by name.

Exit `0` every enforced case passed; `1` at least one enforced case
failed; `2` usage error, an unreadable file, or a suite this lane cannot
judge.

### 3.12 `cx imports`

```
cx imports FILE...
cx imports --fix [-w] FILE...
cx imports --check FILE...
```

The import tooling (GAPS-1, cx-private#1813 §25; the owner's ruling on
cx-home/cx-examples#19: imports stay explicit, and the tools carry the
burden). It reads the same scan as `cx lint`'s `CX-L015` (§3.5), so the
two never disagree about which import is unused.

- With no flag it lists, per file, each module the file imports or calls,
  one per line as `RESOLVER<TAB>PREFIX<TAB>STATUS`, sorted by resolver
  (prefixed by the file name and a tab when several files are given):
  `used` (imported and spelled `PREFIX:member`), `unused` (imported, never
  spelled), `missing` (called as `[$PREFIX:f …]` or `$PREFIX:f` with no
  import binding `PREFIX`, where `cx-stdlib/PREFIX` is a module this
  binary's loader registers — `cx stdlib list`'s set).
- `--fix` prints the file with a `[?lib 'cx-stdlib/PREFIX']` added for
  every missing module, every unused import removed, and the `[?lib]`
  block sorted by resolver; `-w` writes it back (required for several
  files). It rewrites **only the `[?lib]` lines**: each kept directive
  keeps its own text byte for byte, the block stands where the first
  `[?lib]` stood (in a file with none, above the first form, after a
  leading `[?cx …]` header line), and every other byte of the file is
  kept — nothing is reflowed. It is fail-closed: a `[?lib]` that shares
  its line with other code, or sits inside another form, is refused with
  exit `2` at its `line:col`. `--fix` is idempotent.
- `--check` exits `1`, naming each change on stderr, when `--fix` would
  change a file, and `0` when it would not.

Exit `0` success; `1` `--check` found a change; `2` usage, an unreadable
file, a file the program reader refuses, or a `[?lib]` the rewrite will
not touch (`test_imports_lists_used_unused_and_missing_modules`,
`test_imports_fix_rewrites_only_the_lib_lines`,
`test_imports_fix_adds_the_first_import_above_the_first_form`,
`test_imports_fix_refuses_a_lib_sharing_its_line_with_code`,
`test_imports_usage_errors_exit_two` in `vcx/tests/cli_umbrella_test.v`).

---

### 3.13 `cx integration`

```
cx integration check  [--docs DIR] [--runner FILE]... [--feature FILE]... [--sinks FILE] [--deployment FILE] [--resolver FILE]... [--group NAME]... RECORD.cxd...
cx integration runs   --journal URL --from TS --to TS [catalog flags] RECORD.cxd
cx integration drift  --journal URL --from TS --to TS [catalog flags] RECORD.cxd...
cx integration map    [--format=cx|mermaid] [catalog flags] RECORD.cxd...
cx integration page   [--format=cx|markdown] [catalog flags] RECORD.cxd
cx integration field  [--format=cx|markdown] FIELD_MAP.cxd DOMAIN TARGET
cx integration compile FIELD_MAP.cxd [-o DIR]
```

One routing row to `cx-platform/flow`'s defs, as `cx flow` routes (§3.10): verb `V` calls
`cli-integration-V` (`compile` calls `cli-field-map-compile`) with one argument, the rest of the
command line as a sequence of strings, and prints the answer (an answer that is one string — a
`--format=markdown` page or field, a `--format=mermaid` map — prints as its text); each `cli-` def reads the files the
line names (the catalog through `integration-catalog`) and calls the pure verb of the same name. The subcommand adds no semantics: the flags, the
record, the catalog and every refusal are flow.md §4.30 and §4.31's. The `--allow-*` flags are the
invocation's grants, as for any `cx FILE`, and are not passed on. Exit codes per §1.2: an `[err …]`
answer goes to stderr and exits 1; an answer whose root carries `exit=1` (defects) or `exit=2` (a
malformed input) exits so, its answer on stdout; a missing or unknown verb exits 2. `compile -o DIR`
also writes the compiled schemas and transform def under DIR (`in/<source-system>.cxs`,
`out/<domain>.cxs`, `<name>.cx`, flow.md §4.31.1); its answer is the same as without `-o`, and an
unknown option is refused `CXER4965`.

### 3.14 `cx migration`

```
cx migration new [--dir DIR]
cx migration new NAME --like SHAPE [--dir DIR]
cx migration status [DIR]
cx migration check
cx migration scenarios [--runs N] [NAME…]
cx migration measure-check [MEASURE=…] [MEASURE_ROWS=…]
cx migration manifests
cx migration pin SHA
```

One routing row to `cx-platform/migration`'s defs (cx-platform-flow flow.md §4.32), routed exactly
as §3.13: verb `V` calls the module's def `cli-V` with the rest of the command line, under the
invocation's grants, with §3.13's exit codes. `new` with no NAME writes the project shape; with
NAME and `--like SHAPE` (one of file-drop, db-cdc, saas-sync, scheduled-batch, ingestion) one
integration directory; it writes nothing when a target file exists. The module's home is the
placement gate's (migration_kit.md §12a); the row is the same in either home.

## 4 — Streams and framing

- Subcommands that take an optional `FILE` read stdin when it is
  absent or `-`.
- All subcommands emit primary output to stdout; diagnostics go to
  stderr.
- The binary projection (`--cxcol`) writes the raw
  `[u32 LE size][payload]` framing per
  [`core/abi.md §1.3`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md); it is NOT base64-encoded.
- Text outputs write LF-terminated lines per
  [`core/canonical.md §2.2`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md). The final line
  ends in LF.

---

## 5 — Exit-code matrix (reference)

The table below summarises the meaningful exits per surface. Code `2`
(usage error) is available on every surface and is not repeated.

| Surface | 0 | 1 |
|---|---|---|
| run surface (bare `cx` / `cx eval`) | program ok | parse / runtime / I-O error, **or a top-level `err` result** (§3.7.1) |
| convert surface (`--from` / projections) | converted | parse / convert error |
| `cx fmt` | formatted (and nothing else — exit 0 means the output is a verified canonical form) | parse error, or a REFUSAL: the source is printed unchanged and one diagnostic line names it — `cx-err:CXER0301` when no verified canonical form could be produced, `cx-err:CXER0300` when the output's node tree was not the input's ([`core/formatting.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/formatting.md) §7) |
| `cx canonical` | canonical | parse error |
| `cx hash` | hashed | parse error |
| `cx eq` | equal | differ |
| `cx diff` | empty diff | non-empty diff |
| `cx lint` | no findings ≥ `--fail-on` | findings ≥ `--fail-on` |
| `cx validate` | valid | diagnostics ≥ `--fail-on` |
| `cx corpus` | every enforced case passed | at least one enforced case failed |
| `cx select` | ≥ 1 match | empty match set |
| `cx table` | ok | error |
| `cx lock` | generated / clean | `--check` drift |
| `cx flow run` | terminal `:done` run | parked / failed run (record printed), or a refusal |
| `cx flow validate` / `simulate` | valid / simulated | refusal |
| `cx flow status` | run found | unknown run id |
| `cx flow serve` | the runner stopped at `--for` | a malformed `[runner …]` document, or a boot that refuses (an `[ingress bind=…]` that cannot be bound, `CXER4539`) — the `[err …]` on stderr |
| `cx store-health` | accepting | not accepting |

---

## 6 — Stability and version compatibility

- Subcommands and flags in the current release are stable through 1.0 —
  renaming or removing requires a major version bump.
- New subcommands and new flags are additive at minor versions.
- Exit-code semantics are stable through 1.0; new codes are only
  allocated above the `0–9` reserved CX range or in the `sysexits.h`
  `≥ 64` range.
- Error-message text is NOT stable across patch versions; consumers
  should parse exit codes, not stderr text. The error-code stability
  policy is normative in
  [`process/governance.md §9.5a`](../process/governance.md).

---

## 7 — Cross-references

- [`core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md) — the C ABI the same engine exports to bindings.
- [`core/canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md) — `cx fmt` and `cx canonical` semantics.
- [`core/code.md`](../core/code.md) — the run surface's program reading, `$doc` binding, CXPath (`cx select`) semantics; CXER wire codes.
- [`core/conversions.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md) / [`core/codec.md`](../core/codec.md) — formats accepted by the convert surface.
- [`core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) — `cx validate` schema semantics.
- [`core/security.md`](../core/security.md) — the capability model behind `--allow-*`.
- [`debug.md`](debug.md) — the specified (not yet shipped) debug surface.
- [`misc/api.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/misc/api.md) — library-level equivalents (`Doc.hash`, `Doc.diff`, `Doc.lint`, `Doc.modify`).
- [`process/governance.md §9`](../process/governance.md) — versioning policy; error-code stability.
