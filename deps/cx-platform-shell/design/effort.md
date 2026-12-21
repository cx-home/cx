# Effort: shell, editor, notebook

DRAFT, 2026-10-24. Days are working days for one owner per stream, on the
owner's calibration (the fabric served tier took 17 days, store phase 2 took
21, the whole of cx about six months). No padding for gate drag; the gates
are the 20-minute budget of #1903. Each row lands with its corpus; a row is
not done until its case family is green.

## The streams

| # | Work | Repo | Days | Depends on |
|---|---|---|---|---|
| 0 | Rulings on `design/vision.md` (12) and the two specs' R-1…R-4, on one page | cx-decisions | 1 | the owner |
| 1 | **Shell skeleton**: deployment document, the workspace model, the feature loader over `[$xap:host]` with pin and signature checks, sign-in and policy from the kernel, `cx shell` registered through the D73a hook, `cx shell serve` over net + ux, the MCP projection of loaded features' command defs; boots with zero features; corpus | cx-platform-shell | 10 | 0 |
| 2 | **Editor spec to approved**: the draft reviewed against the owner's rulings, the corpus written (eleven families of §12.2), moved to `spec/03-approved/platform/editor.md`, governance row renamed (R-1) | cx-platform-shell | 3 | 0 |
| 3 | **Editor, file tier**: addresses, sidecar, journal, replay, show/find/history/diff, comments and replies, the seven operations, preview and commit through `cx fmt --data`, schema sidecar; corpus families addresses, show…diff, comment, edit, commit, replay, stand-alone | cx-platform-shell | 12 | 2 |
| 4 | **Editor, store tier and live**: store documents and aliases, CAS commit, node-level rebase and conflict, grants and the four roles, presence, `watch` over the feed, SSE on the web page, proposals and `--accept`; families grants, concurrency, proposals, live | cx-platform-shell | 10 | 3, and the store's feed verbs as shipped |
| 5 | **Editor web surface** through the ux emitter: node view, comments panel, proposal review, presence, live re-render of one node | cx-platform-shell (uses cx-platform-ux) | 6 | 1, 3 |
| 6 | **Notebook spec to approved**: reviewed, corpus written (eleven families), registered band | cx-platform-shell | 3 | 0, 2 |
| 7 | **Notebook, file tier**: the session document, cells, grants, run with the computation-address cache, staleness, replay as findings, export to a graded case, effect handling; families session, order, run and cache, staleness, effects, grants, replay, export, diff, stand-alone | cx-platform-shell | 12 | 6, 3 (comments, addresses) |
| 8 | **Notebook, store tier and live**: sessions in a store, streamed results over the feed and SSE, the run queue, cell-level conflicts via the editor; family collaboration | cx-platform-shell | 6 | 7, 4 |
| 9 | **Notebook web surface**: cells, streamed results, stale marks, run queue | cx-platform-shell | 5 | 5, 7 |
| 10 | **Front-door pin and site**: the cx repo pins the shell, the four builds carry `cx shell`, the release notes | cx | 2 | 1, 3 |

Total: 70 owner-days.

## Critical path and calendar

- **Sequential, one owner:** 70 days, about 14 weeks.
- **Two streams** (A: shell then editor; B: specs then notebook, which waits
  on the editor's file tier for comments and addresses): A = 0 → 1 → 3 → 4 →
  5 = 39 days; B = 2, 6 → 7 → 8 → 9 = 26 days starting after 3. Calendar about
  9 weeks.
- **Three streams** (a third owner on the web surfaces 5 and 9): about
  8 weeks. The fourth stream buys nothing; everything else waits on 3.

## What the first milestone is

Rows 0, 1, 2, 3, 5 and 10: a reviewer opens a document in a browser and a
terminal, comments on a node, previews and commits an edit, and an agent's
proposal is accepted through MCP. 34 owner-days, about 7 weeks on one stream
or 5 on two.

## Risks that move the numbers

| Risk | Effect | Mitigation |
|---|---|---|
| the store's feed and alias CAS as shipped do not expose what §7 of the editor spec assumes | none; checked 2026-10-24 | editor §7.3 and §7.5 now name the shipped verbs: `branch` with its fast-forward guard and `[conflict]` value, `consistency=:linearizable-ref`, `$live:observe` and `$live:changes-since` with head-set cursors |
| `cx fmt --data` refuses a layout the editor must preserve | +2 to row 3 | the commit family's "untouched comment survives" case is written first |
| effect analysis for `effect=true` (notebook §4.4) is not exposed by `cx lint` as a verb | +3 to row 7 | the notebook marks a cell effectful from the evaluator's capability denial on first run until the analysis is exposed |
| wasm build size if ruling 9 is revisited | none in this plan | out of scope |
| the box-2-workbench runner is the only runner for the repo | gate queueing across three streams | a second runner label before row 3 starts |

## What this does not include

Paid tiers (team, enterprise), the migration feature, the console, the studio
bridge, the agent desk, the viewer split (vision ruling 9's revisit),
character-level merging inside a prose node, and the repository rename.
