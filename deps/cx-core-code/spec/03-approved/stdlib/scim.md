# `cx-stdlib/scim` — SCIM 2.0 provisioning semantics

```cx
[module-meta name=scim ring=1 tier=A status=current
  [standard ref='RFC 7642' title='SCIM: Definitions, Overview, Concepts, and Requirements']
  [standard ref='RFC 7643' title='SCIM: Core Schema']
  [standard ref='RFC 7644' title='SCIM: Protocol']]
```

**Status:** Current

Normative reference for the `cx-stdlib/scim` sub-package. (RULED: C-0…C-8 plus C-2a/C-3a/C-8a — ledger/rulings_2026_08_29_scim_1092.md, #1092.)

---

## §1. Scope

`cx-stdlib/scim` is the **semantics** half of SCIM 2.0 provisioning: the part of an IdP's user and group lifecycle push that is hard to get right and identical for every deployment. It is **not a mounted service** (RULED: C-1).

That is a deliberate departure from #1092's own wording, and the reason is worth stating where a reader will find it. Routing `/Users` and `/Groups` is a short `[?http-service]` — and it is exactly the place a deployment wants control, because its auth, its tenancy, its path layout and its rate limits are its own. What every SaaS built on CX would otherwise reimplement, subtly differently, is the other half: RFC 7644 §3.5.2 `PATCH` over multi-valued attributes with value-filter paths, the §3.4.2.2 filter grammar, case-insensitive attribute matching, and the canonical resource shapes. This module is that half, and nothing else.

**The module stores nothing** and knows nothing about the principal model — the [`oidc`](oidc.md) O-3 posture. Mapping a SCIM resource onto a store principal is the feature's job, because CX cannot know a deployment's user model. What the module guarantees is that the resource it hands back is a faithful, validated reading of what the IdP sent.

**Bearer-token authentication is not here** (RULED: C-5). An IdP authenticates to a SCIM endpoint with a bearer token, and that is [`crypto`](crypto.md) §3.10 `jwt-verify` plus [`session`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/session.md) — already built. A second door to the same room is worth less than the room.

### §1.1. What is out of v1, and why

Stated rather than silently absent — the discipline the ruling itself used.

| Out | Why |
|---|---|
| **Bulk operations** (RFC 7644 §3.7) | No IdP in the target set sends them by default. `service-provider-config` says `supported: false` out loud, which is the RFC's own way of declining. |
| **`/Me`** | An alias for a route this module does not own. |
| **Sorting** (`sortBy` / `sortOrder`) | A store concern: the deployment's index decides the order, and `[?for] [order-by]` already expresses it. |
| **The SCIM client half** | #1092 says "only if a consumer appears", and that is the seam-needs-live-consumer rule agreeing. |

## §2. The value model

### §2.1. A resource is a map, because that is what arrives

SCIM is JSON on the wire. [`json`](json.md) `parse` turns a SCIM resource into a CX **map** with nested maps and **arrays**, and `emit` turns it back byte-for-byte. So a resource, a `PatchOp` request, a schema, a discovery document and the error object are all **ordinary CX maps** in this module — the [`csv`](csv.md) row precedent, and the same choice [`zip`](zip.md) and [`tar`](tar.md) make for entries.

The consequence is the point: there is **no third shape**. A feature writes

```cx
[?lib 'cx-stdlib/scim']
[?lib 'cx-stdlib/json']
[$json:emit [$scim:apply-patch [$json:parse $stored] [$json:parse $body]]]
```

with nothing unwrapped, translated or re-tagged anywhere in the path. Introducing an element-shaped "SCIM resource" would buy nothing and cost a lossy conversion at both ends.

**Multi-valued attributes are arrays, not sequences.** `json:parse` yields an array for a JSON array, and this module preserves that, so `emit` round-trips a resource exactly as the IdP sent it.

### §2.2. A filter and a path are elements, because they are trees

A parsed filter is an **element** — CX's tree form, walkable with CXPath. That is the whole reason C-4 rules that filters parse to a *value* rather than to a predicate: a deployment that wants to push a filter down into its own store walks the parsed tree instead of re-parsing the string.

```cx
[?lib 'cx-stdlib/scim']
[$scim:parse-filter 'userName eq "bjensen" and active pr']
```

yields

```
[scim-filter source='userName eq "bjensen" and active pr'
  [logical op=and
    [compare op=eq [path name=userName] [value 'bjensen']]
    [present [path name=active]]]]
```

The `[scim-filter]` root is not decoration. It carries the original source text — which is what makes a downstream refusal quotable — and it lets `match-filter` refuse an element that is not a parsed filter exactly, rather than heuristically (`CXER5607`).

**The node names deliberately avoid the operator vocabulary.** The obvious spelling — `[and …]`, `[or …]`, `[not …]`, `[eq …]` — is unusable: those heads are CX **operators**, so a hand-written `[or A B]` evaluates to a boolean instead of building a node, and a `[?match]` arm over one would never see the shape it asked for. `[logical]` / `[negate]` / `[compare]` / `[present]` collide with nothing, and carrying the operator as `op=` also collapses nine comparison node kinds into one that a store adapter can switch on.

### §2.3. Schema knowledge rides in `opts`, uniformly

Three of the verbs cannot be correct without knowing an attribute's **arity**, **mutability** and **case sensitivity**: `add` appends to a multi-valued attribute and replaces a single-valued one (§4), `caseExact` decides whether `eq` folds case (§5.3), and `readOnly` / `immutable` decide whether a patch is allowed at all.

So there is one rule, with no exceptions: **every verb that needs schema knowledge takes it in `opts` under `schemas:`, and defaults to the built-in core set** (§6). This is what makes C-6 real rather than decorative — a deployment with a custom extension supplies its schema and gets correct arity, mutability and case handling with no patch to this module.

## §3. Public function surface

```
[?def parse-filter            scope=public pure [returns element]        ($filter::string) ...]
[?def match-filter            scope=public pure [returns bool]           ($resource::map $filter::element $opts::map {}) ...]
[?def parse-path              scope=public pure [returns element]        ($path::string) ...]
[?def apply-patch             scope=public pure [returns map]            ($resource::map $patch::map $opts::map {}) ...]
[?def validate                scope=public pure [returns map]            ($resource::map $opts::map {}) ...]
[?def schemas                 scope=public pure [returns [sequence map]] ($opts::map {}) ...]
[?def resource-types          scope=public pure [returns [sequence map]] ($opts::map {}) ...]
[?def service-provider-config scope=public pure [returns map]            ($opts::map {}) ...]
[?def project                 scope=public pure [returns map]            ($resource::map $opts::map {}) ...]
[?def list-response           scope=public pure [returns map]            ($resources::[sequence map] $opts::map {}) ...]
[?def error                   scope=public pure [returns map]            ($code::string $detail::string) ...]
[?def version                 scope=public pure [returns string]         ($resource::map) ...]
[?def stamp                   scope=public pure [returns map]            ($resource::map $opts::map {}) ...]
[?def precondition            scope=public pure [returns map]            ($resource::map $opts::map {}) ...]
[?def delete                  scope=public pure [returns map]            ($opts::map {}) ...]
```

**Every verb is pure.** There is no I/O anywhere in this module, no clock read, and no capability to grant. That is not an accident of scope — it is the property that makes the subtle part testable at all, and it is why C-3 calls `apply-patch` the crown jewel.

`validate` returns the **validated resource**, never a boolean beside a resource the caller might then use unvalidated (RULED: C-8a). A boolean-and-a-document API is how the unchecked document gets used; returning the checked value is how it cannot. It is the same thesis #1091's S-3 records for SAML, and the two must not drift.

**Opts keys fold case AND hyphen/camel** (RULED: 1406-b). `startIndex` and `start-index` are one key, `excludedAttributes` and `excluded-attributes` are one key. This is deliberately *not* what folding does to a **resource**: an attribute name folds case only (RFC 7643 §2.1), so `userName` and `username` are one attribute and `user-name` is a different one. An opts key is not an attribute name — it is the query parameter the RFC spells one way and this module spells the other, and reading only one of the two is exactly how #1406 happened.

The options key set of every verb is closed, read through that fold: `match-filter` and `validate` take `schemas`; `apply-patch` `schemas`, `if-match`; `project` `schemas`, `attributes`, `excluded-attributes`; `list-response` the set §3.1 names; `stamp` `resource-type`, `base-url`, `created`, `last-modified`, `location`; `precondition` `if-match`, `if-none-match`; `schemas` `schemas` plus the discovery keys of §6 (`base-url`, `documentation-uri`, `max-results`, `authentication-schemes`); `resource-types` the discovery keys; `service-provider-config` the discovery keys and `change-password`; `delete` none — a key outside the verb's set is refused by name with `cx-err:CXER5607` (README §4.1; cx-private#1812, case `scim-107`; RULED: GAPS-1).

### §3.1. Pagination — RFC 7644 §3.4.2.4 (RULED: 1406-b)

`list-response(resources, opts)` reads `start-index`/`startIndex`, `count` and `total-results`/`totalResults`.

**`count` is what makes the envelope slice.** With it, the sequence handed in is the **whole result set** and `startIndex` is a 1-based offset into it; without it the sequence **is** the page the store already cut and `totalResults` is the store's own total. Both modes are real — a store paginating in SQL uses the second, one holding the set in hand uses the first — and the explicit `count` removes the guess between them. Per §3.4.2.4 a `startIndex` below 1 is 1 and a negative `count` is 0.

**`count` clamps to `max-results`**, the same value `/ServiceProviderConfig` advertises as `filter.maxResults`. A service provider that advertises a bound and then exceeds it has told the client something untrue.

**An option `list-response` does not know is refused** (`CXER5607`), never ignored. Ignoring is how #1406 happened: an unrecognised `count` was accepted in silence and a deployment shipped a pager that paged nothing. The #1100 split puts it on the **CX caller** — the key was chosen in the feature, not sent by the IdP. The known set is `start-index`, `count`, `total-results`, `max-results`, `attributes`, `excluded-attributes`, `schemas`.

### §3.2. `meta.version` is a strong ETag, and the preconditions are answerable (RULED: 1406-b)

`stamp(resource, opts)` completes `meta`: `resourceType` and `location` as before, plus `created` and `lastModified` **from the store record** — the module has no clock, and reading one here would make a resource's timestamps depend on when it was rendered rather than when it changed — plus `version`.

`version(resource)` is the **canonical resource's content hash, quoted** (RFC 7232 §2.3). Three properties follow and each is pinned:

- it is **content, not identity**: two service-provider processes with no shared sequence agree on it, and equal content is one version whatever order the keys arrived in, because the hash is over the canonical (key-sorted) form;
- it is **self-consistent**: `meta.version` is excluded from its own input, so recomputing over a stamped resource gives the value stamped in;
- it is **strong**. `If-Match` requires the strong comparison function (RFC 7232 §3.1), so a weak validator cannot answer it. This module neither emits nor accepts one: a `W/`-prefixed tag is `CXER5606`, valid HTTP the module declines.

`precondition(resource, opts)` answers `if-match` / `if-none-match` (wire spellings included) and returns `{unchanged: bool, version: string}`. A failed `If-Match` is **`CXER5608`** — the resource changed since the writer read it — and refusing is the whole point: last-write-wins between two racing IdP writes is silent data loss. `apply-patch` takes the same `if-match` in its opts, checked **before the first operation**, so the check cannot be forgotten between reading the resource and writing it and a half-applied `PatchOp` is unreachable.

**The status is the mount's.** `CXER5608` is 412 and `unchanged` is 304 at the route — the same C-1 line every other verb sits on. `/ServiceProviderConfig` reports `etag.supported: true` **unconditionally**; it is no longer an opt, and passing one is refused (`CXER5607`) so a deployment that was setting it learns the answer changed here rather than from an IdP.

### §3.3. DELETE is answered, and deprovisioning is soft (RULED: 1406-a, 1406-b)

**Hard delete is not offered in v0.18.** `active: false` is the deprovisioning semantic — it is what RFC 7644 prefers and what identity providers actually send.

`delete(opts)` therefore **answers**: it refuses with `CXER5606`, and the message names `active: false` so `error` projects it into the 501 body the IdP reads. Mapping `DELETE` onto `active: false` was **refused**: a later `200 GET` of a resource the IdP believes it deleted is a lie. Answering a bare 501 with no body was refused too — the operator would read it as "deprovisioning is unimplemented" rather than "use the other verb".

`/ServiceProviderConfig` **advertises no delete of any spelling.** The RFC gives the document no capability key for it, and inventing one to say `false` would be this module answering a question the protocol does not ask.

## §4. `apply-patch` — RFC 7644 §3.5.2

`apply-patch(resource, patch, opts) -> resource`. Pure, total, no I/O.

`patch` is the **whole `PatchOp` request body** as the IdP sent it, not a bare operation list (RULED: C-3a). A feature therefore unwraps nothing — and the unwrapping is itself a trap, because the RFC spells the key `Operations` and real IdPs send `operations`. Operations apply **in order, left to right**; each sees the result of the one before it.

### §4.1. The corners, and what each one is pinned to

Every row below is a conformance case, and every row marked **interop** is a place the RFC is ambiguous or ignored in practice, where **the reading the major IdPs actually send wins** (RULED: C-3). The corpus says which behaviour it is pinning and why, so a future reader can tell a deliberate interop choice from an accident.

| Corner | Behaviour |
|---|---|
| `add` to a **multi-valued** attribute | **Appends.** A supplied array appends all its members. |
| `add` to a **single-valued** attribute | **Replaces.** Same verb, different meaning by target arity — which is why §2.3's schema is not optional. |
| `add` / `replace` with **no `path`** | **Merges** the given attributes into the resource. It does not replace the resource. |
| `remove` with **no `path`** | Refused, `CXER5600`. The RFC requires a path for `remove`. |
| `path` with a **value filter** | `members[value eq "x"].display` selects the members to operate on. |
| `remove` with a value-filter path | Removes the **matching members**, not the attribute. |
| `remove` of an **absent** attribute | A **no-op**, not an error. |
| `replace` on a value filter matching **nothing** | Refused, `CXER5603` (`noTarget`). |
| Attribute names | **Case-insensitive.** `userName` and `username` address the same attribute. |
| `op` values | **Case-insensitive** — *interop*: the RFC lower-cases them and a major IdP sends `Add` / `Replace`. |
| The operations key | `Operations` **and** `operations` accepted — *interop*, same reason. |
| A sub-attribute path on an absent parent | `name.givenName` **creates** `name`. |
| `replace` of a multi-valued attribute with an array | Replaces the **whole** array. |
| A member added with `primary: true` | Clears `primary` on the siblings. RFC 7643 §2.4 requires at most one, and enforcing it on write is the only place it can be enforced. |
| A `readOnly` target, or a changed `immutable` one | Refused, `CXER5605` (`mutability`). |
| An unresolvable attribute in a path | Refused, `CXER5602` (`invalidPath`). |
| A written value outside `canonicalValues`, or of the wrong type | Refused, `CXER5604`. `apply-patch` checks the values it **writes** — deferring that to a separate `validate` call is how a bad value reaches a store. |
| An extension attribute | Addressed by its full URN — `urn:ietf:params:scim:schemas:extension:enterprise:2.0:User:manager.value`. |

## §5. Filters — the whole of RFC 7644 §3.4.2.2

The **full** grammar, not a subset (RULED: C-4). A recursive-descent parser for all of it is small, and a subset invites "why does `or` not work" forever; partial implementations are the thing this project refuses everywhere else, and the grammar is not big enough to be the exception.

### §5.1. Grammar

```
FILTER    = attrExp / logExp / valuePath / [ "not" ] "(" FILTER ")"
valuePath = attrPath "[" valFilter "]"
valFilter = attrExp / logExp / [ "not" ] "(" valFilter ")"
attrExp   = (attrPath SP "pr") / (attrPath SP compareOp SP compValue)
logExp    = FILTER SP ("and" / "or") SP FILTER
compValue = false / null / true / number / string
compareOp = "eq" / "ne" / "co" / "sw" / "ew" / "gt" / "lt" / "ge" / "le"
attrPath  = [ URI ":" ] ATTRNAME [ "." ATTRNAME ]
```

`and` binds tighter than `or`. Operator keywords are case-insensitive.

### §5.2. The AST

| Element | Shape |
|---|---|
| root | `[scim-filter source='…' EXPR]` |
| comparison | `[compare op=eq\|ne\|co\|sw\|ew\|gt\|lt\|ge\|le [path …] [value …]]` |
| presence | `[present [path …]]` |
| logical | `[logical op=and\|or A B]`, `[negate A]` |
| value path | `[value-path [path …] EXPR]` |
| attribute path | `[path urn='…' name='…' sub='…']` — `urn` and `sub` present only when given (#584) |

`op=` is an **atom**, because it ranges over a closed set — which is what atoms are for. `urn=`, `name=`, `sub=` and `source=` are **strings**: SCIM's `ATTRNAME` grammar admits a leading `$` (`$ref` is a real core attribute), and a bare `$ref` in attribute-value position would read as a variable rather than as text.

`[value …]` carries a typed scalar: `compValue` is JSON, so `[value 'x']` is a string, `[value 42]` an int, `[value true]` a bool and `[value null]` the explicit null. The distinction survives the parse, which is what keeps `active eq true` and `userName eq "true"` two different questions rather than one.

`parse-path` returns the same vocabulary under a `[scim-path]` root, for the RFC 7644 §3.5.2 `PATH = attrPath / valuePath [subAttr]` shape:

```
[scim-path source='members[value eq "2819"].display'
  [path name=members sub=display]
  [filter [compare op=eq [path name=value] [value '2819']]]]
```

`sub` rides on the `[path]` in **both** vocabularies, and the value filter is a sibling — because the sub-attribute applies to the members the filter *selects*, not to `members` itself.
### §5.3. Matching

`match-filter(resource, filter, opts) -> bool`, pure, over a parsed filter.

- String comparison folds case **unless the attribute's schema says `caseExact`** — which is why §2.3's `schemas:` is not decoration. Core `userName` is `caseExact: false`; `id` and `externalId` are `caseExact: true`.
- `pr` is true when the attribute is present, non-null, and — for a multi-valued attribute — a non-empty array.
- `gt lt ge le` order strings lexicographically, numbers numerically, and `dateTime` attributes chronologically by their schema type.
- A sub-attribute path against a multi-valued attribute — `emails.value eq "x"` — matches when **any** member matches.
- A `value-path` term — `emails[type eq "work"]` — is true when **any** member satisfies the inner filter.
- An attribute the schemas do not describe does not match and does not raise: a filter over an unknown attribute is a query that finds nothing, not a broken request.

## §6. Schemas are data (RULED: C-6)

`schemas(opts)` returns the RFC 7643 schema resources this module ships:

| URN | Resource |
|---|---|
| `urn:ietf:params:scim:schemas:core:2.0:User` | Core user |
| `urn:ietf:params:scim:schemas:core:2.0:Group` | Core group |
| `urn:ietf:params:scim:schemas:extension:enterprise:2.0:User` | Enterprise user extension |

They are **values**, not a hard-coded field list, and they are the same values `/Schemas` serves. Everything schema-driven in this module — arity, mutability, `caseExact`, `canonicalValues`, `required`, `type` — reads them through `opts.schemas`, so supplying a fourth schema is the entire cost of supporting a custom extension. This is the one place SCIM's design is genuinely good, and flattening it into a struct would waste it.

`resource-types(opts)` and `service-provider-config(opts)` complete the discovery triple. `service-provider-config` **tells the truth about this module**: `patch` supported, `filter` supported, `bulk` **not** supported, `sort` **not** supported. Declining in the document the RFC provides for declining is better than declining at the route.

`opts` on all three carries only what the module cannot know: `base-url` (for each resource's `meta.location`), `documentation-uri`, `max-results`, and the deployment's `authentication-schemes`.

**`validate` refuses an attribute no supplied schema describes** (`CXER5600`). A validator that ignores what it does not understand is not a validator: `userNmae` would pass forever, and the misprovisioned account would be discovered by a person, not by the gate. RFC 7644 §3.3 leaves this a MAY, and the strict reading is taken here because the escape hatch is better than leniency — a deployment that must accept a vendor's extra attributes **supplies that vendor's schema**, which is precisely what schemas-as-data is for. `apply-patch` is not bound by this: it resolves against the resource's own `schemas` when present, and a patch to an attribute outside them is `CXER5602`.

## §7. Error codes

Band `CXER5600–5699` is allocated to `cx-stdlib/scim` (RULED: C-7), registered in [`governance.md`](../process/governance.md) §9.6.

The **#1100 rule** governs the split — malformed vs unsupported tracks **whose fault it is** — and SCIM draws it a third way, because there are three distinct blamed parties: the IdP sent something broken, the IdP sent valid SCIM this module declines, or the CX caller passed a verb something that is not a SCIM value at all.

| Code | Mnemonic | Blamed | Raised by |
|---|---|---|---|
| `CXER5600` | `E_SCIM_INVALID_SYNTAX` | IdP | Not a well-formed SCIM resource or `PatchOp`: missing `schemas`, an `op` outside add/replace/remove, no operations, `remove` with no path |
| `CXER5601` | `E_SCIM_INVALID_FILTER` | IdP | A filter string that does not parse under §5.1 |
| `CXER5602` | `E_SCIM_INVALID_PATH` | IdP | A `path` that does not parse, or that addresses nothing addressable |
| `CXER5603` | `E_SCIM_NO_TARGET` | IdP | A value filter selecting no member where the operation requires one |
| `CXER5604` | `E_SCIM_INVALID_VALUE` | IdP | Wrong type, outside `canonicalValues`, or a required attribute absent |
| `CXER5605` | `E_SCIM_MUTABILITY` | IdP | A write to a `readOnly` attribute, or a change to a set `immutable` one |
| `CXER5606` | `E_SCIM_UNSUPPORTED` | IdP | Valid SCIM this module declines: bulk, sorting, `/Me` |
| `CXER5607` | `E_SCIM_ARG_INVALID` | **CX caller** | A verb handed something that is not a resource, schema, patch or parsed filter |

Reused, never re-coded: bearer-token verification stays `crypto`'s `CXER371x`, and a capability denial is `CXER0271` at the effect point.

### §7.1. The wire-facing error object (RULED: C-8)

SCIM specifies its own error body, so this module returns **that** shape rather than inventing a CX-shaped error for a protocol that already has one:

```
{schemas: ['urn:ietf:params:scim:api:messages:2.0:Error'], scimType: 'invalidPath', detail: '…', status: '400'}
```

`status` is a **string**, per RFC 7644 §3.12 — a numeric `status` is the single most common shape error in SCIM implementations, and it is pinned by a fixture.

`error(code, detail)` projects one of this module's refusals into that object with the `scimType` and `status` the RFC assigns:

```cx
[?let [= $e [$scim:apply-patch $stored $body]]
  [$scim:error $e@code "the patch was refused"]]
```

**It takes the code and the detail, not the `[err]` itself** — and that is a language fact, not a preference. An err in **call-argument position propagates**, so `[$scim:error $e]` would hand the caller the err straight back and the verb could never run. Attribute reads off a captured err do **not** propagate (`code.md`'s documented escape), so `$e@code` arrives intact. Same information, in the shape the language can actually carry.

**A code outside the `CXER5600–5699` band is refused** with `CXER5607` rather than laundered into a generic 500: what a feature's own failure means on the wire is the feature's decision, and a module that guesses would leak an internal message to an IdP. A deployment building its own error object — `uniqueness` on a duplicate `userName`, a `404` for a missing resource — writes the four-key map directly, which needs no verb.

The two channels do not compete: one crosses the wire, the other does not.

## §8. Attribute projection — RFC 7644 §3.9 (RULED: 1103-a)

`project(resource, opts)` narrows a response. `opts` carries `attributes:` or
`excluded-attributes:` — **never both**, which §3.9 makes mutually exclusive
(`CXER5600`) — and each is read either as a sequence of names or as the one
comma-separated string a query parameter actually arrives as. Names are in
RFC 7644 §3.10 notation: `[urn ":"] ATTRNAME ["." SUBATTR]`.

**`returned` outranks the request, in both directions.** The RFC 7643 §7
characteristic is read before the request is read at all, which is what makes
this a security surface rather than a convenience:

| `returned` | in the default set | under `attributes=…` | under `excludedAttributes=…` |
|---|---|---|---|
| `always` | yes | yes, unrequested | yes — **not removable** |
| `never` | **no** | **no, even when named** | no |
| `default` | yes | only when named | unless named |
| `request` | no | only when named | no |

Everything here is schema-driven (RULED: C-6): the four values come from
whatever schemas are in play, so a deployment's own extension supplies its
schema in `opts` and is projected correctly with no patch to this module.
`returned: request` and `returned: never` on a *supplied* schema are pinned
by `scim-081` for exactly that reason.

`request` is honoured **at whatever level the schema declares it**. Naming a
complex attribute does not request a `request` sub-attribute inside it; that
sub-attribute needs its own name. One rule, not one rule per level.

### §8.1. `never` is the security half

Core `password` is `mutability: writeOnly, returned: never`. `apply-patch`
returns a resource map holding it — it has to, the patch set it — so the
leak §10 names is one echo away, and `project` over that map with **no
options at all** is the whole fix. Asking for `password` by name does not
get it (`scim-071`), and neither does asking for a `never` sub-attribute
alone: the complex value empties and goes with it rather than coming back as
`{}` (`scim-086`).

**`list-response` projects every member**, whether or not narrowing options
were passed. A `ListResponse` is a response, and a page of users must no
more carry `password` than a single `GET` may. This is the surface a
deployment is most likely to forget, so the module does not leave it to the
caller (`scim-082`). A resource that declares no `schemas` is projected too,
resolving against every schema in play: `validate` refuses such a resource
(`scim-059`), but a *projector* that refused it would leave the credential
in the only response that still went out (`scim-085`).

### §8.2. What projection refuses, and what it leaves alone

**A requested name that addresses nothing is refused** (`CXER5602` — a path
addressing nothing addressable). This is `validate`'s posture in §6 applied
to the request side: narrowing `usrName` away silently looks like data loss
to the client and like success to the deployment, and only one of the two
ever finds out. A **value filter** in an attribute list is refused the same
way (`CXER5600`): §3.9 takes attribute names, while `emails[type eq "work"]`
is §3.5.2 PATCH syntax selecting *members*, so admitting it would return a
different shape under the name of the requested one.

**A key no supplied schema describes is kept** in the default set, and
dropped under an explicit request that did not name it. Refusing it is
`validate`'s job, and a second validator hiding inside the projector would
make a response harder to widen than to narrow — the escape hatch stays what
C-6 made it: supply the schema.

The #1100 split holds. A malformed *name* is the IdP's fault (`CXER5600` /
`CXER5602`); a list that is not a string list at all never reached the wire
and is the CX caller's (`CXER5607`).

## §9. Conformance fixtures

Under `conformance/stdlib/scim.cxd`. **The PATCH corner cases are written before the implementation** (RULED, execution order), the way `zip`'s and `tar`'s hostile-container cases were.

- Every row of §4.1, one case each, with the *interop* rows naming what they pin.
- Real `PatchOp` bodies as the major IdPs actually send them, replayed through `apply-patch` — the landing evidence C-3 asks for.
- Filter parse: every operator, `and`/`or` precedence, `not`, grouping, value paths, URN-qualified paths; a malformed filter → `CXER5601`.
- Filter match: `caseExact` both ways, `pr` on absent / null / empty-array, multi-valued sub-attribute match, an unknown attribute matching nothing without raising.
- Path parse: bare, dotted, value-filtered, value-filtered-with-sub-attribute; a malformed path → `CXER5602`.
- `validate`: required absent, wrong type, outside `canonicalValues`, and a clean resource returning **itself normalized** rather than `true`.
- Discovery: `service-provider-config` states `bulk.supported = false`; the three schemas resolve by URN; `list-response` counts and paginates.
- `error`: each band code to its `scimType`, `status` as a **string**, 501 with no `scimType`, an out-of-band code → `CXER5607`, and one end-to-end case projecting a REAL captured refusal.
- Round-trip: `json:parse` → `apply-patch` → `json:emit` preserves array-ness and key order.
- Projection (§8): each `returned` value in both directions, sub-attribute select and exclude, per-member narrowing, an extension container reached qualified and unqualified, the four refusals, and — the anchors — `password` surviving neither an explicit request nor a patched echo nor a `ListResponse` page.

## §10. Security notes

**A patched resource carries `returned: never` attributes — project it before you echo it.** The core `password` attribute is `mutability: writeOnly, returned: never`; after a patch that sets it, the resource map holds it, because the patch set it. A feature that echoes that map straight back to the IdP leaks the credential. **`[$scim:project $r {}]` is the fix** (§8), and `list-response` already applies it to every member of a page. This was ruled out of v1 as C-2a and shipped under RULED: 1103-a; the hazard is closed on both surfaces, and the only remaining way to leak `password` is to emit a resource this module never saw.

**Every input here is untrusted.** A `PatchOp` body is attacker-influenced whenever the IdP is. The module is pure and unbounded operation counts cost only CPU, but a deployment should bound the request body before parsing it, the same posture [`json`](json.md)'s `max-bytes` exists for.

**This module authenticates nobody** (§1). A SCIM endpoint with no bearer check in front of it is an unauthenticated write surface over an entire directory.

## §11. Cross-references

- [`spec/03-approved/stdlib/oidc.md`](oidc.md) — the **authentication** half of enterprise SSO; this is the **provisioning** half.
- [`spec/03-approved/stdlib/crypto.md`](crypto.md) §3.10 — bearer-token verification (C-5).
- [`cx-platform-identity:spec/03-approved/platform/session.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/session.md) — the external-subject mapping a feature joins a SCIM resource to.
- [`spec/03-approved/stdlib/json.md`](json.md) — the wire codec; §2.1's no-third-shape claim rests on it.
- [`cx-platform-net:spec/03-approved/platform/http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) — where a feature mounts its own routes.
