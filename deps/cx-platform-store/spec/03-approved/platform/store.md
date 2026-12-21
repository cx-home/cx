# `cx-platform/store` — content-addressed object store

```cx
[module-meta name=store ring=2 tier=B status=current
  [standard ref='SHA-256' title='Content hash']]
```

**Status:** Current

Normative reference for the `cx-platform/store` sub-package.

---

## §1. Scope

`cx-platform/store` provides a **content-addressed object store** behind one
document API, realized over a family of **orthogonal axes** (§2) selected at
`open` time by a **canonical URI** (§3). Doc IDs are SHA-256 hashes of a
document's **strict canonical bytes** per [`spec/core/canonical.md §1.2`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md)
and [`spec/core/canonical.md §4`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md); Layer-1 `hash(node)`
([`spec/misc/bindings.md`](../misc/bindings.md)) wraps that hash. Doc identity is
**invariant** across every axis (§4), which is what makes migration and
cross-substrate transfer lossless.

The default storage model is a **content-addressed Merkle object graph** (§7):
documents are decomposed into shared subtree objects, so identical structure
deduplicates across documents and a one-field edit re-stores only the path from
the changed node to the root. A degenerate **document** model (one object per
doc) and a **columnar** at-rest encoding (§8) are peers selected on the same URI.

## §2. Faceted axes (the model is orthogonal to the substrate)

A store is described by **five orthogonal axes**. Earlier drafts collapsed these
into one flat backend list; they are independent and compose freely.

