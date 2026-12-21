# `cx-platform` — composition: the seam table and the closed set of composition patterns

**Status:** New (owner) — created under **RULED: COMP-1**
([`ledger/rulings_2026_09_14_platform_composition_comp1.md`](../../../ledger/rulings_2026_09_14_platform_composition_comp1.md)),
parts 1 and 2. Parts 3 (an integration map in every platform spec, gated by
`placement-gate`) and 4 (the generated primer chapter and `cx xap scaffold`) are
separate issues and are not in this page.

This page states, once, how the platform's modules compose: which seams exist,
which directions are refused, and which patterns an adopter assembles from them.
Every row and every pattern below cites the specification section that already
states it; this page introduces no seam and no rule of its own, and a seam no
specification states is not written here.

---

## §0. Placement — what this page is, and what it is not

This page is **not a module**. It declares no `[?lib]` surface, has no
namespace, no corpus of its own and **no `[module]` row in
[`registry/modules.cxd`](../../../registry/modules.cxd)** (OL-15: placement is
decided before the specification is written, and the decision COMP-1 placed this
page in the platform group's specification directory beside
[`README.md`](README.md) rather than in the module index it sits next to).

It carries one registry line and only one: a `[catalog ring=2]` row naming its
path, the same declaration [`README.md`](README.md) carries (RULED: 1427-a,
1427-g). A catalog row is not a module row — it claims a page that no surface
can claim, which is what `placement-gate` reads so that a page in a ring
directory is never an unclaimed specification. Without it this page would be an
orphan under that check; with it, the page is claimed and still declares nothing
addressable.

The module index stays [`README.md`](README.md)'s: it says which modules exist
and in which ring. This page says how they meet.

**This page is also a generated document's source.** `cx primer`'s platform
chapter is PROJECTED from §1-§3 of this page and from §1-§4 of
[`deployment-topology.md`](deployment-topology.md), so an adopter's agent reads
the seams, the refused directions, the patterns and the runtimes before its
first line; `scripts/gen_docs/primer_platform.cx` does the projection and the
`primer-platform-check` step fails the run when the chapter and these two pages
disagree. The consequence for an author is one sentence long: edit this page,
regenerate, and commit the chapter with the change (RULED: COMP-1).

---

## §1. Scope, and the orthogonality rule

