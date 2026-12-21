# `cx-platform/audit` — the record of what the platform did, who asked, under whose authority, and what was decided

```cx
[module-meta name=audit ring=2 tier=D status=current
  [standard ref='NIST SP 800-92' title='Guide to Computer Security Log Management (the retention, integrity and review obligations §3 answers)']
  [standard ref='ISO/IEC 27001:2022 A.8.15' title='Logging — the control an enterprise security review reads this module against']
  [standard ref='RFC 3339' title='Date and Time on the Internet: Timestamps (the [audit] at= instant)']]
```

**Status:** Current. Authored 2026-09-12 for **#1422** under **RULED: 1422-a**
(`ledger/rulings_2026_09_12_audit_sink_1422.md`), the decision recorded before
this document existed; implemented in the same issue under **RULED: 1422-b**,
the owner's answers to the two ⚠ rows this document raised (§12.2 rows 7 and 8).

The corpus was written **before the implementation** — `conformance/platform/audit.cxd`
existed and was red by construction while §1–§13 were the only thing that fixed
a value (§9), the `zip` hostile-container and `saml` XSW precedent
(**RULED: S-2**). `status=new` flipped to `current` in the commit that landed
`stdlib/audit.cx` + `vcx/platform/stdlib_audit.v`, the `sasl` / `smtp` / `imap`
precedent of #1085 and the `mailbox` precedent of #1413.

**Placement, stated before the spec rather than discovered after it (OL-15).**
The platform group. Namespace `cx-platform/audit` today and **`cx-platform/audit`**
after #1427; this document is written so that the rename is the *only* change —
no normative sentence names the `cx-stdlib/` prefix, and the prefix appears only
inside `[?lib …]` examples. Code `vcx/platform/stdlib_audit.v`, source
`stdlib/audit.cx`, corpus `conformance/platform/audit.cxd` (`ring=2`), band
`CXER6200–6299`.

Siblings: [`journal.md`](journal.md), which is the sink and owns every durability
property this module claims; [`authz.md`](../stdlib/authz.md), which **decides** what this
module **records**; [`session.md`](session.md), which resolves the principal an
`actor` names; [`security.md`](../core/security.md), whose §4 sentence about
audit-events is the sentence this module makes true.

**How to read a normative sentence here.** Every sentence in §1–§11 is a claim a
conformance case can fail, and §9 names the family that grades it; §13 holds the
two together and is itself gradeable — a capability with no section or no case
family is a **defect in this document**, not a note. A paragraph or block marked
**(illustrative)** is not graded and states a rationale, a comparison or an
example shape; it is never the source of a requirement.

---
## §1. Scope

`cx-platform/audit` is **the audit sink**: the one durable, attributed,
append-only, queryable record of what the platform did — who asked, under whose
authority, on what, and what was decided — with retention, tamper-evidence and
export.

It exists because six shipped or queued specifications say "audit" and point at
a channel that does not exist. `security.md` §2 is the capability **category**
table; §4 says *"Grants/denials are audit-events (see §5)"* and §5 says
*"capability events appear in the audit/trace"*, and no such sink is anywhere in
the tree. `smtp.md` §6.2 and `imap.md` §6.2 require a start-up audit event and,
lacking a sink, **RULED: 1085-c** put it on the effects-trace witness channel
under an `audit:` prefix and filed the sink proper as this issue. `authz.md` §2
and `xap.md` §22.4 make `[audit :required]` a mandatory clause of a guardian
grant with nothing behind it. `session.md` §4.4 emits attach/detach "into the
journal" with no reader. `sso` (**RULED: 1394-b**, items 10 and 11) requires
every break-glass login and every operator decision to be audited and surfaced.
`mailbox.md` §11 states in as many words that what #1422 still owes is *a
cross-module query verb and retention*.

**The invariant this module exists to hold, and the one sentence that summarizes
this document: no audit sentence in any specification is unbacked.** §11 is the
proof obligation — one row per component, naming what it emits, its detail
element, whether it refuses at boot without a sink, and the case that grades the
seam. A specification sentence that says "audit" with no §11 row is, from this
document forward, a defect in that specification.

### §1.1. Boundaries — what this module owns, what it does not, and the seam

A boundary is **ownership**, not a deferral: the capability exists in the
platform, another component owns it, and the seam is named. Nothing in this
table has a revisit trigger, because nothing here is missing.

| Capability | Owner | The seam | Graded by |
|---|---|---|---|
| Durability, ordering, the hash chain, per-stream `seq`, snapshots, retention, compaction, rotation, signing | [`journal.md`](journal.md) | the sink **is** the reserved stream `cx:audit` on a journal the deployment names (§2.5); every durability sentence in §3 is a citation of journal's, never a re-specification | `audit-040 … 059`, `audit-110 … 119` |
| Persistence, backends, content addressing, encryption at rest, blobs | [`store.md`](store.md) | reached only *through* journal; this module opens no store and names no backend | `audit-040 … 059` |
| **Deciding** whether a principal may perform an act | [`authz.md`](../stdlib/authz.md) | this module records the decision `authz` computed, and computes none (§2.2); `authz`'s own `check` is one of §11's emitters | `audit-060 … 079` |
| Verifying that an actor *is* who the record says | [`session.md`](session.md), [`authz.md`](../stdlib/authz.md) | `actor` and `authority` are recorded **verbatim and opaquely**, the `journal.md` §2.6 posture restated: this module is the recorder of who-did-what, not the gate that decided they could (§1.2 invariant 5) | `audit-060 … 079` |
| Diagnostic logging — levels, formatters, sinks, production toggles | [`log.md`](../stdlib/log.md), [`prof.md`](../stdlib/prof.md) | none. A log line is for a human reading a failure now; an audit record is evidence read next quarter. §5.7 says why one is never the other | `audit-100 … 109` |
| The effects trace (`out-effects`) and the capability mirror | `code.md` §6.5.1, [`security.md`](../core/security.md) §2.1 | the `audit:` prefix on that channel is this module's **unbound fallback** and nothing else (§2.7); it is deliberately not a capability name, so it can never be read as a charge on the mirror `check-effect-alignment` folds over (**RULED: 1085-c**) | `audit-100 … 109` |
| Erasure, data subjects, crypto-shredding, legal holds | [`erasure_compliance.md`](store/erasure_compliance.md), [`journal.md`](journal.md) §2.11 | an audit record is **subject-free by construction** (§3.5); a `[detail]` declaring journal's reserved erasure vocabulary is refused, not stored | `audit-020 … 039` |
| The meaning of a `[detail]` child | the **emitting module** | this module moves the detail verbatim and never parses, validates, normalizes or content-negotiates it — `journal.md` §2.3's value/envelope discipline one layer up (§2.3) | `audit-001 … 019` |
| Alerting, paging, dashboards, SIEM forwarding, metrics | the deployment | `query` and `export` are the read surfaces; §3.7 states the operator view as **records read by CXPath**, never a second subsystem (**RULED: 1394-b** item 11) | `audit-080 … 089` |
| The operator UI and the agent face | **#1416** / `xap` | `query` and `summary` are projectable declarations; `emit` deliberately is **not** (§4.4) | `audit-080 … 089` |

### §1.2. Invariants

These seven are **invariants**, not refusals. Each is a property of the model
that every verb preserves, and each is what a specific class of silent evidence
loss would violate. A case that breaks one is a defect in the implementation,
never a feature request.

1. **One record shape.** Every audit record is an `[audit]` element with the
   closed core of §2.1 and exactly one `[detail]` child. There is no second
   shape, no optional core member and no free-text record. A record whose core
   is incomplete is refused at `emit`, before the append — so a query never has
   to guess what a partial row meant.
2. **One sink per deployment, named once, at boot.** A process has at most one
   audit binding (§2.6). Re-binding to a different journal after a record has
   been emitted is refused, because a record split across two sinks is a record
   with two orders, and two orders over one estate is no order.
3. **Append-only, and never through a back door.** There is no update, no
   delete, no truncate and no rewrite verb — the substrate has none
   (`journal.md` §4.5) and this module adds none. Retention prunes only behind a
   **signed** snapshot covering the pruned window (`journal.md` §4.9), so
   "the audit log was cleaned up" is not expressible without leaving a signed
   artifact that says so.
4. **A record is subject-free.** `subject=` on an `[audit]` element names a
   **resource**, never subject content, and a `[detail]` carrying journal's
   reserved erasure vocabulary (`subject=` / `nonce=`, `journal.md` §2.11) is
   refused (`CXER6205`). An audit record that can be crypto-shredded is not an
   audit record (§3.5).
5. **Attribution is recorded, never adjudicated.** `actor` and `authority` are
   opaque strings this module stamps verbatim into the journal envelope and
   never interprets, validates or authorizes — `journal.md` §2.6's bright line,
   inherited unchanged. A record is evidence of what the platform did under the
   identity the platform had resolved; it is not proof that a stranger was who
   they claimed.
6. **Emitting never changes the act.** `emit` is called *after* the act it
   records has been decided, and its own failure never becomes the act's failure
   (§6.5). An audit sink that could refuse a login is an availability weapon;
   the fail-closed decision was already made once, at boot (§2.6), where a
   deployment can fix it.
7. **Absence is not a fault, and a fault is not an absence.** A query that
   matches nothing answers a present-empty `[audit-result total=0 …]`; an
   unbound `sink` read answers the **absence channel** (the empty node-set),
   never `null`; a query that cannot be *performed* answers an `[err]`. A
   capability denial arrives as `CXER0271` from journal's store effect point,
   **verbatim** — never remapped into a `CXER62xx` and never collapsed into
   "nothing was recorded".

### §1.3. Deferrals

A deferral appears here only where the capability is genuinely absent **and**
the trigger that would revisit it is honest and measurable. There are four.

- **Forwarding to an external SIEM (syslog/RFC 5424, CEF, OTLP, a vendor
  collector).** There is no syslog framing, no CEF encoder and no OTLP exporter
  anywhere in the tree, and a private copy of one inside the audit module would
  be a second wire surface nobody reviews. What this module gives instead is
  `export` (§5.4), which produces a signed, self-verifying document over a
  pinned window — the artifact a forwarder would carry, without the forwarder.
  **Revisit trigger:** a deployment in #1417's matrix whose security review
  requires continuous forwarding rather than periodic export, **or** an
  `otlp`/`syslog` module landing beside `http` — at which point the forwarder
  reads `query` and this module changes not at all.
