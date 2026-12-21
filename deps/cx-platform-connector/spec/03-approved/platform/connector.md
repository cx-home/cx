# `cx-platform/connector` — the connector kit: the one engine every connector feature runs on, and the vocabulary it reads

```cx
[module-meta name=connector ring=2 tier=D status=current
  [standard ref='RFC 9110' title='HTTP Semantics (status classes, the Retry-After header, idempotency of a method as a protocol claim and not an endpoint one)']
  [standard ref='RFC 8288' title='Web Linking (the Link header this module walks; obsoletes RFC 5988, which CK-9 names)']
  [standard ref='RFC 6749 §4.4' title='The OAuth 2.0 Authorization Framework — Client Credentials Grant (the machine token oidc:client-credentials mints)']
  [standard ref='RFC 3339' title='Date and Time on the Internet: Timestamps (every instant this module records)']
  [standard ref='OpenAPI Specification 3.1.0' title='The document shape §6.3 ingests into a connector feature package skeleton']]
```

**Status:** Current. Authored 2026-09-13 for **#1430**, and IMPLEMENTED on
2026-09-13 in the same issue: `stdlib/connector.cx` (the module, every decision
of §6.1 in it) plus `vcx/platform/stdlib_connector.v` (the capability check at
the effect point, the open handle registry, the token cache, the spend ledger
and the handle resolution) — at which point `conformance/platform/connector.cxd`
flipped from `advisory` to `enforced` and `status=new` to `current`. Authored (#728 component 2) under
**RULED: 728-CK-1 … 728-CK-10** (`ledger/rulings_2026_09_06_connector_is_a_feature_728.md`,
`ledger/rulings_2026_09_06_connector_open_items_728.md`) and **RULED: 1085-e**
(`ledger/rulings_2026_09_13_mail_hosting_deferred_connector_line_1085e.md`), every
decision recorded before this document existed.

The corpus was written **before the implementation** — `conformance/platform/connector.cxd`
existed and was red by construction while §1–§15 were the only thing that fixed
a value (§10), and that red list WAS the implementation worklist. The module row
in `conformance/gates.cxd` is `enforced` as of the commit that landed
`stdlib/connector.cx` + `vcx/platform/stdlib_connector.v` — the `audit` precedent
of #1422, the `sasl`/`smtp`/`imap` precedent of #1085, the `mailbox` precedent of
#1413.

**Placement, stated before the spec rather than discovered after it (OL-15).**
The platform group — the module opens sockets. Namespace `cx-platform/connector`
today and **`cx-platform/connector`** after #1427; this document is written so
that the rename is the *only* change — no normative sentence names the
`cx-stdlib/` prefix, and the prefix appears only inside `[?lib …]` examples.
No V code of its own (RULED: RS-25), source `stdlib/connector.cx`, corpus
`conformance/platform/connector.cxd` (`ring=2`), band `CXER6300–6399`. #1427
phase 1 has landed, so that placement is not prose here: it is this module's row
in `registry/modules.cxd` — `ring=2 ns=cx-platform`, spec, corpus and source
present, `code=none` — and `make placement-gate` refuses a tree
where any of the four dimensions disagrees with it (RULED: 1427-f, OL-15). The
distribution-plane face — the `cx-connector` **library package** a connector
feature `requires` (CK-5) — is §2.8; it is a package around this module, not a
second implementation.

Siblings: [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md), which owns every byte on the wire and whose
`[request]` / `[response]` elements are the only shapes this module builds or
reads; [`oidc.md`](../stdlib/oidc.md), which owns the token dance including the machine
grant (CK-7); [`url.md`](../stdlib/url.md), which owns every URL this module composes;
[`json.md`](../stdlib/json.md) and [`jsonschema.md`](../stdlib/jsonschema.md), which own bodies and
their validation; [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md), which records every outbound call
(§4.4); [`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md), which is the adapter stream ingested records
land on; [`code.md`](../core/code.md) §10.2, whose resilience directives ARE the
retry, backoff, rate-limit, circuit-breaker and timeout of this kit — this module
writes none of them; and
[`xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md)
§1.1/§1.2/§6.3 plus
[`xap_schemas/feature.cxs`](../xap/xap_schemas/feature.cxs), which own the
package kinds, the runtime contract, the projection rule and the `[gateway]` /
`[paginate]` / `[verb via=]` declarations this module reads.

Four more siblings arrive with 1430-c's transports, each behind an adapter of
§3.9 and none of them known to the engine:
[`db_access.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/core/db_access.md), which already owns every database
connection (`kind=db`, #1455); the `graphql` codec (#1429); the `soap` codec
(#1456); and the `sftp` protocol module (#1457).

**How to read a normative sentence here.** Every sentence in §1–§9 is a claim a
conformance case can fail, and §10 names the family that grades it; §15 holds the
two together and is itself gradeable — a capability, a bound or an error code
with no section or no case family is a **defect in this document**, not a note. A
paragraph or block marked **(illustrative)** is not graded and states a
rationale, a comparison or an example.

---

## §1. Scope

`cx-platform/connector` is the **kit**: one engine that executes a connector
feature's declared transports, and the vocabulary that declaration is written in.
It is what makes a thousand connectors cheap to write correctly, and it is not
any of those connectors.

A connector **is a feature** (RULED: CK-1) — a `kind=feature` package whose
grammar is an external system's nouns and verbs, whose `[source]` `[gateway]`
rows are its transports (CK-2), whose `apply` delegates to this kit, and whose
`readout` folds what it ingested. There is no connector document, no fourth
package kind, and no second install gate. What scales from "read their data" to
"a full first-class headless citizen" is how much of that one package is data
versus code — CK-1's five rungs — never which framework you picked.

### §1.1. Boundaries — what the kit owns, what it does not, and the line 1085-e drew

| Owned here | Owned elsewhere |
|---|---|
| The walk: pagination as a kind's registered styles under one stop rule (§2.2, §3.2, §3.9) | The bytes: the kind's own protocol module builds, sends and parses them — `http` for `kind=http`, `db_access` for `kind=db`, and so for each (§3.9, I-13) |
| The classification of a response into a value or an `[err … retry-after=]` (§3.3) | The waiting: `[?retry]` computes the backoff and sleeps (`code.md` §10.2.1) |
| The budget arithmetic a tenant's rate-limit window is decided by (§3.4, §4.3) | The limiter: `[?rate-limit]` holds the token bucket (`code.md` §10.2.5) |
| Obtaining and re-minting a gateway's token on a cadence (§3.5) | The grant itself: `oidc:client-credentials` (CK-7) |
| Declarative request signing — a scheme NAME becomes a signed request (§2.6) | The primitives: `crypto` computes every MAC and digest |
| Schema discovery and its bounds (§3.6) | Validation: `jsonschema` decides whether a body conforms |
| The pure transform OpenAPI document → connector feature package skeleton (§6.3) | Publishing, sealing, signing, pinning, installing: the distribution spec |
| The record of every outbound call (§4.4) | The sink: `audit` owns the record shape and `journal` owns its durability |

**The line (RULED: 1085-e, 1430-c, 1430-e).** CX owns the **protocols and
connection methods** and this **kit**. The kit EXECUTES every connection type
that has or gets a protocol module this release, and each one is an **adapter**
behind the one walk/classify/budget contract of §3.9 — not a second engine and
not a second kit. A kit that executed one transport would be a client library
(RULED: 1430-c).

| `kind=` | Over | Issue |
|---|---|---|
| `http` | `http` — the engine this document's §2 and §3.1–§3.6 specify | #1430 |
| `db` | `core/db_access.md`, every backend the build carries (RULED: 1455-a) | #1455 |
| `graphql` | the `graphql` codec module over `http` | #1429 |
| `soap` | the `soap` codec module over `http` | #1456 |
| `sftp` | the `sftp` protocol module | #1457 |
| `ftp` | the `ftp` protocol module — FTP and FTPS, one file-surface contract shared with `sftp` | #1458 |
| `webhook` | inbound, over `[?http-service]` | #1460 |
| `stream` | WebSocket and SSE over `http` — the upgrade is `http.md` §3.7, the frame codec is `cx-stdlib/ws` (RULED: INT-19) | #1461 |
| `imap` | the shipped `imap` module — the `mail` row of 1430-e is a SOURCE and a SINK, and each is an adapter of its own (§3.16, §3.17) | #1462 |
| `smtp` | the shipped `smtp` module — the sink half of the same row | #1462 |
| `bus` | the shipped `fabric` — NATS through its bridge today, and Kafka, AMQP and MQTT as declared backends inside this kind when each is scheduled (§3.18.1, RULED: 1430-d) | #1463 |

**Specified, and executing.** 1430-c and 1430-e name the rows above as the
kinds this release's kit executes — ten rows of the decision, of which `mail`
lands as the TWO adapters a mailbox and a submission server actually are, so
eleven sections in all. What is WRITTEN today is `http` — whose
adapter is §2 and §3.1–§3.6, with §3.9.8 separating its protocol facts from the
core's — `kind=db`, whose adapter section is §3.8 (#1455); `kind=webhook`,
whose adapter section is §3.10 (#1460) and which is the first INBOUND transport
the contract carries; `kind=graphql`, §3.11 (#1429), the first whose failures
arrive inside a `200`; `kind=soap`, §3.12 (#1456), the one whose failures
arrive behind a `500` and which therefore proves §3.9.5's rule from the other
side; `kind=sftp`, §3.13 (#1457), the one that lands four of §3.9.5's six
breaks at once and carries TWO escapes rather than one; `kind=ftp`, §3.14
(#1458), which instantiates the SAME file-surface contract `sftp` does
([`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md), RULED: 1430-e) and is therefore the
section that shows what "one adapter per kind" buys when two kinds share a
contract; `kind=stream`, §3.15 (#1461), the first whose CONNECTION outlives
the call and whose bound is therefore a duration and a byte budget rather than
an item count; `kind=imap`, §3.16 (#1462), the first SOURCE that can declare its
own cursor space void; `kind=smtp`, §3.17 (#1462), the first SINK, where a
verb is a delivery and the walk is therefore one page; and `kind=bus`, §3.18
(#1463), the first whose page ARRIVES rather than being fetched and must then
be acknowledged, so that its position exists both as a continuation and as a
consumer group's committed offset. **All eleven are written** (RULED: 1430-c,
1430-e, INT-19).

A kind whose client CX does not have — grpc, kafka, amqp, mqtt, ldap, object
storage, odata, a filesystem, raw TCP — is in the catalog at **§3.9.9** and is
**not** in this release: a kind costs one adapter, but a kind CX has no module
for costs a module first, and a module is a placement decision and a spec the
owner reads (RULED: 1430-e). The catalog keeps those visible without pretending
they are cheap, and gives each one its placement decision before its spec rather
than after (OL-15). CX ships **one example connector, end to end, against an in-tree mock
endpoint** (§13) plus whatever CX itself needs internally — and nothing else. A
CRM, a ticketing API, a mail provider's proprietary API, a directory graph are
the **consumer's**, built on CX's protocol modules and this kit. This is not a
deferral and is not a gap: it is invariant **I-9** below, stated as a guarantee
the kit owes rather than a list CX declined to write.

**What CX needs internally, by grep (2026-09-13).** The tooling speaks to
exactly one external HTTP API today — the issue tracker, through the `gh` CLI in
`scripts/` — and it speaks to it as a **subprocess**, never as a CX HTTP client,
so nothing in the tree is a connector feature waiting for this kit. The
registries a build reads are git remotes and the store, not REST endpoints. **No
internal connector is named by this document**, and one that later becomes
necessary arrives as an ordinary feature package under the same rules as a
consumer's.

### §1.2. Invariants

- **I-1 — a connector is a feature, and never a second kind of anything.**
  No `[connector]` block, no connector document, no connector catalog, no
  per-connector scheduled unit. A connector is published, signed, pinned,
  installed, narrowed (`instance of=`) and composed over through the one gate
  every feature meets (RULED: CK-1).
- **I-2 — the SHAPE is in the feature, the BINDING is in the deployment.**
  `[gateway]` and `[paginate]` say what transports a feature HAS and how each
  walks; this deployment's base URL, sandbox-versus-production, this tenant's
  credential handle and this tenant's budget are deployment data
  (distribution spec §6.3.1). Neither may be read from the other (RULED: CK-2).
- **I-3 — one system is one feature, however many ports it offers.** A REST
  API, an SFTP drop, a message bus and a change feed are four `[gateway]` rows
  of one feature. Splitting a system into features by transport is refused by
  this document as a design error; splitting a large system by **vocabulary**
  (two authority boundaries) is ordinary (RULED: CK-2).
- **I-4 — the engine writes no resilience.** Retry, backoff, jitter, rate
  limiting, circuit breaking and timeouts are the shipped directives of
  `code.md` §10.2, declared around the call by the one wrapper in §3.1. This
  module contains no retry loop, no sleep and no token bucket. A second retry
  loop under the first is the double-counting CK-8 refused (RULED: CK-5, CK-8).
  A paced wait (§3.4) is a `[?retry]` this module parameterizes around step 3
  of §3.1, and it is the only `[?retry]` outside step 5's envelope: it sleeps the
  directive's `delay=`, sends nothing twice and counts no attempt
  (RULED: SPEC-1 (5)).
- **I-5 — a credential VALUE never appears in a feature document, a gateway
  row, a URL, a log line or an audit record.** A gateway declares an auth
  SCHEME naming a handle; the deployment binds the handle; the value is
  resolved at the effect point and is never rendered. A value found in a
  declaration refuses `CXER6310` at validate and again at open — fail-closed at
  both ends, because the two readers are different processes.
- **I-6 — every walk is bounded.** `max-pages=` is required on every
  `[paginate]`; a walk that reaches it yields what it has AND an `[err
  code=cx-err:CXER6302 pages=N]` on the failure channel. A silent truncation is
  never an outcome (RULED: CK-9, the WF-18 reason).
- **I-7 — nothing a remote system says becomes a header, a host or a
  capability.** A cursor, a `Link` target, a redirect `Location` and a
  discovered schema are DATA. A continuation that would change the request's
  host refuses `CXER6319`; one that would forge a header refuses `CXER6311`.
- **I-8 — ingestion never infers an idempotency claim.** OpenAPI ingestion
  emits no `idempotent=`: it emits an authoring TODO per verb, and a person who
  has read the vendor's documentation sets it. Deny-by-default is intact —
  every ingested verb refuses `attempts=` until someone declares it safe
  (RULED: CK-4b, WF-26).
- **I-9 — the kit is complete without CX writing a connector.** A consumer can
  build a connector to any system CX has never heard of, over any kind the kit
  executes, using only: the `[gateway]`/`[paginate]` vocabulary (§2), this
  module's eighteen verbs (§6), the protocol modules, and the deployment
  binding (§4) — no CX change, no CX release, no CX permission. Over a protocol
  CX has never heard of, the addition is an ADAPTER and nothing else: one spec
  section, one corpus section, one V file, one registry row, and no change to
  the core (§3.9.7, RULED: 1430-d). §15's checklist is the proof obligation for
  both sentences, and the example connector (§13) is the worked demonstration
  of the first (RULED: 1085-e).
- **I-10 — a connector feature never depends on `flow`.** Its verbs are emitted
  by any emitter through the one PEP; its ingestion runs on the host's or
  runner's cadence with no run in existence. Flow depends on features; a
  feature never depends on flow (RULED: CK-6, §12.3).
- **I-11 — one road to a verb.** A feature package loaded as a module projects
  one command def per grammar verb, and that def calls the same `apply` the XAP
  host calls. A connector reached from a program, from a flow runner and from a
  XAP host is one act with three faces (RULED: CK-3).
- **I-12 — a connector's reach is its own.** Every invocation of a feature's
  `apply` and ingest runs inside the deny narrowing computed from the
  deployment's gateway bindings; a feature reaching another feature's host
  refuses `CXER0271` naming it (RULED: CK-10, §4.5).
- **I-13 — the engine never sees a transport's bytes, and a connection's
  details are never flattened.** Every kind-specific fact — how a call is
  built, how a failure reads, what a page's continuation is, what a schema
  document looks like — lives in that kind's adapter, and the core carries the
  adapter's `[link]`, `[call]` and `[outcome]` elements without reading inside
  them (§3.9.1). What makes one connection different from another is therefore
  FIRST-CLASS where an operator can see it: a database's isolation level, an
  SFTP host key, a GraphQL operation name and a SOAP action are declared in
  their kind's `[gateway]` fragment and recorded in their kind's audit detail —
  never flattened into a generic `option=` or a `doc=` string, and never
  dissolved into a vocabulary that fits every protocol by describing none
  (RULED: 1430-d).

### §1.3. Named landings — spec'd here, unbuilt elsewhere, each with its consumer

These are not deferrals of this document's own work. Each is a sentence this
document depends on that is written in ANOTHER spec and not yet in the
evaluator; each names the issue that lands it and what this module does
meanwhile. A named landing that acquires no consumer is a defect.

| Landing | Where it is written | State on this tree (grep, 2026-09-13) | What this module does until then |
|---|---|---|---|
| `[?retry]` honors `retry-after=` on the err | `code.md` §10.2.1 (RULED: CK-8) | the backoff computation landed (#1331 CLOSED, `retry_backoff_ns` / `retry_jitter_ns` in `vcx/code/eval.v`); the `retry-after=` read did NOT — §10.2.1's own implementation-status note says so | `classify` (§6.1) still sets `retry-after=` on the err: the attribute is correct data the moment the directive reads it, and until then the wait is the backoff alone — never shorter than it would have been, only sometimes shorter than the server asked |
| The projected command def per verb | distribution spec §1.2 (RULED: CK-3) | the RULE is normative on this tree; the loader projection is unimplemented | §6.2's `run` is called from the feature's own `apply`, which the XAP host reaches today; the program face arrives with the projection and needs no change here |
| `[verb idempotent=]` reaching `attempts=` | `feature.cxs` (RULED: CK-3), `flow.md` WF-26 | the attribute is in the schema and marked NAMED LANDING there; its consumer is unbuilt | ingestion still emits no claim (I-8); the attribute is authored and carried |
| The secret-handle-as-capability slice | #728 component 6, landed by `cx-platform/secrets` (RULED: SEC-1) | LANDED — every resolution is an `authz check` on `secrets:resolve <handle>` for this module, through [`secrets.md`](https://github.com/cx-home/cx-platform-secrets/blob/main/spec/03-approved/platform/secrets.md)'s one resolve seam (`secrets-015`) | §4.2 step 3: `open` resolves every bound handle through the seam at boot and every effect point resolves again for its one request; `CXER6310`/`CXER6309`/`CXER6311` still hold the line that a value is never a declaration and never rendered |
| The `[gateway]` element split into a core and a kind fragment (§3.9.3) | `feature.cxs` (RULED: 1430-d) | the schema still validates the WHOLE gateway centrally: `[gateway]` carries `doc=` beyond 1430-d's six, `[elem paginate]` hangs off it, and `[paginate style=]` is a closed core enum of `http`'s four — so a kind's own style does not validate there yet | `validate` (§6.1) is this module's own checker and applies §3.9.3's rule today, including `CXER6301` for a style the gateway's kind never registered; the XAP schema's own split lands with the kind table in the engine's code phase (#1430), and until then a kind-specific style is refused by `feature.cxs` before this module sees it |

### §1.4. The consumers, and why this is a module and not library code inside each connector

Four readers, today:

1. **A connector feature's `apply`** — the one caller of `run` and `walk`. This
   is the whole point: `apply` is three lines, and every hard thing (the walk,
   the classification, the budget, the token, the record) is here.
2. **A connector feature's ingest** — the same engine on the host's or runner's
   cadence, appending to the feature's adapter stream under the declared rung.
3. **The build-time ingester** — `cx pkg ingest-openapi` (§6.3) is this module's
   pure half with a CLI around it; fixture in, canonical package out, no
   network.
4. **An agent** — through the verb-to-tool projection (§5), which reads the
   feature's grammar and never this module directly.

Three copies of a pagination walk in three connector packages is three
re-verifications and three drifts (CK-5 refused (c) for exactly this). One
module, one corpus, one attack surface.

---

## §2. The declaration — what a connector says, and where

### §2.1. `[gateway]` — one transport, declared once

A `[gateway]` row is a child of the feature document's `[source]` stack
(`feature.cxs`), and it is the only place a connector names a transport.

```cx
[source
 [gateway name=acme-api kind=http priority=1 auth=client-credentials rung=snapshot-diff
   doc='the vendor REST API — the primary channel'
   [paginate style=cursor max-pages=200 path='/next_cursor' param=cursor]]
 [gateway name=acme-drop kind=sftp priority=2 rung=snapshot-diff
   doc='the nightly file drop — the failover channel']]
```

| Attribute | Required | Meaning |
|---|---|---|
| `name=` | yes | the gateway's local name; a `[verb via=]` and a `[sensor via=]` name it |
| `kind=` | yes | the transport, deliberately not an enum so a new one plugs in with zero schema change. The kinds this module EXECUTES are §1.1's table — `http`, `db`, `graphql`, `soap`, `sftp`, `ftp`, `webhook`, `stream`, `imap`, `smtp` and `bus` in v0.18 — each an **adapter** under §3.9 (RULED: 1430-c, 1430-e), of which `http` (§2 and §3.1–§3.6), `db` (§3.8), `webhook` (§3.10), `graphql` (§3.11), `soap` (§3.12), `sftp` (§3.13), `ftp` (§3.14), `stream` (§3.15), `imap` (§3.16), `smtp` (§3.17) and `bus` (§3.18) all have their adapter section written; an operator's own kind joins them by adding an adapter and nothing else (§3.9.7). A kind with no adapter registered in this build is not an error at validate — it is a gateway another module or a coded bridge serves (CK-1 rung 4) — but `plan`, `run`, `walk` and `describe` through it refuse `CXER6326` naming the kind, because a transport nobody executes must fail loudly rather than quietly do nothing |
| `priority=` | no | lower is preferred; redundant gateways are the primary-API-plus-nightly-drop case |
| `auth=` | no | the scheme, from §2.5's closed set. Names a CAPABILITY, never a value (I-5) |
| `signing=` | no | the declarative signing scheme, §2.6's closed set |
| `rung=` | no | what this gateway's ingestion DECLARES about its guarantee, from `live.md` §8's closed atoms (`complete-ordered`, `coalesced-rescan`, `snapshot-diff`). A value outside them refuses `CXER6321` |
| `[paginate]` | no | the gateway's default walk, §2.2 |

**The six attributes above are the CORE's, and they are all of them**
(RULED: 1430-d). Every further attribute or child a gateway row carries is
validated by the schema fragment its own `kind=` declares (§3.9.3 row 1) — a
`kind=db` gateway's isolation level, a `kind=sftp` gateway's known-hosts
handle, a `kind=soap` gateway's service and port. A seventh attribute on the
core element is a protocol fact that has escaped into the core, and the kind
table's registration check is where that is caught. `doc=` is the one carried
exception: `feature.cxs` has always allowed a free-text note on any gateway, it
says nothing about a transport, and nothing reads it.

**A gateway declares no endpoint, whatever its kind.** There is no `base-url=`
attribute and there will not be one: a base URL is this deployment's fact, it
differs between sandbox and production, and a feature document that carried one
could not be installed twice (I-2). The same holds for every kind's own form of
"where" — a backend handle, a host, a service address — and §4.6 is where all
of them live, one row per kind.

**`[verb via=]`** names the gateway a verb's effect travels through — the exact
analog of `[sensor via=]` for a noun's reading. A `via=` naming no gateway of
this feature refuses `CXER6322` at validate. A verb with no `via=` in a feature
with exactly one gateway uses it; with more than one, the absence refuses
`CXER6322` as well — an implicit choice among transports is the kind of silence
that sends a write to the read replica.

### §2.2. `[paginate]` — registered styles, one stop rule (RULED: CK-9, 1430-d)

`[paginate]` is a child of `[gateway]` (the gateway's default) and may be
overridden by a `[paginate]` child of a `[verb]` (that verb's walk).
`max-pages=` is REQUIRED on every one of them, and the **stop rule below is the
core's and is the same for every style of every kind** (§3.9.2).

**`style=` names a style of THIS gateway's kind.** The seven styles in the table
that follows are `http`'s registered styles; each other kind registers its own
in its own section and they are resolved within that kind (§3.9.3 row 2), so
the same short word means the right thing in both places and no kind needs a
prefixed second name. The styles registered today, and the first four examples
1430-d named:

| Kind | Style | Its continuation |
|---|---|---|
| `http` | `cursor`, `page`, `offset`, `link`, `next-url`, `body-cursor`, `header-cursor` | the table below |
| `db` (#1455) | a cursor COLUMN — the last row's key, carried as a query parameter | the keyset the next statement resumes from |
| `sftp` (#1457) | a directory listing, walked in the `page` shape | the next slice of the listing |
| `ftp` (#1458) | `listing` — the SAME directory listing `sftp` registers, the same attributes and the same continuation, because `style=` names a style of THIS gateway's kind (§3.14.2) | the last entry name in the slice |
| `graphql` (#1429) | `connection` — a connection's `pageInfo`: `endCursor` with `hasNextPage` (§3.11.2) | the cursor the connection hands back |
| `soap` (#1456) | `cursor` — a cursor in the BODY: `path=` names the element that carries it and `param=` the element the next request carries it in, never a query parameter (§3.12.2) | the value the response body carries |
| `stream` (#1461) | `resume` — the RESUME TOKEN, read from where `resume=` names: a header, the SSE `id:` field, or a CXPath over the event. A cursor that never pages backward (§3.15.2) | the token of the last event in the drain |
| `imap` (#1462) | `uid-range` — a page is a UID RANGE and never a sequence number, with the MODSEQ or the UIDNEXT as the resume point ABOVE it (§3.16.2) | the last UID in the page |
| `smtp` (#1462) | `delivery` — a verb IS a delivery and a delivery has no second page, so the walk is one page (§3.17.2) | always absent |
| `bus` (#1463) | `sequence` — the STREAM SEQUENCE a delivered batch ends at, with the consumer GROUP as the resume identity above it and a cursor that never goes backward (§3.18.2) | the last sequence in the batch |
| any kind that walks one | a change-feed offset | the offset the feed last acknowledged |

A `style=` that its gateway's kind has not registered refuses `CXER6301`,
naming the kind and the style — which is the same refusal an attribute set that
does not match its style already raises, and for the same reason: a walk whose
style nobody implements is a connector that silently fetches one page.

**`http`'s seven styles.** `style=` is a CLOSED enum within `kind=http`.
`next-url`, `body-cursor` and `header-cursor` join the first four as the
shapes a client's first vendors page by — Salesforce's `nextRecordsUrl` and
Microsoft Graph's `@odata.nextLink`, Gong's cursor in a POST body, Salesforce
Bulk 2.0's `Sforce-Locator` header (RULED: SPEC-1 (3);
https://github.com/cx-home/cx-platform-connector/issues/71).

| `style=` | Required attributes | Optional | The continuation |
|---|---|---|---|
| `cursor` | `path=`, `param=` | — | the value `path=` yields, carried in the query parameter `param=`. The path is a CXPath over the **decoded** body — decoded per the response's media type, `json:parse` for `application/json` — rooted at the decoded document, so `/next_cursor` names a top-level member and `/meta/next` a nested one |
| `page` | `param=` | `start=` (`0`\|`1`, default `1`), `size-param=`, `size=` | the previous page number + 1 |
| `offset` | `param=`, `size-param=`, `size=` | — | the previous offset + `size` |
| `link` | — | — | the `Link:` header's `rel="next"` target (RFC 8288) |
| `next-url` | `path=` | — | the NEXT REQUEST'S URL, held by the body field `path=` names (decoded as for `cursor`): an absolute URL or a path, resolved against the current request and sent as it is, query and all. It is data (I-7): over the §8 `Link` byte bound (8 KiB) it is refused `CXER6305`, never truncated; carrying a control character or whitespace, `CXER6311`; resolving onto any origin but the gateway's, it is refused `CXER6320` and never requested |
| `body-cursor` | `path=`, `into=` | — | the value `path=` yields, put into the REQUEST BODY at the JSON pointer `into=` (RFC 6901; a missing member is created as an object), every other member of the verb's body unchanged and the URL unmoved. It is a POST verb's style: a verb walking `style=body-cursor` that names no `method=` sends POST. A request body that is not a JSON object (an array, a scalar, text that does not parse, bytes) has no member to put the cursor in: the continuation is refused `CXER6301` naming the body, never rewritten — the next page is not requested (https://github.com/cx-home/cx-platform-connector/issues/82) |
| `header-cursor` | `header=`, `param=` | — | the value of the response header `header=` names, carried in the query parameter `param=`; an absent or empty header, or the literal `null`, is ABSENT |

`body-cursor`'s and `header-cursor`'s value is held to `cursor`'s §8 bounds (4
KiB, no CR, LF or NUL). A `param=` on `next-url` or `body-cursor`, or a `path=`
on `header-cursor`, refuses `CXER6301` at validate like any attribute its row
does not list.

An attribute set that does not match its style refuses `CXER6301` at validate,
naming the style and the attribute — `style=cursor` without `path=`,
`style=offset` without `size=`, `max-pages=` absent or `< 1`, a `path=` on
`style=link`. The enum is closed and grows only by decision: a generic
"next request is an expression over the last response" is computation inside a
declaration, and the `page` and `offset` styles need arithmetic no path
expression carries (CK-9 refused (c)).

**The stop rule, identical for every style.** A walk stops when

1. the continuation is **ABSENT** — a null, empty or missing cursor; no
   `rel="next"` in the `Link` header — stop reason `:absent`; or
2. the page is **EMPTY** — stop reason `:empty`; or
3. the continuation **REPEATS** one already walked — stop reason `:cycle`, with
   `[err code=cx-err:CXER6303]` on the failure channel (§3.2); or
4. `max-pages=` is **reached** — stop reason `:max-pages`, with `[err
   code=cx-err:CXER6302 pages=N]` on the failure channel.

**What EMPTY means, precisely, and what it does not catch.** *Every kind states
its own reading of EMPTY and reports it; the core decides what to do with it
(§3.9.4, `continuation`). What follows is `http`'s reading.* A page is EMPTY
when the decoded body carries **no sequence member with at least one item** —
every array in it is empty, or it holds no array at all. This is a
declaration-free safety net for the vendor that returns a cursor forever with no
data behind it, and it needs no attribute `[paginate]` does not have. It does
NOT catch a body whose records are an object keyed by id rather than an array;
for that shape the `:cycle` detector and `max-pages=` are the bounds, and they
are sufficient because both are mandatory. A test that required the author to
name an item path would be a fifth attribute on a closed enum, and a vendor's
own emptiness convention is exactly what an author gets wrong.

A non-blank body that does not DECODE is not a page at all, so it is never
EMPTY: `walk-step` refuses it `CXER6304` naming the decode failure. Read as
empty, a truncated or garbled page would end the walk as an ordinary
completion and hide every page after it behind an answer that looks whole. A
blank body is still the empty page.

(1) and (2) are ordinary completions and carry no err. (3) and (4) yield every
page already walked AND the err: a bounded walk that hid its bound would be a
silent truncation, and a caller cannot tell a complete answer from a clipped one
by looking at it (I-6).

### §2.3. Retry and backoff — declared, never written

The retry envelope is `[?retry]` and its parameters are **deployment data**
(§4.6): `max=` and `delay=` are evaluated by the directive and so are bound from
the deployment's config; `backoff=` and `jitter=` are strategy NAMES from
`code.md` §10.2.1.1's two closed enumerations, so the engine's one wrapper
selects among them by name rather than interpolating a string. Neither is a
`[gateway]` attribute, and this document adds none: CK-2 enumerated what the
gateway row gains and resilience is not on that list, and CK-5 ruled these are
the shipped directives declared around the call.

The consequence worth stating plainly: **a connector author writes no retry
code and declares no retry attribute.** The wrapper is in this module (§3.1); the
numbers are in the deployment; the sleeping is in the evaluator.

### §2.4. Rate limiting — a budget is a tenant's, not a connector's

`[?rate-limit max= per=]` holds the token bucket. What this module owns is the
arithmetic of **whose** bucket: a connector serving forty tenants against one
vendor has one vendor-side limit and forty tenant-side budgets, and the two are
different questions (§4.3). `budget` (§6.1) is that arithmetic, pure, over a
ledger the deployment carries; `[?rate-limit]`'s `name=` — its state-identity key
— is the `(feature, gateway, tenant)` triple rendered by this module, which is
what keeps one tenant's burst out of another's window.

### §2.5. Auth schemes — a closed set, each naming a handle

`auth=` takes one of:

| `auth=` | What the engine does | Where the secret comes from |
|---|---|---|
| `api-key-header` | sets the declared header to the resolved value | the deployment's credential binding |
| `basic` | RFC 7617 `Authorization: Basic` over the bound `(user, secret)` | same |
| `bearer` | `Authorization: Bearer <token>` over the bound token | same |
| `client-credentials` | mints and re-mints a token through `oidc:client-credentials` (§3.5), then `bearer` | the bound client authentication (`[client-auth]`, `oidc.md` §3.4) |
| `hmac` | signs per `signing=` (§2.6) — `auth=hmac` without `signing=` refuses `CXER6308` | the bound key |
| `jwt-bearer` | mints and re-mints a token through `oidc:jwt-bearer` (RFC 7523 §2.1, §3.5): an assertion the account signs with its own key IS the grant; then `bearer` | the bound service-account key file, as issued (`client_email`, `private_key` as PKCS#8 PEM, `private_key_id`), consumed by `oidc` and never held by this module |
| `none` | sends nothing | — |
| `refresh-token` | mints and re-mints a token through `oidc:refresh` from the bound refresh token (§3.5); a rotated refresh token is written back to the binding BEFORE the new access token is used; then `bearer` | the deployment's credential binding: a refresh token held in a sealed secrets provider (the write-back is `secrets:put` on that handle); `client-id=` on the binding names the client |

A value outside the set refuses `CXER6308` at validate — except the one
reference form `provider:<name>`, which names an auth provider row (§2.5a). The set is closed for
the reason the pagination enum is: a scheme the engine cannot execute is not
"an open extension point", it is a connector that silently sends no credential.
A system needing something else is CK-1's rung 4 — a coded bridge behind the
same contract — and it says so in code rather than in an attribute nobody
implements.

### §2.5a. Auth PROVIDER rows — a vendor's scheme as data (cx-private#1485; RULED: STREAM-1)

A scheme outside §2.5's set is an authoring TODO (§6.3) and then hand work per
vendor — but most vendors' auth IS a scheme of the set, with the vendor's own
facts: a token endpoint, the scopes it wants, the header its key rides in. An
**auth provider row** is those facts as data, and a gateway names it:
`[gateway auth=provider:<name>]` — the one reference form the closed set
admits. The row lives in the deployment, beside the bindings it feeds:

```cx
[deployment name=crm-rest-sandbox
 [runtime
  [connectors
   [auth-provider name=crm-oauth scheme=client-credentials
     token-url='http://127.0.0.1:8801/oauth/token' doc='the CRM machine grant']
   [connector feature=crm-rest
     [gateway name=crm-api base-url='http://127.0.0.1:8801' …]
     …]]]]
```

A row is `name=`, `scheme=` (one of §2.5's seven), and the scheme's endpoint
facts — `token-url=`, `scopes=`, `header=` — plus `doc=`; nothing else. `open`
resolves every reference BEFORE anything reads the gateway: the gateway's
`auth=` becomes the row's scheme and the row's facts fill the binding where the
binding does not set them (the binding, per deployment and per gateway, wins),
so the §4.2 chain, the token cadence and the record run exactly as for a scheme
written out. At boot, a reference no row resolves is `CXER6309` (an unbound
credential, by name), a row whose `scheme=` is outside the set — or is itself a
provider reference — is `CXER6308`, and a row attribute outside its set is
`CXER6300`. A vendor whose auth is NOT a scheme of the set stays an authoring
TODO and CK-1's rung 4: a row maps a vendor onto the set and never widens it,
and an RFC deviation a vendor needs (a token response shaped otherwise, a
client authentication method) is a row attribute added to this section first.
The crm-rest reference names its machine grant this way (`crm-oauth`), so its
scenario grades a resolved row end to end against the mock's token endpoint.

### §2.6. Signing schemes — a name becomes a signed request

`signing=` takes one of `sigv4` (AWS Signature Version 4 over the canonical
request) or `hmac-sha256-header` (the Shopify/Slack shape: a MAC over the raw
body, carried in a declared header). `sign` (§6.1) is pure: request in, key in,
`$now` in, signed request out — which is what lets every byte of a signature be
graded with no network and no clock. An unknown scheme refuses `CXER6312`.

**The inbound direction — verify, not sign** (RULED: 1430-e). This closed set
gains a direction and no member. A scheme that has a verify direction verifies
by SIGNING the received request with the bound key and comparing the result to
the one the request carries, in constant time: `sign` is the one
implementation and there is no `verify` verb, because a kit with two
implementations of one MAC is a kit whose two implementations disagree under a
rotated key. `hmac-sha256-header` verifies a MAC over the raw body, carried in
the header the receiving gateway declares (§3.10.1). `sigv4` verifies the same
canonical request the signing direction builds, against the credential scope
the request itself names. A signature that does not verify is `CXER6328` and is
not retryable; `kind=webhook` is the kind that reads this direction today
(§3.10).

Signing is the one place a secret VALUE enters this module's Ring 1 half, and it
enters as an argument the platform-group half resolved: `sign` neither reads a binding
nor renders its key, and a signed request's own rendering carries the signature
(which is public) and never the key.

### §2.7. What a gateway declaration is NOT

- Not a base URL, not a hostname, not a port (I-2, §4.6).
- Not a credential, a token, a key or a passphrase (I-5, `CXER6310`).
- Not a retry policy, a timeout, a concurrency bound or a circuit-breaker
  threshold (I-4, §2.3).
- Not a schedule. A gateway says how a transport is reached, never how often;
  cadence is `sched`'s and the deployment's (§12).
- Not a schema. What an endpoint returns is discovered (§3.6) or declared by the
  feature's nouns; a gateway row carries neither.

### §2.8. The connector package layout, and the `cx-connector` library

A connector is an ordinary feature package (distribution spec §1):

```
acme/
  package.cxd            ⊢ package.cxs     # manifest: needs [gateways kind=http], requires cx-connector
  acme.feature.cxd       ⊢ feature.cxs     # nouns, verbs, [source [gateway …]]
  acme.cx                                  # apply / readout — the code entry the ingest emits (§6.3, §13.2)
  acme.test.cxd                            # acceptance fixtures
```

The manifest's `needs [gateways kind=…]` block is install-time consent: it says
what transports this feature OPENS, and the deployment's bindings say to which
hosts (§4.5 computes the narrowing from exactly those two facts).

**The `cx-connector` library package (RULED: CK-5).** A connector feature
`requires` `cx-connector`, a `kind=library` package on the CODE plane. It carries
no grammar and no governance surface and can hold no capability of its own:
under **N-DIST-2** its code executes entirely under the requiring feature's
granted slice. The library is a package AROUND this module — it re-exports
§6's surface and adds nothing — which is what makes a connector's `requires`
closure hash-pinnable and reproducible while leaving exactly one implementation
to verify. A library that `uses` a feature is forbidden by the distribution
spec and this one is not tempted to: the engine names no feature.

---

## §3. The engine — the loops, stated as algorithms

### §3.1. One call

`run` (§6.2) executes exactly this, in this order, and the order is normative:

1. **Resolve** the gateway's binding from `$host` — base URL, credential handle,
   budget, retry envelope (§4.6). An unbound credential for a gateway declaring
   an auth scheme refuses `CXER6309` before anything is built.
2. **Plan** — `plan` (pure) builds the `[request]`: method and path template
   from the verb, query from the arguments through `url:query-encode`, headers,
   body through `json:emit` where the verb declares one. A path hole may carry a
   literal suffix in its segment (`/spreadsheets/{id}:batchUpdate`, the
   custom-method form); a verb whose body is a document names the slot that
   carries it, `body-slot=<slot>`, and that slot's text — JSON its package
   emitted — is the body verbatim while every other unfilled slot rides the
   query (cx-platform-connector#35). The auth scheme
   contributes an `[auth scheme= handle=]` marker child, never a value.
3. **Check the budget** — `budget` (pure) over the tenant's ledger and `$now`.
   A spent budget refuses `CXER6307` carrying `retry-after=` and the call is
   never made — unless the call was given `pace` (§6.4) and §3.4's pacing
   admits the wait: then the window is waited out here, `$now` is read again,
   and step 3 runs again with what is left of `pace`. The wait is before step 4
   and outside the step 5 envelope: `[?timeout]` bounds an attempt, never a
   wait, and a token that aged across the wait is re-minted by §3.5, never sent
   stale (RULED: SPEC-1 (5)).
4. **Authorize** — resolve the handle, apply the scheme (§2.5), and for
   `client-credentials` mint or re-use the token (§3.5). For `hmac`, `sign`
   (pure) produces the signed request.
5. **Send**, inside the declared envelope:
   `[?rate-limit name=<feature/gateway/tenant> max= per= [?timeout …
   [?retry max= delay= backoff= jitter= [on …] [?circuit-breaker …
   <the http call>]]]]`. Every one of those is a shipped directive; this module
   supplies their parameters and their nesting order and none of their behavior.
6. **Classify** — `classify` (pure) turns the `[response]` into a value or an
   `[err … retry-after=]` (§3.3). This is the function the `[?retry]` `[on …]`
   predicate reads, which is why the retry loop sees a 429 at all.
7. **Record** — one `audit` record per outbound call (§4.4), emitted whether the
   call succeeded, was refused or failed.

The nesting order is load-bearing and is graded: rate limiting outside retry
(so retries spend the budget), timeout inside rate limiting and outside retry
(so the bound is per attempt), circuit breaking innermost (so it observes
attempts, not calls). An implementation that nests them differently changes what
a burst costs a tenant.

**What a handle keeps between calls** (RULING (DISPATCHER, DECIDE-1) 09:12 ET
12-08 (2); cx-platform-connector#58). A handle may keep, per (gateway, verb),
only what `open` fixed and no later step can change: the kind and its adapter
row, the verb's constant request parts (method, the parsed base URL and its
origin, the header template naming a credential HANDLE, never its value), the
send plan and the retry envelope's parameters, the bounds and limits read from
the declaration and the deployment, and the keystore's declaration. It is
computed the first time a call of that verb reaches step 2 and dropped when the
handle closes; a walk may keep, for its own span, the same facts plus its
cursor state (§3.2). A handle NEVER keeps a credential value, a token, a link's
or client's lifetime (§3.18.6 governs a kept link, not this), an instant, a
budget window or a count. Steps 1, 3, 4 and 7 — the binding's credential
resolution, the budget and pacing windows (§3.4), authorize and its mint or
re-mint (§3.5), the directives of step 5, the confinement of every next request
(§3.2, I-7) and the record — run on every call and every page, reading kept
facts as operands, never kept answers. A kept fact therefore changes no answer:
a call answers exactly what it would with nothing kept, and a 401 mid-walk still
re-mints and re-sends once (§3.5).

### §3.2. The walk

`walk` (§6.2) reads pages one at a time, holding one `[walk-state]`, and answers
them **whole**: every page is read before the first reaches the caller, so the
walk's one record (§4.4) carries the walk's totals. `walk-each` (§6.2) runs the
same loop and hands each page to a callback as it is read, holding that page
alone (cx-platform-connector#38):

```cx
[walk-state page=1 cursor='' [request …] [seen [at 'c1'] [at 'c2']]]
```

1. `walk-begin` (pure) builds the first `[walk-state]` from the `[paginate]`
   declaration and the first `[request]`.
2. `run` the state's request; yield the page.
3. `walk-step` (pure) reads the `[paginate]`, the state and the `[response]` and
   answers `[walk-step action=:continue [request …]]` or
   `[walk-step action=:stop reason=:absent|:empty|:cycle|:max-pages]`.
4. On `:continue`, the new request becomes the state's and step 2 repeats.

**A resume point on every page (RULED: SPEC-1 (4);
https://github.com/cx-home/cx-platform-connector/issues/66).** Every page `walk`
or `walk-each` yields that has a next request — every page but a walk's last —
carries ONE child `[resume at=<opaque>]`: the state of the NEXT request, the
`[walk-state]` step 3 moved to, for every style and kind — the page ordinal, the
continuation (a cursor value, an offset, a page number, a link URL, a db key)
and the request or call as `walk-step` built it, BEFORE authorize, so it never
carries a credential (DESIGN-70 §4.6's shape,
https://github.com/cx-home/cx-platform-connector/issues/70#issuecomment-7505843620).
The value is opaque: a caller persists it beside the page it committed and
hands it back. `walk` and `walk-each` take `{from: <resume>}` (the `[resume]`
element or its `at=` text): step 1 then builds the state that value names
instead of `walk-begin`'s — its page ordinal (so `max-pages=` bounds the whole
walk across the restart), its continuation as the first entry of `[seen]`, and
its request CONFINED beneath the walk's own planned first request (§3.9.4
`confine`: a resume value is caller data, and one edited onto another host,
table or statement is refused as any continuation is, never sent). A walk
killed after committing page *n* and started `{from:}` page *n*'s value reads
the pages after *n*, re-reads none and hands none twice. A `from` that does not
parse to a walk-state refuses `CXER6301`.

**Every decision in the walk is in `walk-step`, and `walk-step` is pure.** That
is the property the corpus rests on: a cursor cycle, a `Retry-After` a vendor
wrote in 1998, a `Link` header the size of a page — each is a fixture with a
recorded `[response]` in and a verdict out, graded with no socket, no clock and
no capability. The platform-group half is a loop around a pure decision, and the loop is
four lines.

**What a continuation may not do (I-7).** `walk-step` refuses, never follows:

- a continuation whose resolved URL changes the scheme, host or port from the
  gateway's binding → `CXER6319` naming both hosts;
- a cursor or `Link` target containing CR, LF or NUL, or one that would be
  placed into a header → `CXER6311`;
- a `Link` header longer than the declared bound, or with more than the declared
  number of links → `CXER6305` (§8);
- a body whose `path=` yields no node, or yields a node that is not a scalar →
  `CXER6304`;
- a page whose item count exceeds the declared bound → `CXER6324`.

**`walk-each`** runs steps 1–4 and calls its `$fn` with each page as step 2
yields it. Nothing but the current page is held: a table walked page by page
costs one page of memory, and its first page costs one page of time, where
`walk` costs the whole walk for either. `$fn`'s answer is discarded unless it is
an `[err]`, which stops the walk before the next page is requested and is
`walk-each`'s answer. Given `init` in `$opts`, `$fn` takes the page and an
accumulator — `init` for the first page, then `$fn`'s previous answer — and
`walk-each` answers `$fn`'s last answer wherever it would answer `[walked …]`.
A bound or a cycle that ends such a walk (CXER6302, CXER6303) is still an err —
same code and message, so a clipped walk is never mistaken for a whole one
(I-6) — and under `init` only it carries `rows=<m>` (the items handed to
`$fn`), `last-rows=<k>` (the items of the last page handed to `$fn`; 0 when
none was) and ONE child `[acc <$fn's last answer, or init>]`: the accumulator
is never dropped on a stop. A failed page, the item bound, or `$fn`'s own
`[err]` is that err alone (RULED: STAGE-75). Otherwise `walk-each` answers `[walked pages=<n>
rows=<m>]` after the last page (rows: the items `walk-step` counted; a verb
with no `[paginate]` runs once and answers `[walked pages=1]`), or the
bound or cycle err `walk` would carry after its last page. A page that fails
(§3.1) is its answer, as it is `walk`'s last item. Every outcome writes ONE
record (§4.4), at the walk's end, carrying the pages it requested.

**A paced walk, and the way back in (RULED: SPEC-1 (5)).** Given `pace`
(§6.4), `walk` and `walk-each` wait a spent window out at §3.1 step 3 before
the page that would be refused, as §3.4 states, and carry what they have
waited, the pace left and the guard `g` from page to page as they carry the
page count and bytes. A walk's budget refusal — unpaced, or with its `pace`
spent, or with a wait over §8's one-wait ceiling — is today's `CXER6307`
err carrying ONE child, `[resume at=…]`: the continuation of the page that
was refused (the walk-state's page ordinal and the continuation `walk-step`
put there, taken from the request before §3.1 step 4, so it holds no
credential, and with §4.4's query stripping applied). `walk` answers it on
the err that is its last item, `walk-each` on its answer. The value is
opaque to the caller; it is the value cx-platform-connector#66's `{from:}`
starts a walk from, and no other shape is defined for it.

`[seen]` is the cycle memory: the sequence of continuations already walked,
compared by value. A vendor that returns its own cursor forever is the most
common pagination failure in the field and it presents as a healthy walk that
never ends; `:cycle` is how it presents here instead.

### §3.3. Retry — this module classifies, the directive decides and waits

`http.md` §2.4 is unambiguous: an HTTP non-2xx is a `[response]` VALUE, never an
`[err]`. A bare `[?retry]` around `http:get` therefore never sees a 429. The
caller converts, and `classify` IS that caller, written once:

| Response | `classify` answers | Retryable |
|---|---|---|
| 2xx | the `[response]`, unchanged | — |
| 408, 429 | `[err code=cx-err:CXER6307 status= retry-after=]` when a `Retry-After` is present and readable; without one, the same err with no `retry-after=` | yes |
| 5xx (500, 502, 503, 504) | `[err code=cx-err:CXER6307 status= retry-after=]` — `Retry-After` is honored on a 503 exactly as on a 429 | yes |
| other 4xx | `[err code=cx-err:CXER6307 status=]` marked `retryable=false` | no |
| a transport failure (`http` already answers an err) | passed through unchanged | per `[on …]` |

A classified non-2xx `http` answer's err also carries **`remote=`**, the remote system's own
words for the failure, so an operator reads why it refused and not only its status: when the body
is a JSON object, its `error.message`, or its `error` string followed by `: ` and its
`error_description` (RFC 6749 §5.2), or its top-level `message`; otherwise the body's text. White
space runs collapse to one space and the value is cut at 200 characters. An empty body carries no
`remote=`. It is the remote's text, never a header and never a request value this module put
there (cx-platform-connector#35).

`Retry-After` normalization is the whole of this module's protocol knowledge
about waiting (CK-8: the directive names no header):

- **delta-seconds** — a non-negative integer → that many seconds.
- **an HTTP-date** — → `date − $now`, clamped at zero: a date already past means
  "retry now", never a negative wait.
- **negative, non-numeric, empty, or a date this module cannot parse** → the
  header is DROPPED and `CXER6306` is recorded in the audit detail; the err
  carries no `retry-after=` and the backoff alone decides. A vendor's malformed
  header may not become a wait of minus one second, nor a wait of eleven days.
- **greater than the declared ceiling** (§8) → clamped to the ceiling, and the
  clamp is recorded. An unbounded server-dictated sleep is a denial of service
  the server can order at will.

The err's `retry-after=` is exactly the attribute `[?rate-limit]` already emits
on `CXER0151`, which is why one sentence in `code.md` §10.2.1 serves a
rate-limited body and a rate-limiting server alike.

### §3.4. Rate limiting — the window, and its edges

`budget` (§6.1) answers one question purely: given this tenant's limits, this
ledger of spends, and `$now`, may the next call go, and if not, when? The window
is a sliding one over the ledger's instants, and its edges are stated because
they are where the field's bugs live:

- A spend exactly at `now − per` is **outside** the window (the window is
  half-open, `(now − per, now]`): a fixed-window implementation that includes
  it lets 2× `max` through at every boundary.
- `retry-after=` is the time until the OLDEST in-window spend leaves it, rounded
  UP to the nearest millisecond. Rounding down produces a retry that is refused
  again, which is the busy-loop this attribute exists to prevent.
- A ledger with more entries than `max` (a re-pin that lowered the limit) is not
  an error: the window is evaluated as written, the excess ages out, and the
  first admitted call is the one at which the in-window count is below `max`.
- `max=0` admits nothing and answers a `retry-after=` of the window itself; it
  is how a deployment stops one tenant's connector without unbinding it.
- The clock is `$now`, an argument. This module reads no clock (§7.1).

**Pacing — a call that waits its window out (RULED: SPEC-1 (5)).** `budget`
stays a pure limit and the budget the operator's fact (I-2); whether ONE call
may wait is the caller's, through the `pace` opt (§6.4): a duration, the most
this call may spend waiting for its windows in total. Absent or `0s`, a spent
window refuses exactly as above. Given `pace`, a refusal at §3.1 step 3 is
waited out when the wait fits:

- (cx-platform-connector#96; accepted by the design read of 12-16) a paced call
  reads each of its windows `g` wider, `(now − per − g, now]`, where `g` is the guard:
  the largest admission-to-answer time this call has observed on the gateway so
  far (a walk carries it page to page; a `run` reads the largest the handle's
  session has seen on that gateway, and 0 when it has seen none). The ledger
  stamps a spend at admission and the vendor counts arrivals; without `g`, a
  first call that paid the connect and a later one that did not land `max + 1`
  arrivals inside one vendor window. That holds for EVERY admission of a paced
  call, not only the one after a wait: after a wait the walk can catch up with
  the window's tail and be admitted there with no refusal, and a page with a
  shorter admission-to-arrival time than the one leaving the window lands the
  `max + 1`th arrival (measured: 21 in 2 s, 5 runs of 5). The spend instant
  itself does not move. The wait is the `retry-after=` the wider window answers;
  it already holds `g`. (Before #96: the window read at `per`, and the wait
  `retry-after=` plus `g`, which guarded only the admission after a wait.)
- the wait is a `[?retry max=2 delay=<retry-after> backoff=constant
  jitter=none [on <this budget refusal>] <step 3, with a fresh $now>]` the
  kit parameterizes (I-4): the first attempt is refused at once, the
  directive sleeps `delay=`, the second is admitted. A second refusal (another
  caller spent the window meanwhile) is step 3 again with a fresh refusal and
  what is left of `pace`. Nothing is sent and nothing is spent twice.
- a wait over §8's one-wait ceiling (5 minutes) is not waited: the refusal is
  answered as today. A `per=1h` budget is not paced through.
- a wait that would pass what is left of `pace` is not waited: the refusal is
  answered, carrying `waited=` — the duration waited so far in this call —
  when anything was waited.
- a deployment tightens `pace` with `[bounds max-pace=]` (§4.6, §8), never
  raises it; `max-pace=0s` forbids pacing through that gateway, and a call
  asking for `pace` there is refused at once, unpaced.

### §3.5. Tokens — mint, re-mint, never refresh

`auth=client-credentials` has no refresh token, by construction (CK-7): a
machine grant is re-minted, not refreshed. `token` (§6.2):

1. reads the cached `[tokens]` for this `(gateway, tenant)`;
2. if it exists and `expires-at − $now > skew` (the skew is deployment data,
   default 60 seconds), returns it;
3. otherwise calls `oidc:client-credentials` with the bound `[client-auth]` and
   the gateway's declared scopes, caches the result and returns it.

A non-2xx from the token endpoint is `oidc`'s `CXER5306`; this module wraps it
as `CXER6313` naming the gateway, because an operator reading the audit record
needs to know WHICH connector could not authenticate, and `oidc` deliberately
does not know. A token that cannot be minted before use is `CXER6314` — the call
is never sent unauthenticated.

`auth=refresh-token` (cx-platform-connector#72; RULED: SPEC-1 (2)) runs the
same cadence with step 3's grant `oidc:refresh`, presenting the refresh token
the binding's handle resolves to. When the vendor rotates it (the response
carries a new `refresh_token`), the new one is written to that handle
(`secrets:put`, `secrets.md` §4) BEFORE the new access token is cached or
used, so a process killed between the rotation and the use restarts with the
token the vendor now holds current; a write-back that fails refuses by its own
code and the access token is not used. The refresh token never rides in the
cached or answered `[tokens]`.

**A token the vendor revoked** (cx-platform-connector#64; RULED: SPEC-1 (2)).
For every minting scheme (`client-credentials`, `jwt-bearer`,
`refresh-token`), a 401 whose `WWW-Authenticate` names `error=invalid_token`
(RFC 6750 §3.1) drops the cached token, mints ONCE and sends that attempt
again ONCE. That re-send is not charged to `[retry]`. A 401 on the re-sent
attempt refuses `CXER6313` naming the gateway and the status — never an err
that reads as a refused window or an exhausted retry.

`token`'s `{force: true}` skips steps 1 and 2: it mints now and caches the
result.

The cache is per deployment and per `(gateway, tenant)`. Two tenants of one
connector never share a token, which is the isolation an audit record of "who
asked" depends on.

`auth=jwt-bearer` (cx-platform-connector#34; owner 2026-10-21, G-1 (a)) runs
the same cadence — cache, skew, re-mint, never refresh, the same per-window
mint bound and the same `CXER6313` — with step 3's grant
`oidc:jwt-bearer`: the bound credential is the service account's JSON key
file as the vendor issued it, handed to `oidc` whole as `[service-account-key
<secret>]` and consumed there — its `client_email` the assertion's issuer, its
`private_key` the key (`crypto:private-key-from-pem`), its `private_key_id` the
header's `kid` — so no value of this module holds it (§4.2 step 3). The token
URL is the binding's or its provider row's; a binding with none is `CXER6313`
before any dial. A credential that is not such a file, or whose key
cx cannot read, is `CXER6313` naming the field, never its value. This is how a
Google Workspace gateway authenticates: `[auth-provider name=google
scheme=jwt-bearer token-url='https://oauth2.googleapis.com/token' scopes=…]`.

### §3.6. Schema discovery, and why it is bounded

`describe` (§6.2) fetches a gateway's schema document (the endpoint's own
JSON Schema, or the OpenAPI document a vendor serves) and answers a `[schema]`
element the feature's nouns can be validated against by `jsonschema`. It is the
runtime half of inventory row 28 — per-tenant custom fields, which a build-time
grammar cannot know.

Every bound of §8 applies, and they are not optional: a discovered schema is an
untrusted document from a remote system, and it is the single most effective
place to attack a connector host. Depth, node count, `$ref` expansion count and
total bytes are all bounded; a self-referential `$ref` is detected by the
expansion bound and refuses `CXER6316`; an unreachable or unparseable document
refuses `CXER6315`.

**Discovery never changes the grammar.** A discovered schema informs validation
and the agent-facing description (§5.2); it does not add nouns, verbs or fields
to a running feature. With `against=` and `noun=` (§6.4), `describe`
answers the `ingest-diff` report (§6.3a) of the discovered schema against that
pinned noun — what a tenant's live record adds, drops or retypes, as data an
author or an agent reads. A grammar that changed under a running deployment would
defeat the compose gate and every W-check that was green at boot — exactly
CK-4's reason for refusing runtime OpenAPI reads.

### §3.7. Failure isolation — one process, many connectors

Three mechanisms, and this document claims exactly these and no more:

1. **Capability reach** — the deny narrowing of §4.5 (CK-10): a connector that
   reaches another connector's host is refused at the effect point.
2. **Budget** — §3.4's ledger is per `(feature, gateway, tenant)`, so one
   connector's burst cannot spend another's window, and one tenant's cannot
   spend another tenant's.
3. **The directive envelope** — `[?circuit-breaker]` and `[?timeout]` are per
   gateway and per tenant by their `name=` key, so a vendor that has stopped
   answering opens its own breaker and no one else's.

What this document does NOT claim: memory isolation, CPU isolation, or that a
connector cannot exhaust the process. Those are the host's and the operating
system's, and a connector kit that claimed them would be claiming something no
one implemented (§14.2 row 4).

### §3.8. `kind=db` — a database as a transport (RULED: 1430-c, 1455-a, 1430-d, 1430-g)

**The second adapter, and the first written to §3.9.7's template.** A
`kind=db` gateway is a connection to a database through
[`db_access`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/core/db_access.md): the `[sql-db]` / `[redis-db]` handle that
module's `open` answers is this gateway's connection, its four SQL verbs are
the bytes, and everything above them — the walk, the classification, the
budget, the credential chain, the record, the bounds — is the core's,
unchanged. The kit **executes** this kind (1430-c): a database is not a special
case beside the connector kit, it is a transport behind it, and the nine
subsections below are the seven declarations of §3.9.3 plus the attack classes
and the ingest, in §3.9.7's order.

**Every backend `db_access` carries is a `kind=db` backend** (RULED: 1455-a) —
`sqlite`, `redis`, `postgres` and `mysql` today, each behind its own build gate
(`db_access.md` §2), and a backend added there is a backend this kind executes
with no change here. Where the four differ, the difference is stated in the
subsection it belongs to rather than collected into a compatibility note
nobody reads.

**What this section does NOT change.** No core invariant of §3.9.2, no
sentence of §2 or §3.1–§3.6, and no verb of §6. The one code it adds is
`CXER6327` (§9), which §3.9.5 reserves for a kind whose reach escape is not a
host escape.

#### §3.8.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=db` adds three, validated by this fragment and refused
`CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `backend=` | yes | the backend's scheme — `sqlite`, `postgres`, `mysql`, `redis`, or one a later `db_access` registry row adds (1455-a). It names WHICH dialect this gateway's statements are written in, and the deployment's handle must be of that scheme | `CXER6300` on an unknown scheme; `CXER6320` at `open` when the bound handle's scheme is a different one |
| `isolation=` | yes | one of the SQL standard's four, as atoms: `read-uncommitted`, `read-committed`, `repeatable-read`, `serializable`; plus `none` for a backend that has no transactional isolation | `CXER6300` on a value outside the set, and on a level the declared `backend=` cannot honor |
| `schema=` | no | the schema, catalog or attached database this gateway's statements may address. It is the gateway's REACH (§3.8.7), and its absence means the backend's default one | `CXER6327` at `confine` on a statement addressing another |

A `[statement]` child declares one statement by NAME, and a verb's
`statement=` names one of them:

```cx
[source
 [gateway name=orders-db kind=db backend=sqlite isolation=serializable schema=main
   doc='the order book — the system of record'
   [paginate style=cursor max-pages=200 path=id param=after size=500]
   [statement name=list-orders op=read
     sql='SELECT id, updated_at, region FROM orders
          WHERE id > :after ORDER BY id ASC LIMIT :size']
   [statement name=void-order op=write
     sql='UPDATE orders SET state = :state WHERE id = :id']]]
```

**The SQL text lives on the declaration and never on a `[call]`.** The
adapter's `plan-call` hook answers `[call backend= target= statement= op=
isolation= [param name= value=] …]`, carrying the statement's NAME and its
bound parameters; `perform` resolves the name against this gateway's
`[statement]` set. That is what makes §3.8.4's "the record never carries SQL"
structural rather than a discipline — there is no SQL on the value the record
is built from. `target=` is the qualified table or query name the statement
reads or writes, and it is what `subject-of` answers.
A statement names its bound parameters `:name` on every backend, and
`perform` rewrites each to the backend's own placeholder (`db_access.md`
§7.1) — sqlite reads `:name` as it stands, postgres takes `$k` for the k-th
distinct name, mysql one `?` per occurrence — never inside a quoted literal,
a quoted identifier, a comment or a `::` cast, so one statement text walks
the same rows on each (`connector-358`, `connector-370`, `connector-380`).

**Isolation is first-class and is never flattened** (1430-d). A level is
declared here, carried on every call this gateway plans, and recorded in
§3.8.4's detail, so an operator can tell from the declaration AND from the
record which level a query ran at. The dialects differ and the fragment refuses
rather than pretending:

| `backend=` | What it honors | How the adapter applies it |
|---|---|---|
| `sqlite` | `serializable` only — a sqlite connection is serialized against writers by its own locking, and the `read_uncommitted` pragma applies to shared-cache connections this layer does not open (`db_access.md` §4.1) | nothing is issued; any other value refuses `CXER6300` |
| `postgres` | all four; `read-uncommitted` behaves as `read-committed`, which the engine states and this document does not hide | `SET TRANSACTION ISOLATION LEVEL …` inside the transaction `open-link` begins |
| `mysql` | all four, InnoDB's default being `repeatable-read` | the same statement, in the same place |
| `redis` | `none` — `MULTI`/`EXEC` is a batch, not an isolation level, and there is no transactional read (`db_access.md` §8) | nothing is issued; any other value refuses `CXER6300` |

On mysql the level statement is set at the SESSION's scope — the link is one
connection for one attempt, so its session is the one transaction's — and
before `START TRANSACTION`, which is where mysql takes it (inside an open
transaction it refuses it, error 1568). So on both engines the one
transaction `open-link` begins runs at the declared level, and `perform`
commits it, or rolls it back when the statement failed, before the link
closes (`connector-371`, `connector-381`).

**A `[session]` holds the connection across calls (cx-platform-connector#39).**
Outside one, every attempt opens its own link — connect, begin at the declared
level, the statement, commit or roll back, close — so a delivery of N changes
pays N connects (reverse sync measured ~17 ms of connect against ~0.4 ms of
statement). `session` (§6.2) opens ONE link for one `kind=db` gateway of the
handle, runs its body, and closes the link when the body answers, whatever it
answers. Inside it every `run` and `walk` through that gateway performs on the
held link, and nothing else changes:

- **each call is still its own transaction** at the declared level — the begin
  (or mysql's session-scoped level and `START TRANSACTION`) before the
  statement, the commit after it, the rollback when it failed — so what a call
  writes, and when it becomes visible, is exactly what it is without a session;
- **one audit record per call**, built as today;
- **the credential is resolved once per link**, through the one secrets seam
  with the deployment's PEP and its `secrets:resolve` delegation (§4.2): once at
  the session's open, where outside one it is once per attempt;
- **a lost connection does not poison the session**: when a call fails and its
  rollback fails too, the link is closed and dropped, the call's failure is
  classified by §3.8.3's table as ever (a reset is retryable for an
  `effect=observe` verb), and the next attempt opens a fresh link, which the
  session holds from then on.

It never outlives its body: the link is closed on every exit path (a value, an
err — still `session`'s answer, after the close — or a refusal inside the
body), and a call after `session` answered opens its own link per attempt again.
A process that dies inside a session closes the socket with it, and a change
it never acknowledged is redelivered. `session` refuses `CXER6300` naming the
gateway when the handle has no such gateway, when the gateway is not
`kind=db`, and when a session already holds that gateway's connection — one
connection serves one call at a time. A transaction around the whole body is
not what a session is: a delivery lands each change as it lands today.

A `kind=bus` gateway with a consumer group bound to a served fabric holds its
link the same way for the span of ONE walk, with no `session` around it: the
walk keeps the link and the group's subscription across its pages and releases
both when it answers (§3.18.6).

**A page of rows** (RULING (OPERATOR) SPEC-1 item 3, cut 61-a; SPEC-3;
cx-platform-connector#61). A verb whose statement is `op=write` takes a PAGE:
the intent carries one `[row …]` child per row, each holding the statement's
parameters by name, as a one-row call holds them. The page is written by ONE
`[$sql-exec-many]` (`db_access.md` §7.5) in ONE transaction on the link — the
one the declared level began (`open-link`), or, where that level begins none
(sqlite; postgres and mysql at `isolation=none`), one the page opens itself
(`BEGIN`; `START TRANSACTION` on mysql) and ends — all or none, with ONE audit
record. `run` answers that call's ONE summary receipt
`[result changes=N last-rowid=M rows=K]`, K the page's row count; there is no
receipt per row, which would need a call per row. A row the engine refuses, or
a row that lacks a parameter the statement names, rolls the whole page back,
and the answer is that row's err classified by §3.8.3's table, carrying
`index=` its 1-based position in the page (§7.5's `row=`); nothing of the page
is written. A `redis` gateway takes one command a call and refuses a page
`CXER6320` (`connector-61-001`, `connector-61-002`). A row's field binds its
value **as written** (`db_access.md` §7.1; RULING (DISPATCHER, DECIDE-1) 12:26
ET 12-08): a field holding one int binds that int, a field holding `null`
binds NULL, and any other field — a string, a decimal, several nodes — binds
its text; a string of digits stays text, so a field stores `1` or `'1'` as
the act wrote it, on whichever path the page is written (by name or row by
row), never one on one path and the other on the other (`connector-61-typed-001`).

`auth=` on a `kind=db` gateway names the BACKEND's own scheme —
`scram-sha-256`, `md5`, `caching-sha2-password`, `requirepass`, or nothing at
all for a file-backed sqlite database. **§2.5's closed set gains nothing**: it
is the set of schemes the CORE executes for `http` (§3.9.5), and a kind whose
backend performs its own authentication declares `auth=` naming the handle its
backend wants, resolved within the kind exactly as `style=` is. The three
refusals of §4.2 are unchanged — scheme, handle, binding, one call — and a
connection string written into a feature document or a gateway row is
`CXER6310` at validate and again at `open` (`connector-333`, `connector-315`).

#### §3.8.2. The pagination style — a cursor COLUMN

`kind=db` registers exactly **one** style, and it takes §2.2's word `cursor`
because that is what it is: the same short word, resolved within this kind, so
`style=cursor` is a query parameter on a `kind=http` gateway and a cursor
column here (§3.9.3).

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `cursor` | `path=`, `param=`, `size=` | `size-param=` | the value of the column `path=` names in the LAST row of the page, carried into the next statement as the bind parameter `param=` |

`path=` is a COLUMN NAME here and a CXPath over a decoded body on
`kind=http` — the one difference a reader coming from §2.2 must carry — and
`size=` is the page's row count, bound as `size-param=` where the statement
names one. Page one has no continuation yet, and the kit binds `param=` there
as `db_access.md` §7.1's absent parameter, `[param name=<param> null=true]` —
SQL's own NULL, which `coalesce(:after, '')` reads as the start of the walk and
`:after IS NULL` as true — so a statement may name its cursor before its size
placeholder (RULED: DBNUL-1; `connector-357`).
`advance` is the current `[call]` with `param=`'s value replaced;
nothing else about the call changes, and the continuation is **bound, never
concatenated**, which `db_access.md` §7.1's strict string-scalar parameter
boundary makes structural (`connector-330`).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated; this kind's readings of the two conditions are:

- **ABSENT** — the page carries FEWER rows than `size=`. A short page is the
  last page, so the continuation is `()` and the walk stops `:absent`.
- **EMPTY** — the `[rows]` element carries no `[row]` child.

**A NULL key column refuses `CXER6304`.** `db_access.md` §7.3 flattens SQL NULL
to `''`, indistinguishable from an empty string, so a NULL key would read as an
absent continuation and silently truncate the walk — a clipped answer a caller
cannot tell from a complete one, which is exactly what I-6 forbids. The key
column must be NOT NULL, and an empty key value is a refusal rather than a stop
because the declared `path=` did yield a node and the node is unusable
(`connector-342`).

**The keyset/offset mapping, and why only one style is registered.** Both
shapes map onto §2.2's stop rule the same way — a continuation, an emptiness
test and `max-pages=` — and the mapping is:

| Shape | Its continuation | Registered |
|---|---|---|
| **keyset** — `WHERE key > :after ORDER BY key ASC LIMIT :size` | the last row's key | **yes**, as `style=cursor` |
| **offset** — `ORDER BY key LIMIT :size OFFSET :off` | the previous offset + `size` | **no** |

The offset shape is refused `CXER6301` on a `kind=db` gateway, and the reason
is the stop rule rather than taste: an offset continuation is monotonic, so the
`:cycle` detector can never fire on it and one of the four stop reasons is dead
weight; and an offset walk re-reads and skips rows whenever a row is inserted
or deleted beneath it, so a walk that ran to `:absent` would still not be a
complete answer — the silent truncation I-6 exists to make impossible. An
author who needs offset paging writes it as an ordinary single-statement verb
and owns the bound; the WALK is keyset (`connector-305`).

#### §3.8.3. The classification table

This kind's failures onto §3.3's closed set. The adapter names which of its own
failures map onto which member; it adds no member, decides no wait, and sleeps
nothing (§3.9.2, I-4). The retryable rows are justified by **what the backend
states it did not do**, which is the only justification a retry is safe on:

| The failure | postgres | mysql | sqlite | redis | Classification | Why |
|---|---|---|---|---|---|---|
| **deadlock** | `40P01` | 1213 | `SQLITE_BUSY`, `SQLITE_LOCKED` | — | `CXER6307`, **retryable** | the backend states it CHOSE this transaction as the victim and rolled it back. Nothing was applied, so the same call again is the same call |
| **serialization failure** | `40001` | 1213, 1614 | — | — | `CXER6307`, **retryable** | the backend states it could not serialize the transaction and did NOT commit it |
| **connection reset** | `08006`, `08003` | 2006, 2013 | — | a closed socket | `CXER6307`, **retryable for an `effect=observe` verb** | the session is gone. A reset BEFORE the statement was sent applied nothing; a reset after it was sent states nothing about whether the write committed, so for an `effect=act` verb this is exactly I-8's idempotency question and the `[?retry]` envelope may take it only where the verb's author claimed `idempotent=` (CK-4b) |
| **constraint violation** | `23xxx` | 1062, 1452 | `SQLITE_CONSTRAINT` | — | `CXER6307`, **not retryable** | the backend states it examined the row and rejected it. A retry produces the same rejection |
| **syntax error** | `42601` | 1064 | `SQLITE_ERROR` | `ERR unknown command` | `CXER6307`, **not retryable** | the statement is wrong, and it will be wrong again |
| **permission denied** | `42501` | 1142, 1045 | — | `NOAUTH`, `WRONGPASS` | `CXER6307`, **not retryable** | an authorization answer is not a transient one; the capability refusal that precedes it is `CXER0271` and is not this module's (§9) |
| **no engine for the scheme** | — | — | — | — | `CXER6320` at `open` | `db_access`'s `CXER1100` is a BUILD fact: this binary carries no engine for the bound handle's scheme. It is refused at `open`, never at first call (§4.2's reason) |

`retry-after=` has no analog here: no backend dictates a wait, so the err
carries none and the declared backoff alone decides. §3.3's normalization and
its 5-minute clamp are the core's and apply unchanged to the kinds that do
(`connector-345`, `connector-346`).

**What the adapter reads from `db_access`.** `db_access.md` §6 maps every
run-time failure onto ONE code, `CXER1120`, and §6.1 carries the backend's own
state code beside the message as a first-class attribute of that err —
`sqlstate=` for postgres and mysql, `sqlite=` for sqlite (its extended result
code, with the `sqlstate=` class beside it where the standard defines one),
`redis=` for redis (the error reply's prefix word). **The adapter classifies
on that attribute and never on the message**, which stays the engine's prose:
a classifier reading a message string is a classifier a message change breaks.
The backend columns of the table above are those attribute values, read row by
row (RULED: 1494-a; the attribute lands with #1455's code phase, and
`db_access.md` §12 names the case per backend that shows it).

**A call that never reached the backend is never a success.** An outcome
whose only code is a `cx-err:` `fail=` — no backend code, no `sqlstate=`, and
not a backend state carried as `fail=` (`40001`), so the call surface refused
it before the backend saw it — matches a row by that code or
none, and never the table's default row (the one every successful call
matches). Such a code no row names — `CXER0136` from a binary with no
`$sql-exec-many`, say — classifies as `CXER6307`, not retryable, with the
backend and the code in `state=`; the record says `decision=:refused`, never
`:announced` (`connector-85-db-a-fail-no-class-row-names-is-a-refusal`,
cx-platform-connector#85). A failure the backend reported is read by the
table as above, and one it does not list is still the failed outcome (§3.2:
the call was made).

#### §3.8.4. The audit detail — `[db]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
the core's for every kind and are not restated here.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='main.orders'
       decision=:announced at='2026-09-14T10:04:11Z'
  [outbound gateway=orders-db verb=list-orders attempts=1 pages=3 tenant=tenant-17
    [db backend=sqlite isolation=serializable statement=list-orders op=read rows=1500]]]
```

| `[db]` carries | Why |
|---|---|
| `backend=` | which dialect answered. An estate whose gateway is bound to a replica in one deployment and a primary in another cannot be read without it |
| `isolation=` | the level the statements ran at, first-class (1430-d). An operator who cannot tell `read-committed` from `serializable` from the record cannot answer the only question an anomaly raises |
| `statement=` | the declared statement's NAME (§3.8.1) |
| `op=` | `read` or `write` — the same distinction the verb's `effect=` carries, recorded where an auditor reads |
| `rows=` | the row COUNT of the result set, or the affected-row count of a write |

`subject=` is the **qualified table or query name** — `main.orders`,
`public.orders` — and **never the SQL text** (I-5, §3.9.4). A WHERE clause
carries customer identifiers and a literal carries secrets; an audit record
that carried a statement would be the leak the record exists to detect, which
is the same reason §4.4 strips an HTTP query string. The qualifier is the
backend's own: sqlite qualifies by ATTACHED DATABASE (`main`), postgres by
schema, mysql by database.

**Deliberately absent from `[db]`**: the SQL text; every bind parameter value;
the connection URL, which `db_access.md` §4.2 passes whole to the backend and
which therefore holds the password (`CXER6311` where one would be rendered);
and the row DATA. The record carries no body in either direction, and for this
kind the body is the rows (`connector-319`, `connector-321`, `connector-344`).

#### §3.8.5. Discovery — the information-schema read

`describe` (§6.2) answers "what shape does this system have?" for a `kind=db`
gateway by reading the backend's own catalog, bounded:

| `backend=` | The read |
|---|---|
| `postgres`, `mysql` | `information_schema.tables` and `information_schema.columns`, narrowed to the gateway's `schema=` |
| `sqlite` | `sqlite_master` for the tables, then `pragma table_info(<table>)` for each — sqlite has no `information_schema`, and the pair is its equivalent (`db_access.md` §4.1) |
| `redis` | **nothing**. A key space is not a schema: redis answers an empty `[schema]` and `describe` says so rather than inventing one from sampled keys, which would be a grammar that changed under a running deployment |

The pure half is `schema-of` over the result set, so a catalog bomb is graded
with no database (`connector-337`, `connector-347`). Every §8 schema bound
applies, counted in this kind's units: a column is a node, a table is a node,
and the byte bound is the result set's. An unreachable or unreadable catalog is
`CXER6315`; one over the depth, node or expansion bound is `CXER6316`.

**Discovery never changes the grammar** (§3.6), for this kind as for every
other. A discovered column informs validation and the agent-facing description
(§5.2); it does not add a noun, a verb or a field to a running feature.

#### §3.8.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), and `kind=db` has no URL at all:

| Bound per `kind=db` gateway | What it is |
|---|---|
| **the backend handle** | the `[sql-db handle=N]` / `[redis-db handle=N]` element `db_access.md` §3 answers — never a DSN written out, and never a connection string in either document. `open-link` receives this row and stores the `[link]` opaquely (§3.9.4) |
| `credential=` per gateway per tenant | a handle, §4.2. The backend performs its own authentication with the value; the value exists for the duration of one connection |
| `schema=`'s binding | where the deployment narrows the gateway's declared `schema=` further. It may narrow and may not widen — the §4.6 rule for every bound |

Everything else §4.6 binds — the budget, the retry envelope, the timeout and
breaker thresholds, the §8 bounds a deployment tightens — is the core's and is
the same for this kind. A `base-url=` on a `kind=db` gateway is an unknown
attribute and refuses `CXER6300` (`connector-349`); a declared scheme with no
binding is `CXER6309` at `open` and never at validate (`connector-317`).

#### §3.8.7. Bounds and capabilities

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=db` |
|---|---|
| items per page — 100 000 | ROWS per page; over it is `CXER6324` |
| response body bytes — 64 MiB | the result set's bytes; over it is `CXER6323` |
| cursor length — 4 KiB | the key COLUMN's value; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.8.5's units |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

Two rows are this kind's own, beneath the ceiling:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| bind parameters per statement | 999 — sqlite's compiled-in variable limit is the tightest of the four and the portable one | `CXER6300` at validate, naming the statement |
| statements per gateway | 500 | `CXER6300` at validate |

**Capabilities.** A `kind=db` gateway needs the BACKEND's capability
(`db_access.md` §5) and does **not** need `net`:

| `backend=` | Needs |
|---|---|
| `sqlite` | `write` — a local file effect, and no socket |
| `postgres`, `mysql`, `redis` | `net` |

plus the core's, for every kind: the `write` the audit record costs through
`audit:emit`, the `read` the deployment binding and the token cache cost, and
the `clock` the budget window reads. A build whose gateway is `kind=db
backend=sqlite` and whose grant is `net` alone is refused at `open` with
`CXER0271`, exactly as a missing `net` is for `kind=http` — §6.6's "before pack
availability" rule holds per kind. §11's `net` row is `http`'s and every
networked backend's; it is not this kind's unconditionally.

**Reach, and the CK-10 narrowing.** §4.5's arithmetic is over what a
deployment's gateway bindings NAME as reach. A `kind=db` gateway over
`postgres`, `mysql` or `redis` names the backend's host and port; a gateway
over `sqlite` names **nothing at all** — a file-backed backend opens no socket,
and this is the case §3.9.6 has in mind when it says an adapter states what its
binding names as reach. The reach `confine` enforces per call is a different
one and is this kind's own: the schema, catalog or attached database the
binding names. A statement addressing another is `CXER6327` — the reach escape,
not `CXER6319`, because nothing about a schema is a host (§3.9.5,
`connector-335`, `connector-324`).

#### §3.8.8. The attack classes

This kind's own, in the shape of §8's eight, each with the corpus family that
grades it. Four of them were named with the decision.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **SQL in a cursor value** — a key column whose value is a fragment of SQL, a comment opener, or a statement terminator. The continuation is BOUND (§3.8.2) and `db_access.md` §7.1's strict string boundary is what makes that structural | none — the value is data, and the statement is unchanged | `connector-330` |
| 2 | **A cursor that never advances** — a statement whose `ORDER BY` is not the key column, so the same last key returns for every page | `:cycle` / `CXER6303`, with `:max-pages` / `CXER6302` as the outer bound | `connector-331`, `connector-302`, `connector-303` |
| 3 | **A page over the bound** — a `size=` a backend ignores, a view that expands, a join that multiplies rows | `CXER6324`; the result-set byte bound is `CXER6323` | `connector-332` |
| 4 | **A credential in a query or a declaration** — a DSN or a password in a gateway row, a connection URL on a call, a credential rendered into the audit record | `CXER6310`, `CXER6311` | `connector-333`, `connector-315`, `connector-316` |
| 5 | **A key over the cursor length bound** — a backend answering a key the `[seen]` set must retain `max-pages=` copies of | `CXER6304` | `connector-334` |
| 6 | **A schema escape** — a statement, a continuation or an argument addressing a schema, catalog or system table the binding does not name | `CXER6327` | `connector-335`, `connector-324` |
| 7 | **Control characters in a column value** — CR, LF or NUL in a key, a discovered column name or a recorded value; every column is TEXT (`db_access.md` §7.3), so a row carries them as easily as a body does | `CXER6311`, re-raised unchanged by `sync` where the cursor would be persisted (`sync.md` §3.3) | `connector-336`, `connector-314` |
| 8 | **Catalog hostility** — an information-schema read over the node or byte bound, a catalog naming a table whose name cannot become a noun, a column type no carrier maps | `CXER6316`, `CXER6315`, `CXER6318` | `connector-337` |

The rate-limit window edges, the budget's two ledgers and the credential
chain's three refusals are graded through this adapter by the §10.1 harness
instantiated at `connector-300 … 324`, because they are the core's and a core
invariant that holds for `http` and fails for a database is not an invariant.

#### §3.8.9. The ingest — an information-schema read to a package skeleton

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), under §6.3's rules
exactly. **The input is the information-schema read of §3.8.5** — the same
result set, taken once at build time from a development database, held as a
fixture. The transform is pure: fixture in, canonical `[package]` out, no
network and no live backend.

| The catalog states | becomes |
|---|---|
| a table | a `[noun]` named from the table, with one `[field]` per column |
| a column's type | the field's type through the carrier mapping. `db_access.md` §7.3 answers every value as TEXT, so a type the mapping does not carry becomes an authoring TODO naming the column and never a guess |
| a column's nullability | the field's optionality |
| a PRIMARY KEY or a UNIQUE NOT NULL indexed column | a `[paginate style=cursor path=<that column> param=after size=…]` with `max-pages=` at the spec'd default and an authoring note naming the column it chose |
| **no such column** | an authoring TODO on the verb — a keyset walk needs a key, and the transform never invents an ordering |
| a readable table | a `[verb effect=observe]` list verb with a `[statement op=read]` in the keyset shape of §3.8.2 |
| a writable table | `[verb effect=act]` verbs with `[statement op=write]` skeletons whose SQL is an authoring TODO — a catalog states a table's shape and never which writes a business performs |
| the connection URL the catalog was read through | **nothing in the package** — no `base-url=`, no DSN, no handle. The backend handle is the deployment's (I-2, §4.6); the URL's scheme becomes the gateway's `backend=` and the rest becomes an authoring note naming the sandbox and production candidates |
| anything about the isolation level | **nothing** — an authoring TODO naming the four-value set of §3.8.1. A catalog states no isolation requirement, and the level a feature needs is a business fact |
| anything about an update watermark | **nothing** — an authoring TODO. A timestamp-shaped column is a CANDIDATE, named in the note, never a declared watermark: a column called `updated_at` that a trigger does not maintain is the silent incremental-sync defect, and guessing it here is how a walk quietly stops seeing changes |
| anything about idempotency | **nothing** — an authoring TODO per act verb, always (I-8, CK-4b) |

**Refusals**, §6.3's, in this kind's terms: a read that is not an
information-schema result this transform accepts, or a catalog over the
operation bound, is `CXER6317`; a table or column whose name cannot become a
noun, verb or field name, or whose name collides with another's, is
`CXER6318`; a catalog over §8's schema bounds is `CXER6316`.

**Re-ingestion is the version loop, never a runtime read** (CK-4). A schema
migrates; the author re-ingests, re-publishes, re-pins, and the estate crosses
the version with `migrate` and the fleet preflight — the same loop as any
dependency. A connector that read its own catalog at boot would be a grammar
that changed under a running deployment, which is what §3.6 refuses.

Onboarding one database connector therefore costs the declaration of §3.8.1
(ingested from the catalog), the two defs of §13.2 and a deployment binding —
never protocol or engine code (1430-g).

#### §3.8.10. The log surface — sqlite's change table, postgres's slot, mysql's binary log (cx-platform-connector#27; RULED: STREAM-1, MYSQLCDC-1)

sqlite keeps no change log, so a verb whose effective `[capture]` is `mode=log log=<name>` on a
`kind=db backend=sqlite` gateway reads a CHANGE TABLE, and the kit owns its bytes the way it owns
every other statement this kind runs: from the declaration, never from a caller (`sync.md` §3.4.1
is the contract this serves). Two verbs of §6.2, both through §3.1's envelope — one call, one
record, the budget, the retry and the classification the core's, unchanged:

- **`log-install`** — five statements and a read-back, each its own call (`db_access` runs one
  statement per call), each idempotent: `CREATE TABLE IF NOT EXISTS <log> ("cx_seq" INTEGER
  PRIMARY KEY AUTOINCREMENT, "cx_op" TEXT NOT NULL, <every column of the verb's target= table>)`,
  the three `AFTER INSERT` / `AFTER UPDATE` (NEW's row) / `AFTER DELETE` (OLD's row) triggers
  `<log>_cx_insert|update|delete`, the read-back of the text sqlite stores for all four — which a
  difference refuses `CXER6300` naming the object (a captured table that gained a column since the
  install) — and the BASELINE: one `cx_op='baseline'` marker row and one `insert` row per row the
  captured table holds, in one statement, written where no marker is held (`{baseline: "fresh"}`
  writes one unconditionally, for `sync`'s reseed). The columns are read from the backend's own
  catalog (`pragma_table_info`); a captured table with no columns, a column named `cx_seq` or
  `cx_op`, or a `key=` that is not one of its columns refuses `CXER6300`. It answers `[log-surface
  backend=:sqlite schema= table= log= key= columns= baseline=N]`.
- **`log-read`** — a probe answered first as `[log-position held= baseline= latest= from=]` (the
  lowest `cx_seq` held, the newest marker, the highest `sqlite_sequence` ever issued, and where
  the walk starts), then the walk of `cx_seq > :after` in ordinal order under §3.8.2's style —
  `path=cx_seq param=after size=500`, `max-pages=200`, the walk's own stop rule and bounds. An
  empty position starts just before the newest marker. The position is a BOUND parameter and a
  non-negative decimal (`CXER6300` otherwise). It decides nothing about a gap or a reset: that is
  `sync`'s `CXER6413`.

**What makes this safe to run against a customer's database.** Every identifier in the SQL is
the declaration's — `log=`, the verb's `target=` and `key=`'s one step, each checked as ONE SQL
identifier (`[A-Za-z_][A-Za-z0-9_]{0,62}`), `CXER6300` otherwise — or a column name read from the
backend's own catalog and quoted; the SQL rides only as far as `perform` on a synthesized
`[statement]`, never on a `[call]` and never into a record (§3.8.4); and the recorded verb is
`<verb>--cx-log-<step>`, its target the table it reads or writes, so an auditor sees each install
step and each read as its own outbound record. The capability is the backend's, `write` for a file
(§3.8.7), the same as any statement this kind runs.

**Why AUTOINCREMENT.** The triggers run inside the writer's own transaction and sqlite admits one
writer at a time, so ordinals are issued in commit order; `AUTOINCREMENT` never reuses one. The
change table is therefore gap-free by construction, and a missing ordinal is a lost change — the
property `sync`'s `CXER6413` reads.

**On postgres: the slot and the publication** (`sync.md` §3.4.2). postgres keeps a log — the WAL —
so on a `kind=db backend=postgres` gateway `log=` names a logical REPLICATION SLOT and a PUBLICATION
of the verb's `target=` table, and the same two verbs make and read them, branching on the
declaration's `backend=`:

- **`log-install`** — the captured table's columns from `pg_attribute` (a `cx_` column, which the
  read keeps for its own position, operation and snapshot, or a `key=` not among them refuses
  `CXER6300`); `ALTER TABLE <target> REPLICA IDENTITY FULL` where the identity is not full;
  under `{baseline: "fresh"}` the drop of a slot whose `wal_status` is `lost`; `CREATE PUBLICATION
  <log> FOR TABLE <target>` where none is held; `pg_create_logical_replication_slot(<log>,
  'pgoutput')` where none is held; then the read-back of the slot's plugin, type and database, the
  publication's tables, column list, row filter and operations, and the identity — a difference
  refuses `CXER6300` naming the object. `log=` must be a slot name (`[a-z_][a-z0-9_]{0,62}`,
  `CXER6300` otherwise, before the server is dialled). It answers `[log-surface
  backend=:postgres schema= table= log= key= columns= baseline=0 slot=created|held
  publication=created|held]`: the postgres baseline is read, never written.
- **`log-read`** — the position is an LSN as its decimal (an LSN spelled `X/Y` is not one,
  `CXER6300`). An EMPTY position reads the baseline: the table's rows ordered by key under one
  snapshot, with `pg_current_snapshot()` and the flushed LSN it saw, then the slot peeked up to that
  LSN with every transaction the snapshot saw dropped by xid. A position is first the target of
  `pg_replication_slot_advance` — the cursor `sync` committed, never further — and then the slot is
  peeked (`pg_logical_slot_peek_binary_changes`, `proto_version 1`, `publication_names <log>`) for at
  most 10 000 messages, whole transactions. The kit decodes `pgoutput`'s `B R I U D C T` itself. It
  answers `[log-position backend=:postgres held= earliest= latest= baseline= from= next=]` —
  `earliest=` the slot's `confirmed_flush_lsn`, `latest=` the flushed WAL, `next=` the position
  this read reaches — and one `[outcome [rows …]]` page whose rows are `[cx_seq <commit end LSN>]
  [cx_op insert|update|delete]` and the row's columns, in commit order. A slot that is gone, one
  whose `wal_status` is `lost`, or a TRUNCATE of the table answers the position alone carrying
  `lost=` — `sync`'s `CXER6413`.

Every statement is again the declaration's and the catalog's, the slot name and the positions BOUND
parameters, each step its own call and record (`<verb>--cx-log-<step>`). The capability is the
backend's, `net` for a server, as for any statement this kind runs.

**On mysql: the binary log** (`sync.md` §3.4.3). mysql keeps a log — the BINARY LOG — and the kit
reads it as a replica does, so on a `kind=db backend=mysql` gateway `log=` names nothing to make:

- **`log-install`** — the captured table's columns from `information_schema.columns` (a `cx_`
  column, or a `key=` not among them, refuses `CXER6300`), then the read-back of the server's
  four logging variables (`log_bin ON`, `binlog_format ROW`, `binlog_row_image FULL`,
  `binlog_row_metadata FULL`) from `performance_schema.global_variables` — the first that differs
  refuses `CXER6300` naming it and the value it read. It answers `[log-surface backend=:mysql
  schema= table= log= key= columns= baseline=0]`: nothing is written into the customer's database.
- **`log-read`** — the position is the binlog file's sequence number × 2^32 + an offset. An EMPTY
  position reads the baseline in ONE call, the engine's `CX SNAPSHOT <table> FOR <select>`: the
  table READ-locked, the position `SHOW BINARY LOG STATUS` answers under the lock, the rows ordered
  by key at `time_zone '+00:00'` (a BIT column as its integer, a binary string or BLOB as `0x` and
  its hex, as the decode reads them), unlocked. Then `SHOW BINARY LOGS` and `SHOW BINARY LOG
  STATUS` answer `earliest=` (the first file's start) and `latest=`, and the engine's `CX BINLOG
  :file, :pos, :max` (the replication protocol's non-blocking dump) answers at most 10 000 events
  from the position. The kit decodes `FORMAT_DESCRIPTION` (its CRC32 flag), `TABLE_MAP` (FULL
  metadata: names, signedness, charsets, ENUM/SET values), `WRITE`/`UPDATE`/`DELETE_ROWS` v2 and
  `XID` itself. It answers `[log-position backend=:mysql file= held= earliest= latest= baseline=
  from= next=]` and one `[outcome [rows …]]` page whose rows are `[cx_seq <the transaction's end>]
  [cx_op insert|update|delete]` and the row's columns, in commit order; a transaction the read did
  not reach the end of is left for the next read. A cursor whose file the server no longer lists, or
  a `TRUNCATE` of the table, answers the position alone carrying `lost=` — `sync`'s `CXER6413`.

The table name, the key and the columns are the declaration's and the catalog's, quoted; the file,
the offset and the event bound are BOUND parameters; each step is its own call and record. The
reading user needs `REPLICATION SLAVE`, `REPLICATION CLIENT` and `LOCK TABLES` on the table.

### §3.9. The adapter contract — the seam a kind plugs into (RULED: 1430-c, 1430-d)

**The kit executes ten kinds, and must execute an operator's eleventh without a
CX change.** 1430-c widened this module from one transport to five and 1430-e
to §1.1's ten, with a catalog of more behind it — and 1430-d fixed the shape
that widening takes: the engine owns only the loop invariants every connection
shares, and everything kind-specific is **declared by an adapter** rather than
written into the core. This section is that contract. It is written to be
sufficient on its own: an operator adding an in-house protocol reads §3.9 and
writes an adapter, and needs no other section of this document to know what
they owe.

**Where a kind's own section lives.** One adapter is one section of §3, and a
kind's own issue allocates the next free number as it lands — `kind=db` is
**§3.8**, allocated by #1455 before this section existed, so the numbering runs
§3.8, then §3.10 onward. `http` has no section of its own because it *is* §2
and §3.1–§3.6; §3.9.8 lists which sentences of those are `http`'s rather than
the core's, so the next adapter author can tell a protocol fact from a loop
invariant by reading a table instead of by judgment.

#### §3.9.1. The invariant — the engine never sees a transport's bytes (I-13)

The core handles exactly three classes of value, and the classification is
complete:

1. **Shapes the core defined and reads** — `[gateway]`, `[paginate]`,
   `[walk-state]`, `[limits]`, `[ledger]`, `[budget]`, `[tokens]`, `[schema]`,
   `[audit]`, `[err]`, `[findings]`.
2. **Shapes an adapter defined, which the core carries and never reads** —
   `[link]` (one live connection), `[call]` (one interaction the adapter will
   perform), `[outcome]` (what one interaction produced), and the `[detail]`
   child of `[outbound]` (§4.4). The core moves these between hooks, stores
   them on the handle and on the `[walk-state]`, and inspects nothing inside
   them.
3. **One scalar the core compares but never interprets** — the
   **continuation** (§3.9.4's `continuation` hook). The core tests it for absence and for
   equality against `[seen]`, and measures its length against the §8 bound.
   Equality and length are all the stop rule needs; what the value MEANS is the
   adapter's.

An adapter that requires the core to look inside a `[call]` or an `[outcome]`
has not met this contract; a core that looks inside one has broken it. This is
not hygiene: it is what makes §7.1's determinism, §10's hermetic corpus and the
harness of §10.1 the *same* for a REST API, a database, an SFTP drop and a SOAP
service. A core that read a status code would be a core that cannot classify a
GraphQL error carried in a 200 body, a SQLSTATE or an SSH status; a core that
read a body would be a core that has to decode XML.

#### §3.9.2. What the CORE owns — seven invariants, and why none may move

| Owned by the core | Stated in | Why it cannot be an adapter's |
|---|---|---|
| **The walk's totality and its one stop rule** — four reasons, `[seen]` by value, `max-pages=` mandatory | §2.2, §3.2, §7.2, I-6 | An adapter that owned the stop rule could write a walk that never ends, and I-6 would become a per-kind promise instead of a guarantee. The adapter says what the next continuation IS; it never says whether to take it |
| **The budget arithmetic and its two ledgers** — the half-open window, the round-up, the vendor and tenant scopes | §3.4, §4.3 | Whose window a call spends is a tenancy question, not a protocol one. Forty tenants share one vendor ceiling whether the vendor is an API or a database |
| **Retry classification into the closed set** — retryable / not, and the `retry-after=` the directive reads | §3.3, §7.3 | The closed set is the vocabulary `[?retry]`'s `[on …]` predicate reads (I-4). An adapter names WHICH of its own failures map onto which member; it never adds a member, and it never waits |
| **The credential chain** — a scheme names a handle, the deployment binds it, the value exists for one call | I-5, §2.5, §4.2 | The three refusals (`CXER6310`, `CXER6309`, `CXER6311`) are the same three for a bearer token, a database DSN and an SSH private key. A per-kind custody story is how one kind ends up logging its password |
| **The audit record's core** — `module=`, `action=`, `actor=`, `authority=`, `subject=`, `decision=`, `at=`, one record per call | §4.4 | `audit.md` §11's registry closes the detail vocabulary per MODULE, and this module is one row. An adapter writing its own record would be a second audit vocabulary under one module name |
| **Failure isolation** — reach, budget, and the directive envelope's `name=` key | §3.7, §4.5 | All three are computed from `(feature, gateway, tenant)`, which every kind has and no kind defines |
| **The bounds ceiling** — every §8 row, tightened by a deployment and never loosened | §8, §4.6 | A ceiling an adapter could raise is not a ceiling. An adapter declares bounds BENEATH it and adds rows of its own beneath it |

#### §3.9.3. What an ADAPTER declares — the seven

| # | The adapter declares | Where it lives | Refused by | Registered today |
|---|---|---|---|---|
| 1 | **Its `[gateway]` schema fragment** — the attributes and children this kind accepts | the adapter's fragment, composed onto the core `[gateway]` element by the kind table | `CXER6300`, naming the kind and the attribute | `http`: nothing beyond the core six. `db`: a backend handle's binding key and an isolation level. `soap`: a service and a port. `sftp`: a known-hosts handle |
| 2 | **Its pagination styles**, each a `style=` name valid on a gateway of this kind, under §2.2's one stop rule | the kind's own section, listed in the kind table | `CXER6301`, naming the kind and the style | `http`: `cursor`, `page`, `offset`, `link` (§2.2). `db`: a cursor COLUMN (#1455). `sftp`: a directory listing (#1457). `graphql`: a connection's `pageInfo` (#1429). A change-feed offset, for a kind that walks one |
| 3 | **Its classification table** — this kind's own failures onto §3.3's closed set | the kind's own section | `CXER6300` at registration; a failure it does not classify is not retryable, never "unknown" | `http`: §3.3's status table. `db`: driver errors — deadlock, serialization failure and connection reset retryable; constraint, syntax and permission not (#1455). `soap`: a `Fault` by subcode (#1456). `sftp`: SSH/SFTP status codes (#1457) |
| 4 | **Its audit `[detail]` vocabulary** — one element, the kind's own, carried as the single child of `[outbound]` | the kind's own section, and `audit.md` §2.3's rules bound it without reading it | `CXER6200`/`CXER6201`/`CXER6206`, which are `audit`'s | `http`: method and status (§4.4). `db`: the isolation level and the qualified statement name. `graphql`: the operation name. `soap`: the action. `sftp`: the host key fingerprint |
| 5 | **Its discovery** — how this kind answers "what shape does this system have?" | the kind's own section; the bounds are §8's | `CXER6315`, `CXER6316` | `http`: a schema or OpenAPI document (§3.6). `db`: the information-schema read. `graphql`: introspection. `soap`: the WSDL. `sftp`: a listing |
| 6 | **Its capability needs and its own bounds**, beneath §8's ceiling | the kind's own section; §11's table gains the kind's row | `CXER6300` on a bound above the ceiling, exactly as a deployment's (§4.6) | `http`: `net`. `db`: the backend's own `read`/`write` (`db_access.md` §5) and NOT `net`. `sftp`: `net` |
| 7 | **Its deployment-binding fields** — what §4.6 binds for a gateway of this kind | §4.6's per-kind row | `CXER6309` for an unbound credential, `CXER6320` for an unbound gateway | `http`: `base-url=`. `db`: a backend handle. `sftp`: a host and a host-key handle. `soap`: `base-url=` plus an endpoint address |

**The core `[gateway]` element carries six attributes and no more** (1430-d):
`name=`, `kind=`, `priority=`, `auth=`, `signing=`, `rung=`. Everything else a
gateway row says is validated by the fragment the gateway's OWN kind declares,
and a tree in which the core element carries a seventh attribute has moved a
protocol fact into the core. A `[paginate]` child is validated by the kind's
style registration, not by a core enum: `style=` names a style of THIS
gateway's kind, so `style=cursor` is a query parameter on a `kind=http` gateway
and a cursor column on a `kind=db` one, and the same four-word vocabulary means
the right thing in both places without a second name.

**The details of a connection stay first-class (I-13, second half).** A
database's isolation level, an SFTP host key, a GraphQL operation name and a
SOAP action are declared in the kind's own `[gateway]` fragment and recorded in
the kind's own audit detail. None of them is flattened into a generic
`option=`, a `params=` map or a `doc=` string. A kit that flattened them would
be a kit in which an operator cannot tell, from the declaration or from the
record, which isolation level a query ran at or which host key was trusted —
which is the control 1430-d refused to lose.

#### §3.9.4. The hooks — what the seam actually is

The contract is not a new public surface. It is the **kind dispatch of six
§6.1 verbs plus the connection lifecycle**, expressed as twelve hooks; an
adapter is the set of them for one kind, registered in the kind table:

```cx
[?def open-link    kind-hook impure [returns element] ($binding::element $opts::map {}) ...]
[?def plan-call    kind-hook pure   [returns element] ($gateway::element $verb::element $binding::element $intent::element) ...]
[?def confine      kind-hook pure   [returns element] ($reference::element $call::element) ...]
[?def perform      kind-hook impure [returns element] ($link::element $call::element) ...]
[?def continuation kind-hook pure   [returns any]     ($paginate::element $outcome::element) ...]
[?def advance      kind-hook pure   [returns element] ($paginate::element $call::element $continuation) ...]
[?def classify-of  kind-hook pure   [returns element] ($outcome::element $now::datetime) ...]
[?def subject-of   kind-hook pure   [returns string]  ($call::element) ...]
[?def detail-of    kind-hook pure   [returns element] ($call::element $outcome::element $facts::map) ...]
[?def schema-of    kind-hook pure   [returns element] ($outcome::element $opts::map {}) ...]
[?def discover     kind-hook impure [returns element] ($link::element $gateway::element $opts::map {}) ...]
[?def close-link   kind-hook impure [returns null]    ($link::element) ...]
```

Eight of the twelve are **pure**, which is the same split §6 rests on: every
decision an adapter makes is graded from a fixture, and only `open-link`,
`perform`, `discover` and `close-link` touch anything. An adapter whose
classification, continuation or detail depended on a socket would be an adapter
the harness of §10.1 cannot grade, and the kind table refuses to register it.

| Hook | Called by | Receives | Answers | What the core then does |
|---|---|---|---|---|
| `open-link` | `open` (§6.2) step 1 | the deployment binding for one gateway (§4.6) | an opaque `[link]` | stores it on the `[connector]` handle; never reads it. Every credential refusal has already happened (§4.2) |
| `plan-call` | `run` (§3.1) step 2, and `walk-begin` | the gateway, the verb, the binding, the `[intent]` | an opaque `[call]` | passes it to `confine`, then budgets, then `perform`. The auth scheme's `[auth scheme= handle=]` marker is the CORE's and rides on the call; a value never does |
| `confine` | `run` step 2, and every `walk-step` `:continue` | the reference the call must stay beneath — the binding at `run`, and the walk's current `[call]` inside `walk-step`, which `walk-begin` derived from that binding — and the candidate `[call]` | the `[call]`, or an `[err]` | refuses the call. This is I-7 for a kind that is not HTTP: `http` refuses a changed scheme, host or port (`CXER6319`); `sftp` refuses a path outside the bound root; `db` refuses a statement addressing a schema the binding does not name. `walk-step` is pure and takes no binding (§6.1), which is why the reference is the current call there and why `walk-begin` is the one place the binding's reach enters the walk |
| `perform` | `run` step 5, inside the declared directive envelope | the `[link]` and a `[call]` | an opaque `[outcome]` | nothing — the envelope of §3.1 is wrapped AROUND this hook, so retry, rate limiting, timeout and circuit breaking are the core's for every kind and an adapter still writes none of them (I-4) |
| `continuation` | `walk-step` (§3.2) | the `[paginate]` and the `[outcome]` | the next continuation, `()` for absence, or an `[err]` | applies §2.2's stop rule to it: absence → `:absent`, an empty page → `:empty`, a repeat in `[seen]` → `:cycle`, the page count → `:max-pages`. The adapter reports; the core decides |
| `advance` | `walk-step`, on `:continue` only | the `[paginate]`, the current `[call]`, the continuation | the next `[call]` | puts it on the `[walk-state]` and repeats §3.2 step 2 |
| `classify-of` | `run` step 6, through `classify` (§6.1) | the `[outcome]` and `$now` | a value, or an `[err]` marked `retryable=` and carrying `retry-after=` where the kind has one | feeds it to the `[on …]` predicate and to `audit-record`. The `retry-after=` normalization and the 5-minute clamp of §3.3 are the CORE's, applied to whatever number the adapter answers |
| `subject-of` | `audit-record` (§6.1) | the `[call]` | the record's `subject=` | writes it verbatim into the record. The adapter is where redaction happens because only the adapter knows what is identifying: `http` strips the query string, `db` answers the qualified statement or table name and NEVER the SQL text, `sftp` answers host and path, `soap` answers the endpoint and the action |
| `detail-of` | `audit-record` | the `[call]`, the `[outcome]`, the core's facts | one element | moves it verbatim into `[outbound]` as its single child (§4.4, `audit.md` §2.3) |
| `schema-of` | `describe` (§6.2), through §6.1's `schema-of` | the `[outcome]` | a `[schema]` | enforces every §8 schema bound BEFORE the adapter's parse where the bound is a byte count, and after it where the bound is a node count |
| `discover` | `describe` | the `[link]` and the gateway | an `[outcome]` | hands it to `schema-of`. Discovery never changes the grammar (§3.6), for every kind |
| `close-link` | `close` (§6.2) | the `[link]` | `null` | drops the handle. Idempotent, the `io`/`net` posture |

**Two hooks that deliberately do not exist.** There is no `retry` hook and no
`wait` hook: I-4 holds for every kind, and an adapter that slept would be the
second retry loop CK-8 refused. There is no `record` hook: an adapter supplies
the detail and the subject, and the record is written once, by the core, for
every kind.

#### §3.9.5. What the four transports need that `http` does not

`http` is a request/response protocol over a stateless connection with a URL, a
status code and headers. The other four each break one of those assumptions,
and the contract above is shaped by exactly those breaks:

| The break | Whose | How the contract absorbs it |
|---|---|---|
| **There is no URL and no base URL** — the connection is a backend handle (`[sql-db handle=N]`, `db_access.md` §3) or an SSH session | `db`, `sftp` | §4.6's binding is per KIND (declaration 7): `base-url=` is `http`'s row, a backend handle is `db`'s, a host plus a known-hosts handle is `sftp`'s. `open-link` receives the row its own kind declared |
| **There is no status code** — a driver error, a SOAP `Fault` inside a 200, a GraphQL `errors` array inside a 200, an SSH status | all four | `classify-of` receives the opaque `[outcome]`, not a status. §3.3's table is `http`'s instantiation of a contract whose general form is "this kind's failures onto the closed set" |
| **The reach that must be confined is not a host** — a filesystem path, a schema or table, a service endpoint | `sftp`, `db`, `soap` | `confine` is the kind's own I-7. `CXER6319` is `http`'s and `soap`'s name for it; a kind whose escape is not a host escape names the refusal in its own section, in this module's band |
| **A connection carries state across calls** — a transaction and its isolation level, an SFTP session, a subscription | `db`, `sftp` | The `[link]` is opaque and per `(deployment, feature, tenant, gateway)`, exactly as the token cache is (§3.5). A kind whose calls must share a scope carries that scope IN the `[link]`, and `open`'s idempotence (§6.2) is what makes the scope reusable rather than re-established per call |
| **A page is not a decoded document** — a directory listing, a row set, a byte stream | `sftp`, `db` | `continuation` and the emptiness test are the adapter's report, not a body inspection. §2.2's "no sequence member with at least one item" is `http`'s reading of EMPTY; a kind states its own, and the four stop reasons do not change |
| **A transfer has no items, only bytes** — an SFTP `get` of a 9 GB file | `sftp` | §8's per-page item bound (`CXER6324`) is an `http` and `db` bound; a kind that transfers bytes declares a byte bound beneath §8's payload ceiling (`CXER6323`) and a duration bound, and says so in its section |
| **The credential is not a header** — a DSN, an SSH private key, a WS-Security UsernameToken | `db`, `sftp`, `soap` | §2.5's closed set is the set of schemes the CORE executes for `http`. A kind whose backend performs its own authentication declares `auth=` naming the handle its backend wants, and the three refusals of §4.2 are unchanged — the chain is scheme, handle, binding, one call, and no kind is exempt from it |

#### §3.9.6. Capabilities, bounds and reach, per kind

- **Capabilities.** §6.6's capability column is the union the core needs plus
  the adapter's declared needs for the kinds a deployment actually binds. A
  `kind=db` gateway needs the backend's `read`/`write` and does **not** need
  `net`; a `kind=sftp` gateway needs `net`; every kind needs the `write` the
  audit record costs and the `clock` the budget reads. A build whose gateway is
  `kind=db` and whose grant is `net` alone is refused at `open`, with the same
  `CXER0271` and for the same reason a missing `net` is (§6.6's "before pack
  availability" rule holds per kind).
- **Bounds.** Every §8 row is a ceiling for the kinds it applies to. An adapter
  adds rows beneath it and may not raise one; a deployment tightens both
  (§4.6). §3.9.8 says which of §8's rows are `http`'s.
- **Reach and the narrowing.** §4.5's arithmetic is over the hosts a
  deployment's gateway bindings name. An adapter states what its binding
  NAMES as reach — a host and port for `http`, `soap` and `sftp`, the backend's
  host for a networked database, and nothing at all for a file-backed one — and
  the narrowing is computed over that set unchanged. A kind that named no reach
  and opened a socket anyway would defeat CK-10, and the kind table refuses to
  register an adapter that declares `net` among its capability needs (row 6)
  and no reach (row 7).

#### §3.9.7. Adding a kind, and exactly what it costs

**Nothing in the core changes.** An adapter is four artifacts and one registry
row, and a reviewer can check the list mechanically:

| # | Artifact | Content | Checked by |
|---|---|---|---|
| 1 | **One spec section** of §3, following the template below | the seven declarations of §3.9.3 | `make placement-gate` — a kind in the table with no spec section fails the tree |
| 2 | **One corpus section** | §10.1's harness instantiated for this kind, plus the kind's own attack classes and vocabulary cases | `make placement-gate` — a kind with no corpus section fails the tree; the kind table's own check refuses an adapter whose corpus omits a harness row |
| 3 | **One V file**, registered in the kind table | the twelve hooks of §3.9.4 | the kind table's registration check: an adapter with **no schema fragment**, **no classifier** or **no pagination style** is refused at registration, not at first call |
| 4 | **One registry row** in `registry/modules.cxd` | `planned` when the spec lands, `current` when the code does — a module row for a kind that is its own module (`graphql`, `soap`, `sftp`), and this module's own row for a kind that is not (`db`) | `make placement-gate`, over the same four dimensions every module row carries (RULED: 1427-f, OL-15) |

**The template a kind's section follows**, in this order, so that four adapter
sections written by four agents read as one document:

1. **The declaration fragment** — the attributes and children this kind adds to
   `[gateway]`, with a worked `[gateway]` row.
2. **The pagination styles** — each `style=` name, its required and optional
   attributes, what its continuation is, and what EMPTY means for this kind.
   §2.2's four stop reasons are cited, never restated.
3. **The classification table** — this kind's failures in one column, §3.3's
   closed set in the other, with the retryable ones justified by what the
   remote system states it did not do.
4. **The audit detail** — the one element, its attributes, and what is
   deliberately absent from it.
5. **Discovery** — what document or query answers "what shape is this system",
   and which §8 bounds apply.
6. **The binding fields** — what §4.6 binds for this kind.
7. **Bounds and capabilities** — the rows beneath §8's ceiling, and the
   capability set.
8. **The attack classes** — the kind's own, in the shape of §8's eight, each
   with the corpus family that grades it.
9. **The ingest** — the kind's declarative description (a WSDL for `soap`, an
   SDL or introspection result for `graphql`, an information-schema read for
   `db`, an AsyncAPI document for `webhook` and `stream`) and the build-time,
   pure transform from it to a connector package skeleton, under §6.3's rules
   exactly: fixture in, canonical `[package]` out; what the description states
   becomes a declaration, what it does not state becomes an authoring TODO and
   never a guess (idempotency is always a TODO, I-8/CK-4b); §6.3's refusals for
   a document over the §8 bounds, not accepted, or with an unnameable
   operation; re-ingest is the version loop, never a runtime read (CK-4). A
   kind whose description describes no operations (`sftp`, `ftp`: a listing)
   says so and states what an author writes by hand. Onboarding one connector
   of any kind costs a declaration, the two defs of §13.2 and a deployment
   binding — never protocol or engine code (RULED: 1430-g).

An adapter that stops after step 4 has an ungraded attack surface, and §15 is
where that shows: a capability, a bound or an error code with no section and no
case family is a defect in this document, and the rule is the same for a kind's
section as for the core's.

#### §3.9.8. Which sentences of §2 and §3.1–§3.6 are `http`'s

The core was written when `http` was the only kind, so the following are
`http`'s adapter declarations rather than core invariants, and a second kind
neither inherits nor contradicts them:

| `http`'s | Core's, in the same section |
|---|---|
| §2.2's four styles and their attributes; "no sequence member with at least one item" as the test for EMPTY | the one stop rule, the four reasons, `max-pages=` mandatory, `[seen]` by value |
| §2.5's seven schemes and §2.6's two signing schemes | a scheme names a handle and never a value; an unknown scheme refuses |
| §3.1 step 2's method, path template, query and headers; step 4's header application | the ORDER of the seven steps, and the nesting order of step 5's envelope |
| §3.3's status table, `Retry-After` parsing, and the delta-seconds/HTTP-date forms | the closed set, `retryable=`, the 5-minute clamp, and that a malformed wait is dropped and recorded |
| §3.6's schema document and OpenAPI fetch | "discovery never changes the grammar", and every §8 schema bound |
| §8's `Link` header bytes, links per header, and the `Link`-specific `CXER6305` | pages per walk, items per page, payload bytes, cursor length, `[seen]` retention, the `Retry-After` ceiling, the schema bounds |
| §9's `CXER6305` and `CXER6319`'s host reading | every other code in the band |

#### §3.9.9. The CATALOG — the kinds behind this release, and what each costs (RULED: 1430-e)

§1.1 names eleven executable kinds and says that a kind whose client CX does not
have is not one of them. This section is the list of those, written down rather
than remembered, so that a consumer reading this page can see **where the kit is
going** and so that **no kind arrives without its placement decision** (OL-15).

Three properties hold of every row, and they are what make this a catalog rather
than a roadmap:

- **Nothing here is in this release.** A row is not a commitment to a date and
  not a partial implementation waiting to be finished. The kit executes §1.1's
  eleven kinds and refuses an unregistered `kind=` by name (§3.9.4's
  registration check); a catalog kind is simply a `kind=` the adapter table does
  not carry.
- **Each row becomes its own issue, with a ledger placement row, when the owner
  schedules it** — ring, spec path, code path, corpus path and namespace decided
  BEFORE the spec is written, never after (OL-15). The `Placement` column below
  records a *candidate*, which is the reading that made the cost estimate, and a
  candidate is not a decision.
- **The cost column is honest about the expensive half.** A kind costs one
  adapter — four artifacts and one registry row, §3.9.7 — only when CX already
  speaks the protocol. A kind CX has no client for costs a **module** first, and
  a module is a placement decision plus a spec the owner reads. The catalog
  exists so that difference is visible without anybody re-deriving it.

| Kind | What it is, as a connection | Pagination style | What it costs beyond an adapter | Placement candidate |
|---|---|---|---|---|
| `grpc` | a service whose calls are typed and whose streams are first-class; the store already speaks it internally | a server-streaming call's messages, or a request's own page token — decided with the module | **a general gRPC client module** — the largest of these, and the only one CX has an existing internal consumer for | platform-group module |
| `kafka` | a backend of `kind=bus`: a partitioned log whose position is a committed offset | inherited from `bus` (§3.18): a page ARRIVES and is then acknowledged | **a client** — a forked C library or V over `net`, decided per backend, not once for all three | a `bus` backend; module placement per backend |
| `amqp` | a backend of `kind=bus`: a broker with queues, exchanges and per-message acknowledgment | inherited from `bus` | **a client**, same decision as `kafka` and on its own terms | a `bus` backend; module placement per backend |
| `mqtt` | a backend of `kind=bus`: a topic tree with three delivery qualities | inherited from `bus` | **a client**, same decision again — three backends, three answers, because a shared answer would be a guess | a `bus` backend; module placement per backend |
| `ldap` | a directory read as a SOURCE: entries under a base DN | **a paged search** — the directory's own paged-results control is the continuation | **an LDAP client module** | platform-group module |
| `s3` / object storage | a bucket read as a source or written as a sink | **a bucket listing** — the listing's continuation token | possibly nothing: the transport is HTTPS, so it **may ride `kind=http`**. What it does add is a signing scheme — **AWS SigV4 joins §2.6's set**, which is a core table gaining a row, not a new module | likely `http` plus a §2.6 scheme |
| `odata` | a dialect of `kind=http`, not a transport of its own | `$skiptoken` — a registered style under §2.2, `$metadata` as discovery under §3.6 | **likely no new module at all**: a pagination style, a discovery document and an ingest | `kind=http`, styles and ingest only |
| `filesystem` | a local or mounted directory as a drop | inherited from the file surface: a listing IS the page (§3.13, §3.14) | **nothing but an adapter over `io`** — the file-surface contract `sftp` and `ftp` already share is the whole of it, which makes this the cheapest row here | `connector`, over `cx-stdlib/io` |
| raw `tcp` | a framed protocol over a socket, for the vendor that publishes nothing else | none that is general — framing is the vendor's, so the adapter declares it | **an adapter per framing**, over `net`. The honest row: this is where the kit's "one adapter per kind" promise stops being cheap, and it is listed so that is stated rather than discovered | `connector`, over `cx-platform/net`; per-framing |

**What this catalog is not.** It is not an extension point: an operator who
needs a kind before CX schedules it writes an adapter under §3.9 against a
client module they supply, which is exactly the path §3.9 is written to be
sufficient for. It is not a deferral register either — I-9 already states that
CX ships no vendor's connector, and every row here is a *transport*, not a
vendor. And it is not the `kind=db` backend list: adding `mssql`, `oracle`,
`mongodb`, `duckdb`, `clickhouse`, `snowflake` or `bigquery` changes nothing in
`kind=db` or in `db_access`'s core, because that list is an open declared-by-
adapter registry inside `db_access` (RULED: 1455-a) and not a kind at all.

### §3.10. `kind=webhook` — an INBOUND transport (RULED: 1430-e, 1430-d, 1430-g)

**The third adapter, and the first that does not dial.** A `kind=webhook`
gateway is a route the deployment mounts on its `[?http-service]` (`code.md`
§10.3, `http.md` §1): the VENDOR drives it, the request arrives, the adapter
verifies the signature scheme the gateway declares, dedupes by delivery id and
lands the event in [`journal`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) on the connector's stream.
`tooling/cxfabric/webhook-adapter.cx` is the precedent this section replaces —
a hand-written door with its own route table, its own bearer check, its own
publish call and its own back-pressure — and what the kit replaces it with is a
DECLARATION. Everything above the bytes is the core's, unchanged: the walk, the
classification, the budget, the credential chain, the record, the bounds.

**What inbound changes, and what it does not.** Nothing of §3.9.2 moves. The
engine still plans, confines, budgets, performs, classifies and records; it is
the arrows that reverse. The walk is the inbound QUEUE rather than a vendor's
pages (§3.10.2); §3.4's window is read in reverse — the SENDER spends it and the
door answers a 429 with `Retry-After` rather than honoring one (§3.10.7);
§2.6's signing schemes gain their verify direction, which is the same
computation run the other way (§2.6, §3.10.1); and the audit record stays one
per delivery under the `[outbound]` head, with the direction carried in this
kind's own detail (§3.10.4). **Pagination does not apply** — there is no page
parameter, no vendor cursor and no `Link` header, because nobody is being
asked for a second page.

**What this section does NOT change.** No core invariant of §3.9.2, no sentence
of §3.1–§3.6, and no verb of §6. It adds two codes, `CXER6328` and `CXER6329`
(§9), for two refusals no existing code names: a signature that does not verify
and a delivery outside the replay window.

#### §3.10.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=webhook` adds six, validated by this fragment and refused
`CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `path=` | yes | the ROUTE this gateway declares, as a path and nothing else — no scheme, no authority, no query string. It is the gateway's REACH (§3.10.7), and the origin it is served at is the deployment's `[?http-service]` (I-2, §3.10.6) | `CXER6300` on a path carrying a scheme, an authority or a query; `CXER6327` at `confine` on a delivery whose route is another |
| `method=` | no | the method the route accepts — `POST` (the default) or `PUT`. A sender that pushes with another is answered 405 by the service surface and reaches no gateway | `CXER6300` on a value outside the pair |
| `signature-header=` | yes where `signing=` is declared | the header the MAC is carried in. §2.6 says "a declared header" and this is where a `kind=webhook` gateway declares it | `CXER6300` absent where `signing=hmac-sha256-header`; `CXER6311` on a name carrying CR, LF or NUL |
| `timestamp-header=` | no | the header carrying the sender's instant, compared against `replay-window=`. Absent, the window is evaluated over the dedup index's first-seen instant instead, and the section says which rather than pretending both are the same | `CXER6300` on a name carrying CR, LF or NUL |
| `delivery-id=` | yes | where the vendor's delivery id is read from: `header:<name>`, or a CXPath over the decoded body. It is the dedup key's IDENTITY (§3.10.2) | `CXER6300` absent or unparseable; `CXER6311` on a value carrying CR, LF or NUL |
| `replay-window=` | yes | a duration. A delivery whose signed instant is older is refused `CXER6329`, and the window is what bounds the dedup index (§3.10.7) | `CXER6300` absent, not a duration, or over the ceiling of §3.10.7 |

```cx
[source
 [gateway name=orders-hook kind=webhook signing=hmac-sha256-header
   path='/hooks/orders' method=POST
   signature-header='x-signature' timestamp-header='x-timestamp'
   delivery-id='header:x-delivery-id' replay-window='5m'
   doc='the order book — the vendor pushes, we receive'
   [paginate style=queue max-pages=1000 size=100]]]
```

**One gateway is ONE route.** A second route is a second gateway, and a
`[route]` list child is refused `CXER6300` at validate. A gateway is how one
transport is reached, and two paths reached through one row would make the
audit record's `subject=`, the budget's ledger key and `confine`'s reference
ambiguous in the same stroke.

**The verify direction, and why it needs no verb** (§2.6). `sign` is pure —
request in, key in, `$now` in, signed request out — so verification is that
same function run over the RECEIVED bytes with the bound key, and the result
compared to the carried signature in constant time. There is no second signer
and no `verify` verb: a kit with two implementations of one MAC is a kit whose
two implementations disagree under a rotated key. The preimage is
`hmac-sha256-header`'s raw body exactly as §2.6 states; the timestamp is
compared against `replay-window=` and is not part of it.

**`auth=` on a `kind=webhook` gateway is what the DOOR requires of the sender**
— a bearer token the vendor was given, or the mTLS client certificate the
service surface terminated — and it names a HANDLE, resolved within the kind
exactly as `kind=db`'s backend scheme is (§3.9.5). **§2.5's closed set gains
nothing**: it is the set of schemes the CORE executes for `http`. The three
refusals of §4.2 are unchanged — scheme, handle, binding, one call — and a
verification key or a shared secret written into a feature document or a
gateway row is `CXER6310` at validate and again at `open` (`connector-436`,
`connector-415`).

#### §3.10.2. The pagination style — the inbound QUEUE is the walk

Pagination in the vendor's sense does not exist here: nothing is asked for a
second page. What the walk drains is the QUEUE of deliveries the door has
already accepted, and `kind=webhook` registers exactly **one** style, whose
name says so.

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `queue` | `size=` | — | the `id=` of the LAST delivery in the drained batch — the queue position the next drain resumes from |

`size=` is the drain's delivery count, beneath §8's per-page item bound, and
`advance` is the current `[call]` with `after=` set to the continuation;
nothing else about the call changes. A style this kind never registered refuses
`CXER6301` naming the kind and the style (`connector-405`).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated; this kind's readings of the two conditions are:

- **ABSENT** — the drain carries FEWER deliveries than `size=`. A short drain
  has emptied the queue, so the continuation is `()` and the walk stops
  `:absent` (`connector-441`).
- **EMPTY** — the `[queue]` element carries no `[delivery]` child. A vendor
  that pushed nothing is an ordinary completion, not a failure
  (`connector-442`).
- `:cycle` catches the queue that does not advance — a drain whose last
  delivery id is one already walked, which is a door not acknowledging what it
  handed out — and `max-pages=` bounds ONE drain, leaving the rest for the next
  run with the err that makes the bound visible rather than silent (I-6,
  `connector-402`, `connector-403`).

**Dedup is by CONTENT ADDRESS over the declared delivery id, and by nothing
else.** The key is `sync.md` §2.5's, implemented here rather than restated: the
IDENTITY is the value `delivery-id=` names, and the ADDRESS is the `store`
content address of the delivery's canonical bytes (`store.md` §11) — the same
address the journal computes when the payload is stored as its own document, so
the key costs no second hash and cannot disagree with what was recorded. A
delivery whose id is already in the index is answered **200** and lands
nothing: a duplicate is not an error, it is the at-least-once a sender is
entitled to, and exactly-once-effective is the guarantee (I-4,
`connector-431`). No timestamp heuristic and no "looks the same" is ever a
dedup decision.

**The landing.** One accepted delivery is one `journal:append`, on the
CONNECTOR's stream and under the gateway's declared `rung=` (§12,
composition.md §2.1). The kit invents no second durability story and reads no
other stream (`connector-443`).

#### §3.10.3. The classification table

This kind's failures onto §3.3's closed set. The adapter names which of its own
failures map onto which member; it adds no member, decides no wait, and sleeps
nothing (§3.9.2, I-4). The retryable rows are justified by **what is known not
to have happened**, which is the only justification a retry is safe on:

| The failure | Classification | Why |
|---|---|---|
| **the journal append failed** | `CXER6307`, **retryable** | the append did not commit, so the delivery is still owed. The same drain again is the same drain, and the dedup index is what makes the repeat exactly-once-effective |
| **the dedup index could not be read or written** | `CXER6307`, **retryable** | `store` states it did not read. Nothing landed, and a landing with no index write would be a duplicate nobody can detect afterwards |
| **a signature that does not verify** | `CXER6328`, **not retryable** | re-verifying the same bytes with the same key fails again. A key that rotated is a binding change, not a transient one, and the door answers 401 |
| **a delivery outside the replay window** | `CXER6329`, **not retryable** | the window only moves further away. The door answers 400 |
| **a delivery on a route the binding did not mount** | `CXER6327`, **not retryable** | the door answers 404 and nothing reaches a gateway (§3.10.7) |
| **a body over the bound** | `CXER6323`, **not retryable** | the door answers 413 before the body is decoded, because decoding an unbounded body is the denial of service the bound exists to prevent |
| **the sender's window is spent** | `CXER6307` carrying `retry-after=` and `scope=`, **retryable by the SENDER** | the door answers 429 with `Retry-After`. The wait is the sender's and this module still sleeps nothing (§3.10.7) |

**`retry-after=` runs the other way here.** Every other kind HONORS a header
someone else wrote, and §3.3's normalization and its 5-minute clamp are the
core's for those. This kind WRITES one, and what it writes is `budget`'s own
answer — the time until the oldest in-window spend leaves the window, rounded
up (§3.4) — rendered as delta-seconds. A door that answered a constant would be
telling every sender to return at the same instant, which is how a thundering
herd is built (`connector-446`).

#### §3.10.4. The audit detail — `[webhook]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
the core's for every kind and are not restated here.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='/hooks/orders'
       decision=:announced at='2026-09-14T10:04:11Z'
  [outbound gateway=orders-hook verb=order-created attempts=1 pages=1 tenant=tenant-17
    [webhook direction=inbound route='/hooks/orders' method=POST
             scheme=hmac-sha256-header delivery='d-1001'
             address='sha2-256:50f9dc0a' outcome=:accepted status=200
             stream='orders-hook' events=1]]]
```

| `[webhook]` carries | Why |
|---|---|
| `direction=` | `inbound`, always, and stated rather than implied. `action=:outbound` and the `[outbound]` head are the CORE's words for every kind (§10.1's harness row 6 pins them), so the direction is the adapter's to carry — renaming a core word is a change §3.9.2 forbids an adapter |
| `route=` | the DECLARED path, never the request URL |
| `method=` | which of the pair the sender used |
| `scheme=` | the verification scheme that admitted the delivery. An estate whose gateway verifies an HMAC in one deployment and a bearer in another cannot be read without it |
| `delivery=` | the delivery id — the dedup identity (§3.10.2) |
| `address=` | the content address of the delivery's canonical bytes. It is what ties the record to the journal entry without copying the payload |
| `outcome=` | `:accepted`, `:duplicate`, `:refused` or `:throttled` — the four things that can become of a delivery |
| `status=` | what the door answered the sender |
| `stream=`, `events=` | the journal stream the event landed on, and how many landed. A duplicate records `events=0` |

`subject=` is the **declared route** — `/hooks/orders` — and **never the request
URL** (I-5, §3.9.4). A sender controls the query string and the origin is the
deployment's, so neither belongs in the record; this is the same projection
`http` makes when it strips a query string and `db` makes when it answers a
table name.

**Deliberately absent from `[webhook]`**: the request BODY; every header; the
signature bytes; the verification key (`CXER6311` where one would be rendered);
and the sender's address beyond what §4.4 already carries. The record carries no
body in either direction, and inbound the body is the vendor's push
(`connector-421`, `connector-445`, `connector-416`).

#### §3.10.5. Discovery — the vendor's event catalog, bounded

`describe` (§6.2) answers "what shape does this system have?" for a
`kind=webhook` gateway from the VENDOR's event catalog — the AsyncAPI document
held with the package (§3.10.9) — and never from a live query: this kind dials
nothing, and there is nothing to ask. The pure half is `schema-of` over the
catalog, so a catalog bomb is graded with no listener (`connector-447`).

A vendor that publishes no catalog answers an **empty** `[schema]` and
`describe` says so, exactly as `redis` does for `kind=db`, rather than inventing
a grammar from the deliveries it happens to have seen — a grammar that changed
under a running deployment is what §3.6 refuses. Every §8 schema bound applies,
counted in this kind's units: an event is a node, a field is a node, and the
byte bound is the catalog document's. An unreachable or unparseable catalog is
`CXER6315`; one over the depth, node or expansion bound is `CXER6316`.

**Discovery never changes the grammar** (§3.6), for this kind as for every
other. A discovered event informs validation and the agent-facing description
(§5.2); it does not add a noun, a verb or a field to a running feature.

#### §3.10.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), and for an inbound kind that means it declares a PATH and never an
origin:

| Bound per `kind=webhook` gateway | What it is |
|---|---|
| **the service surface** | which `[?http-service]` mounts this gateway's route, and at which origin. The deployment owns the listener, the TLS and the address; the feature owns the path. `open-link` receives this row and stores the `[link]` opaquely (§3.9.4) |
| **the mount prefix** | where the deployment prefixes the declared route. It may PREFIX and may not replace — a bound route that does not END in the declared `path=` is `CXER6300`, the §4.6 rule for every bound read for a path |
| **the verification key**, per gateway per tenant | a handle, §4.2. The value is resolved at the door and exists for the duration of one verification. A vendor that gives one secret per endpoint and a vendor that gives one per tenant are both expressible, and neither writes a value into a document |
| `credential=` per gateway per tenant | a handle, §4.2, where `auth=` declares what the door requires of the sender |
| **the sender budget** | §4.3's per-tenant budget, read in reverse: the window a SENDER may spend (§3.10.7) |

Everything else §4.6 binds — the retry envelope, the timeout and breaker
thresholds, the §8 bounds a deployment tightens — is the core's and is the same
for this kind. A `base-url=` on a `kind=webhook` gateway is an unknown attribute
and refuses `CXER6300`; a declared scheme with no binding is `CXER6309` at
`open` and never at validate, because a deployment that boots and then fails on
the first delivery has failed in the wrong place and inbound the first delivery
is a customer's (`connector-417`, `connector-448`).

#### §3.10.7. Bounds and capabilities, and the window in reverse

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=webhook` |
|---|---|
| items per page — 100 000 | DELIVERIES per drain; over it is `CXER6324` |
| response body bytes — 64 MiB | the REQUEST body's bytes — the direction is reversed and the bound is not; over it is `CXER6323`, measured before the body is decoded |
| cursor length — 4 KiB | the DELIVERY ID's length; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | drains per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.10.5's units |
| `Retry-After` honored — 5 minutes | this kind WRITES one rather than honoring one; the ceiling is the value it may write |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

Two rows are this kind's own, beneath the ceiling:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| `replay-window=` | 15 minutes | `CXER6300` at validate. The dedup index is bounded BY this window, so a window nobody bounds is a replay surface that grows without one |
| declared routes per gateway | 1 | `CXER6300` at validate (§3.10.1) |

**The window in reverse.** §3.4's arithmetic is the same one and is not
restated. Outbound, `budget` answers whether this connector may spend the
vendor's window; inbound, it answers whether this SENDER may spend the
deployment's — the half-open edge, the over-long ledger, `max=0` and the
round-up all read identically, and the refusal still names WHICH window refused.
What differs is only what is done with the answer: the door writes a 429 with a
`Retry-After` derived from it, and this module sleeps nothing (I-4,
`connector-434`, `connector-446`, `connector-407 … 411`).

**Capabilities.** A `kind=webhook` gateway needs **no `net`**. The listener's
`net` is the deployment's `[?http-service]`'s; this kind mounts a route on a
socket somebody else bound and opens none of its own. It needs the core's: the
`write` the audit record costs through `audit:emit`, the `write` the journal
append costs, the `read` the deployment binding and the dedup index cost, and
the `clock` the budget window and the replay window read.

**Reach, and the CK-10 narrowing.** §4.5's arithmetic is over what a
deployment's gateway bindings NAME as reach. A `kind=webhook` gateway names
**no host at all** — an inbound transport dials nothing, so it adds nothing to
the narrowing, and §3.9.6's rule that an adapter declaring `net` must name a
reach is satisfied by declaring neither. The reach `confine` enforces per
delivery is a different one and is this kind's own: the ROUTE the binding
mounted. A delivery on another — a traversal in the mount prefix, a second path
the feature never declared — is `CXER6327`, the reach escape, not `CXER6319`,
because nothing about a route is a host (§3.9.5, `connector-433`,
`connector-424`).

#### §3.10.8. The attack classes

This kind's own, in the shape of §8's eight, each with the corpus family that
grades it. Five of them were named with the decision.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A forged signature** — a MAC that does not verify, one made with a rotated key, an absent signature header, a valid MAC over different bytes | `CXER6328` | `connector-430` |
| 2 | **A replayed delivery** — the same delivery id pushed twice, at-least-once from a sender that never saw the 200 | none — the second is `:duplicate`, answered 200, and lands nothing (§3.10.2) | `connector-431` |
| 3 | **A delivery outside the replay window** — an old capture re-sent after the dedup index has aged past it | `CXER6329` | `connector-435` |
| 4 | **A body over the bound** — a push larger than the payload ceiling, a drain with more deliveries than the item bound | `CXER6323`, `CXER6324` | `connector-432` |
| 5 | **A route the feature did not declare** — a delivery on an unmounted path, a traversal in the mount prefix, a binding that mounts a route no `[gateway]` declared | `CXER6327` | `connector-433`, `connector-424` |
| 6 | **A sender flooding the window** — one sender spending a shared budget, a burst across the window edge, a sender whose flood would answer another sender a 429 | `CXER6307` carrying `retry-after=` and `scope=`, written as the 429 | `connector-434`, `connector-423` |
| 7 | **A key or a credential in a declaration or the record** — a shared secret on a gateway row, a resolved key rendered into the audit detail | `CXER6310`, `CXER6311` | `connector-436`, `connector-415`, `connector-416` |
| 8 | **Control characters in a delivery id** — CR, LF or NUL in the id, which becomes a `[seen]` entry, a dedup identity and a persisted cursor | `CXER6311`, re-raised unchanged by `sync` where the cursor would be persisted (`sync.md` §3.3) | `connector-437`, `connector-414` |

The rate-limit window edges, the budget's two ledgers and the credential
chain's three refusals are graded through this adapter by the §10.1 harness
instantiated at `connector-400 … 424`, because they are the core's and a core
invariant that holds for `http` and fails for an inbound transport is not an
invariant.

#### §3.10.9. The ingest — an AsyncAPI document to a package skeleton

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), under §6.3's rules
exactly. **The input is the vendor's AsyncAPI document** — the same one §3.10.5
answers `describe` from — taken once at build time and held as a fixture. The
transform is pure: fixture in, canonical `[package]` out, no network and no
live listener.

| The document states | becomes |
|---|---|
| a channel the vendor PUBLISHES to | a `[gateway kind=webhook path=<the channel's address>]` with a `[paginate style=queue max-pages=… size=…]` at the spec'd defaults |
| a message on that channel | a `[noun]` named from the message, with one `[field]` per property |
| a property's type | the field's type through the carrier mapping; a type the mapping does not carry becomes an authoring TODO naming the property and never a guess |
| a property's requiredness | the field's optionality |
| a message header bound to a correlation or message id | a `delivery-id=` CANDIDATE, named in an authoring note and never declared. An id the vendor does not guarantee unique is the silent duplicate-landing defect, and guessing it here is how a feature quietly lands the same event twice |
| a security scheme (`httpApiKey`, `http` bearer, `X509`, an HMAC signature) | the gateway's `auth=` or `signing=` NAME and an authoring note naming the handle the deployment must bind; never a value, and never a scheme outside §2.5/§2.6's closed sets — an unmappable one is an authoring TODO (I-5, §4.2) |
| a server's URL | **nothing in the package** — an inbound route has no origin. The `[?http-service]` is the deployment's (I-2, §4.6), and the URL becomes an authoring note naming the sandbox and production candidates |
| anything about a replay tolerance | **nothing** — an authoring TODO naming `replay-window=`. How long a delivery may sit in a sender's retry queue is a business fact, and a document states none |
| anything about back-pressure | **nothing** — an authoring TODO. What a deployment will accept per sender per minute is the deployment's (§4.3) |
| anything about idempotency | **nothing** — an authoring TODO per act verb, always (I-8, CK-4b) |
| a channel it describes with no message | an authoring TODO naming the channel — a route with no event shape is a route an author declares by hand |

**Refusals**, §6.3's, in this kind's terms: a document that is not an AsyncAPI
document this transform accepts, or one over the operation bound, is
`CXER6317`; a channel, message or property whose name cannot become a noun,
verb or field name, or whose name collides with another's, is `CXER6318`; a
document over §8's schema bounds is `CXER6316` (`connector-449`).

**Re-ingestion is the version loop, never a runtime read** (CK-4). A vendor adds
an event; the author re-ingests, re-publishes, re-pins, and the estate crosses
the version with `migrate` and the fleet preflight — the same loop as any
dependency.

Onboarding one webhook connector therefore costs the declaration of §3.10.1
(ingested from the catalog), the two defs of §13.2 and a deployment binding —
never protocol or engine code (1430-g).

---

#### §3.10.10. The door — the two pure halves around one push (normative; RULED: STREAM-1; cx-private#1735; cases connector-1322, connector-1323)

The listener is the deployment's (§3.10.7), but what a door does around ONE
push is the kit's, so that a host mounting a gateway's declared route
(composition.md S-29) writes no door per package. The door has two pure verbs,
and the feature's own `apply` (§1.2) runs between them. `apply` calls `run`
with `op=receive` and lands the delivery.

1. **`door-delivery GATEWAY REQUEST` reads the push.** It turns a `[request]`
   in the shape a `[?http-service]` handler reads into the `[delivery id= at=
   signature= bytes= [body …]]` that `run` admits. Each part comes from the
   header the GATEWAY declares (§3.10.1): `delivery-id=` gives the id,
   `timestamp-header=` the sender's instant and `signature-header=` the MAC.
   Header names compare case-insensitively. An absent header reads as the
   empty string, which `run` then refuses by the classification table
   (§3.10.3). The body is the RAW text, measured in bytes and never decoded
   (`connector-1322`).
2. **`door-answer VERDICT` writes the answer.** It turns the verdict into the
   `[response]` the sender gets. The verdict is a map of its parts, never the
   `[err]` itself, because an err handed to a call propagates out of it
   (code.md §9.2).
   - `{delivery: duplicate:}` answers 200, with the outcome `accepted`, or
     `duplicate` for a delivery already landed (§3.10.2).
   - `{code: retry-after: status:}` answers a refusal: the status its
     classification row names, or 429 with `Retry-After` in delta-seconds
     rounded UP when a sender's window is spent (§3.10.7), or 500 when no row
     classifies the refusal.
   - The body names the outcome and the code and never echoes a byte the
     sender sent (`connector-1323`).

### §3.11. `kind=graphql` — a transport whose FAILURES ARRIVE INSIDE A 200 (RULED: 1430-c, 1430-d, 1430-g, GQL-1)

**The fourth adapter, and the first the status line cannot classify.** A
`kind=graphql` gateway posts one GraphQL operation to one endpoint over
`http` and reads the response envelope through the Ring 1 codec
[`graphql`](../stdlib/graphql.md) (#1429, pulled into this release by
1430-c; GQL-1's placement stands). The engine never sees a byte of it
(I-13): the codec builds the document, carries its variables, reads the
envelope and projects the connection, and this adapter is the twelve hooks
of §3.9.4 over those answers.

**What GraphQL changes, and what it does not.** Nothing of §3.9.2 moves.
What changes is that **the transport stops saying what happened**: the
endpoint answers `200` and puts the failure in the body, and it may answer
`200` with half the data and an error for the rest. §3.3's status table is
`http`'s instantiation of a contract whose general form is "this kind's
failures onto the closed set" (§3.9.5), and this is the kind that general
form was written for. Its walk is a Relay **connection** whose continuation
is an opaque `endCursor` (§3.11.2), so the arithmetic styles of §2.2 have
nothing to compute on; its reach IS a host, so `CXER6319` is its escape and
not `CXER6327`; and its bounds are on the **document it sends**, measured
before the call, because a client that let the endpoint refuse a depth bomb
has spent the endpoint's budget to learn what it could have counted.

**What this section does NOT change.** No core invariant of §3.9.2, no
sentence of §3.1–§3.6, and no verb of §6. It adds one code, `CXER6330`
(§9), for the one refusal no existing code names: a page that arrived
partial. The codec's own refusals — `CXER6500 … CXER6511` — are **re-raised
unchanged** and are not re-coded in this band, the way `sync` re-raises
`CXER6304`, `CXER6310`, `CXER6311` and `CXER6319`: one refusal, one code,
whichever layer counted.

#### §3.11.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=graphql` adds three attributes and one child, validated by
this fragment and refused `CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `document=` | yes | the package-relative name of the GraphQL document this gateway's verbs draw their operations from — ONE document per gateway, parsed at `validate` so an unparseable one is an authoring failure and not a first-call failure | `CXER6300` absent; the codec's `CXER6500`/`CXER6501` re-raised on a document that does not parse |
| `path=` | no | the PATH the operation is posted to, default `/graphql`, as a path and nothing else — no scheme, no authority, no query string. The origin is the deployment's (§3.11.6, I-2) | `CXER6300` on a path carrying a scheme, an authority or a query; `CXER6300` on a `base-url=`, which is an unknown attribute here (`connector-548`) |
| `schema=` | no | the package-relative name of the SDL document or introspection result `describe` and build-time validation read (§3.11.5, §3.11.9) | the codec's `CXER6508` re-raised on a source it does not accept |
| `[cost]` child | no | `max-depth=`, `max-aliases=`, `max-fields=` — this kind's own bounds beneath §8's ceiling (§3.11.7). Absent, the codec's defaults apply | `CXER6300` on a bound above the ceiling, exactly as a deployment's is (§4.6) |

A `[verb]` of a `kind=graphql` gateway carries `operation=`, naming an
operation in the gateway's `document=`. A verb naming an operation the
document does not carry is `CXER6301`'s sibling refusal at `validate` —
`CXER6322` where no gateway is named, and the codec's `CXER6501` where the
name resolves to nothing. The verb's operation is narrowed out of the document,
with every fragment beside it, before the request is built; a verb that names
no `operation=` sends the whole document, so a document of more than one
operation is the batch the codec refuses `CXER6507` (`connector-532`,
`connector-539`).

```cx
[source
 [gateway name=catalog-api kind=graphql auth=bearer
   document='catalog.graphql' schema='catalog.sdl' path='/graphql'
   doc='the product catalog — one endpoint, one document, one operation per verb'
   [cost max-depth=8 max-aliases=8 max-fields=200]
   [paginate style=connection max-pages=100 path='/products' size=2]]
 [verb name=list-products via=catalog-api effect=observe operation=Products
   [summary 'the catalog, newest first']]]
```

**One gateway is ONE endpoint and ONE document.** A second endpoint is a
second gateway, as for every kind; a second document would make `operation=`
ambiguous and the audit record's `address=` (§3.11.4) name nothing in
particular.

**`effect=` is not inferred from the operation kind, and is checked against
it.** The author declares `effect=observe` or `effect=act` on the verb as for
every kind; a verb declaring `effect=observe` over a `mutation` is
`CXER6300` at `validate`. Inferring instead would make a vendor's naming
decide whether the kit treats a call as a read — and §5.1's tool projection
turns `effect` into `read-only` for an agent.

#### §3.11.2. The pagination style — a connection's `pageInfo`

`kind=graphql` registers exactly **one** style, and it is the Relay cursor
connection every GraphQL API that paginates at all converges on.

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `connection` | `path=`, `size=` | `param=` (default `after`), `size-param=` (default `first`) | `pageInfo.endCursor` — the cursor the connection hands back |

`path=` is a CXPath naming the connection **inside `data`**, because one
operation may select more than one and a style that guessed would walk the
wrong one. `size=` rides the operation's `size-param=` variable, `advance`
sets `param=` to the continuation, and **nothing else about the call
changes**: the document is the same document and only one variable moves. A
style this kind never registered refuses `CXER6301` naming the kind and the
style (`connector-505`). `size=` is carried only where the verb's operation
declares the `size-param=` variable — the codec refuses an undeclared one, and
an act verb run beside a walked query has no page to size (`connector-539`,
the graphql-catalog scenario).

**A connection cursor is OPAQUE.** There is no arithmetic on it, which is
exactly why §2.2's `page` and `offset` are `http`'s and not this kind's: they
need a number to add to (§3.9.8).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change
and are not restated; this kind's readings of the two conditions are:

- **ABSENT** — `pageInfo.hasNextPage` is **false**, whatever `endCursor`
  still holds. An endpoint that keeps answering a cursor past the end is
  ordinary, not an error (`connector-541`, `connector-500`).
- **EMPTY** — the connection carries no `edge`. An emptied catalog is an
  ordinary completion (`connector-542`, `connector-501`).
- `:cycle` catches the endpoint that hands back the cursor it was given, and
  `max-pages=` bounds the walk with the err that makes the bound visible
  rather than silent (I-6, `connector-502`, `connector-503`).

**`hasNextPage` true with an absent or null `endCursor` is a refusal**, the
codec's `CXER6510` re-raised: the endpoint says there is more and hands back
nothing to ask with, so continuing would loop and stopping would truncate
silently. The cursor's length is bounded by §8's 4 KiB and over it is
`CXER6304`, the core's code because the bound is the core's
(`connector-535`).

#### §3.11.3. The classification table

This kind's failures onto §3.3's closed set. The adapter names which of its
own failures map onto which member; it adds no member, decides no wait and
sleeps nothing (§3.9.2, I-4). **Everything below arrives with status 200**
unless the row says otherwise, and the retryable rows are justified by what
the endpoint states it did **not** do:

| The failure | Classification | Why |
|---|---|---|
| **`errors` carrying `extensions.code` `RATE_LIMITED` or `THROTTLED`** | `CXER6307`, **retryable**, carrying `retry-after=` where the vendor's extension states one | a throttled operation did not execute. The wait is normalized and clamped at five minutes by the CORE (§3.3), and this adapter reports a number (`connector-546`) |
| **`extensions.code` `INTERNAL_SERVER_ERROR`, or a transport 5xx** | `CXER6307`, **retryable** | the endpoint states it failed, not that it refused. §3.3's 5xx row is the core's and is unchanged |
| **`extensions.code` `GRAPHQL_PARSE_FAILED`, `GRAPHQL_VALIDATION_FAILED` or `BAD_USER_INPUT`** | `CXER6307`, **not retryable** | the same document fails again. It is an authoring defect, and §3.11.9's build-time validation is where it should have been caught (`connector-543`) |
| **`extensions.code` `UNAUTHENTICATED` or `FORBIDDEN`** | `CXER6307`, **not retryable** | a credential that rotated is a binding change, not a transient one (§4.2) |
| **an error carrying NO `extensions.code`** | `CXER6307`, **not retryable** | §3.9.3 row 3: a failure the adapter does not classify is not retryable, never "unknown" |
| **a PARTIAL response — `data` and `errors` together** | `CXER6330`, **not retryable** unless every error in the envelope classifies retryable | the page is refused and not yielded: a walk that yielded half a page loses rows with nothing to show for it, which is I-6 read for a page instead of a walk (`connector-533`) |
| **the codec refuses the response envelope** | the codec's `CXER6503` or `CXER6507`, re-raised unchanged, **not retryable** | a gateway's error page read as a result is the defect the envelope check exists for |
| **a transport failure** (`http` already answers an err) | passed through unchanged | per `[on …]`, exactly as §3.3 has it |

**The 200 is recorded, and it is not the classification.** `status=` stays on
the err and in the record (§3.11.4) because an operator reading `200` beside
`CXER6307` is reading the fact that made this kind different; a record that
showed only the status would say every call succeeded.

**Where the wait and the transport rows come from.** A vendor's own wait is
the error's `extensions.retryAfter` member, in seconds, reported as a number
the core normalizes and clamps (`connector-527`, `connector-546`). A non-2xx
response whose body is no GraphQL envelope is a TRANSPORT answer and classifies by
its status — a 5xx or a 429 retryable, any other not (`connector-529`); a
2xx whose body is no envelope is the codec's `CXER6503`, re-raised
(`connector-528`). A partial page whose every error classifies retryable is
`CXER6330` retryable (`connector-538`), and one carrying any other is not
(`connector-533`).

#### §3.11.4. The audit detail — `[graphql]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields
are the core's for every kind and are not restated here.

```cx
[audit module=connector action=:outbound
       actor='service:catalog-connector' authority='binding:catalog/prod/tenant-17'
       subject='https://catalog.example.test/graphql#Products'
       decision=:announced at='2026-09-14T10:04:11Z'
  [outbound gateway=catalog-api verb=list-products attempts=1 pages=3 tenant=tenant-17
    [graphql operation=Products kind=:query path='/graphql'
             address='sha2-256:9c1f20ab' outcome=:ok status=200
             errors=0 fields=12 cursor='c2']]]
```

| `[graphql]` carries | Why |
|---|---|
| `operation=` | the operation NAME. It is what a vendor's own logs key on, and the one word that says which call this was |
| `kind=` | `:query`, `:mutation` or `:subscription`. An operator who cannot tell a query from a mutation in the record cannot tell a read from a write — this is 1430-d's "the details stay first-class" for this kind |
| `path=` | the DECLARED path, never the request URL |
| `address=` | the content address of the document's canonical form (`graphql.md` §3.2). It ties the record to the exact document sent without copying it, and it is stable across authors because the canonical form carries no comma |
| `outcome=` | `:ok`, `:partial` or `:failed` — the three states the envelope can carry, which no status code expresses |
| `status=` | the transport status, recorded because a 200 beside a failure is the fact this kind exists around |
| `errors=` | how many errors the envelope carried |
| `codes=` | the DISTINCT `extensions.code` values, where any were carried. A count with no codes is a failure nobody can group |
| `fields=` | the measured field count of the document sent — the unit this kind's budget means something in (§3.11.7) |
| `cursor=` | the continuation this call resumed from, where the walk supplied one |

`subject=` is the **endpoint and the operation name** —
`https://catalog.example.test/graphql#Products` — with the query string and
every header REMOVED. Every call of every operation goes to one URL, so the
endpoint alone would make every record look the same; the operation is what
distinguishes them, and this is the same projection `http` makes when it
strips a query string and `db` makes when it answers a table name
(`connector-544`, `connector-519`).

**Deliberately absent from `[graphql]`**: the QUERY TEXT (it carries the
shape of a tenant's selection); the VARIABLES (they carry a tenant's values);
the response `data`; the errors' MESSAGES, because a GraphQL message quotes
the document; and every header. The record carries no body in either
direction (`connector-545`, `connector-521`, `connector-516`).

#### §3.11.5. Discovery — introspection, and the endpoint that disables it

`describe` (§6.2) answers "what shape does this system have?" for a
`kind=graphql` gateway by **introspection** — an ordinary operation against
the same endpoint, so this kind's discovery needs no second protocol. The
pure half is `schema-of` over the result, so an introspection bomb is graded
with no listener (`connector-534`).

**An endpoint that disables introspection is the common production posture,
not a fault.** It answers an **empty** `[schema]` and `describe` says so —
exactly as `redis` does for `kind=db` and a catalogless vendor does for
`kind=webhook` — rather than inferring a grammar from the responses seen so
far, which is a grammar that changes under a running deployment (§3.6,
`connector-547`). A deployment that needs a schema and has no live
introspection binds the `schema=` fixture instead (§3.11.1), which is the
build-time source §3.11.9 already reads.

Every §8 schema bound applies, counted in this kind's units: a type is a
node, a field is a node, and a type wrapper (`NON_NULL`, `LIST`) is a level
of depth. An unreachable or unparseable introspection result is `CXER6315`;
one over the depth, node or expansion bound is `CXER6316`.

**Discovery never changes the grammar** (§3.6), for this kind as for every
other. A discovered field informs validation and the agent-facing description
(§5.2); it does not add a noun, a verb or a field to a running feature.

#### §3.11.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), so for this kind that means it declares a PATH and never an origin:

| Bound per `kind=graphql` gateway | What it is |
|---|---|
| `base-url=` | the origin `path=` is resolved against — the sandbox in one deployment and production in another, which is CK-2's split and the reason `base-url=` on the row is `CXER6300` (`connector-548`) |
| `credential=` per gateway per tenant | a handle, §4.2. One package, forty bindings; the value is resolved for the duration of one call and is never in a document |
| the transport map | TLS, timeout and proxy, `http`'s own (§6.4's `transport` key) — the same row `kind=http` binds, because the transport is `http`'s |
| the `[cost]` tightening | a deployment may lower this kind's document bounds and may not raise them (§3.11.7, §4.6) |
| the `schema=` source | which SDL or introspection fixture this deployment validates against, where it differs from the package's |
| the document's text, `document=` | the content of the package file the gateway's `document=` names, read by the host that boots the deployment and bound beside `base-url=`, so `plan` narrows, bounds and builds the request with no read of its own (`connector-530`, `connector-539`, `graphql-catalog-001`); a binding with none refuses `CXER6320` at `plan` |

Everything else §4.6 binds — the retry envelope, the timeout and breaker
thresholds, the §8 bounds a deployment tightens — is the core's and is the
same for this kind. A declared scheme with no binding is `CXER6309` at `open`
and never at `validate` (`connector-517`).

#### §3.11.7. Bounds and capabilities

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not
raise (§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=graphql` |
|---|---|
| items per page — 100 000 | EDGES per connection page; over it is `CXER6324` |
| response body bytes — 64 MiB | the response envelope's bytes, measured BEFORE the codec parses; over it is `CXER6323` |
| cursor length — 4 KiB | the `endCursor`'s length; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | connection pages per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.11.5's units |
| `Retry-After` honored — 5 minutes | the ceiling on whatever wait the vendor's rate-limit extension states (§3.11.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

Three rows are this kind's own, beneath the ceiling, declared in the
gateway's `[cost]` child and measured on the document **before the call**:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| selection depth | 32 | the codec's `CXER6504`, re-raised (`connector-530`) |
| aliases per selection set | 64 | the codec's `CXER6505`, re-raised (`connector-531`) |
| fields per document, after fragment expansion | 5 000 | the codec's `CXER6506`, re-raised (`connector-532` is the batch; `graphql-052` the expansion) |

**Why the document is bounded here and not only at the endpoint.** §3.4's
budget counts CALLS, and a GraphQL document is where one call becomes
arbitrarily many resolutions: sixty-four aliases of one expensive field are
sixty-four resolutions the budget sees as one spend. These three bounds are
the unit the budget is missing for this kind, which is what §3.9.3 row 6
means by "its own bounds beneath the ceiling".

**Capabilities.** A `kind=graphql` gateway needs `net` — it dials — plus the
core's: the `write` the audit record costs, the `read` the deployment binding
costs, and the `clock` the budget window reads. The codec beneath it is Ring
1 and pure and needs nothing (`graphql.md` §8).

**Reach, and the CK-10 narrowing.** §4.5's arithmetic is over what a
deployment's gateway bindings NAME as reach, and this kind names the
`base-url=`'s host and port. Its reach IS a host, so unlike `kind=db` and
`kind=webhook` its escape is the **host** escape: a continuation, an argument
or a response-supplied endpoint whose resolved scheme, host or port is not
the binding's is `CXER6319` and not `CXER6327` (§3.9.5, `connector-524`).

#### §3.11.8. The attack classes

This kind's own, in the shape of §8's eight, each with the corpus family that
grades it.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A depth bomb** — a cyclic schema letting a finite document ask for an unbounded traversal | the codec's `CXER6504`, re-raised, measured at `plan` | `connector-530` |
| 2 | **Alias amplification** — one expensive field aliased N times: N resolutions inside ONE call, which §3.4 counts as one spend | the codec's `CXER6505` | `connector-531` |
| 3 | **A batched request** — N operations in one body: N budgets, N classifications and N records the kit cannot see, and one `[outcome]` the adapter would have to pick a meaning for | the codec's `CXER6507`, at `plan` | `connector-532` |
| 4 | **A partial page** — `200` with half the data and an error for the rest, yielded as if it were whole | `CXER6330` | `connector-533` |
| 5 | **An introspection bomb** — a discovery result nested or expanded past §8's schema bounds; exactly as untrusted as a response body | `CXER6316` | `connector-534` |
| 6 | **A cursor over the length bound** — an opaque `endCursor` a vendor may make unbounded | `CXER6304`, re-raised unchanged by `sync` where the cursor would be persisted (`sync.md` §3.3) | `connector-535` |
| 7 | **A credential in a declaration or the record** — a bearer on a gateway row, a resolved token rendered into the detail | `CXER6310`, `CXER6311` | `connector-536`, `connector-515`, `connector-516` |
| 8 | **Control characters in a cursor** — CR, LF or NUL in a value that becomes a `[seen]` entry, a variable on the next call and a persisted watermark | `CXER6311` | `connector-537`, `connector-514` |

The rate-limit window edges, the budget's two ledgers, the credential chain's
three refusals and the host escape are graded through this adapter by the
§10.1 harness instantiated at `connector-500 … 524`, because they are the
core's and a core invariant that holds for `http` and fails for an endpoint
whose failures arrive inside a 200 is not an invariant.

#### §3.11.9. The ingest — an SDL or an introspection result to a package skeleton

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), under §6.3's rules
exactly. **The input is the endpoint's SDL document or an introspection
result** — the same source §3.11.5 answers `describe` from — taken once at
build time and held as a fixture. The transform is pure: fixture in,
canonical `[package]` out, no network and no live introspection.

| The schema states | becomes |
|---|---|
| a field of the **query** type | a `[verb effect=observe]` with an `[intent [do :name [p]…]]` from its arguments, and a `[summary]` from its description |
| a field of the **mutation** type | a `[verb effect=act]`, the same way |
| a field of the **subscription** type | an authoring TODO naming the field — this release executes no subscription (`graphql.md` §1.3), and a verb that cannot run is worse than a named absence |
| an object or interface type | a `[noun]` named from the type, with one `[field]` per field |
| a field's type | the field's type through the carrier mapping, with its NULLABILITY and its LIST-NESS carried as separate facts (`graphql.md` §2.6): `[ProductEdge!]!`, `[ProductEdge]!` and `ProductEdge` are three different contracts. A custom scalar the mapping does not carry becomes an authoring TODO naming the field, never a guess |
| a field whose return type is a **Connection** — `edges`, `node` and `pageInfo` | a `[paginate style=connection path=<the field> size=…]` at the spec'd defaults, with `param=`/`size-param=` from the field's `after`/`first` arguments where it has them |
| a field that returns a list and is NOT a connection | an authoring TODO naming the field: an unpaginated list is a bound nobody declared, and guessing a page size is guessing the vendor's |
| a `@deprecated` field | the field, carried with its deprecation note. A field with NO `@deprecated` is **not** a TODO — the schema stated its absence, and only what the schema does not state becomes one (1430-g) |
| the operation **document** | one operation per verb, emitted in the codec's canonical form and written into the package as the gateway's `document=` — which is why the skeleton is runnable rather than a shape an author retypes |
| a schema directive describing authentication | the gateway's `auth=` NAME and an authoring note naming the handle the deployment must bind; never a value, and never a scheme outside §2.5's closed set — an unmappable one is an authoring TODO (I-5, §4.2) |
| the endpoint's URL, wherever the fixture carries one | **nothing in the package** — a gateway declares no origin. It becomes an authoring note naming the sandbox and production candidates the deployment will bind (I-2, §4.6) |
| anything about a **cost budget** | **nothing** — an authoring TODO naming the `[cost]` child. What a deployment will let one document ask for is the deployment's (§3.11.7) |
| anything about **idempotency** | **nothing** — an authoring TODO per act verb, always (I-8, CK-4b) |

**Refusals**, §6.3's, in this kind's terms: a source that is neither an SDL
document nor an introspection result this transform accepts is `CXER6317`; a
type or field whose name cannot become a noun, verb or field name, or whose
name collides with another's, is `CXER6318`; a schema over §8's bounds is
`CXER6316` (`connector-549`).

**Re-ingestion is the version loop, never a runtime read** (CK-4). The
endpoint adds a field; the author re-ingests, re-publishes, re-pins, and the
estate crosses the version with `migrate` and the fleet preflight — the same
loop as any dependency. A GraphQL endpoint makes this easy to get wrong,
because introspection is live and always there; CK-4 is why the kit reads it
at build time and not at every boot.

Onboarding one GraphQL connector therefore costs the declaration of §3.11.1
(ingested from the schema), the two defs of §13.2 and a deployment binding —
never protocol or engine code (1430-g).

### §3.12. `kind=soap` — a transport where EVERY FAILURE ARRIVES BEHIND A 500 (RULED: 1430-c, 1430-d, 1430-g)

**The fifth adapter, and the one the status line classifies exactly wrong.** A
`kind=soap` gateway posts one SOAP envelope to one endpoint over `http` and
reads the response through the Ring 1 codec [`soap`](../stdlib/soap.md)
(#1456). The engine never sees a byte of it (I-13): the codec builds the
envelope, carries its WS-Security header, reads the response, makes one
canonical reading of both versions' faults and verifies the signature's scope,
and this adapter is the twelve hooks of §3.9.4 over those answers.

**What SOAP changes, and what it does not.** Nothing of §3.9.2 moves. What
changes is that **the transport says the wrong thing**: the SOAP 1.1 HTTP
binding *mandates* a `500` for every `Fault`, so §3.3's 5xx-retryable row —
correct for every other kind — would retry a permanent `Sender` fault until the
attempt bound and spend the tenant's whole budget on a request that cannot
succeed. §3.9.5's "`classify-of` receives an opaque `[outcome]`, not a status"
was written for §3.11's kind, where the status is uselessly *optimistic*; this
is the kind where it is uselessly *pessimistic*, and the same sentence answers
both. Its walk is a **cursor in the body**, so §2.2's short word `cursor` means
the right thing for this kind without a second name (§3.12.2); its reach IS a
host, so `CXER6319` is its escape and not `CXER6327`; and its credential is not
a header but a **WS-Security token inside the message the record must not
keep** (§3.12.4).

**What this section does NOT change.** No core invariant of §3.9.2, no sentence
of §3.1–§3.6, and no verb of §6. It adds **no code to this band**: every
refusal is either the core's or the codec's `CXER6600 … CXER6615`, **re-raised
unchanged** the way `sync` re-raises `CXER6304`, `CXER6310`, `CXER6311` and
`CXER6319` — one refusal, one code, whichever layer counted. And **SOAP admits
no partial**: `CXER6330` has no row in this kind's table, which is stated here
rather than left for a reader to notice as an absence.

#### §3.12.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=soap` adds five attributes and three children, validated by this
fragment and refused `CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `wsdl=` | yes | the package-relative name of the WSDL this gateway's verbs draw their operations from — ONE description per gateway, read at `validate` so an unreadable one is an authoring failure and not a first-call failure | `CXER6300` absent; the codec's `CXER6614`/`CXER6615` re-raised on a WSDL it does not accept |
| `service=` | yes | the `wsdl:service` this gateway is | `CXER6300` on a name the WSDL does not carry |
| `port=` | yes | the `wsdl:port` within it — one gateway is ONE port, because a port is what fixes the version and the style | `CXER6300` on a port the service does not carry |
| `path=` | no | the PATH the envelope is posted to, default the port's address path, as a path and nothing else — no scheme, no authority, no query string. The origin is the deployment's (§3.12.6, I-2) | `CXER6300` on a path carrying a scheme, an authority or a query; `CXER6300` on a `base-url=`, which is an unknown attribute here (`connector-648`) |
| `version=` | no | the STRING `'1.1'` or `'1.2'` — a version is text, never an atom or a decimal (RULED: RS-26) — default the one the port's **binding namespace** states. Declaring one the binding contradicts is an authoring failure and not a runtime surprise | `CXER6300` on a disagreement |
| `[security]` child | no | this gateway's WS-Security posture: `username-token=` (`:plain` or `:digest`), `timestamp=` (the window it sends and the one it will accept), `sign-body=` (`:x509`), `understands=` (the expanded names of the header blocks this connector implements, §3.12.8 class 5). Every one of them names a POSTURE or a HANDLE and never a value | `CXER6310` on a password, key or certificate value on the row (`connector-636`, `connector-615`) |
| `[envelope]` child | no | `max-bytes=`, `max-depth=`, `max-header-blocks=` — this kind's own bounds beneath §8's ceiling (§3.12.7). Absent, the codec's defaults apply | `CXER6300` on a bound above the ceiling, exactly as a deployment's is (§4.6) |
| `[retryable subcode=]` child | no | an expanded name (`'urn:orders ServerBusy'`) of a vendor subcode this gateway declares the service did NOT execute — a `:receiver` fault carrying it is retryable, and one carrying an undeclared subcode is not (§3.12.3; `connector-641`, `connector-642`, `legacy-soap-004`) | — |

A `[verb]` of a `kind=soap` gateway carries `operation=`, naming an operation in
the gateway's `wsdl=`. A verb naming an operation the description does not carry
is `CXER6301`'s sibling refusal at `validate` — `CXER6322` where no gateway is
named, and `CXER6300` where the name resolves to nothing in the bound port.

```cx
[source
 [gateway name=orders-svc kind=soap auth=username-token
   wsdl='orders.wsdl' service=OrderService port=OrderPort
   path='/OrderService' version='1.1'
   doc='the order service — one endpoint, one port, one operation per verb'
   [security username-token=:digest timestamp='5m' sign-body=:x509]
   [envelope max-bytes=1048576 max-header-blocks=16]
   [paginate style=cursor max-pages=100 path='/nextCursor' param=cursor
     size-param=pageSize size=2]]
 [verb name=list-orders via=orders-svc effect=observe operation=ListOrders
   [summary 'the open orders, oldest first']]]
```

**One gateway is ONE port.** A second endpoint is a second gateway, as for every
kind; a second port would make `version=` and `style=` ambiguous and the audit
record's `action=` (§3.12.4) name nothing in particular.

**`effect=` is not inferred from the operation name, and nothing in a WSDL can
check it.** The author declares `effect=observe` or `effect=act` on the verb as
for every kind. Unlike `kind=graphql`, where a `mutation` contradicts an
`observe` and `validate` says so, a WSDL states nothing about an operation's
effect — so this kind has no cross-check to offer and says so rather than
inventing one from the operation's name. That is the same discipline CK-4b
applies to idempotency (§3.12.9).

#### §3.12.2. The pagination style — a cursor in the BODY

`kind=soap` registers exactly **one** style, and it is §2.2's short word
`cursor` meaning the right thing for this kind (§3.9.3 row 2).

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `cursor` | `path=`, `param=` | `size-param=`, `size=` | the value `path=` names inside the response **body** |

`path=` is a CXPath over the parsed body, **rooted at the `Body`'s single
child** and naming elements by their **local name** — the codec carries an XML
element as `[element name= ns=]` (`soap.md` §2.2), so a path segment resolves
against `@name` and not against a tag. `param=` names the ELEMENT the next
request's body carries the continuation in — **not a query parameter**, because
a SOAP call has no query string to put one in, and that difference is exactly
what `style=` naming a style of THIS gateway's kind buys (§2.2). Nothing else
about the call changes: the same operation, the same action, one element moved.
A style this kind never registered refuses `CXER6301` naming the kind and the
style (`connector-605`).

`http`'s other three are deliberately not this kind's: there is no query string
for a page number or an offset and no `Link` header to read (§3.9.8).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated; this kind's readings of the two conditions are:

- **ABSENT** — the element `path=` names is missing or its text is empty. A
  service that keeps answering an empty cursor element rather than omitting it
  is ordinary, not an error (`connector-600`).
- **EMPTY** — the body carries no member of the repeating element. An emptied
  order book is an ordinary completion (`connector-601`). The members are the
  children of the `Body`'s one child other than the element `path=` names —
  the cursor is not an item (`connector-600`, `connector-601`).
- `:cycle` catches the service that hands back the cursor it was given, and
  `max-pages=` bounds the walk with the err that makes the bound visible rather
  than silent (I-6, `connector-602`, `connector-603`).

The cursor's length is bounded by §8's 4 KiB and over it is `CXER6304`, the
core's code because the bound is the core's; CR, LF or NUL in one is `CXER6311`
(`connector-637`).

#### §3.12.3. The classification table

This kind's failures onto §3.3's closed set. The adapter names which of its own
failures map onto which member; it adds no member, decides no wait and sleeps
nothing (§3.9.2, I-4). **The transport status is NOT the classification**, and
for this kind that sentence has teeth in both directions: a `500` carrying a
well-formed `Fault` is classified by the fault, and a `200` carrying one is
classified by the fault too (SOAP 1.2 allows either).

| The failure | Classification | Why |
|---|---|---|
| **a `Fault` whose `soap-code=` is `:receiver` and whose `subcode=` the gateway declares retryable** (`ServerBusy`, `ServiceUnavailable`, and whatever the vendor's own is) | `CXER6307`, **retryable**, carrying `retry-after=` where the fault's detail states one | the service states it did not execute the operation. The wait is normalized and clamped at five minutes by the CORE (§3.3), and this adapter reports a number (`connector-641`) |
| **a `Fault` whose `soap-code=` is `:receiver` with no declared subcode** | `CXER6307`, **retryable** | `:receiver` — SOAP 1.1's `soap:Server` — is the protocol's own word for "my end failed", which is the 5xx row's reasoning at the layer that actually knows |
| **a `Fault` whose `soap-code=` is `:sender`** (SOAP 1.1's `soap:Client`) | `CXER6307`, **not retryable** | the same envelope fails again. It is an authoring or a data defect, and §3.12.9's build-time ingest is where the authoring half should have been caught (`connector-635`) |
| **`:must-understand`, `:version-mismatch`, `:data-encoding-unknown`** | `CXER6307`, **not retryable** | all three are declaration failures: a header, a binding or an encoding this connector and this service disagree about, and a retry cannot change the disagreement |
| **a WS-Security fault** — `wsse:FailedAuthentication`, `InvalidSecurityToken`, `FailedCheck` | `CXER6307`, **not retryable** | a credential that rotated is a binding change, not a transient one (§4.2) |
| **`wsse:MessageExpired`** | `CXER6307`, **retryable** | the ONE WS-Security subcode that is: the `Timestamp` aged out in flight and a resend carries a fresh one (`connector-643`) |
| **a `Fault` this adapter does not classify** | `CXER6307`, **not retryable** | §3.9.3 row 3: a failure the adapter does not classify is not retryable, never "unknown". The safe default is the one that spends nothing (`connector-642`) |
| **a transport 5xx with NO parseable `Fault`** | `CXER6307`, **retryable** | §3.3's 5xx row, unchanged — here the status really is all there is |
| **the codec refuses the envelope, the security header or the signature's scope** | the codec's `CXER6600 … CXER6615`, re-raised unchanged, **not retryable** | a proxy's error page read as a result, and a wrapped signature accepted as a message, are the two defects those refusals exist for (`connector-630 … 634`) |
| **a transport failure** (`http` already answers an err) | passed through unchanged | per `[on …]`, exactly as §3.3 has it |

**The 500 is recorded, and it is not the classification.** `status=` stays on
the err and in the record (§3.12.4) because an operator reading `500` beside
`not retryable` is reading the fact that made this kind different; a record that
classified on the status would have retried forever and shown nothing.

**There is no `:partial`.** SOAP has no half-answer, so `CXER6330` is not in
this table.

#### §3.12.4. The audit detail — `[soap]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
the core's for every kind and are not restated here.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='https://orders.example.test/OrderService#urn:orders:ListOrders'
       decision=:announced at='2026-09-14T10:04:11Z'
  [outbound gateway=orders-svc verb=list-orders attempts=1 pages=3 tenant=tenant-17
    [soap action='urn:orders:ListOrders' operation=ListOrders version='1.1'
          service=OrderService port=OrderPort path='/OrderService'
          address='sha2-256:4b7e1109' outcome=:ok status=200
          signed=:x509 cursor='c2'
          message-id='urn:uuid:11111111-2222-3333-4444-555555555555']]]
```

| `[soap]` carries | Why |
|---|---|
| `action=` | the WS-Addressing `Action`, which is also the `SOAPAction` the call sent. It is what the service's own logs key on and the one string that says which call this was |
| `operation=` | the WSDL operation name, which is what an author reads |
| `version=` | the string `'1.1'` or `'1.2'`. An operator who cannot tell which envelope went out cannot read a `VersionMismatch` fault — this is 1430-d's "the details stay first-class" for this kind |
| `service=`, `port=` | the two names that fix the binding, never flattened into the endpoint string |
| `path=` | the DECLARED path, never the request URL |
| `address=` | the content address of the canonical `Body` octets (`soap.md` §3.2). It ties the record to the exact message sent without copying it, and it is stable across authors because the canonical form is |
| `outcome=` | `:ok` or `:fault` — the two states the envelope can carry, and the ones the status does not (§3.12.3) |
| `status=` | the transport status, recorded because a `500` beside a permanent failure is the fact this kind exists around |
| `fault-code=`, `fault-subcode=` | the normalized code and the vendor's own subcode, where a fault came back. A code with no subcode is a failure nobody can group |
| `signed=` | which token type signed the body, or absent. An operator who cannot tell a signed call from an unsigned one cannot audit the posture the gateway declared |
| `message-id=` | the WS-Addressing `MessageID`. It is the cross-hop correlation an operator otherwise diffs by hand, and it is a value the connector itself minted — never the tenant's |
| `cursor=` | the continuation this call resumed from, where the walk supplied one |

`subject=` is the **endpoint and the action** —
`https://orders.example.test/OrderService#urn:orders:ListOrders` — with the
query string and every header REMOVED. Every call of every operation goes to one
URL, so the endpoint alone would make every record look the same; the action is
what distinguishes them, and this is the same projection `http` makes when it
strips a query string, `db` makes when it answers a table name and `graphql`
makes when it answers an operation name (`connector-644`, `connector-619`).

**Deliberately absent from `[soap]`, and the list is longer here than for any
other kind**: the ENVELOPE, in either direction — because a SOAP envelope
carries the tenant's data *and* its WS-Security header in the same document, so
a record that kept "the message" would keep the credential too; the `Body`; the
fault's `reason` (it quotes the request) and its `[detail]`; every WS-Security
token, the `UsernameToken`'s `Nonce` and `PasswordDigest` included; the
certificate; and every header. The record carries no body in either direction
(`connector-645`, `connector-616`, `connector-621`).

#### §3.12.5. Discovery — the WSDL, bounded

`describe` (§6.2) answers "what shape does this system have?" for a `kind=soap`
gateway from its **WSDL** — the same description §3.12.9 ingests at build time,
fetched at the deployment's `base-url=` plus the conventional `?wsdl` where the
service publishes one. The pure half is `schema-of` over the document, so a WSDL
bomb is graded with no listener (`connector-633`'s sibling, `soap-075`).

**A service that publishes no WSDL is the common production posture, not a
fault.** It answers an **empty** `[schema]` and `describe` says so — exactly as
`redis` does for `kind=db`, a catalogless vendor does for `kind=webhook` and an
introspection-disabled endpoint does for `kind=graphql` — rather than inferring
a grammar from the responses seen so far, which is a grammar that changes under
a running deployment (§3.6, `connector-647`). A deployment that needs a
description and has no published one binds the `wsdl=` fixture instead
(§3.12.1), which is the build-time source §3.12.9 already reads.

Every §8 schema bound applies, counted in this kind's units: an element is a
node, an attribute is a node, and element nesting is depth. **`wsdl:import` is
refused**, not followed: it names a location, and following it would make
discovery — and the build-time ingest — fetch whatever the document said
(`CXER6614`, re-raised; `soap-014`). An unreachable or unreadable WSDL is
`CXER6315`; one over the depth, node or operation bound is `CXER6316`.

**Discovery never changes the grammar** (§3.6), for this kind as for every
other.

#### §3.12.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), so for this kind that means it declares a PATH and never an origin:

| Bound per `kind=soap` gateway | What it is |
|---|---|
| `base-url=` | the origin `path=` is resolved against — the sandbox in one deployment and production in another, which is CK-2's split and the reason `base-url=` on the row is `CXER6300` (`connector-648`) |
| `credential=` per gateway per tenant | **handles**, §4.2, and this kind binds up to three: the username and password handle for the `UsernameToken`, the signing-key handle and the certificate handle for the X.509 token. One package, forty bindings; every value is resolved for the duration of one call and is never in a document |
| the transport map | **TLS**, timeout and proxy, `http`'s own (§6.4's `transport` key) — the same row `kind=http` binds, because the transport is `http`'s. A `:plain` `UsernameToken` puts a password on the wire, so a deployment that binds one without TLS has bound a defect, and §3.12.7 says where that is refused |
| the `[security]` tightening | a deployment may narrow the posture — require the digest form where the package declared `:plain`, shorten the timestamp window — and may not loosen it (§4.6) |
| the `[envelope]` tightening | a deployment may lower this kind's document bounds and may not raise them (§3.12.7, §4.6) |
| the `wsdl=` source | which description this deployment validates against, where it differs from the package's |
| the description's text, `wsdl=` | the content of the package file the gateway's `wsdl=` names, read by the host that boots the deployment and bound beside `base-url=`, so `plan` checks the service, the port, the version and the operation and builds the Body with no read of its own (`connector-625`, `connector-626`, `legacy-soap-001`); a binding with none refuses `CXER6320` at `plan` |
| the UsernameToken's credential | ONE handle whose value is the pair `user:password`, resolved through the secrets seam at the send and consumed by the codec at the digest, where the pair is split; the built token carries the digest, the nonce and the instant and no password (`soap-078`, `soap-079`, the legacy-soap scenario) |

Everything else §4.6 binds — the retry envelope, the timeout and breaker
thresholds, the §8 bounds a deployment tightens — is the core's and is the same
for this kind. A declared scheme with no binding is `CXER6309` at `open` and
never at `validate` (`connector-617`).

#### §3.12.7. Bounds and capabilities

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=soap` |
|---|---|
| items per page — 100 000 | members of the repeating element per body; over it is `CXER6324` |
| response body bytes — 64 MiB | the envelope's octets, measured BEFORE the codec parses; over it is `CXER6323` |
| cursor length — 4 KiB | the body-carried cursor's length; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | body pages per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.12.5's units, over the WSDL |
| `Retry-After` honored — 5 minutes | the ceiling on whatever wait a retryable fault's detail states (§3.12.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

Three rows are this kind's own, beneath the ceiling, declared in the gateway's
`[envelope]` child and measured before the parse they bound:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| envelope octets | 1 MiB | the codec's `CXER6603`, re-raised |
| element nesting depth | 64 | the codec's `CXER6603`, re-raised |
| header blocks per envelope | 64 | the codec's `CXER6603`, re-raised |

And one is a posture rather than a number: **a `[security]` declaring
`username-token=:plain` over a binding whose transport map disables TLS is
`CXER6300` at `open`.** The plain form puts a password on the wire, and the one
thing that makes it safe is the transport the deployment bound — so the check
belongs where the binding is read and not where the token is built (the codec is
Ring 1 and sees no transport at all, `soap.md` §2.5).

**Why the envelope is bounded here and not only at the service.** §3.4's budget
counts CALLS, and a SOAP envelope is where one call becomes an arbitrarily large
parse: a deeply nested or enormous response is one spend the budget sees as one
call. These bounds are the unit the budget is missing for this kind, which is
what §3.9.3 row 6 means by "its own bounds beneath the ceiling".

**Capabilities.** A `kind=soap` gateway needs `net` — it dials — plus the
core's: the `write` the audit record costs, the `read` the deployment binding
costs, and the `clock` the budget window reads. The `clock` does double duty
here: the `Timestamp` check is against the instant the CORE read, which is what
lets the codec beneath stay Ring 1 and pure and need nothing (`soap.md` §8,
`connector-632`).

**Reach, and the CK-10 narrowing.** §4.5's arithmetic is over what a
deployment's gateway bindings NAME as reach, and this kind names the
`base-url=`'s host and port. Its reach IS a host, so unlike `kind=db` and
`kind=webhook` its escape is the **host** escape: a continuation, a
WS-Addressing `ReplyTo` or a body-supplied endpoint whose resolved scheme, host
or port is not the binding's is `CXER6319` and not `CXER6327` (§3.9.5,
`connector-624`).

#### §3.12.8. The attack classes

This kind's own, in the shape of §8's eight, each with the corpus family that
grades it.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A signature that does not cover the `Body`** — XML signature wrapping: a well-formed signature over a decoy node, beside the `Body` it does not cover | the codec's `CXER6612`, re-raised. **Scope has its own code**: an operator who reads "signature invalid" for a wrapping attack rotates a key that was never the issue | `connector-630` |
| 2 | **A duplicated `wsu:Id`** — two nodes answer the `Reference`, so the verified node and the consumed node can differ | the codec's `CXER6612`; ambiguity refused rather than resolved by a rule an attacker can aim at | `connector-631` |
| 3 | **A replayed envelope** — a valid message sent again; only its own declared window makes it stale, and the clock is the CORE's | the codec's `CXER6610`, against `$now` | `connector-632` |
| 4 | **An external entity in a RESPONSE** — the direction nobody defends, and the one a connector meets the moment a vendor is compromised or the path is proxied | the codec's `CXER6600`: the `DOCTYPE` refused outright, which closes the external entity and the expansion bomb together | `connector-633` |
| 5 | **A `mustUnderstand` header nobody declared** — semantics this connector never implemented, processed silently; a vendor can add one at any time | the codec's `CXER6604`, against the gateway's `understands=` | `connector-634` |
| 6 | **A `Fault` behind a `500`** — the failure §3.3's own table would retry forever, spending the tenant's whole budget on a request that cannot succeed | `CXER6307`, **not retryable**, with `status=500` still recorded | `connector-635` |
| 7 | **A credential in a declaration or the record** — a WS-Security password on a gateway row, a resolved password or a `PasswordDigest` rendered into the detail | `CXER6310`, `CXER6311` | `connector-636`, `connector-615`, `connector-616`, `connector-645` |
| 8 | **Control characters in a body-carried cursor** — CR, LF or NUL in a value that becomes a `[seen]` entry, an element in the next call's body and a persisted watermark | `CXER6311` | `connector-637`, `connector-614` |

The rate-limit window edges, the budget's two ledgers, the credential chain's
three refusals and the host escape are graded through this adapter by the §10.1
harness instantiated at `connector-600 … 624`, because they are the core's and a
core invariant that holds for `http` and fails for a service whose every fault
arrives behind a `500` is not an invariant.

#### §3.12.9. The ingest — a WSDL to a package skeleton

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), under §6.3's rules
exactly, and the SOAP twin of §6.3's OpenAPI transform. **The input is the
service's WSDL** — the same source §3.12.5 answers `describe` from — taken once
at build time and held as a fixture. The transform is pure: fixture in,
canonical `[package]` out, no network and no `wsdl:import`.

| The WSDL states | becomes |
|---|---|
| a `wsdl:service` and one of its `wsdl:port`s | the `[gateway]`'s `service=` and `port=`, with `version=` from the port's **binding namespace** and `path=` from the address's path |
| a `wsdl:operation` in the bound port's `portType` | a `[verb]` with an `[intent [do :name [p]…]]` from its input message's parts, a `[summary]` from its `wsdl:documentation`, and `operation=` naming it |
| an operation's `soapAction` | the verb's action, carried so the call and the record agree on one string (§3.12.4) |
| a message part's XSD type | the part's type through §6.3's carrier mapping, with its **nullability** (`minOccurs`) and its **repetition** (`maxOccurs`) carried as separate facts, because `xs:string`, an optional `xs:string` and a repeated one are three different contracts. A type the mapping does not carry becomes an authoring TODO naming the part, never a guess |
| an output message part that repeats, beside a scalar part whose name the author confirms is a cursor | a `[paginate style=cursor path=<that part> param=<the input's cursor part> size-param=… size=…]` — **only where the author confirms it.** A WSDL does not say which part is a cursor, so the ingest writes an authoring TODO naming the candidate parts and never a `[paginate]` it guessed. A style guessed wrong is a walk that silently fetches one page |
| an operation's `effect` | **nothing** — an authoring TODO per verb. A WSDL states nothing about whether an operation reads or writes, and inferring `observe` from a name beginning `Get` or `List` is how a write reaches an agent as `read-only` (§5.1, §3.12.1) |
| a WS-Policy or WS-SecurityPolicy assertion the document carries | the `[security]` posture's NAME where it maps onto §3.12.1's closed set, and an authoring note naming the handle the deployment must bind; never a value, and an unmappable assertion is an authoring TODO (I-5, §4.2) |
| the port address's **URL** | **nothing in the package** — a gateway declares no origin. It becomes an authoring note naming the sandbox and production candidates the deployment will bind (I-2, §4.6, `connector-648`, `connector-649`) |
| anything about **bounds** | **nothing** — an authoring TODO naming the `[envelope]` child. What a deployment will let one message be is the deployment's (§3.12.7) |
| anything about **idempotency** | **nothing** — an authoring TODO per act verb, always (I-8, CK-4b). A WSDL has nowhere to say it, which `soap-077` pins at the source rather than asserting here |

**Refusals**, §6.3's, in this kind's terms: a document that is not a WSDL this
transform accepts — a `wsdl:import`, an `rpc/encoded` binding, a port naming no
binding — is `CXER6317`, with the codec's `CXER6614` re-raised where the codec
counted it; an operation or part whose name cannot become a verb, noun or field
name, or whose name collides with another's, is `CXER6318`; a WSDL over §8's
bounds is `CXER6316` (`connector-649`).

**Re-ingestion is the version loop, never a runtime read** (CK-4). The service
adds an operation; the author re-ingests, re-publishes, re-pins, and the estate
crosses the version with `migrate` and the fleet preflight — the same loop as
any dependency. A `?wsdl` endpoint makes this easy to get wrong for the same
reason introspection does; CK-4 is why the kit reads it at build time and not at
every boot.

Onboarding one SOAP connector therefore costs the declaration of §3.12.1
(ingested from the WSDL), the two defs of §13.2 and a deployment binding —
never protocol or engine code (1430-g).

---

### §3.13. `kind=sftp` — a transport whose PAGE IS A DIRECTORY and whose PAYLOAD IS MEASURED IN GIGABYTES (RULED: 1430-c, 1430-d, 1430-e, 1430-g)

**The sixth adapter, and the one that exercises the contract's edges.** A
`kind=sftp` gateway reaches a partner's file drop through the platform-group protocol
module [`sftp`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/sftp.md) (#1457), which is itself an instantiation of the
seven-verb file surface [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) states once
(RULED: 1430-e, INT-18). The engine never sees a byte of SSH (I-13): the module
opens the session, verifies the host key, confines every path to the bound root
and answers listings and transfer plans, and this adapter is the twelve hooks of
§3.9.4 over those answers.

**What SFTP changes.** Nothing of §3.9.2 moves. What changes is that **four of
§3.9.5's six breaks land at once**, which is why this kind is where the contract
is tested rather than illustrated: there is no URL (the connection is a session
to a host and a root), there is no status code (an SFTP status is not an HTTP
one), **a page is not a decoded document** (it is a directory listing, and the
emptiness test is the adapter's report), and **a transfer has no items, only
bytes and a duration** — the row §8 already reserves for this kind.

**And one thing no other kind has: TWO escapes.** Its reach IS a host, so a call
resolving to another host is `CXER6319` exactly as `http`'s is; and the reach
`confine` protects is a **filesystem root**, so a path leaving it is `CXER6327` —
the code §3.9.5 reserves for a kind whose escape is not a host escape. Every
other kind has one or the other; `connector-730` grades the host escape and
`connector-724` the path one, and the two codes are what let an operator tell
"it went to the wrong machine" from "it read the wrong directory".

**What this section does NOT change.** No core invariant of §3.9.2, no sentence
of §3.1–§3.6, and no verb of §6. It adds **no code to this band**: every refusal
is the core's or the module's `CXER6700 … CXER6717`, **re-raised unchanged** the
way `sync` re-raises `CXER6304`, `CXER6310`, `CXER6311` and `CXER6319`. And it
**restates no sentence of [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md)**: what `get`
means, what a listing is and what the nine error classes are live on that page,
and a reader who finds one of them repeated here has found a sentence that will
diverge.

#### §3.13.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=sftp` adds two attributes and three children, refused `CXER6300`
naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `root=` | yes | the path beneath which every path of this gateway resolves — **a path and nothing else**: no host, no scheme, no authority. It is the gateway's own confinement and it is on the row for the same reason `kind=soap`'s `path=` is (§3.12.1): a root is a path, not an origin | `CXER6300` on a root carrying a scheme or an authority; `CXER6300` on a `host=`, which is an unknown attribute here (`connector-748`) |
| `known-hosts=` | yes | the NAME of the handle whose content is this gateway's pinned host keys. A name, never a key, and never a path on the authoring machine | `CXER6300` absent; `CXER6310` on a row carrying key material (`connector-736`) |
| `[transfer]` child | no | `max-bytes=`, `max-seconds=`, `stall-seconds=` — this kind's own bounds beneath §8's ceiling (§3.13.7). Absent, the module's defaults apply | `CXER6300` on a bound above the ceiling, exactly as a deployment's is (§4.6) |
| `[paginate]` child | no | `style=listing` and its attributes (§3.13.2) | `CXER6301` on a style this kind never registered (`connector-705`) |
| `[transport]` child | no | `encryption=:openpgp key-handle= verify-with=` — the FILE encrypted and signed end to end, the keys named by handle (§3.13.10) | `CXER6300`, `CXER6310`, `CXER6311` (§3.13.10) |

A `[verb]` of a `kind=sftp` gateway carries `op=`, naming one of
[`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) §3's **seven verbs** and nothing else. A
verb naming anything else is `CXER6322`'s sibling at `validate` — `CXER6300`,
because the name resolves to nothing in a closed set.

```cx
[source
 [gateway name=orders-drop kind=sftp auth=public-key priority=2 rung=snapshot-diff
   root='/srv/drop' known-hosts='drop-known-hosts'
   doc='the nightly file drop — the failover channel'
   [transfer max-bytes=4294967296 max-seconds=3600 stall-seconds=60]
   [paginate style=listing max-pages=100 path='in' page-size=1000]]
 [verb name=fetch-orders via=orders-drop effect=observe op=get
   [summary 'one order file from the nightly drop']]]
```

**`effect=` is not inferred from `op=`, and this kind makes the temptation
concrete.** `op=get` reads and `op=delete` writes, which looks like a
cross-check — and it is not one, because a `get` that moves a file out of a
partner's inbox is part of a workflow whose effect is `act` whatever the verb
reads. The author declares the effect, as for every kind. What the kit DOES
refuse is the reverse error: an `op=` outside the seven.

#### §3.13.2. The pagination style — a directory LISTING

`kind=sftp` registers exactly **one** style, and it is a name no other kind uses
(§3.9.3 row 2).

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `listing` | `path=` | `page-size=`, `max-items=` | the **last entry name** of the page |

`path=` is the directory, relative to the gateway's `root=`. The continuation is
the last entry name because it is **the only value a directory offers that a
second call can resume from**: it is not a cursor the peer minted, and it is not
an offset — a directory changes between two calls, and a name is the one
continuation that still means something when it does.

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated:

- **ABSENT** — the listing is marked **complete**: there is no next directory
  page (`connector-700`).
- **EMPTY** — the listing carries no entry. An emptied drop directory is an
  ordinary completion and is the **normal** state of a drop nobody wrote to
  today: no err, and the pages already walked are yielded (`connector-701`).
- `:cycle` catches the peer that keeps answering the same last entry name, and
  `max-pages=` bounds the walk with the err that makes the bound visible rather
  than silent (I-6, `connector-702`, `connector-703`).

The continuation is a **filename**, so it becomes a `[seen]` entry, the next
call's request and a persisted watermark (`sync.md` §3.3) — the same three places
a cursor goes. CR, LF or NUL in one is `CXER6311` (`connector-737`,
`connector-714`), and a listing with more entries than §8's item bound is
`CXER6324` (`connector-733`) — both the core's codes, because both bounds are.

`http`'s four styles are deliberately not this kind's: there is no query string
for a page number or an offset and no `Link` header to read (§3.9.8).

#### §3.13.3. The classification table

This kind's failures onto §3.3's closed set. The module maps its statuses onto
[`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) §6's **nine error classes** and this adapter
maps those onto the closed set; neither adds a member, decides a wait or sleeps
(§3.9.2, I-4).

| The failure | Classification | Why |
|---|---|---|
| **`:busy`** — `SSH_FX_FAILURE`: a lock, a quota, a full disk | `CXER6307`, **retryable**, carrying **no `retry-after=`** | the subsystem states it did not do it *this time*. SFTP has no facility for stating a wait, so the adapter reports none and `[?retry]` computes the backoff — a kind with no wait to report does not invent one (`connector-741`) |
| **`:unavailable`** — `SSH_FX_CONNECTION_LOST`, `SSH_FX_NO_CONNECTION` | `CXER6307`, **retryable** | the session is gone, so the operation did not happen. `open` is idempotent per `(deployment, feature, tenant, gateway)`, so the retry re-establishes the `[link]` rather than leaving a second session on the peer (§3.9.5, `connector-743`) |
| **`:not-found`, `:denied`, `:exists`, `:not-empty`** | `CXER6307`, **not retryable** | four different answers and not one (`file_surface.md` F-5). The credential is bound, so a denied call fails the same way again (§4.2) |
| **`:escape`** — a path or a link target outside the root | `CXER6327` for the path, the module's `CXER6706` for the link, **not retryable** | §3.13.8 classes 1 and 2 |
| **`:bound`** — a listing, a transfer's bytes, its duration or its stall floor | `CXER6324` / `CXER6323` for the core's two, the module's `CXER6715` for the stall floor, **not retryable** | §3.13.7 |
| **a status this adapter does not classify** | `CXER6307`, **not retryable** | §3.9.3 row 3: never "unknown". The safe default is the one that spends nothing (`connector-742`) |
| **a transport failure** (the module already answers an err) | passed through unchanged | per `[on …]`, exactly as §3.3 has it |

**There is no `:partial`.** A transfer either reached its plan's remainder or it
did not, and a listing is complete or a refusal — so `CXER6330` has no row in
this kind's table, stated here rather than left as an absence.

#### §3.13.4. The audit detail — `[sftp]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
not restated.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='sftp://drop.example.test/srv/drop/in/orders-1.csv'
       decision=:announced at='2026-09-14T10:04:11Z'
  [outbound gateway=orders-drop verb=fetch-orders attempts=1 pages=2 tenant=tenant-17
    [sftp op=:get host='drop.example.test' port=22 root='/srv/drop'
          path='in/orders-1.csv' host-key='sha2-256:9f2b47c1'
          bytes=2048 offset=1024 resumed=true
          address='sha2-256:ab12cd34' outcome=:ok status=0]]]
```

| `[sftp]` carries | Why |
|---|---|
| `op=` | which of the seven file-surface verbs ran. It is what an author reads and what distinguishes a read from a deletion |
| `host=`, `port=`, `root=`, `path=` | the four facts that say *where*, kept separate rather than flattened into one string, so an operator can group by host, by root or by path without parsing |
| `host-key=` | **the fingerprint of the key that was trusted.** 1430-d's "the details stay first-class" for this kind: an operator who cannot tell which host key a transfer trusted cannot audit the posture the gateway declared |
| `bytes=`, `offset=`, `resumed=` | the transfer's plan (`file_surface.md` §4.1) — how much moved, from where, and whether this was a resume |
| `address=` | the content address of the octets, which ties the record to the exact file without copying it |
| `outcome=`, `status=`, `class=` | `:ok` or the failure; the SFTP status the peer answered, and the error class it landed in (§3.13.3) |
| `entries=` | on a `list`, how many entries the page carried |

`subject=` is the **host and the path** —
`sftp://drop.example.test/srv/drop/in/orders-1.csv` — which is I-5's requirement
for this kind stated exactly. Every call of every verb reaches one host, so the
host alone would make every record look the same; the path is what distinguishes
them and is the fact an operator asking "which file did we take?" needs. It is
the same projection `http` makes stripping a query string, `db` makes answering a
table name and `soap` makes answering an action (`connector-744`,
`connector-719`).

**Deliberately absent from `[sftp]`:** the file's **octets**, in either direction
— the body of this kind *is* a partner's data, so the count and the address are
kept and the bytes are not (`connector-745`, `connector-721`); the private key,
its passphrase and any password (`connector-716`); the known-hosts content; and
the peer's own message text, which reaches the record only after passing the name
check (`CXER6707`).

#### §3.13.5. Discovery — a listing, bounded

`describe` (§6.2) answers "what shape does this system have?" for a `kind=sftp`
gateway from **a listing of the gateway's root** — which is also §3.13.9's
build-time input. The pure half is `schema-of` over that listing, so it is graded
with no peer.

**An empty drop directory answers an EMPTY `[schema]`, and `describe` says so** —
exactly as `redis` does for `kind=db`, a catalogless vendor for `kind=webhook`,
an introspection-disabled endpoint for `kind=graphql` and a service with no WSDL
for `kind=soap` — rather than inferring a grammar from whichever files happened
to be there, which is a grammar that changes under a running deployment (§3.6,
`connector-747`).

Every §8 schema bound applies, counted in this kind's units: an entry is a node
and a directory level is depth. **Discovery never changes the grammar** (§3.6),
for this kind as for every other.

#### §3.13.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), so for this kind that means it declares a **root** and never a host:

| Bound per `kind=sftp` gateway | What it is |
|---|---|
| `host=`, `port=` | the peer — the partner's test drop in one deployment and the real one in another, which is CK-2's split and the reason a `host=` on the row is `CXER6300` (`connector-748`) |
| the `known-hosts=` handle's content | the pinned rows, keyed by host and port, each carrying an algorithm and a fingerprint (`sftp.md` §2.1). Public data whose **integrity** matters and whose secrecy does not, which is why it is bound separately from the credential |
| `credential=` per gateway per tenant | **handles**, §4.2: a private-key handle and its passphrase handle, or a password handle. One package, forty bindings; every value is resolved for the duration of one session and is never in a document |
| the `root=` narrowing | a deployment may bind a root **beneath** the gateway's and may not widen it (§4.6) |
| the `[transfer]` tightening | a deployment may lower this kind's bounds and may not raise them (§3.13.7) |
| the transport map | timeout and proxy, `net.md`'s. There is no TLS row: SSH is not TLS |

Everything else §4.6 binds — the retry envelope, the breaker thresholds, the §8
bounds a deployment tightens — is the core's. A declared scheme with no binding
is `CXER6309` at `open` and never at `validate` (`connector-717`).

#### §3.13.7. Bounds and capabilities

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=sftp` |
|---|---|
| items per page — 100 000 | **entries per directory listing**; over it is `CXER6324` (`connector-733`) |
| response body bytes — 64 MiB | this kind's payload is a FILE and its own `[transfer max-bytes=]` sits beneath the ceiling; over the gateway's bound is `CXER6323` (`connector-735`) |
| cursor length — 4 KiB | the last entry name's length; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | directory pages per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.13.5's units, over the listing |
| `Retry-After` honored — 5 minutes | **does not arise**: SFTP states no wait (§3.13.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

Two rows are this kind's own, beneath the ceiling, declared in `[transfer]` and
measured as the transfer runs — and they are the rows §8 reserves for exactly
this kind:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| seconds per transfer | 3 600 | the module's `CXER6715`, re-raised |
| the **stall floor** — the longest interval with no progress | 60 s | the module's `CXER6715`, re-raised |

**Why a duration bound at all, and why the stall floor is the one that matters.**
§3.4's budget counts CALLS, and a 9 GB `get` is one call: the budget sees one
spend where the deployment spends an hour of a connection. A peer sending one
byte a minute never reaches the byte bound and never finishes, so a byte bound
alone does not close it; a floor on the interval with **no progress** does, and it
does not refuse a partner on a bad link, because a slow transfer that is
progressing is ordinary (`connector-734`, `file_surface.md` §5). The clock is the
**core's**, which is what lets the module's decision stay pure.

**Capabilities.** A `kind=sftp` gateway needs `net` — it dials — plus the core's:
the `write` the audit record costs, the `read` the deployment binding costs, and
the `clock` the budget window and the stall floor read. It needs **no local
`read` or `write` of its own**: the octets go to and from a sink the caller
supplies (`file_surface.md` §2.3).

**Reach, and the CK-10 narrowing.** §4.5's arithmetic is over what a deployment's
gateway bindings NAME as reach, and this kind names the binding's **host and
port** — which is why it declares `net` and satisfies §3.9.6's "a kind that
declares `net` and names no reach is refused at registration". Its reach is a
host **and** its confinement is a root, which is the pair no other kind has: the
host escape is `CXER6319` and the root escape is `CXER6327` (§3.9.5,
`connector-730`, `connector-724`).

#### §3.13.8. The attack classes

This kind's own, in the shape of §8's eight, each with the corpus family that
grades it. Six of the eight are the **file surface's** and are therefore shared
with §3.14.8 — which is what one contract instantiated twice looks like from the
attack side.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A continuation or a call on another host** — the host escape, the same attack an absolute-URL cursor is for `kind=http` | `CXER6319` | `connector-730` |
| 2 | **A symlink out of the bound root** — the escape the caller cannot commit and the peer can; its own code because the party an operator acts on is different | the module's `CXER6706`, re-raised | `connector-731` |
| 3 | **A host-key mismatch, and an unknown host** — a session that continued after either hands the credential to whoever answered the port. **There is no trust-on-first-use** | the module's `CXER6701`, `CXER6702`, re-raised | `connector-732` |
| 4 | **A listing over the item bound** — a directory with ten million entries is one call, refused and never truncated (I-6) | `CXER6324` | `connector-733` |
| 5 | **A transfer that never ends** — the bound §8's rows had no unit for | the module's `CXER6715`, re-raised | `connector-734` |
| 6 | **A transfer over the payload bound** — measured on the bytes SEEN, never on the size the peer announced | `CXER6323` | `connector-735` |
| 7 | **A credential in a declaration or the record** — an SSH private key on a gateway row, a passphrase rendered into a detail | `CXER6310`, `CXER6311` | `connector-736`, `connector-715`, `connector-716`, `connector-745` |
| 8 | **Control characters in a filename** — a value that becomes a `[seen]` entry, the next call's path and a persisted watermark | `CXER6311` | `connector-737`, `connector-714` |

The **path escape** — a call or continuation resolving above the bound root — is
graded as this kind's §10.1 harness row for `confine` (`connector-724`,
`CXER6327`) rather than as a ninth class here, because the harness is where every
kind's confinement is compared against every other's.

The rate-limit window edges, the budget's two ledgers, the credential chain's
three refusals and the audit core are graded through this adapter by the §10.1
harness instantiated at `connector-700 … 724`, because they are the core's and a
core invariant that holds for `http` and fails for a transport whose page is a
directory is not an invariant.

#### §3.13.9. The ingest — a listing describes NO OPERATIONS

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), which for `sftp` and `ftp`
is the case that ruling names outright: **"a kind whose description describes no
operations (`sftp`, `ftp`: a listing) says so and states what an author writes by
hand."** This section says so.

**The description is a listing** — a directory listing of the gateway's root,
taken once at build time and held as a fixture, the same source §3.13.5 answers
`describe` from. The transform is pure: fixture in, canonical `[package]` out, no
network.

| The listing states | becomes |
|---|---|
| that a directory exists, at a path | the `[gateway]`'s `root=` and a `[paginate style=listing path=]` — the two things a listing genuinely states |
| the entries' **names, kinds, sizes and modification instants** | an authoring **note** naming the filename shapes observed, so an author can see what the drop actually holds. **Never a verb, never a noun and never a type** — a filename is not a schema, and the files in a directory on the day the fixture was taken are not its contract |
| which of the seven verbs this connector should offer | **nothing — an authoring TODO.** A listing says what is in a directory and nothing about what may be done with it. A guessed `delete` is the worst verb in this surface arriving from a transform nobody reviewed (`connector-749`) |
| each verb's `effect=` | **nothing — an authoring TODO per verb** (§3.13.1) |
| idempotency | **nothing — an authoring TODO per act verb, always** (I-8, CK-4b) |
| the host | **nothing in the package** — a gateway declares no origin. It becomes an authoring note naming the sandbox and production candidates the deployment will bind (I-2, §4.6, `connector-748`) |
| the known-hosts pins | **nothing — an authoring note naming the handle the deployment must bind.** A fingerprint read off the drop the fixture was taken from is a pin nobody verified out of band, which is the whole of what a host key is for |
| bounds | **nothing — an authoring TODO naming the `[transfer]` child** |

**Refusals**, §6.3's, in this kind's terms: a listing over §8's bounds is
`CXER6316`; an entry name that cannot become a package-relative path, or that
carries control bytes, is `CXER6318`; anything that is not a listing this
transform accepts is `CXER6317`.

**Onboarding one SFTP connector therefore costs MORE hand-written declaration
than any other kind, and this section says so rather than pretending otherwise.**
The author writes the verbs, their effects, their summaries and their
idempotency; the ingest writes the gateway and the walk. That is not a gap in the
transform — it is what a listing *is*, and 1430-g asked for it to be stated where
an author reads it rather than discovered on the first run. What is still true is
1430-g's promise: none of what the author writes is protocol or engine code.

#### §3.13.10. File encryption — `[transport encryption=:openpgp]` (cx-core-code#158)

**What it is for.** Partners often require the file itself to be encrypted and signed, beneath the session. The integration record's transport rows list it: *"Vendor PGP keys, data signed"*. The SSH session protects the bytes on the wire. OpenPGP protects the file: at rest on the partner's drop, and against whoever else can write to that drop. The two are independent, and a gateway may declare both.

**The declaration.** A `kind=sftp` gateway may carry one `[transport]` child:

```cx
[gateway name=orders-drop kind=sftp auth=public-key rung=snapshot-diff
  root='/srv/drop' known-hosts='drop-known-hosts'
  [transport encryption=:openpgp key-handle='handle:drop/pgp-key' verify-with='handle:drop/vendor-pub']
  [paginate style=listing max-pages=100 path='in' page-size=1000]]
```

| Attribute | Required | Value | Refusal |
|---|---|---|---|
| `encryption=` | yes | the closed set `{openpgp}` | `CXER6300` on any other value |
| `key-handle=` | yes | a handle (`handle:<provider>/<name>`, `secrets.md` §2) whose value is this side's secret key ring, unprotected: the keystore is its protection | `CXER6300` when absent or not a handle; `CXER6310` on key material; `CXER6311` on CR, LF or NUL |
| `verify-with=` | yes | a handle whose value is the partner's public key ring | as `key-handle=` |

The child takes no other attribute (`CXER6300`). A second `[transport]` is `CXER6300`: two would be two answers to which key a file is encrypted with. A handle with no provider or no name is `CXER6300`. Two attributes naming the same handle are `CXER6300`: this side's key is not the partner's, and a file verified with the key that decrypts it proves nothing about who sent it. A gateway of a kind that moves no files takes no `[transport]` (`CXER6300`). The refusals are `validate`'s, so `open` refuses such a gateway (`connector-1329`, `connector-1330`).

**Both halves are required.** A file the partner sends is decrypted with this side's key and verified with the partner's. A file this side sends is signed with this side's key and encrypted to the partner's. A gateway that named one key would accept unsigned files, or send files no one can check. So the declaration names both, or it is refused.

**Where the keys are resolved.** The row names handles and never a key, so no key is in the package, the deployment document, a call, an outcome or a record (I-5). The partner's public key goes through the same seam. It is public, but its integrity matters, as the `known-hosts=` rows' does (§3.13.6). So the deployment's keystore, not its document, is where the partner's key is pinned. A sandbox and a production deployment bind different providers under the same handle names.

Each handle is resolved at hook 4 through the secrets seam (`secrets.md` §3), for the one operation, under the deployment's grants. The secret is handed to `cx-stdlib/openpgp`, which consumes it inside the operation (`openpgp.md` §2, `cxdm.md` §12.3, RULED: SEC-1 Letter 34.3). A handle that does not resolve refuses with the seam's own code (`CXER7000` … `CXER7003`), re-raised.

**What a `get` does.** The module transfers the file as for any `get`. Then the adapter decrypts it with the `key-handle=` key, and checks every signature in it against the `verify-with=` ring. The decryption passes `max-bytes:` (`openpgp.md` §3.4): the gateway's `[transfer max-bytes=]`, else 1 GiB, never more. So a small file cannot inflate to gigabytes before its signature is read. A plaintext past the bound is `openpgp.md`'s `CXER7700`, re-raised, not retryable.

The outcome keeps the transfer's plan: `bytes=` is what moved on the wire, and `address=` is the ciphertext's address. Its `[data]` is the plaintext. An `[openpgp signer= signed-at= filename= verified=true]` child names the partner key's fingerprint, the signature's creation time and the literal packet's file name.

**What a signature does not cover.** A signature covers the octets, not the path they were found at. Anyone who can write to the drop can copy a genuine signed file to another name, or place an old one again. `filename=` and `signed-at=` are what the partner signed, so a feature that must refuse a renamed or replayed file compares them with the path and with what it has already seen.

| The file | Answer |
|---|---|
| encrypted to this side and signed by a key of the partner's ring | the plaintext, the signer's fingerprint |
| a signature that does not verify, or one by a key not in the partner's ring | `openpgp.md`'s `CXER7706`, re-raised, **not retryable**: the same bytes fail the same way |
| no signature | `CXER6328`, **not retryable**. A declared `verify-with=` states that the partner signs, so an unsigned file is not the partner's |
| any decryption failure after the packets parse | `openpgp.md`'s one `CXER7703`, re-raised, **not retryable**. One code and one message for every cause, because a refusal that told them apart would be a decryption oracle |
| a transfer that stopped short (`complete=false`) | the file surface's `:unavailable`, **retryable** as a lost session is (§3.13.3). A message is decrypted and checked whole, and its integrity check is at its end, so nothing of a short file is handed on |

**What a `put` does.** A `put` carries the file's octets as its intent's `[data]`. The row declares `payload='data'`: the octets are the kind's payload, not a query parameter, so line breaks are not read as injection (`connector-1331`). The adapter signs the octets with the `key-handle=` key and encrypts them to the `verify-with=` ring, as an armored message. The module writes that message. The outcome carries `[openpgp encrypted=true signed=true]`.

**Capabilities.** cx-stdlib/openpgp judges key and signature expiry against the clock, which a file kind's verbs already hold. Encrypting draws a fresh session key, so a `put` under the child needs `random` (`openpgp.md` §8). `run` and `apply` declare `[random]`, and so does the `apply` an sftp or ftp skeleton writes. A deployment that never grants `random` can still `get` encrypted files; its `put` under the child refuses `CXER0271`.

**Every other verb is unchanged.** A listing names files, and the names are not encrypted. `stat`, `rename`, `delete` and `mkdir` move no file contents.

**The record.** `[sftp]` (§3.13.4) gains `encryption=:openpgp` on a `get` or `put` under the child, and `signer=`, the partner key's fingerprint, on a `get`. A fingerprint is public. The keys and the handles' values never appear, as the known-hosts content never does.

**Graded by** the live case `test_kind_sftp_openpgp_transport_over_a_live_drop` (`vcx/tests/connector_live_test.v`), against `conformance/platform/fixtures/openpgp/`. gnupg made the partner's files there under PGP158-1 (a). The case checks:

- a signed `get`: the plaintext and the signer;
- an unsigned file: `CXER6328`;
- a file signed by a key outside the partner's ring: `CXER7706`;
- a flipped octet: `CXER7703`, with each refusal made once (`attempts=1`);
- a `put`: the partner's key decrypts it and finds this side's signature.

It also checks that no record carries a line of the secret key or the plaintext. The fixture's `transcript.txt` records gnupg reading a `put` the same way.

---

### §3.14. `kind=ftp` — THE SAME FILE SURFACE, A SECOND PROTOCOL (RULED: 1430-e, 1430-c, 1430-d, 1430-g)

**The seventh adapter, and the proof of 1430-e's sentence.** A `kind=ftp`
gateway reaches the same kind of partner drop through the platform-group protocol module
[`ftp`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/ftp.md) (#1458), which instantiates the **same**
[`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) contract `sftp` does — "so a connector
feature written against a drop directory does not care which of the two carries
it".

**Read this section beside §3.13.** Its pagination style is the same `listing`
with the same continuation; its bounds are the same rows; its `subject=` is the
same host-and-path projection; its seven `op=` values are the same seven; and its
harness instantiation `connector-800 … 824` differs from `connector-700 … 724`
only in the kind name. **That is the point:** a reviewer diffing the two
sections, or the two case families, is reading the file-surface contract itself
rather than two adapters that happen to resemble each other.

**What FTP changes from `kind=sftp`, and it is exactly two things.**

1. **A second connection, whose address the PEER names.** Every transfer and
   every listing opens one, and a `227` reply is *data from the peer that names
   an address this client is about to dial* — the **FTP bounce**, a class
   `kind=sftp` does not have at all (§3.14.8 class 3).
2. **Confidentiality is negotiated, and the two connections are protected
   separately.** SSH is encrypted or it is not a session; FTPS is encrypted if
   both channels were told to be, so `tls=` is a declared posture on the gateway
   and the quiet downgrade — a TLS control channel beside a cleartext data
   channel carrying the file — has a refusal of its own (§3.14.8 class 6).

**What this section does NOT change.** No core invariant of §3.9.2, and **no
sentence of §3.13 that belongs to the contract rather than to SSH**. It adds no
code to this band: every refusal is the core's or the module's
`CXER6800 … CXER6819`, re-raised unchanged. There is no `:partial` here either.

#### §3.14.1. The declaration fragment

`kind=ftp` adds three attributes and three children, refused `CXER6300` naming the
kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `root=` | yes | as §3.13.1 — a path and nothing else | `CXER6300` on a scheme or an authority; `CXER6300` on a `host=` (`connector-848`) |
| `tls=` | yes | `:explicit` (`AUTH TLS`) or `:implicit`. **There is no `:opportunistic`** and there will not be one: an attacker on the path forces a fallback by rewriting one reply (`ftp.md` §2.4) | `CXER6300` on a value outside the pair |
| `mode=` | no | `:passive` (the default) or `:active`. **Active is a declared opt-in**: it puts a listening socket on the client's side of every firewall for the duration of every transfer, which is a posture a deployment may want and must therefore declare | the module's `CXER6818` on an active data connection with no declaration |
| `[transfer]` child | no | as §3.13.1 | `CXER6300` above the ceiling |
| `[paginate]` child | no | `style=listing`, §3.13.2's — the **same** style, resolved within this kind (§2.2) | `CXER6301` (`connector-805`) |
| `[transport]` child | no | as §3.13.1 (§3.14.10) | as §3.13.10 |

A `[verb]` carries `op=`, naming one of the same seven.

```cx
[source
 [gateway name=orders-drop kind=ftp auth=basic priority=2 rung=snapshot-diff
   root='/srv/drop' tls=:explicit mode=:passive
   doc='the partner drop — FTPS explicit, passive'
   [transfer max-bytes=4294967296 max-seconds=3600 stall-seconds=60]
   [paginate style=listing max-pages=100 path='in' page-size=1000]]
 [verb name=fetch-orders via=orders-drop effect=observe op=get
   [summary 'one order file from the partner drop']]]
```

`auth=` is `basic` — a user handle and a password handle through §4.2's chain —
or **`anonymous`, a declared scheme that binds nothing**. A kind that read "no
credential bound" as anonymous would make a forgotten binding
indistinguishable from a deliberate one and `CXER6309` unreachable (`ftp.md`
§2.5).

#### §3.14.2. The pagination style — the SAME directory listing

`kind=ftp` registers exactly one style, `listing`, **§3.13.2's** — the same
required and optional attributes, the same last-entry-name continuation, the same
readings of ABSENT and EMPTY, the same three refusals. §3.13.2 is not restated
here, and that is the strongest thing this section says: `style=` names a style
of THIS gateway's kind (§2.2), so one short word means the right thing for both
file-surface kinds without a prefixed second name, and a connector feature moved
from one to the other keeps its `[paginate]` unchanged (`connector-840`).

The one protocol fact beneath it: the listing arrives on the **data connection**
and is read from `MLSD` where the peer offers it and from `LIST` otherwise — and
a `LIST` output the module does not recognize is the module's `CXER6819`,
re-raised, rather than a listing half-read into a page (`ftp.md` §3.4). A
guessed column is a **size** and a **date** written into a record as facts.

#### §3.14.3. The classification table

The module maps FTP reply codes onto [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) §6's
nine classes (`ftp.md` §3.5) and this adapter maps those onto §3.3's closed set —
the **same second mapping** §3.13.3 states, which is why only the differences
appear here:

| The failure | Classification | Why |
|---|---|---|
| **`:busy`** — `450`, `451`, `452` | `CXER6307`, **retryable**, carrying no `retry-after=` | FTP states no wait either (`connector-841`) |
| **`:unavailable`** — `421`, `425`, `426` | `CXER6307`, **retryable** | the control connection is closing; the operation did not happen, and `open`'s idempotence makes the retry re-establish rather than leak a second control connection (`connector-843`) |
| **`:denied`** — `530`, `532` | `CXER6307`, **not retryable** | a retried `530` walks a partner's account into a lockout |
| **`550`** | **whichever of `:not-found`, `:not-empty`, `:exists` and `:denied` the VERB makes it** | the coarsest reply in the protocol — one number for four answers — which is why the module's `classify` takes the verb beside the code and the reply's **text is never parsed** to refine it (`ftp.md` §3.5) |
| **a reply this adapter does not classify** | `CXER6307`, **not retryable** | and here the digit is the trap: RFC 959 calls the whole `4xx` family "transient", so an adapter could classify every unknown `4xx` retryable from the leading digit alone. §3.9.3 row 3 is a closed **table** and not a digit rule (`connector-842`) |
| **a TLS posture failure, a bounce, a mode violation** | the module's `CXER6801`, `CXER6802`, `CXER6818`, re-raised, **not retryable** | §3.14.8 classes 3, 6 and 9 |

#### §3.14.4. The audit detail — `[ftp]`

One element, this kind's own, carried as the single child of `[outbound]`. It
carries **§3.13.4's fields** — `op=`, `host=`, `port=`, `root=`, `path=`,
`bytes=`, `offset=`, `resumed=`, `address=`, `outcome=`, `class=`, `entries=` —
with `status=` reading the FTP **reply code**, and **three of its own**:

```cx
[outbound gateway=orders-drop verb=fetch-orders attempts=1 pages=2 tenant=tenant-17
  [ftp op=:get host='drop.example.test' port=21 root='/srv/drop'
       path='in/orders-1.csv' mode=:passive tls=:explicit data-protected=true
       bytes=2048 offset=1024 resumed=true
       address='sha2-256:ab12cd34' outcome=:ok status=226]]
```

| `[ftp]`'s own | Why |
|---|---|
| `mode=` | which mode the data connection actually used |
| `tls=` | which posture was negotiated |
| `data-protected=` | **whether the DATA channel was protected** — the one fact that separates "the session is encrypted" from "the file was encrypted", and the fact §3.14.8 class 6 exists about. An operator who cannot read it off the record cannot audit the posture the gateway declared, which is 1430-d's "the details stay first-class" for this kind (`connector-846`) |

`subject=` is the **host and the path**, `ftp://drop.example.test/srv/drop/in/orders-1.csv`
— §3.13.4's projection under a different scheme word (`connector-844`,
`connector-819`).

**Deliberately absent:** §3.13.4's list, plus the **password** — which on this
protocol crosses the control channel in a `PASS` command and is therefore the one
value a naive record of "the commands sent" would keep (`connector-816`,
`connector-845`) — and the reply **text**, which reaches nothing until it has
passed the name check (`ftp.md` §2.1).

#### §3.14.5. Discovery — a listing, bounded

§3.13.5's, unchanged: a listing of the gateway's root, `schema-of` over it, an
**empty** `[schema]` for an empty drop rather than a grammar inferred from
whichever files were there, and every §8 schema bound (`connector-847`).
Discovery never changes the grammar (§3.6).

#### §3.14.6. The binding fields

§4.6's row for this kind. §3.13.6's rows, with two substitutions and one
addition:

| Bound per `kind=ftp` gateway | What it is |
|---|---|
| `host=`, `port=` | the peer (I-2, CK-2; a `host=` on the row is `CXER6300`, `connector-848`) |
| the transport map | **TLS**, timeout and proxy — `http`'s own row (§6.4's `transport` key), because the TLS is `net.md` §3.6's mbedTLS upgrade and not a second one. This is the row `kind=sftp` does not have |
| `credential=` per gateway per tenant | **handles**, §4.2: a user handle and a password handle. `auth=anonymous` binds none, by declaration |
| the `root=` narrowing | beneath the gateway's, never wider |
| the `tls=` and `mode=` **tightening** | a deployment may make a posture **stricter** — require `:implicit` where the package declared `:explicit`, refuse an active mode the package declared — and may not loosen it (§4.6) |
| the `[transfer]` tightening | lower, never higher |

There is no known-hosts row: FTPS authenticates its peer with a certificate
chain, which is `net.md` §3.6's.

#### §3.14.7. Bounds and capabilities

§3.13.7's table, unchanged, with two notes.

**The stall floor carries more weight here.** An FTP data connection has **no
framing**: "the file is finished" *is* the connection closing, so a peer that
never closes is a transfer with no end and no error. For `kind=sftp` the floor is
a safeguard; here it is the only thing that ends such a transfer
(`connector-834`).

**`net` covers both connections.** A `kind=ftp` gateway dials twice, and the
second dial is a dial like any other: the grant covers the data connection or it
does not (`net.md` §4.5, §6.6's "before pack availability" rule per kind). Its
reach is the binding's host and port, and its confinement is the root — the same
pair `kind=sftp` has, with the same two codes (§3.14.8 class 1,
`connector-824`).

#### §3.14.8. The attack classes

Six of these eight are §3.13.8's, because they are the **file surface's**; two
are this protocol's own and are marked.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A path escaping the bound root** — and FTP makes it a single `CWD`, which is why the adapter resolves every path itself rather than trusting a server-side current directory | `CXER6327` | `connector-830`, `connector-824` |
| 2 | **A listing entry pointing out of the root** | the module's `CXER6806`, re-raised | `connector-831` |
| 3 | **A PASV reply naming a third host — THE BOUNCE.** *This protocol's own.* The reply names an address this client is about to dial, so a compromised peer turns the connector into a port scanner or a courier. The host is the control connection's peer; only the port is read out of the reply | the module's `CXER6802`, re-raised | `connector-832` |
| 4 | **A listing over the item bound** | `CXER6324` | `connector-833` |
| 5 | **A transfer that never ends** | the module's `CXER6815`, re-raised | `connector-834` |
| 6 | **A TLS downgrade.** *This protocol's own*, in two shapes: an `AUTH TLS` refused and read as a cleartext fallback, and — the quiet one, which looks secure in every log — a protected control channel beside a **cleartext data channel carrying the file** | the module's `CXER6801`, re-raised | `connector-835` |
| 7 | **A credential in a declaration or the record** — an FTP password on a gateway row, or in a detail | `CXER6310`, `CXER6311` | `connector-836`, `connector-815`, `connector-816`, `connector-845` |
| 8 | **Control characters in a filename** — and on this protocol a CR is a **second command** on the line-oriented control channel, not only a log injection | `CXER6311` | `connector-837`, `connector-814` |

Active mode with no declared opt-in (the module's `CXER6818`) is the ninth class
the module's own corpus grades (`ftp-010`); it is a declaration refusal rather
than a call refusal, which is why it sits in `ftp.md` §5.1 and not here.

The core's invariants are graded through this adapter by the §10.1 harness at
`connector-800 … 824`.

#### §3.14.9. The ingest — a listing describes NO OPERATIONS

§3.13.9's, unchanged in every row, and it is the **second** of the two kinds
1430-g names by that phrase. The description is a listing; the transform writes
the gateway, its `root=` and its `[paginate style=listing]`, plus **`tls=` and
`mode=` as authoring TODOs** — a listing says nothing about either, and a posture
guessed from the port a fixture happened to be taken on is exactly the guess
§3.14.8 class 6 exists about. Everything else is an authoring TODO naming what
the author writes by hand (`connector-849`).

#### §3.14.10. File encryption — §3.13.10's, unchanged

A `kind=ftp` gateway takes the same `[transport encryption=:openpgp key-handle= verify-with=]` child, with the same refusals, the same keys and the same answers. OpenPGP protects the file, and FTPS protects the channel: `tls=` is still required, because a session's credential and a file's name are not the file. A short transfer is `ftp.md`'s `:unavailable` (§3.14.3). `[ftp]` (§3.14.4) gains `encryption=` and `signer=` exactly as `[sftp]` does.

---

---

### §3.15. `kind=stream` — a transport whose CONNECTION OUTLIVES THE CALL (RULED: 1430-e, 1430-d, 1430-g, INT-19)

**The eighth adapter, and the first that is TOLD rather than answered.** Every
other kind asks and is answered: a request, a statement, an envelope, a
listing. A `kind=stream` gateway opens **one connection** — a WebSocket over
[`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7 or an SSE response over §3.6 — and the vendor pushes
down it until somebody closes it. Nothing of §3.9.2 moves: the engine still
plans, confines, budgets, performs, classifies and records, and the bytes are
`http`'s and `ws`'s and never this module's (I-13).

**Three things a held-open connection changes, and how the contract absorbs
each.**

| The break | How §3.9 absorbs it |
|---|---|
| **The walk has no page parameter and no page number.** Nobody is asked for a second page; what a drain yields is what the connection has delivered | the pagination style is the **resume token** — a cursor that only ever moves forward. §2.2's four stop reasons are unchanged, and `:cycle` is what a feed replaying a token it already handed out runs into (§3.15.2) |
| **The bound is a DURATION and a BYTE BUDGET, not an item count.** A connection held for a week is beneath every item bound and is still unbounded | §8's ceiling is read in this kind's units and this kind declares two rows of its own beneath it, exactly as `sftp` declares a byte bound where `http` has an item one (§3.9.5's sixth break, §15 row 41) |
| **Silence is indistinguishable from health.** A TCP connection with no traffic on it looks exactly like a quiet one | the gateway DECLARES a `heartbeat=`, and a missed one is a retryable failure whose safety rests on the resume token (§3.15.3) |

**Reconnect is §2.3's and is not written here.** A stream reconnects inside the
declared `[?retry]` envelope — the same wrapper every other kind's call is made
inside (§3.1). There is no second retry loop, no backoff attribute on the gateway
and no sleep in this adapter: I-4 and CK-8 hold for a transport that reconnects
exactly as they hold for one that retries, and an adapter that slept would be the
second retry loop CK-8 refused.

**What this section does NOT change.** No core invariant of §3.9.2, no sentence
of §3.1–§3.6, and no verb of §6. **It adds NO code to the band** — the
`kind=soap` precedent, stated rather than omitted. Every refusal below is the
core's (`CXER6300 … CXER6327`), the `ws` codec's (`CXER6900 … CXER6911`,
`ws.md` §6) or `http`'s (`CXER4525`, `CXER4548`, `CXER4552 … CXER4561`,
`http.md` §8), and the last two are **re-raised unchanged** rather than re-coded
here — the `graphql` and `soap` precedent. Nothing is graded twice: the codec's
own cases are `conformance/stdlib/ws.cxd` and the upgrade's are
`conformance/platform/http.cxd`.

#### §3.15.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=stream` adds six, validated by this fragment and refused
`CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `protocol=` | yes | `ws` or `sse` — the closed pair 1430-e named, and the two `http` surfaces that exist (§3.7, §3.6). A third value is a transport nobody executes | `CXER6300` on a value outside the pair |
| `path=` | yes | the path the stream is opened at, beneath the binding's base URL — a path and nothing else, no scheme, no authority, no query. The origin is the deployment's (I-2, §3.15.6) | `CXER6300` on a path carrying a scheme, an authority or a query |
| `subscribe=` | no; **refused** where `protocol=sse` | the subscription MESSAGE written once the connection is open, verbatim. An SSE subscription IS the path, so the attribute has nothing to mean there and is refused rather than ignored | `CXER6300` on `protocol=sse`; `CXER6310` on a value carrying a credential (§3.15.8 class 6) |
| `heartbeat=` | yes | a duration. No frame, comment or event within it is a dead connection (§3.15.3). Required because there is no other way to tell a quiet feed from a gone one | `CXER6300` absent, not a duration, or over §3.15.7's ceiling |
| `resume=` | yes | where the resume token is read from: `header:<name>`, `event-id` (the SSE `id:` field), or a CXPath over the decoded event. It is the continuation (§3.15.2) | `CXER6300` absent or unparseable; `CXER6311` on a value carrying CR, LF or NUL |
| `event-type=` | no | a CXPath naming the event's type, carried into the audit detail and the journal entry. Absent, the type is not recorded and the section says so rather than inventing one | `CXER6300` on an unparseable path |

```cx
[source
 [gateway name=orders-feed kind=stream auth=bearer rung=complete-ordered
   protocol=ws path='/v1/stream' heartbeat='30s'
   subscribe='subscribe orders' resume='/cursor' event-type='/type'
   asyncapi='orders-feed.yaml'
   doc='the order book feed — the vendor pushes, we hold the connection'
   [paginate style=resume max-pages=1000 size=100]
   [limits max-duration='1h' max-bytes=1073741824 max-reconnects=10]]]
```

**One gateway is ONE stream.** A second feed is a second gateway, and a
`[stream]` list child is refused `CXER6300` at validate — two feeds reached
through one row would make the record's `subject=`, the budget's ledger key and
`confine`'s reference ambiguous in the same stroke, the reading §3.10.1 makes
for a route.

**`auth=` is §2.5's closed set, unchanged**, and it names a handle the upgrade
carries. A token, a shared secret or an API key written into a gateway row — or
into the `subscribe=` message, which is this kind's own tempting carrier — is
`CXER6310` at validate and again at `open` (`connector-935`, `connector-915`).

#### §3.15.2. The pagination style — the resume token IS the cursor

`kind=stream` registers exactly **one** style, and 1430-e named what it is: the
adapter's pagination style is the resume token, a cursor that never pages
backward.

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `resume` | `size=` | — | the resume token of the LAST event in the drained batch — the position the next connection resumes from |

`size=` is the drain's event count, beneath §8's per-page item bound, and
`advance` is the current `[call]` with `resume=` set to the continuation; the
CONNECTION is the `[link]` and is not rebuilt per drain (§3.9.5's fourth break,
`connector-904`). A style this kind never registered refuses `CXER6301` naming
the kind and the style (`connector-905`).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated; this kind's readings are:

- **ABSENT** — the peer CLOSED the stream normally (a WebSocket close `1000`, or
  an SSE response that ended). There is no next position because there is no next
  connection, so the continuation is `()` and the walk stops `:absent`
  (`connector-900`, `connector-942`). **A connection ending is not a failure** —
  the sentence that separates this kind from every other.
- **EMPTY** — the drain carries no event and the heartbeat DID arrive. A quiet
  feed is an ordinary completion: no err, and whatever was already drained is
  yielded (`connector-901`, `connector-945`). The same drain with no heartbeat
  either is a dead connection and is a different thing entirely (§3.15.3) — the
  two are told apart by the heartbeat and by nothing else, which is why
  `heartbeat=` is required.
- **`:cycle`** — a resume token already in `[seen]`. A feed that hands back a
  token it already handed out is replaying, and a walk that took it would land
  the same events twice under a `rung=` promising `complete-ordered`. This is
  "never pages backward" as a stop condition rather than as prose
  (`connector-902`, `connector-934`).
- **`:max-pages`** bounds the DRAINS of one walk, and the two bounds that
  actually matter for this kind are §3.15.7's duration and byte budget.

**The events land in `journal` and are read through `live`.** One drained event
is one `journal:append`, on the CONNECTOR's stream and under the gateway's
declared `rung=` (§12, `composition.md` §2.1, rows S-11 and S-13) — the same
landing `kind=webhook` makes for a delivery (§3.10.2), and the kit invents no
second durability story and reads no other stream. A consumer reads the landed
stream through `live` at the rung the gateway declared, and a `rung=` claiming
more than the feed's own ordering supports is `CXER6321` exactly as for every
other kind.

#### §3.15.3. The classification tables — a close code, and an upgrade status

This kind is classified from **two** vocabularies, because a stream fails in two
places: the upgrade, which is an HTTP exchange, and the connection, which ends
with a close code or with silence. The adapter names which of its own failures
map onto §3.3's closed set; it adds no member, decides no wait, and sleeps
nothing (§3.9.2, I-4). The retryable rows are justified by **what is known not to
have happened**.

**The connection's outcome:**

| The failure | Classification | Why |
|---|---|---|
| **close `1000`** | not a failure — the walk stops `:absent` | the feed said it was done (§3.15.2) |
| **a missed heartbeat** — `http`'s `CXER4560` (ws) or `CXER4548` (sse) | `CXER6307`, **retryable** | the peer stated nothing, so nothing it was asked for happened, and the resume token names exactly what is still owed. This is the one classification the whole heartbeat declaration exists for (`connector-932`, `connector-941`) |
| **close `1001`, `1011`, `1012`, `1013`** | `CXER6307`, **retryable** | the peer states it is going away, wedged or restarting. It did not do what it was asked |
| **close `1002`, `1003`, `1007`, `1008`, `1010`** | `CXER6307`, **not retryable** | a protocol or policy disagreement. Reconnecting reproduces it exactly, at the cost of a handshake per turn |
| **close `1009`** | `CXER6323`, **not retryable** | the payload bound under another name; the event that caused it will be sent again |
| **a close code this kind does not classify** | **not retryable**, never "unknown" | §3.9.3 row 3, for every kind. The safe default is the one that spends nothing (`connector-943`) |
| **an event over the byte bound** | `CXER6323`, **not retryable** | measured before the event is decoded, because decoding an unbounded payload is the denial the bound exists to prevent |
| **the journal append failed** | `CXER6307`, **retryable** | the append did not commit, so the event is still owed, and the resume token was not advanced past it |

**The upgrade's status** — §3.3's table read through an exchange that happens to
be an upgrade, with **nothing restated**: a 429 or a 503 carries a `Retry-After`
the CORE normalizes and clamps (§3.3, `connector-944`); a 401 or a 403 is the
binding being wrong and is not retryable; a 3xx is `CXER6319` and never a
redirect followed (§3.15.8 class 4); `http`'s own `CXER4552 … CXER4557` are
re-raised unchanged as not retryable, because a handshake this peer will not
complete is a handshake it will not complete twice.

**`retry-after=` is honored here and not written.** Unlike `kind=webhook`, which
writes one (§3.10.3), this kind is the CLIENT of the window: §3.3's
normalization, its drop of a malformed value and its 5-minute clamp are the
core's and apply unchanged.

#### §3.15.4. The audit detail — `[stream]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
the core's for every kind and are not restated.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='https://feed.example.test/v1/stream'
       decision=:announced at='2026-09-14T11:04:11Z'
  [outbound gateway=orders-feed verb=order-events attempts=1 pages=3 tenant=tenant-17
    [stream direction=inbound protocol=ws path='/v1/stream'
            subscription=orders resume='c4'
            events=2 heartbeats=1 close=1000 duration='PT41M'
            outcome=:completed stream='orders-feed']]]
```

| `[stream]` carries | Why |
|---|---|
| `direction=` | `inbound`, always, and stated rather than implied. `action=:outbound` and the `[outbound]` head are the CORE's words for every kind (§10.1's harness row 6 pins them), so the direction is the adapter's to carry — the reading §3.10.4 makes |
| `protocol=` | `ws` or `sse`. An estate whose feed runs one in production and the other in sandbox cannot be read without it, and 1430-d refuses to flatten it into a generic option |
| `path=` | the DECLARED path, never the resumed URL |
| `subscription=` | the subscription's NAME as declared, never the message's text — the text is application data an author wrote and may carry anything |
| `resume=` | the token the drain ended at. It is what ties a run to the next one, and it is the one value an operator needs to answer "where did this connector get to" |
| `events=`, `heartbeats=` | how many of each arrived. The pair is what distinguishes a quiet feed from a dead one in the RECORD, the same way it does in the classification |
| `close=` | the close code, or absent where the walk ended on a bound rather than on a close. A fleet of connections that all ended at `1011` cannot be diagnosed without it |
| `duration=` | how long the connection was held, against §3.15.7's bound |
| `outcome=` | `:completed`, `:bounded`, `:refused` or `:dropped` — the four things that become of a connection |
| `stream=` | the journal stream the events landed on |

`subject=` is the **declared endpoint** — the binding's base URL joined with
`path=` — and **never the resumed URL** (I-5, §3.9.4). The resume token is a
value the FEED controls, and a subject a remote system writes is a subject an
operator cannot trust; this is the same projection `http` makes when it strips a
query string and `db` makes when it answers a table name (`connector-919`).

**Deliberately absent from `[stream]`**: every event BODY and every event id; the
subscription message's text; every header; the bearer or key the upgrade carried
(`CXER6311` where one would be rendered); and the masking keys, which are
`ws`'s and mean nothing here. A feed delivers thousands of events per
connection, so a record carrying one would be a second copy of the tenant's data
with none of the journal's retention rules on it — the COUNT is recorded and the
octets are not (`connector-921`, `connector-947`, `connector-916`).

#### §3.15.5. Discovery — the AsyncAPI document, and the reader it shares

`describe` (§6.2) answers "what shape does this system have?" for a
`kind=stream` gateway from the vendor's **AsyncAPI document** held with the
package (§3.15.9) — the same document `kind=webhook` answers from, through the
**same reader** and the same §8 bounds (§3.10.5). That sharing is stated rather
than re-derived: two kinds reading one description format with two readers would
be two places for a bound to drift.

A vendor that publishes no catalog answers an **empty** `[schema]` and `describe`
says so, exactly as `redis` does for `kind=db` and as the event catalog does for
`kind=webhook`, rather than inventing a grammar from the events it happens to
have seen — a grammar that changed under a running deployment is what §3.6
refuses (`connector-948`). Every §8 schema bound applies, counted in this kind's
units: a channel is a node, a message is a node, a property is a node, and the
byte bound is the document's. An unreachable or unparseable document is
`CXER6315`; one over the depth, node or expansion bound is `CXER6316`.

**Discovery never changes the grammar** (§3.6), for this kind as for every other.

#### §3.15.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), and for this kind that means it declares a PATH and a PROTOCOL and never
an origin:

| Bound per `kind=stream` gateway | What it is |
|---|---|
| **the base URL** | the origin the declared `path=` is opened beneath. Sandbox and production differ and the feature document carries neither (I-2). `open-link` receives this row and stores the `[link]` — which for this kind is the live connection — opaquely (§3.9.4) |
| `credential=` per gateway per tenant | a handle, §4.2, resolved at the upgrade and existing for its duration. Forty tenants against one feed is forty bindings and one package (§4.1) |
| **the journal stream and the live consumer** | which stream the events land on and which consumer reads it, at the gateway's declared `rung=` (§3.15.2, S-11, S-13) |
| **the connection envelope** | the `[?retry]` `max=`/`delay=`, the timeout and the breaker thresholds — the core's, the same for this kind (§2.3, §4.6) |
| **the bounds a deployment tightens** | §8's rows and §3.15.7's two, lowered and never raised (§4.6) |

A `base-url=` on the gateway ROW is an unknown attribute and refuses `CXER6300`;
a declared scheme with no binding is `CXER6309` at `open` and never at validate,
because a deployment that boots and then fails on the first connection has failed
in the wrong place (`connector-917`).

#### §3.15.7. Bounds and capabilities

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=stream` |
|---|---|
| items per page — 100 000 | EVENTS per drain; over it is `CXER6324` |
| response body bytes — 64 MiB | ONE EVENT's bytes — a WebSocket message or an SSE event; over it is `CXER6323`, measured before the event is decoded |
| cursor length — 4 KiB | the RESUME TOKEN's length; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | drains per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.15.5's units |
| `Retry-After` honored — 5 minutes | honored on the upgrade, unchanged (§3.15.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

**Three rows are this kind's own, beneath the ceiling**, and §15 row 41 named the
first two before this section existed:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| `max-duration=` — how long one walk may hold a connection | 24 hours | `CXER6302` carrying `bound='max-duration'`. A connection nobody bounds spends a tenant's budget until somebody notices (`connector-946`) |
| `max-bytes=` — the byte budget one walk may deliver | 16 GiB | `CXER6302` carrying `bound='max-bytes'`. The item bound catches a huge drain; this catches a feed that delivers forever in small ones |
| `max-reconnects=` — reconnections within one walk | 100 | `CXER6302` carrying the count. A feed that accepts the upgrade and closes immediately is a walk making no progress at the cost of a handshake per turn (`connector-937`) |
| `heartbeat=` | 5 minutes | `CXER6300` at validate. A heartbeat longer than this is a liveness check that notices a dead feed after the data is already stale |

**A stream's walk has no page count that means anything**, which is why three of
the four rows above are durations and byte counts rather than item counts. §15
row 41 stated it and §3.9.5's sixth break is the general form: a kind whose unit
is not an item bounds its own unit beneath the payload ceiling and says so in its
section.

**Capabilities.** A `kind=stream` gateway needs **`net`** — it dials — and the
core's: the `write` the audit record costs through `audit:emit`, the `write` the
journal append costs, the `read` the deployment binding and the token cache cost,
and the `clock` the budget window, the heartbeat and the duration bound read. A
bare `--allow-net` does not reach loopback or a private range (`net.md` §4.5), so
a deployment pointing a feed at an internal system scopes the grant to it (§11).

**Reach, and the CK-10 narrowing.** §4.5's arithmetic is over what a deployment's
gateway bindings NAME as reach. A `kind=stream` gateway names the **host and port
of its base URL**, exactly as `kind=http`, `kind=graphql` and `kind=soap` do, and
the narrowing is computed over that set unchanged. This kind's escape is
therefore the HOST escape and its code is `CXER6319` and not `CXER6327`
(§3.9.5) — with **one exception, and it is stated because it is the attack
#1461 named**: a resume token minted under another tenant's binding is
`CXER6327`, because a tenant partition is a reach and is not a host
(`connector-931`, `connector-924`).

#### §3.15.8. The attack classes

This kind's own, in the shape of §8's eight. The first four are the four #1461
named with the decision.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A frame or event over the bound** — a pushed transport has no request to bound, so the per-event byte bound is all there is. The codec's `CXER6903` refuses the FRAME; this refuses the EVENT, and both are named because tightening one is not tightening the other | `CXER6323`, `CXER6324`; `ws`'s `CXER6903`, `CXER6910` | `connector-930` |
| 2 | **A resume token from another tenant** — a persisted token read back under the wrong binding resumes that tenant's feed into this tenant's journal, and every record afterwards is right about its shape and wrong about whose data it is | `CXER6327` | `connector-931` |
| 3 | **A server that never heartbeats** — a connection that opens and then delivers nothing is indistinguishable from a healthy quiet one at the socket, so the connector waits, the data goes stale and no error is ever raised | `CXER6307`, retryable | `connector-932`, `connector-941` |
| 4 | **A redirect to a third host** — following a 3xx on the upgrade carries the credential, the origin and the binding onto a host the feature never named, and then holds the connection open there | `CXER6319`; `http`'s `CXER4558` re-raised | `connector-933` |
| 5 | **A token that pages backward** — a feed replaying a token it already handed out, which lands the same events twice under a rung promising `complete-ordered` | `:cycle` / `CXER6303` | `connector-934`, `connector-902` |
| 6 | **A credential in the subscription message** — this kind's own shape of §8 class 2, and the one a generic credential check misses because the message is application text an author wrote by hand | `CXER6310` | `connector-935`, `connector-915` |
| 7 | **Control characters in a resume token** — the token becomes a `[seen]` entry, a persisted cursor and, for an SSE feed, the `Last-Event-ID` HEADER of the next connection, which is where a CR or an LF forges a second header outright | `CXER6311`, re-raised unchanged by `sync` where the cursor would be persisted (`sync.md` §3.3) | `connector-936`, `connector-914` |
| 8 | **A reconnect storm** — a feed that accepts the upgrade and closes `1011` immediately, making no progress at the cost of a connection, a handshake and a budget spend per attempt | `CXER6302` carrying the count | `connector-937` |

The rate-limit window edges, the budget's two ledgers and the credential chain's
three refusals are graded through this adapter by the §10.1 harness instantiated
at `connector-900 … 924`, because they are the core's and a core invariant that
holds for `http` and fails for a held-open connection is not an invariant.

#### §3.15.9. The ingest — an AsyncAPI document to a package skeleton

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), under §6.3's rules
exactly. **The input is the vendor's AsyncAPI document** — the same one §3.15.5
answers `describe` from, and the same reader §3.10.9 uses for `kind=webhook`,
which is stated here rather than duplicated. The transform is pure: fixture in,
canonical `[package]` out, no network and no live connection.

| The document states | becomes |
|---|---|
| a channel the vendor PUBLISHES to, with a `ws` or `sse` binding | a `[gateway kind=stream protocol=<the binding> path=<the channel's address>]` with a `[paginate style=resume max-pages=… size=…]` at the spec'd defaults |
| a message on that channel | a `[noun]` named from the message, with one `[field]` per property |
| a property's type | the field's type through the carrier mapping; a type the mapping does not carry becomes an authoring TODO naming the property and never a guess |
| a property's requiredness | the field's optionality |
| a security scheme (`httpApiKey`, `http` bearer, `X509`) | the gateway's `auth=` NAME and an authoring note naming the handle the deployment must bind; never a value, and never a scheme outside §2.5's closed set — an unmappable one is an authoring TODO (I-5, §4.2) |
| a server's URL | **nothing in the package** — an authoring note naming the sandbox and production candidates. The origin is the deployment's (I-2, §4.6) |
| anything about WHERE the resume token is carried | **nothing** — an authoring TODO naming `resume=`, and it is the load-bearing one. AsyncAPI describes messages, not cursors, so guessing it is how a feature silently replays a feed from the beginning on every reconnect |
| anything about a heartbeat interval | **nothing** — an authoring TODO naming `heartbeat=`. How often a feed pings is an operational fact of that feed, and a document states none |
| anything about the subscription message | **nothing** — an authoring TODO naming `subscribe=` where the binding is `ws`. The message is the vendor's own vocabulary and the document does not carry it |
| anything about idempotency | **nothing** — an authoring TODO per act verb, always (I-8, CK-4b) |
| a channel it describes with no message | an authoring TODO naming the channel — a feed with no event shape is one an author declares by hand |

**Refusals**, §6.3's, in this kind's terms: a document that is not an AsyncAPI
document this transform accepts, or one over the operation bound, is `CXER6317`;
a channel, message or property whose name cannot become a noun or field name, or
whose name collides with another's, is `CXER6318`; a document over §8's schema
bounds is `CXER6316` (`connector-949`).

**Re-ingestion is the version loop, never a runtime read** (CK-4). A vendor adds
an event; the author re-ingests, re-publishes, re-pins, and the estate crosses
the version with `migrate` and the fleet preflight — the same loop as any
dependency.

Onboarding one stream connector therefore costs the declaration of §3.15.1
(ingested from the catalog, with four stated TODOs), the two defs of §13.2 and a
deployment binding — never protocol or engine code (1430-g).

---

### §3.16. `kind=imap` — a SOURCE whose CURSOR SPACE CAN BE DECLARED VOID (RULED: 1430-e, 1430-d, 1430-g)

**The ninth adapter, and the first source that can tell a walk its whole
position means nothing.** A `kind=imap` gateway reads a mailbox through
[`imap.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md): that module's `[session]` is this gateway's connection,
its `select`, `search`, `fetch` and `sync` verbs are the bytes, and everything
above them — the walk, the classification, the budget, the credential chain,
the record, the bounds — is the core's, unchanged (I-13). CX **hosts no
mailbox** (RULED: 1085-e); this kind is a connector to somebody else's.

**Three things a mailbox changes, and how the contract absorbs each.**

| The break | How §3.9 absorbs it |
|---|---|
| **A page is a UID RANGE and never a sequence number.** A message is addressed by `(UIDVALIDITY, UID)`, a pair stable for the life of the mailbox; sequence numbers renumber on every `EXPUNGE`, and a client that computed a set and then acted on it after an untagged `EXPUNGE` acted on the wrong messages (`imap.md` §2.3) | the pagination style is the **UID range** (§3.16.2). §2.2's four stop reasons are unchanged, and the mailbox's own `UIDNEXT` is what ABSENT means here |
| **The resume point across RUNS is a MODSEQ, where the server has CONDSTORE.** A within-walk continuation is not a between-run cursor, and a mailbox states both | `resume=` declares which of the two the mailbox offers, `modseq` or `uidnext`, and the second is the degraded path `imap.md` §3.4 names — carried into the record as `degraded=true` rather than hidden (§3.16.2) |
| **The EPOCH can change under the walk.** A `UIDVALIDITY` change means every cached UID is meaningless, which is a NORMAL event a correct client must handle (`imap.md` §2.4) | it is a **refusal**, not a stop: the cursor is void, the walk reseeds and never continues, and the code is `imap`'s own `CXER5813` **re-raised unchanged** (§3.16.2, `connector-1030`) |

**The provider-delta idiom is the CONSUMER's, and here it is the KIT's.**
[`sync.md`](sync.md) §3.3 already states this mailbox as an illustrative
declaration — `mode=provider-delta kind=ordinal cursor-path='/highest-modseq'
epoch-path='/uidvalidity'`, with the epoch refusal reaching that contract as
`CXER6405` — and #1434 names the mechanism as a consumer's. This adapter is the
one place the kit executes it itself, and it executes it through the same two
values (`sync.md` §2.3's `ordinal` comparison and its epoch) rather than through
a second one.

**What this section does NOT change.** No core invariant of §3.9.2, no sentence
of §3.1–§3.6, and no verb of §6. **It adds NO code to the band** — the
`kind=soap` and `kind=stream` precedent, stated rather than omitted. Every
refusal below is the core's (`CXER6300 … CXER6330`) or the `imap` module's
(`CXER5800 … CXER5815`, `imap.md` §8), and the second set is **re-raised
unchanged** rather than re-coded here. Nothing is graded twice: the module's own
cases are `conformance/platform/imap.cxd`.

#### §3.16.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=imap` adds four and one child, validated by this fragment and
refused `CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `folders=` | yes | the mailbox pattern this gateway reads — an `imap:list` pattern (`imap.md` §3.3), bounded by `max-folders=`. One gateway is ONE folder set | `CXER6300` absent; `CXER6311` on a value carrying CR, LF or NUL (§3.16.8 class 5) |
| `resume=` | yes | where the resume point is read from: `modseq` (CONDSTORE) or `uidnext`. The closed pair is the two things `[sync-state]` actually states (`imap.md` §2.2) | `CXER6300` absent or outside the pair |
| `items=` | yes | what each message carries, as `imap.md` §3.4's `[items]` names — `envelope`, `flags`, `uid`, `modseq`, `bodystructure`, a bounded `body` section. **Required, never defaulted**: a default of a whole `[body]` is the one call that turns a 200 000-message mailbox into an out-of-memory kill, and a kit that defaulted it would default to the size bomb | `CXER6300` absent or naming an item `imap` does not fetch |
| `peek=` | no; default `true` | whether the fetch leaves `\Seen` alone (`imap.md` §3.4's `BODY.PEEK`). The default is `true` because a connector that marks a tenant's mail read as a side effect of looking at it has changed the mailbox it was asked to observe | `CXER6300` on a non-boolean |
| `[search]` (child) | no | the search AST the walk filters each range by — `imap.md` §3.5's `[search …]` element, a value and never a string the kit builds | `CXER6300` on a child that is not one |

```cx
[source
 [gateway name=orders-mailbox kind=imap auth=basic rung=complete-ordered
   folders='INBOX' resume=modseq items='envelope,flags,uid,modseq' peek=true
   doc='the order mailbox — a source we read and never write'
   [search [and [since '2026-09-01'] [not [flag '\\Seen']]]]
   [paginate style=uid-range max-pages=1000 size=500]
   [limits max-message-bytes=67108864 max-folders=64]]]
```

**One gateway is ONE folder set.** A second mailbox on the same server is a
second gateway, and a `[mailbox]` list child is refused `CXER6300` at validate —
two folder sets reached through one row would make the record's `subject=`, the
budget's ledger key and `confine`'s reference ambiguous in the same stroke, the
reading §3.10.1 makes for a route and §3.15.1 for a stream.

**`auth=` is §2.5's closed set, unchanged.** `basic` binds a `(user, secret)`
handle; a provider that wants OAUTHBEARER takes the token `client-credentials`
mints or `bearer` binds, and the SASL mechanism that carries it is `imap`'s
(`imap.md` §3.2, [`sasl.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/stdlib/sasl.md) §2) — the CHAIN is the core's
and is not restated. #1417 is where the provider rows those mechanisms are
measured against live. A password or a token written into a gateway row is
`CXER6310` at validate and again at `open` (`connector-1033`, `connector-1015`).

#### §3.16.2. The pagination style — a UID RANGE, and the resume point above it

`kind=imap` registers exactly **one** style, and there are two positions in this
kind that must not be confused: the WITHIN-walk continuation and the BETWEEN-run
resume point.

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `uid-range` | `size=` | — | the LAST UID in the page — the position the next range starts above |

`size=` is the range's message count, beneath §8's per-page item bound, and
`advance` is the current `[call]` with `uid-from=` set to one above the
continuation; the SESSION is the `[link]` and is not re-established per page
(§3.9.5's fourth break, `connector-1004`). A style this kind never registered
refuses `CXER6301` naming the kind and the style (`connector-1005`).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated; this kind's readings are:

- **ABSENT** — the page's last UID has reached the mailbox's `UIDNEXT`. The
  mailbox states its own end, so there is nothing above it and the continuation
  is `()` (`connector-1041`, `connector-1000`).
- **EMPTY** — a range in which the declared `[search]` matched nothing. A
  mailbox with no unread order mail is not a broken mailbox: no err, and
  whatever was already walked is yielded (`connector-1042`, `connector-1001`).
- **`:cycle`** — a UID already in `[seen]`. A server handing back a position it
  already handed out is replaying, and a walk that took it would land the same
  messages twice under a `rung=` promising `complete-ordered`
  (`connector-1032`, `connector-1002`).
- **`:max-pages`** bounds the ranges of one walk. It matters more here than
  anywhere, because the messages left behind are still in the mailbox and the
  next run's resume point decides whether they are ever read (I-6,
  `connector-1003`).

**The resume point, and the fallback.** With CONDSTORE the resume point is the
`MODSEQ` and the walk sees flag changes and vanished messages, so
`rung=complete-ordered` is truthful — RFC 7162's MODSEQ is monotone and
gap-free, which is exactly the "provider's own contract is ordered and gap-free"
`sync.md` §2.3 asks for. Without it the resume point is the `UIDNEXT`, the walk
sees ADDITIONS only, and the record carries `degraded=true` — the same word
`imap.md` §3.4 gives its own CONDSTORE-only path, carried up rather than hidden.
A gateway claiming `complete-ordered` over a degraded walk is `CXER6321`,
exactly as for every other kind (`connector-1043`).

**A `UIDVALIDITY` change VOIDS the cursor: reseed, never continue.** §2.2's four
stop reasons are CLOSED and this is not a fifth. A stop says a walk finished;
this walk did not finish — it was told its position means nothing. So the walk
answers an err VALUE and not a `[walk-step]` carrying a reason, the code is
`imap`'s own `CXER5813` re-raised unchanged, and the caller's move is a fresh
baseline: the same move `imap.md` §2.4 asks of a caller holding a
`[sync-state]`, and the same one `sync.md` §3.7 makes on an epoch change
(`connector-1030`, `connector-1045`, `connector-1014`).

**The messages land in `journal` and are read through `live`.** One walked
message is one `journal:append`, on the CONNECTOR's stream and under the
gateway's declared `rung=` (§12, `composition.md` §2.1, rows S-11 and S-13) —
the same landing `kind=webhook` makes for a delivery and `kind=stream` for an
event, and the kit invents no second durability story and reads no other stream.

#### §3.16.3. The classification table

The adapter names which of its own failures map onto §3.3's closed set; it adds
no member, decides no wait, and sleeps nothing (§3.9.2, I-4). The retryable rows
are justified by **what is known not to have happened**.

| The failure | Classification | Why |
|---|---|---|
| **`CXER5807`** — the connection closed mid-command | `CXER6307`, **retryable** | the server stated nothing, so nothing it was asked for happened, and the resume point names exactly what is still owed |
| **`CXER5812`** — a count or rate bound: `max-commands`, `max-connections*`, the rate window | `CXER6307`, **retryable** | a limit is a statement about NOW. `imap.md` §8 makes it a distinct code from a size bound for this reason, and the split survives into this table |
| **`CXER5805`** — a well-formed `NO` or `BAD`, with its response code | **not retryable** | the server refused, and re-asking reproduces it exactly at the cost of a connection, a TLS handshake and an `AUTH` per turn |
| **`CXER5808`** — the credential was rejected | **not retryable** | the binding is wrong. A retry here is what locks a mail account out |
| **`CXER5810`** — a mandatory capability the server does not offer | **not retryable** | the server did not refuse anything — it cannot do this, and the fix is a different server |
| **`CXER5813`** — the `UIDVALIDITY` changed | **not a classification at all** — a refusal from the walk (§3.16.2) | there is nothing to retry: the position is void, and a retry that resumed would read whichever messages now carry those numbers |
| **`CXER5811`** — a literal, fetch or message over a size bound | `CXER6323`, **not retryable** | the payload bound under another name; the same message will be the same size next time |
| **an `imap` code this kind does not classify** | **not retryable**, never "unknown" | §3.9.3 row 3, for every kind. The safe default is the one that spends nothing (`connector-1044`) |
| **the journal append failed** | `CXER6307`, **retryable** | the append did not commit, so the message is still owed, and the resume point was not advanced past it |

**No `retry-after=` is written here.** IMAP carries no wait on the wire; this
kind is a client of the window and §3.3's normalization and 5-minute clamp are
the core's and apply unchanged where the budget itself refuses.

#### §3.16.4. The audit detail — `[imap]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
the core's for every kind and are not restated.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='imaps://mail.example.test/INBOX'
       decision=:announced at='2026-09-14T11:04:11Z'
  [outbound gateway=orders-mailbox verb=unread-orders attempts=1 pages=2 tenant=tenant-17
    [imap direction=inbound folder='INBOX' uidvalidity=1726300000
          resume='modseq:41287' messages=12 degraded=false
          outcome=:completed stream='orders-mailbox']]]
```

| `[imap]` carries | Why |
|---|---|
| `direction=` | `inbound`, always, and stated rather than implied. `action=:outbound` and the `[outbound]` head are the CORE's words for every kind (§10.1's harness row 6 pins them), so the direction is the adapter's to carry — the reading §3.10.4 and §3.15.4 make |
| `folder=` | the mailbox this call read. An estate whose connector reads `INBOX` in one deployment and a shared archive in another cannot be read without it, and 1430-d refuses to flatten it into a generic option |
| `uidvalidity=` | the EPOCH the UIDs were meaningful beneath. A resume point without it is a number that means nothing, which is the whole of `CXER5813` |
| `resume=` | the position the walk ended at. It is what ties a run to the next one, and it is the one value an operator needs to answer "where did this connector get to" |
| `messages=` | how many messages the walk carried. The COUNT, never the mail |
| `degraded=` | whether the walk ran without CONDSTORE and therefore saw additions only (§3.16.2). An operator reading a run that "found nothing changed" must be able to tell a quiet mailbox from a blind walk |
| `outcome=` | `:completed`, `:bounded`, `:refused` or `:void` — the four things that become of a mailbox walk, the last being the epoch change |
| `stream=` | the journal stream the messages landed on |

`subject=` is the **mailbox** — the binding's server joined with `folder=` — and
**never a UID, never an address and never the message's own `Subject` header**
(I-5, §3.9.4). The record's `subject=` is the audit vocabulary's word, not the
message's; a `Subject` header is a value the SENDER wrote, and a subject a
remote party writes is a subject an operator cannot trust. This is the same
projection `http` makes when it strips a query string and `db` makes when it
answers a table name (`connector-1019`).

**Deliberately absent from `[imap]`**: every message body, section and
`BODYSTRUCTURE`; every envelope, `From`, `To` and `Subject`; every flag value;
every UID; and the password or token the session carried (`CXER6311` where one
would be rendered). A mailbox walk carries thousands of messages, so a record
carrying one would be a second copy of the tenant's correspondence with none of
the journal's retention rules on it — and this is the one payload in this kit
where a single copied field is already the disclosure (`connector-1021`,
`connector-1046`, `connector-1016`).

#### §3.16.5. Discovery — the folder list, bounded

`describe` (§6.2) answers "what shape does this system have?" for a `kind=imap`
gateway from the **folder list** — `imap:list` over the gateway's `folders=`
pattern, the one answer a mailbox actually gives about its own shape, and the
same document §3.16.9's ingest reads, through the same reader and the same §8
bounds.

Every §8 schema bound applies, counted in this kind's units: a folder is a node,
the hierarchy delimiter is the depth, and the gateway's own `max-folders=`
tightens the node bound beneath the ceiling. A server that answers a single
mailbox and no hierarchy answers an **empty** `[schema]` and `describe` says so,
exactly as `redis` does for `kind=db` and the event catalog does for
`kind=webhook`, rather than inventing a grammar from the messages it happens to
hold — a message is not a schema, and a grammar that changed under a running
deployment is what §3.6 refuses (`connector-1047`). An unreachable or
unparseable list is `CXER6315`; one over the depth or node bound is `CXER6316`
(`connector-1037`).

**Discovery never changes the grammar** (§3.6), for this kind as for every
other.

#### §3.16.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), and for this kind that means it declares FOLDERS and never a server:

| Bound per `kind=imap` gateway | What it is |
|---|---|
| **the server URL** | the `imaps://host[:port]` the declared `folders=` are read beneath. Sandbox and production differ and the feature document carries neither (I-2). `open-link` receives this row and stores the `[link]` — the `imap` session — opaquely (§3.9.4) |
| `credential=` per gateway per tenant | a handle, §4.2, resolved at `AUTH` and existing for the session. Forty tenants against one provider is forty bindings and one package (§4.1) |
| **the journal stream and the live consumer** | which stream the messages land on and which consumer reads it, at the gateway's declared `rung=` (§3.16.2, S-11, S-13) |
| **the connection envelope** | the `[?retry]` `max=`/`delay=`, the timeout and the breaker thresholds — the core's, the same for this kind (§2.3, §4.6) |
| **the bounds a deployment tightens** | §8's rows and §3.16.7's two, lowered and never raised (§4.6) |

A `url=` on the gateway ROW is an unknown attribute and refuses `CXER6300`; a
declared scheme with no binding is `CXER6309` at `open` and never at validate,
because a deployment that boots and then fails on the first `SELECT` has failed
in the wrong place (`connector-1017`).

#### §3.16.7. Bounds and capabilities, and the two escapes

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=imap` |
|---|---|
| items per page — 100 000 | MESSAGES per UID range; over it is `CXER6324` |
| response body bytes — 64 MiB | ONE MESSAGE's octets; over it is `CXER6323`, measured before the body is parsed, and `imap`'s own `max-fetch-bytes` refuses the fetch at the module (`imap.md` §3.4) |
| cursor length — 4 KiB | the RESUME POINT's length; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | UID ranges per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.16.5's units |
| `Retry-After` honored — 5 minutes | the budget's own; IMAP carries none (§3.16.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

**Two rows are this kind's own, beneath the ceiling**:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| `max-message-bytes=` — one message's octets | §8's payload ceiling | `CXER6323`. It is the bound a 400 MB attachment reaches on an ordinary Tuesday, which is why this kind states it rather than relying on the general row (`connector-1031`) |
| `max-folders=` — folders the discovery and the ingest read | §8's node bound | `CXER6316`. A server is free to answer a `LIST *` with a hundred thousand mailboxes (`connector-1037`) |

**Capabilities.** A `kind=imap` gateway needs **`net`** — it dials — and the
core's: the `write` the audit record costs through `audit:emit`, the `write` the
journal append costs, the `read` the deployment binding and the token cache
cost, and the `clock` the budget window reads. A bare `--allow-net` does not
reach loopback or a private range (`net.md` §4.5), so a deployment pointing a
connector at an internal mail server scopes the grant to it (§11).

**Reach, and the CK-10 narrowing — this kind carries TWO escapes.** §4.5's
arithmetic is over what a deployment's gateway bindings NAME as reach. A
`kind=imap` gateway names the **host and port of its server URL**, exactly as
`kind=http` and `kind=stream` do, and a referral or a call resolving to another
host is the HOST escape, `CXER6319` (`connector-1024`). The SECOND escape is the
**folder**: a call addressing a mailbox outside the declared `folders=` is
`CXER6327`, because a mailbox is not a host and §3.9.5 gives a kind whose escape
is not a host escape its own refusal in this band. That puts this kind with
`kind=sftp` as one carrying two escapes rather than one — and the second is the
one that matters operationally, because a connector declared over `INBOX` that
could read `Sent` is a connector reading a different tenant's correspondence
than the one it was reviewed for.

#### §3.16.8. The attack classes

This kind's own, in the shape of §8's eight. The first three are the three #1462
named with the decision.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A `UIDVALIDITY` change mid-walk** — the source declares the whole cursor space void, and a walk that resumed anyway reads whichever messages now happen to carry those numbers | `CXER5813` re-raised; `CXER6405` where `sync` persists the watermark | `connector-1030`, `connector-1045` |
| 2 | **A message over the bound** — the one kit surface where a legitimate item is routinely tens of megabytes, so the byte bound is reached on an ordinary Tuesday rather than by an attacker | `CXER6323`; `imap`'s `CXER5811` | `connector-1031` |
| 3 | **A resume point that goes backward** — a server replaying a MODSEQ or a UID it already handed out, which lands the same messages twice under a rung promising `complete-ordered` | `:cycle` / `CXER6303` | `connector-1032`, `connector-1002` |
| 4 | **A credential in a gateway row** — a mailbox password or an OAUTHBEARER token written beside the user it belongs to, this kind's shape of §8 class 2 | `CXER6310` | `connector-1033`, `connector-1015` |
| 5 | **CR or LF in a mailbox name** — IMAP commands are CRLF-terminated and tagged, so a folder name carrying a newline forges a second command outright | `CXER6311`; `imap`'s `CXER5802` | `connector-1034`, `connector-1014` |
| 6 | **A resume point from another tenant** — a persisted position read back under the wrong binding resumes that tenant's mailbox into this tenant's journal, and every record afterwards is right about its shape and wrong about whose mail it is | `CXER6327` | `connector-1035` |
| 7 | **A page over the item bound** — a server answering a bounded range with more messages than the range can hold. The page is refused and not yielded, which is I-6 read for a page instead of a walk | `CXER6324` | `connector-1036` |
| 8 | **A folder list over the discovery bound** — a `LIST` answer with a hundred thousand mailboxes nested a hundred deep, this kind's shape of the schema bomb | `CXER6316` | `connector-1037` |

The rate-limit window edges, the budget's two ledgers and the credential chain's
three refusals are graded through this adapter by the §10.1 harness instantiated
at `connector-1000 … 1024`, because they are the core's and a core invariant
that holds for `http` and fails for a mailbox is not an invariant.

#### §3.16.9. The ingest — a mailbox has FOLDERS, not operations

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), and the **third** kind
that ruling's own words cover: *"a kind whose description describes no
operations says so and states what an author writes by hand."* A mailbox has
folders, not operations. **The input is the folder list** — the same document
§3.16.5 answers `describe` from, taken once at build time and held as a fixture.
The transform is pure: fixture in, canonical `[package]` out, no network and no
session.

| The folder list states | becomes |
|---|---|
| that a mailbox exists, at a path, with a hierarchy delimiter | the `[gateway]`'s `folders=` and a `[paginate style=uid-range max-pages=… size=…]` at the spec'd defaults — the two things a folder list genuinely states |
| the folder NAMES and their attributes (`\HasChildren`, `\Noselect`, `\Sent`) | an authoring **note** naming the hierarchy observed, so an author can see what the account actually holds. **Never a verb, never a noun and never a type** — a folder name is not a schema |
| which messages this connector should read | **nothing — an authoring TODO naming `[search]`.** A folder list says what mailboxes exist and nothing about which mail matters. This is the load-bearing TODO: a connector with no search reads a whole mailbox on every run |
| what each page should carry | **nothing — an authoring TODO naming `items=`,** and the second load-bearing one, because the guess a transform would make is a whole `[body]` and that guess is the out-of-memory of §3.16.1 |
| whether the server has CONDSTORE | **nothing — an authoring TODO naming `resume=`.** A `LIST` answer carries no capability; the capability answer is a different exchange, and a resume mode guessed from the fixture's server is how a connector silently walks a mailbox blind |
| the server | **nothing in the package** — a gateway declares no origin. It becomes an authoring note naming the sandbox and production candidates the deployment will bind (I-2, §4.6) |
| the verbs, their `effect=` and their summaries | **nothing — an authoring TODO per verb** (§3.13.9's reading, for the same reason) |
| idempotency | **nothing — an authoring TODO per act verb, always** (I-8, CK-4b) |

**Refusals**, §6.3's, in this kind's terms: anything that is not a folder list
this transform accepts is `CXER6317`; a folder name that cannot become a
package-relative name, or that collides with another's, is `CXER6318`; a list
over §8's bounds is `CXER6316` (`connector-1049`, `connector-1037`).

**Re-ingestion is the version loop, never a runtime read** (CK-4). A folder
appears; the author re-ingests, re-publishes, re-pins, and the estate crosses the
version with `migrate` and the fleet preflight.

Onboarding one mailbox connector therefore costs the declaration of §3.16.1 —
with five stated TODOs, which is MORE hand-written declaration than a kind with a
real description costs, and this section says so rather than pretending otherwise
— plus the two defs of §13.2 and a deployment binding. What is still true is
1430-g's promise: none of what the author writes is protocol or engine code.

---

### §3.17. `kind=smtp` — a SINK, where A VERB IS A DELIVERY (RULED: 1430-e, 1430-d, 1430-g)

**The tenth adapter, and the first that only WRITES.** Every other kind reads:
a request answered, a row set, an envelope returned, a listing, a queue, a feed.
A `kind=smtp` gateway submits mail through [`smtp.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md): that module's
session is this gateway's connection, its `send` and `submit` verbs are the
bytes, and everything above them — the walk, the classification, the budget, the
credential chain, the record, the bounds — is the core's, unchanged (I-13). CX
**hosts no mailbox** (RULED: 1085-e); this kind submits to somebody else's
server.

**Three things a sink changes, and how the contract absorbs each.**

| The break | How §3.9 absorbs it |
|---|---|
| **There is no page.** A verb IS a delivery, and a delivery does not have a second half to ask for | the pagination style is `delivery` and its continuation is ALWAYS absent, so a walk stops `:absent` after exactly one page (§3.17.2). §2.2's four stop reasons are unchanged; this kind makes three of them unreachable, which is an honest degenerate walk and not a fifth reason |
| **The failure is a REPLY CODE, and the split is the protocol's own.** A 4xx is transient and a 5xx is permanent — the one classification every mail system in the world already agrees on | `classify-of` maps them onto §3.3's closed set directly: 4xx retryable, 5xx not (§3.17.3). Re-sending a 5xx reproduces it exactly while spending the tenant's budget on mail that cannot be delivered |
| **The wait is stated as a condition and never as a duration.** A 421 and a 450 both mean "later" and SMTP carries no `Retry-After` | the gateway DECLARES a `defer-wait=`, exactly as `kind=stream` declares a `heartbeat=` for a fact its protocol also states nowhere (§3.15.1), and §3.3's normalization and 5-minute clamp are the CORE's over whatever number the adapter answers (§3.17.3) |

**The effect is irreversible and the confinement is therefore the load-bearing
half.** On every other kind an I-7 refusal prevents a read; here it prevents a
SEND, and after `perform` there is nothing to take back. That is why this kind's
`confine` checks the envelope sender, the recipient count, the message size and
the recipient syntax BEFORE the transaction rather than discovering any of them
from a reply (§3.17.8).

**What this section does NOT change.** No core invariant of §3.9.2, no sentence
of §3.1–§3.6, and no verb of §6. **It adds NO code to the band** — the
`kind=soap` and `kind=stream` precedent. Every refusal below is the core's
(`CXER6300 … CXER6330`) or the `smtp` module's (`CXER5700 … CXER5714`,
`smtp.md` §8), and the second set is **re-raised unchanged** rather than
re-coded here. Nothing is graded twice: the module's own cases are
`conformance/platform/smtp.cxd`.

#### §3.17.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more (§2.1,
1430-d). `kind=smtp` adds four, validated by this fragment and refused
`CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `envelope-from=` | yes | the envelope sender this gateway is entitled to send AS — `smtp.md` §2.4's `MAIL FROM`, declared and bound, never taken from a call. A sink with no declared identity is a sink that sends as whatever the call says, under the deployment's own SPF and DKIM alignment | `CXER6300` absent or not a path; `CXER6311` on a value carrying CR, LF or NUL |
| `max-rcpt=` | yes | the recipient bound for ONE delivery, beneath §8's per-page item ceiling and beneath `smtp.md` §5.2's `max-rcpt`. It is the one bound in this kit that is also a BLAST RADIUS | `CXER6300` absent or above the ceiling; `CXER6324` on a call exceeding it |
| `defer-wait=` | yes | the wait a 421 or a 450 answers (§3.17.3). Required because SMTP states the deferral and states no duration for it, and a wait the adapter invented would be a wait nobody declared | `CXER6300` absent or not a duration. A value above §3.3's 5-minute clamp is CLAMPED and not refused — the clamp is the core's (`connector-1134`) |
| `tls=` | yes | the transport posture, `smtp.md` §6's: `required` refuses to submit over a connection `STARTTLS` did not protect, and the module's own `CXER5706` is what refuses it. Required rather than defaulted, because a submission credential crossing a cleartext link is the one failure nobody observes | `CXER6300` absent or outside the module's set |

```cx
[sink
 [gateway name=order-mail kind=smtp auth=basic rung=at-least-once
   envelope-from='ops@example.test' max-rcpt=10 defer-wait='2m' tls=required
   doc='order confirmations — a sink we write and never read'
   [paginate style=delivery max-pages=1]
   [limits max-message-bytes=26214400]]]
```

**The envelope is NOT the headers, and neither is ever derived from the other.**
`smtp.md` §2.4 states it and this kind carries it: a bounce has a null
return-path and a non-empty `From`, a list has an envelope sender nothing in the
headers names, and a `Bcc` recipient is in the envelope and in NO header at all
— so a transport that synthesized the envelope from the headers would leak every
`Bcc` it ever sent. The kit therefore requires an explicit `[envelope]` on the
call and re-raises `smtp`'s own `CXER5710` rather than guessing
(`connector-1145`).

**`auth=` is §2.5's closed set, unchanged**, and the SASL mechanism that carries
it is `smtp`'s (`smtp.md` §3.3, [`sasl.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/stdlib/sasl.md) §2). #1417 is
where the provider rows those mechanisms are measured against live. A password
or a token in a gateway row is `CXER6310` at validate and again at `open`
(`connector-1133`, `connector-1115`).

#### §3.17.2. The pagination style — a delivery is ONE page

`kind=smtp` registers exactly **one** style, and 1430-e named what a verb is
here: a delivery.

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `delivery` | — | — | **always `()`** — a delivery has no second page |

`size=` is **refused** on this style: a delivery has no page size, and an
attribute that has nothing to mean is refused rather than ignored — the reading
§3.15.1 makes for `subscribe=` on an SSE gateway (`connector-1148`).
`max-pages=` is still mandatory on the `[paginate]`, because it is what makes
"one page" a DECLARED fact a reviewer reads rather than an adapter's private
habit (§2.2, `connector-1103`). A style this kind never registered refuses
`CXER6301` naming the kind and the style (`connector-1105`).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change and
are not restated:

- **ABSENT** — always, after the one page. The walk stops `:absent` with no err
  (`connector-1140`, `connector-1100`).
- **EMPTY** — a transaction the server accepted for ZERO recipients: every
  `RCPT TO` refused individually while the transaction itself succeeded, the one
  shape in which a sink's page carries nothing. It is a completion and what each
  recipient answered is in the record (`connector-1101`).
- **`:cycle` and `:max-pages`** are unreachable through a conforming adapter and
  are graded anyway (`connector-1102`, `connector-1103`), because an aligned
  harness list with a hole is a list a reviewer cannot check mechanically
  (§10.1) — and because `:cycle` is, on this kind, the wall between a retry and
  a duplicate delivery.

**A second message is a second CALL**, ordered by `flow` (S-1), and never a
second page. This is §3.10.2's reading of an inbound queue turned around: the
kit does not own a send queue any more than it owns a cadence (§12, R-5).

**The landing.** One delivery is one `journal:append`, on the CONNECTOR's stream
and under the gateway's declared `rung=` (§12, `composition.md` §2.1, rows S-11
and S-13). What lands is the ACKNOWLEDGEMENT and not the message — the reply,
the recipient domains and the queued id the server answered — so that "did this
go out" is answerable from the journal without the journal becoming a second
copy of the mail. A sink's honest rung is `at-least-once`: a `250` that arrives
after a dropped connection is a delivery that happened and an acknowledgement
that did not, and a gateway claiming more is `CXER6321` exactly as for every
other kind (`connector-1146`).

#### §3.17.3. The classification table — a reply code, and the two that mean "later"

The adapter names which of its own failures map onto §3.3's closed set; it adds
no member, decides no wait, and sleeps nothing (§3.9.2, I-4).

| The reply | Classification | Why |
|---|---|---|
| **2xx** — `250`, `251` | not a failure — the delivery was accepted | the server took it |
| **`421`** — service not available, closing the channel | `CXER6307`, **retryable**, carrying the declared `defer-wait=` | the peer states it is going away and did not accept the message. This is one of the two replies that mean "later" and therefore one of the two that carry a wait |
| **`450`** — mailbox unavailable or busy | `CXER6307`, **retryable**, carrying the declared `defer-wait=` | a condition that clears on its own. The second of the two |
| **every other 4xx** — `451`, `452`, `454` | `CXER6307`, **retryable**, with **no** wait | the server's own processing or storage failed, so it did not do the thing — but it says nothing about when, so the declared `[?retry]` backoff governs (§2.3, I-4, `connector-1143`) |
| **every 5xx** — `550`, `552`, `554`, `535` | **not retryable** | permanent. Re-sending reproduces it exactly at the cost of a connection, a handshake and a budget spend per turn — and on a peer that counts attempts, at the cost of a reputation |
| **`CXER5711`** — the message exceeds the advertised `SIZE` | `CXER6323`, **not retryable** | the payload bound under another name, refused locally before transmission (`smtp.md` §5.2) |
| **`CXER5703`** — a bare `LF`, a bare `CR`, or a body not terminated by `CRLF.CRLF` | **not retryable**, re-raised unchanged | the SMTP-smuggling class, and `smtp.md` §5.3 settles it. The kit adds no second opinion about where a message ends — a second opinion is exactly what the class is made of (`connector-1137`) |
| **a reply this kind does not classify** | **not retryable**, never "unknown" | §3.9.3 row 3, for every kind (`connector-1141`) |
| **the journal append failed** | `CXER6307`, **retryable** | the acknowledgement did not commit. Whether the RESEND is safe is the verb's `idempotent=`, which is an authoring decision and never this adapter's (I-8) |

**`retry-after=` is ANSWERED here and still not waited on.** The value is the
gateway's declared `defer-wait=`, answered on `421` and `450` and on no other
reply; §3.3's normalization and its 5-minute clamp are the core's, applied to
whatever number the adapter answers, so a deployment that declared an hour does
not park a tenant's whole queue for an hour on one peer's 421
(`connector-1134`, `connector-1142`). The waiting itself is `[?retry]`'s (I-4,
CK-8).

#### §3.17.4. The audit detail — `[smtp]`

One element, this kind's own, carried as the single child of `[outbound]` and
moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core fields are
the core's for every kind and are not restated.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='smtps://mx.example.test:465/partner.example'
       decision=:announced at='2026-09-14T11:04:11Z'
  [outbound gateway=order-mail verb=send-confirmation attempts=1 pages=1 tenant=tenant-17
    [smtp direction=outbound recipient-domains='partner.example' recipients=2
          reply=250 enhanced='2.0.0' queued=true
          outcome=:completed stream='order-mail']]]
```

| `[smtp]` carries | Why |
|---|---|
| `direction=` | `outbound`, and stated rather than inferred even though it is literally true here — a reader comparing this record with `kind=imap`'s must compare two aligned records and not two conventions |
| `recipient-domains=` | the distinct recipient DOMAINS, sorted and comma-joined, bounded by `max-rcpt=`. The organization the mail reached, never the person |
| `recipients=` | how many. The COUNT, never the addresses |
| `reply=`, `enhanced=` | the three-digit reply and its enhanced status. A fleet of deliveries that all ended at `550 5.1.1` is a wrong address list and one that all ended at `550 5.7.1` is a reputation problem; an estate that recorded only "failed" cannot tell them apart, and 1430-d refuses to flatten them into a generic option |
| `queued=` | whether the server answered a queue identifier. The identifier itself is the server's own and is carried on the journal record, not here |
| `outcome=` | `:completed`, `:deferred`, `:refused` or `:denied` — the four things that become of a delivery |
| `stream=` | the journal stream the acknowledgement landed on |

`subject=` is the **submission endpoint joined with the recipient domains**,
sorted, and **never a local part, never a `Subject` header and never a body**
(I-5, §3.9.4). Sorting is what makes the same delivery project the same subject
whatever order the recipients were declared in, and `max-rcpt=` is what keeps
the projection finite (`connector-1119`, `connector-1144`).

**Deliberately absent from `[smtp]`**: every message body and header, the
`Subject` above all; every address local part, the envelope sender's included;
every DSN text; and the password or token the submission carried (`CXER6311`
where one would be rendered). A sink that recorded what it sent would be a
second copy of the tenant's correspondence with none of the journal's retention
rules on it (`connector-1121`, `connector-1116`).

#### §3.17.5. Discovery — the `EHLO` answer, bounded

`describe` (§6.2) answers "what shape does this system have?" for a `kind=smtp`
gateway from the server's **`EHLO` answer** — `smtp.md` §2.2's `[smtp-caps]`,
the one description a submission server gives, and the same one §3.17.9's ingest
reads, through the same reader and the same §8 bounds.

An extension is a node, and the advertised `SIZE` is a bound a deployment may
lower and never raise (§4.6). A server answering `HELO`, which yields no
extensions at all, answers an **empty** `[schema]` and `describe` says so —
exactly as `redis` does for `kind=db` — rather than inventing a grammar from the
messages it happens to have accepted (`connector-1147`). An unreachable answer
is `CXER6315`; one over the node bound is `CXER6316`.

**Discovery never changes the grammar** (§3.6), for this kind as for every
other.

#### §3.17.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), and for this kind that means it declares an IDENTITY and never a server:

| Bound per `kind=smtp` gateway | What it is |
|---|---|
| **the submission URL** | the `smtps://host[:port]` the declared identity submits through. Sandbox and production differ and the feature document carries neither (I-2). Where the next hop goes is MX resolution and is the deployment's, never a value read out of a reply (§3.17.8 class 7) |
| `credential=` per gateway per tenant | a handle, §4.2, resolved at `AUTH` and existing for the session. Forty tenants through one submission account is forty bindings and one package (§4.1) |
| **the journal stream and the live consumer** | which stream the acknowledgements land on and which consumer reads it, at the gateway's declared `rung=` (§3.17.2, S-11, S-13) |
| **the connection envelope** | the `[?retry]` `max=`/`delay=`, the timeout and the breaker thresholds — the core's, the same for this kind (§2.3, §4.6) |
| **the bounds a deployment tightens** | §8's rows and §3.17.7's two, lowered and never raised (§4.6) |

A `url=` on the gateway ROW is an unknown attribute and refuses `CXER6300`; a
declared scheme with no binding is `CXER6309` at `open` and never at validate
(`connector-1117`).

#### §3.17.7. Bounds and capabilities, and the two escapes

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not raise
(§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=smtp` |
|---|---|
| items per page — 100 000 | RECIPIENTS per delivery, tightened by `max-rcpt=`; over it is `CXER6324` |
| response body bytes — 64 MiB | ONE MESSAGE's octets, tightened by `max-message-bytes=`; over it is `CXER6323`, measured before a byte is offered to the server |
| cursor length — 4 KiB | no cursor exists on this kind (§3.17.2) |
| pages per walk — `max-pages=` ≤ 10 000 | one, always |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.17.5's units |
| `Retry-After` honored — 5 minutes | the clamp over the declared `defer-wait=` (§3.17.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

**Two rows are this kind's own, beneath the ceiling**:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| `max-rcpt=` — recipients in one delivery | §8's item bound, and `smtp.md` §5.2's `max-rcpt` | `CXER6324`, refused BEFORE the transaction rather than discovered at a `452`. It is a blast radius as much as a bound (`connector-1132`) |
| `max-message-bytes=` — one message's octets | §8's payload ceiling, advertised as ESMTP `SIZE` | `CXER6323`. Enforced before transmission, which is the whole value of the `SIZE` extension (`smtp.md` §5.2, `connector-1131`) |

**Capabilities.** A `kind=smtp` gateway needs **`net`** — it dials — and the
core's: the `write` the audit record costs through `audit:emit`, the `write` the
journal append costs, the `read` the deployment binding and the token cache
cost, and the `clock` the budget window reads. A bare `--allow-net` does not
reach loopback or a private range (`net.md` §4.5), so a deployment submitting
through an internal relay scopes the grant to it (§11).

**Reach, and the CK-10 narrowing — this kind carries TWO escapes.** A
`kind=smtp` gateway names the **host and port of its submission URL**, and a
call resolving to another host is the HOST escape, `CXER6319`
(`connector-1124`, `connector-1136`). The SECOND escape is the **sender
identity**: a call whose `MAIL FROM` is not the gateway's declared
`envelope-from=` is `CXER6327`, because an identity is not a host (§3.9.5). That
puts this kind with `kind=sftp` and `kind=imap` as one carrying two escapes
rather than one, and here the second is the one an operator is audited on: mail
sent as an address the feature never declared is mail sent under the
deployment's own domain authentication (`connector-1135`).

#### §3.17.8. The attack classes

This kind's own, in the shape of §8's eight. The first three are the ones #1462
named with the decision.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A header injection in a recipient** — a forward-path carrying a CR or an LF reaches a CRLF-terminated command line, the one `Received:` header the server prepends and any DSN quoting it back: three sinks for one value | `CXER6311`; `smtp`'s `CXER5702` (`smtp.md` §5.4) | `connector-1130`, `connector-1114` |
| 2 | **A message over the bound** — discovered at a `552` rather than before transmission, it has already spent the connection, the handshake and the tenant's budget | `CXER6323`; `smtp`'s `CXER5711` | `connector-1131` |
| 3 | **A recipient list over the bound** — a delivery is one call and the recipients are what it reaches, so the item bound here is a blast radius | `CXER6324` | `connector-1132` |
| 4 | **A credential in a gateway row** — a submission password or an OAUTHBEARER token beside the sender it belongs to | `CXER6310` | `connector-1133`, `connector-1115` |
| 5 | **A 421 declaring an hour** — a peer that could park a tenant's whole queue by naming a wait the deployment happened to declare long | `CXER6307` with §3.3's 5-minute clamp | `connector-1134` |
| 6 | **An envelope sender the gateway never declared** — a call setting its own `MAIL FROM` sends as any address the process can name, under the deployment's own SPF and DKIM alignment | `CXER6327` | `connector-1135` |
| 7 | **A relay to a third host** — a hand-off carrying the credential, the envelope and the message onto a host the feature never named | `CXER6319` | `connector-1136`, `connector-1124` |
| 8 | **A bare `LF` in the body** — SMTP smuggling, which is two implementations disagreeing about which byte sequence ends a message | `smtp`'s `CXER5703`, re-raised unchanged | `connector-1137` |

The rate-limit window edges, the budget's two ledgers and the credential chain's
three refusals are graded through this adapter by the §10.1 harness instantiated
at `connector-1100 … 1124`, because they are the core's and a core invariant
that holds for a source and fails for a SINK is not an invariant.

#### §3.17.9. The ingest — an `EHLO` answer describes NO OPERATIONS

This kind's instance of §3.9.7 step 9 (RULED: 1430-g), and the **fourth** kind
that ruling's own words cover. **The input is the `EHLO` answer** — the same
`[smtp-caps]` §3.17.5 answers `describe` from, taken once at build time and held
as a fixture. The transform is pure: fixture in, canonical `[package]` out, no
network and no session.

| The answer states | becomes |
|---|---|
| the advertised `SIZE` | the `[limits]`' `max-message-bytes=` — a bound the server genuinely states, and the deployment may lower it further (§4.6) |
| that the server exists, speaking ESMTP | the `[gateway kind=smtp]` and its `[paginate style=delivery max-pages=1]` |
| `AUTH` and its mechanisms | the gateway's `auth=` NAME and an authoring note naming the handle the deployment must bind; never a value, and never a scheme outside §2.5's closed set — an unmappable one is an authoring TODO (I-5, §4.2) |
| `STARTTLS`, or its absence | **nothing — an authoring TODO naming `tls=`.** A posture guessed from the port a fixture happened to be taken on is exactly the guess §3.14.9 refuses for `kind=ftp`, and here it decides whether a credential crosses a cleartext link |
| which mail this connector should send | **nothing — an authoring TODO naming `envelope-from=` and the verbs.** An `EHLO` answer states what a server CAN do and nothing about what this connector SHOULD send |
| each verb's `effect=` and its summary | **nothing — an authoring TODO per verb** |
| the recipients | **nothing — an authoring TODO naming `max-rcpt=`** |
| the deferral wait | **nothing — an authoring TODO naming `defer-wait=`.** How long a peer wants to be left alone is an operational fact of that peer and no answer states it |
| idempotency | **nothing — an authoring TODO per act verb, always** (I-8, CK-4b). On a SINK it is the load-bearing one: it decides whether a retried delivery sends the mail twice |
| the server | **nothing in the package** — a gateway declares no origin (I-2, §4.6) |

**Refusals**, §6.3's, in this kind's terms: anything that is not an `EHLO`
answer this transform accepts is `CXER6317`; an extension name that cannot
become a package name is `CXER6318`; an answer over §8's bounds is `CXER6316`
(`connector-1149`).

**Re-ingestion is the version loop, never a runtime read** (CK-4).

Onboarding one mail sink therefore costs the declaration of §3.17.1 — with five
stated TODOs, `tls=` and the idempotency of each act verb among them — plus the
two defs of §13.2 and a deployment binding. What is still true is 1430-g's
promise: none of what the author writes is protocol or engine code.
---

### §3.18. `kind=bus` — a transport whose PAGE ARRIVES AND MUST THEN BE ACKNOWLEDGED (RULED: 1430-e, 1430-d, 1430-g)

**The eleventh adapter, and the first whose position exists in two places
at once.** A `kind=bus` gateway publishes to and consumes from a message
bus through [`cx-fabric`](../xap/fabric.md): that module's durable stream
IS a journal stream (§6), its `publish`, `subscribe`, `ack`, `emit` and
`read` verbs are the bytes, its consumer groups and store-persisted
cumulative offsets are §9's, its subscription vocabulary is `bus.md`
§2.2's reused verbatim (§7), and everything above them — the walk, the
classification, the budget, the credential chain, the record, the bounds —
is the core's, unchanged (I-13).

**`bus` is untouched.** [`bus.md`](../stdlib/bus.md)'s `cx-stdlib/bus` stays
synchronous, deterministic, ordered, single-owner and in-process, and
`fabric.md` §8 makes that a hard constraint: this section changes not one
sentence of that module, adds no delivery semantics to it, and the NAME
`kind=bus` is 1430-e's word for the transport rather than a second mode on
it. The two are siblings with honestly different promises, and a silent
delivery-guarantee change between them is the class the separation exists
to prevent.

**Three things a bus changes, and how the contract absorbs each.**

| The break | How §3.9 absorbs it |
|---|---|
| **A page is DELIVERED, not fetched, and the continuation is the STREAM SEQUENCE.** A broker pushes a batch the client did not shape; the position inside it is JetStream's sequence today and the journal stream's own `seq=` on an embedded fabric, which is the same number because a durable fabric stream is a journal stream | the pagination style is the **stream sequence** (§3.18.2). §2.2's four stop reasons are unchanged, the stream's own head is what ABSENT means here, and a sequence that goes BACKWARD is `:cycle` — a server replaying a position it already handed out |
| **The resume identity is the CONSUMER GROUP.** A sequence without one is a number that means nothing: the offset it names is stored per group (`fabric.md` §9), and two groups on one stream hold two independent positions | `group=` is declared on the gateway and is REQUIRED of a gateway that consumes (§3.18.1). It is what the record carries as the answer to "where did this connector get to" (§3.18.4) |
| **The acknowledgement is a THIRD fact beside the continuation and the offset.** `fabric`'s ack is cumulative — `[$fabric:ack $sub SEQ]` commits everything at or below `SEQ` (§19.3 item 5) — so WHEN it commits decides what a crash costs | `ack=` declares which of three, and nothing is silently promoted between planes (`fabric.md` §6): a gateway claiming a `rung=` its declared ack cannot deliver is `CXER6321`, exactly as for every other kind (§3.18.2, `connector-1243`) |

**The poison message is the attack this kind is written against.** Under a
cumulative ack one message that fails its fold on every delivery blocks the
group's tail **forever**, and the repair that looks obvious — deliver it
again — is the redelivery storm. `fabric.md` §9.1 already settles the
answer inside the platform's own shapes: a DLQ is an ordinary stream and
the policy is group state, `max-deliveries=` and `dlq=` come together or
not at all, and a conflicting redeclaration refuses `CXER4931`. This kind
declares that policy on the gateway and re-raises that code unchanged; the
message is dead-lettered and COUNTED, the head advances, and nothing is
retried past the bound (`connector-1230`, `connector-1231`).

**The NATS bridge is an integration EDGE, and the kit declares what it
hand-codes.** `tooling/cxfabric/nats-bridge.cx` is an ordinary edge client
on fabric's remote tier — a `SUB` per in-route, a `PUB` per out-route, and
the cumulative ack committed only after the server's `PONG`
([`../xap/fabric.md`](../xap/fabric.md) §14, §18) — and
[`deployment-topology.md`](deployment-topology.md) §3 names it as an
integration edge to a **non-CX party** rather than a seam between two CX
runtimes, so no seam row's `Carrier` column carries it. What this kind adds
is the DECLARATION of exactly the knobs that bridge spells in a
configuration document: its in-route `subject=` and `stream=` become the
gateway's `subject=` and the journal stream it lands on, its out-route
`group=` becomes `group=`, its `PONG` barrier becomes `ack=on-process`, and
its `token-env` becomes `auth=` naming a handle the deployment binds
(§3.18.6). That is 1430-g's promise read for a broker: onboarding one bus
connector costs a declaration, never protocol code.

**What this section does NOT change.** No core invariant of §3.9.2, no
sentence of §3.1–§3.6, and no verb of §6. **It adds NO code to the band** —
the `kind=soap`, `kind=stream`, `kind=imap` and `kind=smtp` precedent.
Every refusal below is the core's (`CXER6300 … CXER6330`) or `fabric`'s
(`CXER4920 … CXER4949`, and the consistency refusals `CXER4990` /
`CXER4991`), and the second set is **re-raised unchanged** rather than
re-coded here. Nothing is graded twice: `fabric`'s own cases are
`conformance/platform/fabric.cxd`.

#### §3.18.1. The declaration fragment

The core `[gateway]` element still carries six attributes and no more
(§2.1, 1430-d). `kind=bus` adds four and one child, validated by this
fragment and refused `CXER6300` naming the kind and the attribute:

| Added | Required | Value | Refusal |
|---|---|---|---|
| `subject=` / `queue=` | exactly one | the position this gateway publishes to and consumes from, spelled two ways: `subject=` is a PATTERN in the one vocabulary `bus.md` §2.2 owns and `fabric.md` §7 shares — a topic atom or a terminal-`.*` glob — and `queue=` names one durable destination. One gateway is ONE of them | `CXER6300` on neither and on both; `CXER6311` on a value carrying CR, LF or NUL (§3.18.8 class 6) |
| `group=` | yes, for a gateway that consumes | the consumer group, which is the RESUME IDENTITY: the offset is stored per group (`fabric.md` §9) and two groups on one stream are two independent positions. A consuming gateway without one re-reads the stream from its floor after every restart | `CXER6300` absent on a gateway carrying a `[paginate]` |
| `ack=` | yes | when the cumulative offset commits — `on-process`, `on-receive` or `none`. **Required, never defaulted**: every default here is a promise the deployment did not make (§3.18.2) | `CXER6300` absent or outside the closed three |
| `backend=` | no; default `nats` | the backend this kind executes, on the `kind=db` backend-registry precedent (1455-a). `nats` today; the registry paragraph below is where the others enter | `CXER6300` on a backend this build carries no adapter for |
| `[dead-letter]` (child) | no | `max-deliveries=` and `dlq=`, `fabric.md` §9.1's policy declared rather than passed in subscribe opts. The two come TOGETHER or not at all and the DLQ must differ from the source stream | `CXER4931` re-raised unchanged, for a half-declared or self-looping policy (`connector-1230`) |

```cx
[source
 [gateway name=order-events kind=bus auth=none rung=complete-ordered
   subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
   doc='the order event stream — an embedded fabric in one deployment and the bridge in another'
   [paginate style=sequence max-pages=500 size=256]
   [dead-letter max-deliveries=5 dlq='orders.dlq']
   [limits max-message-bytes=1048576 max-subjects=256]]]
```

**One gateway is ONE position.** A second subject pattern or a second queue
on the same broker is a second gateway, and a `[subjects]` list child is
refused `CXER6300` at validate — two positions reached through one row
would make the record's `subject=`, the budget's ledger key and `confine`'s
reference ambiguous in the same stroke, the reading §3.10.1 makes for a
route, §3.15.1 for a stream and §3.16.1 for a folder set.

**`auth=` is §2.5's closed set, unchanged.** An embedded fabric sends
nothing and declares `auth=none`; a served fabric's session is XSP-AUTH —
mutual, channel-bound and transcript-signed, re-proved on reconnect
([`deployment-topology.md`](deployment-topology.md) §3 rule 2) — which is
the CARRIER's proof and not a scheme this kind executes; a bridge or broker
wanting a token takes `bearer`, and the value is bound per tenant like
every other. A token, an nkey seed or an XSP seed written into a gateway
row is `CXER6310` at validate and again at `open` (`connector-1234`,
`connector-1215`).

**The backend registry — Kafka, AMQP and MQTT (RULED: 1430-d, the 1455-a
precedent).** `backend=` is an open, declared-by-adapter list exactly as
`kind=db`'s is (§3.8): a backend added to this kind is a backend this kind
executes with no change to the engine, and each one is **its own issue,
branch and spec paragraph when scheduled** — none is in v0.18. Each needs a
client CX does not have today, and the spec proposes one route per backend
as a **recommendation the owner decides when the backend is scheduled**,
not a decision taken here:

| Backend | The client route this spec proposes |
|---|---|
| Kafka | a fork C library — `librdkafka`, whose protocol, compression and consumer-group state machine are years of work CX would otherwise re-derive |
| AMQP | V over `net` — AMQP 0-9-1 is a compact binary framing over one TCP connection with no external dependency, the shape `sftp` and `ftp` already took |
| MQTT | V over `net` for the protocol, with TLS through the fork's mbedTLS as `http` uses it — MQTT's control packets are small enough that a C client would buy a dependency and no protocol |

#### §3.18.2. The pagination style — the STREAM SEQUENCE, and the ack above it

`kind=bus` registers exactly **one** style, and there are two positions in
this kind that must not be confused: the WITHIN-walk continuation and the
group's COMMITTED offset.

| `style=` | Required | Optional | The continuation |
|---|---|---|---|
| `sequence` | `size=` | — | the LAST SEQUENCE in the batch — the position the next batch starts above |

`size=` is the batch's message count, beneath §8's per-page item bound, and
`advance` is the current `[call]` with `from=` set to one above the
continuation; the SUBSCRIPTION is the `[link]` and is not re-established per
batch (§3.9.5's fourth break, `connector-1204`). A style this kind never
registered refuses `CXER6301` naming the kind and the style
(`connector-1205`), and a `style=sequence` with no `size=` refuses `CXER6301`
too, §2.2's code for an attribute set that does not match its style
(`connector-1248`).

**What ABSENT and EMPTY mean here.** §2.2's four stop reasons do not change
and are not restated; this kind's readings are:

- **ABSENT** — the batch's last sequence has reached the stream's HEAD. The
  stream states its own end, so there is nothing above it and the
  continuation is `()` (`connector-1200`).
- **EMPTY** — a batch in which the declared pattern matched nothing. A
  quiet stream is not a broken stream, and `bus.md` §0 already settles the
  principle for the in-process sibling: a publish matching zero subscribers
  is a PRESENT VALUE and not a fault. No err, and whatever was already
  walked is yielded (`connector-1201`).
- **`:cycle`** — a sequence already in `[seen]`, or one BELOW the walk's
  current position. **The sequence never goes backward**: a server handing
  back a position it already handed out is replaying, and a walk that took
  it would fold the same messages twice under a `rung=` promising
  `complete-ordered` (`connector-1241`, `connector-1202`).
- **`:max-pages`** bounds the batches of one walk. What is left behind is
  still on the stream, and the group's committed offset is what decides
  whether the next run reads it (I-6, `connector-1203`).

**The three ack modes, and what each promises.** `ack=` is a closed three
and each value is a different loss posture, declared rather than defaulted:

| `ack=` | The offset commits | What a crash costs | The honest rung |
|---|---|---|---|
| `on-process` | after the message has been folded and the journal append has committed | a REDELIVERY — the message is still owed and the group resumes where it was. This is `fabric.md` §9's own posture, deliver → process → commit | `complete-ordered` on the durable plane |
| `on-receive` | when the batch arrives | the BATCH — a crash between the commit and the fold loses it with no error anywhere | `snapshot-diff` at most; a gateway claiming more is `CXER6321` |
| `none` | never — nothing is committed | nothing is owed, because nothing is kept: this is the TRANSIENT plane, latest-wins per stream, no history and no replay (`fabric.md` §6) | `coalesced-rescan` — latest-wins IS coalescing; `complete-ordered` over it is `CXER6321` (`connector-1243`) |

Nothing is silently promoted or demoted between the planes, which is the
sentence `fabric.md` §6 makes and this kind inherits rather than restates.
`rung=` itself is [`live.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/live.md) §8's closed set, unchanged and never
extended here.

**The messages land in `journal` and are read through `live`.** One walked
message is one `journal:append`, on the CONNECTOR's stream and under the
gateway's declared `rung=` (§12, `composition.md` §2.1, rows S-11, S-13 and
S-40) — the same landing `kind=webhook` makes for a delivery, `kind=stream`
for an event and `kind=imap` for a message, and the kit invents no second
durability story and reads no other stream. **Publish is the verb** in the
other direction: an `effect=act` verb on a bus gateway publishes ONE message
and what comes back is `fabric`'s own receipt on the durable plane and
nothing at all on the transient one (`connector-1245`). A second message is
a second CALL, ordered by `flow` (S-1), and never a second page.

#### §3.18.3. The classification table

The adapter names which of its own failures map onto §3.3's closed set; it
adds no member, decides no wait, and sleeps nothing (§3.9.2, I-4). The
retryable rows are justified by **what is known not to have happened**.

| The failure | Classification | Why |
|---|---|---|
| **the connection or the session dropped mid-batch** — the bridge's own loud session end | `CXER6307`, **retryable** | the offset was not committed, so the batch is still owed and the group resumes exactly where it was. The bridge already reconnects with a backoff rather than dropping silently |
| **the journal append failed** | `CXER6307`, **retryable** | the append did not commit, so the message is still owed and the offset was not advanced past it |
| **`CXER4921`** — the handle is closed | **not retryable** | the `[link]` is gone; `open` is where a session is established, and re-asking a closed handle reproduces the same answer |
| **`CXER4922`** — an observe-only subscription asked to commit | **not retryable** | an `observe` grant is a wire tap with no offsets (`fabric.md` §7, §11). The binding is wrong, not the moment |
| **`CXER4923`** — an ack with no group | **not retryable** | without a group there is no committable offset. The declaration is wrong |
| **`CXER4931`** — a dead-letter policy half-declared, self-looping, or conflicting with a group sibling's | **not retryable** | group siblings never run divergent policies silently (`fabric.md` §9.1). The fix is a declaration, not a second attempt |
| **`CXER4920`** — a malformed handle, plane or argument | **not retryable** | the same call again is the same call |
| **`CXER4990` / `CXER4991`** — a consistency floor the plane cannot satisfy, or a pin below the retained floor | **not retryable** | refuse-to-lie: a subscription that cannot cover its declared floor will not cover it on a second try (`fabric.md` §7) |
| **a message over the bound** | `CXER6323`, **not retryable** | the payload bound under another name; the same message will be the same size next time |
| **a `fabric` code this kind does not classify** | **not retryable**, never "unknown" | §3.9.3 row 3, for every kind. The safe default is the one that spends nothing (`connector-1244`) |

**No `retry-after=` is written here.** Neither the fabric wire nor the NATS
client protocol carries a wait; §3.3's normalization and 5-minute clamp are
the core's and apply unchanged where the budget itself refuses. **A poison
message is not a classification at all** — it is the dead-letter policy of
§3.18.1, because the failure is the consumer's fold and not the transport's
(`connector-1230`).

**Request–reply is NOT this kind's.** `fabric.md` §12.1's
`respond`/`request`/`serve` are a CALL on the transient plane — never
journaled, never replayed, no offsets and no ack — and the bridge does not
carry NATS request-reply at all (`nats-bridge.cx`'s header states it). A
connector verb is a publish or a walk; a request-reply consumer calls
`fabric` directly, and this kit does not wrap it.

#### §3.18.4. The audit detail — `[bus]`

One element, this kind's own, carried as the single child of `[outbound]`
and moved verbatim by `audit` (§4.4, `audit.md` §2.3). The record's core
fields are the core's for every kind and are not restated.

```cx
[audit module=connector action=:outbound
       actor='service:orders-connector' authority='binding:orders/prod/tenant-17'
       subject='xsp://fabric.example.test:8450/cx.orders.*'
       decision=:announced at='2026-09-14T11:04:11Z'
  [outbound gateway=order-events verb=drain-orders attempts=1 pages=2 tenant=tenant-17
    [bus direction=inbound group='order-consumers'
         backend=nats ack=on-process from=41287 to=41412
         messages=126 redelivered=2 dead-lettered=1
         outcome=:completed stream='order-events']]]
```

| `[bus]` carries | Why |
|---|---|
| `direction=` | `inbound` on a walk and `outbound` on a publish, stated rather than inferred. `action=:outbound` and the `[outbound]` head are the CORE's words for every kind (§10.1's harness row 6 pins them), so the direction is the adapter's to carry — the reading §3.10.4, §3.15.4, §3.16.4 and §3.17.4 all make |
| `group=` | the consumer group, which is the position's identity. A sequence recorded without it is a number nobody can resume from |
| `backend=` | which broker answered. `nats` today; it is the attribute that stops one gateway name meaning two different systems across deployments |
| `ack=` | the mode this run committed under. Two deployments of one gateway at two ack modes have two different loss postures, and an operator who cannot read which one ran cannot answer what became of the messages |
| `from=`, `to=` | the sequence span this walk covered. It is what ties a run to the next one |
| `messages=`, `redelivered=`, `dead-lettered=` | how many were carried, how many of those the server re-sent (a message fabric delivered with `attempts=` above 1 — the count a §9.1 policy keeps, fabric.md §9.1), and how many reached `max-deliveries=` and went to the DLQ. The COUNTS, never the traffic — and the second and third are what make a redelivery storm visible before it is a budget refusal |
| `outcome=` | `:completed`, `:bounded`, `:refused` or `:dead-lettered` — the four things that become of a bus walk |
| `stream=` | the journal stream the messages landed on |

`subject=` on the RECORD is the **broker endpoint joined with the declared
subject or queue** — and never a message, never a sequence and never a
reply-to subject, which is a value the PRODUCER wrote (I-5, §3.9.4). This is
the same projection `http` makes when it strips a query string, `db` makes
when it answers a table name and `imap` makes when it answers the mailbox
(`connector-1219`).

**The record's own `subject=` is the ONE place the subject or queue is
stated, and `[bus]` carries no `subject=` at any depth** (RULED: BUS-1):
`audit.md` §3.5 refuses journal's reserved erasure vocabulary anywhere in a
`[detail]` (`CXER6205`), so the detail keeps the group, the ack mode and the
sequence span (`group=`, `ack=`, `from=`, `to=`) and the position rides on the
record (`connector-1246`, `connector-1219`, `connector-1220`).

**Deliberately absent from `[bus]`**: every message payload and header;
every reply-to subject and inbox; every message id; and the token, nkey seed
or XSP seed the session carried (`CXER6311` where one would be rendered). A
bus walk carries thousands of messages, so a record carrying one would be a
second copy of the tenant's traffic with none of the journal's retention
rules on it (`connector-1221`, `connector-1246`, `connector-1216`).

#### §3.18.5. Discovery — the stream and consumer info, bounded

`describe` (§6.2) answers "what shape does this system have?" for a
`kind=bus` gateway from the **stream and consumer info** — the subjects
bound to the stream, its head sequence and the declared group's committed
position, which is the one answer a broker actually gives about its own
shape, and the same answer §3.18.9's ingest's fixture is checked against.

Every §8 schema bound applies, counted in this kind's units: a subject is a
node, a subject token is a depth level, and the gateway's own
`max-subjects=` tightens the node bound beneath the ceiling. A
TRANSIENT-plane gateway (`ack=none`) has no stream and no offsets at all
(`fabric.md` §6) and answers an **empty** `[schema]`, and `describe` says
so — exactly as `redis` does for `kind=db` and a `HELO`-only server for
`kind=smtp` — rather than inventing a grammar from the messages it happens
to have seen (`connector-1247`). A message is not a schema. An unreachable
or unparseable answer is `CXER6315`; one over the depth or node bound is
`CXER6316` (`connector-1237`).

**Discovery never changes the grammar** (§3.6), for this kind as for every
other.

#### §3.18.6. The binding fields

§4.6's row for this kind. A gateway declares no endpoint whatever its kind
(§2.1), and for this kind that means it declares a SUBJECT and never a
broker:

| Bound per `kind=bus` gateway | What it is |
|---|---|
| **the fabric or bridge endpoint** | the `mem://`/`file://` URL of an EMBEDDED fabric, the `xsp://host[:port]` of a SERVED one, or the bridge a deployment binds instead — the three shapes [`deployment-topology.md`](deployment-topology.md) §2.1 already writes for this gateway. Sandbox and production differ and the feature document carries neither (I-2). `open-link` receives this row and stores the `[link]` — the fabric handle and its subscription — opaquely (§3.9.4). The bridge is an **integration edge to a non-CX party** and never a CX-to-CX seam (§3 there, COMP-2) |
| `credential=` per gateway per tenant | a handle, §4.2, resolved at attach and existing for the session; for a served fabric the credential names the XSP session's Ed25519 seed (bytes or 64 hex digits), resolved through the seam at open-link and consumed by fabric's proof as a `[?secret]` (fabric.md §15), and the gateway row's `xsp-did=` names the DID it proves as — a credential with no `xsp-did=` refuses at open-link; no credential is an anonymous session (RULED: STREAM-1; cx-private#1684). Forty tenants against one broker is forty bindings and one package (§4.1) |
| **the journal stream and the live consumer** | which stream the messages land on and which consumer reads it, at the gateway's declared `rung=` (§3.18.2, S-11, S-13) |
| **the connection envelope** | the `[?retry]` `max=`/`delay=`, the timeout and the breaker thresholds — the core's, the same for this kind (§2.3, §4.6) |
| **the bounds a deployment tightens** | §8's rows and §3.18.7's two, lowered and never raised (§4.6) |

A `url=` on the gateway ROW is an unknown attribute and refuses `CXER6300`;
a declared scheme with no binding is `CXER6309` at `open` and never at
validate, because a deployment that boots and then fails on the first drain
has failed in the wrong place (`connector-1217`).

Over a SERVED fabric, a walk through a consumer group keeps ONE subscription
(cx-platform-connector#47, RULING (OPERATOR) CONN-1, 12-07). Its first page
opens the fabric link and subscribes the group with no `from=`, because the
group's committed offset is the resume point (xsp.md §5.3), and with `window=`
the page's size; it holds both in the handle's slot for the gateway, as
§3.8.1's `session` holds a `kind=db` link, and every page pulls on them. Page
N's commit rides page N+1's call as an ack on that kept subscription, followed
by one poll turn the daemon answers after the pass the ack freed; the walk's
last, empty pull commits the last processed page. The walk then releases —
the subscription closed, the link closed — on every exit path. A consumer that
dies, a callback's err and the page bound all end the walk without the commit,
so the group's next subscriber is redelivered the uncommitted page; §9.1 counts
one delivery attempt per consumer life and never one on a message the walk
processed. `ack=on-receive` takes the same kept subscription, and a single
`run` of a drain is a walk of one page. The embedded tier's path is unchanged.

#### §3.18.7. Bounds and capabilities, and the two escapes

**Bounds.** Every §8 row is a ceiling this adapter may lower and may not
raise (§3.9.6). Read in this kind's units:

| §8's row | Read for `kind=bus` |
|---|---|
| items per page — 100 000 | MESSAGES per batch, tightened by `size=`; over it is `CXER6324` |
| response body bytes — 64 MiB | ONE MESSAGE's octets, tightened by `max-message-bytes=`; over it is `CXER6323`, measured before the payload is decoded |
| cursor length — 4 KiB | the SEQUENCE's rendering; over it is `CXER6304` |
| pages per walk — `max-pages=` ≤ 10 000 | batches per walk, unchanged |
| `[seen]` retention | unchanged — the walk's `max-pages=` |
| the schema bounds | §3.18.5's units |
| `Retry-After` honored — 5 minutes | the budget's own; neither wire carries one (§3.18.3) |
| the two `Link` rows and the `Link` `CXER6305` | `http`'s; they do not apply here (§3.9.8) |

**Two rows are this kind's own, beneath the ceiling**:

| This kind's bound | Ceiling | Refusal |
|---|---|---|
| `max-message-bytes=` — one message's octets | §8's payload ceiling | `CXER6323`, refused locally rather than discovered mid-drain, because a batch whose one oversized message is found half-way has already spent the delivery and left the offset where it cannot advance (`connector-1236`) |
| `max-subjects=` — subjects the discovery and the ingest read | §8's node bound | `CXER6316`. A server is free to bind a hundred thousand subjects to one stream (`connector-1237`) |

`max-deliveries=` is a bound of a different kind and is named here for the
reader who looks for it: it is not a §8 row but the **dead-letter policy**
of §3.18.1, `fabric.md` §9.1's, and it is what bounds one message's share of
a redelivery storm before the budget bounds the window's.

**Capabilities.** A `kind=bus` gateway's needs depend on the PLANE the
deployment binds, the `kind=db` reading: an EMBEDDED fabric opens no socket
and needs the underlying journal and store's `read`/`write` and **not**
`net`; a SERVED fabric or a bridge dials and needs **`net`**. Both need the
core's: the `write` the audit record costs through `audit:emit`, the `write`
the journal append costs, the `read` the deployment binding and the token
cache cost, and the `clock` the budget window reads. A bare `--allow-net`
does not reach loopback or a private range (`net.md` §4.5), so a deployment
pointing a connector at an internal broker scopes the grant to it (§11).

**Reach, and the CK-10 narrowing — this kind carries TWO escapes.** §4.5's
arithmetic is over what a deployment's gateway bindings NAME as reach. A
served-fabric or bridge gateway names the **host and port of its endpoint**,
exactly as `kind=http` and `kind=stream` do, and a call resolving to another
host is the HOST escape, `CXER6319` (`connector-1224`); an embedded one
names nothing at all, exactly as a file-backed `kind=db` does. The SECOND
escape is the **subject**: a call addressing a subject or queue outside the
declared one is `CXER6327`, because a subject is not a host and §3.9.5 gives
a kind whose escape is not a host escape its own refusal in this band
(`connector-1232`). **The ack is confined by the same refusal**: a call
committing through a sequence the walk never received would advance the
group's offset past messages nobody read, so `confine` refuses it
`CXER6327` — an offset is no more a host than a subject. Re-acking at or
below the committed offset is idempotent and is not refused, because a
cumulative commit that could not be repeated would make every retry a second
defect (`connector-1233`).

The received high-water mark is the highest sequence the batch DELIVERED,
and an `ack=on-process` walk commits through the sequence it took on its next
pull: a continuation claiming a sequence above what the batch delivered is
therefore a commit over messages nobody read and refuses `CXER6327` at the
walk's `confine` (`connector-1233`). A verb may narrow the declared position
with a `subject` or `queue` field in its intent — a publish needs a concrete
subject beneath a pattern — and one outside the declared position refuses
`CXER6327` at plan (`connector-1232`). A served fabric that answers a batch
naming another host to continue on, `next-endpoint=`, is the host escape
`CXER6319` (`connector-1224`).

That puts this kind with `kind=sftp`, `kind=imap` and `kind=smtp` as one
carrying more than one escape — and here the second is the one that matters
operationally, because a connector declared over `cx.orders.*` that could
subscribe to `cx.payroll.*` is a connector reading traffic it was never
reviewed for.

#### §3.18.8. The attack classes

This kind's own, in the shape of §8's eight. The first four are the four
#1463 named with the decision.

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A poison message** — one that fails its fold on every delivery blocks the group's tail forever under a cumulative ack, and retrying it is the storm of class 2 | dead-lettered and COUNTED at `max-deliveries=`; `CXER4931` re-raised for a half-declared or self-looping policy | `connector-1230` |
| 2 | **A redelivery storm** — a server re-sending an uncommitted tail faster than the consumer folds it | bounded twice: `max-deliveries=` per message, and the budget's two ledgers per window, `CXER6307` naming which | `connector-1231` |
| 3 | **A subject the feature did not declare** — a broker's namespace is the vendor's and is wider than any one gateway's declaration, so an undeclared subject reaches traffic nobody reviewed | `CXER6327`, at PLAN — after a subscription the messages have already arrived | `connector-1232` |
| 4 | **An ack for a sequence never received** — a cumulative commit past the walk's high-water mark advances the group's offset over messages nobody read, and they are gone with no error anywhere | `CXER6327` from `confine` | `connector-1233` |
| 5 | **A credential in a gateway row** — a broker token, an nkey seed or an XSP seed beside the subject it belongs to, this kind's shape of §8 class 2 | `CXER6310` | `connector-1234`, `connector-1215` |
| 6 | **CR or LF in a subject** — the NATS client protocol is a CRLF-terminated line protocol, so a subject carrying a newline forges a second command outright | `CXER6311` | `connector-1235`, `connector-1214` |
| 7 | **A message over the bound** — refused locally rather than discovered mid-drain, where it has already spent the delivery | `CXER6323` | `connector-1236` |
| 8 | **Stream info over the discovery bound** — a hundred thousand subjects bound to one stream, this kind's shape of the schema bomb | `CXER6316` | `connector-1237` |

The rate-limit window edges, the budget's two ledgers and the credential
chain's three refusals are graded through this adapter by the §10.1 harness
instantiated at `connector-1200 … 1224`, because they are the core's and a
core invariant that holds for a request and fails for a delivery nobody
asked for is not an invariant.

#### §3.18.9. The ingest — an AsyncAPI document names CHANNELS, not positions

This kind's instance of §3.9.7 step 9 (RULED: 1430-g). **The input is an
AsyncAPI document** — the same reader `kind=webhook` and `kind=stream`
already use (§3.10.9, §3.15.9), which is stated here rather than duplicated:
one reader, three kinds, and the third instance therefore costs a table and
not a transform. The transform is pure: fixture in, canonical `[package]`
out, no network and no subscription.

| The document states | becomes |
|---|---|
| a channel and its address | the `[gateway kind=bus subject=<the address>]` and a `[paginate style=sequence max-pages=… size=…]` at the spec'd defaults |
| a message on that channel | a `[noun]` named from the message, with one `[field]` per property |
| a property's type and requiredness | the field's type through the carrier mapping and its optionality; a type the mapping does not carry becomes an authoring TODO naming the property and never a guess |
| a security scheme | the gateway's `auth=` NAME and an authoring note naming the handle the deployment must bind; never a value, and never a scheme outside §2.5's closed set — an unmappable one is an authoring TODO (I-5, §4.2) |
| a server's URL | **nothing in the package** — an authoring note naming the sandbox and production candidates. The endpoint is the deployment's (I-2, §4.6) |
| which consumer group reads this channel | **nothing — an authoring TODO naming `group=`.** A channel is a producer's fact and a group is a CONSUMER's, and a group guessed from a document is a position two deployments would silently share |
| when the offset should commit | **nothing — an authoring TODO naming `ack=`,** and the load-bearing one: the guess a transform would make decides whether a crash redelivers a message or loses it |
| what to do with a message that will not fold | **nothing — an authoring TODO naming `[dead-letter]`.** How many attempts a message is worth and where it goes afterwards are operational facts of the deployment, and no document states them |
| idempotency | **nothing — an authoring TODO per act verb, always** (I-8, CK-4b). On a bus it decides whether a redelivered message is folded twice |

**Refusals**, §6.3's, in this kind's terms: a document that is not an
AsyncAPI document this transform accepts, or one over the operation bound,
is `CXER6317`; a channel, message or property whose name cannot become a
noun or field name, or whose name collides with another's, is `CXER6318`; a
document over §8's schema bounds is `CXER6316` (`connector-1249`,
`connector-1237`).

**Re-ingestion is the version loop, never a runtime read** (CK-4). A vendor
adds a channel; the author re-ingests, re-publishes, re-pins, and the estate
crosses the version with `migrate` and the fleet preflight.

Onboarding one bus connector therefore costs the declaration of §3.18.1 —
with four stated TODOs, `ack=` and the idempotency of each act verb among
them — plus the two defs of §13.2 and a deployment binding. What is still
true is 1430-g's promise: none of what the author writes is protocol or
engine code, and none of it is the bridge's.


## §4. The enterprise model

### §4.1. Who operates a connector

A connector is operated by a **deployment**, on behalf of a **tenant**. The
deployment owns the bindings; the tenant owns the credential and the budget; the
feature owns neither. Concretely, for one `acme` connector serving forty
tenants: one sealed package, one pinned version, forty credential bindings,
forty budgets, forty token caches, one audit stream, one set of gateway rows.

This is the ordinary XAP deployment model and the kit adds nothing to it —
which is the point of I-1. An operator who can run a feature can run a connector.

### §4.2. Credential custody

A credential is named in the feature (a scheme and a handle) and bound in the
deployment (`[runtime]`/`[config]`, distribution spec §6.3.1). The chain is:

1. The feature declares `auth=client-credentials` on a gateway. That is a
   CAPABILITY need, and the manifest's `needs [gateways kind=http]` is the
   install-time consent for it.
2. The deployment binds a handle to it. The handle names where the value lives;
   the value is not in the deployment document either.
3. At the effect point the handle is resolved, the scheme is applied, and the
   value exists for the duration of one request. The resolution is
   `cx-platform/secrets`' one resolve seam ([`secrets.md`](https://github.com/cx-home/cx-platform-secrets/blob/main/spec/03-approved/platform/secrets.md) §3,
   RULED: SEC-1): an `authz check` on `secrets:resolve <handle>` for this module,
   answering a `secret`-typed value alive for this one request and writing a
   `[secret-resolved]` audit record that never carries the value.

**Three refusals hold the chain**: a value in a feature document or a gateway
row is `CXER6310` (at validate, and again at open — two processes, two checks);
a gateway declaring a scheme with no binding is `CXER6309` at open, never at
first call, because a deployment that boots and then fails on the first customer
request has failed in the wrong place; and a resolved value that would be
rendered into a URL, a log line or an audit record is `CXER6311`.

**The named landing (§1.3) has landed.** The handle itself is a capability: resolving
it is an effect the PEP sees (#728 component 6), because the resolution is
`cx-platform/secrets`' seam (RULED: SEC-1). `open` boots the deployment's keystore
from its `[runtime [secrets [provider …]]]` rows and `[authz]` grants and resolves
every bound handle once — so an unresolvable one refuses at boot with the seam's
own code (`CXER7000`–`CXER7003`) — and each effect point resolves again for its one
request, the value handed to that operation and declassified there for the wire
(`secrets-015`; the crm-rest scenario proves it end to end).

### §4.3. Per-tenant rate-limit budgets

Two limits, never conflated:

- The **vendor's** limit is a property of the gateway and applies across every
  tenant of that connector in that deployment. Its `[?rate-limit] name=` key is
  `<feature>/<gateway>`.
- The **tenant's** budget is a property of the binding and applies to that
  tenant alone. Its key is `<feature>/<gateway>/<tenant>`.

A call must pass both. Without the vendor-level limit, forty well-behaved
tenants collectively exceed the vendor's ceiling and the connector is throttled
for all of them; without the tenant-level budget, one tenant's backfill starves
thirty-nine. §3.4's arithmetic is the same for both; only the ledger differs.

**Under one host per tenant the vendor's window is the host process's (RULED:
BUDGET-1, KIT4-2):** each tenant's host spends the gateway's `[budget max=]`
of its own, so two tenant hosts against one vendor may send twice it in one
window, and a budget shared across hosts needs a store the hosts share and is
a later design (`connector-354`; the two vendor-window hosts of
`reference/connectors/crm-rest/scenario/`).

The refusal is `CXER6307` carrying `retry-after=` and, in its detail, WHICH of
the two windows refused. An operator who cannot tell "the vendor is throttling
us" from "this tenant is over budget" will make the wrong change.

### §4.4. What the audit sink records for every outbound call

One `audit` record per outbound call — per CALL, not per attempt, with the
attempt count carried — emitted on the success path, the refusal path and the
failure path alike:

```cx
[audit module=connector action=:outbound
       actor='service:acme-connector' authority='binding:acme/prod/tenant-17'
       subject='https://api.example.test/v3/contacts'
       decision=:announced at='2026-09-13T10:04:11Z'
  [outbound gateway=acme-api verb=list-contacts method=GET status=200
            attempts=1 pages=3 tenant=tenant-17 bytes=41062]]
```

Normative content:

- `module=connector`, `action=:outbound`, and the closed-five `decision=` per
  `audit.md` §2.2 (`:announced` for a completed call, `:refused` for one the
  budget, the narrowing or a validation refused, `:denied` for a capability
  refusal).
- `subject=` is the request's **scheme, host and path**, with the query string
  and every header REMOVED. A query string is where API keys and customer
  identifiers live; an audit record that carried them would be the leak the
  record exists to detect (I-5).
- The `[outbound]` detail is this module's own vocabulary, moved verbatim by
  `audit` and never parsed by it (`audit.md` §2.3): gateway, verb, method,
  status, attempt count, page count, tenant, response bytes, and — where they
  occurred — the `retry-after` clamp of §3.3 and the `CXER6306` note.
- A walk is ONE call: `walk` and `walk-each` (§3.2) each write one record per
  call, at its end — after the last page, the bound or cycle stop, a failed
  page, or (`walk-each`) the callback's `[err]` — with the page count, bytes,
  attempts and (kind=db) rows of the pages it requested.
- A paced call (§3.4) adds `paced=<n>` (the windows it waited out),
  `waited=<duration>` (their sum) and (cx-platform-connector#96)
  `guard=<duration>` (the `g` it ended with, so a reader can tell a wait on a
  window full to `per + g` from over-pacing) to its `[outbound]` detail, only when n > 0:
  the record of a call that did not wait — with no `pace`, or with a `pace`
  whose window was never spent — is byte for byte the record above
  (RULED: SPEC-1 (5)).
- The record carries **no body**, in either direction. A connector's payloads are
  the vendor's and the tenant's data; the audit stream is not a copy of them.
- The records may be **flushed in groups** (RULED: AUDIT-FLUSH (a)). Their
  durability is the sink journal's, and the deployment that opens and binds the
  sink chooses it — the connector chooses none: a sink opened at `durability:
  "background"` with a `flush-interval-ms` (`journal.md` §3.1, `store.md` §10.1)
  reaches the device in groups, at most that interval apart and at the
  journal's close, rather than once per record. A process crash loses no
  acknowledged record; a power loss loses at most the last interval of
  **audit** records, never a payload, a watermark or a commit: those keep their
  own durability.

`audit:require` (`audit.md` §5.1) is called at `open`: a deployment that runs
connectors with no audit sink bound refuses at BOOT, not at first call.

### §4.5. Failure isolation between connectors — the narrowing (RULED: CK-10)

The deployment host computes, per feature, at boot and again on re-pin:

> denied = (every host bound to any feature's gateways) − (the hosts bound to
> THIS feature's gateways)

and wraps every invocation of that feature's `apply` and ingest in
`[?with-caps [deny net <host>] … ]`. A connector reaching another connector's
host refuses `CXER0271` naming the host; one reaching a host bound to no feature
is refused by the process grant, which stays the union. Nothing new is granted:
the manifest says what a feature OPENS, the deployment says where, and the
narrowing is arithmetic over those two facts.

**State on this tree (grep, 2026-09-13).** The resource form
`[?with-caps [deny net "host:port"]]` is grammar `[167]`, and the evaluator now
PAIRS the resource with its clause (`vcx/code/eval.v`, the `deny-resource`
labeled slot; #1332 CLOSED). `security.md` §3 has been trued to match: it now
describes the scoped deny as live — matched by the grant scope's own rule,
refused before name resolution and again on each resolved address. The
distribution spec §6.3 step 4 says the same now (#1437, RULED: 1437-a): the
scoped deny IS the isolation between co-tenant features, so a deployment in
which more than one feature binds a `net` gateway boots on that narrowing
alone — there is no `[runtime [co-hosted true]]` opt-in and no boot refusal for
co-tenancy. What this document states is the requirement the narrowing meets:
one feature never reaches another's host, refused by name (`CXER0271`) and again
by resolved address.

### §4.6. The deployment binding — sandbox, production, and per-tenant

The binding is deployment data and carries exactly:

| Bound | Why it is here and not in the feature |
|---|---|
| **per kind: the gateway's WHERE** — `base-url=` for `kind=http` and `kind=soap`; a **backend handle** for `kind=db` (`db_access.md` §3's `[sql-db]`, never a DSN written out); a **host plus a known-hosts handle** for `kind=sftp`; and for an operator's own kind, whatever its adapter declared in §3.9.3 row 7 | every kind has a "where", no kind's "where" is portable between deployments, and a feature document carrying one could not be installed twice (I-2, §3.9.5). The adapter names the fields; the deployment fills them; the core reads neither |
| `base-url=` per gateway (`kind=http`) | sandbox and production are one package, two deployments (I-2) |
| `credential=` per gateway per tenant | a handle; §4.2 |
| `budget` per gateway, and per gateway per tenant | §4.3 |
| the retry envelope: `max`, `delay`, `backoff`, `jitter` | §2.3 — a vendor's tolerance is an operational fact, not a grammar one |
| `timeout`, `circuit-breaker` thresholds | same |
| the token `skew` | §3.5 |
| the bounds of §8, where a deployment tightens them | a ceiling may be lowered by a deployment, never raised |

`bind` (§6.3b) writes this document's shape for a package and an environment,
every value a `:todo` `open` refuses until it is filled.

A deployment may TIGHTEN any bound in §8 and may not loosen one: the spec'd
value is the ceiling. An attempt to raise one refuses `CXER6300` at open, naming
the bound.

A binding is a `[deployment]` document spelled as follows; `reference/` examples
carry one per environment (RULED: 1466-a).

```cx
[deployment name=crm-rest-sandbox
 [runtime
  [journal url='file://./var/sandbox/acts' stream=acts]
  [connectors
   [connector feature=crm-rest
     [gateway name=crm-api base-url='http://127.0.0.1:8801'
       [retry max=4 delay=250ms backoff=exponential jitter=full]
       [timeout per-attempt=10s]
       [circuit-breaker failures=5 reset=30s]
       [token skew=60s]
       [budget max=600 per=1m]
       [bounds max-pages=20]]
     [gateway name=crm-events base-url='http://127.0.0.1:8801']
     [tenant name=tenant-north
       [credential gateway=crm-api handle='handle:crm/sandbox/north-client']
       [credential gateway=crm-events handle='handle:crm/sandbox/north-bearer']
       [budget gateway=crm-api max=120 per=1m]]]]]]
```

### §4.7. The rows that grade "enterprise-usable"

An enterprise reviewer reads for these eight, and each has a section and a case
family:

| # | The question | Answered in | Graded by |
|---|---|---|---|
| 1 | Can a credential leak into a document, a URL or a log? | I-5, §4.2, §4.4 | `connector-0xx` custody + injection families |
| 2 | Can one tenant's traffic starve another's? | §3.4, §4.3 | budget family |
| 3 | Can one connector reach another's system? | §4.5 | narrowing family (and CK-10's own gate) |
| 4 | Is every outbound call recorded, with who asked and under whose authority? | §4.4 | audit family |
| 5 | Can a vendor's response make this host do something? | I-7, §3.2, §3.6, §8 | the attack corpus |
| 6 | Can a walk run forever, or silently truncate? | I-6, §2.2 | walk-bound + cycle families |
| 7 | Can a retry storm be ordered by the remote system? | §3.3 | `Retry-After` abuse family |
| 8 | Can an operator tell which of the failure modes happened? | §9, §4.3, §4.4 | the error-code families |

---

## §5. The agent model

### §5.1. An agent drives a connector through its verbs, as tool descriptors

A connector's verbs are grammar verbs of a feature, so they project into the one
tool-descriptor model exactly as any feature's do (`x/tools.md` §2–§3, RULED:
1352-c/d/e): `name` is the qualified verb, `description` is the verb's
`[summary]` and is REQUIRED — a connector verb without one fails the projection
loudly rather than reaching an agent undescribed — `input-schema` comes from the
`[intent]` slots through the feature's `[types]` aliases, `read-only` is
`effect = observe`, and `[meta][feature]` names the connector. This module does
not perform that projection — `x/tools` does — but it REFUSES the declaration
that would break it: `validate` reports `CXER6325` on a verb with no
`[summary]`, so an undescribed connector verb is caught where a connector author
is looking rather than in an agent's tool list.

An agent therefore sees "list the contacts in the CRM" as a tool with a schema,
and never sees a gateway, a cursor, a token or a `Retry-After`. That is the
division this kit exists to produce: the agent decides WHAT, the engine handles
HOW, and the HOW is not a prompt.

### §5.2. Schema discovery, from an agent's side

Where a deployment has run `describe` (§3.6), the discovered schema's per-tenant
fields are available to the agent-facing description as data — a tool whose
input schema reflects the custom fields THIS tenant actually has. The projection
is still pure and still derived at list time: discovery writes into the
deployment's data, the projection reads the feature and that data, and no
materialized descriptor file exists to drift.

### §5.3. What an agent may not do

- **Emit a verb it has no grant for.** Enforcement is the PEP's and the effect
  point's (`CXER0271`), never the descriptor's: every annotation an agent client
  sees is a HINT (the one-way lossy-downward rule).
- **Reach a host the deployment did not bind.** §4.5.
- **Cause a credential to be rendered.** I-5 holds regardless of who asked.
- **Raise a bound.** §4.6 — an agent operates inside the deployment's ceilings
  and cannot argue with them.
- **Write its own audit record.** `audit.md` §4.4; the record of what an agent
  did through a connector is written by this module, not by the agent.

### §5.4. The idempotency claim rests on a person (RULED: CK-4b)

`[verb idempotent=]` is what authorizes a retry of a remote call, and it is
never inferred — not from the HTTP method, not by the ingester, not by an agent.
A PUT that allocates, charges or increments is ordinary, and a kit that inferred
idempotency from RFC 9110 would re-POST a charge because a specification and an
endpoint disagreed. The attribute is set by a person who read the vendor's
documentation, and until they do, `attempts=` refuses on that verb and this
module retries nothing but the classes §3.3 marks retryable — which are safe
because they are the ones the server said it did not process.

---

## §6. The public function surface

Nineteen verbs: thirteen Ring 1 and pure, six in the platform group — plus the defaults a code entry delegates to (`apply`, `readout`, and the pure `observes` and `listed`, §13.2). The split is the corpus's
foundation — every decision this kit makes is in the pure half, so the corpus
grades decisions rather than sockets (the `smtp`/`imap` shape of #1085, where the
state machine is a pure fold and only the dialer is in the platform group).

### §6.1. Ring 1 — the pure half: no socket, no clock, no capability

```cx
[?def plan         scope=public pure [returns element] ($gateway::element $verb::element $binding::element $intent::element) ...]
[?def paginate-of  scope=public pure [returns any]     ($gateway::element $verb::element) ...]
[?def walk-begin   scope=public pure [returns element] ($paginate::element $request::element) ...]
[?def walk-step    scope=public pure [returns element] ($paginate::element $state::element $response::element) ...]
[?def classify     scope=public pure [returns any]     ($response::element $now::datetime $opts::map {}) ...]
[?def sign         scope=public pure [returns element] ($request::element $scheme::string $key::bytes $now::datetime) ...]
[?def budget       scope=public pure [returns element] ($limits::element $ledger::element $now::datetime) ...]
[?def token-fresh  scope=public pure [returns bool]    ($tokens::element $now::datetime $skew::duration) ...]
[?def schema-of    scope=public pure [returns element] ($response::element $opts::map {}) ...]
[?def audit-record scope=public pure [returns element] ($request::element $outcome $facts::map) ...]
[?def validate     scope=public pure [returns element] ($source::element) ...]
[?def ingest       scope=public pure [returns element] ($openapi::element $opts::map {}) ...]
[?def ingest-diff  scope=public pure [returns element] ($pinned::element $fresh::element $opts::map {}) ...]
[?def bind         scope=public pure [returns element] ($package::element $env::string $opts::map {}) ...]
[?def mock-answer  scope=public pure [returns element] ($mock::element $request::element) ...]
```

Six of the thirteen **dispatch by the gateway's `kind=`** — `plan`, `walk-step`,
`classify`, `schema-of`, `audit-record` and `validate` call the adapter's hooks
(§3.9.4) and own the decision AROUND them; the other seven — `paginate-of`,
`walk-begin`, `budget`, `token-fresh`, `sign`, `ingest` and `ingest-diff` (§6.3)
— are the same function for every kind. The signatures below are `kind=http`'s reading of the
first six; §3.9 is the general one, and a kind changes what a `[request]` or a
`[response]` IS without changing a signature.

- **`plan`** — the `[request]` for one verb — for `kind=http`; for another kind,
  that kind's opaque `[call]` (§3.9.1), built by its `plan-call` hook. Method,
  URL (base from `$binding`,
  path template from the verb, query through `url:query-encode`), headers, body.
  `$intent` is the committed act in its one canonical form,
  `[do 'acme/list-contacts' [updated-since '…']]` (RULED: #1260 CA-1) — a field
  reads as a child, `$intent/updated-since`, never through a re-shaped copy, so
  this kit introduces no second argument form. The auth scheme contributes
  `[auth scheme= handle=]` and never a value.
- **`paginate-of`** — the EFFECTIVE `[paginate]` for one verb: the verb's own
  child where it carries one, otherwise the gateway's, otherwise `()` — the
  absence channel, because a verb with no pagination anywhere is an ordinary
  single-request verb and not an error (CK-9's override rule, resolved in one
  place so three callers cannot resolve it three ways).
- **`walk-begin`** — the initial `[walk-state]` for a `[paginate]` and a first
  request; refuses `CXER6301` on a declaration that does not validate.
- **`walk-step`** — §3.2's whole decision: `[walk-step action=:continue
  [request …]]` or `[walk-step action=:stop reason=…]`, plus the refusals of
  I-7. **A stop that carries an err carries it as a CHILD** — `[walk-step
  action=:stop reason=:cycle [err code=cx-err:CXER6303 …]]` — and the platform-group
  `walk` moves that child onto the failure channel after the last page. The err
  is therefore decided purely and graded without a socket, which is the whole
  reason the decision lives here; a refusal of I-7 (`CXER6311`, `CXER6319`,
  `CXER6304`, `CXER6305`, `CXER6324`) is returned as an err VALUE from
  `walk-step` itself, because there is no page to yield alongside it.
- **`classify`** — §3.3's table. `$now` is an argument because an HTTP-date
  `Retry-After` is relative to it and this module reads no clock. `$opts.bounds`
  is the deployment's tightening of §8 for this response: a body over the byte
  bound is `CXER6323` HERE, before anything decodes it.
- **`sign`** — §2.6. Pure over bytes; the key is the caller's.
- **`budget`** — §3.4: `[budget allow=true]` or
  `[budget allow=false retry-after=DURATION scope=vendor|tenant]`.
- **`token-fresh`** — §3.5 step 2, decided purely: given a cached `[tokens]`,
  `$now` and the deployment's skew, is this token still usable? Only the MINTING
  is in the platform group, so a cadence bug is a fixture rather than a production incident.
- **`schema-of`** — the pure half of `describe` (§3.6): a `[response]` carrying a
  schema document in, a `[schema]` element out, with every bound of §8 enforced
  here rather than at the socket. `describe` is `run` plus this function, which
  is why a schema bomb is graded with no network.
- **`audit-record`** — the `[audit]` record for one outbound call (§4.4): the
  `subject=` with its query stripped, the `decision=` derived from the outcome
  (`:announced` for a call that was made, `:refused` for one this module
  refused, `:denied` for a capability refusal), and the `[outbound]` detail from
  `$facts`. `$outcome` is the `[response]` or the `[err …]` the call produced.
  Pure, so an operator's guarantee that a credential never reaches the record is
  a fixture and not a review.
- **`validate`** — a `[source]` stack, a `[gateway]` row or a whole `[feature]`
  document in; `[findings [finding code= where= …]…]` out. It REPORTS and never
  refuses — the checker's answer is data an author or a gate reads; the refusals
  happen at `open` (§6.2). The `audit:validate` posture, for the same reason.
- **`ingest`** — §6.3.
- **`ingest-diff`** — §6.3a: what a fresh description changes against the pinned
  package, and which of its authored edits the change invalidates.
- **`bind`** — §6.3b: the deployment binding scaffold for a package and an
  environment, every field its gateways' kinds declare written as a `:todo`.
- **`mock-answer`** — §6.3: the answer of the mock system ingest emits to one
  request, its pure half.

### §6.2. The platform group — the executing half

```cx
[?def open     scope=public impure [effects [read] [net]]                 [returns element]            ($host::element $feature::string $opts::map {}) ...]
[?def close    scope=public impure [effects [read]]                       [returns null]               ($connector::element) ...]
[?def run      scope=public impure [effects [read] [write] [net] [clock]] [returns element]            ($connector::element $verb::string $intent::element $opts::map {}) ...]
[?def walk     scope=public impure [effects [read] [write] [net] [clock] [env] [random]] [returns [iterator element]] ($connector::element $verb::string $intent::element $opts::map {}) ...]
[?def walk-each scope=public impure [effects [read] [write] [net] [clock] [env] [random]] [returns any]           ($connector::element $verb::string $intent::element $fn::function $opts::map {}) ...]
[?def token    scope=public impure [effects [read] [write] [net] [clock] [env] [random]] [returns element]            ($connector::element $gateway::string $opts::map {}) ...]
[?def describe scope=public impure [effects [read] [write] [net] [clock] [env] [random]] [returns element]            ($connector::element $gateway::string $opts::map {}) ...]
[?def session  scope=public impure [effects [read] [write] [net] [clock]] [returns any]                ($connector::element $gateway::string $body $opts::map {}) ...]
[?def log-install scope=public impure [effects [read] [write] [net] [clock] [env]] [returns element] ($connector::element $verb::string $opts::map {}) ...]
[?def log-read    scope=public impure [effects [read] [write] [net] [clock] [env]] [returns any]     ($connector::element $verb::string $after::string $opts::map {}) ...]
```

- **`open`** — resolves the named feature in `$host`, binds its gateways to this
  deployment's bindings and answers a `[connector feature= tenant= …]` handle.
  It is **idempotent per `(deployment, feature, tenant)`**: a second `open`
  answers the same live handle with the same token cache and the same client,
  which is what makes the three-line `apply` of §13.2 correct rather than
  wasteful. Every boot-time refusal happens here: `CXER6309` (a scheme with no
  binding), `CXER6310` (a value in a declaration), `CXER6300` (an invalid
  gateway, or a deployment raising a bound), `CXER6301`, `CXER6308`,
  `CXER6312`, `CXER6321`, `CXER6322`, and the `audit:require` refusal of §4.4. A
  boot refusal is a deployment the operator fixes before a customer sees it.
- **`close`** — releases the handle, its token cache and its client. Idempotent:
  closing a closed handle is `null`, never an error (the `io`/`net` posture).
  A handle that names no binding this deployment ever opened is `CXER6320`.
- **`run`** — §3.1. One call, one audit record.
- **`walk`** — §3.2. Its pages, whole — every page read before the first is
  answered; the bound and cycle errs arrive on the failure channel after the
  last page. One record per walk.
- **`walk-each`** — §3.2. The same walk, each page handed to `$fn` as it is
  read and only that page held; answers `[walked pages= rows=]` (given `init`,
  `$fn`'s last answer, `$fn` taking the page and the accumulator), the bound or
  cycle err (given `init`, carrying `rows=`, `last-rows=` and `[acc]`), a failed page, or `$fn`'s first `[err]` (which stops the walk). One
  record per walk, at its end (cx-platform-connector#38).
- **`token`** — §3.5. Callable directly so a deployment can warm or rotate a
  token on `sched`'s cadence rather than on a customer's request.
  `{force: true}` mints now rather than answering a cached token (§3.5).
- **`describe`** — §3.6: `run` against the gateway's schema endpoint, then
  `schema-of` over the response. It adds the socket and nothing else.
- **`session`** — §3.8.1: one held link for one `kind=db` gateway for the
  span of `$body` (a function of the handle), closed when `$body` answers; its
  answer is `$body`'s. Every call through that gateway inside it performs on
  the held link, each its own transaction with its own record
  (cx-platform-connector#39).
- **`log-install`**, **`log-read`** — §3.8.10: the sqlite change table,
  the postgres replication slot and publication, or the mysql binary log a
  `[capture mode=log]` names, made (or verified) from the declaration and
  read in log order. `sync` (`sync.md` §3.4.1, §3.4.2, §3.4.3) is their
  caller.

### §6.3. OpenAPI ingestion — a build-time pure transform (RULED: CK-4)

`ingest` takes an OpenAPI 3.1 document (already parsed — `json:parse` is the
caller's) and answers a **connector feature package skeleton**:

| OpenAPI | becomes |
|---|---|
| `info.title` / `info.version` | the feature's `name=` (slugged) and the manifest's `version=` |
| a schema in `components.schemas` | a `[noun]` with one `[field]` per property, types through the carrier mapping |
| a path item's operation | a `[verb]` with `effect=observe` for GET/HEAD and `effect=act` otherwise, an `[intent [do :name [p]…]]` from the path, query and body parameters, and a `[summary]` from `summary`/`description` |
| `servers` | one `[gateway kind=http]` row — and NO `base-url=`: the servers block's URLs become an authoring note naming the sandbox and production candidates the deployment will bind (I-2) |
| `securitySchemes` | the gateway's `auth=`, where the scheme maps onto §2.5's closed set; where it does not, an authoring TODO |
| a detectable pagination hint (a `Link` response header, a `next_cursor`-shaped response property, a `page`/`offset` query parameter) | a `[paginate]` with `max-pages=` set to the spec'd default and an authoring note |
| an undetectable pagination shape | an authoring TODO on the verb — never a guess |
| anything about idempotency | **nothing** — an authoring TODO per act verb (I-8, CK-4b) |
| an operation's method and route | the verb's `method=` and `path=` — a route's `{hole}` is filled from the intent slot of that name at `plan`, percent-encoded as one segment (cx-private#1482) |
| a parameter's `example=`, a `[response status= example=]` | one `[fixtures]` case per verb — `[request [do :verb [slot example]…]]` and `[response status= example=]` — and one `[mock-system]` route per operation answering that example (§10) |
| an example the description lacks | an authoring TODO in the fixture case and on the mock route — **never** invented data |

This is `http`'s instance of §3.9.7 step 9; every kind's section states its own
(RULED: 1430-g).

The output is a `[package-skeleton]` element carrying the manifest draft, the
feature document and the code entry `[code entry=<feature>.cx "…"]` — the
package's `apply` and `readout` (distribution §1.2 requires both, by that exact
path), each ONE line into this module's defaults: `apply` is
`[$connector:apply $host '<feature>' $verb $intent]` — `open`, then an observe
verb WALKS every page under §2.2's one stop rule and answers the pages or the
first err the walk carried and no pages (WALK-1, I-6), an act verb is one
`run` — and `readout` is `[$connector:readout $host '<feature>' $t]`, what the
connector did read off the host journal's `cx:audit` stream (its records,
`calls=` and `refused=`), never off the vendor. Every kind's ingest emits the
same entry, built in one place, so **a connector of any kind is a declaration
only**; a connector that needs a richer readout or apply writes its own
(`observes` and `listed`, the two questions `apply` asks, are public for it)
(RULED: STREAM-1, 1195-a; cx-private#1481). It is a package an author then edits. Beside them it carries the acceptance-fixture
skeleton `[fixtures entry='<name>.test.cxd' [case verb= …]…]` and the mock
system `[mock-system name= [route verb= method= path= [respond status= example=]]…]`
(cx-private#1482): after the declaration, a connector's remaining work is its
fixtures and the system it is graded against, and both are the description's
own documented examples. **`mock-answer`** (`($mock::element $request::element)
-> element`, Ring 1, pure) is the mock's answer to one request — the first route
whose method and path template match answers its example as JSON, a route with
no example answers `501` naming the TODO, and no route `404` — so the test build
mounts the whole mock under one catch-all `[?http-service]` resource per method
and grades the connector with no vendor sandbox:

```cx
[?http-service on=http port=8801 name='acme-mock' [bind-host '127.0.0.1'] [block true]
  [resource [get '/*']  [$connector:mock-answer $mock $request]]
  [resource [post '/*'] [$connector:mock-answer $mock $request]]]
``` It is an **archetype** in the distribution sense:
published like any feature and narrowed by an adopter with `instance of=`.

Ingestion is pure and testable with no network: fixture in, canonical package
out. It refuses `CXER6317` on a document it does not accept (not OpenAPI 3.1; no
`paths`), `CXER6318` on an operation whose path and `operationId` cannot become a
verb name, and `CXER6316` on a document that exceeds the schema bounds of §8 —
a hostile OpenAPI document is exactly as untrusted as a hostile response body.

**Re-ingestion is the version loop, not a live read.** A vendor changes their
document; the author re-ingests, re-publishes, re-pins, and the estate crosses
the version with `migrate` and the fleet preflight — the same loop as any
dependency (CK-4 refused the runtime read).

### §6.3a. `ingest-diff` — the version loop's report (cx-private#1484; RULED: STREAM-1)

Re-ingestion answers a new skeleton; `ingest-diff` says what moved, so an
author does not diff two packages by eye. `$pinned` is the package the estate
pins — the `[package-skeleton]` ingest answered and its author then edited,
or the `[feature]` document itself — and `$fresh` is the vendor's new
description (any document `ingest` reads, ingested here under the same
`$opts`), an already-ingested skeleton or feature, or a `[schema]` (below). The
answer is one report, pure and total:

```cx
[ingest-diff from='1.2.0' to='1.3.0'
  [verbs    [added name=] [dropped name=] [renamed from= to=]
            [changed name= [effect from= to=] [slot-added name=] [slot-dropped name=]]]
  [nouns    [added name=] [dropped name=] [renamed from= to=]
            [changed name= [field-added name= type=] [field-dropped name= type=]
                           [field-retyped name= from= to=]]]
  [auth     [changed gateway= from= to=] [added gateway= to=] [dropped gateway= from=]]
  [paginate [changed gateway= from= to=] [added gateway= to=] [dropped gateway= from=]]
  [invalidated [edit verb= about= because=]]]
```

- Verbs, nouns and gateways match **by name**. A verb's shape is its `effect=`
  and its intent slots; a noun's, its fields and their types. A dropped name and
  an added name of the **same non-empty shape, matched one to one**, are a
  `renamed`; a shape two candidates share on either side is ambiguous, and
  stays an add and a drop rather than a guess.
- The report reads against the **pinned** package, not a re-ingest of the old
  document: a TODO its author resolved is not a change. Where the fresh
  document still cannot map a scheme (the gateway carries `[todo about=auth]`),
  the author's `auth=` stands and nothing is reported; where it maps one that
  differs, `[auth [changed …]]` names both.
- **Invalidated edits.** An authored edit is what a person wrote onto a verb
  beyond what ingest writes — `idempotent=` first among them (I-8, CK-4b),
  and any other attribute or child but `name`/`effect`/`via` and
  `[summary]`/`[intent]`/`[todo]`. Each one on a verb the fresh document
  **drops**, **renames** or **changes** is listed with its reason: an
  idempotency claim made about one intent is not a claim about another.
- A **`[schema]`** — what `describe` answers (§3.6) — is read against ONE
  pinned noun, named by `$opts.noun`, and the report carries that noun's field
  changes only (a JSON type read through ingest's carrier mapping). `describe`
  takes the same `against=` (the pinned package) and `noun=` and then answers
  this report instead of the bare schema: discovery still changes no grammar,
  it reports.

It refuses `CXER6317` on a pinned side that is neither a skeleton nor a
feature, on a `[schema]` with no `noun` or with a noun the pinned feature does
not declare, and — through `ingest` — on a description `ingest` refuses.

### §6.3b. `bind` — the deployment binding scaffold (cx-private#1483; RULED: STREAM-1, I-2)

A binding's SHAPE is fully known from the declaration — each gateway's kind
declares its binding fields in its adapter row (`binding-fields=`, §3.9.3 row
7) — so it is written by the kit, and the operator fills values, never shapes.
`[$connector:bind $package $env]` takes the package (an ingested
`[package-skeleton]` or the `[feature]`) and an environment name and answers
§4.6's `[deployment name=<feature>-<env> …]` with:

- one `[gateway name=…]` per `[source] [gateway]`, carrying every field its
  kind's row declares as the atom `:todo` — read from the row, so an operator's
  own kind gets its own fields and no kind's roster is written into the kit —
  except the four §4.6 spells another way: the **credential** (the tenant's
  `[credential gateway= handle=:todo]`, per gateway), the **token skew**
  (`[token skew=:todo]`), the **known hosts** (`[known-hosts [host name= port=
  algorithm= fingerprint=]]`, all `:todo`), and `transport`, which is §6.4's
  per-call opts map and not deployment data;
- the gateway's `[note about=base-url …]` rows — the sandbox and production
  candidates ingestion found in the servers block (§6.3) — copied as notes,
  never as values;
- the two budget rows of §4.3, the vendor's on the gateway and the tenant's in
  the `[tenant name=:todo]` block, as `max=:todo per=:todo`: the spec fixes no
  default window, and a number the kit invented would be a budget nobody chose.

**Fail closed.** `open` refuses `CXER6320` a deployment whose connector block
still carries a `:todo`, naming every one left — a field this deployment does
not use is deleted, never left. A gateway of an unregistered kind refuses
`CXER6326`; a feature with no gateway, or a document that is no package,
`CXER6317`.

### §6.4. The `opts` every verb takes

| Key | Verbs | Meaning |
|---|---|---|
| `transport` | `open`, `run`, `walk`, `token`, `describe` | `http`'s own transport map (TLS, timeout, proxy — `http.md` §3.1), recorded on the handle at `open` and overridable key by key per call, the `oidc.md` §3.4 shape |
| `tenant` | `open` | the tenant this handle serves; absent means the deployment's single tenant |
| `bounds` | `open`, `classify`, `schema-of` | a deployment's tightening of §8, never a loosening |
| `page-bound` | `walk`, `walk-each` | a per-walk `max-pages` tightening, never above the declaration's |
| `from` | `walk`, `walk-each` | a `[resume]` a page of this walk carried (or its `at=` text): the walk starts at the request it names (§3.2) |
| `pace` | `run`, `walk`, `walk-each` | a duration: the most this ONE call may spend waiting out spent budget windows, in total (§3.4). Absent or `0s`: a spent window refuses at once, as without it. At most §8's total-wait ceiling, and at most the gateway's `[bounds max-pace=]` (RULED: SPEC-1 (5)) |
| `scopes` | `token` | the scopes requested of the token endpoint |
| `strict` | `ingest` | when true, an authoring TODO becomes a refusal — the mode a gate runs ingestion in |
| `against` | `describe` | the pinned package (§6.3a): `describe` answers the `ingest-diff` report of the discovered schema against it instead of the bare `[schema]` |
| `noun` | `ingest-diff`, `describe` | the pinned noun a discovered `[schema]` is read against (§6.3a) |

### §6.5. Verbs deliberately absent

- **No `retry`, `backoff`, `sleep`, `limit` or `breaker`.** They exist, in
  `code.md` §10.2, and a second implementation of them here would be the second
  retry loop CK-8 refused (I-4).
- **No `get`/`post`/`put`/`delete`.** `http` has them. A connector kit that
  re-exported an HTTP client would be a second HTTP client to verify.
- **No `secret`, `resolve-handle` or `credential`.** Resolution is the
  deployment's, and making the handle a capability is #728 component 6 (§1.3).
- **No `schedule`, `poll` or `every`.** Cadence is `sched`'s.
- **No `sync`, `watermark` or `since`.** Incremental sync is #728 component 3,
  specified in [`sync.md`](sync.md) (#1434, RULED: 1434-a) as the module `sync`
  over this kit's source contract; its code follows this kit's (1085-e addendum,
  letter 2(a); RULED: 1434-c).
- **No `transform`, `map-fields` or `rename`.** A connector's mapping is its
  feature's nouns and its `apply`; a mapping DSL inside a connector kit is a
  second data model.

### §6.6. Ring, capability and effects of every verb

| Verb | Ring | Purity | `[effects]` | Capability |
|---|---|---|---|---|
| `plan` | 1 | pure | — | none |
| `paginate-of` | 1 | pure | — | none |
| `walk-begin` | 1 | pure | — | none |
| `walk-step` | 1 | pure | — | none |
| `classify` | 1 | pure | — | none |
| `sign` | 1 | pure | — | none |
| `budget` | 1 | pure | — | none |
| `token-fresh` | 1 | pure | — | none |
| `schema-of` | 1 | pure | — | none |
| `audit-record` | 1 | pure | — | none |
| `validate` | 1 | pure | — | none |
| `ingest` | 1 | pure | — | none |
| `ingest-diff` | 1 | pure | — | none |
| `bind` | 1 | pure | — | none |
| `mock-answer` | 1 | pure | — | none |
| `open` | 2 | impure | `[read] [net]` | `net` (a client is dialed lazily; the capability is checked at `open` so a mis-granted deployment fails at boot) |
| `close` | 2 | impure | `[read]` | none |
| `run` | 2 | impure | `[read] [write] [net] [clock] [random]` | `net`; `write` is the audit record's, `clock` the `$now` the budget and `Retry-After` read; `random` only for a `put` under `[transport encryption=:openpgp]`, whose session key is drawn fresh (§3.13.10) |
| `walk` | 2 | impure | `[read] [write] [net] [clock] [env] [random]` | `net`; `write`, `env` and `random` only for `auth=refresh-token`'s write-back of a rotated refresh token (§3.5) — `secrets:put` declares `[read] [write] [env] [random]` (cx-platform-secrets `stdlib/secrets.cx`: the master key from `key-from=env:`, a fresh AES-GCM nonce, the sealed store's file) |
| `walk-each` | 2 | impure | `[read] [write] [net] [clock] [env] [random]` | `net`, and whatever `$fn` needs; `write`, `env` and `random` only for `auth=refresh-token`'s write-back of a rotated refresh token (§3.5) — `secrets:put` declares `[read] [write] [env] [random]` (cx-platform-secrets `stdlib/secrets.cx`: the master key from `key-from=env:`, a fresh AES-GCM nonce, the sealed store's file) |
| `token` | 2 | impure | `[read] [write] [net] [clock] [env] [random]` | `net`; `write`, `env` and `random` only for `auth=refresh-token`'s write-back of a rotated refresh token (§3.5) — `secrets:put` declares `[read] [write] [env] [random]` (cx-platform-secrets `stdlib/secrets.cx`: the master key from `key-from=env:`, a fresh AES-GCM nonce, the sealed store's file) |
| `describe` | 2 | impure | `[read] [write] [net] [clock] [env] [random]` | `net`; `write`, `env` and `random` only for `auth=refresh-token`'s write-back of a rotated refresh token (§3.5) — `secrets:put` declares `[read] [write] [env] [random]` (cx-platform-secrets `stdlib/secrets.cx`: the master key from `key-from=env:`, a fresh AES-GCM nonce, the sealed store's file) |
| `session` | 2 | impure | `[read] [write] [net] [clock]` | the gateway's kind's (§3.9.6): the backend's own for a file-backed `kind=db` gateway, `net` for a server |

The capability is checked at the effect point and BEFORE pack availability: a
build without the http-client pack still answers `CXER0271` first, so "may I
reach the network" never varies with which packs a build included (the `oidc.md`
§9 rule, for the same reason).

**The platform-group column above is `kind=http`'s.** A platform-group verb's capability set is
the core's (`read` for the binding, `write` for the audit record, `clock` for
the budget window) plus the adapter's declared needs for the kinds the
deployment actually binds (§3.9.3 row 6): `net` for `http`, `soap` and `sftp`,
and the backend's own `read`/`write` — not `net` — for a file-backed `kind=db`
gateway. The Ring 1 column does not vary: no adapter hook that runs in the pure
half holds a capability on any profile, which is what §10.1's harness relies on.

---

## §7. Semantics

### §7.1. Determinism, purity and the two rings

Every Ring 1 verb is a function of its arguments alone. None reads a clock —
`$now` is always an argument — none reads a binding, none touches a store, and
none is capability-gated. Two calls with equal arguments answer equal values,
byte for byte, on every profile.

That is what makes the corpus possible before the implementation and hermetic
after it: a `Retry-After` of `"Sun, 06 Nov 1994 08:49:37 GMT"` is graded against
a `$now` the case supplies, and the answer is the same in 2026 and in 2046.

### §7.2. The walk's totality

A walk terminates. There are exactly four stop reasons (§2.2) and every
continuation either advances the state (a new cursor, a higher page, a larger
offset, a new `Link` target), repeats one already seen (`:cycle`), or is absent
(`:absent`). `max-pages=` bounds the advancing case. There is no fifth outcome,
and a `walk-step` that answered `:continue` with the state unchanged would
violate this section — which is why `[seen]` compares by value and not by
identity.

### §7.3. Classification is total and closed

`classify` answers for every `[response]`: 2xx passes through, the retryable
classes of §3.3 become an err marked retryable, every other status becomes an
err marked not retryable, and an err passed in passes through. There is no
"unknown status" branch: a 299 or a 599 is classified by its class, and a status
outside 100–599 never reaches here because `http` refuses it first
(`CXER4541`).

### §7.4. Refusal semantics

This module distinguishes three things and never conflates them:

- A **refusal** — the call was not made, by this module's decision: the budget
  (`CXER6307`), the narrowing (`CXER0271`), a validation (`CXER63xx` at open).
  Nothing left the process. The audit record's `decision=` is `:refused` or
  `:deny` — audit's own word for an authority decision that refused, one of
  its closed five (`audit.md` §2.2). It read `:denied`, which is no member, so
  audit refused the record (`CXER6203`), the denial left none and the
  `CXER0271` was masked (cx-platform-connector#5, `connector-1321`; RULED:
  STREAM-1).
- A **failure** — the call was made and the remote system or the transport
  failed. `classify`'s err. The audit record's `decision=` is `:announced` with
  the status in the detail: something DID leave the process, which is what an
  operator investigating a duplicate charge needs to know.
- A **stop** — the walk ended. `:absent` and `:empty` are completions;
  `:cycle` and `:max-pages` are completions WITH an err, and the pages already
  yielded are still the caller's.

The distinction is graded: a fixture that expects a refusal and receives a
failure is a case that failed, not a case that rounded.

### §7.5. Idempotency and replay

This module re-sends a request only under `[?retry]`, only for the classes §3.3
marks retryable, and only for a verb whose `idempotent=` the author declared
(§5.4) — except that the retryable classes are themselves the ones the server
states it did not process (429: refused before processing; 503: unavailable;
408: the request was not received in full). A 500 is retryable by class and is
the case where the author's `idempotent=` is load-bearing; a connector whose
author has not declared it retries nothing on a 500 and answers the err.

`run` performs no deduplication and stores no request identity: an idempotency
KEY is a vendor protocol, expressed by the verb's parameters where a vendor
offers one, and inventing a generic one here would be a second idempotency model
the vendor does not honor (inventory row 29's answer, one level up).

---

## §8. Bounds, and the attack surface the corpus carries

Every bound is a spec'd ceiling a deployment may lower and may not raise (§4.6).
A value outside its bound is a refusal naming the bound, never a truncation and
never a clamp except where the table says clamp.

**The ceiling is the core's; an adapter adds rows beneath it and raises none**
(§3.9.6). Three of the rows below are `http`'s own — the two `Link` rows and
the `Link`-specific `CXER6305` — and §3.9.8 says so; the rest bound every kind.
A kind whose unit is not an item bounds its own unit beneath the payload
ceiling and states that row in its section: an `sftp` or `ftp` transfer has
bytes and a duration where an `http` page has items, and §3.13.7 states those
two rows and the stall floor beneath them (#1457, #1458).

| Bound | Ceiling | Refusal |
|---|---|---|
| pages per walk | the declaration's `max-pages=`, itself ≤ 10 000 | `CXER6302` carrying `pages=` |
| items per page | 100 000 | `CXER6324` |
| response body bytes | 64 MiB | `CXER6323` |
| `Link` header bytes | 8 KiB | `CXER6305` |
| links in one `Link` header | 64 | `CXER6305` |
| cursor length | 4 KiB | `CXER6304` |
| `[seen]` cursors retained | the walk's `max-pages=` | — (the cycle memory is exactly the bound) |
| `Retry-After` honored | 5 minutes | clamped, and the clamp recorded (§3.3) |
| one paced wait (§3.4) | 5 minutes | not waited: the `CXER6307` refusal is answered as unpaced |
| paced waiting per call — the `pace` opt, tightened by `[bounds max-pace=]` | 1 hour | a wait that would pass it is not waited: `CXER6307` carrying `waited=`; a `pace` or a `max-pace=` over the ceiling, or not a duration, `CXER6300` |
| token mint attempts per window | 5 per minute per `(gateway, tenant)` | `CXER6313` |
| schema document bytes | 8 MiB | `CXER6315` |
| schema nesting depth | 64 | `CXER6316` |
| schema `$ref` expansions | 10 000 | `CXER6316` |
| schema nodes | 200 000 | `CXER6316` |
| OpenAPI operations per document | 5 000 | `CXER6317` |
| header name / value octets | the `http` module's own bounds | `http`'s codes |

### The eight attack classes the corpus grades

1. **Auth-header injection** — a credential, a cursor, a `Link` target or a
   discovered field carrying CR, LF or NUL; a handle whose name would forge a
   header; an `Authorization` header the caller supplied in `$args` that would
   override the scheme's. `CXER6311`, and the scheme's header always wins.
2. **Credential smuggling** — a value in a feature document, a gateway row, a
   query parameter, a log line or an audit `subject=`. `CXER6310`, and §4.4's
   query-stripping.
3. **Pagination loops and cursor cycles** — a cursor that repeats itself; a
   two-cursor and a three-cursor cycle; a `Link` header pointing at the current
   page; a page that never empties. `:cycle` / `CXER6303`, and `:max-pages` /
   `CXER6302` as the outer bound.
4. **`Retry-After` abuse** — a huge value, a negative one, a non-numeric one, an
   HTTP-date in the past, an HTTP-date centuries ahead, a repeated header, and a
   429 storm in which every response orders a longer wait. §3.3's clamp, drop
   and `CXER6306`.
5. **Rate-limit window edges** — a spend exactly at the boundary; a ledger
   longer than `max`; `max=0`; a `retry-after=` that rounds to zero; two tenants
   whose windows must not interact. §3.4.
6. **Schema bombs** — a deeply nested OpenAPI document; a self-referential
   `$ref`; two `$ref`s that expand each other; an enormous `Link` header; a
   response body over the byte bound; a page with more items than the item
   bound. `CXER6316`, `CXER6305`, `CXER6323`, `CXER6324`.
7. **Host escape** — a cursor that is an absolute URL on another host; a `Link`
   target on another host; a redirect `Location` off the bound host; a
   `base-url` in `$args`. `CXER6319`.
8. **Ingestion hostility** — an OpenAPI document whose `operationId` collides
   with another, whose path cannot become a name, that declares five thousand
   and one operations, or that carries an `x-idempotent` extension this
   transform must ignore. `CXER6317`, `CXER6318`, and I-8.

---

## §9. Error codes

Band **`CXER6300–CXER6399`**, registered in `governance.md` §9.6 with this
spec — the `audit` precedent of #1422, because every code below is asserted by a
corpus case that exists before the implementation. Allocated: `6300–6330`.
Reserved: `6331–6399`.

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6300` | `E_CONNECTOR_GATEWAY_INVALID` | a `[gateway]` row that does not validate; a deployment binding that raises a §8 bound |
| `CXER6301` | `E_CONNECTOR_PAGINATE_INVALID` | a `[paginate]` whose `style=` and attributes disagree; `max-pages=` absent or `< 1` |
| `CXER6302` | `E_CONNECTOR_WALK_BOUND` | the walk reached `max-pages=`; carries `pages=` |
| `CXER6303` | `E_CONNECTOR_WALK_CYCLE` | the continuation repeats one already walked |
| `CXER6304` | `E_CONNECTOR_WALK_RESPONSE` | a non-blank page body that does not decode (§2.2); the declared `path=` yields no node, a non-scalar, or a cursor over the length bound — raised by the walk, and re-raised unchanged by `sync` where a persisted cursor would be written or read back (`sync.md` §3.3; RULED: 1434-c) |
| `CXER6305` | `E_CONNECTOR_LINK_INVALID` | a malformed `Link` header, or one over the byte or link-count bound |
| `CXER6306` | `E_CONNECTOR_RETRY_AFTER_INVALID` | a `Retry-After` that is neither delta-seconds nor a parseable HTTP-date; recorded, the header dropped |
| `CXER6307` | `E_CONNECTOR_REFUSED` | the remote system answered a failure §3.3 or the kind's classification table classifies, or the vendor or the tenant window refuses; carries `status=` (the remote's answer) or `retry-after=` and `scope=` (a window); a window's refusal of a paced call carries `waited=` when anything was waited, and a walk's carries one `[resume at=]` child (§3.2, §3.4) |
| `CXER6308` | `E_CONNECTOR_AUTH_SCHEME` | an `auth=` outside §2.5's set; `auth=hmac` with no `signing=` |
| `CXER6309` | `E_CONNECTOR_CREDENTIAL_UNBOUND` | a gateway declaring an auth scheme with no deployment binding |
| `CXER6310` | `E_CONNECTOR_CREDENTIAL_INLINE` | a credential value in a feature document, a gateway row or a deployment's non-handle position — and in any persisted artifact or audit detail the kit or `sync` would write (`sync.md` §4.2; RULED: 1434-c) |
| `CXER6311` | `E_CONNECTOR_HEADER_INJECTION` | a header name or value carrying CR, LF or NUL; a response-derived value placed into a header — and a persisted cursor carrying CR, LF or NUL, refused purely by `sync`'s `advance` before it is written (`sync.md` §3.3; RULED: 1434-c) |
| `CXER6312` | `E_CONNECTOR_SIGNING_SCHEME` | a `signing=` outside §2.6's set |
| `CXER6313` | `E_CONNECTOR_TOKEN` | the token grant failed (wraps `oidc`'s `CXER5306`, naming the gateway); or the mint-attempt bound |
| `CXER6314` | `E_CONNECTOR_TOKEN_EXPIRED` | a token that cannot be minted before use; the call is not sent |
| `CXER6315` | `E_CONNECTOR_SCHEMA_DISCOVERY` | the schema document is unreachable, unparseable, or over the byte bound |
| `CXER6316` | `E_CONNECTOR_SCHEMA_BOMB` | the schema exceeds the depth, node or `$ref`-expansion bound |
| `CXER6317` | `E_CONNECTOR_INGEST_INVALID` | the document is not an OpenAPI 3.1 document this transform accepts, or exceeds the operation bound |
| `CXER6318` | `E_CONNECTOR_INGEST_UNNAMEABLE` | an operation whose path and `operationId` cannot become a verb name, or whose name collides |
| `CXER6319` | `E_CONNECTOR_HOST_ESCAPE` | a continuation, redirect or argument whose resolved scheme, host or port is not the gateway's — and a persisted watermark whose `host=` is not the binding's at the run that reads it, refused purely by `sync`'s `advance` (`sync.md` §3.3; RULED: 1434-c) |
| `CXER6320` | `E_CONNECTOR_BINDING` | a handle naming no binding this deployment ever opened; `open` of a feature the deployment does not carry |
| `CXER6321` | `E_CONNECTOR_RUNG` | a `rung=` outside `live.md` §8's closed atoms |
| `CXER6322` | `E_CONNECTOR_VERB_GATEWAY` | a `[verb via=]` naming no gateway; an absent `via=` with more than one gateway |
| `CXER6323` | `E_CONNECTOR_BODY_BOUND` | a response body over the byte bound |
| `CXER6324` | `E_CONNECTOR_PAGE_BOUND` | a page with more items than the item bound |
| `CXER6325` | `E_CONNECTOR_VERB_UNDESCRIBED` | a verb with no `[summary]`: it would reach an agent as a tool with no description, and the projection fails loudly rather than quietly (§5.1) |
| `CXER6326` | `E_CONNECTOR_KIND_UNREGISTERED` | `plan`, `run`, `walk` or `describe` through a gateway whose `kind=` has no adapter registered in this build; carries the kind. NOT raised by `validate` — an unexecutable kind is a coded bridge's, and §2.1 keeps `kind=` an open set (RULED: 1430-d) |
| `CXER6327` | `E_CONNECTOR_REACH_ESCAPE` | a call, continuation or argument whose resolved reach is not the one the binding names, for a kind whose reach is not a host — a `kind=db` statement addressing a schema, catalog or system table outside the gateway's `schema=` (§3.8.7). `CXER6319` stays the HOST escape; §3.9.5 is why a kind whose escape is not a host escape names its own refusal in this band (RULED: 1455-a). A `kind=webhook` delivery on a route the binding did not mount is the same code for the same reason: nothing about a route is a host (§3.10.7) |
| `CXER6328` | `E_CONNECTOR_SIGNATURE_INVALID` | an inbound request whose signature does not verify under the bound key for the scheme the gateway declares — the verify direction of §2.6's closed set; and a file fetched under `[transport verify-with=]` that carries no signature (§3.13.10). Not retryable: re-verifying the same bytes with the same key fails again (§3.10.3; RULED: 1430-e) |
| `CXER6329` | `E_CONNECTOR_REPLAY_WINDOW` | an inbound delivery whose signed instant is older than the gateway's declared `replay-window=`, or a window over §3.10.7's ceiling. The window is what bounds the dedup index, so a delivery old enough to have aged out of the index is refused rather than landed twice (§3.10.1, §3.10.7; RULED: 1430-e) |

| `CXER6330` | `E_CONNECTOR_PARTIAL_RESULT` | an outcome carrying a PARTIAL result — for a kind whose protocol admits one, a `kind=graphql` 200 carrying both `data` and `errors` (§3.11.3). The page is refused and not yielded: a walk that yielded half a page loses rows with nothing to show for it, which is I-6 read for a page instead of a walk. Not retryable unless every error in the envelope classifies retryable (RULED: 1430-c, GQL-1) |

Codes this module does NOT define, because another module already owns them:
`CXER0271` (a capability refusal, including the CK-10 narrowing), `CXER0140` /
`CXER0151` (the retry and rate-limit directives), `CXER45xx` (every HTTP
refusal, the WebSocket upgrade block `CXER4552–4561` of `http.md` §3.7
included), `CXER53xx` (every token-endpoint refusal), `CXER57xx` (the `smtp`
module's), `CXER58xx` (the `imap` module's), `CXER59xx` (`sasl`'s), `CXER62xx`
(the audit sink's), `CXER65xx` (the `graphql` codec's), `CXER66xx` (the `soap`
codec's), `CXER67xx` (the `sftp` module's), `CXER68xx` (the `ftp` module's),
`CXER69xx` (the `ws` frame codec's) and `CXER492x`–`CXER494x` with `CXER4990` /
`CXER4991` (`fabric`'s delivery and consistency refusals) — all of them
re-raised unchanged by their adapters rather than re-coded here (§3.11, §3.12,
§3.13, §3.14, §3.15, §3.16, §3.17, §3.18). `CXER5813`, the `UIDVALIDITY`
change, is the one of them a walk answers directly (§3.16.2), and `CXER4931`,
the dead-letter policy, is the one a DECLARATION answers (§3.18.1).

---

## §10. Conformance

`conformance/platform/connector.cxd`, `[test-suite name=connector ring=2]`. Case
ids `connector-NNN`; the families below are the sections they grade, and the
ATTACK families come first in the file because they were written first.

| Family | Section | What it pins |
|---|---|---|
| attack: auth-header injection | §8.1, I-7 | CR/LF/NUL in a handle, a cursor, a `Link` target; a caller-supplied `Authorization` |
| attack: credential smuggling | §8.2, I-5 | a value in a declaration; the audit `subject=`'s stripped query |
| attack: pagination loops | §8.3, §2.2 | self-cursor, 2-cycle, 3-cycle, self-`Link`, never-empty |
| attack: `Retry-After` abuse | §8.4, §3.3 | huge, negative, non-numeric, past date, far-future date, a 429 storm |
| attack: rate-limit edges | §8.5, §3.4 | the boundary spend, an over-long ledger, `max=0`, the rounding |
| attack: schema bombs | §8.6, §3.6 | depth, self-`$ref`, mutual `$ref`, an enormous `Link`, body and page bounds |
| attack: host escape | §8.7, I-7 | absolute-URL cursor, off-host `Link`, off-host redirect |
| attack: ingestion hostility | §8.8, §6.3 | colliding `operationId`, unnameable path, the operation bound, `x-idempotent` ignored |
| pagination vocabulary | §2.2 | each of the four styles, `next` from the body and from `Link`, the four stop reasons |
| the engine loops | §3.1–§3.5 | the nesting order, classification, the budget, the token cadence |
| the library and its authority | §2.8 | no grammar, no capability of its own; the requiring feature's slice |
| the example connector | §13 | auth (both), pagination, a 429 with `Retry-After`, a window, retry with backoff, discovery |
| OpenAPI ingestion | §6.3 | nouns, verbs, gateway, auth, pagination hints, and the absent `idempotent=` |
| declaration validation | §2.1, §2.5, §2.6, §6.1 | every refusal `open` raises, through `validate`'s findings |
| the adapter conformance harness | §3.9, §10.1 | what EVERY adapter must pass, written once against the mock adapter: `connector-200 … 224` |
| `kind=stream`: the harness, the attacks, the walk | §3.15, §10.1 | the harness instantiated at `connector-900 … 924`; the eight attack classes of §3.15.8 at `connector-930 … 937`; the resume-token walk, the two classification tables, the record, discovery, the landing and the AsyncAPI ingest at `connector-940 … 949` |
| `kind=imap`: the harness, the attacks, the walk | §3.16, §10.1 | the harness instantiated at `connector-1000 … 1024`; the eight attack classes of §3.16.8 at `connector-1030 … 1037`; the UID-range walk, the MODSEQ resume point and its degraded fallback, the classification, the record, discovery, the declaration refusals and the folder-list ingest at `connector-1040 … 1049` |
| `kind=smtp`: the harness, the attacks, the delivery | §3.17, §10.1 | the harness instantiated at `connector-1100 … 1124`; the eight attack classes of §3.17.8 at `connector-1130 … 1137`; the one-page delivery walk, the reply classification and its two waits, the record, the envelope that is not the headers, the landing, discovery, the declaration refusals and the `EHLO` ingest at `connector-1140 … 1149` |
| `kind=bus`: the harness, the attacks, the sequence walk | §3.18, §10.1 | the harness instantiated at `connector-1200 … 1224`; the eight attack classes of §3.18.8 at `connector-1230 … 1237`; the sequence walk that never goes backward, the group as the resume identity, the three ack modes, the classification, publish as the verb and its landing, the record, discovery, the declaration refusals and the AsyncAPI ingest at `connector-1240 … 1249` |

**While the module is unimplemented** the suite is `advisory` in
`conformance/gates.cxd` and every case is red by construction; the red list IS
the implementation worklist. The module row flips to `enforced` in the commit
that lands the code.

**The live lane.** Cases that need a real socket — the example connector against
the in-tree mock `[?http-service]` (§13.3) — are `gate=pending`, the `http` and
`net` precedent: the stdlib corpus is hermetic and a fixture that binds a port
contends with every other suite under `-j`. Their pins live in
`vcx/tests/connector_live_test.v`, named here so the absence is a named landing
rather than a gap, and every DECISION those cases would grade is already graded
hermetically by the Ring 1 families above — which is the reason §6 puts the
decisions in the pure half.

### §10.1. The adapter conformance harness (RULED: 1430-d)

**The harness is a corpus section parameterized over the kind, and every
adapter must pass it.** It grades the six things §3.9.2 says the core owns, and
it grades them *through* an adapter, because a core invariant that holds for
`http` and fails for a database is not an invariant. Without it, "adding a kind
is cheap" would mean "adding a kind is unverified", which is the divergence
1430-d refused.

**Written once, against a mock adapter the kit ships for its own tests.**
`kind=mock` is an adapter registered in the kind table like any other, declared
by the kit's own CX and compiled into nothing, so it is present in every profile
that carries the kit and in none that does not (RULED: RS-25).
Writing the harness against a mock rather than against `http` is what makes it
a harness and not a copy of the `http` families: a case that passed only
because `http` behaves a certain way would pin the adapter, not the contract.
The mock is the smallest thing that satisfies §3.9.4, and its shapes are fixed
here because the harness's expected values are derived from them:

| The mock declares | Its shape |
|---|---|
| its `[gateway]` fragment | one attribute beyond the core six: `key-handle=`, which names a handle and never a value |
| its one style | `style=mock`. The continuation is the `[outcome]`'s `next=`; absent or empty `next=` is an ABSENT continuation; an `[outcome]` with no `[item]` child is an EMPTY page |
| its `[call]` and `[outcome]` | `[call target= op=]` and `[outcome next= fail= [item] …]`, both opaque to the core (§3.9.1) |
| its `advance` | the next `[call]` is the current one with `cursor=` set to the continuation — or, when the continuation carries `://`, with `target=` replaced by it, which is how the mock reproduces the absolute-cursor escape every kind with an addressable target has |
| its classification | `fail=busy` → retryable; `fail=refused` → not retryable; no `fail=` → a value |
| its `confine` | a `[call]` whose `target=` is not beneath the binding's `reach=` is refused `CXER6319` — the mock's escape is a target escape, and `CXER6319` is the code because a `mock://` target's authority is a host (§3.9.5) |
| its `subject-of` | the `target=` with its query string removed |
| its `detail-of` | `[mock op= target=]`, carried as the single child of `[outbound]` |

| Harness row | What it pins | Core section | Cases (mock) |
|---|---|---|---|
| **Walk totality** | the four stop reasons, the cycle memory by value, `max-pages=` carrying `pages=`, and that a `:continue` always advances the state | §2.2, §3.2, §7.2 | `connector-200 … 204` |
| **The kind seam** | a `style=` this kind never registered, and a `kind=` with no adapter in this build | §2.1, §2.2, §3.9.3 | `connector-205 … 206` |
| **The budget's two ledgers** | both windows must admit; the half-open edge; `max=0`; the round-up; and that the refusal names WHICH window refused | §3.4, §4.3 | `connector-207 … 211` |
| **Refusal semantics** | a refusal, a failure and a stop are three different outcomes; a stop's err is a CHILD of `walk-step` while an I-7 refusal is an err VALUE from it | §7.4, §6.1 | `connector-212 … 214` |
| **The credential chain's refusals** | a value in a declaration (`CXER6310`); a value that would be rendered into the record (`CXER6311`); and that a declared scheme with no binding is `open`'s `CXER6309` and never `validate`'s — the negative is pinned here and the positive in the granted lane | I-5, §4.2 | `connector-215 … 217` |
| **The audit core** | one record per CALL with the attempt count carried; the core's own fields; `subject=` as the adapter's projection with no credential and no payload; `[outbound]` as the head for every kind with the adapter's element moved verbatim beneath it; no body in either direction | §4.4 | `connector-218 … 222` |
| **Failure isolation** | one tenant's spends never entering another's; the kind's own confinement refusing a call that escapes the binding's reach | §3.7, §4.5, §3.9.6 | `connector-223 … 224` |

**How a kind's corpus INSTANTIATES it.** A kind's corpus section does not copy
these cases and does not re-derive them. It carries, once per harness row
above, the same case with its own `kind=`, its own `[gateway]` fragment, its
own style and its own `[outcome]` fixtures, under ids `<kind>-2NN` **matching
this table's last two digits one for one** — so `db-203` is the `max-pages=`
case for `kind=db` and a reviewer comparing two adapters compares two aligned
lists. The kind table's registration check (§3.9.7 row 2) refuses an adapter
whose corpus omits a row, and the alignment is what makes that check mechanical
rather than a judgment about whether some other case covers it.

**Graded wherever the kit is.** `connector-200 … 224` are graded against
`kind=mock` in every build and in every profile that carries the kit, because
the mock is declared by the kit's own CX and the kit has no V code of its own;
`connector-240` pins that a plan reaches `kind=mock` with no pack declared
(RULED: RS-25). They were written before the engine because the harness is what
the non-`http` transports will be graded against, and a harness written after
its first three adapters is a harness shaped by them.

---

## §11. Capabilities

| Capability | Verbs | Note |
|---|---|---|
| `net` | `open`, `run`, `walk`, `token`, `describe` | checked at the effect point and before pack availability. A bare `--allow-net` does not reach loopback or a private range (`net.md` §4.5), so a deployment pointing a connector at an INTERNAL system must scope the grant to it — and the §13 mock, which is loopback, needs a scoped grant in the live lane |
| `write` | `run`, `walk` | the audit record's write, through `audit:emit`; never the caller's data |
| `read` | every platform-group verb | the deployment binding and the token cache |
| `clock` | `run`, `walk`, `token`, `describe` | `$now` for the budget window, the `Retry-After` date and the token skew. The Ring 1 half takes `$now` as an argument and charges nothing |
| — | every Ring 1 verb | no capability, on any profile |

The CK-10 narrowing (§4.5) is applied by the HOST around a feature's `apply`,
not by this module around its own calls: a module that narrowed its own
capabilities would be deciding its own authority, which is the inversion
`security.md` forbids.

---

## §12. Integration map — every module this kit touches, and what it owes each

| Module / spec | What this kit uses | What it must NOT do |
|---|---|---|
| [`http`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) | `client`, `send`, `request`, and the `[request]`/`[response]` shapes; §2.4's rule that a non-2xx is a value | build a second HTTP client; re-parse a header `http` parsed; read a status any way but through `http`'s accessors |
| [`http`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7 / §3.6 | the WebSocket upgrade and the held-open `[ws-conn]`, and `sse-connect`'s `[sse-source]`, as the `[link]` a `kind=stream` gateway's `open` answers | dial a socket itself; follow a redirect on an upgrade; decide whether a dropped connection is retried — the classification is §3.15.3's |
| [`oidc`](../stdlib/oidc.md) | `client-credentials` (CK-7) and `[client-auth]`; the `opts.transport` map's shape | implement a token endpoint call; carry a refresh token for a machine grant |
| [`url`](../stdlib/url.md) | `parse`, `join`, `build`, `query-encode` for every URL and every continuation | concatenate a URL by string; decide host equality by prefix |
| [`json`](../stdlib/json.md) | `parse`, `emit` for bodies | hand-roll a parser for a cursor path |
| [`jsonschema`](../stdlib/jsonschema.md) | `validate` / `violations` over a discovered schema | decide conformance itself |
| [`audit`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) | `record`, `emit`, `require` — §4.4 | write to `cx:audit` directly (the stream is reserved; `emit` is its one writer) |
| [`journal`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) | the adapter stream ingested records land on, under the gateway's declared rung | invent a second durability story |
| [`sched`](../stdlib/sched.md) | nothing directly — the deployment schedules ingestion and token warming (`every`, `cron`) | own a cadence |
| [`code.md`](../core/code.md) §10.2 | `[?retry]`, `[?rate-limit]`, `[?timeout]`, `[?circuit-breaker]`, `[?bulkhead]` — declared, §3.1 | implement any of them |
| [`crypto`](../stdlib/crypto.md) | every MAC and digest `sign` computes | hold a key beyond one call |
| [`live`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/live.md) §8 | the closed rung atoms a gateway declares | invent a fifth rung |
| [`db_access`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/core/db_access.md) | the `$sql-*` verbs and the `[sql-db]` handle, behind the `kind=db` adapter (#1455) | open a connection the deployment did not bind; put SQL text in an audit record (§3.9.4, `subject-of`) |
| `graphql` (#1429), `soap` (#1456) | the codec behind `kind=graphql` / `kind=soap`; the bytes are `http`'s | parse a protocol envelope itself — an adapter calls the codec, and the core sees neither |
| [`sftp`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/sftp.md) (#1457) | the SSH session and the file surface behind `kind=sftp`: the host-key verification, the path and link resolution against the bound root, the listing, the transfer plan and the SFTP status classification | hold a socket outside the `[link]` the adapter opened; re-implement a path resolution, a bound or an error class the module already decided |
| [`ftp`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/ftp.md) (#1458) | the RFC 959 control channel, its data connections and the same file surface behind `kind=ftp`: the reply reading, the data-endpoint check, the TLS posture check, the listing, the transfer plan and the reply classification | dial an address a reply named (`ftp.md` §2.2); implement TLS — it is `net`'s §3.6 upgrade, the one `http` uses |
| [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) | the one contract `sftp` and `ftp` instantiate: the seven verbs, the `[listing]`/`[entry]` elements, the resume plan the audit detail is built from, the bounds and the nine error classes | restate one of its sentences in §3.13 or §3.14, or flatten a plan's fields into a generic `option=` (RULED: 1430-d) |
| `ws` (#1086) | **nothing directly** — the frames behind `kind=stream` are `http.md` §3.7's and it is `http` that calls the codec. The kit re-raises `CXER69xx` unchanged (§3.15) | frame, mask or assemble anything itself; re-code a codec refusal into this band |
| [`imap`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) (#1462) | the session and the mailbox behind `kind=imap`: `select`, `search`, `fetch` and `sync`, the `(UIDVALIDITY, UID)` addressing and the `MODSEQ` the resume point reads, the folder list its discovery and its ingest both read, and the response classification — including `CXER5813`, the one refusal a walk answers directly (§3.16.2) | address a message by sequence number; re-parse a response the module parsed; re-code an epoch or size refusal into this band; walk, retry, budget, record or wait — every one of those is the kit's, once (I-4) |
| [`fabric`](../xap/fabric.md) (#1463) | the delivery layer behind `kind=bus`: the durable plane whose stream IS a journal stream, `publish`/`subscribe`/`ack` as the bytes, the consumer group and its store-persisted cumulative offset as the resume identity, the subscription vocabulary `bus.md` §2.2 owns, the §9.1 dead-letter policy the gateway declares, and the transient plane a `ack=none` gateway rides | add a delivery semantic to `cx-stdlib/bus` — §8 there is a hard constraint and this kind changes nothing of that module; invent a second durability story, a second dead-letter queue or a second offset store; wrap `fabric`'s §12.1 request–reply, which is a call and not a walk; walk, retry, budget, record or wait — every one of those is the kit's, once (I-4) |
| [`smtp`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) (#1462) | the session and the submission behind `kind=smtp`: `send` and `submit`, the `[envelope]` that is never derived from the headers, the `[smtp-reply]` the classification reads, the `EHLO` answer its discovery and its ingest both read, and the CRLF and dot-stuffing strictness of `smtp.md` §5.3 | synthesize an envelope from a message's headers — that is how a `Bcc` leaks (`smtp.md` §2.4); hold a second opinion about where a message ends; re-code a line-ending or size refusal into this band; own a send queue, a cadence or a wait |
| [`feature.cxs`](../xap/xap_schemas/feature.cxs) | `[gateway]`, `[paginate]`, `[verb via= idempotent= compensates=]` | add an attribute without a decision |
| [distribution spec](../xap/xap_feature_distribution_market.md) | §1.1 package kinds, §1.2 the runtime contract and the projection, §6.2 `pkg:` loading, §6.3 the deployment host and the CK-10 narrowing, §7 the lockfile | seal, sign, pin or install anything itself |
| the lockfile (distribution §7) | a connector's `requires` closure — `cx-connector` and its own — is hash-pinned in the one reproducible closure | resolve a dependency at runtime |

### §12.1. `authz` and the PEP

A connector verb reaches the PEP like any verb: ρ resolves it, the runtime
admits the emit, and only then does `apply` run. This module is never the
decision point for whether a verb may be emitted, and the only authority
question it answers is the mechanical one of §4.5.

### §12.2. `x/tools` and the MCP server

§5.1. The projection reads the feature's grammar; the adapter is in the platform group and this
module is not in its path.

### §12.3. Why there is NO dependency on `flow` (RULED: CK-6)

A connector feature's verbs are emitted by any emitter — a control on a surface,
an agent, a binding, a flow step — through one PEP; its ingestion runs on the
host's or runner's cadence with no run in existence; its `readout` serves
`GET /surface/<feature>` like any feature's. **Flow depends on features; a
feature never depends on flow.** A read-only connector feeding a dashboard must
not require a workflow engine it never calls.

**What a flow-driven consumer does instead.** Nothing different, and that is the
point: the consumer writes a flow whose steps name the connector's verbs
(`[do 'acme/submit-export']`, an `until` poll, `[do 'acme/download-export']`),
and each of those verbs stands alone without it. The async bulk-export pattern —
inventory row 23, the case that looks like a flow dependency — is three verbs
and an ordering; the flow supplies the ordering, the retry ladder, the approval
and the compensation, and a consumer without flow orders them from a script or a
surface. The ordering is the consumer's; the verbs are the connector's.

---

## §13. The example connector, end to end

One example, and exactly one (RULED: 1085-e, I-9). It is a demonstration of the
kit, not a connector CX operates: the system it speaks to is an in-tree mock.

### §13.1. The system

`acme` — a fictional REST API served by an in-tree `[?http-service]` on
loopback, with: an OAuth2 `client_credentials` token endpoint; a bearer-auth
alternative on a second gateway; a cursor-paginated `GET /v3/contacts` whose
third page carries no cursor; a `GET /v3/events` paginated by `Link` header; a
`POST /v3/contacts` that answers `429` with `Retry-After: 2` on the first
attempt; a per-minute window that answers `429` once exhausted; a `GET /v3/schema`
serving a JSON Schema; and a `GET /v3/flaky` that answers `503` twice and then
`200`.

Nothing about the mock is special-cased in this module. It exists so that one
document can show every mechanism reaching a real socket at once.

### §13.2. The feature — the whole of it

```cx
[feature name=acme version="1"
 [nouns
  [noun name=contact
   [field name=id type=text]
   [field name=email type=text]
   [field name=name type=text]]]
 [verbs
  [verb name=list-contacts effect=observe via=acme-api
   [summary 'List the contacts the tenant can see.']
   [intent [do :list-contacts [updated-since]]]
   [reads contact]]
  [verb name=create-contact effect=act scope=shared consequence=reversible
        via=acme-api idempotent=false
   [summary 'Create one contact. The vendor documents no idempotency key, so this verb declares none.']
   [intent [do :create-contact [email] [name]]]
   [writes contact]]]
 [source
  [gateway name=acme-api kind=http priority=1 auth=client-credentials rung=snapshot-diff
    [paginate style=cursor max-pages=50 path='/next_cursor' param=cursor]]
  [gateway name=acme-events kind=http priority=2 auth=bearer rung=snapshot-diff
    [paginate style=link max-pages=50]]]]
```

And `acme.cx`, in full — the code entry `ingest` emits:

```cx
[?lib 'cx-platform/connector' as=connector]

[?def apply scope=public impure [effects [read] [write] [net] [clock] [env]] [returns any]
     ($verb::string $intent::element $host::element)
  [$connector:apply $host 'acme' $verb $intent]]

[?def readout scope=public impure [effects [read] [net]] [returns element]
     ($host::element $t::datetime)
  [$connector:readout $host 'acme' $t]]
```

`$host` is the deployment context (`[host tenant='acme' [store …] [journal …]]`,
#1210 HC-1), `$intent` is the committed act itself, and `open` is idempotent per
`(deployment, feature, tenant)` — so `apply` opens on every call and pays for it
once. That file is what §6.3's ingest emits for any kind; the two bodies are the
kit's defaults, `connector:apply` (an observe verb walks, an act verb runs) and
`connector:readout` (the connector's own records on the host journal). That is
the deliverable of this kit stated as code: **a connector is a declaration** —
the two defs come with it (RULED: STREAM-1; cx-private#1481), and a connector
that wants a richer readout writes its own. Everything else — the token, the
walk, the 429, the window, the backoff, the record — is the engine's.

**The reference scenario runs under the deployment host (RULED: KIT-4, KIT4-1…3).**
The host boots the deployment binding from its document's `[runtime]` block, where
the `[secrets]`, `[authz]` and `[connectors]` rows stand beside the journal: it
opens the keystore in the served profile, so an `env` provider refuses at boot
(`xap-dist-081`), and opens every `[connector]` row for its tenant, so a binding
that refuses refuses at boot with every refusal listed (`xap-dist-082`). `$host`
then carries the keystore the host opened, and `open` resolves through it rather
than opening one of its own (`connector-351`). A verb that resolves a credential
declares `[write]`, because the resolution's record is appended to the host's
journal (`connector-353`). The scenario's transcript is what the host observes —
its acks, its readout and the records on its journal — and is graded by
`reference/connectors/crm-rest/scenario/`, one host per tenant. Both reference scenarios run so
(RULED: OPXAP-1): `reference/connectors/order-pipeline/scenario/` boots one host over the
three features its flow orders and takes each step as an act through `POST /intent`, and a
`kind=bus` gateway bound to an embedded fabric is performed over the fabric the host composed
over its own journal and handed to `open`, so the committed acts, the bus's messages and
every connector record of all three kinds land on that one journal
(`test_connectors_context_hands_the_kit_the_embedded_fabric`, and the transcript of
`reference/connectors/order-pipeline/scenario/`).

**A list verb's act walks every page, on both faces (RULED: WALK-1):** whether
a program calls `apply` or the deployment host performs the act through
`POST /intent`, an observe verb's `apply` is the kit's `walk` — every page
under §2.2's one stop rule, `[seen]` and `max-pages=` — and answers those
pages, or the walk's err and no pages when a bound, a cycle or a spent budget
stopped it (I-6), so the host and a program answer the same list
(`crm-rest-013`, `crm-rest-014`, `orders-db-009`, `connector-354`, and the
host's transcript in `reference/connectors/crm-rest/scenario/`).

### §13.3. What the corpus grades against it

| Mechanism | Hermetic case (Ring 1, `enforced` once the module lands) | Live case (`gate=pending`, `connector_live_test.v`) |
|---|---|---|
| OAuth2 client credentials | the `[request]` `plan` builds carries `[auth scheme=client-credentials handle=…]` and no value; `token`'s cadence decided by `$now` | a real token from the mock's token endpoint |
| Bearer | the header `plan` sets for `auth=bearer` | the same, over the socket |
| Cursor pagination | three recorded pages → `:continue`, `:continue`, `:stop :absent` | the same three pages over the socket |
| `Link` pagination | a recorded `Link: <…>; rel="next"` → `:continue`; its absence → `:stop :absent` | the same |
| A 429 with `Retry-After: 2` | `classify` → `[err code=cx-err:CXER6307 status=429 retry-after=2s]` | the retry taken, the elapsed wait ≥ 2s |
| A rate-limit window | `budget` over a ledger and `$now` at the window's edge | the mock's own 429 after the window is spent |
| Retry with backoff | the `[on …]` predicate `classify` feeds; `code.md` §10.2.1.1's curve | two 503s then a 200, three attempts |
| Schema discovery | a recorded schema document → `[schema …]`; the bombs of §8.6 | the document fetched from the mock |

---

## §14. Decisions, collected

### §14.1. Decisions already ruled, and where each is normative here

| Decision | Where it is normative in this document |
|---|---|
| **CK-1** a connector IS a feature package | I-1, §1, §2.8 |
| **CK-2** the transport lives in `[source] [gateway]`; shape in the feature, binding in the deployment | I-2, I-3, §2.1, §4.6 |
| **CK-3** one command def projected per verb; `[verb idempotent= compensates=]` | I-11, §1.3, §5.4 |
| **CK-4** OpenAPI ingestion is a build-time pure transform producing an archetype | §6.3 |
| **CK-4b** ingestion never infers `idempotent=` | I-8, §5.4, §6.3 |
| **CK-5** the engine is a library package the feature `requires`; the resilience directives are not its code | I-4, §2.8, §3.1 |
| **CK-6** a connector feature does not depend on `flow` | I-10, §12.3 |
| **CK-7** `client_credentials` lands in `oidc` | §2.5, §3.5 |
| **CK-8** `[?retry]` honors `retry-after=` on the err | §3.3, §1.3 |
| **CK-9** `[paginate style= max-pages= …]`, four closed styles, one stop rule | §2.2, §3.2 |
| **CK-10** per-feature network reach by the deny narrowing | I-12, §4.5 |
| **1085-e** CX owns protocols and the kit; one example connector plus what CX needs internally | I-9, §1.1, §13 |
| **1430-c** the kit EXECUTES `http`, `db`, `graphql`, `soap` and `sftp`; each non-`http` kind is an adapter behind §3's one contract | §1.1, §2.1, §3.9, §15 rows 35–38 |
| **1430-e** the executable set is every connection type with a protocol module this release — `ftp`, `webhook`, `stream`, `mail` and `bus` join the five; the kinds CX has no client for are the catalog #1464 carries | §1.1's table, §2.1, §3.9, §15 rows 39–43 |
| **1455-a** `kind=db` executes every `db_access` backend the build carries, and the backend list is itself a declared-by-adapter registry inside `db_access` | §1.1's table (`db` row), §3.9.3 row 1, §3.8 with #1455 |
| **1430-d** the kit is an OPEN adapter contract — the core owns seven loop invariants, the adapter declares seven kind-specific things, and adding a kind changes nothing in the core | I-13, §2.1, §2.2, §3.9, §4.6, §8, §10.1, §9's `CXER6326` |
| **1494-a** `db_access`'s run-time failure carries the backend's state code as a first-class attribute, and `kind=db`'s classifier reads that attribute and never the message | §3.8.3's last paragraph, with `db_access.md` §6.1 |

### §14.2. The questions this document had to answer, the answer taken, and the trigger

| # | Question | Answer taken here | Trigger to revisit |
|---|---|---|---|
| 1 | Where do the retry and rate-limit PARAMETERS live, given CK-2 did not put them on `[gateway]` and CK-5 says they are declared directives? | the deployment binding (§2.3, §4.6): shape in the feature, operational envelope in the deployment — so no connector writes resilience code and no schema attribute is invented | a consumer showing a vendor whose retry envelope is a property of the API rather than of the deployment |
| 2 | Is `cx-connector` the same artifact as `cx-platform/connector`? | no: the module is the implementation, the library package is its distribution-plane face and adds nothing (§2.8) | a decision that the engine should not be a stdlib module at all |
| 3 | Where does the example connector's package live in the tree? | beside the other in-family reference feature packages (`reference/`), not under `x/` — which is the experimental MODULE tier, not a feature tree (§15 row 34's grep) | #1427's tree move, which may name a new home for reference packages |
| 4 | Does this kit claim memory or CPU isolation between co-hosted connectors? | no (§3.7) — it claims capability reach, budget and the directive envelope, and says so | a host that acquires per-feature resource accounting |
| 5 | Is a `Retry-After` ceiling this module's to set? | yes, at 5 minutes, clamped and recorded (§3.3, §8) — an unbounded server-dictated sleep is a denial of service the server can order | a vendor documenting a legitimate longer backoff, which a deployment lowers a ceiling for and never raises |

### §14.3. What this document does NOT change, and flags instead

- `feature.cxs`'s `[gateway]` and `[paginate]` elements are not yet split into
  a core and a kind fragment the way §3.9.3 requires: the schema still carries
  `doc=` on `[gateway]`, hangs `[elem paginate]` off it, and closes
  `[paginate style=]` to `http`'s four styles. Making that edit — and deciding
  how a kind's fragment is expressed in a `.cxs` at all — is a schema decision
  1430-d states the rule for and this document does not have. §1.3 carries the
  landing and what `validate` does meanwhile.
- `x/tools.md` §3's feature-verb row says `idempotent` is `false` because "the
  grammar declares none"; `feature.cxs` now carries `[verb idempotent=]`
  (CK-3). Whether the verb lane reads it is a decision this document does not
  have.
- `code.md` §10.2.1's implementation-status note names the connector campaign
  (#1334) as where the `retry-after=` read lands. This document depends on it
  (§1.3) and does not move it.

---

## §15. Completeness checklist — the 34-row inventory re-verified on TODAY's tree, plus the nine non-`http` kinds of 1430-c and 1430-e

`design/728/connector_target_inventory_2026_09_06.md` scored 34 requirements
before any decision was taken. Every **W** and **S** row is re-checked below
against the tree this branch carries — `861ca66ec` plus this branch's merge of
the head at `6f3db4364` (#1427 phase 1, INT-7) — by grep, because the inventory
predates the CK-7, CK-8, CK-9, CK-10, #1331 and #1332 landings. **T** = works today with
shipped surfaces · **S** = spec'd or ruled, lands in a named place · **W** =
needs a named addition · **N** = wrong tool, the right one named.

| # | Requirement | 09-06 | Today | The grep, and where this document answers it |
|---|---|---|---|---|
| 1 | HTTP verbs with headers, query, body | T | **T** | `stdlib/http.cx` `get`/`post`/`put`/`del`/`patch`/`head`/`options`/`request`/`send`. §12 |
| 2 | Build and normalize URLs; encode query | T | **T** | `stdlib/url.cx` `parse`/`build`/`join`/`normalize`/`query-encode`. §12 |
| 3 | JSON bodies | T | **T** | `stdlib/json.cx` `parse`/`emit`. §12 |
| 4 | Form-encoded bodies | T | **T** | `url:query-encode` + `http`. §6.1 `plan` |
| 5 | Multipart upload | T | **T** | `http` + `stdlib/mime.cx`. §6.1 `plan` |
| 6 | CSV payloads | T | **T** | `stdlib/csv.cx`. Not this module's; a verb's body codec is the feature's |
| 7 | Retry with exponential backoff on 5xx | S | **T** | #1331 CLOSED: `retry_backoff_ns` / `retry_jitter_ns` in `vcx/code/eval.v`, four strategies and four jitter modes, `code.md` §10.2.1.1. §2.3, §3.1 |
| 8 | Honor a 429 `Retry-After` | S | **S** | the RULE is normative (`code.md` §10.2.1, RULED CK-8); the evaluator does not yet read the attribute (§10.2.1's own status note). This module sets it correctly today. §3.3, §1.3 |
| 9 | Client-side rate limiting | T | **T** | `[?rate-limit]`, `code.md` §10.2.5. §2.4, §3.4 |
| 10 | Circuit-break a failing endpoint | T | **T** | `[?circuit-breaker]`, `code.md` §10.2. §3.1 |
| 11 | Per-request timeout | T | **T** | `[?timeout]`. §3.1 |
| 12 | API-key auth in a header | T | **T** | `http` headers + the binding. §2.5 `api-key-header` |
| 13 | HTTP Basic | T | **T** | `http`. §2.5 `basic` |
| 14 | Bearer from OAuth2 `client_credentials` | W | **T** | LANDED: `stdlib/oidc.cx:18` `client-credentials`, `oidc.md` §3.2, `CXER5306`. §2.5, §3.5 |
| 15 | Credentials never inline | S | **S** | the handle is a capability the PEP sees — `cx-platform/secrets`' resolve seam (RULED: SEC-1, #728-6); this document holds the line with `CXER6310`/`CXER6309`/`CXER6311` and §4.2 |
| 16 | Token refresh before expiry | S | **T** | `oidc:refresh` ships and honors rotation; a machine grant is re-MINTED, and §3.5 is the cadence the inventory said the engine must call |
| 17 | HMAC request signing | W | **S** | `crypto` has every primitive; what was missing is naming a scheme in a declaration — §2.6 names two and `sign` (§6.1) is the pure surface. Lands with the implementation |
| 18 | Cursor pagination | W | **S** | LANDED in the schema: `feature.cxs` `[paginate style=cursor path= param=]`. Semantics §2.2, algorithm §3.2 |
| 19 | Page-number pagination | W | **S** | `feature.cxs` `[paginate style=page param= start= size-param= size=]`. §2.2 |
| 20 | Offset/limit pagination | W | **S** | `feature.cxs` `[paginate style=offset …]`. §2.2 |
| 21 | `Link: rel="next"` pagination | W | **S** | `feature.cxs` `[paginate style=link]`. §2.2, and the `Link` bounds of §8 |
| 22 | Stop-condition, empty page vs null cursor | W | **S** | ONE rule for all four styles, four named reasons. §2.2, §3.2, §7.2 |
| 23 | Async bulk export — submit, poll, download | S | **S** | a FLOW over three ordinary verbs (WF-18's `until`); the runner's own landing. §12.3 states what a consumer without flow does |
| 24 | Webhook receipt with signature verification | S | **S** | `crypto` verifies; the binding is `[on webhook path=]` (RULED: WF-29) — `vcx/cmd/flow_serve.v:123` lists `webhook` among the runner's kinds. Not this module's: an inbound binding is not an outbound gateway |
| 25 | Sandbox vs production base URLs | W | **S** | answered by CK-2's split and specified here: no `base-url=` on a gateway, the binding is deployment data. §2.1, §4.6 |
| 26 | Per-tenant credentials for one definition | W | **S** | one package, forty bindings. §4.1, §4.2; the handle-as-capability half is #728-6 |
| 27 | Discover a schema and validate against it | T | **T** | `stdlib/jsonschema.cx` `validate`/`violations`. The fetching half is §3.6 |
| 28 | Custom fields discovered per tenant | W | **S** | specified here as `describe` (§3.6) with §8's bounds and §5.2's agent consequence; lands with the implementation |
| 29 | Upsert-by-external-id | N | **N** | still not the engine's: an endpoint either has it or does not, and the RECIPE expresses it. §7.5 |
| 30 | Incremental sync by watermark | S | **S** | #728 component 3, specified in `sync.md` (#1434, RULED: 1434-a): the per-source watermark, three capture modes, content-address dedup — over this kit's source contract; code follows this kit's (RULED: 1434-c). §6.5 says why no verb here |
| 31 | Dead-letter a poison record | T | **T** | `stdlib/fabric.cx` DLQ |
| 32 | Correlate a call across hops | S | **S** | #728 component 6, unstarted. §4.4's record carries the tenant, the gateway and the verb, which is the correlation this module can honestly hold today |
| 33 | A connector's verbs callable as flow acts | S | **S** | the projection rule is normative (distribution spec §1.2, RULED CK-3); the loader projection is unimplemented. I-11, §1.3 |
| 34 | Ingest an OpenAPI document | W | **S** | specified here as a pure build-time transform (§6.3) with its own refusals and bounds; lands with the implementation. The example package's home is `reference/` — `x/` holds the experimental MODULE tier (`x/*.cx`, `cx-x/<name>`, std-lib README §3.3), not feature packages (§14.2 row 3) |
| 35 | Execute a DATABASE as a connector transport — a row/page walk as a query with a cursor column | — | **S** | RULED: 1430-c. The protocol module exists (`core/db_access.md`, the `$sql-*` verbs, the `[sql-db]` handle of its §3), so the addition is an adapter and no new module: §3.8 with #1455, corpus section, `vcx/platform/stdlib_connector_db.v`. The contract it plugs into is §3.9; the harness it must pass is §10.1 |
| 36 | Execute a GRAPHQL endpoint as a connector transport | — | **S** | RULED: 1430-c (GQL-1's placement stands). A Ring 1 codec module `graphql` (#1429, pulled into v0.18) plus the `kind=graphql` adapter, §3.11. Its pagination style is a connection's `pageInfo` (§2.2); its classification reads the `errors` member of a 200 body, which is why `classify-of` receives an opaque `[outcome]` and not a status (§3.9.5) |
| 37 | Execute a SOAP service as a connector transport | — | **S** | RULED: 1430-c. A Ring 1 codec module `soap` — envelope, faults, WS-Security header construction over `saml`'s shipped c14n/xmldsig core, never a second signer (#1456) — plus the `kind=soap` adapter, §3.12. The transport is `http`'s; WSDL ingestion is §6.3's twin and inherits CK-4b |
| 38 | Execute an SFTP drop as a connector transport | — | **S** | RULED: 1430-c. The platform group's `sftp` ([`sftp.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/sftp.md), #1457, `cx-stdlib/sftp` → `cx-platform/sftp`) instantiating [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md), plus the `kind=sftp` adapter, §3.13 with its corpus section `connector-700 … 749`. It is the kind that exercises the contract's edges — a listing as a page, a transfer with bytes and a duration instead of items, and a path root as well as a host as the things `confine` protects, which is why it is the one kind carrying TWO escapes (§3.9.5, §3.13.7). Its transport is a named decision the owner takes before code (`sftp.md` §1.3) |
| 39 | Execute an FTP / FTPS drop as a connector transport | — | **S** | RULED: 1430-e. The platform group's `ftp` ([`ftp.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/ftp.md), #1458, `cx-stdlib/ftp` → `cx-platform/ftp`) instantiating the SAME [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md), plus the `kind=ftp` adapter, §3.14 with its corpus section `connector-800 … 849`. One contract, two protocols: its `listing` style, its bounds, its `subject=` projection and its harness instantiation are `sftp`'s, and what differs is the second connection the peer addresses (the bounce) and a confidentiality that is negotiated rather than inherent (§3.14.8) |
| 40 | Receive an inbound webhook as a connector transport | — | **S** | RULED: 1430-e. `kind=webhook` (#1460) over the shipped `[?http-service]`, inside `connector`: §3.10 with #1460, corpus section, `vcx/platform/stdlib_connector_webhook.v`. The signature verification is `crypto`'s, reached through §2.6's verify direction, and the binding is `[on webhook path=]` (row 24) — what is new is that an inbound port is a gateway row like any other, and that the walk is the inbound queue and §3.4's window is read in reverse |
| 41 | Consume a WebSocket or SSE stream as a connector transport | — | **S** | RULED: 1430-e, INT-19. `kind=stream` (#1461) over `http`, inside `connector`: **§3.15** with this branch, corpus section `connector-900 … 949`, `vcx/platform/stdlib_connector_stream.v`. The transport is `http`'s — §3.6's SSE surface ships and §3.7's WebSocket upgrade lands with #1086 — and the FRAMES are a new Ring 1 codec `cx-stdlib/ws` (`stdlib/ws.md`, band `CXER6900–6999`), the `xsp` precedent of a frame spec'd apart from its carriers. The prediction this row made holds: the walk has no page count, its pagination style is the RESUME TOKEN and its bounds are a duration, a byte budget and a reconnect count beneath §8's ceiling (§3.9.5, §3.15.7). It adds NO code to this module's band |
| 42 | Read and send mail as a connector transport | — | **S** | RULED: 1430-e. The `mail` row lands as TWO adapters, because a mailbox and a submission server are two transports and not one: `kind=imap` (§3.16, corpus `connector-1000 … 1049`, `vcx/platform/stdlib_connector_imap.v`) and `kind=smtp` (§3.17, corpus `connector-1100 … 1149`, `vcx/platform/stdlib_connector_smtp.v`), both #1462, both inside `connector` over the shipped modules and neither a new module. `imap` is the first source whose SOURCE can declare the cursor space void — a `UIDVALIDITY` change is a refusal and not a stop, and the walk reseeds — and `smtp` is the first SINK, where a verb is a delivery, the walk is one page, the classification is the 4xx/5xx split and the wait is declared because the protocol carries none. CX hosts no mailbox (1085-e); this is a connector to someone else's. Neither adds a code to this module's band |
| 43 | Consume a message bus as a connector transport | — | **S** | RULED: 1430-e. `kind=bus` (#1463) over the shipped `fabric` and the NATS bridge, inside `connector` and no new module: **§3.18** with this branch, corpus section `connector-1200 … 1249`, `vcx/platform/stdlib_connector_bus.v`. It is the first kind whose page ARRIVES rather than being fetched, so its position exists twice — the walk's continuation is the stream sequence (JetStream's today) and the group's committed offset is the resume point above it — and `ack=` is the declaration that says how far apart the two may drift. The poison message and the redelivery storm are its named attacks and `fabric.md` §9.1's dead-letter policy is the answer, declared on the gateway. `cx-stdlib/bus` is untouched (`fabric.md` §8). Kafka, AMQP and MQTT are declared backends INSIDE this kind (1430-d, the 1455-a precedent), each its own issue when scheduled and each carrying a proposed client route the owner decides then (§3.18.1); the kinds CX has no client for at all are the catalog #1464 carries, none of them in v0.18. It adds NO code to this module's band |

**The tally, today: 16 T · 26 S · 0 W · 1 N** over 43 rows (rows 1–6, 7, 9–14,
16, 27, 31 are T; 8, 15, 17–26, 28, 30, 32–43 are S; 29 is N). Rows 35–43 are
the nine non-`http` kinds of §1.1 (RULED: 1430-c, 1430-e), added to the
2026-09-06 inventory rather than scored against it — the inventory asked what
an HTTP connector needs and never asked whether the kit executes a database, a
file drop, a mailbox or a bus, which is the question 1430-c and 1430-e
answered.
**Every W row of 2026-09-06 is
gone**: two became T as code landed (14 `oidc:client-credentials`, 7 the backoff
computation), five became S as schema landed (18–22 `[paginate]`), and five are
answered by this document with a named place, a refusal and a graded case family
(17, 25, 26, 28, 34). Row 16 moved S → T with `oidc:refresh` shipping and §3.5
supplying the cadence the inventory said the engine must call. **No requirement
of the inventory is unanswered**, and every S row names the spec or the issue
that carries it.

*(The 2026-09-06 tally's own row lists and counts disagree — it prints "12 T"
over thirteen row numbers and "12 W" over eleven — which is why this table
re-derives every verdict from a grep rather than from that table's arithmetic.)*

---

**End of `cx-platform/connector` §1–§15.**