**Each module owns exactly one thing, dependencies point downward, and a seam is
DECLARED rather than reached for.** A module lives in the ring of its highest
verb and a Ring-1 module never imports a platform-group one
([`README.md`](README.md) §1; [`../stdlib/README.md`](../stdlib/README.md) §1;
[`../core/cx_partition.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/03-approved/core/cx_partition.md) §10), which is the downward
direction stated structurally; within the platform group the same rule is stated seam by
seam in §2 below, where each module names what it USES of a neighbor and what it
must NOT do to it — the shape
[`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 fixed and [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1 adopted.
A dependency that is neither a ring edge nor a §2 row does not exist: a module
never reaches into another module's state, never re-implements what a neighbor
owns, and never requires a neighbor that does not require it back — `flow`
depends on features and no feature depends on `flow`
([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6, RULED: #728 CK-6), the connector kit owns the walk
while the protocol module owns the bytes ([`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §1.1,
§3.9.1, I-13), `sync` owns the watermark while `sched` owns the cadence
([`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §2.6, §12), `audit` owns the record while `journal` owns
its durability ([`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §1.1, §11), and a surface reads a
feature's readout without reaching past it
([`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md)
§1.2, §6.3). The whole of §2 is that paragraph made checkable.

---

## §2. The seam table

### §2.1. The declared seams

One row per ordered pair. **Direction** is read as *the left module uses the
right module*; what crosses is what the left module may take, and the refusing
sentence is what the same specification forbids it in the same breath. Every row
is a quotation of a specification section, named in the `Cited` column; a row's
authority is that section, never this table.

**Carrier** says what carries the row when its two sides sit in different
runtimes ([`deployment-topology.md`](deployment-topology.md) §3): `in-process`
is a seam whose two sides always share a runtime, so it has no cross-runtime
form; `XSP <profile> (<binding field>)` is a seam whose callee is a runtime of
its own in the distributed shape, naming the profile the session runs under and
the deployment-binding field where it is declared. A carrier is never
discovered and never inferred from a row: it is deployment data, and the seam
itself is unchanged by it. **Every row carries one** — an empty cell is a seam
whose deployment story nobody wrote down, and `check-composition-seams` refuses
it (§4).

| # | Direction | What crosses | The refusing sentence | Cited | Carrier |
|---|---|---|---|---|---|
| S-1 | `flow` → `connector` | a connector feature's VERBS as `[do …]` heads, resolved through the one resolver, and each verb's recorded result as record data | reach past a verb into a gateway, a cursor, a token, a budget window or an ingestion rung — none is addressable from a document | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1 | in-process — the runner resolves an act through its `[env …]` module tree |
| S-2 | `flow` → `sync` | nothing directly — a sync's verbs are named by a step like any other verbs, and its recorded result is record data | own a cadence, or restate a diff, a dedup key, a horizon or a reseed plan in the document | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1 | in-process — same resolver |
| S-3 | `flow` → `fabric` | intent bindings as one of the five binding kinds that START a run; `:peer` steps reaching non-CX systems through its adapters; its dead-letter precedent | invent a second delivery or durability story, and never carry the trigger INSIDE the document | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1, §4.24 | XSP XAP (the deployment's fabric URL) |
| S-4 | `flow` → surface (`ux`) | the approval widget for a `:principal` proposal, the inbox and claim surface, the operator console, the studio and the picture | render, or let an operator act on, a value the run record does not hold | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1 | XSP XAP (the host's serve URL) |
| S-5 | `flow` → `audit` | nothing of its own — a step's act carries whatever audit obligation its own definition declares, at the act's own effect point | write to `cx:audit`, or copy an act's audit record into the run record as a second story of the same event | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1 | in-process — the obligation is the act's own |
| S-6 | `flow` → `journal` | the home stream per run; transitions as entries; the run record as fold plus snapshots; locator triples on effects | — (the substrate is the journal's; a second durability story is refused at S-3) | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6 | XSP STORE (`[runner [journal url=]]`) |
| S-7 | `flow` → `authz` | the authority basis at start; `[bounds]` attenuation for agent steps; `approve`/`commit` for `:principal` proposals; guardian grants | contribute authority itself — the process calling `advance` is a courier and contributes NO authority to any step | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6, §4.5 | in-process — the session's compiled basis |
| S-8 | `flow` → `sched` | every `deadline=`, `every=` and rung `within=` as a durable timer whose callback is `advance` | act on a fired timer naming a construct that is no longer `:running`/`:pending` — the record decides | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6, §4.2 | in-process — the runner's own timers |
| S-9 | `connector` → `http` | `client`, `send`, `request` and the `[request]`/`[response]` shapes; the rule that a non-2xx is a value | build a second HTTP client; re-parse a header `http` parsed; read a status any way but through `http`'s accessors | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 | in-process |
| S-10 | `connector` → `audit` | `record`, `emit`, `require` — one record per outbound call | write to `cx:audit` directly; the stream is reserved and `emit` is its one writer | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12, §4.4 | in-process |
| S-11 | `connector` → `journal` | the adapter stream ingested records land on, under the gateway's declared rung | invent a second durability story | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 | XSP STORE (the binding's `[journal url=]`) |
| S-12 | `connector` → `authz` | the PEP decision, asked like any verb: ρ resolves it, the runtime admits the emit, and only then does `apply` run | be the decision point for whether a verb may be emitted | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12.1 | in-process |
| S-12b | `connector` → `db_access` | a cursor-column query per page, the backend handle reached through §4.2's credential chain — `kind=db` executes over the four SQL builtins and never opens its own connection | put SQL text in any record, in either direction (I-5: the audit `subject=` is the qualified statement or table name and never the text); build a second dialect story; hold a handle the deployment did not bind | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.8, §12 | in-process |
| S-12c | `connector` → `codec` | the protocol codec an ADAPTER calls — the `graphql` and `soap` envelopes behind `kind=graphql` and `kind=soap`. The bytes remain `http`'s: the codec reads a body `http` already delivered | parse a protocol envelope in the CORE — an adapter calls the codec and the core sees neither the envelope nor the codec (§3.9.1's I-13: the engine never sees a transport's bytes) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12, §3.9.1 | in-process |
| S-13 | `connector` → `live` | the closed rung atoms a gateway declares | invent a fifth rung | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 | in-process |
| S-14 | `connector` → `sched` | nothing directly — the deployment schedules ingestion and token warming | own a cadence | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 | in-process — nothing crosses |
| S-15 | `sync` → `connector` | `open`, `run`, `walk`, and the `[gateway]`/`[paginate]` declaration its `[capture]` is a child of; `classify`'s error value for a failed read | build a second walk, a second retry loop or a second credential story; re-parse a `[response]` the kit parsed | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12 | in-process |
| S-16 | `sync` → `store` | `put-doc`/`get-doc` for the watermark and the index; the content address for every dedup key | invent a second address; hold a document the journal owns | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12 | XSP STORE (the binding's `[store url=]`) |
| S-17 | `sync` → `journal` | `append` for every delta, on the feature's adapter stream under the gateway's declared rung | fold, snapshot, verify, prune or rewrite anything; invent a second durability story | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12 | XSP STORE (the binding's `[journal url=]`) |
| S-18 | `sync` → `audit` | `record`, `emit`, `require` — one record per capture run | write to `cx:audit` directly; emit per delta rather than per run | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12, §4.4 | in-process |
| S-19 | `sync` → `fabric` | the dead-letter stream a refused record lands on | build a second dead-letter queue | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12, §4.5 | XSP XAP (the deployment's fabric URL) |
| S-20 | `audit` → `journal` | the reserved stream `cx:audit`; retention, tamper-evidence and export are all the journal's | keep a second store, or prove more than the chain proves | [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §2.5, §3.2, §3.3, §11 | XSP STORE (the binding's `[journal url=]`) |
| S-21 | `sso` → `session`, `store`, `authz`, `journal`, `http`, `crypto` | the store seam and the pending, replay and link tables; the grant names as a session's authority basis; one `journal:append` per recorded decision; the request/response message model; every signature | decide anything or hold policy — this module decides nothing and holds no policy, and there is no metrics subsystem | [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §11 | in-process, except `store` and `journal` — XSP STORE (`[store url=]`) |
| S-22 | `sso` → `flow` | a rotation and a provisioning sequence are flow documents whose steps are this module's operator verbs | make a login a flow | [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §11 | in-process — a document, not a call |
| S-23 | `fabric` → `journal`, `store` | the durable plane IS the journal point served; consumer groups and cumulative offsets are store-persisted | invent anything below itself — fabric is the delivery layer | [`../xap/fabric.md`](../xap/fabric.md) §2, §6, §9; [`fabric.md`](fabric.md) | XSP STORE (`fabric.service.cx`'s mount) |
| S-24 | feature → `connector` | the kit: `apply` delegates to it, so a connector is a declaration plus two definitions | be a second kind of anything — there is no connector document and no fourth package kind | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §1, §1.2 I-1, §13.2 | in-process — the kit runs inside the feature |
| S-25 | feature → `sync` | `[capture]` as a child of the feature's `[gateway]` — one source's incrementality, declared once | declare a schedule, a budget or an endpoint in the capture | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §2.1 | in-process — `[capture]` is a child of the `[gateway]` |
| S-26 | surface → feature | `GET /surface/<feature>` calls the feature's `readout` over `$host`; `GET /stream` pushes on the readout's change digest | reach past the readout — the projection reads the feature's grammar and the deployment's data, and no materialized descriptor exists to drift | [`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md) §1.2, §6.3; [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §5.2 | in-process — the readout is called with `$host` |
| S-27 | `xap` host → feature | the `readout` / `apply` / `simulate` contract surface, keyed by the composed grammar's qualified verbs, each call taking the deployment context `$host` | boot a feature whose code entry is not at `<feature-name>.cx` — the host REFUSES TO ENABLE it rather than answering reads with an empty readout | [`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md) §1.2, §6.3 | in-process — the host boots the feature's code |
| S-28 | agent surface → feature verbs | the tool-descriptor projection: `name` is the qualified verb, `description` is the verb's `[summary]`, `input-schema` comes from the `[intent]` slots, `read-only` is `effect = observe` | let a verb with no `[summary]` reach an agent — `validate` reports `CXER6325` where the author is looking | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §5.1; [`../x/tools.md`](https://github.com/cx-home/cx-platform-agent/blob/main/spec/03-approved/x/tools.md) §2–§3 | in-process — the projection is computed in the host |
| S-29 | `connector` → `http`, the SERVICE surface | mounting a gateway's DECLARED route on the deployment's `[?http-service]`, and reading the request the vendor pushed. S-9 is the client half — this is the inbound one `kind=webhook` needs | mount a route no `[gateway]` declared, serve one at an origin the feature chose, or bind a listener of its own — the listener, the address and the TLS are the deployment's, and a delivery on an unmounted route refuses `CXER6327` | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.10.1, §3.10.6, §3.10.7 | in-process — the kit mounts a route on a service the deployment bound |
| S-30 | `connector` → `db_access` | the `[sql-db]` / `[redis-db]` handle its `open` answers as a `kind=db` gateway's connection, and its four SQL verbs as the bytes; one cursor-column query per page, with the backend handle bound through §4.2's chain | write SQL text into a `[call]`, an audit record or any persisted artifact (I-5); build a second connection pool, a second retry loop or a second isolation story | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.8.1, §3.8.2, §3.8.4, §3.8.6; [`../core/db_access.md`](https://github.com/cx-home/cx-platform-db/blob/main/spec/03-approved/core/db_access.md) §3 | in-process — the kit calls the module that holds the handle |
| S-31 | `connector` → `graphql` | the GraphQL codec: a document parsed and emitted in its canonical form, the request envelope its declared variables are carried in, the response envelope a failure arrives inside and its three outcomes, an error's `extensions.code`, the schema reader introspection and the ingest both use, and the connection page the `connection` pagination style walks | open a socket, hold a handle, read a clock, classify a retry, decide a wait, or yield a partial page — every one of those is the kit's, once; and the kit for its part never re-parses a document the codec parsed (I-13) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.11.1, §3.11.2, §3.11.3, §3.11.9; [`../stdlib/graphql.md`](../stdlib/graphql.md) §9 | in-process — the kit calls the codec |
| S-32 | `connector` → `soap` | the SOAP codec: the envelope built and read in one representation for both versions, the canonical `[err]` one reading makes of two fault vocabularies, the WS-Addressing action the record carries, the WS-Security header the gateway's posture declares, the signature's SCOPE over the `Body`, and the WSDL its discovery and its ingest both read | open a socket, hold a handle, read a clock, resolve a credential from a handle, classify a retry or decide a wait — every one of those is the kit's, once; and the kit for its part never parses an envelope the codec parsed, nor signs one itself (I-13) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.12.1, §3.12.2, §3.12.3, §3.12.9; [`../stdlib/soap.md`](../stdlib/soap.md) §9 | in-process — the kit calls the codec |
| S-33 | `connector` → `sftp` | the SSH session and the file surface behind a `kind=sftp` gateway: the host key verified against a bound known-hosts handle before any credential is resolved, the path and link resolution against the bound root, the directory listing the `listing` pagination style walks, the transfer plan the audit detail is built from, and the SFTP status classification | hold a socket outside the `[link]` the adapter opened; re-implement a path resolution, a bound or an error class the module already decided; walk, retry, budget, record or wait — every one of those is the kit's, once (I-4) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.13.1, §3.13.2, §3.13.3, §3.13.7; [`sftp.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/sftp.md) §9 | in-process — the kit calls the module that holds the session |
| S-34 | `connector` → `ftp` | the RFC 959 control channel, its data connections and the SAME file surface behind a `kind=ftp` gateway: the reply reading, the data endpoint whose host is the control connection's peer, the TLS posture check, the listing, the transfer plan and the reply classification | dial an address a `227` reply named — the bounce; implement TLS, which is `net`'s §3.6 upgrade and the one `http` uses; or let a transfer mode rewrite octets beneath the contract's content address | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.14.1, §3.14.3, §3.14.4, §3.14.8; [`ftp.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/ftp.md) §9 | in-process — the kit calls the module that holds the control connection |
| S-35 | `sftp`, `ftp` → `file_surface` | the one contract both INSTANTIATE: the seven verbs `list`, `stat`, `get`, `put`, `rename`, `delete`, `mkdir`, the `[listing]`/`[entry]` elements, the resume arithmetic and its idempotency statement, the three bounds and the stall floor, and the nine error classes each maps its own protocol codes onto — so a connector feature written against a drop directory does not care which of the two carries it (RULED: 1430-e) | restate one of that page's sentences in a module page, raise one of its bounds, add a class to its closed set — or reach the OTHER instantiation: the two modules share a contract, never a dependency, and a call between them would be a second seam | [`file_surface.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/file_surface.md) §7, §8; [`sftp.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/sftp.md) §3.3; [`ftp.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/ftp.md) §3.3 | in-process — a contract is instantiated in the module, never called across a runtime |
| S-36 | `connector` → `http`, the HELD-OPEN surface | `ws-connect` and the `[ws-conn]` handle of [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7, and `sse-connect`'s `[sse-source]` of §3.6, as the `[link]` a `kind=stream` gateway's `open` answers and the drain its `perform` reads. S-9 is the request/response half and S-29 the inbound one — this is the held-open one | dial a socket itself; follow a redirect on an upgrade; hold a connection outside the `[link]`, or decide whether a dropped one is retried — the classification is the kit's (`connector.md` §3.15.3) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.15, §12; [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7, §3.6 | in-process — the deployment binds the base URL the declared `path=` opens beneath (§4.6) |
| S-37 | `http` → `ws` | the RFC 6455 frame codec [`../stdlib/ws.md`](../stdlib/ws.md): one frame encoded and decoded, the masking transform, fragmentation and assembly, the three control frames, and the `Sec-WebSocket-Accept` derivation §3.7's handshake compares | frame, mask, fragment or validate anything itself; re-code one of `ws`'s `CXER69xx` refusals into its own band; ask `ws` to know that a connection exists | [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7, §15; [`../stdlib/ws.md`](../stdlib/ws.md) §1.1, §9 | in-process — a pure Ring 1 codec, no deployment data of its own |
| S-38 | `connector` → `imap` | the session and the mailbox behind a `kind=imap` gateway: `select`, `search`, `fetch` and `sync` as the bytes, the `(UIDVALIDITY, UID)` addressing a page is a range of, the `MODSEQ` the resume point reads and the `UIDNEXT` it degrades to, the folder list the discovery and the ingest share, and the response classification — `CXER5813`, the epoch change, re-raised unchanged as the one refusal a walk answers directly | address a message by sequence number; re-parse a response the module parsed; re-code an epoch, size or syntax refusal into its own band; walk, retry, budget, record or wait — every one of those is the kit's, once (I-4) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.16.1, §3.16.2, §3.16.3, §3.16.9; [`imap.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/imap.md) §2.3, §2.4, §3.4, §8 | in-process — the deployment binds the server URL the declared `folders=` are read beneath (§4.6) |
| S-39 | `connector` → `smtp` | the session and the submission behind a `kind=smtp` gateway: `send` and `submit` as the bytes, the `[envelope]` that is independent of the message's headers, the `[smtp-reply]` the 4xx/5xx classification reads, the `EHLO` answer the discovery and the ingest share, and the CRLF and dot-stuffing strictness that settles where a message ends | synthesize an envelope from a message's headers — that is how a `Bcc` leaks; hold a second opinion about which byte sequence terminates a body; re-code a line-ending, size or refusal code into its own band; own a send queue, a cadence or a wait | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.17.1, §3.17.2, §3.17.3, §3.17.9; [`smtp.md`](https://github.com/cx-home/cx-platform-mail/blob/main/spec/03-approved/platform/smtp.md) §2.4, §5.3, §5.4, §8 | in-process — the deployment binds the submission URL the declared `envelope-from=` submits through (§4.6) |
| S-40 | `connector` → `fabric` | the delivery layer behind a `kind=bus` gateway: `publish`, `subscribe` and the cumulative `ack` as the bytes, the durable plane whose stream IS a journal stream, the consumer group and its store-persisted offset as the resume identity the walk's stream sequence is read beneath, the subscription vocabulary `bus.md` §2.2 owns, and the §9.1 dead-letter policy the gateway declares rather than passes | add a delivery semantic to `cx-stdlib/bus`, whose contract [`../xap/fabric.md`](../xap/fabric.md) §8 pins as untouched; build a second durability story, a second dead-letter queue or a second offset store; wrap the §12.1 request–reply, which is a call and not a walk; walk, retry, budget, record or wait — every one of those is the kit's, once (I-4) | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.18.1, §3.18.2, §3.18.3, §3.18.9; [`../xap/fabric.md`](../xap/fabric.md) §6, §7, §8, §9, §9.1 | in-process toward an EMBEDDED fabric; XSP XAP (the deployment's fabric URL) toward a served one. The NATS bridge is an integration edge to a non-CX party and is never this column's subject ([`deployment-topology.md`](deployment-topology.md) §3) |
| S-41 | `xap` host → `flow` | the deployment document's `[on …]` rows as the binding set; `start`, `advance` and `rearm` over the deployment's journal; the courier as a `sched` cadence on the boot fiber | contribute authority — the host is a courier, and every step is admitted against the run's recorded basis (1265-WF-40b); serve a kind it does not declare; tick through `fleet` (WF-32) | [`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md) §6.3.1; [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.9, §4.23, §4.24 | in-process — the host runs the runner's law in its own runtime |
| S-42 | `flow` → `xsp`, the XAP host's session | a `by=:peer` step to `to=peer:did:…` as a DELEGATED INTENT — `[delegated-intent run= step= to= from= [do …] [acted-on stream= seq= hash=]]` — carried over the executing environment's authenticated session, which it holds as a resolver row `[peer [xsp-auth-established …] [fn $carry]]`, and the `flow` semantic-feature token that session's transcript-covered selection must carry | open, authenticate or hold a session of its own; emit to a counterparty whose confirmed selection lacks `flow` (`CXER4962`, at validation and again when the runner emits); read the run id as an authority input | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.12b; [`xsp.md`](https://github.com/cx-home/cx-platform-xsp/blob/main/spec/03-approved/xap/xsp.md) §5.0 | XSP XAP (the counterparty's session — the resolver's `[peer …]` row) |
| S-43 | `flow` → `vc`, `did` | the counterparty's `[step-ack …]` as a T1 claim (`[tier :t1]`, one principal signature): `[signature suite=ed25519 …]` over the claim's canonical normative form, verified fail-closed under the key the counterparty's DID resolves to, the suite gated first | complete, or on a wind-back compensate, a step on any ack that did not verify (`CXER4963`); accept a tier or a suite the claim does not name; hold a signing key of its own for the counterparty's half | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.12b; [`../stdlib/vc.md`](../stdlib/vc.md) §4 | in-process — verification is a pure function of the claim and the resolved key |
| S-44 | `flow` → `secrets` | the runner's signing key, named by its HANDLE in `opts.snapshot-key` beside the host's `opts.keystore` and resolved through the one seam for `cx-platform/flow` at each anchor; the key lives for the one snapshot it signs (cx-platform-secrets#2) | carry the key itself — a key value in `opts.snapshot-key`, or a handle with no keystore, refuses `CXER4965`; no snapshot, err or log carries the key | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.23; [`secrets.md`](https://github.com/cx-home/cx-platform-secrets/blob/main/spec/03-approved/platform/secrets.md) §3 | in-process |

### §2.2. The refused directions

A refused direction is a row of its own, because a direction nobody wrote down
is a direction every agent infers differently. **Check** says whether the
refusal is mechanically detectable in a specification's own sentences — the
`yes` rows are exactly the pair table of §4's step; a `no` row is a rule a
person reads and a reviewer holds. **Carrier** is the §2.1 column, and a refused
direction's carrier is `none`: a refusal holds in the same-process shape and in
the distributed one alike, so no carrier can make it legal
([`deployment-topology.md`](deployment-topology.md) §3).

| # | Refused direction | The refusing sentence | Check | Cited | Carrier |
|---|---|---|---|---|---|
| R-1 | `connector` → `flow` | Flow depends on features; a feature never depends on flow. A read-only connector feeding a dashboard must not require a workflow engine it never calls | **yes** | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12.3, §1.2 I-10 (RULED: CK-6) | none — refused in both shapes |
| R-2 | `sync` → `flow` | A sync runs on the deployment's or the runner's cadence with no run in existence; a feature's ingest never depends on flow | **yes** | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12.3, §1.2 I-10 (RULED: CK-6) | none — refused in both shapes |
| R-3 | feature → `flow` | `flow` is a CONSUMER of feature verbs; no feature — connector features included — lists `flow` in its `needs`, and none is required to | no | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6 (RULED: #728 CK-6) | none — refused in both shapes |
| R-4 | `audit` → `store` | `store`: **nothing** — reached only through journal | **yes** | [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §11 | none — refused in both shapes |
| R-5 | `connector` → `sched` | `sched`: nothing directly — the deployment schedules ingestion and token warming; the kit must not own a cadence | **yes** | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 | none — refused in both shapes |
| R-6 | `sync` → `sched` | A capture declares no schedule: there is no `every=`, no `cron=` and no `interval=` attribute and there will not be one; an attribute naming a cadence refuses `CXER6416` | **yes** | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §2.6, §2.1, §12 | none — refused in both shapes |
| R-7 | `connector` engine → a transport's bytes | The engine never sees a transport's bytes: the kind's own protocol module builds, sends and parses them | no | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §1.1, §3.9.1 (I-13) | none — refused in both shapes |
| R-8 | `flow` → a module's state, through a transform step | A transform step performs no act, opens no connection, reads no store and holds no capability — only the run record | no | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.4a (RULED: WF-42) | none — refused in both shapes |
| R-9 | `flow` → a feature's internals, as a mapping | Putting the MAPPING between two connectors' nouns inside either connector is refused: that is a transform step's pure definition, so a step can sit between two features without either learning the other exists | no | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1, §4.4a | none — refused in both shapes |
| R-10 | any module → `cx:audit` | The stream is reserved and `emit` is its one writer; a specification sentence that says "audit" with no row in the audit integration map is a defect in that specification | no | [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §2.5, §11 | none — refused in both shapes |
| R-11 | `audit` → the act it records | Emitting never changes the act; the record is what was decided, not the deciding | no | [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §6.5, §2.2 | none — refused in both shapes |
| R-12 | surface → a value the record does not hold | A surface READS the record, and a value it needs is recorded by a step | no | [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §6.1 | none — refused in both shapes |
| R-13 | library → feature | A library never `uses` a feature: code does not depend on grammar, and authority cannot be smuggled through the code plane | no | [`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md) §1.1 (N-DIST-2) | none — refused in both shapes |
| R-14 | feature → a co-tenant feature's bound host | Every invocation runs inside a resource-scoped `[deny net …]`; a feature reaching another's host refuses `CXER0271` naming it, and that scoped deny IS the isolation between co-tenant features | no | [`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md) §6.3 step 4 (RULED: CK-10, 1437-a) | none — refused in both shapes |
| R-15 | Ring 1 → the platform group | A Ring-1 module never imports one of these; nothing in the Ring-1 directory imports a platform-group one | no | [`README.md`](README.md) §1; [`../stdlib/README.md`](../stdlib/README.md) §1 (RULED: 1427-a) | none — refused in both shapes |

**Why R-15 is not mechanical, stated rather than left to be rediscovered.** The
two `[?lib 'cx-platform/…']` lines that stand in the Ring-1 tree today —
[`../stdlib/README.md`](../stdlib/README.md) §1 and
[`../stdlib/http-client.md`](../stdlib/http-client.md) — are a PROGRAM's imports
shown in an example, not a module's, and the second one is the worked case of a
program importing both halves. The refusal is about a module's import graph,
which a specification's prose does not carry; `ring-import-gate` reads the
import graph itself. A check that read those two lines as violations would cry
wolf on the two pages that state the rule.

---

## §3. The composition patterns

The set is **closed**: a composition an adopter needs that is not one of the
seven below is a decision for the owner, not a variation to improvise. Each
pattern names the enterprise need it answers in one sentence, the modules it
uses, a declaration skeleton drawn from the specifications' own examples, the
§2 rows it crosses, and the reference example that grades it. **A pattern with
no reference example is a defect of this page**, and §3.8 is where those defects
are listed with the issue that owes each one (RULED: COMP-1).

### §3.1. Poll–transform–sink

**The need.** An outside system is read on a cadence, its records are mapped
into another system's nouns, and the result is written to a sink — without
either system's declaration learning that the other exists.

**Modules.** `connector` (the walk), `flow` (the ordering and the transform
step), `journal` or a second connector (the sink).

```cx
[flow name="poll-transform-sink" stall-after=1d
  [args [since::string] [region::string]]
  [step name="pull-contacts"
        [do 'crm-rest/list-contacts' [updated-since $args/since]]]
  [step name="to-order-lines" needs="pull-contacts"
        [compute 'mapping/contacts-to-lines'
          [contacts $steps/pull-contacts/result/contact]
          [region $args/region]]]
  [step name="sink-lines" needs="to-order-lines"
        [do 'orders-db/insert-lines' [lines $steps/to-order-lines/result/line]]]]
```

**Seams crossed.** S-1 (the verbs), S-6 (the transitions), R-8 and R-9 (the
transform reaches no module's state and is where the mapping lives), R-1 (neither
feature names `flow`).

**Graded by.** No reference example — §3.8.

### §3.2. Approval with pivot and compensation

**The need.** A sequence in which one step must be admitted by a person, one
step cannot be undone, and every step before the irreversible one is reversed
automatically when a later step fails.

**Modules.** `flow` (the ordering, the offer, the pivot), `authz` (the PEP that
admits the approval act), `journal` (the transitions and the compensation
entries), the surface (the approval widget and the inbox).

```cx
[flow name="approval-with-pivot" stall-after=1d
  [args [order::string] [amount::decimal]]
  [step name="approve-large" by=:principal to=role:finance
        when="$args[> $_/amount 10000]" deadline=1d
        [do 'orders-db/approve-order' [order $args/order] [amount $args/amount] [decision]]
        [escalate [notify to=role:finance-lead within=2h]
                  [to role:finance-lead within=4h]]]
  [step name="commit-order" needs="approve-large" pivot=true
        [do 'crm-rest/create-contact' [email $args/order] [name $args/order]]]]
```

Compensation is **not** written in the document: `[compensates]` lives on the
command definition, and a failure before the pivot reverses each `:done` step in
reverse document order ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.8); a failure after the pivot is
`:incomplete` and is never compensated ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.7).

**Seams crossed.** S-1, S-4, S-5, S-6, S-7; R-12 (the surface reads the record).

**Graded by.** `order-pipeline` — **#1472**
([`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md)
§2.3, cases `order-pipeline-003-approval`, `-004-escalate`, `-006-compensation`,
`-007-pivot`).

### §3.3. Async bulk export

**The need.** An outside system answers a large read by accepting a job, making
the caller wait, and serving a file — three verbs and an ordering, with no verb
that requires the ordering.

**Modules.** `connector` (the three verbs), `flow` (the ordering and the bounded
wait).

```cx
[flow name="async-bulk-export" stall-after=1d
  [args [tenant::string]]
  [step name="submit" pivot=true [do 'acme/submit-export' [tenant $args/tenant]]]
  [until name="await-export" needs="submit" when="$steps/poll-export/result/@ready"
         attempts=20 every=1m
    [step name="poll-export"
          [do 'acme/poll-export' [job $steps/submit/result/job]]]]
  [step name="download" needs="await-export"
        [do 'acme/download-export' [job $steps/submit/result/job]]]]
```

This is the case that looks like a dependency on `flow` and is not: the flow
supplies the ordering, the retry ladder, the approval and the compensation, and
an adopter without `flow` orders the same three verbs from a script or a surface
([`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12.3).

**Seams crossed.** S-1, S-6, S-10; R-1 (the three verbs stand alone).

**Graded by.** `bulk-export` — **#1492**
([`reference/connectors/bulk-export/`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/bulk-export/bulk-export.test.cxd),
cases `bulk-export-001-job-state-transitions` … `-008-a-deadline-expiry-refuses-loud`),
which grades the three verbs over a real socket ordered by a script and the
flow document's `until` — its iterations, its durable `every=` wait and its
deadline — over the verbs' recorded answers. The skeleton above is itself a
document `flow` validates, its submit the pivot because a job cannot be
withdrawn (`xap-compose-178`; RULED: BEX-1). The flow run over the socket is
§3.8's row.

### §3.4. Inbound webhook

**The need.** An outside system pushes; the deployment verifies the signature,
refuses a replay, answers back-pressure with a `429` and a `Retry-After`, and
records each accepted delivery exactly once.

**Modules.** `connector` (the `kind=webhook` adapter, the credential chain run
in the verify direction, the budget arithmetic run in reverse), `http` (the
mount), `journal` (the landing), `audit` (the record).

```cx
[source
 [gateway name=hook kind=webhook priority=1 signing=hmac-sha256-header rung=snapshot-diff
   doc='the inbound route; the deployment mounts it and binds the verification key'
   [route path='/hooks/orders' method=post]
   [verify header='X-Signature' over=raw-body replay-window=5m
           delivery-id='/delivery_id' dedup=content-address]]]
```

**Seams crossed.** S-9, S-10, S-11, S-12, S-24; R-7 (the bytes are `http`'s).

**Graded by.** `inbound-webhook` — **#1468**
([`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md)
§2.7).

### §3.5. Fan-out over a bus

**The need.** One committed act is delivered to consumers that the producer does
not name, durably, with each consumer group keeping its own position.

**Modules.** `fabric` (the delivery layer, both planes), `connector` (the
`kind=bus` adapter), `flow` (the publish and the confirmation), `journal` (the
durable plane).

```cx
[source
 [gateway name=order-events kind=bus priority=1 auth=none rung=complete-ordered
   subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
   doc='the deployment binds an embedded fabric in one environment and the bridge in another'
   [paginate style=sequence max-pages=500 size=256]
   [dead-letter max-deliveries=5 dlq='orders.dlq']]]
```

```cx
[step name="publish-order" needs="approve-large"
      [do 'order-events/publish' [order $args/order] [tenant $args/tenant]]]
```

The core `[gateway]` element carries only `name=`, `kind=`, `priority=`,
`auth=`, `signing=` and `rung=`; everything else this row says — the subject,
the consumer group, the acknowledgement mode, the backend and the dead-letter
policy — is validated by the fragment the KIND declares, never hard-coded in
the engine (RULED: 1430-d, [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.9.3, §3.18.1).

**Seams crossed.** S-3, S-11, S-23, S-24, S-40; R-7.

**Graded by.** `order-pipeline` — **#1472**
([`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md)
§2.3, case `order-pipeline-005-bus-round-trip`), which grades one publish and
one consume over `kind=bus`. Fan-out across more than one consumer group is
graded by `fabric`'s own conformance corpus and by no reference example
([`fabric.md`](fabric.md); [`../xap/fabric.md`](../xap/fabric.md) §9).

### §3.6. Incremental sync into a store

**The need.** A source is read repeatedly without re-reading what has not
changed, resumably across a restart, with each record landing exactly once.

**Modules.** `sync` (the cursor, the watermark, the dedup index), `connector`
(the walk beneath it), `store` (the watermark and the index), `journal` (the
deltas), `live` (the view over them).

```cx
[source
 [gateway name=orders-db kind=db priority=1 auth=basic rung=snapshot-diff
   [paginate style=cursor max-pages=50 path='/id' param=cursor]
   [capture mode=polling-diff kind=instant key='/id' version='/updated_at'
            since-param=since overlap=5m deletes=unobservable]]]
```

**Seams crossed.** S-13, S-15, S-16, S-17, S-18, S-25; R-2 and R-6 (no run and
no cadence in the declaration).

**Graded by.** `orders-db` — **#1467**
([`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md)
§2.2, §1.2's `sync` column).

### §3.7. Agent surface over verbs

**The need.** An agent is given a system's verbs as described tools, decides
what to do, and never sees or argues with how it is done.

**Modules.** the feature's grammar (the verbs), `x/tools` (the projection),
`authz` (the PEP at the effect point), the `xap` host (the serving surface).

```cx
[verbs
 [verb name=list-contacts effect=observe via=acme-api
  [summary 'List the contacts the tenant can see.']
  [intent [do :list-contacts [updated-since]]]
  [reads contact]]]
```

The agent sees a tool with a schema and never a gateway, a cursor, a token or a
`Retry-After`; every annotation it sees is a hint, and enforcement is the PEP's
and the effect point's ([`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §5.1, §5.3).

**Seams crossed.** S-12, S-26, S-27, S-28; R-14 (an agent cannot reach a host
the deployment did not bind).

**Graded by.** `crm-rest` — **#1466**
([`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md)
§1.2's agent-surface column: six verbs project as six tool descriptors, and a
verb without a `[summary]` refuses `CXER6325` before an agent sees it).

### §3.8. Patterns with no reference example yet

Each row is a defect of this page under COMP-1, recorded rather than hidden.

| Pattern | What is ungraded | The issue that owes it |
|---|---|---|
| §3.1 poll–transform–sink | The poll and the sink are graded by **#1467** and **#1472**; the TRANSFORM is graded by no reference example — the `order-pipeline` document carries no `[compute …]` step, and the transform step's own conformance cases are advisory until the runner code lands ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.4a, RULED: WF-42) | **#1472** — the one example whose document already orders two features' verbs, and so the one that can carry the mapping between them |
| §3.3 async bulk export | The flow document's RUN over a real socket: a step's act runs under the runner's own declared effects, so the connector verb's `net` is refused `CXER0271` whatever the process grant ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §5); `bulk-export` grades the verbs over the socket from a script and the document over their recorded answers | **cx-home/cx-platform-flow#12** |

### §3.9. The scaffold

`cx xap scaffold <pattern>` emits one pattern of §3 as a DECLARATION SKELETON
(RULED: COMP-1), and `cx xap scaffold <skeleton>` one automation skeleton of
§3.10 (RULED: AA-3). The contract is four sentences.

**Input** is a name: one member of the closed set named by §3.1-§3.7, or of
§3.10's closed sub-set of four skeletons, taken as a slug — and, for a skeleton
only, `--answers FILE`, an `[answers [<slot> <value>]…]` document, in which case
the command calls `fill` (§3.10) and emits what `fill` returns: the flow
document and its `[on …]` row with no slot open, or `fill`'s one refusal
(RULED: AA-3; comp-001). With `--answers` the command also requires `--as <principal>` and refuses without it; the emitted row's `as=` is that principal, as `cx flow run` names its actor (RULED: AA-8; comp-003). **Output** is the declaration documents
that pattern states — the flow document, the feature and gateway declarations,
and the deployment binding — plus a README carrying the pattern's need, its
modules, the §2 rows it crosses, the reference example that grades it, and the
list below. Every emitted document parses. **The bodies are data:** the seven
patterns' bodies and the four skeletons are CX documents shipped as data in
cx-platform-flow, and the scaffold, the generated primer chapter and the
studio read those same documents — the command carries no copy of a body of
its own (RULED: AA-1).

**The TODO rule.** What the pattern STATES becomes a declaration; what it does
not state becomes an authoring TODO, never a guess — the discipline
[`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §6.3 fixes for every skeleton the toolchain
emits (RULED: 1430-g), applied here to a composition instead of to an OpenAPI
document. The feature names, the thresholds, the routes, the nouns, the verbs,
every idempotency claim and every deployment fact are TODOs, and each says why
it is one; in a skeleton each TODO is a typed, named `[slot …]` (§3.10). The
command is pure — a name and, for a skeleton, the answers file named on its
command line in; a skeleton or a filled document out — with no network, no
clock and nothing else read from the tree; it never writes into a deployment
document (RULED: AA-3).

**The refusal.** A name outside the closed set is refused with the seven
patterns and the four skeletons named, never with the nearest one
(RULED: AA-3; comp-002): a composition an adopter needs that is not
one of the seven is a decision for the owner, not a variation to improvise,
and a scaffold that answered with something near it would hide that decision
rather than raise it. The skeleton does not run as generated, and says so —
`cx xap init` scaffolds a project that composes unedited because a project has
a working shape, and a composition pattern is a shape.

### §3.10. Automation skeletons (RULED: AA-1, AA-2, AA-3, AA-6)

**The need.** A person who is not a developer says "when this happens, do
that" — from the studio or from `cx xap scaffold` — and gets a flow document and
its binding without writing either by hand. The engine already runs such an
automation; what this section closes is the AUTHORING.

**What a skeleton is.** An automation skeleton is a flow document plus one
`[on …]` row ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.24), in which each TODO is a typed, named
slot, `[slot name= kind=act|field|role|principal|duration|value]`. It is shipped
as data in cx-platform-flow, which owns the vocabulary it uses, and it is
content-addressed and pinnable like any document (RULED: AA-1). The set is a
closed sub-set of its own, not an eighth pattern: exactly the four below, named
`<trigger>-<shape>`, using only the binding kinds the XAP host serves
([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.24) and vocabulary already built (RULED: AA-2).

| Skeleton | The trigger | The shape | Reference example |
|---|---|---|---|
| `on-change-act` | an `intent` row selected by `act=` ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.24) | a committed act leads to `:runner` steps: assign, then notify | its reference `[answers …]` document — flow-180 |
| `on-change-approve` | an `intent` row selected by `act=` | a `:principal` step with `to=role:`, `deadline=`, `[escalate]` and an optional `quorum=`, then the act | its reference `[answers …]` document — flow-181 |
| `on-change-check` | an `intent` row selected by `act=` | a `:runner` step on a connector verb, a `when=` on its recorded result, then the act | its reference `[answers …]` document — flow-182 |
| `on-schedule-act` | a `schedule` row | `:runner` steps | its reference `[answers …]` document — flow-183 |

The value test of a change ("changed to done") is a `when=` guard over `$args`
([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.4), never a second attribute on the row (RULED: AA-2). **Not
in the set:** `webhook` (a `path=` is a deployment fact, and §3.4 covers
webhooks for adopters), `fold` (a named landing on both faces), and `map` or
`until` bodies (an end user has no recorded set to fan out over) (RULED: AA-2).
No skeleton carries `pivot=true`, `by=:agent`, `by=:peer`, `flow=` or
`[compute …]`, so a step a non-developer may not compose is absent by
construction rather than refused after the fact (RULED: AA-4; flow-185).

**The `ux:automate` claim is granted by the tenant's own root `[claims-map]`
document** — `ux.md` §6.5's cascade, position tenant — the same document that
grants `ux:edit`, and never a per-surface override: a session's `[rule …]`
either names `[grant cap="ux:automate"]` at that root or the automations plane
is closed to it (RULED: NAMES-1, AA-4; case ux-134).

**`fill` — one pure def, two callers.** `fill` takes a skeleton and
`[answers [<slot> <value>]…]` and returns the flow document and its `[on …]`
row with no slot left open, or refuses, naming EVERY slot that is unanswered or
answered with a value of the wrong kind in one refusal — never the first alone,
never a silent partial (RULED: AA-3; flow-184). `fill` is a pure def of `cx-platform/flow`, beside the skeleton data, and that one refusal is a code in flow's band ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §8) (RULED: AA-7; flow-184). `cx xap scaffold <skeleton>
--answers FILE` (§3.9) calls it, and the studio's automations plane calls the
same def on the host ([`ux.md`](https://github.com/cx-home/cx-platform-ux/blob/main/spec/03-approved/xap/ux.md) P0-130), so the two cannot produce different
documents from the same answers (RULED: AA-3).

**Graded by.** Each skeleton's case (flow-180 … flow-183) takes its reference
`[answers …]` document and expects `fill`'s output byte for byte, then a clean
`validate`, then `simulate` ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §3) over a declared result table
reaching `:done` and each skipped or refused path; a real-host case,
`case-host-automation`, then starts the run from a committed act on that
host and expects the folded run record ([`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) §4.23) (RULED: AA-6).
Landed with **#1498**'s code wave: flow-180 … flow-185 and `case-host-automation`
all exist and grade the four skeletons above (RULED: NAMES-1, AA-6).

**The path table.** Each skeleton's data document carries a fourth part
alongside `[flow]` and `[on]` — `[paths [path name= [args …] [results …]]…]`,
the declared result table `simulate` runs at publish, slot-marked and filled
from the same answers as the flow itself; a publish is refused unless its
declared path reaches `:done`, and the studio shows that simulated overlay
before the commit (`ux.md` P0-130). `on-change-act`'s own copy is graded by
flow-180 (RULED: NAMES-1, AA-6).

---

## §4. The check — `check-composition-seams`

**What it is.** One step that refuses a specification sentence naming a
dependency §2.2 forbids. The page above is normative with or without it; the
step is what keeps a later edit from contradicting the page silently.

**What it reads.** Every `*.md` under the two ring trees this page and
[`../stdlib/README.md`](../stdlib/README.md) index — `spec/03-approved/platform/`
and `spec/03-approved/stdlib/` — both of them, so that the pair
table is the only thing that changes when a module gains a refused row. A file's
**owning module** is its path stem: `connector.md` is owned by `connector`.

**The pair table.** Exactly the §2.2 rows whose **Check** column says `yes`:

| From | To | Cited |
|---|---|---|
| `connector` | `flow` | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12.3 (RULED: CK-6) |
| `sync` | `flow` | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §12.3 (RULED: CK-6) |
| `audit` | `store` | [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) §11 |
| `connector` | `sched` | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12 |
| `sync` | `sched` | [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) §2.6 |

**What a violation is, stated exactly.** A line of a specification file whose
owning module has a pair-table row toward `<to>`, and which is either

1. a module reference — the line carries `[?lib 'cx-platform/<to>'` or
   `[?lib 'cx-stdlib/<to>'`; or
2. a dependency sentence — the line, with backticks removed and lowercased,
   matches `(depends on|calls into|calls) +(the )?<to>` at a word boundary,

**and which does not carry a refusal marker** on the same line: `never`,
`no dependency`, `must not`, `does not`, `cannot`, `refus`. The marker rule is
what makes the check usable rather than loud: every specification states its own
refusals in exactly those words — five sentences in
[`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) and [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) say "never depends on
flow" today — and a check that read a refusal as a violation would be turned off
within a week.

**The second refusal — a seam row with no carrier (RULED: COMP-2).** The step
also reads THIS page's §2.1 and §2.2 tables and refuses a seam row whose
`Carrier` cell is empty. A seam row is a line whose trimmed form begins `| S-`
or `| R-`; its carrier is the row's last cell. An empty cell is a seam nobody
decided the deployment story for, which is the §2 table drifting away from
[`deployment-topology.md`](deployment-topology.md) §3 silently — exactly what
the column exists to stop. The check reads the cell and never its CONTENT: what
a carrier may say is [`deployment-topology.md`](deployment-topology.md) §3's,
not this step's. If either table's header does not end in a `Carrier` column the
step fails the same way rather than passing over a shape it cannot read.

**Its exit.** `0` when no line violates a pair and every seam row carries a
carrier; `1` listing every violation as `<file>:<line>: <from> → <to>: <the
sentence>`, and every carrier violation as `<file>:<line>: empty carrier: <the
row>`; `2` when an input directory is missing, because a check that scanned
nothing must be loud rather than clean.

**Its self-test.** `--self-test` runs the detector over strings and touches no
file. The **catch** cases are one per pair plus both detection forms: a
`connector`-owned line that says the kit depends on flow; a `connector`-owned
`[?lib 'cx-platform/flow' as=flow]`; a `sync`-owned line that calls into flow; an
`audit`-owned line that depends on store; a `connector`-owned line that calls
sched. The **no-catch** cases are the sentences the tree actually carries: "a
feature never depends on flow", "a connector feature never depends on `flow`",
"**Flow depends on features; a feature never depends on flow.**" — whose
`depends on` is followed by `features`, not by the refused target — a line whose
only trigger word is in a module this pair table does not name, and a
`must not call flow` sentence. The carrier refusal adds **one catch case** — a
seam row whose last cell is empty — and **one no-catch case** — a seam row
carrying a carrier — so that both halves of the step are tested the same way. A
failing self-test exits `1` and the scan does not run.

**Where it runs.** It is a step of the post-merge pipeline: a row of
`TEST_TARGETS` in the Makefile, on the pattern
[INT-11](../../../ledger/rulings_2026_09_12_integrator_decisions.md) established
for `verify-doc-links` — the target runs the self-test first and the scan
second, and it is self-sufficient, needing nothing a build or a documentation
render would have produced. It is also selected by the pre-merge pipeline
whenever a specification under either ring tree changes.

**This branch implements it.** The step is `scripts/check_composition_seams.cx`
behind the Makefile target `check-composition-seams`. The specification states
the check; the implementation carries no rule this page does not state.

---

## §5. Integration map — what this page owes each platform specification

The shape is [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §12's, applied to a page that
declares no surface: what this page TAKES from each neighbor, and what it must
not do to it.

| Neighbor | What this page uses | What it must NOT do |
|---|---|---|
| [`README.md`](README.md) | the module index and the ring rule of §1, §3 | restate which modules exist, or give a module a ring |
| [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) | §1.1's ownership line, §5.1's projection, §12's integration-map SHAPE, §12.3's refusal | add an attribute, a kind or a refusal the kit does not declare |
| [`sync.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/sync.md) | §2.1's capture declaration, §2.6's cadence refusal, §12's map, §12.3's refusal | restate a diff, a dedup key or a reseed plan |
| [`flow.md`](https://github.com/cx-home/cx-platform-flow/blob/main/spec/03-approved/platform/flow.md) | §2.1's document shape, §4.4a's transform step, §4.24's binding kinds, §6 and §6.1's map | add a word to the closed vocabulary, or place a seam `flow.md` does not state |
| [`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) | §2.5's reserved stream, §6.5's "emitting never changes the act", §11's map | add a component row — §11 is the closed registry, and a row belongs there |
| [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) | §11's map: the seams and the sentence that this module decides nothing | restate a route, a tenant rule or a rotation |
| [`fabric.md`](fabric.md), [`../xap/fabric.md`](../xap/fabric.md) | the two planes and the "invents nothing below itself" floor | give the delivery layer a second durability story |
| [`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md), [`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md), [`live.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/live.md), [`authz.md`](../stdlib/authz.md) | what the maps above already say crosses to them | state a seam their own specifications do not |
| [`../xap/xap_feature_distribution_market.md`](../xap/xap_feature_distribution_market.md) | §1.1's two dependency planes, §1.2's contract surface, §6.3's host steps and co-tenancy narrowing | change the contract revision, or restate a package kind |
| [`../x/tools.md`](https://github.com/cx-home/cx-platform-agent/blob/main/spec/03-approved/x/tools.md) | the tool-descriptor model §2–§3 that a feature's verbs project into | perform or redefine the projection |
| [`deployment-topology.md`](deployment-topology.md) | §1's runtimes and §3's carrier rule, which §2's `Carrier` column names per row | state a runtime, a profile or a binding field — this page says which modules meet, that page says where they run |
| [`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md), [`../../../reference/shop/README.md`](../../../reference/shop/README.md) | which example grades which pattern | make a reference example normative — the specifications are the truth, and an example grades |

**The rule this map rests on.** This page owes every platform specification a
row, and it refuses to state a seam no specification states: a seam that belongs
here and is written nowhere is raised as a finding against the specification that
owes it, never written into §2 as though it were already ruled.

---

## §6. Decisions collected

| Id | What it fixed | Normative at |
|---|---|---|
| **COMP-1** | the platform's composition is stated once, checked, and read by the agents that build on it: this page, its seam table, its closed set of patterns, its check — and that a pattern with no reference example is a defect of the page | the whole page; §3.8 |
| **CK-6** (#728) | flow depends on features and a feature never depends on flow; a connector's verbs are emitted by any emitter through one PEP, and its ingestion runs with no run in existence | R-1, R-2, R-3, §3.3 |
| **1437-a** | the resource-scoped `[deny net "host:port"]` IS the isolation between co-tenant features; the co-hosting opt-in and the boot refusal for co-tenancy are dropped | R-14, S-26 |
| **WF-42** | a step binds its intent from the run record, and the transform step `[compute …]` is where a mapping between two features lives — pure, recorded, reaching no module's state | R-8, R-9, S-1, §3.1 |
| **1430-d** | the engine owns only the loop invariants every connection shares; everything kind-specific is the adapter's and is DECLARED by it, the core schema carrying only `name= kind= priority= auth= signing= rung=` | R-7, S-9, §3.5 |
| **1430-g** | onboarding one connector of any kind costs a declaration, two definitions and a deployment binding — never protocol or engine code; what a description states becomes a declaration and what it does not becomes an authoring note, never a guess | S-24, §3.4, §3.6 |
| **1427-a**, **1427-g**, **OL-15** | the ring directories and their catalogs; placement — ring, specification directory, code directory and namespace — is decided before the specification is written | §0 |
| **XAP-1a**, **XAP-1b** | the deployment host embeds the flow runner: its bindings are the deployment document's `[on …]` rows over `schedule`, `intent` and `webhook`, and its courier is a `sched` fixed-delay cadence on the boot fiber, whose blocking park is the sched safepoint | S-41 |

---

## §7. Cross-references

- [`README.md`](README.md) — the platform group's module index.
- [`deployment-topology.md`](deployment-topology.md) — the runtimes, the two deployment shapes and the carrier of every cross-runtime seam.
- [`../stdlib/README.md`](../stdlib/README.md) — the Ring 1 module index.
- [`../core/cx_partition.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/03-approved/core/cx_partition.md) §10 — the membership test that decides a module's ring.
- [`../process/delivery-grammar.md`](../process/delivery-grammar.md) — the words this page's step, pipeline and run sentences use.
- [`../../../reference/connectors/README.md`](https://github.com/cx-home/cx-platform-connector/blob/main/reference/connectors/README.md) — the seven reference examples and the axes each one teaches.
