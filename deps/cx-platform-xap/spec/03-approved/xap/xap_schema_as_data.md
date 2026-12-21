# The schema-as-data feature kind — a noun whose fields are records a tenant writes, under a grammar that does not move

**Status:** Current — the code landed with #1497 (RULED: STREAM-1). Authored 2026-09-15 for **#1497** under **RULED: SD-1**
([`../../../ledger/rulings_2026_09_15_views_group_vg3_schema_sd1.md`](../../../ledger/rulings_2026_09_15_views_group_vg3_schema_sd1.md)),
with **RULED: VG-3** on the same page as the `[group]` ground this kind reads,
and **RULED: INT-14**
([`../../../ledger/rulings_2026_09_15_sd1_placement.md`](../../../ledger/rulings_2026_09_15_sd1_placement.md))
for the placement. Every decision was recorded before this document existed.

**Spec first, then the code.** The corpus was written before the
implementation: [`../../../conformance/xap/xap-schema.cxd`](../../../conformance/xap/xap-schema.cxd)
was red by construction until the code landed (`vcx/xap/xap_schema_as_data.v`,
the expansion and the subject write, beside `vcx/xap/stdlib_xap.v`'s
enforcement point), and every case in it is now enforced. §1–§11 below are the
only thing that fixes a value; where the code met a sentence that could not be
built as written, the sentence moved with it and says so (RULED: STREAM-1).

**Placement, stated before the spec rather than discovered after it (OL-15).**
Ring **2**, no namespace: this is a feature **kind**, not a module — it adds no
`[?lib]`, no def and no error code. Spec `spec/03-approved/xap/xap_schema_as_data.md`
beside [`xap_grammar_composition.md`](xap_grammar_composition.md), which it
extends by reference and never restates; corpus
`conformance/xap/xap-schema.cxd` (`ring=2`); the code is cx-platform-xap's
`vcx/xap/xap_schema_as_data.v` and `vcx/xap/stdlib_xap.v`. That placement is not prose here: it is this
suite's row in `registry/modules.cxd`, decided as INT-14.

---

## §1. Scope

