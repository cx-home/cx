# `cx-stdlib/json` — JSON parse and emit

```cx
[module-meta name=json ring=1 tier=A status=current
  [standard ref='RFC 8259' title='JSON']]
```

**Status:** Current

Normative reference for the `cx-stdlib/json` sub-package.

---

## §1. Scope

`cx-stdlib/json` parses JSON (RFC 8259) into CXDM values and emits CXDM values back to JSON. Two parse modes (strict, lenient) and three emit modes (canonical, pretty, compact).

Distinct from [`cx-stdlib/format`](format.md) (CX-to-CX emission) and [`spec/03-approved/core/conversions.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md) (cross-format Document-level CLI conversion); this module is the in-program library form.

## §2. CXDM ↔ JSON mapping

The data subset round-trips ceremony-free; elements are the explicit special case.

| JSON | CX |
|---|---|
| `null` | `null` scalar |
| `true` / `false` | `bool` scalar |
| Integer | `int` scalar when it fits int64, `bigint` beyond (per §3.1 `number-mode`, §4.1) |
| Float | `float` scalar (per §3.1 `number-mode`) |
| String | `string` scalar |
| `[1, 2, 3]` | `array` value |
| `{"k": v}` | `map` value |

**Parse is lossless.** A JSON object parses to a CX `map`; a JSON array to a CX `array`; scalars to scalars — every ordinary JSON value round-trips exactly. The one exception is the **`named` element encoding** below: an object whose keys are exactly a subset of `{$tag, $attrs, $children}` with `$tag` present — and whose `$attrs` values are all scalars — is parsed back into the CX **element** it encodes (the parse inverse of lossless emit), so `parse(emit(el, {lossless: true})) ≡ el`. The conversion lane ([`spec/03-approved/core/conversions.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md)) extends this encoding to a full document envelope with additional reserved `$`-keys; those extended shapes are reconstructed by the conversion importer, not by this module's `parse`, which reads them as plain maps.

A CX **element** has no idiomatic JSON counterpart, so `emit` is lossy-by-default and lossless-on-demand (matching conversions.md §0.2):

- **Default (lossy, idiomatic):** an element emits **semantically** (conversions.md §2.2) — `[a 1]` → `{"a":1}`, `[server [host x]]` → `{"server":{"host":"x"}}`.
- **`{lossless: true}`:** an element emits via the `named` encoding `{"$tag":"name","$attrs":{...},"$children":[...]}`, which `parse` reconstructs exactly. There is exactly one lossless element encoding — no flat alternative.

CXDM values (`map`/`array`/scalar) emit directly to JSON in both modes.

## §3. Public function surface

### §3.1. Parsing

```
[?def parse           scope=public pure [returns any] ($s::string) ...]
[?def parse-with-opts scope=public pure [returns any] ($s::string $opts::map) ...]
[?def parse-bytes     scope=public pure [returns any] ($b::bytes) ...]
```

`parse` is strict: rejects trailing commas, unquoted keys, comments, NaN/Infinity. `parse-bytes` strips UTF-8 BOM and auto-detects UTF-16 with BOM.

Opts for `parse-with-opts`:

| Key | Default | Semantics |
|---|---|---|
| `lenient` | `false` | Accept trailing commas, JS comments, NaN/Infinity, unquoted keys; duplicate keys last-wins (§4.2) |
| `number-mode` | `"auto"` | `"auto"` — int if it fits int64, bigint beyond (§4.1), float on fraction/exponent; a fraction/exponent outside the finite float range raises `CXER3105`. `"all-float"` accepts as lossy float; `"string"` preserves source text; `"all-decimal"` exact via decimal (cap bit 11) |
| `max-depth` | `100` | Reject deeply nested input |
| `max-bytes` | `0` | 0 = unbounded |

The options key set is closed: a key not in this table is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `json-054`; RULED: GAPS-1).

### §3.2. Emitting

```
[?def emit            scope=public pure [returns string] ($value::any) ...]
[?def emit-pretty     scope=public pure [returns string] ($value::any) ...]
[?def emit-with-opts  scope=public pure [returns string] ($value::any $opts::map) ...]
[?def emit-bytes      scope=public pure [returns bytes]  ($value::any) ...]
```

`emit` produces canonical form: compact, map keys sorted, deterministic (useful for hashing JSON). `emit-pretty` uses two-space indent with map insertion order preserved.

Opts for `emit-with-opts`:

