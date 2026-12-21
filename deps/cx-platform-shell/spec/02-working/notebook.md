# `cx-platform/notebook` — sessions as replayable CX documents, alone or together

```cx
[module-meta name=notebook ring=none group=platform tier=basic status=new
  [standard ref='RFC 3339' title='Date and Time on the Internet: Timestamps']
  [standard ref='FIPS 180-4' title='Secure Hash Standard (SHA-256, the address of every cell, result and session)']]
```

**Status:** DRAFT, 2026-10-24, written from cx-private#731 and
`design/vision.md` (rulings 1–12 taken 2026-10-24). The corpus
(`conformance/notebook.cxd`) is written before the implementation;
`status=new` flips to `current` in the commit that lands it.

**Convention:** numbered sentences cited `§n.m`; MUST, MUST NOT, MAY are
normative; §8 says what is frozen. Output roots and children carry the prefix
`nb:`; error symbols the prefix `E_NB_`.

**Plain words:** "a session" is one notebook, a CX document; "a cell" is one
form in it; "a result" is a cell's output, pinned to the cell that made it;
"replay" is running the session again from the top.

---

## 1. Scope

- **§1.1** The notebook is one feature of the shell (`design/vision.md` §4),
  package `cx-platform/notebook`, loaded by pin; it never imports the shell.
  It stands on the editor for two things and nothing else: comments on a cell
  (§6) and node-level concurrency (§7), both by the editor's own rules.
- **§1.2** A session is one canonical CX document (§3). Cells are forms,
  results are documents, the whole session is one artifact: hashable,
  diffable, committable, replayable. There is no other session state.
- **§1.3** The notebook is a consumer of the evaluator and of verbs cx ships:
  evaluation is the evaluator under the session's declared grants (§4),
  identity is `cx hash`, rendering is the ux emitter's and `cx fmt`, export is
  a conformance case (§5.4). It adds no language construct.
- **§1.4** Three roles, the editor's (§2 there): a viewer reads a session and
  its results; a commenter comments on cells; an editor adds, edits, runs and
  removes cells. "Run" is an editing act because it changes the session
  document.
- **§1.5** Two tiers like the editor: the **file tier** (one session in one
  file, `<file>.nb/` beside it for the result cache) and the **store tier**
  (the session in a store, results as puts, presence and live changes over the
  feed). The playground stays its own page (vision ruling 9).
- **§1.6** Not here: a REPL with its own semantics (a REPL is `notebook run`
  on a session with one growing cell list, nothing more); a kernel per
  language; keystroke co-editing inside a cell (vision §9a, later and inside
  one node).

## 2. Why this beats the incumbents, as requirements

Each is a lesson from `design/vision.md` §15a made normative:

- **§2.1 No hidden state.** Session state is a fold over the cells in
  document order; a cell MAY read only bindings produced by cells above it;
  out-of-order execution is impossible by construction, not by discipline.
- **§2.2 Results are pinned.** A result carries the address of the exact cell
  that produced it and of the inputs it read (§3.4); a result whose pins no
  longer match the session is stale and shown so.
- **§2.3 Replay is cheap.** A pure cell carries a computation address (§3.5);
  on replay a cell whose computation address is unchanged is answered from
  the cache without running. Replay from the top is the default.
- **§2.4 Exploration becomes a test.** Any session exports as a conformance
  case (§5.4) in one step, graded by `cx corpus` like any other.
- **§2.5 Effects are visible.** A cell that reaches a capability is marked
  and replayed only on request (§4.4); a session's grants are declared on
  the session and recorded in it.
- **§2.6 Diffs are of source, not noise.** Results live in the session but a
  `diff` of two sessions by default compares cells only (`--with-results`
  adds them).

## 3. The session document

- **§3.1** Root `[nb:session surface=1 id=<uuid> created= author= …]` with
  these children in order: zero or one `nb:grants` (§4.1), then cells.
- **§3.2 A cell** is `[nb:cell id=<id> kind=code|prose [effect=true]
  [cx-source]]` for code (the source as one CX form, verbatim) or
  `[nb:cell id= kind=prose [nb:text '…']]` for prose. `id=` is author-assigned
  and unique in the session (a collision refuses `E_NB_CELL_ID`); it is the
  node a comment is keyed to (§6) and the unit of concurrency (§7).
