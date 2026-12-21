# CX Canonical Form Specification

**Status:** Current.

This document defines canonical forms for CX across every output format. Two
implementations are conformant if and only if they produce byte-identical
canonical output for any valid input. Canonical form is the basis for the
cross-binding parity matrix (see `../misc/parity-matrix.md`), content-addressable
hashing, signed configuration bundles, and stable diffs.

This spec is normative. Where it conflicts with format-specific specs
(`grammar.ebnf`, `conversions.md`), this document wins for canonical-mode
output; format-specific specs govern non-canonical output.

**Implementation status.** §§1–4 and §§11.2–11.4 — canonical form over CX text
and over the binary form — are implemented and conformance-tested. The
per-format emission canonicals of §§5–10, and the emitter `canonical` flag they
land through, are **reserved: specified, not implemented**. Read §4a before
relying on any claim in those sections.

---

## 1 — Two canonical forms

CX defines two canonical forms, intended for different use cases. Tools and
APIs must clearly distinguish which form they produce.

### 1.1 Lossless canonical

Preserves every node in the source: comments, anchors, aliases, merges,
CXDirectives, BlockContent, RawText, processing instructions. Normalizes only
*presentation*: whitespace, indent, quoting, number formatting, attribute
ordering within their declared category.

**Secret values are the one exception** (`cxdm.md` §12): a secret's *value* is
redacted to `'‹redacted›'` unless the emitter holds the `secret-reveal`
capability, so a document containing un-declassified secrets is not losslessly
recoverable — by design. The secret-ness metadata, the value's type, and node
structure are preserved; only the value is withheld. Such output is then a
**lossy, safe projection**, not the lossless form.

Use cases:
- `cx fmt` — opinionated formatter for source files.
- Diff stability across edits that don't change data.
- Code review: reviewers see only meaningful changes.

Property: `fmt(fmt(x)) == fmt(x)` for any valid `x` (idempotent).

### 1.1a Idiomatic layer

Lossless-canonical presentation decomposes into two layers:

- **Idiomatic** — syntax-usage normalization that preserves the node tree
 AND the author's layout: the quote hierarchy (§2.3), glued type annotations
 (`name::T`), head-dispatch call form (`[$fn …]`), atom rendering, number
 formatting. A tool MAY apply only this layer (`cx fmt --profile=idiomatic`)
 to normalize syntax without reflowing whitespace.
- **Layout** — whitespace, indent, line-wrapping, blank-line policy (§2.1–2.2).

So `lossless canonical = idiomatic + a fixed, version-stable layout`, and
`strict canonical (§1.2) = lossless − presentation/comments + data
normalization`. Formatting is **presentation-only** — it never changes data or
the node tree (changing those is a *transform*, e.g. `[?modify]`). Named and
custom formatting profiles compose these layers declaratively; see
`formatting.md`.

### 1.2 Strict canonical

Reduces input to *data-equivalence form*. Strips comments, expands anchors and
aliases, resolves merges, removes presentation-only directives, normalizes
date offsets to UTC. Two CX documents have identical strict canonical bytes if
and only if they encode the same data.

Use cases:
- `cx hash` — content-addressable hashing (SHA-256 of strict canonical bytes).
- Signed configuration: sign the strict canonical bytes; verify after canonicalizing.
- Deduplication keyed on data, not file bytes.
- Equality check (`cx eq a.cx b.cx`).

Property: lossy by design. Canonical form preserves data; presentation is
discarded. Recovery from strict canonical form to original source is not
possible.

### 1.3 Validity precondition

Canonical form is defined only on *valid* CX input. A document containing NaN,
Inf, duplicate keys, integer overflow for the declared type, or other
spec-defined errors has no canonical form — canonicalization fails with an
error. See `../misc/parity-matrix.md` §Error policies.

### 1.4 Identity tiers

Content-addressed identity is two-tier; both tiers are first-class.

- **Tier 1 — data identity.** The strict canonical bytes (§1.2). This is the
  universal content-address: `cx hash`, signing, dedup, and equality all key on it.
  Strict canonicalization is type-driven — unordered constructs normalize
  (map keys, §2.11.1), ordered constructs are preserved (sequences/arrays §2.11.1,
  element attributes and children §2.1), and presentation is discarded (§2.8–2.9,
  §2.6–2.7). Tier-1 is always computed and is the storage/round-trip identity.

- **Tier 2 — code identity.** A *further* normalized identity for content-addressed
  CX code: binder-alpha-normalized, comment-insensitive, and
  dependency-resolved-by-hash, so semantically equal definitions collide regardless
  of bound-variable names or formatting. Tier-2 is an **additional** key, computed
  only in an opt-in code namespace, never conflated with Tier-1. Its normalization
  is defined normatively by [`code-identity.md`](code-identity.md); this section
  reserves the tier and its non-conflation guarantee.

Attribute order is **never** a normalization axis in either tier (§2.1).

**Address purity (the #82 closure precedent, made normative here at the
2026-08-20 SPR-4 retirement of the set-identity sketch):** an address is a
pure function of canonical bytes. No schema, profile, or policy input may
participate in identity — reproducing an address MUST never require knowing
which policy was in force at hash-time (`idh-036`). Any semantic-equality notion beyond
canonical bytes (set-equality of sequences, alpha-equivalence beyond the
Tier-2 code namespace, …) may exist only as a DERIVED, rebuildable index
whose normalization profile is explicit stored data — never as an input to
the address.

---

## 2 — Text CX canonical (lossless)

The `cx fmt` command produces lossless canonical text CX. All rules below
apply.

### 2.1 Element ordering

| Aspect | Rule |
|---|---|
| Top-level node order | Source order; never reordered. |
| Children of an element | Source order; never reordered. |
| ElementMeta order within an element | `AnchorDef? MergeRef? IdDecl? TypeAnnotation? Attribute*` (per grammar [51]). |
| Attribute order within `Attribute*` | Source insertion order; never sorted. |
| Multi-document order | Source order; never reordered. |

Source order is preserved because order carries semantics in CX. Reordering
would change meaning.

### 2.2 Whitespace

| Aspect | Rule |
|---|---|
| Indent | Two ASCII spaces per nesting level. No tabs. |
| Inter-attribute whitespace | Exactly one ASCII space. |
| Whitespace around `=` in attributes | None: `name=value`, never `name = value`. |
| Whitespace before `]` | None when body inline; one newline + correct indent when body multi-line. |
| Element-with-children layout | Newline after element open; one child per line; closing `]` on its own line at parent indent. |
| Element-with-inline-body layout | When body is a single Scalar, single Text token, or short array (< 80 chars total line length), keep on one line. |
| Trailing whitespace on any line | None. |
| Blank lines between top-level elements | Preserved if present in source (lossless); collapsed to single blank if multiple. |
| Trailing newline at file end | Exactly one LF. |

### 2.3 Quoting

Quoting follows the **idiomatic hierarchy** `bare > single > double` (§1.1a):
prefer no quotes; quote with single quotes when needed; use double quotes only
when they avoid escaping a `'`. Triple-quoting is reserved for multiline values.

