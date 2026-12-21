# `cx-stdlib/jsonschema` — JSON Schema 2020-12 validation

```cx
[module-meta name=jsonschema ring=1 tier=A status=current
  [standard ref='JSON Schema 2020-12' title='JSON Schema Core/Validation 2020-12']
  [standard ref='RE2' title='Pattern matching']]
```

**Status:** Current (post-initial frozen addition; cx-private #6 S7)

Normative reference for the `cx-stdlib/jsonschema` sub-package — validation of a CX value against a **JSON Schema 2020-12** document (the assertion and applicator keywords of §2.1; a keyword outside them is reported, never ignored). It lets CX consume MCP tool schemas (which **are** JSON Schema) without reinventing.

---

## §1. Scope

`cx-stdlib/jsonschema` validates a value against a **JSON Schema** document — a JSON-native shape, distinct from the CX `[schema …]` record-form of [`cx-stdlib/validate`](validate.md). Both the schema and the value under test are ordinary CX values (a JSON object parsed by `[$json:parse]` is a map). Validation is a **pure** recursive walk; the module charges no capability.

### §1.1. Relationship to `cx-stdlib/validate`

| | `validate` | `jsonschema` |
|---|---|---|
| Schema shape | CX `[schema [field …] …]` element | JSON Schema 2020-12 (a JSON map) |
| Primary use | CX data records (pydantic-style) | MCP tool `inputSchema`s, JSON APIs |
| Outcome shape | `[ok $value]` / `[invalid [violation …]]` | `[ok]` / `[invalid [violation …]]` |

Both share the principle that **failure is an inspectable value, not a thrown error** (§2.2).

## §2. Conceptual model

### §2.1. Supported keywords

- **Any value:** `type` (string / number / integer / boolean / object / array / null), `enum`, `const`.
- **Numbers:** `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`.
- **Strings:** `minLength`, `maxLength`, `pattern`.
- **Objects:** `required`, `properties`, `patternProperties`, `propertyNames`, `minProperties`, `maxProperties`, `dependentRequired`, `dependentSchemas`.
- **Arrays:** `items`, `prefixItems`, `minItems`, `maxItems`, `contains` with `minContains` / `maxContains`, `uniqueItems`.
- **Applicators:** `not`, `allOf`, `anyOf`, `oneOf`, `if` / `then` / `else`, and a document-local `$ref`.
- **Boolean schemas:** `true` accepts every value and `false` accepts none, both at the root and as a sub-schema.

- `type` is checked first; a type mismatch short-circuits the deeper keyword checks for that node.
- `integer` accepts an integral-valued number (a `number` with no fractional part satisfies `integer`).
- `pattern` is an **unanchored search** (JSON Schema §6.3.3) — it matches if the regex matches **any** substring (RE2 partial match), not a full match. An uncompilable pattern is treated as non-matching rather than raising.
- `exclusiveMinimum` / `exclusiveMaximum` take the 2020-12 number form; the bound itself fails.
- `multipleOf` divides two integers exactly. Otherwise the quotient must be integral within a relative 1e-9, so `0.3` is a multiple of `0.1`.
- `uniqueItems` compares by JSON equality: `1` and `1.0` are the same item. The violation's path names the repeated item.
- `prefixItems` checks the leading positions, and `items` checks only the members after them (all members when there is no `prefixItems`).
- `minContains` defaults to 1. `minContains` and `maxContains` count only beside `contains`.
- `dependentRequired` reports a violation at each missing key's path, the way `required` does.
- `allOf` and the `then` / `else` branch report the sub-schema's own violations. `not`, `anyOf` and `oneOf` report themselves, because no single sub-violation explains them. `oneOf` fails on two matches as well as on none.
- `$ref` resolves `#`, or a `#/…` JSON pointer into the schema itself (RFC 6901 escapes), and applies its target beside the sibling keywords. A reference it cannot resolve (a remote URI, an `$anchor` name, a dangling pointer) is a `$ref` violation. A reference chain past 64 hops is also a `$ref` violation, so a cycle ends.
- **A keyword outside the set is never read as "accept every value" (cx-core-code#88).** `unevaluatedProperties`, `unevaluatedItems`, `$dynamicRef` and `$recursiveRef` each report one violation naming the keyword: the schema cannot be checked. The exception is `unevaluated…: true`, which constrains nothing and passes. Annotation keywords (`format`, `title`, `description`, `default`, `examples`, `$comment`, `content…`) assert nothing in 2020-12 and pass.
- Before #88 the validator ignored every keyword outside its first fourteen. A contract that said `exclusiveMinimum: 0` was silently weakened, and `-1` validated.
- **`propertyNames` is enforced (#1164 — the asymmetry EN-2 P14 named, now closed).** `cx schema export --to=json-schema` projects a `.cxs` `[keys …]` key-domain closure (`core/schema.md` §7.2) onto `propertyNames` (plus `required` for `[keys … [req]]`). Both are now enforced here, so the key closure CX writes is a closure CX checks. The sub-schema applies to each property NAME as a string value (JSON Schema 2020-12 §10.3.2.4), so `enum` / `pattern` / `minLength` / `maxLength` all work against it; a failing key reports `[violation keyword=propertyNames path=…/<key>]`, naming the offending key the way `required` does.
- **`additionalProperties` remains OUT of this subset, deliberately.** `cx schema export` also emits it — for the map's VALUE type — so the round trip is closed on keys and open on values. That is a posture, not an oversight: MCP `inputSchema`s routinely carry `additionalProperties: false`, and enforcing it here would move the **client** boundary from permissive to strict. The two-boundary contract that depends on this is pinned by `mcp-server-012-two-boundary-strict-args` — the client refuses what its declared subset covers, and the *server* record refuses an extra key (`CXER4111`), so enforcement never depends on the client. Changing it is a ruling about that contract, not an addition to a keyword list.

Both runtime map shapes are accepted as the schema **and** the value: a `{…}` map literal and the map value produced by `[$json:parse]` — the CXDM map kind in either provenance; no distinction between them is observable here.

### §2.2. Validation result

`validate` returns `[ok]` on success, or `[invalid [violation keyword= path= message=] …]` — one `violation` per failed keyword, each carrying the JSON-pointer-style `path` to the offending node. Failure is data the caller iterates, never a control-flow fault.

## §3. Public function surface

| Function | Signature | Result |
|---|---|---|
| `validate` | `($value::any $schema::any)` → element | `[ok]` or `[invalid [violation …] …]` |
| `is-valid` | `($value::any $schema::any)` → bool | true when no violations |
| `violations` | `($result::element)` → `[sequence element]` | the `[violation …]` elements (empty for `[ok]`) |
| `violation-paths` | `($result::element)` → `[sequence string]` | the JSON-pointer path of each violation |

## §4. Error codes

| Code | Symbol | Raised when |
|---|---|---|
| CXER1610 | E_JSONSCHEMA_ARG_INVALID | `validate` called with fewer than the required `(value, schema)` arguments |

(A *validation failure* is the `[invalid …]` value — **not** an error code. CXER1610 is reserved for a misuse of the API itself.)

## §5. Implementation note

The recursive walk + RE2 `pattern` matching are not expressible as a pure CX `[?def]` body, so the bodies forward to native primitives (`vcx/code/stdlib_jsonschema.v`), reusing `cx-stdlib/validate`'s leaf helpers (kind classification, numeric/text extraction) and the shared RE2 engine. The outcome shape and keyword semantics above are the normative contract.

## §6. Loading semantics

Bundled in the binary; resolves via `[?lib 'cx-stdlib/jsonschema']` (the resolver string MUST be quoted) (`jsonschema-001`, `jsonschema-026`). No filesystem or network access.

## §7. Conformance fixtures

`conformance/stdlib/jsonschema.cxd` — 37 behavioral cases:
- per-keyword pass/fail for the first fourteen keywords, including the unanchored-search semantics of `pattern`;
- multi-violation counting;
- the `{…}`-literal map shape;
- a realistic MCP tool-schema (object + required + enum) valid/invalid pair;
- the `propertyNames` round trip (021–025);
- the resolver-quoting refusal (026);
- the #88 set (027–037): exclusive bounds and `multipleOf`, property counts and `dependentRequired`, `prefixItems` then `items`, `contains` with its bounds, `uniqueItems`, the applicators, `if` / `then` / `else`, boolean schemas, local `$ref` (pointer escapes, cycle, remote, dangling), `patternProperties` and `dependentSchemas`, and the refusal naming an unsupported keyword. Results are grounded via `is-valid` (bool), `violation-paths` (sequence), `[$count [violations …]]` (int), and CXPath `@keyword` projections.

## §8. Cross-references

- [`cx-stdlib/json`](json.md) — parses the schema + value from the wire.
- [`cx-stdlib/validate`](validate.md) — the CX-record-form sibling validator (§1.1).
- [`cx-x/mcp`](README.md#33-the-x-experimental-tier) — `validate-args` uses this to check MCP tool arguments against a tool's `inputSchema`.
