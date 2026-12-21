# `cx-stdlib/validate` — runtime schema validation

```cx
[module-meta name=validate ring=1 tier=A status=current
  [standard ref='RE2' title='Pattern matching']]
```

**Status:** Current

Normative reference for the `cx-stdlib/validate` sub-package — the **data-record validator** (JSON-Schema / pydantic-shaped) that validates a CX value at runtime via `validate-shape`.

---

## §1. Scope

`cx-stdlib/validate` validates **data records** (maps / arrays / scalars — e.g. `json` or `csv` parse results) against a record-schema. Its scalar-constraint vocabulary is **normative**.

### §1.1. Validator boundary

Two sibling validators cover two distinct shapes; pick by what you are validating:

- **Document / element tree** → [`spec/03-approved/core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) (`.cxs`, via `[?cx schema=...]`). XSD-shaped: type-decl-per-element, `body` / `attr` / `elem` / `check`, body-shape types, child-element cardinality.
- **Data record** → `cx-stdlib/validate` (this document, via `validate-shape`). JSON-Schema / pydantic-shaped: fields with scalar / nested-record constraints over the data subset of CXDM.

### §1.2. Relationship to `spec/03-approved/core/schema.md`

The two validators are **siblings**, sharing **one scalar-constraint vocabulary** spelled identically: `pattern=`, `min=`, `max=`, `min-length=`, `max-length=`, `required=`, `optional=`, `type="string"|"int"|…`, and the `[enum v …]` child element. A `pattern=` on a `[field …]` here and a `pattern=` on a `[body …]` in `.cxs` mean the same thing and apply the same RE2 full-match semantics.

**Attributes are strictly scalar** (code.md §6.4.1; D2): every structured piece of schema vocabulary — the enum member set, a nested schema, a base-schema reference — is a **child element** of its `[field …]` / `[schema …]`, never an attribute. The retired attr spellings (`enum=[v …]`, `schema=[schema …]`, `extends=$Base`) fail loud: a collection-valued attr is `cx-err:CXER0100` at construction; a scalar-carried old keyword is a malformed schema (`CXER1603`) with a migration hint.

Structural keywords differ because the *thing being validated* differs. `validate-with=` (§3.6) and `[extends …]` (§3.7) are **record-validator extensions** owned by this document.

## §2. Conceptual model

### §2.1. Schemas

A **schema** is a CX element built from the record-validation vocabulary:

```cx
[?const LEAD_SCHEMA [schema
  [field name="email"      type="string" pattern=".+@.+\..+"]
  [field name="first_name" type="string" min-length=1]
  [field name="last_name"  type="string" min-length=1]
  [field name="score"      type="int"    min=0 max=100]]]
```

Schemas can be **inline elements** passed directly to `validate-shape`, or **named references** resolved by `validate-against`.

### §2.2. Validation result

`validate-shape` returns one of two shapes:

```cx
[ok $value]

[invalid
  [violation code="TYPE_MISMATCH"    path="/score" expected="int"    got="string"       message="score: expected int, got \"abc\""]
  [violation code="PATTERN_MISMATCH" path="/email" expected=".+@.+\..+" got="not-an-email" message="email: value does not match pattern"]]
```

**Failure is data, not a thrown error.** The failure case is the *inspectable*
`[invalid …]` outcome — NOT the control-flow err sentinel `[err …]` (code.md
§9.1). A validation report is the validator's primary deliverable: data the
caller iterates, counts, and renders. Modeling it as `[err …]` would make it
**auto-propagate** through the argument of every inspection call (the err-value
convention, code.md §9.2) — so `errors-of` / `violation-paths` / `[$count …]`
could never receive a *failure* result. `[invalid …]` is ordinary data: it
never propagates, so the §3.3/§3.4 inspection API works uniformly on success and
failure. (A *malformed schema* — distinct from a value that fails validation —
still raises a genuine control-flow `[err code=cx-err:CXER16xx …]`.) This is the
general rule: **`[err]` is reserved for abort-and-propagate control-flow failure;
a function whose job is to report problems *as data* — a validator, linter,
diff, type-checker, assertion collector — returns a distinct inspectable
outcome, never the `[err]` sentinel.**

Each violation carries:

- `code=` — machine-readable violation kind (§2.3).
- `path=` — a **CXPath** locating the offending value. Directly consumable by `select` and `[?modify]` for re-inspection or repair; root violations carry `/`, nested fields carry their step path (`/address/zip`).
- `expected=` — what the schema required.
- `got=` — what the value actually was.
- `message=` — human-readable description.

### §2.3. Violation codes

| Code | Triggered when |
|---|---|
| `TYPE_MISMATCH` | Value's CXDM kind doesn't match `type=` |
| `PATTERN_MISMATCH` | String value fails `pattern=` regex |
| `MIN_VIOLATION` | Numeric value below `min=` |
| `MAX_VIOLATION` | Numeric value above `max=` |
| `MIN_LENGTH_VIOLATION` | String/sequence shorter than `min-length=` |
| `MAX_LENGTH_VIOLATION` | String/sequence longer than `max-length=` |
| `REQUIRED_MISSING` | Required field absent |
| `ENUM_MISMATCH` | Value not in the `[enum …]` member set |
| `SCHEMA_NOT_FOUND` | Named schema reference doesn't resolve |
| `UNKNOWN_FIELD` | `strict=true` schema sees extra fields |
| `NESTED_VIOLATION` | Nested-element validation produced its own violations (path is the parent path) |
| `CUSTOM_VIOLATION` | A `validate-with=` validator rejected the value without itself returning a `[violation …]` |

## §3. Public function surface

### §3.1. Validate against inline schema

```
[?def validate-shape scope=public pure [returns element] ($value::any $schema::element) ...]
```

Validate `$value` against the inline `$schema`. Returns `[ok $value]` on success or `[invalid [violation …] …]` on failure (§2.2). **Pure**: same value + schema always produce the same result.

```cx
[?let [= $result [$validate:validate-shape
                   [user [email "alice@example.com"] [score 87]]
                   LEAD_SCHEMA]]
  [?match $result
    [case [ok $v] [?str "valid: {$v/email}"]]
    [else [?str "invalid: {$result/violation/@field} failed"]]]]
```

### §3.2. Validate against named schema

```
[?def register-schema  scope=public [returns string]  ($name::string $schema::any) ...]
[?def validate-against scope=public [returns element] ($value::any $schema-ref::string) ...]
```

**Registration (stream 16 W4, L63 — the re-rule):** names are HINTS,
hashes are IDENTITY. `register-schema` binds the local `$name` to the
schema's content-hash (SHA-256 over strict-canonical text — the E2
identity), retains the schema text, and returns the hash hex (the
registration receipt). `$schema` is a `[schema …]` element value or a
string of schema text (either language — this module's inline
vocabulary or a `.cxs` document). Rebinding a name is allowed — a
hint-binding, not an identity; the last binding wins. When
`CX_SCHEMA_STORE` is set, registration also persists the verbatim
text to the content-addressed store (a cache-write; silent-degrade).

**Resolution:** `validate-against` resolves **name → hash →
content**, fail-closed at every hop: in-process bindings, then the
module's `cx.lock` `[schemas]` pins; content from the in-process
registry, then `CX_SCHEMA_STORE` (reads self-verify — content whose
hash does not match never resolves). Any failing hop raises
`CXER1600 E_VALIDATE_SCHEMA_NOT_FOUND` naming the hop. The resolved
content's OWN root selects the engine: a `[schema …]` root without
`of=` validates via §3.1's record path (custom validators included);
an `of=`-bearing root is a `spec/03-approved/core/schema.md` document schema —
diagnostics map onto the same `[ok …]` / `[invalid [violation …]]`
result vocabulary (§3.3 inspection works on both).

**Purity:** both verbs are IMPURE by construction — registration
writes the process registry and resolution reads a rebindable
binding; a `pure` marker would make the read cacheable (computation
identity), which is unsound. (The pre-W4 `pure` spelling is
superseded.)

### §3.3. Result inspection

```
[?def is-ok       scope=public pure [returns bool]              ($result::element) ...]
[?def errors-of   scope=public pure [returns [sequence element]] ($result::element) ...]
```

`is-ok` is true iff `$result` is `[ok …]` (false for `[invalid …]`). `errors-of` returns the sequence of `[violation …]` children of an `[invalid …]` result, or empty for `[ok …]`.

### §3.4. Composition helpers

```
[?def violation-paths    scope=public pure [returns [sequence string]] ($result::element) ...]
[?def violation-messages scope=public pure [returns [sequence string]] ($result::element) ...]
```

Project the `path=` and `message=` field of each violation.

### §3.5. Record-schema vocabulary

Scalar keywords are attributes; structured vocabulary is a **child element** (attributes are strictly scalar, §1.2):

| Keyword | Position | Evaluated as |
|---|---|---|
| `type="T"` | `[field …]` | match value's CXDM kind against `T` (§4.5) |
| `pattern=RE` | `[field …]` | RE2 full-match on string value (§4.4) |
| `min=` / `max=` | `[field …]` | numeric bounds |
| `min-length=` / `max-length=` | `[field …]` | string/sequence length bounds |
| `[enum v …]` child | `[field …]` | membership test — members are the child's items (`[enum "red" "green" "blue"]`) |
| `required=` (default) / `optional=true` | `[field …]` | presence policy (§4.2) |
| `[schema …]` child | `[field type="element"]` | nested validation (§4.3) |
| `strict=true` | `[schema …]` | reject undeclared fields (§4.1) |
| `validate-with=FN` | `[field …]` **or** `[schema …]` | custom validator (§3.6) |
| `[extends $BaseSchema]` child | `[schema …]` | field-set inheritance (§3.7); the child's single item is the base-schema **value** (`$`-bound or inline `[schema …]`) |

The scalar constraints are the vocabulary shared with [`spec/03-approved/core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) (§1.2). `validate-with=` and `[extends …]` are record-validator extensions.