| Aspect | Rule |
|---|---|
| Bare strings | Used when value is BareChar-eligible (no whitespace, `[`, `]`, `=`, `'`, `"`; `=` is position-sensitive — at attribute-value position an interior `=` stays bare, `e=a=b` (core.cxd 051), because the parser takes the value to the next delimiter, while at body and collection-item position a string containing `=` quotes, since its bare image `NAME=…` would re-read as an attribute, and a string that LEADS with `=` quotes in every position; RULED: 1453-a) AND does not match an auto-typing literal — the lexicon's full auto-typing set: number (including underscore-grouped and over-i64 bigint forms), bool, null, date, datetime, duration, period, atom, hex. A string whose bare image would re-parse as any typed scalar quotes, in every position (element body, attribute value, collection item, map value). A BODY string whose image LEADS with a structural sigil — `+` `-` `*` `@` `#` `$` — always quotes (`$` since I1 row 9: a bare delimited `$name` is the variable HOLE, so the STRING "$name" spells `'$name'` — different bytes, different address). In **collection-ITEM position** (a `(…)` item, a `{k: v}` value) the bare set is narrower and is defined ONCE by [`code.md`](code.md) §11.1a **R6** (RULED: 831-1a′): the image must re-read as the same string in BOTH readings, so a single interior space, `.`, or `:` quotes there even though a BODY text run keeps them bare. The data emitter and the program result renderer share that one implementation. The rule binds the READERS too (#1420): in that position a bare image inside the bare-safe set READS BACK as a **string**, never an atom and never a text run, in BOTH readings — which is what "re-reads as the same string" asserts, and without it `('staff','admins')` canonicalizes to `(staff, admins)` and comes back as one coalesced text run. In **array-literal position** a bare item re-reads as a TEXT node, never a string, so a STRING array item is always quoted (`['<=x', '.', '//variant']`) and a TEXT item stays bare only where it re-reads as the same Text — never a bare name, never an image the reader takes for an element head in the first slot ([`code.md`](code.md) §11.1a R3; RULED: STREAM-1, cx-core-data#4; core.cxd 082, operator_heads.cxd oph-409). |
| Single-quoted | `'...'` — the default form when quoting is required (value contains whitespace/special chars, or matches an auto-typing literal). |
| Double-quoted | `"..."` — used when the value contains a `'` but no `"`, so the apostrophe need not be escaped (e.g. `"can't"`). A value that is only a `'` is `"'"`. |
| Both `'` and `"` | Single-quoted with `\'` escape (the `"` needs no escape inside `'...'`) — the disambiguating tiebreak. |
| Triple-quoted | INPUT spelling only (I1 stream 12, L17/W-2): canonical NEVER emits a triple-quoted form (`038-triple-quoted`, `039-attr-triquote`) — multiline and control-bearing content escapes per §2.4 inside the ordinary quoted forms. The parser accepts `'''…'''` / `"""…"""` (lookahead-on-close §2.10.1) and the raw `r'''…'''` prefix (lexicon [L31a], data mode included since I1 L58). |
| Empty string | `''`. |

### 2.4 Escape sequences

Within single-/double-quoted text, the following escapes are emitted (triple-
quoted content is verbatim — §2.10.1 — and uses no escapes):

| Char | Escape |
|---|---|
| `\` | `\\` **only when re-escape is required for round-trip** (see below); otherwise verbatim |
| Active delimiter (`'` in `'...'`, `"` in `"..."`) | `\'` / `\"` |
| LF (U+000A) | `\n` |
| CR (U+000D) | `\r` |
| Tab (U+0009) | `\t` |
| Other C0 controls (U+0000–U+001F except above) | `\u00XX` |
| DEL (U+007F) | `\u007f` (lowercase hex, as the other C0 controls) |
| Other characters (including all printable Unicode) | Verbatim, as UTF-8. |

