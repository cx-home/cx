# `cx-stdlib/graphql` — the GraphQL client codec: a document as a tree, a variable as the only place a value enters, and a failure that arrives inside a 200

```cx
[module-meta name=graphql ring=1 tier=A status=current
  [standard ref='GraphQL' title='GraphQL specification, October 2021 (the language, the execution response format and the introspection schema)']
  [standard ref='GraphQL Cursor Connections' title='the Relay connection specification — edges, node, pageInfo.hasNextPage and endCursor: the pagination style the connector kit registers for this kind']
  [standard ref='RFC 8259' title='JSON (the response envelope and an introspection result arrive as parsed JSON — json:parse is the caller and never this module)']]
```

**Status:** New. Authored 2026-09-14 for **#1429** under **RULED: GQL-1**
(`ledger/rulings_2026_09_12_integrator_decisions.md`), with **RULED: 1430-c**,
**1430-d** and **1430-g**
(`ledger/rulings_2026_09_14_connector_transports_1430c.md`,
`ledger/rulings_2026_09_14_connector_ingest_1430g.md`) as the line it is
written under. Every decision was recorded before this document existed.

The corpus was written **before the implementation** — `conformance/stdlib/graphql.cxd`
was red by construction while §1–§11 were the only thing that fixed a value
(§7). The module row in `conformance/gates.cxd` is `enforced` and this page's
`status` is `current` since the commit that landed `stdlib/graphql.cx` +
`vcx/code/stdlib_graphql.v` — the `audit` precedent of #1422, the `connector`
precedent of #1430 and the `sync` precedent of #1434.

**Placement, stated before the spec rather than discovered after it (OL-15).**
Ring **1** — every def is pure, the module opens nothing and holds no handle.
Namespace `cx-stdlib/graphql`, spec `spec/03-approved/stdlib/graphql.md`, corpus
`conformance/stdlib/graphql.cxd` (`ring=1`), source `stdlib/graphql.cx`, code
`vcx/code/stdlib_graphql.v`, band `CXER6500–6599`. That placement is not prose
here: it is this module's row in `registry/modules.cxd`, `status=current` since
the code landed, and it is the row 1430-c's placement table decided (GQL-1's
placement stands).

---

## §1. Scope

This module is a **codec**. Text and values in, text and values out: it builds a
GraphQL document, carries that document's variables, reads a response envelope,
classifies the errors the envelope carries, validates an operation against a
schema, measures a document's cost against a bound, and projects a connection's
page. It is the **client** half and nothing else (GQL-1).

### §1.1. Boundaries — what this codec owns, and what it does not

| This module owns | Whose it is otherwise |
|---|---|
| the GraphQL **language**: parsing an executable document and an SDL schema, and emitting a canonical document | — |
| the **request envelope** — `query`, `operationName`, `variables` — as a value a transport serializes | the serialization is `json`'s; the sending is `http`'s |
| the **response envelope** — `data`, `errors`, `extensions` — and the three outcomes it can carry | the bytes are `http`'s; `json:parse` is the caller's |
| reading an error's `extensions.code` | mapping that code onto a retry class is the connector kit's (`connector.md` §3.11.3) |
| the **schema**, from SDL or from an introspection result, and validation against it | fetching an introspection result is the kit's `describe` (`connector.md` §3.11.5) |
| the **connection** projection — `pageInfo.hasNextPage`, `endCursor`, the edges' nodes | the walk, its stop rule and its bounds are the kit's (`connector.md` §2.2, §3.2) |
| **cost**: a document's depth, aliases, fields and operations, measured against a bound | a budget, a window and a wait are the kit's (`connector.md` §3.4, I-4 there) |
| the **GraphQL server half** — a schema executor, a resolver model, subscriptions over a socket | **nobody's, this release.** GQL-1 made it a recorded trigger, and §1.3 names it as a landing rather than leaving it a silence |

**No transport, ever.** This module never opens a socket, reads a clock, holds a
handle or requires a capability. A GraphQL call is an HTTP POST, and the HTTP is
`cx-platform/http`'s — reached through the connector kit's `kind=graphql` adapter
(`connector.md` §3.11) or by a caller that does it itself. That boundary is what
makes every decision here gradeable from a fixture with no listener.

**No vendor's connector.** This document names no downstream consumer, no vendor
and no product (1085-e). The first consumer is the connector under **#1334**, and
that is the whole of what is said about it.

### §1.2. Invariants