### §3.6. Custom validators — `validate-with=FN`

`validate-with=FN` attaches a user `[?def]` to a field or schema:

- **Field-level** — `[field name="…" … validate-with=FN]`. `FN` takes the field value; returns `true` / `[ok]` / `false` / `[violation …]`.
- **Record-level** — `[schema … validate-with=FN]`. `FN` takes the whole value; returns an ok signal or a **sequence of violations** for cross-field rules (e.g. "`end-date` > `start-date`"). Empty sequence / `true` / `[ok]` = ok.

`FN` **MUST** be `pure` (`validate-023`). An impure `validate-with=` is a malformed schema (`CXER1603 E_VALIDATE_SCHEMA_MALFORMED`).

```cx
[?def even-score pure [returns bool] ($v::int)
  [= [$mod $v 2] 0]]

[?def dates-ordered pure [returns [sequence element]] ($rec::any)
  [?if [$time:is-after $rec/start-date $rec/end-date]
    [then [violation code="CUSTOM_VIOLATION" path="/end-date"
                     message="end-date must be after start-date"]]]]

[?const BOOKING_SCHEMA [schema validate-with=dates-ordered
  [field name="score"      type="int"      validate-with=even-score]
  [field name="start-date" type="datetime"]
  [field name="end-date"   type="datetime"]]]
```