A grammar is composed once and then it does not move. That is the guarantee
every W-check in [`xap_grammar_composition.md`](xap_grammar_composition.md) §4
rests on, and it is the reason
[`../platform/connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.6 refuses to let a
discovered schema add a noun, a verb or a field to a running feature: *a grammar
that changed under a running deployment would defeat the compose gate and every
W-check that was green at boot*.

And every adopter needs the thing that sounds like the opposite. A board's
columns are decided by the people using the board, not by the person who wrote
the feature; so are a form's questions, a record's custom attributes and an
inventory's per-site fields. `connector.md` §3.6 already answers this for a
**remote** system's nouns — per-tenant custom fields discovered from a gateway,
inside §8's bounds. This page answers it for the **first-party** nouns a XAP
owns, on the same ground.

**What this page adds:** one member on a feature's `kind=` attribute, and the
laws that member carries. **What it does not add:** a function, a module, an
error code, a second schema language, or any way for a tenant to reach the
grammar. There is no run-time grammar edit here, and this section says so first
because every later section is an argument that there is not.

**This kind is for a first-party noun.** A connector's discovered schema stays
`connector.md` §3.6's and is not re-specified here; the two answer the same
question on different sides of a gateway, and §9 records the seam.

---

## §2. The conceptual model

### §2.1 Three planes, and only the middle one varies

| Plane | What it holds | Who writes it | When it is fixed |
|---|---|---|---|
| **grammar** | the kind, the verbs, the nouns, the effects, the rules | the feature's author, through a `*.feature.cxd` | compose time — and never again |
| **schema** | one record per tenant-edited field of one subject noun | a tenant, through the kind's verbs | run time, one admitted intent at a time |
| **data** | the subject noun's records, whose values satisfy both planes above | anyone with the subject verb's grant | run time |

The schema plane is **ordinary data on an ordinary journal stream**. It is not a
grammar fragment, it is not evaluated, and nothing about it is read at compose
time. A tenant who fills it has written records; a tenant who fills it
maliciously has written records the write point refused.

### §2.2 The declaration

A feature declares the kind, and names the **subject noun** whose fields the
tenant edits:

```
[feature name=board kind=schema-as-data
  [nouns
    [noun name=card identity=cid tenant-fields=true
      [field name=cid   type=text]
      [field name=title type=text]]]
  [verbs
    [verb name=place effect=act scope=shared consequence=reversible
      [intent [do :place]] [writes card]]]
  [requirements
    [requirement kind=functional as=member traces=place
      [want 'to place a card'] [so 'work is visible']]]]
```

- `kind=` gains the member `schema-as-data` beside `base` and `composite`.
  Additive: a feature that does not declare it composes exactly as before, and
  a noun that does not carry `tenant-fields=true` is untouched by every rule
  below.
- **Exactly one** noun of a `kind=schema-as-data` feature carries
  `tenant-fields=true`, and it is not `derived=true`. Zero is a feature that
  declared a kind it does not use; two is a feature that is two features
  (§4.4's cohesion reading). A composite feature does not carry this kind: a
  composite's nouns are derived from the features it joins, and a tenant field
  on a derived noun would be a field with no producer (W7).
- The subject noun may be an archetype's (`§4.3`), and an instance binding may
  `[tighten]` this kind's bounds — never widen them, the same substitutability
  law every other axis has.

### §2.3 What compose synthesizes

Compose expands the declaration into ordinary members of the composed grammar.
Nothing below is special-cased at run time, because everything below was decided
at compose time and is carried in `grammar.cxs` verbatim (§8) — readable by a
client, a projection and an agent from the grammar alone.

**The schema noun**, named `<subject>-field`, with these ten fields and no
others:

```
[noun name=card-field identity=name known-by=label
  [field name=name       type=card-field-name]
  [field name=type       type=card-field-type]
  [field name=label      type=card-field-label]
  [field name=ordinal    type=int]
  [field name=sortable   type=bool]
  [field name=facetable  type=bool]
  [field name=groupable  type=bool]
  [field name=hidden     type=bool]
  [field name=group-dir  type=card-field-dir]
  [field name=retired    type=bool]]
```

**Four named types**, in the feature's `[types]`, declared as `core/schema.md`
type declarations exactly as §4.6 requires:

```
[types
  [type card-field-name::text  [len 1 64] [pattern '^[a-z][a-z0-9-]*$']]
  [type card-field-label::text [len 1 128]]
  [type card-field-type::atom  [enum :text :prose :int :decimal :bool :instant :interval]]
  [type card-field-dir::atom   [enum :asc :desc]]]
```

**Four verbs**, each with a fixed name, a fixed effect signature and a fixed
§6.1 parameter list:

| Verb | Effect / scope / consequence | Parameter list | What it writes |
|---|---|---|---|
| `declare-<subject>-field` | `arrange` / `shared` / `reversible` | `name type label ordinal` | a new schema record |
| `widen-<subject>-field` | `arrange` / `shared` / `reversible` | `name type` | the record's `type`, under §3.3's transitions |
| `view-<subject>-field` | `arrange` / `shared` / `reversible` | `name sortable facetable groupable hidden group-dir` | the record's view roles |
| `retire-<subject>-field` | `arrange` / `shared` / `reversible` | `name` | the record's `retired` |

`retired` is in no parameter list: it is the **runtime's write**, the way §4.11's
`to` is — `retire` commits `[retired true]` and `declare` commits `[retired
false]`, after every law has run, so no caller can send it (§3.6).

The effect is `arrange` because a schema edit arranges the vocabulary a surface
offers and acts on nothing outside the XAP — the same reading `[views]` gets in
§4.5, where sorting and faceting are clauses and not verbs. The consequence is
`reversible` because nothing here destroys anything: a retired field keeps its
record and its data (§3.6).

**Three rules**, `nouns=<subject>-field`, each carrying the prose `[statement]`
§4.9a requires beside its `[check]`:

| Rule | Scope | What it refuses |
|---|---|---|
| `<subject>-field-name-reserved` | `row` | a field name in the reserved set (§3.2) |
| `<subject>-field-count-bound` | `fold` | a schema over the field-count ceiling (§5) |
| `<subject>-field-view-coherent` | `row` | view roles that disagree (§3.5) |

The reserved set is **written into the synthesized `[check]` literally by
compose** — it is the feature's own local verb names (the four above among them)
plus the subject noun's compose-time field names, both known at compose time and
neither reachable from §4.9b's environment. So what is reserved is readable from
the composed grammar, not recomputed by a reader.

The count rule carries its ceiling the same way: `bound=max-tenant-fields
ceiling=512` on the rule, and its `[check]` compares the distinct names of
`$slice` plus the intent's own against `$bound` — the declared ceiling, lowered
by a deployment's `bounds: {max-tenant-fields: N}` run option and never raised
(§5). `$bound` is bound for a rule that declares `bound=` and for no other
([`xap_grammar_composition.md`](xap_grammar_composition.md) §4.9b). The view rule
reads `$row` only when the intent sets a view role, so a declaration — a new
identity, with no `$row` — is never asked about one.

---

## §3. Semantics

### §3.1 What is fixed, what varies, what may never happen

This is the compose gate's guarantee restated for this kind. It is one table
because the three columns are the whole decision.

| The composed grammar **FIXES** | The tenant's schema **VARIES** | The tenant may **NEVER** |
|---|---|---|
| the kind itself (`kind=schema-as-data`, and which noun is the subject) | the SET of fields on the subject noun | add a verb — there is no verb-shaped parameter in any of the four lists (§3.2) |
| the four verbs: their names, effects, scopes, consequences and parameter lists | each field's **scalar** type, within §3.3's set | cross a noun — the type set excludes `ref` and `geo-point` (§3.3) |
| the schema noun and its ten fields; the four named types and their clauses | each field's `label` and `ordinal` | change an effect, a scope or a consequence — none is a parameter of anything (§3.2) |
| the three rules and the reserved set written into them | each field's `[views]` roles: `sortable`, `facetable`, `groupable`, `hidden` and the `[group]` `dir` (§3.5) | change an authority — the grants are over the four verbs, and no grant is minted per field (§8) |
| the projection contract: the claim key (§3.7), the admission of a `[ux:group]` (§3.5) | whether a field is `retired` | move the grammar — its Tier-1 hash is unchanged by every edit above (§3.8) |
| the PEP surface: four verbs, four grants, one enforcement point | | reach the compose gate at all: a schema edit is an intent, and an intent is not a feature document |

### §3.2 Write-time validation: the one enforcement point, unchanged

A schema edit is an ordinary intent, so it is validated where every intent is
validated — §4.9's **one** pre-commit enforcement point, after the PEP admits
and before anything is appended, in §4.9's fixed class order and with every
class's meaning unchanged. Nothing new evaluates and nowhere new evaluates.

| §4.9 class | What it answers for a schema edit | Refusal |
|---|---|---|
| 1. parameter list (§6.1) | the act carries a field one of the four lists does not name — a `verb`, an `effect`, a `scope`, a `consequence`, a `writes` | `CXER4869` |
| 2. field types (§4.6) | `name` against its `[len]`/`[pattern]`, `type` against the enum of §3.3, `label` against its `[len]`, `ordinal` against `int` | `CXER4867` |
| 3. transitions (§4.11) | a `widen` whose `from` type is not in the declared set for its `to` type | `CXER4868` |
| 4. cardinality (§4.10) | — this kind declares no cardinality group | — |
| 5. `[check]` (§4.9a) | the reserved-name rule, the field-count rule (`scope=fold`), the view-coherence rule | `CXER4865` |

The parameter class evaluating **first** is what makes "a tenant may never add a
verb or change an effect" structural rather than policed: a field the grammar
cannot account for makes every later question meaningless (§4.9 item 3), so the
refusal arrives before any part of the runtime has read what the field claimed
to be. There is no verb-shaped hole to aim at.

**The data write.** A subject noun's record carries values for fields the
composed grammar does not declare, so the point is extended in exactly one
place and one direction: for a subject noun of a `kind=schema-as-data` feature,
an intent field the noun does not declare is looked up in the **tenant schema**
— the schema noun's current slice — before the parameter class refuses it.
Found, the value is validated against that record's `type` and admitted
(`CXER4867` on failure); **not found, it is `CXER4869` exactly as on every other
noun**. The kind widens *where a declaration may come from*; it never widens
*whether one is required*. A subject noun does not become open — and that holds
for a subject verb that declares no parameter list too: its §6.1 fallback list
(the written noun's fields) plus the tenant schema's names is the list it is
graded against, where a verb with no list on any other noun is not graded by
this class at all.

**Cost.** One slice read of the schema noun per subject write, which is §4.9a
item 7's `scope=fold` price, stated rather than hidden, and bounded by §5's
field-count ceiling. The schema edit itself costs what any intent costs.

### §3.3 The tenant's type set, and why a retype is a declared transition

A tenant field's type resolves **one** way, where a compose-time `type=`
resolves three (§4.6): a member of the closed grammar scalar set, **minus
`ref` and `geo-point`**.

- `ref` holds the identity of a record of another noun. Admitting it is exactly
  the noun crossing this kind forbids: a tenant would draw a §4.4 noun-to-noun
  edge the compose gate never saw.
- `geo-point` is not a scalar. §4.6 gives its schema base as the element shape
  `[attr lat::decimal [req]] [attr lon::decimal [req]]`, so it would give a
  tenant field children — a nesting depth §5 closes by construction rather than
  by counting.

Seven members remain: `text`, `prose`, `int`, `decimal`, `bool`, `instant`,
`interval`. They are the `card-field-type` enum of §2.3, so the refusal of
anything else is the ordinary field-type class and nothing has to detect a
crossing after the fact.

**A retype is a declared transition, and only a widening is declared.** The
enforcement point reads no store (§4.9 item 4), so it cannot ask whether a field
has live data. It does not need to: a retype is admitted only where **every
value of the old type is a value of the new one**, so no committed value can
stop satisfying its field and no record is ever rewritten. The relation is total
and static over the seven members, and it is declared as §4.11 transitions on
the enum-typed `type` field:

```
[transition field=type from='int'                                      to=decimal]
[transition field=type from='int decimal bool instant interval prose'  to=text]
[transition field=type from='text'                                     to=prose]
```

`prose` and `text` move in both directions because §4.6 makes `prose` a **role**
of `text` and not a constraint on it. Everything else — `text` to `int`,
`decimal` to `int`, `text` to `instant` — is a narrowing and refuses `CXER4868`
naming the field, the actual value and the allowed set. That is "a type change
under live data", answered without reading live data.

**Several transitions on one field are a choice of target.** §4.11's single
`[transition]` names the state the runtime writes; `widen` declares three rows on
`type`, and the act's carried `type` picks the row whose `to` it is — then that
row's `from` set is checked against the record, exactly as for one row. A target
no row declares (`text` to `int`) is `CXER4868` naming the declared targets
([`xap_grammar_composition.md`](xap_grammar_composition.md) §4.11).

**A re-declaration is not a retype.** `name` is the schema noun's identity, so a
`declare` of a name the schema already holds is the same record — that is how a
retired field comes back (§3.6). It may not carry a different `type`: that would
be a retype no transition declared, the narrowing above walking in through
another door, and it is refused in the same class, `CXER4868`
(`xap-schema-013`).

A tenant who needs a narrowing declares a new field and retires the old one,
which is the migration they were going to have to perform anyway, performed
where the data is visible instead of inside a write that would have silently
invalidated it.

### §3.4 What a schema edit is, on the journal

A schema edit goes through the §2.1 cascade of [`xap.md`](xap.md) like every
other intent: the PEP decides, the **journal append is the commit point**, the
bus dispatches. Therefore:

- **The record of who changed a tenant's schema is the journal entry.** It
  carries the **qualified** verb — §8.2 item 1's rule, which is why attribution
  is exact even when the surface utterance was bare — the actor and the
  authority basis (§22.6), under the tenant's hard partition.
- **This kind writes no `audit` record and takes no row in
  [`../platform/audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §11.** That page's registry is
  closed and a specification sentence saying "audit" with no row is a defect in
  that specification (RULED: 1434-b); this page's sentence says the opposite,
  and names the row that already covers it — `journal.md`'s, *"nothing — it is
  the substrate; the chain **is** the record"*. A second copy of the journal
  entry under another module would be a second thing to keep true.
- **Ordering is N-CORE-1's.** The schema noun's stream is the subject
  aggregate's own, so a data write is ordered after the schema edit it depends
  on and a value can never be graded against a schema version that had not
  committed. This is a consequence of where the records live, not a rule added
  here.
- **Replay is unchanged.** Journal replay reproduces what was already committed
  and does not re-enter the enforcement point (§4.9 item 3), so a schema edit
  replays as the record it is — including one admitted under a bound a
  deployment has since tightened.

### §3.5 The `[views]` roles over a tenant field, including `[group]`

§4.5's `[views]` declares what the query clauses may do over a noun, and W8
checks its children against the noun's **compose-time** fields — so a tenant
field can never appear there, and does not need to. The roles are fields of the
schema record, and the same question is answered from the record instead of from
the declaration. One ground, two planes; the second re-states the first's checks
and invents none.

| §4.5 / W8 | Re-stated for a tenant field |
|---|---|
| a child naming a field the noun does not declare is a conflict | impossible: the role is a field of the record it is about |
| a `[facet]` or a `[group]` is over a scalar, never a sub-noun | impossible: a tenant field is a scalar by §3.3 |
| a field is declared at most once per role | impossible: one record per field, one boolean per role |
| `[group]` carries its own `dir`, default `asc`; the groups come in it | `group-dir`, default `:asc` |
| declaration order of `[group]` children is the offer order | `ordinal` order |
| within one group the rows sit in the noun's `[default-order]` or the chosen `sort=` | unchanged — a tenant field adds no within-group rule |
| `[hidden]` is presentation, never authorization | unchanged; §5's attack class is the pair that contradicts itself |

The one check with nowhere else to live is **coherence between roles**:
`group-dir` set on a field that is not `groupable`, and `hidden=true` on a field
that is still `facetable` or `groupable`. The second is the one worth a
sentence: a facet publishes the field's values and their counts into the URL, so
a hidden facetable field would show through one role what the other omits, and a
reader of the declaration could not tell which was meant. Both refuse
`CXER4865`.

**Admission on the surface.** [`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) §10.6's rule reads through
unchanged: a `[ux:group]` over a noun's field is admitted only where that field
is declared groupable, and `[ux:facet]` only where it is declared facetable —
for a tenant field, "declared" means the schema record says so. `[ux:sort]`
offers the sortable fields; `[$ux:table]` omits the hidden ones from a default
projection; the P0-60 pager refusal is unchanged. Capability-driven visibility
stays where §4.5 item 6 puts it: a schema record never widens what a principal
may see.

### §3.6 Retirement is presentation, never erasure

`retire` sets the record's `retired` flag. The field leaves the default
projection; the record survives, the committed values survive and are still
readable by identity, and the field keeps its slot against §5's ceiling —
nothing was freed, so nothing may be re-spent (§5's churn class). Erasure is
[`../platform/store/erasure_compliance.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store/erasure_compliance.md)'s
and is not what this verb is. Retirement is reversible because a re-declare of a
retired name clears the flag rather than creating a second record: `name` is the
schema noun's `identity` (`xap-schema-031`).

### §3.7 How the ux projection claims a field it did not see at compose time

[`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) §2.1's claim key is the pair **(schema content address,
CXPath)**, and both halves work here unchanged — no new address form, no bare
hex, no version string, which is P0-2's whole discipline.

- **The subject side** is the **subject noun's compose-time schema content
  address**. It is the right key precisely because a schema edit does not move
  it (§3.8): a claim over one tenant field therefore survives every edit to a
  sibling field, which is the property a hint store needs and which keying by a
  per-tenant generated schema would destroy — there, one declaration would
  orphan every claim on the noun.
- **The field side** is the CXPath `/<field-name>`, which is the schema record's
  own `identity`. P0-3 constrains a claim path to be local to the keyed schema's
  root and refuses positional predicates; it requires neither, and a tenant
  field's path meets both.
- A claim over a **retired** field, or over a name no record holds, is **inert**
  — exactly as a claim over a schema node a document does not carry is inert.
  There is no error here and no orphan sweep.

A claim over a tenant field is therefore addressed exactly as a claim over a
declared one, and every consumer of the pair — the i18n catalog key, the
component registry key, the composite string form — reads it without knowing
which kind of field it names.

### §3.8 The grammar does not move, and this is the sentence the kind stands on

`[$xap:compose]` is a pure function of the feature documents (§8.1). No part of
the schema plane is an input to it. Therefore the composed grammar is
byte-identical before and after every schema edit, its Tier-1 content hash is
unchanged, and everything that rests on that hash — the §3.1 equality oracle,
the distribution spec's supply-chain witness, a cached attachment, a signed
package's content address — is undisturbed by a tenant editing a board's
columns.

This is `connector.md` §3.6's sentence and CK-4's refusal, made mechanical for a
first-party noun: **discovery never changes the grammar, and neither does a
tenant schema.** `xap-schema-021` is the case that grades it, and it is the case
whose red would mean the kind had become the thing it was written not to be.

---

## §4. The surface

**No new function, no new option, no new module.** The kind is reached entirely
through the surface that already exists:

| What | Through |
|---|---|
| declaring the kind | `kind=schema-as-data` and `tenant-fields=true` in a `*.feature.cxd` |
| composing it | `[$xap:compose]` — unchanged signature; W-gate conflicts unchanged (§4.6) |
| attaching it | `[$xap:run {… grammar: G}]` — unchanged |
| editing a tenant schema | `[$xap:emit]` of one of the four verbs, through any act path (§4.9 item 3): in-process, `POST /intent`, the serve bridge, a source pump |
| reading a tenant schema | `[$xap:state]` over the schema noun's route, and the composed grammar for what is fixed |
| a tenant field's value | `[$xap:state]` over the subject noun's route, as any field |

A deployment's **bound tightening** is a run option beside the others —
`[$xap:run {… bounds: {max-tenant-fields: N}}]`, a map of a rule's `bound=` name
to a non-negative integer (anything else refuses the run, `CXER4852`); the
ceiling is §5's and a deployment may only lower it (`connector.md` §4.6's rule,
which this kind adopts rather than restates).

A hosted XAP declares the same tightening as data in its deployment document:
`[runtime [bounds max-tenant-fields=N]]`, one attribute per ceiling. The host
compiles the row into that `bounds:` map and hands it to the same validator.
`bounds:` in the host's opts refuses `E_XAP_HOST_BINDING_MISPLACED`, as the other
document-only bindings do.

**The compose gate.** A declaration this kind refuses is a W-gate conflict of
the class it belongs to and carries no new code: a `kind=schema-as-data` feature
with zero or two subject nouns, a subject noun that is `derived=true`, and a
composite feature declaring the kind are each `[conflict code=:w1 …]`-class
feature-validity failures reported by `compose-report` and raised by `compose`
as `CXER4870` with every other conflict, never first-failure.

---

## §5. Bounds, and the attack surface the corpus carries

Every bound is a **ceiling a deployment may tighten and may never raise** — the
rule `connector.md` §4.6 states for the discovery bounds this kind is modeled
on. Two of the four dimensions a discovered schema needs are closed here **by
construction rather than by counting**, which is the advantage of owning the
noun instead of fetching it.

| Bound | Ceiling | Refusal |
|---|---|---|
| tenant fields per subject noun, retired ones counted | 512 | `CXER4865` (the `scope=fold` rule) |
| field-name octets | 64 | `CXER4867` (the `[len]` on `card-field-name`) |
| field-label octets | 128 | `CXER4867` (the `[len]` on `card-field-label`) |
| total tenant-schema octets per subject noun | derived from the three above, not declared separately | — |
| nesting depth | **1, by construction** — a tenant field is a scalar and has no children | the type enum (`CXER4867`) |
| references and their expansion | **none, by construction** — `ref` is not a tenant type, so a self-referential schema is unsayable | the type enum (`CXER4867`) |

The last two rows are where this kind is stronger than discovery: `connector.md`
§8 must bound `$ref` expansions and detect a self-referential document because
it is reading a stranger's JSON Schema. Here there is nothing to detect.

### The attack classes

Each is a case in `conformance/xap/xap-schema.cxd`, and each is first in that
file because it was written first.

| # | The attack | What refuses it | Case |
|---|---|---|---|
| 1 | a field named to collide with a **verb** | the reserved-name rule — the grammar's own namespace is safe by N-COMPOSE-0, but a tool descriptor and a posted form put a field name and a verb name in ONE list, so the name is refused at the write rather than namespaced in every projection | `xap-schema-001` |
| 2 | a field colliding with a **compose-time field** | the same rule — two declarations for one field path, one typed by the feature and one by the tenant, and the write point never picks | `xap-schema-002` |
| 3 | a **type change under live data** | the declared transitions of §3.3 — a narrowing is not declared, so the refusal is static and reads nothing | `xap-schema-003` |
| 4 | a schema **over the bound** | the `scope=fold` count rule | `xap-schema-004`, `005` |
| 5 | a field **crossing a noun** | the type enum of §3.3, in its three shapes: `:ref`, a sibling noun's name, and `:geo-point` | `xap-schema-006`, `007`, `011` |
| 6 | a schema edit that would **add a verb** or **change an effect** | the parameter class, first at the enforcement point | `xap-schema-008`, `009` |
| 7 | declare/retire **churn** past the bound | a retired field keeps its slot | `xap-schema-010` |
| 8 | **view roles that contradict** — a hidden field still offered as a facet | the view-coherence rule | `xap-schema-012` |

Attack 7 is the one a count-the-visible-fields bound would miss entirely: the
stream would grow without limit while the number never moved.

---

## §6. Error codes

**This kind allocates none**, and that is a decision rather than an omission.

The `cx-xap` allocation is spent: `CXER4850–4879` is full (the §4.9 sub-band
closed at `4869`), `4880–4889` belongs to xap-dist with `4885` reserved
unallocated, and `4903–4919` is reserved for the served bridge's attribution
surface — [`xap.md`](xap.md) §8 and
[`../process/governance.md`](../process/governance.md) §9.6 both say a new
refusal class at the pre-commit point would need a **band decision** taken with
knowledge of what it is for.

It does not need one. Every refusal this kind names is a class the one
enforcement point already raises, at the same position, in the same order, with
its meaning unchanged:

| Code | Symbol | Raised here when |
|---|---|---|
| `cx-err:CXER4869` | `E_XAP_PARAM_UNDECLARED` | a schema edit carries a field the verb's list does not name — a verb, an effect, a scope; or a subject write carries a field neither the noun nor the tenant schema declares (§3.2) |
| `cx-err:CXER4867` | `E_XAP_FIELD_TYPE` | a field name or label over its octet bound; a `type` outside §3.3's seven; a subject value that does not satisfy its tenant field's type (§3.2, §3.3) |
| `cx-err:CXER4868` | `E_XAP_TRANSITION` | a `widen` whose current type is not in the declared `from` set for its `to` (§3.3) |
| `cx-err:CXER4865` | `E_XAP_RULE_REFUSED` | a reserved name, a schema over the field-count ceiling, or view roles that contradict (§3.2, §3.5, §5) |
| `cx-err:CXER4870` | `E_XAP_COMPOSE_CONFLICT` | the declaration itself is malformed — zero or two subject nouns, a derived subject, a composite declaring the kind (§4) |
| `cx-err:CXER4850` | `E_XAP_UNAUTHORIZED` | the PEP denied a schema edit; nothing appended, before any law ran (§8) |

Every one of these is asserted by a case, so `cxer-registry-gate` reads the
claim from the corpus rather than from this table.

---

## §7. Conformance

`conformance/xap/xap-schema.cxd`, `ring=2`, 27 cases, every one enforced (they
were red by construction until the code landed). `xap-schema-001 … 015` are §5's
attack classes and §4's compose-gate refusals — 013 the re-declaration that
would retype, 014/015 a kind with no subject and with two; `xap-schema-020 … 031`
are the positive shapes — the synthesis read off the composed grammar, the
unmoved hash, a data write validated against a tenant field and one refused by
it, a field no record holds, an admitted widening, the `[views]` roles and the
`[group]` clause with its `dir`, the ux claim, the journal record, a retired
field omitted with its data intact, and a retired field re-declared as the same
record.

Every case composes the **same** board feature, so a reader comparing two cases
compares two schema edits and not two boards. Every runtime is unbound: no port,
no store URL, no `grant=`, no `--manual-clock`.

---

## §8. Capabilities

**None new.** A schema edit is an intent of a declared verb, so the authority
question is the one `authz` already answers: four verbs, four grants, decided at
the one PEP checkpoint before the journal append, under the tenant's hard
partition. A grant over `declare-<subject>-field` is the grant to change a
tenant's schema, and it is a different grant from the one over the subject's own
verbs — which is what lets a deployment give a workspace admin the columns and
everyone else the cards.

**No grant is minted per tenant field**, and that is deliberate: a grant set that
grew with the data plane would be an authority surface a tenant could enlarge,
which is exactly the "change an authority" column of §3.1. Field-level
visibility, where a deployment wants it, is P0-47's default-omit and the
`show=disabled` hint — authorization, decided where `ux.md` decides it.

---

## §9. Integration map — what this kind owes each module, and what it refuses

| Module | What this kind uses | What it does NOT do | Graded by |
|---|---|---|---|
| [`xap_grammar_composition.md`](xap_grammar_composition.md) | §4.6's closed scalar set and `[types]`; §4.9's one enforcement point and its class order; §4.9a's `[check]` and §4.9b's environment; §4.11's transitions; §4.5's `[views]` ground; §8's carriage of the composed grammar | add a W-check, a conflict code, or any compose-time input from the schema plane (the one binding it uses, `$bound`, is read off the rule's own declared `bound=` — §2.3) | `xap-schema-001 … 012`, `020`, `021` |
| [`xap.md`](xap.md) | §2.1's cascade and N-CORE-1; §2.2's PEP; §8's error bands, unextended | allocate a code, add a `[$xap:*]` function, or change a run option's meaning | `xap-schema-029`, `008`, `009` |
| [`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) | §2.1's claim-key pair; §10.6's admission of `[ux:group]`/`[ux:facet]`/`[ux:sort]`; P0-14's cascade | admit a vocabulary member, mint an address form, or widen what a principal may see | `xap-schema-026`, `027`, `028` |
| [`../platform/connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) | §3.6's shape and §4.6's tighten-never-raise rule, for first-party nouns | re-specify discovery, or let a discovered schema reach a first-party noun | `xap-schema-004`, `005` |
| [`../platform/journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) | the append as the commit point and the chain as the record | write a second copy of it anywhere | `xap-schema-029` |
| [`../platform/audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) | **nothing** — this kind emits no audit record and takes no §11 row; `journal.md`'s row is the one that covers it (§3.4) | claim an audit seam it does not have (RULED: 1434-b) | `xap-schema-029` |
| [`../core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) | the four named types are its declarations verbatim, with its clause catalog | extend the catalog, or mint a second constraint language | `xap-schema-005`, `006` |
| [`../platform/store/erasure_compliance.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store/erasure_compliance.md) | **nothing** — retirement is not erasure | delete a record or a value (§3.6) | `xap-schema-030` |

No `composition.md` seam row: this kind introduces no module-to-module
dependency that page's table lacks — every edge above is `xap` reading `xap`, or
a rule adopted from a page with no new call.

---

## §10. Decisions, collected

| Decision | What it settled |
|---|---|
| **SD-1** | the kind exists, it is written spec-first in this release, and its code lands this release only if ready before the final cut — otherwise it is the next release's first item, stated now |
| **VG-3** | `[group]`'s ground, which §3.5 reads for a tenant field rather than re-deciding |
| **INT-14** | the placement: this page, this corpus, the registry row `status=current`, the code phase in `vcx/platform/stdlib_xap.v` |
| **CK-4** / **1430-c** | the refusal of run-time grammar reads, which §3.8 is the first-party form of |
| **1434-b** | a page saying "audit" needs an `audit.md` §11 row; §3.4 says the opposite and names the row that covers it |
| **1268-b/c2/d** | the parameter class's exactness and its position first, which §3.2 relies on |
| **1308-CG-2/CG-3/CG-4** | `[check]`, the closed type set and declared transitions — the three mechanisms this kind is built from |

---

## §11. Completeness checklist

- [x] the kind's declaration, and what compose synthesizes from it (§2)
- [x] what the composed grammar fixes, what the tenant's schema varies, what it may never do (§3.1)
- [x] write-time validation, at the one enforcement point, class by class (§3.2)
- [x] the tenant type set, and a retype as a declared widening (§3.3)
- [x] the journal shape of a schema edit, and why there is no audit row (§3.4)
- [x] the `[views]` roles over a tenant field, `[group]` included (§3.5)
- [x] how the ux projection claims a field compose never saw (§3.7)
- [x] the grammar's Tier-1 hash unmoved by every edit (§3.8)
- [x] the bounds, two of them closed by construction (§5)
- [x] the eight attack classes, each with its case (§5)
- [x] error codes: none allocated, and why (§6)
- [x] conformance, capabilities, integration map (§7, §8, §9)
- [ ] the code phase — `vcx/platform/stdlib_xap.v`, the gate row flipped to `enforced`, `status=new` to `current`