| Axis | Values | Meaning |
|---|---|---|
| **model** | `subtree` (default) · `document` | `subtree` = content-addressed Merkle object graph (§7); `document` = degenerate one-object-per-doc. Free on every substrate. |
| **substrate** | `mem` · `file` · `s3` | Where bytes live. Each carries a read/write **capability** orthogonal to all else: `file`/`mem`/`s3` are read-write. `sqlite`, `postgres`, `mysql`, `http(s)`, WebDAV (`http+dav://`, `https+dav://`), `ftp`, `ftps` and `sftp` are not store locations (cx-platform-store#144): the open refuses them `CXER1100` before any grant is asked. (§3.1: no SQL-server substrate.) |
| **deployment** | `embedded` · `service` | `embedded` names the substrate in the URI; `service` hides it inside a daemon. (`cluster` is a planned separate spec.) |
| **wire** (service only) | `xsp` (the store profile — THE store wire, §6.4) · `grpc` (the integration edge) | The full read-write API over the network. `cx-store://` names the store served over the XSP store profile (§6.4) — the CX-to-CX wire; `cx-store+grpc(s)://` is the gRPC edge adapter ([`cxstore-grpc.md §6`](../misc/cxstore-grpc.md)) for gRPC-speaking environments, re-based onto the profile pipeline with per-call XSP-AUTH. The retired store data plane and its `cx-store+http\|+https` scheme tokens are RETIRED (stream-4 S3): the tokens refuse at open with a pointer to the live wires, and the daemon's HTTP surface is bootstrap-only (health/ready/metrics/capabilities). A bare `https://` is not a store location (cx-platform-store#144: a document at an http(s) address is read with cx-stdlib/io); the store service is `cx-store://`. |
| **encoding** (derived from model×substrate; rarely set) | `pack` · `object-per-key` · `object-rows` · `flat` · `in-mem` · `parquet` · `arrow-ipc` | At-rest framing. Migration-transparent: the same objects, re-packed. `parquet`/`arrow-ipc` are the columnar encodings (§8). |

**Compatibility classes** (read off the model token — this is why model leads the
URI): see §4.

## §3. The canonical URI

```
[document+]<substrate>://<location>[?encoding=…&compression=…&read-only=…&cache=…&schema=…]
```

- **`subtree` is elided** (a bare URI is subtree); the **`document+` prefix is
  required** to select the document model. This is default-elision (like `https`
  defaulting to `:443`), not an alias; `subtree+` is never written.
- **One grammar everywhere.** `cx-store://host/name` is a *named reference* to a
  store defined by this same grammar on the server — the daemon's own substrate
  is its private config (it may re-tier `s3`→cluster with zero client-URI change).
  Embedded: you name the substrate. Service: you name a remote store.
- **Self-describing reopen** (friction reducer): a store records its model +
  encoding in its own header/magic, so on reopen those are **inferred**. State
  `document+` / `?encoding=` only at create or to *assert*; a stated value that
  contradicts the on-disk store is a hard error.
- **Named remotes** (git-style): `remote add origin <uri>` → `push`/`pull`/`clone
  origin`, so the canonical URI is typed once.
- **`?cache=`** composes a stacked caching layer (e.g.
  `s3://b/p?cache=file:///var/cache/cx`): immutable objects (ETag = hash,
  `Cache-Control: immutable`) cache forever; only refs revalidate.

**Principle: specify only what departs from a default, and only at create time.**
The common case is `mem://` or `clone origin`; the fully-pinned
`document+file://…?encoding=…` form is only for asserting every axis.

> **Transition note (shipped-build status).** The canonical
> `[document+]<substrate>://` grammar is live: `mem://`, `file://`,
> `s3://`, and the service
> token `cx-store://` all dispatch. The pre-canonical tokens `cxpack://` and
> `cxobj://` are **retired** and raise `CXER1100` — their stores are exactly
> `file://…?encoding=pack` (the subtree default) and
> `file://…?encoding=object-per-key`. Self-describing reopen (§3) is live for
> `file://`: the on-disk marker determines model + framing on reopen, and a
> stated value that contradicts it is a hard error. Not yet applied:
> `?compression=` non-`none` values and `?cache=` (see §6.1/§10.2 notes).

### §3.1. No SQL-server substrate

`postgres://` and `mysql://` are not store locations (cx-platform-store#144, the
operator's decisions of 2026-12-05): the open refuses each `CXER1100` before any
grant, in every build, with the URL's password redacted (cases
`store-144-postgres-is-not-a-store-location`, `store-144-mysql-is-not-a-store-location`,
`journal-144-a-journal-does-not-open-on-a-sql-server-url`). A journal's backends
are store URLs ([`journal.md`](journal.md) §3.1), so a journal does not live there
either. Until then this section held the SQL-server substrates of cx-private#1814
§6 (RULED: GAPS-1, GAPS-2). Querying a SQL database is `sql-open`
(cx-platform-db), and the store's own Postgres-wire listener (§6.6) serves a
store to SQL clients — neither is a store location, and neither changes.

## §4. Identity & compatibility classes

- **doc-identity = UNIVERSAL.** The store-key is the SHA-256 of a document's
  strict-canonical bytes — substrate/model/encoding/tier-invariant. A doc has the
  *same* store-key everywhere. `migrate` preserves keys across any pair of stores
  (re-decompose / re-encode on import). This is the only identity the `document`
  and `columnar` models expose.
- **object-identity = `subtree` ↔ `subtree` only.** Two subtree stores share one
  object space: identical object hashes across every substrate/encoding/tier, so
  transfer copies only missing objects (`clone`/`push`/`pull`, §6.3). Embedded and
  server subtree stores interoperate at the object level.
- **Documents split by IDENTITY RULE (F1', ruled 2026-08-08).** A
  **structured** document (cx data) is keyed by the hash of its **strict
  canonical bytes** — normalization is meaningful and the canonicalized
  round-trip is the contract (`put-doc`/`put-doc-text`). An **opaque**
  document (CX code, images, plain text — anything whose bytes ARE the
  content) is keyed by the hash of its **raw bytes** and round-trips
  **byte-exact** (`put-blob`/`get-blob`); no canonicalization ever applies.
  Both identity rules are substrate/model/encoding-invariant. Every blob
  read re-verifies `key == hash(raw)` at the boundary — no storage path may
  skip verification. Persisted with a record-kind discriminator (`B`)
  selecting which hash rule verifies; the discriminator is part of the
  identity rule, and the key always remains the hash of the stored bytes.
  **The rules never leak into each other:** the structured verbs
  (`get-doc`/`get-doc-text`/`modify-doc`/`diff`) refuse an opaque key with
  one typed error (`CXER0100 E_OPERAND_KIND`, identical on every model —
  never model-divergent, never silent bytes); structured iteration
  (`iter-docs`) and `query`/`source` walk structured documents only, while
  `list-docs`/`exists`/`delete-doc`/erasure are kind-agnostic (one key
  inventory, one deletion/erasure funnel).
- **Computation identity is NOT a storage key** (F1'/A1, ruled 2026-08-08).
  CX code is an opaque document: stored by `put-blob` under its raw-byte
  hash. The "same function?" relation ([`code.md`](../core/code.md)) remains
  available as the pure `[$cx:computation-id]` claim
  (`computes-as:<algo>:<hex>` — a distinct token the address parser refuses),
  usable as an index or a recompute-and-compare check, never an address.
  The retired computation-identity-keyed record kind (`C`) refuses loudly
  at load on every substrate — no read path admits a key that is not the
  hash of the stored bytes.
- Substrate and encoding are migration-**transparent** (same objects/blobs,
  re-packed). Crossing the model boundary degrades to the doc-level `migrate`
  fallback.

## §5. Conceptual model

A **Store** is an opaque element value returned by `open`, wrapping a backend, a
capability set (read / write / list), and per-store config (model, encoding,
compression, schema). Multiple Stores may coexist. A Store handle is
**single-owner**; sharing one handle across `[par]` workers raises
`CXER1140 E_STORE_HANDLE_RACE` (shard — open a handle per worker). The service
tier serializes its many workers on one handle internally.

CXStore is organised in two **deployment** tiers — **Embedded** (in client
process) and **Service** (server process). Both expose the same API and URI grammar;
the Service tier additionally offers server-side query pushdown and the object wire.

**One writer per local root — ENFORCED at `open`.** On a substrate with a local
root (`file` in all three framings, local-file `columnar`) the
supported concurrent shape is **ONE writable handle + N READ-ONLY handles**, and
this holds across processes as well as within one. Within a process, matching
writable opens of one root return handles over the **same live store** (the #628
same-root sharing rule; divergent at-rest options refuse `CXER1143`). Across
processes there is no live store to share, so a **second writable `open` is
REFUSED `CXER1143`**, naming the holder and the recovery path. Two independent
writers on one root are unsound — they collide on segment numbering, and a
columnar or flat-index writer discards the other's state wholesale — and the
damage is invisible until a later `open` refuses `CXER1120` with an object or
segment missing.

**Read-only opens are exempt**, in both directions: they never write, so any
number of them may coexist with the one writer, and they take nothing that
another opener must wait for.

The guard is an advisory lock on a sentinel at the root, held for the life of
the writable handle and **released by the operating system when its holder
exits** — including an abnormal exit. A crashed writer therefore never leaves a
root unopenable; the sentinel's contents name the holder for the refusal text
and are never the authority on whether the lock is held. A substrate that cannot
honor advisory locks (some network mounts) is **unguarded and says so** on the
first such open — never refused, which would make the root unusable for a
limitation of its filesystem. `mem://` has no at-rest bytes to protect, and a
`columnar` store over `s3` has no local root to key on (its sharing identity is
endpoint + bucket + object key) — object-store concurrency is that tier's own
contract.

### §5.1. Backend capabilities

| Capability | Semantics |
|---|---|
| `read` | `get-doc`, `list-docs`, `query`, `source`, `iter-docs`, `exists` |
| `write` | `put-doc`, `modify-doc`, `delete-doc`, alias + ref mutation |
| `list` | `list-docs` / `iter-docs` enumerate efficiently |

These backend **traits** (what a backend can structurally do) are distinct from the
host **capabilities** (`read`/`write`/`net`) that gate the OS effect at the effect
point (§15).

### §5.2. Consistency declarations — the handle floor (stream 7)

The declare-and-verify guarantee vocabulary
([`consistency_vocabulary.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/consistency_vocabulary.md))
attaches to the store surface at **open**: `open-opts` accepts a `consistency`
key (one atom or a `(…, …)` sequence of atoms from the closed vocabulary),
checked **once, at declaration time**, against the guarantee set this store
surface advertises:

- `:linearizable-ref` — the CAS ref vocabulary is real (branch's fast-forward
  guard, §6.3; the wire's `expect=` forms, §6.4). **Declaring it flips
  expect-less ref writes to errors on this handle (F5, #714 item 4):**
  `set-alias` (silent LWW under a second writer), `delete-alias` (no
  expect-bearing form exists), and `branch-force` (an unconditional advance)
  each refuse with `cx-err:CXER4990 E_CONSISTENCY_UNSATISFIABLE` naming the
  stage (`write`), the token, and the sanctioned forms — plain `branch` stays
  available (its fast-forward guard IS the CAS discipline). An undeclared
  handle keeps today's behavior exactly.
- `:monotonic-reads` — content-addressed reads cannot be stale by
  construction (§11); a read-only private view is frozen; a live handle's
  ref reads never rewind.
- `:read-your-writes` — over a **local** backing or a **service-tier**
  remote (every read routes to the daemon per op); a **byte-source** remote
  (s3) refuses it — a caching fetch layer cannot prove its own
  writes visible back. **Ref-caching layers are refused by rule (F4):** the
  model is immutable-objects-forever / refs-revalidate — a `?cache=` layer
  that caches REFS under a declared `:read-your-writes` or
  `:linearizable-ref` floor must refuse at open (today the `?cache=` URI
  parameter is already rejected as accepted-but-unimplemented, §3; this rule
  binds any future implementation).

Every other token refuses at the floor with the advert carried
(satisfy-or-reject; stream-shaped tokens belong to the journal/fabric/xsp
floors). The declared floor is echoed on the handle element
(`consistency=` attribute — inspection answers values); a token outside the
closed vocabulary is a typed error, never ignored; `:exactly-once` /
`:serializable` carry their standing teaching refusals. On the write-failure
edge the scope of `:read-your-writes` is **writer-scoped inside the
`CXER1116` self-heal window (F6)**: after a `CXER1116 E_STORE_WRITE_FAILED`
raise, the open handle's in-process state stays authoritative and the next
successful persist self-heals (§13) — the declaration covers THIS handle's
view, not the substrate's, until that persist lands.

## §6. Public function surface

The module's `[?def]` bodies forward to native primitives; signatures below match
`stdlib/store.cx` (each has a co-located `[fn-doc]` + `conformance/platform/store.cxd`
backing).

### §6.1. Open / store / retrieve

```
[?def open      scope=public impure [returns element] ($url::string) ...]
[?def open-opts scope=public impure [returns element] ($url::string $opts::map) ...]
```
`CXER1100 E_STORE_UNRESOLVED_BACKEND` on an unknown/unbuilt backend;
`CXER1101 E_STORE_BACKEND_UNREACHABLE` on connection failure.

> **`sqlite://` is not a store location** (cx-platform-store#144, the operator's decision of 2026-12-05; before it, RULED 2026-08-29 #1089 kept the backend out of the shipped binaries behind `-d cxstore_sqlite`). The open refuses `sqlite://` `CXER1100` before any grant, in every build, and the store carries no sqlite backend. A durable local store is `file://`; relational access to a sqlite file is `sql-open` against `sqlite://` (cx-platform-db), which this decision does not touch.

| `opts` key | Default | Semantics |
|---|---|---|
| `compression` | `"zst"` (`"none"` for `mem://`) | `"gz"`, `"zst"`, `"none"`. A build whose compression path is absent MUST reject a non-`"none"` request fail-closed (`CXER1100`-class) — never accept-and-ignore. (Shipped build: path absent, default `"none"` — §3 transition note.) |
| `encoding` | model/substrate default | incl. `"parquet"` / `"arrow-ipc"` (§8) |
| `model` | `"subtree"` | `"document"` selects the degenerate model |
| `schema` | (none → inference) | columnar declared schema (§8) |
| `encrypt-key-id` | (none) | encryption-at-rest tenant key-id (§9) |
| `auth` | per-backend | bearer / client identity (`xsp-did`, `xsp-seed-env`) / the s3 SDK chain |
| `read-only` | `false` | force read-only |
| `cache` | (none) | stacked caching layer (§3) |
| `range-index` | (none) | one or more whitespace-separated `PATH/@attr` or `PATH/NAME` specs: the typed value-range indexes of §6.5 (a daemon mount spells it `[store … range-index="…"]`); a malformed spec refuses the open `CXER0108` |
| `spatial-index` | (none) | one or more whitespace-separated point PATHs: the spatial indexes of §6.8 (a daemon mount spells it `[store … spatial-index="…"]`); a malformed spec refuses the open `CXER0108` |
| `visibility` | (none) | the visibility lattice: whitespace-separated `<class>=<label>+<label>…` entries, the first the bottom class (§6.7); a malformed or over-cap lattice refuses the open `CXER1147` |
| `visibility-base` | the bottom class's first label | the base label an unlabeled root carries (§6.7) |
| `durability` | `"full"` | the store's default commit durability (§10.1, W1-DUR): `"full"` (power-loss durable), `"barrier"`, `"background"` or `"none"`, named opt-ins; any other value refuses the open `CXER1100` (a daemon mount spells it `[store … durability="…"]`) |
| `flush-interval-ms` | `"100"` | at `durability="background"` (§10.1), the most milliseconds between the background flusher's device flushes: a whole number 1 to 10000, else the open refuses `CXER1100` (a daemon mount spells it `[store … flush-interval-ms="…"]`) |
| `gather-max-ms` | `"8"` | the most milliseconds a commit leader waits, after a flush that answered more than one writer, for those writers to commit again before it flushes the next batch (§10.1 "A leader gathers before it stages"): a whole number 0 to 1000, else the open refuses `CXER1100`; `0` never waits. |

```
[?def put-doc        scope=public impure [returns string] ($store::element $doc::any) ...]
[?def put-doc-text   scope=public impure [returns string] ($store::element $text::string) ...]
[?def put-doc-stream scope=public impure [returns string] ($store::element $source::element) ...]
[?def put-docs       scope=public impure [returns [sequence string]] ($store::element $docs::any $opts::map {}) ...]
[?def get-doc        scope=public impure [returns any]    ($store::element $hash::string) ...]
[?def get-doc-text   scope=public impure [returns [or string [sequence string]]] ($store::element $hash::string) ...]
[?def put-blob       scope=public impure [returns string] ($store::element $raw::string) ...]
[?def get-blob       scope=public impure [returns [or string [sequence string]]] ($store::element $hash::string) ...]
```
`put-*` return the SHA-256 store-key (64 hex); dedup is automatic. `put-doc-stream`
takes an already-canonical byte `source` and stores it through the same
hasher/writer, yielding the **identical content address** `put-doc` would (the
degenerate-but-correct as-built form). Chunked streaming through the
hasher/compressor for a large *external* byte source (bounded memory) is a tracked
refinement; the verb's contract — a canonical source in, the content-address out —
is stable regardless. `get-doc` answers the **three-way discriminator**
(stream 20, ruling L185/#720): decode/rehash failure → `CXER1120
E_STORE_INTEGRITY_MISMATCH`; never-existed → `CXER1121 E_STORE_NOT_FOUND`;
**lawfully erased → the attributed `[erased … at= authority= actor=
shred-request=]` tombstone on the VALUE channel** (§9.2 — server-asserted,
never a client-inferred miss; erased ≠ never-existed ≠ corrupt). `get-doc-text`
answers the same third way with the tombstone's canonical **text** verbatim.
A program's `get-doc` answers the document on the program's value model, as
`[$cx:parse]` does (cx-private#1872): a list the stored text holds reads back
as the program's list (`[…]` as its array, `(…)` as its sequence), so the
answer is `=` to the document put, at any depth (cx-platform-store#36). Before
it a document holding a list read back holding the data form's array or
sequence, which no program list equals. The V surface (`store_stdlib_builtin`)
answers the data form, as before; since cx-examples#249 a program's array value
is the data model's array itself, so the data form's array is `=` to the
program's, and only the data form's sequence differs.
`put-blob`/`get-blob` are the F1' OPAQUE-document pair (§4): the key is the
hash of the RAW bytes as given, the round-trip is byte-exact, and every read
re-verifies `key == hash(raw)`. A string is put as its UTF-8. A bytes value is
put as its octets, never as its `0x…` image (cx-platform-store#13), so a string
and a bytes value of the same octets share one key. `get-blob` answers a string
when the octets are UTF-8 and a bytes value otherwise: one key holds one octet
sequence, so the octets decide the kind; absence raises `CXER1121`, a rehash mismatch
`CXER1120`. Writes to a read-only
Store raise `CXER1110 E_STORE_READ_ONLY`.

**`put-docs` — the bulk write (cx-platform-store#26).** `[$store:put-docs $s $docs {aliases: $names durability: "barrier"}]`
stores a sequence of documents as **one commit** and answers their addresses in order. It is the
same as the N `put-doc` calls, each followed by `set-alias` for its name, that it replaces, and it
is all or nothing:

- `$docs` takes the documents `put-doc` takes. `aliases:` is optional: one alias name, or `null`,
  per document; a different count refuses `CXER1100`. `durability:` and `errs:` are `put-doc`'s and
  apply to the whole batch.
- **Every item is checked before anything is staged** — the err-at-rest boundary, the columnar
  schema, visibility (§6.7), the alias name and the `:linearizable-ref` floor (§5.2). A refusal is
  `put-doc`'s or `set-alias`'s own code and names its item, `item=<i>` (0-based); nothing changes.
- The items are staged in order, documents then aliases, so a later item sees an earlier one: a
  batch naming one alias twice leaves it at the later target, as the calls would.
- **The batch flushes once**, at the strongest level any of its commits asks for (§10.1), and its
  bytes are one frame on disk: one CRC-framed append to the `cxpack` active log (the default local
  substrate), one CRC-framed `G` record in the flat `file://` index. A crash keeps the whole batch or
  none of it.
- **A refusal while staging, or a failed flush, puts the open handle back as it was** (owner
  decision, 2026-10-22): each document the batch added is removed and each alias it moved returns to
  its previous target, or away if it had none, before the call answers the error. The handle stays
  usable. The live feed records the batch's acts and then their retraction. `put-doc` on its own keeps
  the §13 rule (the open handle's state stays authoritative after a failed flush).
- At most 65,536 documents and 256 MB of canonical text in one call; past either the call refuses
  `CXER1100` and never splits the batch, since a split would not be all or nothing. A loader chunks
  (cx-platform-reference's bulk load: 10,000 rows a call).
- On a `cx-store://` (or `+xsp`) client the call is ONE `docs-put` request (xsp_store_profile.md §4.1):
  the daemon runs it on the mount under its own flush hold, so the batch is all or nothing there
  too, and a refusal answers the item's own code and `item=`. A byte-source remote (an
  s3 document store) has no store service and refuses `CXER5012`, as `set-alias` does.
- Inside an enclosing flush scope (a journal append's), the batch flushes with the scope, and the
  scope's flush decides its durability.
- **Pacing (cx-platform-store#99).** While a bulk session runs (`store_bulk_gc.v`), the collector
  paces by a flat budget B of 144 MB, not by a growth term: the next collection starts when the heap
  has grown B megabytes over the smaller of the last two live sets, with at most one early collection
  in a row, and the collector's grow gate may still add one collection before the heap takes a new
  arena. With a flat live set that is one collection per B megabytes allocated; under real growth at
  most two per B. An operator's `VGC_GC_PERCENT` or `VGC_NEXT_GC_MB` is left as set, with no budget
  (`store_bulk_gc_99_test.v`). The batch's working memory — prep scratch, batch lists, commit and part
  buffers, merge scratch, lineage buffers — is held by the session and refilled from one call to
  the next, never allocated again. A steady call allocates at most **1,400 B of collected memory a
  document** (`store_put_docs_alloc_99_test.v`, mean of calls 9..48 of 10,000 documents), so the
  collections a load causes follow the documents it writes, not what else the process holds live.
  A held buffer is read through views, never re-sliced, so the session's
  `clear()` keeps it.

### §6.2. List / query / modify / delete / aliases / migrate / introspect

```
[?def list-docs   scope=public impure [returns [sequence string]]  ($store::element) ...]
[?def iter-docs   scope=public impure [returns [sequence element]] ($store::element) ...]
[?def query       scope=public impure [returns [sequence element]] ($store::element $q::[or path element] $opts={}) ...]
[?def source      scope=public impure [returns [sequence any]]     ($store::element $cxpath::path) ...]
[?def explain-query scope=public impure [returns element]          ($store::element $q::[or string element]) ...]
[?def facets      scope=public impure [returns element]            ($store::element $spec::string $opts={}) ...]
[?def modify-doc  scope=public impure [returns string]             ($store::element $hash::string $action::element) ...]
[?def delete-doc  scope=public impure [returns bool]               ($store::element $hash::string) ...]
[?def exists      scope=public impure [returns bool]               ($store::element $hash::string) ...]
[?def set-alias   scope=public impure [returns null]               ($store::element $name::string $hash::string) ...]
[?def get-alias   scope=public impure [returns [or string [sequence string]]] ($store::element $name::string) ...]
[?def list-aliases scope=public impure [returns [sequence element]] ($store::element $opts={}) ...]
[?def delete-alias scope=public impure [returns bool]              ($store::element $name::string) ...]
[?def migrate     scope=public impure [returns element]            ($from::element $to::element) ...]
[?def capabilities scope=public impure [returns map]               ($store::element) ...]
[?def close        scope=public impure [returns null]              ($store::element) ...]
```
`delete-doc` on a store a replication group serves erases the payload on
every voter of the group and from each voter's group log
(distributed_store.md §5.2, *A delete reaches every voter*;
cx-platform-store#179). A point-in-time backup of the group taken before
the delete still holds the payload until that backup is expired.

`query` evaluates the CXPath against every doc (§12), returning the
**flat provenance-bearing relation** (stream-2 ruling L97): one
`[result doc=$h source=$ref MATCH]` element **per match** — `doc` is the
containing document's content address, `source` is the source-reference
string `<store-url>#<cxpath>`, and the match itself (an element, or a
scalar for a trailing attribute-axis step) is the single child. A
document with N matches yields N `result` tuples (document order,
documents in insertion order); the former doc-keyed nesting
(`[result hash=… [sequence …]]`) is retired. `source` evaluates the
same CXPath and returns just the **matched values** — the tuples'
payloads in the same order, with no provenance wrapper. It is THE
store-side generator source form for planar comprehensions
([`code.md §7.8`](../core/code.md)):
`[?for [in $o [$store:source $s /orders]] …]` binds `$o` to each match,
and the comprehension's source set is nameable, versionable, and
authorizable from the text alone.

**Quoted planar queries (stream-2 ruling L99).** `query` also accepts a
**quoted planar comprehension** in the second position — an element value
(`[?quote [?for …]]`), never a string (a string is always a CXPath).
Entry is gated by the [`code.md §7.8`](../core/code.md) six-point
membership test: a non-member refuses the typed `cx-err:CXER0120
E_NOT_PLANAR` naming the violated point — never a silent fallback. The
executor is the **shipped sandboxed `[?eval]`** ([`code.md
§6.4.4`](../core/code.md)): the quoted tree lowers with no parse step and
evaluates in an **isolated context** under the **narrowed capability
set** — `write`/`env`/`clock`/`random`/`subprocess`/`eval`/
`secret-reveal` are denied for the query's dynamic extent (the pure
fragment needs none of them; `read`/`net` stay — they are what source
scans use). **Authorize-before-execute:** the source **slice set** is
extracted statically from the text on the one normative walk (ruling
L100 — every `[$store:source …]` / `[$journal:source …]` with its
literal path/stream; a non-literal path defeats static extraction and
refuses `CXER5012` — the slice set must be static). Source-ref handle
names in the quoted text are **formal parameters**: a quoted query is
portable text (plan-addressed, cacheable, wire-shippable — a quote
captures no environment), so at execution EVERY store-source handle
name binds to **the queried store**, identically local and remote (one
executor, one store — transparency by construction); a
`[$journal:source …]` inside a quoted STORE query refuses `CXER5012`
(journals have their own surfaces). Those handle bindings are the ONLY
names the sandbox receives — the §6.5.1 purity theorem guarantees the
query touches exactly its source set, and any other free name fails
loudly at evaluation. The sandbox also activates the pure geo module
under its default name `geo` ([`geo.md §3`](../stdlib/geo.md) — construction,
distance and bearing, bounding-box and polygon operations, normalization,
WKT and GeoJSON; cx-core-code#238): every one of those functions answers
inside a quoted store query as it does in memory, locally and on a remote
handle, and being pure it leaves the read set unchanged. A quote captures
no environment, so a caller's own alias for the module does not travel:
the quoted text calls `$geo:…`. The **two authorization layers are distinct and
named**: the **host-capability layer** — the `eval` capability gates the
executor (quoted code is dynamic execution) and the handle-level
`read`/`net` grants gate the sources (§15) — and the **authz-slice
layer** — when `$opts` carries an `authz` handle (with `actor`, and
optionally `tenant` / `as-of`), the [`authz.md`](../stdlib/authz.md) `check` runs
per extracted slice (capability `read` × the slice path × the tenant)
**before anything executes**; any `[deny]` refuses
`cx-err:CXER4700 E_AUTHZ_UNAUTHORIZED` carrying the full `[deny]` value
as its cause, and nothing executes (fail-closed — a `[deny]` element
inside a result relation could be mistaken for data). The result is the
comprehension's **own relation** (its yield shape) — provenance rides
wherever the comprehension projects it. `explain-query` takes the same
quoted form (or a SQL `SELECT` string, explained as the comprehension
`sql-plan` answers, §6.6) and reports **without executing**:
`[query-plan plan= [slices [slice kind= handle= path=]…] [rewrites …]]`
— `plan=` is the [`code.md §7.9`](../core/code.md) plan address (equal
to `cx:plan-address` of the same source), `slices` the extracted source
set, and `rewrites` the applied/declined L96 execution equivalences
(the honest-reporting obligation: no silent rewrite, no silent
full-scan). On a **remote** handle the quoted form serializes to source
text and rides the wire query op's `comp=` attribute (`path=` and
`comp=` are mutually exclusive); the SERVER applies its own two layers
and binds the formal handle names to the served store — the same
contract as local execution, so the relation is identical by
construction.

`modify-doc` applies a Layer-1 action and
stores the result as a **new** doc (originals are immutable). The action
vocabulary is the full `[?modify]` set of [`code.md`](../core/code.md),
including `[using FN]` (computed replacement, kind-shift allowed); the FN is
always applied **client-side** — caller code never crosses the wire, so on a
remote-backed store `[using FN]` degrades to get → transform → put and yields
the identical content address a local store would. **`modify-doc` + a pure
`[using FN]` is THE stored-doc migration primitive**
([`schema_event_evolution.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema_event_evolution.md),
rulings L148/L152): stores migrate in **batch**, non-destructively by
construction — the old doc remains addressable, dedup makes unchanged docs
free, and migration provenance is a **Lane-2 claim value**
(`[migrated-from hash=<old-address> …]`, the journal's hash-linkage
discipline reused) — never store metadata, never a version field on the
value. Migration is the representational **fourth relation**: it never
enters the journal's correction taxonomy and never alters valid time
(conformance `store-mig-001` / `journal-125`). A read-time transform
without a put is projection, not migration — permitted, never the default. Aliases are the one
mutable surface (last-write-wins, single-writer); `get-alias` returns the
**absence** channel (empty sequence `()`), never `null` (the no-conflation guard,
[`code.md §9.1.2.1`](../core/code.md)). On a `cx-store://` handle the alias
family resolves against the daemon's **authoritative** table over the wire
(the remote-protocol spec's alias-remoting ops): `get-alias`/`list-aliases`
carry explicit per-name presence — a miss is a *server-asserted* absence
`()`, never a client-side guess — and `set-alias` applies daemon-side with
the same target-must-exist `CXER1121` refusal as a local write.
`get-alias-doc` (cx-platform-store#61) reads the document an alias names —
`[$store:get-alias-doc S NAME]` answers what `[$store:get-doc S
[$store:get-alias S NAME]]` answers, and absence `()` when NAME is unbound —
in ONE round trip on a `cx-store://` handle: the store wire's `get` takes
`alias=NAME` in place of `hash=` and the daemon resolves it against its
authoritative table, its reply naming the address it read
(`[doc hash=… present=true …]`), against which the client checks the text as
`get-doc` does; an unbound name is `[doc alias=NAME present=false]`, the
daemon's asserted miss. Every other handle answers the two calls.
`list-aliases` takes `{prefix: P}` (cx-platform-store#22): the aliases whose name starts with
`P`, the same bindings the full listing gives for them, sorted by name, so a reader of one
table's rows (`inventory/…`) holds those and no other. On a local store with a cold tier the prefix is a
range of its sorted alias index, never a pass over every alias; on a `cx-store://` handle the
daemon's listing is filtered by the client. A `prefix` that is not a string refuses `CXER0100`.
`delete-alias` is not carried on the wire and refuses (`CXER5012`). (The
byte-source remotes whose every alias op refused `CXER5012` — `http(s)`,
`ftp`, `sftp` — are no store locations since cx-platform-store#144.)

**The `computation/` alias namespace (stream 5 — the deterministic result
cache; `computation_identity.md`).** `computation/<addr>` binds a
computation's result: `<addr>` is the plain Tier-1 address of a stored
`[computation]` record and the alias target is the result's address.
Results are ordinary stored values and the verbs are the ordinary alias
verbs — **no new store API, no `[?memo]`**: an explicit store-mediated
lookup (`get-alias` then `get-doc`) keeps the cache honest and visible.
What distinguishes the namespace is **fail-loud admission** on
`set-alias` (enforced in the LOCAL arm, which the daemon's alias-remoting
op also routes through — one authority on every surface):

- `CXER1117 E_STORE_COMPUTATION_RECORD_INVALID` — `<addr>` is not an
  address; no record is stored at `<addr>`; the stored value is not a
  well-shaped `[computation]` record (`computation` → `fn`/`inputs`/
  `env`/`caps`, `fn` → `code` + `source`); the `fn.code` Tier-2 claim
  does not recompute from `fn.source`; or the record text does not
  rehash to `<addr>` (recompute-and-refuse, never trust-the-name).
- `CXER1118 E_STORE_COMPUTATION_NOT_PURE` — `fn.source` does not resolve
  in this store, is not a single `[?def …]`, does not declare `pure`, or
  fails the static purity checker. The cache is **pure-only**: the
  `pure ⇒ deterministic` theorem ([`code.md §6.5.1`](../core/code.md))
  is what makes a cached result sound. Admission is a trust boundary —
  any checker refusal (including an unclassified head) refuses.
- `CXER1119 E_STORE_COMPUTATION_RESULT_NOT_CACHEABLE` — the target is an
  `[err]` value of a never-cached class: the `CXER0270–0279`
  runtime-environment band (budget exhaustion, stack/host limits) plus
  the host-tunable `CXER0153` par-width cap — host/state artifacts,
  never computation answers. Input-dependent `[err]`s (e.g.
  divide-by-zero) remain cacheable: they are deterministic per the
  theorem.

`migrate` copies every doc + alias
preserving content-hash IDs (lossless across any axes); a source reconstruct
failure is a hard `CXER1120`, never a silent skip. **The verb named `migrate`
is replication** — defined by its inability to change a byte (the
content-hash-preserving copy); the schema-migration transform primitive is
`modify-doc` + `[using FN]` above
([`schema_event_evolution.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema_event_evolution.md) §1). `capabilities` returns
`[read write list backend url compression encoding …]`; closed-Store ops raise
`CXER1130 E_STORE_CLOSED`.

### §6.3. Git porcelain over object plumbing (`subtree`)

Over the object plumbing `have`/`get`/`put`/`refs`, the sound porcelain set:

```
[?def clone        scope=public impure [returns element] ($src::element $dst::element) ...]
[?def push         scope=public impure [returns element] ($local::element $remote::element) ...]
[?def pull         scope=public impure [returns element] ($local::element $remote::element $opts::map {}) ...]
[?def pull-report  scope=public impure [returns element] ($local::element $remote::element $opts::map {}) ...]
[?def fetch        scope=public impure [returns element] ($local::element $remote::element) ...]
[?def status       scope=public impure [returns element] ($store::element $opts::map {}) ...]
[?def mounts       scope=public impure [returns element] ($store::element) ...]
[?def config-reload scope=public impure [returns element] ($store::element) ...]
[?def verify       scope=public impure [returns element] ($store::element) ...]
[?def log          scope=public impure [returns [sequence element]] ($store::element) ...]
[?def gc           scope=public impure [returns element] ($store::element) ...]
[?def prune        scope=public impure [returns element] ($store::element) ...]
[?def rotate-kek   scope=public impure [returns element] ($store::element $new-key-id::string) ...]
[?def diff         scope=public impure [returns element] ($store::element $a::string $b::string) ...]
[?def reconcile    scope=public impure [returns element] ($store::element $source::element) ...]
[?def reconcile-report scope=public impure [returns element] ($store::element $source::element) ...]
[?def branch       scope=public impure [returns element] ($store::element $name::string $target::string) ...]
[?def branch-force scope=public impure [returns element] ($store::element $name::string $target::string) ...]
```

- **`clone`/`push`/`fetch`** are one engine: copy the reachable objects +
  doc-refs. Doc-keys are content-addressed (immutable, conflict-free; no CAS).
  `clone` into a non-empty store raises `CXER1113 E_STORE_NOT_EMPTY`. Works
  embedded↔embedded and embedded↔daemon. Across the model boundary these degrade
  to the doc-level `migrate` fallback (object-identity is `subtree↔subtree` only).
  Results are **head-set-bearing reports** (stream 9, L176): each carries the
  destination's post-transfer `[heads …]` (the status shape — one vocabulary),
  never a bare counter. The alias plane deliberately does NOT ride these verbs
  (the asymmetry vs `migrate`, which copies aliases, is by design — #719 item
  5): branches are the divergence surface, and divergence is `pull`'s job.
- **`pull` = `fetch` + per-ref reconciliation** (the L176 split — the
  `pull ≡ fetch` debt discharged, #719 item 4): after the object transfer, the
  branch-class alias plane reconciles from the source (`reconcile` above —
  fast-forwards apply, divergence yields `[conflict]` values,
  `opts.resolutions` re-enter as the input table). `pull` is ENFORCING
  (raises `CXER5053` carrying every `[conflict]` iff the composed report says
  `ok=false` — the agreement law; the fetch half and clean fast-forwards have
  already landed, reported); `pull-report` is the never-raising twin. The
  peer may be LOCAL or a **service-tier (`cx-store+xsp://`) remote**: the
  wire reconciliation reads the peer's aliases and E3 lineage over the
  profile's `aliases`/`log` ops (ONE examination, two transports — the
  PeerView seam); a byte-source remote refuses loud (no lineage to ask), a
  remote DESTINATION refuses loud (reconciliation mutates ours locally),
  and pull never silently degrades to fetch. `status opts.peer` accepts the
  same peers. Conformance pin `store-pull-002`; the wire lane is V-tested
  against a live daemon.
- **`reconcile-report` / `reconcile`** (stream 9, #681 —
  [`distributed_store.md`](store/distributed_store.md) §4/§5):
  per-ref reconciliation of the ALIAS plane from a source store into this one
  — the mutable half the one-engine transfer verbs deliberately skip. Per
  branch-class alias (derived caches `computation/`/`cx-live/` excluded):
  identical / ours-ahead count visibly; theirs-ahead **fast-forwards**
  (target doc copied when absent, the ref advanced through the one
  live-mutation seam, durably recorded); both-moved-past-the-common-base
  applies **nothing** for that ref and reports the ONE Ring-0
  `[conflict subject= kind=:diverged-advance [base position= hash=]
  [ours … [diff …]] [theirs … [diff …]] [cas code=CXER1114 expect-pos=
  actual-pos=]]` value — the common base is NORMATIVE (the greatest position
  at which both lineages record the same target, from the E3 alias lineage),
  the diffs are navigable and patchable (`patch(base, ours-diff) ≡ ours`,
  the cx module's §5 law), and the CAS coordinates ride as data. Partial
  success is reported, never mixed silently. `reconcile-report` never
  raises; `reconcile` (the enforcing twin, the XAP compose/compose-report
  agreement-law pattern) raises `CXER5053 E_SYNC_DIVERGED` carrying every
  `[conflict]` **iff** the report says `ok=false`. Conformance pins
  `store-reconcile-001/-002`.
- **`diff`** is the showcase: read-only, no commit-graph needed. `diff(a,b)`
  hash-skips identical subtrees and descends only on difference → O(changed), not
  O(size). Output is a CX doc of `[diff [change path kind]]`, expressible as a
  `[?modify]` patch.
- **`status`** extends `StoreStats` (heads + object_count + dedup + unflushed +
  ahead/behind). The ahead/behind half (stream 9, L177 — #719 item 1
  complete): `opts.peer` engages the DRY reconcile classification against a
  peer handle — `[peer url= identical= ahead= behind= diverged= [stream
  name= state= ours-pos= theirs-pos=]…]`, per-stream
  `:identical`/`:ahead`/`:behind`/`:diverged` states (positions are each
  side's own dense E3 coordinates; the CLASSIFICATION is the cross-store
  fact — a staleness scalar is ruled insufficient). Conformance pin
  `store-status-003`. A handle opened with `replica: "true"` is a REPLICA
  surface (audit M8 — stream 7's replica declaration profile): its
  guarantee advert is `:prefix-consistent`/`:at-seq-pinned`/
  `:monotonic-reads`, so declaring `:read-your-writes` or
  `:linearizable-ref` refuses at open (CXER4990, wiring-time). Pin
  `store-replica-001`. **`log`** is the linear ref-log (epoch-ordered). **`gc`** =
  compaction + mark-live; **`prune`** reclaims the unreachable subset (a shared
  subtree survives another doc's delete).
- **`verify`** is the **whole-graph integrity pass**: every live doc must
  reconstruct from the object graph, or it raises `CXER1120` naming the first
  offending store-hash. It answers `[verification valid=true docs=N objects=M]`.
  A whole-doc subject object that fails to open **reconciles from evidence**
  exactly like a read (§9.2, stream 20): covered by a journaled erase record →
  a lawfully-shredded doc is a **FINDING counted visibly** (`redacted=K`,
  present when non-zero — the generalized visible-count rule,
  [`erasure_compliance.md`](store/erasure_compliance.md)), never a
  fault; uncovered → the typed unavailable/integrity error, fail-closed. The
  same reconciliation runs in the `eager="true"` load-time pass: a covered
  shredded doc never refuses the whole store (reads answer `CXER1145`), while
  an uncovered unopenable subject doc keeps the loud open refusal.
  This check used to run **inline on every open** of an object-graph store —
  `O(live set)` work that made boot scale with lifetime volume. Under
  demand-paged loading (below) it is available on demand or from a background
  task instead, and per-object integrity is unchanged: every paged read
  self-verifies its hash, so corruption refuses **loudly at first touch**,
  never as a silent wrong doc. On the flat document model it refuses
  (`CXER5012`) rather than answering a hollow `valid=true` — that model's
  per-read hash check *is* its verification.

**Demand-paged object load (the default).** Opening an object-graph store
populates only the **refs layer** — the manifest replay: doc-roots, the doc
order, and aliases — and objects resolve on **first touch** through the
composite getter (live sink → page cache → durable substrate), which caches
what it pages so a second touch is memory-speed. So open no longer reads the
whole live set, and resident memory tracks the **working set** rather than
lifetime volume. The page cache is deliberately separate from the write sink:
the sink's order is the flush watermark, so a paged-in read can never be
mistaken for a new object and re-persisted. `[opts eager="true"]` restores the
old behavior (whole-graph load + inline reconstruction) for a caller that
wants that check at open.

**A daemon's bulk writes return their garbage (cx-platform-store#58).** A store daemon answers a
`docs-put` of 4,096 documents or more only after an explicit collection, which returns every
pooled page of the collector's heap to the OS (`sx_bulk_release`; `store_xsp_bulk_release_test.v`).
A batch decodes, renders and hashes its documents and is garbage once answered; without the release
the pool stayed at the load's high water in a daemon that then sat idle, since nothing in an idle
daemon runs a cycle (cx-platform-reference#22's 1,000,000-document load without the text index:
487-641 MB resident over a live heap of 96-134 MB). One collection is a small part of a batch that
size. The collection sees the whole batch as garbage: the mount's stored text index (§6.9) folds the
batch inside the `docs-put`, before the collection — the daemon's turn holds the store's lock past
the verb, and the index otherwise followed at that lock's release, after the answer — and the
answer waits for the connection's reader to return from its turn on the frame, so the frame, its
request and every document decoded from it are the collection's too (inside the verb they were
still the reader's); the reader then runs the collection and sends the held answer
(`store_xsp_bulk_ft_fold_test.v`; a 100,000-document load with `ft-index=true` read 308 MB resident
at the load's end, the last batch's fold still running, and 149 MB with both, one run each). A connection's outbound queue holds a frame only until its
writer has sent it: the queue's slots carry a box the writer empties once the frame is written, so
a slot never keeps a sent frame's bytes alive (`store_xsp_outring_test.v`; a channel slot keeps
the element it last carried until it is reused — the 1,000,000-document load's 100 replies of
850 KB each were all still live after it). A connection that wrote in bulk runs one more explicit
collection when it closes, since its last batch's request, frame and answer become garbage only
then (`store_xsp_bulk_release_test.v`; the 1,000,000-document load left 149 MB pooled and resident
over a 28 MB live heap in a daemon that then sat idle).

**Resident memory (cx-platform-store#58).** A store's resident memory after a bulk load is its
working set, not its contents. The documents, the refs and every derived index — the stored
full-text index (§6.9), the value-range, element-name and spatial indexes (§6.5, §6.5a, §6.8) —
live in the store's files as sorted, CRC-blocked images read in place (mapped; a page a lookup
touches is resident while it is used, never a copy on the collector's heap). What the store keeps
on the heap is bounded by its unflushed tail — the hot refs below the checkpoint floor, the
lineage acts since the last seal, the active log below its seal point, an index's entries since
its last segment — and does not grow with the documents loaded: past the tail, the heap a document
adds is under 128 bytes (`store_resident_bound_test.v`, with and without `ft-index`). A daemon's
resident set follows (cx-platform-reference#22's 1,000,000-document load: the bar is 287.9 MB, the
best engine's; 12,722 MB at the issue — the text index held as a node tree per document, ~11 KB
each, and the collector's heap kept at its high water after the load). A mapped page a write's
probes touched does not stay for the store's life either: the pack backend maps each held-open pack
afresh — the same bytes at the same addresses — at each new segment and each fold, so the footer
index and fingerprint pages the put path's dedup probes faulted in leave the resident set and what
stays is what was read since the last segment (`pack_held_renew_test.v`; the 1,000,000-document
load otherwise kept 83 MB of footer pages resident, of the daemon's 183 MB). A daemon that only
serves reads adopts nothing and runs no cycle, so a read burst's pages are given back when the
reading connection closes (cx-platform-store#88): a connection whose streamed journal reads served
4,096 entries or more renews every open store's mapped files at its close — the refs levels' and
lineage segments' images and the held packs, each under the store's op-lock — and runs one
explicit collection, as a bulk writer's close does (`store_xsp_read_release_test.v`; three passes
of a 120,000-entry stream read through a voter otherwise left 71 MB of mapped pages and the
collector's pool resident: 117 MB over a 13 MB live heap).

**Refs checkpoint (cxpack — cx-private#1837, cx-platform-store#15, RULED:
STREAM-1).** The refs layer a `cxpack` open replays is a **stack of images
plus a bounded delta**: a base image of the live doc-roots, doc order,
aliases and erased records (`.cxpack-refs-<generation>`, alias names
inline, sorted indexes read in place, a CRC-32 per 4 KiB block, checked on first touch, and a
trailer CRC naming the image), **levels** above it — each the refs changed
since the one below: new records in order, overrides of lower records (which
keep their position), and the docs and aliases it removes — and the manifest
as a header naming them (`CXREFS v3`: `S` the base, `L` each level, oldest
first), followed by the delta rows appended since (an alias row past the
header carries its name inline, so a replay reads no name object). A flush
whose delta passes the store's floor writes it as a new level, so the rows an
open replays stay below that floor whatever the store's age. The floor is 4,096
rows, or one part in 128 of the store's live refs when that is more, and never
over 16,384 (cx-platform-store#60): the checkpoint's freeze encodes the delta
on the op-lock, so the delta is bounded, and a large store does not pay a
checkpoint every 2,048 puts; two adjacent levels
merge while the lower is no more than twice the upper (a store holds
O(log) levels, a record is rewritten O(log) times), and the levels fold into
a new base once they pass a quarter of the live refs or at a compaction. No
merge writes an image past 262,144 records (cx-platform-store#16): a merge
holds its inputs and the merged image in memory at once, so past the cap the
levels stay separate and a store of more live refs stops rebasing — a
checkpoint then costs a bounded amount of memory however long the store has
lived, and a lookup reads one more level per cap of history. A
lookup reads the levels top-down — the first record answers, a removal
first means absent. A level that carries Bloom filters (Refs images, below)
is searched only when its filter does not rule the key out, so past the cap
a level that lacks the key costs 7 filter probes, not a binary search
(cx-platform-store#26). The lineage sidecar seals at every level the same way:
the acts since the last seal become a segment image, adjacent segments merge
by the same rule and under the same cap, and a boot trusts the segments only
with the refs stack the seal names. Each segment carries a Bloom filter over
its stream keys (Lineage images, below), so the head of a stream a segment
never advanced — every new alias's first act asks it — costs 7 filter probes
there, not a binary search (cx-platform-store#17). Every image lands (fsynced, renamed) before the manifest or
sidecar that names it; an altered or missing image refuses the open as
corruption, never as an empty store (a block that fails its CRC on first
touch stops the process); a binary that predates the header — or knows only
its v2 form — refuses the store rather than opening it without its refs.
- **`rotate-kek`** re-wraps every at-rest envelope's data key under a new tenant
  KEK (§9, *KEK rotation*). Like `gc`/`prune` it is a maintenance verb on an open
  **local encrypted** handle only: encryption is a local at-rest concern and the store wire
  carries no key material, so on a service-tier handle it raises `CXER5012`
  (operators rotate on the daemon host, where the KEK env lives — the CLI verb
  `cx store-rotate-kek` exists for exactly that). On a plaintext or non-sealing
  store it raises `CXER1141 E_STORE_ROTATION_UNSUPPORTED`.
- **On a `cx-store://` service-tier handle**, `status` and `gc` are the
  server's **admin-plane** ops (the retired store protocol page §3.10/§3.11 — one name across the CX
  surface and the wire): the daemon reports/compacts its authoritative object
  economy, with `admin` RBAC + tenant scoping enforced server-side.
  **`mounts`** is the daemon-level enumeration (the retired store protocol page §3.12): the stores the
  daemon serves — name, backend, capability flags — **tenant-filtered**. It is
  inherently a service-tier op: on a local handle it raises `CXER5012` (a local
  handle IS its only store; there is no daemon to enumerate).
  **`config-reload`** triggers the daemon's runtime config reload (the retired store protocol page §3.13;
  service-tier §2.6): the daemon re-reads its own config source — nothing rides
  the wire — and answers `[config-reload applied=… generation=… changed=…]`, or
  refuses with `CXER1711`/`CXER1712` verbatim. Daemon-level like `mounts`
  (`CXER5012` on a local handle). **`branch`** is a mutable name→root ref
  (a git ref / alias); a non-fast-forward move raises `CXER1114
  E_STORE_REF_CONFLICT`; **`branch-force`** advances unconditionally
  (capability-gated).
- **`merge`/`rebase`** are **not** in this set — amended to the narrower
  truth (stream 9, ruling L174): PARENTAGE exists (the E3 per-ref lineage IS
  a parent-linked chain); what the model declines to keep is a merge NODE.
  A reconciliation is an **ordinary ref advance whose recorded join** —
  both parent tips and the common base, as locator triples — rides a stored
  `[merge …]` record and the lineage itself (`reconcile` with a resolutions
  input, above; the commit-graph/DAG alternative is REFUSED on the record in
  [`distributed_store.md`](store/distributed_store.md) §3: it
  reopens compaction, retention, verify density, and the identity story for
  a structure the merge-entry makes unnecessary). The **common base rule is
  normative**: the greatest position at which both lineages record the same
  target. Semantic value merge is the cx module's `cx:merge`; `rebase`
  stays out.

### §6.4. The wire — the XSP store profile

The store's network API is the **XSP store profile** (stream 4, #676;
normative in the store profile spec — `spec/03-approved/xap/xsp_store_profile.md`
until promotion). **Client URLs:** `cx-store://host:port/store-name/` dials
the daemon's `[xsp]` listener over TLS; `cx-store+xsp://` is the cleartext
sibling (loopback/dev — the `+http` of the profile era). The port is
explicit (the profile has no registered default), the URL carries NO
userinfo (client identity rides open-opts `xsp-did` + `xsp-seed-env`; the
seed always names an env var, never a URL or literal — the bearer-in-URL
pattern retires with the store HTTP plane), and the store-name path segment is the
tenant the attach binds. Every data/admin op above becomes a payload VERB
(request→reply on a stream-id) over the generic XSP frame + session layer,
with `query`/`iter`/`list` as credit-governed `event` streams
(`cancel`+`eos`, never unbounded). Lanes are ruled by role: doc BODIES ride
`ast_bin` (content addresses stay byte-exact end-to-end); verb ENVELOPES
ride text-canonical CX; binary fields carry varint-multihash addresses with
the normative tagged-text bijection. Attach is XSP-AUTH (mutual,
channel-bound, transcript-signed — identity model §4, incl. the §4.4a
vocabulary negotiation); authority is VC-compiled capability values — ONE
authority model, no parallel provider stack. A client attaches at the **open**: the open dials and
runs the attach, so a handle's first operation is an operation, not a dial and a handshake (a
handle per run with each operation timed — cx-platform-reference#22's query rows — read ~8 ms of
attach in every run's first query, the row's p99); a daemon not there at the open leaves the attach
to the first operation, which answers `CXER1101` as before (`store_xsp_open_attach_test.v`). The daemon's own grant table — the
`[xsp [grants [grant …]…]]` document that turns a proven DID into that
authority — is specified normatively in the store profile spec
[§6.2](../xap/xsp_store_profile.md) (ADDED under RULED: RS-21). Errors are numeric and
registered (the profile's `CXER5000–5049` band). The profile also carries
the change feed (ref-advance + doc-put subscriptions, ∂ frames, HEAD-SET
resume cursors), the object wire (`objects-have/get/put/refs`,
generation-bound `[store-advert]`), erasure semantics (`[erased]`
tombstone ≠ not-found; shred propagation on the feed), and the `peer`
server↔server channel (revocation propagation as a subscription).
Locally, the SAME fixed `store:log` lineage (#708 — dense per-plane
positions: the docs plane plus one stream per named wire ref) is the
feed `cx-platform/live` reads: `[$live:changes-since]`/`observe` cursors
over store sources are head-sets on these streams (the live pack spec
`live.md` §4; live modes L136 — one log, so the local porcelain and
the wire subscription can never disagree).

**Retirement (EXECUTED, stream-4 S3 2026-08-08):** the store HTTP plane (the prior HTTP/1.1
wire) is RETIRED whole — routers, binary codec, client arms, the
`store-http-handle` def, and the `cx-store+http|+https` scheme tokens (which now
refuse at open); the `17xx` error band is reserved (governance §9.6). The
gRPC edge adapter stays, re-based onto the profile pipeline with per-call
XSP-AUTH ([`cxstore-grpc.md §4`](../misc/cxstore-grpc.md)). Legacy store HTTP
§3.x references in this document (admin-plane ops above) name the
protocol-independent op contracts, served today by the profile verbs and
the gRPC edge.

### §6.5. The typed value-range index (cx-private#800 member 2, #798; RULED: STREAM-1)

A selective range predicate over a large store is a SEEK, not a scan. A store
opened with `range-index="//line/@price"` (open-opts; a daemon mount's
`range-index=`) keeps, for each declared `PATH/@attr`, the attribute's values
at every element `PATH` reaches, ordered — and a query whose path is `PATH`
and whose final step carries a conjunct `[OP $_@attr LITERAL]`
(`OP` ∈ `=` `<` `<=` `>` `>=`, alone, as one of several predicates, or inside
an `[and …]`) visits only the documents the index answers, by binary search:
O(log n + hits) documents decoded instead of n. Two indexed conjuncts
intersect. Any other shape — `!=`, `[or …]`, a position, another path — is
the full scan, unchanged. The predicate is the in-memory evaluator's (§12,
cx-platform-store#38), which is type-strict, so a seek is taken only where
pruning cannot change the answer: `=` only when every indexed value is an
exact-family numeral or a string (a boolean, date, float or null value —
equal to a literal in ways text order does not see — leaves the scan), and an
ordered comparison only when every indexed value is of the literal's own
family (all exact numerals for an unquoted numeral literal, all strings for a
quoted literal, compared in code-point order) — otherwise a pruned document
could hide the evaluator's unordered-comparison error, and the scan answers.

**A comprehension and a SQL `WHERE` seek it too** (cx-platform-store#42).
A quoted planar query (§6.2) — and so a SQL `SELECT`, which runs as one
(§6.6) — whose generator is `[in $x [$store:source H "PATH"]]` and whose
`[where …]` holds, as its expression or as a member of its `[and …]`,
`[OP $x@attr LITERAL]` or `[OP LITERAL $x@attr]` (`OP` ∈ `=` `<` `<=` `>`
`>=`; the second spelling's operator mirrored), with `PATH/@attr` a declared
index, runs with that generator's path narrowed to `PATH[OP $_@attr
LITERAL]`: the path form's seek above, under its admission. Only a `[where]`
that every row of the generator reaches is used — one after the generator
with nothing between but generators, bindings and other `[where]`s (a
`[take]`, `[drop]`, `[group-by]`, `[order-by]` or window between changes what
it filters), and `$x` not rebound before it; the L96 rewrites run first (a
`[where]` their placement hoists above a `[take]`, which counts yields, is
reached by every row). The
`[where]` stays, so the relation is the scan's, row for row and in order:
the narrowed path yields exactly the matches the `[where]` keeps — one
evaluator (§12). `explain-query` names it in `[rewrites]` as `[applied
kind=range-seek detail='$x: PATH[OP $_@attr LITERAL]']`, and takes a SQL
`SELECT` string as well as a quoted comprehension, explaining the
comprehension `sql-plan` answers for it. A generator with no such
`[where]`, or whose path has no index, is not rewritten.

**The index only prunes; it never decides.** Its candidate set is a SUPERSET
of the documents the predicate holds for, and every candidate runs the
unchanged walk and predicate engine in insertion order, so the relation is
the scan's row for row (the campaign's invariant 4, **indexed ≡ naive**).
Superset holds because values are ordered exactly as the predicate engine
compares them: two exact-family numerals (int, bigint, decimal spellings)
mathematically (#1842), anything else as text — a numeral literal therefore
seeks the numerals in numeric order AND the non-numeral values in text order,
a text literal every value in text order. **No kind erasure:** `9.50` and
`9.5` are one key; `3000000000` sorts above `2147483647`. An element without
the attribute carries no entry (absence never satisfies a comparison).
**Secret-never-indexed** holds by construction: a secret-wrapped value is an
element, never an attribute scalar.

**Derived and rebuildable — never authority.** Nothing about the index is
persisted or addressed: it is built from the documents on the first seek or
the first `docs-put` after open, and maintained as a fold over the store's
insertion order — a `docs-put` folds its batch inside the verb, before its
answer, as the text index follows it (§6.9), so no query after a bulk load
folds the load (cx-platform-store#62, #65); every other write — `put-doc`,
`put-doc-text`, `set-alias`, and over the wire `objects-put`, `refs-set`,
`aliases-set` — folds the documents it appended as it releases the store
(the text index follows each write the same way), so the next verb on the
store finds them folded and no query after any run of single puts folds them
either (cx-platform-store#65); a delete or any
other change to the order already folded (detected by a prefix witness) costs
one rebuild from the documents at the next seek, never at the write and never a
wrong row. A refs-set that replaces a live key's root (a ref advance) changes that
document in place, which the prefix witness cannot see, so it makes the index rebuild
at its next seek the same way (cx-platform-store#117). It lives inside the store
handle, so per-tenant isolation is the store's own; a daemon builds a
mount's index server-side and a remote client's query rides it unchanged.
**Online:** a daemon mount's `range-index=` takes added specs on
`config-reload` (service tier §2.6): they are declared on the open mount and
built off the query path while writes go on — a background build reads the
documents a batch at a time under the store's lock, decodes and orders them
with the lock free, starts over if the order changes under it, and installs
the index with one swap once it has every document; until then a query on
its path scans. No restart, no failed request. A seek after appends folds
them in by ordering only the new values and merging them (O(n), not a
re-sort).

**A child's own text: `PATH/NAME` (cx-platform-store#62).** A spec whose
final step is a bare child name instead of an attribute — `//doc/status` —
keeps, for each element `PATH` reaches, the text of each of its `NAME`
children, ordered as strings, and seeks the conjunct `[= $_/NAME LITERAL]`
(or `[= LITERAL $_/NAME]`) exactly as the attribute form seeks
`[= $_@attr LITERAL]`. Only `=`: an ordered comparison of a child — an
element — with a string raises in the evaluator (no order between a sequence
and a string), and a pruned document could hide that raise, so the scan
answers it. A child's text is kept when the child
carries no ascription and holds exactly one item, a text or an untyped
string, whose text is not a numeral — the value `=` reads as a string. Any other `NAME` child (no
item, two items, an element, a number, a numeral text, a typed value) is a
value of another family: the index then takes no seek over that path, and
the scan answers, as for an attribute of a mixed family. A document holding
several `NAME` children is a candidate when any of them answers. The index
only prunes, as above; `indexed ≡ naive`. `//doc[= $_/status "held"]` on a
store declaring `range-index="//doc/status"` visits only the documents
whose `status` is `held`.

**Resident cost (cx-platform-store#58).** The index lives in the store
handle, so it counts in a daemon's resident memory. Each value is kept ONCE:
an exact-family numeral in the numeral order, any other value in the text
order (a text comparison never needs the numerals: an ordered one is
admitted only over an index holding none, and a numeral never text-equals a
non-numeral key) — never a third copy of every value. Equal texts share one
string while the index holds at most 65,536 distinct texts, so a field of a
few values (a status) costs one string a value, not one an element. While
it does, the text order is kept PACKED: each element is a 16-bit number of
its text beside the document's position (8 bytes, no string reference), the
texts themselves held once; the 65,537th distinct text turns the text order
back to string entries, with the same answers.
Exact numerals are kept PACKED: a scaled integer (the value times 10^S, S
the largest decimal scale among the index's numerals, at most 18) beside the
document's position, no string — their order is the numerals' mathematical
order, and a literal is compared with a key through the key's shortest
rendering by the evaluator's own numeral comparison, so a seek, a count or a
facet answers exactly as over the texts. A spelling that is not a key's own
rendering (`9.50`, `+5`, `007`) is kept beside its position, so a facet names
a value as its document spells it. One numeral that does not pack (more than
18 decimals, or past a 64-bit integer at the scale) turns the whole index
back to texts, with the same answers.

### §6.5a. The element-name index (cx-platform-store#43)

A path query over a large store visits only the documents that can answer it.
A store opened with `name-index=true` (open-opts; a daemon mount's
`name-index=true`) keeps, for each element name, the documents holding at
least one element of that name, in insertion order. A path query — `$store:query`,
`$store:source`, and so a comprehension's generator and a SQL `FROM` (§6.2,
§6.6) — visits only the documents holding every name its **leading name
steps** need: the steps up to and including the first that carries a
predicate, each counted when it selects nothing but elements of its name (a
bare name test — no `*`, no namespace test, no kind test such as `text()` or
`node()` — on any axis but `attribute`). When that step's **first predicate**
compares the bound path `$_/a/b…` with a string or number literal —
`[OP $_/a/b… LITERAL]` or `[OP LITERAL $_/a/b…]`, OP one of `=` `!=` `<` `<=`
`>` `>=` — the path's leading child name steps (bare name tests, up to and
including the first that carries a filter) are needed too: in a document
holding no `a` the bound path is absence for every node the step selects, and
a comparison with one absent operand is false, never an error (code.md, the
absence rule), so `//rec[= $_/flag/@v 'on']` visits only the documents holding
both `rec` and `flag`. A later predicate, a conjunction, a computed or
descendant step, or a comparison with no literal adds no name. A name's
documents include those holding the labeled slot `:name` (the element
`__cx_slot:name`), which `$x/name` also reads. The rarest name's documents are
intersected with each further name's; a range seek (§6.5) on the same query
intersects too. A path that needs no name (`//*`, `//@a`, `//text()`) is the
full scan, unchanged.

**It only prunes; it never decides.** A pruned document holds no element of
some name a leading step needs, so in that document that step selects
nothing; no later step, and no predicate at or after the first predicated
step, is evaluated over it, so it answers neither a row nor the evaluator's
error (§12). A name a step after the first predicated one needs is not used:
a document missing it still evaluates that predicate, which may raise. Every
candidate runs the unchanged evaluation in insertion order, so the relation
is the scan's, row for row (**indexed ≡ naive**). `explain-query` names it
for each generator whose path it prunes: `[applied kind=name-index
detail='$x: PATH needs a, b']`.

**The leaf projection: `//NAME` without decoding.** With the documents of
each name the index keeps that name's **leaf** elements — an element none of
whose items is an element (attributes, text and scalars only) — per document,
in document order, equal leaves sharing one value. The path that is exactly
one step `//NAME` (a bare name test, no predicate, no attribute tail) answers
each candidate document's rows from them: the rows, their documents and their
order are the scan's (an element is its own descendant-or-self, so a root
named NAME is a row), and a document holding a NAME element that is not a
leaf is decoded and evaluated as above. A name whose distinct leaves pass
4096 keeps no projection, and its `//NAME` decodes as before; so does a
store holding the labeled slot `:NAME`, and a path any other index (§6.5,
§6.8) or a visibility class (§6.7) answers. The projection is derived with
the index and rebuilt with it.

**The value prune: a first predicate `[= $_/NAME/@ATTR 'TEXT']` read from
the leaves.** When the first predicate of the first predicated step is `=`
between a string literal and the bound path `$_/NAME/@ATTR` (one bare child
name test, then one attribute step; either operand order), a candidate
document is pruned too when every NAME element it holds is a leaf the
projection keeps and none of them has an ATTR that may equal TEXT: ATTR is
absent, or it is an untyped string attribute whose text is not TEXT. In such
a document, for every node the step selects, `$_/NAME/@ATTR` is absence, one
of those texts, or a sequence of them — `=` with one absent operand is false,
and a string equals a string only when the texts are equal (code.md §6.2) —
so the predicate is false for each node, never an error, and the document
answers no row. A NAME that holds an element, an ATTR that is typed (a
number, a boolean, an ascription), a reference or namespaced, an off
projection, a store holding the labeled slot `:NAME`, or a visibility class
(§6.7) keeps the document. `//rec[= $_/flag/@v 'on']` decodes only the
documents holding a `flag` whose `v` may be `on`.

**The value prune on a child's own text: `[= $_/NAME 'TEXT']`**
(cx-platform-store#62). The same holds when the bound path is the one bare
child name test `$_/NAME` itself: a candidate document is pruned when every
NAME element it holds is a leaf the projection keeps and none of them may
equal TEXT — a NAME leaf may not equal TEXT only when it carries no
ascription and holds exactly one item, a text or an untyped string, whose
text differs from TEXT with the surrounding whitespace of both set aside. A
leaf with no item, two items or a number, an ascribed leaf, a NAME that holds
an element, an off projection, a labeled slot `:NAME` in the store or a
visibility class keeps the document, as above. `//doc[= $_/status "held"]`
decodes only the documents holding a `status` that may be `held`.

**Derived and rebuildable — never authority**, as the range index: built from
the documents on the first query after open, the documents appended since the
last query folded in incrementally, a delete or any other change to the
folded order rebuilding it from the documents. A refs-set that replaces a live
key's root (a ref advance) makes it rebuild at its next query the same way
(cx-platform-store#117). It lives in the store handle; a daemon keeps a mount's server-side and a remote client's query rides it
unchanged. A change to a mount's `name-index=` takes a restart.

### §6.5b. Facets — counts by value and by range from the indexes (cx-platform-store#44)

`[$store:facets STORE SPEC opts=OPTS]` (OPTS optional, a map, passed by name
as every defaulted parameter is) counts the values of one attribute across a
store: SPEC is a `PATH/@attr` string (the §6.5 spec form), and the answer is
one element,

```
[facets spec="//line/@sku" answered="index" [facet value=7 count=414] [facet value=8 count=399] …]
[facets spec="//line/@n" answered="index" [facet from=0 to=250 count=5000] [facet from=250 to=500 count=5000] …]
```

**By value** (no `ranges:`): one `[facet value=V count=N]` per distinct value
of `@attr` at the elements PATH reaches, N the number of those elements
carrying that value. Values are partitioned by the equality `=` answers
(code.md: an int and a decimal of one value are one value, `9.50` and `9.5`
one key), so the counts are **equal to the grouping query** over the same
documents — `[?for [in $x [$store:source S "PATH"]] [group-by $x@attr]
[yield [facet value=$key count=[$count $group]]]]` — group for group, with
the elements that carry no `@attr` left out (absence is no value, as in
§6.5). Facets are ordered by value (the index's order: numerals
mathematically, strings in code-point order) — a scan over values of a mix
of kinds, which have no one order, answers them in the grouping query's
order, first seen first; a facet's `value=` is the group's first value in
insertion order, as `[group-by]` keeps its key.

**A child's own text** (`PATH/NAME`, cx-platform-store#66). SPEC may name a
child instead of an attribute: a value is then the own text of each `NAME`
child of the elements PATH reaches — the values a `PATH/NAME` range index
holds (§6.5); a child with no own text carries no value. Each value is a
string: by value, one facet per distinct text in code-point order; by range,
string bounds count the texts in `[Bi, Bi+1)` in code-point order, and
numeral bounds count the texts that are numerals by value (a text that is
not a numeral is in no range). The index and the scan answer the same facets.

**By range** (`{ranges: [B0, B1, …, Bk]}`, k ≥ 1 ascending bounds, all
numerals or all quoted strings): one `[facet from=Bi to=Bi+1 count=N]` per
pair of neighbouring bounds, N the number of elements whose `@attr` holds
`[>= $_@attr Bi]` and `[< $_@attr Bi+1]` — the count
`[$count [$store:query S "PATH[and [>= $_@attr Bi] [< $_@attr Bi+1]]"]]`
answers, bucket for bucket (§12's comparison; a value outside every bucket
counts in none).

**Of a text query's documents** (`{query: Q}`, Q a `[query …]` element,
`[$ft:parse-query …]`; with or without `ranges:`): the counts over only the
documents Q matches — the documents `[$ft:search-store S Q LIMIT]` answers
for a limit above the store's size (§6.9) — equal to the grouping query
whose generator keeps only those documents.

**Answered from the indexes.** On a store with the range index for SPEC
(§6.5) the counts come from the index's ordered values: a count by value is
one pass over them, a count by range two binary searches per bucket; with
`query:` the stored full-text index (§6.9; `ft-index=true`) answers the
matching documents and only their entries count — each document's entries
and the runs of equal values are derived from the range index once per
change to it (kept beside it, never authority), so a call visits the
matched documents' entries, not every entry of the store. No document is decoded
(`answered="index"`). The index answers where its order is the evaluator's:
by value when every value is an exact-family numeral or every value a string
(§6.5's families; a mix, or a float, boolean, null or date value, has
equalities the text order does not see), by range when every value is of the
bounds' family. Anywhere else — no range index for SPEC, a background build
not yet installed (§6.5 Online), values outside those families, `query:`
without `ft-index` — the same counts come from a scan of the documents
(`answered="scan"`): the grouping by value with the evaluator's `=`, the
range buckets by the path query above (so a value the evaluator cannot order
against a bound raises its error, as that query does). The index is the
§6.5 index unchanged: derived, rebuilt on a change it cannot fold, never
authority.

**Local and remote alike.** On a `cx-store://` handle the facets run on the
daemon, against the mount's own indexes (the store wire's `facets` op, §6.4:
`[facets [spec::bytes 0x…] [opts::bytes 0x…]?]` in, `[facets-reply
[answer::bytes 0x…]]` out — the `[facets …]` element above, framed ast_bin),
and answer what a local call over the same documents answers. A
malformed SPEC or OPTS is refused CXER0108 by name.

### §6.5c. Counting a query where the documents are: `query-count` (cx-platform-store#62/#65)

`[$store:query-count STORE PATH]` answers an int: the number of rows
`[$store:query STORE PATH]` answers — always that number, the evaluator's
errors alike (a path the scan refuses is refused). No row is built, framed or
sent: on a `cx-store://` handle the daemon counts (the store wire's
read-class `query-count` op, `[query-count path="PATH"]` answered
`[query-count-reply rows=N answered=index|scan]`; the gRPC edge refuses it
`CXER5012` until its carrier lands; a forwarding mount refuses it).

**Answered from the indexes.** When every predicate of `PATH`'s final step is
a range conjunct (§6.5: `[OP $_@attr LITERAL]` or `[= $_/NAME LITERAL]`,
alone, several, or inside an `[and …]`), `PATH` has no attribute tail and no
later step, a declared, ready range index on `PATH` admits each conjunct's
seek (§6.5's families), and `PATH` reaches at most one element in every
document those indexes folded, the count is the number of documents in the
intersection of the conjuncts' candidate sets — no document is decoded
(`answered=index`). It is the scan's count because each admitted seek's
candidates are exactly the documents whose one element holds that conjunct
(the index orders values as the evaluator compares them, and a document
whose element lacks the value holds no entry and answers no row). Anywhere
else — a predicate that is not such a conjunct, no index, a family the index
does not order, a document in which `PATH` reaches two elements, a columnar
backend — the scan counts its matches (`answered=scan`).

**By bounds (cx-platform-store#65).** Where the conjuncts each index answers
are all `=` `<` `<=` `>` `>=` against numeral literals over an index of
numerals only, or against quoted literals over an index of strings only, the
conjuncts of one index fold into ONE interval of its ordered values — two
binary searches, however many conjuncts — and the intervals of several
indexes meet as a set of documents (a bitset over the folded order), whose
size is the count. It is the same count (an interval is the intersection of
its one-sided seeks); it reads only the entries inside each interval, so a
box's count reads the documents inside each of its two bands, not the half
of the store each one-sided bound holds.

### §6.5d. The decoded-document cache (cx-platform-store#93)

A scan — `$store:query`, `$store:source`, and so a comprehension's generator
and a SQL `FROM` (§6.2, §6.6) — decodes each document it visits: the object
graph's nodes are rebuilt, or the document's text parsed, every statement. A
store opened with `doc-cache=N` (open-opts; a daemon mount's `doc-cache=N`, a
whole number of documents) keeps up to N decoded documents by content hash,
and a scan reads a kept document instead of decoding it again. A document's
key is its content hash, so what a key decodes to never changes: nothing is
invalidated — a put adds a key, a delete takes one out of every later visit —
with one exception: a refs-set that replaces a live key's root (a ref advance,
cx-platform-store#111) drops that key's kept document and every kept source, so
the next read decodes it and reads its sources again. The rows, their documents and their order are the uncached scan's
(**cached ≡ uncached**). Past N documents nothing more is kept (the first N
decoded stay kept); `doc-cache=0`, or no option, keeps none. Anything but a
whole number refuses the open with CXER0108. The cache trades memory for
time: each kept document costs its decoded node for as long as the store is
open. It costs no disk and no write-time work: nothing is written, and a put
or a delete changes no entry. `$store:status` names it — `doc-cache=N` (the
option) `cached=K` (the documents kept) `cached-sources=S` (the sources kept,
below) — and a store opened without it names none. This option is the pattern
every index or cache that serves SQL follows (§6.6, "Nothing is built by
default").

With a cache, a planar query's generators over `[$store:source S "PATH"]` (and so
a SQL statement's `FROM` and `JOIN` tables, §6.6) read their sources through it as
well: a source read when the store held the same documents in the same order
answers again, without visiting a document — the same documents, so the same rows —
as a new sequence value over the same items. The keys are read before and after a
source is read; a write between them keeps nothing. Up to 16 paths are kept.

### §6.5e. The SQL column projection — retired (cx-platform-store#93; RULING ONE-ENGINE-93)

There is one engine path for SQL. A `SELECT` runs as the comprehension it translates
to (§6.6) on the column engine, and a store opened with `col-cache=BYTES` (§6.6a) keeps
each table's columns between statements. The separate projection this section described
— `sql-columns=true`, a second native evaluator for one statement shape with its own
columns and join key maps — is removed. `sql-columns=…` as an open-opt or a daemon
mount attribute is refused by name (`CXER0108`, the message naming `col-cache=BYTES`),
so a configuration that still carries it says why it does not open; `$store:status`
no longer answers `sql-columns` / `sql-tables` / `sql-rows`.

### §6.6. The SQL read facade — the translation rung (cx-private#800 member 4, #786; RULED: STREAM-1)

```
[?def sql      scope=public impure [returns any]            ($store::element $sql::string $opts::map {}) ...]
[?def sql-plan scope=public pure   [returns string]         ($sql::string) ...]
```

A SQL `SELECT` is **translated into one quoted planar comprehension** and run
by the shipped planar query path (§6.2, `query` with a quoted comprehension;
on a remote handle the wire's `query comp=`). The facade adds no executor, no
second source of truth and no identity of its own: a SQL query IS a planar
query — plan-addressed (code.md §7.9), membership-gated, authorized over its
extracted slice set, refused exactly as one — and `sql-plan` answers the
comprehension text, so what runs is always inspectable. This is #786's
execution ladder read the long-term way: the planar algebra already carries
σ, π, ⋈, γ, ω (code.md §7.2a), τ and λ, so the full read surface translates
natively and no embedded off-the-shelf SQL executor is taken on (the
external-coupling class the repository avoids).

**Nothing is built by default** (cx-platform-store#94; operator rule, 12-01).
Using the facade builds, stores and maintains nothing unless the store was
opened with an option that asks for it: no index, no materialized table, no
background work and no growth of the store on disk. A `SELECT` is one planar
query over the documents as they are; a keyed join's hash lives for one
statement; the catalog (`information_schema`) is derived per query. Any index
or cache that serves SQL is an explicit per-store option whose cost — memory,
disk, write-time work — is stated where the option is documented, as the
decoded-document cache's is (§6.5d: `doc-cache=N`, memory only, off unless
set) and the column cache's is (§6.6a: `col-cache=BYTES`, memory only, off unless
set — up to BYTES of column buffers, and one visit of the store's documents at the
first column scan after each write; a put or a delete does no work for it). Checked by `tooling/sql_no_build.cx` (run interpreted, `CX_NATIVE=0`, and
on the release build): a `file://` store opened with no option answers a scan,
a join and a group-by with its file set and every file's bytes unchanged and
its status naming no cache.

**Mapping.** A table is the documents' elements of that name: `FROM orders o`
is `[in $t-o [$store:source $srv "//orders"]]` (`$srv` the formal handle every
source reference binds to the queried store). A column is an attribute:
`o.total` is `$t-o@total`; an unqualified column is legal with one table and
refused as ambiguous with several. **SQL NULL is absence** (the planar
algebra's NULL duality, `planar_algebra.md` §1): a comparison with a missing
attribute holds for no row, `IS [NOT] NULL` is `[not [$present …]]` /
`[$present …]`, `COUNT(col)` counts the rows that carry `col`, and a NULL
result cell is the `null` scalar (`[$coalesce VALUE null]` — an attribute
cannot be absent from a constructed row). Unquoted identifiers fold to
lower case; `"quoted"` ones keep their case. Rows answer as
`[row NAME=value …]`, NAME the alias or the column name (`colN` for an
unnamed expression). `SELECT *` over one table answers its elements.

**The subset.** `SELECT` items with `AS` aliases; `FROM` with comma joins and
`[INNER] JOIN … ON` (the join plan below);
`WHERE` with `= <> != < <= > >=` (exact numerals compare mathematically,
#1842), `AND OR NOT`, `IS [NOT] NULL`, `[NOT] IN (…)`, `[NOT] BETWEEN`,
arithmetic and `||`; `GROUP BY` / `HAVING` with `count(*)`, `count`, `sum`,
`avg`, `min`, `max` (a `[group-by]` whose aggregates read the group's columns;
an aggregate with no `GROUP BY` is one group over the whole relation, and over
an EMPTY relation it answers no row, not SQL's one row of zeros — stated);
window functions `row_number()`, `rank()`, `dense_rank()` and the aggregates
`OVER (PARTITION BY … ORDER BY … ROWS …)` (`[window]` clauses, code.md §7.2a);
`ORDER BY` an expression, a select alias or an ordinal, `ASC`/`DESC`;
`LIMIT` / `OFFSET` (`[take]` / `[drop]`).

**The join plan** (cx-platform-store#93). The first table is a generator. A
later table whose condition holds — as itself or as one part of an `AND` — an
equality between a side reading only that table and a side reading only the
tables before it (at least one of them — an equality with a constant keys
nothing) is a keyed join: `[join [$store:source $srv "//t"] on [= …]
as=t-ALIAS]` (code.md §7.2 — the source read and hashed by its key once per
statement, each row probing it); the first such equality is the key. A `JOIN`'s
condition is its `ON`, the rest of which is a `[where]`; a comma table's is the
`WHERE`, whose key part leaves it (the rest stays, one `[where]` a part — a
`WHERE` that keys no table is one `[where]` as written). Any other table keeps
the nested form: a generator of its own, a `JOIN`'s whole `ON` condition a
`[where]`, so its source is read once per row of the tables before it. `[$store:sql-plan]` shows which form each join
took, and the listener runs the same translation. The answer is the nested
form's either way (inner joins; a row whose key matches nothing is dropped). Every
statement runs the plan above (§6.5e: the separate column projection is retired).

**The bounded write side** (cx-private#1846, #786's "never claim full SQL
writes"). `INSERT INTO t (cols) VALUES (…)`, `UPDATE t SET c = expr, … [WHERE …]`
and `DELETE FROM t [WHERE …]` write ONE per-entity record (#768: a record the
facade writes is a document whose ROOT element is named the table; `UPDATE` and
`DELETE` find their records among the root elements `/t`, a nested record is
written through its document and refused here). `INSERT` puts the record —
its columns named (a document has no column order to fill), its values
literals or parameters; `UPDATE` computes the new attribute values from the
record (`SET total = total * 2`; a value that evaluates absent removes the
attribute — NULL is absence), puts the new version and deletes the old;
`DELETE` deletes the record. **One record per statement**: a multi-row
`VALUES`, an `UPDATE` / `DELETE` whose `WHERE` matches more than one record,
and a write whose result would be identical to another record (the store is
content-addressed: one record per distinct content) refuse BEFORE anything is
written; zero matches answer `UPDATE 0` / `DELETE 0`. **Attributed**: every
write names its writer — `[$store:sql STORE SQL {writer: "principal:<id>"
authority: "…"}]` (an unattributed write refuses), on the wire the session's
principal — and emits the `cx-platform/audit` `module=sql` record
(`action=:insert|:update|:delete`, `subject="store:<mount>/<table>"`,
`[detail [sql-write table= old= new=]]` — the addresses, never the values;
`audit.md` §11). On the wire a write is decided by the PEP (`write` for
INSERT/UPDATE, `delete` for DELETE, over `/t`) and is refused inside
`BEGIN … COMMIT` (`25006`): the transaction is a read-only bracket and a
write cannot be rolled back. `[$store:sql]` writes on a local handle; a
remote handle's writes go through the daemon's listener. Cases:
`store-sql-013`, `store_pgwire_test.v` `test_pgwire_bounded_writes`.

**Refused by name, `cx-err:CXER5012`** — never a partial or silently re-read
query: `WITH`, `DISTINCT`, `LIKE`, `CASE`, subqueries, outer and cross joins,
set operations, `NULLS FIRST/LAST`, a `NULL` literal, functions outside the
list, a window function together with `GROUP BY`, a column neither grouped
nor aggregated, and an aggregate window with `ORDER BY` and no frame — SQL's
peer-RANGE default, which the facade's ROWS frames cannot spell: write the
ROWS frame meant (`ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`).

Cases: `store-sql-001` … `store-sql-011`.

**The Postgres wire listener (cx-private#1844, piece one).** A daemon config
section `[pgwire enabled=true addr=HOST:PORT auth=scram-sha-256|password [user
name=NAME password-env=VAR principal=?]…]` serves the facade on protocol 3.0,
so psql and drivers speaking it connect with no driver of ours: the startup's
`database` is the mount; **authentication** (piece four) is SCRAM-SHA-256 by
default — the password never crosses the wire, the client proves it and the
server's signature proves the server holds it. On a TLS session the listener
also offers **SCRAM-SHA-256-PLUS** first, binding the session to the daemon's
certificate (`tls-server-end-point`, RFC 5929: the hash of the first
certificate's DER, by the hash its signature names, MD5 / SHA-1 as SHA-256);
a certificate whose signature names no hash (Ed25519) offers SCRAM-SHA-256
alone and the daemon says so at start. A client that supports binding but
sees no -PLUS offered (gs2 header `y,,`) logs in where none is offered, and
is refused as a downgrade where it is; the client-final `c=` must carry the
gs2 header (and the binding) it sent (cx-platform-store#104, #105)
— or, with `auth=password`, the cleartext exchange; the password is the user's
environment variable (never inline), and an unknown user answers exactly as a
wrong password. An **SSLRequest** is answered `S` and the session's socket is
upgraded in place to TLS with the daemon's `[tls]` identity (`N` when the
daemon has none). **Off loopback** the config requires both the daemon's
`[tls]` and `auth=scram-sha-256`, and a session that did not request SSL is
refused `28000`. Every simple-protocol
`Query` is this section's translation run server-side on the same planar path
`query comp=` runs (so the daemon needs `--allow-eval`, as for `comp=`). Rows
answer as RowDescription + DataRow + `SELECT n`; a NULL cell is a `null` or
absent value; a column whose values are all ints is `int8`, all exact numerals
`numeric`, all bools `bool`, else `text`. A refusal is an ErrorResponse whose
SQLSTATE is `0A000` for the subset's refusals and whose detail is the cx-err
code; the session stays usable. The **extended protocol** (piece two) is
served in text format: Parse / Bind / Describe / Execute / Close / Sync /
Flush, named and unnamed statements and portals, `$n` placeholders read as
literals at Bind (a number when the declared type is numeric — or undeclared
and the text an exact numeral — a boolean for `bool`, else a string; a NULL
parameter refuses), a portal run in several Executes (PortalSuspended), and an
error discarding every message until Sync. **Binary formats** (cx-platform-store#92):
a result column or parameter may be binary for `int2`, `int4`, `int8`, `oid`,
`float4`, `float8`, `numeric`, `bool` and the text types — what the PostgreSQL
JDBC driver asks for once it has made a statement a named server statement
(`prepareThreshold`, 5 runs) — so a stock driver needs no properties; another
type asked in binary refuses `0A000`. A statement's Describe answers its columns as `text` (their
types depend on rows); a portal's Describe runs it and answers the inferred
types. **Presented authority** (piece three): beside `[xsp [grants …]]` every
`[user …]` names the `principal=` it acts as (a grant's DID, or
`floor:NAME`; a user without one refuses the config), and every query's
statically extracted source slices are each a `read` decision of the ONE
decision function the XSP profile uses (§6.4's PEP: the grants' caps, `over=`
slices, bounds and meters, refolded on a config reload) — a pg session reaches
exactly what an XSP session of that principal reaches; a deny is SQLSTATE
`42501` carrying the `[deny …]` value. **What tools send around their
queries** (piece five): `SET` / `RESET` / `DISCARD` are accepted (the facade's
session has no settings to change), `SHOW` answers the session's parameters
(an unknown one `42704`), `BEGIN` / `COMMIT` / `ROLLBACK` bracket a read-only
transaction (ReadyForQuery says `T` inside it), and `version()`,
`current_database()`, `current_schema()` and `current_user` answer. The
**catalog** is `information_schema.tables` and `information_schema.columns`,
derived from the mount's documents on every catalog query — an element name
that carries an attribute is a `public` table, its attribute names the columns
in first-appearance order with `data_type` inferred from the values (`bigint`,
`numeric`, `boolean`, `text`) and `is_nullable` from whether every element
carries the attribute; never authority, rebuilt per query, and also reachable
from `[$store:sql]` (`store-sql-012`). A query reads the catalog or the
documents, not both.

**`pg_catalog`** (cx-platform-store#92). DBeaver, psql's `\l` `\dn` `\dt` `\d`,
the JDBC driver's `DatabaseMetaData` and most BI tools build their trees from
`pg_catalog` in full PostgreSQL SQL (joins, `CASE`, `~`, `::` casts, `ANY`,
subqueries). The listener answers the **standard catalog**: every relation of
PostgreSQL 16's `pg_catalog` (tables and views, 140, with PostgreSQL's column
names and types, generated from a real server into
`vcx/store/store_pgcat_schema.v`), and the server reports `server_version`
16.0. A statement is a **catalog statement** when it names a `pg_catalog`
relation or a catalog function, or is a SELECT with no FROM; it runs in an
in-memory SQLite database (the engine the product already links,
`-d cx_db_sqlite`; a build without it refuses `0A000`) built for that one
statement and dropped after it — derived, never authority. Its rows come from
the same per-query view of the mount as `information_schema`, and **only for
the tables the session's principal may read** (each table the `read` decision
its `SELECT *` would be; a denied table is absent from every relation):

- `pg_database` — the mount, one row (other mounts are other databases);
  `pg_namespace` — `pg_catalog`, `public`, `information_schema`;
- `pg_class` — each table (`relkind 'r'`, schema `public`, `reltuples` its
  element count) and the catalog's own relations (schema `pg_catalog`);
  `pg_attribute` — each table's columns, `atttypid` `int8` / `numeric` /
  `bool` / `text` as the values infer, `attnotnull` when every element carries
  the attribute; `pg_tables`, `pg_stat_user_tables`, `pg_stat_all_tables`;
- `pg_type` (the built-in types), `pg_am`, `pg_collation`, `pg_tablespace`;
- `pg_roles` / `pg_authid` / `pg_user` — the session's user (oid 10);
  `pg_settings` — the facade's session parameters; `pg_stat_activity` — this
  session;
- every other relation (`pg_index`, `pg_constraint`, `pg_attrdef`,
  `pg_description`, `pg_proc`, `pg_views`, `pg_trigger`, `pg_inherits`, …)
  answers its standard columns with **zero rows** — a cx store holds no
  indexes, constraints, defaults, comments, functions or views to describe.

The functions tools call answer: `format_type`, `pg_get_userbyid`,
`pg_table_is_visible` (and the other `*_is_visible`), `current_schemas`,
`current_schema`, `current_database`, `current_user` / `session_user`,
`version`, `has_*_privilege` (true: the catalog already holds only what the
session may read), `pg_encoding_to_char`, `array_to_string`, `array_length`,
`pg_backend_pid`, `current_setting`, `pg_total_relation_size` and the size
functions (0); `pg_get_expr`, `pg_get_constraintdef`, `pg_get_indexdef`,
`pg_get_viewdef`, `obj_description`, `col_description` and the other
definition / description functions answer NULL. An unnamed select item is
named as PostgreSQL names it (a function's name, a cast's argument, `CASE`'s
`ELSE`, a subquery's column, `?column?`), so a tool reading columns by name
finds them. **Not answered**: `information_schema` relations other than
`tables` and `columns`, a statement joining the catalog to the documents, and
SQL the engine cannot read (an unknown function answers `42883`, an unknown
relation `42P01`, unreadable SQL `42601` or `0A000`) — each an ErrorResponse
that leaves the session usable. The statements real clients send are the
test's input (`conformance/pgwire/psql.jsonl` — psql's `\l` `\dn` `\dt` `\d`
captured on the wire against PostgreSQL 16; `conformance/pgwire/drivers.jsonl`
— the JDBC driver's `DatabaseMetaData` and DBeaver's navigator statements read
from their sources, each with the columns PostgreSQL 16 answers). The sample
store a person connects DBeaver to is `examples/cxstore/pgwire-sample/`.
Tests: `vcx/store/store_pgwire_test.v` (a protocol-3.0 client against a live
daemon), `vcx/store/store_pgcat_test.v` (the catalog engine).

**The kept-list seek** (cx-platform-store#112). A source the column scan
leaves on `$store:source` reads every document of the store: its row is used
whole (`SELECT *` with no catalog summary, an `UPDATE` / `DELETE`'s finder, which
reads `/T`), or a column it reads is one some row lacks (§6.6a). On a store
with `col-cache=BYTES` whose full `//T` list stands for its documents (a visit
built it and the store holds the same documents, the puts and deletes since
applied), such a source over `//T` or `/T` whose `WHERE` holds a conjunct the
kept columns can settle false is **sought**: a comparison `col OP literal` (`=`
`<>` with an integer or a text literal; `< <= > >=` with an integer), a column
against a column of the row (integers), `IS [NOT] NULL`, and `NOT`, `AND`, `OR`,
`IN (…)` and `BETWEEN` over those (cx-platform-store#130). Each conjunct is
evaluated on the kept columns, row by row, to yes / no / not settled; the rows
no conjunct answers no on are the candidates, they name their documents, and
only those documents are read, by key, in the store's order; the path is
evaluated over them as the scan evaluates it. The kept columns only choose
candidates: a cell whose kind the compare does not settle as the evaluator's
does (text against a number, a float, a null, a value of another kind) is not
settled, an absent cell settles a comparison as no (a comparison with absence
holds for no row) — except under a `NOT`, where it is not settled — and a table
in which an element repeated an attribute name is not sought. **The `WHERE` still runs** on the rows read, so a
statement answers the rows the scan answers. `/T` read through the `//T` list
is a superset: every root element named `T` is a row of it. The Postgres
wire's `UPDATE` / `DELETE` makes the visit that list needs before it takes the
op lock, as a read does (§6.6a), so the first write on a mount without
`col-warm` pays the one visit and every write after it reads one document.
More than 4,096 candidate documents, no full list, a store no visit reads
(remote, columnar, placed), or `CX_STORE_COLSEEK=0`: the source is read as
before. `$store:explain-query` names the decision as `[seek var= source= by=
when='the kept list stands']` in `[scans]` (`by='id = 5 or id = 6'` for an `IN`
list). Not sought: a source whose `WHERE` holds no such conjunct (`SELECT name FROM products ORDER BY name` over a table
one row of which lacks `name` takes the absent-tolerant read, below). Tests:
`vcx/store/store_colseek_test.v`.

**The absent-tolerant read** (cx-platform-store#118). A source whose kept
list lacks a column the statement reads (some row of the table has no cell for
it — on the wire `SELECT *` names every catalog column, so one row put without
a column was enough) is no longer left to read every document: when no
conjunct seeks it, it is bound to the list all the same, and each column some
row lacks is read as `[$map-get $v "name"]` — the core builtin
`cx-stdlib/map`'s `get` calls, which the planar executor resolves with no
import — every other as `$v.name`. Over a row with no cell it answers
absence, as `$v@name` does over the element (a comparison with it keeps no
row, `IS NULL` holds, `coalesce` takes its default); a cell written null stays
null. No document is read. The plan order for one source is: **the column
scan** (every row carries every column it reads) → **the kept-list seek** (a
conjunct the kept columns settle, above) → **the absent-tolerant read** → the source
as written. `$store:explain-query` names it in the column scan's element:
`[column-scan var= source= columns= tolerant='<the scan's columns>' when=…]`
(explain reads no list, so it names every column as read absence-tolerant
when a row lacks it). Tests: `vcx/store/store_sql_columns_test.v` (the three
arms over rows that lack columns), `vcx/store/store_sql_shapes_test.v`.

**What still reads every document.** `vcx/store/store_sql_shapes_test.v` is
the census of the statement shapes the facade reads: every production of
the grammar once, and the pairs the decline rules read, on four table shapes —
(E) every row carries every column, (L) one row of each table lacks a column
the statements name, (N) a `products` element nested under another root, (O)
a `col-cache` cap smaller than a table's list — each on a kept store and an
uncached twin. Each cell's class is asserted: `scan` (no document decoded),
`seek` (the documents decoded are the ones the kept list found) or `walk`, and
a walk must be one of these, in the census's words (`<table shape> |
<statement> | <reason>`); any other walk fails the test by name:

```
O | SELECT name FROM products ORDER BY name LIMIT 5 | the list is larger than col-cache allows: the statement reads every document
O | SELECT price FROM products ORDER BY id LIMIT 5 | the list is larger than col-cache allows: the statement reads every document
O | SELECT * FROM products LIMIT 5 | the list is larger than col-cache allows: the statement reads every document
O | SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.cust ORDER BY o.id LIMIT 5 | the list is larger than col-cache allows: the statement reads every document
O | SELECT o.id, c.city FROM orders o JOIN customers c ON c.id = o.cust ORDER BY o.id LIMIT 5 | the list is larger than col-cache allows: the statement reads every document
O | SELECT price FROM products WHERE id = 7 | the list is larger than col-cache allows: the statement reads every document
O | SELECT name FROM products WHERE id = 7 | the list is larger than col-cache allows: the statement reads every document
O | SELECT * FROM products WHERE id = 7 | the list is larger than col-cache allows: the statement reads every document
O | SELECT cust, count(*) AS n FROM orders GROUP BY cust HAVING count(*) > 20 ORDER BY cust | the list is larger than col-cache allows: the statement reads every document
O | SELECT cust, sum(total) AS t FROM orders GROUP BY cust ORDER BY cust | the list is larger than col-cache allows: the statement reads every document
O | SELECT id FROM orders ORDER BY total DESC, id LIMIT 5 OFFSET 3 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 2 WHERE id = 41 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 3 WHERE price > 890 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 4 WHERE id IN (42, 43) | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 5 WHERE price BETWEEN 880 AND 889 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 6 WHERE name IS NULL | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 7 WHERE id > 44 AND id < 46 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 8 WHERE id = 47 OR id = 48 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 9 WHERE NOT id < 60 | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 10 WHERE price = id | the list is larger than col-cache allows: the statement reads every document
O | UPDATE products SET price = 11 WHERE name = 'p30' | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE id = 1 | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE total > 898 | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE id IN (2) | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE id BETWEEN 3 AND 3 | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE total IS NULL | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE id > 3 AND id < 5 | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE id = 5 OR id = 999 | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE NOT id < 300 | the list is larger than col-cache allows: the statement reads every document
O | DELETE FROM orders WHERE total = cust | the list is larger than col-cache allows: the statement reads every document
```

### §6.6a. The column cache: `col-cache=BYTES` (cx-platform-store#93)

A planar query's `//NAME` source whose variable is read only as `$v@name` runs
on the column engine over `[$store:columns S PATH NAMES]` (§6.2). A store opened
with `col-cache=BYTES` (open-opts; a daemon mount's `col-cache=BYTES`) keeps
those columns in memory. **What is built**: at the first column scan that
misses, ONE visit of the store's documents (in their order) builds, for the
statement's `//NAME` sources and for every root element name a flat store shows
(at most 64 tables), every scalar attribute of every element as a typed column,
plus a one-bit mark a row; each list is the rows `[$store:source S "//NAME"]`
answers, in its order, kinds and absences unchanged. A later statement over any
of those tables, whatever columns it reads (or none, `count(*)`), is answered
from the kept list, its columns shared, not copied. **Bounded**: at most BYTES
of column buffers — past it the visit drops the root-name tables first, then the
statement's; a table it did not keep (past BYTES, or a document `//NAME` needs
the evaluator for) is scanned per statement as before, and not visited for
again until the documents change. **Cost**: memory only — the columns (1 to 8
bytes a cell, each distinct string once a 65,536-row chunk), 44 bytes a row (the
row's document: a 64-bit key id, its place in the store's order and its key as
a 32-byte digest, which the seek reads the document by (§6.6,
cx-platform-store#112) — 35.5 MB on a 1,110,000-row table; counted within
BYTES) and the document keys the validity check copies; the visit's own peak is bounded by collecting
every 4,096 documents and renewing the pack and cold-image mappings every 16,384
documents and at its end (§10.1). Nothing is written.

**A write continues the visit** (cx-platform-store#109). The finished visit stands
with what it built — the kept lists, the catalog summary — and the place in the
store's order it read to; the next statement brings it current instead of
visiting again:
- **a put** costs that document's decode and walk at the next statement (about
  10 µs a document on the 1,110,000-document store): its rows join the end of each
  kept table (a tail sealed anew for a read, joined to the sealed chunks at 16,384
  rows), a new attribute is a new column, a new root name of a flat store a new
  table; the summary is walked on a copy, so a statement holding the one before
  reads it unchanged.
- **a delete** of a document the visit read decodes it before it goes (at most
  4,096 wait for the next statement): its rows leave each kept table (a sealed
  65,536-row chunk that holds one is sealed anew without it) and its elements
  leave the summary's counts. When it gave one of a column's first 64 values (the
  values that decide the column's type; the first carriers decide the order of
  tables and columns), those values are taken again from the table's kept list.
  A put deleted before any statement read it costs nothing.
- **a checkpoint** (the cold stack replaced) changes no document: what was kept
  is re-stamped for the new stack, after at most 1,024 pending puts are applied.
- **a refs-set that replaces a live key's root** (a ref advance; cx-platform-store#111)
  changes the document at that key in place, so it drops the kept lists, the summary
  and the standing visit: the next statement visits every document once (the price a
  delete had before #109, 11–32 s at 1,000,000 documents), and the same root set
  again changes nothing.

The visit is made again only when the order changes otherwise (a reload, a swap,
a journal replay), when more than 4,096 deletes or (at a checkpoint)
1,024 puts wait, when a deleted first carrier's table has no whole kept list, or
when an element repeats an attribute name in such a table. Off by default; `$store:status`
names `col-cache=BYTES col-cached-bytes=B col-cached-sources=S` when set. Tests:
`vcx/store/store_col_cache_test.v`.

**The visit at the open: `col-warm=true`** (cx-platform-store#108). A store opened
with `col-warm=true` (open-opts; a daemon mount's `col-warm=true`) makes that one
visit when it opens, before the mount is served, instead of at the first statement
that needs it: the catalog summary the `information_schema` / `pg_catalog`
statements read (cx-platform-store#101) and, with `col-cache=BYTES`, the full
column lists of a flat store's root tables within BYTES. The first catalog
statement and the first `count(*)` of a kept table then make no visit. Without
`col-cache` it reads the summary alone. `cx store-serve` prints one line per such
mount before its listening lines: `col-warm <mount>: <documents> documents,
<tables> tables, <bytes> bytes kept, <ms> ms`. **Cost**: the start waits for the
visit (about the first statement's former wait: 12–13 s on a 1,110,000-document
store, optimized build), and the memory `col-cache` allows is held from the start,
not from the first read. A write no longer makes the next read visit (above). Off by
default (`false` or absent); any other value, or a store the visit cannot read
(remote, columnar, placed), refuses the open by name (`CXER0108`). Tests:
`vcx/store/store_col_cache_test.v` (`test_col_warm_*`).

**The visit and the op lock** (cx-platform-store#108). A Postgres-wire statement
that needs the visit makes it BEFORE it takes its hold of the mount's op lock, and
the visit reads the documents 1,024 to a hold (about 12 ms on that store): another
session's read of a kept table, a statement that reads no table, a get or a put
waits a batch, not the visit. One visit runs at a time for a store; a second
session that needs it waits for the running one and reads what it built. A session
that needs a table the running visit is still building waits for that visit. A
visit ends early when a write changes the documents under it; the statement then
visits inside its own hold, as before the change. **Not covered**: a table the
visit does not keep (over `col-cache`, or not a `//NAME` path) and a mount without
`col-cache` still scan inside the statement's hold, every statement. Tests:
`vcx/store/store_pgwire_bind_run_test.v` (the cold cases).

### §6.7. Labeled visibility — class corpora by projection (cx-private#801 slice 1; RULED: STREAM-1, VIS801 = (a))

One corpus serves principals at different sensitivity levels: each sees the same documents, minus the elements its class may not see. The mechanism is a **pure, content-addressed projection** over a small declared class lattice. It is never per-query element filtering, which would make answers depend on the principal and defeat plan-identity result caching.

**Labels.** A label rides the document as the attribute `cx:vis=<label>` on the element it governs.
- Descendants inherit the nearest labeled ancestor.
- An unlabeled root carries the store's **base** label.
- Labels are canonical content: identity-bearing, tamper-evident and versioned like any other attribute.

**The lattice is store config.** It is declared at open with two options:
- `visibility`: whitespace-separated `<class>=<label>+<label>…` entries;
- `visibility-base`: the base label. It defaults to the bottom class's first label in sorted order.

For example, `visibility="public=public staff=public+staff top=public+staff+secret"`. Class and label names are `[a-z][a-z0-9-]*`.

The open refuses `CXER1147 E_STORE_VIS_LATTICE_INVALID` unless all of these hold:
- the **first** class is the bottom class, the one an unbound principal gets;
- **every** class sees the base label;
- **exactly one** class sees every declared label — the **top** class;
- the class count is at most **16**. That cap is the scoping boundary: per-principal entitlements are per-tenant stores plus command authorization, and a bigger lattice is refused, never degraded.

**Fail-closed both ways:**
- A document write carrying a label the lattice does not declare refuses `CXER1146 E_STORE_VIS_UNDECLARED`. The document is never stored unlabeled. This applies to `put-doc`, `put-doc-stream` and `put-doc-text`.
- A class the lattice does not declare, or any class asked of a store with no lattice, refuses `CXER1148 E_STORE_VIS_CLASS_UNKNOWN`. It never answers an empty view.

**project(doc, class).** A pure function of the document, the class and the lattice. Every element whose effective label the class does not see becomes the bare marker `[cx:redacted vis=<label>]`, its descendants with it.
- The marker carries **nothing** derived from the concealed content: no hash, no size, no count (#801 (2a)).
- An element the class sees projects to itself, so a document with nothing concealed **keeps its own hash** in every class, and only the spines above concealed elements diverge.
- Projection is computation: it rides the computation cache with no new cache machinery.
- The marker is the one serializer-emitted `cx:` element name the data reader reads back (VIS801-2 = (a), amending 820-1a), so a class view survives its own re-parse. Authoring it stays refused: the program reader refuses it in code, and a document write carrying it refuses `cx-err:E210` in any store — a class view is never written back.

**Class corpora** are derived, rebuildable and never authority. Writes always go to the true corpus.
- `[$store:get-doc $s "<hash>@<class>"]` answers the class view of a document.
- `[$store:query $s path {class: "<class>"}]` walks every document **as its projection**. Its tuples name each document by its **class-corpus address** — the projected document's hash, which equals the true hash when nothing is concealed — because a true hash below the class would leak existence.
- `get-doc` resolves a class-corpus address this handle has served exactly like `<hash>@<class>`.
- `[$store:source $s path {class: "<class>"}]` answers the same scan's values, so an aggregate over a class (`$sum`, `$count`) reads only what the class sees.
- Counts and aggregates over a class answer are visibility-consistent **by construction**: a concealed element is a marker, so a path never matches it.
- A class-scoped query runs over a local object-graph store. A remote or columnar pushdown refuses `CXER5012` rather than answering the true corpus.

**Per-class verify.** `[$store:verify $s {class: "<class>"}]` runs the whole-graph integrity pass, then checks every document's class view is **closed**: no element the class cannot see survives outside a bare marker. It answers `[verification valid=true docs=N objects=M class=<c> concealed=K]`.
- `concealed=` counts the markers in the class view: the visible-count rule for an omission.
- `redacted=` keeps its §6.3 meaning: lawfully shredded documents.

**The journal (VIS801 (a)).** Journal reads are top-class only. Lower classes get document-plane history by reference per epoch, and the journal refuses them honestly. A projected journal is a named follow-up.

In slice 1 the class is chosen by the caller of an embedded handle, which already holds the whole store. Slice 2 (cx-private#1939; RULED: STREAM-1) holds a service-tier principal to a class:

**Principal binding.** A daemon mount declares its lattice as `[store … visibility="…" visibility-base="…"]`; an invalid one refuses the mount (`CXER1147`). A grant binds its principal to one class: `[xsp [grants [grant did=… caps=… vis=<class>]]]`.
- The config load refuses a `vis=` that some lattice-declaring mount does not declare, and any `vis=` when no mount declares a lattice (`CXER1148`).
- At attach the session takes its grant's class. With no `vis=`, it takes the **bottom** class (fail-closed). Two classes for one principal, or a class on a lattice-less mount, refuse the attach.
- A request may name a lower class (`class=`). A class above the binding refuses `CXER1149 E_STORE_VIS_ABOVE_BINDING`.
- A top-class session reads the true corpus. The projection is the identity there.

**Reads below the top class** are served at the class or refused, never answered from the true corpus.
- `get` answers a class-corpus address: one this mount served at that class, or a true hash whose class view is itself. Anything else answers `present=false`, exactly like an absent hash, so there is no existence oracle. An erased document answers `present=false` too: its content is gone, and its class address with it.
- `query path=` walks the class projection.
- `list` names class-corpus addresses. `iter` frames each projection under its class address. `aliases` answers each target's class address.
- The journal verbs are top-class only (VIS801 (a)) and refuse `CXER1149`.
- The replication surface is served at the class: `refs` answers a class address's **class root** (the object graph of that document's class view, its links rewritten in-class, decomposed as the mount stores documents; a blob is its own view), `objects-have`/`objects-get` answer only objects of class views this mount served at the class (anything else reads missing, exactly like an absent object), and `log` answers the per-epoch history by class address (`ref@class`): a document epoch names its class address and class root, an alias epoch its target's class address, and an epoch whose document has no class view now (erased, deleted) answers `present=false` with no address. A peer fetching over such a session receives the class corpus only, and the replica verifies as a closed, hash-consistent corpus. The class objects are derived state, dropped at every erase.
- `feed` and the comprehension forms (`query comp=`, `query-fold`, `query-map`) refuse `CXER1149` by name until their class forms land. `objects-put` is a write and is served unchanged.
- Writes, blobs (an opaque document carries only the base label) and the session and admin verbs are served unchanged.

**In-class hash links.** A class view rewrites every content address of a stored structured document that it carries (an attribute value, or a scalar or text item) to that document's class address. The class address is the hash of that document's own class view, with its links rewritten in turn. Each class is then a closed hash world: a true hash below the class never appears in it.
- Content addressing makes the link graph acyclic, because a document's hash covers the addresses it names.
- The true → class mapping is derived state, keyed by class and true hash. It can be rebuilt at any time and is never authority.
- An address of no stored structured document (a blob, an absent hash) is left as it is.
- `get-doc @<class>`, the class `query`/`source` and the per-class `verify` all read views with links rewritten.

### §6.8. The spatial index (cx-platform-store#40)

A selective spatial predicate over a large store is a SEEK, not a scan. A
store opened with `spatial-index="//place/point"` (open-opts; a daemon
mount's `spatial-index=`) keeps, for each declared `PATH`, the coordinates of
every point `PATH` reaches — a [`geo.md §2`](../stdlib/geo.md) `[point]` in
either spelling (`lat=`/`lon=` attributes, or the `[lat …]`/`[lon …]`
children the geo constructors answer) — in a two-dimensional tree. A query
whose path is `PATH` and whose final step carries one of these conjuncts
(alone, as one of several predicates, or inside an `[and …]`):

| Conjunct | Region the index searches |
|---|---|
| `[$geo:within-bbox $_ BBOX]` | the box |
| `[$geo:point-in-polygon $_ POLYGON]` | the polygon's bounding box (`bbox-of-polygon`) |
| `[<= [$geo:distance $_ CENTER UNIT] R]` (or `<`) | the circle's bounding box |

with `BBOX`, `POLYGON` and `CENTER` literal geometries (geo.md §2, either
spelling, no free names), `UNIT` one of geo.md §3.2's length units and `R` a
number literal, visits only the documents holding a point inside the region,
found by descending the tree: O(log n + hits) documents decoded instead of
n. A box with `min-lon` above `max-lon` crosses the antimeridian (geo.md
§2.2) and is searched as its two halves; a circle that reaches a pole
searches every longitude of its latitude band. Two indexed conjuncts — two
spatial ones, or a spatial and a range one (§6.5) — intersect. Any other
shape — `[or …]`, `[not …]`, a geometry that is not a literal, a distance
compared with `>`, `>=` or `=`, another path — is the full scan, unchanged.

**The evaluation reads geo.** The per-document evaluation of §12 activates
the pure geo module under its default name `geo`, as the quoted-query
sandbox does (§6.2), so a geo predicate in a CXPath answers in a store as it
does in memory, indexed or not.

**The index only prunes; it never decides** — as §6.5. Its candidate set
is a SUPERSET of the documents the predicate holds for: a point within a
box is inside the box; a point in a polygon is inside the polygon's
bounding box; a point whose `distance` (Haversine on the sphere of geo.md
§3.2) from the centre is at most `R` is inside the box spanning the angle
`d = R / earth radius` of latitude either side of the centre and
`asin(sin d / cos lat)` of longitude (the spherical cap's exact bounds, on
the same sphere), widened by 1e-9 degrees against rounding.
A point the search finds inside the region is then tested with the
conjunct's own call — `$geo:within-bbox` on the literal box,
`$geo:point-in-polygon` on the literal polygon, or the `distance` comparison
on the literal centre, unit and `R`,
evaluated once per query — through the real evaluator on a `[point [lat …]
[lon …]]` carrying the indexed coordinates (the numbers geo reads off the
stored point), before its document is decoded: a document is a candidate
only when one of its points holds, or the test answers anything but `false`.
So a seek decodes the documents the conjunct holds for, not every document in
its region's box. Every candidate runs the unchanged evaluation (§12) in
insertion order — except a row read from the index (below) — so the relation
is the scan's row for row (**indexed ≡ naive**).

**A plain polygon.** When the literal polygon is plain — `[polygon]` with no
attribute holding exactly one `[ring]`, any `[hole]`s and nothing else, each
ring a list of `[point [lat N] [lon N]]` (no attribute, no other child, each
coordinate one integer or float) — its rings are read once per query, and a
point the search finds is decided on its indexed coordinates by geo's own
point-in-polygon test (geo.md: ray casting that handles holes — as the geo
module computes it, longitude as x and latitude as y, inside the ring and
inside no hole) instead of through the evaluator.
The test's comparisons of latitudes are exact; the longitude where an edge
crosses the point's latitude is computed, so a point within 1e-9 of it
(relative to its magnitude) is left to the evaluator as above. The answer is
the call's answer for every other point, so the candidates and the rows are
unchanged. A polygon of any other form tests every point through the
evaluator.

**A row read from the index.** When the query is `PATH` with one of these
conjuncts as its only predicate (one predicate on the final step, holding one
conjunct; none on an earlier step; no attribute step after it; no visibility
class, §6.7), and a candidate document's only element `PATH` reaches is a
plain point — `[point [lat F] [lon F]]`, no attribute, no other child, each
coordinate one float — the tested `[point [lat …] [lon …]]` IS that element:
the test answering `true` makes it the document's one row, in its place in
insertion order, and the document is not decoded. Any other candidate
document — two points, an attribute, an integer or string coordinate, a test
answering anything but a boolean — is decoded and evaluated as above. A seek is
taken only where pruning cannot change the answer: when every element
`PATH` reaches in the store is a readable point. An element `PATH` reaches
that is not (no numeric `lat` and `lon`) makes the geo call raise its
operand error in the scan, and a pruned document could hide that error, so
the scan answers.

**Derived and rebuildable — never authority**, exactly as §6.5: built from
the documents on the first seek after open and maintained as a fold over the
store's insertion order — documents appended since the last seek fold in
(the tree is rebuilt once the folded tail outgrows the square root of its
size; until then the tail is searched point by point in memory, no document
decoded); a delete or any other change to the order already folded (the
prefix witness) costs a rebuild, never a wrong row. A refs-set that replaces
a live key's root (a ref advance) makes it rebuild at its next seek the same way
(cx-platform-store#117). It lives inside the
store handle; a daemon builds a mount's index server-side and a remote
client's query rides it unchanged.

**`explain-query` reports it.** Given a CXPath string (a rooted path, `/…` or
`//…`; any other string is a SQL SELECT, §6.6), `explain-query` answers without decoding a document
`[query-plan path=PATH [seek index=spatial spec=SPEC candidates=N]]` when a
spatial index answers the query (`index=range` for §6.5, one `[seek]` per
indexed conjunct, `candidates=` the documents the scan will visit), or
`[query-plan path=PATH [scan]]` when none does.


### §6.9. The stored full-text index (cx-platform-store#39)

A store opened with `ft-index=true` (open-opts `{ft-index: true}`; a daemon
mount's `ft-index=true`) keeps an ft Index (`cx-core-code:spec/03-approved/stdlib/ft.md`
§6) over its structured documents, in insertion order, with the default
pipeline (ft.md §2.1, `fields: :auto`). `[$ft:search-store STORE QUERY LIMIT]`
and `[$ft:search-store-with-opts STORE QUERY OPTS]` (bm25 or tf-idf, limit,
offset, min-score, the tokenization keys — ft.md §3.2's options) answer from
it, and answer **exactly** what ft.md §3.3 defines —
`[$ft:search [$ft:index DOCS] QUERY LIMIT]` over DOCS, the store's structured
documents in insertion order (`[$store:iter-docs]`): every query form of
ft.md §2.2, field restriction, the same results, ids, scores, hit counts and
order (**indexed ≡ in-memory**). A search evaluates only the documents its
query's postings admit (ft.md §6), so its work follows the postings of its
terms, not the number of documents. Snippets are `[$ft:snippet]` over a
document read back.

**Maintained, not rebuilt.** A put appends its document to the Index; a
delete — by any path: `delete-doc`, a batch's rollback, a replayed log —
removes it in place (ft.md §6), so later documents keep their places; the
work of each is in proportion to that document. The Index catches up on the
next search. A change to the insertion order that is neither an append nor a
delete (a restore that swaps the store's contents) is detected by the order's
witness — its length and its first and last keys — and rebuilds the Index
from the documents. A refs-set that replaces a live key's root (a ref advance)
changes that document in place: it drops the Index and its files at once, and the
next search rebuilds it from the documents (cx-platform-store#117).

**Compact.** The stored Index is the compact form of an ft Index
(`cx-core-code:spec/03-approved/stdlib/ft.md` §6a, cx-platform-store#63,
#64): one dictionary of terms, each document's slot stream (and each field,
as the run of that stream it equals) as term numbers, and per term the
ascending places of the documents holding it — varint bytes, no record of
strings or maps per document. A phrase is slot adjacency and a proximity a
slot window over the admitted documents' streams, read from those bytes; the
answers are the Index's own (**indexed ≡ in-memory** above). Its size is in
proportion to the tokens it holds: about the corpus's token count in bytes
for the streams plus about one byte per (term, document) for the postings.

**Segments (cx-platform-store#58).** A file-backed, writable store seals its Index
(ft.md §6a Segments) each time 2,048 places have been folded since the last seal:
the segment image goes to `ft/seg-NNNNNNNN.fts` and the sealed places' keys, as
rows of a digest's 32 bytes and the place's 4 (little-endian) sorted by digest, to
`ft/keys-NNNNNNNN.ftk`; both are mapped and read in place (§10.1 Resident memory),
and past 32 segments all are merged into one of each, streamed to their files: the segment by
`ft_compact_merged_segment_to` from the mapped segments, the key tables as one ordered merge of the
sorted tables (a digest in more than one kept from the newest) — the heap holds no image of either. A key's place is the hot
map's, else the newest key table's row for its digest. What the Index keeps on the
collector's heap a document is its record offset and removed flag.

**Persisted.** A file-backed store writes the Index's manifest (ft.md §6a) beside
its refs at each flush (`ft.idx`, with the order's witness; each document's
place is its store key, kept as the digest's 32 bytes for a `sha2-256:` key and
as text otherwise), and an open with
`ft-index=true` reads them back when the witness matches the store's order
and they are the compact form (`ft.idx`'s magic `CXSFT4`: the folded length, the blob keys, the hot keys and
places, the segment and key files in order, then the manifest; an older `ft.idx`
is rebuilt, never read as the old form); otherwise the first search builds it. Like every index here it is **derived
and never authority**: deleting `ft.idx` costs one rebuild, never a document.

**Local and remote alike.** A search on a `cx-store://` handle runs on the
daemon's Index for that mount (the store wire's `ft-search` op, §6.4) and
answers what a local search of the same documents answers. A store without
`ft-index` keeps the per-call build of ft.md §3.3.

### §6.10. Triples and graph across a store (cx-platform-store#41)

`cx-core-code:spec/03-approved/stdlib/graph.md` defines the graph over
CXDM triples `[t s= p= o=]`: `match` (any of `s`, `p`, `o` bound), `join`
(chains of patterns along object = subject) and `reach` (breadth first to a
hop bound). Its store verbs — `[$graph:match-store STORE PATTERN]`,
`[$graph:join-store STORE PATTERNS]`, `[$graph:reach-store STORE FROM EDGE
MAX]` — answer **exactly** what `match`, `join` and `reach` answer over the
store's structured documents in insertion order (`[$store:iter-docs]`):
rows, order and refusals (a malformed pattern, an empty join or a bound
below 1 is `CXER0100`, before any document is read).

**The triple index.** A store opened with `triple-index=true` (open-opts
`{triple-index: true}`; a daemon mount's `triple-index=true`) keeps, for each
subject, predicate and object text, the documents holding a triple with that
text in that position, in insertion order. A pattern visits only the
documents in the intersection of its bound positions' lists; a join's first
hop visits its pattern's documents and each later hop the documents holding a
triple whose subject a previous hop reached and that the hop's pattern can
match; a traversal visits, depth by depth, the documents holding the edges
leaving its frontier. The verb then runs over those candidate documents, in
insertion order. **It only prunes; it never decides**: a pruned document
holds no triple any hop can use, so the relation over the candidates is the
relation over every document, row for row (**indexed ≡ in-memory**). The
work is the candidates' — O(log n + hits) documents for a pattern with a
bound position — not the store's size.

**The graph verbs without decoding.** With each document's lists the index
keeps that document's triples, in document order, as their three texts and
the order of their attributes, when every triple in it is **plain**: an
element `t` with no items and exactly the attributes `s`, `p` and `o`, each an
untyped string (no ascription, no reference, no namespace). `match-store`
over a candidate whose triples are all plain answers them from the index —
the same elements, the same order — without reading the document; a
candidate holding a triple that is not plain is read and matched as above.
The rows are the in-memory verb's either way. `join-store` and `reach-store`
take their candidates' triples the same way — each hop's next subjects and the
final rows from the index for a plain candidate, the document read for any
other — so a chain or a traversal over plain documents reads no document.

**Derived and rebuildable — never authority**, as the name index (§6.5a):
built from the documents on the first call after open, the documents
appended since folded in, a delete or any other change to the folded order
rebuilding it; a refs-set that replaces a live key's root (a ref advance) makes
it rebuild at its next call the same way (cx-platform-store#117). A store without it answers by running the verb over every
document.

**Local and remote alike.** On a `cx-store://` handle the three verbs run on
the daemon, against the mount's own triple index (the store wire's `graph`
op, §6.4; the gRPC edge's `Graph`), and answer what the same verb answers on
the mount locally. A byte-source remote handle (no daemon to run them)
refuses `CXER5012` by name — never the empty answer a client without the
documents would give.

## §7. Subtree object model (the default)

A `subtree` store decomposes each document into a content-addressed Merkle graph
through the universal **ObjectBackend** seam:

- every element → a Node object (own name/attrs; children addressed through a
  B+tree seqtree spine, or **inlined** when ≤ fanout / a small leaf — the
  format-versioned `obj_node_inline` form);
- every scalar/text → a Leaf object, and so is every other node that is not an
  element (a map, an array, a sequence: one object, whatever it holds). A leaf
  is its node's ast_bin, unless ast_bin cannot hold it: ast_bin counts a
  container's children and attributes in 16 bits, so a leaf holding a container
  of more than 65,535 (a map whose list holds 65,536 records or more) is
  stored as its cx text, version 2 of the leaf form, and reads back as that
  text parses (cx-platform-store#35: the count wrapped, so a list of 65,536
  records read back as none under the address of all of them, and `get-doc`
  refused it). A version 1 leaf is ast_bin, as before;
- the document → a root object. A
  document whose prolog and element sequence each hold at most fanout items has
  a **v2 root** that carries both sequences inline, in the `obj_node_inline`
  child form (element hashes, small leaves). That is one object fewer per
  document, the seq-tree spine a one-element sequence cost. The elements stay
  objects of their own, so property 1 holds as before. A v1 root (two seq-tree
  roots) still loads, and GC and diff read both (cx-private#784, write
  amplification).
- A document that is one element, with no prolog, has no root object of its
  own. Its root is that element's node object, the same object the element is
  wherever else it occurs, so property 1 holds for it too. A journal entry and
  its payload are such documents: each costs one object, not two.

Normative properties:

1. **Cross-document subtree dedup** — an identical subtree in two documents is
   stored once.
2. **Version structural sharing** — a new version differing by one field
   re-stores only the objects on the path from the changed node to the root.
3. **Canonical round-trip** — a doc reloaded from the graph re-renders
   (`render_canonical`) to the bytes it was stored as, preserving its content
   hash; a present-but-unreconstructable object is a hard `CXER1120`, never a
   silent miss.
4. **Substrate-independence** — the *same* object hashes arise on `mem` / `file`
   (pack or object-per-key) / `s3` / the object wire (model ⟂
   substrate). This is what makes object-identity transfer (§6.3) work, and it
   holds across the deployment tiers: a document stored embedded and the same
   document stored via the service tier resolve to the same object hashes —
   an embedded client and a server share **one object space**.
5. **Universal integrity** — every object read **self-verifies**
   (`name == hash(bytes)`) on every substrate and over the wire; a corrupt or
   missing object is a hard `CXER1120 E_STORE_INTEGRITY_MISMATCH`, never a
   silent doc drop. (The wire additionally refuses a mismatched `objects-put`
   with `CXER5017` — the server never trusts the label.)
6. **Model is invisible to the API** — the Layer-1 store API and doc identity
   are identical whether a store is `document` or `subtree`; the model is an
   `open`-time / at-rest property (§3), never an API distinction. The
   `document` model is the **degenerate** ObjectBackend — one object per
   document (the whole canonical blob) — so one code path serves both models.

The seam (`{hash → bytes}` sink + per-hash getter) is the single implementation
point: pack files, object-per-key directories, s3 keys, and
the object wire (the XSP store profile's `objects-have`/`objects-get`/
`objects-put`/`refs-set` family, with the gRPC edge at verb parity) are all the
same engine over different transports.

## §8. Columnar encoding (`document` model)

`document+file://…?encoding=parquet` (or `arrow-ipc`, or `document+s3://…`) selects
a **columnar at-rest encoding** — a peer to the subtree model, doc-identity only.
A bare `…?encoding=parquet` without `document+` is a hard error (subtree + columnar
are incompatible). It is a **gated** substrate: it requires the optional Arrow
build; absent it, `open` returns an honest `CXER1100`-class error after the host
capability is checked. The build that carries it is the front door's
`make columnar-cx`: a dev `cx` (`cx-columnar`) compiled with
`-d cxstore_columnar -d cx_arrow_files` against the Apache Arrow pinned from the
same nixpkgs commit as the box's other native libraries, graded by
`make test-columnar-cx` (`tooling/columnar_check.cx`: a parquet and an arrow-ipc
store put, reopen and read back, the file the standard format). The released `cx`
stays Arrow-free — Arrow is a ~60 MB C++ runtime the default tiers never load — so
a program that lands data columnar names `cx-columnar` as its binary
(cx-platform-store#12).

- **Layout (cx-platform-store#26 slice 3; owner decision B = (a)).** A local
  (`file://`) columnar table is a set of **parts** under a **manifest**
  (`<path>.manifest`). A part is one commit's rows: one standard Parquet /
  Arrow-IPC file (`<path>.part-<n>.parquet` / `.arrow`, a table whose columns
  the `vcx/arrow` bridge writes, below) whose reserved `__cx_key` column carries the
  store-key and whose reserved `__cx_doc` column carries the canonical document
  text — the **reconstruction + integrity anchor** (`get-doc` returns it; every
  read re-hashes `__cx_doc` against `__cx_key`, `CXER1120` on a mismatch). Each
  commit also writes a **key index level**: a CXREFS05 refs image (the format of
  the cxpack substrate's refs levels, §10.1) holding the commit's keys → their
  part and row, the aliases it set, the keys and aliases it removed (its
  tombstones) and the erasure records. The levels form a stack read top-down
  through the mapped-image path (never loaded whole); the top levels merge in
  groups (cx-platform-store#26): the group grows down from the top while the next
  level holds no more than the levels above it in the group (10 % slack) and the
  merged level stays under the merge cap (2^18 records), and five or more levels
  merge in one pass, each record copied once, to the image the pairwise merges
  would write one after the other. A record is copied about three times on its
  way to the cap (pairs copied it once per doubling, ~5.5 times at 10,000-record
  commits), a lookup still reads O(log) levels below the cap, and past it each
  level's Bloom filters (§10.1 Refs images) rule the key out of the levels that
  do not hold it. A pair holding a level written before CXREFS05 merges as a pair. The
  manifest records the table's encoding (an open that states another refuses,
  `CXER1120`), lists the part files in order, each with its row count and its
  promoted-column summary, then the levels; it ends in a CRC of its own bytes and
  is replaced by a temp-file rename, so a reader sees the manifest before a commit
  or the one after it. The parts are standard files an outside Parquet / Arrow
  reader opens one by one; a part's rows a later level removes or re-adds are
  dead until `gc`.
- **A part's columns are written straight (cx-platform-store#29).** A commit
  builds a part's columns in place from its documents — `__cx_key`, `__cx_doc`,
  then each promoted column, every cell its field's value coerced to the
  column's type (Schema below), null where the document lacks it — into Arrow
  arrays the Parquet / Arrow-IPC writer reads (`vcx/arrow` table_columns.v), with
  no CXCol table of cells and no data-bin bytes on the way. The file is byte for
  byte the one the data-bin path writes for the same documents: the struct root
  named `cxstore_columnar`, the columns in that order as int64 / float64 / bool /
  utf8, a column nullable exactly when one of its cells is null, one record
  batch per 2^20 rows. The `s3://` object is written the same way.
- **Writes.** A commit writes its documents as a part (a part holds at most 65,536
  rows; a larger commit, such as a conversion, writes several) and its level, then
  renames the manifest: no whole-collection rewrite, and a commit holds its
  own rows, never the collection's. A `put-docs` batch is ONE commit, before the
  call answers. A single-document mutation (put, delete, alias set or remove)
  appends its record to the durable **delta log** (`<path>.cxstore-delta`, the
  `file://` index record format) before the op answers (cx-platform-store#14);
  the log's records are committed as one part once they pass 8,192, at `gc`,
  before a pushdown query reads the parts, when the last handle closes, and when a
  writable open finds a log a run left without a close. A reopen reads the
  manifest, then replays the log over it. A crash before the rename leaves the old
  manifest (and the log, which replays as before); a crash after it leaves a log
  whose records the new part already holds, and its replay changes nothing. A
  writable open removes the part and level files the manifest does not name. The
  lineage (§5.1) seals at every commit, so its acts are a mapped image too. `gc`
  rewrites the live rows into parts of at most 65,536 rows, one part held at a
  time, and drops the dead ones; a read-only handle in another process that was
  open across it reads the manifest it opened, so its reads of the removed parts
  fail (`CXER1120`) until it reopens. A table written in the single-file layout (one
  file at `<path>`, an alias sidecar, the delta log) opens and reads as before; its
  first commit converts it to its first part under a manifest and removes the old
  files.
  The `s3://` arm is the same layout on the object store (cx-platform-store#26): a commit PUTs
  its part and level files as objects `<key>.part-<n>.<ext>` and `<key>.level-<n>`, then the
  manifest as `<key>.manifest` — the commit point there — and removes the objects the new
  manifest no longer names. No commit re-PUTs a row an earlier commit wrote, and an open table
  holds no committed row: an open reads the manifest and the objects it names into a per-open
  local cache (the cold tier is read in place there). Each single-document mutation is a
  commit (the s3 arm has no delta log). A table written as one object (`<key>` with its
  `<key>.cxstore-aliases` sidecar, the earlier layout) opens as a single-file table and converts
  at its first commit, after which the object and sidecar go.
- **Reads.** `get-doc`, `exists` and the alias reads look the key up in the
  levels, newest first; a document read decodes one part's key and document
  columns (the last part decoded stays cached, so a scan in store order decodes
  each part once). The resident memory of an open table is the records since the
  last commit, one decoded part and the manifest's part list (one entry per part):
  no document, key or alias of the committed rows is held, so it does not grow
  with the row count.
- **Schema (the value).** Top-level scalar fields are promoted to typed columns
  (union, nullable); a flat scalar sub-record is **flattened** to `parent.child`
  columns (one level). A field that is nested/irregular/mixed in any doc of a part
  is *not* promoted in that part (it rides losslessly in `__cx_doc`), so a column
  null ⟺ the path is absent and predicate pushdown stays exact. Promoted columns
  are a redundant projection — never the reconstruction source — so the encoding
  is total for any collection.
- **Declared schema.** `?schema=<ref>` pins the columns and validates every put via
  `cx-stdlib/validate`; a non-conforming doc is rejected with
  `CXER1115 E_STORE_SCHEMA_VIOLATION`. Inference is the default when absent.
- **Pushdown (§12).** A `//field` / `//parent/child` projection lowers to a
  column-only scan of each part, skipping the rows a later level removes or
  re-adds (a pushdown first commits the records since the last commit; a
  read-only handle holding some answers by the row scan); other paths fall back to
  row materialization. A column answers only when every part that holds the field
  promoted it exactly. The backend
  reports which path it took (no silent full-scan as pushdown).
- **Identity.** doc-identity universal (a columnar doc has the same store-key as on
  `mem://`); object-identity N/A — `clone`/`push`/`pull` against columnar degrade
  to `migrate`. Introspection reports its own observables (rows, row-groups,
  columns, codec, `columnar-pushdown`), not object_count/dedup.

## §9. Encryption-at-rest

An object substrate opened with `[opts encrypt-key-id=<id>]` seals each object at
rest. It is at-rest only and **invisible to the object graph**: objects are keyed
by the **plaintext** hash, so dedup, structural sharing, and refs are unchanged —
only the bytes on the substrate are ciphertext. Two implementations share one
envelope format and one crypto core: the **EncryptingObjectBackend** (the
object-per-key substrate, where each sealed object is one file) and the generic
**EncryptingWrapper** over the **keyed-object seam** (`put_object_keyed` /
`get_object_raw` — raw caller-keyed bytes with no self-verify), which seals the
pack and s3 substrates without any crypto in the substrate itself.

- **AEAD** = AES-256-CBC-then-HMAC-SHA256 (encrypt-then-MAC) from audited
  primitives; HKDF splits each key into independent enc/mac keys; fresh CSPRNG
  salt + IV per object; the tag (verified in constant time before decrypt) covers
  the object's content hash as additional data, binding ciphertext to address.
- **Envelope.** A per-object data key is wrapped by a tenant key (KEK) through a
  **KMS seam**; the reference provider resolves the KEK from the environment, and
  a production KMS (cloud / vault) implements the same seam. Every envelope
  **records the key-id that wraps its DEK** (a versioned envelope header:
  version byte, key-id, wrapped DEK, sealed payload), so the reader unwraps with
  the envelope's own key-id — not the handle's — and envelopes wrapped under
  different KEKs coexist in one store. That recorded key-id is what makes KEK
  rotation observable and resumable.
- **Sealing substrates.** `file://…` (pack, the default framing),
  `file://…?encoding=object-per-key`, and `s3://…` all seal at
  rest. The content-addressed substrates store envelopes **keyed by the plaintext
  hash** under a **format-versioned at-rest mode**: pack writes version-2
  *keyed* packs (entries carry a caller key and a CRC instead of hash
  self-verification; a v1-era reader refuses a v2 pack rather than misreading
  it), and s3 declares the mode in a marker
  key — end-to-end integrity moves to the AEAD tag plus a post-decrypt
  plaintext-hash check. The refs manifest is hash-only on every substrate and
  rides unencrypted; alias-**name** objects are sealed like any other object.
- **Mode is fixed at creation.** The at-rest mode is store-wide and declared
  durably before any data lands. A mode mismatch is a **hard error** in both
  directions: an encrypted store opened without its `encrypt-key-id` errors
  (never appears empty or corrupt), and `encrypt-key-id` on an existing
  plaintext store errors — encryption cannot be enabled in place on existing
  data (that would produce a mixed-mode store).
- **Fail-closed.** A missing or malformed key is a hard error — never a silent
  ephemeral key (which would make already-written objects unrecoverable). By the
  same principle, requesting `encrypt-key-id` on a substrate that **cannot seal**
  — `mem://` (no at-rest bytes), the document model (no object graph), columnar,
  or a remote byte-source — is a hard `CXER1100`-class error, never a silent
  plaintext write.

### §9.1. KEK rotation (`rotate-kek`)

A compromised or policy-expired KEK is retired **in place** by re-wrapping —
never by rebuilding the store. `[$store:rotate-kek $store <new-key-id>]` (CX
surface) and `cx store-rotate-kek --url <url> --encrypt-key-id <old> --new-key-id
<new>` (operator CLI) walk every at-rest envelope and re-wrap its **wrapped DEK**
from the envelope's recorded key-id to `<new-key-id>`. Because only the small
wrapped DEK changes, the contract is exactly the envelope design's dividend:

- **Payloads untouched.** Object payloads stay sealed by their unchanged DEKs and
  keys stay the plaintext content hashes — no data re-encryption, no address
  churn, dedup and structural sharing preserved bit-for-bit.
- **Atomic per object, resumable.** Each envelope is replaced atomically on its
  substrate (temp-file + rename per object file; one row / one object PUT; the
  pack substrate folds into a single new pack installed by atomic rename —
  at least per-object atomicity everywhere). An interrupted rotation leaves a
  mixed store that **still serves every read** (envelopes carry their key-id);
  re-running the rotation re-wraps only the envelopes not yet under the new
  key-id and reports them as `already-current`.
- **Serves throughout.** Reads and writes on the open handle keep working during
  rotation (ops are serialized per handle as usual); the reference KMS resolves
  any key-id recorded in an envelope from `CX_STORE_KEK_<id>` fail-closed, so a
  store mixing old- and new-wrapped envelopes opens and reads under either
  configured id while **both** env keys are present. After the walk, the handle's
  write key becomes `<new-key-id>` (new objects wrap under the new KEK), and once
  the report shows every object current, the old KEK can be destroyed.
- **Fail-closed.** The new key-id must resolve **before** the first envelope is
  touched. An envelope whose DEK unwraps under **neither** its recorded key nor
  the new key — or whose recorded key-id has no resolvable KEK — is a hard
  `CXER1142 E_STORE_ROTATION_FAILED` naming the object; rotation NEVER skips an
  envelope silently (a skipped object would surface as data loss only after the
  old KEK is destroyed). `rotate-kek` on a plaintext store, a non-sealing
  substrate, or a read-only handle is `CXER1141` / `CXER1110`; on a service-tier
  handle it is `CXER5012` (§6.3).
- **Report.** Returns `[rotation-report objects=N rewrapped=K already-current=M
  subject-keyed=S subject-keys=J from=<old-ids> to=<new-key-id>]` —
  `objects = rewrapped + already-current + subject-keyed` always (the balanced
  account, extended by stream 20), so the operator's destroy-the-old-KEK
  decision reads off one line. `subject-keyed` counts envelopes wrapped under
  a subject key (§9.2) — **out of tenant-rotation scope by design**: their
  wrapping key is the SEK, and re-wrapping them under the tenant KEK would
  defeat crypto-shredding; a destroyed-SEK envelope carries verbatim (the
  shred survives any number of rotations). `subject-keys` counts SEK key
  blobs whose own KEK wrap moved (the custody layer's re-wrap — the same
  rewrap kernel over the key sidecar).
- **Key-ids name key material.** Rotation is a change of **key-id**; re-keying
  the *same* id in place is indistinguishable from corruption and is not a
  rotation (a KMS that rotates material *behind* one id — e.g. cloud KMS
  automatic rotation — is invisible here by design).
- **Future work** (explicitly out of scope): DEK rotation (re-encrypting
  payloads under fresh data keys) and cross-KMS migration (re-wrapping from one
  KMS provider into another) — both compose on the same recorded-key-id
  envelope this section pins.

### §9.2. Subject keys (SEK) — crypto-shredding (stream 20)

The destroyable middle tier of the three-tier hierarchy **KEK (tenant,
rotatable) → SEK (per subject, destroyable) → DEK (per payload)**
([`erasure_compliance.md`](store/erasure_compliance.md) §2,
rulings L181/L183; the keying-backend refactor audit M32 named):

- **A SEK is an ordinary named KMS key** whose id carries the reserved prefix
  `sek/` — `sek/<tenant>/<subject-token>`, the token an opaque 128-bit CSPRNG
  value (never the subject id, never derivable from it: the key **namespace**
  must not be a subject oracle). The shipped v2 envelope carries a SEK id in
  its recorded key-id field unchanged; reads stay key-blind.
- **Write path.** A doc whose root carries the reserved `subject=` attribute
  (with its mandatory `nonce=` — [`journal.md`](journal.md) §2.11; refusal
  `CXER4619`) is stored **WHOLE**: one sealed object holding the strict
  canonical bytes, never the decomposed subtree graph — structural sharing
  must never cross the shred boundary (a shared subtree under one subject's
  SEK would strand unrelated docs at shred, or leak subject bytes under the
  tenant key in the reverse insertion order). Dedup is correctly lost only
  for nonced records. The whole-doc object **self-identifies**: its object
  key IS the doc hash (same canonical bytes both ways) — no per-doc metadata,
  no manifest format change; the Tier-1 address is unmoved (address parity).
- **Custody, fail-closed (`CXER1144 E_STORE_SUBJECT_UNSUPPORTED`):** a
  plaintext store, a remote/wire handle, or a substrate with no key custody
  REFUSES a subject declaration it could never shred — never a warning, never
  a plaintext fallback. (Erasure over the wire — replicas included — is the
  stream-4/9 joint surface.) The reference provider persists SEKs as
  KEK-wrapped blobs in the store-root `keys/` sidecar (the same operator
  boundary the env KEKs live in), with the subject→key mapping beside them —
  OUT of the store's data plane; a production KMS holds subject keys
  host-independently through the same seam.
- **Destruction** is the provider's key-removal primitive; afterwards every
  envelope wrapped under that SEK fails closed with the **typed
  `unavailable` discrimination** (absent key — destroyed, misconfigured, or
  provider outage: one observable at the unwrap site, deliberately ambiguous
  without the journaled erasure record) — never conflated with an
  authentication failure (key present, bytes tampered). Classifying an
  absence as **lawful erasure** requires the attributed shred-request record
  (audit M33), never key absence alone.
- **Rotation interaction:** §9.1's balanced report — SEK-wrapped envelopes
  never move at tenant rotation; the SEK blobs re-wrap.
- **The shred walk (stream 20 W4 — the store half of the journal's
  `erase-subject` command, [`journal.md`](journal.md) §3.3):** per store, the
  walk resolves the subject's SEK **without minting**, enumerates the
  whole-doc set by recorded wrapping key-id (plus live seal-override routing
  for staged docs), tombstones each doc through the ONE §7b.1 funnel (T+E —
  attribution survives; the tombstone is the ruled `[erased … at= authority=
  actor= shred-request=]` shape, and it never names the subject),
  **destroys the SEK + removes the subject mapping**
  (post-shred the substrate names the subject only from the journaled
  record), sweeps the derived surfaces (`computation/` cache entries whose
  record references the scope — record + result docs erased, alias dropped;
  materialization **checkpoints** erased — derived-state posture, loss = full
  replay; `[live-materialization]` registration markers untouched), purges
  the **in-process plaintext** (the object sink's staged copies and the
  demand-paged read cache), and purges the **durable envelope residue** —
  pack: survivors fold into one compacted keyed pack (the rotation shape);
  cxobj: per-file unlink; s3: keyed DELETE. The residue
  purge exists for **restart-safe supersede**: a doc re-landed at the same
  address must never content-dedup against a stale envelope sealed under the
  destroyed key. Each store's copies seal under that store's OWN sidecar SEK,
  so the walk destroys each store's key.
- **Read classification (`CXER1145 E_STORE_SHREDDED`, audit M29):** a
  whole-doc object that fails to open under an ABSENT `sek/` key classifies
  from EVIDENCE — covered by a journaled erase record (the `cx:erasure`
  entry pointers live beside the docs) → the typed shredded finding naming
  the `request=`; uncovered → the fail-closed unavailable (outage,
  misconfiguration, or unlawful destruction — never reported as lawful
  erasure). Never guessed from key absence alone.
- **Whole-store transfer:** `clone`/`migrate` carry BOTH subject custody
  (the destination mints its OWN SEK per subject and the copies seal under
  it; a plaintext destination refuses `CXER1144` — never a silent plaintext
  landing) and the **erased-map** (the attributed `[erased …]` tombstones
  ride the copy — E records at the destination; a columnar destination
  refuses, it persists no tombstones). `push` refuses subject-keyed sources
  (`CXER1144` — custody does not ride the wire verbs; the stream-4/9 joint
  surface).

## §10. Storage layout, encoding, compression

### §10.1. Filesystem-style backends
```
{store_root}/
├── store.cxd               (Store metadata; readable CX)
├── aliases.cxd             (mutable name→hash alias map; §6.2)
├── <object/pack files>     (subtree: sharded object-per-key or pack segments)
```
Sharded object-per-key uses the 2-char hash prefix (git/Dir style); the pack
encoding stores segments + an incremental manifest (refs watermark). Both are the
same object graph (§7), re-packed.

**The pack encoding's active log** (cx-platform-store#11):
- A flush appends its delta to one log, `.cxpack-active`, and fsyncs it. The
  receipt still implies the bytes are on media. A flush creates no file.
- The log owns its blocks ahead of its end (cx-platform-store#17): on macOS an append that
  comes within half a reservation of what the file owns reserves the next one (`F_PREALLOCATE`,
  the file's size unchanged; 64 KiB, then as much as the log holds, at most 2 MiB), so a commit's
  device flush makes no block allocation durable. The seal job makes the next log already owning
  blocks for what the sealed log held and as much again (at most 2 MiB more), off the commit path,
  flushed with its header: in a steady burst no commit reserves. On box-2 an append and
  `F_BARRIERFSYNC` took p50 172-192 us into owned blocks and 212-466 us into a growing file. The
  log's bytes, its format and its torn-tail cut are as before; elsewhere the append allocates as
  it writes.
- At `background` on macOS the log's space is also written ahead of its end (cx-platform-store#213).
  A write into space never written before waits for an `F_FULLFSYNC` running beside it, reserved or
  not; a write into space written before does not (600 B every 90 us beside a flush every 10 ms:
  25.4 us against 1.4 us, box-p). The background flusher, before its flush and off the op-lock, writes
  zeros past the log's end: as much as the log holds, 64 KiB to 2 MiB, when less than half of that
  is left. Commits then write over the zeros at the log's end. No append enters a range while it is
  being zeroed. The file may be longer than its records: the log ends at its first record that fails
  its check, and zeros fail it. A writable open and a close cut the zeros off in place; a read-only
  open leaves them. What a commit is at `background`, and what its flush covers, are unchanged.
- An append into that space that lies in one 4,096-byte block of the file goes through a shared map of
  it, not a write call (600 B every 10 us beside the flush: 0.2 us against 2.0 to 2.7 us, box-2). The
  map and the page cache are the same pages, so a kill loses no acknowledged append and every reader
  sees it. A page can be written out while an append is half copied, so the append's first 8 bytes, its
  first record's two lengths, are stored last. The flusher hands the mapped bytes over (`msync`) before
  its flush, and a commit that makes its own flush, a rotation and a close do so first. A commit at
  `barrier` or `full` is a write call. `CX_STORE_213_A=0`: every append is.
- The log's objects are answered from memory until the log seals. It seals at
  16384 objects or 8 MiB, into one ordinary segment pack, and then empties.
- So a segment is written once per thousands of objects, not once per mutation.
- Segments fold by size tier, and no fold writes a segment past 262,144 objects
  (cx-platform-store#16). A fold maps both sources and holds the merged image,
  so an uncapped fold of a long-lived store grew as large as its whole history.
  Past the cap segments stay separate, each held open and probed through its
  filter. A put's dedup probe asks every held segment, so it reads the key's
  digest words once and each segment's filter mixes them under its own seed.
  A segment's fingerprints are CRC-checked block by block before they are read:
  the probe's three blocks each time until the segment's whole fingerprint range
  has been checked once, and directly after that. A block that fails its CRC
  rules nothing out, so the index decides (cx-platform-store#17;
  `pack_probe_words_test.v`).
  A segment's footer index is sorted by key, and a content address is uniform,
  so a lookup that passes the filter guesses where the key falls between the
  bounds it has narrowed to, by the keys' leading eight bytes: about four
  records read, not log2 of the count. After four guesses a bisection takes
  over, so a key set that is not uniform, such as named or keyed entries, costs
  at most four reads more than a bisection (`pack_index_find_test.v`).
- Every CRC the store writes or checks (a segment's footer blocks, a refs
  level's or lineage segment's image blocks and trailer, a log record) is
  CRC-32 (IEEE 802.3; "123456789" checks to 0xCBF43926), computed eight bytes
  a step: with the ARMv8 CRC32 instructions where the build targets them, and
  with a slicing-by-8 table elsewhere. A bulk load's checkpoints seal their
  images block by block, and a byte-at-a-time table was their largest single
  cost (cx-platform-store#17; `crc32_ieee_test.v`). Only segments that can still fold count toward the 16-segment
  compaction backstop.
  Before this, a loader doing put-doc, set-alias and a journal append per record
  left three packs per record. The tier fold could not keep up, and the load rate
  fell with N: 10 000 records left 18 397 files.
- Open replays the log's longest valid prefix and cuts a torn tail. A torn tail is
  the append that never returned.
- A record that fails its check with whole records after it is damage to committed records, and the
  open refuses, unless the bad span shows a write the device never took: a whole zero 4,096-byte
  block of the file, or zeros from the bad record's start to the end of its block (a block left at
  its older durable form), or an append through the map that never finished. Then the tail is cut from
  the bad record, its bytes kept in `<log>.cut-<generation>-<offset>` and named on stderr
  (cx-platform-store#177, #214).
- An append through the map never finished when its first record's two lengths are both zero and the rest
  of its block holds only what that append can leave: its own later records, then zeros, or the append
  ends where the block does. Zeroed lengths are damage, and the open refuses, when they lie across a
  block's edge, when a record after them runs on into the next block, or when bytes follow a refs or
  lineage record after them (cx-platform-store#213).
- The limit: other zeroed lengths read the same as an unfinished append, whether a power loss made them
  or not. They are those of a committed record in the log's last block, or in a block whose last record
  ends on its edge. The log is cut there, with the bytes cut kept and named on stderr.
- Zeros that the record itself has there are no such sign. Within 3 bytes of the block's end every
  record is zero, and the open refuses. From 4 to 7 bytes a refs record is (its key length is 0), and
  the open refuses when the record, read with its lengths as they stand, ends where whole records resume.
- The cost: a write that the device acknowledged and then lost, in a partly filled block, reads the
  same as an unfinished flush. Its records are cut, and only the kept bytes and the stderr line tell of it.
- The cut is durable step by step, at `full` whatever the store's level: the kept bytes are flushed,
  then the new log is, then it takes the log's name, then the directory is flushed. A power loss between
  two of them leaves the old log or the new one, whole (cx-platform-store#215). A step that fails, or a
  file that comes out short (a full disk), refuses the open; the log is left as it was until its rename.
- A kept file is never written over with another cut's bytes. A second unfinished flush at the same
  offset of the same generation is kept in `<log>.cut-<generation>-<offset>-2`, the next in `-3`, and
  stderr names the file (cx-platform-store#216).
- A crash between a seal and the log's reset leaves each sealed object in both
  places. Content addressing dedups them.
- Compaction folds the log's objects into `store.cxpack` with the rest, and the
  log empties.

**The active log is the write-ahead log** (cx-platform-store#17; RULED: STREAM-1):
- A flush appends its objects AND the manifest lines that name them to the log,
  in ONE append under ONE fsync. The lines ride in a record with an empty key.
  Before this a put fsynced the log and then the manifest: two device flushes
  per put against SQLite's one (the measured comparison), the whole of a single writer's gap to it.
- The log's header carries a generation (`CXPKLOG2` + 8 bytes), new at every
  reset. A binary that reads only the v1 log refuses a v2 log by its magic, and
  so never opens a store while missing the lines the log holds.
- The manifest receives the lines when the log seals, followed by a
  `W <generation> <n>` line: the first n line records of that log are in the
  manifest. A checkpoint that rewrites the manifest writes the same line,
  because its image already holds them.
- Open applies the manifest, then the log's line records past the `W` line that
  names the log. A crash between a seal's manifest append and the log's reset
  therefore applies nothing twice. A torn manifest tail under an intact log
  is the old torn-tail discard, and the log's records replay over it. Those
  records are whole and CRC-framed, and replaying them yields the same state.
- No whole line can outlive its objects, because they are the same write and
  the log replays only its valid prefix.
- A v1 log (objects only, lines in the manifest) still opens, and later flushes
  append line records to it.

**The active log carries the lineage acts** (cx-platform-store#25; RULED: ST25-3):
- A commit's lineage acts (FL-1, xsp_store_profile.md §5.2) ride its log append: one record whose
  key is the single byte `L` holds the commit's refs lines and its act records (a u32 length, the
  refs lines in that many bytes, then the acts; both in the packed byte form below, the acts in
  the sidecar's record form), after its object records, in the SAME append and under the same
  device flush. One record has one CRC, so a torn tail loses a commit's refs lines and its acts
  together, never one without the other. A put is then one write and one flush. Before this a put also appended
  its act to the lineage sidecar, a second `write()` a put (about 28 µs of a single writer's put
  at `full`).
- The sidecar receives a log's acts when the log seals: the seal appends the act records the
  sidecar lacks, then a `W <generation> <n>` record (the first n lineage records of that log are
  in the sidecar), synced with a plain `fsync` before the seal's last `full` flush. A sidecar
  rewrite (a seed, a compaction, a lineage seal at a refs checkpoint) holds every act so far, so
  it writes the same record for the active log.
- Open loads the sidecar, then the lineage records of the sealing log and of the active log past
  the `W` record naming each, and verifies them as one sequence, as it verified the sidecar alone.
  A crash between a seal's sidecar append and the log's reset therefore applies no act twice, and
  a seal an open finishes appends its acts only when the sidecar does not already end with that
  log's `W` record.
- An act and the state it records are one write on this substrate, so a crash can no longer leave
  acts the state lacks, nor the reverse.
- The log is `CXPKLOG4`: a `CXPKLOG3` log and a lineage record. A `CXPKLOG3` log still opens, and
  its commits append their acts to the sidecar as before, until the next reset writes a
  `CXPKLOG4` log. A binary that knows only `CXPKLOG3` refuses a `CXPKLOG4` log by its magic.

**The active log carries the journal's runs** (cx-platform-store#151; RULED: JRNRUN-1):
- A journal append on the run lane ([`journal.md`](journal.md) §9) writes no document: its
  entry is one frame of a run, and a commit's frames go to the log as ONE run record (key `J`)
  in the commit's flush, under the commit's one device flush at its `durability`. A commit
  whose only write is its run record still flushes.
- A log that holds run records is `CXPKLOG6`. Older logs still open; a binary that does not
  know `CXPKLOG6` refuses it by its magic. Open replays the run records of the log's valid
  prefix into the store's run directory, in log order (a later run wins an overlapping `seq`).
- A seal of the log's runs into run objects is due at 1 MiB of them once the store has sealed any, and
  at 8 MiB, the log's own rotation size, before that (cx-platform-store#212): a seal costs a short run
  about 0.45 MB of peak and saves it nothing. A log of 2,048 or more runs is due at 1 MiB in any case.
  A log that comes due with many seals' worth seals 1 MiB at a time in the background, then rotates.
- A store's backend keeps runs only once its seal turns the log's run records into run
  objects; until then a `file://` journal appends in the classic form. `mem://` keeps them in
  memory.
- **Under steady appends the run seal stays off the appending thread** (cx-platform-store#197
  P5; `CX_STORE_197_P5=0` is the form before). A background job seals a prefix of the log's
  run records. When a job is installed and the log is due to rotate, the rest the job did not
  take decides what happens. A rest under one seal bound, and at least 1 MiB (the larger of
  the two, `jrun_rest_bound`), seals on that flush, and the log rotates. A larger rest goes to the next job, which starts at once, and the log does not
  rotate yet. A log rotates only when it holds no unsealed run record. Past **128 MiB of
  unsealed run records** (`jrun_steady_cap`) the appending thread seals all of them, and the
  log rotates. So a log under steady appends holds at most 128 MiB of unsealed run records.
- **The store's last close** adopts a finished job and does not wait for a running one: that
  job's records stay in the log. The close seals the log's unsealed runs itself only when they
  are **4 MiB or less** (`jrun_close_rest_cap`), and only where it sealed before (the log holds
  at least one seal bound of sealed runs' records, and more of them than unsealed). A larger
  rest stays in the log. No flushed record depends on the seal: the next open reads the log's
  run records as it reads a log after a kill, and seals them in the background.
- **An open store drains that rest while it is used.** A journal's open starts a job on the
  log's unsealed runs. A finished job is adopted by the next write's flush, or at the end of
  any op where the adopting commit syncs nothing on the op's thread (`durability: background`
  or `none`), and the next job starts then. **A store left wholly idle drains no further until
  its next op**: one finished job waits, holding at most one seal bound.
- The lane is the default. `CX_JRN_RUN=0` in the environment switches it off for one release:
  appends take the classic form and runs already written stay readable.

**The active log seals off the commit path** (cx-private#784, lever (2)). A full log used to
seal on the group-commit leader under the op-lock: its refs lines appended to the manifest, its
objects written as a segment, both flushed `full`, and the log reset. That put several MB
through the device's cache on one writer's commit, a 30-80 ms stall every ~3,300 W=1 appends,
with every other writer queued behind the lock. It now seals as RocksDB switches a memtable:
- The leader only rotates. The full log is renamed to `.cxpack-sealing`, and a fresh log takes
  the commits that follow. The fresh log is `.cxpack-spare`, the log the previous seal's worker
  wrote with its header flushed `full`, renamed into place, so the rotation makes no device flush;
  with no spare, or with a batch's flush still owed, the rotation creates and flushes it itself
  (cx-platform-store#60). An open never reads a spare, and a close removes it. The sealing log's objects stay readable from it, and they count as
  durable, because they are.
- A worker writes the sealing log's objects as the segment reserved for them.
  It then appends the log's refs lines the manifest lacks, with their `W <gen> <n>` line, to the
  manifest, flushed `full`.
- The next flush adopts the seal under the lock. The segment is renamed into place and the
  sealing log is removed.
- At most one seal is in flight. A log that fills again first waits for it. No checkpoint starts
  while a seal is in flight, because its manifest rewrite would race the worker's append. A due
  checkpoint waits for a later flush, and once the refs delta reaches twice the floor it waits
  the seal out. Close, compaction, a checkpoint, an explicit seal, key rotation and shred wait
  for the seal first.
- A kill at any point leaves the sealing log on disk until the adoption removes it. An open
  replays it before the active log, each past the manifest's `W` line for its own generation,
  and finishes the seal before the store takes writes. A kill after the segment's rename and
  before the log's removal leaves its objects in both places, and content addressing dedups
  them (`store_seal_bg_test.v`).
- The rotation happens in the flush whose batch filled the log, after that batch's append. The
  group-commit leader flushes a batch off the op-lock, so the batch's flush is still owed when
  the rotation closes the log. The rotation syncs the rotated log to the drive (a plain
  `fsync`) and creates the fresh log's header without flushing it, and the leader then flushes
  the fresh log `full` off the lock. That one device flush drains the rotated batch with the
  header, so the batch is on media before it is acknowledged, and the rotation holds the lock
  for no device flush. (Until cx-private#784's W=64 work the leader found no descriptor to
  flush once the rotation had closed the log, and acknowledged that batch before its bytes left
  the page cache: a power loss before the seal job's own flush could lose it.) A direct flush
  flushes the fresh header `full` itself, as before.
- `CX_STORE_SEAL_SYNC=1` seals on the commit path, as before, for A/B rows.

**A refs checkpoint is written off the commit path** (cx-private#784 S2b and W1). When a
group-commit leader's flush makes a checkpoint due, only its freeze runs under the op-lock: the
hot tier and the lineage tail are encoded as in-memory images and become the top of the stack
that reads use. A background job writes the images, the manifest temp and the sidecar temp, and
a later flush adopts them by renaming, as a seal is adopted. A reopen while the job is in flight
reads the manifest from before the checkpoint, and the log.
- A store's first checkpoint, before it has any image, is a background job too. Its job writes
  the base. (It used to be written on the leader under the op-lock: a 25-30 ms stall of every
  writer, early in a store's life.)
- The leader freezes the checkpoint after its batch's log append, still under the op-lock, while
  that batch's log fsync already runs on another thread. The freeze's encoding, ~5 ms for a
  4,096-row hot tier on box-2, overlaps the device flush instead of delaying it.
- A replication group's apply on a voter (distributed_store.md §5.2) checkpoints the same way:
  the freeze runs at the end of the apply's batch and the images are written off it. Written
  synchronously, a checkpoint held every voter's apply for 30-80 ms every ~2,600 refs, and every
  append committed meanwhile waited (cx-platform-store#18 T-2).
- On such a leader a checkpoint, never a compaction, clears the refs records an open would
  replay. A flush whose store has written more than twice its live refs plus 64 refs records
  since its last rewrite (a compaction or a checkpoint) checkpoints, off the commit path, as a
  flush whose delta passed the floor does. The compaction rewrites the whole pack: on a voter
  holding ~1,200 live refs it took 31-68 ms of one apply on box-2, every voter at the same log
  index, and every group on the daemon waited for it (the p99 of the commit-latency row,
  cx-platform-store#18). It runs only for the 16-segment backstop or `gc`, and such a
  store's unreachable objects wait for one of them. Any other flush compacts at that count, as
  before.
- Any other direct flush (no group-commit leader) and `CX_STORE_CKPT_SYNC=1` checkpoint
  synchronously, as before.

**The stack filter** (cx-platform-store#26; owner decisions 107 (a) and 112 (a)). Levels that
reached the merge cap never merge again, so the stack keeps one more of them per cap of history,
and a lookup of a key no level holds paid one probe per capped level (79 levels at 10,000,000
rows). A store keeps one Bloom filter over all of its capped levels: their doc keys, alias names
and removals, in the refs images' blocked form (10 bits a key, 7 probes, one 64-byte block a
probe). The lineage sidecar keeps one over its capped segments' stream keys. A level or segment
is capped when it holds at least half the merge cap's records.
- A lookup reads the hot tier, then the levels the filter does not cover top-down with their own
  filters, as before. It probes the stack filter once. If the filter rules the key out, no
  covered level holds it or removes it, and the lookup answers from what it has read. Otherwise
  it reads the covered levels top-down with their own filters, as before. The filter never rules
  out a key a covered level holds or removes. Bits are only ever added: when a merge or fold
  drops a key, the filter keeps it until the next rebuild.
- Sizing: the filter is sized for twice the capped records at its last build. When its keys pass
  that, a background job builds one twice the size from the capped levels' keys, so each key is
  reinserted O(log N) times.
- Memory: the filter's words are its only lasting cost, and they count once: they are held
  outside the collector's heap, in zeroed pages of their own that go back to the system when the
  last holder lets go (the filter until a doubling build's adopt replaces it or the store's last
  handle closes, and a background image write until it has encoded them; an allocator's freed
  block would stay resident for reuse), because a collector's goal is its live set and as
  much again, so words on its heap raised the process's memory by twice their size
  (cx-platform-store#26: 67 MB of words at 10,000,000 rows). Setting a capped level's keys, or
  rebuilding from the levels, reads each level through a mapping of its own that is released when
  the walk ends, and hashes each key where it lies, so the walk keeps neither the level's pages
  resident nor a copy of its keys. The image is written a few CRC blocks at a time, never as a
  copy of the words (cx-platform-store#26: peak RSS bounded by the batch size, not N).
  A level, or a lineage segment, that the stack keeps across a commit stays mapped for the rest
  of the store's life, and its mapping keeps every page a lookup touches, so the resident set
  would grow with the levels' age and count. Each adopt (each commit's batch) therefore renews
  the mapping of every level and segment the new stack keeps — past the merge cap a key the
  stack filter cannot rule out probes every capped level's own filter, so renewing only once a
  second kept every capped level's filter blocks resident, a set that grows with the level
  count (cx-platform-store#26: 28-98 MB at 10,000,000 rows) — once the pages the kept images'
  reads touched since their last renewal reach 8 MB (the distinct 16 KB pages each image's
  reads touched, a page counted once until the renewal; the refs levels and the lineage segments
  each have the budget). Under it the adopt
  leaves them mapped as they are: a batch reads a few pages of most levels, and remapping every
  kept level at every commit, with the next batch faulting the pages back, was the committing
  thread's cost at 10,000,000 rows (cx-platform-store#26). What stays resident is what the
  reads since the last renewal touched, bounded by the budget: the image is
  mapped afresh over the same addresses, so a reader reads the same bytes throughout, the
  blocks' CRC state stays, and only the pages read after the renewal are resident again.
  A renewal maps from a descriptor the image opens at its first renewal and holds until it
  closes, so a commit does not open each kept image by its path (cx-platform-store#26: 47 `open`
  of the committing thread's 900 samples in the store at 10,000,000 rows); a process holds at
  most a quarter of its descriptor limit of them (RLIMIT_NOFILE; 64 at least, 4,096 at most), and
  an image past that opens, maps and closes at each renewal.
  Windows keeps a view for the image's life.
- On disk (the store's one format change for this filter): `.cxpack-refs-sfilt-<n>` and
  `.cxpack-lin-sfilt-<n>` (for a columnar table, `<path>.keys-sfilt-<n>` and
  `<path>.lin-sfilt-<n>`). The image is the magic `CXSFLT01`, then the bit count, the key count
  and the capacity; the digest of the ordered list of capped image names it covers; the words,
  with a CRC-32 per 4 KiB block and a trailer CRC, checked on first touch like a refs image.
- The background job writes the image after each rebuild, and again when the levels capped since
  the last write pass a quarter of those it covers. A clean close writes it too, so total writes
  stay linear in N. At open, the filter is used when its digest names a prefix of the manifest's
  capped levels, and the open inserts the keys of the capped levels after that prefix. An image
  that is missing, of another magic, fails a CRC, or names a list that is not a prefix is
  derived, never authority: the open rebuilds the filter from the levels.
- The manifest (`CXREFS v3`) and the sidecar are unchanged. A binary that predates the image
  ignores it; `gc` keeps the newest image and removes the ones it supersedes.
- Several writers on one store: all writable handles of a root in one process share one live
  store (the #628 rule), so they share one filter. A level that caps does so under the
  op-lock, when a merge is adopted, and its keys are set in the filter (an atomic OR per word)
  before the merged stack is published to readers. A lookup reads the stack and the filter, with
  the names it covers, as one snapshot; bits are only added, so a reader on an older snapshot
  stays correct. A rebuild job builds from a snapshot; when it is adopted under the op-lock, it
  first inserts every level capped since that snapshot, then swaps. Across processes a second
  writable open is still refused `CXER1143`; a read-only open uses an image whose digest names a
  prefix of its manifest's capped levels, inserts the rest in memory, and never writes. Each
  voter of a replication group is its own root with its own filter.

**Digests are stored as 32 bytes, not as 73 characters of text** (cx-private#784, write
amplification). A sha2-256 address is `sha2-256:` and 64 hex digits, 73 bytes of text for a
32-byte digest. A journal append wrote a dozen of them: three in the entry's envelope, more in
its refs lines and its lineage acts. They were the largest single part of the 2.3 KB the store
wrote per append of a 60-byte body. The cxpack substrate now stores them as their 32 bytes in
four places. The binary form is only how the bytes are stored. Canonical bytes, addresses and
hashes do not change, and a read returns exactly the bytes that were written.

- **The packed byte form.** Pack payloads and the active log's refs records use it. The byte
  `0xFE`, which never occurs in UTF-8 text, starts one of three escapes:
  - `FE 00` is one literal `0xFE` byte;
  - `FE 01` and 32 bytes stand for `sha2-256:` and the 64 lowercase hex digits of those bytes;
  - `FE 02` and 32 bytes stand for the 64 lowercase hex digits alone (a root or an alias-name
    digest in a refs line).

  Every other byte stands for itself. Any other byte after `FE`, or an escape cut short, makes
  the record malformed, and the read fails closed. The writer packs each address and each run
  of 64 lowercase hex digits, left to right. When packing does not make the bytes shorter, it
  stores them as they are.
- **Pack entries: pack format version 3.** Entry flag bit 3 marks a packed payload. `doc_hash`
  still names the unpacked canonical bytes, and a read checks it after unpacking. The entry CRC
  covers the stored bytes. Every unkeyed pack this engine writes is version 3. Keyed packs
  (version 2) hold ciphertext, which has no digest text, and are never packed. A binary that
  reads only versions 1 and 2 refuses a version 3 pack by its version field.
- **The active log: `CXPKLOG3`.** A refs record holds its lines in the packed form. Object
  records are as in `CXPKLOG2`. A `CXPKLOG2` log still opens, and refs records appended to it
  stay text until the next reset writes a `CXPKLOG3` log. A binary that knows only `CXPKLOG2`
  refuses a `CXPKLOG3` log by its magic.
- **Refs images: `CXREFS05`.** A doc key, a removed-doc key, an erased hash or an alias value
  that is a sha2-256 address is stored as its 32 bytes, and its u16 length field reads `0xFFFF`.
  Other keys and values stay text. The sorted indexes keep the text order of the keys: a lookup
  compares a stored digest as the address it stands for. Alias names stay text, because prefix
  scans read them. `CXREFS03` and `CXREFS04` images still open. Two `CXREFS05` levels merge
  by bytes: each surviving record's key and value fields are copied as stored, and the two
  sorted indexes are merge-joined, so no key is rendered as text, searched for in the other
  level, or sorted again. The merged image is the record-by-record merge's, byte for byte
  (cx-platform-store#17; `store_refs_merge_test.v`). A pair with an older level merges record
  by record and still writes each stored digest as its 32 bytes, never through its text
  (`store_cold_merge_digest_test.v`). Every merge streams its image to the file it lands as,
  holding a chunk of it rather than the whole (#17's background merge; since
  cx-platform-store#26 also a columnar commit's level merge and a lineage seal's segment
  merge), and its join tables are sized once for what they hold, so a merge's garbage on the
  collector's heap stays a small multiple of the merged image, not the image built whole,
  copied out and rehashed per record (`store_columnar_test.v`).
  A `CXREFS05` image written since cx-platform-store#26 carries a **filter block** between its
  header and its first record: the tag `CXFILT01` and the offsets of two Bloom filters, one over
  its doc keys and one over its alias names (a u64 bit count, then the words; 10 bits a key,
  7 probes, about 1 % false positives). A filter written since cx-platform-store#17 is in the
  **blocked form**: the bit count's top bit is set, the count below it is a multiple of 512, and
  every probe of a key falls in the one 512-bit block the high half of its hash picks, so a probe
  of a level reads one 64-byte block of its filter. A filter without that bit (a multiple of 64,
  written before) is probed across its whole length, as it was. A doc key that is a sha2-256 address is
  hashed as its 32-byte digest, however the image stores it. A filter never rules out a key its
  level holds. The open reads only the tag and the offsets, in the header block; a filter's
  blocks are read and checked when a probe first reaches them. An image without the block
  opens as before and answers every lookup by search.
- **Lineage images: `CXLIN004`.** An act's hash that is a sha2-256 address is stored as its 32
  bytes, and its u32 length field reads `0xFFFFFFFF` (`CXLIN002`); each act carries its position
  on its plane's stream (`CXLIN003`, cx-platform-store#27). A `CXLIN004` image's header has a
  fifth u64, the offset of a Bloom filter over its stream keys, written after the head index in
  the refs images' form (a u64 bit count, then the words; 10 bits a key, 7 probes; the blocked
  form since cx-platform-store#17, as above). A filter never rules out a stream its segment holds; a head lookup tests it before
  it searches the segment (cx-platform-store#17). `CXLIN001`–`CXLIN003` images still open and
  answer every head by search.

A store written before this change opens and reads back every document, alias and act, and
takes new writes in the new formats beside the old files (`store_binary_digests_test.v`, over a
frozen store written by the engine before the change). A fold or merge rewrites old files in
the new format.

**Commit durability (W1-DUR; RULED 2026-10-14, cx-private#784 row W1).** The store is
power-loss durable **by default** on every OS. A commit's level is one of four, as in
RocksDB's `WriteOptions.sync` and MongoDB's journal commit interval:

| Level | The flush a commit makes | On power loss |
|---|---|---|
| `full` (the default) | macOS `F_FULLFSYNC` (a plain `fsync` there leaves the bytes in the drive's cache); `fsync` elsewhere | nothing acknowledged is lost |
| `barrier` (named opt-in) | macOS `F_BARRIERFSYNC`: ordered after every earlier write; `fsync` elsewhere | crash-consistent; the last commits may be lost |
| `background` (named opt-in; DUR-1) | none at the commit: it is acknowledged with its bytes in the OS page cache; the store's background flusher makes one `full` device flush of its logs whenever they hold bytes past its last flush, at most every `flush-interval-ms` (default 100 — MongoDB's default acknowledgement: `w:1`, its journal synced every `commitIntervalMs` = 100) | a process crash loses nothing acknowledged; a power loss loses at most the commits acknowledged in the last `flush-interval-ms` and one device flush before it |
| `none` (named opt-in) | no device flush; the bytes are in the OS page cache | a process crash keeps them; a power loss or kernel panic may not. A table at `none` does not flush its seals either: a power loss may lose its last batches, never leave a manifest that names a missing part (write-then-rename) |

- The open's `durability` option sets the store's default. A commit names its own level with the
  `durability` key of put-doc's opts (`[$store:put-doc $s $doc {durability: "barrier"}]`), of put-blob's
  (`[$store:put-blob $s $raw {durability: "none"}]`: scratch bytes need not wait on the device;
  cx-platform-store#200) or of a journal append's attribution map (journal.md §2.2). A level that names nothing refuses `CXER1100` before
  anything stages: a misspelt level never silently weakens a commit.
- **A `put-docs` call is one commit** (§6.1): its documents and aliases flush once, at its level.
  Its lineage acts, one per document and per alias, ride the commit's one log append on `cxpack`
  ("The active log carries the lineage acts" above). On the other backends whose flush holds a
  commit's appends until it ends (the `file` document store, a local columnar table;
  cx-platform-store#26) they reach the lineage sidecar in one append when the commit's flush
  begins, before the commit's state lands, and a crash between the two leaves acts the state
  lacks, never the reverse.
- **`background` (DUR-1).** The order is `full` < `barrier` < `background` < `none`: a `full` commit
  on a `background` store makes its own flush before its answer, and a `none` commit beside a
  `background` one is covered by the next background flush. The flusher reads what is owed and
  duplicates the logs' descriptors under the op-lock and flushes off it, so writers queue for no
  device flush, and a pass flushes only the logs that hold bytes past its last flush of them (cx-platform-store#60); a seal, a checkpoint and a manifest append flush as at `full` (one flush a job; "One device flush an interval" below says which thread makes it), a
  rotation hands the log it closes to its seal job, whose first step flushes it `full`, so the rotating writer makes no device flush on the op-lock (cx-platform-store#60), and a close makes a last flush, so a clean close loses nothing. It is the level the store's write rows
  are compared at against engines acknowledged the same way (cx-platform-store#59, #60); the
  store's default stays `full`. A commit's own `durability: "background"` on a store opened at
  another level is flushed by that store's next flush.
- **A group commit flushes once per batch, at the strongest level any commit of the batch asked
  for.** So a `none` commit staged beside a `full` one is made power-loss durable with it, and never the
  reverse.
- **A group commit stages its batch under one op-lock hold** (cx-platform-store#17). Writers
  sharing a store (§5: writable opens of one root in one process) render, hash and parse a
  `put-doc` before the op-lock, then queue it on the store's group commit; the put itself takes no
  lock. The first queued put that finds no flush under way leads the batch: it takes the op-lock
  once, stages every queued put in the order they queued, flushes them once, and answers each one.
  A put the store refuses (a level that names nothing, an `[err]` in the document, an undeclared
  label) stages nothing and is answered as soon as it is refused, never after the flush. A failed
  flush fails every put of its batch. A put that queues while a flush is under way waits for it;
  when the flush ends, the first such put leads the next batch, and the flush wakes only the
  writers it answered and that next leader. Nothing is answered before the flush that covers it,
  so a receipt means what its level says (the table above). One writer's puts stay in its order.
  A journal append's scope (journal.md §2.1) still stages under its own hold and waits for the
  next flush, which covers it as it covers the queued puts.
- **A leader gathers before it stages** (cx-platform-store#17). When the last flush answered more
  than one put, the next batch's leader (the put handed the lead, or the first put to find no
  flush under way) takes the queue only once every put that flush answered has queued again,
  with the puts already queued when it ended, or once a quarter of that flush's time (from its
  leader's start to its device flush's end, at most 2 ms) has passed with none of them queuing
  again (counted from the flush's end, or from the last put queued since, whichever is later), or
  once that flush's whole time (at most 8 ms) has passed since it ended, whichever comes first.
  The quarter is counted from the last writer back because writers come back one after the other:
  64 appenders on one journal handle stage through it in turn, about 3 ms in all, and a quarter
  counted from the flush's end alone closed the batch at 1.2 ms with 38 of the 64 in it nearly
  every cycle, the device idle a fifth of the time for a batch still split (cx-private#2037 row
  W1, box-2: 6,440 appends/s; every writer back, 7,750). A writer that does not come back (it
  computes between commits) costs the quarter, as before. The 8 ms is the store's `gather-max-ms`
  open option (§3): a longer gather buys fuller batches where many writers commit in turns through
  one handle, and costs every commit of a round up to that much latency when some of its writers
  have stopped coming back at a steady trickle; `0` never gathers, and writers that commit in
  turns then alternate in half batches. The put that completes the batch wakes the leader, which does not poll for it: a
  50 us poll staged each batch up to a poll late (16 writers at `barrier`, box-2: 10,148 writes/s
  polling, 10,689 woken; `CX_STORE_GATHER_POLL=1` polls, for A/B rows). Writers that commit in
  turns then share one flush per round. Without it they split
  into two half batches that alternate, and each put waits out the other half's flush before
  its own: at 16 writers and `full`, two device flushes a put. A lone writer never waits (its
  flush answered one put), and the gather delays no receipt past the flush that covers it.
  Journal appends' scopes count the same way (cx-private#784 row W1): a scope that has staged and
  waits for its flush counts as a put that has queued again. The leader waits until every scope
  the last flush covered has staged again, with the scopes that were already staged when that
  flush ended, under the same bound. Writers that each append to their own stream then share one
  flush per round. Without this, at 64 writers and `full`, a flush covered a median of 30 of
  the 64.
- On macOS, a file system that refuses `F_FULLFSYNC` or `F_BARRIERFSYNC` (a network or FAT volume) gets
  `fsync`, the strongest flush it offers, as SQLite's `fullfsync` does.
- **A seal is flushed per its table's durability** (cx-platform-store#47). At `full` and at
  `barrier` the one-flush-per-job rule below stands as written: plain `fsync` for every file but
  the job's last, `full` for the last. At `none` a seal makes no device flush: its files are
  written, then renamed into place, so a process crash keeps every committed batch, and a power
  loss may lose the last batches but never leaves a manifest that names a missing part. A seal
  run by a commit that names a stronger level than its table's (a `put-docs` or `put-doc` with
  `durability: "full"`, or a delta log holding such a commit's records) is flushed as at that
  level, so a receipt still means what its level says. Checkpoints, compactions and a new log's
  header are always flushed `full`: a store-level opt-in weakens commits, never the files a
  commit's recovery depends on.
- **One device flush per background job** (cx-private#784 W1). A background seal or checkpoint
  writes several files that nothing names until its adoption renames them into place: a seal's
  segment, then its manifest append; a checkpoint's images, its manifest temp and its sidecar
  temp. Each file but the job's last is synced with plain `fsync`, and the last is flushed
  `full`. On macOS that `F_FULLFSYNC` drains the drive's cache of every file the job wrote
  before it, so all of them are on media before the adoption names any. A checkpoint that fails
  before its last flush renames nothing, and a seal finishes the steps it has left, its `full`
  manifest append included, before its adoption renames the segment. One
  `F_FULLFSYNC` per job, not one per file, matters because each one queues the writers' own
  commit flushes behind it. Elsewhere `fsync` is the device flush already.
- **One device flush an interval at `background`** (cx-platform-store#60). On macOS an
  `F_FULLFSYNC` holds every other write to the file system behind it for its few milliseconds, so
  each one a store makes while writers commit stalls all of them once. A `background` store's
  flusher already makes one every `flush-interval-ms`; its background jobs (a seal, a checkpoint,
  a segment fold) do not make one each beside it. A job's `full` flush hands its file to the
  device (plain `fsync`) and waits for a device flush of the same device that began after that:
  the flusher's next pass, which is made for a waiting job even when no log holds new bytes. The
  job's files are on media before it finishes, as before, and nothing names them until then. A
  job no pass covers within two intervals and a pass (at most 500 ms) makes its own flush, and a
  job the op-lock's holder waits on (a join, a close, an open waiting out a fold) makes it at
  once: no commit waits on the flusher. A store at any other level, and every platform where
  `full` is a plain `fsync`, is as before (`sync_defer_60_test.v`, `store_bg_job_flush_60_test.v`).
- **A local columnar table's seal is one such job** (§8; cx-platform-store#32), run on the commit
  that passes the hot tier's bound of 8,192 records. Its parts and level images are synced with
  plain `fsync`, and its manifest temp, the file that names them, is flushed `full` before its
  rename. The lineage seal that follows does the same: its segments plain, its sidecar temp `full`.
  So a seal makes two `full` flushes at `full` and at `barrier`, and none at `none`
  (cx-platform-store#47): a load at `none` pays no device flush.
- The level covers the `cxpack` active log, the default local substrate. The other local substrates
  flush `full`.
- The flush cost on box-2's SSD (cx-private#784, 2026-10-14) is `fsync` p50 0.14 ms, `F_BARRIERFSYNC` 0.4 ms,
  `F_FULLFSYNC` 4.2 ms. One writer at `full` is therefore bounded near 240 commits/s, as native RocksDB's
  `sync=true` is (206/s). Above one writer, commits per flush decide the rate.

### §10.2. Transport encoding & compression

| Encoding | Description | When |
|---|---|---|
| `cxbin` (default) | ast_bin per [`spec/core/ast-bin.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/ast-bin.md) — length-prefixed, mmap-friendly | production |
| `cxd` | UTF-8 canonical text per [`spec/core/canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md) | Git-backed / diff-friendly |
| `parquet` / `arrow-ipc` | columnar (§8) | analytics / interop |

**Hash invariance across encodings.** A doc stored as `.cxbin` and the same doc as
`.cxd` produce identical Layer-1 IDs — the hash is over canonical bytes, independent
of wire encoding. Compression (`zst` default, `gz` available; `none` for `mem://`)
is a filename suffix sniffed on read; a store may hold mixed encodings/compressions.
The `zst` at-rest default activates when the compression path lands (§3 transition
note); until then the shipped default is `none` and non-`none` requests are
rejected fail-closed (§6.1).

## §11. Content-addressing semantics

- **Primary key = the self-describing tagged address**
  `<multiformats-name>:<lowercase hex>` (`sha2-256:` default — I1 stream 19,
  ONE registry; bare hex is rejected, `CXER0130`) over strict canonical
  bytes ([`core/canonical.md §§1.2, 4`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md)).
- **Cross-axis portability** — same hash across every substrate/model/encoding.
- **Free dedup / free integrity** — storing twice writes once; `get-doc` rehashes
  after decode (a table document: its column bytes against the digest recorded at
  put, §11.1).
- **No latest pointers in the content store** — all docs immutable; "latest of X"
  is the alias/branch layer (§6.2, §6.3).
- **The `.cxpack` entry hash slot is self-describing** (I1 crypto-agility
  §4): the formerly-reserved entry u16 carries the multicodec code of the
  algorithm naming the 32-byte `doc_hash` (`sha2-256` = `0x0012`); readers
  FAIL CLOSED on any code they do not implement. All 1.0 algorithms are
  32-byte; a non-32-byte digest requires a new pack format version.
- **Journal payload docs** (I1 row 11): a journal entry's event payload is
  stored as its OWN content-addressed doc (the entry carries only the
  address — [`journal.md §2.2`](journal.md)); such docs are roots in their
  own right for compaction/GC purposes, and deleting one is the lawful-
  erasure primitive — the owning chain still verifies.

### §11.1. A table document's columns: the read check over the column bytes (owner decision 100 = (a), 2026-11-02; cx-core-data#83)

A **table document** is a structured document whose value holds a shaped
record list
([`columnar.md §4.1`](https://github.com/cx-home/cx-core-data/blob/main/spec/02-working/columnar.md))
at any depth — `{rows: $t}` is one. It is stored with its lists' **columns
beside its text**, and a read of its value checks the column bytes against a
digest recorded at put instead of parsing the lists' text and re-canonicalizing
the document. The column form — which lists take it, the column types, the byte
layout, the lists' recorded text spans and how the columns map back to the
lists — is
[`columnar.md §4.8`](https://github.com/cx-home/cx-core-data/blob/main/spec/02-working/columnar.md)'s;
this section is the store's side: where the columns live, what is checked, and
when.

- **At put.** The key is computed as §4 and §11 say, over the document's strict
  canonical bytes; nothing about the address changes. In the same put, from the
  same parsed document, the store writes one column object beside the
  document — columnar.md §4.8's form: one Arrow IPC stream per shaped list, in
  text order, with each list's text span — and records with the document's
  entry the **column digest**: the `sha2-256:` digest of the column file's bytes
  (the object, and the outside text where the file carries it — "Where the
  columns live" below), in §11's self-describing form, taken in pieces ("The digest in
  pieces" below). A document holding no shaped record list, or only
  lists the column form does not take, stores no columns and reads exactly as
  before.
- **The read.** `get-doc` of such a document — by its key, through an alias, or
  an old version read at an `as-of` — reads the column object, checks its digest
  against the recorded one, and answers the document with each list mapped
  back from its column bytes: the document's other fields are parsed from the
  text with each list's recorded span skipped — no parse of the lists' text and
  no canonical pass. A digest mismatch, a
  missing column object, or a digest algorithm the reader does not implement
  refuses `CXER1120` naming the key, exactly as a rehash mismatch does — never a
  fall back to an unchecked value, and never a silent re-derivation.
  The value answered holds nothing of the file: the read may map the file rather
  than copy it, but each list's columns are its own bytes, so a later change or
  removal of the file never changes a value already read.
- **Where the columns live.** On a local `file://` store — the pack substrate
  (the default) and the flat document model alike — in the directory
  `.cxstore-cols/` under its root: each column object is a file named by its
  column digest's hex (`<hex>.cxcol`), written to a temp name, flushed and renamed
  into place before its digest is recorded; the digests are the log
  `.cxstore-cols/digests` beside them — a line `P <key> <column digest>` per put
  that stores columns (a `K <key> <column digest>` line, the form written before
  the digest in pieces, names a digest over the whole file and still reads) and
  `R <key>` per removal — appended after the object lands
  and flushed. An open replays the log; a torn last line is dropped, and that
  document reads as text. The column file is a u64 (little-endian), a text of
  that many bytes, then the column object, and the column digest is over the
  whole file. On the pack substrate and `mem://` (the object graph, where a
  document's text is not kept as bytes) the text is the document's **outside
  text** (columnar.md §4.8, "The text outside the lists": its text with each
  taken list's span cut down to its opening byte), and the u64 is its length
  with the top bit set — the read parses the text between the lists without
  rebuilding the document from the object graph, and its digest runs over the
  columns and that text, not over the lists' text a second time. A file whose
  top bit is clear carries the whole text (the form written before the outside
  text) and reads the same value. On the flat document model, whose text is
  stored as bytes, the file carries no text (the u64 is zero). A `mem://` store
  keeps both in memory. No existing file changes (the
  refs, the packs, the flat index), so a binary that predates this section reads
  such a store as text. The other substrates, and a store with encryption at
  rest until its sealed column form lands (below), keep no columns: a table
  document on them reads as today (columnar.md §4.8, "a substrate that keeps
  none"). A column object no digest names is garbage; `gc` removes it.
- **The digest in pieces.** The column digest is not one pass over the file: the
  file is cut into pieces of 1 MiB (1,048,576 bytes; the last piece holds what is
  left, and an empty file is one empty piece), each piece has its own `sha2-256`
  digest, and the column digest is the `sha2-256` digest of the file's length and
  the piece size (each a u64, little-endian) followed by the pieces' 32-byte
  digests in file order, written `sha2-256:<hex>`. The pieces are independent, so
  a read (and a put) hashes them on several cores at once and the check costs a
  fraction of one pass over the file; what it checks is unchanged — any changed,
  missing or added byte changes its piece's digest and so the column digest. This
  is a stored-format change to the digest log only: a `P` line names a digest in
  pieces, a `K` line one pass over the whole file (both read; new puts write `P`);
  a binary that predates the `P` line skips it, so that document reads as text.
- **The text stays the anchor.** `get-doc-text`, `diff`, `migrate`,
  `clone`/`push`/`pull`, export and every wire transfer read the text and verify
  `key == hash(canonical text)` as before. The column object is derived state —
  not an identity, never transferred: a document a migrate or a pull brings in
  stores its columns at its put on the receiving store.
- **What each check covers.** The column read refuses at first touch a column
  object or a recorded digest corrupted on its own. The binding of the digest to
  the key is made at put (both come from the one parse of the one document) and
  is re-checked by `verify` and by every text read; the column read trusts that
  put-time record where the text read recomputes the key. This is the trade the
  decision takes for a table document's value: the read check over the stored column
  bytes, kept on every read.
- **`verify`** checks a document with columns twice: its text against its key,
  and the columns re-derived from that text against the recorded digest; either
  mismatch is `CXER1120` naming the key.
- **Deletion, erasure and encryption.** `delete-doc` and erasure remove the
  column object with the document (the one deletion funnel, §4); under
  encryption at rest (§9) the column object is sealed under the document's key
  like its text, and a shredded document's columns are unreadable with it.

## §12. Query semantics

`query` evaluates a CXPath across the corpus and returns the flat
provenance-bearing relation (§6.2: one `[result doc= source= …]` tuple per
match); `source` is the same scan returning the matched payloads only.
With a **quoted planar comprehension** (§6.2, ruling L99) `query` returns
the comprehension's own relation instead — membership-gated, sandboxed,
authorize-before-execute; `explain-query` is its no-execution
introspection twin (plan address + slice set + rewrite report).

**Path anchoring is XPath-correct from the DOCUMENT node** (ruled 2026-08-10,
#768): `/x` selects the **root element** when it is named `x`; `//x` is
descendant-or-self — the root **included** — so a per-entity document (the
root IS the entity, e.g. an `[order …]` doc) is queryable by name with no
wrapping convention; a bare relative step ≡ the absolute child step. Multi-
segment paths walk stepwise (`/a/b` = `b` children of a root named `a`;
`//a/b` = `b` children of `a` elements at any depth).

**The path is the in-memory CXPath, evaluated per document**
(cx-platform-store#38; §2 — the model is orthogonal to the substrate). For
each document, in doc order, `query` and `source` answer exactly the matches
the program's own path evaluator answers over that document bound as `$doc`
(code.md §5.5; the `cx select PATH` surface, misc/cli.md §3.8): every axis,
node test and predicate it takes, in document order. So a **child-path
predicate** reads the candidate's children (`//order[= $_/status "open"]` is
the orders whose `status` child is `open`), a **position** counts within
that document's step sequence (`//t[1]` is the first `t` of each document,
`[= $_position $_last]` the last), and a comparison is the evaluator's own —
type-strict (code.md §5.5.1): an ordered comparison between values with no
order between them (a string against a number, a null) raises, and that
error is the query's answer; an absent attribute satisfies no comparison. A
document's rows are its matches; a trailing attribute step's row is the
attribute's VALUE (§6.2 — the evaluator's `[name value]` field, unwrapped);
a `text()` or `node()` step's row is the node itself. A bare relative step is
the absolute child step (above). Anything the evaluator does not take as a
path expression — a call (`[$count //x]`), a union, a literal, a `$doc/…`
binding read — refuses `CXER5012` before any row is produced; a document
whose evaluation raises makes the whole answer that error (never a partial
relation). Mem, file and service handles answer identically: the service
runs the same evaluation over its own documents (§6.2 pushdown), and a scalar row rides the wire typed (`xsp_store_profile.md`, `query`). An
index (§6.5) or a column projection (below) only prunes or answers where
it provably gives these rows; everywhere else the scan answers.

Both the row-materializing executor and the columnar column-projection
executor **MUST emit the identical relation** — shape and content never
depend on the backend or on whether a pushdown ran (ruling L97; the
transparency contract, pinned by the #711 shape-parity fixtures). On a
**service** mount the query pushes down to the server
(`CXER`-on-unsupported, never a lying empty result). On a **columnar** store
a descendant-form column projection (`//field`, `//parent/child`) lowers to
a column-only scan **exactly when provably exact** (the occurs-only-
top-level + column-exactness preconditions — the columnar backend spec's Q6);
everything else materializes rows. The naive embedded scan is O(N corpus),
fanned out across a backend-aware worker pool; `iter-docs` keeps memory
bounded. For high-frequency / large-corpus queries use `cx-stdlib/ft` or an
indexed backend.

## §13. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER1100` | `E_STORE_UNRESOLVED_BACKEND` | `open` on unknown/unbuilt backend |
| `CXER1101` | `E_STORE_BACKEND_UNREACHABLE` | `open` on connection failure |
| `CXER1110` | `E_STORE_READ_ONLY` | write/alias/ref mutation on a read-only Store |
| `CXER1113` | `E_STORE_NOT_EMPTY` | `clone` into a non-empty destination |
| `CXER1114` | `E_STORE_REF_CONFLICT` | non-fast-forward `branch` / ref advance (CAS) |
| `CXER1115` | `E_STORE_SCHEMA_VIOLATION` | columnar put violating a declared `?schema=` |
| `CXER1116` | `E_STORE_WRITE_FAILED` | a substrate write/persist failed after the in-memory op — the op raises instead of acknowledging a write that didn't land (never a phantom success); the open handle's in-process state stays authoritative and the next successful persist self-heals. Substrate auth rejection classifies as `CXER1131`, backend throttling as `CXER1132` |
| `CXER1117` | `E_STORE_COMPUTATION_RECORD_INVALID` | `set-alias` into `computation/<addr>` where `<addr>` is not an address / holds no record / the record is mis-shaped / the `fn.code` claim does not recompute / the record does not rehash to `<addr>` (§6.2, stream 5) |
| `CXER1118` | `E_STORE_COMPUTATION_NOT_PURE` | `set-alias` into `computation/<addr>` where `fn.source` is unresolvable, not a single `[?def]`, not declared `pure`, or checker-refused — the cache is pure-only (§6.2, stream 5) |
| `CXER1119` | `E_STORE_COMPUTATION_RESULT_NOT_CACHEABLE` | `set-alias` into `computation/<addr>` whose target is an `[err]` of the never-cached class (`CXER0270–0279` band + `CXER0153`) (§6.2, stream 5) |
| `CXER1120` | `E_STORE_INTEGRITY_MISMATCH` | decoded bytes don't hash to the requested key |
| `CXER1121` | `E_STORE_NOT_FOUND` | `get`/`modify`/`delete`/`set-alias` on a missing key |
| `CXER1130` | `E_STORE_CLOSED` | any operation on a closed Store |
| `CXER1131` | `E_STORE_AUTH_FAILED` | backend rejects credentials |
| `CXER1132` | `E_STORE_RATE_LIMIT` | backend signals rate limiting (retryable) |
| `CXER1140` | `E_STORE_HANDLE_RACE` | concurrent access to one shared Store handle |
| `CXER1141` | `E_STORE_ROTATION_UNSUPPORTED` | `rotate-kek` on a plaintext store or a substrate that cannot seal (§9.1) |
| `CXER1142` | `E_STORE_ROTATION_FAILED` | rotation aborted fail-closed — unresolvable key-id or an envelope unwrapping under neither key (§9.1) |
| `CXER1143` | `E_STORE_OPEN_CONFLICT` | a WRITABLE `open` refused because the root is already open writable elsewhere (§5). **In-process:** with **different at-rest options** — close the live handle first or match its open options (same options → a second handle over the same live store, the #628 same-root sharing rule). **Cross-process:** any second writable open of a local root, whatever its options — the refusal names the holding process and the recovery path (close that handle / end that process, or open read-only). Read-only opens are exempt in both cases. Shipped and test-pinned before this row existed; registered 2026-08-05 (audit C5); cross-process arm added 2026-08-26 (#1005). |
| `CXER1144` | `E_STORE_SUBJECT_UNSUPPORTED` | a subject-bearing put (`subject=`, §9.2) on a store that cannot honor the crypto-shred contract — plaintext at rest, a remote/wire handle, or no subject-key custody — fail-closed, never a plaintext fallback (stream 20, ruling L183). Also raised by the whole-store transfer verbs when custody or erasure attribution cannot ride the copy (§9.2): clone/migrate to a destination that cannot seal (or, for migrate, a columnar destination that persists no tombstones), and push of a subject-keyed source |
| `CXER1145` | `E_STORE_SHREDDED` | a doc read whose whole-doc object is sealed under an ABSENT subject key AND covered by a journaled erase record (§9.2, audit M29) — the typed lawful-erasure finding, naming the shred-request; the same read WITHOUT a covering record stays the fail-closed unavailable/integrity error (never reported as lawful erasure; stream 20, ruling L181/L187) |
| `CXER1146` | `E_STORE_VIS_UNDECLARED` | a document write carrying a `cx:vis` label the store's visibility lattice does not declare — fail-closed, never stored unlabeled (§6.7, #801) |
| `CXER1147` | `E_STORE_VIS_LATTICE_INVALID` | `open` with a malformed `visibility` lattice: a bad name, a duplicate class, a class not seeing the base label, no single top class, or more than 16 classes (§6.7) |
| `CXER1148` | `E_STORE_VIS_CLASS_UNKNOWN` | a class read (`get-doc` `@<class>`, `query`/`verify` `{class:}`) naming a class the lattice does not declare, or asked of a store with no lattice (§6.7) |
| `CXER1149` | `E_STORE_VIS_ABOVE_BINDING` | a store-wire session bound to a class (§6.7 slice 2) asking a class above its binding, a journal read below the top class (VIS801 (a)), or a read verb with no class form yet below the top class — never answered from the true corpus (#1939) |

## §14. Conformance fixtures

Under `conformance/platform/store.cxd` (+ in-module behavioral suites
`vcx/code/store_*_test.v`, `vcx/cxstore/*_test.v`):

- **Round-trip / cross-substrate parity** — the same API sequence on
  mem/file/s3/subtree yields byte-identical hashes.
- **Subtree object model** — cross-document dedup, version structural sharing,
  canonical round-trip across adversarial constructs.
- **Object-identity transfer** — `clone`/`push`/`pull`/`fetch` copy only missing
  objects; embedded↔daemon share one object space; `diff` is O(changed).
- **Document & columnar** — document-model API invisibility; columnar round-trip
  (file + s3), doc-identity universality, migrate, scalar + nested-flattened
  promotion with `pushdown=true`, irregular → blob fallback with
  `columnar-pushdown=false`, declared-schema accept/reject (`CXER1115`), Parquet
  interop, integrity (`CXER1120`).
- **Encryption-at-rest** — no plaintext at rest (object-per-key, pack,
  s3); reopen+decrypt byte-identical; wrong/absent KEK fails closed; at-rest
  mode mismatch fails closed both directions; dedup preserved under encryption
  (parity with a plaintext store of the same corpus).
- **KEK rotation (§9.1)** — a store written under KEK A serves reads/writes
  while and after rotating to KEK B; mixed-key stores open under either id;
  re-run reports `already-current` (resumable); after completion the old KEK is
  destroyable (reopen with only the new env key succeeds, byte-identical);
  an envelope under an unresolvable key-id aborts `CXER1142` (never skipped);
  plaintext store → `CXER1141`; content addresses and object counts unchanged
  across rotation (dedup preserved).
- **Opaque documents (F1')** — put-blob/get-blob byte-exact round-trip incl.
  CX code with string-literal bodies; dedup by raw-hash; verify-on-read;
  legacy code-record refusal at load.
- **Integrity / read-only / closed / handle-race** — `CXER1120` / `1110` / `1130` /
  `1140`.
- **Aliases** — round-trip, persistence across reopen, absence channel, alias does
  not own content.
- **Migration** — cross-axis lossless (every doc ID preserved; aliases copied).
- **Query relation (L97)** — flat provenance tuples (`[result doc= source= …]`,
  one per match; a multi-match document yields multiple tuples); columnar/row
  shape parity (the #711 transparency probe); `source` payloads ≡ the `query`
  tuples' children; planar generator fixtures over `[$store:source]`
  (`code.md` §7.8); document-node anchoring (#768) — per-entity roots matched
  by `//x` and `/x`, multi-segment stepwise walks, the root-anchored/
  descendant distinction pinned.
- **Quoted planar queries (L99)** — the quoted-comprehension happy path (the
  ruled M5 revenue example through the live verb); the corpus membership
  negatives AT THIS CONSUMER (ambient generator / impure predicate /
  `[?eval]` body → `CXER0120`); the authz-slice permit and deny lanes
  (`CXER4700` carrying the `[deny]`); the eval-capability deny lane
  (`CXER0271`); non-literal source path + unbound handle refusals;
  `explain-query` (plan address ≡ `cx:plan-address`, slices, rewrites);
  wire parity over the two listeners (XSP + gRPC) incl. the wire
  membership deny.
- **Cross-binding parity** — Python / Go / Rust produce byte-identical hashes.

## §15. Capabilities

Effectful functions run under deny-by-default capabilities
([`spec/core/security.md`](../core/security.md) §2); the effect point raises
`cx-err:CXER0271` (naming the missing capability + resource) when a grant is absent.
The required host capability depends on the substrate: a `file`/local backend needs
`read` (read path) / `write` (write path); a remote URL-dispatched backend
(S3,
service tier) needs `net` for every operation. The
columnar gated substrate checks the host capability **first** (so an ungranted
caller learns nothing about whether the Arrow build is present).

The `mem://` Memory tier is **capability-free** — pure in-process state, neither a
file nor a network effect point — so it runs under any set including the empty one.
(Store-specific errors — read-only, not-found, closed, handle-race — still apply.)

| Capability | Functions |
|---|---|
| `read` (file/local) | `get-doc`, `get-doc-text`, `get-blob`, `exists`, `iter-docs`, `list-docs`, `get-alias`, `list-aliases`, `query`, `source`, `explain-query`, `status`, `log`, `diff` |
| `eval` | `query` with a QUOTED planar comprehension (§6.2 L99 — quoted code is dynamic execution; the shipped `[?eval]` sandbox's own gate). `explain-query` does not execute and does not need it. |
| `write` (file/local) | `put-doc`, `put-docs`, `put-doc-text`, `put-doc-stream`, `put-blob`, `delete-doc`, `modify-doc`, `set-alias`, `delete-alias`, `migrate`, `clone`, `push`, `pull`, `fetch`, `gc`, `prune`, `branch`, `branch-force` |
| `net` (remote / service) | all of the above when the Store targets a remote backend |

## §16. Cross-references

- [`spec/misc/bindings.md`](../misc/bindings.md) — Layer-1 API (`parse`, `bytes`, `hash`, `modify`).
- [`spec/core/cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) — content-addressing hash policy.
- [`spec/core/canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md) — canonical form (hash preimage).
- [`spec/core/code.md`](../core/code.md) — computation identity (the pure relation behind [$cx:computation-id]); absence channel.
- [`spec/core/ast-bin.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/ast-bin.md) · [`spec/core/data-bin.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/data-bin.md) — binary + columnar (CXCol) wire encodings.
- [`spec/core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md) — Layer-1 capability bits.
- [`spec/_archived/cxstore-remote-protocol.md`](../../_archived/cxstore-remote-protocol.md) — retired store wire spec (RETIRED — historical; the live service wire is §6.4 the XSP store profile + [`cxstore-grpc.md`](../misc/cxstore-grpc.md)).
- [`spec/misc/parity-matrix.md`](../misc/parity-matrix.md) — Tier-1 binding parity.

## §17. Integration map — what `store` owes each module, and what it refuses

This section RESTATES the rows of [`composition.md`](composition.md) §2 that
name `store`, and `composition.md` §2 is normative for every relation below.

| Module | Owes | Refuses | Carrier | Rows |
|---|---|---|---|---|
| [`sync.md`](sync.md) | `sync` → `store`: `put-doc`/`get-doc` for the watermark and the index; the content address for every dedup key | invent a second address; hold a document the journal owns | XSP STORE (the binding's `[store url=]`) | S-16 |
| [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) | `sso` → `store`: the store seam and the pending, replay and link tables | decide anything or hold policy — that module decides nothing and holds no policy | XSP STORE (`[store url=]`) | S-21 |
| [`fabric.md`](fabric.md) | `fabric` → `store`: consumer groups and cumulative offsets are store-persisted | invent anything below itself — fabric is the delivery layer | XSP STORE (`fabric.service.cx`'s mount) | S-23 |
| [`audit.md`](audit.md) | `audit` → `store`: nothing crosses — the direction is refused | `store`: nothing — reached only through journal | none — refused in both shapes | R-4 |