Field-level validators run **after** the field's declarative constraints (skipped if the field already failed). Record-level validators run **last**, after all per-field validation.

### §3.7. Schema composition — `[extends …]`

`[schema [extends $BaseSchema] [field …] …]` includes all of `$BaseSchema`'s fields plus the inline ones. A child field whose `name=` equals a base field's `name=` **replaces** the base declaration wholesale. The `[extends …]` child's **single item** is a **value reference** to the base schema: a `$`-bound name (`[extends $BASE]`, the idiomatic way to reference a bound `[?const]`/`[?let]` schema value) or an inline `[extends [schema …]]`. A bare word (`[extends Base]`, no `$`) is a literal symbol — not a value reference — and resolves to no base schema (`CXER1603`).

```cx
[?const BASE_ENTITY_SCHEMA [schema
  [field name="id"         type="string"   pattern="[0-9a-f-]{36}"]
  [field name="created-at" type="datetime"]]]

[?const CONTACT_SCHEMA [schema [extends $BASE_ENTITY_SCHEMA]
  [field name="email" type="string" pattern=".+@.+\..+"]
  [field name="phone" type="string" optional=true]]]
```

A record-level `validate-with=` on the base **also fires** under extension (both run). Cycles in an `[extends …]` chain are malformed (`CXER1603`). The retired `extends=` attr spelling is a malformed schema (`CXER1603`) with a migration hint (§1.2).

Intersection / union composition are deferred (§7); record-level `validate-with=` covers many use cases.

### §3.8. Member enumeration — `enum-values` — RULED: EN-3