| # | Invariant | Why it may not move |
|---|---|---|
| **I-1** | **A document is an ELEMENT TREE.** Text is an input to `parse` and an output of `emit`, and is a document at no other moment | a codec whose intermediate form is a string is a codec whose callers concatenate |
| **I-2** | **A value enters a document as a VARIABLE and never as query text.** `request` carries values in the envelope's `variables` member, and the query text it answers is the document's canonical form, byte for byte | there is then no escaping question, because there is no interpolation. This is the injection class removed rather than defended against (`graphql-011`, `graphql-057`) |
| **I-3** | **Every def is PURE and Ring 1**: no socket, no clock, no capability, no handle, no ambient state. Every answer is a function of the arguments | it is why the whole corpus is hermetic and graded at every profile, the `embed` profile included |
| **I-4** | **One request is ONE operation.** A batched list is refused in both directions | a batch is N budgets, N audit records and N classifications inside one call, which is the control `1430-d` refused to lose (`graphql-016`, `graphql-054`) |
| **I-5** | **This module READS a classification and decides none.** It answers the state and the code; retryability, waiting, the budget and the record are the connector kit's | a second retry loop is the defect CK-8 refused, and a codec is where one would be written next |
| **I-6** | **A validation failure is an inspectable VALUE; a malformed input is an `[err]`.** The two are never conflated | the `jsonschema` and `validate` outcome shape, so a caller that reads one reads this one (`graphql-032`, `graphql-033`) |
| **I-7** | **A bound is measured over the document BEFORE the call, and a refusal names the bound.** Never a truncation, never a clamp | a client that sent a depth bomb and let the server refuse it has spent the server's budget to learn what it could have counted |
| **I-8** | **Absence and null are different answers, and a supplied null is CARRIED.** | GraphQL is one of the few protocols where the difference is observable: `after: null` asks for the first page and an omitted `after` may mean the server's own default (`graphql-015`) |

### §1.3. Named landings — spec'd here, unbuilt elsewhere, each with its consumer

| The landing | Where it lands | Its consumer |
|---|---|---|
| `stdlib/graphql.cx` + `vcx/code/stdlib_graphql.v` — the twelve defs | this module's own code commit; the gates row flips with it | the `kind=graphql` adapter (`connector.md` §3.11) and the connector under #1334 |
| **the server half** — a schema executor, a resolver model, subscriptions over a socket | a recorded trigger, not this release (GQL-1) | named so the absence is a landing and not a gap |
| **persisted queries** — sending a document's hash instead of its text | not specified here; the hash a vendor wants is the vendor's, and §10.3 flags it | a future decision, with its own consumer |
| **`@defer` / `@stream` incremental delivery** — a response arriving in parts | not this release. `parse` accepts the directives as ordinary directives; `response` reads ONE envelope (§2.3) and says so | named so a partial-delivery response is a refusal an author can read, not a silent misparse |

### §1.4. The consumers, and why this is a module and not code inside each connector

Three consumers, today and named: the connector kit's `kind=graphql` adapter,
which is the reason 1430-c pulled this module into the release; the kit's
**ingest** (`connector.md` §3.11.9), which turns an SDL document or an
introspection result into a connector package skeleton at build time and needs
exactly this module's schema reader; and any CX program that calls a GraphQL
endpoint with `http` directly.

Written inside a connector instead, the parse, the cost bound and the envelope
reader would be written once per connector — which is the divergence 1430-d was
written against, one layer down.

---

## §2. The conceptual model

### §2.1. The document — an element tree, never concatenated text

`parse` answers a `[document]` carrying one or more `[operation]` children and
zero or more `[fragment]` children. An operation carries `name=`, `kind=`
(`:query`, `:mutation` or `:subscription`), its declared variables and its
selection set; a field carries its name, its `alias=` where it has one, its
arguments and its own selection set.

```cx
[document
  [operation name=Products kind=:query
    [variable name=first type='Int!' null=false]
    [variable name=after type='String' null=true]
    [field name=products
      [argument name=first variable=first]
      [argument name=after variable=after]
      [field name=edges [field name=cursor] [field name=node [field name=id] [field name=name] [field name=price]]]
      [field name=pageInfo [field name=hasNextPage] [field name=endCursor]]]]]
```

A document that is an element tree is a document a CX program can **read**: a
walker can ask which fields an operation selects without a second parser, and
the kit's ingest can name a verb from an operation without a regular expression
over text (§3.11.9 of `connector.md`).

