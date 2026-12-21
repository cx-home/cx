# `cx-stdlib/re` — regular expressions

```cx
[module-meta name=re ring=1 tier=A status=current
  [standard ref='RE2' title='Regex syntax']]
```

**Status:** Current

Normative reference for the `cx-stdlib/re` sub-package.

---

## §1. Scope

`cx-stdlib/re` provides regular expressions backed by the libcx-vendored **RE2** engine — same engine as schema validator pattern matching. RE2 guarantees linear-time matching against any input (no catastrophic backtracking), at the cost of disallowing some PCRE features (backreferences, lookbehind).

The module provides pattern compilation; match / find / find-all / find-iter (lazy); replace (literal + function-based); split; named and numbered capture groups; and pattern inspection.

## §2. Pattern syntax

RE2 syntax (a subset of PCRE):

| Feature | Supported |
|---|---|
| Literal characters | ✓ |
| Character classes (`[abc]`, `[^a-z]`, `\d`, `\w`, `\s`) | ✓ |
| Quantifiers (`*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`) | ✓ |
| Alternation (`a|b`) | ✓ |
| Grouping (`(...)`, `(?:...)`) | ✓ |
| Named groups (`(?P<name>...)`, `(?<name>...)`) | ✓ |
| Anchors (`^`, `$`, `\b`, `\B`, `\A`, `\z`) | ✓ |
| Lazy quantifiers (`*?`, `+?`, `??`) | ✓ |
| Unicode classes (`\p{L}`, `\p{Nd}`, `\P{...}`) | ✓ |
| Case-insensitive / multiline / dotall (`(?i)` / `(?m)` / `(?s)`) | ✓ |
| Octal escapes (`\0`, `\141`, `\608` = `\60` then `8`: `\1`..`\7` followed by an octal digit) | ✓ |
| Inline literal regions (`\Q...\E`) | ✓ |
| Backreferences (`\1`..`\9` not starting an octal escape, `\k<name>`) | ✗ |
| Lookahead / lookbehind | ✗ |
| Atomic groups (`(?>...)`) | ✗ |

For unsupported features the parser raises `CXER3200 E_RE_FEATURE_UNSUPPORTED` at compile time.

The dialect is RE2's, so a pattern written for RE2 or Go compiles unchanged (cx-private#1870, RE2's own parse and search tests): `\1`..`\7` followed by an octal digit is RE2's octal escape, not a backreference; `(?<name>re)` is the newer spelling of `(?P<name>re)` (the vendored RE2 predates it, so cx reads it as `(?P<name>re)`); and `\Q...\E` is literal text, as in RE2 — ruled (a) under #1870 §3, where it had been refused.

For a **whole-pattern** literal use the `literal` flag (§4.1) — it auto-escapes the entire pattern. **Partial-literal** patterns write `\Q...\E` or compose via `[$re:escape]` (§4.6); `[$re:escape]` is the way to build a pattern from data, since data may itself contain `\E`.

