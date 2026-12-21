# RS-13…RS-25 — the repo split's follow-up decisions (owner, 2026-09-22/23, in session on box-2)

**Status: RULED.** The owner answered each as a letter on the integrator's lettered options, in
session on 2026-09-22 (recorded on [#1591](https://github.com/cx-home/cx-private/issues/1591)
the same hour). They extend [`rulings_2026_09_21_repo_split_1589.md`](rulings_2026_09_21_repo_split_1589.md)
(RS-1…RS-12) and take the calls that page did not make.

RS-18, RS-19 and RS-20 were answered a day later, on 2026-09-23 and on the same issue, as letters
on the five extraction preps' lettered flags (F-D1 for RS-18; F-M1 for RS-19; F-F1 and F-F2 for
RS-20); each section below quotes the owner's letter before it says what the letter moves. RS-21 was
answered the same way, on 2026-09-23, against the store-auth branch's LETTER L1, and is recorded here
beside them.

RS-22 and RS-23 were answered in the same 2026-09-23 pass, as letters on the two LETTERs the
ring1b pipeline left (`_gate_evidence/pipeline_ring1b/RESULTS.md`): LETTER A for RS-22, LETTER B
for RS-23. They are the last two calls the `authz` split left open.

RS-24 was answered on 2026-09-23 in session, as D28a, and its layout and rules in the same day's
batch (D31a, D32a, D34a, D35a); D33b and D32a answer RS-18's two LETTERs, recorded under RS-18.
RS-24 is recorded here by its implementing branch's first commit.

RS-25 was answered on 2026-09-23 as D30d, the owner's letter (d) on the LETTER the connector-native pipeline left (`_gate_evidence/pipeline_connnative/RESULTS.md` §3), and is recorded at the end of this page.

## RS-13 — `authz` splits along the store-auth design line (owner: D14a)

`authz` is not Ring 1 whole: measured on `5bcf2afa9`, `stdlib_authz.v` reaches the journal at 20
sites (the trust store binds and replays a journal handle) and names `SxConn` / `XapRuntime`. The
pure DECISION half — `check`, `authorize`, `decide`, `resolve-cap`, `verify-tier`, delegation parsing
and attenuation, the predicate library — becomes **`cx-stdlib/authz`** (Ring 1: spec
`spec/03-approved/stdlib/authz.md`, corpus `conformance/stdlib/authz.cxd`, code under `vcx/code/`).
The journaled TRUST STORE — `store` and every verb that appends (allocate / debit / delegate /
revoke / commit / grant-guardian / expire) — stays above the rings as **`cx-platform/authz-store`**
(spec `spec/03-approved/platform/authz-store.md`, corpus `conformance/platform/authz-store.cxd`,
code under `vcx/platform/`). `AuthzStore` is cut along that line and authz.md §3.1/§5 say so. A
consumer that decides and mutates imports both; the store server (RS-6) imports the decision half
only.

## RS-14 — did/vc's impure remainder gets modules named for what leaves (owner: D15b)

The pure verbs move to Ring 1 as RS-5 says (`cx-stdlib/did`: `key-create peer-create parse method
document key-of verify-control`; `cx-stdlib/vc`: `issue verify valid present`). The impure remainder
becomes two new modules above the rings, the `http-client` shape with the direction reversed:
**`cx-platform/did-web`** (`resolve` for `did:web` over HTTPS; spec `spec/03-approved/platform/did-web.md`,
corpus `conformance/platform/did-web.cxd`, code `vcx/platform/`) and **`cx-platform/vc-revocation`**
(`revoke`, `revoked-set` over a journal; spec `spec/03-approved/platform/vc-revocation.md`, corpus
`conformance/platform/vc-revocation.cxd`, code `vcx/platform/`). `[$did:resolve]` on a `did:web` from
Ring 1 refuses with a named code and sentence pointing at `did-web`; the refusal is a case in
`conformance/stdlib/did.cxd`.

## RS-15 — the xsp `auth-*` defs become `cx-platform/xsp-auth` (owner: D16a)

The 13 `auth-*` defs of `stdlib/xsp.cx`, whose natives are identity's `stdlib_xsp_auth.v`, move to a
new module **`cx-platform/xsp-auth`** (spec: the existing `spec/03-approved/xap/xsp-auth.md` becomes its
page, corpus the existing `conformance/xap/xsp-auth.cxd`, source `stdlib/xsp-auth.cx`, code
`vcx/platform/stdlib_xsp_auth.v`); `[$xsp:auth-*]` becomes `[$xsp-auth:*]` at every call site (about
75, in `xsp-auth.cxd`, `session.cx`, `store_xsp_*`). `cx-stdlib/xsp` is then the three frame defs and
moves whole to Ring 1 with its V half.

