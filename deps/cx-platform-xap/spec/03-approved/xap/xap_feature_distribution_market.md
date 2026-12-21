# XAP — Feature Distribution & Market

```cx
[module-meta name=xap_dist tier=D status=current]
```

**Status:** Current (owner G3 2026-07-12, #363 item 6(a) — graduated from
`02-working`; authored 2026-07-04). Full design, no "TBD" seams; implementation is
staged (§10) and the P0+ surface (`$xap:pkg-tree/seal/sign/publish/install/verify`)
ships and is exercised by the reference-instance and xap-store-console registry flows and
their stage-1 invariant gates. Companion to
[`xap_grammar_composition.md`](../xap/xap_grammar_composition.md) (the compose
gate every install runs), [`xap_authoring_process.md`](../xap/xap_authoring_process.md)
(the three spec layers a package carries), and the approved
[`xap.md`](xap.md) (trust model, federation, the marketplace ruling)
and [`platform/store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) /
[`core/code-identity.md`](../core/code-identity.md) (the substrate this
rides on).

**Purpose.** Define how a **feature** — the XAP composition unit — is packaged,
identified, signed, distributed, discovered, licensed, installed, updated, and retired,
such that a third-party feature is first-class (`xap.md`: "third-party features are
first-class but must prove identity + authority by DID/VC") and installing one is
*seamless*: it either composes cleanly into the target XAP's single grammar or is
rejected at install time with exact conflict values — never at runtime by surprise.

**One-sentence model.**

> A feature package is a **content-addressed subtree object** in a CX store, **signed
> by a publisher DID**; a **market is itself a XAP** whose features are catalog,
> entitlement, and distribution; a **license is a VC** (an attenuating delegation);
> and **installing = fetch by hash → verify → compose-gate → enable** — the same
> compose gate as load-time and summon-time.

Everything below is existing machinery pointed at distribution: the store's subtree
model and aliases, Tier-1/Tier-2 identity, DID/VC, the §22.2 capability model, and the
composition W-gate. **This spec introduces no new trust primitive and no new store
primitive** — that is a checkable claim (§11 fixtures assert each mechanism against
its owning spec).

---

## §1. The unit — what a feature package is

A **feature package** seals the feature's authoring-process directory as one artifact:

```
<feature>/
  package.cxd            ⊢ package.cxs     # manifest (this spec, §2)
  <feature>.feature.cxd  ⊢ feature.cxs     # requirements → grammar (+ frames/keys/governance/source)
  <feature>.cx                             # implementation (CX; the in-feature language)
  <feature>.test.cxd                       # acceptance fixtures (requirements are the tests)
  assets/…                                 # optional static assets
```

- **Form:** one sealed **content tree document** in a CX store — `[package-tree
  [entry path='…' TEXT]+]`, entries sorted by path (`pkg-tree`, §6.1) — with the
  manifest stored beside it. An entry's path may name sub-folders (`assets/logo.svg`);
  an entry's content is **text**. A file that is not text is refused by the publish
  tooling by name; it is never sealed in a changed form. No archive format is
  invented. (The store's subtree objects, `store.md` §7, are not what a package is
  sealed as today; binary entries wait for that form — cx-platform-xap#33.)
- **Archetypes distribute as ordinary feature packages.** An archetype — an
  immutable base feature a third-party catalog sells, instantiated per tenant
  under the refinement contract — introduces NOTHING here: it travels as a
  sealed feature package whose `[feature …]` document's Tier-1 content address
  is exactly the `of=` pin an instance binding names. The package's own
  subtree hash is a different value and is never the pin (RULED: 1161-Q1a);
  a catalog indexes each package by its feature document's address, so a
  serving host resolves an instance's implementation from its pin without
  the binding naming the package. Instantiation semantics, the refinement contract
  (rename/add/tighten/select; repurpose and loosen refuse), and the re-bless
  discipline are the grammar-composition spec's §4.3 (#866).
- **Identity (two-tier, exactly the store/code-identity model):**
  - **Tier-1** — the subtree root hash: the *exact artifact*. Installs pin Tier-1.
  - **Tier-2** — code identity (`code-identity.md`) of the defs inside `<feature>.cx`:
    semantic identity that survives reformatting; used for dedup and equivalence
    queries, never for trust decisions.
- **Version:** a store **alias** (`store.md` §6.2) `<feature>@<semver> → tier-1-hash`.
  A version is a *name for a hash*; the hash is the truth. Re-pointing a released
  version alias is forbidden by market policy (§5) — a new artifact is a new version.
- **A composite feature packages like a base feature** (composition is closed under
  feature); its manifest declares its `uses` set as dependencies (§2).

### §1.1. Package kinds — not everything is a feature

The sealing/identity/signing/distribution machinery above is **content-agnostic**: it
seals a directory. The **kind** of what's inside determines only which *gate* runs at
install:

| `kind` | Unit | Contains | Install gate |
|---|---|---|---|
| **feature** | the XAP composition unit | the layers of §1: spec (grammar), impl, fixtures, assets | verify (§3) + **compose-gate W1–W6** + `needs` consent |
| **library** | plain CX code — modules/defs with **no grammar and no governance surface** (a wire-protocol codec, a spreadsheet writer, geodesy math) | modules + fixtures + docs | verify (§3) + **module-surface check** (exported defs present, Tier-2 identities as declared) |
| **client** | a medium materializer app (a separate project by N-CLIENT-2) | `client.cxd ⊢ client.cxs` + renderer impl | verify (§3) + client-spec validation |
| **vocabulary** | a declared key vocabulary — the `(name, type, meaning)` of the shared rulers features join over ([composition spec](xap_grammar_composition.md) §4.14; RULED: STREAM-1, cx-private#1199) | exactly one `<name>.vocab.cxd ⊢ vocabulary.cxs` | verify (§3) + **vocabulary validity** (§4.14 item 7) + the manifest's `[keys]` listing equals the document's `(name, type)` pairs; no `needs`, no `exports`, no grants — a vocabulary holds no authority |

One substrate, per-kind gates — a library never meets the compose gate (nothing to
compose), a feature never skips it.

**Two dependency planes, never blurred:**

- **grammar plane** — feature `uses` feature (composition; W-gate territory; changes
  what a principal can *say*).
- **code plane** — any package `requires` a **library** package (implementation;
  hash-pinned, resolved at load/build; changes what the code *calls*). Features
  require libraries (a gateway adapter requires its wire-protocol codec);
  libraries require libraries; **a library never `uses` a feature** (code does not
  depend on grammar).

> **N-DIST-2 (libraries carry no authority).** Grants attach to features and
> principals at the PEP — never to library code. A feature's `needs` block covers its
> **entire code closure**: library code executes under the requiring feature's
> authority, and a dependency can neither hold nor request capabilities of its own.
> Authority cannot be smuggled through the code plane.

Tier-2 code identity earns its keep on the code plane: two library releases whose defs
normalize identically are semantically the same code (dedup, equivalence queries,
"did this update actually change anything I call?"), while trust stays strictly Tier-1
+ signature.

**Dependency visibility is a query, not a tool to build.** Manifests are data, so the
full graph — features, their `uses`, their `requires`, the libraries' own `requires` —
is CXPath-queryable; the catalog serves it, `cx pkg graph` renders it, and the
hash-pinned `*.xap.cxd` together with the resolved `requires` closure is the lockfile
(one reproducible closure, §7, now spanning both planes).

### §1.2. The feature runtime contract — behavior travels with the feature

contract-revision: 2

**The revision, and who moves it (normative; RULED: 1272-a1).** `§1.2` is a
contract between a packaged feature and every host that runs it, and a package
in the field carries no other way to say which shape of that contract it was
built against. The integer above is that identifier. **N increments when a
module built against N-1 would fail against this tree** — nothing weaker. It is
not a release counter, not an edit counter, and not a quality signal: an
editorial change to this section that leaves every N-1 module working leaves N
alone. `pkg-seal` writes it into the manifest's `[compatibility]` block and the
install gate and the host boot check compare it (§2, §6.1) — so a bump refuses,
by name, exactly the packages a silent contract change would have broken at
runtime.

The history below **is** the compatibility log — the reason a package built
before N is refused is the row that raised it, and nothing else records it:

| N | the change that raised it |
|---|---|
| 1 | the original §1.2 surface: `readout` / `apply` / `simulate`, called with a bare store handle. |
| 2 | **#1210 HC-1** — every entry point takes the deployment context `$host` in its first position (`apply`: its third) instead of a bare store handle. A module written against N=1 calls store verbs on an element and fails at its first read. |

**The gate (normative).** `scripts/check_contract_revision.sh`, in
`TEST_TARGETS`, refuses any tree whose §1.2 normative body has moved without the
author saying which kind of move it was: the current row's `body=` fingerprint
below must match the section as it stands. Two acknowledgments are admissible
and both are visible in the diff — **bump N** and add a row (a breaking change),
or **re-pin the current row's fingerprint** (an editorial change that breaks no
module). The gate decides neither; it makes the choice explicit and refuses
silence. Re-pinning without reading the bump rule above is the one way to defeat
this, and it is a deliberate, reviewable line in a diff rather than an omission.
The same script checks that the revision compiled into the binary
(`vcx/xap/xap_contract_revision.v`, generated from this declaration —
derive, never re-type) equals the integer above.

body=sha2-256:aadaed39c3d5e8ab65aabe75782cc5de71f7cb3476da424efbd7457501b265b0

A feature's *behavior* ships inside its package as the `<feature>.cx` code entry
(the §1 layout), never inside the serving process. The module exports a
**conventional surface the deployment host (§6.3) calls** — this is what makes a
XAP's server generic and a feature's deployment a data change:

**The basename is load-bearing, and it is enforced (RULED: 1195-a,
`ledger/rulings_2026_09_07_contract_check_at_seal_and_boot_1195.md`).** The code
entry is the tree entry at exactly `<feature-name>.cx` — not "whichever `.cx`
entry the tree happens to carry". A package may legitimately carry more than one
`.cx` entry, and three independent readers already resolve the entry point by
that exact path: `pkg:` module resolution (§6.2), the install gate, and the host's
own acquisition. So a feature named `acme-party` whose module lives in `party.cx`
does not meet this contract, and the refusal happens at **every point that
assembles or enables the package** — `pkg-seal`, `pkg-install`, and host boot —
each with `CXER4884`, never later than the earliest one that holds both the tree
and the manifest. In particular a host REFUSES TO ENABLE such a feature: it does
not boot it and answer reads with an empty `[readout feature=…]` wrapper, which
is indistinguishable from a feature that correctly has nothing to show.

| Export | Required | Called |
|---|---|---|
| `readout ($host $t)` · `readout ($host $t $actor)` | **always** (every feature projects a read-model) | serves `GET /surface/<feature>`; feeds the push channel's change digest |
| `apply ($verb $intent $host)` | iff the feature's grammar declares any non-`observe` verb | **after** the runtime PEP admits the emit (§8.2 of the composition spec) — `$verb` is the qualified name ρ resolved; `$intent` is the **committed act itself**, the `[do 'ns/verb' [field value]…]` element the journal appended (same value, same Tier-1 address — fields read as children, `$intent/<field>`; RULED: #1260 CA-1, `ledger/rulings_2026_09_03_canonical_act_form_1260.md`); the committed journal event precedes the call |
| `simulate ($host $t $params)` | optional | the host's sim tick when the deployment runs a source in simulated mode; `$params` = the spec's `[simulation]` params overlaid with current config |

**What `apply` returns (normative; RULED: 1198-a, #1198).** A success is any
element that is not a refusal — the host acks `ok=true` and pushes the fresh
readout. A **refusal** is `[refused reason='…']`, optionally with `code=` and
`detail=`: acked `ok=false reason=<reason>` (the `code=`/`detail=` riding along
when supplied) and no state change. An `[err …]` value is a **failed** act:
acked `ok=false reason=apply-error code=<code> detail=<message>`, where a
`reason=` or `detail=` stands in for a missing `message=`. Any other element
that carries `reason=`, or is named like a refusal (`error`, `rejected`,
`denied`, `failed`, …), is a refusal the host does not recognise: acked
`ok=false reason=apply-error detail='unrecognised apply result [<name> …]:
<its words> — a refusal is [refused reason=…]'`. A reason a feature supplied
is never dropped silently, and an empty `code=''`/`detail=''` is never the
answer to a feature that gave a sentence.

**The deployment context `$host` (normative; RULED: #1210 HC-1,
`ledger/rulings_2026_09_04_host_context_1210.md`).** Every entry point above
receives, in its first position (`apply`: its third), ONE element that names the
deployment the feature runs in:

```
[host tenant='acme' [store <handle>] [journal <handle> stream='acts']]
```

- **`tenant=`** is the deployment's tenant — the tenant a feature acts under is
  the one the host hands it, *in the value*. A feature MUST NOT re-state it
  from its environment: tenancy never leaves the host's hands, and there is
  nothing to disagree with.
- **`[store …]`** carries the deployment's working store handle — the same
  capability-scoped handle this argument position held before, unchanged
  (`[$first $host/store]`). Nothing is re-opened inside a feature; every
  capability treatment of that handle applies verbatim.
- **`[journal …]`** carries the deployment's **bound act chain** — the journal
  handle the runtime itself commits admitted acts through, with `stream=`
  naming the bound stream — so a feature that folds folds the *tenant's own
  chain* (`journal.md`: `fold` / `since` / `head`) and appends to it, rather
  than opening a journal of its own. The child is **present exactly when the
  deployment declares a `[runtime [journal …]]` binding** (§6.3.1) — **at every
  tier** — and **ABSENT** — the `()` channel, never a foreign default — only
  when it declares none: a feature reads `$host/journal` and either folds or
  sees absence as a value (the presence test is `[$present …]` —
  `exists`/`count` ask content arity, `code.md`).

  **A served deployment's working store IS the store its act chain lives in;
  that is what makes `$host/journal` fold-capable at the served tier, and the
  host CHECKS it at boot** (normative; RULED: 1271-c2). An
  embedded binding hands the feature the handle the runtime already opened. A
  **served** binding (`xsp://`) keeps its chain in the fabric daemon, so the
  host instead **attaches** a journal to the deployment's own `[store]` handle
  (`journal.md` §3.1 `attach`; over a `cx-store+xsp://` store every §3 verb runs
  through the daemon's object model and the head rides its authoritative alias
  table, §6.1) — which is sound only if that store is the one holding the
  chain. It is not inferable: the daemon opens the chain at its own configured
  `store=`, a url that never travels on the wire, so an attach against the
  wrong store still succeeds and answers a **coherent-looking fold over a
  different chain** — strictly worse than absence, which a feature can at least
  test for. The host therefore reads the head the store answers for the
  deployment's tenant and stream, compares it with the head the bound fabric
  reports for the same stream, and **REFUSES THE BOOT on disagreement, naming
  both heads**. A fabric head of `0` is not a claim (an empty stream and a
  daemon predating the head attribute are indistinguishable) and never
  refuses.

- **`[fabric …]`** — at the embedded tier, the host context carries the
  fabric the host built on the deployment's own journal, the one the kit
  performs a `kind=bus` gateway bound to an embedded fabric over; a served
  binding hands none, its log living in the daemon
  (`xap_test.v`'s `test_connectors_context_hands_the_kit_the_embedded_fabric`;
  RULED: FABR-1).

The context is built **once at boot** and the same value reaches every call.
It grows by a child — the deployment's next resource is a child, not a new
parameter — so the contract surface's arity is stable: `readout`'s 2/3-arity
lens selection (below) is unaffected. **This replaced the bare store handle
these positions carried up to and including toolchain 0.17.0** (cutover, no
dual-accept: a feature built against the old contract receives an element
where it expects a store handle and fails at its first store call — no static
check can catch it, the arity is unchanged and a parameter's name is
irrelevant). A package's `compatibility` floor (§2) is what declares the
toolchain it validates against.

**The contract projects one command def per verb (RULED: #728 CK-3).** When
a feature package is loaded as a MODULE — `[?lib 'pkg:…']` in a program, or
a flow runner's `[env …]` (`flow.md` §4.1) — the loader defines, beside
`readout` and `apply`, one public command def per grammar verb: its
parameter list is the verb's `[intent]` list (composition spec §6.1), its
`[effects]` is `apply`'s declared `[effects]` (never widened, never hidden),
its `[idempotent]` / `[compensates …]` are the verb's `idempotent=` /
`compensates=` declarations, and its body is `apply` on the qualified verb.
Its `[requires …]` is `apply`'s declared `[requires …]`, carried the same way
(RULED: SEED-1), so a `[requires]` feature verb is decided at the flow PEP
against the run's recorded basis on the deployment host exactly as under
`cx flow serve` (`xap_test.v`'s `test_ck3_projection_carries_apply_requires`;
the flow host lane's `case-seed-granted`, `case-seed-ungranted`).
Each verb's `effect=` rides beside the projected defs in one private constant
of the generated module, never as a def clause, and both faces copy it onto
the verb's resolver row — `cx flow validate`/`run`/`serve` through the `pkg:`
import, the host through the rows of its composed grammar — so a pre-pivot
`effect=observe` verb owes no compensator on either face (`flow.md` §4.7),
while a def no feature projected carries none and stays an act (`xap_test.v`'s
`test_ck3_projection_records_each_verb_effect`; the flow host lane's
`case-pkg-observe`, `case-host-observe`; RULED: PIVOT-2).
The XAP host reaches the same `apply` after the PEP admits the verb, so a
grammar verb and a command def are ONE act with two faces, not two
declaration systems. This is what makes a **connector a feature** (RULED:
CK-1): its grammar is the external system's nouns and verbs, its `[source]`
`[gateway]` rows are the transports (CK-2), its `apply` delegates to the
`cx-connector` LIBRARY it `requires` (CK-5, under N-DIST-2), and a program
with no XAP host reaches its verbs through the projection. A feature never
depends on `flow` (CK-6).

**The actor-aware readout (per-principal lens).** A feature whose read-model
carries a per-principal confidentiality boundary declares the three-parameter
form: `$actor` is **exactly the request's resolved identity** — on an
auth-enabled host the proven §4.12 principal (the same value an admitted
intent commits as `actor=`), and the empty string on an auth-off host or an
unauthenticated `[public]` route. The feature composes its lens **as data**:
scoping happens where the fold happens, and the wire carries only what that
principal may see — client-side filtering of a full read-model is not a
control, and the two-parameter form remains the identity-blind contract for
features with no such boundary (arity selects the behavior; existing
two-parameter features are untouched). The **push channel renders lensed
readouts with the anonymous actor**: an SSE frame fans out to every `/stream`
subscriber, so the broadcast carries the feature's public subset only, and a
lensed client treats the named event as a change *signal* — it re-fetches
`GET /surface/<feature>` under its own possession proof for its view.

Everything else a feature carries stays **spec data, not code**: seeds, `[config]`
settings, `[devices]`, `[simulation]` parameters, `[source]` stacks, governance —
the host reads them generically from the sealed spec layer.

Normative rules:

- **Declaration.** A package whose content tree carries a `<name>.cx` code entry
  MUST declare its module surface in the manifest's `exports` block (§2) — for
  features exactly as for libraries: the listing is projected from the code at
  publish and re-verified at install. A tree with no code entry declares no
  `exports`. (Machine-checkable both ways; there is no half state.)
- **Authority.** `apply` runs only after the PEP admits the qualified emit, under
  the feature's granted slice — N-DIST-2 extends verbatim: the contract surface
  can neither hold nor request authority; it *receives* admitted work.
- **Closure.** The module's `[?lib]` imports resolve on the code plane (`requires`
  → `pkg:` references, §6.2) or within the package's own tree — never by reaching
  into the deployment's filesystem. The feature's `needs` covers this whole
  closure (§1.1).
- **Composites** are ordinary features here: a derived feature's `readout` joins
  the read-models its `needs` block declares it reads; deriving nouns from other
  features' stores is what `reads` consent is for.

---

## §2. The manifest — `package.cxd ⊢ package.cxs`

The fourth authoring document kind at the package boundary (draft schema in
[`xap_schemas/package.cxs`](../xap/xap_schemas/package.cxs)):

| Block | Kinds | Carries |
|---|---|---|
| identity | all | `kind` (feature \| library \| client \| vocabulary), `name`, `version`, Tier-1 `hash` of the sealed subtree (self-describing seal, computed not hand-written) |
| publisher | all | the **publisher DID** + display metadata |
| grammar summary | feature | the exported verbs/nouns/frames/keys **projected from the feature spec** — the listing *is* the grammar (never restated by hand; recomputed at publish, verified at install) |
| **exports** | library, feature (with a code entry) | the exported **module/def surface**, with Tier-2 code identities — the code listing, projected from the code like a feature's grammar is from its spec. For a feature this is the §1.2 runtime-contract surface; a tree carrying `<name>.cx` MUST declare it (and only then) |
| **keys** | vocabulary | the declared `(name, type)` pairs, `[keys [declared name=… type=…]+]`, **projected from the tree's `<name>.vocab.cxd` at seal** (a hand-authored listing is overwritten, like `hash=`) and re-compared at install; `[needs]` and `[exports]` on a vocabulary → `CXER4880` (composition spec §4.14; RULED: STREAM-1) |
| dependencies | feature | for composites: the `uses` set as `(feature-name, version-range, publisher-DID?)` — the **grammar plane** (§1.1) |
| **requires** | all | the **code plane** (§1.1): library packages this package's implementation needs, as `(name, version-range, publisher-DID?)`, hash-resolved into the closure. The range forms are §6.1's (`pkg-requires-closure`). `publisher=` is **enforced**: the resolved package must be signed by that DID; with none, by the requiring package's own publisher or one the caller accepts (§3) |
| **compatibility** | all (**written by seal**; read for a feature with a code entry) | `[compatibility contract-revision=N toolchain=X.Y.Z]` — the §1.2 feature-runtime-contract revision the package was validated against, and the toolchain that validated it. **Computed by `pkg-seal`, never honored from the draft** (a hand-authored floor is a claim about a validation its author did not perform; it is overwritten, like `hash=`). The install gate and host boot admit a **code-carrying** package only on **exact agreement**: a `contract-revision` **below** the host's refuses with `CXER4884` (the module calls the entry points with the wrong shape and would fail at its first read), and one **above** refuses identically (the host does not implement the surface the package was built against) — the refusal names both revisions and the **direction**, `direction=below|above`, so an operator knows whether to re-seal the package or upgrade the host (RULED: 1272-a3). A code-carrying package that declares no block, or no `contract-revision=`, refuses the same way — **absence is not a pass** (RULED: 1272-a1, 1272-a2). A package with no `<name>.cx` entry implements none of §1.2 and is not gated on it: that is what keeps a `kind=library` published under an earlier toolchain installable (`xap-dist-025`, whose manifest is baked into an immutable registry store). `toolchain` is informational — the **revision** is the comparison, because a contract change coincides with a release boundary only by luck. |
| **needs** | feature | the capability manifest: every grant the feature requires to function — nouns it reads across features, coordination channels it subscribes to, gateways/adapters it opens, its verbs' consequence ceiling — **covering its whole code closure** (N-DIST-2). Install-time consent = the principal granting exactly this set (§6); **a feature may not request at runtime what it did not declare here** (default-deny, N-TRUST-1). Libraries have no `needs` — they hold no authority |
| license-terms | all | reference to the terms under which entitlements (§5) are issued |
| signature | all | the publisher's signature over **the whole manifest** — every attribute and child except `[signature]` itself, so over `hash=` (the content) too (§3): `[signature alg=ed25519 covers=manifest key='<publisher DID>#<key id>' value=<hex>]` |

The `needs` block is the marketplace-safety keystone: composition governance
(N-COMPOSE-2, per-verb grants, the consequence axis) already bounds what a co-located
third-party feature can *do*; `needs` makes that bound **visible before install** and
consented to explicitly, instead of discovered grant-by-grant afterwards.

---

## §3. Trust — publisher identity, signing, attestation

Exactly the approved trust model applied at the package boundary
(`xap.md` §22.6.1 — the boundary is the *trust domain*, not the XAP):

- **Publisher = a DID.** Signing = an `ed25519` signature by a key in the publisher's
  DID document (`platform/did.md`, `vc.md` — already shipped, R9).
- **What is signed: the manifest, whole.** The signed message is the text
  `cx-pkg-sig-2:` followed by the store's canonical hash of the manifest **with its
  `[signature]` child removed**. That hash covers `name`, `version`, `kind`, the
  publisher DID, `requires`, `needs`, `exports`, `compatibility` and `hash=` — the
  content tree's Tier-1 hash — so one signature binds the content and everything the
  manifest says about it. A manifest changed in any of these after signing does not
  verify (`CXER4882`). The signature's `covers=manifest` names this form; a signature
  without it (the earlier form, over the `hash=` string alone) is **refused**
  (`CXER4882`) — there is no fallback, and such a package is re-signed (§6.1
  `pkg-publish`). `key=` names the signing key as `<publisher DID>#<key id>` and is
  checked: a key that is not the manifest's publisher's refuses (`CXER4882`).
- **Whose signature is accepted.** A manifest names its own publisher, so a valid
  signature alone says only "whoever wrote this manifest signed it". A package is
  accepted when its publisher is one **the consumer named**, in one of these ways:
  - the package is referenced **by manifest hash** (a `pkg:…#hash` reference, an
    installed deployment row, `pkg-verify STORE <hash>`) — the hash covers the
    publisher, so the pin is the statement;
  - the caller's **publisher pins** name it: `OPTS.publishers` on `pkg-verify` /
    `pkg-install` (`{<package name>: <DID>, …}`; the name `*` covers every name), the
    deployment document's `[publishers [publisher name=… did=…]+]` block for
    `pkg-install`, or — for the `pkg:` loader — the file `CX_PKG_PUBLISHERS` names
    (the same `[publishers …]` document);
  - it is a **required package**: its `[require]` row's `publisher=` (signed for by
    the requiring package), or with none, the requiring package's own publisher.

  A reference **by name** (`name@version`) with none of these is refused
  (`CXER4888`); a publisher other than the one named is refused (`CXER4888`, naming
  both). Trust never rests on the registry: a registry cannot make a package
  acceptable, only the consumer can.
- **Verification (fail-closed, in order):** (1) fetched content re-hashes to the
  manifest's `hash=`; (2) the signature verifies over the whole manifest against the
  publisher DID; (3) the publisher is an accepted one; (4) **every required package**
  resolves (§6.1) and passes this same chain, recursively — a package is not verified
  while one it requires is not; (5) required VCs (entitlement §5, attestations if
  policy demands them) verify. Any failure ⇒ a failure value carrying the failing
  package's name and code, and nothing is staged. `pkg-verify`, `pkg-install`,
  `pkg-requires-closure`, the `pkg:` loader (§6.2) and host boot (§6.3) run this one
  chain.
- **Attestations are VCs** issued *about* a package hash by third parties (a market's
  review, an auditor, an enterprise's internal approval): portable, offline-verifiable
  claims. A XAP's install policy MAY require attestation sets ("only features attested
  by our security team") — this is a local policy over VC verification, not new
  machinery.
- **Trust-domain rule at runtime is unchanged:** an installed third-party feature is a
  co-located foreign trust domain; its cross-feature reads/subscriptions present
  DID/VC at the one PEP exactly as `xap.md` §22.6.1 already requires. Distribution
  adds the *provenance* (who published these bytes); it does not touch the runtime
  authority model.
- **Offline-first:** every verification above is offline-verifiable (hash, signature,
  VC chain). An offline field deployment installs from a local store mirror with full trust checks
  and no phone-home — the same property the identity model already holds for sessions.

---

## §4. Distribution — the transport is the store

Distribution introduces **no transport of its own**:

- A **registry** is a CX store: packages are subtree objects, versions are aliases.
  Served actively over **`cx-store://`** (the store HTTP plane), or passively from any byte substrate
  the store already supports (`s3://`, `https://`, `file://`, …) — the full faceted
  substrate axis of `store.md` applies to feature distribution for free.
- **Fetch is by Tier-1 hash** (content-addressed ⇒ any mirror is as good as the
  origin; integrity is the hash check, not the channel). Aliases are consulted only to
  *discover* hashes; trust never rests on an alias.
- **Mirroring/vendoring** = store replication (`store.md` migrate/clone porcelain). An
  air-gapped or at-sea XAP vendors its feature set into a local store; installs and
  verifications proceed identically.
- A XAP project declares its **remotes** (named acquisition stores, ordered) in its
  `*.xap.cxd` deployment block — the store's named-remotes model, reused. (*Not*
  named "source": that word is already taken twice — a feature's adapter stack in
  `feature.cxs`, and the XAP-level shared data providers in real instances.)

### §4.1. A git repository is a registry

Because a registry is a store and the store has filesystem-style backends, **a git
repo containing a store layout is a complete registry** with zero new machinery:
consumers reach it as `file://` (clone/vendor) or `https://` (raw), packages inside
are content-addressed as always, and version aliases are committed index files. What
git adds is exactly what an *internal* registry wants:

- **publish-by-PR** — moving an alias is a reviewed commit; the publish gate is your
  code-review gate;
- **history as audit** — the repo log is a (non-hash-chained) record of every alias
  move, sufficient inside one trust domain;
- **access control** — repo permissions govern who may publish.

Trust does **not** weaken: integrity is still the Tier-1 hash + DID signature of each
package, never the transport or the repo host. What a git registry *cannot* do —
server-side search, entitlement issuance, commerce — is precisely what the later
stages add. Sign packages from day one even internally: it costs nothing and makes
every later stage a re-host, never a re-package.

### §4.2. Growth path — internal registry → market

Four stages; **artifacts, hashes, and signatures never change across them**:

| Stage | What | Adds |
|---|---|---|
| **0 — monorepo** | features as in-repo dirs, path refs (the reference instance today) | nothing — the floor |
| **1 — internal git registry** | sealed + signed packages in a store-layout repo (§4.1); publish by PR; consume by pin; vendor by clone | packaging discipline, review-gated publish, audit trail |
| **2 — served registry** | a `cx-store://` (the store HTTP plane) service over the **same** store — the git repo may remain origin-of-truth with the service as a head | server-side catalog search over grammar data (P1) |
| **3 — market** | the market XAP (§5) wraps the registry | entitlements (P2), commerce (P3), federation |

Each stage is a strict superset; graduating is re-hosting and wrapping, never
re-packaging. An organization can stop at any stage indefinitely — stage 1 is a
complete, trustworthy distribution system for one trust domain.

---

## §5. The market — a XAP, dogfooded

A **market** is not a platform bolted onto XAP; it is **a XAP** whose features are:

| Market feature | Grammar (sketch) |
|---|---|
| **catalog** | nouns: `package`, `release`, `publisher`, `attestation`; verbs: `publish` (act, gated on publisher DID), `yank` (act, attestation-issuing — §8), `search` (observe) |
| **entitlement** | nouns: `license`, `grant-record`; verbs: `issue-license` (act — issues the VC), `revoke-license` (act — issues a revocation), `verify` (observe) |
| **distribution** | the store service itself (`cx-store://` store HTTP endpoint) + mirror management verbs |

Consequences of "market = XAP", each load-bearing:

- **Auditability for free** — publishes, yanks, license issuances are committed
  intents in a hash-chained journal. A market's history is replayable evidence.
- **Discovery is grammar search.** Because a listing *is* the feature's grammar +
  requirements (structured data, §2), search is CXPath/query over grammars — "features
  with a verb that acts on nouns keyed by `mmsi`", "features whose requirements cover
  collision avoidance" — and an agent can compose **trial surfaces** from search
  results before any install (the grammar is enough to preview what could be said).
  Text search is the degenerate case, not the model.
- **Markets federate like XAPs** (`xap.md` §22.6.1). There is **no single central
  market** — the market is a *protocol* (this spec's shapes: package, manifest,
  entitlement VC, catalog grammar), so N markets compose into one discovery surface
  exactly as N XAPs compose into one experience. An enterprise-internal market and a
  public market blend on the same principal's surface.
- **Licenses are VCs** — an entitlement is an **attenuating delegation** from the
  publisher (or the market as the publisher's delegated issuer — an ordinary VC
  chain) to the acquiring principal, granting the right to **enable** the package,
  attenuable by the terms: seats, duration, tenant set, feature subset. Verified at
  install and at enable (offline-capable); recorded in the installing XAP's journal.
  Enforcement is the existing capability model — **the entitlement check is a PEP
  check**, not a DRM subsystem.
- **Payments/settlement sit below the entitlement seam** (§10 phases). The runtime
  sees exactly one artifact: the entitlement VC. How it came to be issued (purchase,
  subscription, enterprise agreement, gratis) is invisible above the seam — which is
  what keeps commerce swappable and the runtime honest.

### §5.1. Pricing models — every model is a VC shape

For-fee features add **no runtime machinery**. The enable-time check is always the
same PEP question — "does a verifying entitlement VC cover enabling this package for
this principal/tenant?" — and every commercial model is an **attenuation shape** of
the issued VC:

| Model | VC shape |
|---|---|
| **one-time / perpetual** | no expiry; bound to principal or tenant; attenuated to a **version range** (typically the purchased major, `1.x`). Updates within range verify against the same VC; a new major is a new purchase or an upgrade VC (which supersedes — market policy, invisible above the seam). |
| **subscription** | **short-lived VCs re-issued on a cadence** (the certificate-renewal pattern — preferred over long-lived VC + revocation polling, which reintroduces phone-home), with a declared **grace window** so an offline holder (a deployment mid-mission) keeps verifying through the term + grace. Lapse fails the *next* enable/verify point per the consuming XAP's policy; the running XAP is untouched (N-DIST-1 — lapse is contractual, surfaced by the composer, never mechanical seizure). |
| **per-seat** | an **org-level VC delegable into at most N principal-bound sub-VCs** — seat assignment *is* attenuating delegation (the §22.2 chain doing commercial work), performed by the org's admin, journaled at the org, offline-verifiable per seat. No seat-counting service; the delegation chain is the count. |
| **metered / usage** | the entitlement grants enable **plus a reporting obligation** in its terms; the consuming XAP's **hash-chained journal is the non-repudiable meter** (committed intents, attributable and replayable), settled post-hoc below the seam. |
| **trial / free tier** | a time-boxed and/or subset-attenuated **gratis VC**. Same machinery end to end; free is not a special case. |

> **Price is a market property, not a package property.** The manifest carries
> `license-terms` (under what terms entitlements may be issued), never a price: the
> same signed artifact can be paid in one market, free in another, and site-licensed
> in a third. Pricing lives in the catalog listing of each market that carries the
> package.

### §5.2. Payment processing — the `commerce` feature, rails as adapters

Settlement is a feature *of the market XAP*, structured like every other feature:

- **`commerce`** — nouns: `order`, `settlement`, `price`; verbs: `quote` (observe),
  `place-order` (act), `record-settlement` (act, gateway-fed). The
  order → settlement → `issue-license` choreography is **journaled intents inside the
  market XAP** — a market's commercial history is replayable evidence like everything
  else in it.
- **Payment providers are source adapters** behind the `commerce` feature — the same
  layered gateway seam features already use for data (`kind` not enum'd): a card
  processor, invoicing/PO flows, app-store settlement, crypto — each a gateway feeding
  the `settlement` noun. Swapping or adding a rail touches no grammar above the seam.
- **Compliance scope is confined by construction:** the consuming runtime never sees
  payment data at all, and within the market XAP the PCI/PSD2 surface is the payment
  adapter, not the catalog or entitlement features.
- **Refunds / chargebacks** — a settlement-reversal event triggers a **revocation VC**
  for the affected entitlement (§8 semantics apply: checked at the next verify point,
  contractual for running instances, journaled on arrival).

### §5.3. Packs & bundles — catalog objects, not features

A bundle is a **commercial grouping, not a semantic composition** — it MUST NOT be
modeled as a composite feature (composites join grammars; bundles join price tags).
Normatively:

- A **bundle** is a **catalog object**: a named, versioned **member set** — a
  **package pin** or an **instance binding** per member — with its own listing and
  terms. It lives in the market's catalog grammar; nothing about it exists at runtime.
- **One entitlement VC covers the set**, via the feature-subset attenuation already
  defined for licenses (§5). Enable-time check: package ∈ the VC's member set. Install
  remains strictly **per-package** (each member verifies and passes the compose-gate
  individually — bundling never bypasses W1–W6 or the `needs` consent).
- **Fixed vs. growing bundles are both VC shapes:** an *enumerated-members* VC
  entitles the set as purchased; a *bundle-reference* VC (bundle id + version bound)
  entitles the member set the referenced bundle version defines — "the suite as it
  grows" is a re-issuance policy on the reference form, per the terms.
- Adding/removing a member is a **new bundle version** at the catalog; whether existing
  licensees follow is a terms question, never a runtime one.

#### The bundle document

A bundle is authored and published as one `[bundle …]` document — the catalog object
itself, schema [`xap_schemas/bundle.cxs`](xap_schemas/bundle.cxs), validated by
`cx validate` like every other authored layer:

```
[bundle name=<name> version=<version>
 [license-terms ref=<terms>]
 [includes [include bundle=<name> version=<version>] …]
 [members  [member package=<name> versions=<range> publisher=<did>?]
           [member name=<instance> of=<archetype pin>] …]]
```

- A **member** is a **package pin** — `package=` + `versions=` + optional `publisher=`,
  `package.cxs`'s `[require]`/`[dependency]` spelling — or an **instance binding** —
  `name=` + `of=`, `instance.cxs`'s own two identifying attributes: the instance's
  feature name and the Tier-1 archetype pin it derives from. A member carries
  `package=` or `of=`, never both. Terms are `[license-terms ref=…]`, the manifest's
  block unchanged; a bundle carries no price (§5.1).
- **Nesting — a bundle MAY include bundles.** `[includes]` names bundle *versions*, and
  the member set a bundle **defines** is the **transitive closure** of its own
  `[members]` and the closure of every bundle it includes. Duplicates collapse on member
  identity (`package=`, or `name=` for an instance binding) and the closure is sorted by
  that identity, so one graph has one canonical value.
- **A cycle refuses.** `[$xap:bundle-members STORE BUNDLE-REF OPTS?]` (§6.1) computes the
  closure: an `[include]` cycle is `CXER4880` — the code a `requires` cycle already
  raises, because a document whose own closure does not terminate is structurally
  invalid — and an included bundle absent from the store is `CXER4886`. Neither rule is
  expressible in a `.cxs`: the clause vocabulary is closed and neither reachability nor a
  cycle is a local constraint, so the schema grades the **document** and the closure
  function grades the **graph**. **No code is added to any band for bundles.**
- **Derivation — the rule.** A tenant's **entitled member set is the closure of the
  bundles its entitlement VCs name.** An *enumerated-members* VC entitles the set **as
  purchased** — its own `[members]`, closed under nothing. A *bundle-reference* VC
  entitles **the closure the referenced bundle version defines**, includes and all.
  `[$xap:license-verify]`'s enable-time check reads that closure — package ∈ closure —
  which is what makes "members are dependencies, not line items" computable rather than a
  slogan: the growth policy of the reference form reaches a member that arrived through an
  include, and the enumerated form does not.
- **The installer check.** Under `OPTS.require-catalog` — the market's own listing rule,
  asked for the way `pkg-install` asks for `OPTS.require-entitlement` — every member
  **package pin** is additionally resolved against the store's catalog, and a member
  naming a package the catalog does not carry refuses `CXER4886`. Install remains
  strictly per-package either way: bundling bypasses nothing.

---

## §6. The lifecycle

```
author → validate → seal → sign → publish            (publisher side)
discover → acquire → verify → compose-gate → consent → enable   (consumer side)
update = new hash, explicit re-pin  ·  rollback = re-pin previous hash
yank / revoke = attestations, never remote reach-in   (§8)
```

Normative points per step:

1. **author/validate** — the authoring process unchanged; `cx validate` over the three
   layers + the manifest.
2. **seal** — store the subtree; compute Tier-1 hash; write it into the manifest;
   re-seal (the manifest names the hash of the content it seals — the manifest blob
   itself sits beside, not inside, the hashed content tree, exactly the git
   tag-object pattern).
3. **publish** — a committed `publish` intent in the market XAP: alias
   `<name>@<version> → manifest hash` (the tag-object pattern completed: the name
   resolves to the **manifest**, whose `hash=` pins the content tree — discovery
   goes name → manifest → content), signature + manifest recorded. Released
   aliases are immutable (re-pointing is a market-rule violation; consumers pin
   hashes anyway).
   **Schema lineage rides the publish (RULED: SEA-1).** When the store already
   holds a previous released version of the name, publish diffs the two content
   trees' schema entries (`*.cxs`, matched by tree path) and, for each changed
   schema, runs the `cx schema compat` classification
   ([`core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) §16.5): a **derivable** change derives
   its Lane-2 `[schema-lineage]` claim + upcaster mechanically; a
   **reinterpreting** change REFUSES the publish (`CXER4890`) with the
   classifier's specific missing-rule prompts — unless the package itself
   carries an **authored** claim covering exactly the detected old→new address
   pair (tree entries whose path ends `lineage.cx` — SEA-1d). The accepted
   claims (derived or authored) are stored beside the manifest as one lineage
   document, aliased **`<name>@<version>+lineage`**. An added schema file links
   nothing; a removed schema file publishes (feature pruning is legal — the
   install-time coverage gate below still guards any journal history it leaves
   behind). Additive changes therefore deploy silently; only a genuine
   reinterpretation stops the author, with the rule it is missing named.
4. **acquire/verify** — fetch by hash from any source; run §3 verification.
5. **compose-gate** — run **W1–W6** (`xap_grammar_composition.md`) over the target
   XAP's enabled set ∪ {candidate}. Conflicts are `[!compose-conflict]` values shown
   *before* anything is enabled. **Seamless integration is this gate**: a package that
   passes composes into the one grammar; a package that would collide, contradict a
   rule, or mis-register a frame/key never gets in half-way.
6. **consent/enable** — the principal (or an authorized role) reviews the `needs`
   block and issues the grants (local delegation for first-party; the feature's DID as
   grantee for third-party); the feature is added to the `*.xap.cxd` (pinned by hash);
   per-tenant workers recycle per the deployment model. Enabling **is** granting —
   there is no separate "installed but ungoverned" state.
7. **update** — a new release is a new hash; a XAP moves by explicit re-pin (agent-
   assisted: the composer can diff the two grammars — data! — and show exactly what
   changes in the one language before you move). N-COMPOSE-1 applies across updates:
   an update that would rebind existing utterances surfaces as ambiguity prompts, never
   silent change.
8. **rollback** — re-pin the previous hash. Journal + snapshot compatibility across
   feature versions follows the evolution rules of
   `schema_event_evolution.md` (stream 21 — the former `xap.md` §14.4
   citation resolved to no such rule, #716 item 3): a feature's events
   remain replayable; a downgraded feature MAY skip event kinds introduced
   by the newer version ONLY as the narrow downgrade exception, and every
   skip is COUNTED AND VISIBLE (tolerance is discovery-surfaces-only —
   never a silent drop).

**The `[fulfilment]` row — the deployment selects (normative; RULED: 1359-a).**
A **kit** is N `[feature …]` documents in one `[features]` block; their
`[verb]`s with their `[intent]`, `[reads]`/`[writes]`, consequences and
`[readout]`s ARE the contract, so a kit declares no new construct. A
**fulfilment** is an ordinary feature package (a connector is a feature,
RULED: #728 CK-2) whose `[feature …]` document carries one
`[fulfils feature=<kit feature> revision=<the kit document's Tier-1 address>]`
row per kit feature it implements (`xap_schemas/feature.cxs`). Which package
stands behind which contract is the DEPLOYMENT's decision, and it is written
as a `[fulfilment package=… features=…]` row inside the deployment document's
`[features]` block (`xap_schemas/xap.cxs`) — `features=` the space-separated
kit feature names this package stands behind, `*` every feature the package
declares it fulfils. The row has **the same two stages every `[feature]` row
has** (RULED: 1196-a), for the same reason:

- **stage 0 — AUTHORED.** A human writes `package=` + `features=` beside the
  `[feature]` rows, exactly as they write a `[feature]` row's `package=`. That
  document is complete and valid as it stands.
- **stage 1 — INSTALLED.** `[$xap:pkg-install]`'s enable step (step 6 above)
  merges `version=`, `manifest=` and `hash=` into the same row, preserving
  `package=` — a fulfilment is hash-pinned by install exactly as a
  `[feature package=]` row is, or it is not pinned at all — and `[$xap:host]`
  boots stage 1 only.

Selection is checked before anything boots. Three of the four checks are the
compose gate's — the claim exists at the kit document's revision, the verbs
cover the contract, one fulfilment per kit feature — and they and their codes
are [`xap_grammar_composition.md`](xap_grammar_composition.md) §4.3b. The
fourth is this document's, because it is a fact about a DEPLOYMENT rather than
about a set of feature documents: §6.3 step 1 below.

**Dispatch — the fulfilment runs headless behind the kit (normative;
RULED: 1359-a).** At runtime the KIT feature's verbs dispatch to the selected
fulfilment's §1.2 entry points — `readout`, `apply`, `simulate` — invoked
under the KIT feature's name and the KIT feature's grants, never the
fulfilment's. The UX projection, the tool-descriptor projection and every
agent read the KIT's verbs and never see the fulfilment: what stands behind
the contract is a deployment fact, not a fact any caller resolves against. A
re-pin to a different fulfilment is therefore the ordinary §6 step 7 update —
a new hash, an explicit re-pin, the compose gate re-run — and changes nothing
any face was written against.

### §6.1. Function surface & error codes (P0)

The lifecycle's toolchain face, on `cx-xap` (native reference
`vcx/code/stdlib_xap_dist.v`; the engine **composes** the shipped store / did /
vc / composition surfaces — §9 absence 8 is checkable because it introduces no
parallel primitive). `pkg-tree` and `pkg-sign` are pure; the rest are env-aware
(they touch a store and, at install, a runtime's authority store).

| Function | Signature → result |
|---|---|
| `[$xap:pkg-tree ENTRIES]` (pure) | `ENTRIES` = a sequence of `[entry path='…' CONTENT]` (CONTENT = one text/element payload per entry). Returns the canonical `[package-tree …]` content document — entries **sorted by path**, byte-stable under canonical form, so its store hash *is* the package's Tier-1 hash. Empty, duplicate, absolute, or `..`-traversing paths → `CXER4880`. |
| `[$xap:pkg-seal STORE TREE DRAFT]` | Validates `DRAFT` (kind-aware §2 structure: `kind`, `name`, `version`, `publisher.did` present; `needs` on a `kind=library` → `CXER4880`), **cross-checks a `kind=feature` draft against `TREE` — the §1.2 runtime contract, at the first moment both are in hand (`exports` declared with no `<name>.cx` entry, an `<name>.cx` entry with no `exports`, or a declared def absent from the packaged code, each → `CXER4884`; RULED: 1195-a). A library's module-surface check stays at the install gate.**, **projects a `kind=vocabulary` draft's `[keys]` listing from the tree's one `<name>.vocab.cxd` (absent, more than one, or invalid per composition spec §4.14 item 7 → `CXER4880`; RULED: STREAM-1, cx-private#1199)**, **writes `[compatibility contract-revision=N toolchain=X.Y.Z]` from the toolchain's own values, overwriting any hand-authored block (§2; RULED: 1272-a1) — before the contract check above, so seal grades the value it just wrote**, stores `TREE`, writes its Tier-1 hash into the manifest's `hash=`, stores the completed manifest **beside** the tree (tag-object pattern), and returns `[sealed hash=<tree> manifest=<manifest-hash>]`. |
| `[$xap:pkg-sign MANIFEST PRIVATE-KEY]` (pure) | Returns the manifest with its `[signature alg=ed25519 covers=manifest key='<publisher DID>#<key id>' value=…]` filled: an ed25519 signature **over the whole manifest** — the message `cx-pkg-sig-2:` + the canonical hash of the manifest without its `[signature]` child (§3). An existing `[signature]` is replaced. `PRIVATE-KEY` must be the key of the manifest's publisher DID: another key → `CXER4880` (nobody signs under a publisher they are not). An unsealed manifest (no `hash=`) → `CXER4880`. |
| `[$xap:pkg-publish STORE NAME VERSION MANIFEST-HASH]` | Sets alias `NAME@VERSION → MANIFEST-HASH` (§6.3 — the name resolves to the manifest; its `hash=` pins the content). Re-pointing an existing released alias to a *different* hash → `CXER4887`; re-publishing the identical hash is idempotent. **Re-signing** is the one admitted move: when the new manifest equals the one the alias names in everything but its `[signature]` child, the old one no longer verifies under §3 and the new one does, the alias moves to the new manifest — the artifact is the same, only its signature is renewed. A `#hash` pin or an installed deployment row made before the re-sign names the old manifest and refuses (`CXER4882`) until it is re-pinned or re-installed. A version of `NAME` whose publisher differs from the publisher of the versions of `NAME` already in `STORE` → `CXER4888` (a guard for an honest registry; it is not what a consumer's trust rests on — §3). **Schema-lineage stage (RULED: SEA-1, §6 step 3):** against the highest previously-released version of NAME, changed `*.cxs` tree entries (path-matched) classify via `core/schema.md` §16.5 — derivable changes derive their `[schema-lineage]` claim + upcaster into a lineage document stored beside the manifest and aliased `NAME@VERSION+lineage`; a reinterpreting change uncovered by an authored in-tree claim (`…lineage.cx`, endpoints matching) refuses `CXER4890` carrying the classifier's `[missing-rule …]` prompts. No previous version, or no schema deltas → the stage is a no-op. |
| `[$xap:pkg-fetch STORE REF]` | `REF` = a manifest Tier-1 hash or `name@version` alias (aliases are consulted only to discover hashes — trust never rests on one). Returns the manifest document. Missing alias/object → `CXER4886`. |
| `[$xap:pkg-verify STORE REF OPTS?]` | The §3 fail-closed chain, in order: (1) the manifest's pinned content tree loads (absent → `CXER4886`) and **re-hashes to `hash=`** (divergent → `CXER4881`; unreachable through an honest content-addressed store — it guards dishonest mirrors, behind the store's own `CXER1120`); (2) the signature verifies **over the whole manifest** against the **publisher DID** (unsigned, non-verifying, a manifest changed after signing, the earlier `hash=`-only form, or a `key=` that is not the publisher's → `CXER4882`); (3) the publisher is one the caller accepts (§3): `REF` is a manifest hash, or `OPTS.publishers` names it — a `name@version` reference with no accepted publisher, or a publisher other than the one named → `CXER4888`; (4) every `[require]` resolves (`pkg-requires-closure`) and passes this chain itself, recursively — a failing required package fails the package with the dependency's own code and `library=` naming it; (5) every VC in `OPTS.attestations` (+ entitlements, P2) verifies (else `CXER4883`; `OPTS.now` pins the verification clock for determinism). Success returns `[package-verification status=ok name=… version=… kind=… hash=… publisher=…]`; every failure is the err value of its stage — nothing is staged on failure. |
| `[$xap:pkg-install XAP STORE REF OPTS?]` | `XAP` = the `[xap …]` deployment document, or a previous `[installed …]` report (chaining — the report carries the updated doc). The consumer pipeline (§6 steps 4–6), fail-closed at each stage: **fetch** → **verify** (full chain above) → **per-kind gate** — `feature`: W1–W6 over `XAP`'s enabled feature set ∪ {candidate} via `[$xap:compose]` (conflicts → `CXER4884` carrying the `[conflict …]` set), **plus** the exports-surface check whenever the tree carries a code entry (§1.2 — a `<name>.cx` with no `exports`, `exports` with no code entry, or a declared def absent from the code each → `CXER4884`); `library`: exports-surface check (every `exports` def present in the tree's code; a declared computation-identity `identity=` claim — spelled `computes-as:<algo>:<hex>`, the [$cx:computation-id] token — must match the code's, recomputed via the same pure relation — else `CXER4884`); `client`: `client.cxd` structural validation; `vocabulary`: the tree carries exactly one `<name>.vocab.cxd`, valid per composition spec §4.14 item 7, whose `(name, type)` pairs equal the manifest's `[keys]` listing (else `CXER4884`) → **journal-coverage gate (RULED: SEA-1)** — when `OPTS.journal` names the installing deployment's open journal handle, the L151 coverage pre-flight runs as a pure query over (declared `schema=` addresses in the journal) × (the package's lineage graph: every `NAME@*+lineage` document in the store, plus `OPTS.lineage` claims): each in-scope address (SEA-1e: one appearing in the package's history — a published version's schema content-hash, a lineage-claim endpoint, or a current address; a current address being the content-hash of a `*.cxs` entry in the candidate's tree) must be current or admit the unique lineage path to a current address, else the install refuses `CXER4891` naming every uncovered address and its entry count; entries declaring no schema are out of scope; without `OPTS.journal` there is no history to check and the gate is vacuous (deployments that carry journals supply them) → **consent = grants** — with `OPTS.runtime` + `OPTS.grantee`, issue **exactly** the manifest's `needs` set as delegations into the runtime's authority store (enabling *is* granting; a library has no `needs` and receives no grants — N-DIST-2) → **enable**: returns the updated `XAP` deployment document with the package pinned by hash under `[features]`/`[libraries]`/`[vocabularies]` (a `[vocabularies]` section the author wrote keeps its `policy=`) and the `requires` closure resolved hash-pinned beneath it (the §7 lockfile view). |
| `[$xap:pkg-requires-closure STORE MANIFEST OPTS?]` | Resolves the code plane transitively: each `requires` entry → the store's best published version in range → its manifest, **verified by the §3 chain** (content re-hash, signature, publisher: the row's `publisher=`, else the requiring package's publisher, else `OPTS.publishers`) → recurse. Nothing is pinned that has not verified. **A range** (`versions=`) is one of: an exact version (`1.2.0`); `M.x` (any version whose first number is M); `M.N.x`; `*` or absent (any). The best version is the highest in range, numbers compared segment by segment, a pre-release (`1.2.0-rc.1`) below its release. `[$xap:license-issue]`'s `versions` reads the same forms through the same function. Returns the closure as a sorted sequence of `[pin library=… version=… manifest=… hash=…]`. No published version in range → `CXER4886` naming the range; any other spelling of a range → `CXER4880` (it is never looked up as an alias); a required package failing verification → its own code (`CXER4881` / `4882` / `4888`); a dependency cycle → `CXER4880`. `OPTS?` is an optional third argument carrying `publishers`. |
| `[$xap:pkg-catalog STORE OPTS?]` | Discovery over any store, composing only the store's own surfaces (§9): on a store holding **aliases** (a local/file registry) the alias table is authoritative; on a **served** `cx-store://` handle (no alias verbs on the wire) discovery falls back to **CXPath query pushdown** — `//publisher` matches every manifest server-side, each result carrying its manifest hash. Returns a name@version-sorted `[catalog [package name=… version=… kind=… manifest=… hash=… publisher=… [verbs …]? [exports …]?]*]`. `OPTS`: `term` (substring over name + verb/noun/def names), `name`/`version` (exact). Discovery is never trust: install/verify re-run the full §3 chain on whatever discovery surfaced. This is the stage-2 catalog seed (§4.2): the same function serves locally and over the wire, so graduating the registry to a served head changes no consumer code. |

| `[$xap:license-issue ISSUER-DID ISSUER-KEY SUBJECT-DID TERMS]` (pure) | Issues an **entitlement VC** (§5/§5.1): an ordinary VC whose claim is a §22.2 `[delegation [capabilities [enable]] [over pkg:…] [entitlement …]]`. `TERMS`: `package`/`bundle`, `versions` (range attenuation: exact, `M.x`, `M.N.x`, `*` — the forms of `pkg-requires-closure`), `kind`, `expires` + `grace-until` (subscription), `seats` (org credential) / `seat` + `parent` (per-seat sub-issuance — the embedded org VC makes each seat offline-verifiable; **the delegation chain is the count**), `members` (bundle member set). Composes `vc:issue`; missing package/bundle → `CXER4880`. |
| `[$xap:license-verify VC PACKAGE VERSION OPTS?]` | The enable-time check: (1) the VC verifies at `OPTS.now` — `expired` is still admitted while `now ≤ grace-until` (status `grace`; the offline-subscription window); (2) coverage holds — direct `package=` + version-in-range, or bundle `[members]` membership; (3) a seat credential's chain attenuates — the embedded org VC verifies, its subject is the seat issuer, `seat ≤ seats`, and the org entitlement covers the package. Success → `[entitlement-verification status=ok\|grace …]`; every failure is `CXER4883` with the failing stage. |
| `[$xap:bundle-members STORE BUNDLE-REF OPTS?]` — **lands with the bundle code phase (#1258); spec, `bundle.cxs` and the advisory fixtures are what this tree carries** | `BUNDLE-REF` = a bundle document's Tier-1 hash or a `name@version` alias. Resolves `[includes]` transitively through the store and returns the canonical `[members …]` **closure** (§5.3) — the bundle's own members plus every included bundle version's closure, duplicates collapsed on member identity (`package=`, or `name=` for an instance binding) and **sorted by it**, so one graph has one value. An `[include]` cycle → `CXER4880`; an included bundle absent from the store → `CXER4886`. `OPTS.require-catalog` additionally resolves every member **package pin** against the store's catalog — a pin naming a package the catalog does not carry → `CXER4886`. `[$xap:license-verify]`'s bundle-reference coverage check reads this closure, which is the derivation rule of §5.3 made computable. No code is added to any band. |

`pkg-verify` / `pkg-install` accept `OPTS.entitlement` (a license VC — verified
as stage 3.5 of the trust chain, fail-closed) and `OPTS.require-entitlement`
(the consuming XAP's install **policy**: absent VC → `CXER4883`). Price is a
market property: the same signed artifact installs gratis where no policy
demands a VC and under entitlement where one does — the artifact and its
verification are identical in both (§5.1, fixture §11.12).

**Error codes** (cx-xap band — registered `CXER4850–4879` after the
2026-08-05 xap.md §8 amendment (audit C5: the original `…–4949`
proposal yielded `4890–4949`); next free block after the composition
engine's `…4873`; fold into the approved registry at graduation):

| Code | Symbol | Raised when |
|---|---|---|
| `cx-err:CXER4880` | `E_XAP_PKG_INVALID` | manifest/tree structurally invalid: bad entry paths, kind-rule violations (`needs` on a library), draft missing identity fields, requires cycle |
| `cx-err:CXER4881` | `E_XAP_PKG_HASH_MISMATCH` | the pinned content does not re-hash to the manifest's Tier-1 `hash=` |
| `cx-err:CXER4882` | `E_XAP_PKG_SIG_INVALID` | the signature over the whole manifest fails against the publisher DID: unsigned, wrong key, wrong DID, a manifest changed in any field after signing, the earlier `hash=`-only signature form, or a `key=` that names a key that is not the publisher's |
| `cx-err:CXER4883` | `E_XAP_PKG_VC_INVALID` | a required VC (attestation; entitlement from P2) fails verification |
| `cx-err:CXER4884` | `E_XAP_PKG_GATE_REJECTED` | the per-kind install gate rejects — carries the gate's own values (the compose `[conflict]` set / the exports mismatch / **the §1.2 `contract-revision` floor: the package's revision, the host's, the direction of the mismatch, or the absence of the block on a code-carrying package** — `stage=contract-revision`, `direction=below|above`, RULED: 1272-a1, 1272-a3). The compatibility clause is a deliberate REUSE of this code, not a third meaning acquired quietly: the refusal happens *at* the per-kind install gate, so "the install gate rejected this package" stays one meaning with one more condition under it, and the `stage=` attribute distinguishes them. Contrast #1268, where reusing `CXER4867` was refused precisely because a type failure and an arity failure are different classes at the same point. `CXER4885` stays reserved-unallocated. |
| `cx-err:CXER4886` | `E_XAP_PKG_NOT_FOUND` | fetch/alias/closure target absent from the store |
| `cx-err:CXER4887` | `E_XAP_PKG_ALIAS_IMMUTABLE` | re-pointing a released `name@version` alias to a different hash |
| `cx-err:CXER4888` | `E_XAP_PKG_PIN_MISMATCH` | a pin the consumer holds is not met: a `pkg:` reference's `#hash` pin (or a lockfile pin supplied to the loader) does not match the resolved manifest (§6.2); **or the package's publisher is not the accepted one** (§3) — a reference by name with no publisher pin, a publisher other than the pinned one, a `[require publisher=]` not met, or (at `pkg-publish`) a new version of a name under another publisher |
| `cx-err:CXER4889` | `E_XAP_PKG_REGISTRY_UNBOUND` | a `pkg:` reference is resolved with no registry bound (§6.2) |
| `cx-err:CXER4890` | `E_XAP_PKG_SCHEMA_REINTERPRETS` | publish-time schema-lineage refusal (RULED: SEA-1): a changed schema entry classifies as reinterpreting (`core/schema.md` §16.5) and no authored in-tree claim covers the pair — carries the classifier's `[missing-rule …]` prompts |
| `cx-err:CXER4891` | `E_XAP_PKG_COVERAGE_GAP` | install-time journal-coverage refusal (RULED: SEA-1): a declared `schema=` address in the supplied journal, in scope of the package's lineage graph, admits no lineage path to a current schema — names every uncovered address and its entry count |

(`CXER4885` is reserved unallocated: partial-consent semantics are deliberately
absent in P0 — consent is the caller's decision to invoke `pkg-install` at all,
and a runtime request beyond `needs` is already the PEP's `CXER4850`, not a new
code.)

Conformance fixtures live at `conformance/xap/xap-dist.cxd` (authored
spec-first from §11's P0 subset).

### §6.2. Code-plane loading — `pkg:` module references

Code loads by pin the same way artifacts install by pin. `[?lib]` admits a fourth
resolver alongside file paths, registered names and `https://`:

```
[?lib 'pkg:<name>@<version>' as=n]                    # registry-resolved
[?lib 'pkg:<name>@<version>#<manifest-hash>' as=n]    # pinned
```

Resolution (eval-time, like every `[?lib]`):

1. **Registry binding.** The process's registry is bound by the `CX_REGISTRY`
   environment variable (a store URL — the same binding the publish tooling
   uses). Unbound → `CXER4889`. The store opens **read-only**; the load is
   gated by the `read` capability exactly like a file-path `[?lib]`.
2. **Fetch.** The bare form resolves `name@version` through the registry's alias
   table to the manifest (absent → `CXER4886`). The pinned form fetches the
   manifest **by `#hash` directly** — the alias table is never consulted, so a
   re-pointed or hostile registry cannot substitute code — then requires the
   manifest's `name`/`version` to match the reference (else `CXER4888`).
3. **Verify.** The full §3 fail-closed chain runs on every load — content
   re-hash (`CXER4881`), the publisher's signature over the whole manifest
   (`CXER4882`), the accepted publisher (`CXER4888`), and the same chain for
   every package the manifest `requires`. The pinned form is accepted by its
   pin. The bare form is accepted only when the file named by the
   `CX_PKG_PUBLISHERS` environment variable (a `[publishers [publisher name=…
   did=…]+]` document, bound like `CX_REGISTRY`) names the package's publisher;
   with no such file, or another publisher, the load refuses (`CXER4888`).
   There is no trust-the-registry mode.
4. **Load.** The module source is the verified tree's `<name>.cx` code entry
   (§1 layout; absent → `CXER4880`); it loads through the standard module
   loader — same two-pass semantics, same `scope=public` export rules, same
   cycle detection — with the reference string as the module name.

Deployment docs supply the pinned form: the host (§6.3) derives each feature's
`pkg:` reference from the `*.xap.cxd` row's pins, so a running XAP's code plane
is exactly its lockfile. Vendor-materialization (fetch → verify → write files →
`[?lib './…']`) remains valid — §4.1's vendoring is unchanged — but is no longer
required machinery; `pkg:` is the canonical path. Loading a FEATURE package
this way also yields its projected per-verb command defs (§1.2, RULED: #728
CK-3); a LIBRARY package yields its exports and nothing more.

### §6.3. The deployment host — a XAP server is data plus adapters

`[$xap:host XAP-DOC OPTS]` boots a complete XAP from its deployment document.
The host owns everything every XAP would otherwise re-implement:

1. **acquire** — open the deployment's store and the bound registry; for every
   pinned `[feature]` row: fetch by pin, run §3 verification (a pin/content
   mismatch refuses to boot — fail closed).
   **The fulfilment check (normative; RULED: 1359-a).** Beside those pin
   checks, and over the same read of `[features]`, the host checks the
   deployment's `[fulfilment]` rows against its `[feature]` rows: a feature
   that declares no `[source]`/runtime module of its own AND that no
   `[fulfilment]` row stands behind refuses
   **`cx-err:CXER4906 E_XAP_FEATURE_UNFULFILLED`**, naming every such feature —
   report-every, never the first. A contract nobody fulfils never boots.
   This check lives here rather than at the compose gate because it is a fact
   about a DEPLOYMENT: `[$xap:compose]` receives ordinary feature documents and
   cannot see a selection that was never made. Its three compose-time siblings
   — the claim exists at the kit document's revision, the verbs cover the
   contract, one fulfilment per kit feature — are
   [`xap_grammar_composition.md`](xap_grammar_composition.md) §4.3b, run at
   step 2 below: the host hands the `[features]` element it read here to
   `[$xap:compose]` as its optional `{selection: …}` argument (RULED: 1359-b),
   so both halves of the check read the same block once.
2. **compose** — `[$xap:compose]` over the sealed spec layers (W1–W6 at load);
   **declared key vocabularies (normative; RULED: STREAM-1, cx-private#1199)** —
   every `[vocabularies [vocabulary name= version= manifest= hash=]]` row is
   acquired through the step-1 chain (fetch by pin, cross-check, §3 verify, pull
   the tree's `<name>.vocab.cxd`) and the documents are handed to compose as
   `{vocabularies: …, policy: <the section's policy=>}`, so §4.14's opt-in is
   the deployment's installed vocabularies and nothing else; an AUTHORED row
   (no pins) refuses `CXER4880` exactly as an authored `[feature]` row does;
   the composed grammar is stored (alias `grammar`) and attached via
   `[$xap:run {grammar: …}]` — ρ + N-COMPOSE-2 exactly per the composition
   spec's runtime integration — together with the document's **runtime
   bindings** (§6.3.1). The sealed spec layers include the SELECTED
   FULFILMENTS' (normative; RULED: 1359-a): the host acquires every
   `[fulfilment]` row through the identical step-1 chain a `[feature]` row
   takes — fetch by pin, cross-check the manifest, run the §3 verification,
   pull the spec layer — and hands their documents to `[$xap:compose]` beside
   the contracts', because §4.3b's three checks read a fulfilment's `[fulfils]`
   claim and its verbs and can read neither from a document compose was never
   given. What stands behind a contract is therefore verified to exactly the
   depth the contract is. A document the selection bound as a fulfilment
   contributes that claim and never its own vocabulary: the composed grammar
   carries the KIT's verbs alone, which is what makes the dispatch paragraph of
   §6 true of every projection.
3. **govern** — translate the deployment's `[roles]` (rank-ordered) and each
   spec's `[governance]` grants, plus `[agents]` capabilities and
   autonomy-envelope allows, into runtime dials. Actor resolution is an OPTS
   hook (`resolve-actor`: request + the posted act, or its `[event …]` wire
   envelope → actor id), defaulting to the envelope's claimed `actor=` on an
   auth-off host; on an auth-enabled host the proven principal commits and a
   claim that differs from it is refused (§4.12 / identity model §4.8); auth
   schemes stay deployment adapters.
4. **load** — resolve each feature's `pkg:` reference (§6.2) and register its
   §1.2 contract surface, keyed by the composed grammar's qualified verbs.
   **The feature→package map (normative; RULED: FDISP-1).** The host builds,
   here, a map from every feature each pinned package declares — each
   `*.feature.cxd` document its tree carries — to the package that carries
   it, and a verb reaches the §1.2 module of the package carrying its
   feature, registered under the feature's name, whatever the package is
   called, so a package may carry several features and each is dispatched,
   while a grant naming a verb of a feature no package declares refuses the
   boot `CXER4906`, every such row listed (`xap_fulfilment_test.v`'s
   `test_xap_host_dispatches_a_verb_through_the_feature_package_map`; the
   order-pipeline scenario, published under its package name).
   Build the **deployment context `$host`** (§1.2; RULED: #1210 HC-1) ONCE
   here, from the deployment's tenant, the OPTS working store, and the journal
   the `[runtime [journal …]]` binding opened at step 2 — the same handles,
   nothing re-opened — and hand that same value to every contract call below.
   **Per-feature network reach (RULED: #728 CK-10).** Every invocation of a
   feature's `apply` and of its ingest runs inside `[?with-caps [deny net
   <host>]…]` where the denied set is the union of every host the deployment
   binds to any feature's gateway (CK-2) MINUS the hosts bound to this
   feature's own; a feature reaching another's host refuses `CXER0271`
   naming it, and a host bound to no feature is refused by the process grant,
   which stays the union. Computed at boot from the manifests' `needs
   [gateways]` and the deployment's bindings; re-computed on re-pin. A
   feature's hosts are read from its `[connector feature=F …]` row — every
   URL-valued attribute under it (`base-url=`, `url=`, `token-url=`,
   `endpoint=`, a network `fabric=`) with the scheme's default port when none
   is written, every `host=` with its row's `port=`, and the `token-url=` of
   each `[auth-provider]` row a gateway of F names by `auth=provider:<name>`;
   a host two features share is denied to neither. The narrowing is the
   CALLING THREAD's (`security.md` §3): the host serves concurrent requests,
   and one feature's call can neither shed nor leak its deny into a
   co-tenant's; a thread the call spawns carries it, and a `[sync]` source's
   timer is armed under its feature's reach, so every tick's ingest runs
   under it (cx-private#747; `xap_test.v` `test_747_*`). The resource form
   `[deny net "host:port"]` is grammar `[167]` and live (`security.md` §3,
   #1332; RULED: CK-10): the per-feature scoped deny IS the isolation between
   co-tenant features, so a deployment in which more than one feature binds a
   `net` gateway boots on that narrowing alone; there is no `[runtime
   [co-hosted true]]` opt-in and no boot refusal for co-tenancy (#1437, RULED:
   1437-a).
5. **serve** — the standard surface: `GET /grammar` (the composed projection),
   `GET /features` (from the grammar's provenance root), `GET /surface` +
   `GET /surface/<f>` (contract `readout` over `$host`), `POST /intent` — the body is
   the ACT in its one canonical form, `[do 'ns/verb' [field value]…]`
   (RULED: #1260 CA-1), bare or inside the wire envelope `[event actor=?
   focus=? [do …]]` whose attributes are envelope facts (the claimed actor,
   the ρ narrowing focus), never fields; ρ-resolve → runtime emit → PEP (the
   qualified act is journaled WHOLE, fields included) → contract `apply` over
   the committed `[do …]` and `$host`; refusals carry `unknown-verb` / `ambiguous` +
   candidates / the PEP denial / `intent-form-retired` (the retired
   `[intent verb= field=…]` attribute body, refused by name, never
   translated) — and `GET /stream` (per-feature push events on the readout
   change digest).
6. **extend** — OPTS registers what is genuinely deployment-specific:
   `routes:` closures for extra endpoints, `[worker …]` source/ingest loops,
   sim cadence. Adapters register onto the host; they never fork it.
   Adapter routes are consulted **before** the standard surface, so a
   deployment may *enrich* a standard route (e.g. a `/features` catalog with
   display titles) without forking; a route key ending in `/` matches by
   prefix (`history/` serves `/history/...`). Deployment workers that change
   read-models outside the intent path (source ingest, simulation ticks)
   push their features' fresh readouts through `[$xap:host-push RT FEATURE]`
   — the same named-event frame an admitted act pushes.

   The contract `apply` may **refuse** on the feature's own domain policy
   (value bounds, device state) by returning a `[refused reason=…]` value:
   the host acks `ok=false` with that reason. The PEP admitted the *verb*;
   the feature refused the *values* — two layers, both visible in the ack.

A XAP with no custom transport is therefore **zero server code**: deployment doc
+ published packages + a client. Deploying one more feature is: publish, add a
pinned row, re-pin, restart — the host recomposes, re-gates, re-loads.

#### §6.3.1. Runtime bindings — the durable plane is deployment DATA (normative; RULED: CO-9)

A hosted XAP's durable plane is declared in the **deployment document**, not in
the host's OPTS map. `[$xap:run]`'s `journal`, `sources`, `resolver` and
`log-reduce` options (`xap.md` §3.1) each decide something about *this
deployment* — where its history lives, what feeds it, how it surfaces, what it
keeps — and "zero server code" above is only true if those decisions are data.
The wiring layer is already where the composition spec puts the **deriver
principals** (`xap_grammar_composition.md` §4.2); these are the same layer, not
a new one.

The bindings ride a `[runtime]` block, **one child per run option, each child
named for its option key verbatim** — so the document and the opts map share one
vocabulary, and the host **compiles** the document's data into exactly the
values `[$xap:run]` accepts. There is **one validator**: the host turns
attributes into map keys and never re-checks a run-option shape.

```
[runtime
  [journal url='file:///var/acme/acts' stream=acts
           checkpoint='file:///var/acme/ckpt' checkpoint-every=512]
  [sources [source fabric='xsp://127.0.0.1:8447' stream=evidence
            verb=record group=acme-xap actor='role:operator'
            [fields [id 'event/@ref'] [note 'event/text']]]]
  [resolver [affinity component='orders/order-list' when='context[deadline]'
             class=:orders.urgent rank=1]]
  [log-reduce window=500 fn='orders:compact']]
```

- **`[journal …]`** — §3.1.1's binding map, attribute-for-attribute: `url=`
  (**required**), `stream=` (default `acts`), `checkpoint=` /
  `checkpoint-every=`, and — for an `xsp://` fabric — the client opts
  (`tenant=`/`did=`/`seed=`/…) the same section calls "the map's remaining
  keys". Without it a hosted XAP is in-process demo mode; with it the bound
  stream **is** the runtime's journal and restart is a re-fold.
- **`[sources [source …]]`** — §3.1.2's binding maps, one `[source]` row each
  (the singular-inside-plural shape `[features [feature …]]` and
  `[principals [role …]]` already use), attribute-for-attribute:
  `fabric=`/`stream=`/`verb=`/`group=`, optional `pattern=`/`actor=`, plus the
  fabric client opts. A `[sources]` block with no row is a **refusal**, never a
  silent no-op.

  **`[fields …]` is the one key that is not an attribute** (§3.1.2, RULED:
  1268-c1): the parameter mapping is a map of CXPaths, and
  attribute-for-attribute cannot carry one. The document spells it as a CHILD
  block of the row, `[fields [<parameter> '<CXPath>'] …]` — the same
  singular-rows shape one level down — and each row's content is the CXPath
  into the published event. It is **required** for a verb whose grammar
  declares a parameter list, and a `[fields]` block with no row is a refusal
  for the same reason an empty `[sources]` is. Without this spelling the
  deployment face could not express a key §3.1.2 requires, and no
  document-form deployment could bind a source to a verb that declares
  parameters.
- **`[resolver …]`** — the two resolver kinds that *are* data (§3.1, §3.6):
  `kind=scripted` (the default), and a rule set spelled as the `[affinity …]`
  rows `[$xap:resolver-default]` validates. A **closure** resolver is code, not
  deployment data, and stays on the direct `[$xap:run]` lane.
- **`[log-reduce window= fn=]`** — §3.1's `{window: N, fn: <pure reducer>}`.
  `fn=` names the reducer as data: a public def of a **pinned feature's** §1.2
  contract module, spelled `<feature>:<def>`, registered by step 4 above — so
  the compaction a deployment declares still travels inside a verified package.
  Because a binding may name a contract def, **step 4 runs before step 2's
  attach**.

**Beside the four run options, the block carries the deployment's own binding
rows** (RULED: SEC-1, XCO-4, XCO-5, KIT-4): rows that compile into no run option
and that the host reads at boot, before the socket binds.

- **`[secrets [provider …]]` and `[authz …]`** — the keystore's provider rows
  and the grants the resolve seam decides against (`secrets.md` §2, §3.2). The
  host opens the keystore from them ONCE, in the served profile, so an `env`
  provider refuses `CXER7005` at boot (`xap-dist-081`).
- **`[connectors [connector feature= …]]`** — `connector.md` §4.6's binding.
  Every row is opened for the host's tenant at boot and every refusal is listed
  on the first one's code (`xap-dist-082`); a block with no `[connector]` row
  refuses (`xap-dist-083`). `$host` then carries the installed feature
  documents as `[features …]`, this block as `[deployment name= [runtime …]]`
  and the opened `[keystore …]`, which `open` resolves through
  (`connector-351`). A `[connector]` row may carry a `[sync source=
  every=|cron=]` child; the host arms it at boot through `sched`'s `every` or
  `cron`, and each tick calls `sync:run` (RULED: SYNC-6, case
  sync-l55-006a). A bound feature's `kind=webhook` gateway is **mounted** on
  the host's own listener at its declared `path=` (composition.md S-29),
  beneath the row's `[gateway name= mount-prefix=]` when one is given: a push
  is read by the kit's `door-delivery`, admitted as one act
  `[do '<feature>/<verb>' DELIVERY]` through the feature's own `apply` (the
  `effect=act` verb whose `via=` names the gateway), and answered by
  `door-answer` (connector.md §3.10.10). The route is authenticated by the
  gateway's verification, never by the host's session; another method answers
  405. A webhook gateway with no such verb, a package with no `apply`, and a
  route equal to or beneath one the host already answers (its own surface, an
  adapter route, a flow `[on kind=webhook]` path, another mount) each refuse
  the boot as a listed binding refusal (RULED: STREAM-1; cx-private#1735;
  `test_host_mounts_a_kind_webhook_gateways_route`,
  `test_host_refuses_a_webhook_route_that_collides` in
  vcx/tests/xap_host_courier_test.v).
- **`[audit [journal url= durability= flush-interval-ms=]]`** — the
  deployment's audit sink journal of its own (RULED: AUDIT-FLUSH (a);
  cx-platform-xap#39). The host opens it at boot for its tenant, forwarding
  `durability` and `flush-interval-ms` to `journal:open` (`journal.md` §3.1;
  absent, `background` every 10 ms), and binds the `cx:audit` sink there, so
  the `connector.md` §4.4 record each outbound call writes is flushed as a group
  while the acts journal keeps its own durability: a process crash loses no
  acknowledged record, a power loss at most the last interval of audit records
  and never an act (`xap-dist-087`). With no `[audit]` row the sink is bound on
  the acts journal, as before (`xap-dist-088`). A level the store does not know
  refuses the boot `CXER1100` with no sink bound (`xap-dist-089`); the row names
  exactly one `[journal url=…]`, never the acts journal's url — two writers on
  one root (`xap-dist-090`, `E_XAP_HOST_BINDING_INVALID`).
- **`[trust-domains [domain '<did:web domain>'] …]`** — the did:web domains an
  initiator dials (XCO-4): a row that is no non-empty `[domain]` refuses at
  boot (`xap-dist-084`), and well-formed rows let the boot go on
  (`xap-dist-085`).
- **`[limits [limit …] …]`** — the deployment's inbound request limits
  (cx-platform-xap#22): serve's `limits:` as data, the same `[limit key= rate=
  per= burst= route=]` rows (`http.md` §14.4), enforced by the host's listener
  and, on a journal-bound runtime, journaled per refusal episode on the stream's
  `.limits` companion (`xap.md` §3.1). An empty block or a malformed row refuses
  the boot before anything binds (`E_XAP_HOST_BINDING_INVALID`), and `limits:`
  in the host's opts refuses as a misplaced binding
  (`test_a_hosted_xap_enforces_its_documents_limits`,
  `test_hosted_limits_refuse_an_empty_block_and_the_opts_spelling` in
  vcx/tests/xap_serve_limits_test.v). `share=<period>` (50ms..60s) on the
  block shares the buckets' consumption across the deployment's nodes on its
  journal stream's `.limits-share` companion, as serve's `limits-share:` does
  (`xap.md` §3.1; cx-platform-xap#27); it needs a `[runtime [journal …]]`
  binding, else the boot refuses (`E_XAP_HOST_BINDING_INVALID`), and the block
  takes no other attribute.

**Precedence (normative).** The document's `[principals [deriver …]]` rows,
when present, **supersede** an OPTS `derivers:` key entirely — they are not
merged. The composition spec §4.2 rule 1 places the deriver beside `[role]` and
`[agent]` precisely so that "run assembly reads ONE block to know every actor";
merging would make two. A superseded key is announced at boot — a dropped
binding is never silent. With no `[deriver]` rows the OPTS key forwards
unchanged (the direct-run parity path). The four `[runtime]` options have **no**
OPTS spelling on a hosted XAP: naming one in `[$xap:host]` opts **refuses** at
boot (`E_XAP_HOST_BINDING_MISPLACED`) rather than being accepted twice or
dropped once.

Every refusal in this section is **named and loud** at boot — an unknown
`[runtime]` child, a `[journal]` without `url=`, an empty `[sources]`, a
`kind=` the document cannot express, an `fn=` naming no loaded contract def.
A binding the host cannot honor end to end must never boot a XAP that silently
lacks it; that is the whole point of putting it in the document.

**Boot ordering (normative; RULED: CO-9).** A `[sources]` binding's
subscription **opens** at step 2, with the rest of run assembly, so that a bad
binding refuses at boot rather than at first delivery. It **consumes** nothing
until step 3's dials — and the `[host-auth]` map of §4.12, where present — are
wired. Opening and consuming are two moments, and the deployment's authority
sits between them: a pump that consumed earlier would meet a PEP that does not
yet hold the deployment's grants, and `xap.md` §3.1.2's deny path is
skip-and-ack. Every entry a bound stream already carries at boot therefore
meets exactly the PEP that every later entry meets.

A boot that **refuses** after run assembly consumes nothing at all. It never
received, therefore never acked, therefore the group's committed offset is
where that boot found it and every entry stays **redeliverable** to the next
boot — and the binding it will not serve is announced, like every other
refusal here. This is the whole in-window policy: a pre-arm entry is never
skipped-and-acked, and a live group is never wedged, because there is no
in-pump retry to wedge it.

**Source tiers — which bindings ingest LIVE (normative; RULED: CO-9).** A
`[source fabric=…]` row naming an `xsp://`/`xsps://` daemon is a **served-tier**
subscription and ingests live: entries published at any time, from any process,
arrive while the XAP runs. A row naming a **journal url** (`file://`, `mem://`,
…) is an **embedded-tier** subscription over this process's own journal handle,
and its reach is exactly that handle: it ingests every entry the bound stream
carries when this process opens it, **and it does not observe entries another
process appends afterwards** — the handle's view of the root is taken at open
and advanced only by this process's own writes. That is a property of the
substrate, not a gap in this surface, and it is not a defect to be fixed by
polling harder.

The reason is the durable substrate's **write discipline**. On a local root the
supported cross-process shape is **one writer plus read-only readers**
([`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) §3.3: `head` makes no freshness claim
"under a second writer — another process on a local root"; `head-fresh` is that
read-only reader's re-resolve). A `[source]` binding is **required** to carry
`group=`, because the runtime owns committed offsets
([`xap.md`](xap.md) §3.1.2) — so the binding writes into that same root and is
itself a **writer**. A producer in another process is therefore a *second*
writer, and two independent writers on one local root collide: the second
flush clobbers the first's segment, and the root stops opening at all. Live
cross-process delivery is consequently **not available on the embedded tier at
any price** — a reader taught to follow those appends would be following a
store that is being destroyed. `xsp://` is where cross-process publishing is
sound, because the `fabric-serve` daemon is the single sequencer for the
streams it mounts ([`fabric.md`](fabric.md) §10) and the single writer of their
root.

Both tiers are legitimate and neither is refused — an embedded source binding
is the ordinary shape for a single-process deployment, a fixture, or a replay.
But a deployment that declared one while expecting live cross-process ingest is
mis-wired in a way nothing else would reveal, so a hosted boot **announces the
tier of every non-`xsp://` source binding** it compiles, naming the stream, the
url, and the `xsp://` alternative. Consistent with this section's standing
rule, a binding this host will honor only within its tier says so at boot
rather than half-working in silence.

**Flow bindings — `[on …]`, `[courier …]` and `[docs …]` rows (normative; RULED: XAP-1a, XAP-1b, WF-29).** A deployment document may carry the rows a `[runner]` document carries (`flow.md` §4.23) as direct children of its root, spelled exactly as there, so a binding moves between `cx flow serve` and a deployment with no edit. The host serves `kind=schedule`, `kind=intent` and `kind=webhook`; a `kind=fold` row refuses at boot naming its landing (RULED: WF-36) and a `kind=file` row refuses at boot naming the reason — a deployment has no filesystem to watch. Rows are validated beside step 2's run assembly, before any pump consumes; an `[on …]` row with no `[runtime [journal …]]`, no `[courier every=]` or no `[docs url=]` refuses, as does a `start=` whose fetched bytes do not hash to it (RULED: WF-30), and a `path=` that collides with the standard surface, an OPTS route, a mounted gateway route or the reserved act path `/.cx/flow/act`. A pending timer whose run pinned a document the host does not hold is an `[orphan …]` row in the boot `[restore-report …]`, never dropped (`flow.md` §4.15).
Every such refusal is `CXER4965`, the binding row's own caller-fault code on both faces (`flow.md` §8, RULED: WF-33), taken before any socket binds (xap-dist-070 … xap-dist-079), and a `[courier …]` or `[docs …]` row with no `[on …]` row beside it refuses rather than ticking nothing (xap-dist-080). The `[authz principal=… capabilities=…]` row a `[runner]` document carries is carried the same way, as a direct child of the root (never the `[runtime [authz …]]` grants the keystore decides against), and the host seeds its runtime's authority store from it before the runner boots exactly as `cx flow serve` seeds its own — the principal as a root grant and the row's `capabilities=` beside it as a second delegation — so a binding row's `authority=cap:…` naming that delegation runs a `[requires]` feature verb to `:done` on the host as under `cx flow serve` (RULED: SEED-1; the flow host lane's `case-seed-granted`).

**The binding set is the document's rows plus the tenant's automations (normative; RULED: AA-5).** The host's binding set is the deployment document's `[on …]` rows plus the fold of the tenant's automation stream — each actor-stamped `[automation-published skeleton= flow= [answers …] [on …]]` entry the studio's automations plane appends ([`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) P0-130) binds its `[on …]` row to the flow served from `[docs]` by address until a later entry of that stream retires it, and a publish never rewrites the deployment document (xap-dist-086). The boot check counts that fold as bindings: a `[courier …]` or `[docs …]` row refuses only when neither the document nor the tenant's automation stream binds an `[on …]` row, so a tenant whose only bindings are its published automations boots (RULED: AA-9; xap-dist-080).

---

## §7. Reproducibility

The `*.xap.cxd` with hash-pinned features — and, through each manifest's `requires`,
the hash-resolved library closure beneath them (§1.1) — is a **complete, reproducible
closure** spanning both dependency planes: the
composed grammar is a deterministic function of the pinned set
(`xap_grammar_composition.md` §3.1), so **the composed grammar itself is
content-addressable** — two deployments with the same pins have bit-identical composed
grammars, and a grammar hash mismatch is proof of a supply-chain divergence. This is
the audit story: *what could be said, by whom, under which grants* is pinned, hashed,
and replayable end to end (pins → grammar → journal).

---

## §8. Retirement — yank & revocation, without reach-in

> **N-DIST-1 (no remote reach-in).** No market, publisher, or registry ever has
> authority *into* a running XAP. Yanks and revocations are **attestations published
> at the market**; acting on them is the consuming principal's decision, surfaced by
> their own composer/agent. Authority originates only from principals — distribution
> gets no exception to the trust model's root rule.

- **yank** — a market attestation (VC) that a release should no longer be adopted
  (defect, vulnerability, rights issue). Effects: catalog hides it from discovery;
  installers warn/fail-by-policy on new installs; **running XAPs are untouched** but
  their composers surface the yank with the stated reason.
- **license revocation** — a revocation VC. Checked at the next enable/verify point
  per the consuming XAP's policy; contractual, not mechanical, for already-running
  instances (the journal records the revocation's arrival either way).
- **publisher key rotation/compromise** — DID document rotation per `did.md`;
  attestations re-anchor trust for artifacts signed pre-rotation.

---

## §9. What this spec deliberately does not introduce

Each a checkable absence (§11 asserts them):

1. **No archive/package format** — a package is a store subtree object.
2. **No new transport** — `cx-store://` + the store's substrates.
3. **No new trust primitive** — DID/VC + §22.2 delegation; entitlement = VC;
   verification = PEP check.
4. **No central market** — the market is a protocol instance (a XAP); markets
   federate.
5. **No runtime kill-switch** — N-DIST-1.
6. **No second compose gate** — install runs the same W1–W6 as load and summon.
7. **No billing/DRM subsystem** — every pricing model is a VC attenuation shape
   (§5.1); payment rails are source adapters behind the market's `commerce` feature
   (§5.2); bundles are catalog objects (§5.3). The runtime's only commercial concept
   is the entitlement check at the PEP.
8. **No separate library package manager** — libraries ride the identical
   seal/sign/store/verify machinery (§1.1); only the install gate differs by kind.
9. **No registry server requirement** — a store-layout git repo is a complete
   stage-1 registry (§4.1); the store service is a graduation, not a floor.
10. **No first-party feature library in this repository** — this spec ships the
    MECHANISM. The standard feature set is authored and published elsewhere,
    under its own publisher DID, through exactly this machinery and with no
    privileged status: same per-kind install gate, same consent-as-grants, and
    no grants a third-party package would not get (N-DIST-2). The set is
    identified by that publisher DID and by nothing else — `kind` selects the
    install gate (§1.1) and never carries provenance. The register of concerns
    that are **platform** and therefore must NOT become features lives with
    that set, beside this list and for the same reason: it is the other half of
    "what this surface deliberately does not make you build". The three
    features under `market/` are §5's worked case — the market is a XAP,
    dogfooded — and are not members of that set.

---

## §10. Staged implementation (design complete; build order)

| Phase | Ships | Depends on |
|---|---|---|
| **P0 — package + local install** | kind-aware `package.cxs` (feature **and library**, §1.1), seal/verify (hash+sig), per-kind install gates, hash-pinned `*.xap.cxd` + `requires` closure, `file://`/local-store remotes incl. the git-registry convention (§4.1) | grammar-composition impl; store subtree (shipped); did/vc (shipped) |
| **P1 — registry + discovery** | catalog feature (publish/search over grammar data, bundle listings §5.3), named remote sources, mirroring/vendoring flows | P0; `cx-store://` service (shipped) |
| **P2 — entitlements** | entitlement feature (license VCs in all §5.1 shapes — perpetual/subscription/per-seat/metered/trial — incl. bundle coverage; issuance/verification at enable), attestation policies | P1 |
| **P3 — market federation + commerce seam** | multi-market blend on one surface; the `commerce` feature + payment-rail adapters below the entitlement seam (§5.2); yank/revocation/refund attestation flows end-to-end | P2; XAP federation runtime |
| **P4 — code plane + host** | the §1.2 feature runtime contract (feature `exports` + install-gate check), `pkg:` module references (§6.2), the deployment host (§6.3) — a XAP boots from its deployment doc + packages with zero bespoke server code | P0 (gates, pins); module loader; composition runtime (§8.2, shipped) |

Every phase ships whole (no stubs): P0 is a complete distribution system for
first-party/vendored use; each later phase adds a complete capability, not a scaffold.

---

## §11. Conformance fixtures (to author with P0 onward)

1. **Seal/verify** — round-trip: seal → mutate one byte → verify fails with the exact
   hash-mismatch value; unsigned / wrong-DID / bad-VC each fail with their own value.
2. **Compose-gate at install** — a package conflicting at W2 (key type mismatch) is
   rejected pre-enable with `[!compose-conflict]`; the XAP's enabled set is unchanged.
3. **Consent = grants** — enabling a third-party package wires exactly the `needs`
   set as DID-grantee capabilities; an undeclared runtime request is PEP-denied.
4. **Pin/rollback** — enable v2, roll back to v1 by re-pin; composed-grammar hash
   returns to the v1 value; journal replay clean across both.
5. **Alias immutability** — re-pointing a released alias is rejected by the catalog's
   own rules (a market-XAP fixture).
6. **Offline install** — full verify + install from a vendored local store with no
   network.
7. **N-DIST-1** — a yank attestation arrives; running XAP state is bit-unchanged;
   the composer surfaces the warning; new install of the yanked hash fails per policy.
8. **§9 absences** — greps/asserts that the implementation calls store/did/vc/PEP
   surfaces rather than shipping parallel ones (the no-new-primitive claims).
9. **Subscription lapse** — a lapsed (past term + grace) entitlement fails the next
   enable with the exact verification value; the running XAP's state is bit-unchanged
   (N-DIST-1); a within-grace offline verify succeeds with no network.
10. **Per-seat chain** — an org VC with `seats=N`: the N-th principal sub-delegation
    verifies; the N+1-th fails attenuation; each seat verifies offline.
11. **Bundle coverage** — one bundle VC: enabling a member package succeeds; a
    non-member from the same publisher is denied; every member still individually
    passes verify + compose-gate + `needs` consent (bundling bypasses nothing).
    **The bundle document (§5.3)** adds seven: a `[bundle …]` validates against
    `bundle.cxs` and its own `[members]` are its closure; a member that is an
    instance binding carries through that closure; an `[include]`'s members join
    it; an `[include]` cycle refuses `CXER4880`; a bundle-reference VC entitles a
    member that arrived through an include; an enumerated-members VC does **not**;
    and a member pin naming a package the catalog does not carry refuses
    `CXER4886` under `require-catalog`.
12. **Price is a market property** — the same signed package hash installs from a
    gratis market with no VC requirement and from a paid market only with one; the
    artifact and its verification are identical in both.
13. **Library round-trip** — a `kind=library` package (the in-tree `gtin` codec package is the reference
    case) seals/verifies/installs through the module-surface gate; it never meets the
    compose gate; a `needs` block in a library manifest fails validation.
14. **N-DIST-2** — library code invoked from a feature executes under exactly the
    requiring feature's grants: an act the feature lacks is PEP-denied identically
    whether emitted from feature code or its dependency's code.
15. **Git registry** — publish-by-commit to a store-layout repo; a consumer installs
    from the clone (`file://`) with full hash + signature verification and no service
    running; the same artifact later served over `cx-store://` verifies bit-identically
    (stage 1 → stage 2 is a re-host).
16. **Runtime-contract gate (§1.2)** — a feature package whose tree carries
    `<name>.cx` but whose manifest declares no `exports` (and the converse, and a
    declared def absent from the code) each fail with `CXER4884` at **every** point
    that assembles or enables a package — `pkg-seal`, `pkg-install`, and host boot
    (RULED: 1195-a) — and a package assembled WITHOUT `pkg-seal` still meets the
    install gate; a spec-only feature (no code entry, no `exports`) still installs
    and still boots.
17. **`pkg:` loading (§6.2)** — a published library loads via
    `[?lib 'pkg:<name>@<version>']` and its defs are callable; the `#hash` pinned
    form loads without consulting the alias table; a wrong `#hash` →
    `CXER4888`; unbound registry → `CXER4889`; a tampered tree → `CXER4881` at
    load. (The loader family needs a process-level registry binding, so it lives
    as engine-level tests beside the wire re-host test; the gate fixtures above
    stay in the conformance corpus.)
18. **Host boot (§6.3)** — a toy XAP (deployment doc + two published feature
    packages, one with a non-observe verb) boots through `[$xap:host]` alone:
    `/grammar` serves the composed projection, `/surface/<f>` renders each
    contract `readout`, an admitted `POST /intent` reaches `apply` with the
    qualified verb and a denied one never does, and a registered adapter route
    responds — with zero XAP-specific server code in the fixture.
19. **Publish-lineage (RULED: SEA-1)** — v2 of a feature changes a shipped
    schema additively: publish derives and stores the `[schema-lineage]` claim
    (alias `name@version+lineage`) and succeeds silently; a reinterpreting
    change (a type change) refuses `CXER4890` with the named missing rule; the
    same change plus an authored in-tree `…lineage.cx` claim covering the pair
    publishes.
20. **Install-coverage (RULED: SEA-1)** — a journal holding v1-declared events
    installs the v2 feature cleanly when the published lineage covers v1→v2;
    with the lineage absent, the install refuses `CXER4891` naming the
    uncovered address; without `OPTS.journal` the gate is vacuous.

---

## §12. Graduation path

01-new → 02-working once P0's fixture set runs against a real implementation
(spec-first: the fixtures above are authored from this spec's acceptance claims before
code). **Done 2026-07-06** — this document lives in 02-working with the full
implementation staircase behind it. Graduates to `spec/03-approved/xap/` as a modular
sibling (user G3 only), alongside `xap_grammar_composition.md`; on that pass `xap.md`
gains lexicon entries (**package** and its kinds — **feature package** / **library** /
**client package** —, **publisher**, **entitlement**, **attestation**, **market**,
**yank**, the two **dependency planes**) and invariants **N-DIST-1/N-DIST-2**, and
`package.cxs` graduates into the toolchain with the other schemas.

### Graduation checklist (staged for user G3 — status as of 2026-07-06)

| Item | Status | Evidence |
|---|---|---|
| §6.1 P0 surface implemented, gate enforced | ✅ | `conformance/xap/xap-dist.cxd` 001–024 (engine `vcx/code/stdlib_xap_dist.v`) |
| §11.1 seal/verify rejection lanes | ✅ | 002–011 |
| §11.2 compose-gate at install | ✅ | 019 |
| §11.3 consent = grants (exactly `needs`) | ✅ | 018; N-DIST-2 zero-grant lane 016 |
| §11.4 pin/rollback hash identity | ✅ | 020 |
| §11.5 alias immutability | ✅ | 014 (idempotent re-publish admitted) |
| §11.6 offline vendored install | ✅ | 024 |
| §11.8 §9-absence checks | ✅ | `scripts/check_xap_dist_absences.py` (make gate) |
| §11.9 subscription lapse + grace | ✅ | 031/032 |
| §11.10 per-seat delegation chain | ✅ | 033/034 |
| §11.11 bundle coverage (+ §5.3 reference form) | ✅ | 035/036/042/043 |
| §5.3 bundle DOCUMENT: nesting, closure, derivation rule | ◻ code phase | `xap_schemas/bundle.cxs` on this tree; fixtures 061–067 authored spec-first and `gate=advisory` until `[$xap:bundle-members]` lands (#1258) |
| §11.12 price is a market property | ✅ | 016/025 (gratis) vs 037/038 (entitled) — same artifact |
| §11.13 library round-trip (gtin reference) | ✅ | 016 + `packages/gtin/` corpus (packages suite) |
| §11.14 N-DIST-2 (libraries carry no authority) | ✅ | 005 (needs-on-library) + 016 (zero grants issued) |
| §11.15 git registry → served re-host | ✅ | 025 (stage 1, committed `registry/`) + `vcx/tests/xap_registry_serve_real_test.v` (stage 2, wire) |
| §4.1 registry realized + publish-by-PR | ✅ | `registry/` (store, keys, publish.cx, `make registry-publish`/`registry-serve`) |
| §5 market = a XAP (worked case) | ✅ | `market/` feature specs; 039–041 (compose, journaled choreography, N-COMPOSE-2 at `fulfil`) |
| §1.2 runtime contract + §11.16 gate lanes | ✅ | fixtures 046–049 (all four lanes at install, enforced; 046/047/049 assemble hand-sealed so the install gate is reached by construction) + 053–055 (the same lanes at `pkg-seal`) + `vcx/tests/xap_umbrella_test.v` (the refusal at host boot) |
| §6.2 `pkg:` loading + §11.17 lanes | ✅ | `vcx/tests/module_pkg_loader_test.v` (bare / pinned / cross-pin 4888 / unbound 4889 / absent 4886, black-box) |
| §6.3 deployment host + §11.18 boot fixture | ✅ engine | `vcx/tests/xap_host_real_test.v` (toy XAP from packages only: standard surface, PEP admit/deny, contract apply, adapter route); the reference-instance conversion = the first real consumer (in flight) |
| §5 federation | ✅ | 044 (two markets blend as data; installs verify at origin) |
| §11.7 yank end-to-end (attestation flow) | ◻ deferred | needs the market-XAP composer surface (P3 flow); yank VERB is in the catalog grammar (039), attestation VC machinery shipped (011) |
| lexicon cutover + `package.cxs` toolchain graduation | ◻ user G3 | the §10-listed reconciliation in `xap.md`, at approval time |

---

**References:** [`xap_grammar_composition.md`](../xap/xap_grammar_composition.md)
(the W-gate; composed-grammar determinism) ·
[`xap_authoring_process.md`](../xap/xap_authoring_process.md) (the packaged
layers) · [`../xap/xap.md`](../xap/xap.md) (trust model §22,
federation §22.6.1, marketplace ruling; N-TRUST-1) ·
[`../stdlib/store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) (subtree objects,
aliases, substrates, the store wire, named remotes) ·
[`../core/code-identity.md`](../core/code-identity.md) (Tier-2) ·
[`../stdlib/did.md`](../stdlib/did.md) /
[`vc.md`](../stdlib/vc.md) (identity, credentials, delegation).
