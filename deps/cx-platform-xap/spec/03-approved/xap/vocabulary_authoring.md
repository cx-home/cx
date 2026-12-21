# Authoring a vocabulary — the order the existing rules apply in

**Status:** New. Authored for **#1187** under **RULED: INT-13 batch**, letter 2(a)
([`../../../ledger/rulings_2026_09_15_int13_downstream_requests.md`](../../../ledger/rulings_2026_09_15_int13_downstream_requests.md)):
*one docs-only normative page indexing the rules of the four specs, no new rule.*
**§2 was added for #1256** under **RULED: 1256-a**
([`../../../ledger/rulings_2026_09_15_owner_decisions_1145z.md`](../../../ledger/rulings_2026_09_15_owner_decisions_1145z.md)),
on the same terms: it indexes four rules other approved pages already state, and
introduces none.

**This page introduces no rule.** Every sentence below either names a rule that
another approved page already states — by page and section, so the rule is read
where it lives — or says, in those words, that **the specs do not state** the
thing an author might expect to find. It adds no vocabulary, no check, no error
code and no obligation. Where it and a cited page could be read differently, the
cited page governs; this page is wrong and is fixed.

**Why it exists.** The design rules for a vocabulary are complete and they are
spread across four specifications. The granularity instrument
([`xap_grammar_composition.md`](xap_grammar_composition.md) §4.4) is
**report-first** and, run against a feature whose relationships were never
declared, reports a graph that is *accurate about the document and silent about
the author's intent* — the §4.4 disclosure records exactly that outcome on the
reference `orders` feature. An author who has read one of the four specs can
therefore finish with a clean report and an undeclared vocabulary. The method
below is the reading order that closes that gap.

**Placement — what this page is, and what it is not.** It is **not a module**:
no `[?lib]` surface, no namespace, no corpus, no def, no error code, and **no
`[module]` row in [`../../../registry/modules.cxd`](../../../registry/modules.cxd)**
(OL-15: placement is decided before the text is written). It is also not a
catalog page in the sense [`../platform/composition.md`](../platform/composition.md)
§0 needs: that page sits in the platform group's specification directory, where
`scripts/placement_gate.cx` sweeps for unclaimed pages and demands an
integration-map section. This page sits in the XAP specification directory,
which that script's `ring-of-dir` places **outside the ring-legible space**, so
it owes neither a registry row nor an integration map. The rule is the script's,
not this page's.

---

## §1. The method — the order an author applies the rules in

Eight steps. Each names the rule it applies and what the author does; the rule
itself is on the cited page.

**1. State the invariant.** Write what must always be true as a `[rule …]` with
**machine-readable targets**, not as prose. §4's *Structured targets* note under
the W-gate table is the rule: `verb=` and `when=` for `mandate`/`exclusion`,
`after=` for `ordering`, `requires=` for `dependency`, and — the R8.8 rider in
§4.4 — `nouns=` for a `validity` rule. The note states the consequence plainly:
*declaring targets is what opts a rule into the compose-time gate*, and a
prose-only rule is runtime-class. The author's act here is a choice of notation
with two downstream effects: the rule becomes checkable at compose time (W4,
W5-class existence for `nouns=`), and — step 2 — it becomes an edge.

**2. Declare the edges.** §4.4's **edge set (R8.9)** is closed and it is
*declared* edges only: verb ↔ noun from `[reads …]`/`[writes …]`; verb ↔ verb
from ordering and dependency targets and a derived verb's `[constituents]`;
noun ↔ noun from a validity rule's checked noun list, **sub-noun typing (a field
whose `type=` names a sibling noun, `repeats=` or not)**, and a derived noun's
`[from …]`. Nothing is inferred. The author's act is to write the relationship
the vocabulary already has in a form from that list — §3 below is the worked
case, because this is the step that is silently skipped.

**3. Measure.** `[$xap:cohesion FEATURE]` (§4.4, R8.8) is a pure, env-free
function returning the component count, each component's member set, and the
edge list. §4.4 states what the count means — *two connected components are two
features wearing one name* — and what the instrument is for when it reports more
than one: it is **the split advisor**, and *the components it reports are the
split it would accept*. It ships report-first; §4.4 records that a refusal
arrives only by a later ruling. The author's act is to read the report against
the intent, not against a target number.