## RS-16 — the `cx` binary grades a corpus file (owner: D13a)

A pure-CX package repo's gate is `cx` on PATH plus its own `.cxd`. The binary gains a verb that grades
module corpus files with the SAME grading core the fixtures shards use (moved out of `vcx/tests/`
into a linked module; the shards' census unchanged), prints the graders' `PASS`/`FAIL` lines and
summary, exits by the CLI's exit-code rule, honours `--manual-clock`, and refuses a document suite it
cannot grade by name. The verb is specified on the CLI page; it exists in the cli and platform
profiles.

## RS-17 — the `-gc e` per-case growth is fixed at the root (owner: D3b)

A long-lived evaluator's per-case cost must be flat: what a finished env leaves reachable under
`-gc e` is found and freed in the runtime/env teardown (measured on `f9706fe84`: the connector shard
3,893 s with per-case cost growing 0.8 → 12–25 s under `-gc e`, 46 s at a flat ~80 ms under a tracing
collector). No grader recycling, no per-kind corpus split, no collector swap for the graders.

## RS-18 — builtin registration splits per family, before the db extracts (owner: D20a)

The owner's letter, on #1591, verbatim: **"builtin registration splits per family before db
extracts — each product registers its own builtins."**

**The measurement it answers** is `extract-db/REPORT.md` flag **F-D1**, *"the drivers come, the
dispatch that reaches them does not"*: `vcx/platform/ring2_register.v` is the ONE site in the
tree that registers every platform family's `$verb`s — `ring2_builtin_register(sql_stdlib_builtin,
'sql')`, the `$if cx_db_redis ?` redis arm, and the seven `sql-*` / `redis-*` names of the §2.1
capability mirror — and `registry/repos.cxd` allocates that file to **`cx-platform-xap`** by the
`[path prefix='vcx/platform/']` catch-all. `cx-platform-db` therefore ships four driver bodies and
a state-code table that nothing can reach: `[$sql-open]` cannot resolve from db's own repository.
The report's option **(a)** is the one the owner took, and its own consequence line is why —
*"every other platform repository (net, store, fabric, identity, mail) hits the same wall next, so
the refactor is not db's alone — it is the general shape"*. Measured on the tree this page sits on:
the central file names **twenty** families whose files land in **eight** repositories, and every one
of the seven non-xap repositories has the F-D1 shape.

**The decision.** Registration splits PER FAMILY and lands in the family's own files, before any
further extraction:

1. **One register file per family**, named for the file that carries the family's dispatcher —
   `vcx/platform/<dispatcher basename>_register.v` — so `repos.cxd`'s first-match rule sends the
   registration to the same repository as the dispatcher it registers, with no new rule needed for
   a family that already has one. A family's impure-verb classification, its env-free and
   env-aware dispatch entries, its subscription ops, its iterator walkers, its per-program resets
   and its half of the security.md §2.1 capability mirror all live in that one file.
2. **`ring2_register.v` becomes the COMPOSER only** — it holds no family's names, calls each
   family's registrar, and seals the registry. It stays allocated to `cx-platform-xap`, which is
   where the composition of a binary from pinned repositories belongs (RS-3, RS-7).
3. **`registry/modules.cxd` names the register file** in the owning row's `code=`, so the register
   file is declared by the module whose surface it switches on and `placement-gate` grades it.
4. **Behaviour is unchanged and the composer proves it by construction.** The registry's four
   ordered lists (the env-free chain, the shared env chain, the main env chain, the per-program
   resets) keep the exact order they had: no single family ordering can preserve all of them at
   once — `store` precedes `smtp` in the env-free chain and follows it in the main env chain — so
   the composer runs TWO phases, and each family's main-env entry is a second, separately ordered
   registrar. The census is identical.
5. **The precedent is item 7's.** `vcx/code/ring1_register.v` already registers the Ring-1 packs
   from the code module's own `init()`, and iowatch's dispatch was split into an io-pack file so
   the engine compiles in every profile. This is that shape applied to the platform families.

**What this page does NOT decide.** V permits ONE `init()` per module, so the composer is a
written list of registrars rather than a table each family fills by itself. Making the absence of a
product remove its registrar without the composer naming it needs one of three mechanisms — a
const-initializer self-registration, a per-family `-d cx_no_pack_<family>` file gate, or a composer
generated from `registry/modules.cxd` behind a drift gate — and each buys a different cost. The
integrator's letter on the implementing branch states the three with their consequences; until one
is ruled, the composer names every family and a family's absence is a link error in `cx`, never a
silently unreachable verb.

**LETTER-1 and LETTER-2 answered (owner D33b, D32a, 2026-09-23).** The owner's word on
[#1591](https://github.com/cx-home/cx-private/issues/1591), recorded at 04:05Z, answers both letters
the implementing branch left (`_gate_evidence/pipeline_regsplit/RESULTS.md` §7). LETTER-1, *which
mechanism removes the written list*: the composer becomes **GENERATED from
`registry/modules.cxd` behind a drift gate** — ruled now, and BUILT with the first V product's
extraction, not before; until then the written list stays, and a missing product is a link error
naming it. The other two mechanisms are REFUSED: no const-initializer self-registration and no
per-family `-d cx_no_pack_<family>` gate. LETTER-2, *one register file per product or per
dispatcher*: the per-dispatcher `*_register.v` files STAND, and when `vcx/platform` splits by
product they move unchanged with their dispatcher into the product's directory (point 3 above
stands; RS-24 below carries the move).

## RS-19 — mail claims its smtp/imap pure halves, as `sasl` already is (owner: D19a)

The owner's letter, on the mail extraction prep's F-M1 option (a):

> mail claims its smtp/imap pure V halves (the 7,589 lines `modules.cxd`'s `half=` puts in
> `vcx/code`) by `registry/repos.cxd` prefix rules, as `sasl` already is, so `cx-platform-mail`
> travels whole

`registry/modules.cxd` names, on the `smtp` and `imap` rows, a `half=` column — the pure Ring-1
half AGENTS.md describes — holding `vcx/code/stdlib_smtp.v`, `vcx/code/stdlib_smtp_server.v`,
`vcx/code/stdlib_imap.v` and `vcx/code/stdlib_imap_server.v`. `registry/repos.cxd` claimed only the
two wire halves under `vcx/platform/`, so the four pure files fell to the general
`[path prefix='vcx/code/' repo=cx-core-code]` rule: 7,589 lines, 62% of the two modules' V code,
in a repository other than their module's. `stdlib/sasl.cx`'s Ring-1 code file was already claimed
explicitly by `[path prefix='vcx/code/stdlib_sasl' repo=cx-platform-mail]` — the same shape with
the other answer.

The allocation gains `[path prefix='vcx/code/stdlib_smtp' repo=cx-platform-mail]` and
`[path prefix='vcx/code/stdlib_imap' repo=cx-platform-mail]`, each with a `why=`, written above
the general `vcx/code/` rule so the first-match rule reaches them. `cx-platform-mail` then owns
both halves of both modules and travels whole. The halves import Ring 0 and `encoding.base64`
only — no socket, no store, no clock — so nothing the membership test claims leaves
`cx-core-code` with them.

The gate's blind spot is a defect of its own and is filed as its own issue (the `[split module]`
check read `spec`, `corpus`, `source` and `code` and not `half=`, so the torn module exited OK);
the fixture for it lands before these rows do.

## RS-20 — flow's CLI verbs stay in the front door, and the act seam gets a row (owner: D21a)

The owner's letter, on the flow extraction prep's F-F1 and F-F2:

> flow's CLI V lines (`vcx/cmd/flow*.v`, ~3,672 lines) stay in `cx` (the front door) as the local
> profile, and the `flow-perform` act seam in xap's `coordination.v` gets a row/`why=` that names
> it so a pin and a gate can see it

`registry/repos.cxd` sent `vcx/cmd/flow*.v` to `cx-platform-flow` by a rule whose own `why=` read
"the local profile verbs stay in the binary; owned by flow", while the `cx-platform-flow` row
reads `ships=package` — a package repository owning V that only `cx`'s tree can compile. The rule
now sends those files to `cx`, the distribution repository that builds the binary, and its `why=`
says the verbs are the local profile. `cx-platform-flow` is then what `ships=package` says it is.

`vcx/platform/coordination.v` holds `coord_flow_perform`, the one act seam of an otherwise pure-CX
module (RULED: 1265-PB-1), and travels to `cx-platform-xap` inside the catch-all
`[path prefix='vcx/platform/' repo=cx-platform-xap]` rule, where nothing names it: the `flow`
module row reads `code=none`, so `make placement-gate` does not see the seam either. The file gains
an `exact=` rule of its own, above the catch-all, whose `why=` names `flow-perform` and the
repository that depends on it, so the seam is legible to a pin and to a gate without a reader
opening the file.

## RS-21 — a decision's design item may ADD spec text where the edit map is silent (owner: D22b)

**The question.** `_gate_evidence/pipeline_storeauth/RESULTS.md` §7 LETTER L1 asked whether the
store profile page may carry a normative `[grants]` document-shape section. The design item was
already ruled — the store server authenticates through the Ring-1 trust primitives and the daemon's
own `[grants]` table — but the repo-split page's spec-edit map lists no sentence on
`spec/03-approved/xap/xsp_store_profile.md`, so every sentence of a new section sat beyond the map.
The letter offered (a) leave it, with the operator-facing grammar of the daemon's only authority
surface readable nowhere but the parser; (b) authorize one §6.2 under the design item; (c) move the
shape to `platform/store.md`, its long-term home once the store extracts. The integrator
recommended (b) now, (c) at the extraction.

**The owner's answer (D22b, 2026-09-23, on [#1591](https://github.com/cx-home/cx-private/issues/1591)), verbatim:**
"one normative §6.2 `[grants]` document-shape section on `xsp_store_profile.md`, under RS-6,
cross-linked from `platform/store.md` §6.4."

**The precedent.** A decision's design item MAY ADD spec text to a page the decision's edit map does
not name, when the added text says what that design item already ruled and says it in the page's own
voice. It may never MOVE or DELETE spec text there: a sentence the map does not name stays exactly
where it is, and a page the map does not name keeps every sentence it already has. The silence of an
edit map is therefore permission to write down a ruled design, never licence to rearrange a page
around it. `AGENTS.md` rule 1 is unchanged — the spec is the only truth, and a spec edit happens
inside a decision; what this decision settles is that the decision's own design items, not only its
enumerated edit rows, are inside it. A sentence beyond the design item stays what it has always
been: a flag in the agent's report, not an edit.

**This instance, bounded.** Exactly two pages move. A new §6.2 on
`spec/03-approved/xap/xsp_store_profile.md` states the `[grants]` document shape — its attributes,
the capability classes §6.1 names, what an unmatched principal receives, the refusal codes, and the
relation to the Ring-1 confirm primitive — with every claim carrying the id of a case that pins it.
One sentence in `spec/03-approved/platform/store.md` §6.4 cross-links it. Nothing else in either
page moves, and the letter's option (c) — the shape following the product into its own repository —
is not taken here and stays open for the extraction.

## RS-22 — `authz-store` and `vc-revocation` stay in `cx-platform-identity` (owner: D24a)

The owner's letter, on the ring1b pipeline's LETTER A:

> `cx-platform/authz-store` and `cx-platform/vc-revocation` live in `cx-platform-identity`
> (confirming the allocation; no row moves — record only)

LETTER A reported that neither module is derivable from the contents-per-repo bullets of issue
[#1589](https://github.com/cx-home/cx-private/issues/1589): `did-web` and `xsp-auth` are named
there by name, and these two are not. The ring1b branch allocated both to `cx-platform-identity`
on the reading that the product is the authority/trust model and identity is where that model's
other pieces already sit (session, the XSP-AUTH handshake, principal mint), and that RS-6 has the
store server CONSUME the trust primitives rather than own them — which argues against
`cx-platform-store`, the alternative the letter stated with its consequence (the trust ledger in
the repository whose server must not own it, and identity's authority surface split across two
repositories).

The letter CONFIRMS what is on the tree. `registry/repos.cxd` keeps the rows it already carries,
no `[path …]` row moves, and this section is the record that the reading was the owner's and not
the branch's. The `cx-platform-store` ↔ `cx-platform-identity` pin direction carries authz as well
as session, as the letter's first bullet states.

## RS-23 — the decision half gets a pure `open` over an in-memory trust store (owner: D25b)

The owner's letter, on the ring1b pipeline's LETTER B:

> `cx-stdlib/authz` gets a PURE `open` over an in-memory store, so every one of its decision cases
> grades in Ring 1 with no per-case `ring=` override

LETTER B measured the cost of RS-13 as it merged: `store` — the OPEN verb — went to
`cx-platform/authz-store` with everything that appends, so a program that only DECIDES still could
not obtain an authority store without importing the platform module. The decision corpus therefore
carried the per-case `ring=2` override on 35 of its 39 cases and the Ring-1 lane graded four
`gate-wellformed` cases: `cx-core-code` shipped a module whose corpus was almost entirely graded at
Ring 2. The letter's option (a) was to leave it, which is what merged; (b) was to return the
UNBOUND tier's open to the decision half.

The owner took (b), with the name the letter's own objection to it requires. `cx-stdlib/authz`
gains **`open`** — a PURE constructor over an **in-memory** trust store, the capability-free
substrate `mem://` is for `store` and `journal`. The JOURNALED constructor keeps its own name and
its own module: `[$authz-store:store]` is still `cx-platform/authz-store`'s, still binds and
replays the `authz` stream, and still is the only way to reach the durable tier. The two are not
one verb on two modules — the thing RS-14 rejected for `did` — because they are spelled
differently and answer for different tiers, and `authz.md` §3.1 says which is which.