### §2.2. Variables — the only place a value enters a document

A variable is declared on the operation with a type, and supplied at `request`
time from a map. The carrier mapping is closed:

| GraphQL type | CX carrier | A mismatch |
|---|---|---|
| `Int` | integer | `CXER6502`, never a coercion |
| `Float` | decimal | `CXER6502` |
| `String` | string | `CXER6502` |
| `Boolean` | bool | `CXER6502` |
| `ID` | string **or** integer — the specification admits both | `CXER6502` for anything else |
| an enum | an atom, rendered as the enum's name | `CXER6502` |
| an input object | a map, recursively under this table | `CXER6502` |
| a list type | a sequence, recursively under this table | `CXER6502` |
| a custom scalar | carried **verbatim**, whatever its carrier — the schema says nothing about its shape and neither does this module | — |

A non-null type (`Int!`) with no supplied value and no default is `CXER6502`
naming the variable; a nullable type with a **supplied** null carries the null
(I-8); a variable the operation does not declare is `CXER6502` naming it. The
refusal happens at build time, which is the whole point: a server would answer a
200 carrying an error for each of these.

### §2.3. The response envelope — a failure inside a 200

A GraphQL response is one JSON object carrying `data`, `errors` or both, and
optionally `extensions`. `response` answers

```cx
[response
  [data
    [products
      [edges [edge cursor='c1' [node id='p-1' name='Anvil' price=1200]]]
      [page-info has-next-page=true end-cursor='c1']]]
  [errors
    [error message='price unavailable' path='products/edges/0/node/price'
      [extensions code='INTERNAL_SERVER_ERROR']]]]
```

A body carrying neither `data` nor `errors` is not a GraphQL response
(`CXER6503`); an `errors` member that is not a list is `CXER6503`; an error with
no `message` is `CXER6503`. A **list** body — the batched form — is `CXER6507`
(I-4). Each of those refusals exists because the alternative is a caller reading
a gateway's error page as a successful result.

### §2.4. Error classification — `extensions.code`, read and never decided

`extensions.code` is the one member vendors converged on, and `error-code`
answers it verbatim, or the **empty string** where the error carries none — an
absent code is an ordinary classification input, not a failure (`graphql-025`).

This module **classifies nothing further**. Which codes are retryable, what a
wait is and whether a page may be yielded are `connector.md` §3.11.3's, and I-5
is why: a codec that decided retryability would be the second retry loop CK-8
refused.

### §2.5. The connection — `pageInfo.hasNextPage` and `endCursor`

A Relay connection is `edges[].cursor`, `edges[].node` and `pageInfo`.
`connection` projects one, given the path that names it inside `data`:

```cx
[connection has-next-page=true end-cursor='c2' continuation='c2' empty=false
  [node id=p-1 name=Anvil price=1200]
  [node id=p-2 name=Rope price=450]]
```

- `has-next-page=false` makes `continuation=''` — the **absent** continuation,
  whatever `endCursor` still holds. A server that answers a cursor past the end
  is the ordinary case, not an error.
- `empty=true` when the connection carries no edge. This is this kind's reading
  of EMPTY, **reported** and not acted on: `connector.md` §2.2's four stop
  reasons are the kit's and are not restated here.
- `hasNextPage` true with an absent or null `endCursor` is `CXER6510`: the
  server says there is more and hands back nothing to ask with, so continuing
  would loop and stopping would truncate silently.
- A `pageInfo` that is not an object, and a cursor over the length bound, are
  `CXER6510`.

A connection cursor is **opaque**. There is no arithmetic on it, which is why
the kit's `page` and `offset` styles are not this kind's (`connector.md` §2.2).

### §2.6. The schema — SDL and introspection, one representation

`schema` accepts **either** SDL text **or** a parsed introspection result and
answers the same `[schema]`. Two sources, one representation, pinned by a case
(`graphql-031`) rather than left to the reader: an estate that ingests SDL at
build time and validates against a live introspection result must not get two
answers.

A field carries `null=` and `list=` as separate facts, because
`[ProductEdge!]!`, `[ProductEdge]!` and `ProductEdge` are three different
contracts and a mapping that kept only the type name would flatten them into
one (`graphql-035`). That is exactly the fidelity `connector.md` §6.3's carrier
mapping needs from the ingest side.

---

## §3. Semantics

### §3.1. Determinism, purity and the ring