**4. Choose sub-nouns, instances, or derived nouns.** Three different
mechanisms, three different sections. A **sub-noun** is the edge of step 2 —
`type=` naming a sibling noun (§4.4). An **instance** is someone else's feature
refined by a binding document under the refinement contract (§4.3): `[rename]`,
`[add]`, `[tighten]`, `[select]`, the `of=` pin equal to the archetype
document's Tier-1 address, and two refusals with no escape hatch —
`CXER4877 E_XAP_ARCHETYPE_REPURPOSE` when the binding gives an inherited name a
different meaning, `CXER4878 E_XAP_ARCHETYPE_LOOSEN` when it weakens an
inherited rule, type, or effect signature. §4.3 also states the release valve
for behavior a binding cannot carry: *authoring your own feature and composing
it beside the archetype*. A **derived noun** is the third: W5 checks what its
`[from …]` names, and **W7** — *derived-noun write exclusivity* — states that no
verb of the composed grammar may declare `[writes]` onto a `derived=true` noun.
The author's act is to pick the mechanism whose refusals they can live with.

**5. Negotiate keys.** **W2** (§4's gate table) is *key compatibility* — every
registration onto one key name carries the same value type and shape; a
`product-id` registered `::int` by one feature and `::string` by another is a
compose conflict. §4.4 says why the author must treat this step as external
rather than internal: **keys and frames are not edges** — *a key is where
features MEET*, and counting shared keys as cohesion would make every document
one component and kill the gate. So a key is the **only inter-vocabulary seam**
the author negotiates, and it never improves a cohesion report.

**6. Decide library, feature, or config.** The unit is the feature package
([`xap_feature_distribution_market.md`](xap_feature_distribution_market.md) §1):
a store subtree object with a manifest, a `[feature …]` document, a
`<feature>.cx` implementation whose **basename is load-bearing** (RULED: 1195-a,
`CXER4884`), fixtures and assets, identified two-tier — Tier-1 the subtree root
hash, Tier-2 code identity, *never for trust decisions*. §1.1 gives the three
package kinds and the per-kind install gate: a **feature** has a grammar and
meets the compose gate; a **library** is *plain CX code with no grammar and no
governance surface* and never meets it; a **client** is a materializer app. The
same section states the two dependency planes — feature `uses` feature on the
grammar plane, any package `requires` a library on the code plane, and *a
library never `uses` a feature* — and **N-DIST-2**: libraries carry no
authority, a feature's `needs` block covers its entire code closure. The third
option is neither: §1.2 closes with what stays **spec data, not code** — seeds,
`[config]` settings, `[devices]`, `[simulation]` parameters, `[source]` stacks,
governance. The author's act is to place each piece on exactly one of those
three, and the test §1.1 gives is whether the piece has a grammar and a
governance surface.

**7. Graduate.** §4.4's **R8.10** states the bar and states why inspection
cannot replace it: *designed-for-one-XAP bias cannot be seen by inspection, only
by a second composition failing to fit.* A feature is **private** until it
survives **two genuinely different compositions** — different composing
surface or tenant, non-overlapping `uses` neighborhoods, *not two skins of one
deployment* — and the second composition is the marketplace entry gate. §4.3.7
sets the same bar for archetype status, adding the cohesion gate green and the
two instantiations *named and recorded as evidence*. The distribution spec's
§12 is the graduation path for the specification itself, not for a feature, and
the author does not read it as the feature bar.

**8. Seal.** §6 of the distribution spec is the lifecycle: author → validate →
seal → sign → publish, then discover → acquire → verify → compose-gate →
consent → enable. Two of its steps are what an author must have finished by:
**seal** (step 2) stores the subtree and computes the Tier-1 hash the manifest
names; **publish** (step 3) is the **name of record** — the alias
`<name>@<version> → manifest hash`, released aliases immutable. Publish is also
where evolution stops being the author's private business: **RULED: SEA-1**
diffs the two content trees' schema entries and classifies each change, a
*derivable* change deriving its `[schema-lineage]` claim and upcaster
mechanically, a *reinterpreting* change **refusing the publish** (`CXER4890`)
unless the package carries an authored claim covering exactly the detected
old→new address pair. The classification rule it runs is
[`../core/schema_event_evolution.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema_event_evolution.md) §5:
`compat?(v1, v2)` is a decidable pure predicate over the declaration forms, with
the three-valued shape — *for every document valid under v1, validation under v2
yields valid or a named diagnostic, never silently-different meaning* — and
`[req]` addition is breaking **even in open mode**. §6 of that page states the
posture the author inherits for anything the predicate did not see: *tolerate on
discovery surfaces, reject on semantic surfaces; tolerance is never the
compatibility mechanism*, and an entry no upcaster covers is *a failure-channel
`[err]` at fold time — never absence, never a skip*.

---

## §2. Where a computed value lives

Step 4 of the method picks between sub-nouns, instances and derived nouns. The
question an author asks just before that pick is narrower, and the specs answer
it in four different places — so an author who has read one of them finds one
answer and assumes it is the answer.

**The question, in the author's words.** One question in two forms:

- *One field is written and another must be computed from it* — a total from
  its lines, a balance from its entries. Where does that computation go?
- *One feature's state changes and another feature's state must follow* — a
  shipment is marked late and an alert must exist. Who writes the second one?

An author arriving from a database estate has one answer to both: a trigger, or
a stored computed column filled by whoever is in the transaction. The four
mechanisms below are what the specs answer instead, and none of them is a
trigger.

**The four answers.** Each is a rule on another page; the third column is where
it is stated, and the rule is read there.

| Mechanism | When to reach for it | The rule that defines it |
|---|---|---|
| **`apply`** — the feature's own code entry | what **the act itself** determines: a value the committed act fixes, computed by the feature that owns the verb | [`xap_feature_distribution_market.md`](xap_feature_distribution_market.md) §1.2 — the export table: `apply ($verb $intent $host)`, required *iff the feature's grammar declares any non-`observe` verb*, called **after** the runtime PEP admits the emit, with `$intent` the **committed act itself** and *the committed journal event precedes the call*. The same section states that a feature's behavior ships inside its package as `<feature>.cx`, *never inside the serving process*. |
| **the readout fold** | what depends on **history**: a value that is a function of the events so far, recomputed when it is asked for | [`xap.md`](xap.md) §1 — **state** as a journal fold — and §3.1.1: *with a binding, the bound stream IS the runtime's journal*, commit order *PEP decision → durable append → in-process fold*, *nothing folds when the append doesn't land*, and *restart = re-fold*. The projection itself is the distribution spec's §1.2 export `readout ($host $t)`, required **always** — *every feature projects a read-model*. |
| **a derived noun with its producer** | a computed value the **composed grammar names**: another feature reads it, a rule spans it, a projection renders it | [`xap_grammar_composition.md`](xap_grammar_composition.md) §4.2 — a `derived=true` noun is *computed by a declared deriver*, a `[deriver name= produces= reads= package=]` entry inside `[principals]` emitting the noun's events as an accountable journal actor, whose `reads=` MUST resolve within the noun's `[from …]` (*provenance is not documentation; it is the bound on what the producer may consume*) — with §4.1 for `[from …]` and its W5 existence check, §4.12 for the noun's own `[fold]` as an alternative producer, **W7** in §4's gate table (*derived-noun write exclusivity* — no verb of the composed grammar declares `[writes]` onto a `derived=true` noun), and `cx-err:CXER4875 E_XAP_DERIVED_UNPRODUCED` (§4.2 item 4; the §8.1 error table), which refuses at run assembly a derived noun with neither a bound deriver nor a `[fold]`, **naming every one**. |
| **another feature's verb** | an effect on **another feature's** state: that feature's own verb, invoked by a composite | [`xap_grammar_composition.md`](xap_grammar_composition.md) §3 — the composed grammar is a disjoint union and *a rule may not reach into an unrelated feature's grammar; cross-feature constraints are expressed over frames/keys or by authoring a composite* — with §6, where a composite's derived verb declares the `[constituents]` it invokes, under **N-COMPOSE-2**: *emitting a composite/derived verb requires every grant its constituent verbs require*. For the derived-noun case §4.2 item 2 says the same thing from the other side: a manual override is *a source noun the deriver folds*, never a write verb on the derived noun. |

**The rule of thumb.** Ask what the value is a function of. Of the act alone —
`apply`, which §1.2 of the distribution spec hands the committed act and runs
after the append, in the feature that owns the verb. Of the history — a fold,
because `xap.md` §1 makes state a journal fold and §3.1.1 makes the bound
stream the journal, and §1.2's `readout` is the export every feature already
has for projecting it. Of sources the **grammar** must name — a `derived=true`
noun, where the composition spec's §4.2 `[from …]` bounds what its producer may
read and W7 settles who may write it. Of **another feature's** state — that
feature's verb, which that spec's §3 keeps its own and whose invocation by a
composite is its §6 `[constituents]`. Which of the four a given value belongs
in is the author's reading of these rules; no page ranks them (§7 item 5).

**The four are the whole answer, and there is no trigger.** Two refusals imply
it: **W7** (composition §4) refuses any verb that writes a derived noun, and
`CXER4875` (composition §4.2, §8.1) refuses at run assembly a derived noun no
deriver and no `[fold]` produces — so a computed value in a composed XAP has
exactly one declared producer, and there is nothing an implicit side effect
could attach to. An adopter who meets W7 as a refusal on their first composite
reads it as a limitation; read here, it is the reason a cx estate has no
trigger sprawl.

---

## §3. The declared-edge trap — the same vocabulary, measured twice

This is step 2 in the one shape it is skipped in. The two features below differ
by **one field**. Both are well-formed; both compose; only one of them tells the
instrument what the author knows. The reports are the real output of
`[$xap:cohesion]` run on these exact documents.

**Before — the relationship is a naming convention.** `line` carries an
`order-id` field. A reader infers the relationship from the name; §4.4's edge
set does not, because a text field is not one of its three edge forms.

```cx
[?lib 'cx-platform/xap' as=xap]
[?let [= $before
  [feature name=orders version="1"
   [nouns [noun name=order [field name=id type=text]]
          [noun name=line [field name=order-id type=text] [field name=sku type=text]]]
   [verbs [verb name=place effect=act [intent [do :place [id]]] [writes order]]]
   [requirements [requirement kind=functional as=buyer traces=place [want 'to place an order'] [so 'placed']]]]]
 [$xap:cohesion $before]]
```

```
[cohesion-report feature=orders components='2' [component [member kind=noun name=line]] [component [member kind=noun name=order] [member kind=verb name=place]] [edge kind=writes a=verb:place b=noun:order]]
```

**After — the relationship is declared.** The `order` noun gains
`[field name=lines type=line repeats=true]`: a field whose `type=` names a
sibling noun, which §4.4 lists as a noun ↔ noun edge. Nothing else changes; the
`order-id` field is no longer carrying the meaning by itself.

```cx
[?lib 'cx-platform/xap' as=xap]
[?let [= $after
  [feature name=orders version="1"
   [nouns [noun name=order [field name=id type=text] [field name=lines type=line repeats=true]]
          [noun name=line [field name=sku type=text]]]
   [verbs [verb name=place effect=act [intent [do :place [id]]] [writes order]]]
   [requirements [requirement kind=functional as=buyer traces=place [want 'to place an order'] [so 'placed']]]]]
 [$xap:cohesion $after]]
```

```
[cohesion-report feature=orders components='1' [component [member kind=noun name=line] [member kind=noun name=order] [member kind=verb name=place]] [edge kind=writes a=verb:place b=noun:order] [edge kind=sub-noun a=noun:order b=noun:line]]
```

**What moved, and what the author must take from it.** `components` went 2 → 1
and one `[edge kind=sub-noun …]` appeared. The vocabulary did not change
meaning between the two documents — the *author's* reading of it was identical
before and after. §4.4 says a two-component report means *two features wearing
one name*; here it meant one feature with one relationship it had not written
down. The instrument cannot tell those apart, and the specs do not state a check
that can: **there is no rule, on any of the four pages, that an author must
declare every relationship a field name implies.** The report is the only
instrument, and it reads the document.

The §4.4 disclosure is this same case on the estate rather than in an example:
the reference `orders` feature *failed the ceiling as first written — its `line`
noun was edge-less (`order-id` was a naming convention, not a declared
relationship)*, and the fix named there is the one field above.

---

## §4. Completeness — what is computed, and what is judgment

A checklist in two halves. The left half is machine-decided and the citation is
where the decision is defined; the right half is not decided anywhere, and this
page does not decide it.

**Computed — do not re-derive by reading.**

- [ ] **Components and the edge list** — `[$xap:cohesion FEATURE]`, pure and
      env-free, over §4.4's closed edge set (R8.9). Component count, member
      sets, edges.
- [ ] **Key agreement** — W2, §4's gate table: one key name, one value type and
      shape across every registering feature.
- [ ] **Rule consistency, reference existence, write exclusivity** — W4, W5 and
      W7, §4: mandate/exclusion overlap, ordering cycles, dependency targets, a
      derived noun's `[from …]`, and `[writes]` onto a derived noun.
- [ ] **Refinement legality** — §4.3: the `of=` pin's equality (`CXER4879`),
      repurpose (`CXER4877`), loosening (`CXER4878`).
- [ ] **Compat class of a schema change** — `compat?(v1, v2)`,
      [`../core/schema_event_evolution.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema_event_evolution.md)
      §5, surfaced as `cx schema compat` and run at publish under SEA-1
      ([`xap_feature_distribution_market.md`](xap_feature_distribution_market.md)
      §6, the publish step).
- [ ] **Package kind gates** — §1.1 of that spec: compose-gate W1–W6 for a
      feature, the module-surface check for a library.
- [ ] **The three faces of a projection** — [`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) §3.1: `[$ux:form]`,
      `[$ux:table]`, `[$ux:feed]` derive **at render time from definitions;
      there is no materialized UI manifest** to drift, and P0-129's one entry
      takes both declaration systems, discriminating on what the source *is*.

**Judgment — nobody computes these; write down the reasoning.**

- [ ] **Whether an invariant is one invariant.** A rule spanning two nouns makes
      them one component by R8.7's floor. Whether the sentence the author wrote
      is *one* rule or two rules sharing a clause is not decidable from the
      document, and the specs do not state a test for it.
- [ ] **Whether a name means the same thing on both sides of a key.** W2 checks
      type and shape. §4's own example — `product-id` as `::int` versus
      `::string` — is the shape failure; two features agreeing on `::string` and
      disagreeing on what the string identifies passes W2. The specs do not
      state a check for it.
- [ ] **Whether two compositions are genuinely different.** R8.10's words are
      *different composing surface/tenant, non-overlapping `uses` neighborhoods,
      not two skins of one deployment* — read by a person, and §4.3.7 asks for
      the two to be *named and recorded as evidence*.
- [ ] **Whether a piece is config or code.** §1.2's list of what stays spec data
      is enumerated, not predicated; a new kind of setting is placed by the
      author.
- [ ] **Whether the vocabulary is the principal's.** Nothing measures whether a
      noun is a word the principal would say. §4.4's ceiling measures shape, not
      fit.

---

## §5. The boundary — what the platform ships, and what the author owns

An adopter authors a vocabulary; they do not author the concerns below. Each row
names the page that specifies the shipping surface, so the row is a pointer and
not a description. The index these rows come from is
[`../platform/README.md`](../platform/README.md).

| Concern | Shipped by | Page |
|---|---|---|
| Identity — decentralized identifiers, credentials, sessions | `did`, `vc`, `session` | [`../platform/did.md`](../stdlib/did.md) · [`../platform/vc.md`](../stdlib/vc.md) · [`../platform/session.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/session.md) |
| Enterprise sign-on and provisioning | `sso`, `scim` | [`../platform/sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) · [`../stdlib/scim.md`](../stdlib/scim.md) |
| Authorization — capabilities, delegation, the PEP decision | `authz` | [`../platform/authz.md`](../stdlib/authz.md) |
| Entitlement and licensing | the market's `entitlement` feature | [`xap_feature_distribution_market.md`](xap_feature_distribution_market.md) §5 |
| Scheduling and timers | `sched` | [`../stdlib/sched.md`](../stdlib/sched.md) |
| Geo — coordinate primitives | `geo` | [`../stdlib/geo.md`](../stdlib/geo.md) |
| Mail transport — submission, receipt, mailbox | `smtp`, `imap`, `email` | [`../platform/smtp.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) · [`../platform/imap.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) · [`../stdlib/email.md`](../stdlib/email.md) |
| Erasure and retention over an immutable substrate | the erasure/compliance design | [`../platform/store/erasure_compliance.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store/erasure_compliance.md) |
| Projection — form, table, feed, on three faces | `ux` | [`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) §3.1 |
| Audit — the attributed, append-only record of what was decided | `audit` | [`../platform/audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) |
| The event log under all of it | `journal` | [`../platform/journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) |
| Workflow over a composed grammar | `flow` | [`../platform/flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) |
| Distribution — seal, sign, publish, pin, roll back | the feature-package lifecycle | [`xap_feature_distribution_market.md`](xap_feature_distribution_market.md) §6 |
| **Nouns, verbs, invariants, archetype instances** | **the author** | [`xap_grammar_composition.md`](xap_grammar_composition.md) §4.3, §4.4 |

The last row is the whole of what is genuinely authored: the nouns of the
domain, the verbs over them, the invariants that bind them, and — where a
catalog already sells the vocabulary — the binding document that instantiates
someone else's archetype under §4.3's refinement contract. How those seams meet
across the platform's own modules is
[`../platform/composition.md`](../platform/composition.md), not this page.

---

## §6. Where the method touches an open question

Six requests were filed against the vocabulary layer alongside this one and
**each is its own decision**. The method above touches them; it decides none of
them, and none of what follows is a rule.

- **#1181 — selection and the agent-tools projection.** Step 4's `[select]` is a
  narrowing that §4.3 binds at *every consumption point* (RULED: AD-1). Whether
  the agent-tools projection consults `[selection …]` is #1181's.
- **#1182 — contract evolution at publish.** Step 8's SEA-1 classification runs
  over `*.cxs` schema entries. What a `.feature.cxd` change gets classified as
  is #1182's.
- **#1183 — content-address stability across releases.** Step 4's `of=` pin and
  step 8's Tier-1 hash both assume an address that means the same thing over
  time. The stability statement and the re-derivation path for stored pins are
  #1183's.
- **#1184 — planned supersession.** Step 8's lifecycle ends at yank and
  rollback (§8 retirement; §6's rollback step). Expressing a successor and an
  effective date on a package is #1184's.
- **#1185 — declarative process over a composed grammar.** Step 1 states
  invariants; ordered choreography over two verbs is an R8.7 floor edge. The
  line-of-business process capability is #1185's.
- **#1186 — a typed per-tenant field.** Step 6's library/feature/config choice
  is where an author reaches for one. The mechanism is specified as the
  schema-as-data feature kind,
  [`xap_schema_as_data.md`](xap_schema_as_data.md) (RULED: SD-1) — that page is
  spec-first and its corpus is advisory, so the method does not yet route an
  author through it.

---

## §7. What the specs do not state

Collected so the gaps read as gaps. This page fills none of them.

1. **No rule requires a relationship to be declared.** §3 above: the cohesion
   report distinguishes a document with an edge from one without; nothing
   distinguishes a missing edge from a deliberate absence.
2. **No check reads a key's meaning.** W2 checks type and shape (§4 above).
3. **No test decides whether an invariant is one invariant** (§4 above).
4. **No page states the order of the eight steps.** §1 is a reading order over
   rules that each stand alone; the specs state the rules, not the sequence.
   Applying them in another order changes nothing any gate checks.
5. **No page states which of the four mechanisms a computed value belongs in.**
   §2 above: each of the four is defined where it lives, and the rule of thumb
   there is a reading over those four rules, not a fifth one. Nothing any gate
   checks distinguishes a value computed in `apply` from the same value folded
   on read; W7 and `CXER4875` bound who may produce a derived noun, not which
   mechanism the author should have chosen.

---

## §8. Decisions, collected

| Decision | What it fixed here |
|---|---|
| **INT-13 batch**, letter 2(a) ([`../../../ledger/rulings_2026_09_15_int13_downstream_requests.md`](../../../ledger/rulings_2026_09_15_int13_downstream_requests.md)) | #1187 is **one docs-only normative page**, `xap/vocabulary_authoring.md`, **indexing the rules of the four specs, no new rule**. |
| **INT-13** (same page) | #1187 entered this release as a missing-capability request with its own decision letter; the six seams #1181–#1186 are separate decisions (§6). |
| **1256-a** ([`../../../ledger/rulings_2026_09_15_owner_decisions_1145z.md`](../../../ledger/rulings_2026_09_15_owner_decisions_1145z.md)) | #1256 becomes **§2 of this page** — *where a computed value lives: apply, fold, deriver, another feature's verb* — **indexing the four existing rules with the rule of thumb, no new rule**. |
| **OL-15** | Placement was decided before this text: not a module, no registry row, the XAP specification directory (status block above). |

**References:** [`xap_grammar_composition.md`](xap_grammar_composition.md) (§3
the composed grammar as a disjoint union; §4 the W-gate; §4.1 `[from …]`; §4.2
derivation semantics; §4.3 instantiation and the refinement contract; §4.4
granularity and the cohesion instrument; §4.12 the derived-noun fold; §6 derived
verbs and N-COMPOSE-2; §8.1 the error codes) ·
[`xap_feature_distribution_market.md`](xap_feature_distribution_market.md)
(§1 the unit and the package kinds; §1.2 the feature runtime contract — `readout`,
`apply`, `simulate`; §5 the market; §6 the lifecycle; §12 the
graduation path) · [`xap.md`](xap.md) (§1 state as a journal fold; §3.1.1 the
durable journal binding) · [`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) (§3.1 projection entry points) ·
[`../core/schema_event_evolution.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema_event_evolution.md) (§5 the
compat predicate; §6 unknown vocabulary) ·
[`../platform/composition.md`](../platform/composition.md) (how the platform's
own modules meet) · [`../platform/README.md`](../platform/README.md) (the module
index that §5 reads).