**Writing a pattern.** A CX quoted string decodes only the closed escape set `\\ \' \" \n \r \t \uXXXX \UXXXXXXXX` and keeps any other backslash sequence literally (cx-core-data `spec/03-approved/formal/lexicon.ebnf` [L30], [L32]), so a pattern is written as it stands — `[$re:compile '\b\d+']` is the five characters `\b\d+`, no doubling and no prefix (a `\n` in a pattern means a newline either way: decoded by the reader, or matched by RE2). There is no `r'…'` form: an `r` is a raw-string prefix only before a triple quote (`r'''…'''`, the same file's [L31a] RawTripleQuoted, which skips the dedent), so `r'\b\d+'` is not a string at all (it reads as bare text), and the operand-kind refusal it draws says so (cx-core-code#190; case re-core190-pattern-is-verbatim).

## §3. Compiled pattern values

`compile` returns an opaque `[regex ...]` element value. Each call builds a fresh compiled-regex value — there is no internal compile cache. The idiomatic performance path is to **compile once and reuse** the value: bind it at module scope and pass it around.

```cx
[?const EMAIL_RE [$re:compile "^[\\w.+-]+@[\\w-]+\\.[\\w.-]+$"]]
```

A bounded internal LRU cache is permissible as a non-breaking internal optimization; callers MUST NOT rely on cache-hit timing.

**A verb taking a compiled regex takes nothing else.** Every verb whose first parameter is `$re::element` (`matches`, `find`, `find-from`, `find-all`, `find-all-text`, `find-iter`, `replace`, `replace-first`, `replace-fn`, `split`, `split-limit`, `group-count`, `group-names`, `pattern-text`, `pattern-flags`) refuses any other operand there — a pattern string is the common one — with the operand-kind refusal `CXER0100` (R-A8): the message names the verb as written (`re:find-all`), the argument position, that a compiled regex from `[$re:compile]` is expected, and the kind given (`got string`). It never names an internal native and never answers `E_NO_CALLABLE`, which read as "the verb does not exist" (re-077, re-078, re-079; GAPS-1, cx-private#1813 §20).

## §4. Public function surface

### §4.1. Compilation

```
[?def compile            scope=public pure [returns element] ($pattern::string) ...]
[?def compile-with-flags scope=public pure [returns element] ($pattern::string $flags::map) ...]
```

`compile` uses default flags. `compile-with-flags` accepts a flags map; raises `CXER3201 E_RE_PATTERN_INVALID` on syntax error.

| Flag key | Default | Semantics |
|---|---|---|
| `case-insensitive` | `false` | Equivalent to `(?i)` |
| `multiline` | `false` | `^` / `$` match line boundaries |
| `dotall` | `false` | `.` matches newlines |
| `unicode` | `true` | Unicode-aware classes |
| `literal` | `false` | Whole pattern is a literal string |
| `longest-match` | `false` | Leftmost-longest matching (RE2's `longest_match`, the POSIX egrep semantics) instead of leftmost-first: `(fo\|foo)` on `foo` matches `0-3`, not `0-2`; ruled (a) under cx-private#1870 §4 |
| `max-match-bytes` | `0` | 0 = unbounded; positive limits match length for DoS protection |

The flags key set is closed: a key not in this table is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `re-069`; RULED: GAPS-1).

### §4.2. Matching

```
[?def matches   scope=public pure [returns bool]              ($re::element $s::string) ...]
[?def find      scope=public pure [returns element]           ($re::element $s::string) ...]
[?def find-from scope=public pure [returns element]           ($re::element $s::string $from::int) ...]
[?def find-all  scope=public pure [returns [sequence element]] ($re::element $s::string) ...]
[?def find-iter scope=public pure [returns [iterator element]] ($re::element $s::string) ...]
[?def find-all-text scope=public pure [returns [sequence string]] ($re::element $s::string) ...]
```

- `matches` — true iff the entire string matches.
- `find` — first match; returns `[match start=$int end=$int text=$string groups=[sequence ...]]`, or absence `()` on a miss — the one "not found" answer of the lookup verbs (`map:get`, `strings:find`), so `[?if]`, `[?else]` and `$present` read it (GAPS-1; case re-find-miss-is-absence-gaps, re-find-miss-reads-as-not-found-gaps, re-013, re-017, re-068, gap-256). Group 0 is the full match.
- `find-from` — first match at or after position `from`; absence `()` when there is none (GAPS-1; gap-256).
- `find-all` — all non-overlapping matches as a materialized sequence.
- `find-iter` — lazy iterator; yields matches on demand.
- `find-all-text` — the whole-match texts of `find-all`'s matches, in order, as a sequence of strings (Python's `re.findall` without groups): the same matches, the same zero-width advance, `''` for an empty match, the empty sequence when nothing matches (re-070, re-071, re-072, re-073; GAPS-1, cx-private#1813 §8).

**Match positions are 1-based CODEPOINT positions (normative — RULED:
#1177).** `start=` and `end=` on a `[match …]`, and `find-from`'s
`$from`, index the same space as `cx-stdlib/strings`, `[$substring]`,
`[$nth]` and `code.md` §D4 — `end=` inclusive, per §D5. A match position
is therefore a legal argument to any string operation, which is the
whole point:

```cx
[?let [= $m [$re:find $rx $s]]
  [$strings:slice $s $m/@start $m/@end]]
```

That composition previously returned the WRONG substring for any input
containing a multi-byte character before the match, silently: `start=`
was a BYTE offset while `strings` indexes codepoints, and
`strings.md` §2 states there is deliberately no byte-aware indexing
surface to feed it to. No conversion was named anywhere.

**Byte offsets, where retained for performance, ride as separately-named
attributes** — `start-bytes=` / `end-bytes=`, never `start=`. One word
must not mean two things; a byte offset belongs to `cx-stdlib/bytes`'s
0-based half-open space (`code.md` §D4's sole declared exception) and is
not interchangeable with a value-surface index.

**Zero-width advancement.** When `find-all` / `find-iter` produce a zero-width (empty) match, the search position advances by exactly **one codepoint** before searching again — codepoint-granular, consistent with [`spec/03-approved/stdlib/strings.md`](strings.md). This guarantees forward progress and termination.

### §4.3. Groups

```
[?def group       scope=public pure [returns string]           ($m::element $i::int) ...]
[?def group-named scope=public pure [returns string]           ($m::element $name::string) ...]
[?def groups-all  scope=public pure [returns [sequence string]] ($m::element) ...]
[?def groups-map  scope=public pure [returns map]              ($m::element) ...]
```

- `group(m, i)` — value of the numbered group `i`. **`i` is a group
  ORDINAL, not a value-surface index** (RULED: #1177), so `0` stays the
  full match and `1` the first capture, as every regex dialect spells
  it. `code.md` §D4's 1-based rule governs positions INTO a value; a
  group number identifies a capture in the pattern, which is a different
  thing wearing the same shape. Stated explicitly because the two are
  easy to conflate, and conflating them would silently renumber every
  capture reference in the corpus.
- `group-named` — value of named group.
- `groups-all` — all groups; `groups-map` — named-only as a map.
- A group the pattern has that took no part in the match (an optional
  group, the untaken side of an alternation) is `''` from every one of
  these verbs alike — `group`, `group-named`, `groups-all`, `groups-map`;
  `group` and `group-named` refuse `CXER3202` only for a group number or
  name the pattern does not have (re-group-not-participating-001,
  re-group-not-participating-002) *(RULED: GAPS-1)*.

### §4.4. Replace

```
[?def replace       scope=public pure [returns string] ($re::element $s::string $template::string) ...]
[?def replace-first scope=public pure [returns string] ($re::element $s::string $template::string) ...]
[?def replace-fn    scope=public pure [returns string] ($re::element $s::string $f::function) ...]
```

- `replace` — replace all matches.
- `replace-first` — replace only the first match.
- `replace-fn` — invoke callable `f` per match (taking the match element, returning the replacement string).

Template substitution:

| Token | References |
|---|---|
| `$0` | the entire match |
| `$1`, `$2`, … | numbered capture groups (the digits are read greedily: `$12` is group 12) |
| `${1}`, `${12}`, … | numbered capture groups, delimited — `${1}0` is group 1 then a literal `0` |
| `${name}` | named capture groups |
| `$$` | a literal `$` |

The Perl/JS `$&` alias is **not** supported — use `$0`.

A template token that references a group the pattern does not have — `$N` or `${N}` with `N` past the pattern's group count, or `${name}` for a name the pattern has no group of — is refused with `CXER3202 E_RE_GROUP_NOT_FOUND` naming the reference, as `group` / `group-named` refuse the same reference (§4.3). It is decided on the template and the pattern before any matching, so the answer does not depend on whether the subject matches; a group the pattern has that took no part in a match substitutes `''` (§4.3) (re-074, re-075, re-076; GAPS-1, cx-private#1813 §18). Such a reference was silently replaced by the empty string.

### §4.5. Split

```
[?def split       scope=public pure [returns [sequence string]] ($re::element $s::string) ...]
[?def split-limit scope=public pure [returns [sequence string]] ($re::element $s::string $max::int) ...]
```

`split-limit` produces at most `max+1` segments.

### §4.6. Inspection

```
[?def group-count   scope=public pure [returns int]              ($re::element) ...]
[?def group-names   scope=public pure [returns [sequence string]] ($re::element) ...]
[?def pattern-text  scope=public pure [returns string]           ($re::element) ...]
[?def pattern-flags scope=public pure [returns map]              ($re::element) ...]
[?def escape        scope=public pure [returns string]           ($s::string) ...]
```

`escape` produces the canonical **RE2 `QuoteMeta`** form: each ASCII character that is neither a word character (`[A-Za-z0-9_]`) nor whitespace is prefixed with a single backslash, and all other characters (including alphanumerics, underscore, whitespace, and non-ASCII bytes) are emitted unchanged — so `escape("a.b")` is `"a\.b"`. Because `re` mandates RE2 throughout (§1–§2), this is the only consistent escaping for `[$re:compile]` to treat the result as a verbatim literal.

`[$re:escape]` is the canonical implementation; the `cx-stdlib/strings` module's `escape-regex` function (`[$strings:escape-regex]`) is a thin alias that delegates here.

## §5. Edge cases

- **Empty matches.** `^` or `a*` can match empty positions. `find-all` of `^` against multiline input returns one match per line boundary (with `multiline=true`).
- **Zero-width advancement.** See §4.2 — one-codepoint advance after each empty match guarantees termination.
- **Unicode-aware classes.** With `unicode=true`, `\d` is `\p{Nd}`, `\w` is `\p{L} + \p{Nd} + _`, `\s` is Unicode whitespace. With `unicode=false`, ASCII-only.
- **Linear-time guarantee.** RE2 guarantees O(n) matching regardless of pattern complexity.
- **Replace template escapes.** Literal `$` is `$$`; no backslash escapes in template strings.

## §6. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER3200` | `E_RE_FEATURE_UNSUPPORTED` | `compile` on PCRE feature RE2 doesn't support |
| `CXER3201` | `E_RE_PATTERN_INVALID` | `compile` on syntactically-invalid pattern |
| `CXER3202` | `E_RE_GROUP_NOT_FOUND` | `group(m, i)` a number the pattern has no group for; `group-named` a name it has no group for (a non-participating group is `''`, not this); `replace` / `replace-first` on a template token referencing such a group (§4.4) |
| `CXER3203` | `E_RE_MATCH_BYTES_EXCEEDED` | Match exceeds `max-match-bytes` budget |
| `CXER0100` | operand-kind fault (`E_ARG`, R-A8) | Any verb given a non-regex — a pattern string included — where `$re::element` goes (§3), or a non-`[match]` where `$m::element` goes (§4.3); the message names the verb as written, the argument, and `[$re:compile]` |

## §7. Conformance fixtures

Under `conformance/stdlib/re.cxd`:

- **Basic patterns:** literal / alternation / class / quantifier match expected.
- **Anchors:** `^foo$` against single-line and multi-line input.
- **Greedy vs lazy:** `.*` vs `.*?` produce different captures.
- **Groups:** numbered and named groups extract correctly.
- **Backreferences rejected:** `compile("(.)\\1")` raises `CXER3200`.
- **Lookahead rejected:** `compile("(?=foo)")` raises `CXER3200`.
- **Unicode classes:** `\d` matches `'9'` and `'٩'` under `unicode=true`.
- **Replace template:** `$0` / `$1` / `${1}` / `${name}` substitution; a reference to a group the pattern lacks raises `CXER3202`.
- **Literal `$`:** `$$` emits literal `$`.
- **`$&` rejected:** not a full-match alias (use `$0`).
- **Replace function:** callable invoked per match; result substituted.
- **Find-iter laziness:** iterator doesn't materialize all matches at once.
- **Zero-width advance:** `find-all` of `a*` against `"baab"` yields `["", "aa", "", ""]` (terminates).
- **Literal flag:** `compile-with-flags` with `literal=true` matches metacharacters literally.
- **RE2 dialect (cx-private#1870):** octal escapes `\141` / `\608` compile and match as RE2 reads them while a lone `\1` / `\8` stays refused (`re-gap-307`); `(?<name>re)` names a group as `(?P<name>re)` does (`re-gap-308`); `\Q...\E` is literal text (`re-gap-309`); `longest-match: true` answers RE2's leftmost-longest spans (`re-gap-310`). RE2's own search log and parse tests run in cx-home/cx-examples `conformance/re2-tests/`.
- **Linear time:** pathological backtracking pattern (e.g. `(a+)+b` against `aaaa...c`) completes in linear time.

## §8. Cross-references

- [`spec/03-approved/core/abi.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/abi.md) — RE2 engine capability bit.
- [`spec/03-approved/stdlib/strings.md`](strings.md) — `escape-regex` is a thin alias delegating to `[$re:escape]` (§4.6).
- [`spec/03-approved/stdlib/ft.md`](ft.md) — fulltext tokenizer customization may compose with regex.
- RE2 spec: `https://github.com/google/re2/wiki/Syntax`.