Every def is **pure** (I-3): same arguments, same answer, no effect, on every
profile. There is no `$now` argument because nothing here reads a clock, and no
handle because nothing here is opened. A `ring=1` case is graded at every
profile including `embed`, which has no http-client pack — the second reason no
def touches a transport.

### §3.2. Parse and emit — the canonical form, and its idempotence

A comma is **insignificant** in GraphQL. The canonical form therefore carries
none, separates every token with a single space, and is one line:

```
query Products($first: Int! $after: String) { products(first: $first after: $after) { edges { cursor node { id name price } } pageInfo { hasNextPage endCursor } } }
```

Two authors whose documents differ only in whitespace and commas emit the same
bytes, which is what makes a document's content address stable — and a stable
address is what lets a persisted-query decision (§1.3) land later without
changing this rule.

**Idempotence.** `emit(parse(emit(parse(t)))) = emit(parse(t))` for every `t`
this module parses (`graphql-003`). A canonical form that moved on the second
pass would make a document's address depend on how many times it had been read.

`parse` carries a fragment **unexpanded** (`graphql-006`): `emit` must answer
text the server accepts, and expansion is `cost`'s (§3.4). A document whose text
is over the byte bound is refused **before** the parse (I-7).

### §3.3. The request envelope — one operation, never a batch

`request` answers `[request query= operation-name= [variables …]]`. The
operation name is carried even for a single-operation document: a server's logs
and its persisted-query cache both key on it. A document carrying more than one
operation is `CXER6507` at `request` (I-4) — the refusal is here and not at the
transport, so no adapter has to decide which of N results the call was.

### §3.4. The three outcomes, and who decides what to do with them

| `outcome` answers | When | Who decides what to do |
|---|---|---|
| `:ok` | `data` present, no `errors` | the caller may read `data` |
| `:failed` | `errors` present, `data` absent or null | `connector.md` §3.11.3 classifies, from `extensions.code` |
| `:partial` | `data` **and** `errors` together | `connector.md` §3.11.3 — the kit refuses the page `CXER6330` rather than yielding half of it, because a walk that yielded partial pages loses rows silently |

`:partial` is the state no status code can express, and reporting it rather than
folding it into either neighbour is the whole reason `outcome` is a def and not a
boolean.

`cost` expands fragments and then counts: depth, aliases, fields, nodes and
operations. A **fragment cycle** does not terminate under expansion and is
therefore refused (`CXER6506`) rather than bounded — an expansion bound would
answer "too big" for a document that is not big, it is infinite (`graphql-053`).

### §3.5. Validation is total

`validate` answers `[ok]` or `[invalid [violation …] …]`, never silence and never
a partial verdict. A violation names the field and the type it was selected on,
or the argument and its declared type. A schema this module cannot read is an
`[err]` (`CXER6508`), not an empty verdict: "validated against nothing" must not
look like "valid" (I-6).

### §3.6. The connection walk — what this module projects and what the kit decides

This module **projects** a page (§2.5) and reports its emptiness and its
continuation. The kit applies `connector.md` §2.2's one stop rule to what is
reported — `:absent`, `:empty`, `:cycle`, `:max-pages` — and owns `[seen]`, the
page count and the bound. The split is `connector.md` §3.9.4's `continuation`
hook exactly: **the adapter reports, the core decides.**

---

## §4. The public function surface

### §4.1. The twelve defs

| Function | Signature | Answers |
|---|---|---|
| `parse` | `($text::string $opts::map {})` → element | `[document …]`, or an `[err]` |
| `emit` | `($document::element $opts::map {})` → string | the canonical form (§3.2) |
| `schema` | `($source::any $opts::map {})` → element | `[schema …]` from SDL text or an introspection result, or an `[err]` |
| `request` | `($document::element $args::map {} $opts::map {})` → element | `[request query= operation-name= [variables …]]`, or an `[err]` |
| `response` | `($body::any)` → element | `[response [data] [errors] [extensions]]`, or an `[err]` |
| `outcome` | `($response::element)` → element | `[outcome state=:ok\|:partial\|:failed]` |
| `errors` | `($response::element)` → `[sequence element]` | the `[error …]` children, in the order sent (empty for `:ok`) |
| `error-code` | `($error::element)` → string | the error's `extensions.code`, or `''` |
| `cost` | `($document::element $opts::map {})` → element | `[cost depth= aliases= fields= nodes= operations=]`, or an `[err]` on a fragment cycle |
| `bound` | `($document::element $bounds::map {})` → element | `[ok]`, or an `[err]` naming the bound |
| `validate` | `($document::element $schema::element)` → element | `[ok]` or `[invalid [violation …] …]` |
| `connection` | `($response::element $path::string $opts::map {})` → element | `[connection …]`, or an `[err]` |