- **Alerting on a record (a rule that fires when a `:deny` matches a pattern).**
  `flow` is the choreography substrate and `journal:subscribe` is the tail-follow
  primitive (`journal.md` §3.3); an alert is a flow bound to the sink's stream,
  and writing a second rule language inside audit is exactly what `mailbox.md`
  §3.11 refused for mail rules.
  **Revisit trigger:** none — this is a boundary in deferral's clothing, and it
  is recorded here only because a reader looks for it here.
- **Cross-tenant and cross-deployment aggregation.** A journal is single-tenant
  by construction and carries **no cross-tenant addressability**
  (`journal.md` §2.1, §4.1); this module inherits that as the absence of a
  surface, not as a check. An estate-wide view over many tenants is a caller
  composing many `query` results, and the composition is order-independent
  because the underlying folds are (`journal.md` §2.1.1).
  **Revisit trigger:** `distributed_store`'s replica feed carrying evidence
  streams across deployments (stream 9, ruling L173) — at which point the
  composition is the substrate's and still not a verb here.
- **Per-record signing (non-repudiation of an individual record's authorship).**
  `journal.md` §1 places per-entry authorship non-repudiation in
  `authz` + `crypto` (`xap.md` §22.9) and gives **integrity of history** — the
  chain — instead; this module inherits exactly that split, and §3.3 states what
  each buys and what neither does.
  **Revisit trigger:** an `authz` assurance tier requiring a signature on the
  audit record itself (a T2 act whose *record* must be independently
  attributable) — at which point the signature rides the `[detail]` as the
  emitting module's own child and the envelope is unchanged.

### §1.4. The consumers, and why this is a module

Five consumers share one record set, which is why this is a module and not a
private helper in each of them:

1. an **enterprise security review** — the reader §3 is written for, who asks
   what is recorded, how long it is kept, who can change it, and how it is
   exported;
2. an **operator** — who asks what happened to *this* resource, or what *this*
   principal did, in *this* window (§3.7);
3. an **agent's supervisor** — a person or a second agent asking what an agent
   did and under whose grant (§4);
4. **every emitting module** in §11 — which needs one call, not eleven private
   log shapes;
5. **compliance** — retention, hold, export and the erasure boundary (§3.5),
   which must see every record any of the other four can see.

---
## §2. The record

### §2.1. `[audit]` — the fixed core and the module's detail

```cx
[audit module=smtp action=:tls-policy
  actor="service:mta-1" authority="boot"
  subject="tcp://0.0.0.0:25"
  decision=:announced at="2026-09-12T04:10:00Z"
  [detail [tls-downgrade setting=:none bind="tcp://0.0.0.0:25"]]]
```

The core is **closed** — these seven attributes, all mandatory, no others
admitted (an unknown core attribute is `CXER6200`):

| Member | Type | Meaning |
|---|---|---|
| `module` | `string` | the emitting module's short name, from the closed §11 registry. An unregistered name is `CXER6201` — a module name invented per deployment is one a query cannot name, which is `security.md` §6's `E_CAP_UNKNOWN` posture applied to the record |
| `action` | `symbol` | what was attempted, in the module's own vocabulary (`:login`, `:tls-policy`, `:break-glass`, `:move`, `:revoke`). Not closed across modules — §11 closes it **per module** |
| `actor` | `string` | the principal the platform had resolved, in one of the three shapes `principal:<id>` / `service:<id>` / `agent:<id>` ([`session.md`](session.md) §2.15, and `mailbox.md`'s usage). Any other shape is `CXER6200`: a principal shape invented per deployment is one an authorization rule and a query both fail to name |
| `authority` | `string` | the authority basis — a delegation id, a grant id, an approval's Tier-1 address, or the literal `"boot"` when the act had no grant basis. Never empty: `journal` refuses an unattributed append (`journal.md` §3.2), so an authority is owed on every record whether or not a grant was involved |
| `subject` | `string` | the **resource** acted on, in the emitting module's own resource scheme where it has one (`mailbox.md` §3.2's `/mail/<tenant>/<account>/…`), otherwise the addressable thing itself (a bind, a URL, a proposal's Tier-1 address, a principal id). **Stable**: the same thing gets the same subject string across records and across modules, which is the property that makes "everything that happened to X" a fold rather than a search |
| `decision` | `symbol` | one of the closed five (§2.2) |
| `at` | `string` | an RFC 3339 instant with an explicit offset — the **valid time** of the act, as the emitter observed it (§2.4) |

and exactly one child:

| Child | Meaning |
|---|---|
| `[detail …]` | **exactly one**, whose single child is an element in the emitting module's own vocabulary (§2.3). Zero, two, a scalar, or a `[detail]` with no element child is `CXER6200` |

`actor`, `authority` and `subject` are each at most `max-identifier-bytes` (§7)
and may contain **no** `CR`, `LF` or `NUL` — refused where the value is
**accepted** (at `record` / `emit`), not where it is rendered, and in both
directions. A record that reaches storage cannot be made to break a renderer
that never saw it; this is `mailbox.md` §1.2 invariant 5 and `imap.md` §8's rule
for the same class, and it is the reason the injection family (`audit-020 …
029`) exists.

**The five plus two (illustrative).** **RULED: 1422-a** names five core members;
`action` and `authority` complete them. A decision with no act recorded is a row
an operator cannot read — `:deny` on `/mail/acme/dana@acme.example` does not say
whether a read or an erasure was refused — and journal will not accept an
unattributed append at all, so an `authority` is owed regardless.

### §2.2. `decision` — the closed five

| `decision` | When | Example |
|---|---|---|
| `:permit` | an **authority** decision that allowed the act | `authz:check` permitted a refund |
| `:deny` | an **authority** decision that refused it | `authz:check` denied; a session replay refusal |
| `:applied` | an act that **happened** and is recorded for the record, no authority decision involved | a key rotated; a mailbox message moved; an agent labelled a message |
| `:refused` | an act **declined on policy or on a bound**, not by an authority decision | a capability denial; an IMAP autologout; a rate bound; a provisioning refusal |
| `:announced` | a **posture or configuration fact**, recorded once at start-up rather than per act | smtp's and imap's loud TLS opt-out; the audit binding itself |

The set is closed. An unknown spelling is `CXER6203`, refused at `record` and at
`emit` and **never recorded** — the same fail-closed posture the grant surface
gives a typo'd capability name (`security.md` §6 C2), and for the same reason: a
typo'd decision must never become a silent "something happened", because it
flips every count in §5.3's fold and makes the record lie by omission.

**Why five and not two (illustrative).** `:permit` / `:deny` alone cannot record
a key rotation, a TLS downgrade or an autologout, and a sink that can only
record authority decisions is a sink `smtp.md` §6.2 cannot use. Splitting
`:refused` from `:deny` keeps the authority questions countable on their own —
"how many denials last week" must not be inflated by every rate-limited
connection.

### §2.3. `[detail]` — the module's own vocabulary, moved and never parsed

`audit` stores the `[detail]`'s element child **verbatim** and never parses,
validates, normalizes, re-orders or content-negotiates it. This is
`journal.md` §2.3's discipline one layer up: a thin module owns its **envelope**,
not its cargo — `audit` owns the core and the chain coordinates, the emitting
module owns the meaning.

Three rules bound the cargo without reading it:

1. the child is an **element**, never a scalar or a sequence (`CXER6200`);
2. its node name is a **single name from the emitting module's row in §11** —
   the row closes the detail vocabulary per module, so a reader of §11 knows
   every shape a module can produce (an unnamed shape is `CXER6201`);
3. it is within §7's size, depth and child-count bounds, checked **at `emit`
   before the append**, so a detail bomb costs one refusal and not a commit
   (`CXER6206`); the chain head does not move and nothing is stored.

A `[detail]` that carries journal's reserved erasure attributes (`subject=`,
`nonce=`) anywhere in its subtree is `CXER6205` (§3.5).

### §2.4. Two time coordinates, both recorded, never conflated

Every record carries **two** times, and this module never collapses them:

- **`at=` — valid time.** When the act happened, as the emitter observed it. It
  is supplied by the emitter and is the emitter's clock (or its `opts.now`),
  never read by this module.
- **the entry's `ts` — transaction time.** When the record was committed,
  assigned by `journal:append` and monotonic non-decreasing with `seq`
  (`journal.md` §4.3).

They differ, legitimately and routinely: a queued record, a clock skew across
two hosts, an act decided before a sink existed. `query` filters on **either**
axis and says which (§5.3): `from`/`to` are the valid-time window; `since` /
`at-seq` are the transaction window. This is `journal.md` §2.9's bitemporal
vocabulary used exactly as specified rather than re-invented, and it is the
reason "what was decided on Tuesday" and "what the log knew by Tuesday" are two
different, answerable questions.

`at` MUST carry an explicit offset (`Z` or `±HH:MM`). A floating local time is
`CXER6200`: an audit record whose hour depends on where it is read is not
evidence.

### §2.5. The sink — the reserved stream `cx:audit`

The sink is the **reserved per-tenant stream `cx:audit`** on a `journal` the
deployment names. It is not a new store, and this module introduces no
persistence, ordering, digest, signing or retention mechanism of its own — the
`cx:erasure` / `cx:legal-hold` precedent (`journal.md` §2.11, rulings L187/L188)
spent a third time.

- **Per-stream chain, per-stream `seq`.** The sink is one aggregate in journal's
  §2.1.1 model: its own dense, gap-free, 1-based `seq` and its own hash chain,
  so audit appends never contend with a module's own stream and disjoint streams
  commit in parallel.
- **One tenant.** A journal is single-tenant by construction; the sink is
  therefore per tenant, and there is no cross-tenant read surface here because
  there is none below (§1.3).
- **Records written by other modules on their own streams are still audit.**
  `mailbox` journals every mail mutation on `mail:<tenant>:<account>`
  (`mailbox.md` §2.14); `authz` journals every authority transition
  (`authz.md` §2.6). `query` reads **across** streams (§6.6) so those records
  are not copied into `cx:audit` — copying evidence is how two records of one
  fact come to disagree.

**The hand-authored append: refused (RULED: 1422-b).** `journal` refuses a
direct `append` to `cx:erasure` (`CXER4622`) because a hand-authored erasure
record would forge the evidence basis. The identical reservation now holds for
`cx:audit`: `journal.md` §2.11 reserves the stream and a direct `append` there
refuses **`CXER4623`** (`E_AUDIT_RECORD_RESERVED`, allocated beside its twin in
journal's own band). `emit` reaches the stream the way `erase-subject` reaches
`cx:erasure` — the command's own internal append inside the handle's
reserved-append scope — so the sink has exactly one writer, and the forgery is
**unrepresentable** rather than merely reportable. The reservation carries one
consequence journal states in the same place: the reserved erasure vocabulary
does **not** reach an `[audit]`-rooted payload, because an `[audit]`'s
`subject=` names a **resource** (§2.1) and audit records are not erasable
(§3.5) — without that, every record would be sealed under a destroyable key,
which is the outcome §3.5 refuses.

**The `[foreign]` row is what the reservation cannot reach.** A reservation
closes the forward door; it cannot close a door already walked through. An
entry on the sink's stream that is not a well-formed record — one that
**predates** the reservation, or one on the deployment-named alternate reserved
stream of §5.1, which `journal` does not reserve by name — is reported by
`query` as a `[foreign stream= seq= reason=…]` row: never dropped, never counted
as a record, never silently rendered as one, and named by `verify` in its
finding (§5.4). A gap that is visible in every read is a gap that cannot be
traded on.

### §2.6. The binding — one deployment, one sink, named at boot

```cx
[audit-sink tenant="acme" stream="cx:audit" state="bound"
  journal="file:///var/xap/acme" head-seq=418 bound-at="2026-09-12T04:00:00Z"]
```

`bind` (§5.1) installs the process's audit binding from an already-open
`[journal]` handle and returns the `[audit-sink]` value. The binding is
**process-scoped** and there is at most one (§1.2 invariant 2): a second `bind`
naming the *same* journal is idempotent and returns the same value; a second
`bind` naming a *different* journal after any record has been emitted is
`CXER6204`.

The binding takes a **handle**, not a URL, for the reason `mailbox.md` §2.13 and
**RULED: 1395-a** give: the deployment already opened its journal, and a second
open is a second store handle with its own capability charge, its own lifecycle
and its own chance to point somewhere else.

**The boot refusal.** A module whose specification says an act MUST be audited
calls `require` (§5.1) **at start-up** — at `serve`, at `listen`, at deployment
construction — and *not* at the first such act. With no binding installed,
`require` raises `CXER6202` naming the module and the specification sentence
that requires it, and the deployment does not start. §11's **Requires at boot**
column is the closed list of who must call it.

This is the load-bearing operational decision of this document. A deployment
that discovers at 03:00, on its first break-glass login, that nothing was
recording has already lost the record; the same deployment told at boot that its
`sso` configuration names no audit journal fixes one line and starts. Fail-closed
belongs where a human is present and the blast radius is one process start —
never at the act, where it becomes an availability weapon (§1.2 invariant 6).

### §2.7. The unbound fallback — the `audit:` effects-trace prefix, and nothing more

With no binding installed, `emit` does **not** fail and does **not** go silent.
It writes the record's canonical one-line rendering to the effects-trace witness
channel under the `audit:` prefix (**RULED: 1085-c**) and returns a present
`[audit-receipt bound=false …]` naming the record and the channel.

That channel is, from this document forward, the **fallback** and never the
sink. In one sentence: **it is not durable, not attributed, not queryable and
not retained.** It is process-global, ordered and observable — which is exactly
enough for a unit test, a CLI one-shot and an unconfigured process to leave a
trace, and exactly not enough for anything §3 claims. The `audit:` prefix is
deliberately not a capability name, so a fallback line can never be read as a
charge against the capability mirror `check-effect-alignment` folds over
(**RULED: 1085-c**, restated here because this module is now the reason the
channel has that prefix).

**Why `emit` does not refuse when unbound (illustrative).** Refusing would turn
every unconfigured unit test and every one-shot invocation into a failure, and
the pressure that creates is a developer deleting the `emit` call — which loses
the record in the deployment that *did* configure a sink. The refusal belongs at
boot (§2.6), once, where it is fixable.

**The shipped consequence.** `smtp`'s and `imap`'s three existing
`effects_trace_note('audit', …)` call sites become `audit:emit` calls whose
unbound path emits the **same line**, so `smtp.cxd`'s and `imap.cxd`'s pins do
not move when this module lands. §11's rows carry that as a normative
requirement, and `audit-100 … 109` grades it.

### §2.8. What is not an audit record

Stated because the boundary is the module's whole value:

- **A log line is not an audit record.** `log` is diagnostics for a human
  reading a failure now: unattributed, level-filtered, disabled in production by
  configuration (`prof.md` §3.5), and written to a file an operator can edit. An
  audit record is evidence read next quarter. Neither substitutes for the other
  and this module never formats one (§5.7).
- **A metric is not an audit record.** A counter says how many; a record says
  who, on what, under whose authority. **RULED: 1394-b** item 11 — *metrics are
  records, not a new subsystem* — is answered by `summary` (§5.3), which counts
  the records themselves rather than maintaining a parallel counter that can
  disagree with them.
- **A journal entry is not automatically an audit record.** Every audit record
  is a journal entry; most journal entries are not audit records. `query` reads
  a module's own stream for records that carry the `[audit]` shape (§6.6) and
  reports everything else it encounters on `cx:audit` as `[foreign]` (§2.5).
- **A trace event is not an audit record** — see §2.7.

---
## §3. The enterprise model

The reader of this section is an enterprise security review. Its five questions
are: what is recorded, who can read it, how long is it kept, who can change it,
and how does it leave the building.

### §3.1. Who reads it, and under what authority

Reading the audit record is itself an authorized act, and this module names the
resource so `authz` can decide it:

- the resource for the sink is **`/audit/<tenant>`**; for a scoped read,
  **`/audit/<tenant>/module/<module>`** and **`/audit/<tenant>/actor/<actor>`**.
  Every segment is percent-encoded, the `mailbox.md` §3.2 rule 4 discipline.
- `query`, `summary`, `verify` and `export` are the read surface, and a
  deployment gates them with `authz:check` at its own call site. This module
  **names** the resource and **does not** call `check` — it has no PEP, because
  a sink that decided who may read it would be an authority, and an authority
  whose decisions are recorded by itself is a circle.
- **Reading is not recorded by default, and there is one `opts` that makes it
  so.** `query` with `opts.record-read` emits an `[audit]` of its own
  (`module=audit action=:query decision=:applied`) before answering. It is off
  by default because on by default is an infinite regress in the deployments
  that page through a year of records; it is offered because a review that
  requires "who read the audit log" must be able to have it.

### §3.2. Retention is the journal's, and pruning leaves a signed artifact

This module specifies **no** retention mechanism. Retention is
`journal:retain` + `journal:snapshot` + `journal:compact` (`journal.md` §3.7,
§4.9–§4.11) applied to the `cx:audit` stream, and the property that matters to a
review is journal's own **cover rule**: *you may never prune un-snapshotted
history.* Pruning the audit stream therefore requires a **signed** snapshot
covering exactly the pruned window, and the snapshot records the stream head it
anchors.

The consequence, stated plainly for the reviewer: **"the audit log was cleaned
up" is not expressible without leaving a signed artifact that says what was
covered and by whom.** A deployment that wants a 7-year retention sets it on the
journal; a deployment that wants none prunes nothing and the chain grows. No
verb here shortens a window, and there is no `audit:purge`.

### §3.3. Tamper-evidence, and precisely what it does and does not prove

- **What the chain proves.** Each record's hash covers its predecessor
  (`journal.md` §4.2), so altering or removing any past record breaks every
  subsequent link and `verify` (§5.4) reports the first offending `seq` as a
  **finding** — a present value, never a fault (`journal.md` §2.5, SAP §1). A
  signed snapshot anchors the whole stream at a checkpoint and is verifiable
  independently of the process that wrote it (`journal.md` §4.8).
- **What attribution proves.** `actor` and `authority` are **inside** the hashed
  canonical bytes (`journal.md` §2.2), so the attribution of a record cannot be
  changed without breaking the chain.
- **What neither proves.** That the actor *was* who the platform resolved
  (that is `session`'s and `authz`'s, §1.1), and that this *particular* record
  was authored by that actor rather than by the platform on their behalf —
  per-entry authorship non-repudiation is `authz` + `crypto`'s
  (`xap.md` §22.9) and is §1.3's fourth deferral. This document claims
  **integrity of history**, which is what a chain gives, and claims it exactly.

### §3.4. Export — the artifact that leaves the building

`export` (§5.4) produces a **signed, self-verifying document** over a pinned
window: the records, the stream head-set it was taken at, the covering
snapshot's signature, and the filter that selected them. Three properties make
it an artifact a counterparty can use:

1. **Re-derivable.** A second export over the same window and filter produces a
   byte-identical record list, because the window is pinned by chain position
   and the order is §6.2's total order. An export verifiable by re-derivation is
   what an e-discovery or audit counterparty asks for — `mailbox.md` §6.14's
   property, applied here.
2. **Self-verifying.** The manifest carries the snapshot signature and each
   record's hash, so a recipient with the public key verifies the chain segment
   without access to the journal.
3. **Honest about omission.** A record omitted because its `[detail]` referenced
   a lawfully erased payload is **reported** in the manifest as an
   `[erased-omitted]` row, never silently dropped (the `erasure_compliance`
   discipline, `mailbox.md` §3.7).

Formats are the closed set `:cx` (the canonical CX document, the default and the
only self-verifying one) and `:json-lines` (one record per line, for a
forwarder — carrying the hashes but not the signature basis, and the spec says
so on the row). Anything else is `CXER6207`.

### §3.5. Erasure, and why the record is subject-free

An `[audit]` names a **resource** as its subject and carries no subject content,
so a lawful shred of a data subject's payloads (`erasure_compliance.md`,
`journal.md` §2.11) never reaches an audit record: there is nothing sealed under
a destroyable key to destroy. A `[detail]` that tries to change that — by
carrying journal's reserved `subject=` or `nonce=` attributes anywhere in its
subtree — is `CXER6205`, refused at `emit` before the append, for journal's own
write-time reason: entries are immutable, so an unshreddable-or-shreddable
declaration must never be **recorded**, because the read side then has nothing
to repair.

**The honest residue, ruled (RULED: 1422-b, §12.2 row 7).** An
`actor` is an identifier, and in a `principal:` deployment it can be personal
data. This document **declines** to declare audit records erasable: the
alternative makes the audit chain shreddable, which defeats the artifact §3.2
and §3.3 exist to produce. An erasure request that reaches actor identifiers is
therefore answered by the deployment's **retention window**, not by shredding
the chain — and a deployment whose regulator requires otherwise sets a shorter
window on the journal. The trade-off is stated rather than hidden because it is
the one an enterprise review will ask about, and the owner ruled it stands: an
audit chain that can be shredded proves nothing about what was **not** shredded,
so the artifact §3.2 and §3.3 exist to produce would be destroyed by the
alternative.

### §3.6. Multi-tenant

One sink per tenant, structurally: a journal carries no cross-tenant
addressability, so a record of tenant A is not reachable through tenant B's
binding — not by a runtime check but by the **absence of any surface**
(`journal.md` §4.1). A process serving many tenants holds one binding per
tenant's journal and selects by the journal it opened, exactly as `session` and
`mailbox` do. A `bind` whose `opts.tenant` disagrees with the journal handle's
tenant is `CXER6204`, refused at boot, because a sink pointed at the wrong
tenant's chain is a cross-tenant leak that every subsequent read would repeat.

### §3.7. The operator view — records read by CXPath, never a second subsystem

**RULED: 1394-b** item 11 requires the operator view to be *a set of records read
by CXPath*. That is what `query` returns: `[audit-result]` holding `[audit]`
elements, addressable by CXPath like any CX value. The six views an operator
asks for are six filters, not six features:

| The question | The filter |
|---|---|
| what happened to this resource | `{subject: "/mail/acme/dana@acme.example"}` |
| what did this principal do | `{actor: "principal:dana"}` |
| what did this agent do, and under whose grant | `{actor: "agent:triage-1"}` — `authority` is on every row (§4.2) |
| what was refused last week | `{decision: :deny, from: …, to: …}` — and `{decision: :refused}` separately, which is why §2.2 splits them |
| what did this module record | `{module: sso}` |
| what does the log know as of position N | `{at-seq: N}` — the transaction axis (§2.4) |

Counts are `summary` over the same filter, so a dashboard number and the rows
behind it can never disagree — they are one fold and its projection.

### §3.8. The rows that grade "enterprise-usable"

Each reads **NOT YET VERIFIED** until the named case family measures it; none is
a claim this document makes on its own behalf.

| Row | Measured by |
|---|---|
| Every act a specification calls auditable produces a record | §11's rows × `audit-060 … 079` |
| A required-but-unbound deployment does not start | `audit-090 … 099` |
| A record cannot be altered without breaking the chain | `audit-110 … 114` |
| A refusal from below is propagated verbatim, never re-coded | `audit-117`, `audit-059` |
| Pruning requires a signed covering snapshot | `audit-115 … 116` |
| An export re-derives byte-identically and verifies offline | `audit-118 … 119` |
| A year of records answers "who did what to X" in one fold | `audit-060 … 079` |
| No record is crypto-shreddable | `audit-030 … 034` |
| Reading the sink is itself authorizable, and recordable on request | `audit-080 … 089` |

---
## §4. The agent model

### §4.1. An agent's acts are audit records under `agent:<id>`

An agent is a principal with scoped grants (`session.md` §2.15's `agent:<id>`
shape; `authz`'s `[delegation … [to [agent …]]]`). Every act it performs through
a module in §11 produces a record whose `actor` is `agent:<id>` and whose
`authority` is **the grant that permitted it** — the delegation id, or the
Tier-1 address of the approval that admitted the act. Those two members on one
row are the whole agent story: *who* and *under whose authority* are never in
two places that can disagree.

### §4.2. "What did the agent do last Tuesday" is one fold

```cx
[?lib 'cx-platform/audit']
[$audit:query {actor: "agent:triage-1"
               from: "2026-09-08T00:00:00Z" to: "2026-09-09T00:00:00Z"}]
# ⇒ [audit-result total=38 offset=0 limit=200 …
#      [audit module=mailbox action=:label actor="agent:triage-1"
#        authority="cap:sha2-256:9a…" subject="/mail/acme/dana@acme.example/message/9416"
#        decision=:applied at="2026-09-08T09:14:02Z"
#        [detail [labelled name="$agent-triage-bulk" count=1]]] …]
```

One call, one window, across `cx:audit` **and** every module stream the sink's
journal holds (§6.6) — not eleven per-module queries a person has to join. This
is the sentence **RULED: 1413-b** named as the failure mode: *each module defers
correctly, the sum is unowned.* The sum is this verb.

`summary` over the same filter answers the supervisor's next question — *how
much, of what, and how much was refused* — as one fold over the same records:

```cx
[$audit:summary {actor: "agent:triage-1" from: "2026-09-12T00:00:00Z" to: "2026-09-13T00:00:00Z"}]
# ⇒ [audit-summary total=38 …
#      [by-module [count module=mailbox n=36] [count module=smtp n=2]]
#      [by-decision [count decision=:applied n=35] [count decision=:deny n=3]]]
```

### §4.3. An approval act reads as one fold

An agent's consequential act is a **proposal**, a **human approval** and a
**commit** (`authz.md` §3.10's `propose` / `approve` / `commit`; `xap.md` §22.4;
`mailbox.md` §4.4). All three records carry **the same `subject`** — the
proposal's Tier-1 address — so the whole approval act is one filter, in order,
with the human's identity on the middle row:

| Record | `module` | `action` | `actor` | `decision` |
|---|---|---|---|---|
| the proposal | `authz` | `:propose` | `agent:triage-1` | `:applied` |
| the approval | `authz` | `:approve` | `principal:dana` | `:permit` |
| the commit | `authz` | `:commit` | `agent:triage-1` | `:applied` |

A rejected or expired proposal produces the middle row with `:deny` and no
third — so "what did the agent ask for that a person refused" is also one fold,
which is the question a supervisor actually asks first.

### §4.4. An agent never writes its own audit record

`emit` is **not** an agent-projectable declaration (§4.5) and no verb here
accepts a caller-supplied record for an actor other than the one the calling
module resolved. The module performing the act writes the record; an agent that
could write its own record could write any record, and a sink whose rows an
agent authors is not evidence of what the agent did.

This is not a claim that the module can *verify* an actor — §1.2 invariant 5 is
explicit that it cannot, and `journal.md` §2.6 draws the same line. It is the
narrower and achievable claim: **the write surface is not reachable from the
agent tool projection**, so writing a record requires being the platform, not
being a caller of it.

### §4.5. The agent-tool projection

Projected (**RULED: 1352**, `x/tools.md`, `agent_tool_projection.md` §2): `query`,
`summary`, `verify` — each with a `[fn-doc][summary]`, each read-only, each
answering an operator or supervisor question. `export` is projected as
**propose-only**: it writes a document to a sink, which is an act with a
consequence outside the process.

Not projected, and stated so a later reader does not "fix" it: `bind`, `unbind`,
`require` (deployment lifecycle, not agent surface) and `emit` (§4.4).

A projected read is still gated by the deployment's `authz:check` on §3.1's
resource — the projection removes no authority question.

---
## §5. The public function surface

Signature notation matches [`journal.md`](journal.md) and
`mailbox.md`. `::element` is an `[audit]`, a handle, or a result
value; `::map` is an options or filter record. An optional read that may be
absent is typed `[returns element]` and yields the **absence channel** (the
empty node-set) when nothing is present (§1.2 invariant 7). Canonical call form
is `[$audit:VERB …]`; this module uses no infix and no `[?try]` (SAP §2).

Every verb's ring, capability and `[effects]` declaration is in §5.8's one
table — a verb missing from it is a defect in this document.

### §5.1. The binding and the boot requirement — the platform group

```
[?def bind    scope=public impure [returns element] ($journal::element $opts::map {}) ...]
[?def unbind  scope=public impure [returns null]    () ...]
[?def sink    scope=public impure [returns element] () ...]
[?def require scope=public impure [returns element] ($module::string $opts::map {}) ...]
```

```cx
[?lib 'cx-platform/audit']
[?lib 'cx-platform/journal']

[?let [= $j [$journal:open "file:///var/xap/acme" "acme"]]
  [$audit:bind $j {tenant: "acme"}]]
# ⇒ [audit-sink tenant="acme" stream="cx:audit" state="bound"
#      journal="file:///var/xap/acme" head-seq=418 bound-at="2026-09-12T04:00:00Z"]

[$audit:sink]
# ⇒ the same [audit-sink …] — or ABSENCE (the empty node-set) when unbound, never null

[$audit:require "sso"]
# ⇒ [audit-requirement module=sso satisfied=true stream="cx:audit" tenant="acme"]
#   unbound ⇒ CXER6202 naming the module AND the spec sentence that requires it

[$audit:unbind]
# ⇒ null — releases the binding; does NOT close the journal, which is the caller's
```

`bind` `opts`: `tenant` (asserted against the handle's tenant — a mismatch is
`CXER6204`, §3.6), `stream` (default `"cx:audit"`; a deployment may name a
different reserved stream, and any value not beginning `cx:` is `CXER6204`
because an audit sink on an ordinary aggregate would contend with a module's own
appends). A `bind` over a **closed** journal is `CXER4612` verbatim; over a
`read-only` one, `CXER6204` at boot rather than `CXER4603` at the first record.

`require` `opts`: `reason` (the spec sentence, carried into the `CXER6202`
message so an operator reads *why* rather than *that*).

### §5.2. Emitting — the platform group

```
[?def emit scope=public impure [effects [read] [write] [net]] [returns element] ($record::element $opts::map {}) ...]
```

```cx
[$audit:emit [audit module=sso action=:break-glass
               actor="principal:acme-admin" authority="d-breakglass-4"
               subject="/sso/acme/local-login" decision=:permit
               at="2026-09-12T03:02:11Z"
               [detail [break-glass reason="idp-outage" expires-at="2026-09-12T04:02:11Z"]]]]
# ⇒ [audit-receipt bound=true stream="cx:audit" tenant="acme" seq=419
#      hash='sha2-256:…' at="2026-09-12T03:02:11Z"]
#   unbound ⇒ [audit-receipt bound=false channel="audit:" note="sso/break-glass: …"]
```

`emit` validates the record (§2.1–§2.4, §7), lifts `actor` and `authority` into
the journal attribution, appends to the bound stream, and returns **one shape**:
an `[audit-receipt]` whose `bound=` discriminates. One shape and not two, and
never `null` — a caller that must know whether the record is durable reads one
attribute rather than matching on the shape it got back.

`opts`: `expect-pos` (journal's optimistic-concurrency position, forwarded
unchanged — a conflict is `CXER1114` and is retried **exactly** per
`journal.md` §3.2's rule, never a re-code), `now` (the transaction clock for a
deterministic fixture; the record's own `at` is never synthesized here).

**`emit` never re-raises as the act's failure.** §6.5 states the rule and §11's
rows require every emitter to honor it.

### §5.3. Reading — the platform group

```
[?def query   scope=public impure [effects [read] [write] [net]] [returns element] ($filter::map {} $opts::map {}) ...]
[?def summary scope=public impure [effects [read] [write] [net]] [returns element] ($filter::map {} $opts::map {}) ...]
```

```cx
[$audit:query {subject: "/mail/acme/dana@acme.example/message/9416"}]
# ⇒ [audit-result total=3 offset=0 limit=200 at-head-set='cx:audit=419,mail:acme:dana@acme.example=4831'
#      [audit module=mailbox action=:append …] [audit module=mailbox action=:label …]
#      [audit module=authz  action=:check  …]]

[$audit:query {module: sso decision: :deny from: "2026-09-05T00:00:00Z"} {limit: 50 offset: 100}]
# ⇒ [audit-result total=418 offset=100 limit=50 …]

[$audit:summary {actor: "agent:triage-1"}]
# ⇒ [audit-summary total=38 …
#      [by-actor   [count actor="agent:triage-1" n=38]]
#      [by-module  [count module=mailbox n=36] [count module=smtp n=2]]
#      [by-decision [count decision=:applied n=35] [count decision=:deny n=3]]]
```

The `filter` keys are a **closed set** — an unknown key is `CXER6208`, never
ignored, because a silently dropped filter answers a narrower question than the
caller asked while looking like the answer:

| Key | Axis | Meaning |
|---|---|---|
| `module` | — | one module name, or a sequence of them |
| `action` | — | one action symbol, or a sequence |
| `actor` | — | one actor string, or a sequence |
| `authority` | — | one authority string — "everything done under this grant" |
| `subject` | — | one subject string; with `subject-prefix` instead, every subject under a resource path |
| `decision` | — | one decision symbol, or a sequence |
| `from` / `to` | **valid time** (`at=`) | half-open `[from, to)`, RFC 3339 with offset; `from` after `to` is `CXER6208` |
| `since` / `at-seq` | **transaction** (chain position) | journal's own axis (§2.4); `at-seq` pins the read so a paging caller sees one consistent prefix |
| `streams` | — | the streams to read: the default is the sink's stream **plus** every stream the filter's modules declare in §11; `:all` is every stream the journal holds; a named stream the journal does not hold is `CXER6208` |

`opts`: `limit` (default `200`, max `max-query-limit`, §7), `offset`,
`record-read` (§3.1), `include-foreign` (default `true` — §2.5's `[foreign]`
rows; setting it `false` is an explicit, recorded choice to look away, and the
result's `foreign-omitted=` count still says how many).

Every result is **windowed** and carries `total`, `offset`, `limit` and the
`at-head-set` it was taken at, so a caller paging through a year sees one
consistent prefix and never repeats or skips a row (§6.4).

### §5.4. Integrity and export — the platform group

```
[?def verify scope=public impure [effects [read] [net]] [returns element] ($opts::map {}) ...]
[?def export scope=public impure [effects [read] [write] [net]] [returns element] ($filter::map {} $opts::map {}) ...]
```

```cx
[$audit:verify]
# ⇒ [audit-verification valid=true streams=1 records=419 at-head-set='cx:audit=419'
#      [foreign stream="cx:audit" seq=17 reason=:not-a-record]]
#   a BROKEN chain ⇒ valid=false with the first offending seq and the failure kind —
#   a FINDING, a present value, NEVER an [err] (journal.md §2.5, SAP §1)

[$audit:export {from: "2026-01-01T00:00:00Z" to: "2027-01-01T00:00:00Z"}
               {format: :cx sink: "file:///tmp/acme-2026-audit.cx"}]
# ⇒ [audit-export id="ax-419" format=:cx at-head-set='cx:audit=419' records=418 bytes=1184122
#      [snapshot seq=400 signature='ed25519:…'] [erased-omitted count=0]]
```

`verify` raises an `[err]` only when it cannot **perform** the check (a closed
handle, a backend fault, a capability denial) — reporting "invalid" is a
success, because reporting integrity is the whole point of the operation.

**A read with no binding is `CXER6202`, never an empty result** (§8): "nothing
happened" and "nothing was recording" are different answers, and only one of
them is the deployment's problem.

`export` `opts`: `format` (§3.4's closed set; anything else is `CXER6207`),
`sink` (a `store`/`io` URL whose own capability is charged at *its* effect
point), `sign` (default `true`; `false` produces a document usable for reading
and **not** as evidence, and the manifest says so on its face).

### §5.5. The pure half — Ring 1: no store, no journal, no clock, no capability

```
[?def record       scope=public pure [returns element] ($core::map $detail::element) ...]
[?def validate     scope=public pure [returns element] ($record::element) ...]
[?def fold-records scope=public pure [returns element] ($records::[sequence element] $filter::map {}) ...]
```

```cx
[$audit:record {module: smtp action: :tls-policy actor: "service:mta-1"
                authority: "boot" subject: "tcp://0.0.0.0:25"
                decision: :announced at: "2026-09-12T04:10:00Z"}
               [tls-downgrade setting=:none bind="tcp://0.0.0.0:25"]]
# ⇒ [audit module=smtp action=:tls-policy actor='service:mta-1' authority='boot'
#      subject='tcp://0.0.0.0:25' decision=:announced at='2026-09-12T04:10:00Z'
#      [detail [tls-downgrade setting=:none bind='tcp://0.0.0.0:25']]]
#   a malformed core ⇒ CXER6200 / 6201 / 6203 / 6205 / 6206 — the CONSTRUCTOR refuses

[$audit:validate [audit module=smtp action=:x actor="nobody"]]
# ⇒ [audit-check valid=false reason=:actor-shape member=actor]
#   the CHECKER reports a finding — a present value, never an [err]

[$audit:fold-records ($r1, $r2, $r3) {decision: :deny}]
# ⇒ [audit-result total=1 offset=0 limit=200 [audit … decision=:deny …]]
```

**The constructor refuses and the checker reports** — the SAP §1 discriminator
pair, and the reason both exist. `record` is what an emitting module calls, and a
malformed record must never reach the chain; `validate` is what a test, a linter
or an operator calls over a record that is already in hand, where a fault would
destroy the very finding being sought.

`fold-records` is the **pure core**: it filters and orders an
already-materialized sequence of `[audit]` values with no backend access, so
`query` and `summary` are exactly *read-then-`fold-records`* (§6.3) and the whole
filtering surface is gradeable offline under no capability at all — which is
what lets §9's corpus be written before the implementation.

### §5.6. The `opts` every read takes

`limit`, `offset`, `at-seq` and `streams` appear on `query`, `summary`, `verify`
and `export` with identical meaning; a verb that honored one of them differently
would make the same window mean two things.

### §5.7. Verbs deliberately absent

- **`purge` / `delete` / `redact`** — §1.2 invariant 3 and §3.2. Retention is
  the journal's, behind a signed snapshot. There is no back door, and adding one
  is not a feature request.
- **`configure` (levels, formats, a sink string, a production toggle)** — this
  is `log`'s and `prof`'s surface (`prof.md` §3.5's production toggle exists so
  diagnostics can be turned off; an audit sink that could be turned off at
  runtime is the control this module exists to remove). The one configuration is
  `bind`, at boot.
- **`format` / `render`** — a record is a CX value; `format:canonical` and
  `json:emit` already render it, and a private renderer here would be a second
  set of bytes to disagree with the hashed ones.
- **`check` (an authority decision)** — §3.1: this module has no PEP.
- **`subscribe`** — `journal:subscribe` on the sink's stream is the tail-follow
  primitive (`journal.md` §3.3) and §1.3's second deferral says why an alerting
  verb is not owed here.

### §5.8. The ring, capability and effects of every verb

| Verb | Ring | `[effects]` | Capability actually charged |
|---|---|---|---|
| `bind` | 2 | — | none of its own; the handle was already opened |
| `unbind` | 2 | — | none |
| `sink` | 2 | — | none (reads the process binding) |
| `require` | 2 | — | none |
| `emit` | 2 | `[read] [write] [net]` | the **journal's backend's**: `mem://` none, `file://` `read`+`write`, remote `net` |
| `query` | 2 | `[read] [write] [net]` | the journal's backend's; `mem://` none. `[write]` is owed by this table's own union rule below, because §3.1's `opts.record-read` makes a read emit one record before it answers |
| `summary` | 2 | `[read] [write] [net]` | as `query` |
| `verify` | 2 | `[read] [net]` | as `query` |
| `export` | 2 | `[read] [write] [net]` | as `query`, **plus** the export sink's own, charged at *its* effect point |
| `record` | 1 | — | **none** — pure |
| `validate` | 1 | — | **none** — pure |
| `fold-records` | 1 | — | **none** — pure |

The declared `[effects]` sets are the **union** over every backend a journal may
have, because the charged capability is URL-derived at the store effect point
(`journal.md` §5) and a declaration cannot be narrower than the widest backend it
must admit. A declaration wider than the call actually uses costs nothing: it
narrows the body's active set to the intersection with the caller's grant, and an
effect point outside it still raises `CXER0271` at the point
(`security.md` §2.1).

---
## §6. Semantics

### §6.1. Determinism, purity and the two rings

The Ring 1 half is **pure** in the `code.md` §6.5 sense: same inputs → same
value, no clock, no store, no capability. The platform-group half is impure exactly
where journal is, and nowhere else. Concretely, three things this module never
does:

- **never reads a clock.** `at=` is the emitter's (§2.4) and the commit `ts` is
  journal's. There is no `time-now` in this module, so no record's content
  depends on when it was *written*.
- **never draws randomness.** Every identifier it produces is derived — an
  export id from the `at-head-set`, a receipt from the committed entry. So a
  fixture is byte-stable without a seed.
- **never opens a socket or a file.** The store is journal's, and the export
  sink's capability is charged at the sink's own effect point.

### §6.2. Order — a total order that is explicitly not a linearization

`query`'s result is ordered by **`(at, stream, seq)` ascending**, with `at`
compared as an instant (offsets normalized) and `stream` compared by its
canonical string. That is a **total** order: paging never repeats or skips a row.

It is **not** a linearization, and this document says so rather than letting a
reader assume it. `journal.md` §2.1.1 states there is **no global cross-stream
`seq`** — streams are disjoint aggregates with a partial order that is total only
*within* a stream. Two records from different streams bearing the same `at` are
ordered here by stream name, which is a **presentation** decision, not a claim
about which happened first. Within one stream the order is the chain's and *is*
the happened-before. A reader needing a verifiable multi-stream coordinate uses
`at-head-set` — the signed snapshot head-set (`journal.md` §3.7) — which every
result carries for exactly this reason.

### §6.3. `query` is read-then-fold-pure

`query` ≡ read the selected streams' entries, project the `[audit]` payloads,
then `fold-records`. `summary` ≡ `query` then count. Three consequences, all
normative:

1. the **filtering semantics are identical** in Ring 1 and the platform group — a filter
   that selects a record offline selects it online, so a filter bug cannot hide
   behind a backend;
2. a caller may read once and fold many times purely, `journal.md` §3.4's
   `fold-value` property inherited;
3. §9's corpus grades the whole filtering surface with **no journal at all**.

The reducer is pure (`journal.md` §2.7); an impure one supplied through a
journal fold is `CXER4611` verbatim, never re-coded.

### §6.4. Windowing, and the pinned read

Every read is windowed: `limit` (default `200`, max §7's bound), `offset`, and a
`total` that is the count **matching the filter**, not the count returned. A
paging caller passes the first result's `at-head-set` back as `at-seq` so every
page is read against one pinned prefix; without it, records appended between
pages shift the offsets and a page is skipped — the classic audit-paging bug,
named here so an implementation does not rediscover it. A pinned read below a
pruned floor is `CXER4991` from journal, propagated verbatim with journal's own
remedy (resolve through the covering snapshot).

### §6.5. Emitting never changes the act

`emit`'s own failure is reported to its caller as an `[err]` and **MUST NOT**
become the failure of the act being recorded. §11's rows require each emitter to
state what it does with that `[err]`; the two admissible answers are: fail the
act (only where the emitting module's own specification says the act must not
proceed unrecorded — `sso`'s break-glass is the one such row today), or record
the emit failure on the unbound fallback channel (§2.7) and proceed. Silently
discarding it is neither, and is a defect.

The reason the choice exists at all is §2.6: the *deployment-level* question
("is there a sink?") was already answered fail-closed at boot, so the
*act-level* question is narrowed to a backend fault, where refusing every login
because a disk is full is a worse outcome than proceeding with a fallback line
and a loud diagnostic.

### §6.6. Cross-stream reading, and why records are never copied

A record lives on exactly one stream: `cx:audit` for modules that emit through
this module, or a module's own stream where that module already journals its
mutations (`mailbox` on `mail:<tenant>:<account>`, `authz` on its authority
stream). `query` **reads across** those streams (§5.3's `streams` filter) and
folds the result; it never copies a record from one stream to another.

Copying would create two records of one fact, on two chains, with two
positions — and the moment retention prunes one of them they disagree, with
nothing to say which is right. The cost of not copying is that the order across
streams is §6.2's presentation order rather than a linearization, and that cost
is stated rather than paid silently.

A stream is read only if the journal holds it; a named stream it does not hold
is `CXER6208`, never an empty result, because "no records" and "you asked for a
stream that isn't here" are different answers and only one of them is an
operator's mistake.

---
## §7. Bounds, and the attack surface the corpus carries

Every bound is checked **before** the append, at the value that carries it, and
a refusal leaves the chain head unmoved and nothing stored.

| Bound | Default | Refusal |
|---|---|---|
| `max-identifier-bytes` (`actor`, `authority`, `subject`) | 1 KiB each | `CXER6206` |
| `max-action-bytes` | 256 | `CXER6206` |
| `max-detail-bytes` (the canonical bytes of the `[detail]` subtree) | 64 KiB | `CXER6206` |
| `max-detail-depth` | 16 | `CXER6206` |
| `max-detail-children` (total nodes in the subtree) | 1 024 | `CXER6206` |
| `max-query-limit` | 1 000 (default `limit` 200) | `CXER6208` |
| `max-streams` (streams one read may span) | 64 | `CXER6208` |
| `max-export-records` | 1 000 000 | `CXER6207` |

### The eight attack classes the corpus grades

1. **Identifier injection** — `CR`, `LF`, `NUL` or a delimiter in `actor`,
   `authority` or `subject`; a record engineered so its rendering forges a
   second row in a text view. Refused where the value is **accepted**
   (`audit-020 … 024`).
2. **Detail bombs** — a 64-deep detail, 100 000 nodes, a 100 MiB scalar, a
   detail whose canonical bytes exceed the bound. Refused at the announcement of
   the value, before the append (`audit-025 … 029`).
3. **Erasure-vocabulary smuggling** — a `[detail]` carrying `subject=` or
   `nonce=` at any depth, which would make the record crypto-shreddable
   (`audit-030 … 034`).
4. **Decision and module forgery** — an unknown `decision=`, an unregistered
   `module=`, an `actor` in an invented shape. Each refused, none coerced to a
   nearest neighbor (`audit-035 … 039`).
5. **The unbound path as a smuggling channel** — an unbound `emit` whose record
   contains newlines must not be able to write two lines onto the fallback
   channel (`audit-100 … 104`).
6. **Query evasion** — an unknown filter key, a `from` after `to`, a `limit`
   over the bound, a `streams` naming a stream the journal does not hold. Each
   refused rather than ignored, because a silently narrowed filter answers a
   different question while looking like the answer (`audit-070 … 074`).
7. **Foreign rows on the sink's stream** — a hand-authored entry on `cx:audit`
   (§2.5) is surfaced as `[foreign]` and counted, never rendered as a record and
   never dropped (`audit-055 … 059`).
8. **Paging under concurrent append** — records appended between pages must not
   cause a page to be skipped; the pinned read is the property
   (`audit-075 … 079`).

---
## §8. Error codes

Band **`CXER6200–6299`** — the next free hundred-block above `mailbox`'s
`6100–6199` (#1413) and `sso`'s `6000–6099` (**RULED: 1394-b**); a band scan
across every `spec/` tree on every branch on 2026-09-12 returned nothing at or
above `6200`. Registered in `governance.md` §9.6 **with this spec** rather than
with the implementation, because every code below is cited by a conformance case
that exists now (§9) and `cxer-registry-gate` reads the corpus.

Blame is three-handed, the #1100 rule as `scim`, `saml`, `smtp`, `imap` and
`mailbox` draw it: **the caller misused a verb**, **the deployment is
misconfigured**, or **a value was refused on policy**.

| Code | Name | Raised when |
|---|---|---|
| `CXER6200` | `E_AUDIT_RECORD_INVALID` | the caller — the record is not a well-formed `[audit]`: a missing or empty core member, an unknown core attribute, an `actor` outside the three principal shapes, an `at` that is not RFC 3339 **or** carries no offset, a `CR`/`LF`/`NUL` in an identifier, zero or two `[detail]` children, a `[detail]` whose child is a scalar or a sequence |
| `CXER6201` | `E_AUDIT_MODULE_UNKNOWN` | the caller — `module=` is not in §11's registry, or the `[detail]`'s node name is not one that row declares. Fail-closed for `security.md` §6 C2's reason: a name nobody registered is a record nobody can query |
| `CXER6202` | `E_AUDIT_UNBOUND` | the deployment — `require` at boot with no binding installed, **or** a read verb (`query` / `summary` / `verify` / `export`) called with none: there is nothing to read, and answering an empty result would say "nothing happened" when the truth is "nothing was recording". The `require` form carries the module **and** the specification sentence that requires it (§5.1's `opts.reason`), because "audit is not configured" is a report an operator cannot act on |
| `CXER6203` | `E_AUDIT_DECISION_UNKNOWN` | the caller — `decision=` outside the closed five (§2.2). Its own code, and not `6200`, because it is the one member whose typo would silently change a count rather than obviously break a row |
| `CXER6204` | `E_AUDIT_SINK_INVALID` | the deployment — `bind` over a read-only journal, a `opts.tenant` disagreeing with the handle's tenant (§3.6), a `stream` not beginning `cx:`, or a re-`bind` to a different journal after a record has been emitted (§1.2 invariant 2) |
| `CXER6205` | `E_AUDIT_SUBJECT_DECLARED` | policy — a `[detail]` carrying journal's reserved erasure vocabulary (`subject=` / `nonce=`) at any depth. Write-time enforced, journal's own reason: entries are immutable, so a shreddable audit record must never be recorded (§3.5) |
| `CXER6206` | `E_AUDIT_BOUND_EXCEEDED` | policy — any §7 size, depth or count bound on the record or its detail. Checked before the append; the chain head does not move |
| `CXER6207` | `E_AUDIT_EXPORT_INVALID` | the caller — a `format` outside §3.4's closed set, a window over `max-export-records`, or an export whose covering snapshot is absent when `sign` is `true` |
| `CXER6208` | `E_AUDIT_QUERY_INVALID` | the caller — an unknown filter key, `from` after `to`, a `limit` over the bound, a `streams` naming a stream the journal does not hold, or more than `max-streams` |
| `6209–6299` | | **reserved** |

**Reused, never re-coded.** A capability denial is `CXER0271` from journal's
store effect point, verbatim (§10). A closed journal is `CXER4612`; a read-only
one at append time is `CXER4603`; a concurrent-append conflict is `CXER1114` and
is the **only** retryable one (`journal.md` §3.2); an impure fold is `CXER4611`;
a pinned read below a pruned floor is `CXER4991`; cancellation is `CXER0260`; a
store backend fault is `store`'s `CXER11xx`. Each rides as `[cause]` where this
module adds context and is otherwise propagated unchanged — a denial read as
"nothing was recorded" is the failure §1.2 invariant 7 exists to prevent.

---
## §9. Conformance

`conformance/platform/audit.cxd`, `ring=2`. **The corpus is written BEFORE the
implementation** — the `zip` hostile-container and `saml` XSW precedent
(**RULED: S-2**), restated in 1085-a's bar and in 1413's order. The cases exist
and fail at this commit; the module is marked `advisory` in
`conformance/gates.cxd` until the implementation lands, and that row is flipped
to `enforced` in the same commit as the code.

**Every case runs offline, under no capability at all.** The Ring 1 half is pure
by construction, and a platform-group case over a `mem://` journal is capability-free
(`store.md` §9, `journal.md` §5) — so the whole corpus, attack cases and
cross-stream folds included, needs no listener, no port, no grant and no clock
beyond the fixture runner's deterministic one. That is the property that makes
writing it first possible.

**No case pins a chain hash.** The hashed bytes are journal's and `journal-079`
pins them; a case here that pinned one would be grading journal's preimage
through this module and would move for a reason that has nothing to do with
audit. Cases project through a `[probe …]` over what this document fixes: the
core members, the decision, the counts, the order, the refusal code.

| Ids | Family |
|---|---|
| `audit-001 … 019` | the record — `record` constructs, `validate` finds, the core is closed, `at` needs an offset, the detail is moved verbatim, `fold-records` filters and orders (Ring 1, no journal) |
| `audit-020 … 039` | the attack corpus (§7's eight classes, written first): identifier injection, detail bombs, erasure-vocabulary smuggling, decision and module forgery |
| `audit-040 … 059` | `bind` / `emit` / the receipt / the reserved stream / the re-bind refusal / the `[foreign]` row |
| `audit-060 … 079` | `query` — by actor, subject, authority, module, decision, valid-time window, transaction window, cross-stream, order, windowing, the pinned read |
| `audit-080 … 089` | `summary`, the operator view's six filters, `record-read` |
| `audit-090 … 099` | `require` — the boot refusal unbound, satisfied when bound, the message naming the spec sentence |
| `audit-100 … 109` | the unbound fallback — the `audit:` channel line, the `[audit-receipt bound=false]` value, and the **byte-compatibility** of smtp's and imap's existing lines |
| `audit-110 … 119` | `verify` (the finding), retention behind a signed snapshot, `export` re-derivation and offline verification |
| `audit-120 … 123` | the reservation (**RULED: 1422-b**) — a hand-authored append to `cx:audit` refuses `CXER4623`, a WELL-FORMED one refuses too, `emit` still reaches the stream, and a `[foreign]` row is triaged by `validate` rather than dropped |

**What is verified elsewhere, and by whom.** The chain's own tamper-evidence is
`journal.cxd`'s (`journal-019 … 026`, `journal-079`) and is not re-graded here;
the effects-trace channel's ordering is `code.cxd`'s `eff-trace-001/002`; the
`cxer-registry-gate` grades §8's band rows; a live multi-process sink is #1417's
lane, not a corpus's.

---
## §10. Capabilities

Deny-by-default ([`security.md`](../core/security.md) §2); the effect point
raises `CXER0271` naming the missing capability and resource.

- **This module declares no capability of its own.** Every effect it has is
  `journal`'s — which is `store`'s (`journal.md` §5) — and the denial surfaces
  from *their* effect point, **verbatim**, never remapped into a `CXER62xx` and
  never swallowed into "no records". A capability denial read as an absence is a
  deployment that believes nothing happened.
- **`mem://` needs nothing**, which is why §9's whole corpus runs under the
  empty capability set. **`file://` needs `read` and `write`**; a remote journal
  needs `net`.
- **`export`'s sink carries its own capability**, charged at `store`'s or `io`'s
  effect point — a `file://` sink needs `write`, an `https://` sink needs `net`.
- **No `clock`** (§6.1 — `at` is the emitter's). **No `random`** (§6.1 — every
  identifier is derived). **No `net` of this module's own** — it opens no socket.
  **No `eval`** — no verb accepts quoted code, and a CXPath read over a result is
  the caller's own gate.
- **Capability is not authority.** A capability says the *process* may touch a
  file; `authz` says the *principal* may read the audit record (§3.1). A
  deployment that granted `--allow-read --allow-write` has said nothing about who
  may read what an agent did, and this document never lets one stand in for the
  other.

---
## §11. Integration map — every "audit" sentence, re-pointed

One row per component. Each says what it **emits** (with its `action`
vocabulary), its **detail element**, whether it must call `require` at boot,
what it does with an `emit` failure (§6.5), and **which case grades the seam**.
A row is normative: **a specification sentence that says "audit" with no row
here is a defect in that specification**, and a row with no case is a seam
nobody tests.

The `module=` and detail-element vocabularies below are the **closed registry**
`CXER6201` checks against.

| Component | Emits (`action`) | `[detail]` element(s) | `require` at boot | On `emit` failure | Seam graded by |
|---|---|---|---|---|---|
| [`security.md`](../core/security.md) §4 — capability grants and denials | `:grant`, `:deny`, `:narrow` (`module=cx`) | `[cap-grant]`, `[cap-denied]`, `[cap-narrowed]` | no | fallback + diagnostic | `audit-060 … 064` |
| [`smtp.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) §6.2 — the loud TLS opt-out | `:tls-policy` (`:announced`) | `[tls-downgrade]` | no | fallback (**and the fallback line is byte-identical to today's**) | `audit-100 … 104` |
| [`imap.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) §6.2, §3.7 — the opt-out and the autologout | `:tls-policy` (`:announced`), `:autologout` (`:refused`) | `[tls-downgrade]`, `[autologout]` | no | fallback (byte-identical) | `audit-100 … 106` |
| [`authz.md`](../stdlib/authz.md) §2.6, §3 — the PEP and every authority transition | `:check` (`:permit`/`:deny`), `:delegate`, `:revoke`, `:grant-guardian`, `:propose`, `:approve`, `:commit` | `[authz-decision]`, `[delegation-issued]`, `[delegation-revoked]`, `[guardian-armed]`, `[proposal]`, `[approval]` | **yes** — a guardian grant carries `[audit :required]` (`authz.md` §2, `xap.md` §22.4), and that clause is this row | fail the act for a `[audit :required]` grant; fallback otherwise | `audit-065 … 069`, `audit-090 … 094` |
| [`xap.md`](../xap/xap.md) §22.4 — approval acts | (through `authz`) | `[approval]`, `[proposal]` | **yes** (the guardian path) | as `authz` | `audit-065 … 069` |
| [`session.md`](session.md) §4.4 — attach / detach, and the replay refusals | `:attach`, `:detach`, `:replay-refused` | `[attach]`, `[detach]`, `[replay-refused]` | no | fallback | `audit-060 … 064` |
| `sso` (**RULED: 1394-b** items 5, 10, 11) — login, refusal, logout, revocation, rotation, metadata refresh, break-glass | `:login`, `:logout`, `:revoke`, `:rotate`, `:metadata-refresh`, `:break-glass` | `[login]`, `[logout]`, `[revocation]`, `[rotation]`, `[metadata-refresh]`, `[break-glass]` | **yes** — "a break-glass path that is not audited" is what 1394-b refused | **fail the act** for `:break-glass`; fallback otherwise | `audit-090 … 099` |
| [`scim.md`](../stdlib/scim.md) — provisioning and deprovisioning | `:provision`, `:deprovision`, `:update` | `[provisioned]`, `[deprovisioned]` | no | fallback | `audit-060 … 064` |
| `mailbox` (#1413) §2.14 — every mail mutation | its own verbs | its own | no | fallback | `audit-070 … 074` (read **across** the mail stream, never copied) |
| [`connector.md`](connector.md) §4.4 (**RULED: 728-CK-1, 1085-e**; row by owner letter 1434-b) — one record per outbound call, on the success, refusal and failure paths | `:outbound` (`module=connector`; `decision=` `:announced` / `:refused` / `:denied`) | `[outbound]` — the CORE, which is every kind's: gateway, verb, tenant, the classification, the attempt and page counts, and the budget ledger. The KIND's own detail rides in a kind-named CHILD — `[http method= status= bytes=]` with the `retry-after` clamp and the `CXER6306` note where they occurred, and later `[db]`, `[graphql]`, `[soap]`, one per kind — because the per-kind detail is the ADAPTER's and the core never parses it ([`connector.md`](connector.md) §3.9.3 row 4, §3.9.4, RULED: 1430-d). No body, no query string, no header, in either | **yes** — `audit:require` at `open` | as its carrier (the record is the call's witness; §6.5 fallback) | `connector-011`, `connector-086` |
| [`secrets.md`](https://github.com/cx-home/cx-platform-secrets/blob/main/spec/03-approved/platform/secrets.md) §3.3 (**RULED: SEC-1**, its 2026-09-26 note, Letter 32 (4)) — one record per resolution through the resolve seam, on success AND on every refusal | `:resolve` (`module=secrets`; `decision=` `:permit` on a resolution, `:deny` when the consumer's `authz check` answered `[deny]`, `:refused` for a malformed handle, an unbound provider or an absent value) | `[secret-resolved handle= consumer= at=]`, carrying `refused=<code>` on a refusal — the handle, the consumer module and the instant, **never the value** | **yes** — `audit:require` at the keystore's `open` | fail the resolution (a resolution that was not recorded did not happen) | `audit-125`, `secrets-007`, `secrets-020` |
| [`sync.md`](sync.md) §4.4 (**RULED: 1434-a**; row by owner letter 1434-b) — one record per capture RUN, never per delta | `:capture`, `:reseed` (`module=sync`; the closed five `decision=`) | `[capture-run]` — run id, mode, kind, tenant, pages, records, suppressed, stop reason, cursor before/after, epoch, seq, reseed, bytes, `[counts]`; no record content | **yes** — `audit:require` at `open` | as its carrier (§6.5 fallback) | `sync-040`, `sync-105`, `sync-131`, `sync-132` |
| [`store.md`](store.md) §6.6 — the SQL facade's bounded write side (cx-private#1846, **RULED: STREAM-1**) — one record per written record | `:insert`, `:update`, `:delete` (`module=sql`; `decision=:applied`, emitted after the write lands) | `[sql-write table= old=? new=?]` — the table and the record's addresses before and after; never the values | no | the write has landed: the failure is the statement's answer, reported, and the record falls back per §2.7 | `store-sql-013`, `store_pgwire_test.v` |
| [`journal.md`](journal.md) | **nothing** — it is the substrate; the chain **is** the record | — | no | — | `audit-040 … 059` |
| [`store.md`](store.md) | **nothing** — reached only through journal | — | no | — | — |
| [`erasure_compliance.md`](store/erasure_compliance.md) | `:erase-subject` (`:applied`) — a **pointer** to the `cx:erasure` record, never a copy of it | `[shred-pointer]` | no | fail the act (an unrecorded erasure is unprovable) | `audit-030 … 034` |
| [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) | `:offered-step` (`:permit`/`:deny`) — a human confirmation only; a run's ordinary steps are already journaled | `[confirmation]` | no | fallback | `audit-065 … 069` |
| **#1414** (delivery), **#1416** (the mail feature) | through `mailbox` and `authz` | theirs | no | as their carrier | `audit-070 … 074` |
| [`x/tools.md`](https://github.com/cx-home/cx-platform-agent/blob/main/spec/03-approved/x/tools.md) (**RULED: 1352**) | — | — | — | — | `audit-085` (`query`/`summary`/`verify` project; `emit` does not, §4.4) |
| **`audit` itself** — §3.1's recorded read | `:query` (`:applied`), emitted by `query` under `opts.record-read` BEFORE the answer | `[read]` | no — a sink that required itself at boot would not start | fail the read (a recorded read that was not recorded is not a recorded read) | `audit-086 … 087` |
| [`governance.md`](../process/governance.md) §9.6 | — | — | — | — | `cxer-registry-gate` (§8's band row) |

---
## §12. Decisions, collected

### §12.1. Decisions already ruled, and where each is normative here

| Id | The question | The decision | Normative at |
|---|---|---|---|
| **1422-a** | Where does the audit sink live and what is its record? | a platform-group module `audit` over the reserved journal stream `cx:audit`; a closed-core attributed record with a module-owned detail; `emit`/`query`/`bind`; boot refusal; the `audit:` prefix demoted to the unbound fallback | §1, §2, §5 |
| **1085-c** | With no sink, where does smtp's loud opt-out go? | the effects-trace witness channel under an `audit:` prefix, and the sink proper is #1422 | §2.7, §11 |
| **1085-c-2** | And imap's autologout? | the same channel | §2.7, §11 |
| **1394-b** items 10, 11 | Must break-glass and every operator decision be audited? | yes, with the operator view as records read by CXPath and metrics as records | §3.7, §11 |
| **1413-b** | What failure is a platform-grade spec written against? | *each module defers correctly, the sum is unowned* | §1, §4.2, §11 |
| **1395-a** | url-or-handle at a store seam | `bind` takes an open handle | §2.6 |
| **1352** | the agent-tool projection | reads project; `emit` does not | §4.5 |

### §12.2. The questions this document had to answer, the answer taken, and the trigger

| # | Question | Answer | Trigger that would revisit it |
|---|---|---|---|
| 1 | A new store, or the journal? | the journal, as a reserved stream — it already has durability, ordering, attribution, chain integrity, retention, snapshots, signing and erasure | none; a second one would be a second order over one estate |
| 2 | Five core members or seven? | seven — `action` and `authority` complete the brief's five (§2.1) | none |
| 3 | Is `decision` closed? | yes, five (§2.2) | a §11 emitter whose act is none of the five — which would be a sixth **kind** of thing, not a synonym |
| 4 | Does `emit` refuse when unbound? | no — the refusal is at boot (§2.6, §2.7) | none; the alternative's failure mode is a deleted `emit` call |
| 5 | Are module records copied into `cx:audit`? | no — `query` reads across streams (§6.6) | none; copying makes two records of one fact |
| 6 | Is the cross-stream order a linearization? | no, and the document says so (§6.2); `at-head-set` is the verifiable coordinate | journal gaining a cross-stream commit coordinate (its stream 10) |
| 7 | Are audit records erasable? | **no** (§3.5) — **RULED: 1422-b**: the residue stands as written; retention answers an erasure request that reaches actor identifiers, and the reserved erasure vocabulary does not reach an `[audit]`-rooted payload | a regulator requirement a retention window cannot satisfy |
| 8 | Is `cx:audit` reserved in `journal`? | **yes** — **RULED: 1422-b**: `journal.md` §2.11 reserves it and a direct `append` refuses `CXER4623` (allocated beside `CXER4622`, its `cx:erasure` twin); `emit` is the one writer. `[foreign]` detection is demoted to the refusal's fallback for entries the reservation cannot reach (§2.5) | a second reserved sink name a deployment needs journal to reserve by name |
| 9 | Does reading get recorded? | off by default, `opts.record-read` on request (§3.1) | a review requiring it by default in a deployment profile |
| 10 | Does this module have a PEP? | no (§3.1) — an authority that records its own decisions is a circle; the deployment calls `check` at its own call site | none |

---
## §13. Completeness checklist

Read against `readiness-rubric.md`'s conventions (🚧 specified, implementation
pending · 📋 specified, verification pending · ❌ deliberate non-feature with
rationale · ⚠ blocker).

**A row missing either a section or a case family is a defect in this document,
not a note.** Thirty-one rows; none is missing either, and after **RULED: 1422-b**
**none is ⚠** — the two this document raised are answered in §12.2 rows 7 and 8.

| # | Capability | Specified at | Graded by | Status |
|---|---|---|---|---|
| 1 | Boundaries stated as ownership, with the seam named | §1.1 | every row's own family | 🚧 |
| 2 | The seven invariants | §1.2 | `001 … 039` | 🚧 |
| 3 | Deferrals, each with an honest trigger | §1.3 | §9's "verified elsewhere" | 📋 |
| 4 | The closed record core | §2.1 | `001 … 010` | 🚧 |
| 5 | The closed `decision` five | §2.2 | `011 … 013`, `035 … 037` | 🚧 |
| 6 | The module-owned `[detail]`, moved and never parsed | §2.3 | `014 … 019` | 🚧 |
| 7 | Two time coordinates, never conflated | §2.4 | `060 … 064`, `075 … 079` | 🚧 |
| 8 | The sink is the reserved stream `cx:audit` | §2.5 | `040 … 049` | 🚧 |
| 9 | The reservation: a hand-authored append to `cx:audit` refuses; `[foreign]` rows are its fallback | §2.5, §12.2 row 8 | `055 … 059`, `120 … 123` | 🚧 — **RULED: 1422-b**; `journal.md` §2.11 + `CXER4623` |
| 10 | One binding per deployment, named at boot | §2.6 | `040 … 044`, `050 … 054` | 🚧 |
| 11 | The **boot** refusal, not the first-use one | §2.6, §5.1 | `090 … 099` | 🚧 |
| 12 | The unbound fallback, and its four disclaimers in one sentence | §2.7 | `100 … 104` | 🚧 |
| 13 | smtp's and imap's existing fallback lines are byte-identical | §2.7, §11 | `105 … 109` | 🚧 |
| 14 | What is **not** a record (log, metric, journal entry, trace) | §2.8 | `014 … 019`, `055 … 059` | ❌ — rationale in §2.8 |
| 15 | Who reads it, and the audit resource scheme | §3.1 | `080 … 084` | 🚧 |
| 16 | Reading recorded on request | §3.1 | `085 … 089` | 🚧 |
| 17 | Retention is the journal's, behind a signed snapshot | §3.2 | `115 … 116` | 🚧 |
| 18 | Tamper-evidence, and exactly what it proves | §3.3 | `110 … 114` | 🚧 |
| 19 | Export — re-derivable, self-verifying, honest about omission | §3.4 | `118 … 119` | 🚧 |
| 20 | The subject-free record | §3.5 | `030 … 034` | 🚧 |
| 21 | The erasure residue (an `actor` is an identifier) | §3.5, §12.2 row 7 | `030 … 034` | ❌ — **RULED: 1422-b**: a deliberate non-feature with its rationale; audit records are not erasable and retention answers the request |
| 22 | Multi-tenant, structurally partitioned | §3.6 | `045 … 049` | 🚧 |
| 23 | The operator view — six filters, records read by CXPath | §3.7 | `080 … 089` | 🚧 |
| 24 | Agents as `agent:<id>` with the grant on every row | §4.1 | `060 … 069` | 🚧 |
| 25 | "What did the agent do last Tuesday" is one fold | §4.2 | `060 … 069` | 🚧 |
| 26 | An approval act reads as one fold | §4.3 | `065 … 069` | 🚧 |
| 27 | An agent never writes its own record | §4.4, §4.5 | `085` | 🚧 |
| 28 | Twelve verbs, ring and effects stated per verb | §5, §5.8 | `001 … 019` (Ring 1), all of §9 (the platform group) | 🚧 |
| 29 | A total order that is not a linearization, and `at-head-set` | §6.2 | `070 … 074` | 🚧 |
| 30 | `query` ≡ read-then-fold-pure | §6.3 | `001 … 019` vs `060 … 069` | 🚧 |
| 31 | Bounds, the eight attack classes, the codes, the capabilities, the integration map | §7, §8, §10, §11 | `020 … 039`, `059`, `100 … 119`, `117` | 🚧 |

**Rubric rows this document changes.** `readiness-rubric.md` carries no audit row
today; the row this module adds lands **with the implementation**, because the
rubric's own rule is that a capability flips to ✅ in the commit that closes the
work. The `cx-stdlib` module count is likewise unchanged here: `audit` is
`status=new` and enters the frozen count in the commit that lands the code, the
`mailbox` precedent (#1413).