- **§3.3** A cell's **address** is the address of the cell element taken as a
  standalone document (the editor's content address, §3.6 there). It changes
  when the source changes and only then.
- **§3.4 A result** is `[nb:result of=<cell address> at=<computation address>
  time= status=ok|err|skipped [value|err|nb:stream…]]`, placed as the
  cell's last child by `run`. `of=` pins the cell; `at=` pins the computation
  (§3.5); the body is the value as a CX document, or the `[err …]` the
  evaluator raised, or `nb:stream` chunks for a streamed value (tables, large
  values), each with `seq=`.
- **§3.5 The computation address** of a cell is the address of the document
  `[nb:computation [source <cell address>] [inputs [in name= of=<result address>]…] [grants …]]`:
  the cell, every binding it read with the address of the result that produced
  it, and the grants in force. Two runs with the same computation address
  MUST yield the same value for a pure cell; that is the cache key (§5.2).
- **§3.6** Binding dependencies are whole-prefix at this tier (#731's
  recommendation): a cell's inputs are every result above it whose binding
  names it references; a cell that references no binding has no inputs.
  Binding-granular tracking is an optimization that does not change §3.5's
  shape.
- **§3.7 Staleness.** A result is `stale` when `of=` differs from its cell's
  current address or any input's `of=` differs from that input cell's current
  address. `show` and the web surface mark stale results; `run` replaces
  them.
- **§3.8** A worked session, two cells, after `run`:

```cx
[nb:session surface=1 id=7d1c3f author=ada created=2026-10-24T09:00:00Z
  [nb:cell id=orders kind=code
    [?let [= $orders [list [order id=o-1 total=12.50] [order id=o-2 total=7.25]]] $orders]
    [nb:result of=sha2-256:<orders cell> at=sha2-256:<computation 1> time=2026-10-24T09:00:03Z status=ok
      [list [order id=o-1 total=12.50] [order id=o-2 total=7.25]]]]
  [nb:cell id=sum kind=code
    [?let [= $t [sum [?for [in $o $orders] [yield $o@total]]]] $t]
    [nb:result of=sha2-256:<sum cell> at=sha2-256:<computation 2> time=2026-10-24T09:00:03Z status=ok
      19.75]]]
```

  (The corpus case carries the real addresses and is re-derived by running
  the program.)

## 4. Grants and effects

- **§4.1** `[nb:grants [grant read=…] [grant clock] …]` on the session names
  every capability its cells may reach, in the same spelling the CLI's
  `--allow-*` flags grant; `run` evaluates under exactly those and nothing
  the caller's environment adds. A session without `nb:grants` runs pure.
- **§4.2** A cell that reaches a capability not granted fails with the
  evaluator's own `E_CAP_DENIED` in its result; the notebook never widens a
  grant on its own.
- **§4.3** The person running a session MUST themselves hold the grants it
  declares (the kernel's PEP decides); a session asking for more than its
  runner holds refuses `E_NB_GRANTS` before any cell runs.
- **§4.4** A cell is marked `effect=true` when its source reaches any
  capability (the evaluator's effect analysis, as `cx lint` reports). On
  replay an effectful cell is **skipped** (`status=skipped`, its previous
  result kept) unless `--rerun-effects`, or `--compare-effects` runs it and
  reports a differing value as a finding, not a failure.

## 5. Verbs, running and the cache

- **§5.1 Grammar** `cx shell notebook <verb> <session> [options]`; under a
  domain xap the same command defs. The verbs:

| Verb | Role | Writes | Output root |
|---|---|---|---|
| `new` | edit | a session | `nb:session` |
| `show` | view | nothing | `nb:session` (with `--cell <id>`: one `nb:cell`) |
| `add` | edit | the session | `nb:cell` |
| `edit` | edit | the session | `nb:cell` |
| `remove` | edit | the session | `nb:session` |
| `run` | edit | the session, the cache | `nb:run` |
| `replay` | view | the cache only | `nb:run` |
| `diff` | view | nothing | `nb:diff` |
| `export` | view | a file | `nb:export` |
| `comment` | comment | a comment (the editor's) | `ed:comments` |
| `presence` / `watch` | view | nothing | `ed:presence` / `ed:event` |

- **§5.2 Run.** `run` evaluates cells from the top in document order, or from
  `--from <id>`; for each cell it computes the computation address (§3.5),
  answers from the cache under `<file>.nb/results/<hex>.cx` (file tier) or the
  store when the address is present and the cell is pure, otherwise evaluates
  and stores. The output `nb:run` lists one `nb:ran` per cell with `id=`,
  `status=`, `cached=true|false`, `ms=`, and the session's new address.
- **§5.3 Replay** is `run` that writes nothing into the session: it evaluates
  every cell and reports, per cell, whether the value equals the stored
  result (`same=true|false`); a difference is a finding on `nb:run`, exit
  status 0, because divergence is information, not a fault (#731).
- **§5.4 Export** writes a conformance case: each code cell becomes a
  `[case …]` with `in-code` the cell's source and `out-text` its result's
  canonical text, inputs inlined as preceding `?let` forms, in the
  `test-suite` shape `cx corpus` grades; `--one-case` folds the session into
  one case. The exported file is graded green by `cx corpus` immediately.
- **§5.5** Streaming: a value the evaluator yields in chunks (a large table) is
  written as `nb:stream` chunks under the result as they arrive and, on the
  web surface, rendered as they arrive over SSE; the terminal prints them in
  order.
- **§5.6** Every `nb:` root carries `surface=1`, `doc=` (the session's
  address), `tier=`, `attested=`; the exit statuses are the editor's.

## 6. Comments

- **§6.1** A comment on a cell is the editor's comment (editor §5) with `on=`
  the cell's address (§3.3); it carries across edits of other cells and is
  orphaned when its cell's source changes, exactly as the editor rules.
- **§6.2** A comment on a result is keyed to the result's address; results
  are replaced by `run`, so such a comment is `carried` only while the result
  is unchanged.

## 7. Collaboration

- **§7.1 A cell is a node.** Presence, live changes and conflicts are the
  editor's §6.5 and §7 applied with the cell as the unit: two people editing
  different cells never conflict; two editing one cell get the second-commit
  conflict with the winner's cell shown.
- **§7.2 One runner at a time.** A session has one evaluation at a time; a
  second `run` while one is in flight queues and the queue is visible on
  `presence` (`running=` the principal and cell). Results stream to every
  subscriber as they land.
- **§7.3** The feed events are the editor's kinds plus `ran` (`id=`,
  `status=`, `cached=`) and `queued`.
- **§7.4** Shared sessions with seats, scheduled runs and tenant quotas are
  the team and enterprise tiers (vision §3); nothing here changes for them.

## 8. The stability contract

- **§8.1 Frozen:** the verb names of §5.1; the session, cell, result and
  computation shapes of §3; the `nb:grants` shape; the options `--cell`,
  `--from`, `--rerun-effects`, `--compare-effects`, `--with-results`,
  `--one-case`, `--kind`, `--before`, `--after`, `--source`, `--source-file`,
  `--text`; the output roots of §5.1 and `nb:refusal`; the children `nb:cell`,
  `nb:text`, `nb:result`, `nb:stream`, `nb:ran`, `nb:change`, `nb:grants`,
  `nb:computation`, `nb:deprecated`; the staleness rule of §3.7; the codes of
  §8.3.
- **§8.2** Growth, deprecation and the client's ignore rule are the editor's
  §8.2–§8.5 word for word.
- **§8.3 Codes.** The notebook claims `CXER7350–CXER7399`, symbol prefix
  `E_NB_`, to be registered in governance §9.6 before the first emission
  (ruling R-1):

| Code | Name | Meaning |
|---|---|---|
| `CXER7350` | `E_NB_NOT_FOUND` | the session is absent or unreadable |
| `CXER7351` | `E_NB_PARSE` | the session does not parse, or is not an `nb:session` |
| `CXER7352` | `E_NB_CELL_ID` | a cell id is missing, duplicated, or names no cell |
| `CXER7353` | `E_NB_GRANTS` | the session declares grants its runner does not hold (§4.3) |
| `CXER7354` | `E_NB_ORDER` | a cell references a binding produced below it (§2.1) |
| `CXER7355` | `E_NB_RUNNING` | a conflicting run is in flight and `--no-queue` was given |
| `CXER7356` | `E_NB_EXPORT` | the exported case does not grade green on the spot (§5.4) |
| `CXER7357` | `E_NB_CACHE` | the result cache is unreadable or a cached result fails its own address |

  `CXER7358–CXER7399` reserved for growth.

## 9. The agent model

- **§9.1** The MCP tools are `notebook.show`, `notebook.add`, `notebook.edit`,
  `notebook.run`, `notebook.replay`, `notebook.export`, `notebook.comment`,
  `notebook.watch`; an agent holds the same grants as a person and runs under
  the session's declared grants, never its own.
- **§9.2** In turn-by-turn mode an agent adds cells and a person runs them; in
  semi-auto the agent runs and the person sees every result land on the feed
  and can `remove`; in full-auto the agent runs and exports, and the person
  gets the session and the graded case.
- **§9.3** A session an agent produced is reviewable with no extra machinery:
  every cell is addressed, every result pinned, every grant declared, every
  comment beside it.

## 10. Tiers and growth

- **§10.1 Basic (open):** everything above, one tenant, local or one store.
- **§10.2 Team:** shared sessions with seats; **enterprise:** scheduled runs,
  tenant quotas, retention of results. Separate packages pinning this one.
- **§10.3 Growth:** binding-granular dependencies (§3.6); a bridge to
  established notebook front-ends over the served protocol (documents over
  SSE, #731 phase 2); a `[nb:cell kind=view]` that renders another cell's
  result through a chosen ux projection; the playground as this feature's
  wasm edition if vision ruling 9 is revisited.

## 11. Integration map

| cx component | What the notebook takes | Where |
|---|---|---|
| cx-core-code | the evaluator under declared grants; effect analysis; `cx corpus` for export | §4, §5.2, §5.4 |
| cx-core-data | canonical form and `cx hash` for every address | §3.3, §3.5 |
| cx-platform-editor | comments, presence, conflicts, the feed events | §6, §7 |
| cx-platform-store | the store tier: session, results, cache, presence | §1.5, §7 |
| cx-platform-xap | principals, the PEP, the dial, command-def projection | §4.3, §9 |
| cx-platform-ux | rendering of sessions and streamed results; SSE | §5.5 |
| cx-platform-agent | the MCP projection | §9.1 |
| the shell | hosts it; never imported | §1.1 |

## 12. Conformance

| Family | What it proves |
|---|---|
| session | §3.8's session hashes to the address the case states; cell and computation addresses are what `cx hash` prints |
| order | a cell referencing a binding below it refuses `E_NB_ORDER` |
| run and cache | the first run evaluates both cells; the second answers both from the cache (`cached=true`); editing cell 1 re-runs both; editing cell 2 re-runs only cell 2 |
| staleness | after editing cell 1 without running, both results show `stale` |
| effects | an effectful cell is skipped on replay, re-run with `--rerun-effects`, compared with `--compare-effects` |
| grants | a session declaring `read` runs under a runner holding it and refuses `E_NB_GRANTS` under one that does not; a cell exceeding the grants fails in its result, not the run |
| replay | a changed value is a finding with exit 0 |
| export | the exported case grades green under `cx corpus` in the same test |
| diff | two sessions differing only in results diff empty without `--with-results` |
| collaboration | two editors on two cells both commit; two on one cell: the second refuses with the winner's cell; a second run queues |
| stand-alone | boots under a bare xap host without the shell |

## 13. Completeness checklist

| Capability | Section | Family |
|---|---|---|
| no hidden state | §2.1, §3.6 | order |
| pinned, stale-visible results | §3.4, §3.7 | staleness |
| cheap replay by identity | §3.5, §5.2 | run and cache |
| exploration to test in one step | §5.4 | export |
| declared grants, visible effects | §4 | grants, effects |
| three roles | §1.4 | the editor's grants family |
| presence, live results, cell-level conflicts | §7 | collaboration |
| agent runs under the session's grants | §9 | grants |
| works without the shell | §1.1 | stand-alone |

## 14. Rulings (taken by the owner 2026-10-24, all as recommended; cx-decisions `ledger/rulings_2026_10_24_shell.md`)

- **R-1** Owner's ruling, 2026-10-24: (a), NBOOK-1a. Register `CXER7350–7399` to `cx-platform/notebook` in governance §9.6.
  (a) Yes, with this spec's approval. **Recommended.**
- **R-2** Owner's ruling, 2026-10-24: (a), NBOOK-2a. Dependency granularity: (a) whole-prefix (§3.6). **Recommended** for
  the basic tier. (b) Binding-granular from the start: better cache hits,
  more to get right before the first session runs.
- **R-3** Owner's ruling, 2026-10-24: (a), NBOOK-3a. Effectful cells on replay: (a) skipped by default (§4.4).
  **Recommended.** (b) Re-run by default and compare: closer to Jupyter's
  habit, and it is the habit that burned people.
- **R-4** Owner's ruling, 2026-10-24: (a), NBOOK-4a. The REPL: (a) `cx shell notebook run` on a growing session is the
  REPL; no separate `cx repl`. **Recommended.** (b) A separate `cx repl` with
  line editing in the cx executable: a second surface for one thing.
