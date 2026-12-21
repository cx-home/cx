# CX Codec API — format ⇄ tree, one model everywhere

**Status:** Current. Graduated 2026-06-06 (G3).

This document specifies *how* a conversion between a serialization format and CX
is invoked, and the contract every format implementation satisfies. It is the
API/layering companion to `conversions.md`, which fixes the *semantics* of each
format pairing (what survives a round-trip, what is lossy). Design rationale and
the phased rollout live in `02-inprogress/codec_architecture.md (retired)`.

> **Markdown distinction (ruling D-B, refined).** CX has **no markdown syntax** —
> the `[** ]`/`[# ]`/`` [`] ``/`[> ]` sigils remain removed, and a `[#…#]` block is
> opaque raw text. What exists is a markdown **codec**: a `bytes ⇄ CX tree`
> converter, exactly like the json/csv/xml codecs. A codec is not a surface; no
> markdown is admitted into the CX program/data grammar.

---

## §1 — Principle: the CX tree is the universal pivot

CX is homoiconic — every document, in any surface, is one CX node tree. A
conversion is therefore **always** `format → tree → format`, never
`format → format`. The tree is the only interchange:

```
   bytes ──parse──▶ CX tree ──(transform*)──▶ CX tree ──emit──▶ bytes
```

A new format is added as **one codec**; it then converts to and from every other
format for free. There is no per-pair conversion code anywhere in CX.

## §2 — Three orthogonal axes

A conversion composes three independent concerns. Implementations MUST keep them
separate (`program-caps-007`):

| Axis | Job | Where | Effect class |
|---|---|---|---|
| **Transport** | read/write bytes | `cx-stdlib/io`, `cx-stdlib/http-client` | **effectful** — capability-gated |
| **Codec** | bytes ⇄ CX tree | the per-format codec modules (§3) | **pure** — never gated (§5) |
| **Transform** | tree → tree | the CX program (CXPath, `[?match]`, `[?modify]`) | per the program |

A full conversion is the pipeline
`transport-in → codec.parse → transform* → codec.emit → transport-out`.

## §3 — The codec contract

Every codec exposes the **same interface** under its module prefix
(`cx-stdlib/<codec>`). Reading bytes as text uses the text entry points; binary
formats and binary-safe paths use the `-bytes` entry points.

**Mandatory:**
```
[$<codec>:parse        STRING]   → tree
[$<codec>:parse-bytes  BYTES]    → tree
[$<codec>:emit         TREE]     → string
[$<codec>:emit-bytes   TREE]     → bytes
```

**Optional — provided only where the format warrants it, and named uniformly:**
```
[$<codec>:emit-pretty    TREE]          # a distinct human-readable variant
[$<codec>:parse-with-opts SRC OPTS]     # dialect / policy (csv dialect, url whatwg, html sanitize)
[$<codec>:emit-with-opts  TREE OPTS]
[$<codec>:parse-stream    SRC …]        # only where the format is streamable
[$<codec>:emit-stream     EVENTS …]     #   (json, csv, cxcol; not md/toml/yaml)
[$<codec>:parse-many      STRING]       # every document of a stream, in order
[$<codec>:parse-many-bytes BYTES]       #   (json: parse-many of concatenated values; yaml: both, a `---` stream)
```

`parse` reads **one** document. A source holding a stream of them (yaml's
`---`-separated documents) is valid input `parse` declines — refused as
`unsupported`, naming `parse-many` — and `parse-many` answers the sequence of
the stream's documents (cx-private#1872 §8, ruling (a), RULED: STREAM-1).

`emit` is the **canonical writer name** for every codec. Where a codec
historically used another name, that name is retained as an **alias** of `emit`
(e.g. `html:serialize`, `url:build` alias `html:emit`, `url:emit`).

### §3.1 — Invariants

1. **Bounded loss.** `parse` then `emit` loses no more than the codec's row in
   `conversions.md`. A codec MUST NOT introduce loss that table does not admit (`json-046`, `json-050`).
2. **Idempotent pivot.** `parse` of a codec's own `emit` output reproduces the
   tree (`parse(emit(t)) ≡ t` up to documented normalization).
3. **Purity.** `parse`/`emit` are total `bytes ⇄ tree` transforms with no
   transport, clock, or randomness (§5).
4. **One refusal shape.** A parse refusal carries three things (RULED: TF-9):
   a `cx-err:` **code**, a stable named **class** token, and a **location** in
   the format's own natural unit — `line:col` for the line-oriented text
   formats, `row` for delimited — where the format has one. The canonical
   example is the CSV lane's
   `CXER1503 E_CSV_FIELD_COUNT_MISMATCH: row 2: …`.

   This is a contract, not a style preference. Conversion is
   format-agnostic by construction (§3, §7), so a caller multiplexing formats
   must be able to dispatch on the class of a failure; if the shape varies per
   format, that caller is reduced to parsing prose per format, and the uniform
   surface stops being uniform exactly where it matters most — at the boundary
   with untrusted input.

   A codec MUST NOT drop a code it already has on the way to the surface (`json-008`, `json-051`). A
   codec that raises an error VALUE rather than a `!` (json) carries the code
   across that boundary; the adapter is part of the codec, not an excuse.

   **Status:** the code and the class hold in every registered text codec
   today. Location holds for `xml`, `yaml` and `csv`; `toml` and `json` do not
   yet report one, and that work is tracked rather than written down here as a
   weaker promise — a spec that asks only for what already ships is the drift
   this clause exists to prevent.

With the contract, conversion `X→Y` is **universally**:
```
[$<Y>:emit [$<X>:parse $src]]
```

### §3.2 — Option maps

`parse-with-opts` and `emit-with-opts` take a CX map of **policy** options
(RULED: TF-3, #1121/#1115). Two rules govern every codec's map:

1. **Every default is the option-less verb.** `[$<codec>:parse-with-opts $s {}]`
   is `[$<codec>:parse $s]`, byte for byte. An option selects a *policy*; it
   never selects a different implementation (§6).
2. **The key set is closed.** A key a codec does not define is **refused**,
   naming what that codec does accept. A silently-ignored option is a promise
   the caller believes and the codec did not keep — the same class of defect as
   a parser that reads input it cannot read (`conversions.md` §6.1).

An option value spelled as an atom or as a string is the same option:
`:preserve` ≡ `'preserve'`.

| Codec | `parse-with-opts` | `emit-with-opts` |
|---|---|---|
| `xml` | `whitespace` (`:default` \| `:preserve`), `entities` (`:preserve` \| `:refuse`) | `lossless` (bool) |
| `yaml` | — | `lossless` (bool) |
| `json` | see [`json.md`](../stdlib/json.md) | see [`json.md`](../stdlib/json.md) — includes `lossless` |
| `csv` | dialect, see [`csv.md`](../stdlib/csv.md) | dialect, see [`csv.md`](../stdlib/csv.md) |
| `url` | model / leniency, see [`url.md`](../stdlib/url.md) | — |
| `cx`, `toml`, `md` | — | — |

A codec with no options in a column does not carry that verb at all; calling it
is an unknown-callable error, not a silent no-op.

**`lossless`** is the registry's own flag — the same one the CLI's `--lossless`
sets, so the in-program image and the CLI image are the same bytes by
construction rather than by two implementations agreeing. It was previously
reachable ONLY from the CLI: a CX program could not produce the lossless image
of its own document while `cx --lossless` could, which is a registry capability
trapped inside one consumer and the exact inversion of §6. Codecs with no
lossless image (`toml`, `md` — `conversions.md` §0.2 gives them no extension
protocol) do not accept the key, so an unsupported request refuses by name
instead of passing through as a no-op.

**xml `whitespace`.** `:default` applies the import strip: layout whitespace in
XML is pretty-printing, which is right for the data documents that dominate
this lane. `:preserve` keeps whitespace-only text runs, for document-oriented
mixed content, where XML has no *ignorable* whitespace unless a schema declares
it. The choice is the caller's and is explicit — the reader never infers which
kind of document it is holding.

**xml `entities`.** `:preserve` keeps a custom entity reference as a node.
Entity NON-expansion is the deliberate policy ([`limits.md`](limits.md) §3) and
is why this reader is structurally immune to the billion-laughs class; that is
not traded away by any option here. `:refuse` makes an undeclared reference in
element text a parse error — which is already what the ATTRIBUTE lane does — for
an ingest lane that would rather refuse than carry forward a reference it
cannot read.


## §4 — Codec coverage

| Codec | Mandatory | Notable optional |
|---|---|---|
| `cx` | ✅ | the pivot; `emit` = canonical form |
| `json` | ✅ | `emit-pretty`, `parse-stream`/`emit-stream`, `parse-with-opts` |
| `csv` | ✅ | `parse-with-opts`/`emit-with-opts` — **also subsumes TSV/PSV as dialects**, not separate codecs |
| `xml` | ✅ | `parse-with-opts` (whitespace / entity policy), `emit-with-opts` (lossless `<cx:T>` typing) |
| `yaml` | ✅ | `emit-with-opts` (lossless `$tag` envelope + `!!cx:T` tags) |
| `toml` | ✅ | — |
| `markdown` | ✅ | — (codec only; no markdown syntax — see header) |
| `html` | ✅ | `sanitize`/`extract-text`; `serialize` aliases `emit` |
| `url` | ✅ | `query-parse`/`query-encode`; `build` aliases `emit` |
| `ast` / `cxcol` / `data-bin` | `parse-bytes`/`emit-bytes` only | binary codecs — **no text `emit`**; registered for uniform discovery |

The `markdown` codec's parse follows CommonMark for the constructs it reads
*(RULED: GAPS-1)*: `*x*` and `_x_` are `[em x]`, `**x**` and `__x__` are
`[strong x]` (Markdown has no underline: `[u]` is written `<u>…</u>`), an
underscore inside a word opens nothing (`snake_case` stays text), an ATX
heading is one to six `#` then a space or the end of the line, and any other
line — seven hashes, `#5 bolt` — is paragraph text, never dropped
(program-md-commonmark-001, program-md-commonmark-002,
program-md-commonmark-003).

## §5 — Purity and capabilities

Codecs are classified **pure** (`purity_checker.v`): `[$json:parse $literal]` is
usable inside `[?modify]`, comprehensions, and any pure context, and charges no
capability. Only **transport** is effectful — `[$io:read-file]` (cap `io`),
`[$http:get]` (cap `net`), `[$io:write-file]` (cap `io`). Reading the bytes costs
a capability; parsing them does not.

## §6 — One source of truth: the codec registry

Each codec has exactly one underlying implementation. A single registry keys
format name → `{parse, parse_bytes, emit, emit_bytes, …}`, and **all three layers
route through it**:

- a CX module `[$<codec>:parse]` is a thin wrapper over the registry entry;
- the CLI `--from=X --to=Y` is a registry lookup + compose (`parse` then `emit`),
  not a hand-maintained per-pair branch;
- the ABI / language bindings expose the registry through ONE registry-generic
  entry — `cx_convert(source, from-name, to-name)` — which resolves both names
  in the loaded artifact's registry and composes `parse` then `emit`, never a
  per-pair branch.

No format may have a second, parallel conversion implementation.

**The bespoke `cx_X_to_Y` families are frozen legacy sugar** (RULED: CR-8,
#1133). They predate this rule, the ABI freeze (`cx_partition.md` §8) covers
them, and they remain callable — but they are a non-normative spelling of
`cx_convert`, they are NEVER extended, and a newly registered codec earns ABI
reach by BEING REGISTERED, not by growing 2N more symbols. A format's absence
from the families therefore says nothing about its ABI reachability: `md`,
`html` and `url` have no family and are fully reachable. Anything a binding can
do through a family it can do through `cx_convert`; the converse does not hold,
and that asymmetry is the design, not a gap.

## §7 — `[$convert]` — sugar over the registry

A single one-shot convenience, defined as composition over the registry (never a
parallel implementation):

```
[$convert SRC :from <codec> :to <codec>]   ≡   [$<to>:emit [$<from>:parse SRC]]
```

`:from`/`:to` take **atom** codec names (the CX idiom for closed
enumerations). The compositional `[$<Y>:emit [$<X>:parse …]]` form remains the
primitive; `[$convert]` is for the common case and is where a `transform*` step is
omitted.

> **Parse-result shape.** `[$<codec>:parse]` returns the source document's
> top-level node(s). When a document has more than one top-level node (e.g. a
> leading comment plus a root element), the result is a **sequence**, not a single
> element — navigate it with the **descendant axis** (`$doc//elem`,
> `$doc//elem/@attr`). A direct child or attribute step on the sequence
> (`$doc/@attr`) raises `CXER0001` ("attribute path step on non-element value").
> The namespaced `[$<codec>:parse]` is canonical; the flat-dispatch alias
> `[$<codec>-parse]` is also accepted.

## §8 — Worked examples

```cx
# file → tree → json, on disk
[?lib 'cx-stdlib/io'] [?lib 'cx-stdlib/csv'] [?lib 'cx-stdlib/json']
[?let [= $tree [$csv:parse [$io:read-file 'in.csv']]]
  [$io:write-file 'out.json' [$json:emit $tree]]]

# one source → many formats (parse once, emit N)
[?let [= $tree [$json:parse [$http:body-bytes [$http:get $url]]]]
  [out [$json:emit-pretty $tree] [$csv:emit $tree]]]

# glob: convert every CSV in a directory
[?for [in $f [$io:glob 'data/*.csv']]
  [yield [$io:write-file [$path:with-extension $f 'json']
    [$json:emit [$csv:parse [$io:read-file $f]]]]]]

# the sugar
[$convert [$io:read-file 'doc.md'] :from markdown :to xml]

# parse a CX document, then navigate it (§7). A SINGLE-root source navigates
# directly (`$doc@name`, `$doc/child`); a MULTI-root source (e.g. a leading
# `[; … ]` comment + the root) is a transparent multi-root carrier, navigated
# with the descendant axis `//` (a direct step on the carrier raises CXER0001).
[?let [= $doc [$cx:parse [$io:read-file 'feature.cxd']]]
  $doc//feature/@name]   # // works for both shapes; `$doc@name` also works single-root
```