### §4.2. Ring, purity, capability and effects of every def

| Function | Ring | Purity | Capability | Effects | Graded by |
|---|---|---|---|---|---|
| `parse` | 1 | pure | none | none | `graphql-001 … 008`, `056`, `058`, `059` |
| `emit` | 1 | pure | none | none | `graphql-002`, `003`, `057` |
| `schema` | 1 | pure | none | none | `graphql-030`, `031`, `036`, `055` |
| `request` | 1 | pure | none | none | `graphql-010 … 016` |
| `response` | 1 | pure | none | none | `graphql-020 … 028`, `054` |
| `outcome` | 1 | pure | none | none | `graphql-020`, `021`, `022` |
| `errors` | 1 | pure | none | none | `graphql-020`, `023` |
| `error-code` | 1 | pure | none | none | `graphql-024`, `025` |
| `cost` | 1 | pure | none | none | `graphql-005`, `052`, `053` |
| `bound` | 1 | pure | none | none | `graphql-050`, `051`, `052` |
| `validate` | 1 | pure | none | none | `graphql-032 … 034` |
| `connection` | 1 | pure | none | none | `graphql-040 … 047` |

**Twelve defs, twelve pure, no capability and no effect point.** The table has no
column that varies, and that is the statement: a module with an impure def here
would be a platform-group module in a Ring 1 directory, which `make placement-gate`
refuses and which the corpus would expose at the `embed` profile first.

### §4.3. The `opts` every def takes

| Key | Defs | Meaning |
|---|---|---|
| `max-bytes` | `parse` | a tightening of §5's document byte bound, never a loosening |
| `max-operations` | `parse` | a tightening of §5's operations-per-document bound |
| `max-depth`, `max-aliases`, `max-fields` | `bound`, `cost` | the document bounds of §5, tightened by the caller — a deployment's tightening reaches here through the kit (`connector.md` §4.6) |
| `max-schema-depth`, `max-schema-nodes` | `schema` | the schema bounds of §5 |
| `max-cursor` | `connection` | the cursor-length bound of §5 |
| `strict` | `validate` | when true, a violation this module would report as a warning class becomes a violation — the mode a gate runs validation in |

The options key set is closed: a key not in this table's rows for the def (and `operation-name` for `request`, §3.3) is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `graphql-060`; RULED: GAPS-1). `request`'s `$args` is the operation's variables (§2.2, I-2), the caller's own data, and stays open — a variable the operation does not declare is `CXER6502`.

A key naming a bound **above** the ceiling in §5 is `CXER6500`'s sibling
refusal per def, exactly as a deployment raising a kit bound is `CXER6300`
(`connector.md` §4.6): a bound is a ceiling a caller lowers and never raises.

### §4.4. Verbs deliberately absent

- **No `execute`, `send`, `fetch` or `client`.** They would be a transport, and
  the transport is `http`'s through the kit (I-3, §1.1).
- **No `retry`, `backoff` or `classify-retryable`.** They are the kit's, once
  (I-5, `connector.md` §3.3).
- **No `serve`, `resolve` or `subscribe`.** The server half is a recorded
  trigger (GQL-1, §1.3).
- **No `escape` or `quote`.** A module with an escaping helper is a module whose
  callers interpolate; I-2 removes the need rather than supplying the tool.
- **No `batch`.** I-4.

---

## §5. Bounds, and the attack surface the corpus carries

Every bound is a spec'd ceiling a caller may lower (§4.3) and may not raise. A
value outside its bound is a refusal naming the bound — never a truncation and
never a clamp.

| Bound | Ceiling | Refusal |
|---|---|---|
| document text bytes | 1 MiB | `CXER6500`, counted **before** the parse |
| operations per document | 64 | `CXER6501` |
| selection depth | 32 | `CXER6504` |
| aliases per selection set | 64 | `CXER6505` |
| fields per document, after fragment expansion | 5 000 | `CXER6506` |
| fragment expansions | 10 000 | `CXER6506` |
| fragment cycle | — | `CXER6506`, refused rather than bounded (§3.4) |
| variables per operation | 256 | `CXER6502` |
| schema nesting depth | 64 | `CXER6509` |
| schema nodes | 200 000 | `CXER6509` |
| connection cursor length | 4 KiB | `CXER6510` |
| operations per request | **1** | `CXER6507` (I-4) |