```
[?def enum-values scope=public [returns sequence] ($schema-ref::string $type-name::string) ...]
```

Returns the declared members of the named type's `[enum …]`, in
**declared order** and **kind-faithful**: an atom domain yields atoms, an
int domain ints, a string domain strings.

```cx
[?lib 'cx-stdlib/validate']
[$validate:enum-values 'Jobs' 'status']
```

For a `Jobs` schema declaring `[type status::atom [enum :ok :err
:pending]]`, that yields the sequence `(:ok, :err, :pending)`.

Kind-faithfulness is the load-bearing part, not a nicety. `:ok` and
`'ok'` are distinct values (`cxdm.md` §5.1) and `[?match]`'s rule 8 is
type-strict, so a member taken from `enum-values` must be the *same
value* the enum declares or it will not match the corresponding
`[case :ok …]` arm. Returning a stringly-typed sequence would be the
implicit bridging EN-5's R6 refuses by name.

**Resolution** is `validate-against`'s own **name → hash → content**
walk (§3.2, §13.3 of `schema.md`), fail-closed at every hop —
`CXER1600`, naming the hop. This is the RUNTIME registry surface, and it
is deliberately distinct from the LOAD-TIME program schema scope that
`[of TypeName]` and the `[:TypeName …]` guard resolve against
(`code.md` §5.4.1): that scope excludes the runtime registry, because
load-time meaning may not depend on runtime mutation order.

**Enumerable domains.** An `[enum …]` of any scalar kind, plus `bool`
(`true`/`false`) and `null`.

**A type carrying no `[enum …]` refuses** with `CXER1606`, naming the
type's actual shape:

```
E_VALIDATE_NOT_AN_ENUM: type `plain` in schema `Jobs` declares :string
and no [enum …] — there is no declared member set to enumerate
```

This is a **category error, never an empty sequence**. An empty sequence
would assert "this enum has no members" — a different and false claim;
the caller asked an enum question of a non-enum type. `[or T…]` types
refuse the same way: their members are TYPES, not values, and the
schema-as-data navigation story covers them.

**Why a verb at all.** A `.cxs` is an ordinary CX document and is
already navigable as data, but that path runs through the `name::T`
ascription surface — real friction for the one idiom every enum consumer
wants. EN-3 pays for exactly one verb so "the idiom" has one obvious
spelling; the general navigation capability is unchanged and is what the
primer teaches.

## §4. Edge cases and policy details

### §4.1. Strict vs lax fields

Default schemas are **lax**: unknown fields are ignored. `strict=true` raises `UNKNOWN_FIELD`.

```cx
[schema strict=true [field name="email" type="string"]]
```

### §4.2. Optional fields

Fields default to **required**. `optional=true` opts in:

```cx
[field name="phone" type="string" optional=true]
```

Missing optional fields produce no violation.

### §4.3. Nested schemas

`type="element"` with a `[schema …]` child enables nested validation:

```cx
[field name="address" type="element" [schema
  [field name="street" type="string"]
  [field name="city"   type="string"]
  [field name="zip"    type="string" pattern="^\d{5}(-\d{4})?$"]]]
```

The field element **is** the nested record: its child elements are the nested fields, so `[rec [address [street "x"] [zip "12345"]]]` validates against the schema above (`validate-058`). A field whose body carries a scalar is not element content and answers `TYPE_MISMATCH`.

The retired `schema=` attr spelling is a malformed schema (`CXER1603`) with a migration hint (§1.2).

Nested violations propagate up with their `path=` CXPath extended by the nesting step (`/address/zip`). The propagated path remains a well-formed CXPath, directly consumable by `select` / `[?modify]`.

### §4.4. Regex patterns

