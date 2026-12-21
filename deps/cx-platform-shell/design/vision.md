# The cx shell — one host, features by pin, basic open and paid tiers above it

**Status:** RULED, 2026-10-24. Every decision in §14 was taken by the owner that
day, all as recommended (cx-platform-shell#4, the rulings page; cx-decisions
`ledger/rulings_2026_10_24_shell.md`, ids SHELL-1a…SHELL-12a, EDITOR-1a…4a,
NBOOK-1a…4a). Once ruled, the decisions that govern more than this repository
go to `cx-decisions` and are cited `RULED: <id>` here; the decisions about this
repository alone are recorded in this file.

**What this does to `spec/workbench.md`:** it keeps it, as the spec of the
first feature (§12), and takes over the product definition that spec never
had: the problem, the people, the jobs, the shape, the name, the license line
and the order of work.

**Convention:** plain words. "The cx repo" is the repository that builds the cx
executable. "The shell" is the host this document defines; the name is a
ruling (§5) and "shell" is used throughout as the leading candidate.

---

## 1. The problem

cx has no surface for anyone who is not a developer.

Every cx artifact today assumes a person with a text editor and a terminal.
The reviewer, the approver, the domain expert, the migration operator and the
newcomer (the people #750, #1990 and #731 each name) have no way in. The agent
acting for one of them has a tool projection of the verbs but no workspace to
act in, and the person who must review what the agent did has nowhere to do it.

Meanwhile the ecosystem has started eight surfaces, apart from each other, with
no workspace joining them:

| Surface | Where | State |
|---|---|---|
| browse, comment, safe edit | this repository, `spec/workbench.md` | MVP design, unimplemented |
| the studio, the ux emitter's edit mode | cx-platform-ux `ux.md` §18, §19 | ruled 2026-08-20 |
| notebook and REPL | cx-private#731 | Backlog |
| the playground | the cx repo, the wasm build | shipped |
| the store console | xap-store-console; `cx store-health`, `store-rotate-kek`, `store-mint-principal` | shipped, bare |
| the migration kit: scaffold, ladder, status as a query | cx-private#1990, #1989 | release milestone |
| the live document, CX's spreadsheet | cx-platform-shell#2 | Backlog |
| tables, CX's pandas | cx-private#1957 | Backlog |

Each is right on its own. The sum is unowned: the user who needs two of them
gets two tools, two models and no way to carry a thing from one to the other.

In five years most cx documents, flows and migrations will be authored by
agents, and most review will be done by people who are not developers. The
surface that is missing is the one where that review happens.

## 2. Who it is for

In the order the shell should serve them:

1. **The reviewer, approver, domain expert.** Owner's ruling, 2026-10-24: (a). Reads a document by its
   meaning, comments on a node, approves or refuses a change. Never opens a
   text editor. #750's first user.
2. **The migration operator.** Runs a project up the ladder of #1990: sees
   which integration is at which rung, what the next failing check is, what
   ran and what did not (#1989). Works in a terminal and a browser both.
3. **The newcomer.** Owner's ruling, 2026-10-24: (a). Downloads cx for a project and needs to be productive in
   an hour, with or without an LLM. #1990's intent and #731's adoption case.
4. **The agent, and the person reviewing the agent.** Owner's ruling, 2026-10-24: (a). The agent proposes; the
   person approves by address with a diff and a validation in front of them.
   The agent reads the same documents and refusals the person does.
5. **The developer.** Owner's ruling, 2026-10-24: (a). Served through the editor they already have (the nvim
   plugin, the LSP, later a VS Code extension) and through the notebook. Not
   the target of the shell's own surface.

## 3. The jobs

A job is something one of those people comes to do. Every job ships open at a
basic tier; each paid tier (team, enterprise, or another the market names) is
a separate package that pins the open one (§6). "Enterprise" below is the
example tier, not the only one.

| Job | Basic (open) | Paid tiers, enterprise as the example |
|---|---|---|
| **Editor**: view, comment on, safely edit a document (three roles, decided by grants) | one file or one store, comments by content address, previewed and validated edits, a local journal | attested identity, SSO, audit retention, legal hold, review across organizations |
| **Notebook**: explore, replay, harden into a test | local sessions as replayable CX documents, identity-cached cells, export to a fixture; the playground is this feature in the wasm build with no store, no identity and no grants | shared sessions, scheduled runs, tenant quotas |
| **Migration**: scaffold, climb the ladder, see status | scaffold, the ladder's checks, status as a query on one project | a fleet of projects, many organizations, governance reports |
| **Console**: operate a store | one store's health, keys, principals | geo-distributed operations, failover, point-in-time recovery |
| **Studio**: edit a projected document visually | the ux emitter's edit mode hosted in the shell | design control for an adopter's product (ux §19) |
| **Agent desk**: propose, approve, delegate | proposals and approval for one principal | delegation, budgets, the change feed, multi-agent attribution |
| **Collaboration**: work across organizations | none | multi-organization workspaces, delegation across organizations |

Later, on the same shell: the live document (workbench#2), tables (#1957), an
editor extension.

## 4. The shape

VS Code's shape, on machinery cx already has.

| Piece | What it is | Already exists? |
|---|---|---|
| **the cx executable** | one native executable; the toolchain, the xap kernel, the ux emitters, the HTTP and store servers and the shell compiled in | yes; the shell is the one new thing in it |
| **the shell** | one module, one repository; the workspace (what you have open), the feature loader, sign-in and policy from the xap kernel; no feature logic | no: this is the product |
| **a feature** | a package: a declaration file (nouns, verbs, views, what it may touch) plus cx code; loaded by pin; open or paid per package | the contract exists (market §1.2, §6.2); the features do not |
| **the registry** | where packages live, signed, with licenses as entitlements; a git repository first, the market later (market §4) | yes: cx-registry |
| **the ways in** | web through the ux emitter, terminal through `cx shell`, agent through MCP tools; three renderings of the same verbs | yes: content negotiation (xap §2.5, §13.2), the tool projection (RULED 1352) |

The xap platform was designed as a micro-kernel plus features plus a market
with Eclipse and OSGi as the named influence (#51). The shell does not add a
second composition model. It is the host xap people open, and the surfaces of
§1 become its features.

### 4.1 The five seams

Everything that is not one of these five contracts is inside one box.

1. **Shell to toolchain.** The shell calls cx verbs (`hash`, `diff`,
   `validate`, `fmt`, `select`). The toolchain never knows the shell exists.
   The single touch point is the verb-registration hook (D73a) that puts
   `cx shell` into the CLI when the cx repo pins the shell, exactly as
   `store-serve` arrived.
2. **Shell to feature.** The feature package contract: a feature declares, the
   shell loads, wires and governs. A feature never imports the shell. This is
   also the open/paid seam (§6).
3. **Feature to feature.** Features join over shared keys (a content address,
   a time, a tenant), never over UI slots (xap grammar composition §3).
   The editor can show comments on a node the notebook produced because both speak
   addresses.
4. **Shell to registry.** Fetch by pin, verify the signature, check the
   entitlement, refuse to boot a feature nobody fulfils (market §6.3,
   RULED 1359-a).
5. **Shell to the ways in.** Every verb returns a CX document. Web renders it,
   the terminal prints it, the agent gets it as a tool result. No surface holds
   logic.

### 4.2 Two flows

*A person in a terminal.* `cx shell editor show order.cx --at /2/1`. The CLI
dispatches to the shell. The shell boots locally: file tier, one principal, no
server. It reads its lockfile, loads the editor feature, hands it the verb.
The editor calls `cx hash` and `cx select` and returns a node document. The
terminal prints it.

*An agent proposes, a person approves.* The agent calls the editor's edit verb
through MCP in preview mode. The editor computes the result, its diff and its
validation and stores the proposal under its address. The person opens the web
surface; the shell renders the proposal through the ux emitter. They approve.
The editor commits by the result address, the journal grows, the file is written.
The change feed tells the agent.

*Adding a feature.* Publish the package. Add one row to the shell's bundle.
It appears in all three ways in.

### 4.3 One executable, one process by default

The cx executable already compiles in the xap kernel, the ux emitters, the HTTP
server and the store server. `cx shell serve` is one process: the kernel
boots, features load, ux renders, net serves. Splitting is a deployment
choice with the same executable: the store can run as its own `cx store-serve`
on another machine and the shell talks to it over the wire. A single-user
session runs everything in one process over local files.

## 5. The name

"Workbench" is the wrong name for the host: it names one job (the editor), and it is
what Eclipse called its host window, which is exactly the trap §15 names. The
host is generic by design; the application shape comes from which features are
loaded. Load notebook and editor and it is a notebook. Load the migration
ladder and the console and it is an operations tool.

Candidates that collide with nothing in the registry or on GitHub:

| Name | Says | Against |
|---|---|---|
| **shell** | the generic thing that hosts whatever you load; VS Code's own host is "the workbench shell" | can be confused with a command shell, so there is no `cx shell` REPL |
| hub | things plug in here | every vendor's word; hints at a server, not a workspace |
| host | literal; the xap spec already says "the deployment host" | dull |
| desk | the place a non-developer works | vaguer about hosting |
| bridge | where one person sees and operates everything | nautical |

With shell, every piece is named:

| Piece | Name |
|---|---|
| the repository | `cx-home/cx-platform-shell` (renamed from `cx-platform-workbench` on 2026-10-24) |
| the module | `cx-platform/shell` |
| the subcommand | `cx shell <feature> <verb> …` |
| the web server | `cx shell serve` |
| the deployment document | `shell.xap.cxd`, the bundle: the pinned features |
| the spec | `spec/03-approved/platform/shell.md` |
| a basic feature | `cx-platform/<job>`: `editor`, `notebook`, `migration`, `console`, `studio`, `agent-desk` |
| a paid feature | `cx-<tier>/<job>`, for example `cx-team/editor`, `cx-enterprise/editor`, each in its own private repository (§14 ruling 3) |

The repository stays in the platform group because the ring rule places a
module by its highest verb (AGENTS.md, D76c): the shell can serve and reach a
store, so it is platform, even though a notebook over a local file loads none
of that.

The repository was renamed on GitHub on 2026-10-24 (the old name redirects);
the pin rows in cx-private (`deps.cxd`, `registry/repos.cxd`) and the
governance §9.6 row follow through the landing gate.

## 6. Basic open, paid tiers above it

Every job ships open at the basic tier, complete for one person or one team.
Each paid tier of the same job (team, enterprise, or another) is a separate
package that pins the tier below it and adds scale, identity and governance.
A team tier might add shared sessions and a few seats; the enterprise tier
adds SSO, audit retention, many organizations. Never a flag inside open
code: the market's entitlement model (§5.1 of the market spec: perpetual,
subscription, per-seat, metered, trial, all one VC shape) covers it with one
rule because the seam is always "another package that pins the basic one".

Three consequences:

- **The seam is the same everywhere.** One rule, one check at enable time,
  no runtime machinery.
- **Basic is complete, not crippled.** A single person gets a whole job.
- **The prefix is the license line.** `cx-team/` or `cx-enterprise/` in a pin
  list says what is paid and at which tier; a reader never has to open the
  package.

The cx executable, every platform package and every basic feature stay
Apache-2.0, as every cx-home repository is today. No licensing decision is
recorded anywhere in cx-decisions yet; this is the first.

## 7. Native and loading

The native executable compiles the import closure (#2008). So a feature is
native when it is in the import closure at build time, and a feature fetched
later by pin is cx source the evaluator runs. Both ways in exist, and a feature
must never know which way it got in: same package, same contract.

- **Built in, native.** A bundle (the basic edition, a team or enterprise edition, a
  customer's own) lists its features; `cx build` compiles the shell plus those
  features into one native executable. Adding a feature means a new build.
- **Loaded by pin, interpreted.** A feature added after the build is fetched
  from the registry, verified and run by the evaluator, until the next edition
  build picks it up.

Nothing in this plan waits on the native work (#1836, #1934, paused by the
owner's rule until the interpreter beats Python). The shell is built on the
interpreter, measured, and the native edition is a later speed-up for whichever
feature code turns out hot. The verbs the shell spends most of its time in
(parse, canonicalize, hash, diff, render, serve) are V and already native.

## 8. The lifecycle axis: design, spec, build, operate

The workspace's primary axis is the lifecycle of the thing being worked on.
Every feature declares which stages it serves, which is what keeps the shell
coherent rather than a pile of plugins.

| Stage | What a person does | Features |
|---|---|---|
| design | sketch a vocabulary, a flow, a migration; discuss it | notebook, editor, studio |
| spec | write the declarations; rule them | editor, studio |
| build | scaffold, implement, test, harden | notebook, migration (scaffold, ladder), editor |
| operate | run, watch, approve, recover | console, migration (status, runs, drift), agent desk |

## 9. Collaboration across organizations

A paid tier. The xap tenant model (market §1.2, `[host tenant=…]`) and the
delegation chain (xap §22) already give one organization a way to grant another
an attenuated entitlement on a resource, journaled and offline-verifiable.
What is new, and what the collaboration package specifies, is the cross-
organization workspace itself: who sees which documents, whose journal records
an act, how a proposal from one organization is approved in another, and how
revocation converges. Audit per act is already shipped (`cx-platform/audit`).

## 9a. Collaboration inside a feature

Owner's word, 2026-10-24: the editor, the notebook and every feature are
collaborative, like Google Docs, when more than one person is invited. This
replaces #750's refusal of live co-editing, which the first draft of this
document carried into §15.

Google Docs feels live because of three things: you see who is here, you see
their changes as they happen, and two people can type at once. The third is
where the complexity lives (operational transforms and CRDTs), and for a
structured document it is mostly unnecessary, because the unit of editing is a
node, not a character. The model (§14 ruling 11, the owner's pick 2026-10-24):

- **Presence and live changes** over the change feed (the store's feed, SSE
  on the served tier): who has the document open, which node they are on, every
  commit as it lands.
- **Node-level concurrency.** Two people editing different nodes never
  conflict. Two editing the same node: the second commit gets a clean
  conflict, shown live, with the other's version one click away. This is
  §6.4's base-is-head check applied per node instead of per document.
- **Comments and proposals are conflict-free by construction**: each is an
  independent put keyed by address.
- **A notebook cell is a node**, so the same rule covers the notebook.
- **Prose nodes** that people type into together can get character-level
  merging later, inside one node, without changing anything else.

## 10. The agent model

The agent is a scoped principal (DID, mutual XSP-AUTH), invited by delegation,
limited by attenuation and bounds, kicked out by revocation (#750's table maps
every need to shipped machinery). The shell gives that machinery a surface:

- **Modes** are xap §21.1's dial: manual, turn-by-turn, watch-the-map,
  semi-auto, full-auto, per surface, human-overridable.
- **Propose-only is enforced, not simulated**: the agent is granted `put` but
  not alias advance; the person's approval is the alias advance under their
  own identity.
- **The handoff brief** (xap §21.1) is the surface the person lands on when an
  agent hands back: the ask, the recommendation, what was done under which
  authority, the causal chain.
- **The editor feature is the seed.** Its commit-only-what-was-previewed rule
  (spec §6.7) and the stored proposal (spec §8.5) are the agent desk's first
  two verbs.

## 11. How this differs from VS Code

| VS Code | The shell | Why different |
|---|---|---|
| extensions run in a separate process | features run in one process under grants | a feature declares what it may touch and the kernel refuses the rest; a served deployment can still split |
| an extension is code with a declarative wrapper | a feature is declarations with thin code | an agent can read and compose it |
| extensions plug into menus and views | features join over addresses, time, tenant | the editor annotates what the notebook made without either knowing the other |
| paid extensions check their own license | the registry issues the entitlement; the shell verifies before loading | one rule for every pricing model |
| interpreted all the way down | editions build native; late features load interpreted | §7 |
| an editor, with an agent bolted on | three ways in from day one | the agent surface is the same verbs |

## 11a. Building a product on it

A company building a product with cx never starts from scratch. Which base it
starts from is decided by what it is building:

1. **A workspace-shaped product**: anything where a person opens, reviews,
   edits, approves or operates cx documents, flows or stores (a compliance
   review tool, a migration service, a data-operations console). Start with
   the shell and build features. Workspace, sign-in, policy, the three ways in
   and the market come free. This is the Eclipse RCP and VS Code fork model.
2. **A domain application with its own shape** (a vessel, a social network, a
   storefront). Start from `cx xap init`; it is a xap of its own and the
   shell's window would be wrong for it. This is what the xap authoring
   process already says (the client is a separate project, N-CLIENT-2) and
   what ux §19 calls the adopter's product.
3. **A domain application that needs some of the shell's jobs inside it**:
   the editor and comments on its records, an agent desk for its operators. Start
   from `cx xap init` and pin the shell's features into its own deployment. No
   shell window, same packages.

Case 3 is a constraint on how the shell's own features are built, not only on
how others use them: **a feature never imports the shell** (seam 2). The editor,
notebook, migration and the rest are ordinary xap features that happen to
ship in the shell's bundle. If the editor depended on the shell's workspace, a
domain xap could not take it without taking the shell.

## 12. What happens to `spec/workbench.md`

It becomes the spec of `cx-platform/editor` (name: §14 ruling 10), moved to
`spec/03-approved/platform/editor.md` with a `module-meta` block and a status
line in the shape the sibling platform specs use. Its addresses (§2), sidecar
and journal (§4), comment shape (§5), safe-modification checks (§6), stability
contract (§7) and the registered error band `CXER7300–7349` are sound and stay.
Seven holes close in the rewrite, each with a fixture before the fix:

1. **Positional paths are not CXPath.** §2.3's `/2/1` is refused by
   `cx select`; CXPath spells it `/*[2]/*[1]`, and an attribute step is
   `/*[2]/*[1]/@sku`, never a glued `@sku`. The spec adopts CXPath's positional
   form or states that the editor resolves its own path form.
2. **`wb:diff` has no shape and no source.** `cx diff` emits unified, json or
   summary text, never a CX document. The spec defines `wb:diff` (the json
   kinds `attribute-changed`, path, before, after map directly) and either
   files a core gap for `cx diff --format=cx` or builds the document itself.
3. **The edit grammar is missing.** §3.2 says one operation; no sentence says
   how an operation and its payload are spelled on the command line.
4. **Replies always read as orphans.** §5.7 makes a reply's `on=` a comment
   address; §5.5 orphans every comment whose `on=` matches no node. §5.5 must
   exclude replies or define a reply's orphan state as its parent missing.
5. **Inline schema validation does not exist as described.** `cx validate`
   requires `--schema=FILE.cxs`; §6.5's `[?cx schema-inline …]` is not read by
   it. Either a core gap or the editor extracts the inline schema first.
6. **The formatter mode is unstated.** Owner's ruling, 2026-10-24: (a). §6.8 should name `cx fmt --data`
   (RULED 1451-b), which refuses when a comment would be lost.
7. **Only one output root has a worked example.** Owner's ruling, 2026-10-24: (a). Every root and child §7.1
   freezes gets an example backed by a corpus case.

## 13. The order of work

1. **The shell**, thin: workspace, loader, sign-in and policy from the kernel,
   the three ways in, `cx shell` registered. Boots with zero features.
2. **Editor**, basic. It exercises every seam of §4.1 and the migration
   feature stands on it.
3. **Notebook**, basic. The first-hour adoption play; needs only the
   evaluator.
4. **Migration**, basic. #1990's scaffold, ladder and status; the first real
   job for the editor.
5. **Console**, basic: xap-store-console and the four bare subcommands folded
   in.
6. **Studio** bridge, then **agent desk**, basic.
7. **The first paid package** where the first customer is; the
   migration fleet is the likely one.

The first milestone is 1 and 2 together: a reviewer opens a document in a
browser and a terminal, comments on a node, approves an agent's proposal, and
every one of those is a graded case.

## 14. Rulings needed

Each with the options and the recommendation. A ruling that governs more than
this repository (1, 2, 3, 4) is recorded in `cx-decisions`; the rest here.

1. **The shape.** (a) One executable; the shell as a host xap; features as
   packages by pin; three ways in. **Recommended.** (b) `cx` itself becomes the
   host, every feature verb a top-level subcommand: puts a registry, a trust
   chain and a boot sequence under `cx fmt`, and every feature competes for the
   `cx` namespace.
2. **The name.** Owner's ruling, 2026-10-24: (a) `shell`, with the names of
   §5; the repository is renamed the same day. (b) `hub` and (c) the other
   words of §5's table were the alternatives.
3. **The license line.** (a) Basic open; paid tiers (team, enterprise, others
   the market names) per job, each a separate package under a tier prefix,
   `cx-team/<job>`, `cx-enterprise/<job>`, each in a private repository.
   **Recommended.** (b) All open: no revenue line, and the paid-tier sections
   become unowned deferrals again. (c) One paid prefix for every tier,
   `cx-pro/<job>`, with the tier inside the package: shorter, but the pin list
   no longer says which tier. (d) `cx-platform/<job>-enterprise`: one
   namespace, the license line hidden in a suffix.
4. **Native and loading.** (a) Bundles build native; features added after the
   build load interpreted; a feature never knows which. **Recommended.**
   (b) Everything built in, no run-time loading: no marketplace at run time.
   (c) Everything loaded at run time, interpreted: gives up native for all
   feature code.
5. **The first job.** (a) The editor, then notebook, then migration.
   **Recommended.** (b) Notebook first: fastest demo, but tests only the
   evaluator seam. (c) Migration first: earliest revenue, but it would build an
   editor inside itself.
6. **Repository ownership.** (a) This repository becomes the shell; basic
   features start as directories here with one `package.cxd` each and move to
   their own repository when they get their own owner; the studio stays in
   cx-platform-ux; xap-store-console becomes the console feature.
   **Recommended.** (b) One repository per feature from day one: ten owners
   before one working job.
7. **The existing spec.** (a) Becomes `cx-platform/editor`'s spec, moved and
   repaired per §12. **Recommended.** (b) Retired.
8. **Features stand alone.** Owner's ruling, 2026-10-24: (a). (a) Every shell feature is an ordinary xap
   feature with no import of the shell, so a domain xap can pin it without the
   shell (§11a); the shell's corpus grades each feature booted under a bare
   xap host as well as under the shell. **Recommended.** (b) Features may
   depend on the shell's workspace: simpler at first, and it closes case 3 of
   §11a for good.
9. **The playground stays separate, for now.** Owner's word, 2026-10-24: the
   playground (one cell plus a viewer with tree and graph views, 182 graded
   examples, share links, all in wasm) keeps its own page. The overlap with
   the notebook is real and is revisited once the notebook exists; the
   likely shape then is a shared viewer feature that the playground, the
   notebook and the editor all render through.
10. **The first feature's name.** Owner's ruling, 2026-10-24: (a). It is one job with three roles decided by
   grants: some people only view, some comment, some edit. (a) `editor`:
   `cx-platform/editor`, `cx shell editor show order.cx`; the industry word
   (Google Docs and Oxygen are editors with view and comment roles).
   **Recommended.** (b) `document`: `cx-platform/document`, `cx shell doc
   show …`; names the thing, vaguer as a product word. (c) `review`: names
   one role and hides the other two.
11. **Collaboration granularity.** Owner's pick, 2026-10-24: (a).
    (a) Node-level live collaboration per
    §9a: presence and live changes over the feed, conflicts per node, comments
    and proposals conflict-free. **Recommended.** (b) Character-level
    co-editing everywhere: the full Google Docs feel, a CRDT per node, merge
    semantics for structured data nobody has solved well. (c) Document-level
    only, #750's stance: no presence; not what the owner asked for.
12. **Order of work toward shell, editor and notebook (owner: soon).** Owner's ruling, 2026-10-24: (a).
    (a) Rulings first, on one page; then the shell skeleton and the editor
    spec repair in parallel, one stream each; then the editor implementation
    against its corpus; the notebook spec after the editor's, because it
    reuses the editor's viewer and §9a; issues with the v0.18 label and a
    milestone per repository, one owner each. **Recommended.** (b) Editor
    and notebook specs in parallel: faster on paper, two owners deciding the
    same collaboration model twice.

## 15a. What other editors and notebooks learned the hard way

Each row is a failure the incumbents discovered after shipping, and the cx
answer that already exists. The shell is built so none has to be rediscovered.

| They learned | cx instead |
|---|---|
| Jupyter: hidden state from out-of-order cells; nothing reproduces | a session is a fold over the executed cells; pure cells carry a content address; replay from the top is the cheap default (#731) |
| Jupyter: outputs stored in the file; diffs are noise, merges fail | an output is a `[result of=<address>]` beside its cell; a stale result is visibly stale by construction (#750) |
| Jupyter: exploration never becomes a test | a session exports as a conformance fixture in one step |
| Observable and Pluto fixed reactivity by inventing a language | the comprehension you already write recomputes a column at a time (#1957); no second language |
| Google Docs: comments live in the document; ranges drift | a comment is a document beside the data, keyed by the node's content address |
| Google Docs: version history is opaque blobs | every version is an address; diff and restore by address |
| Google Docs: "suggesting" is a separate mechanism | a suggestion is a proposal: a previewed result the author commits by address (§6.7, §8.5 of the editor spec) |
| Word and docx: format lock-in; comments lost on export | the file is canonical CX; the review packet is the file plus its comments, mailable |
| Oxygen: all the power and no roles; a developer's tool | view, comment and edit are grants on one feature |
| Every editor: no schema check at edit time | an edit validates against the declared schema before it is written |
| Collaboration bolted on later (Colab, Deepnote, Notion) | identity, delegation, the change feed and audit are the kernel's (§9a) |
| "Anyone with the link" as the only sharing model | the anonymous floor is one tier of grants, not the model |
| Real time needs a central service only the vendor can run | SSE over the served tier, the store's change feed, one executable anyone runs |
| Eclipse: the platform became the product | one excellent job first; the host stays thin (§13, §15) |

## 15. Traps, named so they stay shut

- **Eclipse's.** The platform became the product and the IDE got worse every
  release. VS Code won by shipping one excellent editor first and the extension
  API second. The shell ships one excellent job first (§13 step 2) and stays
  thin.
- **A license flag in open code.** The open/paid seam is a package boundary
  or the entitlement model cannot express it.
- **Waiting on native.** §7. Build on the interpreter; native is a later
  speed-up.
- **A second rendering stack.** #750 rejected a native GUI toolkit; the browser
  is the GUI toolkit and the ux emitter is the renderer. Unchanged.
- **Character-level co-editing everywhere.** Collaboration is node-granular
  (§9a); a CRDT per node for structured data is months of work before the
  first feature ships. Prose nodes may get it later, inside one node.