The response body's byte bound is **not** this module's: the bytes are the
transport's and `connector.md` §8's 64 MiB ceiling is where they are refused,
before anything here is called.

### §5.1. The eight attack classes the corpus grades

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A depth bomb** — a cyclic schema letting a finite document ask for an unbounded traversal | `CXER6504` | `graphql-050` |
| 2 | **Alias amplification** — one expensive field aliased N times, N resolutions inside ONE request that no per-request budget counts | `CXER6505` | `graphql-051` |
| 3 | **Complexity through fragments** — a small document whose expansion is not, and two fragments that spread each other | `CXER6506` | `graphql-052`, `graphql-053` |
| 4 | **Batching** — a list of operations in one envelope: N budgets, N records and N classifications the kit cannot see | `CXER6507` | `graphql-016`, `graphql-054` |
| 5 | **An introspection bomb** — a discovery document nested or expanded past the schema bounds; exactly as untrusted as a response body | `CXER6509` | `graphql-055` |
| 6 | **A name outside the grammar** — a name, alias or operation name that GraphQL's own production does not admit, and CR, LF or NUL in one, which would reach a header, a log line and an audit detail | `CXER6511` | `graphql-056` |
| 7 | **Interpolation** — a value spliced into query text rather than carried as a variable | none — there is no interpolation to refuse (I-2); the corpus pins that the two documents are **not** equal, so an inlining "optimization" fails here rather than in an estate | `graphql-011`, `graphql-057` |
| 8 | **An envelope that lies** — neither `data` nor `errors`; an `errors` member that is not a list; an error with no message | `CXER6503` | `graphql-026 … 028` |

---

## §6. Error codes

Band **`CXER6500–CXER6599`**, registered in `governance.md` §9.6 with this
spec — the `audit` precedent of #1422 and the `connector` precedent of #1430,
because every code below is asserted by a corpus case that exists before the
implementation. Allocated: `6500–6511`. Reserved: `6512–6599`.

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6500` | `E_GRAPHQL_PARSE` | the document text does not parse; or its bytes are over the byte bound, counted before the parse |
| `CXER6501` | `E_GRAPHQL_DOCUMENT_INVALID` | two anonymous operations; an `operation-name` naming none; more operations than the bound |
| `CXER6502` | `E_GRAPHQL_VARIABLE` | a variable the operation does not declare; a non-null variable with no value and no default; a value the declared type's carrier does not carry; more variables than the bound |
| `CXER6503` | `E_GRAPHQL_RESPONSE_INVALID` | a body carrying neither `data` nor `errors`; an `errors` member that is not a list; an error with no `message` |
| `CXER6504` | `E_GRAPHQL_DEPTH_BOUND` | the selection depth is over its bound |
| `CXER6505` | `E_GRAPHQL_ALIAS_BOUND` | the alias count is over its bound |
| `CXER6506` | `E_GRAPHQL_COST_BOUND` | the expanded field count or the expansion count is over its bound; or a fragment cycle, which is refused rather than bounded |
| `CXER6507` | `E_GRAPHQL_BATCH_REFUSED` | a document carrying more than one operation at `request`; a response body that is a list (I-4) |
| `CXER6508` | `E_GRAPHQL_SCHEMA_INVALID` | an SDL document or an introspection result this transform does not accept |
| `CXER6509` | `E_GRAPHQL_SCHEMA_BOMB` | the schema is over the depth or node bound |
| `CXER6510` | `E_GRAPHQL_CONNECTION_INVALID` | `hasNextPage` true with an absent or null `endCursor`; a `pageInfo` that is not an object; a cursor over the length bound |
| `CXER6511` | `E_GRAPHQL_NAME_INVALID` | a name, alias or operation name outside GraphQL's own production, CR, LF or NUL included |

Codes this module does **not** define, because another module already owns them:
`CXER45xx` (every HTTP refusal), `CXER63xx` (every connector-kit refusal, the
partial-page refusal `CXER6330` included), and `json`'s own parse refusals — a
body reaches `response` already parsed (§1.1).

---

## §7. Conformance

`conformance/stdlib/graphql.cxd`, `[test-suite name=graphql ring=1]`. Case ids
`graphql-NNN`; the families below are the sections they grade.

| Family | Section | Cases |
|---|---|---|
| the document — parse, canonical emit, idempotence, kinds, aliases, fragments, the two refusals | §2.1, §3.2 | `graphql-001 … 008` |
| variables and the request envelope — the carrier mapping, the null/absence split, one operation | §2.2, §3.3 | `graphql-010 … 016` |
| the response envelope and error classification — the three outcomes, `extensions.code`, the three refusals | §2.3, §2.4, §3.4 | `graphql-020 … 028` |
| the schema and validation — SDL and introspection answering one schema, nullability and list-ness, the violations | §2.6, §3.5 | `graphql-030 … 036` |
| the connection — `pageInfo`, the continuation, absent, empty, and the connection that cannot advance | §2.5, §3.6 | `graphql-040 … 047` |
| the eight attack classes | §5.1 | `graphql-050 … 059` |

**While the module was unimplemented** the suite was `advisory` in
`conformance/gates.cxd` and every case was red by construction; the red list WAS
the implementation worklist. The module row is `enforced` since the commit that
landed the code, together with this page's `status` and this module's
`registry/modules.cxd` row, both `current`.

**Hermetic, with no live lane.** Every case is pure: no grant, no port, no store
URL, no `--manual-clock` and no listener. A module whose every def is Ring 1 has
nothing a live lane could add, which is the second half of what I-3 buys.

---

## §8. Capabilities

**None.** No def opens a socket, reads a file, writes a record or reads a clock,
so no def reaches an effect point and no grant admits or denies one. There is no
`CXER0271` lane in this corpus because there is no capability to deny.

The capabilities a GraphQL call costs — `net` for the transport, `write` for the
kit's audit record, `clock` for its budget — are the connector kit's, charged
where they are spent (`connector.md` §11, §3.11.7).

---

## §9. Integration map — what `graphql` owes each module, and what it refuses

This section RESTATES the rows of [`composition.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/composition.md)
§2 that name `graphql`, and `composition.md` §2 is normative for every relation
below (RULED: COMP-1).