| Key | Default | Semantics |
|---|---|---|
| `indent` | `0` | 0 = compact, no whitespace |
| `sort-keys` | `false` | Sort map keys alphabetically |
| `ensure-ascii` | `false` | Escape non-ASCII as `\uXXXX` |
| `trailing-newline` | `false` | Append final `\n` |
| `lossless` | `false` | Emit CX elements via the `named` `$tag`/`$attrs`/`$children` encoding (round-trips exactly via `parse`) instead of idiomatic semantic JSON (§2) |
| `nan-handling` | `"null"` | `"null"` / `"string"` / `"error"` (raise `CXER3104`) |

The options key set is closed: a key not in this table is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `json-054`; RULED: GAPS-1).

Elements always emit via the `named` encoding (§2); there is no shape opt.

### §3.3. Streaming

```
[?def parse-stream  scope=public pure [returns [sequence any]]    ($input::[sequence string]) ...]
[?def parse-many    scope=public pure [returns [sequence any]]    ($s::string) ...]
[?def emit-stream   scope=public pure [returns [sequence string]] ($values::[sequence any]) ...]
```

`parse-stream` consumes JSONL/NDJSON: each input element MUST be exactly one complete JSON value (line-splitting is the producer's responsibility) (`json-034`, `json-052`, `json-053`). `parse-many` parses a single string containing multiple whitespace-separated JSON values using JSON-aware boundary detection. `emit-stream` yields one newline-terminated record per value.

### §3.4. Validation

```
[?def is-valid scope=public pure [returns bool] ($s::string) ...]
```

True iff `s` is valid JSON (strict mode): exactly the question strict `parse` answers, at the same boundary — the `max-bytes` cap and the encoding policy of conversions.md §0.4, so a leading UTF-8 byte order mark is tolerated by both (RFC 8259 §8.1) and `is-valid` is never false where `parse` answers a value (cx-private#1868 §5).

## §4. Edge cases and policy

### §4.1. Number precision

A number is RFC 8259 §6's grammar in both modes — `int = zero / ( digit1-9 *DIGIT )`, `frac = "." 1*DIGIT`, `exp = e [ minus / plus ] 1*DIGIT` — so a leading zero before a digit (`012`), a point or an exponent marker with no digit after it (`1.`, `1e+`) and a missing integer part (`-.5`) raise `CXER3100`; lenient's relaxations (§3.1) are not number spellings (cx-private#1868 §1). Inside a string a raw U+0000..U+001F raises `CXER3100` in both modes (RFC 8259 §7), and a `\u` escape of a surrogate that is not one half of a pair — high or low — raises `CXER3100` `unpaired surrogate`: no cx string holds bytes that are not UTF-8 (cx-private#1868 §2, §4).

`number-mode "auto"` parses an integer literal as `int` if it fits int64; a number with fractional or exponent part as `float`. An integer literal whose magnitude exceeds int64 parses exactly as a `bigint`, as cx source reads the same numeral — never a lossy float, never a refusal; `emit` writes a `bigint` back as the bare JSON numeral, so the integer round-trips (json-010, json-055, json-056, json-057; GAPS-1, cx-private#1813 §1). A number with a fractional or exponent part whose magnitude lies outside the finite float range raises `CXER3105 E_JSON_NUMBER_OUT_OF_RANGE` (§4.4) — no silent promotion to infinity (json-010a, json-058); read it exactly with `"all-decimal"`, or as text with `"string"`.

### §4.2. Duplicate keys

Strict mode (default) raises `CXER3106 E_JSON_DUPLICATE_KEY` on a duplicate object key. Lenient mode resolves last-value-wins.

The refusal is deliberate, though RFC 8259's grammar admits a repeated name: RFC 8259 §4 names refusing as one of the behaviors implementations have, RFC 7493 (I-JSON) §2.3 requires unique names, and last-value-wins in strict mode would let two readers of one text see different values (the parser-differential class). A caller that must read such input says `lenient: true` (cx-private#1868 §3, ruled (b)).

### §4.3. Element round-trip

`parse(emit(v))` structurally equals `v` for any in-domain CX value: data subset round-trips with no special encoding, elements round-trip via the `named` encoding.

### §4.4. Special float values

JSON has no NaN or Infinity. Default emits as `null`; configurable via `nan-handling`. A non-finite float can only reach the emitter across the FFI boundary; `nan-handling="error"` (`CXER3104`) guards that case. It is **not** reachable from pure CX arithmetic, which raises `CXER0101` first (CX floats are finite-only — see [`code.md`](../core/code.md) §6.5).

### §4.5. UTF-8 in output

Non-ASCII emits as-is by default; `ensure-ascii=true` escapes to `\uXXXX`.

### §4.6. Non-JSON-emittable values

The JSON-emittable kinds are exactly those with a §2 mapping: `null`, `bool`, `int`, `float`, `string`, `array`, `map`, and `element` (via the `named` encoding). Every other CXDM kind has no JSON counterpart and raises `CXER3103 E_JSON_UNSUPPORTED_VALUE` when `emit` encounters it. This includes the `atom`, `bytes`, `date`, and `datetime` scalar kinds, and any other non-JSON scalar or kind enumerated in [`cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) (e.g. `sequence`). `CXER3103` is raised on first encounter, whether the value is the emit root or nested within an `array`, `map`, or element child.

## §5. Error codes

Refusals follow the codec-contract shape (codec.md — code + named class +
location): `cx-err:CXER31xx E_JSON_<CLASS>: <line>:<col>: <message>`.
The `<line>:<col>` segment names where the parser stood when it refused,
in the input's own coordinates; refusals that are whole-input properties
with no position (`E_JSON_BYTES_EXCEEDED`, the encoding-boundary refusals
of conversions.md §0.4) omit the segment.

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER3100` | `E_JSON_MALFORMED` | `parse` on unparseable input |
| `CXER3101` | `E_JSON_DEPTH_EXCEEDED` | Nested input exceeds `max-depth` |
| `CXER3102` | `E_JSON_BYTES_EXCEEDED` | Input exceeds `max-bytes` |
| `CXER3103` | `E_JSON_UNSUPPORTED_VALUE` | `emit` on a non-JSON-emittable value (`atom`, `bytes`, `date`, `datetime`, …; §4.6) |
| `CXER3104` | `E_JSON_NAN_DISALLOWED` | `nan-handling="error"` and value contains NaN/Infinity — an FFI-boundary guard; not reachable from pure CX arithmetic (code.md §6.5) |
| `CXER3105` | `E_JSON_NUMBER_OUT_OF_RANGE` | `parse` under `number-mode="auto"` or `"all-float"` on a fraction/exponent outside the finite float range (§4.1, §4.4); an out-of-int64 integer is a `bigint`, not this refusal (cx-private#1813 §1) |
| `CXER3106` | `E_JSON_DUPLICATE_KEY` | `parse` in strict mode on object with duplicate key (§4.2) |

## §6. Conformance fixtures

Under `conformance/stdlib/json.cxd`:

- JSON Test Suite (Seriot): every `y_` file parses except `y_object_duplicated_key` and `y_object_duplicated_key_and_value`, a declared departure (§4.2); every `n_` file is refused with a §5 code — `CXER3100`, or `CXER3101` for the nestings deeper than the default `max-depth` of 100; `i_` cases per documented policy: a lone surrogate escape refuses (§4.1), a leading UTF-8 byte order mark is tolerated by `parse` and `is-valid` alike (§3.4), a fraction below the float range reads as `0.0`. The suite runs in cx-home/cx-examples `conformance/jsontestsuite/`; `json-gap-286` .. `json-gap-290` here carry its classes (cx-private#1868).
- Round-trip: scalar / array / object round-trip exactly.
- Data subset is element-free: JSON object → CX `map`; plain data emits without `$tag`/`$attrs`/`$children`.
- Element round-trip via `named` encoding preserves tag, attributes, and children.
- Number modes: an out-of-int64 integer reads as a `bigint` under `"auto"` and emits back as the bare numeral; a fraction outside the float range raises `CXER3105`; `"all-float"` lossy; `"string"` preserves exactly; `"all-decimal"` exact (cap bit 11).
- Duplicate keys: strict raises `CXER3106`; lenient last-wins.
- Lenient mode: trailing commas, JS comments, unquoted keys accepted.
- NaN handling: `"null"` / `"string"` / `"error"` behave as specified.
- UTF-8 output: non-ASCII as-is; `ensure-ascii=true` escapes correctly.
- Streaming JSONL: `parse-stream` + `emit-stream` correct; `parse-many` splits concatenated/pretty-printed input.
- BOM: UTF-8 stripped; UTF-16 auto-detected.
- Pretty: indentation correct; insertion order preserved.

## §7. Cross-references

- [`spec/03-approved/core/conversions.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md) — cross-format Document-level conversion (CLI).
- [`spec/03-approved/stdlib/format.md`](format.md) — CX-to-CX emission.
- [`spec/03-approved/stdlib/csv.md`](csv.md) — sibling cross-format module.
- RFC 8259.
