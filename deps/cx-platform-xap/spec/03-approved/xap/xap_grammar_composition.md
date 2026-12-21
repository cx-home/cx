# XAP — Grammar Composition (normative algebra)

**Status:** APPROVED — graduated 2026-08-20 by owner ruling SPR-1 (G3; ledger/rulings_2026_08_20_spec_tree_reshape.md). Prior status: 02-working (2026-07-04). Normative elevation of the composition model in [`xap_feature_composition_model.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/_archived/xap_feature_composition_model.md) (which remains the vocabulary + rationale companion). Destined to graduate as a sibling of the approved [`xap.md`](../xap/xap.md) under `spec/03-approved/xap/` (see the graduation section at the end). Companion schemas: [`xap_schemas/`](xap_schemas/) — `feature.cxs`, `xap.cxs`, `surface.cxs`, and the new `grammar.cxs` defined here.

**Purpose.** Define, at reimplementation grade, how the grammars of *n* features compose
into **one grammar** — the single interaction language a principal or agent speaks across
every feature enabled in a XAP. Pluggability ("a feature plugs in without refactoring")
and composability ("features join over shared frames/keys") are already design doctrine
in the composition model; this spec makes them **checkable**: composition either yields a
well-formed single grammar or a conflict **value** (never a crash, never silence), and a
set of invariants guarantees that plugging a feature in cannot silently change the
meaning of anything a principal could already say.

---

## §1. The object of composition

A **grammar** is the formalization of one feature (composition model §2):

```
G = (V, N, R, Φ, K)
```

| Component | Contains | Source in `feature.cxs` |
|---|---|---|
| **V** — verbs | intents with effect signature `(effect, scope, consequence)` + **parameter list** (§6.1) + `reads`/`writes` sets | `[verbs]` |
| **N** — nouns | the read-model: named nouns with typed fields; `derived` nouns carry a `[from …]` **source list** (§4.1); a noun MAY carry a `[views]` **view declaration** — what the query clauses may do over it (§4.5; RULED: VG-1) | `[nouns]` |
| **R** — rules | constraints, each tagged `kind ∈ {validity, mandate, exclusion, ordering, cardinality, dependency}` | `[rules]` |
| **Φ** — frame registrations | `(family ∈ {geo, time, value}, noun-field via)` pairs | `[frames]` |
| **K** — key registrations | `(key-name, noun-field via, from?)` triples — `from=` cites the declared vocabulary the key means (§4.14) | `[keys]` |

Requirements are the *source* of a grammar and governance grants are *attached to* a
grammar; neither is a component of it. Both are carried through composition unchanged
(§6, §7). The composed grammar carries the grants as its `[governance]`
attachment — `features=` naming every feature that declares a `[governance]`
block, one `[grant verb=<feature>/<verb> to=<role>]` row per grant, in canonical
order, absent when no feature declares governance — and `[$xap:grammar-hash]`
hashes the grammar WITHOUT it: an attachment changes what is enforced, never
which language the grammar is (RULED: STREAM-1, GAPS-1; cx-private#1814,
`xap-compose-gap1814-027`…`032`, enforced under `[$xap:run]` per
[`xap.md`](xap.md) §4.2).

**Everything here is data.** A grammar is the projection of a validated
`*.feature.cxd`; a composed grammar is a CX document (§8) — readable, diffable,
agent-manipulable like any other CX value.

---

## §2. Qualified names — the namespace rule

> **N-COMPOSE-0 (namespace).** Every verb and noun in a composed grammar is
> **fully qualified by its owning feature's name**: `<feature>/<verb>`,
> `<feature>/<noun>`. Feature names are unique within a XAP (precondition W1, §4).
> Therefore **verb/noun collisions cannot occur in a composed grammar** — they are
> excluded by construction, not detected and repaired.

This is the normative reading of the approved lexicon's vocabulary-as-namespace
principle (you reference *a feature's vocabulary* and its verbs belong to it —
`xap.md`, the Vocabulary lexicon entry). The bare (unqualified) form of a verb
remains speakable; its resolution is defined in §5.

### The separator is taken — a name on either side of it is ONE segment (normative; RULED: 1191-a)

`/` separates a feature from its member and nothing else, so **a feature name,
a verb name and a noun name each contain no `/`**. The reason is decidability:
`a/b/c` cannot be split into feature and member without already knowing the
feature set, and a composed grammar's names are read by tools that hold the
grammar and nothing else. `feature.cxs` refuses a slashed name by pattern, so
`cx validate` names it at authoring time; compose refuses a slashed FEATURE
name as a `:w1` conflict as well, because a `[feature]` value built by hand
never met the schema.

**Publisher qualification uses `.`** — `acme.store`, `acme.billing` — which
nothing in this algebra splits on. Feature names are a flat global namespace
(W1: unique within a XAP), so an ecosystem does need a convention; `/` was the
one an author reached for first, and it validated, composed and qualified its
members correctly before refusing every ordering rule at W4. That signal
arrived at the first rule rather than at the naming choice, which is why the
constraint is now stated here and checked in two places.

Frames and keys are deliberately **not** namespaced: they are the shared rulers owned
by no feature. Two features registering onto the key `product-id` or the frame `geo` is not
a collision — it is the *join seam*, the entire point of the machinery. What must
agree at a shared frame/key is checked by W2/W3 (§4).

---

## §3. The composition operator

```
compose : Grammar × Grammar → Grammar | [!compose-conflict …]
```

For features F₁ … Fₙ enabled in one XAP (the `[features]` list of the `*.xap.cxd`):

- **V(G) = ⋃ᵢ qualify(V(Fᵢ))** — disjoint union (N-COMPOSE-0).
- **N(G) = ⋃ᵢ qualify(N(Fᵢ))** — disjoint union.
- **R(G) = ⋃ᵢ scope(R(Fᵢ))** — each rule keeps its owning-feature scope. A rule may
  reference (a) its own feature's verbs/nouns, (b) frame/key predicates over the shared
  rulers, and (c) — for composite features only — the qualified verbs/nouns of the
  features in its `uses` set. A rule may **not** reach into an unrelated feature's
  grammar; cross-feature constraints are expressed over frames/keys or by authoring a
  composite. This is what keeps `independent` coupling genuinely independent.
- **Φ(G), K(G)** — merged by family / key-name. Multiple registrations onto one
  frame/key accumulate; they are how nouns become mutually comparable.

**Failure is a value.** If any well-formedness check (§4) fails, `compose` yields
`[!compose-conflict code=… at=… detail=…]` on the failure channel (SAP §1 — same
discipline as the approved cascade: a rejected intent is a value, not a crash). A XAP
with a conflicting feature set does not start degraded; it does not start, and says
exactly why.

### §3.1. Algebraic laws (normative, fixture-checked)

| Law | Statement |
|---|---|
| **commutativity** | `compose(A, B) ≡ compose(B, A)` — enable order never matters |
| **associativity** | `compose(A, compose(B, C)) ≡ compose(compose(A, B), C)` |
| **identity** | `compose(A, ∅) ≡ A` — the empty feature set is the unit of the operator. **∅ has no surface spelling, deliberately** (see below); this row states an algebraic property, and it is the one law in this table that is *not* fixture-checked, because it cannot be written down. |
| **idempotence** | `compose(A, A) ≡ A` at the grammar level (enabling the same feature twice in a `*.xap.cxd` is a W1 violation; the law governs the operator, not the wiring) |
| **closure** | the exported grammar of a **composite feature** is itself a `(V, N, R, Φ, K)`; composites compose like any base feature |

Equality `≡` is structural equality of the composed-grammar document under canonical
form (`core/canonical.md`) — set-semantics for the unions, so ordering is irrelevant.

**Why ∅ has no spelling (normative, and a deliberate trade).** Every candidate
spelling of the unit is indistinguishable from the accident that `CXER4874`
exists to catch. The zero-argument call is the obvious one, and it is exactly
what a XAP produces when its feature files were renamed, moved, or not yet
written — the shape an adopter meets first. A named `[feature]` contributing
nothing is not a unit either: it still joins the composed grammar's `[features]`
list and so moves the Tier-1 hash, and `feature.cxs` requires `[nouns]` to carry
at least one `[noun]`, so it cannot be written at all. That leaves no way to
name ∅ that is not also a way to compose nothing by mistake.

So the identity row states a property of the operator that the surface cannot
express, and we accept that cost knowingly: composing nothing has no use, while
*reporting* a composition of nothing as a pass has a large cost — the green is
load-bearing in the reader's mind and carries no information. The law's
practical content — that composition is a function of the feature SET, so
supplying no additional features changes nothing — remains fixture-checked by
the commutativity, n-ary order-independence and idempotence cases.
Because composition is a pure function of the feature set, the composed grammar is
**deterministic and content-addressable**: the same feature set always yields the same
composed-grammar document, hence the same Tier-1 hash. Distribution builds on this
(see the feature-distribution spec).

---

## §4. Compose-time well-formedness (the gate)

`compose` runs these checks; all violations are reported (not first-failure), each as a
`[!compose-conflict]` entry:

| # | Check | Rejects |
|---|---|---|
| **W1** | **feature-name validity** — all enabled feature names distinct, and each is a SINGLE SEGMENT (§2; RULED: 1191-a) | two features named `orders`; a feature named `pb/store` |
| **W2** | **key compatibility** — every registration onto one key name carries the same value type/shape | `product-id` registered as `::int` by one feature and `::string` by another |
| **W3** | **frame-registration validity** — each `via` names an existing field of the registering noun, typed to the family's coordinate type (`geo`: position; `time`: instant/interval; `value`: ordered scalar) | registering a `::string` name field onto the `geo` frame |
| **W4** | **rule consistency** — the statically decidable rule classes are checked pairwise over the merged rule set: a `mandate` and an `exclusion` may not cover the same (qualified verb, condition) pair; `ordering` rules may not form a cycle; `dependency` targets must exist in the composed grammar | feature A mandates what feature B excludes under the same condition; `A/x before B/y before A/x` |
| | *Structured targets.* A rule participates in W4's static checks by declaring machine-readable targets alongside its prose `statement`: `verb=` (the covered qualified verb), `when=` (the condition tag) for `mandate`/`exclusion`, `after=` for `ordering`, `requires=` for `dependency`, and — for `validity` rules — `nouns=` (space-separated noun names, §4.4: the floor/ceiling edge declaration; existence-checked as W5-class when declared). A prose-only rule is runtime-class (the envelope validator) and is not statically checked — declaring targets is what opts a rule into the compose-time gate. | |
| **W5** | **derived-reference existence** — every composite's `uses` entry, **every qualified noun reference in a derived noun's `[from …]`**, and every derived verb's constituent resolve to members of the composed grammar | a composite joining over a feature that is not enabled; `[from 'orders/order' 'nosuchfeature/nothing']` |
| **W6** | **utterance resolvability** — the resolution function ρ (§5) is total and deterministic over the composed grammar: every bare verb term yields exactly one qualified verb *or* a well-formed ambiguity value; never zero-or-crash | (structural — checked by construction of the bare-term index) |
| **W7** | **derived-noun write exclusivity** — no verb of the composed grammar declares `[writes]` onto a `derived=true` noun; a derived noun is **deriver-reserved** (§4.2). The sibling of the W5 `[from …]` existence check: W5 rules what a derived noun names, W7 rules who may fill it | `[verb name=raise-alert … [writes 'delayed-shipment/delay-alert']]` in any enabled feature or composite |
| **W8** | **view-declaration validity** (§4.5; RULED: VG-1, VG-3) — every `[views]` child names a field of ITS noun; a `[default-order]` field is also declared `[sort]`able; a `[facet]` and a `[group]` are over a scalar field, never a sub-noun; one field is declared at most once per role | `[views [sort field=pric]]` on a noun with no `pric`; `[default-order field=total]` with no `[sort field=total]`; `[facet field=lines]` or `[group field=lines]` where `lines` is typed as a sibling noun |
| **W9** | **cardinality-group validity** (§4.10; RULED: 1308-CG-1) — a `kind=cardinality` rule declares `nouns=` (one noun), `of=` (the group), `min=` and `max=`; every `of=` name is a field of that noun; `min ≤ max`; a field belongs to at most one group | `[rule kind=cardinality [statement …]]` with no `of=`/`min=`/`max=`; `of='email phon'` with no `phon` field; `min=2 max=1` |
| **W10** | **check validity** (§4.9a, §4.9b; RULED: 1308-CG-2, GE-0/GE-1) — a rule's `[check …]` predicate is pure under `code.md` §6.5.x; it reaches only §4.9b's module set; and a rule carrying one declares `nouns=` | `[check '[> [$time:now] 0]']`; a `[check]` on a rule with no `nouns=` |
| **W11** | **field-type resolution** (§4.6; RULED: 1308-CG-3) — every `[field type=T]` resolves: `T` is a member of the closed grammar scalar set, a SIBLING noun of the same feature, or a type named in the feature's `[types]`; a `[types]` declaration is a `core/schema.md` type declaration; a `[unit F]` clause on a named type names a field of every noun whose field carries that type | `[field name=total type=munny]` with no `munny` type declared; `[type money::decimal [unit currency]]` used by a noun with no `currency` field |
| **W12** | **transition validity** (§4.11; RULED: 1308-CG-4) — a verb's `[transition field=F from=… to=…]` names an enum-typed field of a noun the verb `[writes]`, and every `from`/`to` is a member of that enum | `[transition field=status from=':opne' to=':packed']`; a `[transition]` on a field the verb does not write |
| **W13** | **derived-noun fold validity** (§4.12, §4.9b; RULED: 1308-CG-5, GE-3) — a `[fold]` sits only on a `derived=true` noun; its comprehension's generator sources ⊆ the noun's `[from …]` set; it is pure; it reaches only §4.9b's module set; and every `[yield]` constructs the noun's own name carrying only its declared fields | `[fold]` scanning `'shipments/shipment'` on a noun whose `[from]` names only `'orders/order'`; a fold yielding `[row …]` on a noun named `by-region` |
| **W14** | **valid-time axis validity** (§4.7; RULED: 1308-CG-6) — an `axis=` field is `instant`-typed; `axis` is `valid-from` or `valid-to`; a noun declares at most one field per axis value, and declaring one of the pair without the other is a conflict | `[field name=note type=text axis=valid-from]`; two `[field … axis=valid-to]` on one noun |
| **W15** | **surface-declaration validity** (§4.8; RULED: 1308-CG-7) — `identity=` and `known-by=` each name a field of their own noun; at most one verb per feature carries `answers=law`, and it is an `observe` verb | `[noun name=order identity=oid]` with no `oid` field; `answers=law` on an `act` verb |
| **W16** | **key-meaning agreement** (§4.14; RULED: STREAM-1, cx-private#1199) — registrations onto one key name that CITE a vocabulary (`[key … from=pkg:…]`) cite the same one; and, when the composition is handed declared vocabularies (the opt-in), every citation resolves to a supplied vocabulary that declares the key, every registration's value type is the declared type, a key two supplied vocabularies declare is cited, and a key absent from every supplied vocabulary is a conflict under `policy: :fail` (a `:undeclared-key` note under the default `:warn`) | `order-id` cited `from=pkg:acme.keys` by one feature and `from=pkg:globex.keys` by another; `[key name=order-id via=oid from=pkg:acme.keys]` where the supplied `acme.keys` declares no `order-id`, or declares it `int` while `oid` is `text` |

#### §4.1 `[from …]` — the derived-noun source list (normative)

A `derived` noun declares what it is derived FROM as a list of **qualified noun
references**, one per string item:

```
[noun name=delay-alert derived=true
  [field name=order-id type=text]
  [from 'orders/order' 'shipments/shipment']]
```

- **One or more** entries; each is a single `<feature>/<noun>` reference
 (the §3 N-COMPOSE-0 qualified form). A `derived` noun with no `[from …]`,
 or with an empty one, is a W5 violation — a derived noun that says nothing
 about its source is exactly the unchecked free text this rule replaces.
- Each reference **MUST resolve to a noun of the composed grammar** (W5, §4).
 The check is fail-closed: an entry that is not a qualified noun of the
 composed grammar is a conflict, whatever it looks like. A whitespace-bearing
 string is therefore ONE (unresolvable) reference, not a separator-joined
 list — the shape is deliberately unambiguous rather than lenient.
- **Join semantics are UNSPECIFIED — production is not.** `[from …]` names
 the sources; it does not say how they are combined, and no join algebra is
 committed by this rule — describing HOW the sources combine stays ordinary
 CX inside the noun's **declared deriver** (§4.2), never a grammar
 construct. A derived noun's state route holds what its deriver emitted to
 it, not the result of an engine-evaluated join.

> **Why the references are checked even though the join is not.** `[from …]`
> is the only place a derived noun says what it is derived from. Leaving it as
> free text while `uses` and `constituents` beside it were strict meant the one
> part of a composite that describes its actual content was unvalidated — and a
> reader could reasonably take a passing gate as having covered it (#840). The
> reference is checkable without committing to a join semantics; those are
> separable, and only the first is settled here.

Note the shape differs from the sibling `[constituents 'a/b c/d']`, which is a
single space-separated payload. `[from …]` takes one reference per string item.

Rule kinds outside W4's static classes (`validity` and condition-dependent constraints)
remain **runtime** checks — they are exactly the envelope/validator machinery the
approved trust model already runs per intent (`xap.md` §21.6); composition adds no
second enforcement path.

**When the gate runs.** At XAP load (reading the `*.xap.cxd`), and again at any runtime
surfacing/enabling of a feature (the surfacing axis — summoning a feature into a running
XAP re-runs the gate against the extended set *before* wiring). Installing a distributed
feature runs the same gate at install time (feature-distribution spec) — one gate, three
call sites.

#### §4.2 Derivation semantics — the deriver as actor (normative; R8.1–R8.4)

A derived noun is **computed by a declared deriver**: a component bound in
the wiring layer (`*.xap.cxd ⊢ xap.cxs`, a `[deriver]` entry inside
`[principals]`) that reads the constituent streams, applies the derivation
in ordinary CX, and **emits the derived noun's events as an accountable
journal actor** (`actor: deriver:<name>`), through the runtime's ordinary
component binding and append path — never a bypass.

```
[principals
  [deriver name=detect produces='delayed-shipment/delay-alert'
           reads='orders/order shipments/shipment'
           package='./detect.cx'
           doc='Joins orders past their promise with undelivered shipments.']]
```

1. **The deriver is a principal.** It sits beside `[role]` and `[agent]`
   because it is the same kind of thing: an actor whose acts are
   attributable on the journal. Run assembly reads ONE block to know every
   actor. `produces=` names exactly one qualified `derived=true` noun of
   the composed grammar (an unresolvable or non-derived target is a
   load-time refusal); a grammar may bind at most one deriver per derived
   noun; `reads=` is the space-separated read set of rule 3 below.

   *"ONE block" is a precedence rule, not only a reading convenience*
   (RULED: CO-9): where a runtime also accepts deriver bindings as call
   options — a deployment host assembling its own `[$xap:run]` opts — a
   document carrying `[deriver]` rows **supersedes** that option outright
   rather than merging with it, because a merge would make two blocks. See
   `xap_feature_distribution_market.md` §6.3.1.
2. **Derived nouns are deriver-reserved (W7).** No grammar verb may
   declare `[writes]` onto a derived noun — the compose gate refuses
   (`:w7`). A manual override is modeled as a **source noun the deriver
   folds** (listed in `[from …]`), never as a write verb on the derived
   noun: the correction is then attributable input, and the derivation
   stays the only producer.
3. **`[from …]` is the read-authority envelope.** The deriver's read set
   MUST resolve within its noun's `[from …]` set — checked at run
   assembly. Provenance is not documentation; it is the bound on what the
   producer may consume. Reads by everyone else are unrestricted, as for
   any noun.
4. **A derived noun without a producer refuses at run assembly.** Assembly
   over a grammar whose `derived=true` nouns are not all bound to a
   deriver refuses with `cx-err:CXER4875`, naming **every** unproduced
   noun (not first-failure). A bound-but-dead deriver is the dynamic case
   and is *observable* rather than refusable — the deriver is a journal
   actor, so staleness is visible, and a projection renders it honestly
   (`available=false` + reason; the P0-99 posture). A derived noun's view
   is never silently empty-as-if-clear.
5. **No join algebra is committed.** The derivation body is ordinary CX
   inside the deriver. Engine-evaluated derivation, if it ever lands, is
   an OPTIMIZATION of this same contract: the engine becomes the bound
   deriver, events still land in the noun's stream under the same actor
   discipline, and nothing else changes.
6. **The #800 boundary.** The analytics campaign owns queries you **ask**
   (read-side: aggregates, pushdown, windows). This section owns nouns the
   composition **promises** (write-side: events in the noun's stream, from
   a named actor). A deriver MAY use the query machinery internally; the
   contracts never merge.

#### §4.3 Archetype instantiation and the refinement contract (normative; R8.5, R8.6, R8.10)

An **archetype** is an immutable, content-addressed `[feature …]` document —
someone else's product, distributed at the vendor cascade level (P0-13). An
**instance** is derived from it by a **binding document owned by the
deriving tenant**, resolved cascade-style (P0-14 nearest-wins; which binding
document is in force is deployment resolution, not new machinery). CX ships
the MECHANISM; third parties ship catalogs (standing owner ruling at #866's
filing).

```
[instance of='sha2-256:<hex of the archetype document>' name=product-review
  [rename field=attestation/subject label='Product']
  [add [field name=verified-buyer type=bool] on=attestation]
  [tighten verb=approve consequence=irreversible]
  [select [not-offered verb=revoke why='Reviews are withdrawn by support, not shoppers.']]]
```

`[$xap:instantiate ARCHETYPE BINDING]` is a **pure function** — archetype
document in, binding document in, the **effective `[feature …]` document**
out (or a refusal). Compose's contract is untouched: it receives ordinary
feature documents, however they were derived; instantiation is its own
content-addressable step (the `[$xap:compose]` purity precedent), so the
same (archetype, binding) pair yields the same effective document
everywhere, forever.

**Instantiation is CONTRACT-LEVEL by design (normative; RULED: AD-10, #1162).**
A binding refines a **contract**: it selects, narrows and renames what the
archetype already implements. **It does not carry code, and this vocabulary
has no slot for code** — `[rename]`, `[add]`, `[tighten]` and `[select]` are
declarations about a grammar, not implementations of one. Behaviour travels
with a feature as its `<feature>.cx` module and dispatch is by feature name
([`xap_feature_distribution_market.md`](xap_feature_distribution_market.md)
§1.2), so an instance is served by the **archetype's** module — the one its
`of=` pin resolves to (item 6 below).

The consequence an adopter meets, stated here rather than left to the
checker: **an `[add]`ed verb that no implementation can serve is admitted at
instantiation and refused at the surface.** `[add]` is one of the four
refinements, so the instance may still *declare* the verb; what may not
happen is a surface **offering** it, because that is the point at which the
declaration becomes a route a caller can reach. `cx xap check-surface`
reports it as `:unservable-verb` — *"a route offers a verb no `<feature>.cx`
module can serve"* (`vcx/cmd/xap_check_surface.v:49`). So the release valve
for genuinely new behaviour is **authoring your own feature and composing it
beside the archetype** (§4.4), never smuggling an implementation into a
binding: there is no way to spell that, and the refusal is what makes the
absence honest instead of silent.

1. **The pin is load-bearing.** `of=` MUST equal the Tier-1 content address
   of the archetype document presented; a mismatch refuses
   (`cx-err:CXER4879`). An instance is derived from an EXACT base — never
   from "whatever the vendor ships today".
2. **The refinement contract — four verbs admitted, everything else
   structurally impossible:**
   - **RENAME presentation** — `label`/`doc`/`summary` of a named noun,
     field, or verb. Names of record are not renameable: the vocabulary has
     no slot for it.
   - **ADD** — new fields on existing nouns, new verbs, new rules. Adding
     is always a narrowing in this rule model (every rule kind constrains);
     an added name MUST NOT collide with an inherited one (that is
     repurposing, below).
   - **TIGHTEN** — a verb's effect signature may move only up the
     rank lattice (§6's derived-floor ranks reused): scope may narrow,
     consequence may rise, effect may strengthen. A `[tighten]` that
     widens any axis refuses.
   - **SELECT** — the W16-b subsetting vocabulary (`offer` /
     `not-offered`-with-why), carried onto the effective document as a
     `[selection …]` child. Selected names MUST exist. **Selection is a
     NARROWING and binds every consumption point — normative (RULED:
     AD-1)**, per §4.3a below; it is not a presentation hint.
3. **The two refusals that keep a catalog composable:**
   - **`cx-err:CXER4877 E_XAP_ARCHETYPE_REPURPOSE`** — the binding gives an
     inherited name a different meaning: an `[add]` whose verb/field/rule
     name already exists in the archetype, or a `[rename]`/`[tighten]`/
     `[select]` naming a member that does not exist (a refinement of
     nothing is a new meaning wearing a familiar shape).
   - **`cx-err:CXER4878 E_XAP_ARCHETYPE_LOOSEN`** — the binding weakens an
     inherited rule, type, or effect signature. The load-bearing reason:
     substitutability — one loosened instance means no consumer can trust
     any instance, and the catalog stops being composable. There is no
     escape hatch; the honest release valve is authoring your own feature.
   Removal is not refused because it cannot be spelled: the binding
   vocabulary has no remove.
4. **Qualified self-references follow the rename.** An archetype's internal
   ordering rules, `[constituents]`, and `[from …]` lists cite its own
   members by its own feature name; the effective document is those same
   members under the instance's name, so every `<archetype>/<member>`
   self-reference rewrites to `<instance>/<member>`. (Without this, any
   archetype carrying an ordering rule would fail W4 in every instance —
   the reference pair's fixtures pin it.) References to OTHER features are
   untouched.
5. **Provenance rides the effective document** as an
   `[instantiated-from archetype='sha2-256:…' binding='sha2-256:…']` child —
   recomputable, informative, and what the re-bless discipline reads.
6. **Re-bless, never silent propagation (R8.5).** An archetype fix reaches
   an instance by ONE recorded act: the binding's `of=` moves to the new
   base address and the instance re-instantiates, with the whole contract
   re-checked against the new base (a v2 that turns yesterday's `[tighten]`
   into a widening refuses at re-bless — the gate holds at every
   generation). Un-re-blessed instances keep their pinned address and are
   exactly as valid as they were. Fleet-scale auto-re-bless is a POLICY
   ACTOR on the record (the 5b auto-approve precedent) — categorically
   different from silent supply-chain propagation. Rejected shapes,
   recorded: copy-with-provenance (a fork with a birth certificate);
   mutable `extends=` (silent propagation).
7. **Graduation (R8.10, shared with the granularity discipline).**
   Archetype status is EARNED: the cohesion gate green, plus TWO genuinely
   different instantiations named and recorded as evidence — different
   composing surface/tenant, non-overlapping `uses` neighborhoods, not two
   skins of one deployment. The checking instrument is the granularity
   work's; this section owes only the bar.

The distribution half — how archetype packages are pinned, signed, and
acquired — is the feature-distribution & market spec's, unchanged: an
archetype travels as an ordinary sealed feature package whose `[feature …]`
document's Tier-1 content address is exactly the `of=` pin. The pin names
the DOCUMENT, never the package subtree (whose hash also covers the
implementation module, fixtures and assets, and so is a different value) —
RULED: 1161-Q1a. A host that must serve an instance resolves the
archetype's implementation module by that document address: the package
is found through the pin, not named by it.

#### §4.3a What `[selection …]` binds (normative; RULED: AD-1)

A binding's SELECT is the near-removal the vocabulary deliberately has no
`remove` for, and it narrows the same way ADD and TIGHTEN do. It is
therefore **operative, not decorative**, at exactly one place — the same
place every face already goes through:

1. **The composed grammar carries it.** `compose` projects a not-offered
   verb into `[grammar]` as an ordinary `[verb]` entry bearing
   `offered=false why='…'` (§8). The verb is never dropped: provenance
   stays recomputable, the W-gate still sees it, and the grammar hash still
   witnesses the whole contract. It is EXCLUDED from the `[bare-terms]`
   index, whose stated job is "what can be said here".
2. **ρ refuses it, so the PEP refuses it.** §8.2 resolves every emitted
   verb term against the attached grammar before the PEP runs; a qualified
   term naming a not-offered verb raises
   **`cx-err:CXER4864 E_XAP_VERB_NOT_OFFERED`** carrying the binding's
   authored `why=`, and a bare term whose only candidates are not-offered
   raises the same. A bare term with a still-offered candidate in ANOTHER
   feature resolves to it normally — selection withdraws one feature's
   verb, never a word.
3. **Every face inherits that answer with no second evaluator.** The wire,
   the emitter, and the agent-tools face all reach a verb as clients
   emitting `[do …]` through the one PEP (`xap.md` R8/R7), so none of them
   needs — or is permitted — a filter of its own. This is [P0-45]'s "one
   ruling, all surfaces" and [P0-35]'s one evaluator, applied to a
   deployment-level fact rather than a per-principal one.
4. **The surface gate reads it off the effective document.** A verb the
   binding withdrew is ACCOUNTED FOR at W16-b; the surface author does not
   restate it. (Before AD-1 the omission was not merely inert: the gate read
   `[not-offered]` from the surface document only, so a binding's SELECT
   *added* an obligation instead of discharging one.)

Selection is deployment-level and principal-independent — it is not
authorization and does not replace a grant. `CXER4864` is deliberately
distinct from `CXER4872` ("no such verb"): "this deployment does not offer
it" is a different fact, it is authored to be shown, and an integration
that cannot tell the two apart cannot be debugged.

#### §4.3b Fulfilment — what stands behind a kit feature's contract (normative; RULED: 1359-a)

A **kit** is N `[feature …]` documents in one `[features]` block; their
`[verb]`s with their `[intent]`, `[reads]`/`[writes]`, consequences and
`[readout]`s ARE the contract, so a kit declares no new construct. A
**fulfilment** is an ordinary feature package whose document carries one
`[fulfils feature=<kit feature> revision=<the kit document's Tier-1 address>]`
row per kit feature it implements (`xap_schemas/feature.cxs`), and the
DEPLOYMENT selects it with a `[fulfilment package=… features=…]` row inside
`[features]` (`xap_schemas/xap.cxs`; that row's two stages — authored, then
install-written — are stated in
[`xap_feature_distribution_market.md`](xap_feature_distribution_market.md) §6).

**How the selection reaches compose (normative; RULED: 1359-b).** The
deployment host already reads the deployment document's `[features]` block at
boot (distribution §6.3 step 1), and it hands that block — `[feature]` and
`[fulfilment]` rows alike — to `[$xap:compose]` as an OPTIONAL trailing
argument, in the shape this module's other optional arguments already take: a
map, the one `[$xap:resolve]`'s `CONTEXT?`, `[$xap:run]`'s `{grammar: …}` and
`[$xap:host]`'s `OPTS` are spelled in. The key is `selection:` and its value is
the `[features …]` element itself, so the host passes what it read rather than
a projection of it, and nothing about compose's calling convention is new.
**With** a selection, compose runs the three checks below. **Without** one —
bare feature documents, which is every existing caller — it runs none of them,
because a check about a selection that was never made has nothing to say; the
fourth check runs at boot either way.

Compose runs these three checks over the enabled set and that selection,
**before any runtime boots**. Each is **report-every** in the shape §4's other
refusals use — the raise names every violating pair, never the first:

1. **The claim exists, at the revision.** Every kit feature a `[fulfilment]`
   row names has a `[fulfils feature=<that name>]` row in the selected
   package, and that row's `revision=` is the Tier-1 content address of the
   kit feature document being composed. An absent row, or a row written
   against a different revision, refuses
   **`cx-err:CXER4903 E_XAP_FULFILMENT_UNDECLARED`**, naming every kit feature
   with the selected package and — where a row exists — the revision it
   carries beside the one the document has. The pin is load-bearing for §4.3
   item 1's reason: a fulfilment is written against an EXACT contract, so a
   kit that moved is a contract to be re-claimed, never one silently
   inherited.
2. **The verbs cover the contract.** For every `[verb]` of the kit feature the
   fulfilment declares a verb of the SAME NAME, whose `[intent]` argument
   shape is the same, whose consequence is the same, and whose
   `[reads]`/`[writes]` are WITHIN the kit verb's. A missing verb, a different
   argument shape, a different consequence, or a read or write the kit verb
   does not declare refuses
   **`cx-err:CXER4904 E_XAP_FULFILMENT_INCOMPLETE`**, naming every verb and
   the axis that failed. Within, not equal: a fulfilment may touch less than
   the contract permits and may not touch more, because the call runs under
   the KIT feature's grants and a read outside them is authority the contract
   never asked for.
3. **One fulfilment per kit feature.** At most one `[fulfilment]` row stands
   behind any one kit feature, `features='*'` included. A second refuses
   **`cx-err:CXER4905 E_XAP_FULFILMENT_AMBIGUOUS`**, naming every kit feature
   claimed twice and every package claiming it. There is no precedence order
   and no nearest-wins: two rivals behind one contract is a question the
   deployment answers, not one compose may pick — and it is the check §4.3's
   refinement relation has no place for.
**The fourth check is the DEPLOYMENT's, and it is not here.** A kit feature
that declares no `[source]`/runtime module of its own AND has no selected
fulfilment refuses **`cx-err:CXER4906 E_XAP_FEATURE_UNFULFILLED`** — a
contract nobody fulfils never boots — but that is a fact about a DEPLOYMENT
document, not about a set of feature documents, so it is taken at boot where
`[features]` and its `[fulfilment]` rows are read, beside the pin checks:
[`xap_feature_distribution_market.md`](xap_feature_distribution_market.md)
§6.3. Compose receives ordinary feature documents and cannot see a selection
that was never made.

**`[instance of=]` (§4.3) is not this relation.** Archetype narrowing is the
REFINEMENT of ONE document — rename, add, tighten and select applied to the
exact base an instance is derived from, and served by that archetype's own
module. Fulfilment is SUBSTITUTION among RIVALS behind a contract none of them
refines. They stay different constructs.

**The band.** `CXER4850–4889` carries no free code: `4850–4863` is
[`xap.md`](xap.md) §8's, the §4.9 sub-band `4864–4869` is full (RULED:
1268-d), `4870–4879` is this document's compose surface, `4880–4889` is the
distribution spec's, and `4885` is reserved unallocated. The three codes above
and §6.3's `CXER4906` therefore take `CXER4903–CXER4906` from the `cx-xap`
range registered 2026-09-12 — the band decision the registry says a new xap
refusal class needs (`xap.md` §8; the 1292-a precedent, which took that range
for exactly this reason) — and `process/governance.md` §9.6 records them.

#### §4.4 Granularity — the floor, the ceiling, and graduation (normative; R8.7–R8.10)

Feature granularity stops being taste and becomes a CHECK. The
REST-vs-microservices granularity wars were unwinnable because boundaries
were informal (org charts) and expensive (every boundary bought latency and
ops burden); here a boundary costs a document reference and a feature is a
formal object, so boundary correctness is computable. Two rejected framings,
recorded: *as small as possible* (the aggregate floor below refuses it) and
*size by taste* (the ceiling below replaces it).

**The edge set (R8.9) — declared semantic edges only.** The feature's
internal graph has its nouns and verbs as nodes and exactly these edges:

- **verb ↔ noun** — the verb's `[reads …]` / `[writes …]` targets;
- **verb ↔ verb** — ordering/dependency rules over structured targets
  (`verb=` with `after=`/`requires=`) and a derived verb's
  `[constituents]`;
- **noun ↔ noun** — a validity rule's **checked noun list** (below),
  sub-noun typing (a field whose `type=` names a sibling noun,
  `repeats=` or not), and a derived noun's `[from …]`.

**Keys and frames are NOT edges** — a key is where features MEET; counting
shared keys as cohesion would make every document one component and kill
the gate. Inside a composite, `[from …]` and rule references to OTHER
features' members are legitimate cross-feature edges and are excluded from
the composite's own component count.

**Validity rules gain a checked noun list (the R8.8 rider, ruled 3a).**
A validity rule declares the nouns it spans as `nouns=` — space-separated
noun names, the exact `verb=`/`after=`/`requires=` structured-target
precedent: declaring opts the rule into compose-time existence checking
(an unresolvable name is a W5-class conflict); a prose-only rule stays
runtime-class and is invisible to the floor and ceiling, which is why the
declaration is worth writing.

```
[rule name=review-cites-purchase kind=validity nouns='review order'
  [statement 'A verified review MUST cite an order containing the product.']]
```

1. **The floor — too small (R8.7).** A rule or ordered choreography binding
   two nouns (or ordering two verbs) means ONE feature: a base-feature
   split that would strand such a rule is refused by the rule's own edge —
   the members it binds are one component, and a component is never split.
   The legitimate escape is PROMOTION into a composite declaring `uses`
   over both bases; split-with-promotion earns its documents only when
   each base is independently meaningful (the graduation bar).
2. **The ceiling — too big (R8.8).** Build the graph from the document
   alone; **two connected components are two features wearing one name.**
   The instrument is `[$xap:cohesion FEATURE]` — pure, env-free — returning
   a report value: the component count, each component's member set, and
   the edge list. It ships REPORT-FIRST (refusal arrives only by a later
   ruling, the W16-b graduation path), and run against an existing feature
   it is the **split advisor**: the components it reports are the split it
   would accept. Shipping "big feature A" as one product stays legitimate —
   author a1/a2/a3 at the cohesion boundary and sell the COMPOSITION as A;
   a later split is then packaging, not migration, and client journals
   never move.
3. **Graduation — context bias (R8.10).** Designed-for-one-XAP bias cannot
   be seen by inspection, only by a second composition failing to fit. A
   feature is PRIVATE until it survives TWO genuinely different
   compositions — different composing surface/tenant, non-overlapping
   `uses` neighborhoods, not two skins of one deployment — and the second
   composition is the marketplace entry gate. The same bar is archetype
   status (§4.3.7).

Conformance: §9 family 12. The disclosed estate consequence (R8.9, ruled
with eyes open): the reference `orders` feature failed the ceiling as
first written — its `line` noun was edge-less (`order-id` was a naming
convention, not a declared relationship); the fix is one declared
relationship (`[field name=lines type=line repeats=true]` on the order
noun), which rides the instrument's landing.

#### §4.5 `[views]` — what the query clauses may do over a noun (normative; RULED: VG-1)

Sorting, filtering, faceting and paging are not verbs. A verb carries an
effect signature and a journal entry; these change nothing, commit nothing,
and their state is the URL (`ux.md` P0-62, P0-78). They are the **clauses**
of the one planar comprehension — `[where]`, `[order-by]`, `[group-by]`,
`[yield]` — applied to a noun as its source, and they apply to EVERY noun by
construction. That is the third part of speech beside verb and noun, and it
already existed; what the grammar lacked was the place where a noun says
**what those clauses may do over it** (`ledger/rulings_2026_09_04_view_grammar.md`,
VG-0/VG-1).

```
[noun name=order
  [field name=placed-at type=instant]
  [field name=total     type=decimal]
  [field name=status    type=string]
  [field name=note      type=string]
  [field name=lines     type=line repeats=true]
  [views
    [sort field=placed-at] [sort field=total]      ; the fields an ordering may name, in the offered order
    [facet field=status]                           ; the fields a narrowing-with-counts may name
    [group field=status dir=asc]                   ; the fields a partition may name; the order the groups come in
    [default-order field=placed-at dir=desc]       ; the collection's declared order (P0-60's honesty)
    [hidden field=note]]]                          ; omitted from a default projection — presentation, not authorization
```

1. **Shape.** `[views]` is optional, at most one per noun. Each child names
   exactly one field of its own noun (`field=`, required): `[sort]` and
   `[facet]` and `[group]` and `[hidden]` zero or more each;
   `[default-order]` at most once, `dir ∈ {asc, desc}` (default `asc`).
   Declaration order of the `[sort]` children is the order a surface offers
   them, and the declaration order of the `[group]` children likewise.
   A `[group]` carries its own `dir ∈ {asc, desc}` (default `asc`) — the
   order the GROUPS come in, which is not the order of the rows inside one.
2. **W8 — validity.** A child naming a field the noun does not declare is a
   conflict; a `[default-order]` whose field is not also `[sort]`-declared
   is a conflict (an order the viewer cannot choose back into is a trap); a
   `[facet]` or a `[group]` over a field typed as a sibling noun is a
   conflict (both are over a scalar); a field declared twice in one role is
   a conflict. Every violation is reported,
   `[conflict code=:w8 at=<feature>/<noun>#<field> detail=…]`,
   never first-failure.

   **`[group]` is not `[facet]`.** A facet is a narrowing-with-counts: the
   viewer picks one value and the collection shrinks. A grouping keeps every
   row and arranges it. The two share the type rule — a partition, like a
   count, is over a scalar's values — and diverge on everything else: a
   field with five hundred values is a bad facet and may still be a fine
   grouping, and a grouping carries an order of its own where a facet has
   nowhere to put one. Reading `[facet]` as "the groupable fields" would
   make the grammar say something it does not.

   **Within-group order needs no new child.** Inside one group the rows sit
   in the noun's `[default-order]`, or in the chosen `sort=` when the viewer
   has chosen one — the same rule that orders the ungrouped collection,
   applied per partition. `[group dir=]` orders the groups; this orders the
   rows within one; nothing else is declared.
3. **Additive.** A noun with no `[views]` composes and behaves exactly as
   before this section existed: nothing is sortable-by-declaration, nothing
   is facetable, nothing is groupable, no order is declared, nothing is
   hidden. Declaring is what buys the checks.
4. **Derived nouns declare their own.** A `derived=true` noun's `[views]`
   is over its own fields; nothing is inherited across `[from …]` — the
   deriver decides the shape, the noun declares the view. An instance
   binding (§4.3) may `[add]` `[views]` children on an inherited noun; one
   naming a field the archetype does not declare is `CXER4877` (repurpose),
   no new refusal.
5. **What consumes it.** The composed grammar carries `[views]` on the
   qualified noun verbatim (§8) — `[group]` like every other child — so
   clients and projections learn what may be sorted, faceted and grouped
   from the grammar alone. `ux.md` §10.6: `[ux:sort]`
   offers exactly the `[sort]` fields; `[ux:facet]` is admitted only for a
   `[facet]` field; `[ux:group]` over a noun's field is admitted only for a
   `[group]` field, and the groups come in the declared `dir`;
   `[ux:pager]` over a noun with neither a
   `[default-order]` nor a chosen `sort=` is the P0-60 refusal — now
   decidable from the declaration, not discovered at render time;
   `[$ux:table]` omits `[hidden]` fields from a default projection unless
   the surface-level `order` / `view` hints say otherwise (the cascade,
   P0-14, is unchanged).
6. **Two words, kept apart.** `[hidden]` and the `view`/`order` hints are
   PRESENTATION. Capability-driven visibility — P0-47 default-omit and the
   `show=disabled` hint — is AUTHORIZATION and is decided elsewhere; a
   `[views]` declaration never widens what a principal may see.
7. **What is deliberately NOT here.** A filter algebra (the comprehension
   already is one), a sort algebra, an index declaration (the cost model
   attaches to the deployment's store, not the grammar), and any verb. A
   durable per-viewer preference or a saved view is STATE and lives where
   P0-100 puts state — the journal stream of its owning aggregate (RULED:
   VG-2, #1286) — never here. The commands, the two streams
   (`prefs:<principal>`, `view:<entity>`), their folds and the check of a
   pref or a saved view against this declaration are `ux.md` §11.6
   (P0-131–P0-136); a saved view is a derived noun over the noun it views.

---

#### §4.6 `[types]` and the closed field-type set (normative; RULED: 1308-CG-3)

A noun's `[field type=T]` was free text: the gate read it, checked nothing,
and a downstream consumer could not learn from the grammar whether `status`
was an enum, a range, or a misspelling (#1303, #1193). `T` is now **closed**,
and the type language it closes over is the one CX already has —
[`core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) §3/§4/§7 — not a second one invented
here.

**`T` resolves in exactly three ways**, in this order:

1. a member of the **closed grammar scalar set** (below);
2. a **sibling noun** of the same feature — the declared-relationship
   (sub-noun) shape §4.4 already reads, `repeats=true` for many;
3. a **named type** declared in the feature's `[types]` element.

Anything else is a **W11** conflict — `[conflict code=:w11 at=<feature>/<noun>#<field> detail=…]`,
reported, never first-failure. This closes the silent half of #1193: a
misspelled type used to compose green.

**The closed grammar scalar set** and its schema base — the mapping is
written down in [`xap_schemas/feature.cxs`](xap_schemas/feature.cxs) as a
table, not scattered through the implementation:

| grammar scalar | schema base | what it is |
|---|---|---|
| `text` | `string` | a short scalar string — a name, an id, a code |
| `prose` | `string` | text meant to be READ (§4.8) — a role of `text`, not a constraint on it |
| `int` | `int` | |
| `decimal` | `decimal` | exact, never a float |
| `bool` | `bool` | |
| `instant` | `datetime` | an ISO 8601 instant — the `time` frame's coordinate |
| `interval` | `duration` | a span — the `time` frame's other coordinate |
| `geo-point` | the element shape `[attr lat::decimal [req]] [attr lon::decimal [req]]` | the `geo` frame's coordinate, `[$geo:point]`'s own shape |
| `ref` | `string` | the identity (§4.8) of a record of another noun |

The set is closed on purpose: every member is a type the runtime, the frame
check (W3), and a served surface can all already read. A domain quantity —
`money`, `knots`, `mmsi` — is a **named type**, not a new member.

**`[types]` — named types.** A feature MAY carry one `[types]` element whose
children are `core/schema.md` type declarations, verbatim:

```
[types
  [type state::atom  [enum :open :packed :shipped :closed]]
  [type money::decimal [min 0] [unit currency]]
  [type mmsi::text   [pattern '^[0-9]{9}$']]]
```

- The declaration syntax, its clause catalog (`[enum]`, `[range]`/`[min]`/`[max]`,
  `[pattern]` under RE2, `[len]`, `[default]`) and its semantics are
  `core/schema.md`'s — this section adds no clause of its own except `[unit]`.
- The `::base` ascription is a member of the closed scalar set above (its
  schema base is what the generated schema declares), or a schema shape
  `core/schema.md` §4 already names. A base outside both is a W11 conflict.
- Type names are **feature-scoped**: two features may each declare `money`
  and mean different things, exactly as two features may each declare a noun
  named `order`. A named type never collides across features because a noun
  entry carries its own feature's types (§8).

**`[unit F]` is a GRAMMAR clause, not a validator clause.** It says which
field of the same noun carries this quantity's unit — the pairing a surface
needs to render `12.50 EUR` and a converter needs to refuse mixing. W11
checks that `F` is a field of **every noun whose field carries that type**;
the generated schema text drops the clause, so `core/schema.md`'s catalog is
not extended by the back door.

**Enforcement.** Compose checks that the type *resolves*; the runtime checks
that a *value* satisfies it. At the one pre-commit enforcement point (§4.9)
every intent field whose noun field has a resolvable type is validated by the
shipped `validate_node_against_type` over the feature's generated schema
text; a failure refuses `cx-err:CXER4867 E_XAP_FIELD_TYPE` naming the field,
the type and the value, and **nothing is appended**. A field the intent does
not carry is not a type failure — absence is §4.9's question (a `[check]`),
never this one.

**Tightening.** An instance binding (§4.3) MAY `[tighten]` a named type —
narrow an enum, raise a `[min]`, lower a `[max]`, add a `[pattern]` — and
MAY NOT widen any of them; a widening refuses `CXER4878` with the axis
`type`, exactly as the sibling axes do. Substitutability is the reason and
there is no escape hatch.

**Additive.** A feature whose fields use only the scalar set composes
byte-identically to the pre-§4.6 grammar apart from the fields the noun now
carries (§4.8). What is *not* additive, deliberately: a `type=` outside the
three resolutions no longer composes green. That is the defect, and the
cutover is one pass with no dual-accept.

#### §4.7 `axis=` — the valid-time axis on a field (normative; RULED: 1308-CG-6)

[`core/bitemporal.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/bitemporal.md) L115 fixes the shape of valid
time — a half-open `[valid-from, valid-to)` interval whose open end is an
ABSENT field — and every vocabulary that has wanted it has spelled it
privately (#1306). A noun declares the pair on its own fields:

```
[noun name=rate
  [field name=price     type=decimal]
  [field name=effective type=instant axis=valid-from]
  [field name=until     type=instant axis=valid-to]]
```

1. **Shape.** `axis` takes `valid-from` or `valid-to`. An `axis=` field is
   `instant`-typed. A noun declares **at most one field per axis value**, and
   declaring one of the pair without the other is a conflict — half an
   interval is not an interval. All three are **W14**:
   `[conflict code=:w14 at=<feature>/<noun>#<field> detail=…]`, reported,
   never first-failure.
2. **Half-open, absent-open.** `[from, to)` — a record is valid at `T` when
   `from ≤ T` and (`to` is absent or `T < to`). An absent `valid-to` is an
   open end; it is not a sentinel value, and no sentinel is minted.
3. **What reads it.** The composed grammar carries `axis=` on the field
   (§8), and the xap read gains the bitemporal projection (§8.2a)
   `[$xap:state rt path {at-seq: N, valid-at: T}]`. `as-of` is not
   minted (bitemporal.md L118: the read is a pure projection named
   `{at-seq, valid-at}`).
4. **The correction taxonomy is the JOURNAL's contract, and the xap fold
   consumes it** (`[supersedes hash=]` with `:assertion|:correction|:amendment`,
   L117; RULED: 1310-c). The grammar declares no taxonomy vocabulary of its
   own — `axis=` names the interval fields and nothing else. What the fold
   adds is the *address* the taxonomy keys on: a committed record carries the
   journal entry's content address **beside** it, never inside it, so a
   `[supersedes]` on a later intent can name it. §8.2a states the collapse
   the read performs.
5. **Additive.** A noun without `axis=` is unchanged in every respect.

#### §4.8 What a surface needs — `identity=`, `known-by=`, `prose`, `answers=law` (normative; RULED: 1308-CG-7)

The composed grammar named the nouns and **did not carry their fields**
(#1307): a served grammar could tell a surface that `orders/order` exists and
not what it holds, so every adopter's client re-read the feature documents the
grammar was supposed to project. Four declarations and one projection fix it.

1. **The composed grammar carries the noun's `[field]`s** — name, type, and
   `repeats` / `label` / `axis` / `doc` as authored — together with its
   feature's `[types]` and its `[views]`. §8's "as data" contract is what
   makes a served grammar sufficient for a surface; it was not, and now is.
   A noun entry is self-contained: its fields, the named types those fields
   resolve through, and what the clauses may do over it.
2. **`identity=`** names the field that identifies a record of this noun —
   what a link addresses, what a `ref` field points at, what the fold merges
   on. It **defaults**: when exactly one of the feature's key registrations
   (`[keys [key name=… via=F]]`) names a field `F` of this noun, `identity=F`.
   When two or more do, the noun's identity is ambiguous and the compose
   report carries a `[note code=:identity-ambiguous at=<feature>/<noun> …]`
   — a note, not a conflict, and `ok=` is unaffected. When none do, the noun
   simply declares no identity: that is the state every noun was in before
   this section and it is not news, so nothing is reported.
3. **`known-by=`** names the field a surface shows when it must show ONE
   field — a list row, a link's text, a picker. It never widens what may be
   seen (§4.5 item 6: presentation is not authorization).

   > **Why it is not spelled `label=`.** `label=` is TAKEN, and it means
   > something else on both elements that carry it: on a field it is the
   > display name (`feature.cxs`), and on a noun it is what §4.3's
   > `[rename noun=N label='Review']` writes — a display name again. Giving
   > one attribute a second meaning ("a string to show" *and* "the name of a
   > field") is the repurposing `CXER4877` exists to refuse, one element up.
   >
   > The name that replaces it is chosen to be unreadable as a display
   > string. `known-by=customer-name` says *an order is known by its customer
   > name*; nobody would write `known-by='Rivera'`, so the pointer reading is
   > the only one available. It also pairs with `identity=`, and the pair
   > teaches the difference it turns on: **`identity=` is how the SYSTEM
   > addresses a record** — it goes in the URL, and the fold merges on it —
   > **`known-by=` is how a PERSON recognizes one**, and it goes in the text
   > beside that link. Two field pointers, two audiences.
4. **`prose`** is a member of the scalar set (§4.6): text meant to be read at
   length rather than matched, sorted, or keyed. It is a ROLE of text, which
   is why it is a scalar and not a named type: a named type constrains a
   value's domain, and "this is meant to be read" constrains nothing.
5. **`answers=law`** on an `observe` verb marks the verb that answers "what
   are the rules here" for the feature — the readout a governance surface
   offers without hard-coding a verb name. **At most one per feature**, and
   it is an `observe` verb: reading the law changes nothing.
6. **W15.** `identity=`/`known-by=` naming a field the noun does not declare;
   a second `answers=law` in one feature; `answers=law` on a verb that is not
   `observe`. Each is `[conflict code=:w15 at=… detail=…]`, reported, never
   first-failure.
7. **Additive.** Every one of the four is optional and their defaults
   preserve today's behavior. The one visible change is item 1: a noun's
   entry in the composed grammar grows its fields, so the additive guarantee
   is restated as **"a noun with no new declarations composes to the same
   nouns plus its fields"** — and the §9 item 14 byte-identity fixture is
   re-pinned to that statement.

#### §4.9 The one pre-commit enforcement point (normative; RULED: 1308-CG-3)

A law the grammar declares is checked at **one** position in the runtime, and
it is the position a module's `apply` already occupies under
`[$xap:host]`: inside the emit cascade, **after the PEP admits and before
anything is appended**. A `[$xap:component]` runtime and a hosted module
therefore refuse the same intent at the same moment for the same reason,
which is what makes a declared law worth declaring — before this section the
component path held no law at all, and every law a vocabulary claimed was
enforced by a module's `apply` or by nobody.

1. **Position.** `emit` resolves the term through ρ (§8.2), the PEP decides
   (§2.2 of [`xap.md`](../xap/xap.md)), and *then* the grammar's laws
   evaluate. A refusal is a **value on the failure channel** naming the
   declaration that refused it; **nothing is appended and nothing folds** —
   the same contract a PEP denial has. A law never runs on a denied intent
   (the PEP's answer is the earlier one), and never runs after a commit (a
   law that refuses what is already durable is not a law, it is a report).
2. **Bindings.** The evaluation sees `$intent` — the qualified intent as it
   will be committed — and `$row`, the record the state fold currently holds
   for this intent's identity (§4.8), **absent** when the identity is new.
   A law whose scope is the fold additionally sees `$slice`, the noun's
   current slice (§4.9a item 4).

   **Where the row comes from.** The noun a verb `[writes]` is the noun whose
   slice holds the rows, and the composed grammar carries that `[writes]` set
   on the verb entry so the point can find it without a component. When a
   component's `emits` claims the verb, its declared bind is the slice, as it
   always was; when none does and a grammar is attached, the slice is the
   written noun's own route — the `/<noun>` convention §4.2 already uses for a
   derived noun's route. A `[$xap:component]` runtime therefore folds and
   enforces over the same slice a hosted one does, which is the whole point of
   there being one enforcement point.

   **A bind that names another noun is not that noun's slice** (RULED:
   STREAM-1, GAPS-1; cx-private#1814 §5, `xap-compose-gap1814-035`). A
   component's bind decides the slice while it IS the written noun's route or
   names no noun at all (a feature's slice, a component wearing its own name,
   #1264). When the bind's first segment names ANOTHER noun of the attached
   grammar — one component registered for a feature with two nouns — the
   verb's commit folds on the written noun's own `/<noun>` route, and a law's
   `$row` is read there: a verb that `[writes decision]` never lands in
   `/request`, and `/decision` answers it.
3. **What evaluates here.** In this order: §6.1's declared parameter list
   (every field the act carries is named by the verb's `[intent [do :v [a]
   [b]]]` clause — `CXER4869`, RULED: 1268-b, 1268-c2, 1268-d); §4.6's field
   types (every intent field whose noun field carries a resolvable type is
   validated against that type's generated schema — `CXER4867`); §4.11's
   declared transitions (`CXER4868`); §4.10's cardinality groups
   (`CXER4866`); and §4.9a's `[check]` predicates (`CXER4865`). A grammar
   attached to a runtime is what switches all of it on — a runtime with no
   attached grammar keeps the pre-composition cascade semantics (§8.2), as it
   does for ρ.

   The order is the declaration-class order above, and it is fixed so a
   refusal is reproducible; within a class, rules evaluate by qualified name.
   **The parameter list comes first** because a field the grammar cannot
   account for makes every later question meaningless: a type, a transition
   and a `[check]` all answer *about a declared field*, and none of them has
   anything to say about one the verb never declared. Types come next, for the
   same reason one class down — a value that is not of its declared type makes
   a transition's state comparison and a check's field read meaningless.

   **What the parameter class refuses, exactly (RULED: 1268-b).** An act
   carrying a field the declared list does not name is refused; an act
   **missing** a declared field is admitted. The asymmetry is the ruling's,
   and it is not an oversight: N-COMPOSE-7's bare-`[intent [do :v]]` fallback
   exposes the written noun's fields, and a noun may carry a server-stamped
   field (`cx xap init`'s own scaffold has `registered-at`), so until the
   grammar can mark a parameter optional or server-supplied, requiring
   exactness would make an optional field inexpressible. An **extra** field is
   unambiguously a fault under every reading: the grammar cannot account for
   it, and the journal would carry an act the grammar cannot explain.

   A performer-supplied hole is told from an absent field by **presence**, as
   §3.1.2 of [`xap.md`](../xap/xap.md) has it for the act form: `[note]` with
   no body is the field *present and empty*, no `[note]` child at all is the
   field *absent*. Both pass this class; the module sees the difference,
   because the act carries it.

   A verb whose grammar entry declares **no** list — the bare `[intent [do
   :v]]` fallback — is exempt from this class entirely: there is no declared
   set to compare against, and the fallback's set (the written noun's fields)
   is normative for *projection* consumers, never for admission. The exemption
   is deliberate and is pinned by a fixture, so a later tightening cannot pass
   unnoticed.

   Every act path reaches this class — the in-process `[$xap:emit]`, the
   deployment host's `POST /intent`, the serve bridge's `POST
   /intent/<verb>`, and a source pump's ingest (§3.1.2 of
   [`xap.md`](../xap/xap.md), whose `fields` mapping exists so an ingested act
   IS an ordinary act of the declared verb). There is **no** second admission
   regime: journal replay reproduces what was already committed and is the
   only path that does not re-enter the point, by design.
4. **Cost.** One schema validation per typed field of one intent, over a
   schema text generated once per feature at attach time — no store read, no
   journal read, no clock. Laws whose scope is the noun's slice are priced
   separately where they are introduced.
5. **Order.** Laws evaluate in a deterministic order — by declaration class,
   then by qualified name — and **every** violation of the intent is
   reported by the refusal it raises; the first class that refuses is the
   one that answers, because a refusal is a single value and an intent that
   is refused is not partially admitted.


#### §4.9a `[check …]` — the evaluable rule (normative; RULED: 1308-CG-2)

A `[rule]` carried a prose `[statement]` and, optionally, the structured
targets that opt it into W4's static checks. Nothing evaluated it. Every law a
downstream vocabulary claimed was enforced by a module's `apply` under
`[$xap:host]` or by nobody, and a `[$xap:component]` runtime held no law at
all (#1302). A rule may now carry the law itself:

```
[rule name=no-negative-total kind=validity nouns=order
  [statement 'An order total is never negative.']
  [check '[>= $intent/total 0]']]

[rule name=one-open-order kind=validity nouns=order scope=fold
  [statement 'A customer holds at most one open order.']
  [check '[<= [$count [?for [in $r $slice] [where [= $r/status :open]] [yield $r]]] 1]']]
```

1. **Shape.** `[check SOURCE]` is at most one per rule, beside `[statement]`
   — which stays REQUIRED: the prose says what the law means to a reader, the
   check says what it means to the runtime, and neither replaces the other.
   `scope=` on the rule is `row` (the default) or `fold`. `nouns=` is
   REQUIRED when `[check]` is present: a checked law that names no noun has
   no place to run.
2. **The predicate is SOURCE, and that is deliberate.** It is a cx expression
   written as a string, parsed once — the treatment a `[?def]` body already
   gets (`DefNode.body` is verbatim source). The alternative reads worse than
   it sounds: an unquoted `[>= $intent/total 0]` inside a `[feature …]`
   DOCUMENT is content, and adjacent barewords merge into one text node, so
   the predicate arrives as the string `'$intent/total 0'` with its structure
   gone; inside a program LITERAL the same form is evaluated on the spot,
   against bindings that do not exist yet. A quoted body is the one spelling
   that means the same thing in both positions.
3. **One language, in a fixed environment.** The predicate is cx — the same
   comprehension the planar algebra rules for queries ("no second query
   surface"), the same scalars, the same absence semantics. No constraint
   language is minted here, and none is needed: the language already has one.
   What the predicate may REACH is §4.9b's environment, which is the grammar's
   own and is never inherited from whoever emitted the intent.
4. **Bindings.** `$intent` — the qualified intent as it will be committed.
   `$row` — the record the state fold currently holds for this intent's
   identity (§4.8), ABSENT when the identity is new or the noun declares
   none. `scope=fold` additionally binds `$slice`, the noun's current slice as
   a sequence of its records. Nothing else is in scope: the predicate sees its
   bindings and the pure language, never the caller's `[?def]`s, never the
   ambient environment.
5. **W10 — purity.** The predicate is checked at COMPOSE by the shipped
   purity checker (`code.md` §6.5.x): a call to an impure def, builtin or
   directive is a `[conflict code=:w10 at=<feature>/<rule> detail=…]`. This is
   what makes the runtime evaluation safe without the `eval` capability — that
   capability gates running arbitrary data as code, and a predicate the gate
   has proved pure is not that. An impure law is not a law; it is an effect
   wearing one.
6. **Refusal.** At the §4.9 point a predicate that answers false refuses
   `cx-err:CXER4865 E_XAP_RULE_REFUSED` naming the qualified rule and its
   `[statement]`, and **nothing is appended**. A predicate that answers an
   `[err]` value refuses the same way, carrying the error as its cause: a law
   that cannot decide has not admitted anything.
7. **Cost.** `scope=row` costs one predicate evaluation per admitted intent
   touching the noun, over bindings the cascade already holds. `scope=fold`
   adds ONE slice read per such intent, and this ruling states that price
   rather than hiding it. The algebra's static dependency extraction is the
   seam a plan cache attaches to if one is ever wanted; none is minted here.
8. **What does not change.** A rule with a `[check]` is still runtime-class
   for the §4.4 floor/ceiling; `nouns=` still declares the edge. A prose-only
   rule stays exactly what §4 says it is — runtime-class documentation — and
   is neither refused nor silently promoted. Declaring is what buys the
   enforcement, and a contract sealed under a prose law becomes enforced only
   when it declares one, which is a re-publish under SEA-1.


#### §4.9b The grammar-expression environment (normative; RULED: GE-0..GE-3)

Two constructs in this grammar are EVALUATED — a rule's `[check]` (§4.9a) and
a derived noun's `[fold]` (§4.12) — and anything evaluated added later joins
them. What they may reach is defined **here, once**. Describing it twice is how
two things that share a code path drift apart.

**The environment is the grammar's, not the caller's.** An evaluated grammar
expression sees:

1. its own **bindings** — `$intent`, `$row`, `$slice` for a `[check]`, and
   `$bound` for a rule that declares `bound=NAME ceiling=N` (the ceiling, lowered
   by the run option `bounds: {NAME: M}` and never raised — #1497, RULED:
   STREAM-1; [`xap_schema_as_data.md`](xap_schema_as_data.md) §5); the
   comprehension's sources for a `[fold]`;
2. the **built-in operators** of the language;
3. exactly these **modules**, pre-imported under their canonical prefixes:
   **`cx-stdlib/strings`, `cx-stdlib/math`, `cx-stdlib/re`** — text, numbers,
   patterns. No import line is written and none is needed.

Nothing else. A call to any other module is a COMPOSE conflict — **W10** for a
`[check]`, **W13** for a `[fold]` — so the author meets it when the grammar is
gated, not the adopter once per intent at runtime.

> **Why this is stated rather than inherited.** Before this section the
> expression ran in the `cx:eval` sandbox, which installs THE CALLER's `[?lib]`
> set as a non-widening allow-list. That rule is right for `cx:eval`, where the
> caller is the author of the fragment. It is wrong here: the author is the
> FEATURE and the caller is whoever emitted the intent. Measured on the shipped
> tree, the same law admitted or refused depending on whether the emitting
> program happened to import `cx-stdlib/strings` — and §4.9's whole claim is
> that a module and a grammar rule refuse the same intent for the same reason.
> A law whose meaning follows its caller does not meet it.

**Why these three, and how the list grows.** Every member declares no impure
def — a property the module loader VERIFIES at load rather than trusting, since
`code.md` §6.5.x's check runs over a module's own defs and its resolved
imports. Purity is NECESSARY and not sufficient: `zip` and `tar` are pure and
would put decompression on a commit path; `diagram` is pure and has 559
members; the protocol vocabularies are pure and have no business in a law about
a record's values. A module joins this list **by ruling, with the case that
motivated it** — never because it happens to be pure. `array`, `map`, `fp`,
`bytes`, `geo`, `url` and `hash` are the obvious next candidates and are
deliberately not admitted before a case exists.

**Cost and safety.** Nothing here is HTTPS-resolved and nothing is named by an
author, so a law carries no supply chain. `re` is RE2 — matching is
linear-time, which a law running once per intent requires. The purity theorem
(W10, W13) still holds over the whole expression, which is what lets it
evaluate without the `eval` capability (§4.9a item 5).

**What this is not.** It governs what a law may READ. It says nothing about
what the grammar may PRODUCE: a field's value is supplied by the caller and
checked by the grammar, never computed by it (RULED: DF-1,
`ledger/rulings_2026_09_05_computed_fields.md`).
#### §4.10 `kind=cardinality` — the group a record may fill (normative; RULED: 1308-CG-1)

`cardinality` has been a member of the rule-kind enum since the enum was
written and nothing read it (#1301): a rule declaring it composed green,
enforced nothing, and told a reader a constraint existed that did not. It is
finished here rather than removed, because the constraint it names is real and
every vocabulary hand-rolls it.

```
[rule name=one-contact kind=cardinality nouns=customer
      of='email phone postal' min=1 max=1
  [statement 'A customer is reachable exactly one way at a time.']]
```

1. **Shape.** `nouns=` names exactly ONE noun; `of=` is the space-separated
   group of that noun's field names — the alternatives; `min=` and `max=` are
   non-negative integers bounding how many of the group one record may fill.
2. **W9.** Every name in `of=` is a field of the named noun; `min ≤ max`; a
   field belongs to at most one cardinality group in a feature; and a
   `kind=cardinality` rule WITHOUT `of=`/`min=`/`max=` is itself a conflict —
   the enum member no longer means "unenforced". Reported like W8, never
   first-failure: `[conflict code=:w9 at=<feature>/<rule> detail=…]`.
3. **Fold.** At the §4.9 point the record for one identity never carries more
   than `max` of the group: an intent that would leave it holding more refuses
   `cx-err:CXER4866 E_XAP_CARDINALITY` naming the rule and the alternatives
   present, and nothing is appended. With `min = max = 1` — the common
   declaration — that is exactly "a verb writing one alternative refuses when
   another is already there".

   The LOWER bound is deliberately not a runtime refusal. It is a property of
   a FINISHED record, and no pre-commit point can decide it: an intent that
   fills none of the group may be followed by one that fills one, and refusing
   the first for a bound its successor would satisfy is a guess, not
   enforcement. `min` is checked where it can be — at compose, against `max`
   (W9) — and a vocabulary that needs "at least one by now" states when *by
   now* is, with a `[check]` (§4.9a) that says so.
4. **Views.** A `[facet]` over a cardinality GROUP is admitted — §4.5's
   "never a sub-noun" arm gains this exception, because a group does have
   values to count: the alternatives' own names. The facet is declared by
   naming any field of the group, and its values are the group's field names.
5. **Edges.** The rule contributes a `rule-nouns` edge exactly as a validity
   rule with `nouns=` does (§4.4), so the cohesion instrument sees it.
6. **Additive.** A noun with no cardinality rule over it is byte-identical.
   *Deletes:* a `kind=cardinality` rule without the attributes no longer
   composes green — cutover-first, and the only such rule in the tree is
   #1301's own probe.

#### §4.11 `[transition …]` — the verb declares its state change (normative; RULED: 1308-CG-4)

A state machine is the most common law a vocabulary carries, and the grammar
had no way to say one (#1304): ordering rules said which verbs follow which,
and nothing said which STATE a verb moves a record out of, or into. The verb
is the transition, so the verb declares it:

```
[verb name=pack effect=act scope=shared consequence=reversible
  [intent [do :pack [id]]]
  [writes order]
  [transition field=status from=':open' to=':packed']]
```

1. **Shape.** Zero or more `[transition]` per act verb. `field=` names one
   field; `from=` is a space-separated set of source states, and may be
   omitted (item 4); `to=` is one target state.
2. **W12.** `field` is an enum-typed field (§4.6 — a named type whose base
   carries `[enum …]`) of a noun the verb `[writes]`; every `from` and the
   `to` is a member of that enum. A conflict is
   `[conflict code=:w12 at=<feature>/<verb>#<field> detail=…]`, reported,
   never first-failure.
3. **Derived ordering, and the terminal report.** Ordering between two
   transitioning verbs is DERIVED: the `to` of one appearing in the `from` of
   another is an after-edge, exactly as a hand-written `kind=ordering` rule
   would declare it. A hand-written ordering rule that CONTRADICTS a derived
   edge is a W4 conflict — two statements of one fact may not disagree. A
   state with no outgoing transition is TERMINAL and is REPORTED in the
   compose report (`[note code=:terminal-state at=<feature>/<noun>#<field> …]`),
   never refused: a terminal state is usually the point.
4. **Fold** (the §4.9 point, no new mechanism). An intent whose `$row@field`
   is not in `from` refuses `cx-err:CXER4868 E_XAP_TRANSITION` naming verb,
   field, the actual state and the allowed ones. A NEW identity (no row)
   admits only a transition whose `from` includes the enum's **initial
   value** — its first declared member, declaration order being meaningful in
   `core/schema.md`'s `[enum …]` — or that omits `from` entirely. The
   committed record carries `field=to` **written by the runtime**, and an
   intent that carries a DIFFERENT value for that field refuses the same code:
   the seed and the module may not disagree about the write.

   A noun that declares no `identity=` (§4.8) has no row to find, so every
   intent over it is the new-record case. That is not a special rule — it is
   what "no identity" means — and a vocabulary that wants its states to
   accumulate says which field addresses a record.
5. **Views.** A transitioning field is facetable by construction — W8 admits
   it without a `[facet]` declaration, because the grammar already knows its
   value domain and that the domain is small.
6. **Additive.** A verb with no `[transition]` is unchanged in every respect.
7. **Several rows on one field are a choice of target** (#1497, RULED:
   STREAM-1). A verb declaring two or more `[transition]` rows on the SAME
   field lets the act choose where the record goes: the act's carried value
   for that field selects the rows whose `to` it is, and only those are checked
   by item 4 — `from` against the row, and the runtime writes the chosen `to`.
   A carried value no row targets refuses `CXER4868` naming the declared
   targets; an act carrying no value for the field is checked against every row,
   as before. This is how a widening relation is declared
   ([`xap_schema_as_data.md`](xap_schema_as_data.md) §3.3: `widen`'s three rows
   on `type`). A field with ONE row behaves exactly as items 1–6 say.

#### §4.12 `[fold …]` — a derived noun's own producer (normative; RULED: 1308-CG-5)

§4.2 made a derived noun **deriver-reserved**: it is computed by a component
bound in the wiring, which reads the constituent streams and emits the noun's
events as an accountable journal actor. That is the right answer when the
derivation is a program. It is the wrong answer when the derivation is a
QUERY — and a readout is almost always a query (#1305). A composed XAP could
not have a readout family at all without shipping a component per readout,
which is behavior travelling as code, and the `[$xap:component]` path could
not run it even then.

A derived noun may now carry the derivation itself:

```
[noun name=by-region derived=true
  [field name=region type=text]
  [field name=orders type=int]
  [from 'orders/order']
  [fold "[?for [in $o 'orders/order'] [group-by $o/region]
          [yield [by-region region=$key orders=[$count $group]]]]"]]
```

1. **Shape.** At most one `[fold]` per noun, and only on a `derived=true` one.
   Its body is a planar comprehension carried as SOURCE, for the same reason
   §4.9a item 2 gives: an unquoted comprehension is content in a document and
   is evaluated on the spot in a program literal.
2. **One comprehension.** `[?for]` is THE comprehension
   (`core/planar_algebra.md`) — this section adds no query surface, and the
   generators name their sources the way §4.1 already names them, by qualified
   noun. What the comprehension may REACH is §4.9b's environment, the same one
   a `[check]` runs in: `cx-stdlib/strings`, `math` and `re`, pre-imported and
   never inherited from whoever called.
3. **W13.** The comprehension's generator sources ⊆ the noun's `[from …]` set
   (W5 extended: provenance is the read-authority envelope, §4.2); the
   comprehension is PURE by the shipped checker — a fold is recomputed on
   read, so an effect inside it would run on every read; and every `[yield]`
   constructs the noun's OWN name carrying only its declared fields. A
   `[fold]` on a noun that is not `derived=true` is a conflict as well: a
   sourced noun is filled by its source, and a fold beside it would be a
   second producer. Each is
   `[conflict code=:w13 at=<feature>/<noun> detail=…]`, reported, never
   first-failure.
4. **The noun is its own producer.** Run assembly no longer raises
   `CXER4875` for a derived noun carrying a `[fold]` — it has a producer, and
   the producer is the declaration. The slice is **recomputed from its
   sources' current slices on read**: pure and deterministic by W13, so the
   answer is the same every time and the algebra's ONE-traversal contract
   holds. Where the comprehension falls in the delta rule's monotone class,
   `planar_delta` maintains it incrementally instead; where it does not, the
   recomputation is the definition and the cost is the read's.
5. **A bound `[deriver]` still overrides.** W7 is unchanged — no grammar verb
   writes a derived noun — and a wiring that binds a deriver to a folded noun
   gets the deriver: its appended route holds records, and a route with
   records is not recomputed. One noun, one producer, and the wiring has the
   last word.
6. **Additive.** A derived noun without a `[fold]` keeps `CXER4875` exactly as
   §4.2 states it. Nothing about `[from …]`, W5 or W7 changes.

#### §4.13 Solitary keys — the report W2 cannot give (normative; RULED: 1190-a, 1190-b)

Keys are the shared rulers owned by no feature, and **W2 checks exactly one
property of them**: that every registration onto one name agrees in value
type. Nothing checks that the NAME is the one the author meant. So a key name
mistyped by one character is indistinguishable from a new ruler — `order-id`
and `order_id` compose green as two rulers, the join the author intended does
not exist, and the first evidence is an empty readout at runtime. That is the
class the W-gate exists to eliminate.

1. **A key carrying exactly ONE registration is REPORTED.** The compose report
   carries `[note code=':solitary-key' at='<feature>/<noun>#<via>' key='<key
   name>' detail=…]` — `at=` locates the single registration, `key=` names the
   ruler. One note per solitary key, ordered by key name, emitted after the
   other notes.
2. **It is a note, never a conflict.** `ok=` is untouched and `compose` does
   not raise: there is no declared key vocabulary to judge a solitary key
   against, and a private field wearing a global name is a legitimate — if
   unwise — choice. A key with two or more registrations is silent.
3. **What it catches, and what it does not.** Counting registrations is
   decidable from evidence the composer already holds, and it catches the
   TYPO class exactly. It says nothing about two features meaning different
   things by one correctly-spelled name; only a declarable key vocabulary can,
   and §4.14 is that vocabulary. A declared vocabulary does not retire this
   report: a solitary key is reported whether or not a vocabulary declares
   it, because a declared ruler only one feature registers onto still joins
   nothing.

#### §4.14 Declared key vocabularies — what a key MEANS (normative; RULED: STREAM-1; cx-private#1199, items 1–3 of #1190)

§4.13 catches a key name spelled two ways. It cannot catch one name meaning
two things: `order-id` registered by a shop as its order number and by a
carrier as its consignment number composes green, W2 agrees (both `text`),
and the join it builds is a join between unrelated records. **Whoever
publishes a key vocabulary owns interop**, so the vocabulary is an artifact a
publisher can publish and a composition can be handed — and the rule is:
**a key's meaning is the vocabulary it cites, and a composition that has been
handed vocabularies holds every registration to them.**

1. **The vocabulary is a document.** `[vocabulary name=… version=…
   [summary …]? [key name=… type=… [meaning '…']]+]` ⊢
   [`xap_schemas/vocabulary.cxs`](xap_schemas/vocabulary.cxs). `name=` is
   one segment under the §2 feature-name pattern (publisher qualification
   with `.`: `acme.keys`); `type=` is a §4.6 field type — the type W2 compares
   — and `[meaning]` is the sentence two publishers agree on. It is published
   as a package of `kind=vocabulary` (distribution spec §1.1, §2): sealed,
   signed, pinned and installed by the same chain every package takes, its
   install gate the vocabulary's own validity (below), its listing the
   `(name, type)` pairs, and it carries no authority (no `[needs]`, no code).
   A vocabulary package is named and versioned as the one document it
   seals, so `pkg:<name>@<version>` cites the package and the vocabulary at
   once.
2. **A key may cite it.** `[key name=order-id via=oid from='pkg:acme.keys@1.2']`.
   The citation is `pkg:<vocabulary-name>`, optionally `@<version>`, optionally
   `#<manifest-hash>` — the §6.2 `pkg:` reference form. Compose compares the
   NAME and, when given, the version; the `#` pin is verified where every
   `pkg:` pin is, by the loader that resolved the reference (distribution spec
   §6.2, `CXER4888`), and compose — pure and env-free — ignores it. The
   composed grammar carries `from=` on the citing `[registration]` verbatim.
3. **Citations agree (always on).** Two registrations onto one key name that
   both cite a vocabulary cite the same vocabulary name — otherwise they
   demonstrably mean different rulers, and it is `[conflict code=:w16
   at=<key> …]` naming both. This needs no vocabulary in hand: the citation is
   data, which is the point of item 3 of #1190. A registration that cites
   nothing agrees with any. A feature set that cites nothing composes exactly
   as before this section.
4. **The opt-in.** `[$xap:compose]` / `[$xap:compose-report]` take
   `{vocabularies: <vocabulary>…, policy: :warn|:fail}` in the trailing
   options map (§8.1) — one `[vocabulary]` document, a list of them, or a
   `[vocabularies …]` element carrying them. A deployment opts in by
   installing vocabulary packages: `[$xap:pkg-install]` writes them into the
   `[xap]` document's `[vocabularies]` section, `[vocabularies policy=fail]`
   (default `warn`) sets the policy, and `[$xap:host]` acquires each pinned row
   and hands the documents to compose (distribution spec §6.3). With no
   `vocabularies:` option nothing in items 5–6 runs. A `policy:` without
   `vocabularies:` refuses `CXER4873`, like every unknown option shape: a
   policy over no vocabulary is a check that checks nothing.
5. **Held to the vocabularies (opt-in).** Each is `[conflict code=:w16 …]`,
   reported, never first-failure:
   a. a `from=` naming no supplied vocabulary (or a supplied one at a
      different version than the citation's `@version`);
   b. a `from=` naming a supplied vocabulary that does not declare the key;
   c. a registration whose field type is not the type the vocabulary that
      governs it declares — the cited one, else the one supplied vocabulary
      declaring the name;
   d. a key name declared by two supplied vocabularies of DIFFERENT names,
      registered without a `from=`: the name means two things here and the
      registration must say which;
   e. two supplied vocabularies of the SAME name declaring one key with a
      different type or meaning: a released key is immutable across a
      vocabulary's versions — a version may add keys, never re-mean one.
6. **An undeclared key (opt-in, by policy).** A registration onto a name no
   supplied vocabulary declares is `[note code=':undeclared-key'
   at='<feature>/<noun>#<via>' key='<name>' detail=…]` under `policy: :warn`
   (the default) and `[conflict code=:w16 at='<feature>/<noun>#<via>' …]` under
   `policy: :fail`. Under `:warn` it never moves `ok=` (§8.1).
7. **The vocabulary's own validity** — refused `CXER4873` when handed to
   compose, `CXER4880` at `pkg-seal` (the kind-aware §2 check) and
   `CXER4884` at the install gate: a `[vocabulary]` with no `name=` or
   `version=`, no `[key]`, a key with no `name=`/`type=`/`[meaning]`, or one
   key name declared twice.

## §5. One language — bare-term resolution ρ

The composed grammar is not just a merged registry; it is the **single interaction
language**. A principal or agent utters terms without caring which feature owns them
("highlight the stock-outs", `[do highlight …]`). Resolution is normative and
deterministic:

```
ρ(term, args, context) → qualified-verb | [!ambiguous-verb candidates=…] | [!unknown-verb term=…]
```

1. **Qualified always wins.** `[do inventory/recount]` (or the spoken "inventory's
   recount") resolves by lookup; steps 2–4 never run.
2. **Unique owner.** If exactly one feature in the composed grammar defines the bare
   term, resolve to it.
3. **Context narrowing** (in order, first unique winner):
   a. the feature owning the **panel in focus** (foreground, then containing surface);
   b. the feature(s) owning the **nouns bound in `args`** — if the argument bindings
      touch nouns of exactly one candidate, resolve to it;
   c. the candidate whose `reads`/`writes` sets are satisfiable in the current surface
      (candidates whose nouns are not present at all are dropped).
4. **Ambiguity is a value, not a guess.** If more than one candidate survives, ρ yields
   `[!ambiguous-verb term=… candidates=[…qualified…]]`. The composer/Radar MUST turn
   this into a disambiguation prompt (the fuzzy-human → precise-intent loop,
   `xap.md` §18.2); a client MUST NOT auto-pick. If zero candidates exist,
   `[!unknown-verb]`.

Resolution happens **before** the cascade: what commits to the journal is always the
qualified intent (attribution and audit are exact); the bare term is surface
convenience only.

> **N-COMPOSE-1 (no silent rebinding).** Extending a composed grammar (enabling or
> installing a feature) never silently changes what an utterance means: for any
> `(term, args, context)` that resolved to qualified verb *v* before the extension,
> ρ afterwards yields either *v* or an `[!ambiguous-verb]` value that lists *v* among
> the candidates. It never resolves to a different verb without a prompt. Qualified
> utterances are absolutely stable (step 1 is untouchable by extension).

N-COMPOSE-1 is the formal content of "seamless integration": plugging features in can
only ever *add* things to say and, at worst, ask you which of two meanings you intended
— it can never make yesterday's sentence quietly do something else.

---

## §6. Effect signatures & governance under composition

**Derived verbs compose their signatures deterministically.** A composite feature's
verb declares the constituent verbs it invokes — `[constituents <qualified-verb> …]`
in its `[verb …]` block (this is also the N-COMPOSE-2 grant set, and it lands in the
composed grammar's `[constituents]`, `grammar.cxs`). Its signature floor derives from
them:

- `effect` — `act` if any constituent it invokes is `act`, else `arrange` if any is
  `arrange`, else `observe`. (Writes domain state anywhere ⇒ act; touches composition
  structure ⇒ arrange; pure read ⇒ observe.)
- `scope` — `shared` if any constituent is `shared`, else `local`.
- `consequence` — the maximum along `none < reversible < irreversible`.

Hand-declared signatures on derived verbs MAY *strengthen* (raise consequence, widen to
shared) but MUST NOT weaken the derived floor; a weaker declaration is a W5-class
conflict.

**The undeclared effect (normative; RULED: 1259-g1).** A `[verb …]` with no
`effect=` is read as `effect=act` by every **reader** of a feature document —
`ux:form`, `[$xap:emits-of]`, `[$xap:cohesion]` — so the readers of one clause
cannot drift apart on what a minimal document means; `compose` MAY still REQUIRE
an explicit `effect=` for **admission**, and does. Strictness belongs at the
gate, and a reader stays total: its one refusal is that its subject is not a
feature or grammar document at all.

**Membership (normative; RULED: 1259-i).** The readers agree on WHICH verbs a
feature offers, not only on what each one is called: the offered set is every
verb that is **not `observe`** — `act`, `arrange`, and the undeclared effect
that the paragraph above reads as `act`. `[$xap:emits-of]` applies that test in
**both** arms, feature and composed grammar, with the same parameter walk, the
same fallback and the same `offered=false` skip; `ux:form` projects a submit
form for exactly the same set, refusing only `observe`. An `arrange` verb
touches composition structure rather than domain state, but it is still
something a principal INVOKES — the canonical one is `highlight` — so excluding
it from the derived vocabulary would let a panel whose `emits:` is derived offer
strictly less than the same panel's hand-written block.

> **N-COMPOSE-2 (no authority amplification).** Emitting a composite/derived verb
> requires **every grant its constituent verbs require**. Composition never launders
> authority: wrapping `door/unlock` inside a friendly composite does not lower the
> grant, the consequence gate, or the guardian condition that `door/unlock` itself
> demands. The PEP evaluates the constituent set, not the wrapper's name.

Grants attach to qualified verbs/nouns and pass through composition **unchanged** —
governance is finer than the feature (composition model §6) and is orthogonal to the
merge. The dial, envelopes, and guardian conditions all key on qualified names, so
nothing about them is composition-sensitive.

### §6.1. The intent's parameter list — a verb's signature is in its own grammar

> **N-COMPOSE-7 (self-describing signature).** A verb's `[intent [do :<verb> …]]`
> clause carries the verb's **parameter list**: one `[<param>]` per value the
> emitted intent takes, in emission order.
>
> ```
> [verb name=place-order effect=act scope=shared consequence=reversible
>  [intent [do :place-order [id] [customer] [promised-at]]]
>  [writes order]]
> ```
>
> A verb's documentation clauses — `[summary …]` and `[doc …]` — ride the composed `[verb …]` **as authored**, after the structural clauses; a verb authored without one carries none. A composed grammar is the only artifact a consumer of the composition holds, and the agent-tool projection (`cx-x/tools` §1) refuses a verb without a summary, so a composition that dropped them could only ever be refused *(RULED: 1352-g, #1352)*.
>
> A grammar in which a verb's parameters are knowable **only** from a client's
> component registration is not well-formed under this clause: the feature
> document would be an incomplete description of the feature it defines, and two
> clients would be free to disagree about the verb's arity with nothing to
> adjudicate between them.

**The composed grammar CARRIES the list (normative — RULED: 1268).** Each composed
`[verb …]` entry gains a `[params 'a b']` child holding the declared parameters in
**emission order** — unlike `[writes]`, the order *is* the declaration, and a
consumer reporting arity reads positionally. A verb declaring the bare
`[intent [do :v]]` emits **no** `[params]` child: that is this clause's documented
fallback to the written noun's fields, and a consumer must be able to tell it from
a verb that declares an empty list, which the clause cannot express. Until this,
the `[intent]` clause was validated for presence and then discarded, so the claim
above — that the list "exposes exactly `(a, b)` to a consumer, in that order" —
held for no consumer reading the grammar, and each of them inferred arity from the
written noun instead, which is the inference this clause exists to replace.

**Why this is a grammar rule and not a client convention.** A feature document is
the single statement of what a feature *is* (§1: everything here is data). The
effect signature already lives there because the PEP needs it; the reads/writes
sets already live there because the read model needs them. The parameter list is
the same kind of fact and had the same claim on the document — it was simply
missing, and every consumer that needed it was inferring it instead.

The inference in question is **the noun a verb `[writes]`**. It is the best
guess available from feature documents alone, and it is wrong in the ordinary
case: a noun carries the fields of the *record*, a verb takes the arguments of
the *act*, and the two differ wherever the record holds anything the actor does
not supply — an assigned id, a server clock, a computed total. A consumer
inferring from the noun therefore over-offers, and does so silently.

**Consumer obligation (normative).** A consumer that needs a verb's parameters:

1. MUST use the declared list when the `[intent]` clause states one;
2. MAY fall back to the written noun's fields when it does not — degrading to
   the previous, over-offering behaviour rather than to an empty signature, so
   that a document predating this clause still projects something usable;
3. MUST NOT treat the fallback as authoritative — in particular it MUST NOT
   report a verb's arity from the noun as though the grammar had declared it.

**Composition.** The parameter list passes through composition **unchanged**,
qualified with its verb (§2). A derived verb declares its own list; unlike the
effect signature (§6) there is no floor to derive, because a wrapper's arguments
are not the union of its constituents' arguments — a composite exists precisely
to take fewer, or different, arguments than the verbs it invokes.

*Provenance: #787 DP1 ruling 4b (owner, 2026-08-17). The projection under
`cx-x/ux` was the consumer that surfaced it: the grammar path of `ux:form`
(then the separate `feature-form` entry, retired by #1217) derived a form's
fields from the written noun and offered five controls for a verb that takes
three, with the runtime discarding the extra two.*

---

## §7. Requirements under composition

Requirement ⟺ verb traceability (authoring process §2) lifts to the composed grammar:
every qualified verb still traces to a requirement in its owning feature's spec, and a
**composite feature carries its own requirements** for its derived verbs/nouns (it is a
feature; the closure law is not just structural). The composed grammar therefore has
full requirement coverage by construction — there is no such thing as a composed verb
with no requirement behind it. Acceptance criteria remain the conformance fixtures of
their owning feature; composition adds only the fixtures of this spec (§9).

---

## §8. The composed grammar as data — `grammar.cxs`

The output of `compose` is a document `[grammar …]` validating against
[`xap_schemas/grammar.cxs`](xap_schemas/grammar.cxs) (draft alongside the other three):

- one `[verb]` / `[noun]` entry per qualified member, each carrying
  `feature=` **provenance**; a verb withdrawn by a binding's SELECT
  (§4.3a) additionally carries `offered=false why='…'` — present in the
  grammar, refused at ρ; a noun carries its `[views]` declaration verbatim
  (§4.5), so what may be sorted, faceted, and hidden is readable from the
  grammar alone, **its `[field]`s** (name, type, and `repeats` / `label` /
  `axis` / `doc` as authored), its feature's `[types]`, and its `identity=` /
  `known-by=` (§4.6–§4.8) — so a served grammar is sufficient for a surface
  without re-reading the feature documents it is the projection of;
- the merged `[frames]` / `[keys]` tables with every registration listed
  (`feature=` + `via=` per registration, and `from=` where the registering
  feature cites a vocabulary, §4.14) — the join seams made visible;
- the scoped `[rules]` set;
- a `[bare-terms]` index: every bare term → its candidate set (the precomputed input
  to ρ, and the artifact a client/agent reads to know "what can be said here") —
  **not-offered verbs are excluded from it** (§4.3a), which is what makes the
  index answer its own question honestly.

Consumers: the **composer feature** (composition model §11.3) reads it to compose;
the **Radar/resolver** reads it for context→candidate ranking; **clients** read it as
the control-vocabulary source; the **feature-distribution gate** reads it to run W1–W6
against a candidate install; **`cx validate`** checks it like any `.cxd ⊢ .cxs` pair.
It is a *projection* (recomputable from the feature specs), never hand-edited, and
deterministic per §3.1 — hence cacheable and content-addressable by its Tier-1 hash.

### §8.1. Function surface (pure) & error codes

The pure, deterministic, env-free functions on `cx-xap` (no journal, no PEP, no
clock — composition is a function of its inputs):

| Function | Signature → result |
|---|---|
| `[$xap:compose FEATURE … OPTS?]` | variadic over parsed `[feature …]` documents (each `⊢ feature.cxs`), with an OPTIONAL trailing map (RULED: 1359-b): `{selection: <the deployment's [features …] element>}` runs §4.3b's three fulfilment checks (`cx-err:CXER4903/4904/4905`) beside the W-gate; omitted — every existing caller — they do not run at all. `{vocabularies: …, policy: :warn|:fail}` (RULED: STREAM-1, cx-private#1199) hands the composition its declared key vocabularies and runs §4.14 items 5–6; omitted, they do not run. Returns the composed `[grammar …] ⊢ grammar.cxs`. **Zero features raises `cx-err:CXER4874`** — see §3.1's identity row: ∅ is an operand, not the absence of operands, and a composition of nothing is refused rather than reported green. A W-gate violation raises `cx-err:CXER4870` whose error value carries **every** violation as a `[conflict code=:w1…:w16 at=… detail=…]` entry (not first-failure). A FULFILMENT violation carries its own entry kind beside that one (normative; RULED: 1359-b): `[fulfilment code=cx-err:CXER4903|4904|4905 at=… detail=…]`, one per violating pair and every one of them, because `[conflict code=]`'s vocabulary is the closed `:w1…:w16` **plus `:empty`** set and a fulfilment refusal is not a W-gate violation wearing a new number. The raise takes its code from the first class that has a violation, checks running 1 → 2 → 3. A non-`[feature]` argument raises `cx-err:CXER4873`, and so does an unknown key in the trailing map — the option set is closed. |
| `[$xap:compose-report FEATURE … OPTS?]` | same inputs, the optional trailing `{selection: …}` map included; **never raises on conflicts** — returns `[compose-report ok=<bool> [conflict …]* [note …]*]`. A `[note code=:… at=… detail=…]` is a REPORT, not a violation: it never moves `ok=`, and `compose` (the enforcing face) neither raises on one nor carries one — the notes are the gate telling the author something worth knowing about a grammar that composed. **These are the only two answers a report gives about a COMPOSED grammar**: a conflict moves `ok=`, a note does not, so an observation about a grammar that composed is ALWAYS a note and never an element of its own. A report over a SELECTION carries the third entry kind the row above names — `[fulfilment code=… at=… detail=…]`, the same entries `compose` raises with — and reports `ok=false` on any of them, which is how the agreement law holds across §4.3b's checks too (RULED: 1359-b). The note vocabulary is `:identity-ambiguous` (§4.8), `:terminal-state` (§4.11), `:solitary-key` (§4.13) and `:undeclared-key` (§4.14). A note's `at=` shape is determined by its `code=` (`<feature>/<noun>` for `:identity-ambiguous`, `<feature>/<noun>#<field>` for `:terminal-state`, `:solitary-key` and `:undeclared-key`), and a code may carry ONE further attribute where it names what that attribute holds — `:solitary-key` and `:undeclared-key` carry `key=`. The tooling face of the gate (the distribution installer and the composer show this *before* anything wires); `compose` is the enforcing face. The two MUST agree: `compose` raises iff `compose-report` has `ok=false`. **Zero features therefore reports `ok=false`** carrying a single `[conflict code=:empty at='(no features)' detail=…]` — the `code=` vocabulary is `:w1…:w16` **plus `:empty`**, which is a vacuity refusal rather than a W-gate violation. Both faces decide it through the SAME predicate, so the agreement law holds by construction and not by parallel edits. |
| `[$xap:resolve GRAMMAR TERM CONTEXT?]` | ρ (§5). `TERM` is the bare or qualified verb term (string). `CONTEXT` is a map making the §5 narrowing inputs explicit: `{focus: <feature>, nouns: [<qualified-noun>…], present: [<feature>…]}` — the focus panel's feature, the nouns bound in the utterance's args, the features present on the surface; all optional. Returns the qualified verb name (string, e.g. `'orders/highlight'`). Ambiguity raises `cx-err:CXER4871` with `candidates=(<qualified>…)` on the error value; an unknown term raises `cx-err:CXER4872`. |
| `[$xap:grammar-hash GRAMMAR]` | the Tier-1 content hash (hex string) of the composed grammar under canonical form — the §3.1 equality oracle and the distribution spec's §7 supply-chain witness. |
| `[$xap:instantiate ARCHETYPE BINDING]` | §4.3: pure — the archetype `[feature …]` document plus an `[instance …] ⊢ instance.cxs` binding yields the **effective `[feature …]`** (with its `[instantiated-from …]` provenance child), or raises `cx-err:CXER4877/4878/4879` per the refinement contract. The checks are **total**: the raise carries the first violation's code and sentence and NAMES every further violation, rather than stopping at the first — the same choice `compose` makes for W1–W15, and the structured form of that list is `[$xap:instantiate-preflight]` (RULED: 1255-a). Compose receives the result as an ordinary feature. |
| `[$xap:instantiate-preflight ARCHETYPE BINDING]` | §4.3: pure, **report-first** — the same gate `instantiate` enforces, read rather than applied. Returns `[instantiate-preflight ok=<bool> instance=… of=… archetype=… [refinement status=<clean\|refused\|redundant> code=<cx-err:CXER4877\|4878\|4879>? at=… detail=…]*]`: one entry per refinement of the binding, in binding order, and **`status=` has exactly those three values**. `clean` applies, `refused` may not (and `code=` says which law refused it), `redundant` applies to a floor the archetype already holds — it moves nothing, so a re-bless may drop that line from the binding. A stale `of=` pin is itself a `refused` entry (`at='instance of=<pin>'`) and the refinements are classified anyway, which is what lets a vendor ask *which* of a fleet's bindings a candidate archetype would break and *on which refinement* instead of losing the fleet at the first tenant. **The two faces MUST agree: `instantiate` raises iff the report has `ok=false`**, and they decide it through the SAME validation pass (`XapInstPlan`), so the agreement law holds by construction and not by parallel edits — the `compose`/`compose-report` law of the row above, applied to the grammar plane. Ill-formed INPUT still raises in both faces (a non-`[feature]` argument, a document that is not an `[instance …]`, a missing `name=`/`of=`), exactly as `compose-report` still raises `cx-err:CXER4873`: a report about a document that is not a binding would be a report about nothing. RULED: 1255-a. |
| `[$xap:cohesion FEATURE]` | §4.4: pure — the feature's internal graph under the R8.9 edge set, as a report value: `[cohesion-report feature=… components=N [component [member kind=… name=…]…]… [edge kind=… a=… b=…]*]`. Report-first (never refuses); two components are two features wearing one name, and the components ARE the split it would accept. |

**Error codes** (from the `cx-xap` band — registered `CXER4850–4879`
after the 2026-08-05 xap.md §8 amendment (audit C5: the original
`…–4949` proposal yielded `4890–4949`); next free block after the
approved §8 registry's `…4862`; fold into that registry at graduation):

| Code | Symbol | Raised when |
|---|---|---|
| `cx-err:CXER4864` | `E_XAP_VERB_NOT_OFFERED` | ρ (§4.3a, RULED: AD-1): the resolved verb is carried by the grammar with `offered=false` — a binding's SELECT withdrew it from this deployment. The error value carries `term=`, the qualified `verb=`, and the binding's authored `why=`. Distinct from `CXER4872` on purpose: the verb exists and this deployment does not offer it. |
| `cx-err:CXER4865` | `E_XAP_RULE_REFUSED` | the pre-commit enforcement point (§4.9, §4.9a): a rule's `[check]` predicate answered false (or an `[err]`) for this intent — the error value names the qualified rule and carries its `[statement]`. Nothing is appended. |
| `cx-err:CXER4866` | `E_XAP_CARDINALITY` | the pre-commit enforcement point (§4.9, §4.10): the record for this identity would fill more of a cardinality group than `max`, or a `min ≥ 1` group would gain a second alternative — the error value names the rule and the alternatives present. Nothing is appended. |
| `cx-err:CXER4867` | `E_XAP_FIELD_TYPE` | the pre-commit enforcement point (§4.9, §4.6): an intent field's value does not satisfy the type its noun field declares — the error value names the qualified noun field, the type, and the value. Nothing is appended. |
| `cx-err:CXER4868` | `E_XAP_TRANSITION` | the pre-commit enforcement point (§4.9, §4.11): the record's current state is not in the verb's declared `from` set, or the intent carries a value for the transitioning field that differs from the declared `to` (with several rows on the field: that no row targets — §4.11 item 7) — the error value names verb, field, actual and allowed. Nothing is appended. |
| `cx-err:CXER4869` | `E_XAP_PARAM_UNDECLARED` | the pre-commit enforcement point (§4.9, §6.1 N-COMPOSE-7; RULED: 1268-b, 1268-c2, 1268-d): the act carries a field the verb's declared parameter list does not name — the error value names the qualified verb, the offending `field=`, and the declared list. **First** in the §4.9 order: a field the grammar cannot account for makes every later class meaningless. A **missing** declared field is admitted (RULED: 1268-b), and a verb declaring no list (the bare `[intent [do :v]]` fallback) is exempt. Nothing is appended. **This code completes the §4.9 sub-band `4865–4869`: the sub-band is FULL, and the next refusal class at this point needs a band decision.** |
| `cx-err:CXER4870` | `E_XAP_COMPOSE_CONFLICT` | the W-gate rejects — error value carries all `[conflict]` entries (§4) |
| `cx-err:CXER4871` | `E_XAP_VERB_AMBIGUOUS` | ρ: >1 candidate survives narrowing — `candidates=` lists them (§5); the composer MUST prompt, never pick |
| `cx-err:CXER4872` | `E_XAP_VERB_UNKNOWN` | ρ: zero candidates (§5) |
| `cx-err:CXER4873` | `E_XAP_FEATURE_INVALID` | a `compose`/`compose-report` argument is not a schema-valid `[feature …]` document |
| `cx-err:CXER4874` | `E_XAP_COMPOSE_EMPTY` | `compose` is given **no features at all** (§3.1 identity row) — a gate over the empty set has verified nothing, so it refuses instead of returning the unit. `compose-report` reports `ok=false` with `[conflict code=:empty …]`. This refuses the *call*, never a feature: any composition with at least one feature proceeds to the W-gate as before, however little that feature declares. |
| `cx-err:CXER4875` | `E_XAP_DERIVED_UNPRODUCED` | run assembly (§4.2): a `derived=true` noun of the attached grammar has no bound `[deriver]` **and no `[fold]` of its own** (§4.12 — a folded noun IS its producer) — the error value names **every** unproduced noun. Also raised when a `[deriver]`'s `produces=` does not resolve to a `derived=true` noun of the grammar, or when two derivers bind one noun. |
| `cx-err:CXER4876` | `E_XAP_DERIVER_READ_OUTSIDE_FROM` | run assembly (§4.2): a bound deriver's declared read slice falls outside its noun's `[from …]` set — provenance is the read-authority envelope. |
| `cx-err:CXER4877` | `E_XAP_ARCHETYPE_REPURPOSE` | instantiate (§4.3): the binding gives an inherited name a different meaning — an `[add]` colliding with an inherited name, or a refinement naming a member the archetype does not declare. |
| `cx-err:CXER4878` | `E_XAP_ARCHETYPE_LOOSEN` | instantiate (§4.3): the binding weakens an inherited rule, type, or effect signature — a `[tighten]` that widens any axis. Substitutability is the reason; there is no escape hatch. |
| `cx-err:CXER4879` | `E_XAP_INSTANCE_INVALID` | instantiate (§4.3): the `of=` pin does not match the archetype document's content address, or the binding document is malformed. |

Conformance fixtures for this section live at `conformance/xap/xap-compose.cxd`
(authored spec-first; the M0 engine — pure env-free builtins in
`vcx/code/stdlib_xap.v` — runs them green and the gate manifest enforces them).

### §8.2. Runtime integration — the composed grammar at the PEP

The composed grammar becomes **operative** when it is attached to a runtime:
`[$xap:run {… grammar: G}]` accepts the composed `[grammar …]` document (the §8
projection) and pins it as that runtime's control vocabulary. Attachment changes
the emit cascade in exactly the two ways this spec already mandates:

1. **Resolution before the cascade (§5).** Every emitted intent's verb term is
   resolved through ρ against the attached grammar *before* the PEP runs: a
   qualified term must exist in the grammar (else `cx-err:CXER4872`); a bare
   term must resolve uniquely (surviving ambiguity raises `cx-err:CXER4871`
   with `candidates=` — the runtime never guesses, exactly like
   `[$xap:resolve]`); a term resolving to a verb the grammar marks
   `offered=false` raises `cx-err:CXER4864` with the binding's `why=`
   (§4.3a, RULED: AD-1) — which is how a deployment's SELECT reaches the
   wire, the emitter, and the agent-tools face through the one PEP rather
   than through three filters; and the **committed journal event carries the
   qualified intent**, so attribution and audit are exact even when the
   surface utterance was bare.
2. **N-COMPOSE-2 at the PEP (§6).** For a derived verb, the PEP evaluates the
   **transitive constituent grant set** — the leaf (non-derived) verbs reached
   by following `[constituents]` through the grammar — and admits the emit only
   if the actor holds *every* leaf grant over that constituent's slice. The
   wrapper's own name is never consulted: a grant naming the composite conveys
   nothing, and a denial names the missing **constituent**, exactly as emitting
   that constituent directly would. A constituent naming a verb absent from the
   grammar is required literally (fail-closed; the W5 existence check makes
   this unreachable for gate-passed grammars). Constituent cycles are
   W5-rejected at compose time, so expansion terminates on gate-passed input
   (the expander still carries a visited set — defense, not semantics).

`[$xap:why-allowed]` answers over the same set: for a derived verb it reports
`allowed=true` iff every leaf-constituent decision permits — it never reports
the wrapper as allowed while a constituent grant is missing.

A runtime with **no** attached grammar keeps the pre-composition cascade
semantics (bare verbs route by component `emits`; back-compat for the bundled
demos). Attachment is what switches on §5/§6 enforcement — compose-gate time
(load, summon, install) is exactly when a grammar is (re)attached.

Conformance: §9 family 6 (same fixture corpus, `xap-compose.cxd`).

#### §8.2a The bitemporal read — `{at-seq, valid-at}` (normative; RULED: 1308-CG-6)

`[$xap:state RUNTIME PATH]` gains an optional third argument, a map naming the
two axes [`core/bitemporal.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/bitemporal.md) already fixes:

```
[$xap:state $rt '/rate' {at-seq: 12}]                          ; the fold at journal point 12
[$xap:state $rt '/rate' {valid-at: '2026-03-01T00:00:00Z'}]    ; what was true then
[$xap:state $rt '/rate' {at-seq: 12, valid-at: '2026-03-01T00:00:00Z'}]
```

1. **`at-seq: N`** folds to a point in the journal: the records committed at or
   before `N`. A compaction SUMMARY has no seq of its own — it stands for
   records already folded away — so it is kept at every `N`: a read never sees
   less than what compaction has already made permanent.
2. **`valid-at: T`** keeps the records whose declared interval contains `T`.
   The interval is the one §4.7 declares — half-open `[from, to)`, open end =
   the field ABSENT — so a record is kept when `from ≤ T` and (`to` is absent
   or `T < to`). The axis field NAMES come from the attached grammar, which is
   where the noun declares them; a runtime with no grammar, or a noun with no
   `axis=`, filters nothing rather than guessing which of its fields meant
   time.
3. **The two are independent and compose.** Given together they intersect, and
   that intersection is the bitemporal question: *what did we believe at
   journal point N about what was true at T*. Neither implies the other.
4. **`as-of` is not minted.** `core/bitemporal.md` L118 names this read
   `{at-seq, valid-at}`, and one spelling for one thing is the whole reason the
   axis is in the grammar rather than in each vocabulary.
5. **The §2.9 correction taxonomy is folded here** (`[supersedes hash=]` with
   `:assertion | :correction | :amendment`, L117; RULED: 1310-a, 1310-b,
   1310-c). A projection that disagrees with its source about what the record
   *says* is a second store with the same name, so this read applies the same
   collapse [`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) §3.8 does, in the same
   order:
   - **A given `valid-at` ENGAGES the collapse; `at-seq` alone does not.** The
     raw TX cut parses no payload and is byte-identical to what it always was.
   - **Every in-cut `:correction` excludes its target across its whole valid
     extent** — a corrector's own later supersession never restores its target
     (restoring a corrected fact is a NEW assertion). **Every in-cut
     `:amendment` clamps its target's `valid-to` to the amender's own
     `valid-from`** — the amender's declared `axis=valid-from` FIELD, since
     that is where an xap noun carries it — and the **earliest clamp wins**.
     `:assertion`s coexist; nothing is superseded.
   - **The linkage keys on the JOURNAL's entry content address.** A committed
     record carries that address beside it — the fold never stamps a
     bookkeeping field into a record the vocabulary never declared, exactly as
     `at-seq`'s commit seq is kept beside rather than inside. The address is
     the journal's own, threaded through the `[receipt]`
     ([`fabric.md`](fabric.md) §7): one hash, owned by the module that chains
     it, and xap computes none of its own. §3.1.1 boot replay reads it off the
     entry, so the taxonomy keeps applying across a restart.
   - **Instant carriers decode to NANOSECONDS** through the journal's one
     datetime core, never compared lexicographically: mixed date/datetime
     grains, fractional seconds and UTC offsets make a lexicographic compare
     unsound, and the amendment clamp is a comparison against the very axis
     the filter uses, so carrying one in ns and comparing the other as text
     would make them disagree inside one read.
   - **Refusals are the journal's, verbatim** —
     `cx-err:CXER4618 E_JOURNAL_TEMPORAL_INVALID` under an ENGAGED read, for a
     `[supersedes]` with no `hash=`, a `hash=` that is not a content address, a
     `relation=` outside the two atoms, an `:amendment` with no close point of
     its own, and a non-temporal or `null` axis carrier. A malformed
     `opts.valid-at` is the CALLER's argument and refuses as one.
   - **An engaged read that cannot RESOLVE a linkage refuses rather than
     skipping it** (RULED: 1310-c): an unbound runtime has no journal and
     therefore no addresses, and the refusal names the binding as the missing
     thing. Silently ignoring the correction would be the reported defect
     reproduced one layer along, wearing a plausible answer.
   - **Below the compaction window the journal read is the authority.** A
     correction naming a record compaction has already folded away has nothing
     to drop, exactly as an out-of-cut target is inert in `journal.md` §3.8;
     the summary is not a validity-bearing record.

#### §8.2b The act-history read — `{acts: true}` (normative; RULED: STREAM-1, INT-13 letter (a); cx-private#1290; case xap-compose-1290)

A slice record carries the verb's declared fields and the actor (§4.7) — never
the verb that produced it, so a slice several verbs write (open/amend/close,
create/retire) folds a retire that reads exactly like an amend that carried
only the identity. The fold therefore keeps the **qualified verb** of each
commit BESIDE its record, as it keeps the commit seq (§8.2a, never a
bookkeeping field stamped into the record), and the third argument reads it:

```
[$xap:state $rt '/thing' {acts: true}]            ; ([act verb='thing/create' seq='1' {…}] [act verb='thing/retire' seq='2' {…}])
[$xap:state $rt '/thing' {acts: true at-seq: 1}]  ; the history to journal point 1
```

1. **One `[act verb='<feature>/<verb>' seq='<N>' RECORD]` per committed record,
   in log order**, the record exactly as the fold holds it and **not merged by
   identity**: §4.3's one-record-per-identity read answers what is true now;
   this read answers how it got there. A deriver's commit carries
   `verb='derived'`.
2. **`at-seq` cuts the history** at a journal point, as it cuts the state. A
   compaction summary, which has no commit of its own, leads the history as
   `[act summary=true RECORD]` at every cut, and records a §3.1.1 checkpoint
   restored — whose commits the checkpoint does not carry — follow it as
   `[act checkpoint=true RECORD]`.
3. **`valid-at` refuses** (`cx-err:CXER4852`): it engages the correction
   collapse over what is currently true, which a commit history is not; read
   the state without `acts:` for a valid-at view.

#### §8.2c The record's own keys — `actor` reserved, a text field a string (normative; RULED: STREAM-1; cx-private#1799, #1803 item 5; cases xap-compose-1799, xap-compose-1803)

1. **`actor` is reserved.** Every slice record holds the committing principal
   under `actor`, so a field of that name would put one key in one record
   twice. A noun field named `actor` refuses at compose (`cx-err:CXER4873`),
   and an emits act field named `actor` refuses at `$xap:component`
   (`cx-err:CXER4852`); a record keeps one key per name (case
   xap-compose-1799).
2. **A text field answers a string, live and on replay alike.** The record a
   §3.1.1 replay re-reads from the journal's canonical form answers every value
   of the same kind as the live fold did: a text field is a `string` in the
   runtime that committed it and in a second runtime replaying the same
   journal, a bare word in a live intent included (case xap-compose-1803).

---

## §9. Conformance fixtures (to author with the implementation)

Fixture families, each an executable `.cxd` case (acceptance-criteria style, run by the
toolchain):

1. **Algebra** — commutativity/associativity/identity/idempotence over 3 toy features
   (structural equality of composed documents under canonical form).
2. **Namespace** — two features with same-named verbs/nouns compose cleanly; both
   qualified members present; bare-term index lists both.
3. **W-gate** — one fixture per W1…W5 violation, each asserting the exact
   `[!compose-conflict]` code + `at=`; a multi-violation fixture asserting *all*
   conflicts are reported.
4. **ρ-resolution** — unique-owner; focus-narrowing; args-narrowing; ambiguity value
   (asserting candidate list); unknown term; qualified bypass.
5. **N-COMPOSE-1** — a before/after pair: utterance resolves to `orders/highlight` with
   orders alone; after enabling `stock-outs`, the same utterance yields
   `[!ambiguous-verb]` containing `orders/highlight` — and asserts it does **not**
   silently resolve to `stock-outs/highlight`.
6. **N-COMPOSE-2 / runtime integration (§8.2)** — a composite wrapping a
   high-consequence verb: emitting it without the constituent grant is
   PEP-rejected exactly as the constituent would be (the denial names the
   constituent); granting the *wrapper's* name conveys nothing; granting every
   leaf constituent admits the emit; the grant set expands transitively through
   nested composites; with a grammar attached, a bare emit resolves through ρ
   (unique → the committed event is qualified; ambiguous → `CXER4871`; unknown
   → `CXER4872`); `why-allowed` on a composite reflects the constituent
   decisions, never the wrapper.
7. **Signature derivation** — derived verb over observe+act constituents derives
   `act`/`shared`/max-consequence; a weakening declaration is rejected.
8. **N-COMPOSE-7 (parameter list)** — a verb declaring `[intent [do :v [a] [b]]]`
   exposes exactly `(a, b)` to a consumer, in that order, regardless of the
   fields of the noun it writes; the same verb with a bare `[intent [do :v]]`
   falls back to the written noun's fields; a consumer reporting arity
   distinguishes the declared case from the fallback. Pinned against
   `reference/shop/` (below), whose act verbs declare their lists.
9. **Worked reference-instance case** — **LANDED** at `reference/shop/`
   (#726), pinned by the `test_reference_app_*` family in
   `vcx/tests/xap_umbrella_test.v`. Two base features (`orders`,
   `shipments`) that know nothing about each other + the composite
   (`delayed-shipment`) that joins them over the shared `order-id` key and
   `time` frame: composes clean through this gate, both faces agreeing; the
   derived `delay-alert` noun resolves; the derived verb's signature is
   taken from its constituents rather than declared; ρ is exercised over a
   bare term the two bases deliberately share, so ambiguity, the qualified
   bypass and N-COMPOSE-1 are all demonstrated on the same pair; and a base
   feature reaching across to another's verb is refused as a W4 conflict.
   (This succeeds the external reference XAP that validated the model
   before it became an independent project.)
10. **Derivation (§4.2)** — the deriver folds its sources and the derived
   noun's route fills under `actor: deriver:<name>` (the positive case); a
   grammar with a `derived=true` noun and no bound deriver refuses assembly
   with `CXER4875` naming the noun; a verb declaring `[writes]` on a
   derived noun is a W7 compose conflict; a deriver whose declared reads
   escape `[from …]` refuses with `CXER4876`. Pinned against
   `reference/shop/` (the `detect` deriver producing
   `delayed-shipment/delay-alert`).
11. **Instantiation (§4.3)** — one archetype, two genuinely different
   bindings, both effective documents compose clean (the positive pair —
   pinned against `reference/archetypes/`); a stale `of=` pin refuses
   `CXER4879`; an `[add]` colliding with an inherited verb refuses
   `CXER4877` (the repurpose trap); a widening `[tighten]` refuses
   `CXER4878` (the loosen trap); a re-bless (the pin moved to the v2 base)
   re-checks the whole contract — the fix propagates to the re-blessed
   instance while the un-re-blessed sibling keeps its pinned base
   byte-identically.
12. **Selection (§4.3a, RULED: AD-1)** — an archetype whose binding
   withdraws one act verb: the effective document keeps the verb and gains
   `[selection]`; the composed grammar carries it `offered=false why='…'`
   and OMITS it from `[bare-terms]`; `resolve` on the qualified name raises
   `CXER4864` carrying that `why=`, and on the bare name raises the same;
   the same bare term with an offered same-named verb in another feature
   resolves to that one instead; an emit through an attached grammar is
   refused at ρ before the PEP; and the W16-b surface gate accounts for the
   verb with NO surface-side `[not-offered]`. Negatives: an `[offer]`ed
   verb is unaffected on every one of those points, and a `[selection]`
   naming a verb the document does not declare refuses `CXER4873`.
13. **Granularity (§4.4)** — the reference estate under the cohesion
   instrument: `orders`/`shipments`/`delayed-shipment` each ONE component
   (after the `orders/line` declared-relationship fix — and the pre-fix
   two-component shape is itself pinned as the split-advisor case); a
   deliberately glued two-domain fixture reports TWO components naming the
   split; the break-test — gluing an unrelated noun+verb pair into a
   healthy feature — flips the report; a `nouns=` list naming a
   nonexistent noun is a W5-class conflict.
14. **Views (§4.5, RULED: VG-1, VG-3)** — a noun's `[views]` is carried
   verbatim onto its qualified entry in the composed grammar, `[group]`
   with its `dir=` like the rest; each W8 arm is its own
   conflict (unknown field; `[default-order]` not `[sort]`-declared;
   `[facet]` or `[group]` over a sub-noun; a field declared twice in one role), and a
   multi-violation feature reports every arm at once beside a W3 conflict;
   a noun with no `[views]` composes to the same noun entry **plus its
   fields** (the additive guarantee as §4.8 item 7 restates it: no `[views]`
   element, no new attributes); an instance `[add]`ing `[views]` on an
   inherited noun composes, and one naming an undeclared field refuses
   `CXER4877`.
15. **Field types (§4.6, RULED: 1308-CG-3)** — each W11 arm is its own
   conflict (a `type=` outside the closed set, the sibling nouns and the
   feature's `[types]`; a `[types]` base outside the type language; a
   `[unit F]` whose `F` is not a field of a noun using that type), reported
   beside the other arms; a feature's `[types]` rides its every noun's entry
   in the composed grammar; and at the enforcement point (§4.9) an intent
   field violating its declared enum / range / pattern refuses `CXER4867`
   naming field, type and value with **nothing appended**, while a
   conforming one commits — the positive and the negative on the same
   feature. A `[tighten]` narrowing a named type instantiates; one widening
   it refuses `CXER4878` with axis `type`.
16. **Valid-time axis (§4.7, RULED: 1308-CG-6)** — a declared
   `valid-from`/`valid-to` pair rides the composed grammar on the field;
   each W14 arm is its own conflict (a non-`instant` axis field, two fields
   on one axis value, half a pair); a noun with no `axis=` is unchanged.
17. **Surface declarations (§4.8, RULED: 1308-CG-7)** — the composed
   grammar carries a noun's fields with their attributes; `identity=`
   defaults from the single key registration onto the noun, two
   registrations report `:identity-ambiguous` as a NOTE that leaves
   `ok=true`, and none reports nothing; each W15 arm is its own conflict
   (an `identity=`/`known-by=` naming no field; a second `answers=law`;
   `answers=law` on a non-`observe` verb).

18. **The evaluable rule (§4.9a, RULED: 1308-CG-2)** — a `[check]` that
   answers true admits and commits, one that answers false refuses
   `CXER4865` naming the rule with **nothing appended** (the log is asserted
   unchanged), and one that answers an `[err]` refuses the same way carrying
   the cause; `scope=fold` sees `$slice` and refuses on the slice's contents
   where `scope=row` cannot; `$row` is absent for a new identity and present
   for a second intent on the same one; an impure predicate is a W10
   conflict, and a `[check]` on a rule with no `nouns=` is another; a
   prose-only rule beside them is admitted and enforces nothing.
19. **Cardinality (§4.10, RULED: 1308-CG-1)** — each W9 arm is its own
   conflict (no `of=`/`min=`/`max=`; an `of=` name that is not a field;
   `min > max`; a field in two groups); at the point, a second alternative
   on a `max=1` group refuses `CXER4866` naming the alternatives present
   while the first commits; and a `[facet]` over a group is admitted where
   §4.5 would otherwise refuse it.
20. **Transitions (§4.11, RULED: 1308-CG-4)** — each W12 arm is its own
   conflict (a `from`/`to` outside the enum; a field the verb does not
   write; a non-enum field); the ordering between two transitioning verbs is
   derived and a contradicting `kind=ordering` rule is a W4 conflict; a
   terminal state is a `[note code=:terminal-state]` with `ok=true`; at the
   point, a wrong current state refuses `CXER4868` naming actual and
   allowed, a new identity admits only the initial state's transition, the
   runtime WRITES `to` onto the committed record, and an intent carrying a
   different value for that field refuses the same code.
21. **The bitemporal read (§8.2a, RULED: 1308-CG-6)** — `at-seq` folds the
   slice to a journal point; `valid-at` keeps the records whose half-open
   interval contains the instant, with an ABSENT `valid-to` as the open end
   and the boundary instant belonging to the later record; the two axes
   INTERSECT, and a read at a seq before a record existed answers nothing
   rather than reaching forward; a noun with no `axis=` is filtered by
   nothing.
22. **The derived-noun fold (§4.12, RULED: 1308-CG-5)** — a folded derived
   noun composes with NO bound deriver (run assembly no longer refuses
   `CXER4875` for it) and its slice is recomputed from its sources on read,
   answering the same thing twice over an unchanged source; each W13 arm is
   its own conflict (a source outside `[from …]`; an impure comprehension; a
   `[yield]` of another name; a yielded field the noun does not declare; a
   `[fold]` on a noun that is not `derived=true`); a derived noun WITHOUT a
   fold still refuses `CXER4875`; and a bound `[deriver]` overrides the fold.
23. **The grammar-expression environment (§4.9b, RULED: GE-0..GE-3)** — a
   `[check]` reaches `cx-stdlib/strings` with NO import line in the calling
   program; **the same feature, in a program that DOES import it, answers
   byte-identically** (the regression pin for the caller-dependence GE-0
   repairs); a call to a module outside the set is a W10 conflict even when
   that module is PURE, so the closed-ness is checked independently of purity;
   and a `[fold]` reaches the same environment a `[check]` does.
24. **Feature-name shape (§2, RULED: 1191-a)** — a feature named `pb/store`
   is a `:w1` conflict whose detail names the separator convention; the SAME
   feature named `acme.store`, ordering rule included, composes `ok=true` (the
   filed repro of #1191, resolved). Both halves are needed: without the
   second, the refusal reads as a ban on qualification rather than a
   redirection to a separator the algebra does not split on.
25. **The solitary-key report (§4.13, RULED: 1190-a, 1190-b)** — two features
   whose key names differ by ONE character compose `ok=true` and the report
   carries a `[note code=':solitary-key']` for EACH, naming the key and its
   one registration; the same pair sharing one correctly-spelled key name
   reports nothing at all. Both halves are needed: without the second, a
   notice that fired on every key would still look right in the first.
26. **Declared key vocabularies (§4.14, RULED: STREAM-1; cx-private#1199)** —
   two features citing DIFFERENT vocabularies for one key name are a `:w16`
   conflict with no vocabulary in hand, and the same pair citing ONE
   vocabulary composes `ok=true`; handed a vocabulary, an uncited
   undeclared key is a `:undeclared-key` note under `:warn` and a `:w16`
   conflict under `:fail`; a citation of a vocabulary not supplied, of a key
   the cited vocabulary does not declare, and a registration typed against
   the declared type are each `:w16`; a key two supplied vocabularies
   declare is `:w16` uncited and green cited; and a feature set citing
   nothing, composed with no vocabulary, answers byte-identically to before.
---

## §10. Graduation (into `spec/03-approved/xap/`, user G3 only)

On graduation this document lands as a **sibling normative spec** (modular companion —
`xap.md` stays the orchestrator core), plus these reconciliations in `xap.md` itself:

1. **feature ↔ capability** — complete the terminology cutover flagged in the lexicon:
   **feature** = the composition unit; **capability** = the §22.2 granted right, only.
   One pass, no dual-accept residue.
2. **Lexicon additions** — `grammar` (a feature's verbs+nouns+rules), `frame`, `key`,
   `composite feature`, `composed grammar`, `bare-term resolution (ρ)`.
3. **Invariant registry** — add **N-COMPOSE-0/1/2** to the frozen invariant set.
4. **Cross-refs** — the surfaces-&-composition section points here for the algebra;
   the augmentation section's coupling values are unchanged (this spec is the algebra
   *underneath* the three-axis model, not a revision of it).
5. **Schemas** — `grammar.cxs` graduates with `feature/xap/surface.cxs` into the
   toolchain (authoring process §7).

Prerequisite working docs to retire into rationale-companions on the same pass:
`xap_feature_composition_model.md` (vocabulary — stays as design rationale),
`xap_architecture.md` (positioning — already marked resolved).

---

**References:** [`xap_feature_composition_model.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/_archived/xap_feature_composition_model.md)
(vocabulary, three axes, governance, §11 doctrine) ·
[`xap_authoring_process.md`](xap_authoring_process.md) (three layers, traceability) ·
[`xap_schemas/`](xap_schemas/) (feature/xap/surface/grammar schemas) ·
[`../xap/xap.md`](../xap/xap.md) (lexicon, cascade, PEP, trust,
augmentation, federation) · [`../core/canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md)
(canonical form for grammar equality) · the feature-distribution & market spec
(`spec/03-approved/xap/xap_feature_distribution_market.md` — the install-time caller of the §4 gate).