`pattern=` uses RE2 syntax — same engine as `cx-stdlib/re` (RE2 capability bit per [`spec/03-approved/core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md)). Patterns compile once per schema use; reuse is cached internally.

### §4.5. Type coverage

| Type | Matches CXDM kind |
|---|---|
| `"string"` | string scalar |
| `"int"` | int scalar **only** — a float (even integral like `3.0`) is rejected (§4.5.1) |
| `"float"` | float scalar **and** int (lossless int↦float widening, §4.5.1) |
| `"number"` | int **or** float |
| `"bool"` | bool |
| `"bytes"` | bytes |
| `"date"` | date |
| `"datetime"` | datetime |
| `"duration"` | duration (per `cx-stdlib/time`) |
| `"atom"` | atom |
| `"element"` | element |
| `"sequence"` | sequence |
| `"array"` | array |
| `"map"` | map |
| `"any"` | always matches |
| `"null"` | only null |

A `type=` not in this set raises `CXER1601 E_VALIDATE_TYPE_UNKNOWN`.

#### §4.5.1. Type coercion: asymmetric int↦float widening

`type="float"` **accepts** an int (lossless widening). `type="int"` **rejects** a float — including `3.0` — because narrowing float↦int loses information in general and conflates two distinct CXDM scalar kinds. Mirrors the language's math promotion rule (int widens to float, never the reverse).

For "any integral number, including `3.0`", use `type="number"` plus a `validate-with=` check:

```cx
[?def is-integral pure [returns bool] ($v::number)
  [= $v [$floor $v]]]

[field name="quantity" type="number" validate-with=is-integral]
```

### §4.6. Custom-validator semantics

- **Purity enforced**: the referenced `[?def]` MUST carry `pure`; otherwise `CXER1603` (`validate-023`).
- **Ordering**: field-level validators run after declarative constraints (skipped if already failed); record-level runs last.
- **Return-to-violation mapping**: `true` / `[ok]` / empty sequence → no violation. `false` → one `CUSTOM_VIOLATION` at the field's CXPath (record-level: `/`). A returned `[violation …]` is surfaced verbatim with `path=` back-filled if omitted.

### §4.7. `[extends …]` semantics

- **Base resolution**: the `[extends …]` child's single item is a value reference — `[extends $BASE]` (the evaluator substitutes the bound schema value in the user's env) or an inline `[extends [schema …]]`. A bare word (no `$`) is a literal symbol carrying no schema → `CXER1603`.
- **Merge**: child's effective field set is base's fields plus child's inline fields, resolved at schema-evaluation time. The `[extends …]` child is consumed by the merge (it is not a field).
- **Override by name**: child field with matching `name=` replaces the base declaration wholesale.
- **Schema-root keywords**: `strict=` and child-level `validate-with=` apply to the merged set; base-level `validate-with=` also fires.
- Single-inheritance; cycles malformed (`CXER1603`).

## §5. Error codes (CXER block 1600–1609)

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER1600` | `E_VALIDATE_SCHEMA_NOT_FOUND` | `validate-against` — any failing resolution hop: unknown name, unpinned hash, or store content failing hash self-verification (fail-closed; the hop is named in the message) |
| `CXER1601` | `E_VALIDATE_TYPE_UNKNOWN` | Schema declares a `type=` not in §4.5 |
| `CXER1602` | `E_VALIDATE_PATTERN_INVALID` | Schema declares a `pattern=` that doesn't compile under RE2 |
| `CXER1603` | `E_VALIDATE_SCHEMA_MALFORMED` | Schema structure invalid (bad shape, impure `validate-with=`, `[extends …]` cycle, retired `enum=`/`schema=`/`extends=` attr spelling) |
| `CXER1604` | `E_VALIDATE_ENUM_INVALID` | An `[enum …]` member is non-comparable |
| `CXER1605` | `E_VALIDATE_NESTED_DEPTH` | Nested-schema recursion exceeds implementation-defined limit (≥ 64) |
| `CXER1606` | `E_VALIDATE_NOT_AN_ENUM` | `enum-values` (§3.8) — the resolved type declares no `[enum …]` (a plain scalar, an `[or T…]`, a container): a CATEGORY error naming the actual shape, never an empty sequence (RULED: EN-3) |

**Minimum nesting depth.** Implementations MUST accept at least 64 levels of nested-schema recursion in `validate` / `validate-shape` without raising `CXER1605` (`validate-057`). An implementation MAY raise `CXER1605` only beyond an implementation-defined limit, and that limit MUST be ≥ 64 (`validate-057`). Consequently, `CXER1605` is guaranteed observable only at nesting depths exceeding 64; at depths ≤ 64 a conforming implementation never raises it.

## §6. Conformance fixtures

Under `conformance/stdlib/validate.cxd`:

- **Type matrix**: each `type=` from §4.5 validates a matching value to `[ok …]` and a non-matching value to `[invalid [violation code="TYPE_MISMATCH" …]]`.
- **Pattern**: valid + invalid email against `pattern=".+@.+\..+"`.
- **Min/max numeric**: in-range, below-min, above-max.
- **Min/max length**: strings and sequences.
- **Required vs optional**: missing required → `REQUIRED_MISSING`; missing optional → no violation.
- **Strict vs lax**: unknown field → `UNKNOWN_FIELD` under `strict=true`; ignored otherwise.
- **Nested schema**: violations bubble up with extended paths.
- **Retired attr spellings**: a collection-valued `enum=[…]` → `CXER0100` at construction; scalar-carried `enum=` / `schema=` / `extends=` → `CXER1603` with a migration hint.
- **Multi-violation**: value with two distinct violations produces both.
- **Named schema**: `register-schema` + `validate-against` round-trip ([ok]/[invalid]/rebind-last-wins/.cxs-content dispatch — validate-041..045); unregistered name → `CXER1600` (validate-032); lock-pin + store resolution and the poisoned-store fail-closed negative ride the V harness (stream 16 W4).
- **Member enumeration (§3.8)**: `enum-values` over atom / string / int domains in declared order (validate-049..051); the `CXER1606` category refusal for a non-enum type and for an `[or T…]` (validate-052/053); fail-closed resolution for an unknown type and an unregistered name (validate-054/055); and the kind-faithfulness round-trip — a member taken from `enum-values` matches its own `[case :ok …]` arm (validate-056).
- **Composition helpers**: `errors-of` / `violation-paths` / `violation-messages` projections.
- **CXPath `path=`**: feeding `path=` to `select` returns the offending value; `[?modify]` repairs it. Nested paths (`/address/zip`).
- **Type widening (§4.5.1)**: `type="float"` accepts int; `type="int"` rejects `3.0`; `type="number"` + `validate-with=` integral-check accepts `3` and `3.0`, rejects `3.7`.
- **Field-level `validate-with=`**: `false` → `CUSTOM_VIOLATION` at field path; returned `[violation …]` surfaced verbatim with path back-filled; impure validator → `CXER1603`.
- **Record-level `validate-with=`**: cross-field rule produces `CUSTOM_VIOLATION`; ok value produces none.
- **`[extends …]`**: child validates base + own fields; override replaces base; cycle → `CXER1603`; base record-level `validate-with=` still fires.

## §7. Open follow-ups

- ~~**Declarative `returns=SchemaRef` on `[?def]`**~~ — DISCHARGED
  (stream 16, L63): `SchemaRef` ≡ the E2 type identity `(element
  name, schema content-hash)`. `[returns Order]`, in a scope where
  `Order`'s schema is pinned (§3.2 registration / `cx.lock`
  `[schemas]`), IS `returns=SchemaRef` — the CLAUSE spelling stands,
  this attribute spelling is retired, zero new grammar
  (grammar.ebnf [152b] note). Enforcement under `--strict`
  (code.md §12.7.6).
- ~~**Schema-as-data registration `[?schema-register]`**~~ —
  DISCHARGED (stream 16 W4): registration ships as the
  `register-schema` VERB (§3.2). The deferred DIRECTIVE spelling is
  retired-before-birth: the §4.1 directive registry is
  one-form-per-act (the `chain`-alias retirement precedent) and
  registration is a stdlib act, not a language form — the verb is
  THE spelling.
- **Schema composition — intersection / union** — single-inheritance `[extends …]` ships currently; intersection / union deferred. Record-level `validate-with=` covers many use cases.
- **Convergence with `spec/03-approved/core/schema.md`** — opportunistic; not a blocker.
- **Per-language error message localization** — current messages are English; future `format-violations` with `locale=` localizes.

## §8. Cross-references

- [`spec/03-approved/core/schema.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/schema.md) — sibling document/element-tree validator; shares this document's scalar-constraint vocabulary (§1.2).
- [`spec/03-approved/stdlib/README.md`](README.md) — sub-package surface enumeration.
- [`spec/03-approved/core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md) — RE2 engine capability bit used for `pattern=` validation.
- [`spec/03-approved/core/code.md`](../core/code.md) §5.5 — CXPath as first-class value kind; violation `path=` values are CXPaths consumable by `select` / `[?modify]`.
- [`spec/03-approved/stdlib/re.md`](re.md) — RE2 regex engine that backs `pattern=`.
