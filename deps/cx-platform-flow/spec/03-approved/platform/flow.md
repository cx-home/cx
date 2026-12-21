# `cx-platform/flow` — general workflow on the saga substrate: flows as documents, no shared engine

```cx
[module-meta name=flow ring=2 tier=D status=current]
```

**Status:** Current — approved by the owner (G3) 2026-09-03 ahead of its
implementation, and IMPLEMENTING under #1265 wave by wave. **Wave 1 SHIPPED
2026-09-04**: the bundled `cx-platform/flow` module registers `validate`,
`simulate`, `fold-record` (the pure core — the nine-word grammar, the runner
law, the record fold), and `start` / `advance` / `status` over the journal
(the runner law made impure through one seam, `map` fan-out into child runs
included); `cx flow run` / `validate` / `simulate` / `status` is the local
profile's command line (§4.15); and the shipped saga surface is RETIRED
cutover-first (§1.1). Still ahead: the snapshot-anchored reader (wave item
W1-E — §9's flat-latency row and §11's 1 000-item map are its exit), the
performer axis in W3, `fleet` in W4, `migrate` in W5, the cross-company
profile in W6. §1.1 says what is shipped; a verb not yet registered is not a
stub. Authored 2026-09-03 under
**RULED: WF-0..WF-17 (a)** (`ledger/rulings_2026_09_03_workflow_789.md`,
issue #789; the XAP face is #1185, RULED AD-5 (a), whose four properties
X1–X4 this document carries) and **RULED: #1260 CA-1..CA-4 (a)**
(`ledger/rulings_2026_09_03_canonical_act_form_1260.md`, the canonical act
form). Implementation is the #1265 campaign (WF-9; the #1260 host cutover
lands first, CA-4); nothing here is a claim of shipped behavior except where
§1.1 says "shipped". The bar this document is written against is the owner's: a
world-class engine that matches and exceeds the field's engines in
capability, performance, scale, ease of design, change management and
implementation, with agents usable in design, operations and execution,
scaling from the quick and simple to the massive — §10 is that bar, row by
row, with the gate that proves each row.

The design lineage is stream 10 (`spec/_archived/cross_stream_coordination.md`,
L155–L162): cross-stream atomic commit is REJECTED on a derivation, the
mechanism is choreography, and this module is that choreography generalized
to code, principal, agent and peer steps — long-duration, cross-system,
cross-company — with the runner a pure function and no engine process.
Where this document restates an approved claim it cites it; its own
contribution is the closed vocabulary, the document and record shapes, the
runner law, the performer axis, the fleet and cross-company profiles, and
the gates.

---

## §0. Normative dependencies

| Dependency | What flow relies on |
|---|---|
| `journal.md` — streams, per-stream commit lock, `expect-pos` CAS, folds, snapshots, locator triples | a run lives in ONE stream; every transition is an appended entry; the record is a fold; racing advancers are serialized by the stream's lock; a step's effect is linked by locator triple, never by bare hash |
| `commands_effects.md` — command defs, `[effects]`, `[idempotent]`, `[compensates]`, `[requires-at]`, propose mode | a step invokes a COMMAND; pairing lives on the def; a `:principal` step is propose mode; pins and idempotency apply to a step as to a direct call |
| `authz.md` — the PEP decision, delegations, attenuation, `[bounds]`, `approve`/`commit`, the incapacity-predicate library | every step is admitted against the run's recorded authority basis (X2); agent steps run under attenuated delegations with budgets; escalation exhaustion is `escalation-exhausted` |
| `xap.md` §13 (X1–X4), §14.2 (choreography, per-stream cascade), §21.1 (the handoff brief), §22.6.1 (federation: delegated intents) | acts resolve through the composed grammar in a XAP; a cross-party step is a delegated intent; the hand-back brief shape |
| `xap_grammar_composition.md` — ρ, N-COMPOSE-2, `[!compose-conflict]`, `[deriver]` rows, W7 | resolution and the validation-time refusal shape at the XAP face; the wiring-layer precedent for bindings; the deriver/step line |
| `sched.md` §2.4 — durable timers, `restore` | `deadline=` and ladder rungs are durable timers whose callback is `advance`; nothing here keeps its own clock |
| `live.md` §7 — `materialize` | `fleet` is a checkpointed materialization; refused at composition in a build without the pack |
| `distributed_store.md` §4 — the ONE `[conflict]` shape | `:uncompensatable` emits it; `resolve` consumes it |
| `xsp.md` §5.0 — transcript-covered semantic-feature tokens; `xap_identity_model.md` §4/§5 | the `flow` token; step acknowledgments are signed Lane-2 claims under the counterparty DID |
| `schema_event_evolution.md` §5 — `[schema-lineage]` | `[flow-lineage]` is the same claim shape over flow documents |
| `code.md` §9.1.2 — the four-channel model | every verb below states its value, absence, failure and reported-problem answers; nothing returns `null` |
| `ux.md` §18.5 — `adopt-base` dry-run classification | `migrate` preflight is that pattern over runs |
| `agent_tool_projection.md` | `:agent` steps are projected tools; every verb in §3 projects as an ops tool |
| `diagram.md` | a flow renders to a diagram from its closed vocabulary |

## §1. Scope

`cx-platform/flow` runs **flows**: declared choreographies of **acts**
performed by code, principals, agents and peers, in order, in parallel, or
per item of a set, under deadlines and escalation ladders, with one
irreversible **pivot**, compensating in reverse before it and retrying
forward after it. A flow is a **document**; a run is a **journaled record**;
the runner is a **pure function** any process may evaluate. The module
provides `validate`, `start`, `advance`, `status`, `fleet`, `migrate`,
`simulate`, `claim`, `release`, `reassign`, `resolve` (§3).