| Module | Owes | Refuses | Carrier | Rows |
|---|---|---|---|---|
| [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) | `connector` → `graphql`: the document, the request envelope, the response envelope and its three outcomes, `extensions.code`, the schema reader introspection and the ingest both use, and the connection projection the `connection` pagination style walks | open a socket, hold a handle, read a clock, classify a retry, decide a wait, or yield a partial page — every one of those is the kit's, once (I-3, I-5) | in-process — the kit calls the codec | S-31 |
| [`json.md`](json.md) | nothing — a body reaches `response` already parsed and a request leaves it as a value | parse or emit JSON itself: `json:parse` is the CALLER's, which is what keeps this module's surface one codec and not two | in-process — nothing crosses | — |
| [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) | nothing, in either direction | build a client, send a request, or read a status: a GraphQL failure is inside a 200 and this module never sees the 200 (§1.1) | none — refused in both shapes | — |

---

## §10. Decisions, collected

### §10.1. Decisions already ruled, and where each is normative here

| Decision | What it ruled | Normative here |
|---|---|---|
| **GQL-1** (owner, 2026-09-12, option (a)) | GraphQL as a Ring 1 CLIENT codec module — `cx-stdlib/graphql`, this spec, `conformance/stdlib/graphql.cxd`, `vcx/code/stdlib_graphql.v`, pure; first consumer the connector under #1334; the server half a recorded trigger | the whole of §1, §1.3's server row, §4.4 |
| **1430-c** (owner, 2026-09-14) | the kit executes `kind=graphql` over this module, pulled INTO this release; GQL-1's placement stands | the Placement paragraph, §1.4, §9 |
| **1430-d** (owner) | everything kind-specific is DECLARED by the adapter — its style, its classification, its audit detail, its discovery, its bounds | §2.4 and §3.6's split: this module reports, the kit decides |
| **1430-g** (owner) | every kind's section names its declarative description and its build-time pure transform to a package skeleton | §2.6's two sources and §1.4's second consumer: the ingest reads this module's schema |
| **1085-e** | CX ships no downstream consumer's name, product or vocabulary | §1.1's last paragraph |
| **CK-8** (#728) | the kit classifies; the directive decides and waits | I-5, §2.4, §4.4 |
| **OL-15** | placement is decided before the spec | the Placement paragraph |
| **COMP-1** | every module page carries its own integration map | §9 |

### §10.2. The questions this document had to answer, the answer taken, and the trigger

| # | The question | The answer taken | Why, and what would change it |
|---|---|---|---|
| 1 | Is a **partial** response a success or a failure? | Neither, here: `outcome` answers `:partial` and decides nothing; the kit refuses the page (`CXER6330`) | folding it into `:ok` loses rows silently and into `:failed` discards data the server did resolve. A consumer that wants partial data takes it from `data` deliberately |
| 2 | Does this module **classify** retryability from `extensions.code`? | No. It answers the code; the mapping is `connector.md` §3.11.3's | I-5. A codec with a retry table is the second retry loop CK-8 refused |
| 3 | Is a **batch** supported? | No, in both directions (`CXER6507`) | I-4. A batch hides N budgets and N records inside one call. It would be re-opened only by a decision that also said how the kit records N outcomes for one call |
| 4 | SDL **or** introspection? | Both, answering one representation, pinned by `graphql-031` | an estate does both — SDL at build time, introspection at discovery — and two answers would be two schemas |
| 5 | Does `parse` **expand** fragments? | No; `cost` does | `emit` must answer text the server accepts, and the author must be able to read their own document back |
| 6 | Where does the **cost** bound live? | Here, measured on the document before the call; the kit re-raises the code unchanged | I-7. A client that let the server refuse a depth bomb has spent the server's budget to learn what it could have counted |
| 7 | Are **persisted queries** in? | No — §1.3 names the landing | the hash a vendor wants is the vendor's; the canonical form of §3.2 is what makes the decision landable later without changing this module's rules |
| 8 | Is **`@defer`/`@stream`** in? | No. The directives parse as ordinary directives; `response` reads ONE envelope | an incremental response is a transport-framing question, and framing is not this module's (§1.1) |

### §10.3. What this document does NOT change, and flags instead

1. **`connector.md` §2.2's style table** already names this kind's style; §3.11
   is where the style is registered, and this document states no kit rule.
2. **Persisted queries and `@defer`/`@stream`** are named as landings (§1.3) and
   are not specified. Naming them is not scope; specifying them would be.
3. **The GraphQL server half** is a recorded trigger (GQL-1) and is named in
   §1.3 so its absence is a landing rather than a gap.

---

## §11. Completeness checklist

Every surface this document introduces has a section, a refusal and a graded
case family; a row with a blank cell is a defect in this document.

| # | Surface | Section | Refusal | Cases |
|---|---|---|---|---|
| 1 | the document tree | §2.1 | `CXER6500`, `CXER6501`, `CXER6511` | `graphql-001 … 008`, `056` |
| 2 | the canonical form and its idempotence | §3.2 | — (total over what parses) | `graphql-002`, `003` |
| 3 | variables and the carrier mapping | §2.2 | `CXER6502` | `graphql-010 … 015` |
| 4 | the request envelope | §3.3 | `CXER6507` | `graphql-010`, `011`, `016` |
| 5 | the response envelope | §2.3 | `CXER6503`, `CXER6507` | `graphql-020 … 028`, `054` |
| 6 | the three outcomes | §3.4 | — (total) | `graphql-020`, `021`, `022` |
| 7 | `extensions.code` | §2.4 | — (absence is `''`) | `graphql-024`, `025` |
| 8 | the schema, from two sources | §2.6 | `CXER6508`, `CXER6509` | `graphql-030`, `031`, `036`, `055` |
| 9 | validation | §3.5 | `[invalid …]` as a VALUE; `CXER6508` on the schema | `graphql-032 … 034` |
| 10 | nullability and list-ness | §2.6 | — (carried) | `graphql-035` |
| 11 | the connection projection | §2.5 | `CXER6510` | `graphql-040 … 047` |
| 12 | cost and the document bounds | §3.4, §5 | `CXER6504`, `CXER6505`, `CXER6506` | `graphql-005`, `050 … 053` |
| 13 | the byte and operation bounds | §5 | `CXER6500`, `CXER6501` | `graphql-058`, `059` |
| 14 | the eight attack classes | §5.1 | the eight rows | `graphql-050 … 059`, `016`, `026 … 028` |
| 15 | capabilities | §8 | — (none) | — (nothing to deny) |
| 16 | the integration map | §9 | — | `composition.md` S-31 |

---

**End of `cx-stdlib/graphql` §1–§11.**
