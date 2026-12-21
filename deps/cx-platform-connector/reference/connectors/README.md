# `reference/connectors` — the connector kit, taught end to end by seven examples against in-tree mock systems

**Status:** design document. Authored 2026-09-14 for **#1465** under **RULED: 1430-f**
(the owner's set of seven), on **RULED: 1430-c** (the five executable kinds),
**RULED: 1430-d** (the kit is an open adapter contract), **RULED: 1430-e** (ftp,
webhook, stream, mail, bus join the executable kinds), **RULED: 728-CK-1 … CK-10**
(a connector IS a feature) and **RULED: 1085-e** (CX owns the protocols and the kit,
not a vendor's connector).

**No connector code lands with this document.** This is the contract the owner reads
BEFORE any example is built; each example is then its own issue, opened when its kind
lands (§6). Nothing here is a module, a spec section or a corpus row: the normative
text is [`connector.md`](../../spec/03-approved/platform/connector.md),
[`sync.md`](../../spec/03-approved/platform/sync.md),
[`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) and
[`fabric.md`](https://github.com/cx-home/cx-platform-fabric/blob/main/spec/03-approved/platform/fabric.md), and this document only says
what the reference set demonstrates of them, where, and how it is graded.

**Every system these examples speak to is in this tree.** No vendor is named, no
vendor is reached, no credential exists. That is not a limitation of the examples —
it is invariant **I-9** of `connector.md` made visible: a consumer can build a
connector to any system CX has never heard of using nothing but the vocabulary, the
protocol modules and the deployment binding, and these seven are the worked proof of
it (§7).

---

## §1. What the set teaches — the axes, as a matrix

The set exists to make one claim checkable: **every axis of the kit is demonstrated
by at least one example, and every example demonstrates something no other does.**
Two tables carry the thirteen axes; the third names each example's unique
contribution, which is the rule that keeps the set from growing a redundant member.

### §1.1. The transport axes

| Example | `kind=` | Auth scheme(s) | Pagination style | Discovery | Audit `[detail]` vocabulary |
|---|---|---|---|---|---|
| **crm-rest** | `http` | `client-credentials` on the primary gateway, `bearer` on the events gateway | **all four of §2.2**: `cursor` (contacts), `link` (events), `page` (orders), `offset` (the audit feed) | a JSON Schema document fetched by `describe` (§3.6) | `[outbound gateway= verb= method= status= attempts= pages= tenant= bytes=]` — the core record of §4.4 |
| **orders-db** | `db` | the backend's own handle through §4.2's chain (`auth=basic`, the value in the deployment) | **cursor column** — a keyset walk over `(updated_at, id)`, the `cursor` style with `path=` naming the column | the information schema, bounded | adds `[db table= statement=:select rows= isolation=]` — the qualified table, never the SQL text (#1455, I-5) |
| **order-pipeline** | none of its own — it composes `crm-rest`, `orders-db` and a `bus` gateway | inherited from the two connectors; the bus gateway's `auth=none` on a loopback binding | the bus stream **sequence** (the `kind=bus` adapter's own style, #1463) | none — every shape it uses is already declared | adds `[bus subject= group= ack=:cumulative sequence=]`, plus one `flow-transition` per step |
| **file-drop** | `sftp` **and** `ftp` behind ONE feature (I-3) | `sftp`: a password (or a public key) through the handle chain; `ftp`: `basic`, and anonymous as a declared scheme | the **directory listing** as the walk (#1457/#1458's shared file-surface contract) | the listing IS the discovery — there is no schema document | adds `[file host= path= bytes= resumed= mode=]` — host and path, never a file's content |
| **legacy-soap** | `soap` (the codec; the transport is `http`'s) | `username-token` — the kind's own scheme, a `:digest` WS-Security UsernameToken whose form is the `[security]` posture | `cursor` — the continuation is a token inside the response envelope body | **WSDL** ingested into a package skeleton, the SOAP twin of §6.3's OpenAPI transform | adds `[soap action= operation= version= service= port= outcome= status= fault-code= fault-subcode= message-id=]` |
| **graphql-catalog** | `graphql` | `api-key-header` | the **connection** style — `pageInfo.endCursor` + `hasNextPage`, registered by the adapter under §2.2's one stop rule | **introspection** | adds `[graphql operation= kind= path= address= outcome= status= errors= codes= fields= cursor=]` — the operation NAME is first-class, never flattened (1430-d) |
| **inbound-webhook** | `webhook` — the only INBOUND example | `signing=hmac-sha256-header`, in the **verify** direction (#1460) | none: the adapter's walk is the inbound queue | none — the route is declared by the feature, never discovered | adds `[inbound route= delivery-id= verified=true replayed= queue-depth=]` |

### §1.2. The deployment axes

| Example | Environments | Tenants | `sync` | `flow` | `fabric` | Inbound | Agent surface |
|---|---|---|---|---|---|---|---|
| **crm-rest** | **two deployments over one package** — `deploy/sandbox.cx` and `deploy/production.cx` differ in base URL, credential handles, budgets and a TIGHTENED bound | **two**, each with its own credential handle, its own budget and its own token cache | — | — | — | — | six verbs project as six tool descriptors; every one carries a `[summary]`, and a verb without one refuses `CXER6325` before an agent ever sees it |
| **orders-db** | two (a sqlite file per environment; the production document also shows a `postgres://` binding, not booted in the pipeline) | one | **`[capture mode=polling-diff kind=instant]`** — the watermark, the dedup index, the horizon; deltas land in `journal` on the feature's adapter stream at `rung=snapshot-diff`, and a `live` view reads them | — | — | — | two verbs; the `list-orders` descriptor's input schema carries the `since` slot |
| **order-pipeline** | two — the sandbox binds both connectors' sandbox deployments and an embedded fabric; production binds the NATS bridge | one tenant per run; the run's authority is the tenant's | reuses the crm source's capture — the flow's first step advances the watermark, so a second run pulls only what changed | **the whole example**: steps, `needs=` order, a `pivot=`, a compensation, one `by=:principal` approval act with `deadline=` and an `[escalate]` ladder | **publish AND consume** through `kind=bus` — the connector publishes the order event, a second gateway consumes it back, and the round trip is what the scenario asserts | — | the approval step is the agent-visible one: an agent may PROPOSE it and never admit it (§4.4) |
| **file-drop** | two (the sandbox boots the in-process servers; production names a host and a known-hosts handle) | one | `[capture mode=polling-diff kind=content]` — a drop directory has no cursor, so the content address IS the version | — | — | — | one verb per file operation; `get` is `effect=observe`, `put` is `effect=act` |
| **legacy-soap** | two | one | — | — | — | — | the WSDL-ingested skeleton's verbs carry an authoring TODO per act verb and refuse `attempts=` until a person declares `idempotent=` (I-8) |
| **graphql-catalog** | two | one | — | — | — | — | the operation name reaches the descriptor's `[meta]`, so an agent's tool list distinguishes two verbs over one endpoint |
| **inbound-webhook** | two (the sandbox mounts the route on a loopback `[?http-service]`; production mounts it on the deployment's own service) | **two** — a delivery is attributed to a tenant by the route's binding, and one tenant's flood spends only its own window | — | — | the received event is published onto a fabric stream in the production binding (declared, not booted in the graded scenario) | **yes — the whole example** | no outbound verb to project; the feature's `readout` is what an agent reads |

### §1.3. What only this example teaches

| Example | The sentence no other example can make |
|---|---|
| **crm-rest** | all four http pagination styles, both token-bearing auth schemes, two environments and two tenants over ONE sealed package, and the `429` + `Retry-After` + backoff + budget interaction in one transcript |
| **orders-db** | a gateway with **no base URL at all** — the binding is a backend handle — and the sync watermark, the journal landing and the live view over it |
| **order-pipeline** | three modules ORCHESTRATED: a flow's steps are two connectors' verbs, the effects travel a bus, one step is irreversible, one is reversed, one waits on a person |
| **file-drop** | **two transports, one feature** (I-3) and one file-surface contract instantiated twice — a feature written against a drop directory does not know which of sftp and ftp carried it |
| **legacy-soap** | a **codec** kind: the envelope, the fault table and the WS-Security header are the adapter's, the bytes are still `http`'s, and a WSDL becomes a package skeleton with no network |
| **graphql-catalog** | a kind that registers its OWN pagination style and its own audit detail under the engine's one stop rule — 1430-d's "declared by the adapter, enforced by the engine" made concrete |
| **inbound-webhook** | the kit's inbound direction: signature VERIFICATION, replay dedup, back-pressure as `429` + `Retry-After` toward the sender, and the engine's budget arithmetic run in reverse |

### §1.4. The axes this set does NOT cover, stated rather than implied

- **`mode=log` capture** (`sync.md` §3.4) as an example of its own. sqlite keeps no log, so
  its log is the change table the kit installs from the declaration (`sync.md` §3.4.1,
  cx-platform-connector#27): `orders-db`'s mock host builds the package with its gateway's
  capture swapped to `mode=log` (`mock/orders-host.cx`'s `log-feature`), and `sync`'s corpus
  grades it there (`sync-27-004` … `012`). postgres's log — logical decoding through a
  replication slot the kit makes (`sync.md` §3.4.2) — is graded against a REAL server in
  `connector_db_postgres.cxd` (`connector-27-100` … `107`, cx-platform-db's real-server
  step); mysql's binlog is the later slice of #27. A logical-replication mock is a protocol
  implementation, not a fixture, so no example in this set reads one.
- **`kind=stream`** (#1461) and **`kind=mail`** (#1462). Both are v0.18 kinds; neither is
  in the owner's set of seven. They are covered by their own corpora and by the adapter
  conformance harness (§5.4), and an eighth and ninth example is a decision for the
  owner, not a gap this document fills.
- **`mode=provider-delta`**. Declared and graded by `sync`'s corpus; no mock in this set
  serves a provider delta token, because inventing one would be inventing a vendor.

---

## §2. The seven examples

Every example has the same shape, so an operator who has read one can read all seven:

```
reference/connectors/<name>/
  package.cxd            ⊢ package.cxs   the manifest: needs [gateways kind=…], requires cx-connector
  <name>.feature.cxd     ⊢ feature.cxs   nouns, verbs, [source [gateway …]]
  <name>.cx                              apply / readout — the code entry the ingest emits (connector.md §6.3, §13.2)
  <name>.test.cxd                        acceptance fixtures (requirements ARE the tests)
  deploy/sandbox.cx                      the deployment document: base URL, handles, budgets, envelope
  deploy/production.cx                   the same package, a different set of facts
  mock/<system>.cx                       the in-tree system this example speaks to
  scenario/run.sh                        the driver: boot the mock, drive the connector, print exit codes
  scenario/expected.txt                  the pinned transcript
```

The `scenario/` pair is the grading unit (§5.1) — the same contract
`examples/platform/` already carries, so nothing new is invented to run these.

### §2.1. `crm-rest` — the REST example, and `connector.md` §13's worked case

**The mock system.** `mock/crm.cx`: an in-tree `[?http-service]` on loopback, exactly
`connector.md` §13.1's endpoint set, with two additions that carry the two pagination
styles §13.1 does not reach. It is documents plus minting — no store, no clock beyond
the one the window needs.

```cx
[?lib 'cx-stdlib/json' as=json]
[?lib 'cx-stdlib/env' as=env]

[?def contacts-page scope=public pure [returns element] ($cursor::string)
  [?match $cursor
    [?when '' [page [next 'c2'] [items [contact [id 'c-1'] [email 'ada@example.test']]]]]
    [?when 'c2' [page [next 'c3'] [items [contact [id 'c-2'] [email 'grace@example.test']]]]]
    [?else [page [items [contact [id 'c-3'] [email 'linus@example.test']]]]]]]

[?def main scope=public impure [effects [read] [net] [clock]] [returns element] ($port::int)
  [?http-service on=http port=$port name=crm-mock
    [bind-host '127.0.0.1']
    [block true]
    [resource [post '/oauth/token'] [$json:emit [token [access-token 'mock-token'] [expires-in 300]]]]
    [resource [get '/v3/contacts'] [$json:emit [$contacts-page [$env:var 'CX_CRM_CURSOR']]]]
    [resource [get '/v3/events'] [$json:emit [events]]]
    [resource [get '/v3/schema'] [$json:emit [schema]]]
    [resource [get '/v3/flaky'] [$json:emit [ok true]]]]]
```

The mock is booted by `scenario/run.sh` in a second process, on a port the driver
picks, with the exact grant `--allow-net=127.0.0.1:<port>` — a bare `--allow-net` does
not reach loopback (`net.md` §4.5), and the `examples/platform/sso/deployment`
scenario already proves the shape.

**The feature document.** `connector.md` §13.2's example, widened to carry the four
pagination styles and both auth schemes:

```cx
[feature name=crm-rest version="1"
 [summary 'A fictional CRM over REST, served by an in-tree mock.']
 [nouns
  [noun name=contact
   [field name=id type=text]
   [field name=email type=text]
   [field name=name type=text]]
  [noun name=order
   [field name=id type=text]
   [field name=contact-id type=text]
   [field name=total type=decimal]]
  [noun name=event
   [field name=id type=text]
   [field name=kind type=text]]
  [noun name=audit-entry
   [field name=id type=text]
   [field name=action type=text]]]
 [verbs
  [verb name=list-contacts effect=observe via=crm-api path='/v3/contacts'
   [summary 'List the contacts this tenant can see.']
   [intent [do :list-contacts [updated-since]]]
   [reads contact]]
  [verb name=create-contact effect=act scope=shared consequence=reversible
        via=crm-api idempotent=false path='/v3/contacts'
   [summary 'Create one contact. The vendor documents no idempotency key, so this verb declares none.']
   [intent [do :create-contact [email] [name]]]
   [writes contact]]
  [verb name=list-orders effect=observe via=crm-api path='/v3/orders'
   [summary 'List this tenant orders, paged by page number.']
   [intent [do :list-orders [since]]]
   [reads order]
   [paginate style=page max-pages=20 param=page start=1 size-param=per-page size=50]]
  [verb name=list-events effect=observe via=crm-events path='/v3/events'
   [summary 'List the change events, walked by the Link header.']
   [intent [do :list-events]]
   [reads event]]
  [verb name=list-audit effect=observe via=crm-api path='/v3/audit'
   [summary 'List the CRM audit feed, paged by offset.']
   [intent [do :list-audit]]
   [reads audit-entry]
   [paginate style=offset max-pages=10 param=offset size-param=limit size=2]]
  [verb name=probe-flaky effect=observe via=crm-api path='/v3/flaky'
   [summary 'Probe the endpoint that answers 503 twice and then 200, so the retry ladder reaches a socket.']
   [intent [do :probe-flaky]]
   [reads event]]]
 [source
  [gateway name=crm-api kind=http priority=1 auth=client-credentials rung=snapshot-diff
    doc='the primary REST channel'
    [paginate style=cursor max-pages=50 path='/next' param=cursor]]
  [gateway name=crm-events kind=http priority=2 auth=bearer rung=snapshot-diff
    doc='the change feed, a separate credential'
    [paginate style=link max-pages=50]]]]
```

Six verbs, not four (RULED: KIT-1) — between them they walk all four of §2.2's http
pagination styles (`cursor`, `link`, `page`, `offset`) and reach the retry ladder
(`probe-flaky`), so every mock endpoint is exercised.

**The two defs, in full** — the code entry the kit's ingest emits for any connector (connector.md §6.3, §13.2; RULED: STREAM-1, cx-private#1481), so a connector is a declaration only. A list verb walks (RULED: WALK-1): `connector:apply` performs an observe verb as the kit's walk and answers every page — or the walk's err, never a clipped list — whether a program calls it or the host performs the act, and the one act as one call; the kit's `observes` and `listed` are the two pure questions it answers through (`crm-rest-013`, `crm-rest-014`). `connector:readout` is what the connector did — its records on the host journal's `cx:audit` stream, calls and refusals — never a re-read of the CRM:

```cx
[?lib 'cx-platform/connector' as=connector]

[?def apply scope=public impure [effects [read] [write] [net] [clock] [env]] [returns any]
     ($verb::string $intent::element $host::element)
  [$connector:apply $host 'crm-rest' $verb $intent]]

[?def readout scope=public impure [effects [read] [net]] [returns element]
     ($host::element $t::datetime)
  [$connector:readout $host 'crm-rest' $t]]
```

A connector whose readout says more — the other examples fold what they ingested
(`journal:fold` with the pure counter and `valid-at=`, RULED: KIT-3, journal.md
§3.4) — writes its own `readout`, and its own `apply` where an act needs shaping;
the generated entry is the floor, not a ceiling.

**The deployment binding.** Two documents, one package. The sandbox:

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
       [budget max=600 per=1m]]
     [gateway name=crm-events base-url='http://127.0.0.1:8801']
     [tenant name=tenant-north
       [credential gateway=crm-api handle='handle:crm/sandbox/north-client']
       [credential gateway=crm-events handle='handle:crm/sandbox/north-bearer']
       [budget gateway=crm-api max=120 per=1m]]
     [tenant name=tenant-south
       [credential gateway=crm-api handle='handle:crm/sandbox/south-client']
       [credential gateway=crm-events handle='handle:crm/sandbox/south-bearer']
       [budget gateway=crm-api max=60 per=1m]]]]]]
```

and the production document differs in exactly the facts §4.6 says are deployment
facts — a different `base-url=`, different handles, a smaller per-tenant budget and a
**tightened** bound:

```cx
[deployment name=crm-rest-production
 [runtime
  [journal url='file://./var/production/acts' stream=acts]
  [connectors
   [connector feature=crm-rest
     [gateway name=crm-api base-url='https://crm.example.test'
       [retry max=6 delay=500ms backoff=exponential jitter=decorrelated]
       [timeout per-attempt=20s]
       [budget max=6000 per=1m]
       [bounds max-pages=20 body-bytes=8388608]]
     [gateway name=crm-events base-url='https://events.example.test']
     [tenant name=tenant-north
       [credential gateway=crm-api handle='handle:crm/production/north-client']
       [credential gateway=crm-events handle='handle:crm/production/north-bearer']
       [budget gateway=crm-api max=1200 per=1m]]]]]]
```

Neither document carries a credential VALUE — only a handle — and neither carries a
retry attribute on the feature side. `max-pages=20` in production is a TIGHTENING of
the feature's `max-pages=50`; a document raising it refuses `CXER6300` at open (§4.6).

**Acceptance fixtures** (`crm-rest.test.cxd`, `[test-suite name=crm-rest]`):

| Case | What it proves |
|---|---|
| `crm-rest-001-cursor-walk` | three pages, `:continue`, `:continue`, `:stop :absent`; the page count in the audit record is 3 |
| `crm-rest-002-link-walk` | the `Link: rel="next"` target is followed once and its absence stops the walk |
| `crm-rest-003-page-walk` | `style=page` increments from `start=1` and stops on the empty page |
| `crm-rest-004-offset-walk` | `style=offset` advances by `size=` and stops on `:empty` |
| `crm-rest-005-token-mint` | the first call mints; the second re-uses the cached token; a token inside `skew=` of expiry re-mints |
| `crm-rest-006-retry-after` | the `429` with `Retry-After: 2` classifies to `CXER6307 retry-after=2s` and the retry is taken |
| `crm-rest-007-budget-tenant` | tenant-south's window refuses at 60 while tenant-north is still admitted — `scope=tenant` in the refusal detail |
| `crm-rest-008-discovery` | `describe` answers a `[schema]`; a document over the depth bound refuses `CXER6316` |
| `crm-rest-009-audit-subject` | the audit `subject=` carries scheme, host and path and NO query string |
| `crm-rest-010-two-deployments` | the same sealed package, installed twice, answers two different base URLs and two different budgets |
| `crm-rest-011-validate` | the package's feature validates with no finding; a draft verb with no `[summary]` reports `CXER6325` |
| `crm-rest-012-wire-probe` | the bearer written from the seam's secret emits `‹redacted›` with no secret-reveal |
| `crm-rest-013-a-list-verb-answers-every-page` | every observe verb walks and the one act runs; a walk stopped `:absent` answers all three pages (WALK-1) |
| `crm-rest-014-a-list-is-never-clipped` | a walk stopped by `max-pages=`, a cycle or a spent budget answers that err — never a clipped list (I-6) |

**What an operator sees** in the audit stream: one record per outbound CALL (not per
attempt), carrying gateway, verb, method, status, `attempts=`, `pages=`, tenant and
response bytes, with `decision=:announced` for a call that left the process and
`:refused` for one the budget stopped. §3.5 walks it.

**As built** (#1466, [`crm-rest/`](crm-rest/); RULED: KIT-6, the design IS the build
now for the shape above — the six verbs, the `path=` on each, the `handle:` credential
spelling and the http adapter's own binding fields (`token-url=`, `schema-path=`,
`allow-insecure=true` for the loopback sandbox, a tenant's `client-id=`), and the
`journal:fold`/`valid-at=` readout). The difference this paragraph used to record is
closed (RULED: KIT-5, cx-platform-connector#2): the binding's `delay=`,
`[timeout per-attempt=]` and `[circuit-breaker failures= reset=]` reach `c--send`
live, and `attempts=` is on every outbound record. The scenario is
`crm-rest/scenario/run.sh`, graded by `verify-examples`, and the REAL XAP host runs it
(RULED: KIT-4, KIT4-1…3): `publish.cx` and `install.cx` turn the package and each
binding into the document a host boots, `host.cx` boots `[$xap:host]` — one host per
tenant — which binds the audit sink on the binding's own `file://` journal, opens the
keystore in the served profile and opens the connector for its tenant (an unbound
credential or a raised bound refuses at BOOT), every act arrives through
`POST /intent`, and `audit.cx` reads the host's journal after it exits. The
transcript is what the host observes; discovery, the token cadence, validate and the
wire probe are `crm-rest.test.cxd`'s.

**What an agent sees**: six tools named `crm-rest/list-contacts`,
`crm-rest/create-contact`, `crm-rest/list-orders`, `crm-rest/list-events`,
`crm-rest/list-audit` and `crm-rest/probe-flaky` (RULED: KIT-2 — the composition-
qualified `feature/verb`, a lone export qualified with its own feature name), each with
the verb's `[summary]` as its description, `read-only=true` where `effect=observe`,
and `[meta][feature] crm-rest`. It sees no gateway, no cursor, no token and no
`Retry-After`.

### §2.2. `orders-db` — a database as a connector transport (#1455)

**The mock system.** A sqlite file, created and seeded by `scenario/run.sh` through
the four SQL builtins (`db_access.md` §1.1) before the connector opens:

```cx
[?let
  [= $db [$sql-open 'sqlite://./var/orders.db']]
  [= $_ [$sql-exec $db 'CREATE TABLE IF NOT EXISTS orders (id TEXT PRIMARY KEY, customer TEXT, total TEXT, updated_at TEXT)']]
  [= $_ [$sql-exec $db 'INSERT OR REPLACE INTO orders VALUES (?, ?, ?, ?)' 'o-1' 'ada' '41.00' '2026-09-13T09:00:00Z']]
  [= $_ [$sql-exec $db 'INSERT OR REPLACE INTO orders VALUES (?, ?, ?, ?)' 'o-2' 'grace' '12.50' '2026-09-13T09:30:00Z']]
  [seeded [rows [$sql-query $db 'SELECT count(*) AS n FROM orders']]]]
```

sqlite is in the default build (`-d cx_db_sqlite`), so the scenario needs no service,
no container and no port — only `--allow-write` for the file. The production
deployment document names a `postgres://` binding instead; it is declared, not booted,
because the pipeline has no database service and a compose fixture is not a step this
set adds (§5.5).

**The feature document.** A gateway with **no base URL**: `kind=db` binds a backend
handle, which is the first thing this example teaches.

```cx
[feature name=orders-db version="1"
 [summary 'The order book, read as a connector over a database.']
 [nouns
  [noun name=order
   [field name=id type=text]
   [field name=customer type=text]
   [field name=total type=decimal]
   [field name=updated-at type=instant]]]
 [verbs
  [verb name=list-orders effect=observe via=order-store
   [summary 'Walk the order book by its cursor column.']
   [intent [do :list-orders [since]]]
   [reads order]]
  [verb name=count-orders effect=observe via=order-store
   [summary 'Count the orders this tenant can see.']
   [intent [do :count-orders]]
   [reads order]]]
 [source
  [gateway name=order-store kind=db priority=1 auth=basic rung=snapshot-diff
    doc='the order book; the deployment binds the backend handle'
    [paginate style=cursor max-pages=200 path='/updated_at' param=after]
    [capture mode=polling-diff kind=instant key='/id' version='/updated_at'
             since-param=since overlap=5m deletes=unobservable]]]]
```

The `[paginate style=cursor path='/updated_at' param=after]` is the kind's cursor
COLUMN, mapped onto §2.2's four-style vocabulary by #1455's spec section: `path=`
names the column the continuation is read from and `param=` the query parameter it is
carried in, so the stop rule, the `[seen]` cycle memory and `max-pages=` are the
engine's unchanged.

**Sync, the watermark, and where the changes land.** `[capture]` is `sync.md` §2.1's
declaration; `mode=polling-diff` with `kind=instant` requires `overlap=` (§3.6), and
`rung=snapshot-diff` is exactly what that mode supports — a stronger rung refuses
`CXER6402`. Each run writes one small `[watermark]`, the deltas land on the feature's
adapter stream in `journal`, and the deployment reads them through `live`:

```cx
[?lib 'cx-platform/live' as=live]

[?def recent-orders scope=public impure [effects [read]] [returns element] ($ref::element)
  [$live:read $ref]]
```

**Acceptance fixtures** (`orders-db.test.cxd`):

| Case | What it proves |
|---|---|
| `orders-db-001-cursor-column` | the walk advances by `updated_at`, and two rows sharing an instant are not skipped |
| `orders-db-002-cycle` | a cursor column that does not advance stops the walk `:cycle` with `CXER6303`, not forever |
| `orders-db-003-classify-driver` | a deadlock classifies retryable, a constraint violation does not (#1455's table) |
| `orders-db-004-audit-no-sql` | the audit `subject=` is the qualified table; the SQL text appears nowhere (I-5) |
| `orders-db-005-watermark` | run one captures two rows; run two, with one row changed, captures ONE and the watermark advanced by exactly that instant |
| `orders-db-006-dedup` | the same row served twice in one run is emitted once — the content address is the dedup key |
| `orders-db-007-journal-rung` | the adapter stream declares `rung=snapshot-diff`, and a consumer wiring `:complete-ordered` refuses `CXER5077` |
| `orders-db-008-live-view` | the `live` view reflects run two's delta and nothing else |

**Audit.** The `[outbound]` core plus `[db table= statement=:select rows= isolation=]`.
An operator reads the qualified table and the row count and never a statement.

### §2.3. `order-pipeline` — the integration example (#1463)

The largest of the seven, and the only one that orchestrates. It exists to answer one
question end to end: **what does it look like when a flow's steps are two connectors'
verbs, the effects travel a message bus, one step cannot be undone, one is undone, and
one waits for a person?**

**The mock systems.** It boots no new system: `crm-rest`'s mock and `orders-db`'s
sqlite file, plus a `kind=bus` gateway bound to an **embedded fabric over a `mem://`
journal** — `fabric.md`'s own offline posture, which is how 36 of its conformance
lanes already run. The production deployment binds the NATS bridge
(`tooling/cxfabric/nats-bridge.cx` + `fabric.service.cx`) instead; that binding is
declared and is not booted by the graded scenario, because a NATS server is not an
in-tree mock.

**The flow document.**

```cx
[flow name="order-pipeline" stall-after=1d
  [args [tenant::string] [since::string] [order::string] [amount::decimal]]
  [step name="pull-contacts"
        [do 'crm-rest/list-contacts' [updated-since $args/since]]]
  [step name="to-accounts" needs="pull-contacts"
        [compute 'order-pipeline/contacts-to-accounts'
          [contacts $steps/pull-contacts/result/contact]
          [since $args/since]]]
  [step name="enrich-orders" needs="to-accounts"
        [do 'orders-db/list-orders' [since $args/since]
                                    [account $steps/to-accounts/result/account/@id]]]
  [step name="approve-large" needs="enrich-orders" by=:principal to=role:finance
        when="$args[> $_/amount 10000]" deadline=1d
        [do 'orders-db/approve-order' [order $args/order] [amount $args/amount] [decision]]
        [escalate [notify to=role:finance-lead within=2h]
                  [to role:finance-lead within=4h]]]
  [step name="publish-order" needs="approve-large"
        [do 'order-events/publish' [order $args/order] [tenant $args/tenant]]]
  [step name="confirm-consumed" needs="publish-order" attempts=5 every=2s
        [do 'order-events/consume' [order $args/order]]]
  [step name="commit-order" needs="confirm-consumed" pivot=true
        [do 'crm-rest/create-contact' [email $args/tenant] [name $args/order]]]
  [step name="notify" needs="commit-order"
        [do 'order-events/publish' [order $args/order] [tenant $args/tenant]]]]
```

Read it against `flow.md` §2.3's closed vocabulary: `needs=` is order, `by=:principal`
with `to=role:finance` is the approval act, `when=` is a guard over the run record
only, `deadline=` with `[escalate]` is the ladder, `attempts=`/`every=` is the bounded
re-attempt admitted only because the consume verb declares `[idempotent]`, and
`pivot=true` marks the one irreversible step. `to-accounts` is the **transform step**
(`flow.md` §4.4a): a `by=:runner` step carrying `[compute …]` instead of a `[do …]`,
whose head is a Ring-1 PURE def and whose result `enrich-orders` binds through
`$steps/to-accounts/result/…` under §4.4's record binding rule — which is how one
connector's nouns reach another's verb with neither connector naming the other, or
naming `flow` (§6.1, CK-6): the mapping is declared in the document and graded like
any def, never hand-written inside one of the two features. **Compensation is not written here**:
`[compensates]` lives on the command def, and a failure BEFORE the pivot reverses each
`:done` step in reverse document order automatically (§4.8). The example makes that
visible by failing `commit-order`'s precondition in a second scenario run and showing
`publish-order` compensated by the publish verb's own compensator — a tombstone event
on the same bus subject.

**The sequence.**

```mermaid
sequenceDiagram
    autonumber
    participant R as flow runner
    participant C as crm-rest (kind=http)
    participant D as orders-db (kind=db)
    participant P as finance principal
    participant B as order-events (kind=bus)
    participant J as journal + audit
    R->>C: pull-contacts — connector:walk, cursor pages
    C-->>R: pages + watermark advance (sync)
    R->>D: enrich-orders — cursor-column walk
    D-->>R: rows
    R->>P: approve-large — offered, deadline 1d
    P-->>R: admitted act (by=:principal)
    R->>B: publish-order — connector:run on kind=bus
    B-->>R: sequence + cumulative ack
    R->>B: confirm-consumed — attempts=5 every=2s
    B-->>R: the event read back
    R->>C: commit-order (pivot=true)
    C-->>R: 201
    R->>B: notify
    R->>J: one audit record per outbound call, one transition per step
```

**Every module it touches.** `connector` (the engine, three kinds), `sync` (the
watermark on the crm source), `flow` (the choreography and the runner), `fabric` (the
bus, both planes), `journal` (the adapter streams and the run's home stream), `audit`
(one record per outbound call, one per capture run), `live` (the operator's view),
`authz` (the PEP that admits the approval act), `store` (the watermark, the dedup
index, the token cache), `http` (crm-rest's bytes), the SQL builtins of
`core/db_access` (orders-db's), `oidc` (the machine token), `url`, `json`,
`jsonschema`, `crypto` (the bus binding's signature where one is declared), `time` and
`sched` (the cadence that starts the run), and `code.md` §10.2's five resilience
directives — declared around every call, implemented by none of the above.

**Acceptance fixtures** (`order-pipeline.test.cxd`):

| Case | What it proves |
|---|---|
| `order-pipeline-001-happy` | eight steps reach `:done`; the run record's step rows carry their RESOLVED `[do …]`/`[compute …]` intent and their effect locator triples |
| `order-pipeline-002-order` | `needs=` is honored: `enrich-orders` never activates before `pull-contacts` is `:done` |
| `order-pipeline-003-approval` | the `by=:principal` step is `:pending offered-to=role:finance` until an admitted act arrives; an act by another actor is refused by the PEP, not by the flow |
| `order-pipeline-004-escalate` | the `[notify]` rung fires at 2h without moving the offer; the `[to]` rung at 4h transfers it |
| `order-pipeline-005-bus-round-trip` | the published event is read back with the same content address; `confirm-consumed` succeeds on attempt 2 |
| `order-pipeline-006-compensation` | a pre-pivot failure reverses `publish-order`, and the compensation entry in the effect's stream is an `:assertion` carrying `[compensates stream= seq= hash=]` |
| `order-pipeline-007-pivot` | a failure AFTER the pivot is `:incomplete` with `incomplete=N`, never compensated |
| `order-pipeline-008-incremental` | a second run with an advanced watermark pulls zero contacts and still completes |
| `order-pipeline-009-audit-one-stream` | every step's outbound call and every capture run land on ONE audit stream, correlated by the tenant and the run id |

**What an operator sees.** `cx flow status` over the run's home stream, and one audit
stream in which the connector records (`module=connector action=:outbound`), the sync
records (`module=sync action=:capture`) and the flow transitions read in one order.
That single ordering is the reason the example exists.

**As built (#1472).** [`order-pipeline/`](order-pipeline/) runs this section's order —
pull-contacts → enrich-orders → approve-large → publish-order → confirm-consumed →
commit-order (the pivot) → notify. The three reads precede the pivot with no compensator
because each is an `effect=observe` verb and a read has nothing to undo (`flow.md` §4.7,
RULED: PIVOT-1); a wind-back passes them by doing nothing (`order-pipeline-006`), and a
WRITE with no pairing before the pivot still refuses `CXER4954` (`order-pipeline-007`).
It has four differences, each forced by a shipped rule rather than chosen:

- **Seven steps, no transform step.** orders-db's `list-orders` takes `[since]` and no
  account, so there is nothing for `to-accounts` to map into.
- **The approval's act is the bus's.** orders-db declares no act verb and its ceiling is
  `none`, so the finance decision is `order-events/approve` — an event on
  `cx.orders.approved`, withdrawn by its tombstone — and the effects of every act travel
  the bus. The package's own feature is `order-events.feature.cxd`: five verbs, two of them
  compensators.
- **The flow's RUN is graded by the acceptance fixtures**, with the bus acts performed for
  real over an embedded fabric and crm-rest's and orders-db's answers recorded, each
  case's resolver carrying the reads' `effect=observe`. **The scenario runs under the REAL
  XAP host** (RULED: OPXAP-1, the shape KIT-4 gave crm-rest's): `publish.cx` publishes the
  three packages — crm-rest, orders-db, and the bus connector as `order-pipeline`, the package
  that carries the `order-events` feature (the host dispatches a verb through the
  feature→package map it builds at boot, RULED: FDISP-1) — `cx flow validate` accepts the document over `pkg:` imports of them
  (`env.cx`; each row carries its verb's `effect=`, RULED: PIVOT-2), `install.cx` installs
  `scenario/order-pipeline.xap.cx` under the sandbox binding, and `host.cx` boots
  `[$xap:host]` for tenant-north, which composes the embedded fabric over the binding's
  one `file://` journal and hands it to the kit. The seven steps and the wind-back arrive
  as acts through `POST /intent`, and `audit.cx` reads the acts, the bus stream and the
  audit stream from the host's journal after it exits.
- **One audit stream, with what the modules write today.** Every connector record of all
  three kinds, and the secrets seam's resolve records, land on `cx:audit` in one order,
  correlated by tenant, gateway and verb (connector.md §15 row 32); a run id on a
  connector record is written by no module yet; flow writes no audit record of its own
  (`flow.md` §6.1), so its transitions stay on the run's home stream; and a capture record
  is cx-platform/sync's to write (sync.md §12, S-18) — `order-pipeline-008` grades the
  capture's watermark and is enforced since ADVIS-1 (it was advisory while sync had no
  code, #1434).

The production deployment binds a served fabric and declares the NATS bridge
(`deploy/nats-bridge.config.cx`); nothing boots it, and flag 7 of §8 stays the owner's.

### §2.4. `file-drop` — two transports, one feature (#1457 + #1458; built under cx-private#1814 §8)

**The mock systems.** The in-process test servers the two protocol modules ship —
`cx-platform/sftp`'s SSH/SFTP v3 server (`$sftp:test-server`) and
`cx-platform/ftp`'s FTPS server (`$ftp:test-server`) — booted on 127.0.0.1 on ports
they pick, inside the ONE scenario process (`scenario/drop.cx`), because an
in-process server lives only as long as the process that booted it. Both are seeded
with the same drop (`mock/drop-host.cx`): three CSV files under `/drop/in`. The FTPS
server's certificate is a throwaway loopback pair `scenario/run.sh` makes with
`openssl` and removes on exit; the client pins it as its only CA.

**The feature document** (`file-drop.feature.cxd`). ONE feature, TWO gateways —
`connector.md` I-3 — each spelled as its kind's section spells it: `kind=sftp` with
`root=` and `known-hosts=` (§3.13.1), `kind=ftp` with `root=` and `tls=:explicit`
(§3.14.1), the SAME `[paginate style=listing path='in' page-size=2 max-items=1000]`
on both (one style, resolved within each kind, §3.13.2 / §3.14.2), and the sftp
gateway carrying `[capture mode=polling-diff kind=content key='/name'
deletes=observable]`: a drop has no cursor and no change vocabulary, so the capture
is `sync.md` §3.2's UNFILTERED poll — every page read, each `[entry]` one record
keyed by its `name=`, and a file that disappeared a `:delete` (legal here because an
unfiltered listing CAN see absence, I-8; `run` decides it over the whole read,
`sync-gap1814-044`). Every verb carries `op=`, one of the file surface's seven.

**What the kit does not do yet, stated rather than implied** (cx-private#1814 §8's
flags): the kit routes a verb by its `via=`, so the failover channel is the same
operation as its own verb pair (`list-drop-ftp`, `fetch-drop-ftp`) rather than the
kit switching one verb from the priority-1 gateway to the priority-2 one; and the
kit's `get` hands the module no `partial`, so a resumed transfer is the module's
(`sftp-011`, `ftp_real_socket_test.v`) and not yet the connector's.

The CSV inside a fetched file is parsed by `cx-stdlib/csv` in the feature's `apply`
(`file-drop.cx`), not by the kit — a verb's body codec is the feature's
(`connector.md` §15 row 6).

**Acceptance fixtures** (`file-drop.test.cxd`, hermetic, each over the package's own
gateways): the listing as a bounded walk (001), and the ftp gateway walking the same
listing with the same continuation (008); the four refusals from the shared attack
corpus — a filename carrying control bytes (002, `CXER6311`), a path escaping the
bound root (003, `CXER6705`), a symlink out of it (004, `CXER6706`), a listing over
the bound (005, `CXER6324`); a vanished file as a `:delete` (006); and the record
naming host and path and never content (007).

**The scenario** (`scenario/run.sh` → `scenario/drop.cx`): both servers up, the
listing walked through each gateway (two pages, three entries), one file fetched over
sftp and its two CSV rows counted, two capture runs with the partner removing a file
between them (three creates; then two suppressed and one delete), a fetch climbing
out of the root refused at plan, and the audit read back — the fetch's record names
`sftp://127.0.0.1/drop/in/orders-1.csv` and no record carries a byte of any file.

**Audit.** The kind's own detail beneath `[outbound]` — `[sftp op= host= port= root=
path= host-key= bytes= …]`, `[ftp …]` (§3.13.4, §3.14.4). Host and path, never
content.

### §2.5. `legacy-soap` — a codec kind, and WSDL as discovery (#1456)

**Built (#1470)**, over the kit's `kind=soap` adapter (#1736, `connector.md` §3.12):
`reference/connectors/legacy-soap/`, its acceptance fixtures `legacy-soap.test.cxd`
and its scenario `scenario/run.sh` against `scenario/expected.txt`.

**The mock system.** `mock/soap.cx`: an `[?http-service]` answering SOAP 1.1 envelopes
on one path, the WSDL (`mock/service.wsdl`) at `?wsdl`, and a `Fault` behind a `500` —
the same `[?http-service]` technique as `crm-rest`, because the transport is `http`'s and
only the envelope is SOAP's. The service reads every request through `cx-stdlib/soap`
and recomputes the UsernameToken's digest from the password it holds, so a token the
kit built from anything but the sealed credential is refused on the wire.

**What it teaches.** The adapter declares its own gateway fragment (the WSDL, the
service and port it fixes, the version its binding states, the WS-Security posture), its
own classification table (a `Fault` with a subcode the gateway declares retryable is
retryable; a `Sender` fault is not, whatever the `500` says), its own audit detail
(`action=`, `operation=`, `fault-code=`), and its own discovery (the WSDL). The
`auth=` is the kind's own `username-token` scheme and the token's form is the
`[security]` posture — a `:digest` token whose password the secrets seam hands to the
codec, which consumes it at the digest (SEC-1):

```cx
[source
 [gateway name=orders-svc kind=soap priority=1 auth=username-token rung=snapshot-diff
   wsdl='mock/service.wsdl' service=OrderService port=OrderPort path='/OrderService' version='1.1'
   [security username-token=:digest timestamp='5m']
   [envelope max-bytes=1048576 max-header-blocks=16]
   [retryable subcode='urn:orders ServerBusy']
   [paginate style=cursor max-pages=50 path='/nextCursor' param=cursor size-param=pageSize size=2]]]
```

**WSDL ingestion** is the SOAP twin of `connector.md` §6.3's OpenAPI transform: pure,
build-time, fixture in and canonical package out, emitting an authoring TODO for every
verb's effect and idempotency and **never** an `idempotent=` claim (I-8, CK-4b). The
scenario ingests the shipped WSDL, so the transform is graded with no network.

**Acceptance fixtures:** plan reading the package's WSDL; the body-cursor walk; a
`Sender` fault behind a `500` not retried; the declared subcode retryable and an
undeclared one not; a password on the row refused `CXER6310`; the record naming the
action and carrying no envelope; and the WSDL ingest. #1456's attack rows are the
codec's own corpus (`soap-001 … 014`) and the kit's (`connector-630 … 637`).

### §2.6. `graphql-catalog` — a kind that registers its own pagination style (#1429)

**Built (#1469)**, over the kit's `kind=graphql` adapter (#1736, `connector.md` §3.11):
`reference/connectors/graphql-catalog/`, its acceptance fixtures
`graphql-catalog.test.cxd` and its scenario `scenario/run.sh` against
`scenario/expected.txt`.

**The mock system.** `mock/catalog.cx`: an `[?http-service]` answering one GraphQL
endpoint — a `products` connection with `pageInfo { endCursor hasNextPage }`, an
introspection response, and an errors-array response that is a 200 with a body-level
failure (the shape that breaks naive clients).

**What it teaches.** 1430-d's sentence made concrete: the four styles of §2.2 are
`http`'s, and a kind registers its own. The GraphQL adapter registers the
**connection** style under the ONE stop rule — `hasNextPage=false` is `:absent`, an
empty `edges` array is `:empty`, a repeated `endCursor` is `:cycle`, and `max-pages=`
is still mandatory. `path=` names the connection inside `data`; the endCursor rides the
operation's `after` variable and the page size its `first`:

```cx
[source
 [gateway name=catalog kind=graphql priority=1 auth=api-key-header rung=snapshot-diff
   document='catalog.graphql' schema='catalog.sdl' path='/graphql'
   [cost max-depth=8 max-aliases=8 max-fields=200]
   [paginate style=connection max-pages=50 path='/products' size=2]]]
```

The **operation name is first-class**: it is a declared field of the kind's audit
detail, and the record's `subject=` is the endpoint and the operation
(`https://host/graphql#Products`, `connector.md` §3.11.4), so two verbs over one
endpoint are two rows an operator can tell apart. A kit that flattened them into
`subject='https://host/graphql'` would make the audit stream useless for exactly the
system that needs it most (1430-d).

**Acceptance fixtures:** the connection walk and its stop reasons; a 200 carrying an
`errors` array classified as a failure and not as a value; introspection bounded by
§8's schema bounds; the operation name in the subject and the detail and the query
text and variables in neither; an observe verb over the package's mutation refused at
plan; and the SDL ingest.

### §2.7. `inbound-webhook` — the direction the kit receives (#1460)

**The mock system.** The sender is a shell function in `scenario/run.sh` — `curl` with
a computed HMAC header. The RECEIVER is the deployment itself: a `kind=webhook`
gateway declares a route, and the deployment mounts it on its own `[?http-service]`.
`tooling/cxfabric/webhook-adapter.cx` is the hand-written precedent this example
replaces with a declared one; read it beside this package to see what the kit removes.

**The feature document**, as built — `connector.md` §3.10.1's fragment, which is
where the kind's six attributes live:

```cx
[feature name=inbound-webhook version="1"
 [summary 'A vendor pushes; the kit verifies, dedupes, back-pressures and journals.']
 [nouns
  [noun name=delivery
   [field name=id type=text]
   [field name=kind type=text]
   [field name=received-at type=instant]]]
 [verbs
  [verb name=receive-order effect=act scope=shared consequence=reversible via=hook
   [summary 'Admit one order event the vendor pushed: its signature verified, a replay deduped by its delivery id, and the event landed once.']
   [intent [do :receive-order [delivery]]]
   [writes delivery]]
  [verb name=list-deliveries effect=observe via=hook
   [summary 'List the deliveries this tenant received.']
   [intent [do :list-deliveries [since]]]
   [reads delivery]]]
 [source
  [gateway name=hook kind=webhook priority=1 signing=hmac-sha256-header rung=snapshot-diff
    path='/hooks/orders' method=POST
    signature-header='x-signature' timestamp-header='x-timestamp'
    delivery-id='header:x-delivery-id' replay-window='5m'
    doc='the inbound route; the deployment mounts it and binds the verification key'
    [paginate style=queue max-pages=50 size=100]]]]
```

**What it teaches.** Everything the engine owns, run in reverse: the credential chain
verifies instead of signing; the budget arithmetic answers the SENDER with a `429` and
a `Retry-After` when a tenant's window is spent; `[seen]` becomes the replay dedup
index keyed by delivery id; and the "walk" is the inbound queue.

**One verb per mechanism** (RULED: KIT-1):

| Verb | The kit mechanism it proves | Graded by |
|---|---|---|
| `receive-order` (`effect=act`, planned `op=receive`) | the door's admission: the body bound measured before anything decodes the body; the MAC verified by re-signing the received bytes with the bound key (no second signer); the replay window; the dedup decision over `[seen]`; the sender budget and its `Retry-After`; one `[webhook direction=inbound …]` record per delivery; one landing per accepted delivery | `inbound-webhook-001` … `005`, `008`; the scenario's ten pushes |
| `list-deliveries` (`effect=observe`, planned `op=drain`) | the walk over the inbound QUEUE (§3.10.2's `queue` style): the landed deliveries drained up to `size=`, a short drain `:absent` | `inbound-webhook-006`, `007`; the scenario's agent read |

**Acceptance fixtures** (`inbound-webhook.test.cxd`, `[test-suite name=inbound-webhook]`):

| Case | What it proves |
|---|---|
| `inbound-webhook-001-a-forged-signature-is-refused-before-the-body-decodes` | a well-formed MAC made with another key, over a body that is not even JSON, is `CXER6328` and a 401 — the verdict of the MAC, not of a parse — and nothing lands |
| `inbound-webhook-002-a-replayed-delivery-is-accepted-once-and-counted-twice` | the same delivery id pushed twice: both answered 200, two records (`:accepted`, `:duplicate`), ONE landing |
| `inbound-webhook-003-a-body-over-the-bound-refuses` | a push one byte over the sandbox binding's tightened `[bounds body-bytes=]` is `CXER6323` and a 413 although its MAC is forged — the bound is measured first; the production bound stops a drain the same way |
| `inbound-webhook-004-a-route-the-feature-never-declared-refuses` | a delivery on `/hooks/payments` is `CXER6327`, the route escape and not a host one, and the row's 404 |
| `inbound-webhook-005-a-flooding-sender-is-answered-429-by-the-budget-function` | tenant-south's window from the sandbox binding refuses the fourth spend with the `retry-after=` `connector:budget` computes — the function the outbound side is refused by — written as a 429 and its `Retry-After`; tenant-north's window admits the same ledger; a flood through the whole door is answered 429 on its fourth push |
| `inbound-webhook-006-every-accepted-delivery-lands-exactly-once` | three accepted, one replayed and one forged push land exactly the three; the readout folds them and list-deliveries drains them in landing order |
| `inbound-webhook-007-the-package-validates-and-its-walk-is-the-queue` | the feature validates with no finding; its walk is `queue`, and a `cursor` walk on this kind refuses `CXER6301` |
| `inbound-webhook-008-the-record-is-the-kinds-inbound-detail` | one record under `[outbound]` carrying `[webhook direction=inbound route= method= scheme= delivery= address= outcome= status= stream= events=]`; `subject=` the declared route, and neither the sender's query string, the body nor the MAC anywhere in it |

**Audit.** The `[outbound]` core plus §3.10.4's `[webhook direction=inbound route=
method= scheme= delivery= address= outcome= status= stream= events=]`.

**As built** (#1468, [`inbound-webhook/`](inbound-webhook/); RULED: KIT-6, the design
IS the build for the shape above). The package is the layout of §2 without a `mock/`
— the receiver is the deployment — and the scenario is `inbound-webhook/scenario/run.sh`,
graded by `verify-examples`: a door per tenant (`scenario/door.cx`, the sandbox binding's
loopback `[?http-service]`, which boots the binding and mounts exactly the declared
route), ten pushes — accepted, replayed, forged, misrouted, oversized, accepted, and a
flood of four against a window of three — then the production binding opened with no
listener, the journal read back, and what an agent reads. Six differences from the
design above it, each forced by a shipped rule rather than chosen:

- **The fragment is §3.10.1's, on the gateway.** `path=`, `method=`, `signature-header=`,
  `timestamp-header=`, `delivery-id=` and `replay-window=` are attributes; a
  `[route]`/`[verify]` pair of children is not the kind's fragment, and one gateway is
  one route. `over=raw-body` and `dedup=content-address` are not attributes because
  they are not choices: §2.6's preimage is the raw body and §3.10.2's dedup is the
  content address over the delivery id.
- **The delivery id is read from a header** (`header:x-delivery-id`), not from
  `/delivery_id` in the body: a MAC is verified over the RAW body before anything
  decodes it, and an id the door could only find by decoding would come from bytes
  nobody has vouched for yet.
- **The walk is `[paginate style=queue]`.** §3.10.2 registers exactly one style for
  this kind — the inbound queue — and a `[paginate]` of another style refuses
  `CXER6301` (`inbound-webhook-007`), which is what "declaring one refuses" became.
- **Two verbs, not one.** The kit plans an act verb of this kind as the door's
  admission (`op=receive`) and an observe verb as the drain (`op=drain`), so the door
  needs `receive-order`; it projects as a tool beside `list-deliveries`, and an agent
  holding it still cannot land a delivery it cannot sign. The readout remains what an
  agent reads.
- **The audit detail is `[webhook direction=inbound …]`**, §3.10.4's, not the
  `[inbound route= delivery-id= verified=true replayed= queue-depth=]` this section
  first proposed: `delivery=` is the id, `scheme=` and `outcome=:accepted` are what
  `verified=true` meant, `outcome=:duplicate` is a replay, and the kit records no
  queue depth.
- **The dedup index and the landing are the feature's `apply`**, over the kit's
  decisions: the ids the journal already holds are handed to `connector:run` as
  `[seen]`, and an accepted delivery is appended once on the stream the kit's outcome
  names (`receive-order`); the kit's `perform` decides and lands nothing itself.

The door is the deployment's own `[?http-service]` rather than the XAP host's: the
host mounts no `kind=webhook` route and hands an adapter route no request headers, so
a MAC header could not reach the kit through it (#1735; KIT-4's host-driven shape
waits on it). Four defects of the `kind=webhook` door this example found are fixed with
it (#1731), each red first here: a mismatched MAC raised out of `hmac-verify` instead of
reading as "does not verify" (001), the record's `delivery=` was empty (002, 008), every
drain refused on an ordered comparison of two ids (006), and a
deployment's tightened `[bounds body-bytes=]` never reached the door (003).

**What an agent sees**: two tools, `inbound-webhook/receive-order` and
`inbound-webhook/list-deliveries` (RULED: KIT-2), each with its verb's `[summary]`,
`read-only=true` on the drain; no gateway, no key, no MAC and no `Retry-After`.

### §2.8. `poll-transform-sink` — composition.md §3.1, graded (cx-private#1491)

Beside the owner's seven, one pattern example (RULED: COMP-1 addendum, letter 3(a)):
composition.md §3.1 names poll–transform–sink as a pattern of the closed set and §3.8
recorded that no reference example graded its TRANSFORM. This one does exactly that
and nothing else.

- **The poll** is `crm-rest/list-contacts` — crm-rest's package and mock, reused, no
  new mock system.
- **The transform** is a `:runner` step carrying `[compute 'poll-transform-sink/contacts-to-lines' …]`
  (flow.md §4.4a, RULED: WF-42): a PURE def in the package's code entry, mapping every
  polled page onto ONE keyed batch — a `[line]` per contact and `rows=`, the batch as a
  JSON array. Neither feature names the other, and neither names `flow` (CK-6).
- **The sink** is the package's own feature, `contact-lines` (`kind=db`, orders-db's
  sqlite file, one table beside the order book): `upsert-lines` is `effect=act`,
  `idempotent=true`, and its statement's `ON CONFLICT(line_key)` is the KEY that makes
  the claim true — which is what admits the step's `attempts=` (flow.md §4.8, WF-26).
  The write is the run's pivot: the two steps before it are a read and a computation,
  which pass a wind-back by doing nothing.
- **The bindings** are both shapes of deployment-topology.md §2 — `deploy/sandbox.cx`
  the same-process `mem://` one, `deploy/production.cx` the distributed one — with the
  declarations byte-identical between them.

Graded by `poll-transform-sink.test.cxd`: the transform's input → output as data (001),
one cycle under the shipped runner with the sink's recorded intent (002), the sink's
key over the feature's own SQL (003), and the document's two claims held by
validation (004).

---

### §2.9. `google-workspace` — a named vendor, by the owner's issue (cx-platform-connector#34)

The owner's Google Workspace connector (#34; design and its three decisions ruled
2026-10-21: G-1 (a) the service account signs in by `jwt-bearer`, G-2 (a) the
network-free lane runs against a mock written from Google's discovery documents,
G-3 (a) the live scenario runs in a dedicated CI project). Rungs in order, all three
built on the network-free lane: Sheets (#35), Drive (#36), Docs (#37).

- **The feature** declares two gateways, `sheets` and `drive`, both
  `auth=provider:google` — a `[auth-provider scheme=jwt-bearer]` row (connector.md
  §2.5, the seventh scheme) whose bound credential is the account's key file as
  issued.
- **The code** is the typed mapping the rung's bar names: `cells-request` writes CX
  values as `updateCells` CellData (a date, a datetime and a float carry the
  numberFormat that makes them read back as themselves; text is `stringValue`, so a
  formula-looking string stays text), `rows-of` reads a grid answer back to xlsx.md
  §2.1's rows, and `records-of` gives §2.6's `:records`, so a Sheet is read the way an
  xlsx file is.
- **The routes** use the two plan forms #35 added: a hole with a literal suffix
  (`{spreadsheet-id}:batchUpdate`, `{range}:append`) and `body-slot=`, the slot whose
  JSON is the request body verbatim.
- **Drive and Docs.** Drive lists across its own cursor, uploads octets
  (`body-slot=` sends bytes as they are), downloads them unchanged and exports a Sheet
  as xlsx for cx-stdlib/xlsx to read; Docs reads a document as `[heading]`,
  `[paragraph]` and `[table [row [cell]]]` nodes and writes them in one batchUpdate
  built back to front (every insert at index 1, a table's cells filled last-first).
- **The lanes.** `google-workspace.test.cxd` is hermetic over the mock's bytes;
  `scenario/run.sh` drives the package's `apply` against `mock/google.cx` on loopback
  — create, 1,000 typed rows written and read back identical, an append whose first
  attempt is a 429 RESOURCE_EXHAUSTED, share, delete — and the mock verifies every
  assertion under the run's own key. The live lane is the same `scenario/sheets.cx`
  under `deploy/ci.cx`, in the CI project.
- **The recorded-responses lane** (cx-platform-connector#34). `live.sh` with
  `GW_RECORD=1` runs the three API gateways through `mock/record.cx`. That program
  forwards each request to Google and keeps every exchange, redacted, in
  `scenario/recorded/`. The token URL stays Google's, so no token is recorded.
  `scenario/replay.sh` then runs the three programs against `mock/replay.cx` with
  no network: each request must equal the next recorded one, every recorded
  exchange must be used, and the transcript must equal the recorded run's.
  `scenario/recorded_check.cx` refuses a recording that holds a token, a key or an
  address other than the placeholders. `scenario/record-mock.sh` proves the
  recorder and the replayer on the mock: the recorder only listens, a recording
  replays, and a tampered one is refused at its exchange.

## §3. The operator's walkthrough

Six acts, in order, each a real command or a real document. Everything runs from the
repository root against a built `cx`; the deployment documents are the ones of §2.1.

**1. Install one package.** Seal, sign, publish and install through the distribution
engine — the `reference/shop/package.cx` shape, unchanged:

```bash
CX_CONN_REG=/tmp/connector-registry cx --allow-read --allow-write --allow-env \
  --allow-random reference/connectors/crm-rest/package.cx
```

The install is a fail-closed pipeline: fetch, verify the signature chain, then the
per-kind gate — for `kind=feature`, W1–W6 over the installing XAP's enabled set union
the candidate. `crm-rest` requires the `cx-connector` library, so the closure resolves
transitively and is recorded hash-pinned in the returned deployment document.

**2. Bind two deployments over that one package.** Nothing is re-published: the two
documents of §2.1 are read by two hosts.

```bash
cx --allow-read --allow-net=127.0.0.1:8801 --allow-clock \
  reference/connectors/crm-rest/deploy/sandbox.cx
cx --allow-read --allow-net --allow-clock \
  reference/connectors/crm-rest/deploy/production.cx
```

Every boot-time refusal happens here and not at the first customer request: a gateway
declaring `auth=` with no binding is `CXER6309`, a credential value found in a document
is `CXER6310`, a deployment raising a bound is `CXER6300`, and a deployment with no
audit sink bound refuses through `audit:require`.

**3. Add a tenant.** One block in the deployment document, no new package, no new
version, no restart of anything else:

```cx
[tenant name=tenant-east
  [credential gateway=crm-api handle='handle:crm/production/east-client']
  [credential gateway=crm-events handle='handle:crm/production/east-bearer']
  [budget gateway=crm-api max=300 per=1m]]
```

The new tenant gets its own token cache, its own `[?rate-limit]` key
(`crm-rest/crm-api/tenant-east`) and its own ledger. One tenant's backfill cannot
starve another's window (§4.3).

**4. Rotate a credential.** The value is never in a document, so rotation is a change
where the value lives plus a warm of the token cache on `sched`'s cadence — never a
re-publish:

```cx
[?lib 'cx-platform/connector' as=connector]

[?def warm scope=public impure [effects [read] [net] [clock]] [returns element]
     ($host::element)
  [$connector:token [$connector:open $host 'crm-rest'] 'crm-api']]
```

`token` is public for exactly this reason (§6.2): a deployment rotates on its own
schedule rather than on a customer's request.

**5. Read the audit stream.** One stream, every outbound call, refusals included:

```cx
[?lib 'cx-platform/audit' as=audit]

[?def outbound-today scope=public impure [effects [read]] [returns element] ($sink::element)
  [$audit:query $sink {module: 'connector', action: 'outbound'}]]
```

Each record answers who asked (`actor=`), under whose authority (`authority=` — the
binding, tenant included), what was reached (`subject=`, query stripped), and what was
decided (`:announced`, `:refused`, `:denied`). The `[outbound]` detail carries the
gateway, the verb, the status, the attempt count, the page count and the byte total.

**6. Tighten a bound.** A deployment may lower any ceiling of §8 and may never raise
one. Production above already carries `[bounds max-pages=20 body-bytes=8388608]`;
raising `max-pages` past the feature's own `max-pages=50` refuses `CXER6300` at open,
naming the bound. That refusal is the fixture `crm-rest-010` grades.

---

## §4. The agent's walkthrough

**1. Discover a connector's verbs as tools.** The projection reads the feature's
grammar; no descriptor file exists to drift:

```bash
cx tools export reference/connectors/crm-rest/crm-rest.cx
```

Six descriptors, each `[tool name=crm-rest/<verb> [description <the verb summary>]
[input-schema …] [annotations read-only=… ] [meta [feature crm-rest] …]]` (RULED: KIT-2 —
the tool name is the composition-qualified `feature/verb`, so a lone feature export like
this one qualifies with its own name, `crm-rest`). A verb with no `[summary]` never
reaches this point: `validate` reports `CXER6325` where the author is looking.

**2. Drive one.** The agent emits the act in its one canonical form, and the same
`apply` the XAP host calls runs it:

```cx
[do 'crm-rest/list-contacts' [updated-since '2026-09-13T09:00:00Z']]
```

The agent decides WHAT. The engine handles HOW — the token, the cursor walk, the
budget, the `429`, the backoff, the record. None of that is a prompt.

**3. Hit a refusal.** Three the agent will meet, and what each looks like:

| The act | The refusal | Why |
|---|---|---|
| `[do 'crm-rest/create-contact' [email 'x@example.test'] [name 'X']]` with no grant | `CXER0271` at the effect point | enforcement is the PEP's; every annotation the agent saw was a hint (the one-way lossy-downward rule) |
| a burst past the tenant's window | `CXER6307` carrying `retry-after=` and `scope=tenant` | the budget refused; the call was never made, and the audit record says `decision=:refused` |
| an argument carrying a second `base-url` | `CXER6319` naming both hosts | nothing a caller or a remote system says becomes a host (I-7) |

**4. Read why.** The refusal is a value with a code, and the code is in
`connector.md` §9's table with a symbolic name — `E_CONNECTOR_REFUSED`,
`E_CONNECTOR_HOST_ESCAPE`, `E_CAP_DENIED`. The agent cannot argue with a bound, cannot
reach a host the deployment did not bind, cannot cause a credential to be rendered and
cannot write its own audit record (§5.3). What it CAN do is read the `retry-after=` and
come back.

---

## §5. How the set is graded

### §5.1. The scenario reading, extended to `reference/connectors/`

`tools/verify-examples.sh` already has the right unit of grading: a DIRECTORY holding
`run.sh` and `expected.txt`, where the driver runs from inside its own directory with
`$CX` bound to the measured binary, echoes each command's exit code into its own
output, and passes when its merged stdout+stderr equals `expected.txt` byte for byte.
That is the reading `examples/platform/` uses, and it is the reading these packages
need, for the same reason the script already gives: a per-file reading would pass a
connector package **vacuously** — a feature document is DATA, so
`cx --from=cx --to=json crm-rest.feature.cxd` succeeds without anything ever opening a
socket.

Three small changes make it real, and the first example's issue lands them:

1. `tools/verify-examples.sh` gains `reference/connectors/` as a **second scenario
   root** — the same `check_scenario` and the same `audit_platform_tree` guarantee, so
   nothing may sit in the tree unexercised and a `run.sh` without an `expected.txt` is a
   failure rather than a skip.
2. `scripts/test_changed.sh`'s `verify-examples` row gains `reference/connectors/*`, so
   a change under this directory selects the step instead of falling through.
3. `tools/verify-doc-blocks.sh`'s default target set gains `reference/`, and
   `make verify-doc-links` gains it too — today neither reads this directory, so this
   document's own fenced `cx` blocks and relative links are graded only by the branch
   that writes them.

### §5.2. The mock systems in the pipeline

Every mock boots inside its own scenario and dies with it. Three techniques, all
already in the tree:

| Mock | Technique | Precedent |
|---|---|---|
| crm-rest, legacy-soap, graphql-catalog | an in-tree `[?http-service]` on loopback, started by `run.sh` in a second process, polled until it answers, killed on `trap … EXIT` | `examples/platform/sso/deployment/run.sh`, `scripts/sso_interop/idp.cx` |
| orders-db | a sqlite file created and seeded through the four SQL builtins before the connector opens | `db_access.md` §1.1; sqlite is in the default build |
| order-pipeline's bus | an embedded fabric the deployment host composes over its own `file://` journal (OPXAP-1) | `fabric.md` — 36 of its conformance lanes already run that way |
| file-drop | the in-process servers `sftp` and `ftp` ship with their own test surfaces, booted inside the one scenario process | `$sftp:test-server`, `$ftp:test-server` (#1457, #1458) |
| inbound-webhook | the deployment's own `[?http-service]`; the SENDER is `curl` in `run.sh` | `tooling/cxfabric/webhook-adapter.cx` |

Two rules every scenario obeys, because the SSO scenarios learned them the hard way:
the grant is **exact** (`--allow-net=127.0.0.1:<port>`; a bare `--allow-net` does not
reach loopback), and the transcript pins **status codes and stable prefixes only** —
never a session id, a nonce, a token or an instant, because a transcript that pins
randomness pins nothing.

### §5.3. The per-example acceptance fixtures

`<name>.test.cxd` is the feature package's acceptance corpus — "requirements are the
tests", the `packages/gtin` reference case. Those fixtures are graded today by
`vcx/tests/code_eval_fixtures_test.v`, which walks `packages/` with the repo root as
the process working directory and takes its gate policy from the `packages` suite in
`conformance/gates.cxd`. The connector reference packages live under
`reference/connectors/`, so that runner gains a second root and a `connectors` suite
row — one change, landed by the first example's issue, and every later example is then
a directory the runner already finds.

The case ids and what each proves are in §2, per example. They are **advisory** until
the kind they exercise lands, exactly as `conformance/platform/connector.cxd` is advisory
until `#1430`'s engine lands, and the red list IS the worklist.

### §5.4. The adapter conformance harness, instantiated per kind

1430-d makes the harness a property of the kit, not of the examples. On
`impl/cx-A-1430d-adapter-contract` it is `connector.md` **§3.9** (the seam: seven
invariants the core owns, seven things an adapter declares, twelve hooks) and
**§10.1** (the harness itself): a corpus section parameterized over the kind, written
once against a `kind=mock` adapter, whose seven rows — walk totality, the kind seam,
the budget's two ledgers, refusal semantics, the credential chain's refusals, the audit
core, failure isolation — are cases `connector-200 … 224`. A kind's own corpus
INSTANTIATES them under `<kind>-2NN`, matching those last two digits one for one, and
the kind table's registration check refuses an adapter whose corpus omits a row.

That is the HERMETIC half, and it belongs to each kind's issue, not to this set. The
reference set is where the harness gets its **second reader**: each example drives its
kind's adapter against a real mock over a real socket or a real file, so a kind that
satisfies every hermetic row and fails in the presence of an actual system is caught
here rather than by a consumer. Concretely, the scenario of each example asserts the
same seven properties end to end — a walk that stops, a budget that refuses, a
credential that never appears, one audit record per call with the kind's own detail
beneath `[outbound]`, and a call that cannot escape its binding's reach.

§3.9 and §10.1 are cited from an **unmerged branch** (`a4057c421`); until it merges,
those section numbers are a forward reference (flag 3).

### §5.5. The step each example adds, and its expected wall time

Every example adds exactly ONE pipeline step: its scenario, run by `verify-examples`.
No example adds a make target of its own, and none adds a service to the pipeline.

| Step | Added by | Load class | Expected wall time |
|---|---|---|---|
| `verify-examples` (crm-rest scenario) | #1466 | real socket (loopback) | ~6 s measured — one mock boot, five host boots (three that serve, two refused), 68 acts through the ingress |
| `verify-examples` (orders-db scenario) | #1467 | load-insensitive (a file, no port) | ~5 s — seed, two capture runs, one live read |
| `verify-examples` (inbound-webhook scenario) | #1468 | real socket | ~8 s — one service boot, six deliveries including two refusals |
| `verify-examples` (graphql-catalog scenario) | #1469 | real socket | ~6 s — one mock boot, one connection walk, one introspection |
| `verify-examples` (legacy-soap scenario) | #1470 | real socket | ~6 s — one mock boot, two operations, one fault |
| `verify-examples` (file-drop scenario) | #1471, cx-private#1814 §8 | real socket (two ports) | ~10 s (estimate) — two servers in one process, a listing through each, one fetch, two capture runs |
| `verify-examples` (order-pipeline scenario) | #1472 | real socket | ~3 s measured — one mock, one host boot, 13 acts through the ingress (seven steps and a compensating second run) |

The times are ESTIMATES from the shape of each scenario — a mock boot is a poll loop
bounded at a few seconds and each request is milliseconds — and each is replaced by the
measured number in its own issue's `RESULTS.md` when the example lands. Every
socket-bound scenario belongs on the pre-merge runner that carries real-socket steps
(INT-8), because loopback ports contend under `-j`.

### §5.6. What is NOT a step

- **No container, no compose fixture, no external service.** The `postgres://` and NATS
  bindings in the production documents are declared and never booted. A pipeline step
  that needs a daemon is a different decision and is not in this set.
- **No network.** Every scenario's grant names a loopback address and a port.
- **No clock dependency.** Where an instant matters, it is an argument, exactly as the
  SSO scenarios do it, so a transcript recorded today still passes in 2046.

---

## §6. Build order, and the issue per example

The order is the owner's (#1465) and follows the transports: an example is built when
its kind's engine exists, never before.

| # | Example | Waits on | Issue |
|---|---|---|---|
| 1 | `crm-rest` | #1430 — the engine, `kind=http` | **#1466** |
| 2 | `orders-db` | #1455 — `kind=db` | **#1467** |
| 3 | `inbound-webhook` | #1460 — `kind=webhook` | **#1468** |
| 4 | `graphql-catalog` | #1429 — the `graphql` codec and `kind=graphql` | **#1469** |
| 5 | `legacy-soap` | #1456 — the `soap` codec and `kind=soap` | **#1470** |
| 6 | `file-drop` | #1457 + #1458 — `sftp` and `ftp`, one file surface | **#1471** |
| 7 | `order-pipeline` | #1463 — `kind=bus`, and examples 1 and 2 | **#1472** |

Each issue's body is that example's section of this document: the mock, the package
layout, the feature document, the deployment bindings, the acceptance case ids, the
audit detail, the agent surface, and the one scenario step it adds. The first of them
(#1466) additionally lands the three grading changes of §5.1 and the runner root of
§5.3 — they are the set's infrastructure, and putting them in the first example rather
than in a separate issue is what keeps the set from being merged ungraded.

---

## §7. Boundaries, as invariants

### §7.1. What a consumer copies from these to build its own system connector

1. **The package layout of §2**, verbatim. A connector is a feature package; the
   directory above is the whole of it.
2. **The two defs** — emitted by the ingest, each one line into the kit (`connector:apply` walks an observe verb and runs an act, WALK-1; `connector:readout` reports the connector's own records); a connector writes its own only where it says more. A consumer that writes a third def is usually writing a mapping DSL,
   which is a second data model (`connector.md` §6.5).
3. **The gateway rows**, with their own `kind=`, `auth=` from the closed set, and a
   `[paginate]` carrying a mandatory `max-pages=`.
4. **The two deployment documents.** Sandbox and production are one package and two
   sets of facts; the moment a base URL or a credential appears in a feature document,
   the package can no longer be installed twice.
5. **The scenario pair.** A connector nobody has driven against a system is a
   declaration, not a connector; `run.sh` plus `expected.txt` is the cheapest honest
   proof that it works.
6. **The acceptance fixtures**, especially the refusals. The cases that matter are the
   ones where the connector says no.

### §7.2. What CX never ships

- **A real vendor's connector.** Not a CRM, not a ticketing system, not a mail
  provider's proprietary API, not a directory graph (1085-e, I-9). Every system in this
  directory is fictional and in-tree. The one exception is the owner's: `google-workspace`
  (§2.9, cx-platform-connector#34), whose network-free lane is in-tree like the rest
  and whose live lane reaches Google only in the CI project. A consumer's connector to a real system is the
  consumer's, built on CX's protocol modules and this kit, with no CX change, no CX
  release and no CX permission.
- **A connector catalog, a connector document or a second package kind** (I-1).
- **A second retry loop, a second rate limiter, a second HTTP client or a second
  idempotency model** (I-4, §6.5, §7.5).
- **An inferred idempotency claim.** Not from a method, not by the ingester, not by an
  agent (I-8, CK-4b). A person who read the vendor's documentation sets it, and until
  they do, `attempts=` refuses on that verb.
- **A credential value, anywhere.** Not in a feature document, a gateway row, a URL, a
  log line or an audit record (I-5). These seven examples have no credential to leak,
  and the fixtures that check it still exist, because the mechanism is what is being
  graded.

---

## §8. Open decisions — what this document could not decide

Each of these needs a decision outside 1430-c, 1430-d, 1430-e, 1430-f, CK-1…CK-10,
1434-a and 1085-e. None is written as though it were decided.

1. **DECIDED (RULED: 1466-a) — `connector.md` §4.6 now spells the binding as a
   `[deployment]` document, and `open` reads it; the text below is kept as the
   question that was asked.** **The deployment binding's concrete spelling.** `connector.md` §4.6 says WHAT a
   binding carries and no spec says how it is spelled. §2.1's `[runtime [connectors
   [connector feature= [gateway name= base-url= …] [tenant name= …]]]]` block is this
   document's PROPOSAL, shaped after the distribution spec §6.3.1 `[runtime]` rule
   (one child per option, attribute-for-attribute). It belongs in `connector.md` §4.6
   with #1430's engine, and every example depends on it.
2. **`connector.md` §13 and §1.1 say "one example connector, and exactly one".**
   1430-f rules seven. Those sentences, and I-9's wording, are now stale; correcting
   them is a spec edit inside #1430's branch, not this one.
3. **§3.9 and §10.1 are cited from an unmerged branch.**
   `impl/cx-A-1430d-adapter-contract` (`a4057c421`) carries the adapter contract and the
   harness this document's §5.4 names; `release/0.18` does not. Every section number in
   §5.4 is a forward reference until that branch merges, and if its numbering moves
   before it does, §5.4 moves with it.
4. **`[capture]` is in `feature.cxs` since #1434's first code wave** (RULED: SYNC-3):
   one core element on `[gateway]` and on `[verb]`, graded by cx-platform-xap's
   `sync-l55-003`. `orders-db` carries its row, and orders-db-005, 006 and 008 read it
   from the package; `file-drop` declares one (`kind=content`, `deletes=observable`), and file-drop-006 reads it.
5. **The gateway fragments of three kinds are not registered anywhere yet.**
   `feature.cxs` leaves `kind=` open, and §3.9.3 row 1 of the unmerged adapter contract
   answers WHERE a fragment lives — the kind table composes it onto the core `[gateway]`
   element, which keeps exactly six attributes. What that section's "registered today"
   column names is `http`, `db`, `soap`, `sftp` and `graphql`. The `[route]` and
   `[verify]` fragments of §2.7 (`kind=webhook`, #1460), the bus fragment of §2.3
   (`kind=bus`, #1463) and the `mode=`/`tls=`/`root=` fragment of `kind=ftp` (#1458) are
   not in it, and each needs its row before its example can declare one.
6. **An in-process test server for `sftp` and `ftp`.** CLOSED: both modules ship
   one (`$sftp:test-server`, `$ftp:test-server`), and `file-drop`'s scenario boots
   both inside its one process (cx-private#1814 §8).
7. **`kind=bus` in the graded scenario.** This document proposes the embedded fabric
   over a `mem://` journal for `order-pipeline`, with the NATS bridge declared in the
   production document and never booted. #1463 says the kit declares what the bridge
   hand-codes; whether the reference scenario must exercise the BRIDGE (and therefore
   a NATS server in the pipeline) is the owner's call.
8. **`cx pkg ingest-openapi` does not exist.** `connector.md` §6.3 names it; the
   toolchain has no `pkg` subcommand. `legacy-soap`'s WSDL ingestion and `crm-rest`'s
   OpenAPI ingestion both reach it. Until it lands, ingestion is graded as the pure
   transform through the module's `ingest` verb and the CLI face is a named landing.
9. **The `mode=log` gap, narrowed.** `sync`'s third capture mode runs over `orders-db`'s
   sqlite change table in `sync`'s corpus and over postgres's logical decoding in the
   real-server corpus (cx-platform-connector#27), but no scenario in
   this set walks it end to end, and whether the set owes an eighth example for it is
   the owner's call.

---

**End of the `reference/connectors` design document.**