**What this module is NOT, with owners:** a computation language (a
computation is a command — `commands_effects.md`); a rule/trigger engine (a
trigger is a binding where its event lives — §4.9; RULED AD-5 (a) refuses a
second vocabulary); a connector catalog (#728 component 2); a decision-table
evaluator (a pure function over a table document, its own landing — §4.14);
a work-queue store (the inbox is a readout — §4.13); a second approval
mechanism (propose/approve/commit — `authz.md` §3.10); a second timer
(`sched`); a second index (`live`).

### §1.1. Cutover from the shipped saga surface (RULED: WF-0)

`journal saga-run` / `saga-status`, the `[saga-def]` document and the `[saga]`
record are RETIRED — cutover-first, done at W1: a linear flow with one pivot
IS the saga, and every shipped semantic — ordered command steps, per-step
transitions, the record as durable step-dedup (`[deduped …]` on a completed
run), one-pivot validation, the pre-pivot compensability check, reverse
compensation via the def's `[compensates]` pairing, forward-only past the
pivot with visible `incomplete=` and tail-only resume, the
`[conflict kind=:uncompensatable policy=:manual-resolution]` value — is KEPT
under the new names. What is DELETED: the two journal verbs and their runner,
`[fn $closure]` in a step (a closure is not a document — §2.1), and the
whole-record-per-transition append (§4.11). Fixtures `journal-139/140/141`
re-pinned on the fold's answer as `flow-030` … `flow-033` (and
`journal-142`'s replay-isolation negative, whose subject is the journal's own
rule, re-vehicled onto the ordinary appends a choreography's steps make).
The edit map is §12.

### §1.2. Why on CX — the platform advantages, and the opportunities they open

Every engine in the field was built beside its platform; this one is built
out of its platform. Each row names the property, the mechanism that
produces it (cited), the advantage it yields for workflow, and the
opportunity it opens that the field's engines cannot reach.

| Platform property | Mechanism | Advantage for workflow | Opportunity it opens |
|---|---|---|---|
| **Definitions are values** — one syntax for documents, programs and the AST; content-addressed identity | `canonical.md`, `code-identity.md`, the store | a flow is diffable, reviewable, hashable and deployed by `store put`; a run cites exactly the choreography it ran; design review is propose/approve on the document itself | **flow packages and archetypes**: flows travel through the same distribution and instantiation machinery as features (`xap_feature_distribution_market.md`, `instance of=`) — a vendor ships a process, a tenant narrows it, a marketplace carries it; no engine vendor has a process supply chain |
| **The journal is the state** — hash-chained per-stream logs, folds, snapshots, replay, bitemporal reads | `journal.md`, `bitemporal.md` | the run record IS the audit trail; replay is byte-identical; "what was this run's state on date D, as known on date E" is a read | **regulatory evidence and dispute settlement as reads**, not exports; process history that survives an audit without a second system of record |
| **Provable authority** — delegations, attenuation, the single PEP, propose/approve, the dial, guardian grants | `authz.md`, `xap.md` §21–22 | every step names the authority it ran under; separation of duties, approval floors and budgets are grants, not features; `why-allowed` explains any decision | **agents operating the whole process lifecycle safely** — authoring, executing, escalating, resolving, migrating — under budgets and approval floors that hold by construction; the field bolts agents onto engines that cannot say who a step was |
| **Three faces from one definition** — wire, agent tools, hypermedia UX | `xsp.md`, `agent_tool_projection.md`, `ux.md` (#787) | approvals, inboxes, forms, the ops console and every ops tool exist the moment a flow does — zero view code, zero API code | the field's largest hidden cost — the admin UI and integration layer around the engine — is deleted; **a business user or an agent authors a process and it is immediately operable on every face** |
| **Federation without shared state** — DIDs, signed XSP transcripts, delegated intents, no cross-journal reads | `xap_identity_model.md`, `xap.md` §22.6.1 | flows cross company lines with each party holding its own signed half; no coordinator anyone must own | **a new category**: multi-party supply-chain, settlement, procurement and compliance flows that two companies will actually agree to run, because neither hosts the other's process |
| **No engine** — the runner is a pure function; any process advances a run; the store's per-stream lock is the only serialization point | §4.2, §4.5, stream 10's derivation | nothing to deploy, patch, fail over or pay for while idle; scale = add advancers; racing is safe | **edge and offline processes**: a run advances from a laptop against a replica (`distributed_store.md`) and reconciles; the field's engines need a network to the engine |
| **Store-shaped scale** — per-aggregate streams commit in parallel; child runs shard by construction | `xap.md` §14.2, §4.11, §4.12 | a 100k-item batch costs 100k independent streams' work; a quick three-step approval costs three entries | one module from the trivial to the massive, with the same document, the same record, the same faces |
| **Derived reads** — live modes, materialize, folds | `live.md` | fleet visibility, stall detection and per-step cycle time are folds over the journal, always rebuildable | **process intelligence without an ETL**: bottleneck detection, cycle-time distributions, conformance checking and mining are queries over the record, in the same language as the flow |
| **Schema and lineage machinery** — content-addressed types, lineage claims, compat predicates | `schema_event_evolution.md` | version pinning and preflighted migration of in-flight runs reuse the same claims features use | **continuous process improvement without freezes**: the fleet-wide dry run says which runs a change breaks before it ships |
| **Fixture culture and a pure runner** — the conformance corpus; `simulate` | `conformance/`, §3 | a flow is testable like code; every path is a fixture; agents iterate on process design against fixtures | **CI for business processes**: a process change is red or green before deployment, and an agent can propose one with its evidence attached |
| **Composition gates** — the composed grammar, X1–X4, validation-time refusals | `xap_grammar_composition.md` | a flow can never name an act that is not there, or one its author could not emit; refusals are values, at authoring time | **safe self-serve process authoring** by business users and agents — the platform, not review, keeps a definition from becoming a privilege path |
| **Erasure and retention** — crypto-shred, holds, subject sealing | `erasure_compliance.md` | process history about a subject is erasable and holdable like every other record | privacy compliance on workflow history without a bespoke purge |
| **Diagrams from data; the studio protocol** | `diagram.md`, `ux.md` §18 | ONE canonical picture derived from the definition, never drifting; the same picture carries run and fleet overlays; selection-as-context makes it the editor | documentation, training and review artifacts always current; **design and operations on one picture**, by hand or by agent; a BPMN import path for adopters with existing models (registered option) |

**Value, by audience.** For a SaaS built on CX (the premise the identity
work already adopted): a workflow layer that costs no engine, no admin UI
and no integration tier, and that a customer's agents can drive under the
customer's own authority. For an enterprise adopter: process definitions
that are reviewable artifacts with a signed history, migrated with a
preflight, auditable by reads. For operators: no engine to run; a fleet
readout that is never stale by construction. For business users and their
agents: authoring in the same closed vocabulary the platform enforces,
simulated before it runs, live on every face when it does. For the
platform: the ~95 % line in `xap.md` §13 becomes covered, and the market
category the field cannot follow — provable, cross-company, agent-operated
workflow with no shared engine — is claimed with mechanisms already
shipped, not promised.

## §2. The value model

### §2.1. The flow document (RULED: WF-1)

```cx
[flow name="checkout" stall-after=2d
  [args [sku::string] [qty::int] [acct::string] [order::string] [amount::decimal]]
  [step name="reserve-inventory"
        [do 'inventory/reserve' [sku $args/sku] [qty $args/qty]]]
  [step name="authorize-payment"
        [do 'payments/authorize' [acct $args/acct] [amount $args/amount]]]
  [step name="approve-large" by=:principal to=role:finance
        when="$args[> $_/amount 10000]" deadline=1d
        [do 'orders/approve' [order $args/order] [amount $args/amount] [decision]]
        [escalate [to role:finance-lead within=1d] [to principal:cfo within=2d]]]
  [step name="place-order" pivot=true
        [do 'orders/place' [order $args/order]]]
  [step name="arrange-shipping" by=:agent deadline=4h
        [bounds [count 3] [spend 500 currency=USD]]
        [do 'logistics/arrange' [order $args/order]]]
  [step name="notify" [do 'notify/send' [order $args/order]]]]
```

A second document exercises the round-2 vocabulary (RULED: WF-18 … WF-26) —
a deploy with a manual gate, a bounded canary poll that rolls back on
exhaustion, an order DAG, a reused approval sub-flow and a business-hours
SLA:

```cx
[flow name="deploy" stall-after=1d calendar="sha2-256:ca…"
  [args [build::string] [env::string]]
  [step name="stage" [do 'deploy/stage' [build $args/build] [env $args/env]]]
  [step name="smoke" needs="stage" attempts=3 every=2m
        [do 'deploy/smoke' [env $args/env]]]
  [step name="scan" needs="stage" [do 'security/scan' [build $args/build]]]
  [step name="sign-off" needs="smoke scan" flow="sha2-256:9e…"
        [args [build $args/build] [env $args/env]]]
  [step name="promote" needs="sign-off"
        by=:principal to=role:release quorum=2 deadline=4h
        [do 'deploy/promote' [build $args/build] [env $args/env]]
        [escalate [notify to=role:eng-lead within=1h]
                  [to role:release-lead within=2h]]]
  [until name="canary" needs="promote" when="$steps/health/result/@ok"
         attempts=10 every=1m
    [step name="health" [do 'deploy/health' [env $args/env]]]]]
```

`smoke` and `scan` run in parallel because neither needs the other;
`sign-off` waits for both and is one reusable approval sub-process shared
with eleven other flows; the deploy has NO pivot, so it is fully
compensable (§4.7) — ten failed canary polls exhaust the `until`, which
fails, which compensates `promote` in reverse: the rollback is the
compensator the promote command already declares, not a step the author
writes twice. The `4h` approval deadline and the two rungs are measured in
business hours by the document's `calendar=`.

A flow is an ordinary CX document with a Tier-1 content address. Its
children are **steps**, **branches**, **maps** and **untils** (§2.3); its `[args …]`
declares the run's input record by name and type (the `.cxs` declaration
forms; `validate` checks a `start` against it). **A step carries its act as
a `[do …]` child in the canonical act form (RULED: #1260 CA-1, CA-2)** —
`[do 'ns/verb' [field value]…]`: the head is the act's QUALIFIED NAME as a
string, never a closure, and one child element per field, named as the
grammar's `[intent [do …]]` parameter list names it; the head resolves at
validation through the executing environment's ONE resolver (§4.1). The
step's `[do …]` is the exact shape the journal records for the act, with
`$args/…` and recorded-result paths as its holes; an EMPTY field
(`[decision]` above) is the one the performer supplies (§4.6). One spelling,
never a third. Pairing is NOT declared here:
`[compensates]` lives on the command def (`commands_effects.md`); the flow
places the pivot and orders the steps.

### §2.2. The run record and the transition entry (RULED: WF-1, WF-11)

A **transition** is the unit the runner appends — one entry per event, in
the run's home stream:

```cx
[flow-transition run="flow:sha2-256:3c…" step="authorize-payment" status=:done
  actor="did:key:z6Mk…" authority="cap:sha2-256:…"
  [effect stream="pay:acme" seq=88 hash="sha2-256:…"]]        # the step's committed effect, by locator triple
```

The **run record** is the per-stream FOLD over a run's transitions (with the
journal's snapshot anchors), never an appended whole:

```cx
[flow-run id="flow:sha2-256:3c…" flow="sha2-256:9e…" version=1 status=:running
  started="2026-09-03T14:02:11Z" actor="did:key:z6Mk…" authority="cap:sha2-256:…"
  stream="order:o-5521" last-transition="2026-09-03T14:02:19Z"
  [args [sku "88"] [qty 1] [acct "pay:acme"] [order "o-5521"] [amount 12000]]   # the input record, child form (RULED: #1260 CA-3)
  [step name="reserve-inventory" status=:done [effect stream="sku:88" seq=41 hash="sha2-256:…"]]
  [step name="authorize-payment" status=:done [effect stream="pay:acme" seq=88 hash="sha2-256:…"]]
  [step name="approve-large" status=:pending offered-to=role:finance deadline="2026-09-04T14:02:19Z"
        proposal="sha2-256:71…" claimed-by="did:key:z6Mk…"]
  [step name="place-order" status=:waiting pivot=true]
  [step name="arrange-shipping" status=:waiting]
  [step name="notify" status=:waiting]]
```

- `id` is a **content address** over (flow address, initiator DID, a
  ≥128-bit CSPRNG nonce) — unique by construction, forgeable by no one,
  and the correlation key on every wire (§4.12). It is never an authority
  input. The id IS `flow:<address>`, one token, and the default home
  stream is the id VERBATIM — never `flow:flow:…` (RULED: 1265-PB-3).
- `flow` PINS the document's Tier-1 address at start (§4.10); `version` is
  the lineage ordinal the pinned document carries, informational.
- **Step status** ∈ `:waiting` (not yet activated) · `:skipped` (guard
  false, or an operator's `skip` — a recorded transition carrying `reason=`,
  never an omission) · `:running` (a
  `:runner` step whose act is in flight) · `:pending` (an offered step —
  §4.6) · `:done` · `:declined` (an offered step the performer refused) ·
  `:failed` · `:retrying` (an act that failed with `attempts=` remaining,
  waiting to be re-offered — §4.8; RULED: WF-26) · `:compensating` ·
  `:compensated` · `:uncompensatable` ·
  `:cancelled` (a step the run's cancellation reached before it ran —
  §4.21).
- **Run status** ∈ `:running` · `:paused` (an operator's `pause`, timers
  suspended — §4.21) · `:stalled` (§4.12a) · `:done` ·
  `:compensated` · `:incomplete` (forward-only past the pivot, with
  `incomplete=N` visible — and `resumed=N` beside it once a tail has been
  re-attempted, RULED: 1265-PB-7) · `:failed` (a pre-pivot failure whose
  compensation completed is `:compensated`; `:failed` is reserved for a run
  that could not start compensating) · `:conflict` (an `:uncompensatable`
  step — the `[conflict]` value is a child of the record) · `:cancelling` /
  `:cancelled` (§4.21).
- **Per-construct counters the record carries** (RULED: WF-18, WF-21,
  WF-26): `iteration=N` on the step entries of an `until` body (the
  ordinal of the repetition that produced them), `attempt=K` on a step
  being re-attempted with `wait=` beside it on a `:retrying` entry — the
  duration actually armed, and `retry-after=` too where the verb's err
  raised it (RULED: 1314-c4); both are RECORD fields, never document words, `quorum-met=K` on an offered step with `quorum=`,
  with one `[concurrence actor= authority= at=]` child per act already
  counted.
- **Who acted on an offered step** (cx-platform-flow#43): every transition
  an ADMITTED correlated act appends for a `:principal`, `:agent` or `:peer`
  step carries `acted-by=` and `acted-authority=`, the act's own
  `actor=`/`authority=`, and the row keeps them. So a completed or declined
  offered step names its performer and the basis it acted under, whichever
  courier appended the transition (the journal entry is attributed to the
  courier's basis, §4.5). A `:runner` step and a refused act carry neither.
- **The RESOLVED intent on a step the runner activated** (RULED: WF-42):
  the `[do …]` — or, on a transform step, the `[compute …]` — with every
  `$args/…` and `$steps/…` path replaced by the value it took at
  activation, appended by the `:running` transition and folded onto the
  step's entry. A step the run never activated carries none, which is how a
  reader tells "not yet bound" from "bound to an empty field".
- **`fired-at=` on a step a timer moved** (RULED: 1358-f2): the instant the
  timer fired, taken from the `[timer-fired … at=]` **event** and never from
  a clock read of the runner's own — so the runner law stays pure and a
  replay reads the same value. It is recorded by the two transitions a fired
  timer produces: a `deadline` firing (`:failed reason=:deadline`) and a
  `wait` firing (the `:retrying` re-offer). Together with the step's
  `deadline=` this is the durable **(deadline, fired-at)** pair; the event's
  instant comes from the clock that ARMED the timer (`sched.md` §2.1;
  RULED: 1358-e), which is what makes the pair consistent under `:manual`.
  The value is carried forward on the row until another firing replaces it,
  so a row always reports the most recent timer that moved it.
- A `:done` step carries its effect's **locator triple** (`stream`, `seq`,
  `hash`) — the L156 rule; a compensation entry in the effect's stream is an
  `:assertion` carrying `[compensates stream= seq= hash=]`, exactly as
  stream 10 ruled.
- The record answers `[deduped <record>]` from `start` when the run is
  terminal: **the record IS the durable step-dedup** (redelivery ⇒ one
  effect; no second dedup machinery).

### §2.3. The closed vocabulary — nineteen words (RULED: WF-2, WF-10, WF-18 … WF-26, WF-42, XCO-2)

| Word | Position | Meaning | Attributes / children |
|---|---|---|---|
| `flow` | document head | the choreography | `name=`, `stall-after=` (duration; default for the stall predicate), `calendar=`, `[args …]` |
| `step` | child of `flow` / `branch` / `map` / `until` | one act by one performer | `name=` (unique in the document), `[do 'ns/verb' [field value]…]` (the act, canonical form — RULED: #1260 CA-1/CA-2), `pivot=true`, `by=`, `to=`, `quorum=`, `when=`, `needs=`, `deadline=`, `calendar=`, `attempts=`, `every=`, `flow=` (a sub-flow reference, exclusive with `[do …]`), `[compute …]` (a TRANSFORM step, exclusive with `[do …]` — §4.4a), `[escalate …]`, `[bounds …]` (`:agent` only) |
| `branch` | child of `flow` / `map` / `until` | STATIC parallel fan-out; JOIN-ALL | `name=`, `when=`, `needs=`, `deadline=`, `calendar=`, two or more `[seq …]` children each holding steps |
| `map` | child of `flow` / `branch` / `until` | DYNAMIC fan-out over a set into CHILD RUNS; JOIN-ALL | `name=`, `over=` (a CXPath into the run record yielding a sequence), `max-parallel=` (int ≥ 1), `tolerate=` (int or percent), `when=`, `needs=`, `deadline=`, `calendar=`, body steps |
| `until` | child of `flow` / `branch` / `map` | BOUNDED repetition of a body — do, then test (§4.18; RULED: WF-18) | `name=`, `when=` (the exit guard — repeat while FALSE), `attempts=` (MANDATORY: the maximum number of iterations), `every=` (the wait between iterations), `needs=`, `deadline=`, `calendar=`, body steps / branches / maps |
| `pivot=` | on one `step` | the single irreversible point of the run tree | boolean |
| `when=` | on `step` / `branch` / `map` / `until` | a GUARD — a CXPath over the run record only, read by EBV | CXPath text |
| `needs=` | on `step` / `branch` / `map` / `until` | ORDER — the preceding SIBLINGS this construct waits for; relaxes document order into a DAG (§4.19; RULED: WF-20) | a space-separated list of sibling names, each preceding this construct in document order |
| `deadline=` | on `step` / `branch` / `map` / `until` / `flow` | a duration from activation, armed as a durable timer; measured in calendar-open time when a `calendar=` is in scope | duration literal (`1d`, `4h`, `30m`) |
| `attempts=` | on `step` (bounded re-attempt of a FAILED act, `[idempotent]`-gated — §4.8; RULED: WF-26) / on `until` (the mandatory iteration bound) | a literal count, never a policy | int ≥ 1 |
| `every=` | on `step` (the wait between re-attempts) / `until` (the wait between iterations) | the cadence | duration literal |
| `quorum=` | on a `by=:principal` `step` | N DISTINCT admitted acts by DISTINCT actors complete the step (§4.6; RULED: WF-21) | int ≥ 1; `>1` requires `to=role:…` |
| `flow=` | on a `step` | a SUB-FLOW reference — the pinned Tier-1 address of another flow document, started as a child run (§4.20; RULED: WF-22) | Tier-1 address; the step carries `[args …]`, not `[do …]` |
| `calendar=` | on `flow` / `step` / `branch` / `map` / `until` / a rung | the pinned address of a `[business-calendar]` (`time.md`) every duration in scope is measured against (§4.22; RULED: WF-24) | Tier-1 address |
| `escalate` | child of a `step` | an ordered ladder of rungs | one or more of `[to principal:…\|role:… within=DUR]` (transfers the offer) and `[notify to=… within=DUR]` (tells someone, leaves the offer where it is — §4.6; RULED: WF-23) |
| `compute` | child of a `step` | the TRANSFORM step — a PURE def over the run record, in place of an act (§4.4a; RULED: WF-42) | the head is the def's qualified name as a string; one child element per parameter, bound by §4.4's record binding rule; exclusive with `[do …]` |
| `by=` | on `step` | the performer axis | `:runner` (default) · `:principal` · `:agent` · `:peer`; `to=` names the performer |
| `ack` | child of a `by=:peer` `step` delegated `to=peer:did:…` | what acknowledgment completes the cross-company step (§4.12b; RULED: XCO-2) | `tier=` — `:t1` (the default: one signature by the counterparty) or `:t2` (a co-signature set); for `:t2`, `by=` (the co-signers: a space-separated list of distinct DIDs) and `m=` (int, 1 … the count `by=` names) |

**The growth rule (normative).** A word enters this table only by an
owner ruling that shows (i) no command can express it AND (ii) it is
choreography — who acts, in what order, over which set, by when, under
whose authority — and not computation. `map` was admitted under that rule
in WF-10; the eight tokens of vocabulary round 2 (`until`, `needs=`,
`attempts=`, `every=`, `quorum=`, `flow=`, `calendar=`, `[notify]`) were
admitted under it in WF-18 … WF-26, each naming the processes it unlocks
in `design/789/use_case_inventory_2026_09_05.md`. `[compute …]` was
admitted under it in WF-42, on the measured gap that a step's intent bound
from `$args` alone, so every mapping between two features' verbs was
hand-written adapter code inside one of them; the round cap below is a
brake on a ROUND, and an owner ruling admitting one token is the same
authority that opened each round.

**The round cap (normative).** A vocabulary round opens only on a written
inventory of target processes showing rows the current vocabulary blocks,
with every proposed token naming the rows it unlocks; no token enters
between rounds. The `CXER4950–4969` band has ONE code left (§8), so a
further construct that needs a refusal code also needs a governance §9.6
band extension.

**The refusals register (normative; each row has a negative fixture).**
The following are NOT flow vocabulary and `validate` refuses a document
that attempts them with `CXER4952`:

| Refused | Reason | Where it lives instead |
|---|---|---|
| computation, arithmetic, string templates, variables, assignment | the flow says who/when, never what; computation in choreography is the BPMN failure mode | a `:runner` step invoking a pure or effectful command whose result the record then carries — the TRANSFORM step `[compute …]` is that step's pure form, a NAME and its arguments, never arithmetic in the document (§4.4a; RULED: WF-42) |
| expressions beyond a CXPath guard; a guard reading outside the record | the guard's DOMAIN is what stops creep — external state enters the record only through a step | a step whose recorded result the next `when=` reads |
| UNBOUNDED loops (`while`), recursion, a repeat with no declared maximum | not choreography over a known set; unreviewable | `map` over a recorded set; `until` with its MANDATORY `attempts=` bound (§4.18; RULED: WF-18); a schedule binding (§4.9) for periodic work |
| races / first-of / cancellation of a SIBLING step | cancelling one branch of a live fan-out is a race, and a command's concern (`code.md` §10.5.4) | a command that starts child runs and a `:peer` step waiting on the winner's act. Cancelling the RUN is not this: it is the `cancel` verb, an actor's act on the run (§4.21; RULED: WF-19) |
| sub-flow as NESTING — `[flow]` inside `[flow]` | a nested document has no address, so it cannot be pinned, versioned, migrated or reused; correlation is by run id and locator | a `flow=` reference to a pinned Tier-1 address, started as a child run and correlated by run id (§4.20; RULED: WF-22); `map` is the sanctioned fan-out over a set |
| retry POLICY — `retries=`, `backoff=` curves, jitter, retry budgets | a policy with a curve is command or DLQ policy | `[idempotent]` on the def; the fabric DLQ precedent. A literal `attempts=` with a literal `every=`, admitted only on a command that declares `[idempotent]`, is choreography and is in the table (§4.8; RULED: WF-26) |
| triggers, event subscriptions, schedules inside the document | an event-condition-action document is a rule engine | bindings where the event lives (§4.9) |
| compensator declarations per step | authority to reverse an act belongs with its definition | `[compensates]` on the def |
| decision tables, rule sets | a table is a document evaluated by a pure function | a transform step calling that function (§4.4a, §4.14) |
| approver LISTS and delegation on a step | a second authority vocabulary | `authz` grants; `to=role:…`; a standing out-of-office is a `reassign` delegation (§4.13). **`quorum=` is not this** (RULED: WF-21): it counts admitted acts, grants nothing and attenuates nothing — each of the N acts is admitted against its own actor's authority (§4.6). authz's T2 M-of-N (M named principals co-signing ONE approval) is orthogonal and still applies to each act |
| closure steps (`[fn $x]`); `do=` or `[args {…}]` on a step | a closure is not a document; an act split across an attribute and a sibling container is a third spelling of the act (RULED: #1260 CA-2) | the step's `[do 'ns/verb' [field value]…]` child |
| make-style FILE dependency words (`depends-on=`, `inputs=`, `outputs=`, targets) | a build DAG's data-flow half is data-flow; "skip if unchanged" is computation identity, not choreography (RULED: WF-16) | ordering + guards + `map`; `[idempotent]` keyed over input content addresses; #734's hermetic step executor for sound caching. **`needs=` is not this** (RULED: WF-20, WF-16 partial revisit): it names sibling STEPS, carries no file, no content address and no staleness rule, and only relaxes document order (§4.19) |

The AD-5(b) reopen trigger is restated here so it is not re-litigated from
memory: only evidence that THIS vocabulary cannot express in-XAP automation
without bloating may reopen a second one — never convenience.

## §3. Public function surface

```
[?def validate scope=public pure   [returns element] ($flow::element $env::element) ...]
[?def start    scope=public impure [effects [read] [write]] [returns element] ($journal::element $flow::element $args::element $opts::map {}) ...]
[?def advance  scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $event::element {} $opts::map {}) ...]
[?def status   scope=public impure [returns element] ($journal::element $id::string $opts::map {}) ...]
[?def fleet    scope=public impure [returns element] ($journal::element $opts::map {}) ...]
[?def migrate  scope=public impure [effects [read] [write] [eval] [clock]] [returns element] ($journal::element $id::string $to::element $lineage::element $opts::map {}) ...]
[?def simulate scope=public pure   [returns element] ($flow::element $args::element $results::element $opts::map {}) ...]
[?def fill     scope=public pure   [returns any] ($skeleton::element $answers::element $opts::map {}) ...]
[?def fold-record scope=public pure [returns any] ($transitions::[sequence element]) ...]
[?def claim    scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $step::string $opts::map {}) ...]
[?def release  scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $step::string $opts::map {}) ...]
[?def reassign scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $step::string $to::string $opts::map {}) ...]
[?def resolve  scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $resolution::element $opts::map {}) ...]
[?def cancel    scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $reason::element {} $opts::map {}) ...]
[?def pause     scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $reason::element {} $opts::map {}) ...]
[?def resume    scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $opts::map {}) ...]
[?def skip      scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $step::string $reason::element {} $opts::map {}) ...]
[?def retry-now scope=public impure [effects [read] [write]] [returns element] ($journal::element $id::string $opts::map {}) ...]
[?def rearm     scope=public impure [effects [read] [write]] [returns element] ($journal::element $opts::map {}) ...]
[?def hermetic-identity scope=public impure [returns any] ($step::element $opts::map) ...]
[?def hermetic-run      scope=public impure [returns any] ($step::element $opts::map) ...]
[?def attestation-sign   scope=public pure [returns any] ($att::element $signer::map) ...]
[?def attestation-verify scope=public pure [returns element] ($att::element $opts::map {}) ...]
[?def promote          scope=public impure [effects [read] [write]] [returns any] ($journal::element $artifact::element $opts::map) ...]
[?def rollback         scope=public impure [effects [read] [write]] [returns any] ($journal::element $name::string $env::string $addr::string $opts::map) ...]
[?def promotion-status scope=public impure [effects [read]] [returns element] ($journal::element $name::string) ...]
[?def pipeline-check scope=public pure [returns element] ($pipeline::element $flow::element $env::element) ...]
[?def job-check      scope=public pure [returns element] ($job::element $flow::element $env::element) ...]
[?def job-readout    scope=public impure [returns element] ($journal::element $id::string $job::element $pipelines::any $opts::map {}) ...]
[?def iac-state scope=public impure [effects [read]] [returns element] ($journal::element $stack::string) ...]
[?def iac-plan  scope=public pure [returns element] ($contracts::element $desired::element $observed::element $opts::map {}) ...]
[?def iac-apply scope=public impure [effects [read] [write] [random]] [returns element] ($plan::element $contracts::element $provider::map $journal::element $attribution::map $opts::map {}) ...]
[?def iac-read  scope=public impure [effects [read]] [returns element] ($contracts::element $provider::map $observed::element) ...]
[?def iac-drift scope=public pure [returns element] ($contracts::element $observed::element $live::element) ...]
[?def integration-schema scope=public pure [returns string] () ...]
[?def integration-check scope=public pure [returns element] ($record::element $catalog::element $opts::map {}) ...]
[?def integration-drift scope=public impure [returns element] ($journal::element $records::any $catalog::element $opts::map {}) ...]
[?def integration-runs scope=public impure [returns element] ($journal::element $record::element $catalog::element $opts::map {}) ...]
[?def integration-map scope=public pure [returns element] ($records::any $catalog::element) ...]
[?def integration-map-mermaid scope=public pure [returns string] ($graph::element) ...]
[?def field-map-schema scope=public pure [returns string] () ...]
[?def field-map-compile scope=public pure [returns element] ($map::element $opts::map {}) ...]
[?def field-map-apply scope=public pure [returns element] ($map::element $records::any $opts::map {}) ...]
[?def integration-page scope=public pure [returns element] ($record::element $catalog::element $runs::any) ...]
[?def integration-page-markdown scope=public pure [returns string] ($page::element) ...]
[?def integration-field scope=public pure [returns element] ($map::element $domain::string $target::string) ...]
[?def integration-field-markdown scope=public pure [returns string] ($page::element) ...]
[?def integration-catalog scope=public impure [returns element] ($opts::map {}) ...]
[?def cli-integration-check scope=public impure [returns element] ($argv) ...]
[?def cli-integration-runs scope=public impure [returns element] ($argv) ...]
[?def cli-integration-drift scope=public impure [returns element] ($argv) ...]
[?def cli-integration-map scope=public impure [returns any] ($argv) ...]
[?def cli-integration-page scope=public impure [returns any] ($argv) ...]
[?def cli-integration-field scope=public impure [returns any] ($argv) ...]
[?def cli-field-map-compile scope=public impure [returns element] ($argv) ...]
```

**Which of these ANSWER today.** §3 declares the whole surface; the table
says what is built. A row marked *named landing* claims nothing built — the
marking §4.24 already uses for a binding kind (RULED: WF-36), applied to the
verb list for the same reason: a reader must be able to tell a verb that
answers from one that names a wave, and `flow-vocabulary-gate` holds the
table against the module so the next verb spec'd ahead of its code is red
the day it drifts (RULED: 1327-a).

| Verb | Status | Where it lands |
|---|---|---|
| `validate` | shipped | W1 |
| `simulate` | shipped | W1 |
| `fill` | shipped | #1498 wave 1 — composition.md §3.10 (RULED: AA-3, AA-7; flow-180 … flow-185) |
| `fold-record` | shipped | W1 |
| `start` | shipped | W1 |
| `advance` | shipped | W1 |
| `status` | shipped | W1 |
| `rearm` | shipped | W1 (RULED: WF-27) |
| `fleet` | shipped | W4 — §4.12a (RULED: WF-7), with the inbox lens (RULED: 1265-PW-2); refuses `CXER4964` without the `live` pack |
| `migrate` | shipped | W5 — §4.10 (RULED: WF-6), with the dry-run preflight (RULED: FW-1) |
| `claim` | shipped | W3 — §4.13 (RULED: WF-12), with the performer axis (RULED: FW-1) |
| `release` | shipped | W3 — §4.13 (RULED: WF-12), with the performer axis (RULED: FW-1) |
| `reassign` | shipped | W3 — §4.13 (RULED: WF-12), with the performer axis (RULED: FW-1) |
| `resolve` | shipped | W7 — §4.8 (RULED: 1265-PB-8), the operator's act on a `[conflict]`, with the operator acts (RULED: FW-1) |
| `cancel` | shipped | W7 — §4.21 (RULED: WF-19, WF-25), with the operator acts (RULED: FW-1) |
| `pause` | shipped | W7 — §4.21 (RULED: WF-19, WF-25), with the operator acts (RULED: FW-1) |
| `resume` | shipped | W7 — §4.21 (RULED: WF-19, WF-25), with the operator acts (RULED: FW-1) |
| `skip` | shipped | W7 — §4.21 (RULED: WF-19, WF-25), with the operator acts (RULED: FW-1) |
| `retry-now` | shipped | W7 — §4.21 (RULED: WF-19, WF-25), with the operator acts (RULED: FW-1) |
| `hermetic-identity` | shipped | §4.26 — the CI/CD profile's hermetic steps (cx-private#734) |
| `hermetic-run` | shipped | §4.26 — the CI/CD profile's hermetic steps (cx-private#734) |
| `attestation-sign` | shipped | §4.26 — the signed attestation (cx-private#734 slice 2) |
| `attestation-verify` | shipped | §4.26 — the signed attestation (cx-private#734 slice 2) |
| `promote` | shipped | §4.26 — promotion (cx-private#734 slice 3) |
| `rollback` | shipped | §4.26 — promotion (cx-private#734 slice 3) |
| `promotion-status` | shipped | §4.26 — promotion (cx-private#734 slice 3) |
| `pipeline-check` | shipped | §4.27 — pipelines and jobs (cx-platform-flow#19) |
| `job-check` | shipped | §4.27 — pipelines and jobs (cx-platform-flow#19) |
| `job-readout` | shipped | §4.27 — pipelines and jobs (cx-platform-flow#19) |
| `iac-state` | shipped | §4.28 — the infrastructure-as-code profile (cx-private#735) |
| `iac-plan` | shipped | §4.28 — the infrastructure-as-code profile (cx-private#735) |
| `iac-apply` | shipped | §4.28 — the infrastructure-as-code profile (cx-private#735) |
| `iac-read` | shipped | §4.28 — the infrastructure-as-code profile (cx-private#735) |
| `iac-drift` | shipped | §4.28 — the infrastructure-as-code profile (cx-private#735) |
| `integration-schema` | shipped | §4.30 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-check` | shipped | §4.30.2 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-drift` | shipped | §4.30.3 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-runs` | shipped | §4.30.4 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-map` | shipped | §4.30.5 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-map-mermaid` | shipped | §4.30.5 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `field-map-schema` | shipped | §4.31 — the field map (cx-platform-flow#34; cx-private#1989) |
| `field-map-compile` | shipped | §4.31.1 — the field map (cx-platform-flow#34; cx-private#1989) |
| `field-map-apply` | shipped | §4.31.2 — the field map (cx-platform-flow#34; cx-private#1989) |
| `integration-page` | shipped | §4.30.6 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-page-markdown` | shipped | §4.30.6 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-field` | shipped | §4.30.6 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-field-markdown` | shipped | §4.30.6 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `integration-catalog` | shipped | §4.30.1 — the integration record (cx-platform-flow#34; cx-private#1989) |
| `cli-integration-check` | shipped | cli.md §3.13 — the `cx integration check` entry over §4.30/§4.31 (cx-platform-flow#34) |
| `cli-integration-runs` | shipped | cli.md §3.13 — the `cx integration runs` entry over §4.30/§4.31 (cx-platform-flow#34) |
| `cli-integration-drift` | shipped | cli.md §3.13 — the `cx integration drift` entry over §4.30/§4.31 (cx-platform-flow#34) |
| `cli-integration-map` | shipped | cli.md §3.13 — the `cx integration map` entry over §4.30/§4.31 (cx-platform-flow#34) |
| `cli-integration-page` | shipped | cli.md §3.13 — the `cx integration page` entry over §4.30/§4.31 (cx-platform-flow#34) |
| `cli-integration-field` | shipped | cli.md §3.13 — the `cx integration field` entry over §4.30/§4.31 (cx-platform-flow#34) |
| `cli-field-map-compile` | shipped | cli.md §3.13 — the `cx integration compile` entry over §4.30/§4.31 (cx-platform-flow#34); `-o DIR` writes the compiled texts (§4.31.1, cx-platform-flow#35) |

Every verb is a COMMAND (an `[effects]`-bearing def), so every verb is
grantable, dialable, journaled, propose-able, and projected as an agent
tool with no further work (RULED: WF-13). Four-channel answers, per verb:

- **`validate $flow $env`** — pure. Value: `[valid flow=<address> steps=N
  words=…]` with the resolved act for every step's `[do …]` head (`[act name= resolved=
  <Tier-1 of the def or the composed verb> idempotent=?]`). `idempotent=` is
  the resolved command's `[idempotent]` disposition, carried through from the
  resolver row that the executing environment built from the def, and an
  ABSENT `idempotent=` means NOT idempotent (RULED: WF-38) — which is what
  makes §4.8's `attempts=` gate refuse rather than permit on a resolver that
  has not been taught the field. A transform step's `[compute …]` head is
  resolved and answered the same way, and its row's `pure=` is read under
  the same absent-means-no rule (§4.4a; RULED: WF-42). Validation reads the
  resolver's rows by their attributes and declarations, never by the
  callables they carry, so its answer is a function of the document and the
  resolver's SHAPE and is computed once per pair in a program run — `start`,
  which validates what it starts, pays for one validation however many runs
  of a pinned document it starts (cx-platform-flow#32). Failure: `CXER4952`
  (malformed document, unknown word or attribute, duplicate step name,
  malformed duration, `tolerate=` on a `branch`), `CXER4953` (a `[do …]` head
  that resolves to nothing or to an unservable act — at the XAP face the refusal
  is carried in the `[!compose-conflict]` shape, X4), `CXER4954` (pivot
  rules: more than one across the tree, a pivot inside a `branch`, a
  pre-pivot step whose command declares no `[compensates]`, a pre-pivot
  step whose `[compensates]` pairing itself declares `[requires]` — RULED:
  1265-WF-40b), `CXER4955` (a
  `when=`/`over=` that is not a CXPath or that addresses outside the run
  record — and, from WF-42, a `[do …]`/`[compute …]` field binding that
  does). No absence channel: a document either validates or refuses.
  `$env` is the resolver — the module tree (`[$cx:env]`) in a program, the
  composed grammar (`[$xap:compose …]` result) in a XAP.
- **`start $journal $flow $args $opts`** — validates (every `validate`
  refusal applies), checks the `[args …]` record (child form — `[args [sku
  "88"] [qty 1]…]`, RULED: #1260 CA-3) against the flow's declaration
  (`CXER4965`), derives
  the run id, appends the `:started` transition to the home stream
  (`opts.stream`, default the run id itself), then advances until the run
  parks or terminates. Value: the record (`[flow-run …]`) — or `[deduped <record>]`
  when a run with that id is already terminal. `opts.actor` and
  `opts.authority` are MANDATORY (the authority basis; `CXER4965` if
  absent); `opts.nonce` names the nonce explicitly (tests), otherwise CSPRNG.
- **`advance $journal $id $event $opts`** — THE RUNNER LAW (§4.2): a pure
  function of (document, record, event) → transitions + at most one side
  effect. `$event` is empty (a courier tick), a `[timer-fired …]`, a
  correlated act (`[act run= step= …]` — an approval, a principal's act, an
  agent's tool call, a peer's acknowledgment, a child run's terminal), or a
  `[claim …]`/`[release …]`. Value: the record after the transitions it
  appended (possibly none). Absence: none — an unknown id is `CXER4956`.
  Failure: `CXER4956`; a correlated act for a step not `:pending`
  (`CXER4958`); an acknowledgment whose signature or correlation fails
  (`CXER4963`). One call performs the ONE effect the law names and applies
  its outcome on the SAME call, so the activation and the outcome ride ONE
  append (§4.2, RULED: 1265-PB-6). A terminal run answers its record
  unchanged (a value, the
  dedup posture). A CAS loss on the append is NOT an error the caller sees:
  the runner re-reads and re-evaluates (§4.5); it surfaces `CXER1114` only
  when `opts.expect-pos` was supplied by the caller.
- **`status $journal $id $opts`** — the record (value); `CXER4956` when the
  id is unknown. `opts.at` reads the fold at a position (bitemporal read).
- **`fleet $journal $opts`** — the §4.12a readout: `[fleet as-of=… total=N
  [by-status …] [by-flow …] [stalled …] [conflicts …] [incomplete …]
  [runs …]]`; `opts.where` is a CXPath filter over records; `opts.limit` /
  `opts.cursor` page. Refuses `CXER4964` at composition in a build without
  the `live` pack. Absence: an empty fleet is `[fleet total=0]`, a value.
  The readout carries the cut it was read at as a `[head-set …]` (one
  position per stream, live.md §4); `as-of=` is `opts.now`, else the clock,
  the instant every `age=` and the stall predicate are read at. A stream the
  caller may not read — `opts.authz` with `opts.actor`, the request live's own
  layer makes — is left out and counted as `withheld=N`. `opts.store` names
  the checkpoint store (live.md §7), else one of the invoking process.
  `opts.lens` `:inbox` answers the inbox (§4.13) as `[inbox actor= total=
  [item run= step= offered-to= form=…]…]`; `opts.flow` adds the fleet
  overlay's `[steps …]` rows (§4.17). A malformed option is `CXER4965`. It
  appends no transition and performs no act (RULED: WF-32).
- **`migrate $journal $id $to $lineage $opts`** — §4.10. `opts.flow` is the
  document the run pins, `opts.env` the resolver `$to` validates against
  (every `validate` refusal applies), and `opts.actor` / `opts.authority`
  the OPERATOR's basis (`CXER4965` if absent), recorded on the transition
  and never the run's. `opts.dry-run=true` returns the classification
  without committing — `[migration run= dry-run=true from= to= lineage=
  relation= class=]`, with a `[diff …]` when `:drifted` and a `[decision
  owner= [unmapped step= status=:done]…]` when `:refused`. Committed, the
  value is the record, re-pinned and driven on under the run's own basis.
  With `$id` empty and `opts.dry-run=true` it is the FLEET preflight:
  `[migrations dry-run=true from= to= lineage= relation= total= clean=
  drifted= refused= [migration …]…]`, one row per non-terminal run `fleet`
  lists (under the caller's options, §4.12a) that pins the claim's `[from]`
  — which is why the verb declares `fleet`'s `[eval]` and `[clock]` beside
  the journal's two; an empty id with no dry run is `CXER4965`, because a
  fleet is moved run by run. Failure: `CXER4960` (no `[flow-lineage]` covering the exact (pin, target)
  pair), `CXER4961` (a completed step with no image), `CXER4965` (a
  malformed claim: a relation outside the closed set, a `[map]` row naming
  a construct neither document has or an image of another word),
  `CXER4956`, `CXER4957` (a terminal run), `CXER4700` (an ops agent's
  commit — the X3 floor, §4.12a).
- **`simulate $flow $args $results $opts`** — pure: runs the runner law
  from a fresh record over a SUPPLIED result table (`[results [step name=
  status= [result …]]…]`), returning the record the run WOULD reach and the
  transitions it would append; a step with no supplied result parks as it
  would live. Every `validate` refusal applies. Never touches a journal.
- **`fill $skeleton $answers $opts`** — pure (composition.md §3.10; RULED:
  AA-3, AA-7, AA-8): an automation skeleton and its `[answers [<slot> <value>]…]`
  in, the flow document and its `[on …]` row out with no slot open, the row
  carrying `start=` (the filled flow's Tier-1 address) and `as=` (`opts.as`,
  the binder) (flow-180 … flow-183). Failure: ONE `CXER4965` naming every
  unanswered or wrongly-kinded slot, every answer to no slot or given twice,
  and a missing binder (flow-184).
- **`claim` / `release` / `reassign`** — §4.13; values are the record;
  `CXER4958` (step not `:pending` or not offered to this actor),
  `CXER4959` (held by another claimant), `CXER4957` (terminal run).
- **`rearm $journal $opts`** — §4.15, the restore half of durable timers
  (RULED: WF-27). Folds the journal to the pending flow `[sched-intent …]`
  set, derives the registry entry every one of them needs (the fire value is
  always `advance` with `[timer-fired run= step= kind= at=]` — RULED:
  1265-PB-5, amended by 1314-c1 — so it is computable from the timer's own
  name, `<run id>:<step>:<kind>`), and
  calls `[$sched:restore]` with it. Value: `sched`'s `[restore-report …]`,
  listing what was re-armed, skipped and orphaned. A live runner calls it at
  boot; a runner that does not has no timers, and the report is where an
  operator sees that rather than discovering it a month later. Absence: an
  empty journal is `[restore-report rearmed=0]`, a value.
- **`cancel` / `pause` / `resume` / `skip` / `retry-now`** — §4.21, the
  operator acts, each admitted against the OPERATOR's own authority over
  the run and each a recorded transition carrying `actor=`, `authority=`
  and its reason. Values are the record. Failure: `CXER4956` (unknown run);
  `CXER4966` (a run state the act does not admit — `cancel` or `skip` where
  the pivot is already `:done`, `resume` of a run that is not `:paused`,
  `pause` of a terminal run, `skip` of a `:done` step); `CXER4965` (an
  unknown step name for `skip`). A terminal run answers its record
  unchanged, the dedup posture of `advance`. `retry-now` on a run with
  nothing failed or incomplete is a value, not an error: the record
  unchanged.
- **`resolve $journal $id $resolution $opts`** — consumes a `:conflict`
  run's `[conflict]` value with a `[resolution …]` (the distributed-store
  resolutions-as-input pattern): `:retry-compensation`, `:accept-forward`
  (mark the step `:done` on a recorded external fact — the resolution
  carries its locator), or `:abandon` (terminal `:failed` with the
  resolution recorded). `CXER4957` unless the run is `:conflict`.

## §4. Semantics & guarantees

### §4.1. Resolution and validation (X1, X4; RULED: WF-1)

A step's `[do …]` head is a qualified act name (RULED: #1260 CA-1). In a
program it resolves through the module
tree to a command def (an `[effects]`-bearing `[?def]`); in a XAP it
resolves through ρ over the COMPOSED grammar to a verb (X1) — the same
resolver the cascade uses, so a flow can name nothing a direct emit could
not. Resolution runs at `validate` and again at `start` (the grammar may
have changed between authoring and running); a vanished or unservable act
refuses BEFORE any step runs (X4) — the flow's `CXER4953`, carried at the
XAP face in the `[!compose-conflict]` shape with `at=` naming the step. A
`by=:peer` step whose target did not confirm the `flow` token refuses here
too (`CXER4962`, §4.12). Validation is where the pivot rules (§4.7) and the
guard domain rule (§4.4) are enforced.

**A feature package is a command-def source on the program face (RULED:
#728 CK-3).** When the module tree (`[env …]`, or a program's `[?lib
'pkg:…']`) loads a FEATURE package, the loader projects ONE command def per
grammar verb — `stripe/create-charge` resolves to a `[?def create-charge …]`
whose parameter list is the verb's `[intent]` list (N-COMPOSE-7), whose
`[effects]` is the package's `apply` def's declared `[effects]`, and whose
`[idempotent]` / `[compensates …]` are the verb's own declarations
(`feature.cxs` `[verb idempotent= compensates=]`). The resolver row
built for such a def carries the verb's own `effect=` as the feature declares it,
copied through the projection and never from a def clause, while a def no
feature projected — one written by hand — carries none, so its row is an act
and §4.7's compensator rule holds for it (`real/flow_host.cx`'s `case-pkg-observe`,
`case-host-observe`; RULED: PIVOT-2). The def's body is the same
`<feature>:apply` call the XAP host makes after the PEP admits the verb, so
the two faces resolve the same act to ONE function and the §4.23 one-law
gate holds for a connector step. A connector is a feature (RULED: CK-1),
never a second kind of step or a second kind of feature; it does NOT depend
on this module (RULED: CK-6) — flow names feature verbs, a feature never
names flow.

### §4.2. The runner law (RULED: WF-1, WF-5)

```
advance(document, record, event) → (transitions[], effect?)
```

is a PURE function: given the pinned document, the folded record and one
event, it yields the transitions to append and at most one side effect to
perform (invoke a `:runner` step's act; offer a step — journal `:pending`
and, when args are complete, the `cx:propose` proposal; arm a timer; start a
child run). The impure verb `advance` evaluates the function, performs the
effect through the ordinary command path (so `[effects]` narrowing,
`[idempotent]` dedup, `[requires-at]` admission and the PEP all apply as to
a direct call), and appends the transitions under the home stream's CAS.
**One `advance` is one effect and its outcome (RULED: 1265-PB-6):** the
act's answer becomes the correlated `[act run= step= status=:done|:failed
[result …] [effect stream= seq= hash=]]` the law applies before the
transitions are appended, so ONE append under CAS carries the activation
and the outcome. That is what makes `simulate ≡ advance` hold (§3) and what
makes N racing advancers one effect per step (§4.5); `[idempotent]` on the
def is what makes a CAS loser's already-performed act safe.
Because the function is pure: `simulate` is the same function over a
supplied result table; two advancers evaluating the same (document, record)
compute the same transitions; a crashed advancer leaves nothing to clean
up — the next call re-evaluates from the record. There is no engine process
and no leader.

### §4.3. Ordering, `branch`, and activation

A flow's direct children run in document order; a step ACTIVATES when its
predecessor is `:done` or `:skipped` (or, for the first, at start). A
`branch` activates all its `[seq …]` children at once; each sequence runs
in order; the branch is `:done` when every sequence is; a sequence whose
step fails fails the branch, and the run takes the ordinary failure path
(§4.8) — the other sequences' `:done` steps are compensated in reverse like
any other. A `branch` may carry `when=` (guards the whole construct) and
`deadline=` (the set's deadline). Static: the sequences are named at
authoring; a set known only at run time is a `map`.

**A deadline that expires with no ladder pending (RULED: 1265-PB-4):** the
construct transitions to `:failed` with `reason=:deadline` and the run takes
§4.8's path — pre-pivot it compensates, post-pivot it is `:incomplete`. With
an `[escalate]` ladder a rung still pending DEFERS the failure to the next
rung instead.

Document order is the DEFAULT total order, and `needs=` relaxes it (§4.19,
RULED: WF-20): a construct carrying `needs=` activates when every sibling
it names is terminal, so siblings whose needs are met run in parallel.
`branch` GROUPS — one name, one guard, one deadline, one join over lanes;
`needs=` ORDERS — per construct, no group, no join. They are the
static-group and per-node forms of parallelism, as `branch` and `map` are
the static and dynamic forms of fan-out.

### §4.4. Guards — `when=` — and the record binding rule (RULED: WF-2, WF-42)

`when=` is a CXPath evaluated by EBV over the RUN RECORD ONLY: `$args` (the
run's input record) and `$steps` (the prior steps' recorded results by
name — `$steps/authorize-payment/result/@amount`). It may reference nothing
else; a path that addresses outside the record — the store, the clock, a
journal, another run — refuses at validation (`CXER4955`). Inside or after
an `until`, `$steps/<name>` resolves to the LATEST iteration's entry and
`$steps/<name>[iteration=N]` addresses an earlier one (RULED: WF-18); the
guard grammar is otherwise unchanged. False ⇒ the
construct transitions to `:skipped` (recorded); its successors activate. A
guard that needs a value the record does not hold is the signal to add a
TRANSFORM step (§4.4a) that computes and records it.

**The record binding rule (RULED: WF-42).** A field of a step's `[do …]`
may hold a CXPath over the RUN RECORD — `$args` and
`$steps/<name>/result/…` — which is what §2.1 already calls the act's
holes, now stated for both halves rather than for `$args` alone. Its
DOMAIN is exactly a guard's: the same two roots, nothing else, and a path
that addresses the store, the clock, a journal or another run refuses at
validation with a guard's own code, `CXER4955`. One domain rule, read
once — a binding that could reach further than a guard reads would reopen
the creep §2.3's register closes, and external state would enter the record
anywhere but through a step.

A reference to a step that is not a `needs=` ANCESTOR of this one refuses
at validation (`CXER4952`, naming both step names): a later sibling, a step
in another lane of a `branch`, or any step the order of §4.3 and §4.19 does
not place before this one has no entry in the record when this step
activates, so the binding is not merely late — it is unsatisfiable, and the
document says so at authoring time rather than at run time. Inside or after
an `until`, `$steps/<name>` resolves to the LATEST iteration's entry and
`$steps/<name>[iteration=N]` to an earlier one, exactly as a guard reads
them (§4.18; RULED: WF-18).

The runner evaluates the binding when the step ACTIVATES and RECORDS the
resolved intent with the step: the step's `:running` transition — and so
the step's entry in the folded record — carries the RESOLVED `[do …]` as a
child beside `[result …]`, every path replaced by the value it took. The
`[do …]` the journal carries is therefore the act that was performed, byte
for byte, and the record stays the only truth
an act was made from — a reader of the run never has to re-evaluate a path
against a record that has moved on. A binding is a PATH evaluated by EBV
and never an expression: every refusal §2.3's register lists against
computation in the document stands unchanged, and the place a mapping
between two acts' fields lives is the transform step of §4.4a.

### §4.4a. The transform step — `[compute …]` (RULED: WF-42)

```cx
[step name="to-order-lines" needs="pull-contacts"
  [compute 'mapping/contacts-to-lines'
    [contacts $steps/pull-contacts/result/contact]
    [region $args/region]]]
```

A step whose performer is `:runner` (the default) may carry a `[compute …]`
child INSTEAD of a `[do …]`: the head is the qualified name of a PURE def,
one child element per parameter, bound by §4.4's record binding rule. The
two children are alternatives on one step — a step carrying both refuses
`CXER4952`, the same way `flow=` and `[do …]` are alternatives (§4.20). It
is the answer to §4.4's "add a step that computes and records it", and the
place a mapping between one feature's nouns and another's lives: declared
in the document, pure, and graded like any def rather than hand-written
inside one of the two features.

**Purity is checked at validation, off the resolved def.** The head
resolves through the SAME resolver a `[do …]` head resolves through (§4.1):
the module tree in a program, ρ over the composed grammar in a XAP. The def
must be a Ring-1 PURE def — `pure`, declaring no `[effects]` — and it lives
where its author's other defs live: in the XAP's own defs, or in the
module a program's `[?lib …]` names. Flow neither hosts it nor gives it a
ring of its own. What a STATIC check sees is the resolver row's `pure=`,
the third projected def property beside `compensates=` and `idempotent=`
(§4.1), and **absent means NOT pure** — the deny-by-default posture
`idempotent=` already carries (RULED: 789-WF-38a), so a resolver that has
not been taught the field refuses rather than permits. A head whose row
carries no `pure=`, or resolves to a command def rather than a pure def,
refuses `CXER4952` NAMING the def; a head that resolves to nothing refuses
`CXER4953` like any unresolved act. The refusal is the §2.3 register's computation row
held, not relaxed: what enters the document is a NAME and its arguments,
never arithmetic, a template or an assignment, so the document still says
who acts and in what order, and the computation stays in a def that a test
can call directly.

**It is recorded like any other step.** The runner evaluates the def on
activation and appends the same two transitions every step appends —
`:running` carrying the RESOLVED `[compute …]` under §4.4's rule, then
`:done` with `[result …]` — so the value is in the run
record, addressable by later steps as `$steps/<name>/result/…` and readable
by their guards, and `simulate` supplies its result from the `[results …]`
table like any step's. Its `ord=` places it in the §4.8 reverse
compensation order; having no effect to reverse, it compensates by doing
nothing, and it is never the pivot — a pure computation is not an
irreversible point (`CXER4954`). Inside an `until` its entries carry
`iteration=N` and the WF-18 rule reads them (§4.18): the latest by name,
an earlier one by `[iteration=N]`.

**It reaches no module's state.** A transform step performs no act, opens
no connection, reads no store and holds no capability — which is why it can
sit between two features' verbs without either of them naming the other or
naming `flow` (§6, RULED: #728 CK-6). The dependency stays one-directional:
the flow names both features' verbs and the def that maps between them; no
feature learns that a flow exists.

### §4.5. Authority, the courier, and racing advancers (X2; RULED: WF-5)

The process calling `advance` is a **courier**: it holds the `flow`
capability to append transitions and contributes NO authority to any step.
"The workflow did it" is never a path to authority.

**What W1 does and guarantees today** (RULED: 1265-WF-40). The run's
RECORDED basis is the **ATTRIBUTION** on every journal entry a step's
transitions land in — the run's own `actor`/`authority`, **never the
runner's**, whichever process couriers it and whichever binding started it;
it is inside the entry's canonical bytes, so it is hash-chained rather than
decoration. Both runner sites are fixtured for it: `cx flow serve`'s courier
and its boot `rearm` each read the basis off the RECORD. **Admission** in
W1 is the acting process's own capability gate — `[effects]` narrowing,
`[idempotent]` dedup, the `[requires-at]` bracket and `CXER0271` at the
act's own effect point — which is a property of the invocation, not of the
actor. The invocation's grant is the one the runner verb's caller holds — the
process grant of `cx flow run`, `cx flow serve` or the host — never the runner
verb's own `[effects [read] [write] [clock]]`, narrowed by the act def's own
`[effects]` where it declares one and never widened (RULED: BEX-1): an act the
grant covers runs (`flow-176`; `real/flow_cli.cx`'s GRANT, a dial and the dogfood
repo gate; `real/flow_serve.cx`'s CAPS GRANTED), an act whose def declares less is
refused at its own effect point (`flow-177`), an act the grant does not cover
is refused `CXER0271` as before (`flow-178`), and a compensator runs under the
same grant (`flow-179`).

**And the law itself, normative and SHIPPED (RULED: 1265-WF-40b):** every
step is admitted at the PEP against the run's recorded basis — `opts.authority`
at start for `:runner` steps; that basis attenuated by the step's `[bounds]`
for `:agent` steps; the performer's OWN authority for `:principal` and
`:peer` steps (they emit the act themselves) — so a step is admitted only
where that actor could have emitted the act directly (X2; N-COMPOSE-2 for
derived verbs). It is enforced **bus-side** (`authz.cx:5-7`: authz DECIDES and
the bus is the single ENFORCEMENT point), on ONE seam that both `cx flow run`
and `cx flow serve` reach through `advance`, so the two faces are
byte-identical and neither carries a second decision point. Flow adds no
capability of its own and re-implements no part of the decision.

**The mechanism.** The act's authority requirement is its command DEF's
`[requires …]` clause (`core/commands_effects.md` §6) — never the step's and
never the flow's. Where an act declares one, the runner asks the PEP whether
the run's RECORDED basis conveys each required capability, over the run's home
stream as the slice, and admits or refuses before the invoke:

- **The basis is what is decided against, not the actor.** The request carries
  `[basis 'cap:…']` — the run's recorded `authority` — and the permitting
  chain must pass THROUGH that delegation ([`authz.md`](../stdlib/authz.md)
  §3.4). Authority the actor holds down some OTHER chain is therefore not
  laundered into the run, which is what makes the recorded basis load-bearing
  rather than attribution (1265-PB-1).
- **Fail-closed exactly where authority is declared.** An act declaring
  `[requires]` whose run names no `opts.authz` authority store is REFUSED: a
  courier that omits one opts key must not thereby bypass the PEP. An act
  declaring NO `[requires]` declares no authority requirement and runs — the
  same reading `[idempotent]` and `[effects]` get, where an absent clause is an
  absent obligation.
- **A refusal is the step's own.** `CXER4700`, carrying the denial's failing
  conjunct, delivered as the act's answer — so the step is `:failed` with the
  refusal recorded on it and §4.8's path applies, never swallowed at the loop
  boundary (§4.2, the `flow-044` shape).

Two advancers racing on one run are safe: every transition append carries
`expect-pos` = the record's head position; the loser's append refuses
`CXER1114`, the runner re-reads the record and re-evaluates — and finds the
work recorded, so it appends nothing and performs no second effect. The
normative fixture pair: N advancers, one effect. This is what lets the
advancer fleet scale horizontally with no task queue, no leader election
and no lock service — the store's per-stream lock is the only
serialization point, exactly as stream 10 requires.

An append that refuses for any OTHER reason is **not** contention and is not
retried. `CXER1114` is the only contention code the journal raises
([`journal.md`](journal.md) §3.2, optimistic append), so every other append
error — an adapter stream's declared-writer refusal, a closed journal, an
invalid attribution — propagates **unchanged** as the step's own refusal,
recorded on the run, with the act performed exactly **once**: retrying it
would re-perform an effect for a reason that can never clear, and would
report a cause that is not the one that refused (RULED: 1365-a). And a stale
`expect-pos` the **caller** supplied is answered with the journal's own
stale-tail rather than retried, because a retry re-enters the advance and
re-derives the position from that same dead pin (RULED: 1365-c) — which is
also why the sentence above holds only for a position the runner derived
itself.

### §4.6. The performer axis — offered steps (RULED: WF-4)

`by=` says WHO emits the act. `:runner` (default) — the courier invokes it
under the run's basis. Every other value OFFERS the step: the runner appends
`:pending` (with `offered-to=` from `to=`, and `deadline=` resolved to an
instant), and — when the step's `[do …]` has no empty field left to supply
(RULED: #1260 CA-2) — constructs the address-bound
`cx:propose` proposal and records its address; then it parks. The step
completes when an ADMITTED act carrying the run correlation (`run=`,
`step=`) lands as an `advance` event, whoever emits it, under THEIR
authority. The transition it appends names who acted (`acted-by=`,
`acted-authority=`, §2.2's record fields):

- `:principal` (`to=principal:<did>` or `to=role:<name>`): a human emits — a
  signed Lane-2 `[approval]` of the recorded proposal (`authz approve`; the
  runner then `commit`s under the shipped rules — the exact approved
  version, preconditions re-checked; the approval correlates to the step by
  the recorded `proposal=` address and nothing new on the approval:
  `advance` accepts `[act run= step= [approval …]]` iff the approval's
  `[subject hash=]` equals the step's `proposal=`, `CXER4958` otherwise —
  RULED: 1265-PW-3), or the act itself with its empty
  fields filled by the principal (the human-task form; the document's
  `[do …]` may leave fields empty — RULED: #1260 CA-2). A decline is `:declined` → the failure path, **final whatever
  rungs are pending**: a ladder escalates SILENCE — a `[to]` rung transfers an
  offer nobody answered when its `within=` elapses — never a refusal, so "the
  approver rejected it" ends the step rather than being offered to the next
  rung as if the approver had been away (RULED: STREAM-1, GAPS-1;
  cx-private#1814 gap-033, `flow-092`; this narrows WF-4's "unless a ladder
  says otherwise", which until then read any pending `[to]` rung as saying so). An irreversible act (`consequence=irreversible` at the
  XAP face) is floored at approval (X3): a `:principal` step on it MUST use
  the proposal form; `validate` refuses the human-task form for it
  (`CXER4954`). **`quorum=N` (RULED: WF-21)** completes the step on N
  DISTINCT admitted acts by DISTINCT actors against the step's ONE recorded
  proposal: each act appends a transition leaving the step `:pending` with
  `quorum-met=K`; the Nth carries it to `:done`, its transition holding the
  completing act's locator triple and one `[concurrence actor= authority=
  at=]` child per act already counted. A decline does not fail the step
  while the remaining membership can still reach N; when it cannot, the
  step is `:declined reason=:quorum-unreachable`. `validate` refuses
  `quorum=` > 1 with `to=principal:`, `quorum=` on any `by=` other than
  `:principal`, and `quorum=` > 1 on a step whose `[do …]` leaves a field
  empty (`CXER4952`): N actors approve ONE recorded proposal, and the
  human-task form has no proposal to count against. Membership is resolved
  at OFFER time and a
  quorum larger than the resolvable role records
  `:failed reason=:quorum-unsatisfiable` as a transition, not a raise.
  `quorum=` counts APPROVERS; the act's assurance tier counts SIGNERS of
  each approval (`authz.md` §2.7) — orthogonal, and both apply.
- `:agent`: the runner OFFERS the step as a stream-18 tool scoped to this
  run — the tool descriptor carries `run=`/`step=` in `_meta` and
  `requires` = a `[delegation]` attenuated from the run's basis by the
  step's `[bounds]` (count / spend, `authz.md` §3.8; escrow-drawn when the
  basis carries an allocation). The runner CARRIES that attenuation and does
  not decide it: the agent's invocation is admitted where the tool is served,
  against that delegation, and the runner records the invocation's outcome
  (`real/flow_performer.cx`'s E2E, across a runner restart). The agent's invocation IS the step; `[err]`
  → the failure path; an explicit hand-back (`[hand-back reason= …]`) enters
  the ladder with the §21.1 handoff brief (decision-scoped: the ask, what
  the agent did under which basis, the record slice).
- `:peer`: another system emits — a federated XAP or company through the
  delegated-intent seam (§4.12b, `to=peer:did:…`), or a non-CX system through an adapter
  (http/fabric) that presents the correlation. The run id is the callback
  token; the acknowledgment is the completing act.

**The ladder's two rung kinds (RULED: WF-23).** `[to …]` TRANSFERS the
offer: when its `within=` elapses, `offered-to=` becomes the rung's target
and the step stays `:pending`. `[notify to=… within=…]` TELLS someone and
changes nothing: the runner appends a `:reminded` transition naming the
recipient and the step, `offered-to=` is unchanged, and the ladder
continues to the next rung. A rung carries no `[do …]` — the flow says WHO
is told and BY WHEN, and HOW the reminder is delivered is a binding on the
`:reminded` transition in the deployment document, exactly as §4.9 places
every other event's mechanism at the binding. A ladder needs at least one
rung; the mix and the order are the author's. Every rung `within=` is a
durable timer, measured in calendar-open time when a `calendar=` is in
scope (§4.22).

### §4.7. The pivot (stream 10, restated)

Exactly ONE step in the run TREE (the flow and every `map` body, counted
together) may carry `pivot=true`; a pivot inside a `branch` is refused
(`CXER4954`: a pivot is a point in a total order; two parallel irreversible
points are two pivots). Every step BEFORE the pivot must name a command
declaring `[compensates]` (`CXER4954` otherwise — the shipped compensability
check); steps after it need not. A flow with no pivot must be fully
compensable. A step whose act is an `effect=observe` verb — its resolver row
carries `effect=observe`, the verb's own disposition, as it carries
`consequence=` (§4.6) — owes no compensator, before the pivot or in a flow
with none: a read changes nothing, so there is nothing to undo, and a
wind-back passes its `:done` step by recording it `:compensated` with no
effect, as it passes a transform step (§4.4a), while a row carrying no
`effect=`, or any other value, is an act and keeps the requirement
(`flow-187`, `flow-188`; RULED: PIVOT-1).

**A pre-pivot step's compensator must itself need no authority (RULED:
1265-WF-40b).** §4.5 admits the FORWARD act at the PEP against the run's
recorded basis; a compensation is the reversal OF a step, not a step, and
once the forward effect exists in the world its reversal is the runner's
own obligation — so it is not admitted. A compensator that declares
`[requires]` of its own therefore asks for authority the runner cannot
re-present, and the wind-back could fail for an AUTHORITY reason (a basis
that lapses or is revoked mid-run) rather than an effect one. That is a way
to become uncompensatable which is discovered only AFTER the forward effect
exists — exactly the class this section exists to exclude before anything
runs — so `validate` refuses it with the same `CXER4954`, one predicate
beside "declares no `[compensates]`", reused and never re-coded. The check
reads the compensator's `[requires]` off the compensator's own resolver row
(§4.1); where the environment carries no row for the pairing it stands
down, because a partial resolver is not evidence of a requirement. Erasure flows keep stream 10's rule: the SEK destroy is the
pivot; post-pivot reach is forward-only with a visible count.

**"Before the pivot" is the WAIT order, not document order (RULED: WF-20).**
While document order was the total order the two coincided; `needs=` (§4.19)
separates them, and the compensability check must follow the relation that
decides what can be `:done` when the pivot fails. A construct is AFTER the
pivot exactly when the pivot is in its transitive wait set; everything else
is before it and owes a compensator. The distinction is not academic:

```cx
[step name="a" [do 'x/act']]                       # compensable
[step name="p" pivot=true needs="a" [do 'x/act']]
[step name="q" needs="a" [do 'x/plain']]           # NOT compensable
```

`q` FOLLOWS the pivot in the text, so a document-order check asks nothing of
it — but it waits on `a`, not on `p`, so it can be `:done` while `p` is
still in flight. If `p` then fails, §4.8 compensates from the current
position and reaches a `:done` step with no `[compensates]` pairing:
`:uncompensatable`, and the run in `:conflict` — the exact outcome this
section exists to make impossible before anything runs.

The closure costs one left-to-right sweep per container, because a `needs=`
name may only refer to a PRECEDING sibling (§4.19) — the property that makes
cycles unrepresentable is what makes this computable in one pass. The
recursion follows the pivot into the construct that holds it, so a `map`
body pivot keeps this reading. With no `needs=` anywhere, the set is the
document-order prefix construct for construct, exactly as before. The
refusal names which relation it is talking about and names the fix: add the
pivot to the step's `needs=` if it is meant to run after it.

### §4.8. Failure, compensation, forward retry (stream 10, restated)

**Before the failure path opens: bounded re-attempt (RULED: WF-26).** A step
carrying `attempts=N` whose act fails is re-attempted up to N times, waiting
`every=` between attempts (a durable timer, subject to `calendar=`); the
record carries `attempt=K`. `validate` admits `attempts=` ONLY where the
step's resolved command declares `[idempotent]` (`CXER4952`, naming the
verb): an undeclared command is retry-unsafe by construction
(`commands_effects.md` — disposition is opt-in, deny-by-default), so an
ungated `attempts=` would let a document authorize a double charge.
Exhaustion is `:failed reason=:attempts-exhausted` and takes the path
below; the fabric DLQ is its binding where one is declared. An `until`
whose `attempts=` is exhausted with the exit guard still false is likewise
`:failed reason=:attempts-exhausted` (§4.18) — which is the canary-rollback
shape: exhaustion pre-pivot compensates the deploy. `attempts=` and `until`
are not interchangeable: `until` repeats a body until a RECORDED CONDITION
holds and each iteration succeeds; `attempts=` re-attempts an act that
FAILED. `until` never swallows a failure.

**A step's `deadline=` bounds the WHOLE step, not each attempt (RULED:
1314-c3).** It is armed once, on the step's FIRST activation, and never
re-armed, so its expiry beats the remaining attempts — the same reading
§4.18 gives an `until`'s `deadline=`. The alternative makes a document's
worst case `attempts=` × `deadline=` and no longer readable from the
document, which is the opposite of §4.17's reason for existing; and because
a timer's name is its identity in `sched`, a per-attempt re-arm would not
merely extend the bound, it would replace the pending timer each time.

> **Implementation status (honest, #1314).** The bound, the
> `[idempotent]` gate, `attempt=K`, `:retrying`, the `every=` wait as a
> durable `wait`-kind timer and `reason=:attempts-exhausted` are
> implemented. The **`retry-after=` floor** in the paragraph below is not
> yet: an ABSOLUTE `retry-after=` is taken relative to `now`, and the
> runner law is PURE — it may not read a clock, because two replays of one
> journal must compute the same transitions — so the instant has to reach
> it on the event, which amends `1265-PB-6`'s act shape. That letter is on
> #1314. No producer in this release emits the absolute form
> (`[?rate-limit]` emits a duration), so nothing observable waits on it.

**The wait honors the verb's `retry-after=` (RULED: 1334-SEAM-a rule 2, on
`728-CK-8`'s arithmetic).** Where the `[err …]` a failed attempt answered
with carries a `retry-after=` attribute — a duration, or an absolute instant
taken relative to `now`, the same field `[?rate-limit]` emits on `CXER0151`
and the same one a kit verb puts a `429`/`503` `Retry-After` onto
(`core/code.md` §10.2.1) — the wait before the next attempt is
`max(every=, retry-after)`. It RAISES the wait and never lowers it: a called
system that asks for a second does not overrule a document that says
`every=1w`, so the field obeys a rate limiter without becoming a channel by
which a called system sets a flow's pace. An err with no `retry-after=`
waits `every=`; a step with `attempts=` and no `every=` re-attempts on the
next courier tick. Flow READS this field and never writes one: no
`retry-after=` enters §2.3's table and no refusal invents a flow-side twin,
because the value belongs to the verb that answered and dies with the
attempt that read it — the transition records the wait actually taken and
the `retry-after=` that raised it.

A `:failed` or `:declined` step BEFORE the pivot: the run enters
`:compensating` and invokes each `:done` step's compensator in REVERSE
document order (branch sequences interleaved by completion order, newest
first), each compensation an ordinary command under the run's basis whose
entry in the effect's stream is an `:assertion` carrying the
`[compensates stream= seq= hash=]` link; success → `:compensated`. A
compensator that fails or cannot be invoked marks its step
`:uncompensatable`, the run `:conflict`, and emits the ONE `[conflict …]`
value (distributed_store §4) as a child of the record — `resolve` is the
operator's act on it. **The value's shape (RULED: 1265-PB-8):**

```cx
[conflict subject="flow:sha2-256:3c…/reserve-inventory"
          kind=:uncompensatable policy=:manual-resolution
  [compensates stream="sku:88" seq=41 hash="sha2-256:…"]        # the :done effect being reversed
  [ours [err code="cx-err:CXER0100" message="…"]]               # why the reversal failed
  [theirs [effect stream="sku:88" seq=41 hash="sha2-256:…"]]]   # what the world now holds
```

`subject` is `<run id>/<step>`; `[compensates …]` and `[theirs …]` carry the
locator triple of the effect the compensator could not reverse (never a bare
hash — L156), and `[ours …]` the compensator's own refusal, as data.

A failure AFTER the pivot: forward-only — the run is `:incomplete`
with `incomplete=N`; `advance` re-attempts ONLY the incomplete tail
(`[idempotent]` makes the retry safe; `resumed=N` counts the steps that did
NOT re-execute and stays visible on the record for the rest of the run's
life — RULED: 1265-PB-7); a deadline
with a ladder on a post-pivot step escalates instead of retrying blindly.

### §4.9. Starting a run — bindings, never triggers (RULED: WF-3)

A run starts ONLY by `start`. The document carries no trigger. The three
event kinds #1185 names are BINDINGS where each event lives: a **schedule**
is a durable `sched` timer whose callback calls `start` (a periodic
process — monthly billing — is one run per period, never a run that never
ends); a **committed intent** is a fabric subscription or journal consumer
calling `start`; a **fold transition** is a live `observe` adapter calling
`start`. The row shape and the five kinds are §4.24's (RULED: WF-29). Today
they are served by the standalone runner (§4.23). At the XAP face the deployment document carries this row as a direct child of its root (`xap_feature_distribution_market.md` §6.3.1; RULED: XAP-1a), and the host serves `schedule`, `intent` and `webhook`:

```cx
[on kind=intent intent="acts" start="sha2-256:9e…"   # the flow's Tier-1 address
    as=principal:did:key:z6Mk…]                      # the binder — the actor of the start
```

The binder is the actor of the start and the PEP admits it as the binder's
own act (X2). **The same `[on …]` row is the row a `[runner]` document
carries** (§4.23, RULED: WF-28) — one binding vocabulary on both faces, so
moving a flow from a standalone runner to a deployment moves the rows
unchanged. The boundary sentence, adopted from #1256: **there are no
triggers; every cross-feature effect is a named deriver or a visible act.**
A derived FACT produced continuously is a deriver; an ACT by an actor on
someone's decision is a flow step.

### §4.10. Versioning, `migrate`, and the fleet preflight (RULED: WF-6)

A run pins its document's Tier-1 address at start and follows it to the
end; publishing a new version starts new runs only. Moving an in-flight run
is `migrate`: it requires a Lane-2 claim

```cx
[flow-lineage [from sha2-256:9e…] [to sha2-256:b4…] [relation :additive]
  [map step="approve-large" to="approve-large"] [map step="notify" to="notify-v2"] …]
```

(the `[schema-lineage]` shape over flow documents; `relation` ∈
`:additive` · `:narrowing` · `:split` · `:merge`) mapping every COMPLETED
step of the old document onto a step of the new; a completed step with no
image refuses (`CXER4961`); no covering claim refuses (`CXER4960`).
`migrate` with `opts.dry-run=true` classifies every in-flight run of the
old version — **clean** (every completed step maps and the pending step's
successors are unchanged), **drifted** (maps, but the pending step's
neighborhood changed — reported with the diff), **refused** (a completed
step has no image) — and commits nothing; a committed migration appends a
`:migrated` transition carrying the claim's address and re-pins `flow=`.
A refused run is presented to its owner as a decision; no migration path
may silently drop one.

What the rules above mean exactly (RULED: WF-6, FW-1). A COMPLETED step is
a construct the run has taken to `:done`: its effect is what the new
document must still account for, so its image is what the claim ASSERTS. A
construct that has not completed is carried BY NAME when the target has one
of that name and word, and a `[map]` row renames it. The PENDING step is
every construct in flight, or — with none — the first still `:waiting`; its
NEIGHBORHOOD is that construct and the constructs after it in document
order, compared construct by construct under the map, and the diff names
what was `[removed]`, `[added]`, `[changed]` or `[reordered]`, plus every
pending durable `[timer]` the move would strand (a timer is named for its
step, §4.15). A refused run is answered as the `[decision owner= …]` its
owner — the run's recorded actor — takes: let it finish on its pin, or
migrate it under a claim that maps the step. The `:migrated` transition
carries the EFFECTIVE map and the target's construct skeleton, so the fold
rebuilds the record from it alone; `version=` becomes the next lineage
ordinal. The committed move re-arms the run's pending durable timers under
the new pin, by name and at their persisted instants, and drives the run on
under its own recorded basis. The FLEET-WIDE dry run is that classification
over every non-terminal run of the old version `fleet` reads for the caller
(§4.12a), with the three counts beside the rows; it commits nothing, and a
fleet is then moved run by run.

### §4.11. The record at scale (RULED: WF-11)

The runner appends TRANSITIONS, never records; the record is the journal's
fold over a run's transitions with its snapshot anchors, so a run of a
million transitions is read from the last snapshot. `advance` takes those
anchors as it goes — one every `opts.snapshot-every` positions of the home
stream, default 64, `0` for none (RULED: 1265-PC-2). The fold identity is
pinned (the stream-21 quadruple) so replay is byte-identical. The default
home stream is **the run id itself**, verbatim (RULED: 1265-PB-3 — the id
already carries the `flow:` token, so the stream name is ONE token and never
`flow:flow:…`) — one run, one stream, one commit lock; `opts.stream`
places the run in its subject's aggregate stream when it should live with
its subject (the shipped saga posture, kept). Retention and erasure of
terminal runs ride the journal's vocabulary unchanged (a run about a
subject is subject-sealed like anything else; its transitions carry no
plaintext the acts did not already journal).

### §4.11a. A run's lifecycle as events (cx-platform-flow#29)

A run's transitions live on its own home stream (§4.11), so a subscriber
names one run, never "every run of this flow", and the terminal transition
has the same head as every other. So a run's START and its TERMINAL
transition are also appended — after the home stream's commit, never instead
of it — to the flow's LIFECYCLE STREAM, `flow-events:<the flow's name>`, one
entry per event whose head IS the event:

| Event | When |
|---|---|
| `[run-started run= flow= name= status=:started]` | the run's `:started` transition is appended (a `start`, a `map` child, a sub-flow child) |
| `[run-done …]`, `[run-compensated …]`, `[run-failed …]`, `[run-cancelled …]`, `[run-incomplete …]`, `[run-conflict …]` | the run-level transition to that terminal status is committed |

`flow=` is the document's address, so one stream carries every version of a
flow and a subscriber tells them apart. A fabric stream IS a journal stream
(`fabric.md`), so a declared subscriber selects an event by its head — a mail
sink's `pattern="run-compensated"` (`smtp.md` §3.9) mails every compensated
saga with no deployment code, whatever moved the run: an act, a timer, the
courier. The event is an announcement, never state: the record is the
truth, a failed lifecycle append is dropped rather than failing the run, and
`fleet` reads no lifecycle stream as a run.

### §4.12. `map` — dynamic fan-out into child runs (RULED: WF-10)

```cx
[map name="per-line" over="$args/lines" max-parallel=200 tolerate=2%
  [step name="pick" [do 'warehouse/pick' [line $item]]]
  [step name="pack" [do 'warehouse/pack' [line $item]]]]
```

`over=` is a CXPath over the run record yielding a sequence; each item
becomes a CHILD RUN of a derived document (the body, with `$item` bound and
the parent's `$args` visible read-only) in the child's OWN stream
(`flow:<child id>`, child id = content address over (parent id, map name,
item index)). The parent appends ONE `:fanned-out` transition (count, the
child-id derivation, a cursor) and thereafter only count transitions; each
child's terminal transition is a correlated act into the parent (§4.6). The
advancers pull the next item from the parent's recorded cursor under its
CAS — `max-parallel=` bounds in-flight children with no queue service.
`tolerate=` is the number (or percent) of item failures the SET absorbs: a
failed child compensates ITSELF; when failures exceed tolerance the map is
`:failed` and the run takes §4.8's path (compensating an already-complete
map is a business act the author places as a `:runner` step — "undo a
batch" is not implied). The body may carry the tree's pivot iff the parent
has none (§4.7). Why this scales like the store: **the parent's cost per
child is O(1)** — a fixed-size claim and a fixed-size count, never the
child's steps, results or effects — so for N items the parent stream carries
`2N + 2` fixed-size transitions in `N + 1` appends, constant per item and
measured so (2 transitions / 918 bytes per item, identical at 4, 10, 20, 40,
100 and 200 items; `ledger/bench_flow_first_measurement_2026_09_04.md`).
Children shard across their own streams and commit in parallel under their own
locks (`xap.md` §14.2), and the fleet readout aggregates per parent. (RULED:
1265-PC-1 — "O(1) transitions per map" was unfulfillable wording over a right
mechanism: §4.12's own operational sentences require a parent append per claim
and per completion. Every one of them stands.)

### §4.12a. Fleet observability and the stall predicate (RULED: WF-7)

`fleet` is a live `materialize` — checkpointed, incremental, rebuildable
from the journals — over run records across the streams the caller may
read: an order-independent JOIN at an `:at-head-set` cut (the replay rule's
reporting join), PER PARTY (no journal is read across a tenant or company
boundary). It answers counts by status and by flow version, `:stalled`
runs, `:conflict` runs, `:incomplete` totals, child completion per `map`,
age since last transition — the newest entry's own `ts`, §4.15 — and any
CXPath filter over records and their args (`opts.where`). **Stall is a pure
predicate** over (record, now): the
run is `:running`, its newest transition is older than the active step's
resolved deadline (or `stall-after=`, default 7 days), and no durable timer
for this run is pending — never a heartbeat, never a second process. The
ops console is a #787 surface projecting this readout (`[$ux:table]` over
`fleet`, an SSE feed for change); an ops agent reads the same readout
through the projected tools and acts under the dial (X3) — `resolve`,
`migrate`, `reassign` irreversible ⇒ floored at approval.

### §4.12b. The cross-company profile (RULED: WF-8)

A `by=:peer` step whose target is another XAP or company is a DELEGATED
INTENT over the federation seam (`xap.md` §22.6.1): the initiator's runner
emits the counterparty's act through its own authenticated XSP session; the
counterparty executes it in ITS journal under ITS PEP (its own flows may
start from it — §4.9 — and are its business) and returns a **step
acknowledgment**:

```cx
[step-ack run="flow:sha2-256:3c…" step="confirm-shipment" status=:done
  [effect stream="ship:acme-out" seq=1204 hash="sha2-256:…"]        # the counterparty's locator
  [acted-on stream="order:o-5521" seq=17 hash="sha2-256:…"]         # the initiator's locator it saw
  [by did:web:carrier.example] [tier :t1] [signature suite=… …]]     # a Lane-2 claim, the approval's shape
```

signed under the counterparty's DID (`vc`/`authz` signing tiers; verified
fail-closed — `CXER4963`). **Normative on the wire:** the `step-ack` claim
shape and the correlation attributes ONLY, negotiated as the XSP
semantic-feature token `flow` (transcript-covered, `xsp.md` §5.0 — additive;
un-negotiated peers cannot be flow targets, refused at validation
`CXER4962`). Each party's journal holds its half; there is no shared record
and no shared engine. Compensation across the line is another delegated
intent to the counterparty's paired compensator, acknowledged the same way.
Disputes settle by comparing the two chains at the locators the acks name.
The run id is a correlation key and never an authority input; the
counterparty signs what IT did at ITS locator.

**How the profile is carried (W6; RULED: FW-1).** The target is named
`to=peer:did:…` (`to=peer:<name>` stays an adapter, §4.6). The executing
environment presents each authenticated session as a resolver row, `[peer
[xsp-auth-established …] [fn $carry]]` — the handshake's own result (its
`responder=` is the counterparty DID, its `[confirmed features=]` the
transcript-covered selection `flow` must be in) and the carriage of an
intent over that session — so the `CXER4962` check reads the transcript's
answer, at validation and again when the runner emits; the open resolver
`simulate` derives stands it down, as it stands act resolution down. The
runner emits `[delegated-intent run= step= to= from= [do …] [acted-on
stream= seq= hash=]]`, `[acted-on]` being its home stream's head, and the
ack is held to exactly that locator. The claim is T1 (`[tier :t1]`, one
principal signature — `xap.md` §22.9) and its signature is the vc tier's
(`vc.md` §4): `[signature suite=ed25519 'z…']`, Ed25519 over the canonical
bytes of the claim in its normative form — `run=`, `step=`, `status=` in
that order and no other attribute, then every child but the signature —
verified under the DID's own key, the suite gated first. The ack may answer
on the same exchange or arrive later as `[act run= step= actor=<did>
[step-ack …]]`; either way nothing but a verified ack completes, or on a
wind-back compensates, the step, and one that fails verification completes
nothing (fixtures `flow-150` … `flow-153`).

**A did:web counterparty, and what suffices (RULED: XCO-1, XCO-2).** A
`[peer]` row's `[xsp-auth-established]` carries the key material its attach
resolved — `kid=`, `key=` (the verification method's `publicKeyMultibase`),
`doc-hash=`, `resolved-at=` — and the law verifies a did:web ack under that
key as it verifies a did:key ack under its identifier's, resolving and
dialing nothing; the completing transition records `kid=` and `doc-hash=`,
so a replay folds the same bytes whatever the domain publishes later
(`flow-170`). An ack under a key no row carries — a retired key, a `kid=` no
row names, a row with no key — is `CXER4963` (`flow-171`). A step states
what suffices with `[ack tier=:t1]`, the default, or `[ack tier=:t2
by="did:… did:…" m=N]`: the claim is then `[tier :t2]` with ONE
`[signatures [signature by= kid= suite=ed25519 …]…]` set over its canonical
form without the set, and N distinct DIDs of `by=` must verify under their
keys (`flow-172`); a set short of `m=` is `CXER4963` naming the count
(`flow-173`), and an `[ack]` misused is `CXER4952` (`flow-174`).

**Both halves on the XAP host (RULED: XCO-3, XCO-4).** The deployment host
holds the sessions: it opens the outbound one for each `to=peer:did:web:…`
its bound documents name, the domain on its `[runtime [trust-domains]]`, and
presents it as the `[peer]` row; it admits a delegated intent it receives
only from the session principal, which the intent carries as `from=`
(`flow-175`), performs it through its own PEP on the stream its `[on
kind=intent …]` row names and answers the `:t1` ack with its identity key
(`real/flow_xco.cx` XCO, UNPINNED); `cx flow run` and `cx flow serve`
hold no session and refuse a DID peer `CXER4962`.

### §4.13. Work management (RULED: WF-12)

The **inbox** is a readout: the `:pending` `:principal` steps whose
`offered-to=` names the reading actor or a role the actor holds (the
`authz` grant set at read time) — a lensed projection over `fleet`, rendered
by #787 like any other (approve/reject for proposal steps, the act's
projected form for human-task steps). It lands WITH `fleet`, in W4 (RULED:
1265-PW-2), as `fleet`'s `:inbox` lens: the steps no other actor has
claimed, of a run whose document the reader hands in (the document says
which steps are `:principal`), a role held exactly when the reader's roster
(`opts.roles`) lists the actor in it; W3 ships the offered-step machinery
against runs addressed by id. `claim` records exclusive assignment
(`claimed-by=`) as a transition under the run's CAS — two claimers race,
one wins (`CXER4959` for the other); `release` clears it; `reassign` moves
the offer to another principal or role and requires authority over the
step's `to=` scope (a standing out-of-office is a `reassign` delegation, not
a feature). SLA = `deadline=` + the ladder; breaches surface as `:stalled`
or as ladder transitions in `fleet`. A **case** — many flows about one
subject over its life — is the subject's aggregate stream (`opts.stream`),
and the subject's readout lists its runs.

### §4.14. Agents in design and operations; rendering; simulation; decisions (RULED: WF-13)

DESIGN: an agent authors a `[flow]` from a brief and the composed grammar
(X1 enumerates the acts; the archetypes and the authoring tool set, §4.29),
`validate` refuses what does not resolve, and
`simulate` runs the runner law over a supplied result table — a
deterministic dry run of every path, which is also how a user's flow
becomes a conformance fixture. RENDERING and the DESIGN TOOL: §4.17.
OPERATIONS: every §3 verb is a projected tool; an ops agent runs under the
dial with `why-allowed` explaining each decision. DECISIONS: a decision
table is a document evaluated by a PURE stdlib function (its own landing —
not this module); a flow uses it as a `:runner` step whose recorded result
the next `when=` reads. Each "projection exists" claim carries an acceptance
gate (§10): a flow the studio cannot round-trip, or a path `simulate`
cannot reach, is a defect.

### §4.15. The three runners and what each guarantees (RULED: WF-15, WF-27)

A flow requires a JOURNAL (the record is the state, §4.11) and never a
served store: the store is a library, and every backend the journal runs
over is a legal home for a run. The profile:

| Journal | Use | Properties |
|---|---|---|
| `mem://` | one-shot scripts, tests, `--ephemeral` | process-lifetime; the full runner law and dedup within the process; nothing persists |
| `file://.cx/flow/` (the `cx flow run` default, in the working directory) | build, release and authoring flows run from a checkout | durable across interrupts — an interrupted run resumes at the step it stopped; gitignored like a build directory; no daemon |
| a `file://` root on the pack encoding, or a SERVED store (`cx-store://`, the XSP store profile) | deployments, fleets, cross-company | the §4.12a fleet readout, replicas, retention |

**Liveness is a property of the RUNNER PROCESS, never of the document
(RULED: WF-27).** The same `advance` law runs under three of them, and each
states plainly what it guarantees — a flow moves between them without an
edit, and what changes is where the runner runs, not what the flow says:

| Runner | Liveness guarantee | Timers | Bindings |
|---|---|---|---|
| `cx flow run` (from a checkout) | **none, and the spec says none** | `rearm` at boot from the fold — the WHOLE journal's pending timers, not only the invoking run's, and what is DUE fires before `start` (RULED: 1313-b) | none: the invocation IS the `start` |
| `cx flow serve` (standalone — §4.23) | the process's | `rearm` at boot from the fold, then live | `[on …]` rows in its `[runner]` document |
| the XAP deployment host | the deployment's | the same `rearm`, embedded | `[on …]` rows in the deployment document (§4.9) |

**The local runner's re-arm is over the JOURNAL, not over the command line
(RULED: 1313-b).** `cx flow run` calls exactly the `rearm` that `cx flow
serve` calls, between opening the journal and `start`: the next invocation
over that journal re-arms every pending timer it carries, and the
same-command-line rule (the run id is derived from the args, RULED:
1265-PB-2) governs only which run `start` then resumes. One law, three
runners — the local profile's liveness is honestly "whatever runs next over
this journal", and a run stranded because nobody re-ran ITS command line
would be the same defect in a smaller box. Each re-armed timer's `advance`
runs under **that run's RECORDED basis and its own home stream**, both read
from its `:started` transition and never the booting invocation's — a boot
is not a grant of authority, and the invoking run's stream is not where
another run's transitions belong. A capability refusal raised while firing
ANOTHER run's timer is recorded on THAT run's journal as its own refusal
(§4.2's act-refusal path): it is never swallowed and never attributed to the
invoking run. A pending timer whose run pinned a DIFFERENT document than the
invocation's is not re-armed at all and stays visible as an `[orphan …]` row
in the `[restore-report …]` — `advance` refuses a document it did not pin
(§4.10), and a refusal inside a timer callback reaches no record, so an
invisible failure at fire time would be strictly worse than a named orphan
at boot.

**And the promise is FIRING, not arming.** A re-arm whose timers never fire is
a seam with no consumer, so the invocation reaches a SAFEPOINT after the
re-arm and before its own `start`: every timer already due fires there, on its
own run, against its own recorded basis, and the parked runs the journal
carries move before the new one begins. Ordering matters and is part of the
rule — a deadline that elapsed BEFORE this invocation belongs to the record it
was armed against, not to whatever this invocation is about to do.

**`cx flow run --stay` holds ONE run (cx-private#1707; RULED: STREAM-1).**
The local runner can carry its own invocation to an end: `--stay` keeps the
process after `start`, sleeping at the same safepoint, so the run's own due
`every=` and `deadline=` timers fire under its recorded basis, and it exits
when the run is terminal or `:paused` (a paused run waits on an operator's
`resume`, which no amount of holding brings), or when `--for DURATION`
elapses, answering the run's record as it stands. It needs the clock grant —
a `[?sleep]` without one is mock-only, so the hold would never move — and
refuses without it by name. It is still the first row: no bindings, and a
process that exits early leaves the run to whatever runs next over the
journal.

**A WATCHER is not a fourth row.** A watcher (`cx flow watch`, and the run
overlay's feed — §4.17) is an OBSERVER: it holds no liveness, arms no timer
and performs no effect; whether a deadline fires never depends on who is
looking (RULED: 1316-b3). A watcher that finds a run parked on a due
deadline SAYS so on the picture and does not fire it, and a parked run
stays parked while it is watched — which is what the first row of the table
above already guarantees. The operator who wants progress runs
`cx flow run` again. A watcher that serviced timers would turn an observer
into a second runner and make a deadline's firing a function of who
happened to be watching, so a fleet console watching 200 runs would be 200
accidental runners.

**A watcher STREAMS what it observes, and streaming is not one of the effects
it performs none of.** Each paint goes out on the invocation's own standard
output as it happens — one overlay per line — and the accumulated feed is
still the process's answer, so the same rows reach a piped reader live and a
capturing caller at the end. Writing fd 1 is the invocation ANSWERING, not
reaching the filesystem, and it is gated by no capability at all
(`security.md` §2); an observer therefore streams without a `write` grant and
"performs no effect" above is unqualified by the feed. An empty poll writes
nothing, so a watched run that is parked is silent exactly while it is parked
(RULED: 1316-c2).

**`on-missed` is pinned by timer kind and never left to `sched`'s default**
(`sched.md` §2.5, where the default `:skip` drops an expired one-shot
entirely): a `deadline=` and a rung `within=` are ONE-SHOTS and arm with
`:fire-all`; an `every=` cadence (`until`, `attempts=` — §4.18, §4.8) arms
with `:coalesce`, so a runner that was down for a day fires one catch-up
poll on the way up and resumes, not a day's worth. A missed deadline fires
carrying its ORIGINAL instant in `[timer-fired … at=]`, not the boot
instant, so the record says when it was due and the ladder evaluates from
the original instants — passing several rungs at once where that is what
happened. This is deliberately NOT the `pause` rule (§4.21): a pause is an
operator's recorded decision and suspends the clock; a crash is not, and an
SLA that forgave downtime would be a function of the operator's uptime and
would make two replays of one journal disagree.

**`at=` is sched's instant, never a clock flow reads** (`sched.md` §2.1,
RULED: 1358-e). A live timer's callback is applied WITH the instant it fired
at, taken from the clock that armed it, and stamps that into
`[timer-fired … at=]`; the restored half stamps the persisted deadline
instead (above). flow keeps no clock of its own on either path — a callback
that read one would record an instant from a different clock than the
deadline it fired against, and a replay would then read a
`(deadline, fired-at)` pair that never happened.

**The instant an append records is the clock's, when granted** (RULED:
FW-1, WF-7). Unrelated to `at=` above — no timer, no callback — this is
every ordinary transition's own `ts`: the impure seam reads the clock once
per commit and hands it to the journal as `clock=` attribution, so a
replay reads the recorded instant back as data rather than re-sampling a
clock. Where `--allow-clock` was not granted, the journal's own
capability-free `ts` stands.

`cx flow run FLOW.cx --env ENV.cx [--journal URL | --ephemeral]
[--<arg>=<value>…]` is a thin CLI wrapper over `validate` → `start` →
`advance`-until-parked; it adds no semantics, and its exit codes are the
CLI's (`0` terminal `:done`, `1` a run that parked or ended in a failure
state — the record printed, `2` usage). `validate` and `simulate` need no
journal at all. The CLI surface is `cli.md` §2.6 / §3.10 (RULED: 1265-PD-1).

- **`--env ENV.cx` names where the acts live.** A flow is DATA and carries no
  `[?lib]` (§2.1), so the command line must be told which program's module
  tree its acts resolve through (§4.1). `ENV.cx` is an ordinary CX program:
  its `[?lib … as=alias]` imports and its own `[effects]`-bearing `[?def]`s
  ARE that tree, and the CLI builds the resolver element from every command
  def reachable in it — `alias/def` for an imported member, `def` for its
  own, with `resolved=` the def's Tier-1 text address, `compensates=` its
  pairing, `idempotent=true` when the def declares `[idempotent]` — the field
  is emitted only then, so an ABSENT `idempotent=` means NOT idempotent
  (RULED: WF-38) — `requires='<items>'` when the def declares `[requires …]`
  (space-separated, emitted only then, so an ABSENT `requires=` declares no
  authority requirement — RULED: 1265-WF-40b), and the callable as the row's
  `[fn …]` child. The tree yields one row per COMMAND, not one per act a
  document names, which is what lets §4.7's second compensability predicate
  read a compensator's `[requires]` off the compensator's OWN row. Nothing else is
  special; a `[?lib]` inside the flow document instead would make the
  document's address depend on its environment, which is the separation
  WF-1 exists to keep.
- **`cx flow validate FLOW.cx --env ENV.cx`** is `validate`, journal-free,
  and **`cx flow simulate FLOW.cx RESULTS.cx [--env ENV.cx]`** is `simulate`
  over the supplied result table, also journal-free.
- **`cx flow status --journal URL RUN-ID [--stream=…]`** is `status`: the
  record, or `CXER4956` when the id is unknown.
- **`--<arg>=<value>` flags build the `[args …]` record** in child form
  (RULED: #1260 CA-3), typed by the flow's own declaration; a value that
  fails the declaration refuses `CXER4965`. `--actor` / `--authority`
  default to `principal:<the OS user>` / `cli` — a checkout's own flows run
  under the runner. The run id is DERIVED from (the document, the actor, the
  `[args …]` record), never random, which is what makes "resumes on the next
  `cx flow run`" above true of the same command line; a terminal run answers
  `[deduped …]`. A run parked on a non-`:runner` step is the performer axis
  (§4.6) and cannot arise in W1.

### §4.16. Dogfood flows (RULED: WF-16)

Three flows about this repository are the implementation campaign's first
fixtures and its first users:

1. **The release/publish pipeline** (`release-process.md`, `scripts/publish.sh`):
   build → full gate → cut approval (`:principal`, `to=role:owner`) → tag
   (`pivot=true`) → publish mirrors (forward-only, `[idempotent]`) →
   announce. #734's CI/CD profile, as a flow.
2. **The XAP authoring process** (`xap_authoring_process.md`): brief →
   grammar draft (`:agent`, under `[bounds]`) → compose gate → fixtures
   (`:agent`) → implement → `check-surface` → review (`:principal`) →
   publish — the whole performer axis on real work.
3. **A repo build/gate flow** — the Makefile-shaped case: `needs=` for the
   build DAG's order (§4.19), `map` over lanes
   with `max-parallel=`, guards on lane results, the local profile's
   `file://` journal. Make's dependency DAG is data-flow and stays out of
   the vocabulary (§2.3 register); "skip if unchanged" is `[idempotent]`
   keyed over input content addresses — sound where timestamps are not —
   with #734's hermetic step executor as the named landing for enforced
   input/output manifests and identity-keyed caching.

### §4.17. Visualization and the design tool (RULED: WF-17)

**The picture is derived, canonical and total.** A flow has ONE diagram,
computed from the document by the layout rules below, so every tool draws
the same picture from the same bytes and a picture is a shared review
artifact. Rendered through `diagram` (SVG and its text form); every drawn
element carries the document address of the construct it draws (the #787
fragment-identity protocol), which is what makes the picture selectable
and therefore editable. Totality is normative: every document `validate`
accepts has a picture, and a drawn element with no document address is a
defect.

| Construct | Drawn as |
|---|---|
| `step` | a node, in document order along the main axis; the act name; a performer badge (runner · principal · agent · peer, with `to=`) |
| `branch` | parallel lanes from a fork bar to a join bar, one lane per `[seq]` |
| `map` | one stacked lane annotated with `over=`, `max-parallel=`, `tolerate=`, the body drawn once inside it |
| `when=` | a labeled edge into the guarded construct, with the skip edge drawn |
| `pivot=` | a marked node; the compensable half before it and the forward-only half after it are distinguished by the theme's two region tokens |
| `deadline=` / `[escalate]` | a clock mark on the construct; rungs as a short ladder beside it — a `[to]` rung as an arrow to its target, a `[notify]` rung as a bell mark that does not move the offer (RULED: WF-23) |
| `by=` / `[bounds]` | the badge; bounds as a small budget mark on agent steps |
| `until` | the body in a frame with ONE back edge, labeled with the exit guard and `attempts=`×`every=` — the worst case is readable without leaving the picture (RULED: WF-18) |
| `attempts=` / `every=` (on a step) | a re-attempt chip on the node — `attempts=N every=D` — so the step's worst case is readable without leaving the picture, by the rationale the `until` row already states (RULED: 1316-b5) |
| `needs=` | an edge from each named sibling to the construct; constructs with no edge between them are drawn side by side, which is what makes the parallelism visible (RULED: WF-20) |
| `flow=` (sub-flow) | a COLLAPSED node marked with the child document's address and its own picture on selection; the child's pivot, if any, marks the parent's picture too (RULED: WF-22) |
| `quorum=` | the offeree badge carrying `K of N` (RULED: WF-21) |
| `calendar=` | a calendar mark on every clock mark in its scope (RULED: WF-24) |

The rules bind topology and marks, never theme: tokens cascade as on any
surface (`ux.md` §5), so a tenant's picture is its own colors and type.

**Overlays on the same picture.** The RUN overlay paints a record onto the
diagram — status per step, elapsed since activation, who holds a pending
step, child-run counts on a `map`, the `[conflict]` on an uncompensatable
step, the iteration count on an `until`, `K of N` on a quorum step, and a
paused or cancelled run marked as such across the whole picture — live via
an SSE feed from `status`, and at the XAP face on the host's existing
`GET /stream` feed (`xsp.md` §4.1 carriage applies), one named frame per
transition carrying the run id and that transition's overlay rows
(RULED: 1316-b4). The #647 discipline applies unchanged: the broadcast is a
CHANGE SIGNAL — run id, node id, status — and anything principal-bearing,
"who holds a pending step" above all, is never broadcast but read from
`status` under the subscriber's own proof. Outside the host, a watcher
subscribes to the journal directly (RULED: 1316-b3). The FLEET overlay
paints a flow
version's runs onto it — where runs stall, cycle time per step, decline
rates at approvals, tolerance consumed on maps (`fleet`'s `[steps …]` rows
for that document, keyed by construct `name=` as the record is, so the node
id joins them as it joins the run overlay's) — so process intelligence
(§1.2) is read on the picture the author drew, not in a separate report.

**The design tool is a #787 studio plane, never a separate application.**
The flow canvas is a surface. Selection-as-context applies: a click resolves
to a construct's document address; drag/drop and the agent emit the SAME
journaled edit commands on the flow document — `flow:add-step`,
`flow:move`, `flow:set` (an attribute), `flow:wrap` (into a `branch` or
`map`), `flow:unwrap`, `flow:remove` — under the ux command discipline: a
command addresses only what it names, every command has an inverse, a
refusal is a value on the canvas. `validate` runs on every edit (an
unresolved act draws red with its refusal; a pre-pivot step without a
compensator draws its warning); `simulate` animates a chosen path; the
design-review gate is propose/approve on the flow document with the
rendered diff of the two pictures. R1 of #787 stands: the studio adds
pointing; nothing is expressible on the canvas that the text form cannot
say, and a no-op round-trip (document → picture → selection → edit that
changes nothing → document) is byte-identical.

**The automations plane is that studio plane, closed (RULED: AA-4).** The #787
studio plane named above is the automations plane of `ux.md` P0-130, and in
this release it is filled only from `composition.md` §3.10's four automation
skeletons, each slot a closed pick-list: the browser never sends a flow
document, the server runs `fill` and then `validate`, and the PEP rechecks the
command. The six `flow:*` canvas commands above are not its commands — the
canvas stays the landing the sequencing paragraph below gives its own go/kill,
deferred to the next release. Before a publish the plane shows this section's
picture with a `simulate` overlay over the skeleton's path table (RULED: AA-6;
ux-136).

**Agent-assisted authoring modes** (all under the dial; edits are
proposals): draft a flow from a prose brief over the composed grammar (X1
enumerates the acts); the decision-tree walk — "which of these acts need an
approval, above what amount? which may an agent perform, under what
budget?" — presenting rendered VARIANTS of the picture, each choice landing
as an edit command; explain a flow in prose from the document; review — a
missing compensator before the pivot, an irreversible act with no approval
floor, a deadline with no ladder, a guard that can never be true against
the `[args]` types; generate fixtures through `simulate`.

**Sequencing and gates.** The picture and both overlays land with the fleet
wave (they are projections of data). The studio plane lands after #787's
framework exit (its studio stream, DP2/DP3) as a named landing with its own
go/kill. Gates: picture totality over the fixture corpus; the no-op
round-trip; studio parity (every canvas edit is one the text form makes);
the variants walk producing a flow that validates. **Registered option,
trigger-gated, not scheduled:** BPMN 2.0 import into the closed vocabulary
where expressible, refusing the rest as values with the register's reason;
trigger = an adopter with a Camunda-class estate.


### §4.18. `until` — bounded repetition (RULED: WF-18)

```cx
[until name="redline" when="$steps/countersign/result/@signed"
       attempts=5 every=3d deadline=30d
  [step name="revise" by=:agent
        [bounds [count 3] [spend 200 currency=USD]]
        [do 'contracts/revise' [doc $args/doc]]]
  [step name="countersign" by=:peer to=peer:acme
        [do 'contracts/countersign' [doc $args/doc] [signed]]]]
```

**Do, then test.** The body runs, THEN `when=` is evaluated — iteration one
always runs, so the guard always reads a recorded result. Guard true ⇒ the
construct is `:done`. Guard false ⇒ wait `every=` (a durable timer; none by
default) and run the body again. `attempts=` is MANDATORY and is the
maximum number of iterations (absent, non-integer or < 1 ⇒ `CXER4952`);
exhausting it with the guard still false is
`:failed reason=:attempts-exhausted` and takes §4.8's path. `deadline=`
bounds the whole construct; `when=` on an `until` is its EXIT guard, not an
activation guard — an `until` that should be skipped entirely is guarded by
the step or branch around it.

Iterations are recorded IN THE PARENT record: each iteration's step entries
carry `iteration=N`, `$steps/<name>` resolves to the latest and
`$steps/<name>[iteration=N]` to an earlier one (§4.4). This is safe
precisely because the repetition is bounded — parent growth is at most
`attempts=` × the body, known from the document. **The boundary with
`map`:** bounded repetition of one body stays in the parent's stream;
unbounded fan-out over a set becomes child runs (§4.12). That is why one is
recorded in place and the other is not.

An `until` body may hold steps, branches and maps; the tree's pivot may sit
inside an `until` only if the `until`'s `attempts=` is 1 — a repeated
irreversible point is two pivots (`CXER4954`), by the same argument that
refuses a pivot inside a `branch` (§4.7).

### §4.19. `needs=` — order as a DAG (RULED: WF-20; WF-16 partial revisit)

`needs="compile-a compile-b"` names PRECEDING SIBLING constructs. The
construct activates when every name it lists is terminal (`:done` or
`:skipped`); constructs whose needs are met activate together. A name may
refer only to a sibling that PRECEDES it in document order, which makes a
cycle unrepresentable rather than merely detectable and keeps the
document's reading order the reader's order; a forward reference, a
non-sibling reference (a name across a `branch`, `map` or `until`
boundary), or an unknown name refuses `CXER4952`. A construct with no
`needs=` keeps the §4.3 default: it waits for its immediate predecessor.

`needs=` carries no file, no content address and no staleness rule — it is
ORDER over named steps, the first half of WF-2's definition of
choreography. WF-16's refusal of `depends-on=` / `inputs=` / `outputs=`
stands whole for FILE and DATA dependency, and "skip if unchanged" remains
`[idempotent]` keyed over input content addresses with #734's hermetic
executor as its landing.

What it buys is the build case (§4.16 flow 3): a DAG that is not
level-structured cannot be written as nested join-all `branch` groups
without waits the work does not require. A `package` step that needs
`compile-c` and both test steps, where the tests do not gate its dependency
on `compile-c`, over-synchronizes under grouping alone. The gate is the
dogfood build flow's wall time, not an opinion (§9).

**A correlated act opens them on its own call (cx-platform-flow#31).** When a
step completes by a correlated act — a peer's acknowledgment, a principal's
approval, an agent's outcome — the `advance` that applies it drives the run
on to rest, as `start` drives a runner step: every construct whose `needs=`
the act met activates on that call, together, never one per later tick. The
courier's empty tick and the work-management acts (`claim`, `release`,
`reassign`) stay one effect per call.

### §4.20. Sub-flows by content address (RULED: WF-22)

```cx
[step name="approval" flow="sha2-256:9e…"
  [args [amount $args/amount] [order $args/order]]]
```

A step carrying `flow=` starts a CHILD RUN of the referenced document,
pinned to that Tier-1 address, in the child's own stream; the child id is a
content address over (parent id, step name) — §4.12's derivation, one field
narrower. The parent step parks; the child's terminal transition is a
correlated act into the parent (§4.6's mechanism, unchanged); child `:done`
⇒ the parent step is `:done` carrying the child run id, and any other child
terminal takes the parent's failure path (§4.8). A `flow=` step carries
`[args …]`, never `[do …]` — they are alternatives (`CXER4952`) — and the
`[args …]` is checked against the referenced document's declaration at
VALIDATION time, because the address is pinned.

The reference resolves at validation: an address that does not resolve, a
reference cycle, or a run tree deeper than 32 refuses `CXER4967`. **The
pivot rule follows the reference:** §4.7 counts pivots over the run TREE,
and a referenced document's tree is part of the parent's — so a reusable
sub-process with no pivot composes into any parent, and two pivots across a
reference refuse `CXER4954` at validation. The pre-pivot compensability
check reaches through the reference likewise, and compensating a `:done`
sub-flow step compensates the child run in reverse. `migrate` treats a
`flow=` change as any other document change: the parent's lineage claim
maps the step, and in-flight children are migrated on their own documents.

Nesting stays refused: `[flow]` inside `[flow]` has no address of its own,
so it could not be pinned, versioned, migrated or reused — which is the
whole point of the reference (§2.3).

**A resumed run's sub-flow step starts a new child (cx-platform-flow#30).**
The child id is the content address over (parent id, step name), plus the
iteration inside an `until` — and, once the run has been RESUMED (`resumed=N`,
§4.8; `retry-now` on an `:incomplete` run, §4.21), plus that count. A sub-flow
step in the re-attempted tail therefore starts a fresh child of the same
document, so a pipeline that failed for a cause since fixed runs again; the
failed child stays terminal as it was, and a run never resumed derives
exactly the ids it always did.

### §4.21. The operator acts — `cancel`, `pause`, `resume`, `skip`, `retry-now` (RULED: WF-19, WF-25)

Five verbs, each an act on the RUN admitted at the PEP against the
OPERATOR's own authority over the run — never the run's recorded basis
(§4.5, X2) — and each a recorded transition carrying `actor=`,
`authority=` and its reason. Being verbs, they are grantable, dialable,
journaled, proposable and projected as agent tools with no further work
(WF-13), and the ops console (#787) is their projection rather than a
feature of its own.

- **`cancel`** appends `:cancelling`; no further construct activates; a
  step already `:running` is NOT killed — there is no cross-process
  cancellation here (`code.md` §10.5.4) and its outcome is recorded when it
  lands — and the run then enters §4.8's compensation from its current
  position, ending `:cancelled`. Steps never reached are `:cancelled`.
  Cancelling a run whose pivot is `:done` is REFUSED (`CXER4966`): past the
  pivot there is no unwinding, and a verb that pretended otherwise would
  make the pivot advisory. Cancelling a run cancels its child runs (map
  children and sub-flows) by the same rule.
- **`pause`** ⇒ `:paused`; no construct activates; an in-flight step's
  outcome is still recorded. **Timers SUSPEND:** each armed deadline's
  REMAINING duration is recorded at pause and re-armed by `resume`, so
  paused time does not count against a deadline, a rung or `stall-after=`.
  Without that rule a pause would be useless to the operator it exists for.
- **`resume`** re-arms the recorded remainders and returns the run to
  `:running`; `CXER4966` if the run is not `:paused`.
- **`skip`** records the named step `:skipped reason=:operator` under the
  operator's actor and authority and activates its successors. It refuses a
  `:done` step, and it refuses a pre-pivot step whose successors include
  the pivot (`CXER4966`) — skipping a step the pivot's compensability
  argument rests on would silently break §4.7.
- **`retry-now`** re-attempts the failed or incomplete tail immediately
  instead of at the next courier tick or `every=` interval. It is not the
  empty `advance` tick, which re-evaluates but does not re-attempt a
  `:failed` step.

Every one of these is visible: a transition in the run's stream, a mark on
the picture (§4.17) and a row in `fleet`. An operator act that is recorded
is strictly better than the alternative it replaces, which is a human doing
the same thing outside the record.

### §4.22. Business calendars — `calendar=` (RULED: WF-24)

`calendar=` names the pinned Tier-1 address of a `[business-calendar …]`
value. In its scope, `deadline=`, `every=`, rung `within=` and
`stall-after=` are measured in calendar-OPEN time: a 4h deadline armed at
15:00 Friday under a 09:00–17:00 Mon–Fri calendar expires at 11:00 Monday.
`calendar=` on `flow` is the document default and is overridable on
`step`, `branch`, `map`, `until` and each rung. The instant is computed
ONCE at activation from the pinned calendar and recorded in the record, so
resolution is deterministic and replays byte-identically. An address that
does not resolve, or that is not a `[business-calendar]`, refuses
`CXER4968` at validation.

**What the fixtures grade (flow-160 … flow-168).** The address resolves
against a `[business-calendar …]` row of the executing environment's ONE
resolver, whose address is its content address exactly as a `flow=`
reference's `[flow …]` row is (§4.1, §4.20); a calendar that `time` itself
refuses (time.md §3.11) refuses `CXER4968` as well, on a construct and on a
rung alike, and `calendar=` on a lane's `[seq]` refuses `CXER4952` (§7)
(flow-160). Each calendar-scoped instant is recorded on the transition that
arms its timer — `deadline-at=` on a construct's activation, `wait-until=`
beside `wait=` on a `:retrying` transition, `rungs-at="K=<instant> …"` on an
offer carrying a ladder — the fold carries it into the record, and the
durable timer is armed AT the recorded instant (flow-161, flow-163, flow-164);
folding the same transitions again gives the same bytes, a later event
re-computes nothing, and `rearm` re-arms at the persisted instant (flow-167).
A `[holiday]` and a `[closure]` each push the instant (flow-162); the
innermost `calendar=` on the path to a construct wins (flow-165); a `map`'s
derived document carries the calendar in the map's scope as its own
`calendar=` (flow-166). flow keeps no clock of its own (RULED: 1358-e), so
the activation instant reaches the runner as data — a start's `opts.at`, an
advance event's `at=` — and a document that names a `calendar=`, started or
advanced without one, refuses `CXER4965` before anything is performed or
appended (flow-168).

**The value and its arithmetic live in `cx-stdlib/time`, not here** — a
named landing in `time.md`, beside the recurrence surface (§3.10) (`[business-calendar tz= [hours day= from=
to=]… [holiday date=…]… [closure from= to=]…]` plus the pure functions that
add an open-time duration to an instant and report the next open instant,
clock-free and fixture-reproducible like the recurrence surface of §3.10).
`time` owns duration and calendar arithmetic and `sched` composes it rather
than reimplementing it; a choreography module carrying date logic would be
the third place in the tree that knows what a holiday is.

### §4.23. The standalone runner — `cx flow serve` (RULED: WF-28)

`cx flow serve RUNNER.cx` is a long-running process holding ONE journal and
running the same `advance` law as the other two runners. It exists so that
nothing which needs liveness needs a XAP deployment: a make replacement and
a CI/CD pipeline get timers, bindings and couriers without adopting the XAP
model.

```cx
[runner name="ci"
  [journal url="file:///var/lib/cx/flow"]
  [docs url="file://./flows"]
  [env 'ci-acts.cx']
  [store url="file:///var/lib/cx/flow/store"]
  [ingress bind="127.0.0.1:8730"]
  [on kind=webhook path="/gh/push" start="sha2-256:9e…" as=principal:did:key:z6Mk…]
  [on kind=schedule every=1d at="02:00" start="sha2-256:b4…" as=principal:did:key:z6Mk…]
  [on kind=file glob=".cx/inbox/*.json" start="sha2-256:c1…" as=principal:did:key:z6Mk…]
  [courier every=30s]]
```

**The `[on …]` rows are the ONE row shape and the ONE kind vocabulary of
§4.24** (RULED: WF-29), which is what lets a flow move between faces without
an edit. Each face declares which kinds it serves and claims no others: the standalone runner serves four (RULED: WF-36) and the deployment host three — `schedule`, `intent`, `webhook` (RULED: XAP-1a).
The `[runner]` document says which journal, which DOCUMENT SOURCE (`[docs
…]` — `start=` is a Tier-1 address, and this is where its bytes are fetched
and verified against it, RULED: WF-30), which resolver (`[env …]` names the
module tree `cx flow run --env` already resolves acts through, §4.1), where
the ingress binds (never a bare port, so a runner never listens more widely
than it was told to), and how often the courier ticks. The ingress is SERIAL
with the courier (RULED: 1411-a): its handler runs only while it holds the
program's evaluator turn, which the loop yields inside its sleep between
ticks — a delivery is answered during the runner's sleep, never interleaved
with a tick's own evaluation (`http.md` serve `opts.serial`). It is a document with
a Tier-1 address like any other, so a binding set is reviewable, versionable
and addressable.

**`[courier every=D]` is `:fixed-delay` — sched's own default (RULED:
WF-28a).** The next turn begins `D` after the previous turn's work RETURNS, so
the real period is `work + D` and turns are never queued to catch up: a
runner's advertised cadence is a FLOOR, not a rate. That is what `sched.md`
§2.2 already specifies as the default for `every`, so the runner implements the
language's documented cadence rather than a second one of its own. A caller
that gave `--for` reads the turns it got as `ticks=` — a BUDGET, `--for` over
`every=`, not a measurement — and the wall time they took as `elapsed-ms=`
beside it (`misc/cli.md`), which is the field any claim about the period is
written against.

**The courier ticks exactly `rearm`'s pending `[sched-intent …]` fold plus
the runs started in this process since boot (RULED: WF-32)** — which is
exactly the set a tick can help, because a run parked on an offered step
advances on a CORRELATED ACT arriving at the ingress, never on a tick. It
does NOT enumerate through `fleet`: that would put the `live` pack between
a make replacement and its build (§4.12a refuses `CXER4964` without it).

A malformed `[runner]` document refuses `CXER4965` (RULED: WF-33) — it is
the invocation's input, which is the class that code already names.

**`[store url=…]` is OPTIONAL, and REQUIRED when `[env …]` loads a feature
package (RULED: #728 CK-3).** A feature's projected command defs (§4.1) call
its `apply` with a store — the slot the XAP host fills with the deployment
store — so a runner whose module tree carries a feature package and no
`[store]` row refuses `CXER4965` at boot, naming the package. A runner whose
`[env]` is hand-authored defs needs none. The row is a plain attribute row
like `[journal]`; the runner document stays open to it. When `[env]` loads
more than one feature package, the runner narrows each feature's projected
defs to that feature's bound hosts exactly as the XAP host narrows `apply`
(distribution spec §6.3 step 4, RULED: #728 CK-10) — one rule, both faces.

**`[authz principal=…]` is OPTIONAL** (RULED: HOST-4; case `SERVE PEP`,
`flow_host.cx`). It names the chain the standalone runner acts under —
the runner's own counterpart of the deployment host's runtime authority
store (X2) — so that a feature verb is decided the SAME way on both faces:
present, `cx flow serve` opens that chain and hands it in as `opts.authz`
exactly as the host hands `flow-perform` its runtime's, and a step is
admitted only where its actor could have emitted the act directly, on
either face (§4.5, RULED: 1265-WF-40b). A `[runner]` document naming no
`[authz]` row behaves exactly as before — `opts.authz` stays unset, and only
a command that DECLARES `[requires]`, or a feature verb performed by an
actor that is not itself a principal, is affected.

**The row SEEDS the opened store with the named principal as an explicit
root grant** (RULED: HOST-4's Letter 33 note; case `SERVE PEP ROOT`,
`flow_host.cx`) — a self-issued, principal-rooted delegation recording
the document's own statement of who the runner acts as, so that a feature
verb the root may call runs under `cx flow serve` and under the deployment
host with the same transitions, exactly as an ungranted binder still refuses
`CXER4700` on both. The root grant itself names no capability; the row's
`capabilities=` are seeded beside it as a second delegation, from and to the
same principal and carrying exactly those capabilities, so a binding row whose
`authority=cap:…` names that delegation runs a `[requires]` step to `:done` on
both faces (§4.24) and a row that seeds no capability leaves the same step
refused `CXER4700` (RULED: SEED-1; `real/flow_host.cx`'s
`case-seed-granted`, `case-seed-ungranted`); a feature's own dial issues
whatever further capability-bearing delegations attenuate from this root.

**What the runner holds, and what it does not.** It holds the `flow`
capability to append transitions and nothing else: §4.5's courier rule is
unchanged, and the RUN's recorded basis — never the runner's, and never a
binding row's — is the attribution on every transition it appends, at the
courier and at the boot `rearm` alike (RULED: 1265-WF-40); and every step is
ADMITTED at the PEP against that basis before it is performed — bus-side, per
§4.5 (RULED: 1265-WF-40b). It has no tenants, no surfaces, no cascade and no
composed grammar. Its ingress accepts two things and no third — binding
deliveries its own `[on …]` rows declare, and correlated acts
(`[act run= step= …]`, the shape `advance` already takes), which is what
lets a `:principal` or `:peer` step complete against a runner that has no UX
face of its own. A UI over it is the host's or the adopter's. The reserved act path `/.cx/flow/act` carries the operator acts of §4.21 as well as correlated acts — `[cancel|pause|resume|skip|retry-now|resolve run= actor= authority= …]`, each one call of the module verb of that name under the act's own actor and authority, answered with the record that verb answers (flow-130 … flow-149).

**One law, N runners — and the gate is against the runners that EXIST**
(RULED: WF-28b). The same flow and the same acts MUST produce
byte-identical transitions under `cx flow run` and under `cx flow serve`;
the fixture pair comparing the two journals is normative (§11). Two loops
that can drift are two products, and the claim that a flow scales from a
checkout upward rests on their being one.

**The XAP host embeds this runner** (RULED: WF-28b, XAP-1a, XAP-1b). Its bindings are the deployment document's rows (`xap_feature_distribution_market.md` §6.3.1); its courier is a `sched` `every=` cadence armed with `mode: :fixed-delay` on the fiber that ran `rearm`, ticking exactly the WF-32 set, and the host's serving loop is that fiber's safepoint (`sched.md` §2.6, RULED: 1358-a); a delivery that arrives on a reactor thread is posted to that fiber and performed there, so the host is serial with its courier as this runner is (RULED: 1411-a). Its gate is this section's, extended: the host and `cx flow serve` produce byte-identical transitions for the same flow and the same admitted acts, over a kind both serve.

**The runner's signing key and connector credentials are read through a
handle, never from the `[runner]` document** (cx-platform-secrets#2; `secrets.md`
§3, §5). A runner that signs its anchors names them in one row, one grammar on
both faces — a `[runner]` document's child and a deployment document's root row:

```cx
[snapshots every=64 key='handle:ops/runner-key']
```

`every=` is the anchoring interval (`opts.snapshot-every`, §4.11) and `key=` the
signing key's **handle** (`opts.snapshot-key`). The handle resolves through the
keystore the face opens from its `[runtime [secrets [provider …]] [authz …]]`
block — the deployment's own block on the XAP host, the same block as a
`[runner]` child under `cx flow serve` — in the SERVED profile, its audit
records on the runner's journal; the face hands the run `opts.keystore` beside
the handle. At each anchor flow resolves the key through the ONE seam for the
consumer module `cx-platform/flow` (the `[authz]` block grants that module
`secrets:resolve` over the handle), the journal consumes it at the signing point
(`journal.md` §4.8) and no snapshot, err or log carries it. A key VALUE in
`opts.snapshot-key`, or a handle with no `opts.keystore`, refuses `CXER4965`
before anything is read or written (`flow-222`): the opts path is retired. A
`[snapshots]` row with no `[runtime [secrets …]]` block refuses at boot.
Connector credentials take the same seam through the host's keystore
(`connector.md` §4.2 step 3, `secrets-015`, `xap-dist-081`). Signing changes
no transition: the `[flow-snapshot …]` anchors are not transitions, so the
one-law pair stays byte-identical whether a face signs or not.

### §4.24. The binding vocabulary — one row shape, five kinds (RULED: WF-29)

A binding is ONE row shape wherever it lives — an ALL-ATTRIBUTE row whose
`kind=` names which of the five it is (RULED: WF-35). A leading bareword
kind does NOT work and the spec's earlier examples were wrong: `cx` ends an
element's attributes at the first content token, so `[on webhook path=…]`
parses as one text node with NO attributes and round-trips through
`cx:emit` unchanged — a row that reads as working, is inert, and is red
nowhere. `validate` checks `kind=` against the five below and THEN that
kind's required attributes, so a misspelled `glob=` answers "kind `file`
requires `glob=`" instead of shrugging at a row it cannot classify:

```cx
[on kind=schedule every=1d at="02:00" start="sha2-256:b4…" as=principal:did:key:z6Mk…]
```

`start=` is the flow's Tier-1 address; `as=` is the binder, whose own act
the start is admitted as (§4.9, X2). The kinds are closed, and each FACE
declares which it serves — a face claims no kind it does not run:

| Kind | The event, and where it lives | Attributes | `cx flow serve` | XAP host |
|---|---|---|---|---|
| `schedule` | a durable `sched` timer | `every=`, `at=` — or `cron=` | yes | yes (RULED: XAP-1a); `cron=` serve only |
| `intent` | a committed intent — a `fabric` subscription or a journal consumer | `intent=`; optional `act=` (RULED: AA-2) | yes | yes (RULED: XAP-1a) |
| `fold` | a `live` `observe` adapter on a fold transition; needs the `live` pack | `fold=` | **named landing** (RULED: WF-36) | named landing |
| `webhook` | an HTTP delivery — to the runner's ingress, or to a host surface | `path=` | yes | yes (RULED: XAP-1a) |
| `file` | a path appearing or changing | `glob=` | yes | **refused** |

`file` is refused on the deployment face rather than left unimplemented: a
deployment has no filesystem to watch, and a hosted flow that must react to
a file is fed by a runner or an adapter that does.

**`cx flow serve` serves FOUR of the five today (RULED: WF-36)** —
`schedule`, `intent`, `webhook`, `file`. A `fold` binding refuses
`CXER4965` naming its landing: `live:observe` needs a quoted planar
comprehension and a `$bind` map of open source handles, `live:materialize`
needs the same to re-attach, there is no open-by-name, and the `[runner]`
document carries no store handle. Putting the comprehension in the runner
document would be computation inside choreography, which §4.25 refuses for
binding rows. A refusal that names its landing is a complete surface; a
`fold` row that parsed and silently never fired would be the partial one.

**The XAP host serves THREE of the five (RULED: XAP-1a)** — `schedule`, `intent`, `webhook`; `fold` refuses at boot naming its landing, as under `cx flow serve`, and `file` refuses naming the reason. On the deployment face `intent=` names a stream of the deployment's journal, and a committed act's fields are the event's payload: `[do 'ns/verb' [f v]…]` starts with `[args [f v]…]` — a fixed reading, not a mapping language (§4.25).

**`act=` selects which committed acts start a run (RULED: AA-2).** An `intent`
row may carry `act='ns/verb'` — the entry's qualified intent name, the same
string the do-form carries (KIT-2) — and then only a committed entry of that
name starts a run; every other entry on the stream starts none. A row without
`act=` is unchanged. It is a selection, not a mapping: the payload still lands
as `[args …]` verbatim, the nonce is still the entry's `stream` + `seq`, the
value test ("changed to done") stays a `when=` guard over `$args` (§4.4), and
§4.25 is unchanged. Both faces serve it (flow-186; `real/flow_serve.cx`'s
`case-act-select`, `real/flow_host.cx`'s `case-host-act-select`).

**`authority=cap:…` names the run's basis (RULED: SEED-1).** A row may carry
`authority=` naming the `cap:` address of a delegation, and the run's recorded
authority is then that address rather than the `as=` binder, so a `[requires]`
step is decided against it (§4.5) — on both faces against the delegation the
`[authz principal=… capabilities=…]` row seeds beside the root grant (§4.23),
a row without `authority=` is unchanged, and any other value refuses
`CXER4965` (`real/flow_host.cx`'s `case-seed-granted`, `case-seed-ungranted`).

**`cron=` is the calendar form of `schedule` (cx-platform-flow#19).** A row
may carry `cron="0 2 * * 1-5"` (time.md's cron grammar, UTC) INSTEAD of
`every=`/`at=` — both is the caller's fault (`CXER4965`). The nonce is still
the occurrence instant (§4.25): the most recent cron occurrence at or before
the tick, so one occurrence is one run however many ticks see it, and a
runner that was down starts the latest missed occurrence on boot, as an
`every=` row does. `cx flow serve` serves it; the XAP host refuses a `cron=`
row at boot naming its landing until it serves it too.

**A schedule's payload is its occurrence (cx-platform-flow#25).** The event
a `schedule` row starts a run with carries one fact, the occurrence instant,
and §4.25 delivers it rather than mapping it: when the flow's own `[args …]`
declaration names an `occurrence` argument, the run starts with
`[args [occurrence "2026-10-07T02:00:00Z"]]` — the instant as RFC 3339 text
in UTC, milliseconds written only when non-zero — so a nightly job declares
`[args [occurrence::string]]` and its steps read which night they work on
from `$args/occurrence`. A flow that declares no `occurrence` argument starts
with the empty `[args]`, as before; one whose declaration requires any other
argument is refused `CXER4965` at `start` — and the runner SAYS so at `warn`
on its log sink before the start, naming the binding's `start=`, the
arguments the flow requires that the payload does not carry, and this rule,
so a schedule binding that starts nothing is never silent. Both faces, on
`every=` and `cron=` alike.

**`queue` is not a sixth kind.** A queue delivery is `intent` over a
`fabric` subscription; a second spelling of one mechanism is what the
refusals register exists to prevent.

Marking matters here, and the marking is the ruling's own correction: a kind
marked *named landing* claims nothing built. The shape is fixed ONCE so that
the face which later serves a kind adopts this row rather than inventing
one — which is exactly what the earlier, unmarked §4.9 sentence caused when
it was read as a shipped fact.

### §4.25. The binding → `start` contract (RULED: WF-31)

A binding calls `start`. Four of that call's inputs land verbatim in the
`:started` transition, so they are ruled here rather than left to a runner's
convention — a convention chosen per implementation would make the §4.23
one-law gate unbuildable.

**The nonce is the CONTENT ADDRESS OF THE EVENT that started the run.** One
rule, five instantiations. It resolves what looks like a conflict between
§4.9 ("a periodic process is one run per period, never a run that never
ends" — so a schedule's nonce must VARY) and §2.2 ("the record IS the
durable step-dedup; redelivery ⇒ one effect" — so a webhook's must be
CONTENT-DERIVED). Both are the same rule once the nonce is keyed to the
event's own identity:

| Kind | The event, and therefore the nonce |
|---|---|
| `schedule` | the occurrence instant — a new period is a new event; a re-fire of the same occurrence is not |
| `webhook` | the delivery's content address — a redelivered payload starts no second run |
| `intent` | the committed intent's `stream` + `seq` |
| `fold` | the fold position |
| `file` | the file's content address — the same bytes reappearing start nothing, changed bytes are a new event |

**`[args …]` is the EVENT'S PAYLOAD**, checked against the flow's `[args …]`
declaration at start (`CXER4965` when it does not fit). **There is no
mapping language in a binding row.** A payload that needs reshaping is
reshaped by a `:runner` step calling a pure transform — §2.3's register
requires that, since a mapping expression in a binding row is computation
inside choreography, and the register refuses computation in choreography
wherever it appears.

**`authority=`** is the basis of the `as=` binder, whose own act the start
is (§4.9, X2); the runner contributes none (§4.5). **`stream=`** defaults to
the run id (RULED: 1265-PB-3) — the run id already begins `flow:`, so
nothing prepends to it, and a run that should live in its subject's
aggregate stream says so with `opts.stream` exactly as under any other
runner.

The consequence worth stating: a webhook redelivered three times yields ONE
run and ONE effect per step, and a daily schedule yields one run per day —
from the same rule, with no per-kind special case and no dedup machinery
beyond the record that §2.2 already makes the dedup.

### §4.26. Hermetic steps — the CI/CD profile (cx-private#734)

CI/CD is a **profile** over this module and the platform set, not a new
engine: a pipeline is a `[flow …]` document, its stages are steps, its gates
are the approval and pivot machinery already here, and its triggers are the
§4.24 bindings. What the profile adds is the one thing no step had: a step
whose **identity** makes it reusable — run once, served from the cache every
time after, sound because the step cannot see anything it did not declare —
and an **attestation** that says what produced an artifact, from what, under
whose authority. Two verbs carry it: `[$flow:hermetic-identity step opts]`
and `[$flow:hermetic-run step opts]`.

**The step.** A `[hermetic-step …]` element declares everything the step
may touch:

```
[hermetic-step name="compile"
  [program path="ci/compile.cx"]          ; the CX program the step runs
  [input path="src/main.cx"] [input path="src/lib.cx"]
  [output path="out/main.cxd"]
  [grant net="registry.example:443"]      ; effectful steps only — below
  effectful=false]
```

Paths are relative to `opts.root` (inputs, the program) and to the step's
work directory (outputs); an absolute path, a `..` segment, or a name
declared twice is the caller's fault (`CXER4965`). The program is itself an
input.

**Hermeticity is enforced, not trusted.** The v0.18 executor is `:cx`: the
program runs in a FRESH `cx` process whose working directory holds exactly
the declared inputs, copied by content, and whose grants are exactly
`--allow-read` and `--allow-write` of that directory — no network, no clock,
no environment, no randomness, no subprocess. A read of anything undeclared,
a dial, a spawn is the capability model's own refusal at the effect point
(`CXER0271`), not a convention the step author keeps. A spawned toolchain
escapes the capability model, which is why the subprocess grant is never a
hermetic step's: OS-level sandbox backends (a container, a microVM) are the
pluggable rows of `opts.executor` after v0.18, and any value but `:cx` is
refused by name today (`CXER4965`).

**A corpus step** (cx-private#734, the dogfood exit). In place of its
`[program path=]` a step may declare `[corpus path="conformance/x.cxd"]` — a
conformance corpus, itself an input — and the executor grades it with
`cx corpus --quiet --ceiling=read=<work> write=<work> <work>/<path>`
(cx-core-code `cli.md` §3.11): every case's `grant=` is narrowed to the work
directory, so a case that reads, dials or spawns past what the step declared
fails at its effect point (`CXER0271`) and the step answers `:failed`
`reason=:exit` with the grader's report as `[stdout …]`. An effectful corpus
step's `[grant …]` rows widen the ceiling in the grant-spec spelling (`env` is
unscoped there). A step declares exactly one `[program]` or `[corpus]`
(`CXER4965`). A corpus step usually declares no outputs — it is a
verification — and a step with no outputs is cached like any other: its index
entry with no `[output]` rows is a hit. The proof-of-profile is this: a
repository's conformance corpus, one corpus step per file, re-graded only
where a file or the `cx` changed.

**Effectful steps.** A step that must reach the world declares
`effectful=true` and its `[grant …]` rows (`net=`, `env=`, `clock`,
`random`, `subprocess`). An effectful step always runs and is never
cached; a `[grant …]` on a step that does not declare `effectful=true` is
refused (`CXER4965`) — a cached step may not depend on the world.

**Identity.** `step:` + the content address of
`[step-identity [step …] [input path= addr=]… [executor kind=:cx cx=…]]`:
the step document, every input's content address in path order, and the
`cx` build that runs it (`cx --version`'s first line). A changed input byte,
a changed step, a changed `cx` is a different identity; nothing else is.

**The cache.** `opts.cache` is a directory: `objects/` holds every output by
its content address, `index/` maps an identity to its outputs. A hermetic
step whose identity is indexed, with every output object present, is
**not executed**: its outputs are restored from `objects/` and the result
says `cached=true`. Otherwise it runs, and on success its outputs are stored
and indexed. An effectful step never reads or writes the index.

**The result.** `hermetic-run` answers `[hermetic-result status= cached=
identity= …]` — the failure channel is the status, never a partial
artifact: `:done` when the program exited 0 and the work directory holds
every declared output and nothing else new; `:failed` with
`reason=:exit` (and the program's exit code and stderr), `:output-missing`
or `:output-undeclared` (naming the paths) otherwise. A failed step stores
and indexes nothing. On `:done` the outputs are copied to `opts.out`.

**The attestation.** Every result carries
`[attestation step= identity= executor=:cx cx= cached= status=
[input path= addr=]… [output path= addr=]…]` — what produced each output
(the step and its identity), from what (every input by content address),
under which executor and `cx`. A caller that journals it — actor-stamped,
`[$journal:append]` into the pipeline's stream — has the provenance record:
the journal's hash chain is the ledger, and an artifact promoted from one
environment to the next is the same content address under a new signed
entry.

**A pipeline stage is a step** (cx-private#734 slice 4). A CI pipeline is a
`[flow …]` document whose stages are ordinary steps. A stage's act is a command
def that calls `hermetic-run`. Its `[hermetic-result …]`, attestation included,
is the step's recorded result, so the run's journal is the provenance ledger
with no second mechanism. A later run over unchanged inputs is served from the
cache, and the gates, approvals, retries and compensation are the runner's
own (flow-203).

**The signed attestation** (cx-private#734 slice 2). The signer is
`{did: <did:key:…>, key: <the Ed25519 private key>}`:
- `opts.signer` on `hermetic-run` signs every attestation it answers.
- `[$flow:attestation-sign att signer]` signs one the caller holds.
- The signer's key must control its DID. That is checked before anything runs
  or is signed, and a signer that fails it is refused `CXER4965`.

The signature is the vc tier's, as a step-ack's is (§4.12b):
`[signature suite=ed25519 by=<did> 'z<base58btc>']`. It is Ed25519 over the
canonical bytes of the attestation without its signature: the six attributes,
then every child but the signature, exactly as written. So an attestation
altered anywhere after signing (an output's address, a status, the identity) no
longer verifies.

`[$flow:attestation-verify att opts]` is the check a consumer runs before it
trusts an artifact. It answers `[attestation-check verified=true by= identity=]`,
or `verified=false` with a reason:

| reason | when |
|---|---|
| `:unsigned` | the attestation carries no signature |
| `:malformed` | more than one signature, or a signature that is not base58btc |
| `:suite` | the suite is not `ed25519` |
| `:signature` | the signature does not verify under the DID's own key: the attestation was tampered with, or another key signed it |
| `:untrusted` | the signature verifies, and `opts.trust` (a sequence of DIDs) does not name its signer |

A failed check is the answer, not an error: the attestation is data that a
consumer reasons over.

**Promotion** (cx-private#734 slice 3). An artifact moves through environments
(dev → staging → release) as a pointer, never a copy. The artifact is a content
address and stays immutable. Its stream in the journal, `promote:<name>`, is the
ledger of where it has been.

- `[$flow:promote journal [artifact name= addr=] opts]` moves the artifact into
  `opts.to`. It appends one actor-stamped `[promoted name= addr= env= from=?
  attestation= signer=]` under the stream's compare-and-swap, so two promoters
  of one artifact cannot both move it from the same state. `attestation=` is the
  attestation's content address and `signer=` its DID. It answers
  `[promotion name= env= addr= seq=]`.
- A promotion is admitted only on `opts.attestation`: a signed attestation that
  verifies (with `opts.trust` honoured) and names the artifact's address among
  its outputs.
- When `opts.from` names the environment the artifact leaves, the promotion is
  admitted only for the address currently there.
- `opts.actor` and `opts.authority` are required: the record names who
  approved the move.
- `[$flow:rollback journal name env addr opts]` moves an environment's pointer
  back to an address that was promoted to it before, as one more
  `[promoted … rollback=true]`. The history is never rewritten.
- `[$flow:promotion-status journal name]` answers `[promotion-status name=
  moves= [env name= addr=]…]`: where each environment points now.
- Each refusal is `CXER4965`, naming what is missing: no attestation, one that
  does not verify (with its reason), one that attests to another address, an
  artifact that is not at `from`, a rollback to an address the environment never
  held.

### §4.27. Pipelines and jobs — the E/T/L vocabulary (cx-platform-flow#19)

An integration is **extractors** (E: an API, a database, a CSV, an FTP drop),
**transforms** (T: cx over schema-validated documents) and **loaders** (L: one
destination or several), glued by a **pipeline**; a **job** runs one or more
pipelines and composes them (owner, 2026-10-07, cx-platform-reference#7). Both
RUN as `[flow …]` documents — the runner, the journal, resume, retry, the
operator acts and the bindings are this module's, unchanged — and both are
DECLARED by a document of their own that names a flow by its Tier-1 address
and says what role each of its steps plays. The declaration is data about a
flow, not choreography: §2.3's closed vocabulary does not grow, and a flow
runs the same whether or not anything declares it.

```
[pipeline name="orders" flow="sha2-256:9e…"
  [extract step="fetch"]
  [transform step="normalize" in="sha2-256:9f…" out="sha2-256:41…"]
  [load step="to-store"] [load step="to-file"]
  [park step="park"]]

[job name="nightly" flow="sha2-256:c2…"
  [run step="orders" pipeline="sha2-256:…"] [run step="customers" pipeline="sha2-256:…"]
  [run step="join" pipeline="sha2-256:…"]]
```

**`[$flow:pipeline-check $pipeline $flow $env]`** answers `[pipeline-ok …]`
or refuses `CXER4965` naming every defect: `flow=` is not the content
address of `$flow` (`$flow` must also pass `validate`); a named step does not
exist; an `[extract]`, `[load]` or `[park]` step is not a `[do …]` step (they
are effects — the extractor and the loaders are acts, the park is the
dead-letter publish that `fabric.md` §9.2 later puts back); a `[transform]`
step is neither a `[compute …]` step (a transform is pure) nor a `[do …]` step
whose act declares `[idempotent]`; a transform's `in=` or
`out=` is not a content address (the schemas the T is validated against are
named on the declaration). A pipeline declares at least one extract and one
load, any number of transforms, at most one park.

**A transform over content addresses is an idempotent act (cx-platform-flow#27).**
A `[compute …]` step reads only the run record (§4.4a), so a batch whose rows
must stay OUT of the record — the extract puts the bytes in the store and
records their address and count — cannot declare its T as one. Such a T is a
`[do …]` step whose act reads its inputs by the addresses the record holds and
answers the address of what it wrote, and its def declares `[idempotent]`: re-run
on the same input addresses it answers the same output address, which is what
a transform's replay and a resumed run need. `pipeline-check` admits a
`[transform]` on that step (its resolver row carries `idempotent=true`, §4.1)
and refuses one on an act that declares none, naming why; `in=`/`out=` name
the schemas as before. The act is journaled like any act — the record shows
what it read and wrote by address.

**A pipeline a job composes carries no pivot of its own.** §4.20 counts
pivots over the run TREE, so two pipelines that each pivot on their load
cannot sit under one job: a composed pipeline's loaders are compensable (an
idempotent upsert whose compensator removes what it landed), and its
extractor declares the no-op compensation a read has; the job places its one
pivot, if any, itself. A pipeline run alone may pivot on its load.

**A load or an extract may name its stream (cx-platform-flow#33; cx-private#1987,
RULED: 1987-q1a).** `[load step=… stream=T]` and `[extract step=… stream=T]`
bind the act to the fabric stream it publishes to or reads; the attribute is
data about the flow, nothing more. The executing environment reads each named
stream with `$fabric:declared` (`fabric.md` §9.3) and hands it in as a
`[stream name=T schema= [version n= schema=]*]` row of the `$env` resolver,
beside the `[act …]` rows (§4.1); the schema texts resolve through the runtime
registry (`schema.md` §13.3). `pipeline-check` then decides, for each
`[load stream=T]` with the pipeline's published schema (the last transform's
`out=`, else the extract's `out=`):

1. `out=` is a version `T` recorded → passes (the stream already accepted that
   transition, an authored claim included);
2. else `[$cx:schema-compat T.schema out=]` (`cx.md` §2.2) is `identical` or
   `derivable` → passes (the run's first `declare` records the next version
   before its first publish);
3. else `CXER4965`, one row per `[missing-rule]` of the report, prefixed
   `load step=S stream=T: out= …` and naming the class, the type and the field.

An `[extract stream=T]` with its `in=` (its own, else the first transform's)
passes when `in=` is a recorded version of `T` or `T.schema → in=` is identical
or derivable — the consumer upgraded first — and is refused the same way
otherwise. A `stream=` with no `[stream]` row in the resolver is a defect
(`stream=T is not declared in the environment`). A declaration with no
`stream=` is checked exactly as before. An `[extract stream=T group=G]` names
the consumer group `G` the extract reads `T` as; the catalog lists it on `T`'s
row (§4.30.1). `group=` without `stream=` refuses (`CXER4965`): a consumer group
reads a stream. `job-check` is unchanged: a `[run]`'s
pipeline is caught when its declaration is checked.

**`[$flow:job-check $job $flow $env]`** answers `[job-ok …]` or refuses
`CXER4965`: `flow=` is not `$flow`'s address; a `[run step=]` names a step
that does not exist or is not a sub-flow step (`flow=`, §4.20); a `[run]`
whose `pipeline=` names a declaration does not say the same flow the step
starts is caught when that declaration is checked against the child. A job's
composition is the vocabulary already here — `needs=` for sequence and join,
`[map]` for fan-out over a set — so a job adds no composition word.

**`[$flow:job-readout $journal $run-id $job $pipelines $opts]`** (`opts.stream` as for
`status`) reads a job run's
record and the child run each `[run …]` step started: one
`[pipeline step= run= status=]` per run row — `run=` the child id the
parent's step row carries — each carrying `[stage step= role= status=]` for
the child's steps, roles from the `$pipelines` declaration whose name the
`[run pipeline=]` address resolves to, and the job run's own status. A
`[run step=]` that sits inside a `[map]` (the job's fan-out) is read in each
map item's child run, never the job run's own record: the readout walks every
claimed item of the map by its derived child id (§4.12) and answers one
`[pipeline step= map= item= run= status=]` row per item whose run holds the
step, `item=` counting from 1 (cx-platform-flow#24). What the
operator restarts is the record; `retry-now` and `resume` (§4.21) act on it
unchanged.

**The result-row convention (cx-private#1989).** An extractor's or a loader's result element MAY
carry `rows=` (the records it read or landed) and `bytes=` (the bytes it moved); the integration
record's `runs` (§4.30) reads exactly those two attributes off the `[extract]` and `[load]` steps'
recorded results, never a count it computes, and a result without them reads `—`, not zero. An act
whose result carries them says so on its resolver row, `[act … rows=true]`; `integration-check`
reports an `[extract]`/`[load]` step whose act's row does not as `:volume-unobservable`, a finding.

### §4.28. Infrastructure as code — the resource contract, plan, apply, drift (cx-private#735; RULED: STREAM-1)

**The sentence that rules: desired infrastructure is a canonical document,
observed infrastructure is a journal fold, the plan is their semantic diff
projected through declared resource contracts, and apply is that plan run as
one compensated effect sequence whose every step is journaled per resource.**
Infrastructure-as-code is the third profile over the platform set (after the
integration track, #728, and CI/CD, §4.26). It adds no engine: state is
`journal` (one stream per resource), the plan is a canonical artifact
(`cx:hash`-addressed, signable through §4.26's `attestation-sign`), drift is
the live ladder's `snapshot-diff` rung over what the provider reads back, and
provider transport is whatever the caller's provider closures call (a
connector, #728). The one new component is the **resource contract**: where
per-type update semantics live, as data.

**The resource contract.** One `[resource-type …]` per type a provider
manages, the set handed to every verb as one `[contracts …]` element:

```
[resource-type name="mock/network" identity=id
  [field name=cidr update=replace]          ; a change forces delete + create
  [field name=region update=immutable]      ; a change is refused at plan
  [field name=label]                        ; update=in-place, the default
  [field name=id computed=true]             ; provider-assigned: never desired, never drift
  [field name=status computed=true]
  [field name=token secret=true]            ; sealed in state; rotation purges history
  [ready field=status is=active attempts=5] ; created ≠ usable: read until it holds
  [gone attempts=5]]                        ; delete ≠ gone: read until absent (the finalizer wait)
```

`name=` is `<provider>/<type>`; `identity=` names the computed field the
provider assigns, the seam the declared name maps to (the journal stream key
is the DECLARED name, so a replaced resource keeps its history under a new
provider id). The field set is closed: a desired resource carrying a field
its contract does not declare, or a computed one, is the caller's fault.
`update=` is `in-place` (default), `replace` or `immutable`. A type whose
behavior cannot be declared (multi-step update choreography, eventual
consistency the two waits do not capture) keeps the same contract and adds a
`plan:` closure to its provider entry (below): it receives the resource's
desired and observed elements and returns that resource's `[step …]` rows,
which the plan checks against the contract's field set. The declarative form
is the default, never the only citizen — the escape hatch is load-bearing,
because the irregular remainder is where hand-written providers carry their
knowledge.

**The stack.** Desired state is `[stack name=S [resource type=T name=N
field=value… [depends-on N2]*]*]`. A field value `ref:<resource>.<field>`
reads another resource's field (its computed id, above all) and implies a
dependency on it. Dependencies form a DAG; a cycle, an unknown name, or a
duplicate name is the caller's fault.

**State is the journal.** Resource `N` of stack `S` is the stream `iac:S/N`;
each applied step appends `[iac-applied op= resource= type= [state …]]`
(`op` ∈ `create update replace delete compensate`), and the fold is the last
`[state]` (absent after a delete). History, attribution, replay and
verification are the journal's. Concurrency is the journal's CAS: the plan
records each stream's head position, apply appends with `expect-pos`, and a
stream that moved since the plan refuses `CXER1114` before any effect runs —
no external lock.

| Verb | Purity | Answer |
|---|---|---|
| `[$flow:iac-state $journal $stack]` | impure (read) | `[observed stack= [resource type= name= pos= field=…]*]` — the fold of every `iac:<stack>/*` stream |
| `[$flow:iac-plan $contracts $desired $observed $opts?]` | pure | `[plan stack= desired=<hash> observed=<hash> [step n= op= resource= type= [set field= from= to=]*]*]`; refuses `CXER4965` naming every defect |
| `[$flow:iac-apply $plan $contracts $provider $journal $attribution $opts?]` | impure | `[apply-report status=applied\|compensated\|refused …]`; `opts.desired` is the stack the plan was made from (checked against its `desired=` hash), from which secret values are read |
| `[$flow:iac-drift $contracts $observed $live]` | pure | `[drift rung=snapshot-diff stack= [changed resource= field= recorded= live=]* [missing resource=]* [unmanaged resource=]*]` |
| `[$flow:iac-read $contracts $provider $observed]` | impure (provider read) | `[live stack= [resource …]*]` — what the provider reads back for every recorded resource |

**The plan.** For each declared resource absent from the observed state, a
`create`; for each present, the field-level diff of its declared
(non-computed) fields after resolving refs against observed state: no
difference is no step, a difference on an `update=replace` field is one
`replace`, otherwise one `update` carrying exactly the changed fields; a
difference on an `immutable` field refuses. Every observed resource the
stack no longer declares is a `delete`. Steps are ordered: creates,
replaces and updates in dependency order (a resource after everything it
depends on), then deletes in reverse dependency order; ties break by name,
so the plan is a pure function of its three inputs. A ref to a resource
the same plan creates resolves at apply, and its `[set]` row says `to=ref:…`.
`opts.policy` is a map of named closures `($resource) → bool`, each run over
every desired resource: the policy language IS cx over the canonical
document, and a resource a rule answers false for refuses naming the rule
and the resource. The plan carries the hashes of the desired and observed
documents and every stream position it read: an approval gate signs what
will RUN, and apply refuses a plan whose observed state moved. A secret
field's row is `[set field= secret=true]` and carries no value, and both
hashes are taken with every secret value masked: the plan artifact, the
thing approved and signed, never holds a credential or a digest of one —
the approver approves a rotation, not a value.

**Apply.** Steps run in plan order through the provider — a map from type
name to `{read: ($id) → element|(), create: ($resource) → element,
update: ($id $resource $changed) → element, delete: ($id) → bool, plan?:
…}` closures. A create or update then reads until the contract's `[ready]`
holds (at most `attempts=` reads); a delete reads until absent under
`[gone]`; a `replace` is delete-then-create under one step. Each completed
step appends its stream entry with `expect-pos`. **A step that fails — the
closure answers an `[err]`, the wait runs out — compensates every completed
step in reverse:** a create is deleted, an update is updated back to its
prior fields, a delete or replace is created again from its prior state
(with a new provider identity — the honest compensation of an irreversible
act), each compensation journaled `op=compensate`, so the fold after a
compensated apply is the pre-apply state up to provider identities. The
report names the failed step and its error, every compensated step, and any
compensation that itself failed (`status=refused` then: the journal records
exactly what exists).

**Drift.** `iac-read` asks the provider for every recorded resource;
`iac-drift` is the snapshot-diff of that live document against the recorded
fold over the declared, non-computed, non-secret fields: `changed` per field,
`missing` for a recorded resource the provider no longer has, `unmanaged`
for a live resource no stream records. It is the live ladder's
`snapshot-diff` rung (`live.md` §8) — a consumer polls it on a cadence and
reacts to the ∂ (alert, or plan + apply to reconcile); standing drift is a
mode of the same comprehension, not a subsystem.

**Secrets.** A `secret=true` field never enters a resource entry: apply
journals it as its own subject-bearing payload `[iac-secret subject=
nonce= resource= field= value=]` on the stream `iac-secrets:<stack>/<name>` (`journal.md`'s `subject=` payload rule, sealed
under the subject's destroyable key; the subject is `iac:<stack>/<resource>#<field>@<pos>`),
and the resource entry carries `<field>=secret:<subject>`; `iac-state`
resolves the reference to the value while the journal still holds it (the
observed document is the reader's own, in memory, under custody). The nonce
is a fresh 256-bit CSPRNG draw, so `iac-apply` declares the `random` effect.
When an apply rotates the value — and only once the whole apply succeeded,
so a compensation can still restore the old one — the previous generation's
subject is shredded with `erase-subject` (`erasure_compliance.md` §7) and the
report names it `[shredded subject=]`: the rotated credential is purged from
the immutable history, the hash chain intact. A delete shreds the
resource's secrets the same way, and a compensated step shreds the secret it
had sealed. A journal without key custody cannot seal: the seal refuses
(`CXER1144`) after the provider effect ran, and that step is compensated
with the ones before it — a failure after an effect never leaks the
resource.

**Out of scope for this profile:** host configuration management
(exec-over-SSH). A vendor slice is a provider map and contract set; the
conformance lane runs a mock provider whose cloud is a store.

### §4.29. Archetypes and the authoring agent (cx-platform-flow#1; RULED: STREAM-1)

Time to value without a visual designer: a person describes a process in a
paragraph, an agent drafts the flow with the tools below, and the person
reviews a document that validates, simulates and draws. WF-13 (§4.14)
already names agents as authors; this section is the landing that makes it
work with fixtures, and the studio (§4.17) then edits what the agent drafted.

**§4.29.1 The archetype catalog.** `archetypes/catalog.cxd` names, per
archetype, a `[flow …]` document and a `[paths …]` table, and `env=` names the
ENV program the documents resolve through (§4.1):

```cx
# verify-skip — shape template: `…` marks the elided rows
[archetypes env='standard.env.cx'
  [archetype name=approval flow='approval.flow.cx' paths='approval.paths.cx'
    [summary """Request, a principal decides …"""]]
  …]
```

Six ship: `approval`, `quote-to-cash`, `renewal`, `dunning`, `onboarding`
and `release`. Each declares its `[args …]` and binds every step's
`[do 'ns/verb' …]` head to an act of the standard features — `approvals/`,
`quotes/`, `orders/`, `inventory/`, `payments/`, `invoices/`,
`subscriptions/`, `accounts/`, `logistics/`, `deploy/`, `notify/` — and
together they use the performer axis (`by=:principal` with an `[escalate]`
ladder, `quorum=`, `by=:agent` with `[bounds]`), a guard on `$args` and on a
recorded decision, `needs=`, `attempts=`/`every=` and `until`. The standard
feature set itself is authored and published elsewhere
(`xap_feature_distribution_market.md` §9 item 10), so `archetypes/features/`
holds its act surface — the names, fields and `[compensates]`/`[idempotent]`
declarations a tenant's composed grammar carries — and the archetypes are
graded against it. A `[paths …]` table is `[path name= [args …] [results
[step name= status= [result …]]…]]…` — the skeletons' shape (composition.md
§3.10) — and every path of every archetype simulates to `:done`. An
archetype is a flow document like any other: it has a Tier-1 address, a
`flow=` step pins it as a sub-flow (§4.20), and it travels as a package
does.

**§4.29.2 The authoring tool set.** `tools/author.cx` is the stream-18
projection's source (`agent_tool_projection.md`): every public def is a
command whose effects are `read` and `env`, so every tool is read-only and an
agent can change nothing — a draft leaves the tool set as a value.

| Tool | Answers |
|---|---|
| `archetypes` | each archetype's name, summary, `[args …]`, the acts its steps name and its Tier-1 address |
| `archetype NAME` | the summary, the `[flow …]` document and its `[paths …]` table |
| `vocabulary` | §2.3's closed vocabulary, §4.4's guards and §4.6's performer axis, read from this spec at call time — never a second copy |
| `acts` | the acts the tenant offers: name, fields (one `[do]` child each; an optional one may be left empty for the performer), `compensates=`, `idempotent=`, summary |
| `validate DOCUMENT` | `validate`'s value (§3), or its refusal |
| `simulate DOCUMENT PATHS` | each path's final run status and every step's status (§3's `simulate`) |
| `diagram DOCUMENT [level]` | §4.17's Mermaid picture |
| `normalize DOCUMENT` | the document in the normal form (§4.29.3) |

The home is `CX_FLOW_AUTHOR_HOME` (default `archetypes`). The resolver the
tools validate and simulate against is derived in CX from the env's source:
`cx:ast` gives each def's verbatim text and clauses, an act row's
`resolved=` is the sha2-256 of that text, its `compensates=`,
`idempotent=` and `requires=` are the def's clauses, and a Ring-1 pure def
answers a `pure=true` row (§4.4a) — the rows `cx flow --env` builds, and
`real/author.cx` holds the two equal on every archetype. **Stated limit:** the
tools read path-form `[?lib]` imports and the env's own defs; an env importing
a feature package (`pkg:`) is refused naming it (`CXER4965`), and a
deployment's composed grammar is validated with `cx flow validate --env` or
the deployment host.

`tools/author-serve.cx PORT` serves the set over MCP's 2025-06-18 Streamable
HTTP transport at `/mcp`: `tools/list` derived at list time through
`cx-platform/mcp-server`, and `tools/call` RUNS a tool only when its
descriptor is read-only — the propose-only boundary (`mcp-server.md` §3)
exists for commands with effects to approve, and this set has none. A value
answers its canonical CX text; an `[err …]` answers an `isError` reply with
its code and message, which is what the agent reads to fix its draft.

**§4.29.3 The normal form.** Attribute order is part of a document's bytes
and means nothing to the runner, so two authors who wrote the same flow
could write different bytes. The normal form fixes one order: on `flow`,
`step`, `until`, `branch` and `map`, the attributes `name`, `version`,
`stall-after`, `calendar`, `needs`, `flow`, `by`, `to`, `quorum`, `when`,
`deadline`, `pivot`, `attempts`, `every`, `tolerate`, `over`, `as` in that
order, any other after them in its own order; their children `[args]`,
`[bounds]`, the act (`[do]`/`[compute]`), `[escalate]`, then any other in
its own order. Every other element is carried verbatim. Every archetype and
§2.1's examples are in the normal form.

**§4.29.4 The exit gate.** `real/fixtures/author/checkout.brief.txt` is a
one-paragraph description of §2.1's checkout. An agent given only the tool
set above — no spec, no repository — produced
`real/fixtures/author/checkout.agent.cx`; `real/author.cx` holds that it
validates, simulates `:done` over its happy path (each step `:done`, a
sample value per arg), is in the normal form, and is byte for byte §2.1's
example modulo names: the flow's name, each arg (its declaration,
`$args/<arg>`, a guard's `$_/<arg>`) and each step (its `name=`,
`$steps/<name>/`, a `needs=` member) renamed positionally in both, then the
strict-canonical bytes compared. §2.1's text is read from this file when
the gate runs.

### §4.30. The integration record (cx-platform-flow#34; cx-private#1989, RULED: 1989-q1a, 1989-q2a)

One hand-authored `[integration …]` record per integration, beside the project's pipeline and job
declarations: the index of what the platform already declares — its flows by address, its systems
by gateway, its owners, schedule, volume, transport, access and history — never a copy, and never
written by the platform. Its schema is `data/integration.cxs` (`[schema of=integration
mode=strict]`; `$flow:integration-schema` answers the same text): a row the schema does not
declare refuses (S012), and every row admits block prose as its body.

| Row | Carries | Resolved against |
|---|---|---|
| `[integration name= area= status= wave=]` | identity; `status` one of `:planned :loaded :captured :cut-over :retired` | — |
| `[owners business= report= escalation=]` | principals, or an escalation address | — |
| `[sla cutoff= calendar=]` | the declared expectation | — |
| `[source gateway=]`, `[target gateway=\|store=\|stream=]` | the systems | a feature's `[gateway]` row; a declared stream (fabric.md §9.3) |
| `[flow name= pipeline=\|job= runner= initiated-by=]` | one declaration by address; `initiated-by` one of `:schedule :intent :webhook :file :operator` | `pipeline-check` / `job-check` (§4.27); a runner `[on … start=]` row |
| `[depends-on integration=\|flow=]` | what runs first | the records given; the job's `needs=` |
| `[file schema= delimiter= encoding= names= compress=]` | the extractor's file facts | the schema address resolves (schema.md §13.3) |
| `[volume average-rows= peak-rows= average-bytes= peak-bytes=]` | the declared expectation | — |
| `[transport encryption= key-handle= signed=]`, `[auth handle= …]` | handle NAMES and owners, never a value | the deployment's PEP resolves the handle |
| `[locale tag= translation=]`, `[access group=]`, `[notice sink=]`, `[retention days=]`, `[history …]`, `[doc]`, `[notes]` | the remaining facts and prose | a roster's groups; the `[mail-sink]` rows |

#### §4.30.1. The catalog

The record is checked against a **catalog** document the caller assembles (the impure half):
`[catalog at= [document address= kind= name= DOC]* [resolver …]? [runner address= [on …]*]*
[feature name= source=? [gateway name=]*]* [mail-sink name= stream=?]* [stream name= schema= source=?
[consumer group=]*]*
[handle name= resolves=true|false]* [group name=]* [schema address=]*]` — each declaration and
flow document by its address, the environment the checks run under, the runner rows, the
features' gateways, the sinks, the streams' declared schemas, each named handle's resolvability
(the PEP's answer, never a value), the identity roster when one is given, and the schema addresses
the registry resolves. A catalog is a document with an address, so a check is reproducible from
(record, catalog). `[$flow:integration-catalog $opts]` is the impure half that assembles it from
files — `opts.docs` (a directory), `opts.runners`, `opts.features`, `opts.sinks`, `opts.resolvers`,
`opts.deployments` (a deployment's `[handle name=]` rows), `opts.groups` — and `cx integration`'s
verbs (cli.md §3.13) call the `cli-` defs, which read the command line's files and call the pure
verb of the same name. A file is read for its top-level elements, a header comment beside them
or not; in `opts.docs` every `.cxd` file is read and a `.cx` file is read when it parses as data
(a program that does not declares nothing and is passed over); a `.cxd` or a named file that does
not parse is the verb's answer, its parser's code with the file named — never passed over. The
catalog's `[stream]` rows are the resolvers' `[stream name= schema=]` rows (§4.27), each with its
consumer groups: the row's own `[consumer group=]` children and every pipeline's `[extract stream=
group=]`, sorted, once each. A catalog assembled from several deployments names each row's `source=`; a
record row placed by its own `source=` resolves within that source.

#### §4.30.2. `integration-check`

`[$flow:integration-check $record $catalog $opts]` is pure. A record the schema refuses is the
caller's args: `CXER4965` naming each S-code. Everything else is a finding, a value:
`[integration-check name= status=:ok]`, or `status=:defects` with one `[defect kind= row= why=]`
per finding, `kind` from the closed set:

| kind | when |
|---|---|
| `:flow-unresolved` | a `pipeline=`/`job=` address, or its declaration's `flow=`, no catalog document carries |
| `:flow-invalid` | its `pipeline-check` / `job-check` refuses under the catalog's resolver, the catalog's flow documents beside its rows so a job's sub-flow resolves by its address (the refusal carried) |
| `:schedule-missing` | `initiated-by=:schedule` and no runner `[on …]` row (of `runner=`, when named) starts the declaration or its flow |
| `:gateway-unknown` | a `[source]`/`[target]` gateway no feature declares |
| `:handle-unresolved` | an `[auth]` or `[transport]` handle the PEP does not resolve |
| `:group-unknown` | an `[access]` group outside the roster (only when the catalog carries one) |
| `:sink-unknown` | a `[notice]` sink no `[mail-sink]` row names |
| `:dependency-order` | a `[depends-on flow=X]` where no job of the record runs step X before its `[run]` step (through `needs=`) |
| `:dependency-unknown` | a `[depends-on integration=]` outside the records given (`opts.records`) |
| `:schema-unresolved` | a `[file schema=]` address the catalog's registry rows do not carry |
| `:stream-undeclared` | a `[target stream=]` with no declared schema |
| `:volume-unobservable` | an `[extract]`/`[load]` step whose act's resolver row does not declare `rows=true` (§4.27) |
| `:name-ambiguous` | a gateway or stream two sources of the catalog declare, on a row that names no `source=` |

`cx integration check` (cli.md §3.13) exits 1 on any defect. No new code: `CXER4965` for a
malformed record, the journal's and the registry's codes where their verbs are called.

#### §4.30.3. `integration-drift`

`[$flow:integration-drift $journal $records $catalog $opts]` reads the lifecycle stream
`flow-events:<name>` (§4.11a) of every flow document the catalog carries, entries whose `ts` falls in
`[opts.from, opts.to)`, and answers `[drift from= to= [unrun …]* [unrecorded …]* [volume …]*
[renamed …]*]`: `[unrun name= flow= address=]` for a declaration a record names that started no run;
`[unrecorded flow= address= runs=N]` for runs of a flow document no record names (a `[flow job=]` row names the flows of the pipelines its `[run]` rows name as well); `[volume name=
flow= declared= observed= over-by=]` when the largest `rows=` a run's `[load]` steps answered
(§4.27's convention, read from the run's record in its home stream — the run id, or
`opts.homes[run]`) exceeds the record's `[volume peak-rows=]` by more than `opts.tolerance` percent
(default 10); `[renamed name= flow= was= is=]` for a record whose `[flow]` address is in no catalog
document while a declaration of the same name is, at another address. Empty rows mean no drift.

#### §4.30.4. `integration-runs`

`[$flow:integration-runs $journal $record $catalog $opts]` answers, per `[flow]` row, `[flow name=
expected= observed= last-success= last-failure= reason= [occurrence at= run= status=]* [notice sink=
seq= to= at=]* [volume declared-rows= observed-rows=]]` over `[opts.from, opts.to)`: `expected` the
occurrences of the runner `[on cron=]` row that starts the flow (time.md §3.10), `—` without one;
`observed` the `[run-started]` events of `flow-events:<name>` in the window, each joined to its
terminal event (`status`); `reason` the error message of the last failed run's failing step — when no step carries one, that of a child run (a sub-flow, a map item) that did not finish `:done`;
`[notice]` the `[mail-sent]` entries of each `[notice sink=]`'s stream `mail-sink.<name>` from the
flow's first run on, read from `opts.notices` when the sinks pump another journal than the runs'
(a deployment whose fabric keeps its own) — every entry of the sink's stream, that journal's
clock not being the runs' — else from `$journal`; `[volume]` the record's declared `average-rows=` beside the largest `rows=` the
`[load]` steps' results carried (§4.27's convention), `—` when absent.

#### §4.30.5. `integration-map`

`[$flow:integration-map $records $catalog]` is pure and answers `[graph [node id= kind= label=
integration=]* [edge from= to= kind=]*]`: a node per system (the feature declaring a record's
gateway), gateway, pipeline or job (its id the declaration's address, so a rename moves only a
label), target stream, the stream's consumer groups (`[consumer group=]` on its catalog row), store
and mail sink on the stream; edges `:extracts` (system → gateway → flow), `:publishes` (flow →
stream), `:loads` (flow → store or gateway), `:consumes` (stream → group) and `:mails` (stream →
sink). Nodes and edges are unique and sorted, so the same records and catalog answer the same
bytes. `[$flow:integration-map-mermaid $graph]` renders it as a Mermaid flowchart whose first line
is the diagram module's `%%cx:<base64>%%` comment carrying the `[graph]` source (diagram.md:
`extract-mermaid` recovers it).

#### §4.30.6. `integration-page` and `integration-field`

`[$flow:integration-page $record $catalog $runs]` answers `[page name= [section title= prose= [row
key= value=]*]*]`: Overview (the record's prose, area, status, wave, sources and targets), Access
(handles by name, transport, groups), Schemas (the file schemas and each pipeline transform's
`in=`/`out=`), Operational (cutoff, declared volume, retention, notices, and the last runs of the
`[runs]` documents given), Pipelines, then one section per flow — Purpose, Inputs, Outputs,
Dependencies, Failure Modes, Owners — from the record and the declarations the catalog resolves.
`[$flow:integration-field $map $domain $target]` answers `[field-page domain= target= schema-row=
ROW*]`: the `[field]`, `[merge]` or `[split]` rows producing the target with their transforms,
validations, lineage and prose, and the compiled `out=` schema's row for the field (§4.31). Both are
pure and byte-identical on the same input; `integration-page-markdown` and
`integration-field-markdown` render them.

### §4.31. The field map and its compile (cx-platform-flow#34; cx-private#1989, RULED: 1989-q3a)

The conventions document's `[field_map target_domain= [meta] [fields [field …]*] [merges] [splits]
[constraints] [lookups]]` grammar is a normative flow document, its schema `data/field_map.cxs`
(`$flow:field-map-schema`), with the changes the platform forces: the type vocabulary maps onto
`.cxs` types (`integer`→`int`, `timestamp`→`instant`, `json`→`any`, the rest by name);
`schema_version=` is a schema content address; an external lookup table compiles only from `file:`
(the caller reads it into `opts.tables`) — `db:` and `api:` refuse `CXER4965`, because a compiled
transform is pure and reads no socket.

#### §4.31.1. `field-map-compile`

`[$flow:field-map-compile $map $opts]` answers `[compiled domain= in= out= [schema source-system=
address= text=]* [schema target= address= text=] [transform-def name=to-rows address= text=]
[validation target= type= on-failure=]* [code-row kind= fn= target=]*]`: one `in=` schema per
`source_system` (its fields, merges' sources and splits' source fields; `required=true` → `[req]`),
one `out=` schema for the target domain (a `regex` validation → `[pattern]`, `range` → `[range]` on
a number or `[len]` on a string, a `lookup` validation → `[enum]` over the table's targets,
`default_value` → `[default]`), addresses schema.md §13.1's; the transform def's text — a pure
`[?def to-rows …]` calling `field-map-apply` with the map, the `file:` tables and, by name, every
pure def a `code` row names (the author writes those defs beside it); the validation rows and the
code rows. The def carries the map as its data text inside a raw string it parses (a text body
emits bare in data syntax, which a program would misread). The same map compiles byte-identically.

`cx integration compile FIELD_MAP.cxd -o DIR` (`cli-field-map-compile`, cli.md §3.13) answers the
same element and also writes its texts under DIR, creating the directories it needs: each `[schema
source-system=S]` as `DIR/in/S.cxs`, the `[schema target=D]` as `DIR/out/D.cxs` and the
`[transform-def name=N]` as `DIR/N.cx`, each file its element's `text=` byte for byte, so the files
and the answer cannot differ. An existing file of that name is replaced; nothing else under DIR is
touched. A source system or domain that is not one plain file name (empty, `.`, `..`, or holding a
`/` or `\`) is refused `CXER4965` before anything is written (cx-platform-flow#35). The command line
takes one FIELD_MAP.cxd and `-o DIR` at most once: any other word that starts with `-`, a second `-o`,
a `-o` with no DIR, a second file or none is refused `CXER4965`, naming it.

#### §4.31.2. `field-map-apply`

`[$flow:field-map-apply $map $records $opts]` is the compiled def's body: each source record (an
element named by its `source_system`) through the fields in document order — `cast`, `trim`,
`rename`, `lookup` (a miss takes `default_value` with a `lookup_miss` flag, else the transform's
`on_failure`), `standardize_phone` (E.164: `+` and the digits), `code` (the named def from
`opts.code`) — then its validations, the merges (`concat` with its separator, or code), the splits
(code answering a map of target fields), and the constraints (a `[rule 'A OP B']` over the row's
fields, or a code def given the row). A failure takes its row's `on_failure`: `halt` answers
`CXER4965`, `reject` drops and counts the row, `quarantine` keeps it for `[quarantined reasons=]`,
`flag` keeps it with a `_flags` entry. A transform that answers the absence leaves the field without a value: a
required field fails with its transform's `on_failure`, an optional one is left out. The answer is `[rows domain= valid= rejected= quarantined=
[<domain> [field name= V]* [_flags …]?]* [quarantined reasons= RECORD]*]`.

#### §4.31.3. The pipeline rule

`[transform step= in= out= field-map=A]` (§4.27) gains the optional `field-map=`. When present,
`pipeline-check` compiles the map the environment carries as `[document address=A MAP]` (a resolver
row, §4.1) and refuses `CXER4965` when `in=` is not one of the compiled `in=` addresses, `out=` is
not the compiled `out=`, or the step's act does not resolve to the compiled def's address — naming
which. A declaration without `field-map=` is checked as before.

### §4.32. The migration kit — a scaffold, a ladder, status as a query (cx-private#1990; RULED: 1990-q1a, 1990-q2a, 1990-q3a, 1990-q4a)

The module `cx-platform/migration` (`stdlib/migration.cx`) gives a cx migration project one shape.
The design of record is cx-private's `migration_kit.md`; this section is its normative text for
this repository. It builds on the integration record (§4.30): the record, its catalog and
`integration-check` are the checks the ladder reads.

#### §4.32.1. The shapes and the scaffold

The shapes are a closed set of five, `shapes`: `file-drop`, `db-cdc`, `saas-sync`,
`scheduled-batch`, `ingestion`. Each is a reference app of cx-platform-reference. Another name is
refused `CXER4965` naming the five, never the nearest one.

`scaffold SHAPE NAME` is pure: it answers the integration directory's documents, a map from a path
under `NAME/` to its text, with the shape's token `__name__` replaced by NAME. Nothing is read from
the tree; there is no clock and no network. A NAME that is not lower-case letters, digits and
dashes starting with a letter is refused `CXER4965`. `scaffold-project` answers the project shape:
a `Makefile` whose every target is one `cx migration` call, `pins.cxd` with the cx row's `sha=` a
todo and no `[upstream]` rows, `devbox.json`, an empty `measure.cxd`, `grants.cxd`, `docs/` and a
`README.md` naming the ladder. There is no `deps.cxd`.

`cx migration new` writes the project shape into the working directory (or `--dir DIR`);
`cx migration new NAME --like SHAPE` writes one integration directory. Neither overwrites: when any
target file exists the command writes nothing and is refused `CXER4965` naming every such file.

#### §4.32.2. The skeletons are data, derived by one rule

`data/migration/<shape>/…` holds each skeleton as files, and the module carries the same bytes
(`tooling/migration_bundle.cx` writes them into the module; `make migration-sync` holds the two
equal). The data is generated, never written by hand: `skeleton-of SHAPE APP FILES` (pure) is the
derivation rule, and cx-platform-reference's `tools/skeletons.cx` applies it to the five apps. That
repository's `make shape-check` compares its output with the pinned data byte for byte. The rule:

1. A `.cx` program keeps its top-level defs' signatures (through the parameter list) and the
   comment above each. Each body becomes `[todo about=<def> why=<that comment's first sentence>
   like=<app>]`.
2. In a `.cx` or `.cxd` document, an attribute a decision names on its element becomes `:todo`
   (§4.32.3), and so does every `"sha2-256:…"` address.
3. `README.md` is written from the app's "What it proves" table, the decisions and the ladder.
4. `integration.cxd`, the record, is written from the shape: `status=:planned`, the decisions as
   `[todo]` rows, and every row a person decides a `:todo`.
5. Every other text file is copied. A binary file is not carried.
6. A file the shape renames takes the integration's name, and every mention of its old name
   follows it.

A top-level form opens at a left bracket in the first column outside a raw block (`[#` … `#]`): a
compiled def (§4.31.1) carries its field map as data text in one, and its lines are the def's own.

#### §4.32.3. The todo rule and the scan

What the shape states is a declaration. What a person must decide is a todo, never a guess
(connector.md §6.3b, RULED: 1430-g): a value is the atom `:todo`; a decision is a row
`[todo about= why= like=]`. The decisions are closed: `source` (the system read and its
authentication), `engine` (postgres or mysql), `schedule`, `business-key`, `schemas`, `owners`
(and the access group), `sinks`, `load` (the measure row).

`todos-in FILES` (pure) answers `[todos count= [todo file= line= about= why= like=]*]`: every
`[todo …]` row (a row may span lines) and every `:todo` value of the CX documents (`.cx`, `.cxd`),
in path and line order. Prose is not scanned. `todos DIR` reads a directory's documents and scans
them. The integration rung does not hold while the scan is non-empty.

#### §4.32.4. The ladder

A rung holds only when every check of it and of every rung below holds.

| Rung | Check |
|---|---|
| **script** | the directory has `integration.cxd`, `run.cx` and `expected.txt`; `grants.cxd` has a `[program name='run.cx']` row; every capability a program's effect graph reaches (diagram.md §11, `full`) is in its `allow=`; the scenario passed under its grants |
| **integration** | `integration-check` (§4.30) answers no defect other than the production kinds; the todo scan is empty; the scenario was byte-identical across three runs |
| **production** | `measure.cxd` holds the project's row at the cx `pins.cxd` names; the record has `[notice sink=]` and `[access group=]` rows; `integration-check` answers no `:sink-unknown`, `:group-unknown` or `:handle-unresolved` defect |

A granted capability the effect graph does not reach is a finding, never a refusal: the graph
cannot see what a subprocess or an unresolved library reaches (diagram.md §11.5).

#### §4.32.5. The stage

The record's `status=` is the domain's stage: `:planned`, `:loaded`, `:captured`, `:cut-over`,
`:retired`. `:loaded`, `:captured` and `:cut-over` are proved by a scenario of the project that
prints the line `stage-proof=<stage>` in its transcript (so the line is in its `expected.txt`).
The proof is `held` when such a scenario passed, `red` when it did not, and `missing` when no
scenario carries the line. `:planned` and `:retired` are `declared`: nothing proves an absence.

#### §4.32.6. `status`

`status DIRS HARNESS PIN` is pure. DIRS has one map per integration directory (its record,
catalog, todos, grants, the capabilities each program reaches, whether it has a scenario, and the
stages its transcript proves). HARNESS is `[harness [scenario name= runs= identical= green=]*
[measure project= pin=]*]`. The answer is `[migration-status at=PIN [integration name= rung=
stage= proof= next= [finding check= row=]*]*]`, where `rung=` is `none`, `script`, `integration`
or `production` and `next=` is the first failing check of the next rung, written
`<rung>: <check>: <document> <row>`. The answer is the same on every call over the same inputs.

`cx migration status [DIR]` assembles DIRS from every subdirectory of DIR holding `run.cx` or
`integration.cxd` — each one's catalog read as `cx integration check` reads a project's: its
documents, its features, its runner, its resolver document (`resolver.cxd`), its mail sinks
(`mail.cxd` or `mail-sinks.cx`) and its roster's groups (`users.cxd`) — PIN from `pins.cxd`, HARNESS from `.migration/harness.cxd` (written by the
kit's harness verbs) and the measure rows of `measure.cxd`: every `[pin]`, however many the
file holds (one, on a project's first pin), and every `[project]` under it.

**A pin's spelling (cx-private#1990's walk).** `pins.cxd`'s cx row names the commit by its hex sha,
in full (40 digits) or abbreviated as `cx --version` prints it (at least 7). Two spellings name
the same pin when they are the same text, or when both are at least 7 hex digits and one is a
prefix of the other, case aside in both; a shorter abbreviation matches only itself. `status`'s
measure row, `measure-check`'s last pin and the row it rewrites, and `make check`'s freshness
test all compare pins so: re-spelling the commit that is already pinned is the
same pin, never a new one, and a row recorded at one spelling holds for the other. The sha is
text: CX reads an unquoted spelling of digits, or of digits, `e` and digits (`sha=1234567`,
`sha=0e16367`), as a number (cxdm.md §2.3), and a number has lost the commit's digits. So such a
row is refused, never compared: `status` and `measure-check` (and `make check`'s freshness test)
say so and exit 2, writing nothing, and the row is quoted (`sha='0e16367'`) (cx-platform-flow#39).

#### §4.32.7. The harness, as the kit's verbs (RULED: 1990-q3a)

cx-platform-reference's harness tools moved into the module unchanged in behaviour; each verb is
a `cli-` def `cx migration` routes to (cli.md §3.14), run from the project root:

| Verb | Was | Does |
|---|---|---|
| `scenarios [--runs N] [NAME…]` | `tools/services.cx` | runs `run.cx` under its `grants.cxd` row N times (default 1), each time on fresh services (`services.cxd`: up, run, down — a run never sees what an earlier one left), compares stdout with `expected.txt`; with N > 1 it also asks that the N outputs be identical. It records `[scenario name= runs= identical= green=]` in `.migration/harness.cxd`, the latest run of each scenario kept. With `SCENARIOS_GOT=DIR` in the environment, a failing scenario's whole stdout is kept as `DIR/<scenario>.got.txt` (a `/` in its name as `_`). Exit 1 when any fails, 2 on a name that is not a scenario or a scenario with no grants row. |
| `measure-check [PROJECT…]` | `tools/measure_check.cx` | the re-pin check: three runs, medians, peak RSS, the 10% rule, the side-by-side confirmation; `measure.cxd` recorded on a pass. `--accept=RULING:PROJECT[,PROJECT…]` records a row the side-by-side run confirms worse, both sides measured, as the new baseline under the owner's ruling RULING (its id as the owner gave it: 2 to 6 capital letters, a dash, digits): printed `ACCEPTED (RULING)`, the project recorded with `accepted=RULING`; a row the side-by-side run did not run or could not measure still fails, and a malformed accept or one naming a project the run does not measure refuses the run, exit 2 (cx-platform-flow#38). A project is every directory at depth one or two holding `measure.cx`, as a scenario is: a variant (`db-cdc/mysql`, the parent's programs on its own `services.cxd`) is measured as its own project, its figures depending on the parent's files (cx-platform-reference#18). A project's size is what its `measure.cx` declares as a top-level `[?const measure-size 'N']` (`measure-size`); the kit's table of the reference's projects is only the fallback, so a new project records its row |
| `manifests` | `tools/manifests.cx` | the compose and kubernetes manifests from each `services.cxd` |
| `pin SHA` | `tools/pin_build.cx` | the pinned cx built into `.pin/` |
| `check` | the Makefile's `check` | regen-check (the manifests regenerated and unchanged), every scenario green, shape-check (the five apps' skeletons byte-identical to this module's data, only where the five apps are present), the todo scan over every directory whose record claims a stage past `:planned`, and the credential lint (cx-private's `scripts/secrets_scan.cx` in the pinned checkout `.pin/cx`, called, not copied); exit 1 when any fails |

The run library (was `tools/run_lib.cx`) is public: a project's `run.cx` and `measure.cx` import it
as `[?lib 'cx-platform/migration' as=r]`. The grants each verb needs are those the tools declared:
`clock env read write subprocess` (`--allow-all` in the project Makefile).

#### §4.32.8. The primer

`primer` (pure) answers the newcomer's path as Markdown, generated from this module's data;
`docs/llm/migration-primer.md` is its text (`make migration-primer` holds the two equal). Besides
the shapes, the decisions, the ladder, the stage and the verbs, it says, each where a newcomer
first needs it (cx-private#1990's walks):

1. **The pin's spelling** (§4.32.6): full or as `cx --version` prints it, one commit either way.
2. **The findings** (§4.32.4): a `[finding]` under a status row names a granted capability the
   effect graph does not reach. It never holds a rung back and stays on the row at production;
   act on it only to narrow a grant the program does not need, and keep one the graph cannot see
   (a subprocess, a library it cannot resolve).
3. **What moves the stage and its proof** (§4.32.5): a person writes the record's `status=` when
   the domain reaches the stage, and a scenario's `stage-proof=` line proves it. The rungs do not
   read the stage: production at `stage=':planned' proof=declared` is the ladder's top, and the
   stage is the migration's own progress past it.
4. **Where a todo's body is learned**: the `[todo]` row's `why=` and its section here, `like=`'s
   reference app (cx-platform-reference), the run library's and the flow module's own documents
   (`cx stdlib source cx-platform/migration`, `cx stdlib source cx-platform/flow`) and the language
   (`cx primer`).
5. **The programs' todo bodies** (cx-platform-flow#37, the walk of record): for each shape, every
   program the scaffold leaves a todo in, with its count and its first row as `status` names it,
   read from the skeleton data. A program comes after every program of the integration it imports
   (`[?lib './...']`), ties in path order, and a `run.cx` and then `measure.cx` come last.

#### §4.32.9. Conformance

`conformance/platform/flow.cxd` flow-241 (the scaffold, every shape, the refusals), flow-242 (the
todo scan), flow-243 (status: the rungs, the findings, the stage proofs, three identical calls),
flow-245 (a def carrying a raw block stays one def), flow-248 (status sees a single pin's row),
flow-249 (a pin's spellings), flow-250 (the primer says §4.32.8's first four things) and flow-251
(the primer names every program with todo bodies, in order);
`real/migration_run_lib.cx` (the run library on planted input) and `real/migration_measure_variants.cx` (measure-check measures a variant at depth two as its own project, and by its name alone), `real/migration_first_pin.cx`
(a project's first pin end to end: `measure-check` writes measure.cxd's one `[pin]`, `status`
reads it, a second run at the same pin keeps one `[pin]`, a re-spelled pin is the same pin, and an unquoted sha CX reads as a number is refused by both), `real/migration_measure_accept.cx` (an owner ruling's accept: a confirmed regression fails with no accept and is recorded with `accepted=` under one, an unmeasured side never is, a malformed or stray accept refuses the run, and the next pin is judged against the accepted figures).

## §5. Capability integration

`validate` and `simulate` are pure (capability-free). `start` / `advance` /
`migrate` / `claim` / `release` / `reassign` / `resolve` need the journal-
bound tier (`journal` over `store`: `--allow-store` and the tenant's
journal); a step's act needs whatever its own `[effects]` declare, checked
at the act's effect point (`CXER0271`), never widened by the flow. `fleet`
needs the `live` pack (`CXER4964` at composition otherwise). `:peer` steps
need `net` for the XSP session. The `flow` capability itself (append
transitions) is a grant like any other; holding it conveys nothing about
any step (§4.5). `hermetic-run` (§4.26) needs `subprocess` (it runs `cx`)
and `read`/`write` of `opts.root`, `opts.cache` and `opts.out`; the step it
runs holds only what §4.26 grants it — never the caller's grants.

## §6. Composition

| With | How |
|---|---|
| `journal` | home stream per run; transitions as entries; the record as fold + snapshots; locator triples on effects |
| `authz` | the basis at start; `[bounds]` attenuation for agent steps; `approve`/`commit` for `:principal` proposals; `escalation-exhausted` guardian grants; `why-allowed` |
| `sched` | every `deadline=`, `every=` and rung `within=` is a durable timer whose callback is `advance` with `[timer-fired run=<id> step=<name> kind=<kind> at=<instant>]` (RULED: 1265-PB-5, amended by 1314-c1), named **`<run id>:<step>:<kind>`** with `kind` ∈ `deadline` \| `wait` \| `rung-<n>`, parsed from the RIGHT, so `rearm` re-arms it after a restart. The kind segment is not decoration: `sched` treats a timer's name as its registry IDENTITY and arming a named timer REPLACES every live timer of that name, so one name for all three kinds meant a step's second timer silently cancelled its first — a `deadline=` beside a rung `within=`, before `attempts=` existed. `kind=` on the event is REQUIRED, with no default and no dual-accept; a fired timer is read as **kind × status** — `deadline` acts on `:running`/`:pending`/`:retrying`, `wait` on `:retrying` only, `rung-<n>` on `:pending` only, and every other pairing is a no-op because the record decides (RULED: 1314-c2); `on-missed` is pinned by kind — `:fire-all` for one-shots, `:coalesce` for a cadence — never left at the `:skip` default that drops an expired one-shot (§4.15); `rearm` is the `restore` half a live runner calls at boot (§3), and `resume` re-arms a paused run's recorded remainders (§4.21); a fired timer naming a construct that is no longer `:running`/`:pending` is a no-op — the record decides (§4.2) |
| `time` | `[business-calendar …]` and its open-time arithmetic — `calendar=` names one and `flow` computes nothing about dates itself (§4.22; the `time.md` landing) |
| `live` | `fleet` = `materialize`; a fold-transition binding = `observe` |
| `fabric` | intent bindings; `:peer` steps to non-CX systems via adapters; the DLQ precedent for poison |
| `xsp` / `xap` | the `flow` token; delegated intents; `[on …]` binding rows; X1–X4 |
| `ux` (#787) | approval widget; inbox; ops console; studio editing; diagram rendering |
| agent tools (stream 18) | `:agent` steps as scoped tools; every verb as an ops tool |
| `diagram` | the flow picture |

**Direction of dependency (RULED: #728 CK-6).** `flow` is a CONSUMER of the
rows above and of feature verbs; no feature — connector features included —
lists `flow` in its `needs`, and none is required to. A connector feature's
verbs are emitted by any emitter through the one PEP and its `[source]`
ingestion runs with no run in existence; a flow is what an adopter adds for
choreography over those verbs.

### §6.1. Integration map — what this module owes each neighbor (RULED: WF-42)

The shape is `connector.md` §12's: what this module USES of each neighbor,
and what it must NOT do to it. The binding rule (§4.4) and the transform
step (§4.4a) are what make these rows holdable — a mapping between two
neighbors now has a declared place that is inside neither of them.

| Module / spec | What this module uses | What it must NOT do |
|---|---|---|
| [`connector`](connector.md) | a connector feature's VERBS as `[do …]` heads, resolved through the one resolver as any act is — the §4.1 command-def projection of a feature package (RULED: #728 CK-3) — and each verb's recorded result as record data a later binding or guard reads | require any feature to list `flow` in its `needs` (CK-6, §12.3): flow depends on features and a feature never on flow. Reach past a verb into a gateway, a cursor, a token, a budget window or an ingestion rung — all of those are `connector`'s and none is addressable from a document. Put the MAPPING between two connectors' nouns inside either connector: that is a transform step's pure def (§4.4a), which is why a step can sit between two features without either learning the other exists |
| [`sync`](sync.md) | nothing directly — a sync's verbs are named by a step like any other verbs, and its recorded result is record data | own a cadence, or restate a diff, a dedup key, a horizon or a reseed plan in the document; repetition in a flow is `until` with its bound (§4.18) and fan-out is `map` (§4.12) |
| [`fabric`](fabric.md) | intent bindings as one of the five binding kinds that START a run (§4.9, §4.24); `:peer` steps reaching non-CX systems through its adapters; its DLQ precedent for a poison message | invent a second delivery or durability story, and never carry the trigger INSIDE the document — an event-condition-action document is a rule engine (RULED: WF-3), so the binding lives where the event lives |
| [`ux`](../xap/ux.md) (the surface) | the approval widget for a `:principal` proposal, the inbox and claim surface (§4.13), the ops console for §4.21's acts, the studio (§4.17) and `diagram`'s picture | render, or let an operator act on, a value the run record does not hold: a surface READS the record, and a value it needs is recorded by a step — a transform step where the value is computed (§4.4a) |
| [`audit`](audit.md) | nothing of its own — a step's act carries whatever audit obligation its own def declares, at the act's own effect point, and the run's transitions are journal entries whose attribution is the run's recorded basis (§4.5) | write to `cx:audit`, or copy an act's audit record into the run record as a second story of the same event; the transform step in particular emits NOTHING — it performs no act, so it has no audit obligation to discharge |

**One sentence the table rests on.** A transform step reaches no module's
state: no store, no socket, no clock, no capability, no neighbor's
internals — only the run record, and only through the domain §4.4 fixes.

## §7. Applicability matrix (UNIFORM gate)

| Attribute / construct | `flow` | `step` | `branch` | `map` | `until` | `[seq]` | Rationale for ❌ / — |
|---|---|---|---|---|---|---|---|
| `name=` | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | |
| `[do …]` (the act) | — | ✅ | — | — | — | — | only a step performs an act |
| `[compute …]` (the transform) | — | ✅ (`:runner` only, exclusive with `[do …]`) | — | — | — | — | a pure computation stands where an act stands; a construct has no act position (§4.4a) |
| `by=` / `to=` | — | ✅ | — | — | — | — | a construct has no performer |
| `quorum=` | — | ✅ `:principal` only, `>1` needs `to=role:` | ❌ | ❌ | ❌ | ❌ | a quorum counts acts on ONE offered step |
| `flow=` (sub-flow) | — | ✅ (exclusive with `[do …]`) | ❌ | ❌ | ❌ | ❌ | a reference is an act position; a construct has none |
| `pivot=` | — | ✅ (one per tree) | ❌ | ✅ in body iff parent has none | ✅ in body iff `attempts=1` | — | a pivot is a point in a total order; parallel or repeated pivots are two |
| `when=` | — | ✅ | ✅ | ✅ | ✅ (the EXIT guard, §4.18) | ❌ | a sequence inside a branch is unconditional by construction — guard the branch or the step |
| `needs=` | — | ✅ | ✅ | ✅ | ✅ | ❌ | order is between siblings; a lane's steps are already ordered |
| `deadline=` | ✅ (= `stall-after=`) | ✅ | ✅ | ✅ | ✅ | ❌ | the set carries the deadline, not one lane |
| `attempts=` | — | ✅ (`[idempotent]` command only) | ❌ | ❌ | ✅ MANDATORY | ❌ | a re-attempt is of one act; a repetition bound is of one body |
| `every=` | — | ✅ (with `attempts=`) | ❌ | ❌ | ✅ | ❌ | a cadence belongs to what repeats |
| `calendar=` | ✅ (the document default) | ✅ | ✅ | ✅ | ✅ | ❌ | scoped like any duration, overridable inward; a rung takes it too |
| `[escalate]` | — | ✅ | ❌ | ❌ | ❌ | — | a ladder offers to a performer; only a step has one |
| `[bounds]` | — | ✅ `:agent` only | — | — | — | — | budgets attenuate a delegation; only an agent step runs under one |
| `max-parallel=` / `tolerate=` / `over=` | — | — | ❌ | ✅ | ❌ | — | a static branch's lanes are named, not a set; a failed lane is a named failure |
| nesting | holds step/branch/map/until | leaf | holds seq→steps | holds step/branch/until | holds step/branch/map | holds steps | `map` in `map` ✅ (child runs of child runs); `branch` in `branch` ❌ — flatten (two parallel levels have one join); `until` in `until` ❌ — nested bounds multiply into an unreviewable worst case (`CXER4952`) |

Every ✅ carries a positive fixture, every ❌ a negative one (§11).

## §8. Error codes — the `CXER4952–4969` coordination-band tail (RULED: WF-0)

The band `CXER4950–4969` is registered to cross-stream coordination
(governance §9.6, `E_COORD_*`); 4950/4951 are the shipped pin refusals;
this module occupies the reserved tail. Per-code rows land here; the
governance row's prose is amended at W1 (§12).

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER4952` | `E_COORD_FLOW_INVALID` | `validate`: malformed document — unknown word or attribute, a refusals-register construct, duplicate step name, malformed duration, `tolerate=` on a branch, `branch` in `branch`, `until` in `until`; and from round 2: an `until` with no `attempts=`, `attempts=` on a step whose resolved command declares no `[idempotent]` (naming the verb), `every=` with no `attempts=`, a `needs=` name that is unknown, forward, or across a construct boundary, `quorum=` > 1 with `to=principal:`, on a non-`:principal` step, or on a step whose `[do …]` leaves a field empty, a step carrying both `flow=` and `[do …]`, a rung carrying a `[do …]`; and from WF-42: a `$steps/<name>` binding in a `[do …]` or `[compute …]` field naming a step that is not a `needs=` ancestor of this one (naming both step names), a step carrying both `[do …]` and `[compute …]`, a `[compute …]` head whose resolver row carries no `pure=` — absent means NOT pure (RULED: 789-WF-38a) — or resolves to a command def rather than a Ring-1 pure def (naming the def), a `[compute …]` on a step whose `by=` is not `:runner` |
| `CXER4953` | `E_COORD_ACT_UNRESOLVED` | `validate`/`start`: a step's `[do …]` head resolving to nothing or to an unservable act (carried in `[!compose-conflict]` at the XAP face) |
| `CXER4954` | `E_COORD_PIVOT_INVALID` | more than one pivot across the tree; a pivot inside a branch; a pre-pivot step without `[compensates]`; a pre-pivot step whose `[compensates]` pairing itself declares `[requires]` (RULED: 1265-WF-40b); a human-task form on an irreversible act |
| `CXER4955` | `E_COORD_GUARD_INVALID` | a `when=`/`over=` that is not a CXPath or addresses outside the run record; and from WF-42, a `[do …]` or `[compute …]` field binding that addresses outside it — one domain rule, read once, for guards and bindings alike (§4.4) |
| `CXER4956` | `E_COORD_RUN_NOT_FOUND` | `advance`/`status`/`migrate`/`claim`… on an unknown run id |
| `CXER4957` | `E_COORD_RUN_TERMINAL` | `claim`/`release`/`reassign`/`migrate` on a terminal run; `resolve` on a run not in `:conflict` |
| `CXER4958` | `E_COORD_STEP_NOT_OFFERED` | a correlated act or claim for a step that is not `:pending`, or not offered to this actor |
| `CXER4959` | `E_COORD_CLAIM_HELD` | `claim` on a step another actor holds |
| `CXER4960` | `E_COORD_LINEAGE_REQUIRED` | `migrate` with no `[flow-lineage]` covering the exact (from, to) pair |
| `CXER4961` | `E_COORD_MIGRATE_UNMAPPED` | a completed step with no image in the target document |
| `CXER4962` | `E_COORD_PEER_UNNEGOTIATED` | a `:peer` target that did not confirm the `flow` token |
| `CXER4963` | `E_COORD_ACK_INVALID` | a `step-ack` whose signature, tier or correlation fails verification |
| `CXER4964` | `E_COORD_NO_LIVE` | `fleet` in a build without the `live` pack (the `CXER5095` precedent — refused at composition, naming the pack) |
| `CXER4965` | `E_COORD_ARG_INVALID` | the caller's fault: args failing `[args …]`, missing `actor`/`authority`, a malformed `[resolution]` or `[flow-lineage]` claim, a `skip` naming a step the document does not have, a malformed `[runner]` document (RULED: WF-33), a `fold` binding, an `[on …]` row claiming the reserved ingress path; `fill` answers that leave a slot open, answer no slot, or name no binder (composition.md §3.10, RULED: AA-7; flow-184) |
| `CXER4966` | `E_COORD_OPERATOR_REFUSED` | an operator act the run's state does not admit (RULED: WF-19, WF-25): `cancel` or `skip` where the pivot is already `:done`; `skip` of a `:done` step or of a pre-pivot step the pivot's compensability rests on; `resume` of a run that is not `:paused`; `pause` of a terminal run |
| `CXER4967` | `E_COORD_SUBFLOW_INVALID` | `validate`/`start`: a `flow=` reference that does not resolve, forms a cycle, or makes the run tree deeper than 32 (RULED: WF-22) |
| `CXER4968` | `E_COORD_CALENDAR_INVALID` | `validate`: a `calendar=` address that does not resolve or is not a `[business-calendar]` (RULED: WF-24) |
| `CXER4969` | reserved | the LAST code in the band — a further coordination code needs a `governance.md` §9.6 band extension, which is the deliberate brake on the §2.3 round cap |

Reused, never re-coded: `CXER1114` (CAS on the home stream), `CXER4950` /
`CXER4951` (pins), `CXER0271` (a step's capability denial at its effect
point), `CXER4714` / `CXER4715` / `CXER4716` (approval and commit
refusals), `CXER4713` (budget exhausted), `CXER46xx` (journal), `CXER497x`
(sched), `CXER371x` (signature verification), `CXER5002` (an un-negotiated
frame at the XSP layer).

**WF-42 mints NO code.** The out-of-record binding takes a guard's
`CXER4955` because it is the same domain rule read once; the non-ancestor
reference, the `[do …]`/`[compute …]` collision and the impure
`[compute …]` head take `CXER4952` because each is what that code already
means — a document whose structure cannot be satisfied, the family
`needs=`'s unknown, forward and cross-boundary names already sit in.
`CXER4969` therefore stays the band's one unspent code and §2.3's round cap
keeps its brake.

## §9. Performance and scale gates — `bench/flow` (RULED: WF-14)

Floors are set from the FIRST measurement and ratcheted like `bench/repr`;
the spec carries floors ("implementations MUST sustain ≥ …"), never bare
numbers, and none is written here before a measurement exists. The bench step
measures, on the `mem://` and `file://` substrates and over a served store (`sqlite://` is not a store location — `store.md`, cx-platform-store#144):

| Measurement | What it proves |
|---|---|
| transitions/s on ONE stream | the commit-lock ceiling |
| transitions/s across N streams, N ∈ {1, 8, 64, 512} | linear scaling until the store's own ceiling (§14.2's claim, for flows) |
| `start` → first effect latency | the runner law's constant |
| `advance` latency at run length 10 / 10³ / 10⁶ | flat past the snapshot interval (§4.11) — **W1-E exit**: flat latency needs the snapshot-anchored reader (`fold-record` from the last snapshot), which is wave item W1-E; until it lands `advance` is linear in run length and this row is unreached, said openly (RULED: 1265-PC-2) |
| `map` of 10⁵ items, `max-parallel` 10³ | wall time; the parent's transitions and bytes PER ITEM constant across N (§4.12); fleet freshness. **W1-E exit** for the large sizes — a map's wall time is dominated by the same per-`advance` read |
| racing advancers at 8 and 64 processes | one effect, no lost or duplicated transition |
| `fleet` over 10⁵ runs | materialize refresh cost and read latency |
| `rearm` over N pending timers after a restart, N ∈ {10, 10³, 10⁵} | the restore fold's cost, and that every pending timer is re-armed and every expired one fires exactly once (RULED: WF-27) |

The competitive comparison — this bench step against the published limits of the
comparator classes — is recorded in the ledger as a measured table when
the bench step exists, never as a sentence.

## §10. The readiness bar — the field, row by row

| Capability | Mechanism here | Gate that proves the row |
|---|---|---|
| definition as data | §2.1 | `validate` + `store put` + diff fixture |
| durable, crash-free, exactly-once | §2.2, §4.2 | dedup + resume fixtures; kill-mid-step fixture |
| no privileged engine; racing workers | §4.5 | racing-advancer pair (8/64) |
| parallel / conditional / wait / timers | §4.3, §4.4, §4.6 | matrix fixtures; mock-clock deadline fixtures |
| dynamic fan-out, tolerated failure | §4.12 | 10⁵-item map; tolerance pair |
| human tasks, approvals, forms | §4.6 | approval + human-task + decline fixtures; widget renders both |
| work management | §4.13 | claim race; reassign authority refusal; inbox lens fixture |
| agents as executors | §4.6 | agent-step tool projection; budget-exhausted hand-back |
| external events / callbacks | §4.6 `:peer` | adapter-completed step fixture |
| cross-company, no coordinator | §4.12b | two-journal fixture; ack verification; un-negotiated refusal |
| provable authority, attribution | §4.5 | `why-allowed` over a run; courier-holds-nothing negative |
| versioning + migration + preflight | §4.10 | dry-run classification triple; unmapped refusal |
| long histories | §4.11 | 10⁶-transition flat-latency measurement |
| fleet visibility, stall | §4.12a | stall predicate pair (timer pending / not); filter fixture |
| visual design + AI authoring | §4.17 | picture totality; no-op round-trip byte-identical; studio parity; the variants walk yields a valid flow; run/fleet overlays live |
| simulation | §3 `simulate` | `simulate` ≡ `advance` equivalence over a result table |
| decision tables | §4.14 (own landing) | the landing's fixtures, cited |
| connectors | #728 component 2 | that spec's fixtures, cited |
| throughput / latency | §9 | the ratchet step |
| simple, local, no service (the make / release / authoring cases) | §4.15, §4.16 | `cx flow run` with `file://` resumes after an interrupt; the three dogfood flows run green |

## §11. Conformance fixtures (to author with the implementation)

Under `conformance/platform/flow.cxd`:

- **The M5 checkout with an approval step and an agent step** (§2.1's
  document): run to `:pending` on `approve-large`; approve → `:done` through
  `place-order`; the agent step offered, completed by a tool call under
  bounds; `notify`; terminal; a second `start` answers `[deduped …]`; each
  of the three aggregate streams replays in isolation byte-identical (the
  journal-139 shape, re-pinned).
- The compensation triple and the uncompensatable conflict (journal-140/141
  shapes, re-pinned) — pre-pivot decline compensates in reverse;
  post-pivot failure is `:incomplete` then resumed tail-only; a failing
  compensator yields `:conflict` and `resolve :accept-forward` completes it.
- Guards: `when=` true / false (`:skipped` recorded); a guard addressing the
  store refuses `CXER4955`.
- Branch: join-all; one lane fails → the other lanes' `:done` steps
  compensated; pivot inside a branch refuses `CXER4954`; branch in branch
  refuses `CXER4952`.
- Map: the parent's transitions and bytes PER ITEM constant across N,
  asserted at the sizes where the per-item constant is proven; the 1 000-item
  run with `max-parallel` 10 is **W1-E's exit** (the snapshot-anchored reader
  — RULED: 1265-PC-2, and the ledger names that reader as the reason the
  large row is unreached, never a shrunken row);
  `tolerate=2` absorbs two failures, the third fails the map; a map body
  pivot when the parent has none is accepted, when it has one refuses;
  `max-parallel=` enforced from a seeded in-flight record (RULED: 1265-PC-3 —
  in the W1 profile a `:runner` child terminates inside its own start, so
  in-flight is 0 unless a child parks; W3's offered steps make the bound bind
  live).
- Deadlines and ladders under the mock clock: expiry with no ladder fails
  the step; two rungs then `:stalled`; a guardian grant on
  `escalation-exhausted` fires.
- Racing advancers: 8 processes over one run, one effect per step.
- Courier holds nothing: an advancer without a step's capability still
  advances; the step's PEP decision names the run's basis, not the courier.
- Migrate: dry-run classifies clean / drifted / refused; commit re-pins;
  `CXER4960` without a claim; `CXER4961` on an unmapped completed step.
- Work management: claim race → one `CXER4959`; release; reassign without
  authority over `to=` refuses; the inbox lens shows only the role's steps
  (the inbox row is W4's, with `fleet` — RULED: 1265-PW-2).
- Cross-company: two journals; a `:peer` step completed by a verified
  `step-ack`; a tampered ack `CXER4963`; a peer without the token
  `CXER4962` at validation.
- Fleet: counts by status; the stall predicate pair; `opts.where` filter;
  `CXER4964` in a live-less build.
- `simulate` ≡ `advance`: the same result table drives both; records equal.
- Every refusals-register row: a negative fixture naming its code.
- Delta/fold equivalence: the fold over transitions equals the shipped
  whole-record answer for journal-139's run.
- Local profile: `--ephemeral` completes a flow with no store artifact; a
  `file://` run interrupted mid-step resumes at that step on the next
  `cx flow run` (one effect); `validate` and `simulate` run with no journal.
- Picture totality: every fixture document renders; every drawn element
  resolves to a document address; the §4.17 layout rules pinned as golden
  text-form diagrams for the M5 flow and the three dogfood flows; the run
  overlay for a parked run; a no-op canvas round-trip is byte-identical;
  each `flow:*` edit command and its inverse; `flow:wrap` into a branch of
  a pivot step refuses `CXER4954` as a value on the canvas.
**Vocabulary round 2 (RULED: WF-18 … WF-26)** — a positive and a negative
fixture per letter:

- `until` (WF-18): a body that exits on iteration 1; a body that exits on
  iteration 3 with `iteration=` recorded and `$steps/<n>[iteration=2]`
  addressable; exhaustion at `attempts=3` yielding
  `:failed reason=:attempts-exhausted`, and the same document pre-pivot
  compensating (the canary-rollback shape); `every=` armed under the mock
  clock; an `until` with no `attempts=` refuses `CXER4952`; `until` in
  `until` refuses `CXER4952`; a pivot inside an `until` with `attempts=2`
  refuses `CXER4954`.
- `cancel` (WF-19): cancel pre-pivot compensates in reverse and ends
  `:cancelled`, with unreached steps `:cancelled`; cancel with a step
  `:running` records that step's outcome before compensating; cancel past a
  `:done` pivot refuses `CXER4966`; cancel of a parent cancels its map
  children and sub-flows; cancel of a terminal run answers the record
  unchanged.
- `needs=` (WF-20): three independent steps and a joining step activate as
  a DAG with one wait, not three; a non-level-structured DAG completes with
  fewer waits than the equivalent nested `branch` document (both documents
  in the fixture); an unknown, forward, or cross-boundary `needs=` name
  refuses `CXER4952`; a `depends-on=` attribute still refuses `CXER4952`.
- `quorum=` (WF-21): three offerees, two acts complete the step, the third
  act on the `:done` step refuses `CXER4958`; `quorum-met=1` visible
  between them with a `[concurrence …]` child; one decline of three with
  `quorum=2` still completes; two declines record
  `:declined reason=:quorum-unreachable`; a role of one with `quorum=2`
  records `:failed reason=:quorum-unsatisfiable`; `quorum=2` with
  `to=principal:` refuses `CXER4952`; a T2 act inside a quorum step needs
  its M-of-N co-signature on EACH approval.
- Sub-flows (WF-22): a parent parks on a child run and completes when the
  child does, correlated by run id; the child's `[args …]` checked at
  validation; the parent's compensation compensates the child in reverse;
  two pivots across a reference refuse `CXER4954`; a cycle, an unresolvable
  address and depth 33 each refuse `CXER4967`; a step with both `flow=` and
  `[do …]` refuses `CXER4952`; `[flow]` inside `[flow]` refuses `CXER4952`.
- The notify rung (WF-23): a `[notify]` rung fires, records `:reminded`,
  leaves `offered-to=` unchanged and the ladder continues; a `[to]` rung
  after it transfers the offer; a rung carrying a `[do …]` refuses
  `CXER4952`.
- `calendar=` (WF-24): a 4h deadline armed 15:00 Friday expires 11:00
  Monday under a 09:00–17:00 Mon–Fri calendar; a holiday and a closure each
  push the instant; the resolved instant is recorded at activation and the
  run replays byte-identically; an inner `calendar=` overrides the
  document default; an unresolvable or non-calendar address refuses
  `CXER4968`.
- The operator verbs (WF-25): `pause` suspends an armed deadline and
  `resume` re-arms the remainder (mock clock: the deadline does not fire
  during the pause and fires the correct interval after resume); `skip`
  records `reason=:operator` with the operator's actor and authority and
  activates successors; `skip` of a `:done` step and `skip` of a pre-pivot
  step the pivot depends on each refuse `CXER4966`; `resume` of an
  unpaused run refuses `CXER4966`; `retry-now` re-attempts a `:failed`
  step where an empty `advance` tick does not; each verb's transition
  appears in `fleet` and on the run overlay; a courier without the
  operator's grant is denied at the PEP.
- `attempts=` (WF-26): two failures then success, with `attempt=` recorded
  and ONE effect per successful attempt; exhaustion at 3 yielding
  `:failed reason=:attempts-exhausted` into compensation and into the DLQ
  binding; `every=1w` armed under the mock clock and measured in
  calendar-open time when a `calendar=` is in scope; `attempts=` on a
  command without `[idempotent]` refuses `CXER4952` naming the verb; a
  `backoff=` attribute still refuses `CXER4952`; an err carrying
  `retry-after=` LONGER than `every=` waits the err's value and one carrying
  a SHORTER one still waits `every=` (RULED: 1334-SEAM-a rule 2), with the
  wait actually taken recorded on the transition; `every=` with no
  `attempts=` refuses `CXER4952`.
**Liveness and the standalone runner (RULED: WF-27, WF-28)** — every one of
these crosses a process boundary, which is what the W1 timer fixtures do not:

- A pending `deadline=`, a process restart, `rearm` at boot: the timer is
  re-armed and fires. **The negative that pins the defect this ruling
  fixes:** the same restart WITHOUT `rearm` reports every `[sched-intent …]`
  orphaned in the `[restore-report …]` and fires nothing.
- A deadline that ELAPSED while the process was down fires exactly once at
  boot, carrying its ORIGINAL instant in `[timer-fired … at=]`, not the boot
  instant; a two-rung ladder whose first rung also elapsed passes both rungs
  in one advance, in instant order.
- An `every=` cadence missed across a day of downtime fires ONCE and resumes
  (`:coalesce`), not once per missed occurrence.
- `cx flow run` states no liveness: a parked run's deadline does not fire
  while no process holds the journal, and the NEXT `cx flow run` of the same
  command line finds the run by its derived id and fires what is due.
- **The one-law gate (RULED: WF-28b):** one flow, the same acts, run once
  under `cx flow run` and once under `cx flow serve` — the two journals'
  transitions are byte-identical. The host arm is normative with it: the same flow delivered to `cx flow serve` and to the deployment host over `webhook` and over `intent` yields byte-identical transitions; a `fold` and a `file` row refuse at host boot by name.
- Each of §4.24's FOUR served kinds starts a run under `cx flow serve`; a
  `fold` binding refuses `CXER4965` naming its landing (RULED: WF-36), and a
  `file` binding presented at the deployment face is REFUSED naming the reason.
- **The nonce rule, per kind (RULED: WF-31)** — a webhook delivered THREE
  times starts ONE run and performs one effect per step; a daily schedule
  starts one run per day; the same file bytes reappearing start nothing and
  changed bytes start a run; an intent replayed from the same `stream`+`seq`
  starts one run. Each is the same assertion against a different kind.
- `start=` resolves against `[docs …]` and the fetched bytes are verified
  against the address; a mismatch refuses (RULED: WF-30). A malformed
  `[runner]` document refuses `CXER4965` (RULED: WF-33).
- The runner holds only `flow`: a step whose act needs a capability the
  runner was not granted is denied at the act's effect point (`CXER0271`),
  and the denial names the RUN's basis, not the runner's.
- Round-2 picture totality: every construct above renders, the `until`
  frame carries its bound, the `needs=` edges are drawn, a sub-flow node
  carries the child address, and a paused run's overlay marks the whole
  picture.
- The three dogfood flows (§4.16) each validate, simulate every path, and
  run green against `file://` — the release pipeline's tag step is the pivot
  and a decline at cut approval compensates the build artifacts; a
  `depends-on=` attribute refuses `CXER4952`.

**The record binding rule and the transform step (RULED: WF-42)** — the
family is authored ahead of the runner code, `gate=advisory` until it lands:

- A `[do …]` field bound to `$steps/<name>/result/…` is resolved at
  activation and the RESOLVED intent is what the step records — the
  recorded `[do …]` names no path.
- A binding addressing outside the record (`$store`, `$now`, a journal,
  another run) refuses `CXER4955`, the guard's own code and the guard's own
  message shape.
- A binding naming a step that is not a `needs=` ancestor — a later
  sibling, and a step in another lane of a `branch` — refuses `CXER4952`
  naming both step names.
- A transform step's `[result …]` is read by a later step's binding and by
  its guard, exactly as an act's result is.
- The same under an `until`: the latest iteration by name and an earlier
  one by `$steps/<name>[iteration=N]`.
- An impure `[compute …]` head — a resolver row with no `pure=`, and a row
  naming a command def — refuses `CXER4952` naming the def; a step carrying both
  `[do …]` and `[compute …]` refuses `CXER4952`.
- The two-connector shape end to end: one feature's verb, a transform step
  between, a second feature's verb whose intent is bound from the
  transform's result — neither feature naming the other, and neither
  naming `flow` (§6.1; RULED: #728 CK-6).

## §12. Edit map at W1 (approved-spec edits, ruling-gated)

LANDED at W1 (2026-09-04), every row, in the same change as the cutover:

| File | Edit |
|---|---|
| `platform/journal.md` | the two `saga-run` / `saga-status` signature lines retired; a one-line pointer to this module's section title |
| `xap/xap.md` §13, §14.2 | "#789's flow-as-document vocabulary" → this module by section title; the saga-record sentence retargeted to `flow-run` |
| `process/governance.md` §9.6 | the `CXER4950–4969` row's prose names this module as the tail's occupant (codes listed here, not there) |
| `docs-src` | the saga sentence follows the rename |
| `conformance/platform/journal.cxd` | journal-139/140/141 moved to `flow.cxd` under the new heads; journal-142's replay-isolation negative re-vehicled onto ordinary appends and renamed off the retired word |
| `misc/cli.md` | the `cx flow` subcommand family, its flags and exit codes (§2.6, §3.10, the exit-code matrix; §4.15); `cx flow serve` and its flags (§4.23) |
| `.gitignore` | `.cx/flow/` |
| `stdlib/time.md` (round 2) | the `[business-calendar …]` value and its two pure open-time functions — the named landing WF-24 places in `time`, not here; `flow`'s `calendar=` is inert until it lands |
| `process/governance.md` §9.6 (round 2) | `CXER4966`/`CXER4967`/`CXER4968` registered before first use; `CXER4969` recorded as the band's last free code |

## §13. Graduation checklist (executor → user G3) and implementation exit

Two lists, because they are two gates. G3 (`governance.md` rule 13.3) is
the owner's approval to move this file to `spec/03-approved/stdlib/`; it
is a decision about the TEXT and follows the specs-before-implementation
gate, as `tar.md` and `scim.md` did (graduated with their rulings, ahead of
their implementations). The implementation exit is #1265's, and every row
of §10 is proven there, not here.

**Graduation (G3) — spec-side, this branch:**

- [x] G1 section-citation audit run 2026-09-03: every `file §N` citation in
      this document resolves to a heading in the cited approved spec; every
      reused CXER code exists.
- [x] WF-0..WF-17 tokens present at every clause they govern (audited
      2026-09-03: every ruled subsection of §1, §2 and §4 carries its
      `RULED: WF-n` token; all eighteen ids appear).
- [x] #1260 RULED (a) 2026-09-03 —
      `ledger/rulings_2026_09_03_canonical_act_form_1260.md`, CA-1..CA-3
      under the standing letter-acceptance rule (CA-4, the host cutover's
      sequencing, stays with the owner) — and the act form flipped: a step
      carries `[do 'ns/verb' [field value]…]`, the run's `[args …]` record
      is child form; the approved text carries no form known to change.
- [x] Owner G3 2026-09-03 ("2a"): the file moved to
      `spec/03-approved/platform/flow.md`, the catalog row and the §3.2 entry
      landed in `stdlib/README.md` Tier D, and `status=working` flipped to
      `approved` (not `current`: the catalog gate reads `current` as
      implemented — `current` lands with #1265 W1's bundle; §1.1 keeps
      saying what is shipped).

**Implementation exit — owned by #1265, one wave at a time:**

- [ ] #1265 opened by the owner; decision tables #1266 landed or explicitly
      sequenced behind.
- [ ] #1210 option 1 landed (the host hands the runner the tenant's
      journal); #1231 fixed (W1 prerequisite).
- [x] §8 codes registered in `governance.md` §9.6 before first use (the
      `CXER4950–4969` row names this module as the tail's occupant, 2026-09-04);
      §12 edits landed in the same change as the cutover (W1 packet D).
- [ ] §7 matrix complete; every ❌ / — justified; fixtures per cell.
- [ ] §9 bench step exists with first-measurement floors recorded in the ledger.
- [ ] §10 every row's gate green.
- [ ] G1 drift audit at exit: every section citation above opened and
      verified again.

## Identity-epoch membership

ADDITIVE. Flow documents, transitions, records, lineage claims and step
acknowledgments are new values under the frozen preimages; no Tier-1 or
Tier-2 address or canonical byte moves. The saga-name cutover renames
heads in fixtures, not identity rules.