The decision half's corpus is then authored against the unbound tier (the letter's option (c)):
every per-case `ring=` override in `conformance/stdlib/authz.cxd` is removed and every decision
case grades in Ring 1 at every profile, which is the proof the override was hiding. A case whose
SUBJECT is the durable tier — a journal replay, an append fault, a metered debit — is
`conformance/platform/authz-store.cxd`'s and stays there.

## RS-24 — `vcx/platform` splits by product, one V module per V product (owner: D28a)

The owner's word, in session on 2026-09-23 and recorded on
[#1591](https://github.com/cx-home/cx-private/issues/1591) at 00:48Z, verbatim:

> **D28a** — `vcx/platform`'s one V package splits BY PRODUCT NOW: one V module per V product
> (`net`, `store`, `identity`, `mail`, `db`, `fabric`, `xap`, `connector`), explicit `import` +
> `pub` boundaries, dependency direction = the pin direction of cx-home/cx-private#1589's table
> (acyclic), a product-import gate red-proofed before each row moves; each V product's extraction
> is preceded by its module split.

and, of its timing, "this decision is coming late".

**The measurement it answers.** The four V extraction preps (fabric, net, store, identity; #1591,
00:44Z) each found the same wall: every `vcx/platform/*.v` file declared `module platform`, so one
V package was split across eight repositories by `registry/repos.cxd`'s path rules, and a bare
same-module call crossed a repository line with no `import` for a pin to name — fabric's daemon
reused store-serve's code, store called session's, identity called store's. V compiles a package
as one unit, so no V product could build or run its own tests alone.

**The decision.** `vcx/platform` splits into one V module per V product, each with explicit
`import`s and a `pub` surface, and the only imports a product module may make are the rings
(`cx`, `code`), vlib, and the products its PIN names — the Pins column of the #1589 table,
declared once in `registry/repos.cxd`:

| repository | pins |
|---|---|
| `cx-platform-net` | `cx-core-code` |
| `cx-platform-db` | `cx-core-code` |
| `cx-platform-mail` | `cx-platform-net` |
| `cx-platform-store` | `cx-core-code`, `cx-platform-net` |
| `cx-platform-identity` | `cx-platform-store`, `cx-platform-net` |
| `cx-platform-fabric` | `cx-platform-store`, `cx-platform-identity` |
| `cx-platform-xap` | every in-binary platform repository above |

The graph is acyclic, and a product-import gate (`make product-import-gate`) refuses an import
the pins do not name, a cycle in the pins, and a product directory no repository row declares.
The gate is red-proofed before any file moves. Each V product's extraction is preceded by its
split. Connector is on D28a's list, and its V half empties instead: the owner's D30d (2026-09-23)
retires `connector-test-build` as a compile-time gate and registers the mock adapter from the
kit's own CX, so `cx-platform-connector` becomes pure CX and has no V module to split.

**Its layout and rules (owner, 2026-09-23 ~04:2xZ, "recommendations accepted" on the batch
D31–D38, recorded on #1591 at 04:05Z):**

1. **D31a — the layout is FLAT.** Each product is `vcx/<product>/` declaring `module <product>`
   (net, mail, db, store, identity, fabric, xap). The residue stays `vcx/platform/`
   (`module platform`) until xap's turn, when it becomes `vcx/xap/` and `vcx/platform/` is gone.
2. **D32a — RS-18's register files move UNCHANGED.** Each per-dispatcher `*_register.v` moves
   with its dispatcher into the product directory; `registry/modules.cxd`'s `code=` paths follow;
   `ring2_register.v`, the composer (xap's), imports each product and calls its registrars in the
   same two-phase order.
3. **D34a — a call against the pin direction is fixed by the mover, never by inverting a pin.**
   The callee moves down — into Ring 1's `vcx/code`, or into the lower product — or behind a hook
   the lower product declares and the higher one registers. A move estimated at over a day is a
   LETTER on the implementing branch, not a scope cut.
4. **D35a — register files with no `modules.cxd` row stay rowless.** One issue is filed for them,
   revisited when a product's own repository declares its plumbing.

The first branch (`impl/cx-F-platform-modules`) delivers the declaration, the gate and the three
leaves — net, mail, db; store, identity, fabric and xap follow in pin order, in parallel where the
pins allow.

**One name D31a gives cannot be spelled in V, measured by the implementing branch.** vlib has
top-level modules named `net` and `db`, and V resolves a project directory before vlib: a
`vcx/net/` directory shadows vlib's `net` for the whole tree (every `import net.mbedtls` breaks),
and a `module net` may not import vlib's `net` at all ("cannot import `net` into a module with
the same name"), which net's own sockets need. The branch therefore spells those two
`vcx/cxnet/` (`module cxnet`) and `vcx/cxdb/` (`module cxdb`), after the tree's `vcx/cxstore`,
and states it as a LETTER in its RESULTS.md; the other five names are D31a's as written. This
paragraph records a measurement and the branch's interim spelling, not a decision.

## Also ruled in the same session, operational (no id; recorded)

D1a the RS page landed as drafted; D2a the XSP codec's home as drafted; D4a #1592 re-rated
prio:medium; D5a #1594 closed, #1601 filed; D6a the runner derives `VJOBS` from the box (#1600);
D10a agents run in parallel without a count cap on box-2, opus by default; D11a merges batch per
union; D12a Fable only for the integrator session and for a runtime problem the owner names.

## RS-25 — the mock adapter is declared by the kit's own CX, and the compile-time gate retires (owner: D30d)

The owner's letter, in session on 2026-09-23 and recorded on
[#1591](https://github.com/cx-home/cx-private/issues/1591) the same hour, on the LETTER in
`_gate_evidence/pipeline_connnative/RESULTS.md` §3 (its option (d)):

> `connector-test-build` retires as a compile-time gate; the mock adapter is registered from the
> kit's own CX (`kind=mock` declared, not compiled in), so `cx-platform-connector` becomes pure CX
> with no new Ring-1 surface.

The LETTER reported the one placement the native-half move could not make: `connector-test-build`,
a compile-time constant (`$if test`, or `-d cx_connector_mock`) that told the kind table whether this
build was the kit's own test build, the one condition under which it registered the §10.1 mock
adapter. It had no credential verb and no ledger verb, so neither identity nor store was its home,
and the connector row in `registry/modules.cxd` kept a `code=` for it alone. The owner took the
option that removes the question instead of answering where the constant lives.

What moves:

1. **The builtin retires.** `vcx/platform/stdlib_connector.v` (the constant and its dispatcher) and
   `vcx/platform/stdlib_connector_register.v` (its registration) are deleted, and the composer
   `vcx/platform/ring2_register.v` loses connector's call. No `$connector-test-build` exists in any
   build, and no Ring-1 predicate replaces it: the letter's option (b) is not taken.
2. **`kind=mock` is declared by the kit's CX.** `stdlib/connector.cx` puts the mock's row in the
   kind table beside the release adapters, with §10.1's shapes unchanged, so it is registered in
   every build that carries the kit and in none that does not. The harness cases that named the mock
   lose their `packs=connector-mock` declaration and the profile gate its skip for it: the cli and
   embed profiles now grade them like any other case.
3. **The row's `code=` becomes `none`.** `cx-platform-connector` is pure CX, and the
   `registry/repos.cxd` rule that sent `vcx/platform/stdlib_connector*` to it matches nothing and
   goes with the files.
4. **The spec sentence that changes** is `spec/03-approved/platform/connector.md` §10.1's "carried in
   the kit's own test material and never in a release profile's module surface": the mock is
   declared by the kit's own CX and is present wherever the kit is. The property that sentence
   bought, a release binary answering `CXER6326` for `kind=mock`, is given up by this letter and
   survives nowhere; `CXER6326` still answers a `kind=` with no adapter (§10.1's kind-seam row).
   The placement paragraph's "Code `vcx/platform/stdlib_connector.v`" names a file this letter
   deletes and changes with it.

Nothing else in the spec moves. `identity_connector_builtins.v` and `store_connector_builtins.v`
(the eleven builtins RS-6's move took down) are untouched.
