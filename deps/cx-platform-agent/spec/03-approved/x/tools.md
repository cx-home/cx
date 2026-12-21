# `cx-x/tools` — the agent-tool projection

```cx
[module-meta name=tools ring=1 tier=x status=experimental]
```

**Status:** Experimental (`x/` tier — exempt from the frozen-stability promise; stream 18, cx-private #690; letters L138–L146)

Normative reference for `cx-x/tools` — **ONE tool-descriptor model derived from command definitions at call time**. Both protocol adapters (MCP `tools/list` via [`mcp-server.md`](mcp-server.md), A2A skills via [`a2a.md`](a2a.md)) consume the same descriptors and each rules what it drops (L141). There is **no materialized manifest** — descriptors derive from module source when asked, so they cannot drift from the code.

---

## §1. The projection

`descriptors-of ($source::any)` → a sequence of `[tool …]` descriptor elements, one per **command** in the module source AND one per **feature verb** the source declares — two contributing declaration systems, one descriptor shape (L141), in **source order** *(RULED: 1352-a, #1352)*. A command is a `[?def]` whose `[effects]` clause is **present** — clause presence, not item count, is the discriminator (a zero-item `[effects]` still marks a command; commands_effects.md). A feature verb is a `[verb …]` of a `[feature …]` / composed `[grammar …]` the source carries as a top-level element; its slots and their types come from `[$xap:emits-of]` asked for BOTH effect families (`{effects: (:act)}` and `{effects: (:observe)}`, RULED: 1352-b) — one typed reader, one discriminator, the undeclared effect is `act`. The source is dispatched on its KIND: a string answers the union; a `[feature]` / `[grammar]` **element** answers the verb lane alone; anything else refuses with `[err code=source-unreadable [source-unreadable …]]` — a refusal this module owns, never `[$cx:ast]`'s internal error (RULED: 1352-f).

Two lanes over the same source bytes:

- **AST lane** — `[$cx:ast $source]` ([`modules/cx.md`](../stdlib/cx.md) §2.2, L146): the structured defs (params with kind / type / default-presence, effects items, requires, idempotent, returns, purity, and the **verbatim def source** — the Tier-1 address basis).
- **Data lane** — `[$cx:parse $source]`: the `[fn-doc]` blocks, paired by def name — `[summary]` (the description) and `[param-doc name=…]` (per-property descriptions; stdlib_colocated_docs.md).

**Fail-loud (L143):** a command def whose `[fn-doc]` lacks a `[summary]`, or a projectable verb with no `[summary]`, refuses the WHOLE projection with one `[err code=missing-summary …]` naming every undocumented declaration — `[missing-summary def=…]` rows beside `[missing-summary verb=…]` rows, so a caller can tell which declaration system was short — never a partial list *(RULED: 1352-f 6.2)*. Malformed source propagates the `cx:ast` error — never a silent empty projection. A refusal arriving from `emits-of` is WRAPPED as `[err code=unreadable-feature [unreadable-feature feature=… cause=<the E_XAP message verbatim>]]` — foreign codes never reach a `tools:` caller, and the cause text is never restated *(RULED: 1352-f 6.3)*.

## §2. The descriptor shape

```cx
# verify-skip — shape template: `<…>` marks caller-supplied values
[tool name=<def name>
  [description <[fn-doc][summary] text>]
  [input-schema  {type: 'object', properties: {…}, required: (…), additionalProperties: <bool>}]
  [output-schema {…}]
  [annotations read-only=<b> idempotent=<b> destructive=<b> open-world=<b>]
  [meta [source <Tier-1 addr>] [code <Tier-2 addr>]?
        [input-schema-id <sha2-256:…>] [output-schema-id <sha2-256:…>]
        [returns-type <T>]?
        [feature <feature name>]?
        [domain-type slot=<slot> type=<declared alias>]*
        [requires ([cap <cap:…>] …)]]]
```

The same shape for both lanes. A verb descriptor has no `[code]` row (a verb is a declaration, not a computation) and no `[returns-type]`; it carries `[feature]` and, per slot whose declared type is a `[types]` alias, one `[domain-type]` row (§3, RULED: 1352-e).

## §3. Field rules (L142)

Two Source columns — one per declaration system *(RULED: 1352-c, 1352-d, 1352-e, #1352)*. Where the verb column says *same*, the command rule applies unchanged.

| Field | Source (command) | Source (feature verb) | Rule |
|---|---|---|---|
| `name` | def name | the composition-qualified `feature/verb` — the do-form's string (connector.md §12.3); a lone feature export qualifies with its own feature name (RULED: KIT-2, tools-009…012, tools-017) | verbatim once qualified |
| `description` | `[fn-doc][summary]` | `[verb][summary]` | REQUIRED — fail-loud (§1) |
| `input-schema` properties | params via the stream-16 carrier conventions (`type-schema-of`) | the `emits-of` atom's typed slots, each slot's declared type **resolved through the feature's `[types]` alias chain to its base kind** first (`money` → `decimal` → the string carrier); an untyped slot is the open fragment `{}`; the grammar's `text` and `instant` spellings map to the string and date-time carriers | decimal/bigint/temporals/bytes ride **string carriers**; `[param-doc]` text becomes the property `description` (command lane only — a `[field]` carries no doc) |
| `input-schema` required | the **non-defaulted positionals** | `()` — a `[field]` carries no required/optional marker, and marking a slot required would assert a constraint the domain never stated (the form face's ruled position, one face over) | default presence read structurally from the AST lane |
| `input-schema` additionalProperties | rest-param presence | `false` — always CLOSED | a rest param (`*$name`) opens the object and never becomes a property; otherwise CLOSED (a command's args-map binds the parameter list — the `cx:propose` record basis) |
| `output-schema` | `[returns T]` through the carrier mapping | `{}` — a verb declares no return | a kind name maps directly; a **named type** projects the open object and carries its name in `[returns-type]` (§4) |
| `read-only` | `pure`, or effects ⊆ {read, env, clock} | `effect = observe` | the empty (zero-item) clause is trivially inside the set; an undeclared effect is `act` |
| `idempotent` | the `[idempotent]` clause | `false` — the grammar declares none | EXACT; absent ⇒ false |
| `destructive` | `NOT read-only` | same | MCP's own default; no new clause |
| `open-world` | `net ∈ effects` | `false` — the grammar declares none | ruled explicitly, not inferred |
| `[meta][source]` | the tagged sha2-256 of the verbatim def text — the engine's propose/commit address (code.md §12.2.7), not the text parsed as data, which a def with a call as an attribute value is not (cx-platform-agent#3; RULED: STREAM-1) | `cx:hash` of the `[verb …]` declaration element | the **Tier-1 trust key** an approval binds (L139) |
| `[meta][code]` | `cx:computation-id` of the def | absent — a verb is not a computation | Tier-2 — cache/equivalence only, never trust |
| schema ids | sha2-256 of each schema's **JSON emission** | same | the adapter-visible bytes — drift detectable at the protocol surface (the CX canonical lane is #810-blocked for singleton sequences in map values) |
| `[meta][feature]` | absent | the declaring feature's `name=` | which grammar the verb belongs to |
| `[meta][domain-type]` | absent | one row per slot whose declared type is a `[types]` alias: `slot=` and the alias name (`type=money`) | the property carries the base kind's carrier; the alias's constraints (`[min 0]`) are NOT projected — the descriptor model has no validation rule to carry them |
| `[meta][requires]` | the `[requires cap:…]` clause | empty | carried AND enforced regardless (the one-way lossy-downward rule) |

**The one-way lossy-downward rule (L142, normative):** every annotation is a HINT — a courtesy for the client's UI. Enforcement is at the CX effect point (`CXER0271`) and at the boundary (propose mode + PEP), independent of anything a client believes.

## §4. Named return types

Resolving a type NAME to its schema is store-backed and fail-closed (the shape_inference.md L63 registry re-ruling: `CX_SCHEMA_STORE` + `cx.lock` pins) — inherently **impure**, so it can never live in this pure projection. A named `[returns T]` projects the open object schema and carries the name in `[meta][returns-type]` (and the MCP adapter's `_meta.returnsType`) so the unresolved case is visible, never silent. Adapter-side resolution under grants is the named follow-up (see [`mcp-server.md`](mcp-server.md)).

## §5. Function surface

| Fn | Signature | Purity |
|---|---|---|
| `descriptors-of` | `($source::string)` → `[sequence element]` \| `[err …]` | pure |
| `type-schema-of` | `($kind::string)` → `map` | pure |

## §6. Loading and conformance

Bundled; resolves via `[?lib 'cx-platform/tools']`; enumerated under `bundled_x_names()`. Fixtures: `conformance/x/tools.cxd` (the refund-order golden descriptor — the M5 worked example; the fail-loud negative; discriminator, rest-param, carrier, requires/idempotent, and malformed-source cases). The offline lane `cx tools export` is gated byte-for-byte by `make tools-export-gate` (`conformance/tools-export/`).

## §7. Cross-references

- [`spec/03-approved/stdlib/cx.md`](../stdlib/cx.md) §2.2 — `cx:ast`, the structured-input surface (L146).
- `spec/03-approved/core/commands_effects.md` — the command discriminator, propose mode, the §5 arg record.
- `spec/03-approved/x/agent_tool_projection.md` — the stream's ruled letters (L138–L146).
- [`mcp-server.md`](mcp-server.md) / [`a2a.md`](a2a.md) — the two lossy adapters.