**Minimal backslash re-escape (bijection rule).** The parser's escape decode is
*lenient* (`lexicon.ebnf` §5 [L32], `code.md` §3.7): a backslash followed by a
byte that is NOT a recognized escape initial (`\ ' " n r t u U`) is kept
verbatim — both bytes survive — so regex patterns such as `'\d+'`, `'\w'`,
`'\.'` round-trip without doubling. Canonical emit mirrors this: a literal
backslash is doubled (`\\`) **only** when the following byte, **as written**, begins
a recognized escape — that byte is itself an escape initial (`\ ' " n r t u U`),
or it is a byte this table writes as an escape (LF, CR, Tab, another C0 control,
DEL, the active delimiter), whose own leading backslash would otherwise pair with
this one on re-read — or when the backslash is the final byte of the content
(where it would pair with the closing delimiter). The decision is made on the
emitted byte that follows, never the raw one: `x \<LF> y` is written
`'x \\\n y'`, not `'x \\n y'`, which reads back as backslash-n
(RULED: BSESC-1; fmt.cxd fmt-077, fmt-078, fmt-079, fmt-080, fmt-081, fmt-082,
fmt-083; core.cxd 055). A backslash the parser would pass through verbatim is
emitted unchanged. This is
the minimal re-escape that guarantees `parse(emit(x)) ≡ x` (conversions.md §1)
for every string scalar — including a value obtained by reading a *verbatim*
triple-quoted literal whose bytes contain `\` — while keeping the verbatim regex
surface intact. A blanket `\` → `\\` would be value-preserving too, but would
needlessly rewrite every regex literal (`'\d+'` → `'\\d+'`) and is therefore NOT
canonical.

`/` is never escaped. `\u` and `\U` escapes are used only when no shorter form
exists.

### 2.5 Numbers

| Aspect | Rule |
|---|---|
| Integer | Shortest decimal form. No leading zeros (except for `0` itself). No `+`. No underscores in canonical output (underscores in source are stripped). |
| Negative integer | `-` immediately before digits, no space. |
| Hex integer | Lowercase `0x` prefix. Lowercase hex digits. Used in canonical output only if source used hex form (lossless preserves intent); strict canonical converts all integers to decimal. |
| Float | Shortest round-trip decimal representation per Ryū algorithm, **always carrying an exponent** — see the next row. |
| Float scientific notation | **Always** (ruling 2b; restated by CO-12). Lowercase `e`; mantissa always carries `.`; the exponent prints bare — no `+`, no zero-padding. `1.5` images `1.5e0`, `100.0` images `1.0e2`. The exponent is not a size optimization, it is the kind's *self-description*: a bare fixed-point image like `1.5` IS the `decimal` kind's canonical spelling (§2.5, `cxdm.md` §2.2), so an exponent-less float image re-parses as a decimal and the two kinds collapse onto one address. One spelling, one kind, one address. |
| Negative zero (float) | `-0.0e0`, distinct from `0.0e0`. Zero is not exempt from the exponent-always rule — a fixed-point `0.0` would re-type `decimal` like any other. |
| Negative zero (decimal) | `-0.0`, distinct from `0.0`; the **scale is preserved** like any other decimal, so `-0.00` and `-0.000` are their own images too *(RULED: 1353-b, #1353)*. **The sign of a zero is part of the value, not presentation.** Everything else this section normalizes about a number *is* presentation — an underscore, a redundant leading zero, a `+`, hex letter case — and losing it loses nothing; discarding the sign discards a bit the author wrote, in the one operation the toolchain trusts to preserve meaning. The two numeric kinds are therefore under **one** rule here, as they are everywhere else in §2.5. Consequences, both intended: two documents differing only by a decimal `-0.0`/`0.0` have **different content addresses** (the address is a function of the canonical bytes — the same rule that makes `1.5` ≢ `1.50` above), and **equality is a separate axis that does not move** — `[= -0.0 0.0]` is `true` in both kinds, because numeric comparison is mathematical, not by image. Equal by value, distinct by address. Fixtures: `identity_hash.cxd` `idh-022`, `extended.cxd` `058`. |
| Subnormal floats | Preserved bit-exact via Ryū. |
| NaN, +Inf, -Inf | Rejected (no canonical form). |

### 2.6 Booleans, null, dates

| Type | Canonical form |
|---|---|
| Boolean | `true` or `false` (lowercase). |
| Boolean attribute | `name=true` / `name=false`. The `+name` / `-name` boolean-flag sigil is removed and never emitted in canonical. |
| Null | `null` (lowercase). |
| Date | `YYYY-MM-DD` per ISO 8601. |
| Datetime (lossless) | `YYYY-MM-DDTHH:MM:SS[.fff][Z\|±HH:MM]` exactly as in source, with offset preserved. Fractional seconds emitted only if present in source; trailing zeros stripped. |
| Datetime (strict) | Normalized to UTC: `YYYY-MM-DDTHH:MM:SS[.fff]Z`. Original offset is discarded. |
| Time | `HH:MM:SS[.fff]` (lexicon [L24a]) — no zone to normalize; trailing fractional zeros stripped and an all-zero fraction dropped, so `07:32:00.500` and `07:32:00.5` are one image (cx-private#1876). Bare in every position; a time **map key** is the quoted image with its ascription, `{'07:32:00'::time: 1}`, as a datetime key is (§2.11.1), and a time-shaped **string** quotes. |

### 2.6a Per-kind image by position — the bijectivity table

*(RULED: CO-12, #991.)* Canonical serialization is **bijective**: `parse(canonical(v)) ≡ v`, **kinds included**. The image a scalar takes must therefore re-parse to the *same kind* in the position it occupies. This table is normative and states that image for every scalar kind in every position; the `format.md` §2.1 table is its std-lib restatement and MUST agree with it (`067-canonical-image-per-kind-and-the-format-restatement-agree`).

The trap it closes: CX's runtime value model gives `decimal`, `bigint`, `atom`, `date`, `datetime`, `duration`, `period`, and `bytes` no distinct payload — each parks its verbatim CX image in a **string** payload and carries its kind alongside. An emitter that decides quoting or spelling from the *payload* reads all eight as strings. **Quoting and spelling are decided from the scalar's TYPE, never its payload**, in every position and every form.

*(RULED: 1361-b, #1361.)* The third column merges two slot kinds that spell an explicit type differently. An **unnamed value slot** — a collection item, a map value, or the document top — carries the **postfix** value ascription `v::T` (grammar [27] note, L43). An **element body** is a **named** slot: its explicit type is the **glued head** ascription `[n::T v]` (§2.7), never a postfix on the body token — `[n 2::decimal]` is the Text `2::decimal`, and `[type job::null]` is the schema dialect's declaration token, not a null. Where a row below says "postfix", read it for the unnamed slots and the glued head for the element body. *(RULED: STREAM-1, cx-core-data#59.)* A body of two or more discrete items — a **typed list** (`grammar.ebnf` §9 [L25a/b]) — is a list of **unnamed** slots, as a collection is: an item whose kind does not follow from its bare image (`bytes`, a ≤ i64 `bigint`, an integral `decimal`) carries the postfix ascription, `[x 0x41ff::bytes 0x::bytes]`, `[b 1 10::bigint 2::decimal]`, and the reader takes `IMAGE::T` as that typed item for exactly those three kinds. Written bare, two bytes values re-read as two ints (`[x 16895 0]`). A sole body token stays the named slot above; a text whose tokens would re-read as such a list quotes (`[e '1 2']`).

| Kind | Attribute value | Element body / collection item / map value |
|---|---|---|
| `string` | Bare when the bare image re-reads as that same string, else quoted (§2.3). An image that would auto-type MUST quote (`067-canonical-image-per-kind-and-the-format-restatement-agree`). | Same rule; the narrower collection-item bare set is `code.md` §11.1a **R6**. |
| `int` | Bare — `age=41`. | Bare — `41`. |
| `float` | Bare, **exponent-always** — `r=1.5e0` (§2.5). Never `r=1.5`: that image is `decimal`'s. | Bare, exponent-always — `1.5e0`. |
| `decimal` | Bare, scale preserved — `score=1.5`, `d=2.50` — **iff** the bare image re-types `decimal`; an integral image carries the glued form `n::decimal=2`. | Same rule; the postfix ascription is `2::decimal` in an unnamed slot, the glued head `[n::decimal 2]` in an element body. |
| `bigint` | Bare — `n=123456789012345678901234567890` — iff the bare image re-types `bigint` (over-i64 auto-promotes); a ≤ i64 value carries `n::bigint=2`. | Same rule; postfix `2::bigint` in an unnamed slot, glued head `[n::bigint 2]` in an element body. |
| `bool` | Bare — `active=true`. | Bare — `true`. |
| `null` | Bare — `x=null`. | Bare — `null`. |
| `atom` | `:` sigil retained — `tier=:gold`. Never the glued `::atom=` form. | `:gold`. |
| `date` | **Bare** — `on=2026-08-25`. Never quoted: `on='2026-08-25'` re-parses as a `string`. | Bare — `2026-08-25`. |
| `datetime` | **Bare** — `at=2026-08-25T10:30:00Z`. Never quoted. | Bare — `2026-08-25T10:30:00Z`. |
| `time` | **Bare** — `opens=09:30:00`. Never quoted (cx-private#1876). | Bare — `09:30:00`. |
| `duration` | Glued annotation — `t::duration=100ms`. | Bare — `100ms` (the span image auto-types). |
| `period` | Glued annotation — `p::period=3mo`. | Bare — `3mo`. |
| sized numeric | Glued annotation — `port::u16=8080`. | Glued on the element head — `[port::u16 8080]`. |
| `bytes` | Glued annotation — `b::bytes=0x2a`. No bytes image auto-types (`0x…` is the hex INT literal), so the ascription is always load-bearing. | Postfix ascription `0x2a::bytes` in an unnamed slot; glued head `[b::bytes 0x2a]` in an element body. |

Two consequences worth stating outright, because both were live defects until CO-12:

- **`float` and `decimal` may never share an image.** `1.5` is decimal's; `1.5e0` is float's. An emitter that gives both the same bytes has produced a cross-kind **address collision** — two distinct values, one content address.
- **A non-string scalar is never quoted, by any form, in any position.** Quoting re-parses it as a string and silently changes the kind, which is a conformance failure — not a layout choice an emitter may make.

### 2.7 Type annotations

| Aspect | Rule |
|---|---|
| Form | Glued double-colon, long names only: `name::T` where `T` is any TypeName per [`grammar.ebnf` [26a]](../formal/grammar.ebnf) (the 9 semantic kinds plus storage-precision refinements `decimal`, `bigint`, `i8..i64`, `u8..u64`, `f16/f32/f64`, `duration`, `instant`). |
| Array marker | `::string[]`, `::int[]`, etc. The bare `::[]` (inferred array) is canonicalized to its concrete form: emitter resolves the inferred type and emits the explicit annotation. |
| Position | Glued to the element-head / attribute / param name (`name::T`). |

### 2.7a Namespace declarations and prefix usage

**Lossless canonical:** xmlns declarations and prefixed names preserved exactly in source form and source order.

**Strict canonical:** xmlns declaration order and prefix usage are
canonicalized per `cxdm.md §3` so that
two semantically-equal namespaced documents produce byte-identical
strict-canonical output. Specifically, at each element with one or
more xmlns declarations:

| Aspect | Rule |
|---|---|
| xmlns declaration ordering | Default-namespace declaration (`xmlns=...`) first when present, then `xmlns:prefix=...` declarations in lexicographic order by prefix. |
| Non-xmlns attribute ordering | Source insertion order; emitted after the sorted xmlns block. (Local override of §2.1 scoped to namespace declarations only.) |
| Prefixed element / attribute names | Rewritten at usage sites to the lex-smallest non-empty in-scope prefix mapping to the resolved URI. The xmlns declaration mapping the URI is preserved verbatim. |
| Reserved `xml:` / `cx:` prefixes | Always in scope; never appear as xmlns declarations on emit. An authored `xmlns:cx="tag:cxhome.org,2026:ns/cx"` (the C14N carrier declaration an XML image mandates on its root) is accepted at parse and STRIPPED here — the declared and undeclared spellings of one document share one address. Every other binding of the CX URI (any spelling, incl. the reserved legacy https aliases) was rejected at parse (E213, stream 15 #704). |
| Default-namespace key (empty prefix) | Never wins the canonical-prefix ranking — would corrupt attribute namespacing per XML Namespaces 1.0 §6.2. |

The implementation runs as a post-pass in `cx_text_canonical`
(V core: `vcx/cx/namespaces.v::canonicalize_namespaces`). The pass
is idempotent and adds no new wire-format requirements.

### 2.7b ID declarations and references

**Lossless canonical:** ID spellings preserved exactly. `#id`
declarations and `@id` reference values emit verbatim from source.

