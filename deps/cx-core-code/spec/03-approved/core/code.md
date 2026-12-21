# CX Programs — Normative Specification

**Status:** Current.

This document is the normative specification for CX code — the unified
pattern, query, and transform language. The CX surface is homoiconic
Lisp-1: every form is `[head …]`; directives carry clause-child
arguments (`[clause-head child …]`), scalar attributes (`name=value`),
and bareword modifiers.

---

## §1. Scope and goals

CX code is the single language for pattern matching, querying, and
transforming CX values, built from three primitives:

1. **Literal CX patterns** with `$bindings` for shape-matching and
 destructuring.
2. **Scala-style for-yield comprehensions** for joins, filters,
 projections, aggregations, and pipelines.
3. **A small set of named `[?…]` directives** for control flow,
 error handling, parallelism, services, concurrency, and
 visualization.

The language design follows V-lang's taste — small grammar, fast to
compile, easy to learn and read, pragmatic sugar where it pays. CX code
is dynamically typed at evaluation time; values are CX values per
`cxdm.md`.

### §1.1 Design constraints

| # | Constraint |
|---|---|
| C1 | Small grammar (≤ 10 directive names, ≤ 5 sigils) |
| C2 | One canonical AST shape per concept; aliases desugar at parse time |
| C3 | Every construct reads left-to-right as English |
| C4 | ≤ 3 operator precedence levels |
| C5 | Every keyword is a unique, greppable kebab-case token |
| C6 | A 5-line window makes sense in isolation |
| C7 | Patterns, values, and templates share one syntax (homoiconic) |
| C8 | Errors are CX values, not exceptions |
| C9 | Parallelism is one annotation |

### §1.2 Out of scope

The following are deliberately out of scope and require a future
spec amendment to enter scope in a later release:

- Protocols other than HTTP for services and clients (gRPC,
 WebSocket-only, Kafka, etc.). The directive surface is
 protocol-agnostic; new protocols add new transports without
 language changes.
- Cross-process or cross-node worker/channel transport. Single-process
 concurrency only.
- Pattern-matching optimizer passes. A tree-walking interpreter that
 meets the §11.6 performance gates is sufficient.
- IDE integrations beyond LSP CodeLens. VS Code / Neovim native
 extensions are downstream consumers of the LSP CodeLens and ship on
 their own timelines.

### §1.3 The data / program reading (start-symbol selection)

A CX resource has two readings: the **data** reading (`parse` → a Document of
inert `cx.Node` values) and the **program** reading (evaluate the same bytes as
a self-evaluating program). Which reading applies is chosen by the **caller**,
not embedded in the bytes — the grammar defines both start symbols (`[2]
Document` and `[120] Program`) and the host selects one. The reference CLI's
default action on a bare resource is the **program** reading: `cx <file|url|->`
is equivalent to `cx eval <file|url|->` (a pure-data resource evaluates to
itself). Output defaults to canonical CX; `--xml` / `--json` / `--to=…` render
the RESULT, and `--from=…` ingests a non-CX input. Because data is a
self-evaluating program, the two readings agree on every value except where an
explicit MODE rule says otherwise (SEQ-NEST, `cxdm.md` §1.2; and the name-char
fork, `lexicon.ebnf` §2). The single block comment `[; … ]` reads identically
under both, and `[-` is ALWAYS the subtraction operator head — there is no
comment-vs-subtraction fork. The pure-data constructs that carry no program meaning of their
own — raw text `[# … #]` ([L2]/[L3]), entity / character references `&name;` /
`&#nnn;`, and declarations `[! … ]` (DTD declarations and `[!DOCTYPE … ]`) —
read identically under both: the program reading admits each as a literal that
evaluates to the same `cx.Node` the data reading produces (it IS the data
reading), so a data file using them round-trips through `cx <file>` unchanged.

The reference program reader is tokenized (a lexer + parser over `[120]
Program`), whereas the data reader is scannerless, so the program reader takes
the data reader's reading of an element-body **prose** run rather than
tokenizing it (RULED: PROSE-1): a body the data reading reads as text — a run
carrying no `$` that is not one scalar — is prose in the program reading too,
inline elements included; each text run is the data reading's own text, and
each inline element, entity and quoted string is read by the program reader
where it stands (`program-body-prose-007`, `program-body-prose-008`). A `$` at
the body's own level keeps the expression reading, and an inline element
carrying one is still evaluated (`program-body-prose-009`). To preserve the "a
pure-data resource evaluates to itself" invariant for a markup/prose document
the program reading still cannot read, a host MUST, when the program reading of a
bare resource fails to parse AND no separate data input (`$doc`) was supplied,
fall back to the data reading: a resource that is valid DATA but not a valid
PROGRAM evaluates to itself. The reference CLI implements this fallback so that
`cx doc.cx` and `cx doc.cx --json|--to=…` on a prose/markup data document
produce output byte-identical to `cx --from=cx --to=…  doc.cx`. A resource that
parses as neither a program nor data surfaces the original program parse error.

The fallback exists for markup/prose with no program intent; it MUST NOT mask
a broken program. When the program-parse failure shows **program intent**, the
host MUST surface the original program diagnostic and fail (non-zero exit)
instead of falling back. Four failure classes show program intent:

1. rejection of an unknown or retired `[?name]` directive — the head is
   directive syntax, so the resource asked to be a program;
2. a syntax error after the parser committed to a recognized program
   construct (e.g. an infix comparison inside a recognized `[where …]`
   clause) — the surrounding form proves program intent; and
3. a resource whose **data reading** carries a registered program directive —
   an eval-directive node or processing-instruction node whose name is in the
   closed program-directive registry (`ProgramDirName` in the grammar). Such a
   resource is program-SHAPED: whatever made the program reading fail
   (including a lexer error raised before any directive was reached), silently
   echoing it back as data would report success (exit 0) for a program that
   never evaluated.
4. a resource that writes a **call** — a `[$name …]` head — or a **call
   spread** (`*$xs`, `*(…)`, `*[…]` glued where an argument starts) outside
   its quoted strings, raw blocks and comments: no data element is named
   `$…`, so the data reading of such a resource is never what its writer
   meant: `[$concat 'a' (1 2]` must answer the program reader's refusal and
   `(1, *(2, 3))` the program's value `(1, 2, 3)` (the spread of §6.3), never
   echo itself at exit 0 (GAPS-1;
   `program-gapsdiag-004-a-call-that-does-not-parse-is-refused`,
   `program-gapsdiag-004b-a-call-spread-is-program-intent`,
   `program-gapsdiag-189b-a-spread-alone-is-refused`).

The program-shape test in class 3 is performed on the data reading, so it is
string-aware by construction: a directive mentioned inside quoted text parses
as text content, not as a directive node. Prose documents *about* directives
therefore keep the fallback, as do data documents whose only `[?…]` forms are
`[?cx …]` config directives or foreign processing instructions (e.g.
`[?xml-stylesheet …]` from an XML ingest).
(The prose reading above is that element-body free-text mode for a prose body:
the program reading accepts the prose directly (`program-body-prose-007`). The
fallback stays the host-level guarantee for whatever the program reading still
refuses.)

**Implicit `$doc` selection (one-source homoiconic programs).** A host MAY
supply a separate data input alongside the program; when it does, that input
is bound as `$doc` (and `$input`) before evaluation, and the program's own
roots never rebind it — the caller-supplied input WINS over any in-document
data root. (The reference CLI spells this separate data input `--data=FILE|-`,
on both the bare run surface and its `cx eval` alias — the argv contract is
normative in [`misc/cli.md`](../misc/cli.md).) When NO separate data input is
supplied, the implicit
`$doc` binds to the value of the program's first **data root** — the first
top-level form, in source order, that is an element literal (the program
surface of the data reading's element production). Program-directive roots
(`[?lib …]`, `[?def …]`, and every other `[?name …]` form, known or future)
are skipped wherever they sit — before, between, or after the data roots: a
directive's status value (e.g. `[?lib]`'s `[result status=ok …]` import
status) is program-internal and MUST NOT become the implicit `$doc` (`program-doc-implicit-lib-first`, `program-doc-implicit-def-first`, `program-doc-implicit-data-first-lib-between`). When
the resource carries no data root, `$doc` is unbound — reading `$doc`, or
using a construct that requires the implicit document (a `[?for]` pattern
generator's document-wide search, or a document-rooted CXPath expression —
the `//`- and `/`-anchored PathExpr forms), raises `cx-err:CXER0001` rather
than silently matching nothing. (This is the XPath XPDY0002 "context item
undefined" condition mapped onto the CX error surface; a **bound** `$doc`
whose query merely matches nothing still yields the empty node-set —
absence, not an error.)

---

## §2. Conventions and notation

### §2.1 Grammar notation

Grammar productions use the EBNF dialect from
`grammar.ebnf`. Terminals appear in `'single
quotes'`. Non-terminals are CamelCase. `*` means zero-or-more, `+`
means one-or-more, `?` means optional, `|` means alternation.
Grouping uses `(…)`.

### §2.2 Code examples

Code blocks tagged `cx` are CX source — either inert data or executable programs (CX is homoiconic; the same syntax covers both). Code blocks tagged `out_text` are expected textual output. Examples in this document are also fixtures in [`conformance/code.cxd`](../../../conformance/code.cxd) — the fixture identifier appears in a trailing comment when relevant.

### §2.3 Normative keywords

Per RFC 2119: **MUST**, **MUST NOT**, **SHALL**, **SHOULD**, **SHOULD
NOT**, **MAY**. Lowercase usages of these words are non-normative.

### §2.4 Error codes

Every runtime error raised by CX code carries a `:code` field with a
`cx-err:CXERnnnn` namespace identifier The
CX code-reserved range is `CXER0100–CXER0299`; the full assignment table
is in §9.4.

---

## §3. Lexical structure

The CX **lexical layer** — source encoding, whitespace, comments, the
identifier / QName token, string literals + the escape set, number / keyword /
date / datetime scalar tokens, the atom token, the glued `::T` type annotation,
structural sigils, the body-value (scalar / array) auto-typing rule, collection
literals, and the `[` element-vs-array disambiguation — is defined ONCE,
normatively, in [`lexicon.ebnf`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/formal/lexicon.ebnf). For every token shape and the
auto-typing rule, `lexicon.ebnf` is authoritative; §3.5–§3.7 below record only
the reserved-name registries and the evaluation-bearing points that are this
file's domain.

### §3.1–§3.4 Lexical essentials (normative form in `lexicon.ebnf`)

See `lexicon.ebnf` for the normative productions; in summary: source is UTF-8
(a leading BOM is consumed silently, a BOM elsewhere is `cx-err:CXER0100`
PARSE_ERROR — lexicon §0); whitespace is space / tab / CR / LF and is
non-semantic outside string literals and CX-data subtrees (lexicon §1,
`canonical.md` §2); line comments run `#`…EOL and block comments are `[; … ]`,
while `[# … #]` is raw text / CDATA, NOT a comment (lexicon §1 [L2]/[L3],
`grammar.ebnf` [30]/[31]); the identifier / QName token (lexicon §2 [L10]/[L11])
admits full Unicode name chars and `_`-leading names, with ASCII kebab-case
(`find-stale-orders`, not `findStaleOrders` / `find_stale_orders`) the preferred
*style* for multi-word identifiers.

### §3.5 Reserved tokens

The structural sigils and keywords (`[ ] { } #`, `$`, `@`, `**`, `*`, `/`, `.`,
`?`, `!`, `[? ?]`, `=`, `::`) are defined in `lexicon.ebnf` §8 [L60]-[L63].
The lone `:` has FOUR roles (`lexicon.ebnf` §2 / §11): the atom-literal prefix
`:NAME` (§3.6), the type-guard pattern head `:TypeName` (§5.4), the namespace
qualifier inside a QName (`prefix:local`), and the map-entry separator `{k: v}`.
Directive arguments are clause-child elements (`[clause-head child …]`), scalar
attributes (`name=value`), bareword modifiers (`name`), or positional
ProgramExpr values.

The reserved-NAME vocabulary below is this file's domain (the per-directive
registry in §4.1 is canonical); `lexicon.ebnf` defers to it.

Reserved directive names (the `?` form) — the closed set locked by
§4.1 is exactly the set of rows in the §4.1 registry table below.
That table is the sole normative enumeration; prose lists of
directive names anywhere in this file are illustrative, never
exhaustive. The registry spans the core structural and control-flow
directives, the dynamic-construction family (§6.4.2–§6.4.4), the
iterator combinator family, the resilience family, the concurrency
family, the error-hook / capability / secret family, the
inert-metadata annotation `?meta` (§4.2), and the compile-time
string-interpolation directive `?str`. (`?try` is not in the
registry — removed per §8.8; its former enumeration here was stale.)

Reserved clause-head names (the `[name …]` form inside a directive
body) per the per-directive registry in §4.1: `in`, `where`, `yield`,
`yield-array`, `yield-map`, `order-by`, `group-by`, `limit`, `take`,
`drop`, `take-while`, `drop-while`, `on-error`, `par`, `stream`,
`ordered`, `then`, `else`, `case`, `when`, `catch`, `returns`,
`throws`, `using`, `init`, `through`, `recover-with`, `set`, `delete`,
`rename`, `set-attr`, `delete-attr`, `append`, `prepend`,
`insert-before`, `insert-after`, `replace`, `only`, `bind`, `=`
(let-binding and loop-binding clause), `break`, `continue` (`[?loop]`
body tail position, §8.15).

Reserved attribute names (the `name=value` form inside a directive
body) per §4.1: `scope`, `version`, `in-memory`, `lazy`, `max`,
`delay`, `backoff`, `jitter`, `threshold`, `window`, `reset`,
`min-samples`, `per`, `max-concurrent`, `queue`, `direct`, …

Reserved barewords (the `name` form inside a directive body): `pure`,
`impure`, `lazy`, `in-memory`, `mock`, `asc`, `desc`.

A user-defined identifier and a reserved name cannot collide, because
the grammar reaches each name space by its own spelling (RULED: BARE-1,
IDCOL-1): a `[?def]` or `[?const]` name is reached only as `$name` or
`[$name …]`; a directive only as `[?name …]`; a clause head only bare,
in clause position inside its directive's body; an attribute name only
before a glued `=`; a reserved bareword only bare inside a directive
body. No spelling of one is a spelling of another, so a def or const
may take any of these names and binds it: `[?def for () 1]` then
`[$for]` answers `1`, and `[?const match 3]` then `$match` answers `3`
(`program-def-005-a-def-named-for-a-directive-binds`,
`program-const-002-a-const-named-for-a-directive-binds`) — the shipped
library carries such names (`bus:match`, `fp:map`, `array:filter`,
`append`, every `close`), and a bare `[for …]` or `[match …]` outside
a directive body constructs data (§6.4.1). The per-directive registry
in §4.1 fixes the canonical vocabulary for each directive.

### §3.6 Atom literals

The atom-literal TOKEN (`:NAME`, the forbidden names `:true` / `:false` /
`:null` raising `cx-err:CXER0100`, and the canonical `:NAME` render — never
`:"NAME"`, never bare `NAME`) is defined in `lexicon.ebnf` §6 [L40]. Atoms are
first-class scalars (`cxdm.md` §2.3) and compare type-strict by byte-identical
name — an atom never equals a string of the same characters (`cxdm.md` §5.1),
and atom hashes carry the atom-type discriminator tag so the atom and string
hash domains are disjoint.

**Parser disambiguation (evaluation-bearing).** The lexer emits `:` and the
identifier as separate tokens; the parser distinguishes an atom literal from
the type-guard pattern head contextually:

| Context | `:NAME` parses as |
|---|---|
| Pattern-head position — first inner token after `[` in pattern context | type-guard pattern head (§5.4) |
| Bare expression position | atom literal |
| Body position inside any element / directive / clause | atom literal |

`:NAME` outside the pattern-head context is always an atom literal. See
`lexicon.ebnf` §6, §4 EBNF [122b], and the parser realisation in
`vcx/code/parser.v`.

---

### §3.7 String literals and escapes (normative)

A program string literal is delimited by single quotes (`'…'`) or
double quotes (`"…"`). The two delimiters are interchangeable; choose
whichever avoids escaping the contained quote. Source is UTF-8 (§3.1),
so any printable Unicode character is written **literally** inside a
string — no escape is needed for non-ASCII text.

**The escape set is closed and uniform** across single-, double-, and program
string literals — it is defined ONCE in `lexicon.ebnf` §5 [L32]. The backslash
introduces exactly one of these sequences, and **no others**:

| Escape | Produces |
|---|---|
| `\\` | backslash `U+005C` |
| `\'` | apostrophe `U+0027` |
| `\"` | quotation mark `U+0022` |
| `\n` | line feed `U+000A` |
| `\r` | carriage return `U+000D` |
| `\t` | tab `U+0009` |
| `\uXXXX` | code point `U+XXXX` (4 hex digits) |
| `\UXXXXXXXX` | code point `U+XXXXXXXX` (8 hex digits) |

An unknown backslash-sequence (`\` + any other character) is **kept literally**
— both the backslash and the character are preserved, so regex patterns such as
`'\d+'`, `'\w'`, `'\s'` survive verbatim. Triple-quoted strings (`'''…'''` /
`"""…"""`) are **verbatim** — no escape processing at all: `\"` inside a triple
literal is the two bytes backslash + quote, not an escaped quote. Because there
is no escape mechanism, a triple literal cannot contain its own three-character
terminator; to embed a literal `"""` use the OTHER delimiter (`'''…"""…'''`).
The canonical-output JSON escaping in `canonical.md` §5 governs *serialization*,
not this *program-source* literal grammar; the CX-text serializer re-escapes a
backslash minimally so a verbatim value round-trips (`canonical.md` §2.4,
bijection invariant `conversions.md` §1).

This is the unified escape surface (lexicon §5 [L32]) — the same decoded set and
the same lenient pass-through across both the data parser (`vcx/cx/parser.v`)
and the program lexer (`vcx/code/lexer.v`).

---

## §4. Grammar

The complete EBNF lives in `grammar.ebnf` (CX code
productions added during implementation). The summary below
shows the language at-a-glance.

```ebnf
expr = literal | binding | path | call | opform | pattern | directive
binding = '$' Ident
path = binding ( '/' Ident | '@' Ident | '.' Ident )*
call = '[' '$' Ident arg* ']' [ '?' | '!' ]   (* head-dispatch; arg = expr | '_' (partial-app hole) *)
        (* built-ins are pre-bound $-names called the same way; there is NO
           paren-call form anywhere — Ident '(' … ')' is a parse error in every
           position, CXPath predicate bodies included *)
opform = '[' op expr* ']' (* closed reserved-operator set, bare head — §6.5 *)
op = '+'|'-'|'*'|'/'|'%'|'='|'!='|'<'|'<='|'>'|'>='|'~'|'and'|'or'|'not'|'cast'|'union'|'intersect'|'except'
pattern = '[' patternHead patternAttrs patternBody? ']'
patternHead = ('**' | '*' | TypeGuard | Ident) [ binding ]
TypeGuard = ':' Ident (* e.g. :User *)
patternAttrs = (patternAttr)*
patternAttr = '@' Ident (* existence *)
 | '@!' Ident (* absence *)
 | '@' Ident '=' expr (* equality *)
 | '@' Ident relop expr (* comparison *)
patternBody = [ 'direct=true' ] (pattern | binding | '**' | '*')*
directive = '[?' DirName child* ']'
child = clause | attribute | bareword | expr (* positional *)
clause = '[' ClauseHead expr* ']' (* named structured arg *)
attribute = AttrName '=' expr (* scalar modifier *)
bareword = AttrName (* no-arg flag *)
literal = StringLit | NumberLit | BoolLit | AtomLit | CxLiteral
AtomLit = ':' Ident ('.' Ident)* (* :NAME / dotted :a.b, §3.6; lexicon [L40] is the sole home *)
CxLiteral = '[' (* CX-data per grammar.ebnf §… *) ']'
relop = '=' | '!=' | '<' | '<=' | '>' | '>='
```

Every directive uses the single `[?DirName child*]`
shape. Per-directive specialisations in §§7–10 + §12 fix the canonical
clause vocabulary and attribute set for each directive.

**No infix operators (homoiconic invariant).** Every form is `[head …]`. The
infix pipe `|` is **retired** (it had no CX⇄XML image); the canonical and only
pipeline surface is the prefix `[?pipe seed STAGE …]` (§8.9), with bare stages and
no `[through]` wrapper.

### §4.1 Directive registry

The set of normative directives is fixed by the following
registry. The complete EBNF in
`grammar.ebnf` enumerates the same set under
the `DirName` production. Gate 2 (§11.4.1) and gate 3 enforce
set-equality between this registry, the EBNF, and the directives
specified in §§5–10.

Adding or removing a directive requires a governance amendment per
`../process/governance.md`.

| Directive | Specified in | Category |
|---|---|---|
| `[?match]` | §5.2, §8.2 | Core — pattern dispatch (single-arm + multi-arm) |
| `[?modify]` | §8.10 | Core — pure-functional update |
| `[?with-open]` | §8.10.7 | Core — scoped-resource RAII |
| `[?with-scope]` | §8.10.8 | Core — dynamic-scoped context |
| `[?str]` | §8.12 | Core — compile-time string interpolation |
| `[?element]` | §6.4.2 | Core — computed-name element construction |
| `[?attr]` | §6.4.2 | Core — computed-name attribute (attr position only) |
| `[?entry]` | §6.4.2 | Core — computed-key map entry (inside `{…}` only) |
| `[?name]` | §6.4.2 | Core — shared name sub-form (`set-attr`/`rename`) |
| `[?quote]` | §6.4.3 | Core — quasiquote (eager; two-color hygiene) |
| `[?unquote]` | §6.4.3 | Core — quasiquote hole (single value) |
| `[?splice]` | §6.4.3 | Core — adopts a sequence value's members into element content (R-A1: a sequence value cannot BE element content; `[?splice]` is the syntactic adopter, alongside contributing `[?for]`) |
| `[?eval]` | §6.4.4 | Core — tree-eval (reuses `cx:eval` sandbox) |
| `[?for]` | §7 | Core — for-comprehension (Sequence outer) |
| `[?for-array]` | §7 | Core — for-comprehension (Array outer) |
| `[?for-map]` | §7 | Core — for-comprehension (Map outer) |
| `[?let]` | §8 | Core — local binding |
| `[?fn]` | §8 | Core — function literal |
| `[?def]` | §12.2 | Module — module-level function |
| `[?lib]` | §12.1 | Module — module import |
| `[?const]` | §12.3 | Module — module-level constant |
| `[?if]` | §8 | Core — conditional |
| `[?else]` | §8.13 | Core — value-or-default coalesce (`getOrElse`; on err + absence) |
| `[?do]` | §8.14 | Core — evaluate-for-effect sequencing (values discarded; first `[err]` propagates; yields `null`) |
| `[?loop]` | §8.15 | Core — condition-driven loop; `[break]`/`[continue]` clause-heads, all-explicit exits |
| `[?pipe]` | §6.4, §8.9 | Core — pipeline (prefix-only; bare stages; `[tap]`) |
| `[?map]` | §8 | Core — map (sequential or `[par]`) |
| `[?reduce]` | §8 | Core — reduce / fold (sequential or `[par]`) |
| `[?filter]` | §8 | Iterator stdlib — filter by predicate |
| `[?take]` | §8 | Iterator stdlib — prefix of `count` items |
| `[?drop]` | §8 | Iterator stdlib — suffix after `count` items |
| `[?take-while]` | §8 | Iterator stdlib — the leading items a `[using PRED]` passes, stopping at the first it fails (GAPS-1; case program-gap-259-take-while-lazy-and-stops, gap-259) |
| `[?drop-while]` | §8 | Iterator stdlib — every item after the leading run a `[using PRED]` passes, the predicate no longer consulted once one item fails; with `[?take-while]` the predicate prefix pair beside the count pair `[?take]` / `[?drop]` (Python's `itertools.takewhile` / `dropwhile`), lazy as `[?filter]` is, so `[?take-while [$range 1 *] [using …]]` is finite (GAPS-1; case program-gap-259-drop-while, program-gap-259-take-while-lazy-and-stops, gap-259) |
| `[?zip]` | §8 | Iterator stdlib — per-position tuples |
| `[?enumerate]` | §8 | Iterator stdlib — emit `(position, item)` pairs, the position 1-based (D4) |
| `[?chunks]` | §8 | Iterator stdlib — group by `count` |
| `[?concat]` | §8 | Iterator stdlib — flatten one level across sources |
| `[?cycle]` | §8 | Iterator stdlib — bounded repeat: a leading round count `[?cycle N SOURCE]` or an item bound `max=K` |
| `[?scan]` | §8 | Iterator stdlib — running-fold prefixes |
| `[?flatten]` | §8 | Iterator stdlib — flatten one level of nesting |
| `[?partition]` | §8 | Iterator stdlib — split by predicate |
| `[?group-by]` | §8 | Iterator stdlib — group by key: `(KEY, (ITEMS…))` pairs in first-seen key order, keys partitioned by value equality and each KEY the value the key function returned, its kind kept (an int stays an int, an atom an atom) *(RULED: GAPS-2, GAPS-1; #1819 §7, `program-gap-207-group-by-key-kind`, `program-gap-207b-group-by-atom-and-mixed-keys`)* |
| `[?to-sequence]` | §8 | Force-materialise — Iterator → Sequence |
| `[?to-array]` | §8 | Force-materialise — Iterator → Array |
| `[?to-map]` | §8 | Force-materialise — Iterator-of-pairs → Map |
| `[?view]` | §8 | View opt-in — zero-copy slice intent on one expr |
| `[?views]` | §8 | View opt-in — scoped view flip over a block |
| `[?retry]` | §10.2 | Resilience |
| `[?timeout]` | §10.2 | Resilience |
| `[?circuit-breaker]` | §10.2 | Resilience |
| `[?fallback]` | §10.2 | Resilience |
| `[?rate-limit]` | §10.2 | Resilience |
| `[?bulkhead]` | §10.2 | Resilience |
| `[?http-service]` | §10.3 | Services |
| `[?service-handle]` | §10.3 | Services |
| `[?http-client]` | §10.3 | Clients |
| `[?worker]` | §10.4 | Concurrency |
| `[?worker-handle]` | §10.4 | Concurrency |
| `[?channel]` | §10.4 | Concurrency |
| `[?subscribe]` | §10.4 | Concurrency |
| `[?monitor]` | §10.4 | Concurrency |
| `[?send]` | §10.4 | Concurrency |
| `[?receive]` | §10.4 | Concurrency |
| `[?try-send]` | §10.4 | Concurrency |
| `[?try-receive]` | §10.4 | Concurrency |
| `[?close]` | §10.4 | Concurrency |
| `[?select]` | §10.4 | Concurrency |
| `[?stop]` | §10.3, §10.4 | Lifecycle |
| `[?wait-for]` | §10.3, §10.4 | Lifecycle |
| `[?async]` | §10.5 | Async |
| `[?await]` | §10.5 | Async |
| `[?await-all]` | §10.5 | Async |
| `[?await-any]` | §10.5 | Async |
| `[?await-race]` | §10.5 | Async |
| `[?cancel]` | §10.5 | Async |
| `[?check-cancel]` | §10.5 | Async |
| `[?sleep]` | §10.5 | Async |
| `[?with-error-hook]` | §9.6 | Core — error observe / enrich / report hook |
| `[?with-caps]` | `security.md` §3 | Core — capability narrowing (deny-only) |
| `[?secret]` | `cxdm.md` §12 | Core — mark a value secret (redacted at boundaries) |
| `[?reveal]` | `cxdm.md` §12 | Core — declassify a secret (gated by `secret-reveal`) |
| `[?meta]` | §4.2 | Core — inert metadata annotation on a value |

Any `[?<name>` whose `<name>` is not in this registry **MUST** raise
`cx-err:CXER0100` (PARSE_ERROR) at parse time (`program-cx-pi-004`, `program-cxpath-010`). The complete set is
mirrored in `grammar.ebnf [127e]` ProgramDirName; gate 2 enforces
set-equality between this registry and the EBNF production.

### §4.2 Inert value annotations — `[?meta]` / `meta-of`

`[?meta {KEY: VALUE, …} FORM]` attaches an **inert metadata map** to the
value produced by `FORM`. The model is Clojure metadata: the annotation is
a side-band on the value, not part of its identity.

```
[?meta {visibility: :public, since: "0.8.0"} [api …]]
```

- **Inert.** `[?meta {…} FORM]` evaluates `FORM` and returns its value
  **unchanged** — zero runtime effect. Arithmetic, comparison, truthiness,
  pattern matching, and rendering all read **through** the annotation, so
  `[?meta {…} V]` behaves exactly as `V`. Only `meta-of` (below) and the
  XML serializer observe the map.
- **Annotation is a map.** The first argument MUST be a `{…}` map literal (`program-meta-002`, `program-meta-001`)
  (any keys; values are arbitrary CX data — atoms make natural flag
  values). A non-map first argument is `cx-err:CXER0100`.
- **Attached to the value.** The map rides with the value through bindings,
  returns, and serialization, and is reflectable on **any** value (scalar,
  element, collection) — not just definitions.
- **Ignored by equality.** Two values that differ ONLY in their metadata
  are `=` (metadata is not identity-participating), keeping the
  hashing / bijection model unchanged.
- **Stacking merges, last(outer)-wins.** Multiple `[?meta]` wraps on one
  form merge into a single flat map; on a key collision the outer
  (later-applied) wrap wins. Wraps never nest.

**Reflection — `[meta-of EXPR]`.** A reserved built-in (bareword head, no
sigil) that evaluates `EXPR` and returns its attached metadata map, or the
empty map `{}` when `EXPR` carries no metadata. It is not a CXPath axis;
composes like any expression. A user binding / closure named `meta-of`
shadows the builtin (homoiconic).

**Serialization.** A `[?meta]`-annotated value serializes to XML losslessly
via a reserved `<cx:meta>` element (see [`conversions.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/conversions.md));
formats with no native annotation (JSON / YAML / TOML / MD) drop it and
serialize the inner value.

**Identity (I1 row 14 of the epoch / #708, normative).** The annotation is
EXCLUDED from identity: the ONE lowering chokepoint that rewrites
evaluator-internal markers before a value crosses into the data-codec layer
unwraps the `[?meta]` wrapper exactly as the display renderer does, so
`cx:hash` / `cx:equal` / `cx:serialize` of an annotated value agree
byte-for-byte with the bare value. The map rides with the value through
bindings and returns only; CX-text serialization is transparent.

---

## §5. Patterns

A pattern is a literal CX subtree extended with binding holes
(`$name`), wildcards (`*`, `**`), type guards (`:TypeName`), and the
`direct=true` modifier. Pattern matching evaluates a pattern against
a candidate CX value, succeeds or fails, and on success produces a
set of binding-to-value mappings.

### §5.1 Pattern grammar (reference)

Per §4 EBNF. A pattern matches the structural shape of a CX element
or value; it MUST NOT contain runtime expressions in name or
structure positions (`program-match-multi-017`, `program-match-multi-018`). Attribute-value comparisons (`@attr=expr`) and
`[where …]` clauses (in `[?for]`) MAY contain arbitrary expressions
including function calls.

**Head-bind.** Every pattern head kind takes an optional binding that
captures the WHOLE matched element: `[*$x]`, `[**$x]`, `[:T$x]` and
`[NAME$x]` (grammar [126a]). On a wildcard, deep or type-guard head the
binding may be separated by whitespace (`[* $x]`); on a Name head it
MUST be glued (`program-match-head-bind-whole-element-1172`, `program-match-body-bind-auto-unwrap-unchanged-1172`) — `[cat$n]` — because a whitespace-separated `$n` after
a name is a body item (`[cat $n]`, rule 5's auto-unwrap). A head-bind
never unwraps and takes no path steps.

**Attribute rest.** `@* $a` (grammar [126d]) binds the attributes the
pattern's other `@` predicates do not name, as a map — see §5.2 rule 10a
for the normative reading and its interaction with rule 5
(**RULED: 1270-Q1**, **1270-Q2**).

### §5.2 Matching semantics

Pattern matching is structural. Given a pattern `P` and a candidate
value `V`, matching proceeds by case:

1. **Element name.** If `P`'s head is a literal name `N`, `V` MUST
 be an element with name `N`; otherwise match fails (`program-match-head-bind-whole-element-1172`, `program-for-001`).
2. **Wildcard `*`.** Matches any single element regardless of name.
3. **Recursive wildcard `**`.** Matches any element at this position
 or deeper inside the candidate. To search the document for an
 arbitrary-depth match, use a CXPath `//pattern` path value (§5.5)
 or a `[?for]` pattern-generator over a `//` path (§7.5).
4. **Type guard `:TypeName`.** `V` MUST be an element whose schema
 type is `TypeName` (per `schema.md` §… type
 resolution); otherwise match fails (`program-match-of-012`, `program-match-of-013`).
5. **Binding `$x` (body position).** Always succeeds at this position;
 the binding's value depends on whether the surrounding pattern
 carries **attribute predicates**:

 - **With attribute predicates** — `[NAME @attr… $x]` — `$x` binds
 to the matched element. The attributes are the filter, the
 binding is "what I just selected", and the caller may want to
 navigate further on the result (read other attrs, walk children).
 The attribute **rest** `@* $a` (rule 10a) counts as an attribute
 predicate here (**RULED: 1270-Q2** (ii)): it names every attribute, so
 it is the strongest form of "the pattern carries attribute predicates",
 and `[cat @* $a $n]` binds `$n` to the matched element. The alternative
 would make `[cat @* $a $n]` and `[cat @k $k $n]` disagree about `$n` for
 the same candidate — exactly the surprise this rule exists to remove.

 - **Without attribute predicates** — `[NAME $x]` — `$x` auto-
 unwraps the body of the matched element:
 - empty body → the matched element itself (no value
 to unwrap; e.g. `[item $i]` against `[item]` binds
 `$i = [item]`)
 - single text body → that text as a string scalar
 (e.g. `[name $n]` against `[name Alice]` binds `$n = "Alice"`)
 - single scalar body → the scalar value (preserving type)
 (e.g. `[price $p]` against `[price 12]` binds `$p = 12 : int`)
 - single child of any other kind → that child, whatever its kind:
 an element child is that element, a sequence child that sequence
 (e.g. `[ok $s]` against `[ok [a]]` binds `$s = [a]`, and against
 `[ok (1, 2)]` binds `$s = (1, 2)` — never the `[ok …]` subject)
 (RULED: PCHLD-1, which amends 1172-Q1a's structured-body arm; GAPS-1; case program-match-multi-028, gap-118; program-match-multi-029)
 - several children → the matched element itself
 (e.g. `[user $u]` against `[user [name Alice] [age 30]]` binds
 `$u` to the whole `[user …]` element)

 This matches the natural reading: when a pattern names an
 attribute-filtered element, `$bind` is the element. When a pattern
 names a value-wrapping element with no attribute filter, `$bind`
 is the value it wraps — its one child. A record read whole (to walk
 its fields: `$u/name`, `$u@id`) is bound by the head-bind below,
 `[user$u]`, which does not depend on how many children it carries.

 To capture the whole element regardless of attrs/body shape, bind
 on the HEAD: `[NAME$x]` — the `$x` glued to the name, no whitespace
 (§5.1). The name is tested and `$x` is the matched element,
 unconditionally: text body, scalar body, structured body, empty
 body, attribute-only, with or without attribute predicates. The
 one visible difference from `[NAME $x]` is the space: glued is the
 head-bind, spaced is a body item under the auto-unwrap above. (A
 `*` body item does NOT do this: `[NAME * $x]` is two body items,
 `*` then `$x`, and binds the second child — grammar [126g]; the GLUED
 `[NAME *$x]` is the body rest of rule 7 and binds every child as a
 Sequence.)

 Worked examples:

 ```cx
 # text-body element → binding captures value
 [?for [name $n] [yield $n]]
 # matched against [name Alice] → $n = "Alice"; yields "Alice"

 # single element child → binding captures that child
 [?for [user $u] [yield $u]]
 # matched against [user [name Alice]] → $u = [name Alice]

 # the whole record, whatever its body → head-bind
 [?for [user$u] [yield $u]]
 # matched against [user [name Alice]] → $u = [user [name Alice]];
 # yields the whole element

 # multi-binding into a clean record
 [?for [user [name $n] [email $e]] [yield [pair name=$n email=$e]]]
 # matched against [user [name Alice] [email a@x.com]]
 # → $n = "Alice", $e = "a@x.com"
 # → yields [pair name='Alice' email='a@x.com']
 ```
6. **Attribute tests.** Each `@attr*` clause in the pattern MUST be
 satisfied by the candidate's attributes (`program-match-multi-019`, `program-match-multi-020`):
 - `@attr` — attribute exists
 - `@!attr` — attribute does not exist
 - `@attr=expr` — attribute value equals `expr` (after expr
 evaluation in current scope)
 - `@attr relop expr` — attribute value satisfies the comparison
7. **Body children.** Body children in the pattern MUST appear in the
 candidate's body in the same relative order (`program-match-multi-021`, `program-for-008`). Other children MAY
 appear between them. The `direct=true` modifier (§5.3) tightens
 this to "no intervening children."
 A **rest** `*$r` — the `*` glued to the binding, no whitespace — as the
 FINAL body item binds the children after the last fixed item matched as a
 **Sequence**, as a sequence pattern's rest does (rule 12): `[ok $a *$r]`
 against `[ok 1 2 3]` binds `$a = 1` and `$r = (2, 3)`, `[ok *$r]` binds
 `$r = (1, 2, 3)`, and with no child left `$r` is the empty Sequence `()`.
 The spaced `[ok * $r]` is two body items (`*` then `$r`, grammar [126g]) and
 binds one child, as before; a rest that is not the last body item is a parse
 error, and a body that also carries `**` takes no rest. The reader makes the
 glued `*$r` the [140f] rest-bind ([126g] RestBind), so `cx fmt` writes it back
 glued (GAPS-1; cases program-match-multi-030, program-match-multi-031,
 cx-core-data fmt-084, gap-119)
8. **Scalar literal patterns.** In a `[case …]` arm of `[?match]`, a
 pattern that is a scalar literal (int, float, string, bool, null,
 date, datetime, **atom** per)
 matches iff the candidate value has the same kind AND same canonical
 representation. No coercion: `[case 200 …]` does not match `"200"`,
 and `[case :ok …]` does not match `"ok"`. Use
 `[case _ [where [eq [cast $v :int] 200]] …]` for coerced match. Atom patterns are surface `:NAME` per §3.6 below.
9. **Plain attributes (non-`@`).** A plain attribute clause `attr=VALUE`
 in a pattern (no leading `@`) is a **structural-equality test** on the
 candidate's attribute named `attr`: the candidate MUST carry an
 attribute `attr` whose value is structurally equal to `VALUE` (`program-match-multi-022`, `program-sap-O1-01p-attr-plain-equality`, `program-attr-bare-004`) (same
 kind and same canonical representation, no coercion — consistent with
 element equality and with the scalar-literal rule 8). This is the
 pattern-position dual of the `attr=VALUE` element-construction surface
 (§6.4.1): the same surface that *builds* `[user id=1]` also *matches* it.
 So `[user id=1]` matches a candidate `[user id=1]` and fails against
 `[user id=2]`. The leading-`@` forms (rule 6) remain the way to express
 existence (`@attr`), absence (`@!attr`), expression-valued comparison
 (`@attr=expr`), and relational predicates (`@attr relop expr`); a plain
 `attr=VALUE` is shorthand for the equality case against a structural
 literal `VALUE`.
10. **Attribute / map value-capture.** `@attr=$x` binds the matched attribute's
 value to `$x` (`[err @code=$c]` captures the err's code); `{key: $x}` binds a
 map value (`{role: $r}` captures the role). Combined with a type-test it is
 `@attr=$x::T` (capture-and-test, rule 14). This complements rule 6 (predicate,
 comparison only) and rule 9 (equality, literal only) — neither of which
 *captures*.
10a. **Attribute rest — `@* $a`** (grammar [126d]; **RULED: 1270-Q1**). Binds the
 candidate's attributes that the pattern's **other** `@` predicates do not name,
 as a **map** (name → typed value) in the **candidate's own attribute order**;
 `{}` when none remain, and `{}` when the candidate carries no attributes.
 `[cat @k @* $a]` against `[cat k=1 j=2 hello]` binds `$a = {j: 2}`; with no
 other attribute predicate there is nothing to subtract, so `[cat @* $a]` binds
 **every** attribute (**RULED: 1270-Q2** (i)). Values carry their read typing —
 `k=1` binds the int `1`, the same value an `@k=$k` capture (rule 10) binds. This
 is the attribute-axis counterpart of the map rest (rule 11) and the sequence /
 array rests (rules 12–13): without it the pattern language could say "the
 children I did not name" but not "the attributes I did not name".
 An `@*` with no binding is `cx-err:CXER0100` — the rest is a capture, so there
 is nothing for it to mean without a name.
11. **Map literal & map rest.** `{k: v}` matches a candidate Map structurally
 (rule 9 equality on each pair). Map patterns are **open (subset)**: `{role: $r}`
 matches any Map carrying ≥ that key. A **rest** `{k: v, *$rest}` binds the
 unmatched pairs as a **Map** (name→value). Match is **by key (unordered)**;
 duplicate keys are n/a (`cxdm.md` forbids them). A key's identity — for the
 match, for the rest's "already matched" set, and for the canonical form — is
 the pair **(kind, image)**, so `{'7': $s}` does **not** match an `int` key `7`
 (RULED: 777-1a). A bare-Ident key and its quoted spelling are the **same**
 key (`lexicon.ebnf` [L87]), both `string`. Pattern keys admit the same kinds
 a literal writes (rule below).
12. **Sequence literal & spread.** `(a, b, c)` matches a Sequence **closed**
 (exactly that arity). A **rest** `(a, *$rest)` binds the remaining items as a
 **Sequence** (`*` only — **not** `**`, which is the element/Document descendant
 marker). Match is **positional**. The rest may stand at **any one position**
 — first, middle or last: the items before it match the value's head, the items
 after it its tail, and the rest binds what lies between (`('graph {', *$body,
 '}')`, `[*$rest, $a, $b]`); a pattern carries at most one rest, and a second is
 refused at parse `cx-err:CXER0100` *(RULED: GAPS-1, #1810 §8;
 `program-gap-158-rest-before-items`, `program-gap-158b-rest-binds-the-middle`,
 `program-gap-158c-two-rests-refused`)*.
 A sequence pattern is a **consumer** of a lazy Iterator (§6.7): an Iterator
 candidate is forced, as `$count` forces it, and matched as the Sequence it
 prints as — `[?match [?take 2 (3, 2, 1)] ($a, $b) [yield $b]]` is `2`. A
 statically infinite Iterator is never forced whole, and one whose forcing
 collapses to its err-terminal (§9.2) is no Sequence; both are a non-match.
 (GAPS-1; case program-match-single-041, gap-107; program-match-single-042)
13. **Array literal & spread.** `[1, $x, 3]` matches an Array structurally
 (closed); `[1, *$rest]` binds the remaining items as an **Array** — the rest at
 any one position, as in rule 12. Array literal
 patterns are disambiguated from the `[head …]` element-pattern surface by the
 comma-separated item form (an array pattern has `,`-separated items and no head
 name). Match is **positional**. A comma-less `[$k]` (or `[$k::T]`) is the
 **one-item** array pattern: it matches a one-item array and binds its item, as
 `[$k, $j]` matches a two-item one *(RULED: GAPS-2, GAPS-1; #1819 §5,
 `program-gap-205-one-item-array-pattern`)*.
 **Rest forms (rules 11–13).** A rest takes a value-kind test, `*$xs::T`, that
 every item it collects must pass (for a map rest, every value) — one item that
 fails it is a miss, and the comma-less `[*$xs::T]` is the array pattern (the
 glued `[*$x]` with no test stays rule 2's head-bind) *(RULED: GAPS-2; #1819 §14,
 `program-gap-214-typed-rest`)*. `*_` is the **anonymous** rest — it binds
 nothing, as `_` is the anonymous item: `[$a, $b, *_]` *(RULED: GAPS-2;
 #1819 §15, `program-gap-215-anonymous-rest`)*.
14. **Type-kind test `::T`.** `$name::T` is a **typed bind** (binds the value and
 tests its CXDM value-kind is `T`); `_::T` is the **anonymous** test (tests, binds
 nothing). `T` ranges over the full `KindName` set (§12.7) — scalar kinds
 (`int`/`float`/`bool`/`string`/`date`/`datetime`/`bytes`/`null`/`atom`),
 `element`/`document`/`text`/`scalar-node`/`comment`/`pi`/`directive`, `array`,
 `sequence`, `map`, `path`, `iterator`, and the shorthands `number` (every numeric
 kind) and `integer` (int or bigint) — §12.7.1. **No atom collision:** atoms are
 single-colon (`:int` is the atom), type-kind tags are double-colon glued
 (`::int`). This is **distinct from** the single-colon `:TypeName` schema-type
 guard (rule 4), which tests an element's **schema type**; `::T` tests the
 **value kind**. Attribute-position type-test: `@name::T` tests the attr value's
 kind; `@name=$x::T` captures-and-tests.

#### §5.2.1 Applicability Matrix (the `UNIFORM` gate — normative)

Rows are the CXDM `Item` taxonomy (`cxdm.md` §2) plus the attribute sub-domain
(attributes are accessed via the `@name` axis, `cxdm.md` §2.4 — a sub-row of
Element, not a first-class Item). Every cell is ✅ (covered), ❌ (a defect if
unjustified), or — (n/a, genuinely meaningless). Every non-✅ cell carries a
written rationale.

| row | literal pat | `$bind` | `_` wildcard | spread / partial | type-test (`::T`) |
|---|---|---|---|---|---|
| **Scalar** — bool/int/float/string/date/datetime/bytes/null/atom | ✅ | ✅ | ✅ | — *(no members)* | ✅ `$n::int` / `_::float` |
| **Element** (Node) — tag + children | ✅ | ✅ | ✅ | ✅ `*`/`**` children | ✅ |
| ↳ Element **attributes** (`@a=v` / plain `a=v`) | ✅ | ✅ `@a=$c` (capture) | ✅ | ✅ `@*$rest` | ✅ `@a::T` |
| **Other Nodes** — Text/ScalarNode/Comment/PI/Directive | — *(no literal head; via `$c::comment` typed-bind)* | ✅ | ✅ | — *(leaf)* | ✅ `_::text` |
| **Document** (Node) — has children | ✅ | ✅ | ✅ | ✅ `*`/`**` | ✅ `_::document` |
| **Array** `[a,b,c]` | ✅ `[1,$x,3]` | ✅ | ✅ | ✅ `[1, *$r]` | ✅ `_::array` |
| **Map** `{k: v}` | ✅ | ✅ `{k: $x}` (capture) | ✅ | ✅ `{k:v, *$rest}` | ✅ `_::map` |
| **Sequence** `(a,b,c)` | ✅ | ✅ | ✅ | ✅ `(1, *$r)` (`*` only) | ✅ `_::sequence` |
| **Sequence-as-Item** (boxed) | ✅ *(matches the boxed item; does NOT unbox)* | ✅ | ✅ | — *(opaque box; unbox first)* | ✅ `::sequence` |
| **Path** | n/a *(non-match; realize first)* | ✅ | ✅ | n/a *(non-match)* | ✅ `::path` |
| **Iterator** | n/a *(non-match; realize first)* | ✅ | ✅ | n/a *(non-match)* | ✅ `::iterator` |

**Non-✅ cells (documented exceptions, not holes):**
- **`—` spread, 3 cells:** a **Scalar**, an **Other-Node leaf**, or a boxed
  **Sequence-as-Item** has no item-children to spread (a boxed sequence is opaque
  — unbox it first). Genuinely meaningless.
- **Path / Iterator literal & spread = NON-MATCH, not an error.** A structural
  (array/sequence) pattern against a Path or Iterator **does not match** — it
  **falls through to `[else]`**; it is **not** a raised `cx-err` (pattern
  *kind*-mismatch is the universal non-match rule). To destructure their contents,
  **realize first** (`items($iter)` → Array; evaluate a Path → Sequence). `$bind`,
  `_`, and `::T` stay ✅.
- **Other-Node structural-literal:** Text/ScalarNode/Comment/PI/Directive have no
  natural literal-head pattern surface; matched by a **typed bind** `$c::comment`
  (binds the node *and* tests its kind).

**Sequence-as-Item does NOT unbox on match.** `cxdm.md` §2.7 preserves a boxed
Sequence-as-Item's nesting; the pattern matches the **boxed item as a unit**
(`::sequence` type-tests it). To match its contents, unbox first.

#### §5.2.2 Pinned pattern semantics (normative defaults)

| Question | Default | Rationale |
|---|---|---|
| Sequence / Array open vs closed | **Closed** — `(1,2,3)`/`[1,2,3]` match exactly that arity | positional/ordered data; exact length least-surprising |
| Map / attributes open vs closed | **Open (subset)** — `{role:$r}` matches any map with ≥ that key | keyed & extensible |
| Rest `*$rest` — sequence | binds remaining as a **Sequence** | preserves the matched kind |
| Rest `*$rest` — array | binds remaining as an **Array** | preserves the matched kind |
| Rest `*$rest` — map / attributes | binds unmatched pairs as a **Map** | keyed leftovers are a keyed value |
| Rest surface | map `{k:v, *$rest}`; attrs `[NAME @a=v @*$rest]`; seq/array `(a, *$rest)` / `[a, *$rest]` | one rest-marker per kind; `**` is element/Document descendant only |
| Ordering | sequence/array **positional**; map/attributes **by key (unordered)** | mirrors each kind's equality (`cxdm.md` §5) |
| Duplicate keys | **n/a** — `cxdm.md` forbids duplicate Map keys / attr names | the data model guarantees uniqueness |
| `**` vs `*` | `*` = this level's tail; `**` = descendant (element/Document only) | reuses the admitted element-child `*`/`**` distinction |

If all clauses succeed, the match yields the union of all bindings.
If any clause fails, the match fails and no bindings are produced.

### §5.3 The `direct=true` modifier

`direct=true` appears as an attribute at the start of a pattern body.
It requires that the body children in the pattern appear as direct,
consecutive children in the candidate body, with no intervening
siblings.

```cx
[* direct=true [h2 $h] [p $p]] # h2 immediately followed by p
[* [h2 $h] [p $p]] # h2 then p somewhere, gaps OK
```

The `direct=true` attribute applies only to the immediate enclosing
pattern body. To require consecutive children at a deeper level, the
inner pattern carries its own `direct=true`.

### §5.4 Type guards and schema scope

A type guard `:TypeName` at the head of a pattern restricts the match
to elements whose schema type is `TypeName`. If no schema is in scope,
type guards MUST raise `cx-err:CXER0100` (PARSE_ERROR) at program load (`program-match-of-011`, `program-match-multi-g6-13-type-guard-without-schema`)
time.

#### §5.4.1 Schema scope for programs (normative) — RULED: EN-1 P1/P15

A program module's **schema scope** is the set of schemas its type
names resolve against. It is what BOTH the `:TypeName` guard here and
the `[of TypeName]` match clause (§8.2) consume — one resolution,
defined once.

Scope is the union of:

1. the module's **`[?cx schema=PATH]`** directives, and their inline
 twin **`[?cx schema-inline …]`**, whose children are the schema
 document itself (`schema.md` §13 / §13.1). Both are read at MODULE
 LOAD, never as values. A module may carry **more than one** — the
 in-scope set is their union. (The data-document single-directive
 rule `S009` is unchanged; it governs the data reading.)
2. then the module's **`cx.lock` `[schemas]` pins** (`schema.md`
 §13.3), resolved name → hash → content, fail-closed at every hop.

The **runtime registry** (`register-schema`) is deliberately EXCLUDED
from load-time scope: load-time meaning may not depend on runtime
mutation order.

Resolution consults the two sources **in that order** — a name found
among the module's own directives wins over the same name among its
pins. Within one source, a name declared by two in-scope schemas is
**ambiguous** and refuses, naming the candidates. An unresolvable name,
or any name at all with no schema in scope, likewise raises
`cx-err:CXER0100` at program load.

**Scope is resolution-only.** It feeds type resolution and nothing
else: it never auto-validates `$doc` or any data root — validation
stays an explicit act (`cx validate`, `validate-against`) — and the
`--schema` CLI flag remains a validate-surface flag with no effect on
program scope.

#### §5.4.2 What a type guard tests (normative) — RULED: EN A3

A `[:TypeName …]` guard tests the element's **SHAPE** against the named
type — its element name and declared structure. It does **not** run the
type's constraint clauses (`[enum]`, `[range]`, `[pattern]`, `[len]`,
…).

A type guard is a **discriminator**, not a validator: it answers "which
variant is this", which is the question a pattern position asks. Full
validity is a different question, asked explicitly (§5.4.1). The line
is the one `schema.md` already draws between its algebraic body shapes
(§4) and its constraint catalog (§7).

Two consequences follow, both deliberate:

- A `[:Job $j]` arm fires on an element that IS a job but carries a
 constraint violation. That is correct — the author's job-handling arm
 should run for a malformed job, not silently decline exactly when the
 job is broken.
- Because the guard cannot fail on constraint grounds, it **structurally
 covers** its variant for `[of]` exhaustiveness (§8.2), unlike a
 `[where …]`-guarded arm, which never contributes to coverage.

`[of TypeName]` (§8.2) is the other half of the pair and asks the other
question — membership of a scrutinee in a declared type — and therefore
DOES run the full validator. The two are not one test in two spellings.

### §5.5 CXPath — path value kind

Selection and pattern-generator iteration both express through
CXPath path values and the `[?for]` directive:

| Form | Notes |
|---|---|
| `//user` | Path value — evaluates to matching nodes |
| `[?for [user $u] [yield $u]]` | Pattern-generator form (§7.5) |
| `//user[= $_@active true]` | Predicate in path |
| `[?for [user [email $e]] [yield $e]]` | Nested pattern |

A **Path** is a first-class value kind (sixth kind per `cxdm.md` §2.8).
`//user[= $_@active true]` parses to `cx.PathNode { steps: […] }`. Evaluation
produces a `Sequence` of matching nodes. Round-trips in canonical emit as
the terse `//` form. Grammar: `grammar.ebnf` [130]–[131], [135], [159].

#### §5.5.1 CXPath semantics and desugar table

| Path form | Equivalent `[?for]` | Notes |
|---|---|---|
| `//name` | `[?for [name $n] [yield $n]]` | Descendant element by name |
| `//name[= $_@a v]` | `[?for [name @a=v $n] [yield $n]]` | With attribute predicate |
| `//name/child` | `[?for [name [child $c]] [yield $c]]` | Child step |
| `[$count //name]` | `[$count [?for [name $n] [yield $n]]]` | Aggregation |
| `//name` in `[?if]` | truthy iff sequence non-empty | EBV per `cxdm.md` §6 |

CXPath aligns with XPath 3.1 on path syntax (axes, name tests,
predicates) and intentionally diverges on data-model fundamentals
(sequence-flat per `cxdm.md`, no namespace inheritance assumptions,
no XML-typed-value layer). Divergences are noted at the production
that introduces each construct.

#### §5.5.2 Predicate evaluation

A CXPath predicate `[expr]` is the **general-predicate form** The body
`expr` is any CX expression coerced via EBV (`cxdm.md` §6).
Three reserved bindings are in scope inside every predicate body:

| Binding | Value | Type |
|---|---|---|
| `$_` | the current candidate item | any item kind |
| `$_position` | 1-based index of the candidate within the candidate sequence | `int` |
| `$_last` | size of the candidate sequence | `int` |

**Evaluation order (normative).** For an N-item candidate sequence
the runtime materialises the sequence eagerly, then for each
candidate `c_i` (i = 1..N):

1. Bind `$_` to `c_i`.
2. Bind `$_position` to `i`.
3. Bind `$_last` to `N`.
4. Evaluate the predicate body to a CX value `r`.
5. Compute `EBV(r)`.
6. Keep `c_i` in the output iff `EBV(r) = true`.

**Homoiconic predicate bodies — the XPath-parity sublanguage is
retired.** A predicate body is CX code. The former parse-time sugar —
infix comparisons (`@a=v` and `!=`/`<`/`<=`/`>`/`>=`), paren function
calls (`count(*)`, `contains(...)`), infix `and`/`or`, `instance of` /
`cast as`, infix `union`/`intersect`/`except`, and `||` — is a parse
error (`cx-err:CXER0100`) inside predicate bodies exactly as at every
other expression position. No tombstone, no dual-accept (grammar.ebnf
[132]–[134] retirement note). Built-ins are invoked head-dispatch
(`[$count $_/*]`, `[$contains $_@name "x"]`); the set operators are
the reserved prefix heads `[union A B]` / `[intersect A B]` /
`[except A B]` (§6.5), valid in every expression position; `||` is
the `[$concat …]` builtin.

**Fused brackets.** When the body is a form, the predicate's own
brackets serve as the form's brackets — one bracket pair, never
`[[…]]` (grammar [159a]/[159b]). An operator form fuses as
`//user[= $_@id 991]`; a head-dispatch call fuses as
`//user[$flagged $_]`; a directive fuses as `//user[?match $_ …]`.
Nested subexpressions inside a fused body are ordinary
fully-bracketed forms:

```cx
//order[and [= $_@status :open] [> $_@total 100]]
```

**Notation atoms.** Four operator-free atoms are path notation with
defined semantics — NOT rewrite sugar; the renderer never converts
between an atom and its general-form equivalent in either direction:

| Atom | Keeps the candidate iff |
|---|---|
| `[N]` (positive integer literal) | `$_position` = N |
| `[@name]` | `[$exists $_@name]` |
| `[@!name]` | `[not [$exists $_@name]]` |
| `[name]` / `[axis::name]` | `[$exists $_/name]` / `[$exists $_/axis::name]` |

The canonical renderer emits every predicate exactly as written.

**Scope rule.** `$_` rebinds at every enclosing PredicateExpr per
standard lexical scoping; the innermost predicate's `$_` shadows
every outer. `$_position` / `$_last` likewise rebind. References
to `$_position` / `$_last` **outside** a predicate body raise
`cx-err:CXER0231` (E_RESERVED_BINDING_USE) at parse / module-load.

**Step-scoped named binding `(bind …)`.** A path step may carry an
optional `(bind $NAME)` parenthesised postfix annotation between its
NodeTest and any trailing predicates (grammar [160], ).
The step's focus is bound under `$NAME`, visible in every predicate
enclosed by the step and in every subsequent step of the same
PathExpr. `(bind $_)` is rejected with `CXER0232`
(E_RESERVED_BIND_NAME). Worked example:

```cx
//team (bind $t) / member[and [= $_@role "lead"] [>= [$count $t/member] 3]]
```

**Purity.** Every PredicateExpr body MUST be **pure** (`pred-011`).
A body containing a call to a function annotated `impure` (.5.x below)
is rejected at parse / module-load with `cx-err:CXER0230`
(E_PREDICATE_NOT_PURE). The check is sound: every accepted
predicate is provably pure under the purity-inference rules.

### §5.6 Examples (informative, fixtures in conformance/code.txt)

```cx
# path value — all active users' emails
[?for [user @active=true [email $e]] [yield $e]]

# path value in aggregation
[$count //user[= $_@active true]]

# path value in [?if] truthiness gate
[?if //admin [then [admin-panel]] [else []]]

# name+email pairs using [?for] pattern-generator
[?for [user [name $n] [email $e]]
 [yield [pair name=$n email=$e]]]

# adjacency (next sibling) — direct=true modifier
[?for [* direct=true [h2 $_] [p $p]] [yield $p]]
```

---

## §6. Bindings, paths, function calls

### §6.1 Bindings

A binding is `$name` where `name` is an identifier per `lexicon.ebnf` §2.
Bindings are introduced by:

- Pattern matches (§5)
- For-comprehension generators (`[in $x SRC]` — §7)
- Let-bindings (`[?let [= $x EXPR] BODY]` — §8)
- Function parameters (§6.3)

Bindings are lexically scoped to the directive that introduces them.
A binding MUST NOT be referenced outside its enclosing directive (`program-let-010`, `program-let-011`, `program-cxpath-bind-006`).
Rebinding the same name inside an inner scope shadows the outer
binding (no error).
A call head reads the same lexical order (#1135), with one fall-through: a
binding that holds a value that is not callable never captures a call, so
`[$f …]` then reaches the `[?def f]` or the builtin `f` — for a builtin and a
def alike (`program-shadow-007`, `program-shadow-008`). `cx lint` reports a
parameter written as a call head that a def or builtin also names as
`CX-L019` (cli.md §3.5) *(RULED: STREAM-1, cx-private#1843 §2)*.

### §6.2 Path access

**Any value's bracket takes a step (RULED PS-1, 2026-08-20, #886):**
every program-position bracketed value form's closing bracket accepts
the same compact-step postfix — bindings, call results, directive
results (`[?let …]/name`, `[?if …]@attr`, the `[?for]` family),
operator forms (`[+ 1 2]/x`), element literals (`[user [b 1]]/b`),
and collection literals (`[1, 2]/x`, `(1, 2)/x`, `{a: 1}.a`) — one
rule, no seams. Bindings and every bracketed result carry the
value-meaningful compact CXPath steps (grammar [135]/[135a]; RULED
BP-1 + CRS-1 + PS-1, 2026-08-20):

| Syntax | Meaning |
|---|---|
| `$x/name` | Direct child element named `name` |
| `$x/*` | All direct children |
| `$x//name` | Descendant element named `name` |
| `$x/..` | Parent of the current focus |
| `$x/name[pred]` | Child filtered by predicate |
| `$x/name[pred]/more` | Chained path after predicate |
| `$x@attr` | Attribute named `attr` (typed value — `cxdm.md` §2.4) |
| `$x.key` | Map-key access (when `$x` is a decoded map) |
| `$x.$k` | The same access with the key **computed** at walk time from the binding `$k` (RULED PYE-1a/PYE-1b, #925) — as do `$x/$k`, `$x//$k`, `$x@$k` on the name axes |
| `$x.[EXPR]` | The same access with the key **computed by a form** — one bracketed form (a call, an operator form, a directive, an element) glued to the `.`, evaluated at walk time in the read's scope; its value keys the step under `$x.$k`'s rules (the full (kind, image) key identity, the same refusals), an err it answers is the read's refusal, and a step after its closing bracket continues the outer path (`$m.[$concat $k].b`). Grammar [135c] (RULED: GAPS-2, cx-private#1819 §17; `program-gap-217-computed-path-step`, `program-gap-217b-computed-path-step-forms`) |
| `[$f …]@attr`, `[$f …]/name`, … | The same steps on a **call result** (byte-adjacent to the closing `]`; RULED CRS-1) |
| `[?let …]/name`, `[+ 1 2]/x`, `{a: 1}.a`, … | The same steps on **any bracketed value's result** — directives, operator forms, element / collection / slice literals (byte-adjacent; RULED PS-1) |

Explicit `axis::` spellings are **not** value-path surface (RULED
BP-1): lateral and ancestor axes have no referent on a detached value,
and the parser refuses them with a diagnostic naming the rooted-path
alternative (`//…/axis::name`), where all twelve [131a] axes apply.

Paths chain left-to-right:

```cx
$user/profile/name # child of child
$user/* # all children
$user//email # any descendant named 'email'
$order@total # attribute
$config.database.host # map-key access into nested map
[$first $rows]@v # attribute of a call result (CRS-1)
[$nth $xs $i]/* # children of a call result
```

**Two computed-key map reads, two miss flavors — pick by what a miss
means.** A key held in a binding reaches a map value two ways, and they
differ *only* in the answer to a miss:

| Read | Miss |
|---|---|
| `$m.$k` — the computed member step | **fail-loud**: `cx-err:CXER0001`, "no member". `[?else $m.$k DEFAULT]` recovers |
| `[$map:get $m $k]` — [`cx-stdlib/map`](../stdlib/map.md) | the **absence channel** `()`, composing with `[?else]` like every other miss. A non-scalar key refuses (`cxdm.md` §2.6 admissible key scalars) |

Take the step when an absent key is a bug at that line, and `get` when a
default is the point. The two together with §6.3b's operator values are
the operator-table idiom: `{'+': [+ _ _]}` built as data, the operator
fetched by a runtime token, then applied.

**Result steps ≡ bind-then-step (RULED CRS-1, generalized by PS-1).**
A step run on ANY bracketed form's result destructures the RESULT
VALUE with exactly the binding machinery — same step set, same
adjacency gate, same unwrap and distribution rules below:
`[$string [$f a]/name]` is identical to
`[?let [= $t [$f a]] [$string $t/name]]`, and likewise
`[?if C [then E]]/name`, `[?for …]/x`, `[+ 1 2]/x`, `{a: 1}.a` each
equal binding the form's result and stepping the binding. Semantics
are kind-driven and total: a child step on a scalar yields empty
(absence), `@attr` on a non-element refuses typed (CXER0001) —
exactly as on a binding of that value.

A whitespace-separated step token stays a separate operand
(`[$count //*]` is head-plus-argument; a spaced `/x` after any
closing bracket keeps its current reading), and a call **head** never
carries steps (`[$fn/x …]` refuses — a head is a name, not a value).
Pattern-position brackets (match arms, clause children) are bind
sites, not values — no steps. Data documents are untouched: steps are
program surface only.

**Terminal labeled-field unwrap.** A *simple field accessor* —
a binding path whose every step is a plain `/name` child step with no
predicate, resolving to a single focus — auto-unwraps its final step when
that step selects exactly one child holding a single item: the read yields
that inner value rather than the wrapping element. So for
`[result [value 42] …]`, `$r/value` reads `42` (not `[value 42]`). This is
the read counterpart of the simplest-adequate field model (a labeled field
is a plain child; reading it returns its content), and it is **uniform
over content kinds**: the inner value may itself be an element — for
`[box [life [evidence …]]]`, `$b/life` reads the `[evidence …]` element.
This is the platform's field-read idiom (`$response/body`,
`$r/next-generator`, `$task/status`, …) and is load-bearing throughout the
standard library. Node-set queries — any path with a predicate, a
descendant/wildcard/parent axis, or multiple matching children
(`$doc/user[= $_@active true]/name`) — are unaffected and return elements
per the table above.

**Composition with aggregation (normative — owner ruling 2026-07-23,
#584).** Because a simple field accessor yields the field's *content*,
aggregating over it aggregates the content: `[$count $x/field]` over a
field holding one element reports **that element's own arity** (3 for the
`[life [evidence [id…] [kind…] [val…]]]` example above), 0 for an empty
field, and N for an N-item field. This is the deliberate consequence of
the field model, not a defect — a field read answers "what is in the
field", never "how many children matched". Code that wants
**match-counting** must use a node-set form, which never unwraps: the
descendant axis (`[$count $b//life]` = 1), a wildcard read over the parent
(`[$count $b/*]` = 1), or a predicate step. Aggregation-sensitive folds
that accumulate element-valued records (the receive→fold pattern) should
count matches, not field contents.

**Terminal attribute unwrap.** The same simple-field-accessor rule extends
to a path whose prefix is a pure `/name` child chain (no predicates) and
whose final step is an attribute step `@attr`: when it resolves to a single
focus carrying a single matching attribute, the read yields the attribute's
**typed value scalar** per the `$x@attr` table entry (`cxdm.md` §2.4: the
`@name` axis produces the attribute's typed value — an atom-typed attribute
reads back as the atom, `kind=:active` → `:active`, never the string
`'active'`, since atoms and strings never coerce, `cxdm.md` §5.1) — so for
`[users [user name=Alice]]`, `$doc/user@name` reads `Alice` (not the
node `[name "Alice"]`). Node-set attribute queries — any predicate step, or
multiple matching foci (`$doc/item/@q`) — instead return the attribute axis
materialized as `[attr "value"]` element nodes, one per match.

**Step distribution over a sequence (normative, O4).** A navigation step
(`/name`, `/@attr`, `//name`, a predicate, an axis) applied to a **sequence of
elements distributes over its members** — it does not ask the sequence itself for
the step (the XPath node-set model CXPath borrows). So `$seq/@x` over
`([a x=1], [a x=2])` yields `(1, 2)`, not a `no attribute "x"` error. This is the
§9.1.2 / orthogonality rule in the path engine: a step that works on one element
works on a sequence of elements. Distribution semantics:

| Input to `$s/@x` | Result | Channel |
|---|---|---|
| empty sequence `()` | `()` | **absence in → absence out** (inert) |
| `([a x=1], [a x=2])` | `(1, 2)` | value; document/sequence **order preserved** |
| a member missing `@x` (`([a x=1], [a])`) | `(1)` — that member contributes nothing | optional read; **no `[err]`, no `null` stand-in** |
| a non-element member (`([a x=1], 'str')`) | `(1)` — non-elements have no attrs, skip | optional read; not a fault (node-set model) |
| all members lack `@x` | `()` | collapses to **absence**, consistent with row 1 |

The default `/@x` is an **optional** read (absence-yielding, never crashing — the
§9.1.2.1 null-totality posture). Result length MAY be **less than** input length;
that is the optional-read contract, not data loss. A *required* read (missing ⇒
`[err]`) would be a distinct, explicitly-marked operator (out of scope here, noted
so the absence/failure line stays clean). Scoped to read/navigation steps;
predicates/axes follow the same node-set rule.

**Navigating an err value does NOT propagate the err (normative — loud
callout).** Path navigation is the sanctioned err-*inspection* lane (the
errors-as-data-vs-control-flow boundary, "Errors are values, uniformly"):
`$e@code`, `$e/@message`, `$e/cause`, `$e/errors` read the err's own
structure, so a bound err behaves as the data element it is. The flip side
is deliberate and worth stating loudly: a query that does not match the
err's own shape — `$doc//row` when `$doc` holds a failed `[$cx:parse]`
result — yields the **empty node-set**, exactly as it would over any other
element with no matching descendants. A program that binds a fallible
producer to `$doc` and only ever runs content queries over it will read a
parse failure as "successfully empty". Guard the *binding*, not the query:
test the producer with `[?match]` / `[?else]` / `[?fallback]` at the bind
site before navigating. This is not silent error swallowing — it is the documented
inspection boundary; the err is still the bound value and still reports
itself anywhere it is used as an operand.

**The path/value matrix (normative — owner rulings R-A1..R-A6, 2026-08-25;
ruling record `ledger/matrix_2026_08_25_path_value_model.md`).** The rules
above compose into one total model. The table below is FROZEN: changing a
cell requires a ruling that names the cell.

1. **Focus classes.** An **element** and a **document** are container
   *nodes*: their items are their child items (a document's child items
   are its top-level nodes). A **sequence** and an **array** are
   *collections*: their items are their members. A **map**'s items are
   its entries. A **scalar**, an **err**, and **absence** carry no child
   items.
2. **Steps distribute over collections** (the step-distribution rule
   above), uniformly for `/name`, `//name`, `/@attr`, `@attr`, `/*`, and
   predicates: the step applies to each member, non-element members skip
   (not a fault), order is preserved, and an empty result collapses to
   absence. `/*` on a collection is the union of the members' children —
   never the member list itself. Steps on a container *node* address its
   child items: `$d/*` on a document is its top-level elements
   (non-elements skip), identical on every engine path — a step must
   never answer differently by evaluation lane.
3. **Predicates apply to any focus.** A predicate step on a collection
   binds `$_` per member; on any other focus it binds `$_` to the focus
   itself and yields the focus or absence. A path rooted at `$_` is a
   **node-set form** and never field-collapses — `[$count $_/tag]`
   counts matches. Value comparisons inside predicates hold because
   comparison **atomizes** (the settled 2026-05-31 comparison/arithmetic
   atomization rule): an element whose content is a single scalar or
   text item compares as that item's typed value; a one-member node-set
   compares as its member; a multi-member node-set compares
   existentially (any member satisfying the comparison satisfies it);
   elements with complex content compare structurally.
4. **Aggregates are items-view and kind-total.** `$count` / `$first`
   read the focus's items: element / document → child items, sequence /
   array → members, map → entries, scalar → itself (count 1), absence →
   0 / absence. An err operand propagates — errs are operands everywhere
   except navigation.
5. **Faults are loud; absence is quiet.** A missing name or attribute on
   a compatible focus is absence. An operation the focus cannot carry —
   a typed `@attr` read on a scalar, a map, or any other non-element —
   refuses `cx-err:CXER0001`. An err **raised while evaluating a
   predicate body** refuses the whole query loudly (`cx-err:CXER0001`
   naming the predicate and carrying the err): a filter must never fail
   open (select-all) or silently closed (select-none) on a broken
   predicate. This includes `cx select`, which has no module loading and
   therefore refuses any unresolved callable in a predicate. An err
   **value** navigated as data remains the inspection lane above.
6. **A non-empty sequence value never becomes element content** — the
   element-construction refusal (see "A sequence value never becomes
   element content", element construction). Parsed paren-sequence bodies
   remain the settled opaque cells: `/name` does not dissolve them, `//`
   passes through, `/*` sees the sequence node (the #587/#847
   decisions, unchanged).

| focus ↓ / op → | `/name` | `//name` | `@attr` (typed) | `/*` | `[pred]` | `$count` | `$first` |
|---|---|---|---|---|---|---|---|
| element | field collapse (single simple match) / node-set | descendants | typed value | children | `$_` = focus | child items | first child item |
| document | matching top-level elements | descendants | refuses CXER0001 | top-level elements | `$_` per top-level element | top-level items | first top-level item |
| sequence / array of elements | distributes | distributes | distributes | members' children | `$_` per member | members | first member |
| collection with non-element members | skips them | skips them | skips them | skips them | skips them | all members | first member |
| map | entry read (collapses like a field) | descends entries | refuses CXER0001 | entries as `[key value]` | `$_` per entry | entries | first entry |
| scalar | absence | absence | refuses CXER0001 | absence | `$_` = focus | 1 | itself |
| err | own children (inspection) | own descendants | own attrs (`@code`) | own children | `$_` = the err | propagates | propagates |
| absence | absence | absence | absence | absence | absence | 0 | absence |

**The `--data` binding contract (normative, R-A2).** `$doc` binds the
document's **root element** when the file has exactly one top-level
element (top-level comments and PIs neither count against uniqueness nor
join the bound value) — this is the platform's `$doc/field` idiom and is
load-bearing. A file with zero or several top-level elements binds the
**document node**, navigated per the document row above; silently
dropping all roots after the first (the previous behavior) is a defect,
not a contract. `[$cx:parse]` always yields the parsed document value, navigated per the
document row (a leading comment is document prolog — metadata, not an
item; interior non-element items are preserved, skipped by `/*` and
named steps, counted by `$count`); a program that wants the root steps
to it (`$d/root/…`, `[$first $d/*]`).

Grammar: `grammar.ebnf` [135] BindingPath; [125] ProgramCall carries
the same steps as a call-result postfix (RULED CRS-1).

### §6.3 Function calls

The canonical CX call form is the head-dispatch element `[$fn args…]`: a `$`-bound name in head position applies the bound value
to the positional arguments.

```cx
[$to-card $u]
[$filter $users [?fn ($u) $u@active]]
[$sum 1 2 3]
```

**An expression head** (cx-core-code#199, RULED: IDIOM-1). When the function is computed — a call's answer, a `[?fn]` written in place — the head is that bracket form itself: `[[EXPR] ARG…]` evaluates `EXPR`, then applies its value to the arguments as `[$f ARG…]` applies a bound `$f` (spreads, holes and `name=value` arguments read the same; a call-result step run follows the closing `]`). `[[$compose $f $g] 5]` and `[[?fn ($x) [* $x 2]] 5]` (which is `10`) need no binding first. A head whose value is not callable refuses `cx-err:CXER0100`; a one-item `[[x]]` is still the one-element array (case program-core199-expression-head-call).

A `[?def NAME]` (or a binding) shadows the builtin `NAME` for its whole
program or module — every `[$NAME …]` there, the def's own body included,
calls the def. `[$builtin:NAME …]` always reaches the core builtin (or native
primitive) `NAME`: no binding, def, closure or module member is consulted, so
a program that must define `div` can still call the builtin `div`; a `NAME` no
builtin answers refuses `cx-err:CXER0136` (GAPS-1;
`program-gapsdiag-183-builtin-escape-from-shadow`,
`program-gapsdiag-183b-builtin-escape-names-only-builtins`). `cx lint` reports
a `[?def]` that shadows a builtin as `CX-L012` (warn), naming the escape
(GAPS-1; `cx-186-gap-183-lint-flags-a-def-shadowing-a-builtin`). In a
`[?lib]` module, a def whose body passes its parameters through, every one and
in order, to the same-named builtin (`[?def abs ($x) [$abs $x]]`) is an alias
of that builtin; any other def of a builtin's name is the def it is, so a call
with too few arguments is refused as at top level (GAPS-1;
`program-gapsdiag-183c-a-module-def-shadowing-a-builtin-called-short-refuses`,
`program-gapsdiag-183d-a-module-alias-of-a-builtin-forwards`).

Postfix `?` (§9.2) propagates errors; postfix `!` (§9.2) panics on
errors:

```cx
[$parse $input]? # propagate err
[$load-config]! # panic on err
```

The CX function-call surface is exclusively `[$fn args]` — the
homoiconic head-dispatch form, at every expression position
**including CXPath predicate bodies**. The paren-call form
`name(args)` does not exist anywhere in the language: the former
XPath-syntactic-parity carve-out (`count(*)`, `last()`, `position()`,
`contains(...)` inside predicates) is retired, and a paren-call is a
parse error (`cx-err:CXER0100`). The retired form is a `(` **touching**
the word (`foo(2, 3)`); a word, whitespace, then a sequence literal are
two forms — `[?do foo (2, 3)]` reads the word `foo` and the sequence
`(2, 3)`, as `[?do 1 (2, 3)]` reads `1` and `(2, 3)` — because whitespace
separates forms everywhere (RULED: GAPS-2, cx-private#1819 §19;
`program-gap-219-word-then-sequence`, `program-gap-219b-word-then-sequence-positions`). The XPath positional functions are
subsumed by the reserved predicate bindings `$_position` / `$_last`
(§5.5.2) and the head-dispatch built-ins (`[$count $_/*]`,
`[$contains $s $sub]`).

A `*$name` argument is a **call spread** (`grammar.ebnf` [125h], RULED:
SPREAD-1): it contributes the items of the sequence or array bound to
`$name` — exactly the members `[?splice]` adopts — each as its own
positional argument, in place and in order, `()` contributing none, so
with `$xs` bound to `('b', 'c')` the call `[$concat 'a' *$xs]` is
`[$concat 'a' 'b' 'c']`; it is the inverse of the pattern rest `*$rest`
(§5.2 rules 12–13) and a different thing from `[?splice]` (§6.4.3), which
adopts a sequence's members as an element's children — a call's arguments
are not children, so a `[?splice]` among them is refused
`cx-err:CXER0100` — and a spread of any other value is `cx-err:CXER0100`
(E_OPERAND_KIND) (`program-call-spread-001` … `-012`). A `*` glued to a
sequence or array LITERAL — `*('b', 'c')`, `*['b', 'c']`, `*()` — spreads that
literal's value the same way, so `[$concat 'a' *('b', 'c')]` is
`[$concat 'a' 'b' 'c']` (GAPS-1;
`program-gapsdiag-189-literal-spread-not-data`).

**The spread, wherever items are listed (RULED: GAPS-1, #1810 §11–§13).** A
spread's operand is any expression: `*$name`, or a COMPUTED value glued to the
`*` — a call, a literal, a binding read through a path (`[$f *[$sort $xs]]`,
`[$concat 'a' *('x', 'y')]`, `*$m.rows`) (`program-gap-162-spread-computed-value`,
`program-gap-162b-spread-literal-and-path`). And the spread stands wherever a
LIST of items is written, by the same rule as among a call's arguments: an
array or sequence literal's items — `[$d, *$rest]`, `($open, *$lines, $close)`,
leading, in the middle or repeated, `()` contributing none
(`program-gap-161-spread-in-literal`, `program-gap-161b-spread-first-middle-empty`,
`program-gap-161c-spread-of-a-non-sequence-refused`) — and the positional
sources of a combinator whose sources are a list, `[?zip]` and `[?concat]`:
`[?zip *$rows]` is the transpose of rows held in one binding, the source count
then being data (one row zips to 1-tuples, none to `()`)
(`program-gap-163-zip-runtime-rows`, `program-gap-163b-zip-row-count-is-data`).
A spread is never a value on its own: in any other position it is refused
`cx-err:CXER0100`.

### §6.3a Partial application — argument holes

A bare `_` hole in an **argument position** defers that argument: the
form yields a **function value** awaiting the held positions, which a
later application fills left-to-right. Argument position means a
head-dispatch call's arguments ([125] `ProgramCall`) **and** an operator
form's operands ([125f] `OperatorForm`) — both take [125a]
`ProgramArg`, and a `ProgramArg` is a [125b] `Hole`.

```cx
[= $add5 [$add 5 _]]   # partial: first arg fixed, second held
[$add5 10]             # → [$add 5 10] → 15
[= $p [$f _ _ 3]]      # two leading holes, third arg fixed
[$p 1 2]               # → [$f 1 2 3]
```

Rules (one each):
- A hole binds only to a declared **positional** parameter; a `_` in a
  **rest** (`*$xs`, grammar [153e]) position is a static error
  `cx-err:CXER0102` (E_PARTIAL_APP).
- Applying a partial supplies the held positions in order; supplying
  more arguments than held positions is `cx-err:CXER0102`.
- Each hole is one argument: a partial applied to fewer arguments than it has holes refuses `cx-err:CXER0001` saying how many holes it has and how many arguments it was given, and pointing at the `[?fn]` form for a function that uses one argument twice — `[?map xs [using [* _ _]]]` is a two-argument function, never the item times itself (cx-core-code#203; `program-core203-under-applied-partial-names-its-holes`).
- `_` is a hole **only** in argument position; the hole is the bare
  token `_`, distinct from the reserved context binding `$_` (which is
  never written as a bare `_`). A `_` that reaches a value position is
  `cx-err:CXER0102` — it never degrades to a data bareword.

`_` holes use the homoiconic `[$fn …]` surface — the only
function-call surface (§6.3); there is no paren-call form anywhere
in the language.

#### First-class operators

A hole in an operator form makes that **operator** the value. The
partial is the operator's own shape — no adapter lambda stands between
them, and applying it runs the operator's normal arity and numeric rules
(§6.5):

```cx
[= $inc [+ _ 1]]                          # unary partial
[$inc 41]                                 # → 42
[= $ops {'+': [+ _ _], '-': [- _ _]}]     # first-class binary operators
[?reduce $xs [using [+ _ _]] [init 0]]    # …applied wherever a callable goes
```

Every [125g] `OpHead` participates — the symbolic heads, the reserved
operator words (`and` / `or` / `not` / `union` / `intersect` / `except`),
and `cast` (`[cast _ :int]`). A hole is an **argument** position, so
inside an operator form a bare `_` is always the hole, never a data
bareword; an ordinary element literal (`[foo _ 1]`) is unaffected, and
so is the data reading of the same text.

In pipe-stage position the §8.9.1 stage rule applies unchanged: a stage
carries **at most one** hole, and `[?pipe 5 [+ _ 1]]` → `6`. `[+ _ _]`
is a binary partial — valid as a *value*, not as a *stage*.

### §6.3b Callable values

A **callable value** is one of exactly five kinds. The list is closed:

| Kind | How one is written |
|---|---|
| a `[?def]` value | the definition's name in value position, bare (`double`) or sigilled (`$double`) |
| a `[?fn]` value | the `[?fn (params) body]` form itself, or a binding of one |
| a partial | an argument-hole call, `[$f 5 _]` (§6.3a) |
| an operator value | a hole-bearing operator form, `[+ _ _]` / `[cast _ :int]` (§6.3a) |
| a builtin | a built-in name in value position, `$upper` / `$floor` (§6.5) |

**One rule at every site.** A callable value is uniformly **bindable**
(a `[?let]` clause, a `[?const]`), **passable** (a call argument, a
`[using …]` clause, a std-lib higher-order parameter, a member of a
sequence or a map value) and **applicable** (`[$f args]`, a `[?pipe]`
stage, `[$iterate]`'s progression). A site never predicates on *which*
kind it received: a site that accepts one callable kind accepts all
five, and a site that rejects a non-callable rejects it for
**callability** — `cx-err:CXER0106` in a `[using …]` clause,
`E_OPERAND_KIND` (`cx-err:CXER0100`) in call-head or operand position —
never for kind. The call-head refusal holds at every arity: `[$m]` (or
`m()`) with NO arguments, `$m` bound to a string, a number, a map, an
array or any other plain value, refuses exactly as `[$m 1 2]` does — it
never answers the value (read the value with `$m`); a bound callable
still applies with none (GAPS-1, cx-private#1813 §16;
`program-gap-letter-031-zero-arg-call-of-value`,
`program-gap-letter-031b-zero-arg-call-of-a-map-or-int`). The `function` type kind (§12.2.5 / §12.7.1) tests
exactly this property and no narrower one.

Consequences worth stating, because each is a place the enumeration used
to be written shorter than the rule: a builtin is a callable value, so
`[?let [= $op $upper] [$op "hi"]]` and `[using $upper]` are ordinary;
an operator value is a callable value, so `{'+': [+ _ _]}` is an
operator table and `[using [+ _ _]]` folds with it; and the generator
family's `f` (§6.5 `iterate` / `unfold`) is *any* callable value.

**This is the rule, and the engine now meets it.** Builtin-rooted
callables — a builtin, and a partial of one — used not to resolve when
they arrived through a `[?def]` / `[?fn]` **parameter** slot; that gap was
measured, filed as cx-private **#1146**, and is **CLOSED**. Every kind ×
site combination in this section is live and fixture-pinned, including a
builtin read back out of a map value that itself arrived through a
parameter — the op-table idiom over the whole closed list.

### §6.4 Pipelines

A pipeline threads a value through a sequence of bare transform stages using the
prefix `[?pipe …]` directive (§8.9):

```cx
[?pipe $users filter-active to-cards sort-by-name]
```

Each bare stage receives the threaded value (appended as its final positional
argument, or filling a `_` hole; §8.9.1). There is **no infix `|`** (retired) and
**no `[through]` wrapper** (dropped): `[?pipe]` is the canonical and only
pipeline surface.

### §6.4.1 Element construction

A CX program may construct a CX element literal in any expression
position. The shape mirrors CX data, with one homoiconic extension for
a **computed** (dynamic) element name:

```
[NAME attr=VALUE … POSITIONAL_ITEM …]
[?element NAME-EXPR attr=VALUE … POSITIONAL_ITEM …] # computed name
```

- `NAME` is a literal identifier (the element name) — the static
 form.
- `[?element NAME-EXPR …]` is the **computed-name** form (§6.4.2): it
 evaluates `NAME-EXPR` at construction time and coerces the result to
 the element name (name-coercion rule, §6.4.2.1). Its body grammar is
 **identical** to the static `[NAME …]` element body (attributes
 interleaved with positional items). The retired paren micro-syntax
 `(:atom EXPR)` is **removed** — `[?element …]` is the sole computed-name
 surface; a leading `(:atom …)` in head position is now a parse error.
- `attr=VALUE` — element-construction attribute. `VALUE` is any
 expression (binding, literal, paren-grouped expression, builtin
 call). Attributes are scalar-only (`lexicon.ebnf` §10): at
 evaluation time `VALUE` MUST reduce to a scalar — a non-string scalar
 is rendered via the canonical scalar printer, but a NON-SCALAR result
 (element / array / map / sequence) raises `cx-err:CXER0100`
 (PARSE_ERROR) rather than being stringified (`program-attr-bare-014`, `program-attr-bare-011`, `program-attr-bare-015`). Rich / nested data is
 expressed as a child element, not an attribute. The element on the
 resulting tree carries one `cx.Attribute` per `attr=VALUE` clause, in
 source order.
- `POSITIONAL_ITEM` — any expression; evaluated and appended to the
 element body in source order. Nested record-shape data is expressed
 as nested child elements (`[user [name 'Alice'] [email 'a@b.com']]`)
 . A positional item is an **operand**: an item that evaluates to
 `[err …]` propagates rather than being adopted as a child — see
 "Construction is operand-consuming" below.

**A sequence value never becomes element content (normative — #847
ruling 1a, implemented under R-A1, 2026-08-25).** A `POSITIONAL_ITEM`
that evaluates to a **non-empty sequence** refuses construction with
`cx-err:CXER0100`, and the diagnostic names `[?splice]` as the idiom:
`[violations $vs]` refuses; `[violations [?splice $vs]]` adopts the
members as children. This applies to the static form and to
`[?element …]` alike. Auto-splicing was explicitly rejected (it silently
rewrites what the author wrote), as was making the child axis dissolve
such content (it makes `/*` provenance-dependent) — the refusal is the
one loud, early answer. Two boundary rules complete it:

- **Directives contribute; values are adopted or refused.** `[?splice]`
  and `[?for]` in a multi-sibling slot are *multi-sibling contributors* —
  `[?for]` contributes one sibling per `[yield]`, which is its defined
  contribution, not a value being auto-spliced. Every other form —
  a binding read, a call result, `[?if]` / `[?let]` / `[?match]` results —
  contributes exactly one child, so one of those yielding a non-empty
  sequence refuses as above. Conditional multi-contribution is spelled
  `[?splice [?if …]]`. A yielded SEQUENCE is no exception to `[?for]`'s
  one-contribution-per-yield rule: `[box [?for [in $x (1, 2)] [yield ("k", $x)]]]`
  contributes one child per yield, the pair itself as one sequence child —
  the same child `[?splice]` would graft, and never the sequence-value
  refusal above, because a yield is a directive's contribution and not a
  value being adopted (RULED: YIELD-2; program-for-023). A member a
  contributor grafts RESTS as data even when it is a computed `[err …]` —
  the one exception to the propagation below, deliberate and owner-ruled:
  err-as-value composition is load-bearing (a flow records a failed step's
  err in its own rows), and the guard sits at the EFFECT boundary instead,
  where an externalizing write refuses `cx-err:CXER0275` (RULED: CO-2, #975;
  `program-construction-err-003-splice-member-rests-as-data`,
  `program-construction-err-005-for-member-rests-as-data`; cx-core-code#24).
- **Dispatch consumes arguments; only plain construction refuses.** A
  bracketed form that dispatches — a `$`-head call
  (`[$sum $doc/line/@price]`), an operator head (`[= …]`, `[+ …]`), or a
  closure call — consumes an operand-produced sequence as an ARGUMENT,
  legal everywhere. The refusal applies only to a form that IS plain
  element construction: bare named-builtin heads (`[sum …]` — named
  builtins are reached only via `[$name …]`), any other data head, and
  always the computed-name `[?element …]` form (the user is
  constructing).
- **The loop carriers are exempt.** `[break …]` / `[continue …]` are the
  `[?loop]` protocol's POSITIONAL value carriers, not documents: every
  expression contributes exactly one value — absence rides as the empty
  sequence and a sequence value rides whole — because the loop rebinds
  its declared bindings positionally and a dropped or spliced value
  would silently shift every binding after it.
- **Absence contributes nothing.** An item that evaluates to the empty
  sequence (an absent optional read, an empty comprehension bound
  elsewhere) contributes no child: `[c $u/nothing]` builds `[c]`. The
  §9.1.2.1 null-totality posture — absence is not data, so there is
  nothing to adopt and nothing to refuse. (Previously an absent item was
  adopted as a visible empty-sequence child; that was part of the same
  envelope defect class this rule removes.) The `(…)` literal takes the same
  rule: a COMPUTED item that evaluates to absence contributes no member —
  `[?let [= $x ()] ($x, 1)]` is `(1)` as `[c $x 1]` is `[c 1]` — while a
  WRITTEN `(…)` item keeps its rank (cxdm.md SEQ-NEST) and stays a member,
  `((), 1)` included *(RULED: GAPS-1, #1810 §7;
  `program-gap-157-absent-member-contributes-nothing`,
  `program-gap-157b-written-empty-keeps-its-rank`,
  `program-render-seq-empty-item-001-one-spelling`)*.

Parsed **data** is untouched: a paren-sequence body in a data document
remains a sequence child with the settled navigation (`/name` opaque,
`//` through, `/*` sees the sequence node). And the discriminator is
POSITION, not value (the same principle as the literal-`[err]` rule
below): a **source-literal** paren sequence written in the body —
`[pair (1, 2)]` — is the author explicitly writing the envelope the data
reading gives those bytes, so it constructs the sequence child
(cross-parser parity; the settled opaque cells apply to it). Only a
sequence produced by an **evaluated operand** refuses.

**Construction or a call — the SIGIL decides (normative — RULED: BARE-1).**
`[$f a b]` is the one call spelling (§6.3); a **bare** head, namespaced or
not, constructs a data element (§6.5) whatever its body holds and whatever
def or imported module member shares its name — so `[sum [a 1] [b 2]]`,
`[t3 1 8 7]`, the zero-item `[g]` and, under `[?lib 'cx-stdlib/strings']`,
`[strings:upper 'a']` all build data, while `[$t3 1 8 7]`, `[$g]` and
`[$strings:upper 'a']` call; adding an import or a def never turns a data
element into a call (`program-call-bare-head-001-namespaced-head-under-import-is-data`
… `program-call-bare-head-007-nested-bare-heads-are-data`). The three
construction holes — `[?splice]`, `[?attr]`, `[?entry]` — are proof of a body
whatever the head, since no call form can carry one as an argument.

**A bare word in an element body does not read a BINDING (normative — RULED:
1311).** `[?let [= $x 5] [wrapper x]]` builds `[wrapper x]`, not `[wrapper 5]`:
a binding is read with its sigil, `$x`, which reads identically in every
position (§12.2.3). Without this a `[?let]` upstream silently rewrote the
content of an unrelated data element, and the data reading and the program
reading of those bytes agreed only when no binding of that name happened to be
in scope (§1.3). This is the rule a bare **attribute** value already follows —
`name=pizza` is `'pizza'` (BC-1 / [L25a]) — and it leaves the *def* reading
below untouched, that one being specified. A bare word in a `(…)` sequence
literal follows it too: `[?let [= $n 5] (n, m)]` is `(n, m)` — a value read is
`$n` — while a bare def name there stays the function reference, and a bare
`[?const]` name stays the const, the one value a program reads by its bare name
(§12.5)
*(RULED: GAPS-1, #1810 §9; `program-gap-159-bare-word-in-sequence-literal`,
`program-gap-159b-dollar-reads-the-binding`, `program-gap-159c-bare-const-reads-the-const`)*.

**`null` leads an array literal as `true` and `false` do (RULED: GAPS-1, #1810
§10).** In code, `[null, null, 3]` — JSON's shape — and `[null]` are arrays of
the null scalar, never an element named `null` nor the ambiguous-bare-array
refusal (`program-gap-160-null-first-in-array`).

**A bare def name in value position is a REFERENCE to the callable** (§6.3b),
and element-body position is no exception: `[tool name=greet greet-tool]`
adopts the callable, which is [`run.md`](https://github.com/cx-home/cx-platform-agent/blob/main/spec/03-approved/x/run.md) §4.1's closures-in-data
registry pattern. `$greet-tool` reads identically there and is the form
§12.2.3 prefers. The same word as a bare **attribute** value is the STRING —
`name=pizza` is `'pizza'`, never a call (BC-1 / [L25a]).

A callable adopted into a document has no data image, so the document refuses
`cx-err:CXER0291` (`E_FN_NOT_SERIALIZABLE`, §9.2) at a serialization boundary;
the registry pattern works because `[$run:invoke]` consumes the callable before
any output. The diagnostic names both bare spellings and their `$` forms,
because both of them adopt a callable by accident (#1280).

**Construction is operand-consuming (normative, #853).** Element
construction **consumes** its operands, so §9.2 implicit operand
propagation applies to them: when an evaluated `attr=VALUE` or an
evaluated `POSITIONAL_ITEM` is `[err …]`, the enclosing construction
evaluates **to that err** — it does not adopt it as a child, and does not
stringify it into an attribute. The first err-valued operand
short-circuits the construction, left-to-right, exactly as for a call or
an operator element. Propagation is **transitive**: a construction whose
child construction propagated propagates in turn, so a refusal cannot
come to rest inside a document at any depth. Without this, a refusal that
reached a document had stopped being a refusal — it no longer
short-circuited, and `[?match $x [case [err @code=$c] …]]` could not see
it, because by then it was a node in a tree. The depth includes a
**collection the element adopts**: a map, an array or a written `(…)`
sequence child whose member — at any depth of nested collections — is an
err from an operand position (a binding read, a call, a directive, a nested
construction) propagates that err out of the construction, as the same
operand standing as the element's own child would; a computed collection
value (a binding read, a call) carries the err of a computed member out the
same way. A named element member is not descended — an err in one has already
propagated out of its own construction *(STREAM-1, cx-core-code#36 — the
primer's "a paren sequence does not propagate" is the sequence standing on its
own, not one an element adopts; `program-err-in-collection-036-an-adopted-collection-propagates`)*.

**The discriminator is POSITION, not value.** A literal `[err …]` element
written in source is **data** and stays data: a construction whose head is
literally `err` builds that element. Err-shaped documents therefore remain
expressible, and `[?quote]`'d forms containing a literal `[err …]` are
unaffected (§6.4.3.1 applies the same position rule to holes). What
propagates is an err **produced by an evaluated operand** — a call, a
binding read, a directive, or a computed-name (`[?element …]`)
construction. A rule keyed on "is this value an err" instead of on its
position would pass the headline case and silently make err-shaped data
inexpressible.

**The cost of this rule, stated (normative).** Embedding a **captured** err
as data stops working, because a binding read is an operand:

```cx
[?let [= $e [err code='c' message='m']] [report $e]]
```

evaluates to `[err code=c message=m]` — the err propagates. It does **not**
build `[report [err …]]`, even though the err was written as a literal at its
BINDING site: what matters is that `$e` in child position is a **binding read**,
and a binding read is an operand.


To embed a refusal as data, build a fresh element from its parts, which are
read by path navigation (§9.2 — navigation does not propagate):

```cx
[?let [= $e [err code='c' message='m']] [report [code $e@code] [message $e@message]]]
```

evaluates to `[report [code 'c'] [message 'm']]`.


To **collect outcomes** — several results of which some may be refusals,
the "did it fire exactly once" and "which call was rejected" shapes — use a
**sequence**, not an element. Sequence construction is not element
construction and does not propagate, so refusals survive as members:

```cx
($first, $second, $third)      # keeps every outcome, errs included
[results $first $second]       # propagates the first err instead
[results ($first, $second)]    # propagates too: the element adopts the sequence
```

This is the deliberate consequence of making propagation total. The
alternative — keying on the value — reintroduces refusals buried in
documents, which is the defect this rule removes.

The attribute-name token is a bare identifier, parsed via the
ident-then-`=` two-token lookahead. Attribute clauses lead the body, as
grammar [50] puts them (`Element ::= '[' Name (S ElementMeta)* S? Body? ']'`).
They may be **interleaved** with positional items only in an element
literal whose bracket carries a `$` value at its own level — a binding,
a hole, an attribute value `k=$v`, or a `[$…]` call: `[li $x class=$c]`
builds `[li class=… …]`, the result tree grouping attrs onto the element
head and items into the body regardless of source order
(Implementations MAY normalise to attrs-then-body for canonical-form
emission per `canonical.md`). In every other body a `name=value` after
the first body item is body **text**, the data reading of the same bytes
— in a comma body ([L25c]) part of its slot, in prose part of the run,
beside a child its own text item: `[x 1 2 3 a=4, 5]` is
`[x ['1 2 3 a=4', 5]]` and `[x [y] a=4]` is `[x [y] ' a=4']` in both
readers, so a document writing `k=v` inside prose or a comma list never
gains an attribute (RULED: ATTRB-1; cx-core-data core.cxd
066-a-name-value-after-body-text-in-a-comma-slot-is-text, extended.cxd
074-a-name-value-after-body-text-in-a-comma-slot-is-text-in-the-program,
075-a-name-value-after-body-text-is-prose-in-the-program,
076-a-name-value-after-a-child-is-text-in-the-program,
077-a-body-carrying-a-dollar-value-keeps-the-interleave, fmt.cxd
fmt-093-a-name-value-after-body-text-formats-to-the-data-reading;
property_gate.cxd property-gate-034-readers-agree-on-a-name-value-after-body-text).

The construction surface is the expression-position dual of the
pattern attribute predicate (§5.2 rule 6): patterns filter and bind
on `@attr=expr`; literals construct with `attr=expr`. The leading
`@` is reserved for pattern position; using `@attr=VALUE` in an
expression literal is a parse error (`cx-err:CXER0100`).

Worked examples:

```cx
[?let [= $lang "cx"] [code lang=$lang "hello"]]
# evaluates to:
# [code lang=cx "hello"]

[?for [code @lang=$l @src=$s] [yield [pre [code lang=$l $s]]]]
# pattern binds @lang → $l, @src → $s; literal constructs the
# wrapping [pre [code lang=… $s]] block — the round-trip surface
# used by the doc-gen markdown emitter.
```

### §6.4.2 Symmetric computed names

One uniform mechanism produces a **computed name** in every name
position — element, attribute, map key — plus the `[?modify]` operators.
All `[head …]`; no parens.

```text
[?element NAME-EXPR  attr=VALUE …  ITEM …]   # computed element name
[?attr    NAME-EXPR  VALUE]                   # computed attribute (attr position only)
[?entry   KEY-EXPR   VALUE]                   # computed map entry (inside {…} only)
[?name    NAME-EXPR]                          # shared name sub-form (set-attr / rename)
```

- `[?element …]` body grammar is **identical** to the static `[NAME …]`
  element body (§6.4.1): attributes (`attr=VALUE`) interleaved with
  positional items. It is the dynamic-head element spelled as a directive.
- `[?attr …]` is valid **only** in attribute position; in body position →
  `cx-err:CXER0100`. `[?entry …]` is valid **only** inside a `{…}` map
  literal; elsewhere → `cx-err:CXER0100`. (Mirrors how `@attr=` is reserved
  to pattern position, §6.4.1.) A computed key written in key position
  (`{[+ $k 1]: 1}`, `{$k: 1}`) is a parse refusal that names the two forms
  that take one, `{[?entry K V]}` and `[$map:entry K V]` *(RULED: GAPS-2,
  #1821 §17; `program-gap293-computed-map-key-refusal`,
  `program-gap293b-entry-builds-the-computed-key`)*.
- `[set-attr [?name KEY-EXPR] VAL]` and `[rename [?name NAME-EXPR]]` — the
  `[?modify]` operators (§8.10) accept `[?name …]` wherever they accept a
  bare `Name`.

#### §6.4.2.1 Name coercion (one rule, all positions)

`NAME-EXPR` / `KEY-EXPR` evaluates and coerces to a name as follows:

- **string or atom** → the name (the atom `:` sigil stripped); must be a
  valid NCName (the same validity the `string → :atom` cast enforces, §6.5
  — rejects `true`/`false`/`null` and non-NCName shapes).
- **empty / `()`** → **absence channel**: the element / attribute / entry is
  **omitted** (`[?attr ()]` → no attribute; `[?element ()]` → `()`). This is
  cognate-correct (absence-in/absence-out). It **diverges** from the retired
  `(:atom)`, which *errored* on an empty name.
- **non-scalar** (element / map / sequence) → **failure**
  `[err code=cx-err:CXER0235]` (E_COMPUTED_NAME_NONSCALAR).
- **scalar that is not a valid NCName** (including a numeric / bool / bytes /
  datetime scalar used where an NCName is required) → **failure**
  `[err code=cx-err:CXER0236]` (E_COMPUTED_NAME_SHAPE). A map key (`[?entry]`)
  is the one position that admits non-NCName scalars (`[56g]` keys on scalars),
  so a non-NCName scalar key is **valid** there.
- For `[rename]` an empty name is **not** absence (an element must have a
  name) → `cx-err:CXER0236`.

Exactly one channel per outcome: valid → value, empty → absence,
non-scalar / bad-shape → failure.

#### §6.4.2.2 XML images (bijective)

```
[?element $n size=large "hi"]
  → <cx:element><cx:name>…$n…</cx:name>
       <cx:attr name="size"><cx:str>large</cx:str></cx:attr>
       <cx:str>hi</cx:str></cx:element>
[?attr  $k $v]  → <cx:attr><cx:name>…$k…</cx:name>…$v…</cx:attr>
[?entry $k $v]  → <cx:entry><cx:key>…$k…</cx:key>…$v…</cx:entry>
[?name  $k]     → <cx:name>…$k…</cx:name>
```

A **static** attribute keeps its current image (`name="size"` as an XML
attribute on `<cx:attr>`); a **computed** attribute uses the `<cx:name>`
child envelope. The presence/absence of the `<cx:name>` child is the
read-back discriminator → lossless round-trip.

#### §6.4.2.3 Reading counterparts (`[$attr]` / `[$attrs]`)

Every name position above can be WRITTEN by a computed name; the attribute
position is READ back by two core built-ins — pure, and carried in §6.5's
pure closed list with the other node accessors:

| Built-in | Arity | Semantics |
|---|---|---|
| `attr(elem, name)` | 2 | The value of `elem`'s attribute called `name`, as the typed scalar that attribute carries, or **absence** `()` when it has no such attribute — absence is a value, never a failure, so a caller tests for it rather than recovering from one. `name` is an ordinary expression and takes the §6.4.2.1 coercion the constructor takes, so the two directions accept the same names and refuse alike: non-scalar → `cx-err:CXER0235`, non-NCName scalar → `cx-err:CXER0236`, `()` → absence. A non-element `elem` raises `cx-err:CXER0100`, as for every node accessor (§6.5). |
| `attrs(elem)` | 1 | `elem`'s attributes as a **sequence of attribute nodes** in document order; an element with no attributes answers the empty sequence. An attribute node is §6.4.2.2's static-attribute image as a value (`[cx:attr name=NAME VALUE]`), and it is the same node `[?attr]` constructs: `[?splice]` adopts one back into the attribute list of the element being built, so `[?element [$name $e] [?splice [$attrs $e]] …]` reconstructs an equal element and all-but-one attribute rewriting is expressible. |

### §6.4.3 Quasiquotation over trees

Lisp's `` ` `` / `,` / `,@` rendered homoiconically over CXDM trees.

```cx
[?quote   FORM]     # build FORM's CXDM tree UNEVALUATED, except holes nested within
[?unquote EXPR]     # hole: eval EXPR, graft its single VALUE as one node
[?splice  EXPR]     # hole: eval EXPR to a sequence, graft each item in order
```

- `[?quote FORM]` → FORM-as-data (the literal CXDM tree, unevaluated),
  except `[?unquote …]` / `[?splice …]` holes nested anywhere inside are
  evaluated and grafted.
- `[?unquote EXPR]` → `EXPR` evaluated, its single value replaces the node.
  `()` → the slot is removed (absence). A multi-item sequence in a
  single-node slot → `[err cx-err:CXER0237]` (E_UNQUOTE_SEQUENCE; "use
  `[?splice]`").
- `[?splice EXPR]` → `EXPR` evaluated to a sequence; each item grafted in
  order. `()` splices nothing; a scalar splices as a 1-element sequence.
  Valid only where multiple siblings are admitted (element body, sequence,
  map-entry list); in an attribute-value or name slot → `cx-err:CXER0100`.

Because the §6.4.2 constructors are ordinary tree nodes, building with
`[?quote]`+holes and building imperatively with
`[?element]`/`[?attr]`/`[?entry]` produce the **same tree**.

#### §6.4.3.1 Laziness

`[?quote]` is **eager** at its own evaluation point: holes are evaluated
once, left-to-right, at quote-eval time; a hole's `[err]` propagates
railway-style (§9.2) then. (Rationale: matches CX eager-by-default and
yields a deterministic canonicalization/hash of a quoted result.)

**Expression identity (normative — E1, L77/L78/L81, I5 stream 1):**
the identified tree is the POST-substitution quoted value — exactly
what `[?quote]` returns. It lowers to authorable canonical CX (bare
`$x` bindings become the variable-hole spelling `$x`; annotations
retained exactly where the bare spelling would re-type), and its
expression identity IS the plain Tier-1 address of those canonical
bytes (`sha2-256:<hex>` — no new namespace). E1 is name-sensitive BY
DESIGN (`$x` ≢ `$y`); alpha-normalized expression identity, if ever
wanted, arrives as an ADDITIONAL tier (the plan address of code.md
§7.9 is one such tier), never a redefinition.

#### §6.4.3.2 Hygiene — the two-color rule

Two scopes exist: the **quote site** (where `[?quote]` lexically appears)
and the **eval site** (where `[?eval]` later runs the tree).

1. **Inside `[?unquote]`/`[?splice]`** (holes): resolved at the **quote
   site**, immediately, when `[?quote]` evaluates. They capture the
   constructor's lexical scope.
2. **A bare `$x` that is part of the quoted FORM** (not in a hole): **inert
   data** — it becomes the authorable VARIABLE-HOLE node (canonical
   spelling `$x` — I1 row 9, E1 L78; the former internal `<cx:var>` image
   is the XML PROJECTION only), resolving **only** later, if the tree is
   `[?eval]`'d, against `[?eval]`'s **context map** — never the quote
   site, never ambient eval-site bindings.

No accidental capture in either direction. Capture-avoidance is by the
existing eval sandbox isolation (§6.4.4), not gensym renaming.

**Lowering and identity (I1 row 9, L77/L78/L81, normative).** A
`[?quote]` result IS plain authorable CX data: bare bindings lower to
hole nodes (`$x`), every other program construct to its data image, so
the quoted tree serializes as ordinary CX source text and acquires a
Tier-1 address — `cx:hash(cx:serialize([?quote F]))` equals `cx hash` of
the equivalent data document (expression identity IS Tier-1 of the
lowered tree; the `$x`-vs-`'$x'` collision MUST holds (`program-dc-quote-tier1-address-is-the-data-hash`) because a
$-leading STRING always quotes in canonical). `[?eval]` lowers hole
nodes back to bindings. The `cx:` lift below is the XML projection,
never the identity substrate.

#### §6.4.3.3 XML images

```
[?quote F] → <cx:quote>…F…</cx:quote>   [?unquote E] → <cx:unquote>…E…</cx:unquote>
[?splice E] → <cx:splice>…E…</cx:splice>   hole $x → <cx:var name="x"/>
```

### §6.4.4 Tree eval

```text
[?eval TREE]
[?eval TREE [context MAP]]
[?eval TREE [context MAP] [opts {"max-depth": 16}]]
cx:eval-tree($tree::any $context::map=$nil $opts::map=$nil) → any    # impure
```

- Evaluates a CXDM value **as code, with no parse step** → `CXER4100`
  (malformed source) is structurally unreachable: there is no source to
  malform.
- **Sandbox reused wholesale from `cx:eval`** (`modules/cx.md` §3,
  `security.md` §5):
  - **Context isolation** — only `$context` keys are visible; no ambient
    capture (this is what makes the §6.4.3.2 bare-`$x` rule sound).
  - **Capability** — gated by the existing `eval` capability
    (`security.md`); deny-by-default; a denial at an effect point →
    `cx-err:CXER0271`. A `pure` def reaching `[?eval]` / `cx:eval-tree` →
    `cx-err:CXER0233` (it is `impure`, like `cx:eval`).
  - **Module non-widening** — inherits the caller's `[?lib]` set; may narrow,
    not widen → `cx-err:CXER4113`.
  - **Depth cap** — default 8, `opts.max-depth` configurable, exceed →
    `cx-err:CXER4114`. Shares the `cx:eval` recursion counter (one budget
    across string- and tree-eval).
- **Authority of the evaluated tree** is bounded by wrapping it in
  `[?with-caps [deny …] …]` (`security.md`), **not** by the constructor.

#### §6.4.4.1 Tree-eval error model (one channel each)

| Outcome | Channel |
|---|---|
| Evaluated tree returns a value / `()` | value / absence |
| Non-evaluable node shape in position (e.g. a standalone `[?attr]`) | failure `[err cx-err:CXER0238]` (E_TREE_NOT_EVALUABLE) |
| Capability missing at an inner effect point | failure `CXER0271` (railway-propagates out) |
| Depth / lib violation | failure `CXER4114` / `CXER4113` |
| An `[err]` produced *by* the evaluated code | that `[err]`, railway-propagated (§9.2) — `[?eval]` is transparent to inner failures |

Build-then-eval is one expression: `[?eval [?quote …] [context {…}]]` — no
string, no serialization, no re-parse.

#### §6.4.5 Computed-name & tree-eval error codes

New core codes, allocated contiguous after the purity/eval band:

| Code | Name | Channel | Raised by |
|---|---|---|---|
| `CXER0235` | E_COMPUTED_NAME_NONSCALAR | failure | computed name/key expr is non-scalar |
| `CXER0236` | E_COMPUTED_NAME_SHAPE | failure | computed name is not a valid NCName (or empty `[rename]`) |
| `CXER0237` | E_UNQUOTE_SEQUENCE | failure | `[?unquote]` yielded a sequence in a single-node slot |
| `CXER0238` | E_TREE_NOT_EVALUABLE | failure | `[?eval]` — tree node not evaluable as code in its position |

> **Numbering note.** The originating design bundle proposed
> `CXER0234–0237`, but `CXER0234` (E_PURITY_UNCLASSIFIED_BUILTIN, §6.5) is
> already allocated; these four codes shift to the next free contiguous
> block `0235–0238` (band end `0239` stays reserved), preserving the
> intended adjacency to the purity/eval codes.

**Reused (no new code):** `CXER0100` (structural misuse — splice in name/attr
slot, `[?attr]` in body, `[?entry]` outside a map); `CXER0233` (a `pure` def
reaches `[?eval]`/`cx:eval-tree`); `CXER0271` (the `eval` capability is denied
inside the tree); `CXER4113`/`CXER4114` (lib-widen / depth cap — **shared**
with `cx:eval`, same counter). Absence outcomes raise nothing.

#### §6.4.6 Applicability matrix (computed names + quasiquote + tree-eval)

Every ✅ → ≥1 conformance fixture; every — (absence/fall-through) → a
fixture; every ❌ → an error-path fixture.

**Computed names/keys:**

| Position \ NAME-EXPR yields | string | atom | int/float/bool/datetime/bytes | `()` empty | element/map/seq |
|---|---|---|---|---|---|
| element `[?element E …]` | ✅ NCName | ✅ (`:` stripped) | ❌ CXER0236 (not NCName) | — absence: element → `()` | ❌ CXER0235 |
| attr `[?attr E V]` | ✅ | ✅ | ❌ CXER0236 | — absence: attr omitted | ❌ CXER0235 |
| map key `[?entry E V]` | ✅ | ✅ | ✅ (maps key on scalars, `[56g]`) | — absence: entry omitted | ❌ CXER0235 — except an array, or a sequence of two or more members: a compound key (RULED: CKEY-1, cxdm.md §2.6.1; map-ckey-006-entry-computed-compound-key, map-ckey-007-entry-repeated-compound-key-refuses) |
| set-attr `[set-attr [?name E] V]` | ✅ | ✅ | ❌ CXER0236 | — absence: no-op | ❌ CXER0235 |
| rename `[rename [?name E]]` | ✅ | ✅ | ❌ CXER0236 | ❌ CXER0236 (must have a name) | ❌ CXER0235 |

**Computed values/subtrees:**

| Position \ EXPR yields | scalar | element/map (1 node) | sequence | `()` | Path/Iterator |
|---|---|---|---|---|---|
| `[?unquote E]` in body | ✅ | ✅ | ❌ CXER0237 (use splice) | — slot removed | — realize-first |
| `[?unquote E]` in attr-value | ✅ | ❌ CXER0100 (attrs are scalar-only, §6.4.1) | ❌ CXER0237 | ❌ CXER0100 (no silent `attr=''`) | — realize-first |
| `[?splice E]` in body/sequence | ✅ (1-elem) | ✅ (1-elem) | ✅ each in order | — nothing grafted | — realize then splice |
| `[?splice E]` in attr-value/name | ❌ CXER0100 | ❌ CXER0100 | ❌ CXER0100 | ❌ CXER0100 | ❌ CXER0100 |

**`[?eval]` over TREE kinds:**

| TREE is | behavior |
|---|---|
| element/map/sequence of code forms | ✅ evaluated as code |
| scalar | ✅ self-valued (`[?eval 42]` → `42`) |
| `()` | — absence |
| Iterator/Path | — realize-first; if it cannot realize to a tree → `CXER0238` |
| tree with a non-evaluable-in-position node | ❌ CXER0238 |

### §6.5 Built-in functions

CX ships a closed set of pure-functional built-ins, **pre-bound in the
global `$` namespace**. They are invoked exactly like user/bound
functions — via head-dispatch `[$name args]` (§6.3) — in **any**
expression position:

```cx
[$upper $s]            # built-in call
[$count $xs]
[= $r [$range 1 10]]
[?pipe $xs [$distinct]]   # bare stage (§8.9)
```

**Reflection built-in `meta-of`.** `[meta-of EXPR]` returns the inert
metadata map attached to `EXPR` by `[?meta]` (§4.2), or the empty map `{}`
when none is present. Like `cast` it is a reserved **bareword** head (no `$`
sigil); a user binding / closure named `meta-of` shadows it.

```cx
[?let [= $p [?meta {unit: :years, source: "census"} 331]]
  [meta-of $p]]          # ⇒ {source: 'census', unit: :years}  — $p is still 331
```

There is **no paren-call surface for built-ins** anywhere (homoiconic
invariant — every form is `[head …]`), CXPath predicate bodies
included: `[case //user[> [$count $_@roles] 1]]`. The whitespace
bracket form `[name a b]` is **always** element construction (a data
element named `name`), even when `name` matches a built-in — so
`[first "a"]` constructs an element named `first`; the built-in is
`[$first "a"]`.

The signature notation `name(args)` used in the tables below documents
**arity and argument shape only — it is not the call syntax**; the call
is `[$name args]`. Each entry specifies arity, argument expectations,
and result shape.

**Operator heads vs named built-ins (the two call-bearing head forms).**
Exactly two element-head shapes carry call/operator semantics; every
other `[head …]` is data-element construction:

| Head form | Examples | Meaning |
|---|---|---|
| **Named built-in** — `[$name …]` | `[$upper $s]`, `[$count $xs]`, `[$concat "a" "b"]`, `[$substring $s 2 3]` | The `$`-sigil head-dispatch call (§6.3). A **word-named** built-in is reachable ONLY via `[$name …]`; the bare form `[name …]` is data-element construction (a data element named `name`), even when `name` matches a built-in. |
| **Symbolic / reserved operator head** — bare `[op …]` | `[+ $a $b]`, `[- $a $b]`, `[* $a $b]`, `[/ $a $b]`, `[= $x V]`, `[!= …]`, `[< …]`, `[<= …]`, `[> $x 100]`, `[>= $u@age 18]`, `[~ $a $b]`, `[and P Q]`, `[or P Q]`, `[not P]`, `[cast $v :int]`, `[union $a $b]`, `[intersect $a $b]`, `[except $a $b]` | A **closed set of reserved operator tokens** admitted **bare** as expression forms — they are NOT data elements and do NOT take a `$` sigil. The set is: arithmetic `+ - * / %`; comparison `= != < <= > >=` (grammar [126e] `ProgramRelOp`) plus the graded-similarity cognate `~` (stdlib/similar.md — 2-or-3-ary, element-valued); logical `and or not`; `cast` (the one type-tag operator, P6 below); and the set/sequence combinators `union intersect except` (formerly CXPath-predicate-only infix — now reserved prefix heads valid in every expression position; grammar [125f]/[125g]). |

An operator form's operands are `ProgramArg`s ([125a]), so they admit the
partial-application hole `_` exactly as a call's arguments do: `[+ _ 1]`
is a unary partial and `[+ _ _]` is the first-class binary operator —
see §6.3a "First-class operators".

The distinction is **lexical**: a symbolic or reserved-keyword operator
token is never a valid data-element name, so `[> $x 100]` is
unambiguously the comparison operator while a word head like `[gt …]`
would be element construction. This is why symbolic operators need no
`$` sigil (there is no ambiguity to resolve) but word-named built-ins do
(`[$count …]` vs the data element `[count …]`).

**The `$`-sigil decision rule (normative, canonical).** The sigil is
*declared*, not inferred: a bare word head can **never** be a
function/builtin call — it is always a directive, a reserved operator, a
reserved clause-head, or data-element construction. To decide the head form
of any `[head …]`, apply these in order:

1. **Head begins with `?`** → a **directive** (`[?for …]`, `[?let …]`); see
   the reserved directive-name list in §3.5 / registry §4.1.
2. **Head is in the closed reserved-operator set** → **bare**, no `$`:
   the symbolic operators `+ - * / = != < <= > >= ` and the seven
   reserved operator *words* **`and` `or` `not` `cast` `union`
   `intersect` `except`**. (This is the complete set — §6.5 above and
   grammar [125g]/[126e]. Nothing else is a bare operator.)
3. **Head is a reserved clause-head and the form sits directly inside a
   directive body** → **bare** (`[yield …]`, `[where …]`, `[set-attr …]`,
   `[mock]`, …); see the reserved clause-head list in §3.5.
4. **Otherwise** the sigil is set by intent, with no ambiguity:
   - **`$name`** references a binding; **`[$name …]`** is a head-dispatch
     **call** of a word-named built-in, user `[?def]`, or module member
     (a QName keeps the `$`: `[$strings:upper …]`, §12.1.1).
   - **bare `[name …]`** is **data-element construction** — a data element
     named `name` — *even when `name` matches a built-in*, a user `[?def]`, or
     (a QName `[alias:name …]`) an imported module member (RULED: BARE-1,
     `program-call-bare-head-001-namespaced-head-under-import-is-data`,
     `program-call-bare-head-003-def-head-is-data`).

**Consequences that trip writers (all follow mechanically from the above):**
- `cast`, `and`, `or`, `not` are **bare** (reserved operators, step 2) —
  `[cast $v :int]`, not `[$cast …]`.
- `mod`, `div`, `idiv` take **`$`** — they are word-named built-ins, NOT in
  the reserved-operator set, so `[$mod $a $b]`; bare `[mod a b]` is a data
  element. (Contrast the symbolic `+ - * /`, which are bare.)
- Module members keep the **`$`**: `[$prefix:local …]`; the `/` operator is
  data-path navigation, never a module ref (§12.1.1).

**Symbolic / logical operator arity + operands (normative).** CX is
Lisp-1 homoiconic, so the reserved operator heads are **N-ary prefix** —
each folds over its FULL operand list:

| Op | Arity | Fold |
|---|---|---|
| `+` | ≥ 1 | sum of operands (`[+ 1 2 3 4 5]` = 15) |
| `*` | ≥ 1 | product (`[* 2 3 4]` = 24); unary = the operand |
| `-` | ≥ 1 | **unary** = negate (`[- 5]` = −5); **n-ary** = left-fold subtract (`[- 10 3 2]` = (10−3)−2 = 5) |
| `/` | ≥ 1 | **unary** = reciprocal as float (`[/ 4]` = 0.25); **n-ary** = left-fold divide (`[/ 100 5 2]` = 10); divide-by-zero raises `cx-err:CXER0101` (E_ARITH_DIVIDE_ZERO), as for `[$div]` |
| `%` | 2 | **binary** modulo, an exact alias of the `mod` builtin (#598): remainder with sign of dividend (XPath 3.1 §3.5, `[% -7 3]` = −1); int iff both operands int; divide-by-zero raises `cx-err:CXER0101` |
| `and` / `or` | ≥ 1 | EBV-fold, short-circuit left→right |
| `not` | 1 | EBV negation |
| `=` | ≥ 2 | **binary**, and with three or more operands a **chain** as the ordered comparisons are — `[= a b c]` is `a = b` and `b = c` (Python's `a == b == c`): the first pair's `[err]`, `false` at the first unequal pair, else `true` *(RULED: STREAM-1, cx-private#1843 §23; `program-gap-321-equality-chain`)* |
| `!=` | 2 | **binary** — never a chain: "all different" and "adjacent different" differ |
| `< <= > >=` | ≥ 2 | **binary**, and with three or more operands a **chain** — `[<= a b c]` is `a ≤ b` and `b ≤ c`, the range test `1 <= i <= n`: each adjacent pair compares as the two-operand form, and the chain answers the first pair's `[err]`, `false` at the first false pair, else `true` *(RULED: GAPS-1, #1810 item 18; `program-gap-168-chained-comparison`, `program-cmp-chained-is-a-range-test`)* |
| `~` | 2–3 | **graded** cognate of `=` (stdlib/similar.md): `[~ a b]` scores with the default similarity predicate, `[~ a b $pred]` with a supplied one. Result is a `[similar score=… band=…]` **element** (not a boolean) — truthy in a boolean position iff `band=:match`; a null/absent operand resolves to the **absence channel** (unknown ≠ different) |
| `union` | ≥ 2 | left-fold sequence union — items of all operands, structural-duplicate-free (`eq`), first-occurrence order preserved |
| `intersect` | ≥ 2 | left-fold — items of the FIRST operand (first-occurrence order, deduplicated) present (`eq`) in EVERY other operand |
| `except` | ≥ 2 | left-fold — items of the FIRST operand (first-occurrence order, deduplicated) present (`eq`) in NO other operand |

**Arity is enforced.** Once a reserved operator head is recognized,
invoking it with the wrong number of operands raises `cx-err:CXER0100` —
it never falls through to data-element construction (a reserved operator
is never a data element). So `[+]` (zero operands), `[not P Q]` (binary
`not`), and `[!= 1 1 2]` (ternary inequality) are each `CXER0100`.
The arity column above is one table the evaluator refuses by and `cx lint`
reads: an operator head written with a count the table refuses (no attributes,
no `_` hole, no spread among its operands) is reported before it runs as
`CX-L014` (warn) — an ordered comparison or an `=` of three or more operands is a chain,
not a fault (GAPS-2, cx-private#1821 §14;
`cx-190-gap-290-lint-flags-an-operator-given-too-many-operands`).

**Int-preservation.** A `+ - * /` result is `int` iff every operand is
`int` AND the result is whole; otherwise `float` (e.g. `[/ 7 2]` = 3.5).

A function value met as an arithmetic or ordered-comparison operand is
refused naming it as one, with the call that answers its result —
`[* 2 $math:pi]` is "operand 2 is the function value $math:pi, not a number
— to use its result, call it: [$math:pi]" *(RULED: GAPS-2, #1821 §16;
`program-gap292-function-operand-refusal`, `program-gap292b-the-call-answers`)*.

**Operand kind — scalar fold, NOT sequence aggregation.** Each operand of
`+ - * /` MUST be a single numeric scalar, OR a single node that
**atomizes** to one — an attribute or child/text node atomizes to its
**typed scalar value**, and is a valid operand iff that value is
numerically typed: `int`, `float`, or one of the **exact** kinds
`decimal` / `bigint` (`program-arith-add-attr-int`, `program-arith-add-text-node`, `program-arith-add-string-literal-err`, `program-arith-reject-seq-operand`). The exact kinds are not floats in disguise, and the
arithmetic heads treat them as their own family (per the `decimal`/`bigint`
kind rules): a `decimal` or `bigint` operand routes the WHOLE fold through
exact base-10 arithmetic, so `[+ 19.99 19.99]` is the `decimal` `39.98` and
a `bigint` past 2^53 never saturates; `int` embeds losslessly in that
family, so `[* 2 19.99]` is exact too; and a **`decimal`** operand mixed
with a **`float`** one raises `cx-err:CXER0100` rather than bridging — `[cast]`
is the only `decimal`↔`float` crossing, in either direction. An exact
**integer** meets a float by one rule, the same for `int` and `bigint`: a
`bigint` beside a `float` (and no `decimal`) widens to its nearest float, as
an `int` does, and the fold runs in float — `[* 1.5e0 [cast 1000 :bigint]]`
is `1.5e3`, and `%` and `div` read the pair the same way (GAPS-2; cases
program-gap1818-240-bigint-meets-float, -240b). Division adds
the one rule that is division's alone: an exact quotient that does not
terminate raises `cx-err:CXER3002` and names the rounding context it needs
(*Exact division*, below). CX is type-strict: a **string-typed**
scalar is NOT numeric and does NOT parse — `[+ "5" 3]` and a string-typed
attribute `[+ $doc/box@w 3]` (where `w="5"`) both raise `cx-err:CXER0100`;
convert explicitly with `[cast $s :int]` first. (An unquoted
`[box w=5]` / `[n 7]` auto-types to `int`, so `$doc/box@w` / `$doc/n`
atomize to `5` / `7`.) A non-numeric operand, or a **multi-item**
sequence / array / node-set operand, raises `cx-err:CXER0100`; it is
**never silently skipped** (strict). Summing a sequence or CXPath
node-set is the SEPARATE aggregate surface `$sum` / `$max` / `$min` /
`$avg` (numeric built-ins above), which flattens, atomizes node-sets,
skips non-numerics (`$sum` / `$avg`; `$min` / `$max` order non-numbers instead), answers a duration for durations (`$sum` / `$avg` of durations is the duration their nanosecond counts sum to, `$avg` truncated to the nanosecond, and a duration beside a number is `CXER0100`, `time-207`, *RULED: STREAM-1; cx-core-code#50*), never skips an `[err]` member (it is the answer), AND applies XPath `fn:number` string-leniency —
`[$sum $doc//@value]`, never `[+ $doc//@value]`. The two surfaces are
distinct and do NOT overlap: `+ - * /` are scalar folds; `$sum` / `$max`
/ `$min` / `$avg` are sequence aggregates.

**Ordered comparison — numbers, durations, strings, collections; strict otherwise.** The ordered comparisons
`< <= > >=` admit exactly what bare arithmetic admits: each operand MUST
be a single numeric (`int`/`float`) scalar (`program-cmp-ordered-mixed-numeric`, `program-cmp-ordered-atomize-text-node`, `program-cmp-ordered-string-int-err`, `program-cmp-ordered-bool-err`), OR a single node that
**atomizes** to one (mixed int/float promotes: `[> 30 25.5]` evaluates).
**Numbers order by exact value**: two ints compare as int64 values, an int or bigint against a finite float compares with the float's exact binary value, and the int / bigint / decimal family compares on its digits — never through a 53-bit float, so `[< 9007199254740992 9007199254740993]` is `true` as `[- 9007199254740993 9007199254740992]` is `1`, and `$sort` orders numbers the same way (a NaN keeps IEEE's answer: every ordered comparison with it is `false`) (GAPS-1, cx-private#1815 §1; cases `program-gap-letter-030-lt-past-2-53`, `program-gap-letter-031-le-past-2-53`, `program-gap-letter-032-sort-past-2-53`, `program-gap-letter-032b-int-float-order-is-exact`).
**Two strings order by Unicode code point** — the order `$sort` uses — and **two arrays, or two sequences, order lexicographically**: the first member pair that differs decides, members compared by this same rule recursively (numbers by exact value on one number line, a decimal against a float refused per L44; strings by code point; nested arrays / sequences lexicographically), and a proper prefix is the lesser — `[<= 'apple' 'pear']`, `[> [2, 3] [2, 1]]`, `[< [1, 9] [2, 0]]` and `[< [2] [2, 0]]` are `true` (GAPS-1; cases `program-gap1809-104-string-order`, `program-gap1809-105-sequence-order`, `program-cmp-ordered-string-string-err`, gap-104, gap-105). A pair with no order between its kinds — a string against a number (`[> '30' 26]` still refuses; to compare numerically convert with `[cast $s :int]`), an array against a sequence, or collections whose deciding members have no order — raises `cx-err:CXER0100` naming both kinds (`program-gap1809-104b-string-number-has-no-order`). EVERY other operand kind — a bool, an atom, a `date`/`datetime`/`period` scalar (calendar
ordering is the time module's surface — `[$time:is-before]` /
`[$time:is-after]` — not bare `<`), an element or a map, or an array /
multi-item sequence / node-set against an operand of another kind — raises `cx-err:CXER0100` naming the
operator and the offending operand kind. **Two `duration` scalars order
by value**, their nanosecond counts (`[< 999ms 1s]` is `true`;
`time-193`); a duration against an int or a float is still
`cx-err:CXER0100` — the comparison never guesses a unit, and
`[cast d :int]` is the bridge (`time-194`) *(RULED: DEQ-1)*. Per the reserved-operator rule
above it is **never a data element** and never silently skipped. The
single carve-out is **absence**: an ordered comparison with an absent
operand (`[> () 5]`) is `false` — never satisfied, never an error (the
same absence rule as `=`/`!=`). Equality `=`/`!=` is DIFFERENT by design
and unchanged: cross-kind structural equality **evaluates** — `[= '30'
30]` is `false`, `[!= '30' 30]` is `true` — no coercion, no error (§5.2).
Two `duration` scalars are equal by value, whatever text each was
written in (`[= 1s 1000ms]`, `[= 90m 1h30m]` are `true`; `distinct` agrees), while
the scalar keeps its written text — its
canonical form and hash are the data ring's (`time-192`); a duration attribute
is equal by value as a duration child is, and `[group-by]` partitions by
that equality (`time-197`) *(RULED:
DEQ-1)*. `[group-by]` partitions every key by the equality `=` answers, so
an int and a float of one value are one group, as `distinct` joins them
(`program-for-group-by-1824-int-and-float-of-one-value-are-one-group`)
*(STREAM-1; cx-private#1824)*. A duration equals ONLY a duration: a string of duration text is a
string, so `[= 1000ms '1000ms']` is `false` as `[= 1s '1000ms']` is, and `=` stays
transitive (`time-206`) *(RULED: STREAM-1; cx-core-code#51)*.
Two absent operands are equal: `[= () ()]` is `true` and `[!= () ()]` is
`false`, as `[$eq () ()]` answers (two empty comprehension results
compare equal); one absent operand keeps the absence rule — `[= () v]` and
`[!= () v]` are both `false` (program-equality-empty-sequences-001,
program-equality-empty-sequences-002) *(RULED: GAPS-1)*.

Where a built-in operates on "a sequence", the argument may be a
top-level program sequence (a marker `__cxl_seq__` element), the
implicit document (an unnamed element wrapper), or a single
non-sequence value (treated as a 1-element sequence) — except that a
single data element WITH children is read by its content arity by the
content-arity built-ins `count`, `empty`, `exists`, `first`, `last`,
`head`, `tail` and `nth` (rows below; RULED: 1262-a, FRST-1). Where a
built-in operates on "a string", the argument **MUST** be a string
scalar; non-string scalars are stringified by the canonical scalar
printer; non-scalar inputs raise `cx-err:CXER0100` (PARSE_ERROR)
unless the entry says otherwise (`program-builtin-string-arg-stringifies-a-scalar`, `program-builtin-string-arg-refuses-a-map`, `program-builtin-string-length-refuses-a-map`).

**Sequence built-ins:**

| Built-in | Arity | Semantics |
|---|---|---|
| `count(seq)` / `length(seq)` | 1 | Integer count of items in `seq`; non-sequence scalar yields 1. |
| `empty(seq)` | 1 | Boolean — true iff `count(seq) == 0`. Over an Iterator it pulls at most two items (EV-PULL), so an open source answers `false` *(RULED: STREAM-1, #1811; `program-gap-170b-prefix-consumers-are-lazy`)*. |
| `exists(seq)` | 1 | Boolean — true iff `count(seq) > 0`. Inverse of `empty(seq)`. The canonical existence test for predicates: the notation atoms `[@name]` / `[axis::name]` are defined by `[$exists $_@name]` / `[$exists $_/axis::name]` (§5.5.2). Scalar argument yields true (treated as 1-item sequence). **Over a single element it answers that element's child count** — an attribute-only `[grant verb=a to=b]` reads `false` though `[$first]` returns it and `[$name]` reads it; the presence test is `present`, and `cx lint` CX-L010 flags `[$exists [$first …]]`-shaped calls *(RULED: 1262-a, #1262)*. `first`, `last`, `head`, `tail` and `nth` read a single element by the same content arity — its children — and answer a childless one itself (their rows; `program-builtin-sequence-one-element-001`…`-004`) *(RULED: FRST-1)*. Over an Iterator it pulls at most two items, as `empty` does *(RULED: STREAM-1, #1811)*. |
| `is-err(value)` | 1 | Boolean — true iff `value` is an `[err …]` value (§9), and true for a refusal raised while evaluating `value`; false for every other value, absence included. The value predicate for "is this an err", so a reader can find the first err among results that do not propagate out of an array or a map (`[where [$is-err $x]]`) — the call is answered before §9's error-value propagation, which would otherwise hand the err back as the answer; pure (`program-is-err-001`, `program-is-err-002`). A matched err binds whole by the head-bind `[err$e]` or the value-kind test `$e::err` (§12.7.1; `program-is-err-003`) *(RULED: GAPS-1)*. |
| `kind-of(value)` | 1 | The kind of `value` as the atom its type patterns name — `:int`, `:float`, `:decimal`, `:bigint`, `:string`, `:bool`, `:null`, `:atom`, `:date`, `:datetime`, `:bytes`, `:duration`, `:period`, `:secret`, `:err`, `:array`, `:sequence`, `:map`, `:function`, `:iterator` or `:element` (Python's `type(x).__name__`): `[$kind-of 5]` is `:int`, `[$kind-of 'a']` `:string`, `[$kind-of 1.5]` `:decimal`. Answered before §9's error-value propagation, as `is-err` is, so an err operand (and a refusal raised evaluating it) is `:err`. A pure callable value (GAPS-1; case program-gap-258-kind-query, program-gap-258-kind-names-every-kind, gap-258). |
| `is-kind(value, kind)` | 2 | Boolean — true iff `value` is of the kind the atom `kind` names, by the test the `::kind` pattern makes (§12.7.1), so `[where [$is-kind $n :int]]` filters what `$n::int` would bind, where a typed `[?for]` generator refuses the whole comprehension; `:number`, `:integer` (an int or a bigint, never a float — cx-private#1843 §1, `program-gap-301-is-kind-integer`) and `:any` as the patterns read them. An unknown kind name refuses `cx-err:CXER0100` naming the kinds, never matching everything. Answered before the error-value propagation, as `kind-of` is; a pure callable value (GAPS-1; case program-gap-258-is-kind-filters, gap-258). |
| `frequencies(seq)` | 1 | Map — each distinct item of `seq` to the number of times it occurs, keys in first-appearance order (Python's `Counter`); items are identified as `map:put` keys them (kind and normalized image), so an item that is not an admissible map key — an element, a map, an array or sequence, null, an atom — raises `cx-err:CXER0100` naming its kind, and an `[err]` item is the answer (§9.2); an empty `seq` answers `{}`; pure (GAPS-1, cx-private#1813 §9; `program-gap-letter-040-frequencies`, `program-gap-letter-040c-frequencies-refuses-a-non-key`). |
| `most-common(seq [, n])` | 1–2 | Sequence of `(value, count)` pairs — `frequencies(seq)` ordered by count descending, equal counts in first-appearance order; with `n` (an int ≥ 0, else `cx-err:CXER0100`) the first `n` pairs; the same key rule and refusals as `frequencies`; pure (GAPS-1, cx-private#1813 §9; `program-gap-letter-040b-most-common`). |
| `first(xs, {by: KEYS, desc: B})` / `last(xs, {by: KEYS, desc: B})` / `nth(n, $group/col (, opts)?)` | 2–3 | A group's row pick (cx pivots, cx-core-code#260): `[$first $group/x]` / `[$last $group/x]` are the first / last row's field in input order — the one-argument `first` / `last` rows — and with `{by: $group/col}` in that column's order ascending (`desc: true` descending), ties keeping input order. `[$nth n $group/col]` (a `$group/NAME` column as the second argument; `[$nth SEQ n]` is unchanged) is the n-th row's field, 1-based, in the same orders; past the group's size it is `null`, n below 1 is `cx-err:CXER0100`. A null field is a value (pandas' `nth`, not `first()`'s skip); an empty group is `null`; `[order-by]` orders the groups, never the rows a pick reads; pure (`program-group-pick-001`…`004`). |
| `year(d)` / `month(d)` / `day(d)` / `dow(d)` | 1 | A date's or datetime's part as an int: the year, the month (1–12), the day of the month (1–31), the ISO day of the week (1 = Monday … 7 = Sunday). `null` answers `null` (as a group key, its own group); any other value is `cx-err:CXER0100`. With them a computed group key reads directly — `[group-by [$year $r.date]]`, `[group-by ([$year $r.date], [$month $r.date])]` (cx pivots, cx-core-code#261; §7.2 group keys are any expression of the row, evaluated once per row); pure (`program-group-key-expr-001`…`003`). |
| `union-all(a, b, …)` / `union(a, b, …)` | 2+ | Row sets combined (cx pivots, cx-core-code#264; SQL's `UNION ALL` / `UNION`, pandas' `concat`): every row of `a`, then of `b`, and so on, as an array — the source of a `[?for]` like any other; `union` keeps the first of rows equal on every column. Each side is a sequence or array of records (a `[?for]` result, a literal, a reader's rows) with one column set: the same names, order free, and column by column the same kind — an int column against a float one is a mismatch, there is no widening; the rows come out in the first side's column order. A mismatch is `cx-err:CXER0100` naming the columns; an empty side takes any column set; pure (`program-union-001`…`003`). |
| `median(seq)` | 1 | The middle value of `seq`'s numbers, or the mean of the two middle values for an even count: `[$math:median]`'s own number. Nulls are skipped (a one-value element is its value); no value left answers `null`; a non-number is `cx-err:CXER0100`. A group's aggregate (`[$median $group/v]`); pure (cx pivots, cx-core-code#259; `program-col-stat-001`…`003`). |
| `stddev(seq [, opts])` | 1–2 | The sample standard deviation (n − 1) of `seq`'s numbers, `[$math:stddev]`'s number; `{population: true}` gives the population form (n), `[$math:stddev-pop]`'s. Decimal and bigint values are read as their floats. Nulls are skipped; no value left is `null`; one value is `null` for the sample form and `0.0e0` for the population form; another option key is `cx-err:CXER0100`; pure (cx pivots, cx-core-code#259; `program-col-stat-001`…`003`). |
| `percentile(p, seq)` | 2 | The p-quantile of `seq`'s numbers, p in [0, 1], linear between the closest ranks (pandas' and NumPy's default): `[$math:percentile]` at 100p. Decimal and bigint values are read as their floats; nulls are skipped; no value left is `null`; p outside [0, 1] is `cx-err:CXER0100`; pure (cx pivots, cx-core-code#259; `program-col-stat-001`…`004`). |
| `describe(seq [, opts])` | 1–2 | A map summarising the values of `seq` — a column or a group's column (`[$describe $group/v]`, `[$describe $d/v]`): `count`, `mean`, `min`, `max`, `stddev` (sample) by default, or with `{stats: (…)}` the statistics listed, in that order, from the table library's aggregates `:count :sum :mean :median :min :max :stddev :first :last`; another statistic or another option key is `cx-err:CXER0100`. A document's column holds one-value elements, and each is read as its value (`[v 4]` is `4`, `[v null]` a null). `:sum`, `:mean`, `:median` and `:stddev` read numbers: over any other value they are `cx-err:CXER0100` naming the statistic, while `:count`, `:min`, `:max`, `:first` and `:last` take text too. Nulls are skipped and `count` counts the values used; an empty column answers `count: 0` and `null` for the rest; each number is the table library's own (`[$math:mean]`, `[$math:median]`, `[$math:stddev]`, `[$sum]`, `[$min]`, `[$max]`), so exact values stay exact — except `stddev`, a float measure, which reads decimal and bigint values as their floats (`[$math:stddev]` refuses the exact kinds) — and a single value's `stddev` is `nan` as `[$math:stddev]` answers it. What pandas' `describe()` gives; pure (cx pivots, cx-core-code#255; `program-describe-001`…`007`). |
| `coalesce(a, b, …)` | 2+ | The first argument that is neither the null scalar nor absent (`()`), else the last argument — "this value unless it is null, then that" (SQL's `COALESCE`). Only null and absence are skipped: `0`, `false`, `''` and an empty collection are values. Every argument is evaluated, as for every builtin, so an `[err]` argument is the answer (§9.2); `[?else]` stays the fallback on an err or absence; pure (GAPS-1, cx-private#1813 §13; `program-gap-letter-018-null-default`, `program-gap-letter-018b-coalesce-skips-null-and-absence-only`). |
| `fill(x, default)` | 2 | `x` unless it is the null scalar, then `default` — pandas' `fillna` for one value, in a binding (`[= $v0 [$fill $r.v 0]]`) or a yield. Only null is filled: an absent `x` stays absence, as `[?else]` reads it; `0`, `false` and `''` are values. Pure (cx-core-code#263, cx pivots; case `program-263-fill-and-coalesce-in-a-binding-and-a-yield`). |
| `count-nonnull(seq)` | 1 | Integer count of the members of `seq` that are not the null scalar — `count(seq)` counts every member (pandas' `count()` beside `size()`); `[$count-nonnull $group/x]` counts a group's rows whose `x` is not null. An `[err]` member is the answer (§9.2). Pure (cx-core-code#263, cx pivots; case `program-263-count-nonnull-fill-and-coalesce-by-group`). See *Aggregates and null* below. |
| `present(value)` | 1 | Boolean — true iff `value` is **present**; false **only** for **absence**. This is the builtin form of the "some vs none" test §9.1.2.3 defines: a present value is "some", the empty node-set / empty sequence is "none". `present` **does not look inside** `value` — a **childless element** (`[input]`, `[br]`) is present, `""` is present, `null` is present (a present value by §9.1.2.1 (2), never absence), an empty `Array` is present. It is false for exactly the absence channel (§9.1.2.1 (1)): the empty sequence `()` and an empty node-set — a path step, predicate, or comprehension that matched nothing — including a lazy Iterator that yields no items. **This is the canonical "did this step match anything" test.** It is NOT `exists`: `count`/`empty`/`exists` ask **content arity**, so over an element they answer that element's own child count (`[$count [input]]` is `0` and `[$exists [input]]` is `false` — by design, the deliberate consequence of the field model, §6.2 #584); those stay the definition of the notation atoms `[@name]` / `[axis::name]` (§5.5.2) and are unchanged. Absence is spelled `[not [$present value]]`. `present` does **not** discriminate a container from its contents — `[c [a] [b]]` and `([a],[b])` are both present; that question is `[= [?else [$name value] ""] ""]`. `present` is reached only as `$present` (a bare `present` stays data) and is a **callable value** like every builtin — bound, passed (`[?filter XS [using $present]]`) and partially applied at the same sites as `$exists` *(RULED: GAPS-1, #1810 §2; `program-gap-152-present-is-a-callable`, `program-gap-152b-present-partial-and-binding`)*. |
| `first(seq)` | 1 | First item of `seq`; scalar input passes through unchanged. **Over a single element it reads that element's content** — the content arity `count`/`exists`/`empty` read (1262-a): `[$first [hit [a] [b]]]` is `[a]`; a childless element (the attribute-only `[grant verb=a to=b]` of the `exists` row) has no content and is answered itself (`program-builtin-sequence-one-element-001`…`-004`) *(RULED: FRST-1)*. **Over an Iterator it pulls ONE item** (EV-PULL) — never the whole source — so `[$first [?map XS [using F]]]` is a search that stops at its first item and an open source answers its head *(RULED: GAPS-1, #1811 §1; `program-gap-170-first-is-lazy`, `program-gap-169b-first-of-iterate-and-def-step`)*. |
| `last(seq)` | 1 | Last item of `seq`; scalar input passes through unchanged. Over a single element, its last child; a childless element itself (`program-builtin-sequence-one-element-001`, `-002`; over a table, its row maps, `-005`) *(RULED: FRST-1)*. The empty array and the empty sequence have no item, so `first`, `head` and `last` of `[]` answer absence, as of `()` — never the empty collection itself (`program-builtin-first-of-empty-array-001`, `-002`) *(RULED: GAPS-1)*. |
| `head(seq)` | 1 | Synonym for `first` (XQuery `fn:head` parity), over a single element too (`program-builtin-sequence-one-element-001`, `-002`; over a table, its row maps, `-005`) *(RULED: FRST-1)*. Over an Iterator it pulls ONE item, as `first` does *(RULED: STREAM-1, #1811)*. |
| `tail(seq)` | 1 | All items of `seq` except the first, returned as a sequence; scalar input yields the empty sequence. Over a single element, all its children but the first; a childless element yields the empty sequence (`program-builtin-sequence-one-element-001`, `-002`; over a table, its row maps, `-005`) *(RULED: FRST-1)*. |
| `reverse(seq)` | 1 | Items of `seq` in reverse order, returned as a sequence; an **array** reverses and answers an **array** (`[$reverse [3, 1, 2]]` is `[2, 1, 3]` — the array is read by its members, as `sort` and `distinct` read it); scalar input passes through (GAPS-1; cases `program-gap1809-116-reverse-array`, `program-gap1809-116b-reverse-kind-kept`, gap-116). |
| `distinct(seq)` | 1 | Items of `seq` with structural duplicates removed, preserving first-occurrence order. Two items are duplicates iff `eq(a, b)` is true. The answer keeps the kind it was given: an **array** in answers an **array** (`[$distinct [1, 1, 2]]` is `[1, 2]`), anything else a sequence (GAPS-1; cases `program-gap1809-115-sort-keeps-array`, `program-gap1809-115b-kind-kept-both-ways`, gap-115). Its cost is linear in the items when they are scalars or arrays of them — arrays of pairs or triples included — never a comparison of every item with every kept one (cx-private#1820 §3; case `program-distinct-gap268-arrays-linear`). (XQuery `fn:distinct-values` parity; named `distinct` to align with the §6 surface — kebab-case unification.) |
| `nth(seq, n)` | 2 | The `n`-th item of `seq` (1-indexed, per XPath/XQuery convention). Out-of-range raises `cx-err:CXER0100`, naming the index. A `bigint` index whose value is in range reads as the int it equals, one past every int is out of range by its index (GAPS-1; case strings-bigint-index-every-verb-gaps, gap-253). Over a single element with children, its `n`-th child, out of range against its child count; `nth 1` of a childless element is the element (`program-builtin-sequence-one-element-001`…`-003`) *(RULED: FRST-1)*. Over an Iterator it pulls the first `n` items (EV-PULL) and answers the `n`-th, out of range against the items the source had when it ends sooner *(RULED: STREAM-1, #1811; `program-gap-170b-prefix-consumers-are-lazy`)*. |
| `position(seq, item)` | 2 | 1-based index of the first item in `seq` structurally equal (`eq`) to `item`; **absence** `()` if no match — "not found" is absence across the lookup verbs (`strings:find`, `map:get`), so `[?else]` and `[$present]` see the miss *(RULED: GAPS-1, #1810 §3; `program-gap-153-position-miss-is-absence`, `program-gap-153b-position-hit-and-miss`)*. |
| `range(lo, hi, step?)` | 2–3 | Arithmetic progression `lo, lo+step, …` up to the inclusive bound `hi`. Default `step` is `1`. **Surface:** the prefix builtin `[$range lo hi step?]` ([125d] RangeCall) — usable in every expression position, including a `[?for [in $x [$range …]] …]` generator source. The retired infix `lo to hi by step` is a parse error. **Numeric domain**: **int** (default — int `lo`/`hi`/`step`); **bigint** (any `lo`/`hi`/`step` a bigint and every one an int or a bigint — an exact integer range whose items are bigints, past 2^53 and past int64 alike; cx-private#1843 §4, `program-gap-304-range-bigint-bounds`); **float** (`step` **required**, no implicit `1.0`; computed count-based `n = floor((hi−lo)/step + ε)` then `lo + i·step` to avoid drift; endpoint included only within relative ε); **datetime** (`step` is a `duration` literal — `ns`/`us`/`ms`/`s`/`m`/`h`/`d`/`w`, all exact; a numeric step against a datetime is `cx-err:CXER0100`). Mixed int/float endpoints promote to float. **Calendar `date`/`period` ranges** (`step` is a `period` literal — `mo`/`y`) advance by calendar arithmetic against the anchor date (e.g. month-end clamping); a `period` step requires `date`/`datetime` endpoints. **Edge cases:** `step` of `0` → `cx-err:CXER0100`; a `step` whose sign points away from `hi` → the empty sequence `()` (not an error). **Result kind** (§12.7): a **finite** `[$range lo hi step?]` is an eager **Sequence**; the **open** form `[$range lo *]` (and `[$range lo * step]`) is a lazy **Iterator** (§6.7). |
| `iterate(f, seed)` | 2 | Functional progression — emits `seed, f(seed), f(f(seed)), …` **forever** (lazy **Iterator**). `f` is any unary **callable value** (§6.3b — every one of the five kinds, including a builtin and an operator value like `[+ _ 1]`); a non-callable `f` or arity mismatch → `cx-err:CXER0100` at the first pull. Statically infinite: forcing it whole without a bound (`[take]`/`[take-while]`/a `[?for]` terminator) → `cx-err:CXER0100` (§6.7); a **bounded consumer** — `[?take n …]`, `[$first …]` — pulls its prefix one step per item, exactly as it pulls `[$range lo *]`'s *(RULED: GAPS-1, #1810 item 19; `program-gap-169-take-from-iterate`, `program-gap-169b-first-of-iterate-and-def-step`)*. `f` MAY be impure (capability-gated; fires once per pull, in consumption order — makes the generator impure, rejected under `--strict`). |
| `unfold(f, seed)` | 2 | General anamorphism (dual of fold) — `f` is applied to the current **state** and returns either **`()`** (stop) or a **2-element `Array` `[value, next-state]`** (emit `value`, recurse on `next-state`). Lazy **Iterator**, but **force-realizable** (runs to its `()` stop); a host **force budget** backstops a runaway → `cx-err:CXER0100` ("generator exceeded force budget"), never a hang. The pair is an `Array` (never a sequence — sequences flatten); multi-field state uses an `Array`/`Map`. Malformed result (non-`Array`, or not exactly 2 elements) → `cx-err:CXER0100` at that pull. Same callable/purity rules as `iterate`; an `[err]` from `f` is that element and propagates per §9.2 (the generator is not retried). |
| `identity(x)` | 1 | Returns `x` unchanged — primarily for pipe stages and `[?map]` shape testing. |
| `any(seq, pred)` | 2 | Boolean — true iff the callable `pred` answers truthy (EBV) for **some** item of `seq`; `[$any (1, 2, 3) [> _ 2]]` is `true`. Stops at the **first** truthy verdict: no later item is handed to `pred`, and a lazy Iterator is pulled no further than the deciding item. Over the empty sequence it is `false`. `seq` is read as the sequence built-ins read it (a sequence, an array's members, an Iterator's items, a scalar as one item). An `[err]` item, or an `[err]` verdict, ends the walk and is the answer, unchanged (§9.2), and so is an `[err]` ARGUMENT (never `E_NO_CALLABLE` naming the builtin; cx-private#1843 §7, `program-gap-307-any-every-pass-err`); a non-callable `pred` → `cx-err:CXER0100` (GAPS-1; cases `program-gap1809-101-any-every`, `program-gap1809-101b-any-every-decide-and-stop`, gap-101). |
| `every(seq, pred)` | 2 | Boolean — true iff `pred` answers truthy for **every** item of `seq`; stops at the **first** falsy verdict, and over the empty sequence it is `true`. Otherwise exactly `any`'s reading, propagation and refusal (GAPS-1; cases `program-gap1809-101-any-every`, `program-gap1809-101b-any-every-decide-and-stop`, gap-101). |

**String built-ins:**

| Built-in | Arity | Semantics |
|---|---|---|
| `upper(s)` | 1 | ASCII / Unicode upper-cased copy of `s`. |
| `lower(s)` | 1 | ASCII / Unicode lower-cased copy of `s`. |
| `contains(s, sub)` | 2 | Boolean — true iff `s` contains `sub` as a substring. Empty `sub` yields true. A sequence or array first argument selects membership (similar.md §2): true iff some member is equal to `sub` by `=` — `[$contains (1, 0.0) 0]` and `[$contains (1, 5.0e0) 5]` are true, `[$contains ('1', 2) 1]` false; membership never compares the members' text (GAPS-2; case program-gap1818-230b). |
| `starts-with(s, prefix)` | 2 | Boolean — true iff `s` begins with `prefix`. Empty `prefix` yields true. |
| `ends-with(s, suffix)` | 2 | Boolean — true iff `s` ends with `suffix`. Empty `suffix` yields true. |
| `substring(s, start, len?)` | 2–3 | Substring of `s` starting at `start` (1-indexed; XPath convention) of length `len`. `len` omitted means "to end". Negative or out-of-range positions clamp; never raises. |
| `string-length(s)` | 1 | Integer — number of Unicode codepoints in `s` (V `string.len` byte count is **NOT** the contract; UTF-8-aware counting). The one string built-in that reads a NODE argument by its string value (XPath `fn:string-length`): an element, an attribute a path selected, a path's one item, and `()` as `''`; a COLLECTION — a map, an array, a sequence of more than one item — is the rule's `CXER0100` *(STREAM-1, cx-core-code#31; `program-builtin-string-length-refuses-a-map`, `program-cxpath-bare-fn-011-string-length-of-attr`)*. |
| `normalize-space(s)` | 1 | Whitespace-normalised copy of `s` — leading + trailing whitespace stripped, runs of internal whitespace collapsed to a single ASCII space (XPath `fn:normalize-space` semantics). |
| `concat(s1, s2, …)` | ≥ 1 | String concatenation. Non-string scalar arguments are stringified via the canonical scalar printer; element arguments raise `cx-err:CXER0100`. Over collections it joins them in order (cx-core-code#205, RULED: IDIOM-1): two or more **arrays** answer the array of their members (`[$concat [1, 2] [3]]` is `[1, 2, 3]`), and an array beside anything but an array raises `cx-err:CXER0100`; when **every** argument is a **sequence** of other than one item, the answer is the sequence of all their items (`[$concat (1, 2) (3, 4)]` is `(1, 2, 3, 4)`); a sequence or an absence among scalars is still the scalar-slot refusal naming it. |
| `text(elem)` | 1 | Body text of `elem` as a string; concatenates text-node children — quoted and raw-text (`[#…#]`) alike, the raw text without its delimiters — and stringifies scalar children. Empty body yields the empty string. Scalar argument is stringified; a text or raw-text node is its text (GAPS-1, cx-private#1813 §2; `program-gap-letter-003-raw-text-node-text`, `program-gap-letter-003b-raw-text-string-value`). |

**Numeric built-ins:**

| Built-in | Arity | Semantics |
|---|---|---|
| `sum(seq)` | 1 | Sum of numeric scalars in `seq`; non-numeric items skipped. An `[err]` member is never skipped: it is the answer, unchanged (§9.2) (GAPS-1; case `program-gap1809-124-aggregate-propagates-error`, gap-124). Empty / all-non-numeric yields integer 0. An int-only fold stays `int` (checked — `CXER3000` on overflow); an int/float mix promotes to float. An **exact** operand folds exactly — see *Aggregate numeric discipline* below. |
| `max(seq)` | 1 | Maximum of `seq`. When every item is a number (or atomizes to one, `fn:number` string leniency included) the winner is returned **in its own kind**, an int/float mix included — the extreme is one of the members (`[$max [3, 2.5e0]]` is the int `3`, `[$max [2, 3.5e0]]` the float `3.5e0`; the first of equal members wins) (GAPS-2; cases program-gap1818-241-max-keeps-member-kind, -241b). Otherwise the items order as `$sort` and the ordered comparisons order them — strings by code point, arrays / sequences lexicographically — and the greatest item is the answer (`[$max ('b', 'a')]` is `'b'`); items with no order between them (a number and a non-numeric string, an element) raise `cx-err:CXER0100`, never skipped. An **empty** `seq` answers **absence** `()` — never the int `0`, which is also a legitimate answer (`[$max [-3, 0]]`); `[?else [$max $xs] d]` supplies a default. An `[err]` member is the answer, unchanged (§9.2) (GAPS-1; cases `program-gap1809-106-min-max-no-number`, `-106b-min-max-order-strings-and-collections`, `-106c-min-max-no-order-refuses`, gap-106). |
| `min(seq)` | 1 | Minimum of `seq`, by exactly `max`'s reading: numbers in their own kind, otherwise strings / arrays / sequences by the value order, a pair with no order `cx-err:CXER0100`, an empty `seq` **absence** `()`, an `[err]` member the answer (GAPS-1; cases `program-gap1809-106-min-max-no-number`, `-106b-min-max-order-strings-and-collections`, gap-106). |
| `max-by(seq, key)` / `min-by(seq, key)` | 2 | The first item of `seq` (a sequence, a lazy source forced, or an array) whose `key` is greatest (least) — Python's `max(xs, key=k)` / `min(xs, key=k)`: `key` is any callable value applied once per item, the answer is the item, never its key, and the **earliest** item wins a tie (`[$max-by ([5, 7], [2, 3, 4], [1, 1, 1]) $count]` is `[2, 3, 4]`, `[$min-by [3, -10, -2] $abs]` is `-2`). Keys order as `max` orders its items; a key pair with no order raises `cx-err:CXER0100`. An empty `seq` answers absence `()`; an `[err]` item or key is the answer, unchanged (§9.2). A higher-order builtin as `filter` / `map` / `reduce` are (GAPS-1; case program-gap-261-max-by, program-gap-261-min-by-max-by-first-on-a-tie, gap-261). |
| `avg(seq, CTX?)` | 1–2 | Arithmetic mean of the numeric scalars in `seq`. An `[err]` member is the answer, unchanged, as for `sum` (GAPS-1; case `program-gap1809-124-aggregate-propagates-error`, gap-124). Empty / all-non-numeric yields float 0.0. An int-only or int/float fold yields a **float**; an **exact** fold yields an exact mean — see *Aggregate numeric discipline* below. CTX, a map, is the rounding context `$math:div-decimal` takes (`{precision: N mode: M}` or `{scale: N mode: M}`, the same closed key set, any other key refused `cx-err:CXER0100`): over an exact fold `[$avg xs CTX]` is `[$math:div-decimal [$sum xs] [$count xs] CTX]`, so a mean the bare exact division refuses is rounded as named; an int-only or float fold answers its float mean as without it (cx pivots, cx-core-code#249; program-avg-ctx-001, program-avg-ctx-002, program-avg-ctx-003, program-avg-ctx-004, program-avg-ctx-005). |
| `abs(x)` | 1 | Absolute value of numeric `x`. Integer input returns integer; float input returns float. |
| `floor(x)` | 1 | Largest integer ≤ `x`. Integer input passes through; float input returns integer — an `int` inside int64, the float's exact `bigint` past it (`[$floor 1.0e30]` is `1000000000000000019884624838656`); a NaN or infinite float has no integer value and raises `cx-err:CXER3003` (GAPS-2; cases program-gap1818-224, -224b). |
| `ceiling(x)` | 1 | Smallest integer ≥ `x`. Integer input passes through; float input returns integer — an `int` inside int64, the float's exact `bigint` past it (`[$floor 1.0e30]` is `1000000000000000019884624838656`); a NaN or infinite float has no integer value and raises `cx-err:CXER3003` (GAPS-2; cases program-gap1818-224, -224b). |
| `round(x)` | 1 | Half-away-from-zero rounding (XPath `fn:round` convention). Integer input passes through; float input returns integer — an `int` inside int64, the float's exact `bigint` past it; a NaN or infinite float raises `cx-err:CXER3003` (GAPS-2; case program-gap1818-224b). |
| `mod(a, b)` | 2 | Remainder of `a / b` (sign follows `a`, truncated division). Over two ints the remainder is **exact over the whole int64 range**, as `-`, `*` and `div` are — never computed through a float (`[% 9007199254740993 2]` is 1; `int64`'s minimum `% -1` is 0) (GAPS-2; cases program-gap1818-220, -220b). `b = 0` raises `cx-err:CXER0101` (E_ARITH_DIVIDE_ZERO). |
| `div(a, b)` | 2 | Division: true division when either operand is float (float result); integer division (truncated toward zero) when both are integers. An **exact** (`decimal`/`bigint`) operand routes the whole operation to the exact division `/` performs — same result, same refusal — see *Exact division* below; when both operands are integers (`int`/`bigint`) and the quotient does not terminate, the refusal names `[$idiv a b]`, the truncated integer quotient, before the rounding context (GAPS-2; cases program-gap1818-221b, -221c; whether `div` of a bigint answers the integer quotient itself is the owner's flag on cx-private#1818 §2, case program-gap1818-221 advisory). `b = 0` raises `cx-err:CXER0101`. |
| `idiv(a, b)` | 2 | Integer (truncating) division regardless of operand kinds; result is an integer. Over **exact** operands it is the exact integral quotient, in the exact family's integral representation (`int` while it fits `int`'s range, `bigint` beyond it — never a saturated `int`); a `bigint` operand keeps its kind — the quotient is a `bigint`, as `-`, `%`, `*` and `$div` keep it *(RULED: STREAM-1, cx-private#1843 §24; `program-gap-322-idiv-keeps-bigint`)*. `b = 0` raises `cx-err:CXER0101`. |

Invoked head-dispatch as built-ins: `[$mod $a $b]` / `[$div $a $b]` /
`[$idiv $a $b]` (bare `[mod a b]` is element construction, per the §6.5
rule above). Division/modulo by zero is a runtime arithmetic trap
(`CXER0101`), distinct from the parse-time `CXER0100`.

**Floating point — finite-only (normative).** CX `f64` values are
**always finite**: a CX float is never `NaN`, `+Inf`, or `-Inf`. Any
arithmetic operation that would produce a non-finite result — division
by zero (`[$div x 0.0]`), `[$mod x 0.0]`, `[$idiv x 0]`, or an overflow
to infinity — **RAISES** rather than yielding a non-finite float
(division/modulo by zero raises `cx-err:CXER0101`, E_ARITH_DIVIDE_ZERO).
There is no code path in pure CX arithmetic that produces `NaN` or `±Inf`.

*Rationale.* Non-finite floats would break two CX invariants. (1)
**Content-addressed identity** — `NaN != NaN` violates reflexivity, which
would poison hashing, dedup, and structural equality (`eq`). (2)
**Bijective JSON/XML serialization** — neither JSON nor XML can represent
`NaN`/`±Inf`, so a non-finite value has no round-tripping wire form. A
non-finite float can therefore only **ENTER** CX across the FFI boundary
(a host binding passing a native `NaN`/`±Inf` into a CX value); such a
value is rejected at the first hash / serialize / validate / observe
point that inspects it (e.g. `cx-stdlib/prof` `CXER2103`,
`cx-stdlib/json` `CXER3104`). These boundary guards are not reachable
from pure CX arithmetic, which raises `CXER0101` first.

**Aggregates and null (normative; cx-core-code#263, cx pivots).** A null
member is "no value", never zero: every built-in aggregate states what it
does with one, here, and an aggregate added later adds its row.

| Aggregate | A null member | An input of nulls only | The empty input |
|---|---|---|---|
| `count(seq)` / `$count` | counted (it counts members, rows) | the number of members | `0` |
| `count-nonnull(seq)` | left out | `0` | `0` |
| `sum(seq)` | left out | null | `0` (unchanged) |
| `min(seq)` / `max(seq)` | left out | null | absence `()` (unchanged) |
| `avg(seq)` | left out | null | `0.0` (unchanged) |
| `distinct(seq)` | left out — null is not a value | null | the empty sequence (unchanged) |
| `median(seq)` | left out | null | null |
| `stddev(seq)` / `stddev(seq, {population: true})` | left out | null | null |
| `percentile(p, seq)` | left out | null | null |
| `describe(seq)` | left out (`count` is the members it used) | the record with `count: 0` and null for the rest | the same record |
| `first(seq)` / `last(seq)` / `nth(seq, i)` | kept — positional: a null member at that place is the answer | null | absence `()` |
| `running-sum(seq)` / `[$running-sum $group/x]` | left out (a null row in a per-group limit keeps the total so far) | null | `0` |
| `[$table:agg … :mean {nulls: :skip}]` | left out (table.md §2.3) | as table.md states | as table.md states |

"An input of nulls only" is an input with at least one member, every one
null — a group of nulls only, for a `[group-by]` group is never empty; the
empty input keeps the answer the rows above have always given (the dispatcher's
ASK-2 reading (a), 11-14). The fused grouped passes answer every row of
this table as the walker does (`fused_differential_test.v`,
`test_a_nullable_column_under_every_aggregate_answers_as_the_walker`).
Cases `program-263-aggregates-leave-nulls-out-and-answer-null-over-nulls-only`,
`program-263-the-aggregates-null-rule-over-a-sequence`,
`program-263-the-null-table-for-the-cx-pivots-aggregates` (the cx pivots aggregates' rows).

The sequence aggregates `sum` / `max` / `min` / `avg` accept **either** a
single sequence argument **or** multiple positional scalar arguments, which
coalesce into the operand sequence: `[$min 5 3 8]` is equivalent to
`[$min (5, 3, 8)]`. (The `Arity 1` column documents the canonical
single-sequence form.)

**Aggregate numeric discipline — one discipline, not two (normative;
RULED: CO-14).** The sequence aggregates `sum` / `max` / `min` / `avg` are
numeric folds, so they obey the **same** numeric rules the arithmetic heads
`+ - * / %` obey (the exact-kind rules of `decimal`/`bigint` arithmetic).
The aggregates are a different *operand shape* — a sequence rather than
scalars — never a different *numeric semantics*.

- **Exact stays exact, end to end.** A `decimal` or `bigint` operand routes
  the whole fold through exact base-10 arithmetic; no binary float appears
  anywhere in it. `[$sum (19.99, 19.99)]` is the `decimal` `39.98` exactly
  as `[+ 19.99 19.99]` is, `[$max]` / `[$min]` return the winner in its own
  kind, and a `bigint` past 2^53 never saturates.
- **No silent bridge.** An **exact** operand mixed with a **`float`**
  operand raises `cx-err:CXER0100` — the same code, and the same message,
  the heads raise, `[cast]` being the only `decimal`↔`float` bridge. So
  `[$sum (39.98, 1.5e0)]` refuses exactly as `[+ 39.98 1.5e0]` does. The
  refusal is **order-independent** (it is decided by the operand that
  completes the mix) and does not depend on whether the source was
  materialized or streamed. Int↔float promotion is **unchanged** — `int`
  embeds losslessly in the float lane and in the exact one, so
  `[$sum (1, 2, 3.0e0)]` is still the float `6.0e0` and
  `[$sum (1, 2, 3.0)]` is the `decimal` `6.0`. The aggregates' XPath
  `fn:number` string-leniency is unchanged and follows the same rule by
  what it produces: an integer-valued string is an `int` and embeds
  (`[$sum (19.99, "5")]` is `24.99`), while a fractional one is a
  **double** and is therefore the refused mix (`[$sum (19.99, "1.5")]`
  raises) — read it exactly with `[cast … :decimal]`.
- **An exact `avg` is an exact mean.** It is the exact sum divided by the
  count under the **same** exact division `/` folds with, so
  `[$avg xs]` and `[/ [$sum xs] [$count xs]]` agree by construction —
  result kind and scale included. `[$avg (1.00, 2.00)]` is the `decimal`
  `1.500`, exactly as `[/ 3.00 2]` is.

**Exact division — one rule, every spelling (normative; RULED: CO-17).**
Exact division has no float to fall back on, so it either terminates or
says so. It **terminates** when the reduced denominator carries no prime
factor other than 2 or 5, and then the result is the exact quotient as a
`decimal` (`[/ 1.00 8]` is `0.12500` — the scale follows from the
factors removed, and trailing zeros are data). Otherwise it **refuses**
with `cx-err:CXER3002`, and the refusal **names the context it needs**:
`$math:div-decimal`, the module-lane verb that carries an explicit
rounding context — a `scale` (digits after the point) or a `precision`
(significant digits) with a mode (`math.md` §3; RULED: GAPS-1). There is no default context and no silent rounding —
being told where to go beats being handed a number nobody chose.

That one rule reaches every spelling of the operation, because they are one
implementation: `/`, `div`, and the exact `avg` all divide through it and
therefore cannot disagree on a kind, a scale, or a refusal.
`[$avg (1.00, 2.00, 2.00)]` and `[/ [+ 1.00 2.00 2.00] 3]` both raise;
`[$div a b]` and `[/ a b]` are equal wherever they answer **over
exact-family operands** — over int-only operands the two deliberately
differ, `$div` truncating to the integral quotient where `/` performs true
division (`[$div 7 2]` is `3`, `[/ 7 2]` is `3.5` — the pinned
`div-co17-009` row). (This settles
the cell CO-14 recorded as reserved, where `avg` alone still promoted to a
float — the last position on the numeric surface at which an exact fold
silently produced a binary `float`.)

`idiv` is **not** an instance of this rule and never raises `CXER3002`: it
asks for the **integral** quotient, which always terminates, and truncation
toward zero is its own already-normative rounding. So `[$idiv 10.00 3]` is
`3` where `[$div 10.00 3]` refuses, and `a` = `b × [$idiv a b]` +
`[% a b]` holds exactly over the exact family, both halves truncating
toward zero.

**Logical built-ins:**

| Built-in | Arity | Semantics |
|---|---|---|
| `not(x)` | 1 | Boolean negation of `x` under the EBV table in `cxdm.md` (booleans → negate; integers → `x == 0`; floats → `x == 0.0` (ints and floats share the numeric rule; NaN never arises — CX floats are finite-only); strings → empty; sequences → no items, a singleton reading as its one item; arrays/maps → empty; a present element or other node → always truthy, regardless of contents — presence, not emptiness). An Iterator operand has **no EBV** and raises the catchable `cx-err:CXER0100` — force the stream explicitly and test the realized value (cxdm.md EBV table). |
| `and(a, b, …)` | ≥ 1 | Boolean — true iff every argument is truthy. Short-circuit: argument evaluation order is left-to-right. |
| `or(a, b, …)` | ≥ 1 | Boolean — true iff at least one argument is truthy. Short-circuit: left-to-right. |
| `eq(a, b)` | 2 | VALUE equality under the atomization policy (RULED: CO-11): scalar comparison atomizes, so a decimal and the string of its image, and an atom and its same-named string, compare EQUAL — `[$eq [u a=1.5] [u a='1.5']]` is true. Two elements are equal iff same name, attribute count, child count, and value-equal children + attribute values. This is one of CX's two deliberate equality notions: the other is the type-faithful IDENTITY (strict-canonical bytes — `cx eq`, `cx hash`, structural node equality), which DISTINGUISHES those pairs and mints them distinct addresses. Neither notion may drift into the other (pinned). |

**Node-accessor built-ins:**

| Built-in | Arity | Semantics |
|---|---|---|
| `name(elem)` | 1 | The element's name as a string (including any namespace prefix). Non-element argument raises `cx-err:CXER0100`. |
| `local-name(elem)` | 1 | The element's local name with any namespace prefix stripped (`svg:circle` → `circle`; unprefixed names are returned unchanged). Non-element argument raises `cx-err:CXER0100`. |
| `string(value)` | 1 | The string value of the argument: a scalar's canonical text, or an element/attribute's text content (a raw-text child contributes its text, no delimiters; `program-gap-letter-003b-raw-text-string-value`). A sequence of more than one item has no string value: it refuses `cx-err:CXER0100` naming the argument, as every scalar slot does — `[$string [$first $xs]]` reads the first item (cx-core-code#193, RULED: IDIOM-1; `program-core193-string-of-a-sequence-refuses`). |

**Type-coercion built-in (`cast`):**

CX is type-strict — atomic scalars of different kinds never compare
equal even when their canonical text matches (`"42" != 42`,
`:ok != "ok"`) — save the numbers: an `int` and a `float` compare **by exact value** — equal exactly when the float is that integer (a finite float is an exact dyadic rational; `cxdm.md` §5.1), never by widening the `int` to `float`, which is not transitive past 2^53 — so `[= 5 5.0e0]` is `true` and `[!= 5 5.0e0]` `false`, `[= 9007199254740993 9.007199254740992e15]` is `false`, agreeing with `<=` and `>=`, and every consumer of value equality (`$eq`, `$distinct`, `$position`, nested arrays) reads the pair the same way; an `int` and a `decimal` / `bigint` are equal by exact value (L40/L42); a `bigint` and a `float` compare as an `int` and a `float` do — equal exactly when the float is that integer (`[= [cast 9 :bigint] 9.0e0]` is `true`; cx-private#1843 §3, `program-gap-303-bigint-float-equality`) — and a `decimal` and a `float` compare the same way, by exact value (`[= 1.0 1.0e0]` and `[= 0.5 5.0e-1]` are `true`, `[= 0.1 1.0e-1]` is `false`: that float's exact value is 0.1000000000000000055…), so numeric `=` is one equivalence over every kind and `$distinct` / `[group-by]` answer the same partition in any input order (cx-core-code#85, `program-cmp-core85-numeric-equality-one-equivalence`; ordering a `decimal` against a `float` stays the L44 refusal and `[cast]` the only arithmetic bridge) (GAPS-1; cases `program-gap1809-114-int-float-equality`, `program-gap1809-114b-int-float-equality-every-consumer`, `program-gap1823-int-float-equality-exact`, gap-114; the exact reading cx-private#1823, RULED: STREAM-1); cf.
[`cxdm.md` §9](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) — type coercion. The `cast` builtin is the **single
explicit coercion path**; a `to-int` / `to-float` / `to-string` family
was deliberately not adopted (locked 2026-05-23 — see ).

| Built-in | Arity | Semantics |
|---|---|---|
| `cast(value, :type-tag)` | 2 | Explicit kind-coercion. `value` is any value; `:type-tag` is an atom literal naming the target kind. Returns a scalar of the target kind, or an `[err …]` value with code `cx-err:CXER0290` on failure (parse error, unsupported source kind, null source). |

**Surface forms** (parse-equivalent):

| Form | Notes |
|---|---|
| `[cast value :type-tag]` | Canonical user-facing form (e.g. `[cast $p :int]`, `[cast "42" :int]`). `cast` is a **reserved operator head** — the one built-in with dedicated element-head syntax (it takes a `:type-tag` atom) — not a plain data element. |
| `cast(value, :type-tag)` | **Signature notation only** — documents arity/arguments (§6.5); NOT a call surface. There is no paren-call form anywhere in the language (§6.3). |

**Target kinds:** `:int`, `:float`, `:string`, `:bool`, `:atom`, `:decimal`, `:bigint`, `:datetime`.

Compound type expressions (`[or T1 T2 …]`, `[sequence T]`) are
reserved for a follow-on iteration — the grammar admits only the
kind-name atoms.

**Coercion semantics** (normative):

| Source → Target | Behaviour |
|---|---|
| any → `:string` | Canonical string form: element body text (concat of children, same as `text`); scalars via the canonical printer; atoms render their name without the leading `:`. |
| string → `:int` | Parse an integer literal — an optional sign, then decimal digits or a prefixed numeral, `0x` (base 16), `0o` (base 8) or `0b` (base 2), each prefix in either case, `_` only between digits, surrounding whitespace trimmed: `[cast "0b1011" :int]` is `11`, `[cast "0o17" :int]` `15`, `[cast "-0X1F" :int]` `-31` (GAPS-2; cases `program-gap1818-234`, `program-gap1818-234b`, gap-234). Empty / non-numeric text, a bare prefix, a digit outside the prefix's base and a magnitude past the signed 64-bit range raise `CXER0290` (`program-gap1818-234c`). |
| string → `:bigint` | Reads every integer numeral string → `:int` reads — decimal digits or a `0x` / `0o` / `0b` numeral, either case, a sign, `_` between digits, surrounding whitespace — exactly at any width: `[cast "0xff" :bigint]` equals `[cast 255 :bigint]`, `[cast "0xffffffffffffffffff" :bigint]` is `4722366482869645213695`, where `[cast "0xffffffffffffffffff" :int]` still refuses the magnitude `CXER0290`; any other text raises `CXER0290` (GAPS-2; cases `program-gap1818-235`, `program-gap1818-235b`, `program-gap1818-235c`, gap-235). The literal ascription `::bigint` is a separate reader and still refuses a hex token (#466). |
| string → `:float` | Parse floating-point literal; empty / non-numeric raises `CXER0290`. |
| string → `:bool` | `"true"` / `"false"` exact match (case-sensitive); other strings raise `CXER0290`. |
| string → `:atom` | Validate NCName shape + reject reserved names (`true`/`false`/`null`). |
| int → `:float` | Lossless widening. |
| float → `:int` | Truncate toward zero. A float with no `int` value — NaN, ±infinity, or a value outside int64 — raises `CXER0290`, as an out-of-range decimal or string does; it never saturates or answers `0` (GAPS-2; case program-gap1818-224b). |
| int / float → `:string` | Decimal repr (round-trippable for float). |
| bool → `:string` | `"true"` / `"false"`. |
| bool → `:int` / `:float` | `1` / `0`. |
| atom → `:string` | The atom's name without the leading `:`. |
| date → `:datetime` | The date's midnight UTC: `[cast 2011-04-25 :datetime]` is `2011-04-25T00:00:00Z` ([`time.md`](../stdlib/time.md) §3.6). A datetime casts to itself, its offset (or its want of one) kept; a string holding an ISO 8601 date casts as that date does, one holding an ISO 8601 datetime as `time:parse-datetime` reads it; every other source — a number, a string that is neither — is `CXER0290` (GAPS-1; case time-199, gap-120). |
| time / string / datetime → `:time` | A time casts to itself; a string holding a TimeLiteral (lexicon [L24a], `HH:MM:SS[.fff]`, 00-23:00-59:00-59) to that time, its canonical image (`[cast '12:00:00.10' :time]` is `12:00:00.1`); a datetime to its wall clock as written, in its own offset (`[cast 2026-01-01T09:15:00Z :time]` is `09:15:00`, as `time:time-of` answers); every other source is `CXER0290` (cx-private#1876; case time-211, time-212). A time casts to `:string` as its image. |
| duration → `:int` | Its signed nanosecond count (`duration` refines `int`, time.md §1): `[cast 1s :int]` is `1000000000` (`time-194`, `time-195`) *(RULED: DEQ-1)*. |
| atom → `:int` / `:float` / `:bool` | `CXER0290` — atoms are tag-shaped, not values; use `[?match]` to dispatch. |
| element → `:int` / `:float` / `:bool` / `:atom` | Coerce the body text (same as if the body had been cast directly). The critical path for `program-modify-005`. |
| element → `:string` | Canonical body text per the `:string` row above. |
| null → any | `CXER0290` — null is not coercible; users **MUST** check for null first (`program-cast-null-error`) (`[?if (eq $x null) [then …]]`). |

**Errors:** `cx-err:CXER0290` (E_CAST_FAILED) on any unsupported pair,
parse failure, or null source. The error is returned as a CX
err-value (`[err code=cx-err:CXER0290 message='…']`) rather than
raised, so callers may [`?try`](#§8.7) / [`?fallback`](#§10.2)
over it per the err-value-propagation convention (§9.2).

**Purity.** `cast` is **pure** — deterministic, no side effects (see
the purity table at §6.5.x).

**Conformance.** Each built-in in this table **MUST** have at least
one fixture in `conformance/code.txt` exercising its happy path
and (where applicable) its degenerate edge cases (empty input,
non-matching type, boundary indices). Gate 4 (§11.4.2) requires the
fixture-coverage triples to include each built-in name.

**Validation helper (fixture-only).** `validate-item(elem)` is an
internal fixture helper used by `program-err-003-on-error-recovery`
to drive `[?on-error]` recovery paths; it is not part of the public
built-in surface but is dispatchable to keep its conformance fixture
self-contained.

**Window built-ins.** Tumbling and sliding window operators are not
currently specified; they require a grammar extension to the `[?for]`
directive (XQuery 4.0 §4.13.4) and are filed for a future revision.

### §6.5.x Built-in purity classification

> **Anchor note.** The name `§6.5.x` is deliberate and permanent: the `x`
> names the classification axis this section defines — it is not an
> unassigned number in the `§6.5.0`/`§6.5.1` sequence. Cite it as written.

Every built-in is classified as **pure** or **impure**. The
classification is normative and closed: adding a new built-in
requires classifying its purity in the same spec amendment
that adds it. The static purity checker reads this table to decide whether a `pure` `[?def]` body or
a PredicateExpr body may call the built-in.

A reference to a built-in missing from this table raises
`cx-err:CXER0234` (E_PURITY_UNCLASSIFIED_BUILTIN) at parse /
module-load.

**Scope: these tables classify THE LANGUAGE.** Native primitives that exist
only to back a standard-library module's `[?def]` bodies — `cx-stdlib/math`'s
powers, logs and roots, and the validation primitive — are **classified
implementation-side** and are deliberately absent here, for the same reason
the `[?test-…]` harness directives are (§6.5.0): a closed list of the language
should enumerate the language. They are still classified — the requirement
that every built-in carry a purity is not waived, only its *location* — and the
implementation's table is where a reader finds them.

**Pure built-ins (closed list):**

| Group | Built-ins |
|---|---|
| Sequence | `count`, `length`, `empty`, `first`, `last`, `head`, `tail`, `reverse`, `distinct`, `nth`, `position`, `range`, `identity`, `present` |
| Higher-order | `filter`, `map`, `reduce`, `any`, `every` — applied as `[$filter seq pred]`, `[$map seq fn]`, `[$reduce seq fn init]`. `[$any seq pred]` / `[$every seq pred]` answer a boolean and stop at the deciding item (GAPS-1). The functional twins of the `[?filter]` / `[?map]` / `[?reduce]` directives (§8.10), reachable in any expression position via head-dispatch (§6.3). The function argument is a function value; the call is pure iff that function is pure. |
| Generator | `range` (arithmetic — also listed under Sequence), `iterate` (functional progression `[$iterate f seed]`), `unfold` (general anamorphism `[$unfold f seed]`). `range` is always pure; `iterate`/`unfold` are pure iff their `f` is pure (an impure capability-gated `f` makes the generator impure — §6.7). All are lazy where infinite (Iterator) and finite where bounded (Sequence — §12.7). |
| String | `upper`, `lower`, `contains`, `starts-with`, `ends-with`, `substring`, `string-length`, `normalize-space`, `concat`, `text` |
| Numeric | `sum`, `max`, `min`, `avg`, `abs`, `floor`, `ceiling`, `round`, `mod`, `div`, `idiv` |
| Logical | `not`, `and`, `or`, `eq` |
| Node-accessor | `name`, `local-name`, `string`, `attr`, `attrs` |
| Type-test / cast | `cast` (reserved operator head — §6.5 P6), `exists` (the retired infix `instance of` / `cast as` operators are parse errors; kind tests use `::` type annotations and `[cast …]`) |
| EBV / identity | EBV operator (implicit in `[?if]`, `[when …]` arms, predicates); identity hash; atom-equality |
| Path / CXPath | CXPath evaluation over a frozen input document (the document is read-only from the predicate's perspective; the path itself is a value

**Impure built-ins (closed list):**

| Group | Built-ins |
|---|---|
| I/O | `print`, `read-file`, `write-file`, `read-line`, any `[?lib]`-supplied HTTP / socket / disk surface |
| Time-source | `now`, `today`, `instant-now`, `monotonic-now` |
| Random / UUID | `random`, `random-int`, `uuid`, `random-bytes` |
| Channel operations | `[?send]`, `[?receive]`, `[?try-send]`, `[?try-receive]`, `[?close]`, `[?select]` |
| Evaluation-environment introspection | `caps` (zero-arg: the ACTIVE capability set as the C4 canonical CX value, `security.md` §2/C4 — impure so `pure` bodies stay cap-set-invariant per §6.5.1; capability-free, exception table below) |
| Worker / async | `[?worker]`, `[?async]`, `[?await]`, `[?await-all]`, `[?await-any]`, `[?await-race]`, `[?cancel]`, `[?check-cancel]`, `[?sleep]` |
| Service / client | `[?http-service]`, `[?service-handle]`, `[?http-client]` |
| Resilience composition | `[?retry]`, `[?timeout]`, `[?circuit-breaker]`, `[?fallback]`, `[?rate-limit]`, `[?bulkhead]` (impure because they wrap impure operations and observe wall-clock / counter state) |

**Note on `position` (sequence built-in).** The built-in
`position(seq, item)` (§6.5 Sequence built-ins, "1-based index of
the first item structurally equal to `item`") is **pure** and
distinct from the predicate-context binding `$_position`. The two are namespace-disjoint: `position` is a function
name; `$_position` is a binding name.

### §6.5.0 The directive purity classification (normative; closed)

Every directive in the §4.1 registry carries exactly one purity class.
The table below is the **normative closed set**; the implementation's
classification (`purity_checker.v`) is a conformance **mirror** of it,
and the `check-directive-purity` gate asserts equality in both
directions, so neither can drift. **Classifying a directive is a spec
change: a row lands here first** (RULED tables-1a — the same discipline
`security.md` §2.1 carries for effect points).

The two classes:

- **pure-flow** — the directive introduces no effect of its own. Its
  purity is *derived from its body*: `[?if]` is pure when its branches
  are, impure when one of them calls an impure builtin. Control flow,
  binding, construction, and the iterator combinators are all pure-flow.
- **impure** — the directive **is** an effect point, whatever its body
  does. Concurrency and lifecycle (`[?send]`, `[?worker]`, `[?stop]`),
  the resilience wrappers that observe wall-clock time (`[?retry]`,
  `[?timeout]`), the capability-gated `[?reveal]`, and tree-eval
  (`[?eval]`) are impure by construction.

A `pure` `[?def]` whose body reaches an **impure** directive is rejected
by the static checker (§6.5.x), which is what makes the effect-totality
theorem below hold over a *closed* vocabulary rather than a partial one.

Test-only diagnostic directives (`[?test-…]`, not in the §4.1 registry
and not language surface) are classified **impure** implementation-side —
they mutate per-run harness state — and are deliberately absent from this
table: it classifies the language, not the harness.

| Directive | Purity class |
|---|---|
| `[?async]` | impure |
| `[?attr]` | pure-flow |
| `[?await]` | impure |
| `[?await-all]` | impure |
| `[?await-any]` | impure |
| `[?await-race]` | impure |
| `[?bulkhead]` | impure |
| `[?cancel]` | impure |
| `[?channel]` | impure |
| `[?check-cancel]` | impure |
| `[?chunks]` | pure-flow |
| `[?circuit-breaker]` | impure |
| `[?close]` | impure |
| `[?concat]` | pure-flow |
| `[?const]` | pure-flow |
| `[?cycle]` | pure-flow |
| `[?def]` | pure-flow |
| `[?do]` | pure-flow |
| `[?drop]` | pure-flow |
| `[?drop-while]` | pure-flow |
| `[?element]` | pure-flow |
| `[?else]` | pure-flow |
| `[?entry]` | pure-flow |
| `[?enumerate]` | pure-flow |
| `[?eval]` | impure |
| `[?fallback]` | impure |
| `[?filter]` | pure-flow |
| `[?flatten]` | pure-flow |
| `[?fn]` | pure-flow |
| `[?for]` | pure-flow |
| `[?for-array]` | pure-flow |
| `[?for-map]` | pure-flow |
| `[?group-by]` | pure-flow |
| `[?http-client]` | impure |
| `[?http-service]` | impure |
| `[?if]` | pure-flow |
| `[?let]` | pure-flow |
| `[?lib]` | pure-flow |
| `[?loop]` | pure-flow |
| `[?map]` | pure-flow |
| `[?match]` | pure-flow |
| `[?meta]` | pure-flow |
| `[?modify]` | pure-flow |
| `[?monitor]` | impure |
| `[?name]` | pure-flow |
| `[?partition]` | pure-flow |
| `[?pipe]` | pure-flow |
| `[?quote]` | pure-flow |
| `[?rate-limit]` | impure |
| `[?receive]` | impure |
| `[?reduce]` | pure-flow |
| `[?retry]` | impure |
| `[?reveal]` | impure |
| `[?scan]` | pure-flow |
| `[?secret]` | pure-flow |
| `[?select]` | impure |
| `[?send]` | impure |
| `[?service-handle]` | impure |
| `[?sleep]` | impure |
| `[?splice]` | pure-flow |
| `[?stop]` | impure |
| `[?str]` | pure-flow |
| `[?subscribe]` | impure |
| `[?take]` | pure-flow |
| `[?take-while]` | pure-flow |
| `[?timeout]` | impure |
| `[?to-array]` | pure-flow |
| `[?to-map]` | pure-flow |
| `[?to-sequence]` | pure-flow |
| `[?try-receive]` | impure |
| `[?try-send]` | impure |
| `[?unquote]` | pure-flow |
| `[?view]` | pure-flow |
| `[?views]` | pure-flow |
| `[?wait-for]` | impure |
| `[?with-caps]` | pure-flow |
| `[?with-error-hook]` | pure-flow |
| `[?with-open]` | pure-flow |
| `[?with-scope]` | pure-flow |
| `[?worker]` | impure |
| `[?worker-handle]` | impure |
| `[?zip]` | pure-flow |


### §6.5.1 Effect totality of `pure` + the capability-alignment invariant

Over the two admitted closed lists — the §6.5.x pure/impure classification and
`security.md` §2 capability categories — the following is **normative**:

> **Effect totality of `pure`.** A `[?def] … pure …` function accepted by the
> static purity checker (§6.5.x) **provably performs no capability-gated effect**:
> its transitive call graph contains no `impure` builtin (checker-enforced), and
> every capability-gated effect point is reached only through an `impure` builtin.
> Therefore a `pure` function evaluated under **any** capability set — including
> the empty set — raises **no** `CXER0271`. Purity ⇒ capability-freedom is a
> theorem over the two closed lists, not a runtime check.

**Scope (narrow and strong).** This is an **effect** guarantee ONLY — not
semantic totality. A `pure` function MAY still (a) raise an input-dependent
`[err]` (e.g. divide-by-zero `CXER0101`, overflow `CXER3000`), (b) not terminate,
and (c) exceed a budget. The claim is *not* "same result under any cap-set" beyond
"no capability effect, no `CXER0271`." Determinism is asserted separately — the
`pure ⇒ deterministic` theorem below (stream-5 ruling L105).

**`pure ⇒ deterministic` (normative theorem — stream-5 ruling L105).** Over the
same two closed lists, a checker-accepted `pure` function is **deterministic**:
evaluated with the same inputs it produces the same result value — on every run,
on every conforming host. Host-dependence in a pure builtin is a **conformance
bug, never an identity axis** (the L7a computation-identity rule,
`computation_identity.md`). The three scope carve-outs above are input-determined
where they occur and recur identically, so determinism composes with effect
totality: a pure computation is cap-set-invariant AND run-invariant. The known
holes are closed normatively:

- **`[par]` reassembles source order ALWAYS** (§7.3). Completion-order output
  was previously *unspecified* without `[ordered]`, so no program can
  legitimately depend on it — the cutover is free. `[ordered]` is a tombstoned
  no-op (§7.2). Float aggregation over a `[par]` result is therefore source
  order — byte-identical to the sequential fold, no reassociation.
- **No pure builtin may be locale-sensitive.** `upper` / `lower` apply Unicode
  default casing — the simple (1:1) mapping at this tier — never the host
  locale (full-mapping casing such as ß→SS is the `strings` module surface).
  Each audited builtin carries a conformance fixture; a locale-sensitive pure
  builtin is precisely the L7a host-dependence bug.
- **Map traversal reads the runtime order.** The pure surfaces that read a
  map's entries in order — `cx-stdlib/map`'s `keys`, `values` and `for-each`,
  and the default CX render — read its runtime (insertion) order (cxdm.md §2.6;
  `json:emit` and `cx:canonical` write the canonical key sort), which
  is part of the value as built: run-invariant and host-invariant, never a
  hash or address order, so the theorem holds (a map is not a generator
  source; `[?for]` adopts it as one item). `=` compares two maps by key
  identity, order-free (cxdm.md §5.3), as `cx:hash` and the canonical form's key
  sort do, so two equal maps may traverse differently: `=` is not a
  congruence for an order-reading surface, and a program that wants an
  order-free reading sorts the keys or reads the canonical form *(STREAM-1,
  cx-core-code#33 — the earlier pre-registration of canonical key order for
  such a surface is withdrawn, taken long-term-best with JSON's and Python's
  insertion-ordered maps; `map-016-033-equal-maps-traverse-their-own-insertion-order`)*.
- The theorem inherits the evaluation-semantics pins as prerequisites
  (`clean_room_implementability.md`: EV-LET-SEQ sequential `[?let]`,
  EV-CLOSURE-CAP snapshot capture, EV-PULL per-combinator pull counts,
  EV-BUDGET force floor).

**The capability-alignment invariant (ONE-WAY; conformance-gated).** The invariant
is **capability-gated ⇒ impure**: every capability-gated effect point is reached
only through an `impure` builtin. The converse does **not** hold —
`impure`-without-capability is allowed, but **only** via a **closed, enumerated
exception table** (state-bearing or wall-clock/counter-observing, but not
capability-gated):

| Impure-without-capability builtin/directive | Why it is impure yet cap-free |
|---|---|
| `[?retry]` / `[?timeout]` / `[?circuit-breaker]` / `[?fallback]` / `[?rate-limit]` / `[?bulkhead]` (§10.2) | resilience composition: impure because they observe wall-clock / counter state, but the *capability* (if any) is charged to the impure op they wrap, not to the combinator |
| **(a)** the PRNG re-seed: `random-seed` (`std-lib/random`) | sets the calling thread's **process-global stream** from an argument and draws nothing, so it needs no `random` capability. The draws from that stream — `random-next-*`, `random-int-range`, `random-float-range`, `random-gaussian`, `random-exponential`, `random-poisson`, `random-choose(-weighted)`, `random-sample(-weighted)`, `random-shuffle` — are **not** in this table: the stream is entropy-seeded at a thread's first draw, so they are capability-gated under `random` beside the entropy surfaces (`random-crypto-*`), and a program granted no `random` is deterministic (GAPS-1; case random-076-prng-needs-grant, gap-117-prng-needs-grant). The program-seeded generators (the `-with` mirrors, pure; the `new` / `gen-*` handles) draw no entropy and stay ungated |
| **(b)** mock clock: `time-mock-set`, `time-mock-advance` (`std-lib/time`) | mutate / read **test-clock** state, never the real wall clock; the wall-clock reads (`time-now`/`time-today`/…) are the cap-gated counterpart |
| **(c)** spec-classified bare-name builtins with impl pending: `print`, `read-file`, `write-file`, `read-line`, `now`, `today`, `instant-now`, `monotonic-now`, `random`, `random-int`, `uuid`, `random-bytes` | classified `impure` in §6.5.x (load-bearing for purity fixtures, e.g. a `pure` def calling `[$uuid]` must be rejected) but their evaluator handler is **not yet wired**; they **will be capability-gated at impl time** and move out of this table then |
| **(f)** capability introspection: `caps` (`security.md` C4, stream-5 L104) | reads the ACTIVE grant set — a program can only *observe* its own authority, never exceed it (the §3 narrow-only invariant), so the read is not a gated effect; impure so `pure` bodies stay cap-set-invariant (the `pure ⇒ deterministic` theorem above) |

(`path-absolute` / `path-canonical` are **not** in this table — they resolve
against the real cwd / filesystem and are **capability-gated under `read`**, so
they satisfy the gated ⇒ impure direction directly.)

The conformance check (`make check-effect-alignment`) enforces **both**: (1) every
capability-gated effect point is reached only through an `impure` builtin; (2)
every impure-without-capability builtin is in the closed exception table above. It
is **not** symmetric — a symmetric `impure ⇔ capability` rule would mislabel the
legitimate pure-functional / state-bearing exceptions.

This lemma is load-bearing for §10 concurrency: a capability-free computation has
no effect races and is safe to *evaluate in parallel* (§7.3). It is **not** a
free-cancellation claim — a pure CPU loop does not observe cooperative
cancellation (§10.5.4) and needs an explicit `[?check-cancel]` point.

### §6.6 Slice Expressions

A `$binding[SliceAxes]` postfix selects a sub-sequence of the
binding's value. The binding must be Sequence-typed (or atomizable
to Sequence via the standard host-boundary force-materialise rule —
Iterator and Array sources work transparently, and a `:table`-bearing
element atomizes to its **row sequence** per D22 below).

**Surface forms:**

| Form | Semantics |
|-----------------------------------|-----------|
| `$xs[N]` | Single index. 1-based. Returns the item at position `N`. |
| `$xs[N:M]` | Inclusive range. Returns items from index `N` through `M` (both endpoints included). |
| `$xs[:M]` | Open start. Equivalent to `$xs[1:M]`. |
| `$xs[N:]` | Open stop. Equivalent to `$xs[N:$_last]`. |
| `$xs[N:M:S]` (or `$xs[N:M by S]`) | Strided. Step `S` between selected items. Inclusive of `M` when the stride lands on it; otherwise stops at the last value ≤ `M` (positive stride) or ≥ `M` (negative stride). |
| `$xs[::S]` | Open ends + stride. Walks every `S`th item. |
| `$xs[::-1]` | Reverse (stride `-1` with open ends). |
| `$xs[*]` | Full axis — returns the source unchanged. |
| `$xs[-N]` | Negative index — `-1` is last, `-2` is second-to-last, etc. (D9) |
| `$xs[$_last]` | Last-index sigil — resolves to `len($xs)` at apply time (D6). |
| `$xs[$_last-1]` | Arithmetic on `$_last` works as a normal expression in slice position. |

**Semantics (normative):**

- **D4** Indexing is 1-based. `$xs[1]` is the first element.

 **D4 governs EVERY value-surface index (normative — RULED: #1177,
 2026-09-01).** Not only the slice syntax above: `[$nth]`,
 `[$position]`, `[$substring]`, the position `[?enumerate]` pairs each
 item with (RULED: GAPS-1, #1810 §1; `program-gap-151-enumerate-one-based`,
 `program-gap-151b-enumerate-pairs-from-one`), CXPath predicates, `cx-stdlib/array`,
 `cx-stdlib/strings` and `cx-stdlib/re` match positions all index the
 same 1-based space, with the D5 inclusive endpoint. A position
 produced by any one of them is a legal argument to any other — that
 composability IS the rule's purpose. Every such index argument — and
 every bytes offset — takes a `bigint` whose value is in range as the int
 it equals (digits divided out of a bigint stay bigints and then index a
 table); one past the int64 range is out of range, refused naming the
 index (GAPS-1; case strings-bigint-index-gaps,
 strings-bigint-index-every-verb-gaps, gap-253).

 **`cx-stdlib/bytes` is the sole declared exception**, and stays
 0-based half-open: a sealed byte buffer is wire territory, where the
 surrounding formats are 0-based and an off-by-one is a corruption
 rather than a shifted answer (`bytes.md` §1). A byte offset is
 therefore NOT interchangeable with a value-surface index, and any
 surface that reports one must name it distinctly (`start-bytes=`,
 never `start=`).

 A module MUST NOT introduce a second index origin (`re-064`, `re-065`). This line exists
 because three modules drifted before anyone noticed: the drift was
 invisible in isolation and only produced a wrong answer when they
 were COMPOSED, which is the ordinary way they are used.
- **D5** Stop endpoint is **inclusive** (XPath / Julia convention).
 `(1, 2, 3, 4, 5)[2:4]` returns `(2, 3, 4)`.
- **D6** The `$_last` sigil is a reserved binding (alongside `$_`,
 `$_position`) that resolves to the receiver's length at the
 moment the slice is APPLIED, not when it is constructed. Slices
 stored via `[?def]` remain reusable across receivers of different
 sizes.
- **D9** Negative indices count from the end. `-1` is the last
 index, `-2` the second-to-last, etc.
- **D20** Empty-direction / out-of-range slices return the empty
 sequence ``. Not an error.
 - `$xs[10:5]` (start > stop with positive step) → ``
 - `$xs[5:10]` on a 3-element source → `` (out of range; clamped to empty)
- **D21** Step-of-zero is an evaluation error:
 `cx-err:CXER0100: slice step cannot be zero`.
- **D12** Multi-axis slicing (`$matrix[1:3, 2:4]`) is shipped (W6-E).
 Comma-separated axes select along successive dimensions of a
 Sequence-of-Sequence (matrix) receiver: the first axis picks rows,
 each surviving row has the remaining axes applied, results re-wrap
 into a `__cxl_seq__` envelope. A `.single` first axis reduces rank
 by one (`$m[2, *]` → that row); a `.range`/`.full` first axis keeps
 the outer sequence. A flat-sequence receiver with arity ≥ 2 raises
 `cx-err:CXER0100`.
- **OQ2 (slice-on-map)** Slicing requires a positional sequence. A
 slice axis applied to a Map (`cx.MapNode` or the in-pipeline
 `__cxl_map__` envelope) is an evaluation error:
 `cx-err:CXER0100: slice on map requires positional sequence; got map`.
 Maps have no positional axis, so this is rejected rather than
 silently iterating entries in arbitrary order.

**Table sequence view (D22, #404).** A **`:table`-bearing element** (an
element carrying a `[table[…]]` block, grammar [29]) atomizes to its
**row sequence** wherever a surface takes the sequence view of a value:
slice receivers in this section, `[?for]` generator sources (§7.2), and
the §6.5 sequence built-ins (`$count`, `$first`, `$sum` over a column
slice, …). Each row materialises as an **ordered Map** — one entry per
declared column, in declaration order, keyed by column name — with cell
values as their typed scalars (an `age::int` cell is an `int`, so
`[where [> $r.age 26]]` needs no conversion) and collection-typed cells
as their Array / Map / Sequence items. This is the same row shape the
bindings' Table API (`misc/table-api.md` §2: "each row is an ordered
map") and `[$csv:parse]` (`stdlib/csv.md`) produce — one record story
platform-wide. The sequence view is a **read projection only**: element
identity, construction, serialization, canonical bytes, EBV (truthy by
presence), and equality are unchanged. **CXPath does NOT navigate into
table rows** — rows are not CXDM children (`$t//row` is `()` and
`[$count $t/*]` is `0`, by design): comprehensions and slices are the
query surface for tabular values; CXPath is the query surface for
element trees.

**Column-label slicing (D13).** The second axis of a multi-axis slice
may carry **string-valued** bounds — a *column label* rather than a
positional index — when the receiver's rows are column-addressable
(attributed-row elements such as `[row name="A" email="a@x"]`, whose
columns are their attributes in declaration order; **table rows**,
whose columns are the declared `[table[…]]` header in declaration
order (D22); or **Map rows** — `{k: v, …}` records such as
`[$csv:parse]` rows — whose columns are their entries in entry
order).

```cx
$t[*, "name"] # the "name" column from every row
$t[1:2, "name":"email"] # cols name..email (inclusive) for rows 1-2
```

- Single label → each row's matching column value. An attributed row
 resolves the label against its attributes (attribute-first); when a
 row carries no attributes the label falls back to a child element of
 that name. A **table row / Map row** (D22) resolves the label against
 its entries and yields the entry's **value** (the typed cell, not a
 wrapper element).
- Label-range `"lo":"hi"` resolves both labels to column positions in
 the row's ordered column list and slices **inclusively** between
 them (D5 convention); a reversed range yields `` (D20).
- A receiver whose rows are not column-addressable (flat scalar
 sequence) raises
 `cx-err:CXER0100: column-label slice requires a table or attributed-row source`.
 An unknown label in a *range* endpoint is a shape error (CXER0100);
 an unknown *single* label yields `` (a missing column).
- A **positional** (integer) second axis against a table/Map row is
 the OQ2 rejection (`slice on map requires positional sequence`) —
 columns are addressed by **label**; the full axis `*` yields the
 whole row map (`$t[2, *]` → row 2 as an ordered Map, equal to
 `$t[2]`).

**View opt-in (D8).** `[?view EXPR]` flips a slice's result from copy
(the default) to a zero-copy **view**; `[?views BLOCK]` is the scoped
form, marking every slice inside the block as view-flavored. Because
CX values are immutable, a view is **observationally
identical** to a copy — it yields the same value — so these
directives are a **semantic no-op that documents intent**:
`[= [?view $xs[2:4]] $xs[2:4]]` is `true`. The static "source not
mutated for the view's lifetime" check is trivially satisfied since CX
has no mutation. True zero-copy walking (a view that strides the source
in place rather than materialising) is a **future runtime
optimisation** and is intentionally not part of the current surface.

**Distinct from CXPath predicates.** `$bind[Expr]` may appear to
collide with the predicate form. The parser disambiguates
**positionally** at parse time based on the bracket body shape:

| Body shape | Parses as |
|-------------------------------|-----------|
| Single Expr, no `:` or `,` | CXPath predicate |
| Contains `:` at top level | Slice axis (range form) |
| Leading `*` | Slice axis (full axis) |
| Top-level `,` between Exprs | Multi-axis slice (D12 — shipped; string second-axis = column label per D13) |

The disambiguation is **shape-based and fully resolved at parse time** —
no lookahead beyond the bracket body. See §5.5 for the predicate side
of the same rule and `grammar.ebnf` [165] DisambiguationTable for the
normative grammar.

**Examples** (informative; fixtures in `conformance/code.txt`):

```cx
[?let [= $xs (10, 20, 30, 40, 50)]
 [?for [in $i (1, 2, 3, 4, 5)]
 [yield [pair pos=$i val=$xs[$i]]]]]

$xs[2:4] # (20, 30, 40)
$xs[:3] # (10, 20, 30)
$xs[3:] # (30, 40, 50)
$xs[::2] # (10, 30, 50)
$xs[::-1] # (50, 40, 30, 20, 10)
$xs[-1] # 50
$xs[$_last] # 50
$xs[$_last-1] # 40
```

Fixtures: `program-slice-001` through `program-slice-015`,
`program-slice-multiaxis-*` (D12), `program-slice-collabel-*` (D13),
and `program-view-*` / `program-views-*` (D8) in
`conformance/code.txt`; cookbook entries 156–160 demonstrate
slicing in idiomatic use.

### §6.7 Iterator evaluation

*(Amended by W3e . §6's title in this spec is
"Bindings, paths, function calls"; the iterator-evaluation rules
live here because iterator construction and consumption surface
through the same binding/call machinery as the rest of §6.)*

**The pull protocol (rule EV-PULL, §14.4 — stream 22 W5).**
Consumption is DEMAND-DRIVEN: a combinator pulls from its source
exactly what it yields — `[?take 3]` over a `[?map]` pulls the map
(and, transitively, the map's source) exactly 3 times; no combinator
performs hidden lookahead except where its own row documents it
(none in the current registry does). `[?flatten]` pulls each INNER
iterator item by item too — a lazy flat-map, never forcing an inner source
whole (an infinite inner iterator answers its prefix, never `()`) *(RULED:
GAPS-1, #1811 §2; `program-gap-171-flatten-is-lazy`,
`program-gap-171b-flatten-crosses-inner-iterators`)* — and `[$first]` of an
iterator pulls exactly one item (#1811 §1). An iterator is forced at most
ONCE: what its pulls yield is memoized on the iterator value itself, so a
second reader — `[$last]` of a block and the `[?flatten]` that consumes the
same block — replays the memo and pulls on from where the first stopped, and a
lazy pipeline costs what its materialized twin costs
(`program-lazy-flatten-forced-once-gap274`) *(RULED: GAPS-2)*. An iterator
that can have only ONE reader — a combinator directive (`[?map]`, `[?filter]`,
`[?take]`, `[?drop]`, `[?zip]`, `[?enumerate]`, `[?chunks]`, `[?concat]`,
`[?scan]`, `[?flatten]`, `[?take-while]`, `[?drop-while]`) or a bounded integer
`[$range]` written in place as the source of a combinator, of `[?reduce]`, of
`[$count]` or of a `[?for]` generator, and so never bound, stored, captured or
returned — is read by that reader item by item, and each stage drops the prefix
its reader has passed: a chain read once holds O(1) items per stage, not O(n),
and such a `[$range]` is read in place, never materialized. A bound, stored,
captured or returned iterator keeps the replay above, and both answer the same
values (`ev-trim-001`…`ev-trim-005`) *(RULED: STREAM-1, cx-private#1866 (a))*.
`[?cycle N SOURCE]` yields N
rounds of its (once-materialized) source, `[?cycle SOURCE max=K]` K items; a
cycle takes one bound (`program-gap-154-cycle-round-count`,
`program-gap-154b-cycle-zero-rounds-and-item-bound`,
`program-gap-154c-cycle-one-bound`; RULED: GAPS-1, #1810 §4). Pull counts are observable via
capability-free counter probes in transform bodies (the conformance
harness's `test-counter` fixture helper) and are
pinned per combinator by the corpus discriminator family (an eager
engine pulls the WHOLE source — the foreclosed divergence). Budget:
rule EV-BUDGET (the ≥ 1,000,000-pull floor, watching only a chain no finite source bounds — a chain over a finite source is forced to its end at any length, `ev-budget-002`). A pull that fails — a
transform or `[?scan]` step that refuses or answers an err, a budget
refusal — is never silent: the iterator collapses to that err (§9.2 at
the force point) and the consumer answers it; no consumer answers the
items pulled before the failure as if they were the whole *(RULED: GAPS-2,
#1821 §4; `program-gap280-scan-refusing-step`,
`program-gap280b-scan-step-reads-unbound`,
`program-gap280c-a-good-scan-keeps-its-init`)*. A comprehension over an
unbounded source (`[$iterate]`, `[$unfold]`, `[$range lo *]`) whose `[take]`
/ `[take-while]` has not fired when the source reaches the floor refuses
`cx-err:CXER0100` — it never answers the items it collected, and never runs
on past the floor *(RULED: GAPS-2, #1821 §3; `program-gap279-budget-refuses`,
`program-gap279b-open-range-budget-refuses`,
`program-gap279c-a-bound-that-fires-answers`)*. Engine status: the
reference implementation's combinators materialize eagerly today —
the conformance pull family ships `gate=advisory` (the spec-first
frontier mechanism) and flips enforced with the runtime-
representation stream's engine rewrite (#710 item 6), the NAMED
landing. The rule itself is normative NOW: a new implementation
must be demand-driven; the reference engine is the one carrying a
frontier debt.

A comprehension's value is a **Sequence** everywhere except a MULTI-SIBLING
slot — an element body, a `(…)` literal, an array literal — where the
directive contributes one sibling per `[yield]` (RULED: 1509-a, LITER-1; R-A1,
unchanged; program-for-021, program-for-025, program-for-026, program-for-033).
In a literal, nesting is spelled: `(0, ([?for …]))` is two items, the second
the sequence the comprehension builds, and an empty comprehension contributes
no item (program-for-027, program-for-028). `[?for-array]` and `[?for-map]`
name their container, so in a literal each is one item, the array or the map
(program-for-029).

Iterators are produced by:

- The prefix range builtin `[$range lo hi step?]` — a **finite** range is an
 eager Sequence (not an Iterator); see §6.3 / §12.7.
- The open-end range builtin `[$range lo *]` (stride optional: `[$range lo * step]`)
 — a lazy, statically-known-infinite Iterator. Forcing one to full
 materialisation (no `[take …]` / `[take-while …]` terminator, nor a `[?for]`
 terminator) **MUST** raise `cx-err:CXER0100`, checked statically where
 the open form is syntactically visible (`program-gen-range-open-003`). `cx lsp` emits `CXLS006` (hint)
 statically when a `[?for]` generator source is `[$range lo *]` with no
 `[take …]` / `[take-while …]` clause, surfacing the runtime error before
 evaluation.
- The functional generator `[$iterate f seed]` — emits `seed, f(seed), …`
 forever; a lazy, statically-known-infinite Iterator with the same
 force-needs-a-bound rule as `[$range lo *]`. It applies `f` only when its consumer asks for the next item: `[take N]` computes `f` N − 1 times, and `[take-while]` never applies `f` to the item it stops at, so a step undefined past an end marker (`null` closing a linked list) is never run on it (GAPS-1; case program-gap-265-iterate-on-demand, program-gap-265-iterate-take-and-linked-walk, gap-265).
- The general generator `[$unfold f seed]` — a lazy Iterator that **MAY
 terminate** (`f` returns `()`), so it is **force-realizable**: forcing it whole
 runs `f` to its `()` stop, yielding a finite Sequence. Because termination is
 statically undecidable, the host applies a **force budget** (a max-pull guard);
 on exhaustion it raises `cx-err:CXER0100` ("generator exceeded force budget"),
 never a hang. (`[$range lo *]` and `[$iterate]` are *known*-infinite by
 construction, so they require an explicit bound; only `[$unfold]` force-realizes.)
- Combinator directives `[?map]` / `[?filter]` / `[?reduce]` (terminal — materializes to scalar)
 / `[?zip]` / `[?enumerate]` / `[?take]` / `[?drop]` / `[?take-while]` / `[?drop-while]` / `[?concat]` / `[?chunks]` / `[?cycle]`
 / `[?scan]` / `[?flatten]` / `[?partition]` / `[?group-by]` — see `stdlib.md` for the full
 catalog. `[?concat]` flattens a sequence-of-sequences one level (its former
 end-to-end alias `[?chain]` is RETIRED — stream 13 L55: one name per
 directive, no aliases). An err-valued `[?filter]` / `[?partition]` predicate result
 short-circuits the whole combinator and is its result — §9.2 implicit operand
 propagation, uniform with the `[?for]` `[where …]` clause (§7.2).
- Explicit lift of a Sequence to an Iterator (a `to-iterator` directive
 is **planned, not yet in the §4.1 registry** — tracked post-W3)

Iterators are consumed by:

- `iterate` / `[?for [in $x ITER] …]` — walks the items in order. Under a
 `[take]` / `[take-while]` terminator a `[?for]` PULLS its source one item at
 a time (EV-PULL), so the terminator stops the source — `[?for [in $r [?map
 [$range 1 *] [using F]]] [take 1] …]` applies F once; a terminator that never
 fires refuses with `cx-err:CXER0100` at the EV-BUDGET floor of pulled items,
 never a truncated answer (program-for-pulls-lazily-gap272,
 program-for-pulls-lazily-gap272b, program-for-pulls-lazily-gap272c)
 *(RULED: GAPS-2)* — over an UNBOUNDED source only: a source chain over a
 finite one (a bounded range through `[?scan]`, `[?map]`, …) is pulled to its
 end at any length, a terminator that never fires answering as without it
 (cx-private#1843 §6, `program-gap-306-take-over-scan-not-budgeted`)
- `[?to-sequence ITER]` — force-materialize to a Sequence
- `[?to-array ITER]` — force-materialize to an Array
- `[?to-map ITER]` — force-materialize to a Map (entries are (key, value) pairs)
- Output rendering (any host-boundary write) — implicit force-materialize

- `=` / `!=` and every value-equality consumer, against a value that is **not** an Iterator — the Iterator is forced and compared as the Sequence it denotes (and prints as): `[= [?take 2 (3, 2, 1)] (3, 2)]` is `true` (GAPS-1; case `program-gap1809-107-iterator-equals-its-sequence`, gap-107)
- a sequence pattern (§5.2 rule 12) and `strings:join`, likewise

Two Iterators compared with each other, when **both** are bounded by a finite source they bottom out in and **neither** reads a single-use source (a single-use reader is never walked by a comparison of two Iterators) (a range, a sequence, a `[?take]`, and `[?map]` / `[?filter]` / `[?drop]` / `[?scan]` / … over one), are forced and compare as the Sequences they denote, as one Iterator against a value does: `[= [?map XS [using F] [par]] [?map XS [using F]]]` is `true` when the members are equal (cx-core-code#403; case `program-iterator-equality-002-distinct-instances`). The same rule orders a finite Iterator, against another or against a sequence, as the sequence it denotes under `<` / `<=` / `>` / `>=`, `$min` / `$max`, `$sort` and `[order-by]`, member by member. An Iterator that may be unbounded (an open range, `[$iterate]`, `[$unfold]`, a network accept or event stream, or a chain over one) is never forced by a comparison: two such keep **identity** equality, and an Iterator stays equal to itself (`program-iterator-equality-001-same-instance`, `program-iterator-equality-003-unbounded-distinct-instances`). A force a comparison makes that fails is never compared as data: `=`, `!=` and `$eq` answer the force's own error, as `$count` raises it (and a single-use reader already walked answers `cx-err:CXER0105`), never `true` or `false`; two Iterators whose force failed are never equal; and an ordered comparison or `$sort` reads a failed one as it reads any value that is not a sequence (cx-core-code#404); a `seq-equal` walk-comparison
helper is **planned, not yet in the §4.1 registry**.

When an Iterator is bound via `[?def $name ITER]`, the memo is
shared on re-walk (named iterators are re-walkable;
anonymous iterators may be single-use depending on source kind).

**Single-use sources.** Some source kinds are
intrinsically non-rewindable — an external stream (network response
body, file lines, channel reads) cannot be replayed once drained.
Iterators backed by such a source carry a single-use marker; walking
one a second time **MUST** raise `cx-err:CXER0105` (`program-iterator-singleuse-002`)
(ITERATOR_ALREADY_WALKED). All built-in source kinds shipped today
(`range`, `range(_, *)`, and the combinator family) are re-walkable;
the single-use marker is forward-looking for the streaming source
kinds that follow.

See [`cxdm.md` §2.9](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) for the value-taxonomy entry
and [`ast.md` § IteratorNode](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/ast.md) for the AST shape.
---

## §7. For-comprehension

The `[?for]` directive expresses generation-with-filters-and-yields
in the Scala for-yield style. The body is a sequence
of clause-child elements: generators (`[in …]`), pattern generators
(bare `[pattern]`), let-bindings (`[= $y EXPR]`), filters
(`[where …]`), analytic windows (`[window $w …]`, §7.2a), stream
operators (`[order-by …]`, `[group-by …]`,
`[limit N]`, `[take N]`, `[drop N]`, `[take-while P]`, `[drop-while P]`,
`[par]`, `[lazy]`, `[ordered]`), and exactly one terminating yield
clause (`[yield E]`, `[yield-array E]`, or `[yield-map K V]`).

### §7.1 Body grammar

```
[?for
 ([in $x SRC])+ # one or more generators (clause-child shapes below)
 ([= $y EXPR] | [= PATTERN EXPR])* # zero or more let-bindings, any order
 ([join SRC on COND as=NAME (left=true)?])* # joins, §7.2
 ([where COND])* # zero or more filters
 ([window $W WSUB*])* # analytic windows, §7.2a (each its own $W)
 ([where COND])* # filters over the windowed rows
 ([order-by KEY (asc|desc)? (KEY (asc|desc)?)*]
 | [order-by (KEY (asc|desc)?, KEY (asc|desc)?, …)])?
 ([group-by EXPR])?
 ([having COND])* # filters over the groups (after a [group-by] only)
 ([pivot-by EXPR (in LIST)?])? # the column axis (after a [group-by] only)
 ([limit N])?
 ([take N])* ([drop N])* ([take-while P])* ([drop-while P])*
 ([par])? ([lazy])? ([ordered])? ([fail-fast])?
 ([select NAME+] | [rename OLD NEW (OLD NEW)*])* # projection of the yielded record, §7.2
 [yield EXPR] # exactly one yield clause
]
```

The `[on-error $e HANDLER]` per-iteration clause is **retired** with the
`[?try]`/`[catch]` surface (§8.8): per-iteration handling folds into a yield-body
`[?match]` / `[?else]` (`[yield [?match [$f $x] [case [err$e] H] [else $v]]]`,
§9.3).

Generators, let-bindings, and filters MAY appear in any order before
the yield clause; later clauses see all earlier bindings in scope. A
filter reads every binding its expression names — a computed path step
(`[where [= $m.$k 2]]` reads `$k`) and a step predicate's body included —
so no evaluation order may run it before the clause that binds them
(program-for-computed-step-in-where-001,
program-for-computed-step-in-where-002) *(RULED: GAPS-1)*.

The yield clause terminates the pipeline: a generator, let-binding,
filter or stream operator written after it is refused at parse,
`cx-err:CXER0100`, never applied to the yield it follows
(program-for-clause-after-yield-refused). The execution modifiers `[par]`,
`[lazy]`, `[ordered]` and `[fail-fast]` qualify the whole comprehension
and MAY stand after the yield (§7.3's `[yield [run $t]] [par N]`). A
second `[group-by]` is refused the same way — the grammar grants at most
one grouping (program-for-second-group-by-refused) *(RULED: STREAM-1;
cx-core-data#2)*.

A predicate window — `[take-while P]` or `[drop-while P]` — written BEFORE a
generator, a let-binding or a filter applies where it is written: the walk
ends at the first candidate reaching a `[take-while]` that fails it, and a
`[drop-while]` skips the candidates reaching it while its predicate holds, so
`[?for [in $x (0, 1, 2, 3, 4)] [take-while [!= $x 2]] [where [!= $x 2]]
[yield $x]]` is `(0, 1)` — never a `[where]` run first and the window tested
only on its survivors. A window written after them (the grammar's order
above) is unchanged; `[take N]` / `[drop N]` / `[limit N]` stay
position-independent (§7.9) *(RULED: GAPS-2, GAPS-1; #1819 §2,
`program-gap-202-clause-order`, `program-gap-202b-take-while-bounds-an-open-source`)*.

A let-binding clause may destructure: `[= PATTERN EXPR]`, PATTERN a
**`MatchPattern`** opening `[` / `(` / `{` (grammar [140a]), matches EXPR's
value once per frame and binds its captures — the destructuring BIND form of
§7.5, so a value the pattern does not take apart refuses `cx-err:CXER0100`
(NO_MATCH), never a skip *(RULED: GAPS-1, #1810 §6;
`program-gap-156-for-destructuring-binding`,
`program-gap-156b-for-destructuring-refuses-a-miss`)*. This is the `[?for]`
row of the §14.3 partition; `[?let]`'s own clause destructures by the same
rule (§8.5; RULED: LETD-1, which reopens FE-2(b) and 1175-b's "no pattern"
for that clause).

The generator clause `[in …]` has three shapes:

```
[in $x SRC] # explicit-bind generator
[in SRC] # anonymous generator (each item bound to $_)
[in PATTERN SRC] # pattern-bind generator
```

They are distinguished **positionally**, by operand count: two operands
are PATTERN then SOURCE, one operand is the SOURCE. `PATTERN` is a full
**`MatchPattern`** (grammar [140a], [129b]) — the same vocabulary a
`[case …]` arm and the single-arm `[?match]` pattern slot take; see §7.5.

A bare bracketed pattern at top level (no `[in …]` wrapper) is the
pattern-generator shortcut for a document-wide search; see §7.5.

### §7.2 Semantics

A bracket inside `[?for]` whose head is not a clause keyword and which does
not read as a search pattern either (`[while [< $x 3]]`) is an unknown
clause: it is refused at parse, `cx-err:CXER0100`, naming the clause head and
listing the clauses `[?for]` has (and `[take-while …]` for a `while` /
`until` reach), never with the pattern reader's complaint about its argument
(GAPS-1; `program-gapsdiag-188-unknown-for-clause`).

Evaluation produces the Cartesian product of all generators, filtered
by every `[where …]`, then projected by the yield clause. Stream
operators transform the yielded sequence:

- `[order-by KEY (asc|desc)? …]` — sorts by its keys, each an expression
 evaluated once per item: by the first key, ties by the second, and so on
 — a stable lexicographic sort, so items equal on every key keep their
 source order (program-order-by-multikey-002,
 program-order-by-multikey-005, program-order-by-multikey-006). Each key
 takes its own direction, written after it, and `asc` is the default
 (program-order-by-multikey-003, program-order-by-multikey-004). The keys
 may also be written as ONE tuple, each key's direction inside it after the
 key — `[order-by ($r.total desc, $r.name)]` is `[order-by $r.total desc
 $r.name]` — and a tuple is then the whole clause; a tuple with no direction
 in it stays one compound key, below (cx pivots, cx-core-code#254;
 program-order-by-tuple-001, program-order-by-tuple-002,
 program-order-by-tuple-005, program-order-by-tuple-006). A null key sorts
 **last** in both directions: `desc` reverses the order of the values, never
 where the nulls go, and nulls tie with one another on that key, so the next
 key (then the source order) orders them (program-order-by-tuple-003,
 program-order-by-tuple-004). A
 `[?for]` takes one `[order-by]` clause: a second is refused at parse
 time with `cx-err:CXER0100`, by name (program-order-by-multikey-008,
 program-order-by-multikey-009, program-order-by-multikey-010), as are a
 clause with no key and a direction where a key belongs
 (program-order-by-multikey-011, program-order-by-multikey-012), and a
 word, a string or an atom written where a key or a direction belongs
 (program-order-by-multikey-014, program-order-by-multikey-015,
 program-order-by-multikey-016, program-order-by-multikey-017). A key
 that evaluates to an `[err]` — a failed computation or a denied effect —
 is the comprehension's result, as an err-valued `[where]` guard is
 (program-order-by-err-key-001, program-order-by-err-key-002,
 program-order-by-err-key-003). `[group-by]` is the same: an err-valued
 key, or an err that a grouped frame's binder holds, is the comprehension's
 result and is never counted as a group (STREAM-1, cx-private#1829;
 program-for-group-by-1829-an-err-key-or-item-is-the-answer). Numbers of every kind compare by value
 on one line and before every non-number, numbers of equal value in the
 order int, bigint, decimal, float, so a set of keys sorts to one answer
 whatever its input order (program-order-by-numeric-total-order-001,
 program-order-by-numeric-total-order-002,
 program-order-by-numeric-total-order-003). Durations compare by value after
 every number and before every other non-number (`time-196`) *(RULED:
 DEQ-1)*. Two keys that are both arrays or both sequences — a compound key
 such as `[order-by [$a, $b]]` or `[order-by ($a, $b) desc]` — compare
 member by member under this same order, a key that is a prefix of the
 other first, so a compound key orders lexicographically as a tuple does
 under either direction (program-order-by-compound-key-001,
 program-order-by-compound-key-002, program-order-by-compound-key-003)
 *(RULED: GAPS-1)*.
- `[group-by EXPR]` — **hash-partitions** items by `EXPR` **value
 equality over the whole input** (SQL GROUP BY semantics; stream-2
 ruling L94 — the earlier "consecutive items" wording described run
 adjacency, which was never what shipped and is windowing territory).
 Group output order is the **first appearance** of each key, pinned.
 Inside the yield clause it introduces three bindings: `$key` — the
 partition key value; `$count` — the group cardinality; `$group` —
 one `[item …]` element per grouped frame, carrying the
 comprehension's generator and `[= …]` binder values as named
 children in clause order, so aggregates navigate `$group/NAME` and
 atomize in arithmetic: `[?for [in $o /orders] [in $l $o/line]
 [= $r [* $l@qty $l@price]] [group-by $o@region]
 [yield [row region=$key revenue=[$sum $group/r]]]`. `$group/NAME`, NAME
 one of those binders, is the group's column: the sequence of the values
 NAME was bound to in the group's frames, in frame order, each as the
 generator or binder bound it (an int, a record, a map — never a `[NAME …]`
 wrapper), and a sequence whatever the group's size, a group of one
 included; a predicate on the step reads each value as `$_`
 (`$group/o[= $_@r 'win']`) and further steps apply to the column as to
 any sequence (program-for-group-shape-001, program-for-group-shape-002,
 program-for-group-members-001, program-for-group-members-002)
 *(RULED: GAPS-1)*. `EXPR` is any expression of the row's bindings,
 evaluated once per item; a tuple `(A, B, …)` of such expressions is a
 compound key and `$key` is the tuple (cx pivots, cx-core-code#261;
 program-group-key-expr-001, program-group-key-expr-002). **The canonical key
 column name.** In the record literal a grouped yield writes, a bare `$key`
 entry — `[yield {$key, total: [$sum $group/amt]}]` — is the key under the
 column name its expression's canonical text gives: a field or binding read
 is its last name (`$r.k`, `$r@k` and `$k` name `k`), a call is its
 function's name then its arguments' texts joined by `_` (`[$year $r.date]`
 names `year_date`, `[$str:upper $r.name]` `upper_name`; an operator head
 writes no name, so `[% $r.id 7]` names `id_7`), a scalar literal is
 its text, and any character other than a letter, a digit, `_` or `-` reads
 as `_`; an expression with no such text names `key`. A tuple key is one
 column per member in the tuple's order, each named the same way (`key<i>`
 for a member with no text, `NAME_<i>` for a name an earlier member gave),
 the `i`-th holding `$key[i]`. The entry reads as those named entries — so
 the canonical text writes them (`{year_date: $key, …}`), `[select]` and
 `[rename]` see the names, and every evaluator answers the same rows; a name
 the record already carries is the duplicate-key refusal
 `cx-err:CXERMAP-DUPKEY`, and a bare `$key` entry anywhere else is the
 computed-key refusal, as before (program-group-key-expr-004 …
 program-group-key-expr-006).
- `[having COND]` — filters the **groups** of the `[group-by]` before it
 (cx pivots, cx-core-code#248): COND is evaluated once per group, after the
 group's columns exist, with `$key`, `$count` and the `$group/NAME` columns
 in scope (`[having [> [$sum $group/v] 500]]`); a group for which it is false
 is dropped, and the `[order-by]`, `[limit]` and yield after it see only the
 groups it keeps. A `[where]` written after the `[group-by]` is the same
 filter and runs the same way; `[having]` is its name, and one written before
 any `[group-by]` has no groups to filter and is refused at parse,
 `cx-err:CXER0100`, by name (program-for-having-001,
 program-for-having-002, program-for-having-003, program-for-having-004,
 program-for-where-after-group-by-001).
- `[pivot-by EXPR]` / `[pivot-by EXPR in LIST]` — the **column axis** of the
 `[group-by]` before it (cx pivots, cx-core-code#250; the cross-tab, pandas'
 `pivot_table`): `[group-by]` gives the rows, `[pivot-by]` the columns. EXPR is
 evaluated once per item and splits each group into cells; the yield, a record
 literal, is evaluated once for the group's row and once per cell (the cell's
 own `$count` and `$group/NAME`, `$key` the group's). The row keeps the
 yield's entries that read neither `$group` nor `$count`; where the first
 entry that does stood, it carries one column per pivot value, named by the
 value (a text by its text, an int by its int), holding that cell's value of
 that entry — or, when several entries read the cell, the record of them; a
 cell with no rows is `null`. The columns are the distinct pivot values
 sorted, or LIST in its order (a value not in LIST is left out). The
 `[having]`, `[order-by]` and `[limit]` of the comprehension run on the rows,
 each group whole. A `[pivot-by]` before any `[group-by]`, or a second one, is
 refused at parse by name; a yield that is not a record literal, or one with
 no entry reading `$group` or `$count`, is `cx-err:CXER0100`
 (program-pivot-by-001 … program-pivot-by-006).
- `[join SRC on COND as=NAME]` — an inner **join** (cx pivots,
 cx-core-code#251): for each row, every item of SRC for which COND holds is
 bound to `$NAME` for the clauses after it, one item per match; a row with no
 match is dropped — the answer of `[in $NAME SRC] [where COND]`. When COND is
 an equality between a side reading only `$NAME` and a side not reading it,
 and SRC's keys are all ints or all texts, SRC is hashed by its key once and
 each row probes it (COND still decides each candidate); otherwise every item
 is tried. The hash lives while a `[join]` comprehension runs and is let go
 when the outermost one returns; a side that reads any name besides `$NAME` is
 never hashed (cx-core-code#326). An inner `[join]` before a `[group-by]` whose SRC is a bound list of
 records with an int key column holding no key twice, keyed by an int of the
 row or of an earlier such join, runs in the grouped pass over the row's
 columns: the key column hashed to its rows once, each field of `$NAME` read
 by the clauses before the barrier read as a column by the row's key, the
 unmatched rows dropped before the grouping — the same answer; a `[join]` after
 the `[group-by]` then runs once per group. Several `[join]` clauses may follow one another. With `left=true` a
 row no item matches stays once, with `$NAME` null. A `[join]` without `as=NAME` or `on`, or with another attribute, is
 refused at parse by name (program-join-001 … program-join-005).
- `[limit N]` — truncates to N items.
- `[limit N per-group=true]` — after `[group-by K]` and an optional
 `[order-by KEY …]` (cx pivots, cx-core-code#252): each group's rows in that
 order (stable; with no `[order-by]` the flow order), the first N of them,
 and the comprehension yields **one item per kept row** — the row's own
 bindings, `$key` the group's, `$group` the group's rows up to and including
 this one, `$count` their number. `[$running-sum $group/x]` is then the
 running total (`[$sum]`'s own number over that prefix) and `[$rank]` the
 row's 1-based place, rows that tie on every order key sharing the first
 one's place. Another clause between the `[group-by]` and the limit, or
 `[$rank]` outside such a comprehension, is `cx-err:CXER0100`; a per-group
 limit before any `[group-by]` is refused at parse by name
 (program-limit-per-group-001 … program-limit-per-group-004).
- `[select NAME+]` — keeps the fields of the record the yield produces that the
 clause names, **in the order it names them** (a column reorder as well as a
 subset); `[rename OLD NEW (OLD NEW)*]` renames fields of that record in place,
 each keeping its position. Both are the comprehension's **projection** and run
 **last** — on the yielded record, after `[group-by]`, `[having]`,
 `[order-by]` and `[limit]` (on a grouped `?for`, on the yielded group record),
 so `[order-by]` may sort on a field `[select]` drops; several projection
 clauses run in written order, wherever they are written before the yield, and
 the canonical text writes them just before it. NAMEs are bare field words. A
 name the yielded record does not carry, and a rename onto a name it already
 carries, is `cx-err:CXER0100` naming the field(s): **before the program runs**
 when the record's fields are known from the program text — the yield is a
 record literal with plain keys, or the generator's own row over a `[?let]`-bound
 (or inline) sequence of record literals that all carry the same keys — wherever
 the comprehension stands, a branch that never runs included; at run time
 otherwise (a parameter, a call's answer, a file's rows). A yield whose
 value is not a record is `cx-err:CXER0100`. A `[yield-map K V]` has no record
 to project and refuses the clauses at parse time. Every evaluator — the walker
 and the fused grouped passes — answers the same rows, the columns in the same
 order; an answer the fused passes hold in columns is projected by picking,
 ordering and naming its columns, no record rebuilt (cx-core-code#262, cx pivots; `program-262-select-keeps-a-subset-in-the-order-listed`,
 `program-262-rename-keeps-the-position`, `program-262-select-then-rename-the-worked-query`,
 `program-262-projection-on-a-grouped-for`, `program-262-order-by-sorts-on-a-field-select-drops`,
 `program-262-select-of-a-field-that-is-not-there-is-an-error`,
 `program-262-rename-onto-an-existing-name-is-an-error`,
 `program-262-a-known-row-type-refuses-an-unknown-field-before-the-program-runs`,
 `program-262-a-record-literal-yield-refuses-an-unknown-field-before-the-program-runs`,
 `program-262-a-known-row-type-refuses-a-rename-collision-before-the-program-runs`,
 `program-262-a-row-type-known-only-at-run-time-is-checked-when-it-runs`).
- `[take N]` / `[drop N]` — keep first N / skip first N. N is a non-negative `integer` (`[or int bigint]`, §12.7.1): a bigint count is a count, in these clauses, `[limit N]` and `[?take N …]`, as a bigint index is an index *(RULED: STREAM-1, cx-private#1843 §17; `program-gap-317-take-bigint-count`)*.
- `[take-while P]` / `[drop-while P]` — predicate-driven prefix windows.
- `[par]` — evaluates generators in parallel (§7.3).
- `[lazy]` — evaluates lazily; yields each item as soon as ready (§7.4).
 Renamed from `[stream]` (U1.1a: `stream` is the delivery concept's name,
 spec/03-approved/core/delivery.md); the old spelling raises `cx-err:CXER0100` at parse time.
- `[ordered]` — **tombstoned no-op** (stream-5 ruling L105): `[par]`
 preserves source order ALWAYS (§7.3), so `[ordered]` changes nothing.
 It remains grammatically valid where it was valid — paired with
 `[par]`; using `[ordered]` without `[par]` still raises
 `cx-err:CXER0100` at parse time.

**Table sources (D22, #404).** A generator source whose value is a
`:table`-bearing element iterates the table's **row sequence** (§6.6
D22): `[in $r $t]` binds `$r` to one **ordered Map per row** — entries
keyed by the declared column names, in declaration order, cell values
as their typed scalars (collection cells as their Items). Guards and
yields access cells with map-key notation (`$r.age`), and because
cells carry their declared column types, `[where [> $r.age 26]]`
compares numerically with no conversion step. Row order is the
table's declaration order; an empty table (header, zero rows)
contributes zero iterations. `[?for]` over table rows composes with
every clause in this section (`[where]`, `[order-by]`, `[group-by]`,
`[limit]`, `[par]`, …) — this, plus D13/D22 slicing, **is** the
in-language query surface for tabular values (CXPath does not
navigate into rows; §6.6 D22).

```cx
[; $t holds [users [table[name::string age::int]] alice 30  bob 25] ;]
[?for [in $r $t] [where [> $r.age 26]] [yield $r.name]]
[; → ('alice') ;]
```

**Map and set sources.** A generator source whose value is a map binds each
of the map's KEYS in turn, in entry order — the members `map:keys` answers —
so a set (a map whose values are ignored, `cx-stdlib/set` §2) binds each
member: `[$count [?for [in $s [$set:of (0, 3)]] [yield $s]]]` is `2`; a value
is read with the key (`$m.$k`) *(RULED: GAPS-2, GAPS-1; #1819 §4,
`program-gap-204-for-over-set`, `program-gap-204b-for-over-a-map-binds-keys`,
`program-for-pattern-019-bare-map-source`)*. The entries walk as pairs through `[$map:entries $m]` — `[?for [in ($k, $v) [$map:entries $m]] …]` (cx-core-code#197).

**A source that is an `[err]` propagates (normative).** A generator whose
source evaluates to an `[err]` value is never iterated: that err is the
comprehension's result, as a call handed an err answers it (§9.2), and a
sequence combinator (`[?zip]`, `[?concat]`, `[?enumerate]`, `[?flatten]`,
`[?chunks]`, `[?cycle]`, `[?scan]`, `[?partition]`, `[?group-by]`) given an
err source answers that err *(RULED: GAPS-2, GAPS-1; #1819 §8,
`program-gap-208-err-source-propagates`,
`program-gap-208b-err-source-of-for-and-zip`)*. A path whose steps select
`[err]` elements — `[in $x $step/result/err]`, `[in $x [$step-of $r 'a']/result/err]`
or a CXPath `//err`, the reads a record's failures are walked by — asks for
them as items, and iterates them *(RULED: GAPS-2,
STREAM-1's long-term-best reading for the wave-2 union; cx-platform-flow's
`flow-090`, `program-gap-208c-a-path-to-errs-iterates`)*.

**Err-valued guards and predicates propagate (normative).** A `[where …]`
guard or `[take-while P]` / `[drop-while P]` predicate that evaluates to an
`[err]` value is never EBV-coerced (an err element would read truthy — a
present element always does): it short-circuits the whole comprehension, and that `[err]`
is the comprehension's result — per §9.2 implicit operand propagation,
uniformly with operators, calls, and the `[?if]` condition (§8.4). This
holds identically under `[par]` (§7.3; the earliest-item err wins, matching
sequential first-failure order) and `[lazy]` (§7.4; items already emitted
stay emitted — the err terminates the remaining stream). A predicate that
should *tolerate* err-producing probes over heterogeneous items must handle
the err explicitly (e.g. `[?fallback … [recover-with false]]` or an
absence-returning lookup). Rationale: err→skip semantics silently filter
everything out under a broken predicate — the exact failure class §9.2
exists to prevent (#348).

**`$_position` in yield bodies.** Inside the yield
clause body, the reserved sigil `$_position` resolves to the
1-based index of the item being **emitted** — the OUTPUT position.
It counts only items that survive `[where]` filtering and
`[drop]`/`[take]` windowing (filtered or dropped candidates never
reach the yield step, so they do not advance the counter). The
binding is scoped to the yield frame only; it is not visible to
`[where]` or `[= …]` clauses, which run before the output index is
known.

```cx
[?for [in $x (10, 20, 30, 40)] [where [> $x 15]]
 [yield [n pos=$_position v=$x]]]
# → [n pos=1 v=20] / [n pos=2 v=30] / [n pos=3 v=40]
```

**Outer-container variants.** The default `[?for]` yields a sequence in
which each `[yield]` contributes exactly one item whatever its type — a
tuple, a map, an array, a sequence — and an empty yield contributes
nothing; a flat-map is spelled with a nested generator,
`[in $y E] [yield $y]` (RULED: YIELD-1; `program-for-022-a-yielded-tuple-is-one-item`,
`program-for-023-a-yielded-tuple-is-one-child`,
`program-for-024-arrays-maps-and-for-array-are-one-item-each`).
`[?for-array]` collects yielded items into
an Array (preserving structure — inner sequences do not flatten);
`[?for-map]` collects `[yield-map K V]` pairs into a Map. The
container choice is the directive head; the yield clause
(`[yield E]` / `[yield-array E]` / `[yield-map K V]`) decides
per-item shaping.
A `[yield-map]` key is held to the map literal's admissible key kinds
(cxdm.md §2.6): an atom, null, duration or period key refuses
`cx-err:CXER0100` naming `cx-err:CXERMAP-BADKEY`, as `{:k: 1}` and
`[$map:get]` refuse it, rather than build a map its own keys cannot read
(program-for-map-atom-key-001) *(RULED: GAPS-1, EN-4)*.
A `[yield-map]` key — and a `[?to-map]` pair's key — that is an array, or a
sequence of two or more members, is a **compound key** (RULED: CKEY-1,
cxdm.md §2.6.1), its identity the key's canonical bytes; a one-member or empty
sequence keeps its string-value reading (map-ckey-004-for-map-and-to-map,
map-ckey-005-for-map-repeated-compound-key-refuses).
A `[?for-map]` holds one entry per key: a key yielded twice — the same
(kind, image) identity — refuses `cx-err:CXER0100` naming
`cx-err:CXERMAP-DUPKEY`, as `[?to-map]` and the map literal do; an int key
`1` and a string key `'1'` are two keys (program-for-map-one-entry-per-key-001,
program-for-map-one-entry-per-key-002, program-for-map-one-entry-per-key-003)
*(RULED: GAPS-1)*.

```cx
[?for-array [in $x [$range 1 3]] [in $y [$range 1 2]] [yield-array [$x, $y]]]
# → [[1, 1], [1, 2], [2, 1], [2, 2], [3, 1], [3, 2]] (Array of arrays)

[?for-map [in $x [$range 1 3]] [yield-map $x [* $x $x]]]
# → {1: 1, 2: 4, 3: 9}
```

### §7.2a Analytic windows (`[window]`)

*(RULED: STREAM-1 — cx-private#800 member 3, #797; fills
[`planar_algebra.md`](planar_algebra.md) L98's reserved seam as a CLAUSE,
never a head.)*

```
[window $W ([partition-by EXPR])? ([order-by KEY (asc|desc)? …])? ([rows LO HI])?]
```

A window is a barrier over the frames that reach it (like `[group-by]`,
§7.2) that **regroups and reorders nothing**: every frame keeps its place
in the flow and gains, for its window `$W`:

- `$W` — the rows of its **frame**, one `[item …]` member per row in
  window order, each carrying the comprehension's generator and `[= …]`
  binder values as named children — exactly the `$group` shape, so
  `$W/NAME` is the frame's column and every aggregate reads it unchanged
  (`[$sum $w/x@amount]`, `[$count $w]`);
- `$W-row` — its 1-based position in its partition's window order;
- `$W-rank` — 1 + the rows of its partition strictly before it in that
  order: peers (rows equal on every key) share a rank and a gap follows;
- `$W-dense-rank` — 1 + the distinct keys before it, no gaps.

The **partition** is `[partition-by EXPR]` — value equality, as
`[group-by]` partitions — or, without it, the whole relation. The
**window order** is `[order-by KEY …]`, the comprehension's own key
grammar and comparator (stable, lexicographic, each key its direction,
RULED: ORDK-1) — or, without it, the partition in flow order with every
row a peer. The **frame** is `[rows LO HI]`: row offsets from the current
row in window order (negative preceding, `0` the current row, positive
following), each side an integer literal or `unbounded`, clamped to the
partition — or, without it, the whole partition. `[rows unbounded 0]` is
the running frame, `[rows -2 0]` a three-row moving frame, `[rows 1 1]`
the next row. The frame is ROWS, never peer-RANGE: a frame never widens
to the current row's peers.

```cx
[?for [in $x $sales]
      [window $w [partition-by $x@region] [order-by $x@day] [rows -6 0]]
      [yield [row day=$x@day week=[$sum $w/x@amount] rank=$w-rank]]]
```

**The window order never leaks into the flow** — a window defines its own
order through its clauses, never by observing the ambient one, and the
rows leave the window in the order they arrived; a later `[order-by]`
sorts them by its own keys (`program-for-window-007-order-by-after-window`).
Clauses after a window see its bindings: a `[where]` filters the windowed
rows (the top row per partition is `[where [= $w-row 1]]`,
`program-for-window-006-where-after-window-top-per-partition`), a
`[group-by]` partitions them (`program-for-window-008-group-by-after-window`),
and a second window may read the first.

An err-valued partition key, window key, or binder value is the
comprehension's answer (ERR-TOTALITY, as for `[order-by]` and
`[group-by]`) — never a row left out of a window
(`program-for-window-009-err-key-is-the-answer`). A window names its
binding first; a sub-clause other than the three, a second of one of
them, a second window of the same name, a bound that is neither an
integer nor `unbounded`, and a frame whose LO is after its HI are refused
at parse, `cx-err:CXER0100`, by name
(`program-for-window-010-unknown-sub-clause-refused`,
`program-for-window-011-inverted-frame-refused`). Cases:
`program-for-window-001-moving-sum-per-partition`,
`program-for-window-002-running-total`,
`program-for-window-003-rank-dense-rank-row`,
`program-for-window-004-whole-partition-by-default`,
`program-for-window-005-following-frame`.

### §7.3 Parallel evaluation (`[par]`)

`[par]` parallelizes the outermost generator across a **bounded worker pool**
of at most W workers (#94): `[par]` = default `W = ncpu`, `[par N]` =
`W = N` (N ≥ 1), `[par max]` = `W = ncpu`. An `N < 1` / non-integer / non-`max`
token is a parse error (`cx-err:CXER0100`); an explicit `N > 64×ncpu` is the
fail-loud sanity cap (`cx-err:CXER0153`), never silently clamped. The inner
generators of a multi-source comprehension run sequentially within each worker —
only the outermost loop is parallel. Cardinality MUST be known finite (`program-par-002`). **Output
order is source order, ALWAYS** — results reassemble by input index regardless
of completion timing (§6.5.1 `pure ⇒ deterministic`, stream-5 ruling L105); the
former completion-order delivery is retired, and `[ordered]` is a tombstoned
no-op (§7.2). `take` / `drop` / `limit` are applied to the assembled result.
Order-dependent shapes — `take-while` / `drop-while`, a `$_position` reference, or
a streaming/`Iterator` generator source — evaluate **sequentially** (the bound
is on the parallel path only; correctness is preserved). Errors raised during
parallel evaluation surface the earliest-input-index failure; the optional
`[fail-fast]` clause (grammar `[129r]`) reverts to short-circuit-on-first-`[err]`
behavior. Without `[par]`, `[fail-fast]` is a no-op (sequential evaluation
already short-circuits).

**Degree of concurrency — one spelling (#95).** "How many at once" has a single
canonical surface: **`[par N]` / `[par max]`** (default `ncpu`, fail-loud
`CXER0153` cap). The other concurrency constructs are deliberately *not* given a
redundant width:
- **`[?worker]` / `[?async]`** are **single-task** primitives (one named task /
  one future), not pools — there is no "how many at once" on a single task. To
  run a bounded number of tasks concurrently, compose them under `[par N]` —
  e.g. `[?for [in $t $tasks] [yield [run $t]] [par N]]` or
  `[?map $tasks [using …] [par N]]`. The pool/degree lives in `[par N]`.
- **`[?channel buffer=N]`** is a **queue depth** (how many items may sit
  enqueued), a genuinely different quantity from worker count — left as `buffer=`.
- **HTTP listener workers** stay the **`CX_HTTP_N`** env var (#97), *not* source
  syntax: worker count there is deploy-time ops config (SO_REUSEPORT fds, accept
  fairness), intentionally excluded from the in-source degree spelling.

**Purity is the parallelization license (normative note).** A `pure`
computation (§6.5.1) is **safe to evaluate in parallel** — by the
effect-totality lemma it has no capability effect and no shared mutable state, so
there are **no effect races**. Execution may interleave freely; the *observed*
output order is source order always (L105), so parallelism is never
result-visible for a pure body. The accurate keystone: *pure functions compose
(`cx-stdlib/fp`) and are provably effect-free (§6.5.1), hence free of effect-races
under parallel evaluation.* (`[par]` runs a **bounded** worker pool — `[par N]`
/ `[par max]`, default `ncpu` — so an impure body's fan-out is capped by
the width, not unbounded; the retired `CXLS005` "wrap in `[?bulkhead]`" hint no
longer applies, #94.)
**Caveats (do not overclaim):** purity does **not** give *free cancellation* — a
pure CPU loop does not observe cooperative cancellation (§10.5.4) and needs an
explicit `[?check-cancel]` point; nor does it give retry/replay idempotence in
general (an input-dependent `[err]` or nontermination recurs).
Cancellation/cleanup safety comes from §8.10.7 RAII + §10.5.x cap-revocation, not
from purity alone.

### §7.4 Lazy evaluation (`[lazy]`)

`[lazy]` evaluates lazily: each yielded item is produced as soon as
the input pipeline can produce it. `[lazy]` MUST NOT be combined
with `[order-by]`, `[group-by]` or `[window]` (`program-for-lazy-003`, `program-for-lazy-004`,
`program-for-window-012-lazy-refused`); doing so raises a parse-time
`cx-err:CXER0100`. (`[lazy]` is the U1.1a spelling — the hint was
named `[stream]` before the delivery concept claimed that word.)

### §7.5 The generator pattern slot

#### The bare pattern-generator shortcut

If the first generator is a bare pattern literal (not wrapped in
`[in …]`), it is implicitly a document-wide search for the pattern:

```cx
[?for [user $u] [yield $u/name]]
# ≡
[?for [in $u //user] [yield $u/name]]
```

This is the **pattern-generator** form ([129b1]). It desugars to the
equivalent CXPath expression at parse time. Subsequent generators MUST
use an `[in …]` clause (`program-for-pattern-032`). The shortcut takes an **element** pattern only:
it has no source operand, and what it searches is a document — a
collection or scalar pattern would have nothing to search there.

#### `[in PATTERN SRC]` — destructuring each item

To destructure each item of an explicit source, put the pattern in the
generator's first operand. `PATTERN` is a full **`MatchPattern`**
(grammar [140a] — the vocabulary listed under §8.2 "Pattern kinds"), so
every pattern kind that works in a `[case …]` arm works here:

```cx
[?for [in ($k, $v) $pairs]    [yield [pair k=$k v=$v]]]   # sequence
[?for [in {name: $n} $users]  [yield $n]]                  # map (key subset)
[?for [in [$a, $b] $rows]     [yield [+ $a $b]]]           # array
[?for [in $n::int $xs]        [yield [* $n $n]]]            # typed bind
[?for [in [user $u] /users/user] [yield $u]]                # element
```

Key/value iteration is the most common destructuring site in real
programs, and `[?for-map]` closes the loop:

```cx
[?for-map [in ($k, $v) $pairs] [yield-map $k [* $v 10]]]
```

#### Miss semantics — two forms, two answers (normative)

The slot carries two different forms, and each keeps its own answer to
"the item does not fit":

- An **element pattern** is the **SEARCH** form. The bare shortcut above
  is a document-wide search, and `[in [user $u] SRC]` is that search
  narrowed to `SRC`: generator and filter in one. A non-matching item is
  **skipped** — it is a non-match, not a fault.
- Every **other** `MatchPattern` kind is the **destructuring BIND** form.
  `[in ($k, $v) $pairs]` states that every item of `$pairs` IS a pair, so
  an item that is not is a shape the author did not expect: it **refuses
  loudly**, `cx-err:CXER0100` (NO_MATCH), and the message names the
  **1-based ordinal of the offending item** so it is findable in a large
  loop. Skip-on-miss is refused: it is silent data loss, and it is
  irreversible once code depends on it. The message also shows the item
  that did not fit (its canonical text, cut at 120 characters) and names
  the line and column of the `[in …]` clause (GAPS-1;
  `program-gapsdiag-187-generator-nomatch-position`,
  `program-gapsdiag-187b-generator-nomatch-shows-the-item`). An item that
  is an `[err]` value is not tested against the pattern: it propagates out
  of the comprehension as itself (§9.2); its code is the one the plain
  `[in $x SRC]` form's item carries (GAPS-1; `program-gapsdiag-186-generator-meets-error`).
  An element-pattern SEARCH generator skips an item of another shape, but an
  `[err]` item its pattern does not match propagates the same way — a search
  never makes an error vanish (GAPS-1;
  `program-gapsdiag-186b-search-generator-meets-error`).

The refusal is the generator's, so it happens **before** the downstream
clauses of that iteration: a `[where …]` cannot rescue a miss (clauses
run in order, §7.2). To keep only the items that fit a shape, filter by
shape explicitly — a `[where …]` predicate over the item, or a
`[?match]` in the yield body:

```cx
[?for [in $x $mixed]
 [yield [?match $x [case ($k, $v) $k] [else :skipped]]]]
```

This is the `[?for]` row of the §14.3 bind/match partition, and it holds
on every walk: the buffered path, `[lazy]`, `[par]` (where a refusal
surfaces under the same earliest-input-index rule as any other
per-iteration error, §7.3), table row sources, and the incremental
range / generator walks.

### §7.6 Examples (informative)

```cx
[?for [user $u]
 [in $e $u/emails]
 [where $e@active]
 [yield [pair name=$u/name email=$e]]]

[?for [user @dept=$d $u]
 [group-by $d]
 [yield [row dept=$d count=$count]]]

[?for [user $u]
 [order-by $u/name]
 [limit 10]
 [yield $u]]
```

### §7.7 Iteration idioms (informative)

cx has no imperative loop primitive, and this is deliberate (§3.1: every
form is `[head …]` evaluating to a value; `break`/`continue` are
out-of-band control transfers with no CX⇄XML image). The iteration model
is three orthogonal tools, each with one meaning:

| Need | Tool | Returns |
|------|------|---------|
| **Collect** — transform a source into a sequence/array/map | `[?for]` (§7) | the collected container |
| **Fold** — reduce a source to a single value, carrying state | `[?reduce]` (§8.10.6) | the accumulator |
| **Drive effects** — run a body per item / per step, keep nothing | tail recursion (below), or a streaming/discarding `[?for]` | the loop's final value / `()` |

There is no fourth construct because each effect-loop shape already has a
home. Choose by **what drives the loop**:

**Self-driven loops (a server accept/read loop, a supervisor, a poll/retry
loop, "do this forever") — use tail recursion.** A tail call to a
`[?def]` closure runs in **O(1) native stack** (the evaluator
trampolines tail positions; tail position threads through `[?if]`
branches, `[?let]` bodies, the result position of every `[?match]` arm —
a `[when]` chain's `[else]`, a `[case]` / `[case _]` arm, a single-arm
`[yield]` body or its `[else]` (program-tail-call-match-arm-gap273,
program-tail-call-match-arm-gap273b) *(RULED: GAPS-2)* — and the LAST operand of `[or]` / `[and]` —
the operator and the call form alike — whose answer stays that operand's
EBV as a bool (program-tail-call-logic-001, program-tail-call-logic-002)
*(RULED: GAPS-1)*). The body MAY perform capability-gated
effects; the accumulator is carried as a parameter:

```cx
# unbounded effect loop (the device-reader case): O(1) stack, no growth
[?def read-loop ($conn)
 [?let [= $chunk [$read $conn 4096]]
  [?if [$eof? $chunk]
   [then ()]
   [else [?do [$publish $store $chunk] [$read-loop $conn]]]]]]

# bounded count with a carried accumulator
[?def count-up ($n $acc)
 [?if [= $n 0] [then $acc] [else [$count-up [- $n 1] [+ $acc 1]]]]]
```

This is the general loop. The recursive call MUST be in **tail position**
to run in constant stack (`program-stack-guard-tail-call-completes`, `program-stack-guard-non-tail-deep`) — a call nested under an operator (e.g.
`[+ [$loop …] 1]`) is not a tail call and recurses normally. A tail call
to ANOTHER `[?def]` is trampolined too, so mutual recursion in tail
position (`even?` / `odd?`) runs in constant stack as well
(program-1839-tail-call-mutual).

**Tail positions and the recursion limit (normative, cx-private#1839,
RULED: STREAM-1).** A call to a `[?def]` closure in a tail position runs
in constant native stack, to any depth (the conformance cases run 100,000
hops; 1,000,000 hops are measured). The tail positions are exactly:

| Form | Tail position | Case |
|------|---------------|------|
| a `[?def]` body | the body itself | program-stack-guard-tail-call-completes |
| `[?if C [then A] [else B]]` | `A` and `B` (the condition is not) | program-stack-guard-tail-call-completes |
| `[?let [= $x V] … BODY]` | `BODY` (no binding value) — a let one of whose bindings is an err leaves the trampoline (1537-a) | program-1839-tail-call-let-body |
| `[?match …]` | the result of every arm: a `[case]` / `[case _]` / `[when]` arm, the `[else]`, a single-arm `[yield]` body and its `[else]` | program-tail-call-match-arm-gap273, program-tail-call-match-arm-gap273b |
| `[or …]` / `[and …]` (operator and call form) | the LAST operand; the answer stays its EBV as a bool | program-tail-call-logic-001, program-tail-call-logic-002 |
| `[?do E1 … En]` | `En`; the answer stays `[?do]`'s own — the first err `En` answers (or an err item of a sequence it answers), else `null` | program-1839-tail-call-do-last |

Tail position nests: a tail position of a form in tail position is one.
No other position is a tail position — an argument, an operand, a binding
value, a condition, a `[?for]` yield — and a call of a `[?fn]` value in a
tail position is applied, not trampolined.

A call in any other position nests one level. The `cx` command evaluates on
a stack that admits **at least 10,000 nested calls** of a simple non-tail
recursion (`[+ 1 [$d [- $n 1]]]`) and at least CPython's default 1000 on
every evaluation stack (a `[?worker]` / `[?async]` thread included, gap-264).
Past the stack, the evaluation answers the catchable `cx-err:CXER0272`
E_STACK_EXHAUSTED whose message names the **call depth** reached
(`evaluation stack exhausted at call depth N — …`), never a crash
(program-1839-recursion-refusal-names-depth).

**Source-driven loops (run a body for each item of a sequence or
generator, discard the results) — use a discarding `[?for]`.** At
statement / top-level position a `[?for]` with no `[order-by]`/`[group-by]`
**streams** (§7.4): each item is produced, the yield body runs (effects
included), and the result is sunk without buffering — an O(1) live set
even over an unbounded generator with a `[take …]`/`[take-while …]` bound:

```cx
# effect-for-each, streaming, O(1) live set at top level
[?for [in $x $events] [yield [emit $x]]]

# over a generator, bounded
[?for [in $line [$iterate next-line $start]] [take-while [!= $line null]]
 [yield [log $line]]]
```

The yield value is the per-item effect's result and is discarded here.
Note the asymmetry: in **expression** position (a `[?for]` nested inside
another form) the results are still collected into a container, so a
genuine effect-for-each belongs at statement position where the streaming
path applies.

**O(1) fold (the streaming-reduce case).** `[?reduce]` carries an
accumulator and its body MAY perform effects. Over a bounded integer
`[$range lo hi step?]` it folds with an **O(1) live set** (the range is
generated step-by-step, never materialised); over other sources it
materialises the source first. Use it when the loop genuinely produces a
result value:

```cx
[?reduce [$range 1 1000000] [using [?fn ($a $x) [+ $a $x]]] [init 0]]
```

**Why no `[?loop]`.** A dedicated imperative loop (with `break`/
`continue`/`while`/`forever`) would duplicate capability already present
— `break` ≈ `[take-while]`, skip ≈ `[where]`, accumulator ≈ `[?reduce]`'s
`[init]`, forever ≈ `[$range lo *]` / self-recursion — while importing
out-of-band control flow that has no homoiconic data image. The three
tools above cover every shape; keeping them orthogonal (one tool, one
meaning) is worth more than a more-powerful single construct.

### §7.8 The planar fragment — membership (normative)

A comprehension is a member of the **planar query fragment** — the
relational subset consumed by plan-form normalization, identity-keyed
caching, quoted store queries ([`store.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/store.md) §6.2),
and incremental maintenance — exactly when it passes the six-point test
below (stream-2 ruling L95, `spec/03-approved/core/planar_algebra.md`).
Planarity is **consumer-relative**: a general `[?for]` outside the
fragment stays fully legal; only a planar consumer applies this test,
and non-membership there is the typed error `cx-err:CXER0120
E_NOT_PLANAR` whose message names the violated point — never a silent
fallback and never a silent widening (the `CXER5012` refuse-to-lie
posture).

1. **Head** ∈ {`[?for]`, `[?for-array]`, `[?for-map]`}.
2. **Clause vocabulary** is closed to {generator, `[where]`, `[= …]`,
   `[order-by]`, `[group-by]`, `[window]` (§7.2a — L98's seam, an
   additive operator), `[limit]`, `[take]`, `[drop]`} plus the
   erased hints of point 6. `[take-while]` / `[drop-while]` are
   excluded (order-observers, not relational operators); `[fail-fast]`
   is excluded (a parallel-execution observable).
   A generator's **pattern slot** (§7.5) admits every `MatchPattern`
   kind the general `[?for]` admits, and a miss is the whole
   comprehension's value here too: when an item misses, an incremental
   maintainer makes the maintained relation's **answer** that
   `cx-err:CXER0100` err — no partial rows are presented as the
   answer — and the err is **absorbing** until the next full evaluation
   of the plan, reported like any other maintenance transition.
   A pattern's **captures** join the comprehension's binder list in
   **pattern source order** — left to right, depth first — which is the
   order `$group` observes.
3. **Every generator source names its root.** A generator source is
   one of: a **source reference** — a call of a canonical source form,
   `[$store:source $store PATH]` (`store.md` §6.2) or
   `[$journal:source $journal STREAM]` (`journal.md` §3.3), recognized
   by these canonical spellings —; a **nested planar comprehension**
   (this test applies recursively); or a **pure expression over
   comprehension-local bindings** (bindings introduced by earlier
   clauses of the same comprehension — the correlated-unnest form,
   e.g. `[in $l $o/line]`) and literals. The implicit **ambient
   document** is non-planar: bare pattern-generators, absolute paths,
   and any reference to a binding not introduced by the comprehension
   itself (outside a source-reference call, whose handle argument
   necessarily arrives from enclosing scope) all fail this point — a
   source set that cannot name its root is not a source set. **No
   unbounded generator** (the open-end `[$range N *]`).
   **The ambient exclusion is not source-slot-scoped** (stream-2
   ruling, #770): a document-context CXPath read — an ambient path,
   not rooted at a bound name — **anywhere** in a clause expression,
   λ count, computed generator source, or yield body fails this point
   for the same reason: it is a document dependency the source set
   cannot name, e.g. `[where [> [$count //order] 0]]`. Binding-rooted
   paths (`$o/customer/@region`) are frame-local reads and are
   unaffected. A comprehension that needs ambient data lifts it into
   a source reference.
4. **Purity.** Every `[where]` predicate, `[order-by]` / `[group-by]`
   key, `[window]` partition and order key, `[= …]` binder expression, yield body, **and `[limit]` /
   `[take]` / `[drop]` count** (stream-2 ruling, #770) is `pure` under
   the shipped §6.5.x classification, verbatim. A free-name count
   stays a member — it is a plan parameter under §7.9; an impure
   count would break the determinism guarantee below.
5. **No `[?eval]`, no `[?with-scope]`** anywhere in clause expressions,
   generator sources, or yield bodies — refused by name, in addition
   to (not instead of) point 4's purity check.
6. **Order-observers excluded; execution hints erased.** `$_position`
   / `$_last` in the yield body fail the test; `[par]` / `[lazy]` /
   `[ordered]` are legal members but are **erased** by planar
   consumers — planar results are ordered by the algebra, so a hint
   can neither be observed through a planar consumer nor leak
   bare-`[par]`'s unspecified order.

Membership guarantees the properties the planar consumers rely on: the
source set is exactly the source references appearing in the text
(authorize-before-execute over that set), every source is versionable
(cacheability), and the whole comprehension is deterministic given the
sources' contents.

### §7.9 The canonical plan form and the plan address (normative)

Every member of the planar fragment (§7.8) has a **canonical plan
form** — a normalization of the comprehension — and the plan form's
injective encoding hashes to the **plan address**, the identity tier
**above** E1 text identity (stream-2 ruling L93,
`spec/03-approved/core/planar_algebra.md`). E1 (text, name-sensitive) remains
the base identity; identity-keyed caching and computation identity for
planar comprehensions key on the plan address, so equivalent spellings
share one cache row. Plan-form construction is a **planar consumer**:
its entry is gated by the §7.8 membership test, and a non-member is the
typed error `cx-err:CXER0120 E_NOT_PLANAR` — never a silent fallback.

**The fragment's denotation (the plan's semantics).** Within the
fragment a comprehension denotes the planar algebra's relation:
generators produce the Cartesian frames in clause order; `[where]` /
`[= …]` apply to every frame that reaches them (an err anywhere is the
whole comprehension's err, §7.2); the `[order-by]` / `[group-by]`
barriers apply in clause order over the surviving frame set; and the λ
operators (`[limit]` / `[take]` / `[drop]`) truncate the **resulting
relation** — the algebra's OFFSET/LIMIT reading, matching §7.2's
"stream operators transform the yielded sequence." An execution
strategy may skip work (short-circuit generation once a truncation
bound is met) only where skipping cannot change the result; whether a
partial (err-capable) predicate admits that is the planar algebra's
err-totality rule (L96), not a plan-form question.

**Normalization** (each step is a local, terminating rewrite; the set
is orthogonal and locally confluent, so every member reduces to exactly
one normal form):

1. **Clause order is preserved.** The semantic clauses — generators,
   `[where]`, `[= …]`, `[order-by]`, `[group-by]` — keep their surface
   order: their order is meaning (correlation, err order, barrier
   composition). The plan tier performs **no** reordering an err could
   observe; the reportable execution equivalences (σ-pushdown and
   friends, ruling L96) are executor rewrites and never move the plan
   address.
2. **Hint erasure.** `[par]` / `[lazy]` / `[ordered]` do not appear in
   the plan (§7.8 point 6 — planar results are ordered by the algebra),
   so hint presence and hint position cannot split the address.
3. **The λ tail.** λ clauses are position-independent relation
   truncations (they apply after the barriers in every conforming
   evaluation), so the plan carries them canonically **last**, drops
   before takes. `[limit N]` and `[take N]` collapse to the **one
   canonical take operator** (ruled; both stay legal surface). Literal
   counts compose — consecutive drops **sum**, consecutive takes take
   the **minimum**, a literal `[drop 0]` is erased; non-literal counts
   stay unfused in surface order within their kind.
4. **Alpha-normalized binders.** Binders the comprehension introduces —
   clause binds, pattern-generator captures, and binders introduced by
   pure-flow directives inside clause expressions — encode as de Bruijn
   levels: `$x`-vs-`$y` respellings share one plan address while E1
   keeps them distinct. **Free names encode verbatim**: a reference to
   an enclosing-scope binding (legal only as a source-reference handle
   argument, §7.8 point 3) is a plan **parameter**, and renaming a
   parameter is not alpha-equivalence. The γ-introduced reserved
   bindings `$key` / `$count` / `$group` are operator-defined columns,
   encoded by name. A `[window $W]`'s `$W`, `$W-row`, `$W-rank` and
   `$W-dense-rank` are binders the clause introduces — levels, so two
   spellings differing only in the window's name share one plan address
   — and a `$W/NAME` column step alpha-resolves to NAME's binder level as
   a `$group/NAME` step does (`program-for-window-013-plan-address-alpha`).
   The window operator ω encodes its partition key, its keys with
   explicit directions, and its frame. A nested planar comprehension in generator-source
   position normalizes recursively under the enclosing scope (the
   correlated form).
5. **Defaults are explicit.** An `[order-by]` with no direction encodes
   as `asc` (the §7.2 default), so the two spellings share.

**Equality ⟺ byte-identity.** The canonical encoding is injective over
plan structure (every variable-length field is length-prefixed), and
the contract is the identity round-trip guarantee of
[`canonical.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md) §2.12.7 in both directions: two plans
are equal **iff** their canonical encodings are byte-identical, and
the encoding introduces no divergence plan equality does not also
recognize. Structurally distinct plans can only collide by hash
collision, never by encoding.

**The plan address** is the tagged hash of the canonical plan encoding,
spelled `plan:<algo>:<hex>` (default `plan:sha2-256:<hex>`). The
`plan:` lead is a **distinct token**: it is never a document address
(the tagged-address reader refuses it) and never a `computes-as:`
computation-identity claim. Cache composition — key = (plan address,
versioned source set) with `expect-pos` invalidation — is specified in
the planar algebra's consumer hooks and composes into computation
identity with the plan address in the fn slot.

The in-language surface is `cx:plan-address`
([`modules/cx.md`](../stdlib/cx.md)): source in, `plan:<algo>:<hex>`
out, `CXER0120` for non-members.

**A plan record's address** (`cx:plan-report`, cx-private#1957 §5.8;
the owner's decision of 2026-10-23) is the plan address of the
comprehension's plan form with its first generator's let-bound source
kept as a named input: membership is tested with that one name admitted
as the source (point 3) and every other point as written, and the
source encodes verbatim as the plan parameter it is (normalization
step 4). This applies to the record only: the comprehension's
planarity, `cx:plan-address` and caching are unchanged.

---

## §8. Directives reference

This section catalogs every directive with its parameters,
semantics, and error matrix. Core directives are complete here; §11
integration directives reference the design doc until normative
treatment lands as part of release-gate work.

### §8.1 Document search

Document search is split across two surfaces: `//pattern` (Path
value, §5.5) handles selection-only cases in one token, and `[?for]`
pattern-generator form (§7.5) provides binding capture, where/order-
by/limit clauses, and projection.

**Parse error:** `[?find` raises `cx-err:CXER0100` (the bare token
is reserved against accidental reintroduction).

### §8.2 `[?match]` — pattern dispatch

#### Single-arm form

```
[?match value pattern [yield expr]]
[?match value pattern expr]
```

Tests `value` against `pattern` with strict root match. On success,
binds pattern holes and evaluates the `[yield …]` clause. On no-match,
raises `cx-err:CXER0100` (NO_MATCH). See §9.4. The body may be written
**bare**, as every other body is (`[case P body]`, `[?let … body]`): with no
`[yield …]` clause and no `[case …]` / `[when …]` arm, a third positional
after the value and the pattern IS the `[yield]` — an `[else …]` may follow it
*(RULED: GAPS-1, #1810 §5; `program-gap-155-single-arm-match-bare-body`,
`program-gap-155b-bare-body-refuses-a-miss`)*.

`pattern` is a **full `MatchPattern`** (grammar [140a], the same
vocabulary a `[case …]` arm takes — listed under "Pattern kinds"
below). One pattern grammar serves both positions; the single-arm slot
has never been restricted to element patterns.

Single-arm `[?match]` is therefore the language's **destructure-or-refuse
binding form**:

```cx
[?match $stack ($b, $a, *$rest) [yield [$op $a $b]]]
```

It binds on a hit and **refuses loudly** on a miss (NO_MATCH) — a shape
that does not fit is a diagnostic, never a silent skip. This is the
`[?match]` half of the §14.3 bind/match partition: `[?let]` remains the
**total** bind form and takes no pattern on its left-hand side.

#### Multi-arm form

```
[?match value?
 [case PATTERN ([where GUARD])? EXPR]
 [when PREDICATE EXPR]
 [else EXPR]
]
```

**Recognized by:** presence of at least one `[case …]` or `[when …]`
arm child.

**Evaluation:** top-down, first-match-wins; no fall-through. For each arm:
- `[case PAT … EXPR]` — matches `value` against `PAT` using pattern rules
 (§5.2). Optional `[where GUARD]` clause must also be truthy. No EBV
 on `PAT`; strict match. The arm result is the trailing positional
 `EXPR`.
- `[when PRED EXPR]` — evaluates `PRED` as boolean (EBV per
 `cxdm.md` §6). `value` need not be present for `[when …]` arms.
 The arm result is the trailing positional `EXPR`.
- `[else EXPR]` — fires if no prior arm matched. At most one; must
 be last (`program-match-multi-023`).

**Value optional:** if `value` is absent, `[case …]` arms are a
parse error; only `[when …]` and `[else …]` arms are valid (SQL
Searched-CASE mode).

**Scrutinee is an inline expression and a §9.2-exempt boundary (normative).** The
`value` slot accepts any `ProgramExpr` (a bound `$ref`, a literal, OR an inline
call such as `[?match [/ 10 0] …]`); a bind-first form (`[?let [= $r EXPR]
[?match $r …]]`) remains valid. The scrutinee slot is **exempt from §9.2
auto-propagation**: when `EXPR` yields `[err …]`, that err is *captured as the
match value* (so a `[case [err …] …]` arm can dispatch on it), **not** propagated
out of the `[?match]`. This is the boundary that lets `[?match]` be the unified
inspection/recovery point (§9.3) — it is the same exemption `[?else]` (§8.13)
relies on. Inside arm bodies and guards, §9.2 propagation is normal.
The capture is for the arms: an err scrutinee that NO arm takes (no
`[case [err …]]`, no `_`, no `[else]`) is answered as itself — it never
becomes the single-arm form's NO_MATCH refusal (which named neither its
code nor its message) nor the multi-arm form's empty sequence *(RULED:
GAPS-2, #1821 §5; `program-gap281-match-err-subject`,
`program-gap281b-multi-arm-err-subject`,
`program-gap281c-an-else-still-recovers`)*.

**No-match behavior:**
- Multi-arm with `[else …]` → the else arm fires.
- Multi-arm without `[else …]` → empty sequence `` (not an error); an err
 scrutinee → that err (above).
- Multi-arm **under `[of …]`** without `[else …]` → raises
 `cx-err:CXER0100` (NO_MATCH class). See "The `[of …]` clause" below.
- Single-arm form → raises `cx-err:CXER0100` (unchanged); an err at the
 missed step → that err (above).

#### The `[of …]` clause — matching a schema-closed set — RULED: EN-1

```
[?match value [of TypeName]
 [case PATTERN EXPR]…
]
```

`[of TypeName]` declares that the scrutinee **ranges over a
schema-closed set** — the named type, resolved through the schema in
scope (§5.4). It is the scrutinee-position counterpart of the
pattern-position `[:TypeName …]` type guard: one schema-scope
resolution, defined once, consumed from two positions.

The clause **consumes** schema; it declares nothing. Schema remains the
one closed-set mechanism, and `[of]` is what lets the *program* layer
read that declaration at the point where a closed set is actually
eliminated.

**Placement (normative).** `[of …]` is admitted by the MULTI-ARM form
only, at most once, and only with a scrutinee present. `[of]` with no
scrutinee (the searched-CASE mode) is a parse error — there is nothing
to type. `[of]` with no arms is a parse error — it would declare a type
and eliminate nothing. The single-arm 2-arg form takes no `[of]`;
validate-then-destructure is one composition away. Grammar: [136] /
[136a].

**Membership is checked at each execution (normative).** Before
dispatch, the scrutinee is validated against the resolved type through
the ONE validator (`schema.md` §10 semantics — `S007` for an enum
violation, `S005` for a kind mismatch). A value outside the set raises
`cx-err:CXER0100` carrying the S-code and the offending value in
canonical spelling:

```
[?match] [of status]: S007: value :gone not in [enum :ok :err :pending]
```

This is what makes the exhaustiveness report below **sound** rather than
advisory: no out-of-set value can thread the covered arms.

**Err capture precedes `[of]` (normative).** The §9.2-exempt scrutinee
boundary above wins: an `[err …]` scrutinee bypasses the membership
test and dispatches to the arms as it otherwise would, so `[?match]`
stays the unified recovery point (§9.3). `[case [err …]]` arms are
never *required* for coverage; they are extra.

**Fall-through refuses (normative).** A multi-arm `[of]` match with no
`[else …]` that no arm claims raises the NO_MATCH-class refusal rather
than yielding the empty sequence. A match that declares its scrutinee
closed and then claims nothing has a gap, and under a declared-closed
posture a gap is loud. `[else …]` is the author's opt-out, written when
they mean it. **The plain multi-arm form's empty-sequence fall-through
is unchanged.**

**Exhaustiveness is reported by `cx lint`** — missing members by name,
and arm literals outside the declared set as unreachable. See
`cli.md` §3.5.

```cx
[?cx schema=./types.cxs]

[?match $s [of status]
 [case :ok      'done']
 [case :err     'failed']
 [case :pending 'waiting']]
```

Drop the `:pending` arm and `cx lint` reports the missing member **by
name**; misspell one (`[case :not-fuond …]`) and it reports the arm as
unreachable — the class that used to fail silently, since a misspelled
atom simply never matched.

`[of]` does not change `[?match]`'s §6.5.0 purity classification: the
membership test is a pure function of a load-resolved, hash-pinned
schema.

**Pattern kinds** (the **uniform** pattern grammar — full Applicability
Matrix in §5.2). Every kind below is admitted in a `[case …]` arm **and**
in the single-arm form's pattern slot; the `[case …]` spelling is shown:
- Element pattern: `[case [user $u] …]`; attr match `[case [err code=X] …]`
  (plain equality, §5.2 rule 9) or `[case [err @code>0] …]` (predicate, rule 6);
  attr value-capture `[case [err @code=$c] …]` (rule 10)
- Scalar literal: `[case 200 …]`, `[case 'ok' …]`, `[case true …]`
  (type-strict, §5.2 rule 8)
- Map literal `[case {a: 1} …]` and map capture `[case {role: $r} …]` (rule 11)
- Sequence `[case (1, 2, 3) …]` (closed) and spread `[case (1, *$rest) …]` (rule 12)
- Array `[case [1, $x, 3] …]` and array spread `[case [1, *$rest] …]` (rule 13)
- Wildcard `_`: matches any value, binds nothing
- Bind-only `$x`: captures value, no shape test
- Type-kind test `[case $n::int …]` / `[case _::float …]` (rule 14)
- CXPath: `[case //prose …]` (type-test)

**Guard on `[case …]`:** the `[where GUARD]` clause uses the same
clause-head as `[?for]` — one guard keyword across all constructs.

```cx
# multi-shape dispatch
[?match $node
 [case [prose $p] [p $p]]
 [case [code $c] [pre $c]]]

# scalar dispatch
[?match $status
 [case 200 :ok]
 [case 404 :not-found]
 [else :err]]

# guarded case
[?match $user
 [case [user $u] [where [>= $u@age 18]] :adult]
 [case [user $u] :minor]]

# predicate-only (SQL Searched-CASE)
[?match
 [when [> $x 100] :big]
 [when [> $x 50] :medium]
 [else :small]]
```

**The cond form (RULED: GAPS-1, #1810 item 15).** A chain of conditions with no
scrutinee is the **subject-less** `[?match]` of `[when …]` arms above: the
arms are tried in order, the first whose condition is truthy (EBV) answers,
and `[else …]` answers when none is — the one spelling of `cond` /
`if … elif … else`; a decorative subject is not needed
(`program-gap-165-subject-less-match-is-a-cond`).

**Errors:**
- `cx-err:CXER0100` — malformed pattern at parse.
- `cx-err:CXER0100` (NO_MATCH) — single-arm form on miss.
- `cx-err:CXER0103` — a `//path` type-test with a multi-valued operand,
  in a `[case …]` arm or in the single-arm pattern slot.

### §8.3 `[?for]` — comprehension

Specified in §7.

### §8.4 `[?if]` — conditional

```
[?if cond [then thenExpr] [else elseExpr]?]
```

Evaluates `cond` to a boolean (per [`cxdm.md` §6](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) EBV).
On truthy, yields `thenExpr`. On falsy, yields `elseExpr` if present,
otherwise yields the empty sequence.

An `[err]` condition is never EBV-coerced: it short-circuits the
conditional and is its result, per §9.2 implicit operand propagation
(an err element would otherwise read truthy — a present element always
does). To
*branch on* an err instead of propagating it, dispatch with `[?match]`
(whose scrutinee slot is the §9.2-exempt boundary, §8.2) or recover
with `[?else]` / `[?fallback]`.

**Errors:** `cx-err:CXER0100` for non-coercible `cond`;
`cx-err:CXER0001` for a body child (after `cond`) that is not a
`[then …]` / `[else …]` clause. The body is **fail-closed**: a bare
positional branch expression (`[?if C 'a' 'b']`) and a typo'd clause
name (`[?if C [thn 'a']]`) are each rejected loudly, naming the
offending child — never a silent `()` (which would be
indistinguishable from a legitimate falsy-with-no-else outcome).
This mirrors `[?let]`'s rejection of a malformed binding clause.

**A branch is one form.** `[then …]` and `[else …]` each hold exactly one
expression, as a `[case]` arm and a `[?let]` body do: a branch clause
with two or more forms (`[?if C [then 1] [else 2 3]]`) is refused at
parse, `cx-err:CXER0100`, naming `[?do]` — in an expression language a
non-final pure form is dead code, and `[?do]` sequences effects
(`[then [?do A B]]`); `cx lint` refuses it the same way, since it parses
the same program (GAPS-1, cx-private#1813 §14;
`program-gap-letter-024-then-else-one-form`,
`program-gap-letter-024b-then-two-forms-refused`,
`program-gap-letter-024c-one-form-and-do-still-run`).

### §8.5 `[?let]` — local binding

```
[?let [= $x expr] body]
```

Evaluates `expr`, binds `$x`, evaluates `body` in the extended scope. An
`[err]` bound to a name that no later binding and no part of `body` reads is
the `[?let]`'s answer — the first such binding in order — so a failed effect
bound for sequencing is never dropped. A name a later binding or the body
names anywhere is read, whichever branch runs: `[?let [= $e ERR] [= $n 3]
[?if [= $n 3] [then 1] [else $e]]]` is `1`, and an err the body reads is a
value it may use or not *(RULED: GAPS-1, 1537-a; #1819 §10,
`program-gap-210-let-bound-err-is-a-value`)*.
Multiple bindings can be chained or sequenced in one `[?let]`:

```cx
[?let [= $a 1] [= $b 2] [+ $a $b]]
```

A binding clause may destructure: `[= PATTERN EXPR]`, PATTERN a
**`MatchPattern`** opening `[` / `(` / `{` (grammar [140a]), matches EXPR's
value as the single-arm `[?match]` does and binds its captures for the later
clauses and the body — `[?let [= [$c, $d] [5, 6]] [+ $c $d]]` is `11`; a value
the pattern does not take apart is the loud NO_MATCH refusal
(`cx-err:CXER0100`), never a silent or partial binding. A `[= …]` in the LAST
position stays the body (an equality, `[?let [= $x (1, 2)] [= (1, 2) $x]]` is
`true`) *(RULED: LETD-1, GAPS-1, #1810 §6;
`program-gap-156d-let-destructuring-binding`,
`program-gap-156e-let-destructuring-miss-refuses`,
`program-gap-156f-let-equality-body-unchanged`)*.

### §8.6 `[?fn]` — anonymous function

```
[?fn ($x $y …) body]
```

Yields a function value capturing the surrounding lexical scope.
The parameter list is the leading `(…)` paren group; the body is the
trailing positional ProgramExpr. Invoked via `[$fn args]` — the only
general function-call surface (§6.3); there is no paren-call carrier
(`name(args)` is reserved for XPath built-ins in predicate bodies).

**Parameter shapes are §12.2.4's, unchanged.** `[?fn]`'s parameter list
admits the same three shapes as `[?def]`'s — positional, named-with-default,
and rest `*$name` — with the same `::T` annotations (§12.2.5). One parameter
model governs both definition forms; §12.2.4 is the normative statement and
`[?fn]` does not narrow it.

**Function values are not data-serializable.** A function value
captures lexical scope and has no faithful data round-trip, so reaching any
data-serialization boundary with one — the program result, a format
conversion (`--json`/`--xml`/…), or `[cast … data]` — raises
`cx-err:CXER0291` (E_FN_NOT_SERIALIZABLE). Function values remain
first-class *within* code (bound, passed, applied — §6.3b); only their
projection to data is rejected. (Serializing functions as a
reference/closure representation is deferred; the boundary error is the
current posture.)

The diagnostic **names the fix**, because with callables commonly stored
in maps and sequences this boundary is reached by a program that meant to
return a result: apply the callable and return its **result**
(`[$f args]`), not the callable itself.

### §8.7 `[?def]` — module-level function

```
[?def name scope=public [returns T] (params) body]
```

**Superseded by §12.** `[?def]` is now a module-top-level directive declaring a
named, **module-scoped** function with **no closure capture**. The
full surface — parameter shapes (positional, named-with-default,
positional-with-default, rest `*$name`), visibility
(`scope=public|platform|private`, private default; §12.6), purity barewords
(`pure`/`impure`), the `memo` bareword, type clauses (`[returns T]`, `[throws T]`),
`$`-prefixed param names, `$name` body references, order-independent
declaration, and the no-overloading rule — is normatively specified
in [§12.2](#122-def-module-level-functions). For inline /
closure-capturing functions, use `[?fn]` (§8.6).

### §8.8 *(retired — `[?try]` / `[catch]`)*

**Tombstone.** `[?try expr [catch $err handler]]` is **removed** (not deprecated).
It was a redundant second way to do `[?match]`'s job once every catchable failure
is an `[err]` value (§9.2 / §9.3). Handling unifies on `[?match]` (dispatch),
`[?else]` (§8.13) / `[?fallback]` (§10.2.4) (recover), `[?with-error-hook]` (§9.6,
observe), and `!` (panic). `[?try …]` / `[catch …]` are not in the directive
registry (§4.1); a `[?try …]` head raises `cx-err:CXER0100` (unknown directive).
The names are never reused. See §9.3 for the unified model.

### §8.9 `[?pipe]` — pipeline

```
[?pipe seed STAGE …]
```

Threads `seed` through each `STAGE` left-to-right: `seed → STAGE₁(seed) →
STAGE₂(…) → …`. The pipe is **prefix-only**; there is no infix `|` and no
`[through]` wrapper (both retired — see the tombstones below). The canonical and
only surface is `[?pipe …]`; every form is `[head …]`.

**Stages are bare transforms.** A bare stage is a transform applied to the
threaded value; `[?pipe 5 add1 add1]` → `7`. No ceremony keyword wraps it.

#### §8.9.1 Stage invocation (normative)

A stage is an expression the threaded value is supplied to, by this rule:

- **hole-form** — if the stage call contains a partial-application hole `_`
  (`[$f _ 3]`), the value fills it. A pipe threads **exactly one** value, so a
  stage may carry **at most one `_`**; **two or more holes in a pipe stage →
  `cx-err:CXER0100`** (a stage is not a multi-arg partial — the pipe has only one
  value to place). `[$f _ _ 3]` is a binary partial: valid as a *value*, not as a
  *pipe stage*.
- **no-hole form** — a bare name / `$ref` / hole-less `[$call]` receives the value
  **appended as the final positional argument** (`add1` ≡ `[$add1 _]`).
- **non-callable stage** — a literal, data element, map, sequence, or any
  non-function value in stage position is **`cx-err:CXER0100`** (a pipe stage must
  be callable); it does **not** silently pass the value through or replace it.
  Arity mismatch / unknown named arg after the value is supplied →
  `cx-err:CXER0100` (the callee's own arity error), which on an ordinary stage
  propagates (railway) and on a `[tap]` is discarded (§8.9.2).

#### §8.9.2 Named clauses — `[tap]`

Inside `[?pipe]` a small closed set of
reserved clause heads names a pipe-verb; everything else bare is a transform (the
same mechanism as `case`/`when`/`else` in `[?match]`). The vocabulary is
**`{ tap }`**:

- **`[tap f]`** — applies `f` to the current value (same invocation rule as a
  transform, §8.9.1) for its **side effect**; the value **passes through
  unchanged** and `f`'s return is discarded. **Error scope (the discriminator is
  the error code, not how it was raised):** a tap **propagates** an `[err]` iff
  its code ∈ **{`CXER0001` (`CX_PANIC` panic), `CXER0260` (cancellation)}**, and
  **discards** every other `[err]` value (data flow unaffected). In all cases the
  **error-hook still observes** the `[err]` at raise (§9.6) — nothing is silently
  lost, only the *data flow* is unaffected. So a capability denial `CXER0271`
  inside a tap is *discarded for flow but observed*. A function literally named
  `tap` is still reachable as `$tap`/`[$tap]`; only the bracketed `[tap …]` is the
  clause.

```cx
[?pipe $order
  validate
  [tap [$log:info "validated" {id: $_@id}]]   # $_ = the value; logs its id, order flows on
  charge-card
  ship]
```

#### §8.9.3 Railway short-circuit (normative)

If any stage yields `[err …]`, the
remaining stages are skipped — **taps included** — and the `[err]` is the result
(consistent with §9.2). This is `flat-map` on the **failure** channel. The
short-circuit is on **`[err]` ONLY, NOT on absence**: an empty result flows to the
next stage (which may legitimately compute over it — `[$count]` of empty `()` =
`0`). An author wanting *absence* to short-circuit uses `cx-stdlib/fp`'s
`flat-map` or `[?else]` mid-pipe. Keeping `[?pipe]` a single-channel (failure)
railway preserves the four-channel separation (§9.1.2). **Recovery lives OUTSIDE
the pipe** (`[?fallback]` / `[?match]` consume its result; `[?with-error-hook]`
observes raised errors) — the pipe itself only goes forward.

**Tombstones (closed-set documentation; the names are never reused as pipe
surface):**
- Infix `|` is **retired** — it was parse-time sugar for `[?pipe]` (a strict
  subset, through-chain only) with no CX⇄XML image; `5 | f | g` is now a parse
  error. Use `[?pipe 5 f g]`.
- The `[through F]` clause keyword is **dropped** — a bare stage is the transform;
  `[through F]` is replaced by bare `F`.

### §8.10 `[?modify]` — pure-functional update

```
[?modify doc focus action+]
```

Locates nodes in `doc` using CXPath `focus`, applies `action(s)` to each
matched node, and returns a new document. Original `doc` is unchanged
(structural sharing). Grammar: `grammar.ebnf` [141]–[148e]. It is
**pure-flow** (§6.5.0): a `pure` def may `[?modify]` a value, and the purity
of a `[using FN]` closure is that closure's own (`program-purity-modify-in-pure-def`;
cx-private#1666, RULED: STREAM-1).

**Focus:** any `PathExpr` ([130]). Selects a sequence; action applies to
every matched node. Zero matches → returns `doc` unchanged (not an error).

**Action vocabulary** — each action is a clause-child `[name operands…]`:

| Clause | Form | Effect |
|---|---|---|
| `[set VAL]` | replace value | attribute path: replaces attr; element path: replaces body |
| `[delete]` | — | removes matched node / attribute |
| `[using FN]` | lambda | `FN` receives matched node; return value (any kind, including kind-shift — see below) replaces node |
| `[rename NAME]` | bare name | renames element; keeps attrs + body |
| `[set-attr NAME VAL]` | name + expr | adds / overwrites attribute |
| `[delete-attr NAME]` | bare name | removes attribute |
| `[append VAL]` | expr | adds child at end of body |
| `[prepend VAL]` | expr | adds child at start of body |
| `[insert-before VAL]` | expr | new sibling before matched node |
| `[insert-after VAL]` | expr | new sibling after matched node |
| `[replace VAL]` | expr | replaces entire matched node |

Multiple actions on one `[?modify]` apply left-to-right to each
matched node.

`[using FN]` accepts a `[?fn]` lambda:
```cx
[?modify $doc //price [using [?fn ($p) [* $p 1.1]]]]
```

**`[using …]` return-kind — kind-shift allowed**:

The `[using FN]` lambda may return a value of any kind; the returned
value replaces the focus in the modified tree. The result tree's
shape at the modified locus follows the returned kind, regardless of
the focus kind.

```cx
# Element focus, element return — focus replaced by new element.
[?modify $doc //price [using [?fn ($p) [price-tag [cast $p :int]]]]]

# Element focus, string return — focus replaced by the string verbatim.
[?modify $doc //price [using [?fn ($p) [$concat "$" [$to-string $p]]]]]
# Input: [doc [price 100] [price 200]]
# Output: [doc "$100" "$200"]
```

The "render element to string in place" use case is legitimate and
intended. `[using …]` is the general transform action; restricting its
return-kind would throw away its most common use cases (project,
summarize, render). Caller surprise / downstream-selector confusion is
real but documented; a future LSP advisory MAY warn when a kind-shifting
`[using …]` result feeds a downstream CXPath that assumed the focus
kind.

`CXER0104` is **not** raised on legitimate kind-shift. It is retained
for `[using …]` evaluators that fail to produce a value
(non-terminating function, malformed return).

**Pipeline composition** (multi-step updates, §6.4):
```cx
[?pipe $doc
  [?modify //user/@status [set "active"]]
  [?modify //user[= $_@banned true] [delete]]]
```

**Errors:**
- `cx-err:CXER0100` — malformed focus path at parse.
- `cx-err:CXER0104` — `[using …]` evaluator failed to produce a value
 (non-terminating function, runtime trap inside the using body). NOT
 raised on legitimate kind-shift .
- `cx-err:CXER0100` — `[set-attr …]` / `[delete-attr …]` targeting an
 attribute-step path (static error).

### §8.10.5 `[?map]` — sequential / parallel map

```
[?map xs [using fn]] ; sequential
[?map xs [using fn] [par]] ; parallel, unordered (default)
[?map xs [using fn] [par] [ordered]] ; parallel, source-order preserved
```

Applies `fn` to each item in `xs`, returning a sequence of results.

**Children:**
- Positional 1: source sequence `xs` (a `ProgramExpr` evaluating to a sequence).
- `[using fn]` (required): closure value — a unary `[?fn ($x) …]` whose
 body produces the mapped result.
- `[par]` (optional bareword clause): enables parallel evaluation.
- `[ordered]` (optional bareword clause): **tombstoned no-op** (stream-5
 ruling L105) — `[par]` preserves source order ALWAYS. Still **MUST** be
 paired with `[par]` (`program-map-004`); raises `cx-err:CXER0100` at parse time when used
 alone.

**Output order:**

| Form | Order |
|---|---|
| `[?map xs [using fn]]` | source order (sequential — there's only one order) |
| `[?map xs [using fn] [par]]` | source order (parallel evaluation; results reassemble by input index — §6.5.1 `pure ⇒ deterministic`, L105) |
| `[?map xs [using fn] [par] [ordered]]` | source order (identical to bare `[par]` — `[ordered]` is a tombstoned no-op) |

**`[using …]` closure contract:**
- Pure: no observable side effects on shared state (state-bearing resilience directives like `[?circuit-breaker]` per §10.2.7 are an exception — they explicitly share state across `[?map [par]]` invocations by design).
- Total: terminates on every input (a non-terminating `[using …]` body hangs the eval).

**Errors:**

| Code | When |
|---|---|
| `cx-err:CXER0106` | `[using …]` clause missing, or its value is not a **callable value** (§6.3b — any of the five kinds is accepted). The symbolic name stays `E_USING_NOT_CLOSURE`: the name mapping is append-only, and the condition was never narrower than callability |
| `cx-err:CXER0100` | `[ordered]` clause without `[par]` |
| `cx-err:CXER0100` | positional source missing |

**Visualization (§10.1.2):** sequential form renders as a single chained arrow `xs → fn → out`; `[par]` form renders as parallel branches with merge node (source-order reassembly is implicit — L105); a redundant `[ordered]` annotation still renders its order-preservation-buffer node (the diagram draws the source as written).

**Bounded concurrency (#94):** `[par]` owns its width — `[par]` runs a bounded pool of `ncpu` workers by default, `[par N]` caps it at `N` (N ≥ 1), `[par max]` at `ncpu`. An `N < 1` / non-integer / non-`max` token is a parse error (`cx-err:CXER0100`); an explicit `N > 64×ncpu` is the fail-loud sanity cap (`cx-err:CXER0153`), never silently clamped. (`[?bulkhead]` is no longer the concurrency-bounding mechanism — it is demoted to an experimental resilience primitive; the old `CXLS005` "wrap in bulkhead" hint is retired.)

### §8.10.6 `[?reduce]` — sequential / parallel reduce

```
[?reduce xs [using fn] [init z]] ; sequential left-fold
[?reduce xs [using fn] [init z] [par]] ; parallel reduce (associative)
```

Folds `xs` into a single value by repeatedly applying the binary `fn` starting from `z`.

**Children:**
- Positional 1: source sequence `xs`.
- `[using fn]` (required): closure value — a binary `[?fn ($acc $x) …]` whose body produces the next accumulator.
- `[init z]` (required): initial accumulator value `z`.
- `[par]` (optional bareword clause): enables parallel evaluation.
 **MUST NOT** be paired with `[ordered]` (`program-reduce-003`) (reduce output is a single
 value; ordering is unobservable when `fn` is associative).

**Evaluation order:**

| Form | Visit order |
|---|---|
| `[?reduce xs [using fn] [init z]]` | strict left-fold: `fn(fn(fn(z, x₁), x₂), x₃) …` |
| `[?reduce xs [using fn] [init z] [par]]` | any associative parenthesization — runtime is free to tree-split; result is uniquely determined by associativity contract |

**Errors are values (§9.1).** The fold answers the **first err it meets**, as a
direct call given an err does (§9.2): an err item is not handed to `fn` — the
fold answers it; an err accumulator (an err `z`, or an err `fn` answered) is not
handed to the next step — the fold answers it. This holds for every callable
form of `fn` (a `[?def]` value, a `[?fn]`, a partial, an operator value), for
the head call `[$reduce xs fn z]`, and under `[par]` (an err item answers before
any chunk runs; a chunk whose step answers an err stops there, and the first
such err in chunk order is the answer). (GAPS-1; case program-reduce-004,
gap-111; program-reduce-005)

**`[using …]` contract:**
- **Sequential** (no `[par]`): `fn` may be non-associative; left-fold semantics guaranteed.
- **Parallel** (`[par]`): `fn` **MUST** be associative — `fn(fn(a, b), c) == fn(a, fn(b, c))` for all `a, b, c`. `z` **MUST** be the identity for `fn` (e.g. `0` for `+`, `1` for `*`, `''` for string concat). Violations produce undefined results, not a runtime error.

**Errors:**

| Code | When |
|---|---|
| `cx-err:CXER0106` | `[using …]` or `[init …]` clause missing; the `[using …]` value is not a **callable value** (§6.3b) (E_USING_NOT_CLOSURE — name retained, condition is callability) |
| `cx-err:CXER0100` | `[ordered]` clause present (`[ordered]` is meaningless on reduce — output is a single value) |
| `cx-err:CXER0100` | positional source missing |

**Visualization (§10.1.2):** sequential form renders as a chained `($acc, $x) → acc'` box sequence; `[par]` form renders as a tree-split reduction with pairwise combine nodes.

**Bounded concurrency (#94):** `[par]` owns its width — `[par]` chunks into `ncpu` workers by default, `[par N]` into `N` (N ≥ 1), `[par max]` into `ncpu`. An `N < 1` / non-integer / non-`max` token is a parse error (`cx-err:CXER0100`); an explicit `N > 64×ncpu` is the fail-loud sanity cap (`cx-err:CXER0153`), never silently clamped. (`[?bulkhead]` is no longer the concurrency-bounding mechanism — it is demoted to an experimental resilience primitive; the old `CXLS005` "wrap in bulkhead" hint is retired.)

### §8.10.7 `[?with-open]` — scoped-resource RAII

```
[?with-open (expr) $binding body+] ; single binding
[?with-open (e1) $a (e2) $b body+] ; multi-binding (sequential)
```

Binds an opened resource to a name for the extent of `body` and
**guarantees** the resource is `close`d when the body's scope exits —
on normal return **and** on error-unwind. This is the CX surface for
the RAII / `with` / `defer close` / try-with-resources pattern. The
canonical consumers are `cx-stdlib/io` handles, locks, and tempfiles
(`stdlib_io.md` §3.4 / §3.6) — an `open`, `open-with-opts` or `temp-file` handle
closes as `io-close` does, a temp file removed with it (`io-119`) *(RULED:
STREAM-1; cx-core-code#62)*. Grammar:
`grammar.ebnf` `ProgramWithOpen`.

**Slots:**
- `(expr)` (required): a `ProgramExpr` evaluating to a **resource value** — any value carrying the closeable contract (see below). Evaluated **once**, eagerly, before the body.
- `$binding` (required): a `ProgramBinding` naming the resource for the lexical extent of the body; out of scope after the directive.
- `body+` (required): one or more `ProgramExpr`s evaluated in order; the **last** expression's value is the directive's result. An empty body raises `cx-err:CXER0100` at parse.

**Closeable contract:** a value is `[?with-open]`-able
**iff it carries a runtime-recognized close capability** — a nominal
close-contract marker on the handle element (an `on-close=`
attribute the runtime records when the handle is created).
`[?with-open]` invokes **that** registered contract on scope exit; it
does **not** call `io/close` (or any module's `close`) by name. The
contract is therefore **module-agnostic** — the directive has no
dependency on `cx-stdlib/io` or any other module. The current
implementers are `cx-stdlib/io` handles / locks / tempfiles
(`stdlib_io.md` §3.4 / §3.6),
`cx-stdlib/process` handles
(`stdlib_process.md` §2.2,, via
`process/close`), `cx-platform/store` handles
(`stdlib_store.md` §3.8, via `store/close`), and the core
**`[?async]` future and `[?worker]` handles** (§10.5.7.1) whose registered close
contract **cancels-and-joins** the task — so structured concurrency is RAII over
these handles. Each is closed by its *own* registered contract, all scoped
uniformly by this one directive. A value carrying no registered close contract is
not `[?with-open]`-able; binding one raises `cx-err:CXER0108`
(E_NOT_CLOSEABLE).

**Multi-binding** chains `(expr) $binding` pairs left-to-right; each
opener may reference an earlier binding. It is exactly nested
single-binding `[?with-open]`s, sugared flat — opens are left-to-right,
closes are **LIFO**. There is no parallel-open form.

```cx
[?with-open [$io:open "/var/log/app.log" "r"] $f
 [?for [in $line [$io:line-iter $f]]
 [where [$strings:contains $line "ERROR"]]
 [yield [$json:parse $line]]]]
```

**Guaranteed close:** when the body's scope exits — for
any reason — every binding that opened successfully has its `close`
invoked exactly once, **innermost-first (LIFO)**:

- **Normal completion** — `close` runs after the last body expression, before the result is returned.
- **Error unwind** — when the body raises (`?`-propagated `[err …]`, `!` panic, or any directive raising), every successfully-opened binding closes LIFO, then the in-flight error continues to propagate **unchanged**. `[?with-open]` neither catches nor rewraps it — pair with `[?match]`/`[?else]`/`[?fallback]` to recover.
- If `(expr)` itself raises (open fails), no binding exists for that position; any **earlier** successfully-opened bindings in a multi-binding form still close LIFO before the open-failure error propagates.

**Lifetime, not value:** `$binding` names the resource
value as returned by `(expr)` — an opaque handle. `[?with-open]` does
not copy, wrap, or mutate it; the body uses it exactly as a `[?let]`
binding. The only behavior over `[?let]` is the guaranteed-`close`-on-exit
edge. A body may `[?modify]` documents *read through* the handle freely
(§8.10); the handle itself is not a `[?modify]` target, and a produced
document outlives the scope as an ordinary value.

**Iterator interaction:** an `io` lazy iterator
(`line-iter` / `glob-iter`, ) closes its backing handle when
**exhausted**; `[?with-open]` is the **orthogonal** guarantee that the
handle closes on **scope exit** regardless of exhaustion. The common
iterate-to-EOF case thus has two close attempts — `close` is
**idempotent** (closing an already-closed handle is a no-op; it does
**not** raise `CXER3409`, which is for *operations* on a closed handle).
`[?with-open]` is precisely what covers the cases the iterator does not:
an early `[where …]` short-circuit, a `[take …]` prefix, or an error before
EOF leaves the iterator un-exhausted. Programs SHOULD wrap any handle
feeding a lazy iterator in `[?with-open]` rather than rely on exhaustion.

**`close`-failure surfacing:** if a binding's `close`
itself raises during scope exit, it is **never silently swallowed** — on
normal completion the `close` error becomes the directive's result error;
on error-unwind the in-flight body error takes priority and the `close`
error is attached as a `cause=` attribute (when none is set) or dropped to a
diagnostic (a `close` failure must never *mask* the original failure).
Remaining outer bindings still close LIFO.

**Errors:**
- `cx-err:CXER0100` — empty body, missing `(expr)` / `$binding`, or malformed binding at parse.
- `cx-err:CXER0108` — `(expr)` evaluates to a value carrying no registered close contract (not closeable; E_NOT_CLOSEABLE).
- Any error raised by `(expr)` (the open) or by `close` propagates through the standard §9.2 cascade; `[?with-open]` introduces no new `CXER` code of its own.

### §8.10.8 `[?with-scope]` — dynamic-scoped context

```
[?with-scope {fields-map} body+]
```

Establishes a **dynamic-scoped context** — a fields map — for the
dynamic extent of `body`, and **guarantees** the prior context is
restored when the body's scope exits — on normal return **and** on
error-unwind. It is the CX surface for thread-local / dynamic-variable
contextual data (the MDC / `contextvars` / `tracing`-span pattern).
The canonical consumer is `cx-stdlib/log`, which reads the active
context and auto-attaches its fields to every log event emitted inside
the extent (`stdlib_log.md` §2.3 / §3.3).
Grammar: `grammar.ebnf` `ProgramWithScope`. It is the **sibling**
of `[?with-open]` (§8.10.7): both are block-scoping directives with a
guaranteed exit edge — `[?with-open]` restores by `close`-ing a
resource, `[?with-scope]` restores by popping a dynamic context.

**Children:**
- `{fields-map}` (required, positional 1): a `ProgramExpr` evaluating to a **map** of context fields. Evaluated **once**, eagerly, before the body. A non-map raises `cx-err:CXER0109` (E_SCOPE_NOT_MAP) at evaluation.
- `body+` (required, trailing positional): one or more `ProgramExpr`s evaluated in order; the **last** expression's value is the directive's result. An empty body raises `cx-err:CXER0100` at parse.

```cx
[?with-scope {request-id: "abc123" user-id: 42}
 [$log:info "processing started"] # carries request-id + user-id
 [?http-client target=$url method="get"]
 [$log:info "processing done"]] # same fields, no re-passing
```

**Dynamic extent, not lexical:** the active context is
visible to **every** evaluation during the body's dynamic extent —
including transitively inside functions *called* from the body, not
merely text lexically inside the block. A `log/info` deep in a called
helper sees the context without the fields being threaded through that
helper's signature. The context stack is **thread/coroutine-local**:
a scope established on one thread is not *shared* (live-aliased) with
another. A `[?worker]` / `[?async]` body **inherits a snapshot of the
spawning thread's active context taken at spawn time** (in-process
capture-at-spawn): the child starts with a *copy* of the parent's
active context and is **isolated** thereafter — a `[?with-scope]` push
or context mutation in the child does not affect the parent, and vice
versa. Pass `inherit-context=false` on `[?async]` / `[?worker]`
(§10.5.1 / §10.4.6) to start the spawned body with an **empty**
context. Capture-at-spawn is **in-process only** — it does not
propagate context across a *process* boundary (the Service-tier
distributed case, deferred .

**Nesting and merge:** `[?with-scope]` blocks nest. On
entry the directive's `{fields-map}` is **merged over** the active
context — `merge(outer, inner)` with the inner map winning for shared
keys. Merge is shallow (key-level). On scope exit the *outer* context
is restored exactly; the inner overrides do not leak out.

**Restore on every scope exit:** when the body's scope
exits — for any reason — the context pushed by this directive is popped
and the prior context restored, exactly once:

- **Normal completion** — restored after the last body expression, before the result is returned.
- **Error unwind** — when the body raises (`?`-propagated `[err …]`, `!` panic, or any directive raising), the context is restored as the stack unwinds past this directive's frame, then the in-flight error continues to propagate **unchanged**. `[?with-scope]` neither catches nor rewraps it — pair with `[?match]`/`[?else]`/`[?fallback]` to recover.

**Logging-agnostic:** `[?with-scope]` knows nothing about
logging; it establishes a dynamic context that whatever reads the active
context consumes. `cx-stdlib/log` is the current reader — at emit time
each `log/*` call merges the active context **under** its own `fields=` attribute
(call-site fields win for shared keys). The `log/current-scope` *function*
(a `[?def]`, not a directive) returns the active context for diagnostics.

**Errors:**
- `cx-err:CXER0100` — empty body or missing `{fields-map}` at parse.
- `cx-err:CXER0109` — `{fields-map}` does not evaluate to a map (E_SCOPE_NOT_MAP).
- `[?with-scope]` introduces no new `CXER` code of its own.

### §8.11 Integration directives (§10)

The integration-capability directives — `[?retry]`, `[?timeout]`,
`[?circuit-breaker]`, `[?fallback]`, `[?rate-limit]`, `[?bulkhead]`
(§10.2); `[?http-service]`, `[?http-client]` (§10.3); `[?worker]`,
`[?channel]`, `[?send]`, `[?receive]`, `[?try-send]`,
`[?try-receive]`, `[?close]`, `[?select]` (§10.4); `[?async]`,
`[?await]`, `[?await-all]`, `[?await-any]`, `[?await-race]`,
`[?cancel]`, `[?check-cancel]` (§10.5) — are normatively specified
in §10. This section's reference is for completeness only.

### §8.12 `[?str]` — compile-time string interpolation

```
[?str "Hello {$name}, you have {$user/unread-count} unread"]
```

`[?str]` is the **compile-time** string-interpolation directive: it
takes a single string literal and produces a `string` by substituting
each `{…}` **interpolation hole** with the rendered value of the
expression inside it. It is the scope-aware companion to
the runtime `cx-stdlib/strings` `format` function — `[?str]` resolves
`$`-bindings in the **enclosing lexical environment** at evaluation
time and is type-checked against them, whereas `format` substitutes a
template loaded at runtime (`spec/03-approved/stdlib/strings.md` §8).

**Hole body — any expression (#66).** What is admitted inside `{…}` is
**any program expression**: a bare `$binding`, a path navigation
(`$x/child`), a filtered query (`$x//y[@pred]`), arithmetic
(`{[+ $a $b]}`), or a call (`{[$strings:upper $name]}`). The hole is
re-parsed through the program parser and evaluated in the enclosing
scope; the *result* must be a scalar (see Rendering). (The earlier
binding-paths-only restriction is lifted — `[?str "up={[$strings:upper $name]}"]`
now works directly, no intermediate `[?let]` needed.) A hole is scanned to
its **matching** `}`: braces nest and quoted strings inside the hole are
skipped, so a hole may carry a map literal (`{[$count [$keys {a: 1, b: 2}]]}`)
or a string in either quote — including the template's own quote,
`[?str "outer {[?str "inner {$n}"]}"]` — and the template literal ends at the
first quote OUTSIDE a hole *(RULED: 1261-a, #1261; the former "no literal
`}` inside a hole" limit is lifted)*.
A hole holds exactly **one** expression: a second form is refused when the
program loads (`cx-err:CXER0100`) and `cx lint` reports it — Python's format
spec `{x:f}` is two forms, never the last one answered *(RULED: STREAM-1,
cx-private#1843 §8; case program-gap-308-str-hole-one-form)*. A call inside a
hole is a use of its import for `cx lint` CX-L015 and `cx imports` (#1843 §10).

**Rendering.** Each hole's value is rendered to text the same way a
scalar renders in canonical emit (`canonical.md`): a `string` is its
characters, an atom its name with no leading `:` — the one text `$string`, `$concat`, `[cast … :string]` and `strings:format` write for it (RULED: STREAM-1, cx-private#1843 §18; case program-gap-318-atom-one-text) — other scalars their canonical lexical form — a float its exponent-always image, `8.0e0`, as `$string` and `$concat` write it, never a second spelling (GAPS-1; case program-gap-257-str-hole-float-is-canonical, strings-one-float-text-gaps, gap-257). A hole whose
expression resolves to an `[err …]` answers that err itself, with its own `@code` and
`@message` — §9.2 ERR-PROP-1 holds in a hole as in every position a form consumes
(RULED: STREAM-1, cx-home/cx-core-code#155; case program-155-str-hole-err-propagates-as-itself).
A hole whose expression resolves to any other non-scalar (element / sequence / map) renders
its **compact canonical image** — the text `[$format:compact]` writes: `[?str 'items: {(1, 2)}']`
is `'items: (1, 2)'`, a map `{a: 1}` writes `{a: 1}`, an element `[p 'a']` writes `[p 'a']`
(cx-core-code#202, RULED: IDIOM-1; case program-core202-str-hole-renders-a-collection). A `$`-binding not in scope is the
ordinary unbound-binding error.

**Literal braces.** `{{` and `}}` denote literal `{` and `}` in the
template text. An unbalanced `{`/`}`, an empty hole `{}`, or a hole
body that fails to parse as an expression is a malformed directive
shape and raises `cx-err:CXER0100` (PARSE_ERROR) at parse time.

`[?str]` introduces no new `CXER` code of its own; it requires no
capability (it is pure — it reads only in-scope values and emits
text).

### §8.13 `[?else]` — value-or-default coalesce

```
[?else EXPR DEFAULT]
```

Yields `EXPR`'s value when it is a usable result, otherwise `DEFAULT`. This is the
genuine `getOrElse` / `unwrap_or` — the single extraction point that unifies the
**absence** and **failure** channels (§9.1.2) while preserving the `[invalid]` and
null-vs-missing distinctions.

**`DEFAULT` is lazy** — evaluated **only** when `EXPR` is `[err]` or absence. So
`[?else [risky] [expensive]]` never computes `[expensive]` on the happy path, and
`[?else 42 [/ 1 0]]` → `42` (the default's divide-by-zero is never evaluated).

**Truth table (normative).** `[?else]` is **NOT** EBV-coalescing — only the empty
sequence and `[err]` trigger the default:

| `EXPR` yields | `[?else EXPR DEFAULT]` |
|---|---|
| `[err …]` (failure) | → `DEFAULT` |
| `[err code=cx-err:CXER0136 …]` (`E_NO_CALLABLE` — a call head named nothing) | → **the `[err]` propagates** *(RULED: 1192-a, #1192)*. A misspelled or absent callable is a program defect, not a data condition; no default is a correct answer to it, and coalescing it made `[?else [$cx:attr …] '']` a working-looking program that returned `''` for every field. The same code class that a `[tap]` propagates (§8.9.2 — `CXER0001`, `CXER0260`) is the model. |
| a RESOURCE refusal — the iterator force budget (rule EV-BUDGET, `CXER0100` "force budget"), the armed evaluation budget (`CXER0273`), native stack exhaustion (`CXER0272`), cancellation (`CXER0260`, `CXER0221`) — raised or answered | → **the refusal propagates** *(RULED: GAPS-2, 1192-a's principle; #1819 §18, `program-gap-218b-else-lets-a-resource-refusal-through`)*. A resource ran out or the work was cancelled: that is no data condition, and no default is a correct answer to it — coalescing it turned the force budget into `-1` for a match at position 0. |
| empty node-set / empty sequence (absence) | → `DEFAULT` |
| `null` (a present null **value**) | → `null` (passes through) |
| **EBV-false present values: `false`, `0`, `''`, `[]`, `{}`** | → **the value (passes through)** |
| `[invalid …]` (reported problems) | → the `[invalid]` value (passes through) |
| a non-empty sequence / any other value | → the value (passes through) |

Conceptually `[?else]` is principled sugar over `[?match]` (§8.2): `[?match EXPR
[case [err$e] DEFAULT] [case <empty> DEFAULT] [case $v $v]]`, where `<empty>` is
the empty node-set / empty sequence **specifically**. Like `[?match]`'s
inline-scrutinee slot (§8.2), `EXPR` is a **§9.2-exempt boundary**: an `[err]`
from `EXPR` is *captured* as the value to coalesce, not auto-propagated.

```cx
# the buried divide-loop collapses to logic-first form
[?for [in $p pairs] [yield [?else [/ $p/a $p/b] 0]]]
```

`[?else]` introduces no new `CXER` code; it requires no capability.

### §8.14 `[?do]` — evaluate for effect (owner ruling 2026-07-21, #550)

```
[?do E …]
```

The blessed **evaluate-for-effect sequencing form** (resolves the #530
fail-loud gap). One-or-more expressions evaluate **in order**; their values
are **discarded** — except the first `[err …]` result, which **propagates
immediately** per §9.2 instead of vanishing in an unobserved dummy `[?let]`
binding (the pre-`[?do]` idiom `[= $_x EFFECT]` silently swallowed a failed
effect's evidence). A form whose value is a sequence or an array — a
comprehension's result — produced each of its items, so an `[err]` among them
is a result of that form and the first one propagates the same way
*(RULED: GAPS-2, GAPS-1; #1819 §9, `program-gap-209-do-keeps-yielded-err`,
`program-gap-209b-do-first-yielded-err-wins`)*. Success yields **`null`** — a present unit (§9.1.2.1 role
2b), never absence (absence would read as "nothing happened"; something
did).

```cx
[?do [$fabric:publish $f 'orders' $ev {}]
     [$fabric:ack $sub $seq]]        # a failed publish STOPS the sequence and
                                     # propagates; the ack never runs
```

`[?do]` is not a loop and carries no control flow beyond ordering; it
composes inside `[?loop]` bodies (§8.15) exactly as anywhere else. No new
`CXER` code; no capability (the body's effects carry their own gates).

### §8.15 `[?loop]` — condition-driven loop with explicit exits (owner ruling 2026-07-21, #550)

```
[?loop [= $x INIT]… BODY]
  [break V?]          ; exit — the loop's value is V (bare [break] → null)
  [continue V…?]      ; repeat — rebind the declared bindings positionally
```

THE condition-driven loop: **anonymous trampolined tail recursion** with
declared state. `[?for]` (§8.3) remains the data comprehension; `[?loop]`
covers unknown-trip-count, condition- and effect-driven iteration — the
territory that previously forced a named tail-recursive `[?def]` with
threaded params and marker returns. Semantics are exactly the tail call the
form desugars to: **no mutation** — `[continue V…]` rebinds the declared
loop bindings for the next pass (arity-checked: all of them positionally,
or a bare `[continue]` for unchanged state); the engine drives the passes
in O(1) native stack (the #60 trampoline's guarantee without its
boilerplate).

**All-explicit tail contract (normative).** Each pass's body value MUST be
a `[break …]` or `[continue …]` element (`program-loop-004`, `program-loop-001`) — `break`/`continue` are reserved
clause-heads in `[?loop]` body tail position (§3.5). Any other tail value
raises `cx-err:CXER0100` ("loop body must end in [break …] or
[continue …]"). The implicit exit of Clojure's `loop/recur` (any non-recur
value silently becomes the result) is **deliberately rejected**: a branch
that forgets its exit word is a diagnostic, never a silent wrong answer. A
`[break]` with multiple values yields them as a sequence. A comprehension
written in place as a `[break]` or `[continue]` value is ONE value — the
sequence (or array) it builds, whatever its length, as it is as a call
argument: `[continue 1 [?for [in $x $xs] [yield [* 2 $x]]]]` rebinds the
second loop binding to that sequence, and `[break [?for-array …]]` answers the
array *(RULED: GAPS-2, GAPS-1; #1819 §3,
`program-gap-203-comprehension-in-continue`,
`program-gap-203b-comprehension-in-break-is-one-value`)*. An `[err …]` tail
value propagates as itself — the §9.2 failure channel outranks the tail
contract. `[?while COND BODY]` is **not admitted** (a second, weaker form —
stateless by construction under immutable bindings — for zero new power;
the stateless world-observing pump is the zero-binding `[?loop]`).

```cx
[?loop [= $i 1] [= $acc 0]
  [?if [> $i 5] [then [break $acc]]
    [else [continue [+ $i 1] [+ $acc $i]]]]]      # ⇒ 15

[?loop [= $tries 50]                              # bounded drain
  [?if [<= $tries 0] [then [break [?element "err" [?attr "reason" "drain-budget"]]]]
    [else [?let [= $r [step-in $sock]]
      [?if [= $r 'pong'] [then [break [?element 'pong']]]
        [else [continue [- $tries 1]]]]]]]]
```

No new `CXER` code (`CXER0100` covers the contract violations); no
capability.

---

## §9. Errors

### §9.0 Posture — one conveyor belt

**Data posture (normative).** Errors, absence, and reported problems ride the
**same conveyor belt** as the data; you only stop the belt at the edges. The
happy path *is* the program — handling is a postfix mark (`?`/`!`), a
self-threading pipeline (`[?pipe]`, §8.9), a value-or-default coalesce (`[?else]`,
§8.13), or a boundary dispatch (`[?match]`, §8.2), and **never** a wrapper that
out-indents the logic it guards. Code signals "nothing here" via the **absence
channel** (the empty node-set / empty sequence, §9.1.2), never via a `null`
scalar; `null` is a present data value.

**Effect posture (normative; cross-ref `security.md` §1).** A computation's
*effect* is the set of capabilities it can exercise, **denied by default and
checked at every effect point** (`CXER0271`). "This performs no external effect"
is a property the runtime *enforces* (§6.5.1 effect totality, `security.md`
§1/§4), not a convention a library hopes you honor. Type / `[returns T]`
conformance, by contrast, is **advisory** (`--strict` only, §12.2.5).

### §9.1 Errors are values

Every error is a CX value. An `err` is **plain data**:
scalar fields are **attributes**, structured fields are **child
elements** (the *simplest adequate* form):

```cx
[err code='cx-err:CXERnnnn'
 message='human-readable description'
 at='L:C'?
 where='/path/to/site'?
 [cause [err …]]? # optional, for wrapped errors
 [errors [err …] …]? # optional, for multi-error collections
 <subsystem-specific scalar fields as attributes,
 structured fields as child elements>]
```

The `code` attribute is mandatory and MUST be in the `cx-err:CXERnnnn` (`program-err-035`)
namespace. This namespace requirement governs errors **raised** by
directives / built-ins. An `[err …]` value **constructed as ordinary
program data** (e.g. a test input, or a foreign error preserved verbatim in
a `cause` chain) MAY carry an application-defined `code`; such values are
data, not raised errors. `message` is mandatory. `where` is recommended
for debuggability. `cause` (a child element) is present when the error
wraps an underlying err. Reads follow the axis: `$err@code` /
`$err@message` (attributes), `$err/cause` / `$err/errors` (children).

An err the evaluator constructs carries `at='L:C'`, the position of the
form being evaluated in the program's text (RULED: 1545-a;
`program-err-020-at-names-the-refusing-form`,
`program-err-021-at-is-the-stdlib-verbs-call-site`, `program-err-022-at-is-matchable`,
`program-err-023-at-is-in-the-canonical-bytes`,
`program-err-024-at-inside-a-def-body-is-the-programs-position`,
`program-err-025-at-on-a-tail-call-in-a-def-body`). A refusal that is RAISED
rather than returned (an unbound reference, a def call's arity refusal, the `!`
postfix's panic) and turned into a value later — by `[?fallback]`, a `[?match]`
scrutinee, a `[?with-error-hook]` — carries the position of the form that
raised it, never the converting form's (cx-core-code#11, RULED: STREAM-1;
`program-err-031-at-on-a-panic-postfix`,
`program-err-032-at-on-a-recovered-unbound-reference`,
`program-err-033-at-on-a-recovered-arity-refusal`). `[?eval]` is a call site,
as a stdlib verb's is: the form it evaluates is a VALUE — a quoted form, a
`[$cx:parse]` result or a tree built at run time alike — and has no place in
the program's text, so an err raised inside it names the `[?eval]`
(cx-core-code#12, RULED: STREAM-1; `program-err-034-at-on-an-evaluated-quoted-form`).

A form in the def body of a module loaded with `[?lib]` from a FILE the writer
wrote (a `./`, `../` or absolute resolver) is positioned in THAT file: an err it
builds carries `at='L:C'` of the module file and `module='<resolver>'`, and a
directive refusal raised there ends ` at line L:C in module `<resolver>``. The
bundled stdlib — a text the writer cannot open — keeps 1545-a's call-site rule
and names no module (GAPS-1; `program-gapsdiag-err-at-module-line`).

A directive's own refusal, raised rather than returned as a value, names the
same position: its message ends ` at line L:C`, the line and column of the
`[?…` form that refused (or of the offending clause, when the refusal names
one) — the reader lane's sentence shape — from a file, `-e` or a def body
(GAPS-1; `program-gapsdiag-177-directive-refusal-position`,
`program-gapsdiag-177b-cycle-refusal-position`,
`program-gapsdiag-177c-single-arm-match-refusal-position`). A refusal for a
missing clause or slot shows the form to write, never the slot spelled as an
atom: the single-arm `[?match]` without `[yield]` says to wrap the body in
`[yield …]`, `[?cycle]` without its bound says `[?cycle SOURCE max=N]`
(GAPS-1; `program-gapsdiag-178-slot-refusal-names-the-form`,
`program-gapsdiag-178b-match-refusal-names-the-yield-clause`).

Subsystem-specific fields are defined per directive in §8 and the
design doc §11 — scalar fields as attributes, structured fields as
child elements.

A refusal a directive (or any form) RAISES while a sequence or array
literal's member, or a `[?let]` binding's value, is evaluated is that err
as a value: it rides as the member and binds as the value, exactly as an err
a builtin answers does — `([?to-sequence [?chunks 0 (a)]], kept)` is a
two-member sequence whose first member is the `CXER0001` err. A raised
`CXER0273` (the latched evaluation budget) keeps unwinding, and so do a
cancellation (`CXER0260`, `CXER0221` — control flow, never data: a cancelled
worker stops at its `[= $z [?sleep …]]`, and nothing after its cancellation
point runs — program-conc-cancel-003-a-cancellation-keeps-unwinding-through-a-let, STREAM-1), a `--strict` type contract
(`CXER0206`, `CXER0207` — the refusal `--strict` exists to make) and a
`!`-postfix panic, which asked for the run to stop
(program-err-004-panic-postfix-CXER0001; program-err-strict-contract-unwinds-gaps); `CXER0136` E_NO_CALLABLE is not
raised but answered — the err value a call to a name that resolves to nothing
gives in every position, a member among them, and the one err `[?else]` never
coalesces (§8.13). A call whose head is a
binding holding such an err answers that err, never an operand-kind fault
(program-pfa-005-hole-in-rest-err, program-fn-101-a-second-body-refuses-instead-of-answering-one-of-them)
(program-directive-refusal-member-001,
program-directive-refusal-member-002) *(RULED: GAPS-1)*.

#### §9.1.1 Success values

A directive or expression that yields a **value** returns that value
**directly — no envelope**. A directive whose result is a pure
status/acknowledgement (no payload), e.g. `[?send]`, returns bare
`[ok]`; when it carries a payload it returns `[ok VALUE]`. There is **no
`[result status=ok|err …]` wrapper** — that form is retired and is not a
CX value. Outcomes are thus `[ok …]` / a raw value on success and
`[err …]` (§9.1) on failure, distinguished by head (`ok` vs `err`), read
via `[?match]` or the `?`/`!` operators (§9.2).

**`[err]` is control-flow, not a general "problems" container.** Because an
`[err …]` value auto-propagates through call arguments (§9.2), it models an
*abort-and-propagate* failure — a denied capability, a parse fault, an I/O
error. A function whose job is to **report problems as data** — a validator
enumerating field violations, a linter, a diff, a type-checker, an assertion
collector — must NOT return `[err …]` for its normal output: that output is a
*deliverable the caller inspects*, and wrapping it in `[err …]` would make it
short-circuit every inspection call before that call could run. Such functions
return a distinct, inspectable outcome head (e.g. `cx-stdlib/validate`'s
`[invalid [violation …] …]`); they raise a real `[err code=cx-err:… ]` only for
genuine control-flow failures (e.g. a malformed schema). This keeps
"errors-as-data" and "errors-as-control-flow" categorically separate.

#### §9.1.2 The four outcome channels (normative; load-bearing)

CX has **four** disjoint outcome channels. Every later error/recovery/composition
rule (§8.9 pipe, §8.13 `[?else]`, §8.2 `[?match]`, §9.2 propagation, the
`cx-stdlib/fp` protocol) is defined in terms of them, so they are settled once,
here.

| Channel | Representation | Propagation | Meaning |
|---|---|---|---|
| **Value** | any normal node — including a present `null` scalar (a value, **not** absence) | flows | a usable result |
| **Absence** | the **empty node-set / empty sequence ONLY** (`cxdm.md` §1) | flows **inertly** | a pure, in-memory, optional read/query found nothing |
| **Failure** | `[err code= message= …]` (§9.1) | **auto-propagates** through call args & operators (§9.2) | an abort-and-propagate fault |
| **Reported problems** | a distinct inspectable head, e.g. `[invalid [violation…]]` (§9.1.1) | flows **as a value** (does NOT auto-propagate) | a problem-reporter's structured output (validator / linter / diff / type-checker) |

**Absence is the empty node-set / empty sequence, and nothing else.** The other
EBV-false values — `false`, `0`, `''`, the empty array `[]`, the empty map `{}` —
are **present values that flow**, not absence. CX adds **no new `nil` scalar**.

**The four-way split is disjoint.** Absence, failure, and reported-problems are
three distinct, non-overlapping outcomes (value being the fourth, trivial one).
This disjointness is what lets `[?else]` (§8.13) coalesce on *absence + failure*
while deliberately **passing `[invalid]` through** — a reported problem is an
*answer*, not a missing or failed value, so swallowing it would destroy the
distinction §9.1.1 exists to make.

##### §9.1.2.1 Anti-purgatory — three distinct "nothings"

Java's null hell came from three things together — *conflation*
(null meant uninitialized = missing = absent = error-sentinel), *silent flow*,
and *crashes* (NPE on deref). CX engineers against all three by keeping **three
"nothings" disjoint**:

1. **empty node-set / empty sequence = absence** ("nothing here"). Propagates
   **inertly** (ops on empty → empty — the XPath antidote: no pointer to deref,
   no NPE). It is *also* the **sequence-monad zero / `None`** (`cx-stdlib/fp`) —
   the same object serves the absence channel and the Maybe/List functor.
2. **`null` scalar = a present value**, **never absence**. Operations on `null`
   are **total**: every builtin / operator yields a defined value or a clean
   `[err]`, **never a crash**. `null` legitimately appears in two roles: **(2a)
   data-null** ("explicitly null" — JSON/SQL round-trip fidelity) and **(2b)
   unit-null** — a successful no-payload / unit return from a side-effect op (e.g.
   `cx-stdlib/log`). Both are *present values*; both are kept.
3. **`[err]` = a fault** (auto-propagates, §9.2).

Two standing rules make this stick:
- **(a) Posture** (§9.0) — code signals "nothing" via the **absence channel**,
  never via `null`; `null` is data-null or unit-null only.
- **(b) No-conflation guard (normative; conformance-checked).** **No builtin
  returns `null` to mean "absent."** The third bucket, **absent-null** (a builtin
  that historically returned `null` for an unset/missing-but-optional read), is a
  **violation** to migrate to the empty channel. `null` (data/unit) / empty
  (absence) / missing / `[err]` / `[invalid]` are non-overlapping.

(`Some(null)` vs `None` is `(null)` vs `()` — recovered for free by sequence
cardinality (`cx-stdlib/fp`), with no boxed `Option` type.)

##### §9.1.2.2 The "not found" taxonomy (normative)

Whether a "not found" rides
the **absence** channel or is a **failure `[err]`** is drawn by **criteria**, not
a per-case list: a "not found" is **absence** iff it is a *pure, in-memory,
optional structural access*; it is a **fault `[err]`** otherwise.

| "Not found" case | Channel | Criterion |
|---|---|---|
| CXPath miss, optional attr, out-of-range index, `map-get` missing key | **absence** (empty) | pure, in-memory, optional |
| **programmatic** required read (code demands a value — e.g. a required env var, a schema that must resolve) | **`[err]`** | requiredness makes the miss a fault at the call site |
| a **problem-reporter** (validator) finds a required **field** missing | **`[invalid …]`** | validators report violations as inspectable data (`validate.md`), NOT `[err]` — the reported-problems channel |
| missing file, network 404, store-get on absent external key, worker-handle-not-found | **`[err]`** | external / effectful resource (I/O-class fault) |
| unknown i18n key, unknown module / import | **`[err]`** | authoring / configuration error |

A present `null` is a **value** (the null-vs-missing distinction, `cxdm.md` §1),
never absence.

##### §9.1.2.3 Optionality IS the absence channel — no `[some]`/`[none]`

The "Maybe / Option" role is played by the **native
absence channel**: a present value is "some", the empty node-set / empty sequence
is "none". The extractor is **`[?else]`** (§8.13, `getOrElse`); absence
propagates inertly through pure ops as `map`/`flat-map` would. CX ships **no**
`[some]` / `[none]` heads and **no** `option` functor instance — the
sequence at cardinality ≤ 1 *is* Maybe (`cx-stdlib/fp`). A boxed optional
distinct from the empty channel is **not** admitted (it would be a second
"nothing" competing with absence, reintroducing exactly the ambiguity §9.1.2.1
removes).

### §9.2 Propagation: implicit, and `!`

There is no postfix `?` (retired, cx-private#1722, RULED: STREAM-1): the
implicit operand propagation below already carries an err out of every form
that consumes it, so a second, explicit spelling of the same thing would be one
more way to say it and one more construct to read; the program parser refuses
`?` in expression position (CXER0100). An err is recovered wherever a
`[?match]` / `[?else]` / `[?fallback]` consumes it — `[?match]` is an
inspection/recovery boundary that acts when it *receives* an err value as its
scrutinee (§8.2), never a target an err jumps to.

The postfix `!` operator panics on err. For known-infallible operations:

```cx
config := load-config! # panic if load fails
```

`!` raises a **catchable value-form** `cx-err:CXER0001` (`CX_PANIC`, §9.4): a panic
is an `[err …]` value that propagates per the rules above and is recoverable by
`[?match]` (or `[?else]`/`[?fallback]`) exactly like any other err. `CXER0001` is
**dedicated to `!`** — directives never raise it (§9.4). `!` differs from
implicit propagation only in *what* err it raises (a fresh `CX_PANIC` carrying the
original as its cause, vs the original itself), not in catchability.

**The one rule (normative — ERR-PROP-1; cx-private#1838, RULED: STREAM-1).** An
err is a value that cannot be lost. An `[err …]` that reaches ANY position a
form consumes — an operand, a call argument, an operator's side, a source
(`[in $x …]`, a fold's or `[?take]`'s sequence), a subject (a `[?match]`
scrutinee with no err arm), an accumulator (`[init …]`, a step's answer, the
value a step is handed), a consumed member (what `$sum`, `$avg`, `$min`,
`$max`, `strings:join`, `array:join`, `bytes:pack` read), a count, a `[cast]`
value, a condition or guard, an evaluated attribute or child of a construction,
or a `.member` / `@attr` step on it — propagates **as itself**: the same value,
with its own `@code` and `@message`, never re-blamed as a wrong kind, counted as
an item, joined as text, iterated as a one-item source, matched as `NO_MATCH`,
coerced to a truth value or dropped on the floor. An operand a form never
evaluates reaches nothing: `[or 1 [err …]]` and `[and 0 [err …]]` answer their
deciding operand (§6.5 short-circuit, #1713) — the err was never consumed. The rule is the EVALUATOR's,
enforced once where arguments meet their form (a call's evaluated arguments are
checked before any dispatch; each directive's consuming positions are checked
at the directive), so no stdlib verb and no def body can violate it, and the
compiled and native tiers answer as the walker does. The ONLY forms that
receive an err without propagating it are the named handlers: a `[?match]` arm
that binds or patterns an err (`[case [err$e] …]`, `[case [err @code=$c] …]`,
a `::err` typed parameter), `[?else]`, `[?fallback]`, `[?with-error-hook]`, the `!` postfix (which raises a fresh `CXER0001` carrying
it as the cause), the value predicates `[$is-err]`, `[$kind-of]` and
`[$is-kind]`, and the data-by-position places: a `[?let]` binding, a sequence
or array literal's member (which rides, uncounted and unconsumed — `$count`
over it is 2, `$sum` over it is the err), and a source-literal `[err …]`
element. Everything below this paragraph is that one rule applied to a form.
Enforced by `program-1838-rule-*` (every position above, walked and compiled)
and the evaluator's own sweep (`err_propagation_sweep_test.v`: every registered
core builtin and every bundled stdlib def, an err in each argument position,
must answer that err) — a new verb cannot drop an err without failing the suite.

**Implicit operand propagation.** An `[err …]`
**argument propagates automatically** — an operation cannot proceed on a failed
operand. This holds **uniformly** for every operand-consuming form: a
head-dispatch call `[$fn … [err …] …]` AND an operator-element `[= a [err …]]`,
`[+ [err …] 1]`, `[< [err …] 0]`, `[and [err …] x]` alike. The first err-valued
operand short-circuits the form and is yielded as its result (left-to-right),
rather than being compared, atomized, or coerced. A head-dispatch call's head
is **resolved before** its err operand propagates: a call head that names
nothing — no binding, def, builtin, module member or native — refuses
`CXER0136 E_NO_CALLABLE` whatever its arguments, so a misspelled or invented
verb never looks as if it answered the err it was given. A native is a
name some registered module body calls, or any name of a family a product
registers; a name that only shares a family's prefix (`is-xyz`, `str-nope`)
names nothing (RULED: 1192-a's
"a resolution failure, not a data condition"; GAPS-1; STREAM-1;
`program-gapsdiag-180-unknown-callable-with-error-argument`,
`program-gapsdiag-180b-a-resolved-callee-still-answers-the-err`,
`program-gapsdiag-180d-a-native-family-prefix-is-no-callable`). A QName
head `prefix:member` whose prefix names NO imported module says which import
it lacks: the message adds `— no module is imported as `prefix`: add [?lib
"cx-stdlib/prefix"]` (or the `cx-platform/` module of that name) when a bundled
module carries the prefix as its bound name, and that no module is imported
under the prefix otherwise; a misspelled member of an imported module keeps the
plain miss and its suggestion (GAPS-1, cx-private#1813 §25 — imports stay
explicit, the tools carry the burden; `program-gap-letter-025i-missing-import-named`,
`program-gap-letter-025j-imported-prefix-keeps-the-plain-miss`). **Guard and predicate slots
are operand-consuming forms** and follow the same rule (#348): the `[?if]`
condition (§8.4), `[?match]` `[when …]` conditions and case-level `[where …]`
guards (§8.2), `[?filter]` / `[?partition]` predicate results (incl. the
head-dispatch `[$filter]` twin, §6.3), and the `[?for]` `[where …]` /
`[take-while …]` / `[drop-while …]` clauses (§7.2) — an err-valued guard is
never EBV-coerced or skip-coerced; it short-circuits the whole form and is
its result. `[cast]`'s value, a `[?take]` / `[?drop]` / `[?chunks]` count and
a stdlib verb's sequence member (bytes:pack's values) are operands too: an err
there is answered as itself, never read as empty text or re-blamed as a wrong
kind *(RULED: GAPS-2, #1821 §10; `program-gap286-cast-propagates-err`,
`program-gap286b-take-drop-err-count`, `bytes-pack-err-member-propagates-gap286c`)*.
**Element construction is operand-consuming as well** (#853):
an evaluated `attr=VALUE` or an evaluated positional child that is
`[err …]` short-circuits the construction, which evaluates to that err
rather than adopting it as a child — transitively, so a refusal cannot
settle inside a document at any depth. The one thing that is NOT an
operand there is a **source-literal** `[err …]` element, which is data by
position (§6.4.1). To *inspect* an err instead of
propagating it — read its `@code`, compare it, branch on it — pass it to
`[?match]` (whose scrutinee slot is a §9.2-exempt boundary, §8.2), `[?else]`, or
`[?fallback]`, or bind it first (`[?let [= $e EXPR] …]`) and use path navigation,
which does not propagate (the same errors-as-data-vs-control-flow boundary as
§9.1.1). A step that reads what the err does not carry — a missing `@attr`, a
`.member` — answers the err itself, never absence and never a new "no member"
refusal that drops the original code and message (GAPS-1;
`program-gapsdiag-185-member-step-on-error`). So does a direct child read
(`$e/name`, a path of child, `@attr` and `.member` steps) that finds nothing
the err carries, while a query over it (`$e//row`) stays inspection and
finds nothing (`program-err-path-056-a-child-step-over-an-err-answers-the-err`,
`program-err-015-path-over-err-is-inspection-not-propagation`) *(RULED: STREAM-1)*.

**Errors are values, uniformly (normative).** **Every catchable failure is an
`[err]` value that propagates per the rules above; the evaluator raises NO
out-of-band thrown failure for any condition a handler is meant to catch.** With
this, `[?match]` (the value-propagation boundary) recovers exactly what a handler
needs to. Load-time failures (parse / `--strict` static errors of the *running*
program) precede evaluation and are surfaced to the host — the program never runs,
so they are not in-program catchable; a program that evaluates *another* source
(`[?cx include]` / `cx:eval`) catches *its* parse err as a value.

#### §9.3 Handling — the unified model

Handling unifies on four orthogonal roles (the `[?try]`/`[catch]`/`[on-error]`
surface is **retired**, §8.8):

| Role | Mechanism |
|---|---|
| **Dispatch / catch-and-handle** | `[?match]` (§8.2) over the `[err]` channel — discriminates by err shape/code (`[case [err @code='X'] …]`), a **superset** of a catch-all `[catch]` |
| **Recover (sugar)** | `[?else]` (§8.13, default on err + absence) · `[?fallback]` (§10.2.4, err-aware, `$err` bound) |
| **Observe / instrument** | `[?with-error-hook]` (§9.6) — a `raise`-stage `observe` fires the moment an err is built, independent of recovery |
| **Assert / panic** | `!` postfix → a value-form `CXER0001` (`CX_PANIC`), catchable by `[?match]` like any err |

```cx
# dispatch + recover (replaces try/catch): inline scrutinee, no extra indent
[?match [$parse $input]
  [case [err @code=$c] [fallback reason=$c]]
  [else $v]]

# err-aware recovery without [else] boilerplate
[?fallback [$parse $input] [recover-with [fallback reason=$err/@message]]]

# per-iteration handling folds into a yield-body [?match]/[?else]
[?for [in $u users]
 [yield [?match [$validate $u]
   [case [err$e] [skip user=$u reason=$e/@code]]
   [else $u]]]]
```

The catchability taxonomy (every failure class is a value-form-catchable `[err]`
or a load-time non-runtime failure — there is **no** uncatchable-at-runtime
category, including `!`):

| Failure class | When | Value-form-catchable? |
|---|---|---|
| parse / load / `--strict` static errors **of the running program** | before eval | **No** — surfaced to host; the program never runs |
| directive-shape / arity (`CXER01xx`) | eval | **Yes** |
| runtime type mismatch, unbound name | eval | **Yes** |
| capability denial (`CXER0271`) | eval (effect point) | **Yes** |
| arithmetic (`CXER0101` div-zero, `CXER3000` overflow) | eval | **Yes** |
| I/O / resource error | eval | **Yes** |
| cancellation (`CXER0260`) | eval | **Yes** (§10.5 precedence) |
| **`!` postfix panic (`CXER0001` / `CX_PANIC`)** | eval | **Yes — value-form, matchable** |

`finally`-style cleanup is `[?with-open]` (RAII, §8.10.7), retained and orthogonal.

### §9.4 CX code error code reservation

Per (amended 2026-05-21), CX code reserves the
`cx-err:CXER0100–CXER0299` range. Assignments by subsystem:

| Range | Subsystem |
|---|---|
| CXER0001 | Generic-core panic (reserved, outside CX-code range — see note below) |
| CXER0100 – CXER0105 | Pattern / match / iterator / application / arithmetic errors |
| CXER0106 – CXER0119 | Core directive shape errors (`[?map]`, `[?reduce]`, `[?with-open]`, `[?with-scope]`) |
| CXER0120 – CXER0129 | For-comprehension errors (narrowed at I1 — the band was unused above 0129) |
| CXER0130 – CXER0135 | Self-describing addresses + hash/suite registries (I1 stream 19, owner-ratified as minted): `CXER0130` bare hex is not an address; `CXER0131` unrecognized hash algorithm / multicodec; `CXER0132` digest shape (length / non-hex / truncated multihash); `CXER0135` unsupported signature suite (fail-closed verifiers, #702). 0133–0134 reserved |
| CXER0136 | `E_NO_CALLABLE` — a call head named nothing callable (name resolution miss). Allocated from the reserved tail because the §9.4 application band 0100–0105 is full; before this the refusal carried the bare code `user-undefined`, the one member of the refusal surface with no `cx-err:` code, which made "did this fail with a CX diagnostic?" unwritable as a single predicate |
| CXER0137 – CXER0139 | Reserved (formerly for-comprehension tail) |
| CXER0140 – CXER0149 | Resilience: retry / timeout |
| CXER0150 – CXER0159 | Resilience: circuit-breaker / fallback / rate-limit / bulkhead |
| CXER0160 – CXER0179 | Services (HTTP server) |
| CXER0180 – CXER0199 | Clients (HTTP client) |
| CXER0200 – CXER0203 | Channels (narrowed — see note below) |
| CXER0204 – CXER0215 | Module system (§§12.1–12.5) |
| CXER0216 | Module system — member visibility (§12.6) |
| CXER0217 – CXER0219 | Formerly Channels range: CXER0217 / CXER0218 the channel policy and stream gap codes (§10.4.1); CXER0219 module system — a pinned library's bytes could not be fetched (§12.1.3) |
| CXER0220 – CXER0229 | Workers (narrowed — see note below) |
| CXER0230 – CXER0239 | Purity / predicate (§§8.6, 12.2 — `:pure` annotation) |
| CXER0240 – CXER0249 | Futures (narrowed — see note below) |
| CXER0250 – CXER0259 | Retired — `[?cx include]` errors are parse-time data-parse `E` codes (`E901–E911`, cxdm.md §11); range reserved, not reassigned |
| CXER0260 – CXER0269 | Cancellation (narrowed — see note below) |
| CXER0270 – CXER0279 | Host capability / runtime environment |
| CXER0280 – CXER0289 | Visualization / renderer (CXER0280 RESERVED — see the §9.5 note) |
| CXER0290 – CXER0299 | Type coercion / cast (`cast` builtin, §6.5 P6) |
| L001 – L020 | Lint codes (emitted by `cx_lint`, `core/abi.md §2.18`) |

**CXER0001 (`CX_PANIC`) — the `!` panic, catchable value-form.** `CXER0001` is
the symbolic name `CX_PANIC` for the err raised by the postfix `!` operator
(§9.2), and is **dedicated to `!`**. It is a **catchable value-form** `[err]`: `!`
constructs `[err code='cx-err:CXER0001' …]`, which propagates per §9.2 and is
recoverable by `[?match]` / `[?else]` / `[?fallback]` like any other err (there is
no uncatchable-at-runtime category — §9.3 taxonomy). It sits **outside** the
CX-code reserved range (`CXER0100–CXER0299`) because it is a runtime / VM-level
concern, not a directive-level error. **No directive raises `CXER0001` directly**:
directive-level shape, arity, and type errors are allocated to dedicated wire
codes in the CX-code range (`CXER0100` for application/arity, `CXER0106`,
`CXER0108`, `CXER0109`; see §9.5) — any stray call-shape `CXER0001` raise in an
implementation is a conformance bug to re-code (arity → `CXER0100`).

**Range amendment — module system.** The original Channels
allocation (CXER0200–CXER0219) used only four codes (CXER0200..0203
— see §9.5 wire-code map). The module system (§§12.1–12.5)
claims CXER0204..CXER0215; the range table is split accordingly.
CXER0216 is the member-visibility error (§12.6). The reserved
Channels-growth slots are where the U1.11a fan-out codes land:
`CXER0217` CHANNEL_POLICY and `CXER0218` STREAM_GAP (§10.4.1 /
§10.4.8) — the U1 application pass had colliding-numbered them
CXER0204/0205 over the module system's shipped claims, an editorial
defect repaired here (#762; the ruled contract — one policy code, one
gap code — is unchanged). Slot CXER0219 is the module system's
`E_LIB_FETCH_FAILED` (§12.1.3): a fetch that failed read the import-cycle
code CXER0210 until https://github.com/cx-home/cx-core-code/issues/357
(RULED: R5.18).
No existing wire code is renumbered.

**Range amendment (`cast` builtin) — type-coercion codes.** The
original Visualization allocation (CXER0280–CXER0299) used only two
codes (CXER0280..0281 — RENDER_FAILED / UNRENDERABLE_DIRECTIVE; see
§9.5 wire-code map). The `cast` builtin (§6.5 P6, locked
2026-05-23) claims a new "Type coercion / cast" range at
CXER0290..0299. Visualization narrows to CXER0280..0289 (with 8
reserved codes for future renderer growth at CXER0282..0289). No
existing wire code is renumbered.

**Range amendment — `CXER0280 RENDER_FAILED` RETIRES to reserved
(RULED 808-1a, 2026-08-17).** The renderer's only failure mode is
`CXER0281 E_UNRENDERABLE_DIRECTIVE` — a directive shape outside the
§10.1.2 locked render rules — which exists, is raised
(`vcx/code/diagram.v`), and is exercised by the corpus. `CXER0280` was
allocated for a second, more general "could not produce output" class
that no renderer path has ever reached, so gate 4 (every spec-defined
code exercised by a fixture) could not cover it and carried it as
visible debt instead. Inventing a failure class to justify a registry
row is backwards: the row goes. The code is RESERVED, not reassigned —
Visualization's free codes are now CXER0280 and CXER0283..0289
(`CXER0282 E_VIEW_NOT_CARRIED` allocated 2026-09-10, RULED: 1377-a, #1377).

**Range amendment — purity codes.** The
original Workers allocation (CXER0220–CXER0239) used only three codes
(CXER0220..0222 — see §9.5 wire-code map). The range is split: Workers
narrows to CXER0220..0229 (with 7 reserved codes for future Workers
growth at CXER0223..0229), and a new purity / predicate range claims
CXER0230..0239. No existing wire code is renumbered.

**Range amendment — host capability codes.** The
original Cancellation allocation (CXER0260–CXER0279) used only one
code (CXER0260 — CANCELLED). The range is split: Cancellation
narrows to CXER0260..CXER0269 (with 9 reserved codes for future
cancellation-related growth at CXER0261..CXER0269), and a new host-
capability / runtime-environment range claims CXER0270..CXER0279, of which
CXER0270 (WALL_SLEEP_UNSUPPORTED_IN_HOST), CXER0271 (E_CAP_DENIED,
`security.md`), CXER0272 (E_STACK_EXHAUSTED — the evaluator's native-stack
headroom guard; see §9.5), CXER0273 (E_EVAL_BUDGET_EXCEEDED — the
armed evaluation budget's typed refusal; see §9.5 and the wire-code map),
and CXER0274 (E_CAP_UNKNOWN — an unknown capability grant name, or the
retired `cap:resource` scope spelling, in a host grant spec/list **or in a
`[?def]`'s declared `[effects …]` clause (§12.2.7)**; the grant
surface refuses LOUDLY and installs nothing, `security.md` — #713/L114)
are allocated. No existing wire code is renumbered.

**CXER0275 (E_ERR_AT_BOUNDARY — RULED: CO-2).** In-process, an `[err]`
element is a value like any other: collection literals carry it, channels
transit it, pure functions format it. What an `[err]` must never do is
leave the program **silently**: an externalizing effect — a store document
write (`put-doc` / `put-doc-stream` / `put-doc-text` / `modify-doc`) or an
http response emission (a handler result, root `[err]` included) — refuses
with `cx-err:CXER0275`, naming the first contained err's code and path,
unless the effect form carries `errs=:permit` (one spelling across every
effect family: the optional trailing opts map on the store verbs; the
attribute on `[response]` / `[sse-subscribe]`). Opaque byte writes (blobs,
string/bytes file writes) are exempt by construction — bytes carry no
`[err]` to find; serializing a document to text is a pure act and is not a
refusal point. The effects chapter (`commands_effects.md`) carries the
normative rule; conformance pins one refusal + one `:permit` case per
guarded family and the err-as-value regressions (channel transit, collection
construction).

**Range amendment — Futures + retired include range.** The
original Futures allocation (CXER0240–CXER0259) used only two codes
(CXER0240..0241 — AWAIT_ALL_FAILED / AWAIT_TIMEOUT; see §9.5
wire-code map). Futures narrows to CXER0240..0249 (8 reserved codes
for future growth at CXER0242..0249). The CXER0250..0259 sub-range
was briefly assigned to `[?cx include]`, but include is resolved at
parse/assembly time, so its errors are data-parse `E` codes
(`E901–E911`, cxdm.md §11); CXER0250..0259 is therefore **retired**
(reserved, not reassigned). No existing wire code is renumbered.

**Lint code namespace.** Lint codes (`L001..L020`) are
emitted by `cx_lint` (`core/abi.md §2.18`); they share the diagnostic
wire format with `S` schema codes and `W` write-warning codes but live
in a separate code namespace so consumers can filter lint output by
code prefix. `L005` delegates to `cx_validate` semantics (and surfaces
the underlying `S001..S020` code in the diagnostic's message body) but
uses its own `L`-prefixed code at the lint API. Built-in default rules
`L001..L007` are registered in §9.5; `L008..L020` are reserved for
future built-in rule growth. Custom rulesets supplied via the
`cx_lint` `ruleset` parameter MAY use codes outside this range.

### §9.5 Symbolic-name → wire-code map (normative)

Every error raised by a directive carries a wire-format code in
the `cx-err:CXERnnnn` namespace The
symbolic names in this spec's prose are documentation labels; the
wire-level code is always the CXER number. The mapping is append-only

symbolic names used in §§5–10 error tables and their wire codes.

| Symbolic name | Wire code | Subsystem | Where raised |
|---|---|---|---|
| CX_PANIC | `cx-err:CXER0001` | Generic-core | Unrecoverable runtime panic raised by postfix `!` (§9.2) — outside CX-code range |
| PARSE_ERROR | `cx-err:CXER0100` | Pattern | DURATION / pattern syntax parse failure |
| E_ARITH_DIVIDE_ZERO | `cx-err:CXER0101` | Numeric | Division or modulo by zero in `[$div]` / `[$mod]` / `[$idiv]` (§6.5) — a runtime arithmetic trap |
| E_PARTIAL_APP | `cx-err:CXER0102` | Application | Partial-application hole `_` in a rest (`*$xs`) position, or a partial applied with more arguments than held positions (§6.3a) |
| MULTI_VALUED_PREDICATE | `cx-err:CXER0103` | Pattern | `[case //path …]` predicate with multi-valued operand (§8.2) |
| USING_FAILED | `cx-err:CXER0104` | Pattern / modify | `[using …]` evaluator failed to produce a value — non-terminating function or runtime trap inside the using body (§8.10); NOT raised on legitimate kind-shift |
| ITERATOR_ALREADY_WALKED | `cx-err:CXER0105` | Iterator | Second walk of a single-use Iterator (external stream / non-rewindable source)
| E_USING_NOT_CLOSURE | `cx-err:CXER0106` | Core directive | `[?map]` / `[?reduce]` `[using …]` clause missing, or its value is not a **callable value** (§6.3b — a `[?def]` value, a `[?fn]`, a partial, an operator value, or a builtin are all accepted) (§8.10.5 / §8.10.6). The symbolic name predates the callable-value family and is retained (append-only mapping); the condition is callability, not closure-ness |
| E_NOT_CLOSEABLE | `cx-err:CXER0108` | Core directive | `[?with-open]` `(expr)` evaluates to a value carrying no registered close contract (§8.10.7) |
| E_UNKNOWN_TYPE_TAG | `cx-err:CXER0107` | Type-tag | Unknown `TypeName` in `::TypeName[]` annotation (grammar.ebnf [26], §3.7) |
| E_SCOPE_NOT_MAP | `cx-err:CXER0109` | Core directive | `[?with-scope]` `{fields-map}` does not evaluate to a map (§8.10.8) |
| E_ENRICH_NOT_ERR | `cx-err:CXER0110` | Core directive | `[?with-error-hook]` `[enrich [using FN]]` FN returned a non-err value (§9.6) — enrich MUST return an err (`program-with-error-hook-002`) |
| E_IF_CLAUSE_SHAPE | `cx-err:CXER0111` | Core directive | `[?if]` branch that is not a `[then …]` / `[else …]` clause child — a misspelled clause head or a bare positional branch; `cx lint` refuses the same shape with the same code (#1565; `program-if-typo-clause-err`, `program-if-bare-then-else-err`, lint.cxd `085`/`086`) |
| E_LET_SHAPE | `cx-err:CXER0112` | Core directive | `[?let]` positional before the body that is not a `[= $x V]` binding clause, or no body (#1565; `program-let-shape-001`, `program-let-shape-002`, lint.cxd `080`/`081`); inside a `[?def]` body it is refused when the def loads, not at its first call, and `cx lint` reports it there (RULED: STREAM-1, cx-private#1843 §11; `program-gap-311`, `cx-199`) |
| E_MATCH_CHAIN_SHAPE | `cx-err:CXER0113` | Core directive | `[?match]` chain form without `:yield` (#1565; `program-match-shape-001`, lint.cxd `089`) |
| RETRY_EXHAUSTED | `cx-err:CXER0140` | Resilience | `[?retry]` after `max=` attempts |
| TIMEOUT | `cx-err:CXER0141` | Resilience | `[?timeout]` elapsed |
| BREAKER_OPEN | `cx-err:CXER0150` | Resilience | `[?circuit-breaker]` tripped |
| RATE_LIMITED | `cx-err:CXER0151` | Resilience | `[?rate-limit]` exhausted |
| BULKHEAD_FULL | `cx-err:CXER0152` | Resilience | `[?bulkhead]` saturated |
| BAD_REQUEST | `cx-err:CXER0160` | Services | HTTP 400 — malformed request |
| UNAUTHORIZED | `cx-err:CXER0161` | Services | HTTP 401 — `[auth …]` returned err |
| NOT_FOUND | `cx-err:CXER0162` | Services | HTTP 404 — no resource matched |
| REQUEST_TIMEOUT | `cx-err:CXER0163` | Services | HTTP 408 — `read-timeout=` exceeded |
| PAYLOAD_TOO_LARGE | `cx-err:CXER0164` | Services | HTTP 413 — body > `max-body-bytes=` |
| INTERNAL_ERROR | `cx-err:CXER0165` | Services | HTTP 500 — unhandled err in handler body |
| SHUTTING_DOWN | `cx-err:CXER0166` | Services | HTTP 503 — in shutdown drain |
| CONNECTION_REFUSED | `cx-err:CXER0180` | Clients | TCP connect failure |
| TLS_HANDSHAKE_FAILED | `cx-err:CXER0181` | Clients | TLS negotiation failed |
| INVALID_RESPONSE | `cx-err:CXER0182` | Clients | Server response could not be parsed |
| CHANNEL_CLOSED | `cx-err:CXER0200` | Concurrency | Receive from closed-drained channel; send to closed channel |
| SEND_TIMEOUT | `cx-err:CXER0201` | Concurrency | `[?try-send]` buffer-full timeout |
| RECV_TIMEOUT | `cx-err:CXER0202` | Concurrency | `[?try-receive]` empty-channel timeout |
| CHANNEL_ALREADY_CLOSED | `cx-err:CXER0203` | Concurrency | Second `[?close]` on same channel |
| WORKER_PANIC | `cx-err:CXER0220` | Concurrency | Worker body raised unhandled err |
| WORKER_CANCELLED | `cx-err:CXER0221` | Concurrency | Worker terminated via `[?cancel]` |
| WORKER_NOT_FOUND | `cx-err:CXER0222` | Concurrency | `[?worker-handle]` lookup miss |
| AWAIT_ALL_FAILED | `cx-err:CXER0240` | Async | `[?await-all]` saw ≥ 1 non-done future |
| AWAIT_TIMEOUT | `cx-err:CXER0241` | Async | `[?await $f timeout=DURATION]` exceeded |
| CANCELLED | `cx-err:CXER0260` | Async | Operation observed cancellation |
| WALL_SLEEP_UNSUPPORTED_IN_HOST | `cx-err:CXER0270` | Host capability | Bare `[?sleep]` in wasm host without `_cx_wasm_set_wall_sleep(true)` opt-in |
| E_CAP_DENIED | `cx-err:CXER0271` | Host capability | Operation requires a capability absent from the active set (`security.md` §4); carries `capability=` + `resource=` |
| E_STACK_EXHAUSTED | `cx-err:CXER0272` | Host capability | Non-tail evaluation recursion neared the current thread's native-stack limit; the evaluator raises this catchable value-form err (recoverable per §9.1) with headroom to spare instead of ever crashing. The message names the call depth reached (cx-private#1839; §7.7 lists the tail positions and states the limit: at least 10,000 nested calls on the `cx` command). Tail calls are trampolined and never trigger it; rewrite the hot recursion tail-recursively, iterate with `[?for]`/`[?reduce]`, or raise the host stack limit. **Depth floor:** the `cx` command evaluates on a stack that admits at least CPython's default 1000 frames of non-tail recursion — a reserved 256 MiB evaluation thread, not the 8 MiB main-thread rlimit, on which the guard refused near 350–400 frames of `[+ 1 [$d [- $n 1]]]` (GAPS-1; case program-gap-264-recursion-depth, program-gap-264-recursion-depth-built-sequence, gap-264); a `[?worker]` / `[?async]` body runs on its own thread at the V default stack |
| E_EVAL_BUDGET_EXCEEDED | `cx-err:CXER0273` | Host capability | An ARMED evaluation budget (an embedder/daemon arms a step limit and/or a monotone-allocation memory ceiling on the evaluation env; unarmed evaluation is unaffected) was exceeded. THROWN, not a value-form err — and terminal for the budgeted evaluation by construction: the budget latches on first trip and every further evaluation step re-refuses, so a handler cannot absorb it and resume. The message names the tripped conjunct (`steps`\|`memory`) and the configured limit, deterministically. First armer: the XSP store profile's pushdown family (its wire row is `CXER5024`) |
| E_CAP_UNKNOWN | `cx-err:CXER0274` | Host capability | A host grant spec (`cx_code_eval_caps` caps arg / a `[grant …]` list) names an unknown capability, or uses the retired `cap:resource` scope spelling (`cap=resource` is THE scope spelling — L114; `cap:` is the reserved capability-value address prefix). The refusal names the bad token + the accepted set, and NO set is installed (never a silent no-grant — #713). Distinct from the CLI's `--allow-*` unknown-flag hard error (`cli.md`), which fires at flag parse |
| UNRENDERABLE_DIRECTIVE | `cx-err:CXER0281` | Visualization | Directive shape outside §10.1.2 locked render rules |
| E_VIEW_NOT_CARRIED | `cx-err:CXER0282` | Visualization | A FORCED diagram view (`erd` / `cfg` / `seq`) over a source that cannot carry it — a sequence view with no async / worker / channel step, a control-flow view over pure data (`diagram.md` §11.1, RULED: 1377-a) |
| E_DEF_NOT_TOP_LEVEL | `cx-err:CXER0204` | Module system | `[?def]` written inside an expression / function body, or `[?const]` written inside a function body (§12.3) |
| E_DEF_REDECLARED | `cx-err:CXER0205` | Module system | Same-name `[?def]` declared more than once in a module |
| E_TYPE_ARG_MISMATCH | `cx-err:CXER0206` | Module system | `--strict` — call argument fails parameter type annotation |
| E_TYPE_RETURN_MISMATCH | `cx-err:CXER0207` | Module system | `--strict` — function return fails `[returns T]` annotation |
| E_LIB_INSECURE_TRANSPORT | `cx-err:CXER0208` | Module system | `[?lib]` resolver uses `http://`; HTTPS required |
| E_LIB_INTEGRITY_MISMATCH | `cx-err:CXER0209` | Module system | Fetched module bytes do not match the SRI hash recorded in `cx.lock` |
| E_LIB_IMPORT_CYCLE | `cx-err:CXER0210` | Module system | Cyclic module import graph detected at load time |
| E_LIB_UNPINNED | `cx-err:CXER0211` | Module system | Transitive dependency not present in `cx.lock` |
| E_LIB_MALFORMED_DIRECTIVE | `cx-err:CXER0212` | Module system | `[?lib]` / `[?def]` / `[?const]` directive shape rejected at parse |
| E_LIB_UNRESOLVABLE | `cx-err:CXER0213` | Module system | Resolver string does not match any of file / registered / HTTPS forms |
| E_CONST_CYCLE | `cx-err:CXER0214` | Module system | Cyclic `[?const]` dependency detected during pass 2 topological sort |
| E_CONST_BODY_FAILED | `cx-err:CXER0215` | Module system | Eager `[?const]` expression raised an error during load |
| E_VISIBILITY | `cx-err:CXER0216` | Module system | Access to a non-exported (private) member of another module (§12.6) |
| E_LIB_FETCH_FAILED | `cx-err:CXER0219` | Module system | The bytes of a pinned `https://` library could not be fetched at load — the host unreachable, the TLS handshake failed, a status other than 200, no body, an unreadable cache file, or a build that links no HTTP client (§12.1.3). A denied `net` grant is `CXER0271`, not this code |
| E_NOT_PLANAR | `cx-err:CXER0120` | For-comprehension | Comprehension fails the §7.8 planar-fragment membership test at a planar consumer (message names the violated point) |
| E_PREDICATE_NOT_PURE | `cx-err:CXER0230` | Purity / predicate | PredicateExpr body calls an impure function or builtin |
| E_RESERVED_BINDING_USE | `cx-err:CXER0231` | Purity / predicate | Reference to `$_position` or `$_last` outside a predicate body |
| E_RESERVED_BIND_NAME | `cx-err:CXER0232` | Purity / predicate | `(bind $_)` on a path step — underscore reserved for `$_` |
| E_PURITY_VIOLATION | `cx-err:CXER0233` | Purity / predicate | `[?def]` declared `pure` (explicit or default) calls an impure function or builtin |
| E_PURITY_UNCLASSIFIED_BUILTIN | `cx-err:CXER0234` | Purity / predicate | Reference to a builtin missing from the closed purity classification list |
| E_COMMAND_CONTRACT | `cx-err:CXER0239` | Purity / predicate | Static command-contract violation (§12.2.7): `pure` + non-empty `[effects]`; `[compensates]` target unknown or not a command |
| E_COMPUTED_NAME_NONSCALAR | `cx-err:CXER0235` | Dynamic construction | `[?element]`/`[?attr]`/`[?entry]`/`[?name]` computed name/key expr is non-scalar (§6.4.2.1) |
| E_COMPUTED_NAME_SHAPE | `cx-err:CXER0236` | Dynamic construction | Computed name is not a valid NCName, or an empty `[rename]` name (§6.4.2.1) |
| E_UNQUOTE_SEQUENCE | `cx-err:CXER0237` | Dynamic construction | `[?unquote]` yielded a multi-item sequence in a single-node slot — use `[?splice]` (§6.4.3) |
| E_TREE_NOT_EVALUABLE | `cx-err:CXER0238` | Dynamic construction | `[?eval]` — tree node not evaluable as code in its position (§6.4.4.1) |
| E_CAST_FAILED | `cx-err:CXER0290` | Type coercion / cast | `[cast value kind-atom]` could not coerce: parse failure, unsupported source kind (e.g. atom → int), unknown target kind, or null source (§6.5 P6) |
| E_FN_NOT_SERIALIZABLE | `cx-err:CXER0291` | Type coercion / cast | A function value reached a data-serialization boundary (program result, conversion, or `[cast … data]`); function values capture lexical scope and have no faithful data round-trip (§8.6). The diagnostic names the fix: apply the callable and return its result, not the callable |
| *(include errors)* | `cx-err:E901–E911` | Include (§13) | `[?cx include]` is parse/assembly-time; its errors are data-parse `E` codes — see the registry in `cxdm.md §11` (the `CXER0250–0259` range is retired, §9.4) |
| UNRESOLVED_IDREF | `L001` | Lint (`cx_lint`) | `@id` IDREF that does not resolve to a `#id` anchor in the document (per `cxdm.md §4.2`) |
| UNUSED_ANCHOR | `L002` | Lint (`cx_lint`) | `#id` anchor declared but never aliased / referenced |
| UNRESOLVED_MERGE | `L003` | Lint (`cx_lint`) | Element with `merge` ref to a nonexistent anchor |
| UNUSED_ATTRIBUTE | `L004` | Lint (`cx_lint`) | Schema-declared attribute never read in the document (only when a schema is supplied via the `ruleset` parameter) |
| SCHEMA_VIOLATION | `L005` | Lint (`cx_lint`) | Schema violation; delegates to `cx_validate` semantics and surfaces the underlying `S001..S020` code in the message body |
| DEPRECATED_FORM | `L006` | Lint (`cx_lint`) | Deprecated directive form (e.g., retired surfaces) |
| EMPTY_PATTERNED_ATTR | `L007` | Lint (`cx_lint`) | Empty string supplied for an attribute carrying a `pattern=` constraint |

Per-directive error tables in §§10.1.5, 10.2.6, 10.3.5, 10.4.5,
10.5.5, and §§12.1.5 / 12.2.6 / 12.3.4 cite the same wire codes;
this table is the unifying source.
Gate 2 (§11.4.1) enforces 1:1 symbolic ↔ wire agreement across
sites.

#### §9.5.1 Canonical messages (normative)

Each code below carries this canonical `message` on its `[err …]` value
(§9.1, where `message` is mandatory). `‹placeholder›` segments are filled
from the err's structured attributes (e.g. `attempts=`, `elapsed=`,
`name=`, `module=`); the message text is otherwise fixed. Codes marked
**(site-specific)** are catch-alls whose message is defined per
occurrence — the raising site (and the conformance fixture) supplies it.
Lint (`L00x`) and include (`E90x`) codes are diagnostics / data-parse
codes, not `[err …]` values, and are excluded. Append-only.

**Determinism scope (normative).** For a code with a FIXED message in this
table, conformance fixtures and the implementation MUST emit that exact message
byte-for-byte (`program-err-036`, `program-iterator-singleuse-002`). For a **(site-specific)** catch-all (`CXER0001` / `CXER0100` /
`CXER0104`), the message PROSE is implementation-defined (BF-1) — only the error
CODE and the error POSITION are byte-stable. The error POSITION is always
reported as `line:col` (1-based), never a byte offset. Byte-compatible CLI
output therefore covers the parsed document, the error CODE, the POSITION, and
the process exit code — but NOT the free-form prose of a site-specific
catch-all.

**Bounded-freedom register (normative).** Every implementation freedom this
spec grants is registered here with its floor and the fixtures proving the
floor (the clean-room bar, corollary 3: a freedom without a floor and a
witness is a trap, not a freedom). The completeness gate
(gate 1, `make check-code-spec-consistency`) excuses a freedom token
ONLY on a line naming a registered BF id; anywhere else it is a spec defect.

| Id | Site | Freedom | Floor (normative) | Proving fixtures |
|----|------|---------|-------------------|------------------|
| BF-1 | §9 error table, determinism scope | Message PROSE of the site-specific catch-alls (`CXER0001`/`CXER0100`/`CXER0104`) is implementation-defined (BF-1) | Error CODE and POSITION (`line:col`, 1-based) byte-stable; process exit code stable | every `out-err` fixture asserting a catch-all code matches on the CODE, never the prose |

| Wire code | Canonical message |
|---|---|
| `CXER0001` | (site-specific) |
| `CXER0100` | (site-specific) |
| `CXER0101` | division by zero |
| `CXER0102` | invalid partial application: hole in rest position or over-application |
| `CXER0103` | predicate operand is multi-valued |
| `CXER0104` | (site-specific) |
| `CXER0105` | single-use iterator already walked — second walk is not permitted |
| `CXER0106` | [using] clause missing or not a closure |
| `CXER0107` | unknown type ‹name› |
| `CXER0108` | value has no close contract |
| `CXER0109` | [?with-scope] argument is not a map |
| `CXER0110` | enrich hook returned a non-error value |
| `CXER0111` | (site-specific) |
| `CXER0112` | (site-specific) |
| `CXER0113` | (site-specific) |
| `CXER0120` | comprehension is not planar: ‹reason› |
| `CXER0140` | retry budget exhausted after ‹attempts› attempts |
| `CXER0141` | operation timed out after ‹elapsed› |
| `CXER0150` | circuit breaker open |
| `CXER0151` | rate limit exceeded |
| `CXER0152` | bulkhead saturated |
| `CXER0160` | bad request |
| `CXER0161` | unauthorized |
| `CXER0162` | not found |
| `CXER0163` | request timeout |
| `CXER0164` | payload too large |
| `CXER0165` | internal server error |
| `CXER0166` | service shutting down |
| `CXER0180` | connection refused |
| `CXER0181` | TLS handshake failed |
| `CXER0182` | invalid response |
| `CXER0200` | channel closed |
| `CXER0201` | send timed out |
| `CXER0202` | receive timed out |
| `CXER0203` | channel already closed |
| `CXER0204` | [?def] / [?const] not at module top level |
| `CXER0205` | [?def] ‹name› redeclared |
| `CXER0206` | argument does not match parameter type ‹type› |
| `CXER0207` | return value does not match declared type ‹type› |
| `CXER0208` | insecure http:// resolver; https required |
| `CXER0209` | module integrity mismatch against cx.lock |
| `CXER0210` | module import cycle |
| `CXER0211` | transitive dependency ‹name› not pinned in cx.lock |
| `CXER0212` | malformed module directive |
| `CXER0213` | module resolver ‹resolver› matches no module |
| `CXER0214` | [?const] dependency cycle |
| `CXER0215` | [?const] initializer failed |
| `CXER0216` | access to non-exported member ‹name› of module ‹module› |
| `CXER0219` | library ‹url› could not be fetched |
| `CXER0220` | worker panicked |
| `CXER0221` | worker cancelled |
| `CXER0222` | worker ‹handle› not found |
| `CXER0230` | predicate body is not pure |
| `CXER0231` | ‹name› used outside a predicate body |
| `CXER0232` | underscore binding name is reserved |
| `CXER0233` | pure function ‹name› calls an impure operation |
| `CXER0234` | builtin ‹name› missing purity classification |
| `CXER0239` | command contract violation on ‹name› (§12.2.7) |
| `CXER0240` | [?await-all] saw a non-done future |
| `CXER0241` | await timed out after ‹timeout› |
| `CXER0260` | operation cancelled |
| `CXER0270` | wall-clock sleep unsupported in this host |
| `CXER0271` | ‹capability› capability denied for ‹resource› |
| `CXER0281` | directive cannot be rendered |
| `CXER0282` | the ‹view› view cannot be drawn for this source — ‹why› |
| `CXER0290` | cannot cast ‹value› to ‹kind› |
| `CXER0291` | function value cannot be serialized |

---

### §9.6 Error hooks — observe / enrich / report

Beyond *handling* errors (§9.3: `[?match]`, `[?else]`, `[?fallback]`), CX
provides hooks that **observe**, **enrich**, and **report** errors as they move
through their lifecycle, without tangling those concerns into recovery logic.
This is the admitted mechanism that keeps the elegant `[?pipe]`/`[?else]` path
fully observable: an `observe` hook attached at the **`raise`** stage fires the
moment an err is built, **independent of recovery** — so even an err that
`[?else]`/`[?match]` handles immediately is still seen (no "drop to a handler to
log" handcuff).
The directive is `[?with-error-hook]`; a `cx-errors.cx` `[error-pipeline …]`
document configures the same hooks program-wide.

An error's lifecycle is `raise → propagate* → (handle ⟂ report)`. Hooks attach
to it in four roles:

| Role | Signature | Effect |
|---|---|---|
| `observe` | `(err) → ignored` | pure side-effect; the err is unchanged and keeps propagating exactly as if the hook were absent |
| `enrich` | `(err) → err'` | returns a derived err (added context/attributes) that keeps propagating; **MUST return an err** — a non-err return raises `cx-err:CXER0110` (E_ENRICH_NOT_ERR) (`program-with-error-hook-002`, `program-sap-hook-03-enrich-derived-err-propagates`); enrich never recovers (recovery is `[?match]`/`[?else]`/`[?fallback]`) |
| handle | — | the §9.3 recovery surface (`[?match]`/`[?else]`/`[?fallback]`; terminal recovery) |
| `report` | format + sink(s) | the unhandled-at-host terminal: render the err via a `formatting.md` profile and route it to one or more sinks |

**Lifecycle stages.**

| Stage | Fires when |
|---|---|
| `raise` | an `[err …]` is constructed within the body's dynamic extent |
| `propagate` | a `?`/`!` unwinds an err across a directive or function-scope boundary inside the body |
| `handle` | a `[?match]`/`[?else]`/`[?fallback]` inside the body recovers an err — observers run **before** the handler body |
| `report` | an err reaches a host boundary (top-level output / log / conversion) **unhandled** |

`observe` may attach at any stage; `enrich` attaches at `propagate`; `report` is
the unhandled-at-host terminal. Each active hook fires once per `(err, stage)`.
Nested hooks compose most-recently-entered-first (LIFO), like
`[?with-open]`/`[?with-scope]`.

**Inline surface** (grammar `[166]`):
```
[?with-error-hook
  ([observe [using FN]] | [enrich [using FN]] | [report …])+
  BODY]
```
- `[observe [using FN]]` — `FN: (err) → ignored`. `FN` MAY be impure (an effect
  sink, exempt from the §8.6 purity restrictions); its return is discarded.
  **Sugar (O3): `[observe FN]` ≡ `[observe [using FN]]`** (the `[using …]` wrapper
  is optional; both parse to the same AST).
- `[enrich [using FN]]` — `FN: (err) → err'`, run at `propagate`. **Sugar (O3):
  `[enrich FN]` ≡ `[enrich [using FN]]`.**
- `BODY` is any ProgramExpr; its value (or err) is the directive's result,
  unchanged by `observe`/`report` (and replaced only by an `enrich`'s derived
  err, which still propagates — never recovered).

**Report stage = format + sink(s).**
```
[report
  [format profile=PROFILE]        ; a formatting.md profile renders the err value
  [sink SINK+]]                   ; one or more sinks; the rendered err routes to each
```
Sink vocabulary: `[sink stderr]`, `[sink [log level=error]]`,
`[sink [http url='…' …]]`, `[sink [using FN]]` (custom). Sinks run in declaration
order. A network sink (`[sink [http …]]`) requires the `net` capability
(`security.md`); a denied or failed sink is a **hook fault**.

**Program-wide surface.** A `cx-errors.cx` `[error-pipeline …]` document
configures the hooks for a whole program (built-in + custom; selected/extended
like `cx-format.cx`):
```
[; cx-errors.cx ]
[error-pipeline
  [enrich [using [?fn ($err)
    [?modify $err . [set-attr service checkout-api] [set-attr env $DEPLOY-ENV]]]]]
  [report
    [format profile=canonical]
    [sink [log level=error]]
    [sink [using $ship-to-tracker]]]]
```

**Hook faults.** If a hook `FN` (or a sink) itself raises, the observed err's
propagation is **unaffected** — a hook MUST NOT hijack the error channel (`program-with-error-hook-003`, `program-with-error-hook-004`). The
hook fault is suppressed from the program error path and surfaced out-of-band
(impl-defined: a diagnostic / stderr); it is not a program-level err. The one
exception is the `enrich` contract: an `enrich` FN returning a *non-err* value
raises `CXER0110` on the program path, because enrich's purpose is to produce
the propagating err.

**Examples.**
```
[; observe: log every error raised in the body, then let it propagate ]
[?with-error-hook [observe [using [?fn ($err) [$log $err@code $err@message]]]]
  [?for [in $u //user] [yield [$validate $u]]]]

[; report: audit errors surfacing to the host ]
[?with-error-hook
  [report [format profile=canonical] [sink [using $audit]]]
  [$run-pipeline $input]]
```

Secret redaction (`cxdm.md` §12) applies before any `report` sink renders an
err, so a sink shipping to a remote tracker cannot leak a secret that was in
scope at the failure site.

**Observer ordering** is fixed: `handle`-stage observers run **before** the
handler body, so an observer always sees the raw caught err. The inline grammar
is `[166]`/`[166a-g]` (closed). The program-wide `[error-pipeline]` document
reuses the same clauses; its `cx-errors.cx` validation schema lands in
`schema.md` (forthcoming).

---

## §10. Integration capabilities

CX code provides five integration capability families as part of the
language. Each is normatively specified in this section.

### §10.1 Sequence-diagram visualization

#### §10.1.1 Commitment

Every well-formed CX program **MUST** be renderable to a
sequence/activity diagram per the rules in §10.1.2 (`program-viz-003`, `program-viz-020`). Renderers
**SHALL** produce structurally equal diagrams across implementations
when given the same source. Diagrams **MUST** round-trip: every
diagram produced by a conforming renderer parses back to a CX tree
that is `cx-diff`-equal to the source (`program-viz-001`, `program-viz-014`, `program-viz-020`).

The renderer is itself a CX program (`cx-stdlib/diagram`,
`spec/03-approved/stdlib/diagram.md` — RULED: DR-1/DR-2/DR-3/DR-9,
#758): the Mermaid target, DOT emission, the SVG/PNG splices and
envelopes, and the reverse-parse extractors for all three formats are
CX, and the renderer's ONLY effect is the graphviz hop, an ordinary
`cx-stdlib/process` call charged to the `subprocess` capability.
An implementation **MAY** optimize the
renderer in native code, but the observable output **MUST** match the
reference renderer's output bit-for-bit on every fixture in
`conformance/code.cxd` (gate #9; the corpus moved from the historical
`code.txt` name — trued under DRW1-7) and on the Mermaid golden
corpus the module spec names (the DR-8 bit-for-bit instrument,
captured from the pre-cutover renderer).

The §10.1.2 table is additionally COMPLETENESS-GATED (RULED: DR-5,
gate extension to gate #9): the table below, the module's sealed
rules-table data value, the golden corpus, and the §4.1 grammar
registry are diffed bidirectionally, red on drift in either
direction — every table row has a
module rule, every rule is corpus-exercised, a registry directive
outside the table refuses `cx-err:CXER0281` at top level, and every
registry directive is exactly one of: table row, registry alias
(`[?for-array]`/`[?for-map]` → the `[?for]` row), admitted
scaffolding (`[?let]`/`[?def]`/`[?const]`/`[?lib]`), nested-only
emitter (`[?http-client]`, `[?fn]` — rendered when nested, refused at
top level), or CXER0281-refused.

The SECOND renderer — the auto-detecting CFG / ERD / SEQ emitter
behind `cx code-diagram` and the playground's visualization panel — is
also `cx-stdlib/diagram` since RULED: DRW3-1 (#889): its
classification rules, its own sealed rule table, and its completeness
gate are normative in `stdlib/diagram.md` §10, not here. That module
additionally exposes `of-source`, which renders CX SOURCE TEXT in one
call and is the ONE path every diagram surface in the engine routes
through (`cx diagram`, `cx eval --target=…`, the wasm exports).

#### §10.1.2 Locked rendering rules

Each directive **MUST** render per the following table (`program-viz-002`, `program-viz-003`, `program-viz-004`, `program-viz-005`, `program-viz-006`, `program-viz-008`, `program-viz-009`, `program-viz-014`, `program-viz-015`, `program-viz-016`, `program-viz-017`, `program-viz-018`, `program-viz-019`). A directive
not listed below **SHALL** raise `cx-err:CXER0281` (UNRENDERABLE_DIRECTIVE) (`program-viz-021`).

> **Program-source surface is CX-only.** The renderer's input is a
> CX program AST parsed from CX surface syntax per §4. JSON, XML,
> YAML, TOML, and Markdown are output projections of program *results*
> (per `abi.md` `output_target`); they are not program-source inputs.
> The wasm playground gate (§11.6 gate 17) honors this constraint —
> the Source pane accepts CX only. Editor / CI tooling that wants to
> render diagrams from a non-CX source must first transform the input
> into a CX program by some other means.

| Directive | Render |
|---|---|
| `[?for]` (sequential) | Loop activation in caller's lane |
| `[?for [par]]` / `[?map [par]]` / `[?reduce [par]]` | Parallel branches |
| `[?if]` / `[?match]` | Alternative branches (predicate at branch point); a `[case [err …] …]` arm renders the recovery branch |
| `[?retry]` | Wrapped activation with retry-annotation badge |
| `[?timeout]` / `[?circuit-breaker]` / `[?fallback]` / `[?rate-limit]` / `[?bulkhead]` | Wrapped activation with policy-annotation badge |
| `[?http-service]` | Endpoint with `[resource]` children as message handlers |
| `[?worker]` | Independent swimlane |
| `[?channel]` | Channel lane between workers |
| `[?send]` / `[?receive]` / `[?try-send]` / `[?try-receive]` | Arrows between swimlanes |
| `[?select]` | Multi-arrow choice point |
| `[?async]` | Detached activation in a new swimlane |
| `[?await]` / `[?await-all]` / `[?await-any]` / `[?await-race]` | Synchronization barrier |
| `[?cancel]` | Cancellation arrow + barrier |
| `[?pipe]` | Pipeline stages: input → stage₁ → … → result (RULED: DRW1-3 — a truing to long-shipped renderer behavior, not a new rule) |

#### §10.1.3 Bidirectional editing

Renderers **SHOULD** support bidirectional editing — diagram edits
mapped back to source edits. Edits that map to valid AST
transformations **MUST** round-trip cleanly. Edits that do not (e.g.
reordering positional children of a directive) **MUST**
be rejected in the diagram UI with a pointer to the source location.

The canonical AST is always the source of truth; the diagram is a
projection.

#### §10.1.4 Reference renderer

The reference renderer ships three packaging formats sharing
one renderer core:

1. **CLI:** `cx diagram <file>` emits SVG, PNG, or Mermaid output.
 Flags **MUST** support: `--format {svg|png|mermaid}`, `--direction
 {lr|tb}`, `--detail {full|condensed}`.
2. **Web component:** `<cx-diagram src="...">` **MUST** render
 client-side without server round-trip.
3. **LSP CodeLens:** the CX language server **MUST**
 expose per-directive "render diagram" CodeLens entries that open
 the web component inline.

#### §10.1.5 Errors

| Code | Symbolic name | When |
|---|---|---|
| `cx-err:CXER0281` | UNRENDERABLE_DIRECTIVE | Directive shape outside §10.1.2 |

---

### §10.2 Resilience directives

Resilience directives wrap an inner body and apply a policy to its
evaluation. They **MUST** compose by nesting (`program-compose-001`, `program-compose-002`); the outermost directive
runs first (its policy sees the policies of inner directives).

Errors from inner bodies remain CX `[err …]` values; resilience
policies catch and decide per-policy whether to retry, fail, fall
back, or pass through. On terminal failure, every resilience
directive **MUST** emit a structured `[err …]` (`program-retry-003`, `program-timeout-002`, `program-cb-002`, `program-ratelimit-002`, `program-bulkhead-002`) per §10.2.7.

#### §10.2.1 `[?retry]`

```
[?retry
 max=INT ; required, > 0
 backoff=STRATEGY ; default exponential
 delay=DURATION ; default 100ms
 jitter=MODE ; default equal
 [on PREDICATE] ; default fn($e){true}; retry iff truthy
 BODY ; trailing positional, required
]
```

Evaluates `BODY`. If `BODY` returns `[err …]`, the implementation
**MUST** invoke the `[on …]` predicate with the err (`program-retry-004`). If it returns
truthy and the attempt count is < `max`, sleep for the backoff-
computed delay (§10.2.1.1) and retry. Otherwise return the err to the
caller wrapped as `cx-err:CXER0140`.

**`retry-after=` on the err is honored (RULED: #728 CK-8).** When the err
about to be retried carries a `retry-after=` attribute — a duration, or an
absolute instant taken relative to `now` — the delay before the next attempt
is the LARGER of the backoff-computed delay and that value. This is the same
attribute `[?rate-limit]` already emits on `CXER0151` (§10.2.5), so a
rate-limited body and a rate-limiting server speak to the retry loop in one
word. The directive names no protocol: a caller that receives an HTTP
`429`/`503` `[response]` with a `Retry-After` header (a VALUE, never an err —
`http.md` §2.4) puts it on the err it returns, and the loop does the rest.

> **Implementation status (honest, #1331):** `backoff=` / `delay=` /
> `jitter=` and the §10.2.1.1 computation are implemented. The elapsed wait
> is pinned by `program-retry-011` … `program-retry-013` against the engine
> clock, and that it is a REAL suspension by a wall-clock floor in the
> implementation's own in-module tests. The `retry-after=` rule in the
> paragraph above is **not** implemented yet: the evaluator computes `D(N)`
> and does not read the attribute. That half is RULED: #728 CK-8 and lands
> with the connector campaign (#1334).

##### §10.2.1.1 The backoff computation

`max` counts ATTEMPTS, not retries: `max=3` runs `BODY` at most three
times, with at most two waits between them. **No wait precedes the
first attempt.** Number the waits from 1, so wait *N* is the one taken
after attempt *N* failed and before attempt *N+1*.

**Backoff strategies.** `backoff=` selects the pre-jitter delay `B(N)`.
`delay=` is its unit (default `100ms`); `fib` is the Fibonacci sequence
with `fib(1) = fib(2) = 1`.

| `backoff=` | `B(N)` | at `delay=100ms`, N = 1, 2, 3, 4 |
|---|---|---|
| `constant` | `delay` | 100ms, 100ms, 100ms, 100ms |
| `linear` | `delay × N` | 100ms, 200ms, 300ms, 400ms |
| `exponential` (default) | `delay × 2^(N-1)` | 100ms, 200ms, 400ms, 800ms |
| `fibonacci` | `delay × fib(N)` | 100ms, 100ms, 200ms, 300ms |

Every strategy therefore yields exactly `delay` for the first wait —
`delay=` is the *first* backoff, not a scaling constant chosen per
strategy.

**Jitter modes.** `jitter=` maps `B(N)` to the wait actually taken,
`D(N)`. `L` is the previous wait taken, and `L = delay` before the
first wait. `uniform(a, b)` is a uniform draw over the closed
nanosecond interval [a, b], and is `a` whenever `b ≤ a`.

| `jitter=` | `D(N)` |
|---|---|
| `none` | `B(N)` |
| `full` | `uniform(0, B(N))` |
| `equal` (default) | `B(N)/2 + uniform(0, B(N)/2)` |
| `decorrelated` | `uniform(delay, L × 3)` — ignores `B(N)` |

Both enumerations are CLOSED: a `backoff=` or `jitter=` name outside the
table, and a `delay=` that is not a DURATION, are `cx-err:CXER0100` at the
directive rather than a silent fall back to the default — a misspelled
strategy must not present as a working retry with the wrong curve.

With the `random` grant the draw comes from the implementation's
ambient PRNG; with none it is the midpoint of its interval, so a program
granted no `random` is deterministic, as §6.5.1's row (a) states for every
PRNG draw (STREAM-1, cx-private#1816;
`program-retry-1816-jitter-without-random-grant-is-deterministic`). Jitter
charges **no** capability — a missing grant changes the draw, never refuses
it — and `[?retry]` adds no effect point of its own; §6.5.1 charges the
capability of the wrapped work to the wrapped work, never to the
combinator.

**The cap.** `B(N)` and `D(N)` are computed in signed 64-bit
nanoseconds and **MUST** saturate: a value larger than the greatest
representable DURATION is clamped to it, never wrapped, so a large
`max` under `exponential` produces a very long wait rather than a
negative one. A value below `0` is clamped to `0`; `delay=0` therefore
means "retry immediately" under every strategy and every jitter mode.

**`retry-after=` raises the wait, never lowers it.** `D(N)` is the wait
the two tables above compute. Where the err about to be retried carries
a `retry-after=` attribute, §10.2.1's rule applies on top of it and the
wait actually taken is `max(D(N), retry-after)`.

**The wait is a real wait.** The implementation **MUST** actually
suspend for `D(N)` before the next attempt — a `[?retry]` that loops
without waiting is the retry storm the directive exists to prevent —
and **MUST** advance the engine clock the resilience band reads
(§10.2.2) by the same amount, so a `reset=`/`window=`/`per=` interval
nested under a retry observes the time the retry burned (`program-retry-011`, `program-retry-012`).

The wait has **no** mock opt-in — `[?retry]` takes it the way a bare
`[?sleep DUR]` takes one, and dispatches the same three ways. Under a
cooperative scheduler (`[?test-concurrent]`) it is a yield: the scheduler
advances the clock and resumes the task, so sibling tasks interleave and the
elapsed clock is their maximum rather than their sum. Inside a spawned
`[?async]` future it suspends for real but does **not** move the shared
engine clock, again as a bare `[?sleep DUR]` does not — a future running
concurrently may not advance a clock other readers share, and parking it on
the logical timeline instead would hand that future back the no-delay retry
storm this section exists to close. Everywhere else it advances the clock and
suspends.

#### §10.2.2 `[?timeout]`

```
[?timeout DURATION ; positional 1, required
 BODY ; trailing positional, required
 [on-timeout EXPR] ; optional
]
```

Evaluates `BODY` with a hard deadline. If `BODY` completes within
DURATION, its result is returned. If DURATION elapses, the
implementation **MUST** issue `[?cancel]` to `BODY` (`program-timeout-002`, `program-timeout-003`, `program-timeout-008`) (cooperative per
§10.5.4) and return: the `[on-timeout EXPR]` clause's expression
evaluated if present; otherwise
`[err code=cx-err:CXER0141 elapsed=DURATION]`.

> **Implementation status (honest, #96):** the deadline is enforced against
> **logical time** — a `[?sleep DUR mock]` in `BODY` advances the clock and trips
> the timeout. A body that blocks on **real wall-clock** time (a bare
> `[?sleep DUR]`, a blocking syscall) is **not** interrupted today: it runs to
> completion and its value is returned even past DURATION, because real-time
> cooperative cancellation requires the production scheduler (§10.5.4), which is
> not yet wired on the default eval path. Do not rely on `[?timeout]` as a
> production deadline against real-time-blocking work until that lands.

#### §10.2.3 `[?circuit-breaker]`

```
[?circuit-breaker
 threshold=RATIO ; required, 0.0–1.0
 window=DURATION ; required, rolling-window length
 reset=DURATION ; required, half-open delay after trip
 min-samples=INT ; default 10
 name=STR ; optional, state-identity key (§10.2.7)
 BODY ; trailing positional, required
]
```

Three states: closed (passes through), open (rejects with
`cx-err:CXER0150`), half-open (allows one probe).

- **Closed → open** when failure ratio in the rolling `window`
 exceeds `threshold`, with at least `min-samples` recorded.
- **Open → half-open** after `reset` elapses.
- **Half-open → closed** if probe succeeds.
- **Half-open → open** if probe fails.

When open, the directive **MUST** return
`[err code=cx-err:CXER0150 until=INSTANT]` without invoking BODY (`program-cb-012`, `program-cb-002`).

#### §10.2.4 `[?fallback]`

```
[?fallback
 PRIMARY ; positional 1, required
 [recover-with SECONDARY] ; required
]
```

Evaluates PRIMARY. If PRIMARY returns `[err …]`, evaluates SECONDARY
and returns its value (which may itself be `[err]` — `[?fallback]`
does not wrap that case). Otherwise returns PRIMARY's value.

**`$err` is bound in `SECONDARY` (normative, O2).** Inside the `[recover-with
SECONDARY]` scope, `$err` is bound to PRIMARY's `[err …]` value, so recovery can
introspect the failure — `[?fallback [$store $rec] [recover-with [response
status=500 reason=$err/@message]]]`. This makes `[?fallback]` the err-**aware**
recovery combinator (the `recoverWith` of the recovery ladder: `[?else]` §8.13 for
don't-care value-or-default · `[?fallback [recover-with …]]` for err-aware recover
with `$err` bound and success passing through · `[?match]` §8.2 for multi-way
dispatch — minimal and non-overlapping). On the success path `$err` is not bound
(SECONDARY is not evaluated; the default is lazy).

#### §10.2.5 `[?rate-limit]`

```
[?rate-limit
 max=INT ; required, > 0
 per=DURATION ; required
 name=STR ; optional, state-identity key (§10.2.7)
 BODY ; trailing positional, required
]
```

Token-bucket rate limiting. Permits at most `max` invocations per
`per` window. If the limit is exceeded, returns
`[err code=cx-err:CXER0151 retry-after=DURATION]` where DURATION is
the time until a token frees.

#### §10.2.6 `[?bulkhead]`

```
[?bulkhead
 max-concurrent=INT ; required, > 0
 queue=INT ; default 0
 name=STR ; optional, state-identity key (§10.2.7)
 BODY ; trailing positional, required
]
```

Bounds concurrent invocations. If `max-concurrent` permits are in
use and the `queue` is full, returns `[err code=cx-err:CXER0152
max=INT]`. Queued requests wait FIFO for an available concurrency permit.

> **EXPERIMENTAL — implementation status (honest, #96).** Only the
> immediate-reject path is production-real (`CXER0152` when saturated). The two
> distinctive features are not: (1) the bounded `queue=`/backpressure (FIFO
> wait-for-slot) engages **only under the cooperative scheduler**
> (`[?test-concurrent]`); in ordinary eval and the real `spawn`/reactor paths a
> saturated bulkhead immediately rejects, it does not queue. (2) the slot
> acquire is a non-atomic read-modify-write, so the cap is **not reliably
> enforced under real thread contention** (a shared named bulkhead across
> parallel workers can exceed `max-concurrent` via lost updates). For production
> load-shedding prefer `[?rate-limit]` (§10.2.5) or a buffered `[?channel]`.

**Not the `[par]` bounding mechanism (#94).** `[par]` now owns its width as a
bounded worker pool — `[par N]` / `[par max]`, default `ncpu` — so a
`[using …]` body no longer needs a `[?bulkhead]` wrap to cap fan-out, and the
old `CXLS005` "wrap in bulkhead" lint is retired. A same-source-text
`[?bulkhead]` shared across parallel workers still shares its in-flight + queue
state per §10.2.7 (subject to the contention caveat above). See §8.10.5
(`[?map]`) and §8.10.6 (`[?reduce]`).

#### §10.2.7 Common parameters

**DURATION syntax.** `Nus | Nms | Ns | Nm | Nh` (e.g. `100ms`,
`30s`). Negative or non-parseable durations (`program-timeout-004`, `program-retry-016`) **MUST** raise
`cx-err:CXER0100` (PARSE_ERROR).

**Backoff and jitter** are parameters of `[?retry]` alone; the strategy
table, the jitter table and the saturation rule are normative in
§10.2.1.1.

**Error code matrix.**

| Code | Symbolic | Carrier attrs/clauses |
|---|---|---|
| `cx-err:CXER0140` | RETRY_EXHAUSTED | `attempts=INT [cause [err …]]` |
| `cx-err:CXER0141` | TIMEOUT | `elapsed=DURATION` |
| `cx-err:CXER0150` | BREAKER_OPEN | `until=INSTANT` |
| `cx-err:CXER0151` | RATE_LIMITED | `retry-after=DURATION` |
| `cx-err:CXER0152` | BULKHEAD_FULL | `max=INT` |

**State identity (stateful directives).** `[?circuit-breaker]`,
`[?rate-limit]`, and `[?bulkhead]` carry state across invocations.
State is keyed by the *lexical position* of the directive's
source-text occurrence: every evaluation of the same source-text
node — including iterated evaluation inside `[?for]` or
`[?map [par]]` — observes and updates the same state instance. Two
directives at distinct source-text positions are independent.

Each of these three directives accepts an optional common parameter:

```
name=STR ; default: lexical position
```

When `name=` is present, state identity is keyed by the string
instead of by lexical position. Two source-text positions with the
same `name` share state; this is the mechanism for cross-position
sharing (e.g. one rate-limit budget enforced by callers in different
modules). The string is the attribute's EVALUATED value: a computed
`name=$x` keys one state per value `$x` takes, exactly as a literal of
that string does, and shares it with that literal
(`program-cb-010-computed-name-keys-by-value`,
`program-cb-011-computed-name-shares-with-the-literal`,
`program-ratelimit-004-computed-name-keys-by-value`); a `name=` that does
not reduce to a scalar refuses `cx-err:CXER0100`
(`program-ratelimit-005-non-scalar-name-refused`). When `name` is absent,
lexical-position keying applies as above.

Implementations **MUST** make `name=` collision across the same
program evaluate as a *single* shared state instance (`program-cb-011`, `program-cb-010`) regardless of
source position. Implementations **MAY** scope state to the current
evaluation context (one CX program invocation); state **MUST NOT**
persist across program invocations except via explicit external
storage outside the language semantics (`program-cb-013`, `program-cb-014`).

#### §10.2.8 Composition

Resilience directives **MUST** nest (`program-matrix-001`, `program-compose-001`). Standard composition reads
top-down:

```cx
[?retry max=3
 [?timeout 10s
 [?circuit-breaker threshold=0.5
 [?http-client target="..." method="get"]]]]
```

Reading: retry up to 3 times a 10s-timeout-bounded call gated by a
50% circuit-breaker. If the breaker opens, retry sees
`[err code=cx-err:CXER0150]` and decides whether to keep retrying
(default `[on …]` predicate returns truthy → yes; user can scope by
overriding `[on …]`).

---

### §10.3 Services and clients

Service definitions are CX shapes. Resource definitions are
children. Request and response are CX values with locked schemas.
The full service definition **MUST** be queryable, transformable,
and visualizable per §10.1 (`program-svc-026`, `program-viz-014`).

#### §10.3.1 `[?http-service]`

```
[?http-service on=PROTOCOL port=INT name=STRING
 [tls TLS-CONFIG] ; optional (structured token)
 read-timeout=DURATION ; default 30s
 write-timeout=DURATION ; default 30s
 max-body-bytes=INT ; default 10485760 (10 MiB)
 max-connections=INT ; default 1000
 grace-period=DURATION ; default 30s
 (resource-children)
]
```

PROTOCOL **MUST** be `http` (`program-svc-023`). Other protocols are out of scope per
§1.2. `max-body-bytes=` is a byte count ≥ 0: a negative value is refused where
the declaration is read (`cx-err:CXER0001`, the code every malformed
`[?http-service]` slot carries) and is never read as "no cap"
(`program-svc-027`; cx-home/cx-platform-net#1; RULED: STREAM-1). The bare name `service` is reserved for a future broader
concept covering auth/identity/secrets/state across environments.

The directive starts a listener and returns a service handle. The
handle **MUST** be observable via `[?service-handle name=N]` (`program-svc-021`). The
service runs until `[?stop $handle]` or process shutdown.

#### §10.3.2 `[resource]`

```
[resource
 [METHOD PATH] ; METHOD ∈ get|post|put|patch|delete|head|options
 produces=MIME ; default application/cx
 consumes=MIME ; default */*
 [auth EXPR] ; optional
 HANDLER ; trailing positional, required
]
```

PATH **MUST** support `:name` parameter binding (`program-svc-024`, `program-svc-003`) (e.g.
`/users/:id` exposes `$request/path-params/id` to the handler).
Multiple `:name` parameters are permitted. The PATH grammar is
otherwise opaque to CX code — the implementation **MAY** support any
PATH dialect supported by the underlying HTTP server.

#### §10.3.3 Request and response

```cx
[request method=GET path='/users/42'
 [path-params ...]
 [query-params ...]
 [headers [header name=Accept value='application/cx']]
 [body $body]]

[response status=200
 [headers ...]
 [body $body]]
```

Both shapes are normative. The `body` child holds the parsed request
body when `consumes=` permits. Response `status` **MUST** be a
valid HTTP status code (100–599) (`program-svc-025`); other values raise
`cx-err:CXER0165` (INTERNAL_ERROR).

Two `[header …]` children of one response naming the same header **fold to
the last**, except `Set-Cookie`, which is emitted as **repeated header
fields in the order written** (RFC 6265 §3: *"servers SHOULD NOT fold
multiple Set-Cookie header fields into a single header field"* — a cookie
value may contain a comma, so the comma-join is not reversible for it).
A login that mints a session cookie and its CSRF companion therefore sets
both; before this was stated, it set whichever came second
(RULED: 1394-a — **flagged for the owner**).

#### §10.3.4 `[?http-client]`

```
[?http-client target=URL
 [resilience [DIRECTIVE...]] ; resilience wrap applied to every call
 timeout=DURATION ; default 30s, per-request
 [tls TLS-CONFIG] ; optional
]
```

Returns a client value `$c`. Operations:

| Operation | Signature |
|---|---|
| GET | `[?pipe $c [$get _ PATH]]` |
| POST | `[?pipe $c [$post _ PATH BODY]]` |
| PUT | `[?pipe $c [$put _ PATH BODY]]` |
| DELETE | `[?pipe $c [$delete _ PATH]]` |
| Generic | `[?pipe $c [$request _ METHOD PATH OPTS]]` |

The client is the `_` hole of each call, the `[?pipe]` form of §8.9 (the
infix pipe and the paren-call are retired) *(STREAM-1, cx-core-code#66;
`program-svc-001` … `program-svc-005`)*.

Each operation **MUST** return `[response …]` on success or
`[err …]` on failure (`program-svc-001`, `program-svc-015`). Failures map to the §10.3.6 error codes.

#### §10.3.5 Service lifecycle

`[?http-service]` starts a listener at the named port. `[?stop $handle]`
initiates graceful shutdown — drains in-flight requests for up to
`grace-period`, then force-closes. `[?wait-for service=$handle]`
blocks until the service terminates. Service termination is also
triggered by process SIGTERM/SIGINT.

During shutdown drain, new requests **MUST** be rejected with HTTP
503 (`cx-err:CXER0166`) (`program-svc-014`).

#### §10.3.6 Error codes

Server-side (returned as `[response status=N [body [err code=cx-err:CXERnnnn ...]]]`):

| HTTP | Code | Symbolic | When |
|---|---|---|---|
| 400 | `cx-err:CXER0160` | BAD_REQUEST | Malformed body or path-param parse failure |
| 401 | `cx-err:CXER0161` | UNAUTHORIZED | `[auth …]` returned err |
| 404 | `cx-err:CXER0162` | NOT_FOUND | No resource matched path + method |
| 408 | `cx-err:CXER0163` | REQUEST_TIMEOUT | `read-timeout=` exceeded |
| 413 | `cx-err:CXER0164` | PAYLOAD_TOO_LARGE | Body > `max-body-bytes=` |
| 500 | `cx-err:CXER0165` | INTERNAL_ERROR | Unhandled err in handler body |
| 503 | `cx-err:CXER0166` | SHUTTING_DOWN | Service in shutdown drain |

Client-side:

| Code | Symbolic | When |
|---|---|---|
| `cx-err:CXER0180` | CONNECTION_REFUSED | TCP connect failure |
| `cx-err:CXER0181` | TLS_HANDSHAKE_FAILED | TLS negotiation failed |
| `cx-err:CXER0182` | INVALID_RESPONSE | Server response could not be parsed |

---

### §10.4 Concurrency

CX code ships single-process concurrency: workers as
goroutines/threads, channels as in-process queues. Cross-process /
cross-node transport is out of scope per §1.2.

Channels are the canonical spelling of the in-process (mem) column of
the platform's one delivery concept — see the delivery concept spec
([`delivery.md`](../core/delivery.md) §3; RULED:
U1.1a–U1.15a) — not an independent mechanism. Their semantics are
defined here and cited there.

#### §10.4.1 `[?channel]` and `[?subscribe]`

```
[?channel name=NAME buffer=INT]
[?channel name=NAME sharing=independent retention=(latest|window) keep=INT]
```

Declares an in-process stream. Each evaluation declares its own
stream: NAME labels it and is not its identity, so two declarations
with one name are two channels and a value sent on one is never
received from the other (a re-declaration of a live NAME answers a
handle keyed `NAME#k`; cx-core-code#121; RULED: STREAM-1). The default point is the classic
channel — `sharing=group` (each value delivered to exactly one
receiver), `retention=none`, bounded blocking buffer — spelled exactly
as before: `buffer=` is the buffer size (≥ 0); a 0-buffer channel is
synchronous (rendezvous between sender and receiver). FIFO semantics
per §10.4.5.

`sharing=independent` declares a fan-out stream (RULED: U1.11a):
consumers subscribe (below) and each holds its own cursor. It requires
`retention=latest` (each subscription holds at most the newest
undelivered value — drop-oldest; the in-process coalescing point,
delivery.md §6) or `retention=window keep=K` (K ≥ 1; the last K
messages replay to a new or lagging subscription). On a fan-out stream
`[?send]` NEVER blocks on consumers (`program-conc-023`, `program-conc-021`) — the window is retention, not
flow — and `buffer=` is not accepted. Invalid combinations
(`sharing=independent retention=none`, `sharing=group` with
`retention=`/`keep=`, `buffer=` with `sharing=independent`) refuse at
declaration with `cx-err:CXER0217` (CHANNEL_POLICY).

```
[?subscribe from=CH from-pos=INT]
```

`[?subscribe]` returns a subscription (the delivery contract,
delivery.md §4) on a `sharing=independent` channel; on a group channel
it refuses with `CXER0217` (group consumers receive directly, as
always). The default anchor is the head (live); the optional
`from-pos=` resumes within the retained window. A cursor below the
window — at subscribe time or because the consumer lagged behind
`keep=K` — is a loud typed gap: `cx-err:CXER0218` (STREAM_GAP),
carrying the current window floor; the consumer re-subscribes
(re-seeds). This is the `resume-below-retention` refusal class
(delivery.md §4). A subscription is closeable; closing the channel
terminates its subscriptions with CHANNEL_CLOSED after drain.

#### §10.4.2 `[?send]` and `[?try-send]`

```
[?send EXPR to=CH]
[?try-send EXPR to=CH timeout=DURATION]
```

`[?send]` blocks when the buffer is full; returns `[ok]` once
buffered. Returns `[err code=cx-err:CXER0200]` (CHANNEL_CLOSED)
if CH is closed at call time.

`[?try-send]` is identical except it returns
`[err code=cx-err:CXER0201]` (SEND_TIMEOUT) if the buffer
doesn't free within DURATION.

#### §10.4.3 `[?receive]` and `[?try-receive]`

```
[?receive from=CH]
[?try-receive from=CH timeout=DURATION]
```

`[?receive]` blocks on an empty channel; returns the next buffered
value. Returns `[err code=cx-err:CXER0200]` (CHANNEL_CLOSED) if
the channel is closed and drained.
It blocks the same in the top-level program as in a `[?worker]`
(cx-core-code#115; RULED: STREAM-1). When nothing can ever serve
the wait — no worker is alive, or every live worker is itself parked
in a channel wait with none leaving it (a deadlock) — the receive
answers `[err code=cx-err:CXER0202]` and a blocked `[?send]` leaves
its value queued and answers `[ok]`, never a hang.

`[?try-receive]` is identical except it returns
`[err code=cx-err:CXER0202]` (RECV_TIMEOUT) if no value arrives
within DURATION.

`CH` in `[?receive]`/`[?try-receive]` is any value satisfying the
delivery subscription contract
([`delivery.md`](../core/delivery.md) §4; RULED: U1.2a,
U1.5a): a channel, a `[?subscribe]`/`[?monitor]` subscription, a
fabric subscription, a store-feed subscription, a live-mode observe
handle, an io watch handle. Closed-and-drained is reported uniformly
as a refusal class — CHANNEL_CLOSED for channels; each module's own
terminal code per its spec. A value not satisfying the contract →
`cx-err:CXER0100` at the call.

```
[?receive from=X max=INT deadline=DURATION]
```

With `max=N` (N ≥ 1), `[?receive]` is the batched form (RULED:
U1.12a): it returns a **sequence** of 1..N messages — whatever
arrived before the optional `deadline=` expired (waiting indefinitely
without one). Deadline expiry with zero messages returns the **empty
sequence** (a value, not a fault — an empty batch is a normal
outcome). `deadline=` requires `max=`; the single-message wait with a
timeout fault remains `[?try-receive]`, unchanged.

#### §10.4.4 `[?close]`

```
[?close CH]
```

Marks the channel closed. Subsequent `[?send]` calls **MUST** fail (`program-conc-003`)
with CHANNEL_CLOSED. Subsequent `[?receive]` calls drain buffered
values, then **MUST** receive CHANNEL_CLOSED (`program-conc-004`). `[?close]` on an
already-closed channel **MUST** return (`program-conc-007`)
`[err code=cx-err:CXER0203]` (CHANNEL_ALREADY_CLOSED). `CH` is any
subscription-contract value; closing runs each instance's own
`on-close` semantics, idempotent (RULED: U1.2a).

#### §10.4.5 Ordering guarantee

Channels **MUST** preserve FIFO ordering per producer-consumer pair (`program-conc-008`, `program-conc-018`).
With multiple producers, per-producer FIFO is preserved; there is
no global ordering across producers.

#### §10.4.6 `[?worker]`

```
[?worker name=NAME BODY]
[?worker name=NAME inherit-context=false BODY]
```

Starts a worker that runs concurrently with siblings in the same
enclosing scope. The trailing positional `BODY` runs to completion
(normal return, panic, or cancellation). Worker terminal state
**MUST** be observable (`program-conc-009`, `program-conc-011`, `program-conc-028-monitor-lifecycle`).

The body is spawned with a **snapshot of the spawning thread's
active dynamic context** (the `[?with-scope]` context, §8.10.8)
taken at spawn time — a *copy*, isolated from the parent thereafter, so structured-log fields (request-id / trace) active
at spawn carry into the worker without hand-threading. Pass
`inherit-context=false` to start the body with an **empty** context.
Capture is in-process only (it does not cross a *process* boundary.

**Lexical-scope capture-at-spawn.** The body also runs against a
**copy of the spawning thread's lexical scope** — the program's
`[?def]`s, `[?const]`s and imported module members as they stand at
the spawn. A `[?def]`, `[?const]` or `[?lib]` evaluated inside the
body registers in that copy: it is visible to the body, to the
callables the body defines, and to bodies the body itself spawns —
and to nothing else. It is not visible to the program after the body
returns, nor to sibling bodies, and definitions the program makes
after the spawn are not visible to the body. A callable defined
before the spawn and invoked from the body resolves its free names
in the body's copy.

Worker observability:

- `[?worker-handle name=N]` returns a handle (or
 `[err code=cx-err:CXER0222]` — WORKER_NOT_FOUND if no such
 worker exists).
- `[?wait-for worker=$h]` blocks until the worker terminates;
 returns the worker's terminal value or `[err]`.
- `[?cancel worker=$h]` requests cancellation per §10.5.4.

**Program exit (rule EV-WORKER-EXIT, §14.4 — stream 22 W4):** at
top-level return the runtime CANCELS every live worker and DRAINS to
quiescence before exiting. A body parked at a §10.5.4 cancellation
point terminates CANCELLED (its post-park effects never run); a body
with no cancellation point runs to completion (cancellation is
cooperative — its effects land; it is never orphaned or silently
killed). Exit is deterministic: no worker outlives the program. A
non-cancellable infinite body therefore hangs exit — by construction,
and visibly.

#### §10.4.6a `[?monitor]`

```
[?monitor $h]
```

Returns a subscription (the delivery contract,
[`delivery.md`](../core/delivery.md) §4; RULED: U2.1a) of
the worker's lifecycle events, delivered in order: `[spawned name=…]`,
`[cancelled name=…]`, `[panicked name=… [err …]]`,
`[done name=… value=…]`. A terminal event
(`cancelled`/`panicked`/`done`) is always the last; the subscription
then reports closed-and-drained. A batch `[?receive … max=N]` over a
monitor that collects nothing because the subscription is drained or
closed answers `CXER0200`, exactly as the channel batch form does; a
batch that collected events returns them and the terminal condition
surfaces on the next receive. A `deadline=` that expires on a live
worker with nothing collected answers the empty sequence — that is
waiting, not a terminal. **Monitoring an already-terminated
worker delivers its terminal event immediately** — supervision is
race-free by construction (there is no window in which a death goes
unobserved). Multiple monitors on one worker each receive the full
event sequence (fan-out). `[?wait-for]` is the degenerate
monitor-then-receive and is unchanged. Monitor subscriptions compose
with `[?select]` (§10.4.7) — a supervisor waits on N workers'
terminal events, its control channel, and a `sched` backoff timer in
one `[?select]`. RAII (§10.5.7.1) is unchanged: closing a monitored
worker's handle cancels-and-joins it, and the monitor observes
`[cancelled]`.

#### §10.4.7 `[?select]`

```
[?select
 [case [from CH $msg] HANDLER]
 [case [from CH $msg] HANDLER]
 [case [to CH EXPR] HANDLER]
 [case [timeout DURATION] HANDLER]
]
```

`[?select]` evaluates all `[case …]` clauses concurrently and
proceeds with the first to become ready. HANDLER follows the clause;
a handler inside the clause (`[case [from CH $msg HANDLER]]`) is
refused (`cx-err:CXER0001`), never a case that cannot fire
(cx-core-code#120; RULED: STREAM-1). A receive case on a closed,
drained channel is ready at once and binds the CHANNEL_CLOSED err
(`cx-err:CXER0200`) to `$msg` (cx-core-code#119). Inside a
`[?worker]` the select blocks until a case is ready, the timeout
case's DURATION elapses, or cancellation wins (`cx-err:CXER0260`). When multiple cases are
ready simultaneously, selection **MUST NOT** be deterministically
biased toward source order (`ev-select-fair-001`) (rule EV-SELECT-FAIR, §14.4 — the
fixture-checkable form; the reference implementation uses
uniform-random selection, and the uniform-DISTRIBUTION test protocol
is reference-only per §11.4's partition — a distribution cannot
be asserted by a conformance fixture, non-deterministic-bias can).
Timeout cases become ready when their timer elapses;
they **SHALL NOT** race (`program-conc-042`, `program-conc-015`) with channel cases that are already ready
at entry.

A `[case [from X $msg] H]` accepts any subscription-contract value
([`delivery.md`](../core/delivery.md) §4; RULED: U1.5a),
mixed freely in one `[?select]` — waiting on a channel and a fabric
subscription at once is one `[?select]`, not a poll loop.

A send case (RULED: U1.15a) — `[case [to CH EXPR] HANDLER]` — becomes
ready when `[?send EXPR to=CH]` would not block. `EXPR` is evaluated
**once, at `[?select]` entry** (before blocking); on selection the
value is sent and HANDLER runs. Send cases participate in the same
EV-SELECT-FAIR selection among ready cases; a send case on a closed
channel is ready and its selection yields the CHANNEL_CLOSED err to
the handler's scope. On a rendezvous channel (`buffer=0`) a send case is
ready while a receiver is waiting on the channel — a blocked
`[?receive]` or another `[?select]`'s receive case
(cx-core-code#117).

#### §10.4.8 Error codes

| Code | Symbolic | When |
|---|---|---|
| `cx-err:CXER0200` | CHANNEL_CLOSED | Receive from drained closed channel; send to closed channel |
| `cx-err:CXER0201` | SEND_TIMEOUT | `[?try-send]` buffer-full timeout |
| `cx-err:CXER0202` | RECV_TIMEOUT | `[?try-receive]` empty timeout |
| `cx-err:CXER0203` | CHANNEL_ALREADY_CLOSED | Second `[?close]` on same channel |
| `cx-err:CXER0217` | CHANNEL_POLICY | Invalid axis combination at `[?channel]`/`[?subscribe]` declaration (§10.4.1; RULED: U1.11a) |
| `cx-err:CXER0218` | STREAM_GAP | Subscription cursor below the retained window (`keep=K`); re-subscribe to re-seed (§10.4.1) |
| `cx-err:CXER0220` | WORKER_PANIC | Worker body raised unhandled err |
| `cx-err:CXER0221` | WORKER_CANCELLED | Worker terminated via `[?cancel]` |
| `cx-err:CXER0222` | WORKER_NOT_FOUND | `[?worker-handle]` lookup miss |

---

### §10.5 Async / await

Lightweight futures for fire-and-forget and parallel-await
patterns. Async **MUST** compose with resilience and concurrency (`program-async-015`, `program-async-023`)
directives.

#### §10.5.1 `[?async]` and futures

```
[?async EXPR]
[?async EXPR inherit-context=false]
```

Evaluates EXPR in a new asynchronous context and returns immediately
with a future value:

```cx
[future id=ID state=STATE created=INSTANT
 value=VALUE # present when state = done
 [cause [err ...]] # present when state = failed
 cancel-reason=STRING] # present when state = cancelled
```

Future state machine:

```
pending → running → done (EXPR completed normally)
 → failed (EXPR raised [err])
 → cancelled (cancellation observed and honored)
```

Terminal states (`done`, `failed`, `cancelled`) **MUST** be
observable via `[?await]` (`program-async-001`, `program-async-002`, `program-async-004`). Once terminal, a future's state
**SHALL NOT** change (`program-async-020`).

**Execution substrate (normative — rule EV-ASYNC-SPAWN).** Spawn is
**eager**: evaluation of the body begins without requiring any `[?await]`,
and **fire-and-forget completion is guaranteed** — a spawned body that is
never awaited still runs to a terminal state before top-level program
return (subject only to the §10.5.4 cancellation contract). Cancelling the body that
spawned a future does not cancel the future (program-timeout-012b); a
parent that means to take its children with it holds them in `[?with-open]`
(§10.5.7.1, program-timeout-013) *(RULED: STREAM-1)*. A substrate
that defers the body until an await (lazy evaluation-on-demand) is
**non-conforming**: `[?async [ship $order]]` with no await MUST still ship
the order. Worker-pool SIZING is an implementation concern
(`CX_WORKER_THREADS`, `misc/cli.md`); the spawn discipline above is not —
no environment value may select a lazy substrate.

**Dynamic-context capture-at-spawn.** EXPR is spawned
with a **snapshot of the spawning thread's active dynamic context**
(the `[?with-scope]` context, §8.10.8) taken at spawn time: the async
body starts with a *copy* of the active context and is **isolated**
from the parent thereafter — context mutations on either side do not
cross. So a `log/*` emitted inside an `[?async]` body carries the
request-id / trace fields active when it was spawned, without
hand-threading. Pass `inherit-context=false` to spawn EXPR with an
**empty** context instead. Capture is in-process only (it does not
cross a *process* boundary.

**Lexical-scope capture-at-spawn.** EXPR runs against a copy of the
spawning thread's lexical scope taken at spawn, under the same rule
as a `[?worker]` body (the `[?worker]` section): a `[?def]`,
`[?const]` or `[?lib]` inside EXPR is scoped to EXPR and is not
visible to the program after the future completes.

#### §10.5.2 `[?await]` and barriers

```
[?await $f]
[?await $f timeout=DURATION]
[?await-all FUTURES]
[?await-any FUTURES]
[?await-race FUTURES]
```

- `[?await $f]` blocks until `$f` is terminal. Returns `$f@value` on
 done, propagates `[err]` on failed, returns
 `[err code=cx-err:CXER0260]` on cancelled.
- `[?await $f timeout=DURATION]` adds a hard deadline; on expiry
 returns `[err code=cx-err:CXER0241]` (AWAIT_TIMEOUT).
- `[?await-all FUTURES]` blocks until all terminate. If all done,
 yields a sequence of values. If any failed or cancelled, yields
 `[err code=cx-err:CXER0240 [causes [err …] …]]`
 (AWAIT_ALL_FAILED) with every non-done cause in input order.
- `[?await-any FUTURES]` yields the first to terminate. Other
 futures continue running; their results are discarded.
- `[?await-race FUTURES]` yields the first to terminate. Other
 futures **MUST** be issued `[?cancel]` (`program-async-011`).
- `FUTURES` is any collection of future-handles — a sequence, an array, or a lazy source such as `[?for … [yield [?async …]]]`, which the barrier drains as every other collection verb does (no `[?to-sequence]` needed; cx-core-code#200, `program-core200-await-all-drains-a-generator`); a single handle is the one-item collection.

#### §10.5.3 `[?sleep]` — wall-clock and mock-clock delay

```
[?sleep DURATION]
[?sleep DURATION mock]
```

Pauses evaluation for DURATION. Two modes, distinguished by the
optional `mock` bareword. Per.

**Wall-clock (default).** `[?sleep DUR]` blocks the current OS
thread (or scheduler thread under `[?async]` / `[?worker]` /
`[?http-service]`) for at least DUR wall-clock time, then returns
`[ok]`. The evaluator polls the cancellation flag at intervals
of `min(DUR, 50ms)`; on observed cancellation, returns
`[err code=cx-err:CXER0260]` (CANCELLED) within one polling
boundary. The logical clock (`now_ns`) is **NOT** advanced. The wall
clock is the `clock` capability's (`security.md` §2: "non-mock `[?sleep]`
… else mock-only"): with no `clock` grant a `[?sleep DUR]` is the mock form
— it advances the logical clock and never waits on the wall *(STREAM-1,
cx-core-code#37 — deny-by-default for every effect point; cx-private
`property-gate-028-sleep-without-clock`)*.

**Mock-clock (`mock`).** `[?sleep DUR mock]` advances the
evaluator's logical clock (`now_ns`) by DUR and returns `[ok]`
instantly. Cancellation is checked at directive entry. No wall-
clock time elapses. This is the deterministic form used by tests,
fixture corpora, and any caller that needs reproducible timing
without real delays.

**Auto-mock context.** One context auto-promotes a bare
`[?sleep DUR]` to mock semantics:

1. **Inside `[?test-concurrent]` task bodies** — the cooperative
 scheduler is mock-clock-only by design; bare `[?sleep DUR]`
 yields via `task_yield(.sleep)`.

Explicit `[?sleep DUR mock]` works in every context (auto-mock or
not) — it always means logical-clock advance. Conformance fixtures,
unit tests, and any other harness needing deterministic time write
`mock` explicitly.

**Interaction matrix:**

| Caller context | `[?sleep DUR]` | `[?sleep DUR mock]` |
|---|---|---|
| Top-level `cx eval` | wall-clock | mock |
| `[?async]` future body (no `[?test-concurrent]`) | wall-clock on V thread | mock |
| `[?worker]` body | wall-clock on worker thread | mock |
| `[?http-service]` request handler | wall-clock | mock |
| `[?test-concurrent]` task body | mock (auto, scheduler yield) | mock |
| Conformance fixture / unit test | wall-clock (write `mock` explicitly) | mock |
| Wasm playground (browser main thread) | `cx-err:CXER0270` | mock |
| Wasm Web-Worker host with opt-in | wall-clock (via `Atomics.wait`) | mock |

**Wasm constraint.** In a wasm host that has not opted into
blocking sleep (default for the browser-main-thread playground),
bare `[?sleep DUR]` raises `cx-err:CXER0270`
(WALL_SLEEP_UNSUPPORTED_IN_HOST). Hosts opt in by calling the
C ABI symbol `_cx_wasm_set_wall_sleep(true)`; this is appropriate
for Web-Worker hosts that can use `Atomics.wait` on a
`SharedArrayBuffer` without freezing the UI. The `mock` form is
always available regardless of host.

**Duration units.** `DURATION` is a duration literal — one or more
`integer-unit` terms drawn from the EXACT set `ns` / `us` / `ms` / `s`
/ `m` / `h` / `d` / `w` (lexicon `[L27]`); `m` is minutes (calendar
`mo`/`y` are the distinct `period` type, `[L28]`, not durations). The
unit set is shared with `[?timeout]`, `[?retry delay=…]`,
`[?rate-limit per=…]`, `[?circuit-breaker reset=…`/`window=…]`,
`[?bulkhead queue-for=…]`, and `[?test-clock advance=…]`.

A `DURATION` slot on `[?sleep]`, `[?timeout]`, `[?retry delay=…]` and
`[?circuit-breaker reset=…`/`window=…]` also accepts any expression —
a `[?let]`-bound name, a map read — that evaluates to a duration scalar;
the literal form above stays the fast path, and a non-duration result is
the same `cx-err:CXER0100` refusal as a malformed literal, naming the
attribute (`program-sleep-010`/`-011`/`-012`, `program-timeout-005`/`-006`/
`-007`, `program-retry-019`/`-020`/`-021`, `program-cb-007`/`-008`/`-009`).

**Errors:**

| Code | Symbolic | When |
|---|---|---|
| `cx-err:CXER0100` | PARSE_ERROR | DURATION argument missing, not a duration literal, or invalid unit |
| `cx-err:CXER0260` | CANCELLED | `[?cancel]` observed during wall-clock or mock sleep |
| `cx-err:CXER0270` | WALL_SLEEP_UNSUPPORTED_IN_HOST | Bare `[?sleep]` in wasm host without opt-in |

#### §10.5.4 Cooperative cancellation contract

`[?cancel $f]` requests cancellation. Cancellation is a signal,
not a kill. The runtime **MUST** guarantee that the following
operations honor cancellation at their next invocation (`program-async-012`, `program-conc-016`, `program-conc-017`, `program-async-004`, `program-sleep-003`):

- HTTP client calls (at the next network read/write boundary)
- `[?sleep DURATION]` — wall-clock form: within 50ms (one
 polling boundary); mock form: at directive entry (immediately).
 Both return `[err code=cx-err:CXER0260]` (CANCELLED).
- `[?send]` / `[?receive]` / `[?try-send]` / `[?try-receive]`
 (immediately, returning `[err code=cx-err:CXER0260]` —
 CANCELLED)
- `[?for]` (at every iteration boundary)
- `[?await]` (immediately, returning CANCELLED) — the AWAITING task's
 cancellation, including an enclosing `[?timeout]`'s deadline, which also
 bounds the logical clock the await barrier advances, so the deadline is
 reached before a later wake of the awaited body (program-timeout-012)
 *(RULED: STREAM-1)*

Pure CPU loops without yield points (`program-async-013`) **SHALL NOT** observe
cancellation. Authors who want a cancellable hot loop **MUST**
insert `[?check-cancel]` at appropriate boundaries (`program-async-022`, `program-conc-020`); this evaluates
to `[ok]` normally or `[err code=cx-err:CXER0260]` (CANCELLED)
if cancellation is pending.

If a future is cancelled but its body never reaches a cancellation
point, the future **MAY** remain `running` indefinitely.
`[?await $f timeout=DURATION]` imposes a hard deadline on the
caller's wait but **SHALL NOT** affect the future itself (`program-async-021`).

#### §10.5.5 Composition with resilience

`[?async]` composes with resilience directives. `[?async [?timeout 5s
slow-call]]` returns a future that resolves to
`[err code=cx-err:CXER0141]` after 5s.

#### §10.5.6 Error codes

| Code | Symbolic | When |
|---|---|---|
| `cx-err:CXER0240` | AWAIT_ALL_FAILED | `[?await-all]` saw ≥ 1 non-done future |
| `cx-err:CXER0241` | AWAIT_TIMEOUT | `[?await $f timeout=…]` deadline |
| `cx-err:CXER0260` | CANCELLED | Operation observed cancellation |
| `cx-err:CXER0270` | WALL_SLEEP_UNSUPPORTED_IN_HOST | Bare `[?sleep]` in wasm host without `_cx_wasm_set_wall_sleep(true)` opt-in (§10.5.3) |

#### §10.5.7 Structured concurrency — RAII over handles, cancellation revokes capabilities

##### §10.5.7.1 RAII over handles

An `[?async]` future handle and a
`[?worker]` handle **satisfy the `[?with-open]` closeable contract** (§8.10.7):
closing a handle **cancels and joins** it. Structured concurrency is then *just*
RAII over handles — a parent scope owns, cancels, and cleans up its children with
**zero new surface**, reusing the guaranteed-exit-edge already specified for
`[?with-open]` (LIFO close on normal completion AND error-unwind). A dedicated
child-adopting scope directive (`[?with-tasks]`) is **RESERVE** (a separate
decision with its own grammar / ownership / lifetime spec); this rollout uses
RAII-over-handles only. Single-process scope (§1.2) is unchanged.

##### §10.5.7.2 Cancellation revokes capabilities

A cancelled task must not
(a) leave resources open or (b) keep performing effects. (a) is covered —
`[?with-open]` cleanup runs LIFO on the cancellation unwind exactly as on
error-unwind (§8.10.7). (b) is the rule here: **once a task is cancelled, its
capability set is narrowed to empty for the REMAINDER OF THE TASK** — not only
during unwind. So *any* post-cancel effect — including in code that never reaches
an unwind/cleanup path — hits the revoked-cap backstop. The only carve-out is
`[?with-open]` `close`, which keeps the capabilities it needs to *release* its
resource (cleanup is never cancelled-out). This makes "a cancelled task cannot
start new I/O" a **capability-enforced** property (the §6.5.1 effect system is the
cancellation-safety substrate). `[?check-cancel]` (§10.5.4) remains the
cooperative complement for cancellation points inside long pure loops.

**Cancellation-vs-capability precedence (normative).** A cancelled task may hit
both a cancellation signal and (via cap-revocation) a denied cap. The reported
code is deterministic: **cancellation is checked BEFORE the capability** at every
cancellation point, so a cancelled task reports the meaningful `CXER0260`, not
`CXER0271`. Cap-revocation is the backstop for code that reaches a raw effect
without passing a cancellation point.

| Operation in a cancelled task | Result |
|---|---|
| `[?check-cancel]`, `[?await]` / join, `[?send]` / `[?receive]`, `[?sleep]` | `CXER0260` (cancellation point — observed first) |
| a raw capability-gated effect with no intervening cancellation point | `CXER0271` (revocation backstop) |
| `[?with-open]` `close` / post-cancel cleanup | **runs** under restored caps for the resource it releases (never cancelled-out) |

**Close-result precedence (normative).** Closing an async/worker handle (or a
`[?with-open]`-bound task) can surface up to four outcomes at once; the result is
chosen by this fixed priority so it is deterministic. The lower-priority outcomes
attach to the reported err as `cause=`.

| Priority | Outcome | Reported |
|---|---|---|
| 1 (highest) | a **child task failed** | the child's `[err]` (first by spawn order; the rest attach as `cause`) |
| 2 | the **body** raised | the body's `[err]` (the in-flight unwind error) |
| 3 | the scope was **cancelled** | `CXER0260` |
| 4 (lowest) | **close itself failed** (flush/release error) | the close `[err]` |

Rationale: a genuine child/body fault is more informative than the cancellation
that may have followed it; a close-time failure is least-specific. Cross-process /
distributed structured concurrency (cross-node cancellation, distributed
capability revocation) is **RESERVE** (§1.2 single-process boundary), but the
model is designed to extend to it (capability revocation is transport-agnostic in
principle).

---

## §11. Conformance

### §11.1 Conformance suite

The CX code conformance suite is [`conformance/code.cxd`](../../../conformance/code.cxd).
Every directive, every parameter, and every error code in this
specification MUST have at least one fixture exercising it. Every
example in this spec MUST be a fixture.

### §11.1a The evaluation result image (normative — rule EV-RESULT-IMAGE)

Every `out-text` assertion in the conformance corpus compares against the
**result image**: the textual rendering of a program's evaluation result.
This section IS that function — before it was written down, the image
lived only in the reference harness's rendering code, and a
semantically-correct clean-room implementation failed every eval fixture
(#707 item 1; ruled in the clean-room-implementability stream). The same
image is what the `cx` run surface prints for the default `text` target.

The image is defined over CXDM value kinds; nothing here names an
implementation representation.

**R1 — top-level multi-value.** A program yielding N top-level values
renders each value's image on its own line, joined with `\n` (no trailing
newline added by the image itself). A single value renders as itself.

**R2 — scalars.**
- Atoms render `:name`.
- Ints, floats, bools, and null render their canonical literals
  (canonical.md owns the numeric images).
- Date- and datetime-TYPED scalars render their canonical literal bare —
  the value re-parses to the same type.
- A string whose text would read back as another type is quoted (`img-004`, `img-005`).
- Every other string renders under **R6**.

**R3 — collections.**
- A sequence value renders as `(a, b, c)` — items comma-space separated
  inside parens; the empty sequence is `()`.
- An array value renders as `[a, b, c]`; a STRING item is always QUOTED
  (`['a', '//variant', '<=x']`), not R6's bare-safe set: a bare array item
  re-reads as a TEXT node in the data reading (an array literal is not
  #1420's collection-ITEM position) and as an expression in the program
  reading (`//variant` a path), never as the string, so the quoted image
  is the one that re-reads as the same value in BOTH readings (RULED:
  STREAM-1, cx-core-data#4; core.cxd 082, operator_heads.cxd oph-409,
  code.cxd program-body-bare-007). A TEXT item keeps the bare image
  where it re-reads as the same Text, R6's exception below.
- A map value renders as `{k: v, k: v}` in entry order.
- An iterator value is materialized (fully pulled) at the image boundary
  and renders as a sequence `(…)`.
- In collection-ITEM position, a multi-value wrapper renders as a nested
  paren sequence, except a SINGLETON wrapper, which is transparent — it
  renders as its single item.

**R4 — elements.** `[name` + attributes + body + `]`:
- Attributes render ` name=value`; string attribute values follow **R6**
  — a string whose text would read back as another type is quoted (`img-005`).
- Body items render space-separated, each per this image.
- A labeled slot child renders ` :label value`.
- A bare text node in BODY position renders QUOTED per **R6**'s quote
  chooser — never bare. FE-7 (#1148) retired the original justification
  (a visual round trip with the quoted source surface, so a consumer
  could tell a quoted-source text node from a constructed one):
  provenance is not value-level information, and source-faithfulness
  belongs to `cx fmt`. The rule stands on the round-trip ground R4
  always claimed, now measured: the data reader absorbs the separator
  between a bare text run and its next element sibling into the text, so
  `[d x [a 1]]` reads back as `'x '`. The bare image would therefore
  change the VALUE for any consumer that re-reads it. Body position was
  never part of #1148's split — both result renderers already quoted it
  identically.
- A multi-value wrapper in body position renders as a paren sequence
  `(a, b, c)` — the top-level newline form does not nest.

**R5 — element name shorthand.** The unnamed wrapper element that carries
multi-values is NOT itself part of the image; only its rendering (R1, R3,
R4) is observable.

**R6 — string quoting (the idiomatic rule).** A string renders BARE iff
it is bare-safe AND does not auto-type; otherwise it renders quoted:
- **Bare-safe** (RULED: 831-1a′) — the image must re-read as **the same
  string in BOTH readings**, so the safe set is their INTERSECTION: the
  first byte is a name START (`[A-Za-z_]`), and every later byte is a
  program-identifier char (`[A-Za-z0-9_-]`) or `/`. Everything else
  quotes — the empty string, any leading sigil (`@ & * # : /`), and any
  interior whitespace, `.`, `:`, `,`, `=`, `[`, `]`, `'`, `"`, `&`.
  - **The READ side (#1420).** Bare-safety is a claim about the readers,
    so it binds them: in collection-ITEM position — a `(…)` item, a
    `{k: v}` value — a bare image inside this set READS as a **string**
    in BOTH readings, never an atom and never a text run. Until #1420
    only the EMITTER half of 831-1a′ was in the tree, so R6's premise
    was false: `('staff','admins')` emitted `(staff, admins)` and both
    readers gave back a TEXT RUN, which coalesced with its neighbours on
    re-splice (`[groups 'staff' 'admins']` → `[groups 'staff admins']`)
    and put two runtime-distinguishable values at ONE content address.
    The emitter is unchanged, so no address moved. The two positions R6
    governs elsewhere keep their readings: element-BODY text stays a
    text run (R4), and an ARRAY-literal item keeps R3's stricter
    predicate.
  - The earlier formulation listed only the DATA reading's hazards, which
    is where it broke: `lexicon.ebnf` [L11]'s **one deliberate name-char
    mode fork** means the data lexer folds `.` and `:` into a name while
    the program lexer does not, and a single interior space is legal body
    text but splits a collection item. Under it the canonical form emitted
    `{k: a b}`, `{k: a.b}`, `{k: https://a.com}` — text the PROGRAM reader
    refuses outright (`expected ':' after map key`). Canonical text that
    only half the language can read is not canonical.
  - `/` is admitted only as a CONTINUATION (`a/b` round-trips as the same
    string); leading `/` reads as a path (`//variant`, `/a/b`).
  - This rule is the **single home** for the string image in every
    position where the bare form is lossless — a bare scalar result, a
    sequence item, a map value: the data emitter (`cx fmt` /
    `cx canonical`) and the program result renderer share one
    implementation of it, so the two surfaces cannot drift into two
    spellings for one value. RULED: FE-7 (#1148) extended it from
    collection-item position to the bare-scalar result, and made it the
    rule BOTH CLI paths take — one-shot and streaming, which had drifted
    into `(A, B)` versus `('A', 'B')` for one program.
  - Two positions are governed elsewhere, each for a re-parse reason,
    not a stylistic one: an ARRAY-literal item (R3) is STRICTER — a
    string item always quotes, and a TEXT item quotes every bare name (a
    bare NAME there re-opens the element-head disambiguation,
    `[web, prod]`) and every image the data reader takes for an element
    head, admitting only boundary-safe non-name tokens (`//variant`) bare
    as Text (cx-core-data#4); and element-BODY text (R4)
    always quotes, because the bare form loses its separator to the next
    sibling on re-read.
- Auto-types (must quote so the string kind survives): `true`, `false`,
  `null`; `0x`/`0X`-prefixed; integer and decimal shapes (optional
  leading `-`); date `YYYY-MM-DD` and datetime `YYYY-MM-DDT…` shapes.
- Quote chooser: prefer `'…'`; if the value contains `'`, use `"…"`; if
  it contains both, use `'''…'''`, then `"""…"""`; a value containing
  every delimiter falls back to `'…'` unescaped-as-shipped.

Conformance grading: `out-text` matches the image exactly after edge
blank-line trim; a fixture carrying `tol=` relaxes only numeric equality
(relative tolerance), nothing else.

### §11.1b The `out-err` assertion (normative — rule EV-OUT-ERR)

A fixture asserting a failure carries `[out-err [# … #]]` instead of
`out-text`. Its body is read against the result image of §11.1a:

**E1 — the code token.** A body that OPENS with a `cx-err:CXERnnnn`
token asserts the **top-level** `code` of the resulting `[err …]` by
EQUALITY. An err that WRAPS the named code answers a different
assertion: a case pinning `cx-err:CXER0272` is not satisfied by
`[err code=cx-err:CXER0220 … [cause [err code=cx-err:CXER0272 …]]]`.
Position is the rule — a code QUOTED inside prose about the message
asserts nothing about the top level, and is read by E3. Where the image
is not a top-level `[err …]` there is no top-level code and E3 alone
applies.

**E2 — the cause token.** A `cause=cx-err:CXERmmmm` token in the same
body asserts that some `[cause]` descendant of the image carries an err
with that code. This is how a fixture pins a wrap ON PURPOSE — the
top-level band and the answer it chains, in one body:

```
[out-err [# cx-err:CXER0220 cause=cx-err:CXER0272 #]]
```

(That is `program-stack-guard-worker-thread`: a worker that dies reaches
its waiter as `CXER0220`, and the refusal it died of is the `[cause]`.)

**E3 — prose.** The rest of the body (the whole body, when it carries no
`CXER` token) must appear in the image with the `[cause …]` subtrees
elided, so a cause's message cannot satisfy a case either. Prose that
spans lines is read against the top-level err's `message` VALUE (the
unescaped text, where a newline is a newline), since the image writes a
newline inside the message as the two characters `\n`
*(RULED: GAPS-2, #1821 §18; `program-gap294-multiline-out-err`)*.

**E4 — a thrown refusal.** An implementation may refuse before a value
exists (a parse refusal has no result image). Such a refusal satisfies
the case when its message carries the body's `CXER` token, or — with no
token in the body — the whole body. A thrown refusal has no structure,
so E1 and E2 do not apply to it.

BF-1 stands: for the site-specific catch-alls the CODE is asserted and
the prose is not.

### §11.2 Implementation tiers

V is the reference implementation. Tier-1
bindings (V/Python/Go) MUST pass the full conformance suite at every
release. Rust and TypeScript remain in scope but pass asynchronously
per the cut.

### §11.3 Release gates

Release gates per
§11.6 / design doc §11.6. Sixteen gates across four categories:

**Spec gates (1–3):**
1. `code.md` complete — zero `TBD`, zero `implementation-defined`,
 zero `subject to change`.
2. `code.md` internally consistent — every cross-reference
 resolves; every error code unified across sites.
3. Companion specs aligned: `grammar.ebnf`, `ast.md`.

**Test gates (4–9):**
4. `conformance/code.cxd` covers every directive × parameter × error
 code.
5. Resilience composition matrix green.
6. Service + client round-trip green.
7. 24-hour concurrency soak: zero deadlocks, zero leaks.
8. 10K-iteration async cancellation battery: zero non-deterministic
 failures.
9. Diagram round-trip: SVG / PNG / Mermaid all reverse-parse to
 structurally equal CX trees.

**Implementation gates (10–13):**
10. V reference implementation complete — no stubs, no `TODO` markers.
11. Tier-1 bindings (V/Python/Go) pass full conformance suite.
12. Reference renderer complete (CLI + web component + LSP CodeLens).
13. Documentation complete: this spec, CHANGELOG entry for the release.

**Performance gates (14–16):**
14. Pattern compilation: depth-8, 32-binding patterns compile in
 ≤ 1 ms on reference hardware.
15. Streaming throughput: ≥ 200 MB/s on JSON-shape workloads.
16. HTTP service: ≥ 10K req/s with p99 ≤ 10 ms.

Single failing gate blocks the tag. No exceptions.

### §11.4 Verification procedure

Each gate has an unambiguous verification protocol below. A gate is
"green" only when its protocol completes with no failures recorded;
"blocked" otherwise. Implementations **MUST NOT** mark a gate green by
inspection, by partial run, or by waiver.

Every protocol is executed in CI from the canonical dev branch
HEAD prior to tag. Re-runs after the tag are governed by §11.7.

**The gate partition (stream 22, L75 — honest V-bound labeling).**
Gates divide into two lanes, marked per gate below:

- **conformance-bar** — the gate's protocol is expressible against
  `spec/` + `conformance/` alone; a clean-room implementation runs it
  as-is. Gates 1–3 (spec completeness) and the fixture-driven test
  gates are conformance-bar.
- **reference-only** — the protocol is bound to the reference
  implementation's toolchain, build system, or measurement substrate
  (V test binaries, `make` targets, benchmark hardware baselines,
  distribution tests). Gates 5–10 and 14–16 are reference-only:
  they verify THE REFERENCE ARTIFACT, not the language contract, and
  a clean-room implementation substitutes its own equivalents. A
  reference-only gate never defines conformance; the corpus does.

#### §11.4.1 Spec gates (gates 1–3) — procedure

**Gate 1 — `code.md` is complete.**

*Inputs:* this file.
*Tool:* `make check-code-spec-consistency` (`scripts/check_code_spec_consistency.cx` in the front door) (gate 1 + gate 2,
exit 0 ⇔ green).
*Protocol:*

1. Search this file for any of the following tokens, case-insensitive,
 in normative sections: `TBD`, `TODO`, `FIXME`, `XXX`,
 `subject to change`, `implementation-defined`, `to be specified`,
 `future work`, `coming soon`, `placeholder`.
2. Occurrences inside Markdown code spans (single-backtick) or fenced
 code blocks (triple-backtick) are excluded — the tool tracks span
 state during the scan so the literal token list in this procedure
 does not self-trigger.
3. The gate passes if and only if the number of non-code-span matches
 in normative sections is zero.
4. CI artifact: a JSON report listing line + matched token for every
 hit; an empty `matches` array is the green condition.

A normative section is any `##` or `###` heading whose body does not
begin with the literal HTML comment `<!-- informative -->` (this
convention is normative — adding it to a section excludes that
section's body from the gate). The banner is reserved for
development-tracking aids and other non-normative content.

**Gate 2 — `code.md` is internally consistent.**

*Inputs:* this file.
*Tool:* `make check-code-spec-consistency` (`scripts/check_code_spec_consistency.cx` in the front door) (same tool as gate 1;
the script emits a `gate_2_consistency` block alongside
`gate_1_completeness` in its JSON report).
*Protocol:*

1. Parse every section anchor of the form `§N(.N)+` from this file's
 `##`/`###`/`####` headings. Parse every bare cross-reference of the
 same form in the body (excluding code spans, code fences, and
 tokens inside Markdown links of the form `[label](target)` —
 foreign-file references are link-wrapped and target their own
 document's anchor). The set of bare referenced anchors **MUST** be
 a subset of the set of defined anchors.
2. Parse every error code of the form `cx-err:CXER\d{4}` and every
 symbolic name appearing in an error table (§§10.1.5, 10.2.6,
 10.3.5, 10.4.5, 10.5.5, 9.X). Each numeric code **MUST** map to
 exactly one symbolic name and vice versa; the mapping **MUST**
 agree at every site.
3. Parse every directive token of the form `[?<name>` from §§5–10
 (including fenced code examples). Parse the directive registry in
 §4.1 from its Markdown table. The two sets **MUST** be equal.
4. CI artifact: a JSON report with three arrays (`unresolved_refs`,
 `error_code_conflicts`, `directive_set_diff`); all three empty is
 the green condition.

**Gate 3 — companion specs aligned.**

*Inputs:* `grammar.ebnf`, `ast.md`, and this file.
*Tool:* `make check-code-spec-consistency` (`scripts/check_code_spec_consistency.cx` in the front door) (same tool as gates 1
and 2; emits a `gate_3_companion_alignment` block in the JSON
report).
*Protocol:*

1. Parse `grammar.ebnf`. Extract the alternative names from
 production `[127e] ProgramDirName` (the directive closed-set).
 This set **MUST** equal the §4.1 registry in this file.
2. Parse `ast.md`. The program-AST section **MUST** define exactly
 the six program AST node types: `Program`, `ProgramBinding`,
 `ProgramCall`, `ProgramPattern`, `ProgramDirective`,
 `ProgramForComp`. Each **MUST** also appear in the Node type
 summary table. (There is no infix pipe — `[?pipe …]` is the canonical
 `ProgramDirective{name: "pipe"}`, not a distinct AST type, so it is
 not listed here.)
3. CI artifact: a JSON report with two subreports
 (`grammar_diff`, `ast_diff`); each subreport's
 `missing_from_companion` and `missing_from_spec` arrays empty is
 the green condition.

#### §11.4.2 Test gates (gates 4–9) — procedure

**Gate 4 — `conformance/code.cxd` covers every directive × parameter ×
error code.**

*Inputs:* this file and `conformance/code.cxd`.
*Tool:* `make check-code-fixtures` (`scripts/check_code_fixtures.cx`).
*Protocol:*

1. Build the coverage requirement set: every `(directive, parameter,
 error_code)` triple derivable from §§5, 8, 10 of this file. A
 directive with no parameters contributes `(directive, ∅,
 error_code)` triples (one per error code in its error table) and
 `(directive, ∅, ∅)` (happy path). A parameter contributes triples
 for both its presence and (if optional) its absence.
2. Parse every fixture in `conformance/code.cxd`. Each fixture's
 `in_code` is parsed by the V reference implementation; each
 directive use it contains contributes covered triples. Each
 fixture's `out_err` (if present) supplies the error-code
 coordinate.
3. The gate passes if and only if every required triple is covered by
 at least one fixture.
4. CI artifact: a JSON report listing uncovered triples; an empty
 `uncovered` array is the green condition.

**Gate 5 — resilience composition matrix green.**

*Inputs:* `conformance/code.cxd` fixtures tagged `composition-matrix`.
*Tool:* `make test-vcx-resilience-matrix` (V harness:
`vcx/tests/code_eval_fixtures_test.v`).
*Protocol:*

1. Enumerate the legal-nesting pairs from the §10.2 composition table
 (`retry`, `timeout`, `circuit-breaker`, `fallback`, `rate-limit`,
 `bulkhead`, considered as both outer and inner). The full matrix
 is 6×6 = 36 cells; cells the §10.2 table marks `—` are excluded.
2. Each remaining cell **MUST** have at least one fixture tagged
 `composition-matrix outer:<X> inner:<Y>`. The harness runs every
 such fixture against the V reference implementation; pass/fail is
 determined by `out_text` / `out_err` match.
3. The gate passes if and only if every cell has ≥ 1 fixture and
 every fixture passes.

**Gate 6 — service + client round-trip green.**

*Inputs:* `conformance/code.cxd` fixtures tagged `service-client`.
*Tool:* `make test-vcx-services` (V harness:
`vcx/tests/code_eval_fixtures_test.v`).
*Protocol:*

1. Enumerate the locked HTTP methods (§10.3.2) and the locked error
 response statuses (§10.3.3 error table). The required set is the
 cross-product `(method × status)` plus one TLS-on fixture per
 method and one streaming-body fixture per method that supports a
 request body.
2. Each fixture pairs a `[?http-service]` definition with a
 `[?http-client]` call in the same CX program; the harness spawns
 the service on
 localhost, runs the client, asserts the observed response matches
 `out_text` (for 2xx fixtures) or the response carries the expected
 `cx-err:CXER` code (for non-2xx fixtures).
3. The gate passes if and only if every required (method, status) and
 transport-variant fixture is present and passes.

**Gate 7 — 24-hour concurrency soak.**

*Inputs:* `vcx/tests/runners/code_concurrency_soak.v`.
*Tool:* `make bench-code-soak` (a 30 s smoke by default; the 24 h
window with `GATE7_DURATION_SEC=86400`).
*Protocol:*

1. The harness instantiates a fixed topology of 16 worker pools, each
 with 8 workers connected by 4 channels per pool with depth 256
 (the runner's parameters; locked by the harness, not by this
 spec).
2. For 24 wall-clock hours the driver injects message bursts (Poisson
 arrival, mean 1 ms inter-arrival), worker churn (a worker is
 killed and respawned on a Poisson schedule with mean 30 s), and
 periodic `[?cancel]` storms (one storm per minute, cancelling
 ~10 % of in-flight futures).
3. The gate passes if and only if the entire 24 h window completes
 with: zero deadlocks (no harness heartbeat misses), zero lost
 messages (every sent message is either delivered or accounted
 for in a cancellation), and zero goroutine/file-descriptor leaks
 (RSS and `ulimit -n` stay within ± 5 % of t = 0 over the final
 hour).
4. CI artifact: the soak log, the heartbeat trace, and the
 start/end RSS+fd snapshots; the runner computes the gate's
 pass/fail itself and exits non-zero on a red.

**Gate 8 — 10K-iteration async cancellation battery.**

*Inputs:* `vcx/tests/runners/code_async_cancel_battery.v`.
*Tool:* `make bench-code-cancel`.
*Protocol:*

1. The battery enumerates the 12 race patterns: `{await-all,
 await-any, await-race}` × `{normal, error, cancel}` terminal-state
 combinations on a 3-future test bench (§10.5.2 await family).
2. Each pattern is executed 10 000 times back-to-back. The runner
 asserts the §10.5 normative outcome for each iteration's observed
 result.
3. The gate passes if and only if 10 000 / 10 000 iterations of every
 pattern observe the spec-mandated outcome with zero
 non-deterministic deviations.
4. CI artifact: a `(pattern, observed_outcome, count)` histogram per
 battery run; every bucket falling on the spec-mandated value is
 the green condition.

**Gate 9 — diagram round-trip.**

*Inputs:* every fixture in `conformance/code.cxd`, the reference
renderer's three output formats (SVG, PNG, Mermaid).
*Tool:* `make test-code-diagram` (`scripts/check_code_diagram_fixtures.cx`
in the front door).
*Protocol:*

1. For each fixture, the renderer produces SVG, PNG, and Mermaid
 outputs from the source CX program.
2. Each output is fed back through the renderer's reverse parser to
 reconstruct a CX tree.
3. The reconstructed tree is compared against the source tree under
 `cx-diff` (canonical tree-diff, ignoring whitespace and source
 order where commutativity holds per §10.1.3 round-trip rules).
4. The gate passes if and only if every fixture round-trips
 cleanly in every format (≡ structurally equal under `cx-diff`).

#### §11.4.3 Implementation gates (gates 10–13) — procedure

**Gate 10 — V reference implementation complete.**

*Inputs:* the `vcx/code/` module (post-Phase 3).
*Tool:* `make check-no-stub-impl` (`scripts/check_no_stub_impl.cx` in
the front door).
*Protocol:*

1. The tool greps every `.v` file under `vcx/code/` and every `.v` file
 in `vcx/cx/` that participates in CX code evaluation for any of:
 `panic('TODO')`, `panic('not implemented')`,
 `panic('unimplemented')`, `// TODO`, `// FIXME`, `// XXX`,
 `eprintln('STUB')`.
2. The gate 4, 5, 6 and 9 steps above **MUST** pass (each is a step of
 `make test`); the soak and the battery are gated by gates 7 and 8
 independently, as their own lanes.
3. Every directive in §4 grammar **MUST** appear in the V dispatcher
 table; the dispatcher tool emits the table and the script asserts
 set-equality with the grammar.
4. The gate passes if and only if the grep returns zero matches and
 both subsequent checks pass.

**Gate 11 — Tier-1 bindings pass full conformance.**

*Inputs:* the Tier-1 binding repositories (`cx-binding-python`,
`cx-binding-go`, `cx-binding-v`; the front door's `registry/repos.cxd`).
*Tool:* each binding repository's own conformance driver, graded by its
own `make check`; the front door's `conformance/GATE_REGISTER.md` row
(28.6 / 28.9) names the step and its last verdict.
*Protocol:*

1. The V, Python, and Go bindings each run `conformance/code.cxd`
 end-to-end through their own fixture drivers.
2. Each binding **MUST** observe the spec-mandated `out_text` or
 `out_err` for every fixture.
3. Differences attributable to language-runtime semantics (e.g. Go
 goroutine vs threading-model artefacts) are documented in
 `parity-matrix.md` and **MUST** be backed by a parity-matrix
 row before the gate accepts the divergence; an undocumented
 divergence is a gate failure.
4. The gate passes if and only if all three bindings show
 `passed == total_fixtures` and any documented divergences are
 parity-matrix-rowed.

**Gate 12 — reference renderer complete.**

*Inputs:* the three renderer packages: the `cx diagram` CLI
(`vcx/cmd/`), the `<cx-diagram>` web component, the LSP CodeLens
integration.
*Tool:* step 1's CLI smoke runs in `make test-vcx-suite`
(`diagram_umbrella_test.v` `test_28_cx_diagram_cli_smoke_matches_the_goldens`),
step 3's presence half in `lint_lsp_umbrella_test.v`
`test_29_code_lens_per_directive`, and step 4 in `make test-code-diagram`.
Step 2 and step 3's payload half have no step today — an open gap, never a
pass.
*Protocol:*

1. **CLI smoke:** `cx diagram` invoked on a fixed manifest of
 sentinel fixtures **MUST** emit SVG, PNG, and Mermaid output
 without diagnostic output to stderr; the bytes **MUST** match the
 golden files the gate commits beside its step. The manifest is every
 recorded source of `vcx/tests/testdata/diagram_mermaid_golden/` at the
 three rungs (`--detail=full` is the full rung, `--detail=condensed` the
 compact one), and SVG and PNG are the dot-less envelopes of
 `diagram_vector_golden/` — graphviz's own bytes are version- and
 font-dependent, so they are not goldened (cx-core-code#28, RULED:
 STREAM-1).
2. **Web component smoke:** a Playwright runner (not yet committed in
 any repository; cx-core-code#28) mounts the component
 against every sentinel fixture and asserts the rendered SVG DOM
 is structurally equal to the CLI's SVG output (whitespace
 normalised).
3. **LSP CodeLens smoke:** a language-server integration test beside
 cx-tooling's `tooling/lsp/` (not yet committed; cx-core-code#29)
 asserts the CodeLens is
 present on every directive in §10.1.2 and that invocation returns
 a `cx-diagram://` URI whose fetched payload bytes equal the CLI's
 SVG output for the same source.
4. Gate 9 (diagram round-trip) **MUST** also pass; gate 12 layers
 the packaging story on top of gate 9's correctness story.
5. The gate passes if and only if steps 1–4 all pass.

**Gate 13 — documentation complete.**

*Inputs:* `code.md`, `CHANGELOG.md`.
*Tool:* `make check-code-spec-consistency`
(`scripts/check_code_spec_consistency.cx` in the front door: step 1, and
step 3's forbidden-token scan over this file). Step 2 has no step; the
release manager checks it at the cut.
*Protocol:*

1. Gate 1 passes (this file complete).
2. `CHANGELOG.md` **MUST** carry the release entry
 announcing CX code.
3. No file in `spec/` whose header line is not a `*Historical*`
 banner may contain the literal substring `coming soon`.
4. The gate passes if and only if steps 1–3 all pass.

#### §11.4.4 Performance gates (gates 14–16) — procedure

**Gate 14 — pattern compilation.**

*Inputs:* `vcx/tests/runners/code_pattern_compile_bench.v`.
*Tool:* `make bench-code-pattern-compile`.
*Protocol:*

1. The bench compiles ≥ 1 000 fresh patterns, each of depth 8 with 32
 bindings (generated programmatically inside the runner so shape
 parameters vary without hand edits). The compile-only path is
 measured; cache hits and pre-compiled forms are excluded.
2. The 99th-percentile compile time **MUST** be ≤ 1 ms on the
 reference hardware (§11.5).
3. The runner computes the PASS/FAIL verdict itself (p99 vs
 threshold) and exits non-zero on failure; the log is the gate
 evidence. *(Citation repair, #805/Q5a: the previously named
 `scripts/check_perf_gate.sh` / `gen_compile_bench_patterns.py` /
 `cxl_*` artifacts never existed — the audit's AF-4 finding.)*

**Gate 15 — streaming throughput.**

*Inputs:* `vcx/tests/runners/code_streaming_throughput_bench.v` with a
JSON-shape corpus synthesized deterministically at run time
(`GATE15_INPUT_MB`, default 100 MiB — no checked-in corpus).
*Tool:* `make bench-code-streaming`.
*Protocol:*

1. The bench evaluates each of a fixed set of streaming SHAPES over the
 corpus — a `[?for]` comprehension and the `[?map]` lane, both
 producing a per-record value — and measures sustained throughput in
 MB/s for each (bytes-processed ÷ wall-clock-elapsed, mean over 5
 trials; the corpus is synthesized in memory, so the number is ENGINE
 throughput — disk I/O is out of the measurement). More than one shape
 is measured because a streaming shape that no gate drives can lose
 its streaming quietly; `[?map]` did (#823).
2. The throughput **MUST** be ≥ 200 MB/s on the reference hardware
 (§11.5), for every measured shape.
3. The harness emits the per-trial throughput; the gate fails if
 the mean falls below threshold or any single trial falls below
 80 % of the mean (the latter catches GC- or IO-induced jitter
 that would render the published number untrustworthy).
4. Every measured shape **MUST** actually stream: it reports a
 streaming mode through the implementation's own predicate, and it
 delivers more than one output chunk over the corpus. A shape that
 silently falls back to whole-result buffering still emits the
 correct bytes, so throughput alone cannot detect it — and the
 residency it costs is precisely what this gate exists to bound.

**Gate 16 — HTTP service throughput.**

*Inputs:* cx-platform-net's `vcx/tests/runners/code_http_throughput_bench.v`
(the HTTP service is that repository's) with a trivial echo service.
*Tool:* `make bench-code-http` in the front door.
*Protocol (owner-ruled (b), 2026-08-13 — the external `wrk` form
stands; a missing tool is a loud RED, never a skip):*

1. The runner spawns the echo service under `[?http-service]` on a
 real loopback listener and runs a 3-minute steady-state load test
 with concurrency = 64 through the external `wrk` driver. `wrk`
 absent → the gate exits non-zero with the install instruction
 (skipping gates silently is forbidden).
2. The runner measures requests-per-second and p99 latency from the
 wrk run. The gate requires **both** ≥ 10 000 req/s **and** p99 ≤
 10 ms on the reference hardware (§11.5).
3. The runner parses wrk's latency-distribution output (wrk's native
 text form; its JSON emission needs a lua sidecar and is not
 required) and computes PASS/FAIL itself, exiting non-zero on
 failure; the log is the gate evidence. *(Citation repair,
 #805/Q5a: `check_perf_gate.sh` / `run_bench_json.py:cxl_http_payload`
 never existed.)*

### §11.5 Reference hardware

Reference hardware for gates 14–16 is the GitHub Actions hosted
runner image pinned in the front door's `.github/workflows/perf.yml` (currently
`ubuntu-22.04`, x86_64, 4 vCPU, 16 GB RAM, ephemeral SSD). A pinned
runner image is part of the release artefacts; image bumps between
releases require a maintainer `workflow_dispatch publish-baseline`
action and a baseline regeneration, per the governance procedure in
`governance.md` §6.

Implementations that meet the gates on alternative hardware **MAY**
publish a comparative bench, but the ship gate is computed against the
pinned image.

### §11.6 Gate evidence and sign-off

Each gate produces evidence: the spec, test, and implementation gates
(1–13) are evidenced by the `make test` target — the full version-agnostic
`TEST_TARGETS` set, which runs and reports each gate's pass/fail — together
with `make verify-doc-links`; the performance gates (14–16) are evidenced by
the logs of `make bench-code-pattern-compile`, `make bench-code-streaming` and
`make bench-code-http` run on the reference hardware (§11.5) when CI runner
capacity is available (the front door's `.github/workflows/perf.yml` runs the
`make bench-streaming` baseline nightly today, not these three steps).

A release's evidence is the gate result for the tagged commit. The release
procedure (`flows/release.flow.cx`, run by `make release-flow` in the front
door; its tag phase is `scripts/tag_release.sh`) runs `make test` + `make verify-doc-links`
and **MUST** refuse to bump, tag, or publish on a red gate, so a published
tag is gate-green by construction. A release manager **MAY** additionally
attach a gate-evidence bundle named `<tag>-gate-evidence.tar.gz` to the
GitHub release; when CI capacity is available the front door's
`.github/workflows/release.yml` produces it. A tag whose gate is red is not a conforming release.

### §11.7 Re-running gates between releases

Every release re-runs the full gate (`make test` + `make verify-doc-links`)
against the tagged commit; the spec, test, and implementation gates run on
every release, and the performance gates (14–16) run when CI capacity is
available. A release that finds a gate red publishes the red result in the
release notes and gates the offending fix into the next release; it does not
silently ship.

---

## §12. Module system

The module system is the normative surface for cross-file code re-use,
encapsulation, and reproducible builds. It is **normatively** specified
in this section; the
directives are listed in the §4.1 registry, the EBNF lives in
`grammar.ebnf` productions [149]–[159], the
AST shapes in `ast.md`, the lockfile format in
`lockfile.md`, and the bundled standard library
in `stdlib.md`.

A **module** is the contents of a single `.cx` source file or, for
packaged libraries, the union of `.cx` files reachable through the
package's `cx.pkg` manifest (§12.4). Modules are loaded once per
program, in a two-pass procedure (§12.5), and expose only the
declarations marked `scope=public` (§12.6).

### §12.1 `[?lib]` — module import

```
[?lib RESOLVER MODIFIER*]

RESOLVER ::= FilePath | RegisteredName | HttpsUrl
MODIFIER ::= 'as' '=' IDENT
 | '[only' '(' IDENT+ ')' ']'
 | 'only' '=' '(' IDENT+ ')'
 | 'in-memory'
 | 'version' '=' QuotedString
```

`[?lib]` is a module-top-level directive that imports another module
into the current module's binding table. It is only legal at module
top level (not inside expressions or function bodies). The resolver
string selects one of three shapes per:

| Form | Trigger | Resolution |
|---|---|---|
| **File path** | starts with `./`, `../`, or `/` | relative to importing module's directory (or project root for absolute) |
| **HTTPS URL** | starts with `https://` | fetched per §12.1.3; SRI-pinned in `cx.lock` |
| **Registered name** | anything else | looked up in `cx.lock`'s `[modules]` table |

A relative file path resolves against the directory of the module that
writes the `[?lib]` — the program FILE's directory for a top-level import, the
imported file's directory for its own imports — never the caller's working
directory (cx-private#1604, RULED: STREAM-1; the modules umbrella's
`test_1604_path_lib_resolves_against_the_importer_directory`). While the trees
that spell their imports from a checkout root move to importer-relative
spellings, a relative path with no file beside its importer reads the
working-directory file the earlier loader read; the importer's file wins
whenever both exist. `-e` and stdin programs have no file, so their imports
resolve against the working directory.

Plaintext `http://` URLs are **refused at parse time** with
`cx-err:CXER0208`. There is no override.

**Bundled namespaces.** Two registered-name prefixes resolve from bytes
resident in the CX binary rather than from a fetch: `cx-stdlib/<name>`
(Ring 1) and `cx-platform/<name>` (the platform group). The names retired from
them refuse, naming their replacement: `cx-xap` and `cx-fabric` (RULED: RS-4)
and the `cx-x/<name>` experimental tier (RULED: RS-31, D63a). A bundled import needs no HTTPS fetch, no SRI and no
transitive lockfile entry; its `cx.lock` `resolved` value is
`bundled:<version>`, and the lockfile carries **one such row per bundled
namespace the program actually imports** (RULED: 1427-h) — a program that
imports only Ring-1 modules carries no `cx-platform` row. See
[`lockfile.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/lockfile.md) §4.3, [`../stdlib/README.md`](../stdlib/README.md)
§2 and [`../platform/README.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/README.md) §2.

#### §12.1.1 Bound name and `as=` modifier

Without an `as=` attribute, the imported module's bound name is the
last path-segment of the resolver string:

```
[?lib 'cx-stdlib/strings'] [; bound as 'strings' ]
[?lib './local-helpers.cx'] [; bound as 'local-helpers' ]
[?lib 'github.com/example/regex'] [; bound as 'regex' ]
```

`as=IDENT` rebinds the import under an explicit local name:

```
[?lib 'github.com/example/regex-helpers' as=regex]
```

`as=` is the alias's one spelling: the legacy `:as IDENT` form is refused
`CXER0212` naming `as=IDENT`, and `cx imports --alias -w FILE` rewrites a file
(any text: a program, a corpus, a document) by reading each `[?lib]` with the
directive parser *(RULED: STREAM-1, cx-private#1834;
`program-gap-letter-025-lib-alias-one-spelling`)*.

The bound name is a **namespace prefix** — a module *is* a namespace. Members
are referenced as **QNames** `prefix:local` (`strings:upper`, `regex:compile`,
`local-helpers:sanitize`), the same `prefix:local` shape as an XML-namespaced
name; to call one, head-dispatch it: `[$strings:upper hi]`. The path operator
`/` is unaffected — `$x/child` is data navigation, never a module reference.

Since every use of an import goes through its bound name, `cx lint` reports an
import whose `prefix:` the file never writes outside the directive — no call,
no function value, no other qualified reference; a comment or a string is not
a use — as `CX-L015` (info; GAPS-2, cx-private#1821 §15 and GAPS-1,
cx-private#1813 §25; `cx-191-gap-291-lint-names-an-unused-import`).

#### §12.1.2 `[only …]` clause — selective import

A bare `[?lib …]` makes every export reachable by its QName `prefix:local`
(`[$strings:upper hi]`). `[only …]` additionally **refers** the named exports
into the importing module's local `$` namespace so they can be called
**unqualified** — this is the idiomatic form. `[only …]` takes bare names; a
`[name as=alias]` item rebinds a referred name to resolve a cross-module clash.
`[only …]` is refer-sugar — it never hides exports; any export stays reachable
via its `prefix:local` QName.

```
[?lib 'cx-stdlib/strings' [only upper lower]]
[$upper hello]            [; referred: unqualified ]
[$strings:trim ' x ']     [; not referred: still reachable, qualified ]

[?lib './geometry'     [only floor]]
[?lib 'cx-stdlib/math' [only [floor as=mfloor]]]
[$floor 4.7]              [; geometry ]
[$mfloor 4.7]             [; math ]
```

#### §12.1.3 HTTPS fetch — recursive, cached, integrity-pinned

When a `[?lib]` resolves to an HTTPS URL (directly or via lockfile),
the loader:

1. Looks up the `(url, sri)` pair in the on-disk module cache.
2. On miss, performs an HTTPS GET (TLS verification always on),
 verifies the bytes match the `sri` field recorded in `cx.lock`,
 then stores the bytes under `(url, sri)`.
3. Parses the fetched module's `[?lib]` directives and recursively
 fetches transitive dependencies. Every transitive module MUST
 have a matching `cx.lock` entry (`module-https-fetch-unpinned-CXER0211`); missing entries raise
 `cx-err:CXER0211 E_LIB_UNPINNED`.
4. Detects cycles in the import graph and raises
 `cx-err:CXER0210 E_LIB_IMPORT_CYCLE`.

Bytes that don't hash to the recorded SRI raise
`cx-err:CXER0209 E_LIB_INTEGRITY_MISMATCH`. The full lockfile
format is normatively specified in `lockfile.md`.

The GET in step 2 is an effect point charging `net` to the URL's
host: with no `net` grant, or a grant that does not admit that host,
the load refuses `cx-err:CXER0271 E_CAP_DENIED`, as a denied read of
a path-form module does. A GET that fails — the host unreachable,
the TLS handshake failed, a status other than 200, no body — and a
build that links no HTTP client or a cache file that does not read
refuse `cx-err:CXER0219 E_LIB_FETCH_FAILED`, naming the URL; nothing
is cached. A bytes hit in the cache needs no grant (RULED: R5.18).

#### §12.1.4 Source carries no version

Source code names modules by **namespace path only**. The
lockfile is the single source of truth for the version → bytes
mapping. The grammar reserves `version='X'` as a peer attribute on
`[?lib]` for hotfix-override scenarios but it is **not idiomatic**
and no current use case requires it.

Bearer-token and HTTP Basic authentication attributes are reserved
in the grammar but their semantics are **not specified** in this revision.

#### §12.1.5 Errors

| Code | Wire | When raised |
|---|---|---|
| `E_LIB_INSECURE_TRANSPORT` | `cx-err:CXER0208` | `http://` resolver at parse time |
| `E_LIB_INTEGRITY_MISMATCH` | `cx-err:CXER0209` | Fetched bytes fail SRI verification |
| `E_LIB_IMPORT_CYCLE` | `cx-err:CXER0210` | Cyclic import graph |
| `E_LIB_UNPINNED` | `cx-err:CXER0211` | Transitive dependency absent from `cx.lock` |
| `E_LIB_UNRESOLVABLE` | `cx-err:CXER0213` | Resolver string does not match file / registered / HTTPS shape |
| `E_LIB_FETCH_FAILED` | `cx-err:CXER0219` | A pinned HTTPS library's bytes could not be fetched (§12.1.3) |
| `E_CAP_DENIED` | `cx-err:CXER0271` | The fetch of a pinned HTTPS library is not granted `net` to its host |

### §12.2 `[?def]` — module-level functions

```
[?def NAME MODIFIER* '(' PARAM* RESTPARAM? ')' BODY]

MODIFIER ::= 'scope' '=' ('public' | 'private')
 | 'pure' | 'impure'
 | 'memo'
 | '[returns' TYPE ']'
 | '[throws' TYPE ']'
 | '[requires' REQUIREMENT+ ']'
 | '[preconditions' EXPR+ ']'
 | '[effects' EFFECT-ITEM* ']'
 | '[idempotent' ('[window' DURATION ']')? ']'
 | '[compensates' NAME ']'
PARAM ::= '$' IDENT [TYPEANNOT]
 | '$' IDENT '=' DEFAULT [TYPEANNOT]
RESTPARAM ::= '*' '$' IDENT [TYPEANNOT]
TYPEANNOT ::= '::' TYPE
```

`[?def]` declares a named, module-scoped function with **no
closure capture**. Sibling of inline `[?fn]` (§8.6), which keeps
closure semantics.

**`memo`.** The `memo` bareword keeps the def's results per argument
tuple for the life of the program run: a call whose tuple — the
canonical image of each bound argument, kind included (`1`, `1.0`, `'1'`
are three tuples) — was answered before answers that result without
running the body, so `[?def fib memo ($n) …]` is linear and a top-down
recurrence over `(i, j)` costs O(i·j) (the functools-cache idiom). A
tuple holding a value with no canonical image (an unforced iterator, a
function value) runs uncached; a body that refuses caches nothing; the
cache is shared by every thread of the run. `memo` is **pure-only**:
beside `impure` or on a command (`[effects]`) it is the parse refusal
`CXDEF_CONFLICTING_PURITY`, and its default-pure body is held to purity
like every pure def (`cx-err:CXER0233`) (program-def-memo-gap276,
program-def-memo-gap276b, program-def-memo-gap276c,
program-def-memo-gap276d) *(RULED: GAPS-2)*.

#### §12.2.1 Module-top-level only

A `[?def]` directive is **only legal at module top level**.
Writing it inside an expression position or inside another
function body raises `cx-err:CXER0204 E_DEF_NOT_TOP_LEVEL` at
parse time. For nested / closure-capturing functions, use
`[?fn]` (§8.6).

This makes "module-scope-only" a **syntactic** invariant —
there is no way to write a `[?def]` that could possibly capture
an outer scope.

#### §12.2.2 Closure semantics — no capture

A `[?def]` body sees:

- Every other `[?def]` and `[?const]` in the **same module**
 (regardless of source order — see §12.5).
- Every name imported via `[?lib]` (§12.1).
- **Nothing else.** The body does not see local variables of
 any enclosing expression, nor names from any other module
 that has not been imported via `[?lib]`.

**Defining-scope resolution (uniform lexical scoping).** This view is
**lexical and stable**: a callable resolves its free names in the scope
where it was **defined**, not where it is **applied**. The guarantee holds
when a `[?def]` (or a `[?fn]`, §8.6) is passed or returned as a *value* and
applied in **another module's** frame — e.g. a predicate/handler/mapper
given to a library combinator still resolves its own module's siblings and
imports, never the callee's. A module is thus a first-class lexical scope;
captured bindings are by reference (declarations are immutable post-load, so
no per-call copy). Mutual recursion and order independence follow (§12.5.5).
This holds for an **escaping** `[?fn]` too: a lambda returned from a module def
and applied in another frame resolves that module's **unqualified** siblings +
consts, and combinators that re-capture a returned closure (`pipe`/`compose`
nesting) preserve its environment — the escaping closure travels WITH its value
(cx-private #45).
**A function value made inside a module is the module's, wherever it is
applied.** A module's own `[?def]` read as a value in the module — `$inc`
passed from a module def to `fp:map` or `array:filter`, or bound to a module
`[?const]` — and a `[?fn]` written in a module `[?const]` (evaluated at load,
outside any body) are defined in that module: applied in the stdlib's frame,
or read out of the const and applied by the module's own def, each resolves
the module's definitions first, exactly as the same text does as a program,
and never the importing program's (a name the module neither defines nor
imports is `cx-err:CXER0136 E_NO_CALLABLE` there though the program defines
it). A refusal raised in a const's `[?fn]` of a module loaded from a file
names the module's line and column, as a refusal in its def body does
*(RULED: GAPS-2, #1818 §13;
`fp-064-gap-module-def-value-to-fp-map-resolves-module-defs`,
`fp-065-gap-module-const-fn-calls-module-def`,
`fp-066-gap-module-def-value-to-array-filter`,
`fp-067-gap-module-def-value-held-in-module-const`,
`fp-068-gap-module-const-fn-does-not-see-program-defs`)*.

Because the view is closed, a body's free names are known without running it:
`cx lint` reports a `$name` a `[?def]` body reads that no parameter, no binder
around the read (`[?let]`, `[?loop]`, `[?for]`, `[?match]`, `[?fn]`) and no
`[?const]` or `[?def]` of the module binds — and that is not a function value
— as `CX-L013` (warn), before a call refuses it as an unbound variable
(GAPS-2, cx-private#1821 §13; `cx-189-gap-289-lint-names-an-unbound-variable-in-a-def-body`).

#### §12.2.3 No overloading; bare-name references

A module may declare **at most one** `[?def]` per name.
Re-declaration within a module raises
`cx-err:CXER0205 E_DEF_REDECLARED` at module-load time.

Function references use the **bare name** in value position — no sigil
required there, because a name in value position is not a call
(§6.5's decision rule governs *head* position, where a bare word is a
data element):

```cx
[?def double ($x) [* $x 2]]
[?def triple ($x) [* $x 3]]

[$map (1, 2, 3) double]   [; pass `double` as a value — `$double` reads identically ]
[?const TRIPLER triple]   [; bind to a [?const] ]
```

Both spellings answer the same callable value (§6.3b); `$name` is the
form to prefer in new code, since it reads the same in every position.

Arity-tagged references (`name#N`, `name/N`) are **not** part of
the current grammar.

#### §12.2.4 Parameter shapes

Argument lists support three parameter shapes:

- **Positional** — `($a $b $c)`. Caller passes positional args in
 source order. Each param name carries the `$` binding sigil .
- **Named (keyword) with default** — `($greeting="hello")`. Caller
 passes `greeting="hi"`; default is used if caller omits.
- **Rest** — `(*$args)`. Collects any trailing positional args into
 a sequence. At most one rest-param per parameter list; always
 last. The `*` is the rest-spread marker .
- **Destructuring** — a **`MatchPattern`** opening `(` / `[` / `{`
 (grammar [140a]) in parameter position, `($acc ($a, $b))`: the positional
 argument is taken apart as `[in ($a, $b) …]` takes an item apart — its
 captures bound for the body, a value the pattern does not take apart the
 loud NO_MATCH refusal (`cx-err:CXER0100`), never a silent or partial
 binding. A bracketed form after a parameter whose every leaf is a capture
 (`$name`, `$name::T`, `_`, `*$name`, `*_`) is a destructuring parameter of
 its own, never the [153b] default of the one before it — a default made of
 nothing but fresh bindings is no value — so `[?fn ($acc ($a, $b)) …]` takes
 two arguments *(RULED: GAPS-2, GAPS-1, FE-4's (b) reopened on its trigger —
 nine ports' measured need, #1819 §13; `program-gap-213-destructuring-parameter`,
 `program-gap-213b-destructuring-parameter-def-and-miss`)*.

A call's `name=value` argument binds the NAMED parameter of that name; a
label no named parameter takes is refused (CXER0100), naming it and the
parameter list — never dropped. A plain `[?fn ($a $b)]` and a
zero-parameter `[?def]` take no named argument at all *(RULED: GAPS-2,
#1821 §7; `program-gap283-unknown-named-argument`,
`program-gap283c-a-label-on-a-plain-fn-is-refused`,
`program-gap283d-a-declared-named-argument-binds`)*. Every list entry carries
the `$` sigil: an entry such as `alphabet='ab'` is refused at load with the
spelling to write (`program-gap283b-parameter-entry-without-sigil`).
A defaulted parameter (`$b=1`) is named-only: a call passing more
positional arguments than the list has positional parameters is refused
(CXER0100), the refusal pairing each surplus value with the next defaulted
parameter the call did not name and spelling the call to write — "`$b` has a
default and is passed by name: b=2" *(RULED: GAPS-2, #1821 §11;
`program-gap287-defaulted-parameter-named`,
`program-gap287b-defaulted-parameter-by-name`)*.
A whitespace-separated positional default follows a type annotation
(`$opts::map {}`, grammar [153b]); after an untyped `$name` the next entry is
another parameter (a bracketed form of captures alone being a destructuring
parameter, above) or the closing `)`. An entry that is not a parameter —
`($x 5)`, a literal form `($acc (1, 2))`, a sigil-less `name=value` — is
refused at load with the one CXDEF_PARSE parameter refusal, wherever it sits
and on `[?fn]` and `[?def]` alike *(RULED: GAPS-2, #1821 §8, read beside
#1819 §13; `program-gap284-non-parameter-refused`,
`program-gap284b-a-literal-form-after-an-untyped-def-parameter`,
`program-gap284c-a-literal-form-in-a-scan-step-parameter`,
`program-gap284d-typed-positional-default-still-reads`)*.

Mixing example:

```
[?def http-get
 scope=public
 ($url::string $timeout=30 *$extra-headers)
 [...]]

[$http-get "https://example.com"]
[$http-get "https://example.com" timeout=60]
[$http-get "https://example.com" "Authorization: Bearer x"]
[$http-get "https://example.com" timeout=60 "X-Trace: abc"]
```

#### §12.2.5 Type annotations

Type annotations are CX data values per §12.7. Two forms:

- **`[returns T]`** clause on the directive, alongside the
 `scope=` attribute.
- **`name::T`** inline in the parameter list, immediately after
 the parameter name (glued `::` .

Both are optional. A `[?def]` without annotations is dynamically
typed at the call boundary.

```
[?def find-user
 scope=public
 [returns [or Person null]]
 ($id::string)
 [...]]

[?def list-users
 scope=public
 [returns [sequence Person]]

 [...]]
```

Under `--strict` (the CLI flag on run/eval — the ONE dial;
`CX_STRICT_TYPES` is RETIRED, stream 16 W5), annotation mismatches
raise errors at the call boundary:

| Mode | Mismatched call arg | Mismatched return |
|---|---|---|
| `--strict` on | `cx-err:CXER0206` | `cx-err:CXER0207` |
| Default | annotations ignored at runtime; tooling still reads them | annotations ignored |

Conformance test runs and CI invocations are expected to set
`--strict`. Production / interactive runs default to off so
annotations never become a perf cost in the hot path.

`[throws T]` is reserved as a sibling clause to `[returns T]` but
its **semantics are not specified** in this revision.

#### §12.2.6 Errors

| Code | Wire | When raised |
|---|---|---|
| `E_DEF_NOT_TOP_LEVEL` | `cx-err:CXER0204` | `[?def]` inside expression / function body; `[?const]` inside a function body (§12.3) |
| `E_DEF_REDECLARED` | `cx-err:CXER0205` | Same-name `[?def]` declared twice in a module |
| `E_TYPE_ARG_MISMATCH` | `cx-err:CXER0206` | `--strict` — argument fails parameter type annotation |
| `E_TYPE_RETURN_MISMATCH` | `cx-err:CXER0207` | `--strict` — return fails `[returns T]` annotation |
| `E_COMMAND_CONTRACT` | `cx-err:CXER0239` | static command-contract violation (§12.2.7): `pure` + non-empty `[effects]`; `[compensates]` naming an unknown def or a non-command |
| `E_CAP_UNKNOWN` | `cx-err:CXER0274` | unknown capability name declared in `[effects …]` (the fail-closed grant-surface refusal, `security.md` C2 — same code, same posture) |
| `E_CAP_DENIED` | `cx-err:CXER0271` | an effect point outside the command's declared `[effects]` set, reached during the body's dynamic extent (§12.2.7 narrowing) |

#### §12.2.7 Command clauses — `[requires]` / `[preconditions]` / `[effects]` / `[idempotent]` / `[compensates]`

(Commands and effects — the stream-6 surface; governing design in
`commands_effects.md`, letters L109/L110 + the L139 amendment. Grammar
`[152a]`/`[152d–h]`.)

**A command def IS a `[?def]` with an `[effects]` clause — that clause
is THE normative discriminator.** There is no `[?command]` directive:
the command surface is additive clause-children on the one `[?def]`
form, exactly like `[returns T]`. Each clause kind may appear **at most
once** per def; a repeat is a parse error.

- **`[effects [CAP scope*]*]`** — the declared effect set: each item
  names a capability from the closed `security.md` §2 list, optionally
  scoped (C4 canonical scope strings; scopes carried at v1, enforced
  per-domain as each scoping domain lands — the §6 C1 posture).
  **Checked**: an unknown capability name is the fail-closed
  `E_CAP_UNKNOWN` (`cx-err:CXER0274`) at def registration — the same
  refusal a typo'd host grant gets, for the same reason. **Enforced**:
  for the body's dynamic extent the active capability set narrows to
  (caller's grant ∩ declared set) — `[?with-caps]`-like, narrow-only,
  the private-range policy field cleared — so an effect point outside
  the declaration raises `E_CAP_DENIED` (`cx-err:CXER0271`) at the
  effect point. Effect conformance is enforced; type conformance is
  advisory (§12.2.5) — the house asymmetry, now with the command
  surface on the enforced side. An **explicit** `pure` plus a
  **non-empty** `[effects]` is the static contradiction
  `E_COMMAND_CONTRACT` (`cx-err:CXER0239`) by the §6.5.1
  effect-totality theorem; an UNANNOTATED def with a non-empty
  `[effects]` is `impure` **by implication** (declaring effects IS
  declaring impurity — the purity default resolves to `impure`, no
  redundant bareword required); `pure` plus an **empty** `[effects]`
  is legal (a declared-no-gated-effect command).
- **`[requires REQUIREMENT+]`** — authority requirements: `cap:`
  address string literals (reserved reference prefixes, governance) or
  capability barewords. Resolution is **fail-closed** at the trust
  boundary (`commands_effects.md` — the propose/commit machinery).
- **`[preconditions EXPR+]`** — contract predicates, captured verbatim
  (the PathPredicate.source convention). Evaluated at **propose**;
  **re-checked at commit** — divergence is a loud refusal
  (`commands_effects.md`, two-times enforcement).
- **`[idempotent ([window DUR])?]`** — declares the command idempotent
  and retry-safe; an undeclared command is NOT idempotent and
  retry-unsafe (deny-by-default). **Effect-boundary dedup at the direct
  call**: a structurally-identical repeat call inside the window is a
  dedup hit returning the PRESENT wrapper `[deduped <original
  outcome>]` (never the absence channel); only a SUCCESSFUL outcome
  records (a failed attempt leaves no record, so `[?retry]`
  re-executes — this is precisely what makes `[?retry]` safe around a
  command). **Key**: an explicit caller key wins — the reserved
  call-site named argument `idempotency-key=` (it never binds a
  parameter); the derived default hashes the command's **Tier-2
  address** + the **param-name → value record AFTER defaulting** +
  the tenant, so positional vs named spelling of the same call is ONE
  key. The cap-set and authority basis are recorded, never keyed. A
  malformed `[window DUR]` duration is `E_COMMAND_CONTRACT`
  (`cx-err:CXER0239`). Absent `[window]` = no expiry (declare a window
  on server-resident commands); expiry reads the engine clock (the
  `[?test-clock]`-advanceable resilience posture). The durable
  commit-boundary dedup (must-not-exist CAS + journaled fact) and the
  retention-cover extension are specified in `commands_effects.md` /
  `journal.md` §4.9.
- **`[compensates NAME]`** — pairs this command with its compensating
  command. NAME must resolve to a **sibling** `[?def]` that is itself a
  command (carries `[effects]`); violation is `E_COMMAND_CONTRACT`
  (`cx-err:CXER0239`). At module level the pairing is order-independent
  (§12.5 two-pass); at program (script) top level the target must be
  declared before its pairing def (script declarations are sequential).
  Deployment/coordination metadata — **outside the Tier-2 hash**.

**Identity (S0 rule).** Every command clause is OUTSIDE the Tier-2
`computes-as:` hash — the excluded-by-default closed participating
list is unchanged. Adding or editing a clause moves the def's **Tier-1
source address** (it is new definition text — the trust key propose
mode binds, per the L139 amendment) but never its Tier-2 semantic
identity.

**Purity interaction.** `[effects]` does not replace the purity
classifier: an `impure` command body is still checked by the §6.5.x
rules; the narrowing only bounds WHICH capabilities its effect points
may charge. The §6.5.1 alignment invariant (capability-gated ⇒ impure)
guarantees a checker-accepted `pure` body reaches no effect point —
which is why a non-empty declaration on a `pure` def is a contradiction
rather than a dead letter.

### §12.3 `[?const]` — module-level constants

```
[?const NAME EXPR]
[?const scope=public NAME EXPR]
[?const lazy NAME EXPR]
[?const scope=public lazy NAME EXPR]
```

`[?const]` declares a named, **immutable** module-level value.
Like `[?def]`, `[?const]` is only legal at module top level. A
`[?const]` written inside a function body — a `[?def]`, `[?fn]` or
closure body, at any depth under it (a `[?let]` frame included) —
raises `cx-err:CXER0204 E_DEF_NOT_TOP_LEVEL`, the code of the nested
`[?def]` (§12.2.1), when the body runs and before its value
expression is evaluated: no binding is made, so a body can never
rebind a module's const on each call (§12.3.3)
(program-const-nested-in-fn-CXER0204,
program-const-nested-in-def-let-CXER0204,
program-const-top-level-still-binds; cx-core-code#235).

#### §12.3.1 Eager by default

By default a `[?const]` value is computed at module load.
Cyclic or failing eager `[?const]`s fail the module load fast
(see §12.5).

#### §12.3.2 `lazy` modifier

`[?const lazy NAME EXPR]` defers evaluation to **first read**.
The value is **memoized** after the first access. First-call
latency is higher; load latency is lower. Use `lazy` for:

- Expensive load-time work that may not be needed (large table
 builds, file reads, network fetches).
- Recursive dependencies between modules where eager order can't
 be satisfied.

If an eager `[?const]` references a lazy `[?const]`, the eager
const forces the lazy one. Standard memoization semantics.

#### §12.3.3 Never mutable

`[?const]`s are **single-assignment**. There is **no** `mutable`
modifier, no reassignment syntax, no rebinding. Module-level
mutable state is out of scope; if a future use case
requires it, a separate directive will be proposed.

#### §12.3.4 Errors

| Code | Wire | When raised |
|---|---|---|
| `E_DEF_NOT_TOP_LEVEL` | `cx-err:CXER0204` | `[?const]` inside a function body (§12.3) |
| `E_CONST_CYCLE` | `cx-err:CXER0214` | Cyclic `[?const]` dependency at load time |
| `E_CONST_BODY_FAILED` | `cx-err:CXER0215` | Eager `[?const]` expression raised an error |

### §12.4 Packages — directory and zip-archive shapes

A **package** is a collection of `.cx` files plus a `cx.pkg`
manifest declaring metadata and public sub-paths. Two on-disk
shapes are normative.

#### §12.4.1 Directory shape

A directory containing a `cx.pkg` manifest at its root, plus one
or more `.cx` files:

```
cx-stdlib/
 cx.pkg [; manifest at root ]
 strings.cx [; single-file leaf ]
 json/
 main.cx [; multi-file entry point ]
 encoder.cx [; private to json package ]
 decoder.cx [; private ]
 http/
 main.cx
```

Resolution

- `[?lib 'pkg/strings']` first tries `strings.cx` (single-file leaf).
- If not found, tries `strings/main.cx` (multi-file form).
- A `cx.pkg` manifest entry overrides convention.

#### §12.4.2 Zip-archive shape — design adopted, implementation deferred

A `.zip` archive is a first-class package container. The archive's
root holds `cx.pkg`; the manifest enumerates which sub-paths inside
the archive are public.

Per,
the zip-archive surface is **designed but its runtime
implementation lands in a follow-up release**. The grammar
productions, manifest shape, and lockfile encoding are locked now; the actual
zip-extract + memory-mount code ships when a real consumer
materialises (or when the bundled stdlib grows large enough to
benefit from archive packaging).

When the runtime ships, extraction defaults to **on disk**, with
opt-in **in-memory** mode via the per-import modifier
`[?lib 'foo' in-memory]` or the global flag
`cx FILE --in-memory ...`.

#### §12.4.3 Manifest — `cx.pkg`

```
[cx.pkg version=1
 name=STRING
 package-version=STRING?
 [sub-paths
 [public NAME FILE-PATH]*
 [private NAME FILE-PATH]*]
 description=STRING?]
```

The manifest enumerates which sub-paths inside the package are
public (reachable via `[?lib 'pkg-name/sub-path']`) versus private
(only reachable internally to the package). Sub-paths absent from
the manifest are **not reachable** from importers even if the
file exists in the package directory.

Worked example:

```
[cx.pkg version=1
 name="cx-stdlib"
 [sub-paths
 [public "strings" "strings.cx"]
 [public "json" "json/main.cx"]
 [public "json/encoder" "json/encoder.cx"]
 [public "http" "http/main.cx"]]]
```

#### §12.4.4 Multi-file packages — entry-file re-exports

When a package has multiple `.cx` files, the **entry file
controls the public surface** via explicit re-exports:

```
[; json/main.cx ]
[?lib './encoder.cx']
[?lib './decoder.cx']

[?def encode scope=public ($v) [encoder/encode $v]]
[?def decode scope=public ($s) [decoder/decode $s]]
```

Adding a non-re-exported file to the package directory does
**not** automatically expand the public surface.
This is the discipline that prevents accidental ABI leaks.

### §12.5 Two-pass module load

Loading a module is a two-pass (logically three-step) operation.
The semantics are load-bearing: they enable order-independent
declarations, well-defined `[?const]` evaluation, and mutual
recursion without forward declarations.

#### §12.5.1 Pass 1 — declaration registration

Parse the module. For each `[?def]`, `[?const]`, and `[?lib]`
directive, register the name into the module's binding table.
No bodies are evaluated; no `[?const]` expressions are
evaluated. Errors at this pass:

- Duplicate name within the module — `cx-err:CXER0205`.
- Malformed directive — `cx-err:CXER0212`.
- Insecure transport in `[?lib]` — `cx-err:CXER0208`.
- Unresolvable resolver — `cx-err:CXER0213`.

A `[?def]` or `[?const]` body that does not parse is refused at the line and
column of the offending token **in the file the body is written in** — the
program's file run directly, the module's file through `[?lib]` (which the
refusal names) — never at a line counted from the body's first byte (#1777;
GAPS-1; `program-gapsdiag-182-const-body-position`). `cx lint` and
`cx:lint` parse every `[?def]` and `[?const]` body where it stands and refuse
the same body with the same sentence (GAPS-1;
`cx-184-gap-181-lint-reports-a-def-body-that-does-not-parse`,
`cx-185-gap-181-lint-reports-a-const-body-that-does-not-parse`).
A module whose text does not read is refused at this pass, naming the module
and the line, exactly as a direct run of the file refuses it — a block
comment `[; …` that never closes (a `[` inside it, such as an interval
`[0, 360)`, opens a nested level) is that refusal, never a module that
loads empty *(RULED: GAPS-2, #1821 §6;
`io-file-fixture-003-gap282-a-module-whose-block-comment-never-closes-is-refused`,
`io-file-fixture-004-gap282-a-balanced-comment-still-loads`)*.

#### §12.5.2 Pass 2 — constant evaluation (topological)

Build the reference graph over `[?const]` declarations
(edge `A → B` if `A`'s expression references `B`, or calls a `[?def]`
whose body — or the body of a def it calls, transitively — reads `B`;
a def's own parameter names shadow no const) *(RULED: GAPS-1)*. A
def called from a const body therefore sees every const it reads
(program-const-calls-def-001, program-const-calls-def-002). Topologically
sort. Evaluate `[?const]`s in dependency order. Lazy `[?const]`s
are registered as thunks; they evaluate on first read. Errors:

- Cyclic constant dependency — `cx-err:CXER0214`.
- `[?const]` body throws an error — `cx-err:CXER0215`.

#### §12.5.3 Pass 3 — module callable

After passes 1 and 2 succeed, the module is callable: its
public surface is exposed to importers, and its `[?def]`s can
be invoked.

#### §12.5.4 Function bodies are evaluated lazily

`[?def]` bodies are **not** evaluated at load time — they run
only when the function is called. This means a `[?def]` may
reference a `[?const lazy …]` whose evaluation has not yet
fired: that is well-formed; the lazy const fires on its first
read inside the body.

#### §12.5.5 Mutual recursion and order independence

```
[?def even? ($n)
 [?if [= $n 0] [then true]
 [else [$odd? [- $n 1]]]]]

[?def odd? ($n)
 [?if [= $n 0] [then false]
 [else [$even? [- $n 1]]]]]
```

Both functions see each other. The two-pass load gathers all
declarations before any function body executes. Likewise for
`[?const]`:

```
[?const B [* A 10]] [; references A; works fine ]
[?const A 5]
```

The topo-sort in §12.5.2 picks the evaluation order based on
references, not source order.

#### §12.5.6 Cross-module cycles

Cycles in the **module import graph** are detected at load
time and raised as `cx-err:CXER0210`. Cycles between
`[?const]`s across modules are a special case of
`cx-err:CXER0214`.

### §12.6 Visibility — `scope=public` (private default)

Visibility is declared via the `scope=` attribute on `[?def]`
and `[?const]`:

```
[?def helper ($x) ...] [; private; not exported ]

[?def serve
 scope=public
 ($request)
 ...] [; public; exported ]

[?const VERSION "1.0"] [; private ]

[?const scope=public PUBLIC-VERSION "1.0"] [; exported ]
```

**Module-private is the default.** Only definitions with
`scope=public` are visible to importers. The attribute-shaped
`scope=` modifier is the same mechanism used elsewhere in CX
for declarative qualifiers.

Referencing a member that exists in another module but is not
exported (private, or absent from the package manifest / entry-file
re-exports per §12.4) raises `cx-err:CXER0216` (E_VISIBILITY) — a
distinct diagnostic from `CXER0213` (E_LIB_UNRESOLVABLE), which is
reserved for resolver strings that match no module at all. The
visibility error names the member and the module that owns it.

**`scope=platform` — the third visibility** (cx-private#1680, RULED:
STREAM-1). A member declared `scope=platform` is visible to an importing
module whose resolver source is in a **bundled** namespace —
`cx-platform/…` or `cx-stdlib/…`, which only the stdlib bundle registers —
and to no one else: a program, a file module (`./x.cx`) and a URL module
naming it are refused `CXER0216`, exactly as for a private member, with
the message naming the platform scope. It exists for a module-internal
seam one bundled module calls at another's effect point (SEC-1's
secrets resolve seam) without putting it on the `[?lib]` surface a
program sees. A bundled importer reaches it by its QName
(`[$secrets:resolve …]`); `only=` may name it, and a program's `only=`
still receives nothing for it. Same-module reads are unaffected. Cases:
`program-def-visibility-platform-module-reaches-the-seam`,
`program-def-visibility-platform-program-refused`,
`program-def-visibility-platform-file-module-refused`; the data parser's
`fmt-086-scope-platform-reads-and-formats`.

### §12.7 Type-expression grammar (types-as-data)

Type expressions are CX data values. Every compound type is a
bracketed form; every atomic type is either a lowercase **kind**
name or a capitalized **element-name**.

```
Type ::= KindName | ElementName | BracketType
BracketType ::= '[' TypeHead Type+ ']'
TypeHead ::= 'or' | 'sequence' | 'iterator'
KindName ::= 'string' | 'int' | 'float' | 'bool' | 'null' | 'atom'
 | 'bytes' | 'date' | 'datetime'
 | 'element' | 'sequence' | 'map' | 'iterator'
 | 'array'
 | 'document' | 'text' | 'scalar-node' | 'comment' | 'pi' | 'directive'
 | 'function' | 'path'
 | 'any' | 'number'
 | RefinementName
RefinementName ::= 'decimal' | 'bigint'
 | 'i8' | 'i16' | 'i32' | 'i64' | 'u8' | 'u16' | 'u32' | 'u64'
 | 'f16' | 'f32' | 'f64' | 'duration' | 'period' | 'instant' | 'secret'
 /* storage-precision refinements per grammar.ebnf [26a]; each
    refines one of the nine scalar kinds (cxdm.md §2.3). */
ElementName ::= /* capitalized identifier; an element with that name */
```

#### §12.7.1 Kinds — lowercase, atomic

The lowercase identifiers in `KindName` each name one of CX's
value kinds:

- Scalars — the nine CXDM scalar kinds: `string`, `int`, `float`,
 `bool`, `null`, `atom`, `bytes`, `date`, `datetime`.
- Scalar refinements (`RefinementName`) — the storage-precision
 names of `grammar.ebnf [26a]`: `decimal`, `bigint`, `i8`..`i64`,
 `u8`..`u64`, `f16`/`f32`/`f64`, `duration`, `period`, `instant`, `secret`.
 Each refines one of the nine kinds (`cxdm.md` §2.3); in a type
 position it matches values of its underlying kind carrying the
 declared precision/representation.
- Containers: `element`, `sequence`, `map`, `iterator`, `array`.
- Other Nodes: `document`, `text`, `scalar-node`, `comment`, `pi`,
 `directive` (the non-Element Node kinds, `cxdm.md` §2.2). With
 `element` and `array` these complete the CXDM Item taxonomy so the
 `::T` value-kind test (§5.2 rule 14) names every kind.
- Other: `function`, `path`.
- `err` — an `[err …]` value (§9): `$e::err` binds a matched err whole and
 misses every other value, in a `[case]` arm, a `[?for]` typed bind and a
 `::err` parameter alike (program-is-err-003) *(RULED: GAPS-1)*.
- `any` — the top type; matches a value of any kind. `number` —
 shorthand for `[or int bigint decimal float]` (matches every numeric
 kind). `integer` — shorthand for `[or int bigint]` (an integer of any
 width) *(RULED: GAPS-2, GAPS-1; #1819 §12,
 `program-gap-212-integer-and-number-type-tests`,
 `program-gap-212b-number-and-integer-arms`)*.

A lowercase word after `::` that is none of these names — in a pattern
(`_::integer`, `$v::str`) or in a parameter annotation (`$x::nubmer`) — is
refused at load, the refusal naming the known kinds; it never loads as a
test that admits every value *(RULED: GAPS-2, #1821 §1;
`program-gap277-unknown-kind-refused`,
`program-gap277b-unknown-kind-in-parameter-annotation`,
`program-gap277c-a-known-kind-still-tests`)*.

Bare `element` matches any element regardless of name — and only an
element: an array, a sequence or a map is not one, so `_::element` and
`_::array` never both match a value *(RULED: GAPS-2, GAPS-1; #1819 §6,
`program-gap-206-element-type-test`)*; bare
`sequence` matches any sequence regardless of item type; bare
`iterator` matches any lazy iterator (the §8 Iterator kind)
regardless of item type.

#### §12.7.2 Element-name types — capitalized

A capitalized identifier matches elements whose head name equals
that identifier:

- `Person` matches `[Person …]`.
- `Token` matches `[Token …]`.

The capitalization convention is the disambiguator: lowercase =
kind, capitalized = element name. This matches CX's existing
convention (atoms `:ok` lowercase; element heads capitalized
when naming a type).

#### §12.7.3 Union types — `[or T1 T2 …]`

```
[or Person null]
[or [sequence Token] Error]
[or string int]
```

Bracketed n-ary form. The head `or` is a type-position keyword;
its meaning in expression position is unrelated.

#### §12.7.4 Sequence / iterator parameterisation — `[sequence T]`, `[iterator T]`

```
[sequence string]
[sequence Person]
[sequence [or Person null]]
[iterator element]
```

`[sequence T]` is more specific than bare `sequence`; bare
`sequence` matches any sequence including empty. `[iterator T]`
parameterises the lazy Iterator kind (§8) by item type the same
way; bare `iterator` matches any iterator. The item type `T` is
the element type each `[?to-sequence]` / iteration step yields.

#### §12.7.5 No nullable shorthand

`[or T null]` is the canonical nullable form. There is **no**
`T?` postfix shorthand and **no** `[? T]` directive form.

#### §12.7.6 Dev-strict / prod-silent validation

Type expressions are inert data in default execution. Under
`--strict` (the CLI flag on run/eval; `CX_STRICT_TYPES` is RETIRED —
stream 16 W5 made the flag real and single) the evaluator enforces:

- Each call site checks every `name::T` parameter annotation;
 mismatched arg → `cx-err:CXER0206`.
- Each return checks the `[returns T]` annotation;
 mismatched return → `cx-err:CXER0207`.
- An ELEMENT-NAME type whose name has a registered/pinned schema
 (validate.md §3.2 registration; `cx.lock` `[schemas]` pins) checks
 by SCHEMA VALIDATION — the schema's own `of=` root subsumes the
 head match; an unpinned element-name checks by head match; a pinned
 name whose content is unavailable fails CLOSED.
- `[?pipe]` stage flow pre-checks BEFORE execution: adjacent no-hole
 `[?def]` stage boundaries whose declared `[returns T]`/`::T` cannot
 compose refuse `cx-err:CXER0206` before any stage runs (Layer B —
 declarations are the contract; undeclared boundaries are silent).
 The same rule surfaces as `cx lint` CX-L008 (warn default) — the
 adoption dial.

Type expressions do not execute. A `[returns Person]` annotation
is data; the `Person` element type is referenced structurally,
not computed. Cycles involving type expressions do not exist
because types-as-data is not an evaluation graph.

### §12.8 Cross-references

- — `[?def]` semantics, parameter shapes, type-annotation grammar, dev-strict validation. Normative for §§12.2 and 12.7.
- — module loading, scoping, namespacing, lockfile, packages. Normative for §§12.1, 12.3, 12.4, 12.5, 12.6.
- `lockfile.md` — `cx.lock` format.
- `stdlib.md` — bundled `cx-stdlib` surface.
- `grammar.ebnf` productions [149]–[159] — EBNF for `[?lib]`, `[?def]`, `[?const]`, type expressions, lockfile, manifest.
- `ast.md` — `LibNode`, `DefNode`, `ConstNode`, `TypeExprNode` shapes.
- `abi.md` §3 cap bits 34 (`[?def]`) and 35 (`[?lib]`).

---

## §13. `[?cx include]` lexical inclusion

`[?cx include=PATH]` is the document-level lexical-inclusion
directive — the companion to the module system (§12) for composing
data documents from multiple files. It is a `CXDirective`
(`grammar.ebnf [34]`), distinct from the `[?<name>]` program
directives registered in §4.1.

The module system (§12) imports compiled module values into a binding
table; `[?cx include]` splices another file's element-level children
into the parent AST at parse time. Modules are reusable code;
includes are reusable document fragments.

### §13.1 Syntax

```
[?cx include=PATH]
```

The directive accepts exactly one attribute, `include`, whose value
is a path string. Additional attributes on the same directive are a
parse error.

```cx
[users
 [?cx include=lib/admins.cx]
 [user name=carol]
]
```

```cx
[?cx include=defaults.cx]              # legal
[?cx include='lib/util.cx']            # legal — single-quoted
[?cx include="config/prod.cx"]         # legal — double-quoted
[?cx include=foo.cx other=bar]         # parse error
```

The directive appears at any position where a CX node may appear.

### §13.2 When resolution runs

Include resolution is **opt-in**. By default, `[?cx include=…]`
directives are preserved as `CXDirective` nodes in the parsed AST
and the parser does not open the referenced files.

A caller enables resolution by supplying an *include root* — an
absolute directory path against which include paths are validated.
With a root supplied, every `[?cx include=…]` directive resolves
during the parse pipeline.

```sh
cx --include-root=/proj main.cx
cx --json --include-root=. main.cx > resolved.json
```

The `--include-root` flag accepts an absolute path or `.` (the
current working directory, expanded to absolute at flag-parse time).
Without the flag, the CLI parses the input without resolving
includes. Resolution READS the included files, so the CLI's pass needs
the `read` grant (`security.md` §2's read row names `[?cx include]`); with
the flag and no `--allow-read` the CLI refuses `cx-err:CXER0271`, naming
`--allow-read`, before it opens any file *(STREAM-1, cx-core-code#37;
cx-private `property-gate-029-include-without-read`)*.

C ABI and per-binding parse entry points expose an optional
`include_root` parameter; see `abi.md` and `misc/bindings.md`.

### §13.3 Path resolution

#### §13.3.1 Relative paths only

Include paths are **relative**. Absolute paths raise
`cx-err:E901 INCLUDE_ABSOLUTE_PATH`.

```cx
[?cx include=/etc/passwd]              # E901
[?cx include=C:\Windows\system.ini]    # E901
[?cx include=\\server\share\foo.cx]    # E901 — UNC
```

A relative path is resolved against the **directory of the file
containing the directive**, not against the include root. For the
**entry document** (the buffer or file the caller passed to the
parser), the "directory containing the directive" is the include
root itself.

#### §13.3.2 No URL schemes

A path containing `://`, or starting with `file:`, `http:`,
`https:`, `ftp:`, `gopher:`, or `data:`, raises `cx-err:E903
INCLUDE_URL_REJECTED`. The parser does not perform network I/O.

#### §13.3.3 Traversal check

After lexically resolving `..` segments and joining against the
including file's directory, the resulting path MUST lie under the (`cx-147`)
include root. A path that escapes the root raises `cx-err:E902
INCLUDE_PATH_ESCAPES_ROOT`.

```
include_root: /proj
file:         /proj/lib/util.cx
directive:    [?cx include=../../etc/secrets.cx]
resolved:     /etc/secrets.cx   ← rejected (E902)
```

The check is lexical (collapse `..` segments before comparing).
Symlinks are followed when the file is opened; a symlink whose
target lies outside the include root is rejected by the same rule
applied to the resolved (post-symlink) path.

#### §13.3.4 Path-separator portability

Inside the directive, `/` is the path separator regardless of host
platform. The host's native separator is used only when opening the
resolved file. A `\` in the directive is interpreted literally; the
parser does not auto-translate.

### §13.4 What gets inlined

When `[?cx include=path]` resolves to a parsed CX document *D*, the
directive node is replaced in the parent AST by *D*'s element-level
children, in source order:

- **Inlined:** `Element`, `Comment`, `PI`, `RawText`, `Scalar`,
  `Text`, `BlockContent`, `AliasElement`, `EntityRef` at *D*'s top
  level.
- **Not inlined:** `XMLDecl`, `DoctypeDecl`, and any other
  `CXDirective` at *D*'s top level. These are valid in *D*'s own
  standalone parse but are discarded at splice time.
- **Discarded:** the `[?cx include=…]` directive node itself.

Position in the parent is preserved: every inlined node takes the
position of the consumed directive. Document order is preserved
across the splice boundary. A file with no element-level children
inlines as nothing.

```cx
# defaults.cx:
[server host=localhost]
[server host=backup]
[client timeout=30]

# main.cx:
[config
 [?cx include=defaults.cx]
 [client retries=3]
]

# after resolution:
[config
 [server host=localhost]
 [server host=backup]
 [client timeout=30]
 [client retries=3]
]
```

### §13.5 Resolution timing

Include resolution runs as a distinct pass between parsing and the
existing namespace / ID resolution passes:

1. **Parse** the entry document into an unresolved AST.
2. **Include-resolve** the AST (recursively, per §13.6 and §13.7).
3. **Namespace-resolve** per `cxdm.md` §3.
4. **ID-resolve** per `cxdm.md` §4.

An included file's namespace declarations and ID declarations are
applied *as if they had been authored inline at the directive site*.
A duplicate ID across the include boundary is a parse error per
`cxdm.md` §4.

### §13.6 Cycle detection

The parser maintains an *include stack* during resolution: an
ordered list of canonicalized absolute paths of files currently
being expanded. A directive whose resolved path is already on the
stack raises `cx-err:E904 INCLUDE_CYCLE`.

```cx
# loop.cx
[?cx include=loop.cx]                  # E904
```

A diamond include (`A` → `B` → `D` and `A` → `C` → `D`) is **legal**:
`D` is not on the stack at either site because it was popped between.

### §13.7 Depth limit

Include-stack depth is bounded by `max_include_depth`, defaulting to
**8**. Depth-9 raises `cx-err:E905 INCLUDE_DEPTH_EXCEEDED`. The
limit is configurable via the same per-call options that expose
`max_depth` (element nesting) and the allocation cap. The element-
nesting limit and the include-depth limit are independent.

### §13.8 Errors

`[?cx include]` is lexical inclusion resolved at **parse / document-
assembly time** (cxdm.md §4.4), so its errors are **data-parse codes
in the `E` namespace**, normatively registered in `cxdm.md §11` — not
CX-code `CXER` codes. (The `CXER0250–CXER0259` range is reserved/retired
for this reason; see §9.4.)

| Symbolic name | Wire code | When raised |
|---|---|---|
| `INCLUDE_ABSOLUTE_PATH` | `cx-err:E901` | Absolute or UNC path supplied |
| `INCLUDE_PATH_ESCAPES_ROOT` | `cx-err:E902` | Resolved path escapes the include root |
| `INCLUDE_URL_REJECTED` | `cx-err:E903` | URL-shaped include path |
| `INCLUDE_CYCLE` | `cx-err:E904` | Include stack already contains the resolved path |
| `INCLUDE_DEPTH_EXCEEDED` | `cx-err:E905` | `max_include_depth` exceeded |
| `INCLUDE_FILE_NOT_FOUND` | `cx-err:E906` | Resolved file does not exist |
| `INCLUDE_NOT_READABLE` | `cx-err:E907` | *(reserved — surfaced via the `E909` carrier in the current impl; see cxdm.md §11)* |
| `INCLUDE_NOT_REGULAR_FILE` | `cx-err:E908` | Resolved path is a directory or non-regular file |
| `INCLUDE_IO_ERROR` | `cx-err:E909` | Permission denied or I/O failure on read |
| `INCLUDE_NOT_UTF8` | `cx-err:E910` | Included file bytes are not valid UTF-8 |
| `INCLUDE_PARSE_FAILED` | `cx-err:E911` | Included file failed its own parse |

`INCLUDE_NOT_UTF8` and `INCLUDE_PARSE_FAILED` carry both the
included-file location (line / column inside the included file) and
the directive site that opened it, joined by an `included from …`
chain:

```
parse error: unexpected '}' at /proj/lib/util.cx line 12 col 8
 included from /proj/main.cx line 4 col 1: [?cx include=lib/util.cx]
```

### §13.9 Conversion across formats

| Format | Behavior |
|---|---|
| CX → CX, resolution disabled | Directives preserved as `[?cx include=…]` |
| CX → CX, resolution enabled | Directives consumed; included content inlined |
| CX → XML, resolution disabled | Directives emit as `<?cx include="…"?>` PI |
| CX → XML, resolution enabled | Directives consumed; included content emitted inline |
| XML → CX | `<?cx include="…"?>` PI parses as `CXDirective`; resolution applies if enabled |
| CX → JSON / YAML / TOML / MD | Directives preserved when disabled, consumed when enabled |

With resolution disabled, CX → any format → CX preserves directives
byte-for-byte; with resolution enabled, the round-trip is across the
resolved document, not the source.

### §13.10 Example — modular document with cross-file ID refs

```cx
# glossary.cx
[term #t-rest definition='Representational State Transfer']
[term #t-rpc definition='Remote Procedure Call']

# article.cx
[doc
 [?cx include=glossary.cx]
 [para
  APIs broadly fall into two families: [ref @t-rest]-style and
  [ref @t-rpc]-style.
 ]
]
```

After resolution the references `@t-rest` and `@t-rpc` resolve
against the merged document's ID table, exactly as if the glossary
terms had been authored inline (`cxdm.md` §4).

### §13.11 Resolved-vs-inline equivalence

The merged AST after include resolution is indistinguishable from
the AST of an equivalent inline-authored document:
`canonical(resolve(A)) == canonical(B)` whenever *B* is the inline-
equivalent of *A*'s resolved form. This is the property that lets
adopters refactor between single-file and multi-file CX without
changing downstream behavior.

### §13.12 Cross-references

- `grammar.ebnf [34]` — `CXDirective` production.
- `ast.md` — `CXDirective` node shape.
- `cxdm.md §3` — namespace scoping over the merged AST.
- `cxdm.md §4` — ID merge contract across the include boundary.
- `canonical.md` — canonical-form equivalence (§13.11).

---


## §14. Evaluation semantics — the clean-room core

This section is the normative home of the EVALUATION layer (stream 22,
letters 70–76): the bar is a conforming implementation buildable from
`spec/` + `conformance/` alone. The parse layer has a formal semantics
(grammar.ebnf + the witness corpus); this section gives the evaluation
layer its own — not as a full small-step calculus over 79 directives
(rejected: un-gateable paper review), but as ONE construction: a small
core (§14.2), the remaining directives as desugarings/compositions over
it (§14.3), a numbered register of observable-order rules (§14.4), and
an evaluation-witness corpus discharging every rule with a
DISCRIMINATOR PAIR — two fixtures whose expected outputs differ under
the two candidate readings (`witnesses.txt` kinds `eval`/`trace`, plus
`rule=`-tagged conformance cases; the rule → witness map is a corpus
query, never a maintained list).

### §14.1 The environment (a defined object)

An evaluation environment is exactly four parts:

1. **The lexical frame** — an immutable-by-default name → value map.
   Binding forms extend it; nothing mutates an existing binding in
   place. Call frames copy-on-write: aliased frames are read-only
   until the first write at that scope.
2. **The closure snapshot** (rule EV-CLOSURE-CAP) — a closure captures
   its defining environment BY SNAPSHOT at creation time: the captured
   frame is a copy, insulated from later rebindings in the creating
   scope (observable across `[?loop]` iteration rebinding — see the
   register). A closure additionally carries its defining SCOPE for
   module-sibling resolution (§12.5); scope resolution is by
   reference, bindings by snapshot.
3. **The dynamic-context stack** — `[?with-scope]` (§8.10.8) pushes a
   flat entry list for its body's dynamic extent and restores on every
   exit edge (normal and error). Spawned bodies inherit a SNAPSHOT
   taken at spawn time, never a live alias.
4. **The current-task slot** — the executing worker/future identity,
   consulted at the §10.5.4 cancellation points. It is thread-scoped
   and propagates only within one task's call chain.

### §14.2 The core forms

Eight core forms; everything else in the §4.1 registry is a desugaring
or a composition over them:

| Core form | Meaning |
|---|---|
| **bind** | extend the lexical frame with name → value, in source order, each binding visible to the next (rule EV-LET-SEQ — let* IS the semantics) |
| **apply** | invoke a callable with evaluated arguments (order: rule EV-ARG-ORDER); parameters bind as a fresh frame over the closure's snapshot |
| **construct** | build a data value (element / sequence / array / map) from evaluated parts — attributes evaluate first (source order), then body items (source order): rule EV-ARG-ORDER |
| **match** | destructure a value against a pattern, binding on success (§8.2); the first matching arm wins, in source order |
| **iterate** | demand-driven production from a source (§6.7; pull protocol: rule EV-PULL — a combinator pulls exactly what it yields; lookahead only where documented; force budget: rule EV-BUDGET) |
| **sequence** | evaluate expressions in source order for effect and/or value; an `[err]` value short-circuits per §9.2 |
| **guard-with-caps** | narrow the capability set for a dynamic extent (§9.6/security.md §3); the capability check precedes the effect — a denied effect point NEVER executes (`program-caps-005`) (and never traces) |
| **spawn/await** | start a concurrent task (rule EV-ASYNC-SPAWN — spawn is EAGER; fire-and-forget completion is guaranteed) and join its outcome (§10.5); cancellation observes at the §10.5.4 points |

### §14.3 The desugaring / composition map

Every §4.1 registry directive, by core form (a directive listed under
several composes them; this map is the L70-D deliverable — the spec's
own shipped technique, e.g. `[?loop]` is "exactly the tail call the
form desugars to"):

| Core form | Directives |
|---|---|
| bind | `let`, `const`, `def` (module-level bind of a closure), `fn` (closure construction + EV-CLOSURE-CAP snapshot) |
| apply | `pipe` (left-fold of apply), `modify`, `eval`, `str` |
| construct | `element`, `attr`, `entry`, `name`, `quote`/`unquote`/`splice` (construction over program trees), `meta` |
| match | `match`, `if`/`else` (two-arm match on EBV), `for`'s pattern position, a `let` destructuring clause `[= PATTERN EXPR]` (RULED: LETD-1) |
| iterate | `for`, `for-array`, `for-map`, `map`, `reduce`, `filter`, `take`, `drop`, `take-while`, `drop-while`, `zip`, `enumerate`, `chunks`, `concat`, `cycle`, `scan`, `flatten`, `partition`, `group-by`, `to-sequence`, `to-array`, `to-map`, `view`, `views` |
| sequence | `do`, `loop` (trampolined tail recursion — desugars to bind + sequence + explicit `[break]`/`[continue]` exits), `with-open` (sequence + guaranteed close edge), `with-error-hook` |
| guard-with-caps | `with-caps`, `secret`, `reveal` |
| spawn/await | `async`, `await`, `await-all`, `await-any`, `await-race`, `worker`, `worker-handle`, `channel`, `send`, `receive`, `try-send`, `try-receive`, `close`, `select`, `subscribe`, `monitor`, `stop`, `wait-for`, `cancel`, `check-cancel`, `sleep` |
| (composition) | `retry`, `timeout`, `circuit-breaker`, `fallback`, `rate-limit`, `bulkhead` — resilience wrappers: sequence + apply + (for timeout/rate) the clock; `http-service`, `service-handle`, `http-client` — apply over the service registry; `lib` — module bind (§12.1); `with-scope` — dynamic-context push (§14.1 part 3) |

The `match` row's `[?match]` includes the CHAIN — `[?match E1 P1 … En Pn
[yield …] [else …]]`, the steps taken in source order with each expression
evaluated after the previous pattern bound (n = 1 is the single-arm
destructure-or-refuse form, unchanged) — and the chain stays wholly in this
partial half: `[?let]`'s `[= $name EXPR]` clause remains the **total** bind
(RULED: 1175-b), and its `[= PATTERN EXPR]` clause is the match row's
destructure-or-refuse (§8.5; RULED: LETD-1).

### §14.4 The observable-order register (normative rules)

Each rule is observable, so normative; each names the divergence it
forecloses and is discharged by a discriminator pair in the corpus
(`rule=` tag / `EV-…` witness ids). The pinned semantics ARE shipped
behavior except EV-WORKER-EXIT (ruled against shipped) and EV-PULL
(engine conformance lands with the runtime-representation stream).

| Rule | Normative semantics | Forecloses |
|---|---|---|
| **EV-RESULT-IMAGE** | §11.1a R1–R6 — ONE image from EVERY producer: CLI one-shot, CLI streaming, ABI, in-process (RULED: FE-7, #1148) | a mirror-renderer spec fork; a second default spelling behind any one producer |
| **EV-LET-SEQ** | `[?let]` bindings evaluate in source order, each visible to the next (let*) | parallel-let |
| **EV-CLOSURE-CAP** | capture by snapshot at creation (§14.1 part 2) | capture-by-reference |
| **EV-ARG-ORDER** | apply arguments evaluate left-to-right in source order; construct evaluates ATTRIBUTES first (source order), then BODY items (source order) — verified shipped behavior at finalization (the register's draft guessed one interleaved pass; the ruled posture pins what ships, item-verified) | right-to-left / body-first / unspecified order |
| **EV-EFFECT-SET** | the closed effect-point table (security.md §2.1); the capability check precedes the effect; admissions are the `out-effects` trace vocabulary | an open effect set that each engine extends on its own |
| **EV-ASYNC-SPAWN** | spawn is eager; fire-and-forget completion guaranteed (§10.5.1); no environment value may select a lazy substrate | lazy/deferred-until-await substrates |
| **EV-CLOCK-PARK** | the mock-clock parking algorithm (§14.5) | ad-hoc mock-clock coordination |
| **EV-PULL** | demand-driven pull: a combinator pulls exactly what it yields; lookahead only where its own row documents it | eager materialization |
| **EV-BUDGET** | the iterator force budget is floored: implementations MUST accept ≥ 1,000,000 pulls (`ev-budget-001`) before the guard may fire (limits ship with floors, never bare numbers); the guard is a non-termination backstop, so it watches only a chain whose length no finite source bounds — a chain over a sequence, a bounded range, a `[?take]` or a bounded `[?cycle]` (through map, filter, drop, scan, enumerate, chunks, a zip with one such source, a concat of such sources) is forced to its end at any length (`ev-budget-002`; STREAM-1, cx-private#1835) | arbitrarily small budgets; refusing a finite chain for its size |
| **EV-WORKER-EXIT** | cancel-and-drain at top-level return: live workers receive cancellation, the runtime drains to quiescence, exit is deterministic — no orphaned workers | leaked/killed-without-drain workers |
| **EV-SELECT-FAIR** | `[?select]` MUST NOT be deterministically biased toward source order among ready cases (`ev-select-fair-001`, `ev-select-fair-002`) (the fixture-checkable form); the uniform-distribution test protocol is reference-only (§11.4 partition) | deterministic first-ready selection |

### §14.5 The mock-clock parking algorithm (EV-CLOCK-PARK, normative)

Under a mock clock (§10.5.3), `[?sleep DUR]` PARKS the current task
until `now + DUR` on the shared logical clock — it never blocks a real
thread on mock time. An await barrier (`[?await…]` family) advances
the shared clock ONLY when every runnable future is parked, and then
exactly to the EARLIEST park deadline, bounded by the awaiter's own
deadline when one exists. This is what makes the concurrency corpus
deterministic for every implementation: logical time moves only at
quiescence, by the smallest step that unparks work.

### §14.6 Cross-references

- security.md §2.1 — the closed effect-point table (EV-EFFECT-SET).
- conformance/README.md — the `out-effects` channel; `rule=` tagging.
- `witnesses.txt` — `kind = eval` / `kind = trace` witness rows.
- governance.md §10.1 — the clean-room change clause + the
  implementability grades (grade-D = area implementation blockers).
- code.md §6.7 — iterators (EV-PULL, EV-BUDGET); §10.5 — concurrency
  (EV-ASYNC-SPAWN, EV-CLOCK-PARK, EV-SELECT-FAIR, EV-WORKER-EXIT).