**Strict canonical:** IDs are rewritten to a deterministic `id-N`
naming scheme
§D7, so two semantically-equal documents differing only in ID
*spelling* produce byte-identical strict-canonical output (and
therefore the same `cx hash`). Specifically:

| Aspect | Rule |
|---|---|
| Numbering | Declarations are visited depth-first in source order. The Nth distinct `#id` becomes `id-N` (1-indexed). |
| Reference rewriting | Every `is_ref` attribute value pointing at a renamed declaration is rewritten to the new name. Unresolved references (which would have errored at parse time) are left unchanged. |
| Forward references | Refs preceding their target in source order pick up the same `id-N` name when the target is visited. |
| Idempotence | Running on input whose IDs already match `id-1`, `id-2`... in document order produces the same output. |
| XML emission | The same `id-N` names round-trip through `xml:id` / matching attribute values per `identity.md`. |

The implementation runs as a post-pass in `cx_text_canonical`
(V core: `vcx/cx/identity.v::canonicalize_ids`).

### 2.8 Anchors, aliases, merges

**Lossless canonical:** preserved exactly.

| Aspect | Rule |
|---|---|
| AnchorDef | `&name`. Name canonicalized to source spelling. |
| MergeRef | `*name`. |
| AliasElement | `[*name]`. |

**Strict canonical:** all anchor structure expanded.

- Each AliasElement is replaced by a deep copy of the anchored element's
 resolved content (same as the Resolved AST step in `ast.md`). The anchored
 element's own internal aliases/merges expand first, so the copy is fully
 resolved.
- Each MergeRef is replaced by inlining the merged attributes and items into
 the host element, with host-element values overriding merged values per the
 grammar's merge semantics.
- AnchorDef nodes are removed.
- The result is a tree with no `&`, `*`, or `[*]` references.

The expansion is deterministic — the strict form is the store's Tier-1
content-address (#82), so two conformant implementations must produce
identical bytes. The following rules pin the points the bullets above leave
implicit (graduated from the strict-canonical anchor-resolution working note,
owner ruling 2026-07-22):

1. **Merge attribute order.** The merged (anchor) attributes in anchor order
   form the base; a host attribute whose name collides REPLACES the merged
   value in place (anchor position retained); a host-only attribute is
   appended after, in host order.
   `[defaults &def timeout=30 retries=3]` + `[production *def host=prod retries=5]`
   → `[production timeout=30 retries=5 host=prod]`.
2. **Merge item order.** The anchor's resolved items first, then the host's
   resolved items. (Items are unkeyed, so there is no by-name override.)
3. **Dangling alias** (`[*name]` with no `&name`): a HARD error — no resolved
   AST exists, so the document has no canonical form (§1.3).
4. **Dangling merge** (`*name` with no `&name`): a NO-OP — the merge ref is
   dropped and nothing is inlined; the host stands alone. Matches the
   warn-level lint L003 (`abi.md`), which classifies a merge to a nonexistent
   anchor as recoverable rather than fatal.
5. **Cyclic reference** (an anchor that resolves through itself, via alias or
   merge): a HARD error (no finite resolved form).
6. **Duplicate anchor name**: the first definition in document order wins
   (deterministic regardless of resolution order).

Conformance: `identity.cxd` id-032…id-036, `extended.cxd` 018/019
(`out-canonical` sections), plus the anchor-resolution and store-identity
unit/integration suites.

### 2.9 Comments, directives, processing instructions

**Lossless canonical:** preserved.

- Comments emitted as `[; text ]` with internal whitespace unchanged.
- Line comments (`# text`) emitted as `# text`, terminated at end of line, not
 converted to block form. Comment placement preserved relative to nodes.
- CXDirectives emitted in source position, with attribute order preserved.
- Processing instructions emitted in source position.
- XMLDecl emitted at document head if present in source.

**Strict canonical:** stripped.

- All Comment nodes removed.
- All CXDirective nodes removed (presentation-only).
- PI nodes removed if not declared semantic by name; otherwise preserved.
- XMLDecl removed (presentation-only declaration of the encoding).

### 2.10 BlockContent and RawText

| Aspect | Rule |
|---|---|
| BlockContent (`[\| ... ]`) | Lossless: preserved with whitespace per grammar [28] rules. Strict: contents inlined into parent element body, lossless block markers removed. |
| RawText (`[# ... #]`) | Always preserved in both forms. The contents are opaque; canonicalization does not modify them. |
| TripleQuoted (`'''...'''` or `"""..."""`) | **INPUT spelling only** — canonical NEVER emits a triple-quoted form (`038-triple-quoted`, `039-attr-triquote`); see §2.3, which this row previously contradicted (#1342). Multiline and control-bearing content escapes per §2.4 inside the ordinary quoted forms, which is what the emitter does (measured: content with both quote styles and a literal newline emits `'…\'…\n…'`, zero triquotes; lexicon.ebnf [L31a], #1338-A). Both delimiter styles obey the §2.10.1 lookahead-on-close rule for closing the literal. |

### 2.10.1 Triple-quoted close rule (lookahead-on-close)

A triple-quoted string (`'''...'''` or `"""..."""`) closes at the LAST
occurrence of the triple-delimiter within any maximal run of the delimiter
character.

Equivalently — operational definition: when the lexer encounters the
triple-delimiter, it peeks one byte further; if that byte is the same
delimiter character, the matched triple is treated as **content** (advance
one byte and continue scanning) rather than as **close**. The scan does not
close until the byte following the triple is something other than the
delimiter (or EOF).

This makes content containing trailing delimiters expressible without
escapes (which triple-quoted forms otherwise lack), and lets the data
parser round-trip strings emitted by the code-render emitter that contain
both `'` and `"` and end with the chosen outer delimiter — e.g.
`"""hello""""` parses as content `hello"`, `'''hello''''` as `hello'`.

The rule is symmetric across the two delimiter styles. It is the data
parser's responsibility; emitters need not pre-escape trailing delimiters
in the triple-quoted form.

### 2.11 Collection literals *(v1.1)*

CXDM v1.1 Sequence, Array, and Map Items (per grammar [56] /
§D14) canonicalize as follows. The rules apply identically in
lossless and strict canonical forms unless noted.

| Form | Canonical syntax | Empty |
|---|---|---|
| Sequence | `(item, item, item)` — single space after each comma, no space before; no space inside outer parens | `` |
| Array | `[item, item, item]` — same spacing as Sequence | `[]` |
| Map | `{key: value, key: value}` — single space after `:` and after `,`; no space before `:`; no space inside braces | `{}` |

Items inside collections canonicalize per their own canonical form
(§2.1–§2.10 + recursive §2.11). Nested arrays/maps canonicalize
recursively. Sequences boxed as Items inside an Array or Map value
(Sequence-as-Item per CXDM §2.7) canonicalize as `(…)` and remain
nested (do not flatten).

### 2.11.1 Map key ordering

| Aspect | Rule |
|---|---|
| Runtime ordering | Insertion order (preserved by parsers and evaluators per CXDM v1.1) |
| Canonical-form ordering | **Lexicographic Unicode order** of the canonical-key serialization |
| Key serialization for sort | Per §2.5 (numbers) / §2.6 (bool/date) / §2.4 (strings) — atomic-scalar canonical form |
| Mixed-type keys | Per type-tag tie-break: `bigint` < `bool` < `bytes` < `date` < `datetime` < `decimal` < `float` < `int` < `null` < `string` (lexicographic order of type-tag name); within each tag, canonical-value order |
| Compound keys (RULED: CKEY-1) | After EVERY scalar key; among themselves, lexicographic order of their canonical bytes (`cxdm.md` §2.6.1). A compound key renders as its normalized canonical text (`{1: z, '(2, 1)': w, (2, 1): y, [1]: x}`); its identity IS those bytes (idh-037-compound-key-canonical-order-and-round-trip, idh-038-compound-key-hash) |
| Key identity | The pair **(kind, image)** — `{'7': v}` (string) and `{7: v}` (int) are two DISTINCT keys, and each renders to a spelling that re-parses as its own kind |
| Datetime key spelling | A datetime image carries `:`, which a bare key would split at, so a datetime key renders as its **quoted image with the `::datetime` ascription** — `{'2026-01-01T00:00:00Z'::datetime: 1}` — which both readers coerce back to the instant (RULED: STREAM-1; `078-a-datetime-map-key-has-a-canonical-form`) |
| Duplicate keys | Parse error W014 (per grammar [56g]); not produced by canonicalizer |

**Key identity is the pair, and the canonical form must show it** (RULED:
777-1a). A renderer that emits only the key's IMAGE collapses distinct keys
into one spelling: `{'7': 'a', 7: 'b'}` rendered `{7: 'a', 7: 'b'}`, which
this section's own duplicate-key rule then refuses with W014 — canonical
output the canonicalizer rejects. So a `string` key whose image would
**auto-type** (`'true'`, `'7'`, `'2026-08-16'`) is QUOTED, and a key whose
kind would not follow from its bare image carries its ascription
(`{1::bigint: v}`, keeping #776's `{1:}` ≠ `{1::bigint:}` ≠ `{1.0:}` true
across the round trip and not only in the AST).

Bare-name keys (`{name: 'a'}`) sort as their equivalent string keys
(`{'name': 'a'}` — `name` is a string §D4). The tie-break enumerates the
**ten admissible key kinds** — every CXDM scalar kind except `atom`, which
is not a valid map key ([`cxdm.md`](cxdm.md) §2.3). `decimal` and `bigint`
join it as full semantic kinds at the I1 epoch (stream 11, #683); they were
already ordered this way by the rule itself, which is the tag NAME's order,
not a hand-kept list.

This canonical map-key ordering is **normative for content-addressed
identity**: a content-addressed store hashes a map's entries in this order, so
two maps with the same entries written in any source order address to the same
object (order-normalized dedup). Sequences and Arrays remain order-significant
(§2.1) — their item order is part of their identity.

### 2.11.2 Trailing commas

| Aspect | Rule |
|---|---|
| Source-text acceptance | Permitted (per grammar [56d] / [56e]) |
| Lossless canonical emit | Omitted |
| Strict canonical emit | Omitted |
| Empty collections | No comma (`` / `[]` / `{}`) |
| One-item array of a keyword literal | **Kept**: `[true,]`, `[false,]`, `[null,]` — `[true]` is the element `true` (lexicon [L83] rule 3), so the comma is what makes the bracket an array (rule 2b), the one spelling of that value (RULED: KWARR-1; core.cxd 069, fmt.cxd fmt-094) |

### 2.11.3 Multiline collection layout

A collection literal spans multiple lines when:

- Its source spans multiple lines, OR
- Its single-line canonical form would exceed the canonicalizer's
 line-length budget (default 80 chars, per §2.2 line-width
 convention).

Multiline layout rules:

```
[
 item1,
 item2,
 item3
]
```

- Open bracket / brace / paren on its own line is NOT canonical;
 opener stays on the line introducing the collection.
- Each item gets its own line with **2-space relative indentation**
 from the opener's line.
- Closer aligns with the opener's column.
- Trailing comma still omitted (per §2.11.2).
- Single-line form is preferred when fits within the line-length
 budget; multiline form kicks in deterministically when
 single-line exceeds.

Nested multiline collections nest indentation:

```
[
 [a, b, c],
 [
 deep1,
 deep2
 ]
]
```

### 2.12 PathNode canonical form

The rules below specify the canonical text-CX surface a renderer MUST
emit when round-tripping a PathNode value (`astb-037`). The rules apply identically
in lossless and strict canonical forms; PathNode has no
presentation-vs-data split because all of its fields are data-bearing
and do not participate in equality or canonical emit.

#### 2.12.1 Statement of intent

A PathNode MUST round-trip to the **terse form** whenever an
equivalent terse form is producible from the AST (`astb-037`). The general form
is canonical **only** when no terse equivalent exists. This is the
strongest reading of
and: the
canonical renderer is expected to recognise atomic templates on
the PredicateExpr AST and prefer their terse spelling on output.

#### 2.12.2 Form discriminator — leading-token emit rules

The PathNode `form` field (per [`ast.md` PathNode](ast.md))
maps to the leading-token emission as follows:

| `form` field | Canonical lead | Source surface |
|---|---|---|
| `descendant` | `//` | `//user` |
| `absolute` | `/` | `/root/item` |
| `relative` | (none — bare first step) | `user/email` |
| `binding` | `$name/` where `name` is the `binding` field | `$u/name` |

The four discriminator values are exhaustive (grammar [130] + [135]).
For `form = "binding"` the `binding` field carries the bound
identifier without `$`; the renderer prefixes `$` and the inter-step
`/` separator before emitting the first step.

#### 2.12.3 Axis emit rules

The default axis (`child`) is **omitted** on output; every other
axis emits as the explicit `axis::` prefix. The `attribute` axis has
a dedicated `@` sigil (grammar [133]) — that sigil is the canonical
terse form.

| Step `axis` field | Canonical emit | Notes |
|---|---|---|
| `child` | (axis omitted) | `child::user` → `user` |
| `attribute` | `@` sigil | `attribute::name` → `@name` |
| `descendant`, `descendant-or-self`, `parent`, `ancestor`, `ancestor-or-self`, `following-sibling`, `preceding-sibling`, `following`, `preceding`, `self` | `axis::` verbatim | `ancestor::section` |

The ten non-default, non-attribute axes (all of XPath 3.1's axis set
per grammar [131a]) emit their full `axis::` spelling. There is no
shorter terse form for these axes.

#### 2.12.4 Node-test emit rules

| Step `node_test` field | Canonical emit |
|---|---|
| `Name` (bare identifier) | the name verbatim |
| `Prefix:LocalName` (QName) | the QName verbatim |
| `*` | `*` |
| `*:LocalName` | `*:LocalName` verbatim |
| `Prefix:*` | `Prefix:*` verbatim |
| `node`, `text`, `element`, `attribute` | the kind-test verbatim, including the trailing `` |

Kind tests retain their parentheses on output; the test name carries
no canonical alternative spelling.

#### 2.12.5 Predicate emit rules

Each predicate in a step's `predicates` array emits as written
(code.md §5.5.2): the notation atoms (attribute existence / absence /
integer positional / step existence) keep their atom spellings, a
general body emits as its canonical prefix form with FUSED brackets
(the predicate's brackets are the form's brackets — never `[[…]]`),
and there is NO template-preferring rewrite in either direction —
the former terse-form re-emit rule was retired with the grammar
[132]–[134] predicate sublanguage. A canonical renderer MUST
round-trip every predicate bit-for-bit (`astb-038`).

Top-level (whole-path) predicates from the PathNode's
`predicates` array (rare; see [`ast.md` PathNode](ast.md))
emit using the same `[BODY]` rule, appended after the final step.

#### 2.12.6 Step separator and whitespace

| Aspect | Rule |
|---|---|
| Inter-step separator | `/` between every pair of `steps` entries. |
| Whitespace inside the path expression | None. Zero ASCII spaces between any two tokens of a PathNode emit. |
| Whitespace before / after the path expression | Governed by the surrounding context (e.g. inside a `[?for]` directive body); the PathNode itself emits a token stream with no internal whitespace. |

This is the strictest whitespace policy in this document; PathNode's
identity-equality rule (D9 below) requires byte-identical canonical
strings for AST-equal values, and any optional whitespace would
break that property.

#### 2.12.7 Identity round-trip guarantee

For any two PathNode values **A** and **B**, if `A.eq(B) == true`
under the
equality rule (form, binding, steps pairwise on axis / node-test /
predicates, top-level predicates — `source` and `loc` excluded),
then the canonical emit of A and the canonical emit of B MUST be
**byte-identical** strings (`astb-037`).

This is the strongest reading of the round-trip rule and the
anchor PathNode contributes to the content-hash contract of §11.4:
`hash(x) == hash(y)` whenever the strict-canonical bytes match,
and PathNode subtrees never introduce a divergence the equality
rule does not also recognise.

The reverse direction also holds by construction: two PathNode
values whose canonical emit is byte-identical parse back to AST-
equal values, because every field that participates in equality
also participates in canonical emit (and vice versa — `source`
and `loc` are emit-excluded **and** equality-excluded).

#### 2.12.8 Worked examples

| Input AST shape | Canonical emit | Why |
|---|---|---|
| `form=descendant`, step `(child, user, [])` | `//user` | `child` axis omitted (§2.12.3); bare-name node-test (§2.12.4); descendant `//` lead (§2.12.2). |
| `form=descendant`, step `(child, user, [PredicateExpr matching atomic AttrTest @active])` | `//user[@active]` | Attribute-existence atomic template. |
| `form=descendant`, steps `[(descendant-or-self, node, []), (child, user, [])]` | `//user` | Axis + kind-test pair `descendant-or-self::node/child::user` is the canonical desugaring of `//user`. The reverse-collapsed AST shape SHOULD be normalised by the parser to the single-step descendant form, but the renderer MUST emit `//user` either way (`astb-039`). |
| `form=binding`, `binding="u"`, step `(child, email, [])` | `$u/email` | Binding form (§2.12.2); `child` axis omitted; bare-name node-test. |
| `form=absolute`, steps `[(child, root, []), (child, item, [PredicateExpr matching atomic INT 3])]` | `/root/item[3]` | Absolute lead (§2.12.2); positional atomic template. |
| `form=descendant`, step `(attribute, name, [])` | `//@name` | Attribute axis terse form (§2.12.3) is `@name`; the leading `//` then prefixes it. |
| `form=descendant`, step `(child, user, [PredicateExpr non-atomic: `[and $_@active $_@verified]`])` | `//user[and $_@active $_@verified]` | General predicate form (no atomic template match. Whitespace inside the predicate body follows the body's own canonical rules (this section governs only the PathNode-level whitespace policy). |
| `form=binding`, `binding="t"`, steps `[(child, member, [PredicateExpr `[= $_@role "lead"]`])]` with `[bind ...]` clause-child on the outer step | `$t/member[= $_@role "lead"]` | Binding lead; `[bind ...]` clause-children attached to a step emit; an AttrTest-template AST emits the prefix comparison form (`= $_@role "lead"` fused into the predicate brackets, [`code.md` §5.5.2](code.md) — the infix terse form is retired, grammar [132]–[134]) — implementations MUST check the AST shape, not the surface: the body is carried as written (§2.12.5; ast-bin.md §4.4) and emits fused into the predicate brackets whatever its spelling (`astb-040`). |

The seventh and eighth examples show the general-form fall-through. The third example shows
the canonical-desugaring collapse the renderer is required to
perform.

#### 2.12.9 Cross-references

- [`ast.md` PathNode](ast.md) — struct field definitions the
 renderer consumes (`form`, `binding`, `steps[].axis`,
 `steps[].node_test`, `steps[].predicates`, `predicates`).
- [`grammar.ebnf` productions [130]–[135]](../formal/grammar.ebnf) —
 the surface forms canonical emit must produce.
- Atomic-predicate desugaring + canonical-render template table.
- §11.4 — content-hash contract PathNode inherits.

---

## 3 — Text CX canonical (strict)

All rules from §2 apply, with the modifications stated above per section.
Summary of strict-only behaviors:

- Comments stripped (§2.9).
- CXDirectives stripped (§2.9).
- XMLDecl stripped (§2.9).
- IDs renamed to `id-N` in document order (§2.7b); references rewritten to match.
- Anchors, aliases, merges expanded (§2.8).
- BlockContent inlined into parent (§2.10).
- Datetime offsets normalized to UTC (§2.6).
- Hex integers converted to decimal (§2.5).
- Type-inferred arrays (`:[]`) converted to concrete annotations (§2.7).
- Inferred-but-omitted defaults made explicit (e.g., element without a TypeAnnotation but whose body unambiguously has one type gets the annotation emitted).

Strict canonical output may not parse to the same parse-AST as the source
(it parses to the same Resolved AST — the shape after anchor resolution and
type inference). This is the intent: data equivalence, not parse equivalence.

---

## 4 — Binary `cx_to_data_bin` canonical

The binary data format is *always* strict canonical. There is no non-canonical
binary form. See `data-bin.md` for the full byte-level format. Canonical
constraints applicable here:

| Aspect | Rule |
|---|---|
| Endianness | Little-endian. Declared in flags byte. |
| Map (element) key order | Insertion order; never sorted. |
| Varint encoding | Minimal width. No leading zero bytes beyond what the value requires. |
| Float NaN, +Inf, -Inf | Rejected (no canonical form). |
| Negative zero | Bit-exact preservation. |
| Strings | UTF-8. No normalization on storage. NFC for duplicate-key comparison only. |
| Empty array vs empty map | Distinct tags, never collapsed. |
| Reserved header bits | Always zero. |
| Reserved tag bytes | Reject on parse. |
| String encoding in dictionaries | Insertion order of distinct values. |
| Bit-packed bool columns | Bit 0 of each byte is row 0 of that block; trailing bits in last byte zero. |

The text CX → binary path: parse text into AST, apply strict-canonical rules
from §3 (anchor expansion, comment stripping, type resolution), then serialize
to binary per `data-bin.md`. The binary form is the strict canonical
serialization in compact bytes.

---

## 4a — Status of the per-format emission canonicals (§§5–10)

**Status: reserved — specified, not implemented.** (#1110, RULED: TF-1.)

Sections 5–10, and the `canonical` emitter flag of §11.1 they land through,
describe committed design that no implementation provides today: there is no
`--canonical` flag on the conversion surface, no emitter takes a `canonical`
argument, and no per-format canonicalization runs — not the XML attribute
ordering of §8, not the block-style forcing of §6, not the RFC 4180 quoting
discipline of §9. A caller asking for `--canonical` on a non-CX output format
gets an unknown-flag refusal, which is the honest answer while this status
stands.

They are recorded here rather than deleted because the emitter-level flag is
the right *single* mechanism — canonical emission across formats must be one
mechanism, not per-format ad-hoc-ness — and the rules themselves (CXC-JSON,
the YAML block-style discipline, RFC 4180 quoting) are design work worth
keeping.

**Revisit trigger:** the first feature needing deterministic non-CX emission —
reproducible exports, hash-of-projection, diff-stable output. Implementation
lands under that consumer, through §11.1, and this status goes with it.

**Not affected — §§1–4 and §§11.2–11.4.** Canonical form over CX text and over
the binary form is implemented, conformance-tested, and unchanged by this
status: `cx fmt`, `cx canonical`, `cx hash`, `cx eq` and their binding
equivalents all behave exactly as specified. Everything the cross-binding
parity matrix tests lives there. Nothing in this section weakens a claim about
CX's own canonical form.

---

## 5 — JSON emission canonical

**Status: reserved — specified, not implemented (§4a).**

Used by `cx --to-json --canonical`. CX → semantic JSON is intrinsically lossy
(see `conversions.md` §2.2); these rules govern only how the lossy
projection is canonicalized.

| Aspect | Rule |
|---|---|
| Whitespace | None between tokens (compact). Pretty-printed JSON is non-canonical. |
| Object key order (Element attrs) | Insertion order from CX source; never sorted. |
| Object key order (Map Items, v1.1) | **Lexicographic Unicode order** of the string-coerced canonical key per §2.11.1 (non-string keys coerce to strings on JSON emit per `conversions.md`; the sort order is the lexicographic order of the coerced string form). |
| String encoding | UTF-8. Escape only `"`, `\`, and characters in U+0000–U+001F. Never escape `/`. Use `\b \f \n \r \t` for those C0 chars; `\uXXXX` for other C0; verbatim for everything else (including all printable Unicode). |
| Surrogate pairs | Emitted only for characters above U+FFFF; lone surrogates are an error. |
| Numbers | Same rules as CX (§2.5): shortest decimal, Ryū for floats, `1.0` not `1`. |
| Trailing newline | None. |
| Top-level | Whatever CX projects to (object, array, scalar). |

Note: this differs from RFC 8785 (JSON Canonicalization Scheme) which sorts
keys. CX preserves insertion order because order is meaningful in CX source.
The CX-canonical JSON form is named **CXC-JSON** to distinguish it.

---

## 6 — YAML emission canonical

**Status: reserved — specified, not implemented (§4a).**

Used by `cx --to-yaml --canonical`.

| Aspect | Rule |
|---|---|
| Style | Block style only. No flow style. |
| Indent | Two spaces. |
| Map key order | Insertion order. |
| Strings | Always quoted with `'...'` if the value matches any of: a number literal, `true`, `false`, `null`, `yes`, `no`, `on`, `off`, an ISO date, or contains characters that would require quoting under YAML 1.2 plain-scalar rules. The "Norway problem" is prevented by always quoting when ambiguous. |
| Quote choice | Single-quote preferred. Double-quote only when escapes are required (the value contains C0 controls or non-printable Unicode). |
| Trailing newline | Exactly one. |
| `---` document separator | Used only for multi-doc input. |

---

## 7 — TOML emission canonical

**Status: reserved — specified, not implemented (§4a).**

Used by `cx --to-toml --canonical`.

| Aspect | Rule |
|---|---|
| `[table]` order | Document order from CX source, never sorted. |
| Key order within tables | Insertion order. |
| Inline tables | Used only when the CX source had a single-line element. |
| Strings | Single-quote literal `'...'` preferred; double-quote `"..."` only when escapes required. |
| Numbers | Same as CX (§2.5). |
| Datetime | Offset-preserving in lossless; UTC-normalized in strict. |
| Trailing newline | Exactly one. |

---

## 8 — XML emission canonical

**Status: reserved — specified, not implemented (§4a).**

Used by `cx --to-xml --canonical`. This section defines a **deterministic
CX→XML emission canonical**: one CXDM tree emits one byte sequence, for
diff-stable output and hash-of-projection. It is not W3C Canonical XML and
makes no cryptographic-interop promise (RULED: TF-1).

| Aspect | Rule |
|---|---|
| Base | The XML image of `conversions.md` §2, plus the determinism constraints below. |
| Attribute order | Insertion order from CX source; never sorted — the same rule as every other format (§5, §2.1). Sorting was specified here only to satisfy C14N; the C14N claim is withdrawn and the exception goes with it. |
| Map (`<cx:entry>`) key order | Canonical-form key order per §2.11.1, as the XML image already requires. |
| CXDirective serialization | Strict: removed. Lossless: emitted as `<?cx ...?>` PI. |
| XMLDecl | Lossless: emitted if present in source. Strict: removed. |
| Default namespace | Not declared unless source declared one. |
| Trailing newline | Exactly one. |

### 8.1 Signature canonicalization is not here

XML-DSig canonicalization — exclusive C14N over a signed subtree, the input to
a signature check — lives in `cx-stdlib/saml` (`../stdlib/saml.md`), over that
module's own infoset-faithful reader. It is not merely unimplemented at this
lane; it is **unimplementable here by design**, and this is permanent, not
reserved:

- CX's XML importer is **data-oriented**. Layout whitespace strips at import
 (the W-6 ruling), the import lane normalizes and types, and the CXDM tree is a
 data image rather than an infoset image of the octets that arrived.
- A canonicalizer over that tree therefore cannot reproduce the octet stream a
 signer signed. It would emit C14N-*shaped* bytes that no signature over real
 input verifies against — a false cryptographic-interop promise, which is worse
 than no promise at all.

Signature-grade canonicalization belongs where the faithful bytes live. Any
feature verifying signed XML uses `saml`'s verify path; nothing in this
document may be cited as a basis for producing signature input.

---

## 9 — CSV / TSV / PSV emission canonical

**Status: reserved — specified, not implemented (§4a).**

Used by `cx --to-csv --canonical` (and `--to-tsv`, `--to-psv`).

Applicable only to CX documents whose top-level structure is a single
`[table[ ... ]` block (or whose strict-canonical projection reduces
to one).

| Aspect | Rule |
|---|---|
| Header row | One row, column names in `[table[ ... ]` declaration order. |
| Field delimiter | `,` (CSV), `\t` (TSV), `\|` (PSV). |
| Quoting | RFC 4180: a field is quoted with `"..."` if and only if it contains the field delimiter, a `"`, a CR, or an LF. Otherwise unquoted. |
| Escape within quoted fields | `"` doubled to `""`. No backslash escapes. |
| Line ending | LF. Never CRLF, regardless of operating system. |
| BOM | None at start of output. |
| Trailing line ending | One LF after the final row. |
| Empty cell | Empty (zero bytes between delimiters), not the literal string `""` unless the source value is the literal empty string. |
| Boolean | `true` or `false` (lowercase). |
| Null | Empty cell. (Distinct from empty string only via the `::null` type annotation in the source schema, which is lost in CSV.) |
| Date / datetime | ISO 8601 form per §2.6. |

---

## 10 — Markdown emission canonical

**Status: reserved — specified, not implemented (§4a).**

Used by `cx --to-md --canonical`. The markdown emitter already produces a
deterministic form; this section ratifies it.

| Aspect | Rule |
|---|---|
| Headings | ATX style (`# foo`), never Setext. |
| Code blocks | Fenced with three backticks. Indented code blocks not emitted. |
| Lists | `-` bullets for unordered. `1.` start for ordered. |
| Links | Inline form: `[text](url)`. Reference-style links resolved to inline at canonicalization. |
| Emphasis | `*foo*` for italic, `**foo**` for bold. Underscores not used. |
| Hard line break | Two trailing spaces, then LF. |
| Trailing newline | Exactly one. |

---

## 11 — Implementation requirements

### 11.1 Reference implementation

The V core (`vcx/cx/`) is the reference implementation.

**Reserved — specified, not implemented (§4a).** Each emitter accepts a
`canonical` flag (`canonical: bool`) and optionally a `strict` flag
(`strict: bool`). Setting `canonical=true, strict=false` produces lossless
canonical; `canonical=true, strict=true` produces strict canonical. Default is
`false` (non-canonical pretty output). No emitter carries these flags today and
no CLI surface exposes them; this is the ONE mechanism §§5–10 land through when
a consumer arrives, and no format may grow a parallel ad-hoc canonical mode in
the meantime (#1110, RULED: TF-1).

The binary emitter has no flags — it is always strict canonical.

CX text canonical (§§2–3) does not ride this flag and is unaffected: `cx fmt`,
`cx canonical`, `cx hash` and `cx eq` are implemented and conformance-tested
per §§11.2–11.4.

### 11.2 Binding requirements

Every binding must expose at minimum:

```
fmt(s) — lossless canonical text (alias: cxlib.format)
canonicalize(s) — strict canonical text
hash(s) — SHA-256 hex of strict canonical bytes (text or binary form, configurable; default: text)
eq(a, b) — true iff strict canonical of a equals strict canonical of b
```

The CLI exposes the same as `cx fmt`, `cx canonical`, `cx hash`, `cx eq`.

### 11.3 Conformance

The cross-binding parity matrix (`../misc/parity-matrix.md` §Conformance) tests
canonical output. Two bindings are conformant if and only if they produce
byte-identical output for every fixture under both `--canonical` and
`--canonical --strict`. Drift in any byte is a conformance failure.

### 11.4 Idempotence and round-trip properties

Implementations must satisfy:

- `fmt(fmt(x)) == fmt(x)` (idempotent).
- `canonicalize(canonicalize(x)) == canonicalize(x)` (idempotent).
- `parse(fmt(x))` produces the same parse AST as `parse(x)`, modulo
 presentation nodes that fmt may have rewritten in idempotent ways.
- `parse(canonicalize(x))` produces the same Resolved AST as `parse(x)`.
- `loads(canonicalize(x)) == loads(x)` (data binding is preserved).
- `hash(x) == hash(y)` if and only if `canonicalize(x) == canonicalize(y)`.

**Closure over quote results (E1/L78, I5 stream 1):** the properties
above hold over LOWERED QUOTE RESULTS — `cx:serialize` of a `[?quote]`
value is authorable canonical CX (variable holes spell `$x`, code.md
§6.4.3.2), so `parse ∘ canonicalize` closes over it and
`quote → serialize → hash` yields a real Tier-1 address. The
`cx:`-namespaced quote image is an emitter-internal XML projection,
never parse input (E210 stays intact).

These properties are tested in conformance.

---

## 12 — Versioning

This canonical form is **CXC v1.0**. Future versions may extend or refine the
rules; canonicalized output declares its version implicitly via the parent
CX language version (`[?cx version=...]` in source, or the format version in
binary output).

Strict-canonical bytes are stable within a major CXC version: `cx hash` of the
same input produces the same hash for any conformant implementation at the
same CXC major version. Major-version bumps are reserved for changes that
intentionally invalidate existing hashes (rare; would require a strong reason
such as a discovered ambiguity or a security correction).

---

## 13 — Out of scope

The following are deliberately not specified here:

- Pretty-printed (non-canonical) output. Each tool may choose its own
 formatting for non-canonical mode.
- Streaming canonicalization. Canonical form is defined on whole documents.
- Schema-aware canonicalization. When a schema language ships, schema-driven
 rewrites (e.g., default-value elision) may be specified in a separate
 document; they do not affect the canonical form defined here.

---

## 14 — Relationship to the runtime value model

This document defines canonical *byte* form for CX documents — the
representation tools emit and `cx hash` consumes. The complementary
**runtime value model** that CXPath and CX code operate over
is specified in [`cxdm.md`](cxdm.md).

The two are related but distinct:

- **Canonical form (this spec)** governs byte output: ordering,
 whitespace, quoting, number formatting. It applies to source
 documents, schemas, CX code, and any other CX artifact
 uniformly.
- **CXDM (`cxdm.md`)** governs the in-memory value semantics an
 evaluator manipulates: sequences, items, equality, EBV, type
 coercion. Sequence-flat: every value is a sequence; single values
 are sequences of one; empty results are sequences of zero.

CXPath result types (sequences of Elements per [`code.md` §5.5](code.md))
already operate per CXDM; CXDM v1 formalizes this so the program evaluator can build on a stable value-semantics
commitment. The sequence-flat model is locked at as part of
the format-stability boundary; retrofitting it later would be a
breaking change.

Canonical scalar formatting (§2.5, §2.6) is the formatting used when
CXDM emits a Scalar Item via `[?=...]` interpolation or as the
serialization of a CX code evaluation result. The two specs agree by
construction on every scalar representation.
