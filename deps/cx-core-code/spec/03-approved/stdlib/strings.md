# `cx-stdlib/strings` — string inspection, search, transform

```cx
[module-meta name=strings ring=1 tier=A status=current
  [standard ref='Unicode UAX #29' title='Text segmentation']]
```

**Status:** Current

Normative reference for the `cx-stdlib/strings` sub-package.

---

## §1. Scope

`cx-stdlib/strings` provides the string-manipulation surface that doesn't fall into more specialized modules:

- **Inspection** — length, predicates, character class checks.
- **Case** — upper / lower / title / case-folding.
- **Search** — find / contains / starts-with / ends-with / count.
- **Transform** — trim / split / join / replace / pad / repeat.
- **Format** — runtime template-style `format` for human-readable string assembly. (Compile-time interpolation is the `[?str]` directive — §8.)
- **Encoding helpers** — escape / unescape for common targets (HTML, URL, shell, JSON).

CX strings are **UTF-8** by default. Most operations are Unicode-aware: case folding follows Unicode tables, character predicates use Unicode categories, character counts are scalar-value-aware. Byte-level operations live in [`cx-stdlib/bytes`](bytes.md); regex lives in [`cx-stdlib/re`](re.md).

## §2. Conceptual model

A CX string is a sequence of Unicode scalar values (USVs), encoded as UTF-8 bytes internally. **All indexing and length operations are character-aware (codepoint positions)** — they never split a multi-byte sequence.

**Positions are 1-BASED, and ranges are inclusive of both endpoints** (`code.md` §D4/§D5 — RULED: #1177). The first character of `$s` is at position `1`; `[$strings:slice $s 1 3]` returns the first three characters. This is the same index space as `[$substring]`, `[$nth]`, `[$position]`, `cx-stdlib/array`, CXPath predicates and `cx-stdlib/re` match positions, so a position produced by any of them may be handed to any other.

This sentence states the **origin**. Its absence beside the codepoint statement above is what let this module drift to 0-based half-open while the rest of the surface stayed 1-based inclusive — a divergence invisible in isolation, which produced a wrong answer only when the modules were composed.

There is deliberately no byte-aware indexing surface in this module. Callers needing byte-level positions convert to bytes via `bytes/from-string-utf8` and use [`cx-stdlib/bytes`](bytes.md). `length-bytes` is retained as a pure UTF-8 byte count since it is a common need and is not an indexing operation.

## §3. Public function surface

### §3.1. Inspection

```
[?def length        scope=public pure [returns int]    ($s::string) ...]
[?def length-bytes  scope=public pure [returns int]    ($s::string) ...]
[?def is-empty      scope=public pure [returns bool]   ($s::string) ...]
[?def at            scope=public pure [returns string] ($s::string $i::int) ...]
[?def slice         scope=public pure [returns string] ($s::string $start::int $end::int) ...]
[?def reverse       scope=public pure [returns string] ($s::string) ...]
[?def graphemes     scope=public pure [returns [sequence string]] ($s::string) ...]
[?def windows       scope=public pure [returns [sequence string]] ($s::string $k::int) ...]
[?def chunks        scope=public pure [returns [sequence string]] ($s::string $k::int) ...]
[?def code-point      scope=public pure [returns int]    ($s::string) ...]
[?def from-code-point scope=public pure [returns string] ($cp::int) ...]
```

- `length(s)` — codepoint count.
- `length-bytes(s)` — UTF-8 byte count.
- `at(s, i)` — single-character substring at **1-based** codepoint position `i`; raises `CXER2900 E_STRINGS_INDEX_OUT_OF_RANGE` if out of bounds. `at(s, 1)` is the first character; `at(s, 0)` is out of range.
- `slice(s, start, end)` — substring over the **1-based, inclusive** range `start..end` (`code.md` §D4/§D5, RULED: #1177); bounds clamp. `slice(s, 1, 3)` is the first three characters. Empty-direction and out-of-range ranges clamp to `''` rather than raising, matching D20. There is no from-the-end reading: a `start` below 1 clamps to 1, and an `end` below 1 — zero or negative — is an empty-direction range, so `slice('abcdef', 1, -1)` is `''`, never the string less its last character (cx-core-code#189; case strings-core189-slice-inclusive-and-negative-end).
- `graphemes(s)` — the **extended grapheme clusters** of `s` (Unicode UAX #29), in order, as a sequence of strings: a letter with its combining marks is one cluster, as is a regional-indicator pair (a flag) and an emoji ZWJ sequence; `''` has none. `[$strings:graphemes 'Würst']`, its `ü` written as `u` + U+0308 COMBINING DIAERESIS, is `(W, 'ü', r, s, t)`, where `[$strings:split $s '']` answers code points (GAPS-1, cx-private#1813 §3; cases strings-124, strings-126, strings-doc-graphemes-gaps, gap-011-grapheme-clusters).
- `windows(s, k)` — the substrings of `k` consecutive code points of `s`, in order, as a sequence of strings: `windows('ACGTA', 2)` is `('AC', 'CG', 'GT', 'TA')`; `k` below 1 or past the length is the empty sequence. A lazy source: a `[?for]`, `[?reduce]` or `[$count]` reading it holds one window at a time, never the list (cx-private#1836: k-nucleotide's k-mers).
- `chunks(s, k)` — the pieces of `k` consecutive code points of `s`, in order, the last shorter, as a sequence of strings: `chunks('ABCDEFG', 3)` is `('ABC', 'DEF', 'G')`; `k` below 1 or an empty `s` is the empty sequence. Read one piece at a time by a `[?for]` or `[$count]` over it, as `windows` is (cx-private#1836: reverse-complement's 60-letter lines).
- `code-point(s)` — the Unicode code point (scalar value) of a string of **exactly one** code point, as an int: `code-point('A')` is `65`, `code-point('🙂')` is `128578`. A string of zero code points, or of more than one (a decomposed `ü` — `u` + U+0308 — is two), is refused `CXER2906 E_STRINGS_NOT_ONE_CODE_POINT` as a value. `from-code-point(cp)` — the one-character string of the int `cp`, which must be a Unicode scalar value — `0` to `0x10FFFF`, not a surrogate `0xD800`–`0xDFFF`, the rule a `\u` / `\U` escape obeys (lexicon [L32]): `from-code-point(233)` is `'é'`. A negative int, one past `0x10FFFF`, a surrogate, or a bigint is refused `CXER2907 E_STRINGS_CODE_POINT_OUT_OF_RANGE` as a value; an operand that is not an int refuses `CXER0100`. The two are inverse: `code-point(from-code-point(cp))` is `cp` for every scalar value (GAPS-1, cx-private#1813 §4; cases strings-127, strings-128, strings-129, strings-130, strings-131, strings-doc-code-point-gaps, strings-doc-from-code-point-gaps, gap-012-code-point).
- `reverse(s)` — the grapheme clusters of `s` in reverse order (the clusters `graphemes` answers), each cluster unchanged, so a combining mark stays on its letter: `reverse('Würstchenstand')` is `'dnatsnehctsrüW'` with the diaeresis still on the `u`. A string without combining sequences reverses exactly as by code point (`reverse('héllo')` is `'olléh'`) (GAPS-1, cx-private#1813 §3; cases strings-125, strings-012).
- Cost: `length` answers in constant time after a string's first positioned read, and `at` / `slice` in time proportional to the range they read, not to the whole string (cx-private#1820 §5; `strings-slice-gap270-cost-of-the-slice`).

### §3.2. Search

```
[?def contains    scope=public pure [returns bool]           ($s::string $needle::string) ...]
[?def find        scope=public pure [returns int]            ($s::string $needle::string) ...]
[?def find-from   scope=public pure [returns int]            ($s::string $needle::string $from::int) ...]
[?def rfind       scope=public pure [returns int]            ($s::string $needle::string) ...]
[?def starts-with scope=public pure [returns bool]           ($s::string $prefix::string) ...]
[?def ends-with   scope=public pure [returns bool]           ($s::string $suffix::string) ...]
[?def count       scope=public pure [returns int]            ($s::string $needle::string) ...]
[?def find-all    scope=public pure [returns [sequence int]] ($s::string $needle::string) ...]
```

Positions are **1-based** (§2). `[$strings:find 'hello' 'h']` is `1`.
`find-from`'s `$from` is a 1-based position in the same space, so
`find-from(s, needle, 1)` searches the whole string. `rfind` is
right-to-left. `count` counts non-overlapping occurrences.

**Absent is the absence channel, not a sentinel (RULED: #1177).** When
the needle does not occur, `find` / `find-from` / `rfind` answer the
**empty sequence** (`code.md` §9.0) — not `-1`. `find-all` answers the
empty sequence when there are no occurrences, as it already did.

A sentinel was the wrong shape twice over: `-1` is a legal-looking `int`
that arithmetic and indexing accept silently, and it collided with the
origin change — under 1-based indexing `0` is also out of range, so the
old `-1` had no successor that stayed distinguishable. The absence
channel is already how every other optional read in CX answers, and
`[$present]` / `[?else]` test it directly:

```cx
[?else [$strings:find $s 'needle'] 0]
```

### §3.3. Case

```
[?def upper        scope=public pure [returns string] ($s::string) ...]
[?def lower        scope=public pure [returns string] ($s::string) ...]
[?def title        scope=public pure [returns string] ($s::string) ...]
[?def capitalize   scope=public pure [returns string] ($s::string) ...]
[?def case-fold    scope=public pure [returns string] ($s::string) ...]
[?def swap-case    scope=public pure [returns string] ($s::string) ...]
[?def upper-locale scope=public pure [returns string] ($s::string $locale::string) ...]
[?def lower-locale scope=public pure [returns string] ($s::string $locale::string) ...]
```

- `upper` / `lower` — Unicode's **default case conversion** (The Unicode Standard §3.13 toUppercase / toLowercase) over the **UCD 16.0.0** tables this build pins (the version cx's NFC tables pin; `tools/ucd/16.0.0/`, generated into `unicode_case_tables.v`), for **every script** the tables cover — Latin, Greek, Cyrillic, Armenian, Georgian, Cherokee, Deseret, Coptic, Garay and the rest: `lower('ΑΒΓ')` is `'αβγ'`, `upper('дом')` is `'ДОМ'`, `upper('აბგ')` is `'ᲐᲑᲒ'` (Mkhedruli to Mtavruli). A character with an unconditional full mapping in SpecialCasing.txt takes it — `upper('straße')` is `'STRASSE'`, `upper('ﬁne')` is `'FINE'`, `upper('ᾳ')` is `'ΑΙ'`, `lower('İ')` is `'i'` + U+0307 — and every other character its UnicodeData simple mapping. One context rule applies, Final_Sigma: a capital sigma after a cased letter and not before one lowers to `ς` (`lower('ΟΔΟΣ')` is `'οδος'`), elsewhere to `σ`. SpecialCasing's language-conditioned lines are the locale verbs'. (Long-term-best ruling of cx-private#1871 §5, (a): the simple mapping plus one `ß` exception left `upper('ﬁne')` as `'ﬁNE'`; RULED: STREAM-1.) (GAPS-1; case strings-101, strings-102, strings-104 … strings-108, strings-111, letter-020, letter-021, letter-023, gap-102, gap-312-unicode-16-mappings, gap-316-full-case-mappings)
- A join written in place as the argument of `upper` or `lower` (`[$strings:upper [$strings:join CHAIN sep]]`, the join that is its chain's one reader, §3.5) has the case verb as its own one reader: when the joined text is all ASCII it is cased in the join's own buffer, so the text is held once, not twice. The answer is the case verb's over the bound join — the same text (`lower` of the joined `'ΟΔΟ'` and `'Σ'` is `'οδος'`, Final_Sigma read over the whole text), the same err, the same refusal — and no member or binding the text was made from changes (cx-examples#249; test vcx/tests/join_case_in_place_test.v).
- `title` — title-case per **Unicode UAX #29 word boundaries**; e.g. `"jean-paul sartre"` → `"Jean-Paul Sartre"`. The first letter of each word takes Unicode's full **titlecase** mapping (SpecialCasing's unconditional line, else UnicodeData's simple titlecase) and the rest `lower`'s mapping, Final_Sigma included, for every script: `title('αβγ δ')` is `'Αβγ Δ'`, `title('ǆemal')` is `'ǅemal'`, `title('ßen')` is `'Ssen'`, `title('ﬁsh')` is `'Fish'`, `title('µm')` is `'Μm'` (µ, ª and º are letters, general category L*), and a Georgian Mkhedruli letter, whose titlecase is itself, stays as it is. A combining mark continues its word (UAX #29 WB4). (GAPS-1; case strings-107, strings-110, letter-020, gap-313-title-micro-sign, gap-316-full-case-mappings)
- `capitalize` — the first character as `upper` maps it, the rest unchanged; `''` → `''`: `capitalize('ten green bottles')` is `'Ten green bottles'`, `capitalize('éCOLE')` is `'ÉCOLE'`. (Python's `str.capitalize` also lowers the rest; this verb does not — `lower` first when that is wanted.) (GAPS-1; case strings-112, strings-113, gap-109)
- `case-fold` — canonical form for case-insensitive comparison: Unicode's **default case folding** (§3.13 toCasefold), CaseFolding.txt status C + F of UCD 16.0.0 — the folding Python's `str.casefold` and ICU's default `foldCase` apply. It joins every case pair — final sigma `ς` with `σ` and `Σ`, long `ſ` with `s` and `S`, the micro sign `µ` with `μ` — and expands where the full folding does: `ß` / `ẞ` to `ss`, `ﬁ` to `fi` (so `case-fold('ﬁle')` equals `case-fold('FILE')`), `ŉ` to `ʼn`, `ᾈ` to `ἀι`, U+1FD3 to the folding of U+0390. Cherokee folds to its capitals (U+AB70 → U+13A0), as CaseFolding.txt keeps them. Dotless `ı` stays `ı`, and `İ` folds to `i` + U+0307 COMBINING DOT ABOVE, so neither joins plain `i` (the Turkic folding, status T, is the locale verbs' ground). (Long-term-best ruling of cx-private#1871 §3/§4, (a): the lowercase-of-uppercase rule missed 101 full foldings and folded Cherokee to the small letters; RULED: STREAM-1.) (GAPS-1; case strings-103, strings-105, strings-109, letter-022, gap-102, gap-314-full-case-folding, gap-315-cherokee-folds-to-capitals)
- `swap-case` — a character whose lowercase mapping is another character becomes that lowercase, and one whose uppercase mapping is another character becomes that uppercase, by the UnicodeData simple mappings (GAPS-1; case strings-111, gap-102).
- `upper-locale` / `lower-locale` — delegate to [`cx-stdlib/locale`](locale.md) and answer what its `upper-locale` / `lower-locale` answer: SpecialCasing's language-conditioned lines for Turkish and Azeri (`upper-locale('i', 'tr-TR')` is `'İ'`, `lower-locale('I', 'tr-TR')` is `'ı'`, I + U+0307 lowers to `i`) and Lithuanian (More_Above, `Ì Í Ĩ` lower with U+0307 kept), the default conversion above for any other locale (cx-private#1871 §6; case gap-317-locale-verbs).

### §3.4. Trim

```
[?def trim             scope=public pure [returns string] ($s::string) ...]
[?def trim-start       scope=public pure [returns string] ($s::string) ...]
[?def trim-end         scope=public pure [returns string] ($s::string) ...]
[?def trim-chars       scope=public pure [returns string] ($s::string $chars::string) ...]
[?def trim-start-chars scope=public pure [returns string] ($s::string $chars::string) ...]
[?def trim-end-chars   scope=public pure [returns string] ($s::string $chars::string) ...]
[?def strip-prefix     scope=public pure [returns string] ($s::string $prefix::string) ...]
[?def strip-suffix     scope=public pure [returns string] ($s::string $suffix::string) ...]
```

- `trim` — strip Unicode whitespace from both ends.
- `trim-chars(s, "<>")` — strip any of the given characters, every repeat of each (`trim-end-chars('hixx', 'x')` is `'hi'`).
- `strip-prefix(s, prefix)` / `strip-suffix(s, suffix)` — `s` without ONE occurrence of the given string at its start / end, and `s` unchanged when it does not carry it (Python's `str.removeprefix` / `removesuffix`): `strip-prefix('foobar', 'foo')` is `'bar'`, `strip-suffix('a.txt.txt', '.txt')` is `'a.txt'`, `strip-prefix('foobar', 'bar')` is `'foobar'`; an empty affix leaves `s` unchanged (cx-core-code#198; case strings-core198-strip-prefix-suffix).

### §3.5. Split and join

```
[?def split            scope=public pure [returns [sequence string]] ($s::string $sep::string) ...]
[?def split-limit      scope=public pure [returns [sequence string]] ($s::string $sep::string $max::int) ...]
[?def split-lines      scope=public pure [returns [sequence string]] ($s::string) ...]
[?def split-whitespace scope=public pure [returns [sequence string]] ($s::string) ...]
[?def join             scope=public pure [returns string]            ($parts::[sequence any] $sep::string) ...]
```

- `split` — split on each occurrence of `sep`, answering one part more than there are separators: the empty text with a non-empty `sep` is one empty part, `('')` (GAPS-1; case strings-split-empty-string-one-part-gaps, strings-split-one-more-part-than-separators-gaps, strings-036, gap-255). Empty `sep` splits on every character (so the empty text gives no parts).
- `split-limit` — at most `max+1` segments; the empty text with a non-empty `sep` is one empty part, as for `split` (GAPS-1; gap-255).
- `split-lines` — split on `\n`, `\r\n`, or `\r`; trailing-empty dropped.
- `split-whitespace` — split on any Unicode whitespace; consecutive whitespace collapsed.
- `join` — the members' texts with `sep` between each: a string member as
  written, every other scalar (int, decimal, float, bool, atom, …) as its text,
  as `[$concat]` writes it; a member with no text — an element, a map, an
  array — refuses `CXER0100` naming its position, never a blank
  (strings-join-renders-scalars-001, strings-join-renders-scalars-002,
  strings-join-renders-scalars-003) *(RULED: GAPS-1)*. An err member is
  answered unchanged — the first one, in sequence order — and is never written
  as text: `join(('a', [err code=x message=y]), '-')` answers that err, as
  `$concat` does (GAPS-1; case strings-118, strings-119, gap-124). A lazy
  iterator is forced as a sequence, as `$count` forces it:
  `[$strings:join [?drop 1 ('a', 'b', 'c')] ' ']` is `'b c'`; a force error (a
  statically infinite generator) is answered as that err (GAPS-1; case
  strings-120, gap-107). A combinator chain written in place as the first
  argument (`[$strings:join [?take-while [?drop 1 $lines] [using …]] '']`)
  has the join as its one reader, as `[$count CHAIN]` has (code.md §6.7): each
  member is written as it is pulled and none is held, and the answer — the
  text, the first err member, the refusal naming its position — is the forced
  sequence's (cx-examples#249; test vcx/tests/join_single_reader_test.v).
- A join over `re:find-all-text` written in place as an argument of `[$concat]`
  in a def's body that runs compiled (`[$concat H "\n" [$strings:join
  [$re:find-all-text RX S] SEP] "\n"]`, reverse-complement's shape) is that
  concat's one reader: when every other argument is a string, the other
  arguments' texts and the matches' texts are written in order into one
  buffer of the answer's length, so the joined text is not held a second
  time. Every argument is evaluated once, in order; the answer is the one
  over the bound values — the same text, the same err, the same refusal — and
  anything else (another argument that is not a string, a call the join does
  not answer for) runs as the concat over the evaluated values
  (cx-examples#249; tests vcx/tests/re_scan_test.v
  test_a_concat_over_a_join_of_find_all_text_answers_as_over_the_bound_values
  and test_a_concat_over_a_join_of_find_all_text_writes_one_buffer).

### §3.6. Replace

```
[?def replace       scope=public pure [returns string] ($s::string $from::string $to::string) ...]
[?def replace-first scope=public pure [returns string] ($s::string $from::string $to::string) ...]
[?def replace-n     scope=public pure [returns string] ($s::string $from::string $to::string $n::int) ...]
[?def translate     scope=public pure [returns string] ($s::string $table::any *$to) ...]
```

For regex-based replace, use `re/replace` from [`cx-stdlib/re`](re.md).

`translate` maps characters to characters (Python's `str.translate` with `str.maketrans`), in one of two forms (GAPS-1, cx-private#1813 §7; cases strings-132, strings-133, strings-134, strings-doc-translate-gaps, gap-038-translate):

- **By position** — `[$strings:translate $s $from $to]`, `$from` and `$to` strings of **equal code-point length**: each code point of `$s` found in `$from` is replaced by the code point at the same position of `$to` (`translate('GATTACA', 'AGCT', 'UCGA')` is `'CUAAUGU'`). When `$from` repeats a code point, its **first** position wins (`translate('aab', 'aa', 'xy')` is `'xxb'`). Positions count code points, as everywhere in this module (§2).
- **By map** — `[$strings:translate $s {A: 'U', G: ''}]`, no `$to`: each key is a one-code-point string and each value a string that replaces it — the empty string **deletes** the character, a longer one replaces it with all its code points (`translate('GATTACA', {A: 'U', G: ''})` is `'UTTUCU'`).

A code point of `$s` the table does not name is kept. A malformed table is refused `CXER2908 E_STRINGS_TRANSLATE_TABLE_INVALID` as a value: `$from` and `$to` of unequal code-point lengths, a `$from` string with no `$to`, a map with a `$to`, a map key that is not exactly one code point, a replacement that is not a string, or a table that is neither a string nor a map.

`reverse` (§3.1) written in place over `replace`, and `translate` by position written in place over that reverse — `[$strings:reverse [$strings:replace S FROM TO]]` and `[$strings:translate [$strings:reverse [$strings:replace S FROM TO]] F T]`, reverse-complement's shape — are the one reader of the string the call inside them made: when that string is a new text (`replace` replaced at least once) that is all ASCII with no carriage return (so its clusters are its bytes, §3.1), it is reversed in the buffer `replace` made, and then, when `F` and `T` are ASCII strings of equal length, translated in that same buffer, so the text is held once, not two or three times. A `replace` that replaced nothing answers `S` itself, which is never written. The answer is the one over the bound values — the same text, the same err, the same refusal — and no binding, member or argument the text was made from changes (cx-examples#249; a def's body that runs compiled; tests vcx/tests/re_scan_test.v test_reverse_and_translate_over_a_replace_in_place_answer_as_over_the_bound_values and test_reverse_and_translate_over_a_replace_in_place_write_one_buffer). When the `S` of that replace is itself `[$re:group M I]` written in place (re.md §4.3), the replace reads the group's text in the subject the match was made over instead of a copy of it; a replace that replaced nothing answers the copy `re:group` answers, and every other answer is the one over the bound values (tests vcx/tests/re_scan_test.v test_a_replace_over_a_group_in_place_answers_as_over_the_bound_values and test_a_replace_over_a_group_in_place_writes_one_buffer). When that translate is the one binding of a `[?let]` whose body is the `[$concat]` of §3.5 over a join of `re:find-all-text` of `.{1,N}` with the binding as its subject, the binding read nowhere else (`[?let [= $l <translate>] [$concat H "\n" [$strings:join [$re:find-all-text RX $l] SEP] "\n"]]`, reverse-complement's `reversed`), replace makes its new text with room for a line of text past it, and when the text is one line of ASCII and the concat's answer fits in that buffer, the answer is written there — the matches' texts moved toward its end, the last first, then the texts before them — so the sequence is held once, not twice. The answer is the one over the bound values, and anything else (a binding read twice, a text that holds a newline or a byte of 0x80 or more, an answer that does not fit) runs as above (tests vcx/tests/re_scan_test.v test_a_concat_over_a_let_bound_fresh_text_answers_as_over_the_bound_values and test_a_concat_over_a_let_bound_fresh_text_writes_one_buffer).


### §3.7. Pad and repeat

```
[?def pad-start scope=public pure [returns string] ($s::string $target::int $pad::string) ...]
[?def pad-end   scope=public pure [returns string] ($s::string $target::int $pad::string) ...]
[?def center    scope=public pure [returns string] ($s::string $target::int $pad::string) ...]
[?def repeat    scope=public pure [returns string] ($s::string $n::int) ...]
```

`pad-start(s, 10, "0")` → `"0000000abc"` for `s = "abc"`.

### §3.8. Character class predicates

```
[?def is-ascii        scope=public pure [returns bool] ($s::string) ...]
[?def is-digit        scope=public pure [returns bool] ($s::string) ...]
[?def is-alpha        scope=public pure [returns bool] ($s::string) ...]
[?def is-alphanumeric scope=public pure [returns bool] ($s::string) ...]
[?def is-whitespace   scope=public pure [returns bool] ($s::string) ...]
[?def is-upper        scope=public pure [returns bool] ($s::string) ...]
[?def is-lower        scope=public pure [returns bool] ($s::string) ...]
[?def is-blank        scope=public pure [returns bool] ($s::string) ...]
```

True iff the text holds at least one character and every character matches the class: `is-digit`, `is-alpha`, `is-alphanumeric` and `is-whitespace` answer false for the empty string, as Python's `str.isdigit` does (a class predicate guards a conversion, and `[cast '' :int]` refuses the empty text). `is-ascii` and `is-blank` stay true for the empty string (`is-blank` is "empty or all whitespace"). Unicode-aware (digits include Eastern Arabic numerals, etc.). (GAPS-1; case strings-class-predicates-need-content-gaps, strings-class-predicates-empty-and-caseless-gaps, strings-062, strings-063, gap-254)

`is-upper` / `is-lower` read the §3.3 case tables for every script: a character fails `is-upper` when its uppercase mapping is another character, and fails `is-lower` when its lowercase mapping is another character; each also needs at least one cased letter (a character whose case mapping is another character), so `is-upper('1')`, `is-lower('#')` and both on the empty string are false while `is-upper('A1')` is true (GAPS-1; gap-254), and `is-upper('ΑΒΓ')` and `is-lower('αβγ')` are true and `is-lower('ΑΒΓ')` is false (GAPS-1; case strings-111, gap-102).

### §3.9. Format / interpolation

```
[?def format scope=public pure [returns string] ($template::string $args::[sequence any]) ...]
```

```
[?def to-radix scope=public pure [returns string] ($n::[or int bigint] $base::int) ...]
```

Template uses `{}` placeholders for positional args and `{name}` for named args. After a colon a placeholder may carry a **spec** — `{name:spec}` — of an optional fill and alignment, an optional zero flag, an optional width, an optional **precision** and an optional **type char**. Sign and grouping specifiers are not supported.

```cx
[$strings:format "Hello, {}! You have {} messages." ["Alice", 5]]
  # → "Hello, Alice! You have 5 messages."

[$strings:format "Hex: {value:x}" {value: 255}]
  # → "Hex: ff"

[$strings:format '{:02}:{:02}' (5, 7)]
  # → '05:07'

[$strings:format '{:>8}|{:*^7}' ('right', 'mid')]
  # → '   right|**mid**'
```

Full format-spec grammar:

```
replacement_field ::= "{" [field_name] [":" format_spec] "}"
field_name        ::= integer | identifier
format_spec       ::= [[fill] align] ["0"] [width] ["." precision] [type_char]
fill              ::= any one character except "{" and "}"
align             ::= "<" | ">" | "^"
width             ::= digit+                      (at most 10000)
precision         ::= digit+                      (at most 10000; with type_char f, e or E only)
type_char         ::= "d" | "f" | "s" | "b" | "o" | "x" | "X" | "e" | "E"
```

The **radix type chars** `b`, `o`, `x` and `X` write an `int` or a `bigint` in base 2, 8, 16 and 16 (upper-case digits): no prefix, a negative as `-` then the magnitude's digits, as Python's `format` writes them, exact at any width — `{:b}` of `5` is `'101'`, `{:o}` of `8` is `'10'`, `{:X}` of `255` is `'FF'`, `{:x}` of the bigint 2^64 is `'10000000000000000'`, `{:x}` of the int64 minimum is `'-8000000000000000'`. They take the width and the zero flag below like any number — `{:08b}` of `5` is `'00000101'`, of `-5` `'-0000101'`. Any other value (a float, a decimal, a string) refuses `CXER2903` (GAPS-2; cases `strings-gap1818-233`, `strings-gap1818-233b`, `strings-gap1818-233c`, gap-233).

`to-radix n base` writes the `int` or `bigint` `n` in any `base` from 2 to 36 — lowercase digits `0-9a-z`, no prefix, a negative as `-` then the magnitude's digits, `'0'` for zero: `[$strings:to-radix 255 2]` is `'11111111'`, `[$strings:to-radix 255 36]` is `'73'`, `[$strings:to-radix -255 16]` is `'-ff'`. A base outside 2..36 refuses `CXER0100`; an `n` that is not an `int` or a `bigint` is an operand-kind fault, `CXER0100` (GAPS-2; cases `strings-gap1818-233d`, `strings-gap1818-233e`). The reverse reading is `to-int s base` (§3.11).

The width and fill part follows a subset of Python's format mini-language, read exactly so (GAPS-1; case strings-114 … strings-117, gap-113):

- The type char renders the value as before; the width then pads that rendering to at least `width` characters (codepoints). A rendering already as wide is unchanged, never cut. With no type char, or `s`, a value is written as its canonical text — a float its exponent-always image (`canonical.md` §2.5: `{0}` of `2.811e9` is `'2.811e9'`, of `8.0e0` is `'8.0e0'`), the one text `$string`, `$concat` and a `[?str]` hole write (GAPS-1; case strings-one-float-text-gaps, strings-format-float-is-its-canonical-image-gaps, gap-257).
- `<` places the rendering left, `>` right and `^` centred (an odd pad character goes on the right), padding with `fill` — a space when none is written. With no alignment a number (an int, float, bigint or decimal) is right-aligned and any other value left-aligned: `{:5}` of `'ab'` is `'ab   '`, `{:4}` of `42` is `'  42'`, `{:*>8}` of `'x'` is `'*******x'`.
- The **zero flag** — a `0` that a width digit follows, with no alignment written — pads a number with `0` after its sign: `{:02}` of `5` is `'05'`, `{:03}` of `-5` is `'-05'`. Given a value that is not a number it refuses `CXER2903`. A lone `0` is the width 0.
- The **precision** and the exponent types follow Python's format (GAPS-1; case strings-format-precision-gaps, strings-format-precision-and-exponent-gaps, strings-072, gap-250): `{:.Nf}` writes N digits after the point and `{:.Ne}` / `{:.NE}` one digit, the point, N digits, `e` (`E`), the exponent's sign and at least two exponent digits — `{:.6f}` of `2` is `'2.000000'`, `{:.4e}` of `1.2044e24` is `'1.2044e+24'`; `{:e}` with no precision writes six digits. The value's EXACT decimal expansion is rounded half to even — a float's exact binary value, so `{:.2f}` of `2.675e0` is `'2.67'`, as in Python — an int, decimal or bigint its own digits. `{:f}` with no precision writes the shortest digits that read back as the value in fixed notation, with at least one fractional digit (`{:f}` of `2.8114567e9` is `'2811456700.0'`, of `2` is `'2.0'`). A non-finite float writes `inf`, `-inf` or `nan`. A precision beside `d`, `s`, `x` or `X`, or with no type char, refuses `CXER2901`.
- Any other spec — a sign, grouping, the zero flag beside an explicit alignment (`{:>05}`), a width or precision above 10000, more than one type char — refuses `CXER2901`, as an unsupported spec always has.

Sign and grouping can be added non-breaking in a future revision. Until then compose with dedicated functions: locale-aware number grouping via `locale/format-number`; significant figures as a number via `math/round-sig`.

### §3.10. Encoding helpers

```
[?def escape-html   scope=public pure [returns string] ($s::string) ...]
[?def unescape-html scope=public pure [returns string] ($s::string) ...]
[?def escape-shell  scope=public pure [returns string] ($s::string) ...]
[?def escape-json   scope=public pure [returns string] ($s::string) ...]
[?def escape-regex  scope=public pure [returns string] ($s::string) ...]
```

- `escape-html` — escapes the five XML/HTML metacharacters: `&` `<` `>` `"` `'` → `&amp;` `&lt;` `&gt;` `&quot;` `&#39;`.
- `unescape-html` — decodes numeric entities (`&#65;`, `&#x41;`) and the full HTML5 named entity set (~2 200 entities) per the WHATWG named-character-reference table.
- `escape-shell` — POSIX shell-safe quoting (single-quote based).
- `escape-json` — JSON string escapes.
- `escape-regex` — thin alias delegating to `re/escape` ([`cx-stdlib/re`](re.md) §4.6).

### §3.11. Locale-free numeric parsing

```
[?def to-number scope=public pure [returns [or number bigint absence]] ($s::string) ...]
[?def to-int    scope=public pure [returns [or int bigint absence]]    ($s::string $base::int 10) ...]
[?def to-float  scope=public pure [returns [or float absence]]  ($s::string) ...]
```

- The plain, locale-free string→number bridge. The accepted grammar is
  `ws? sign? mantissa exponent? ws?` where `mantissa` is `digits | digits "."
  digits? | "." digits` (at least one ASCII digit) and `exponent` is
  `("e"|"E") sign? digits` (at least one digit). Surrounding whitespace is
  trimmed.
- `to-number` answers the number **the same numeral reads as in cx source**
  (lexicon [L20], `cxdm.md` §2.3), so text parsed with it is as exact as the
  literal: an **int** for integer syntax (`"-5"` → `-5`), the **bigint** past
  the signed 64-bit range (`"18446744073709551615"` → `18446744073709551615`,
  as an overflowing integer literal auto-promotes — never clamped, never
  refused); an exact **decimal** for a fixed-point fraction, its scale kept
  (`"0.10"` → `0.10`, `".5"` → `0.5`, so `[+ [$strings:to-number '0.10']
  [$strings:to-number '0.20']]` is `0.30`); and a **float** for an exponent
  form or a trailing dot (`"1e3"` → `1.0e3`, `"1.5E-2"` → `1.5e-2`, `"5."` →
  `5.0e0`), as the source literals `1e3` and `5.` read. Leading zeros, which a
  source integer literal does not take, read as the same digits (`"007"` →
  `7`). `to-float` is the explicit float reading of any valid numeral (`"5"` →
  `5.0e0`, `"0.10"` → `1.0e-1`); `to-int` accepts integer syntax only
  (`"3.07"` / `"1e3"` → absence) (GAPS-1, cx-private#1813 §17; cases
  strings-121, strings-122, strings-123, strings-083, strings-086,
  strings-098, gap-034-to-number-decimal).
- A numeral is never clamped. An integer numeral past the signed 64-bit range
  answers, through `to-int` (and `to-number`, above), the **bigint** it spells — Python's
  `int("923…")`, equal to `[cast s :bigint]` (`"9223372036854775808"` →
  `9223372036854775808`); an integer numeral inside the range answers an `int`
  (GAPS-2; cases `strings-095`…`strings-098`, `strings-gap1818-225`,
  `strings-gap1818-225b`, gap-225). A numeral whose float is not finite is
  **refused** `CXER2905 E_STRINGS_NUMERAL_OUT_OF_RANGE` through `to-float` /
  `to-number` (`"1e400"` — a CX float is always finite, code.md)
  (cx-private#1786; `strings-099`, `strings-100`).
- `to-int s base` reads `s` in `base`, an int from 2 to 36 (10 when omitted,
  the grammar above). Any other base reads `ws? sign? prefix? digits ws?`: the
  base's own prefix — `0b` for 2, `0o` for 8, `0x` for 16, either case — is
  optional, and the digits are those of the base, `0-9` then `a-z`
  case-insensitively, no `_` (Python's `int(s, base)`): `[$strings:to-int "1011" 2]`
  and `[$strings:to-int "0b1011" 2]` are `11`, `[$strings:to-int "FF" 16]` is
  `255`, `[$strings:to-int "-0o17" 8]` is `-15`. The answer is an `int` while it
  fits int64 and the `bigint` past it; text that is not a numeral in the base
  (a foreign digit, another base's prefix, a bare prefix) is the absence channel
  below; a base outside 2..36 refuses `CXER0100` (GAPS-2; cases
  `strings-gap1818-234d` … `strings-gap1818-234f`, gap-234). The reverse writing
  is `to-radix n base` (§3.9).
- A non-numeric input — trailing junk (`"3.07abc"`), grouping separators
  (`"1,234"`), a lone sign / `.`, a missing-mantissa exponent (`"e3"`), or the
  empty string — yields the **absence channel `()`** (never a silent string
  passthrough), so callers branch with `[?else …]`. This is the safe
  replacement for the `[$cx:parse …]` workaround, which leaked non-numeric
  input through as a string and only failed at a later arithmetic op.
- For grouping, Unicode digits, or alternate decimal separators use
  [`cx-stdlib/locale`](locale.md) `parse-number-locale` (which raises on
  failure rather than signaling absence).

## §4. Edge cases

- **Empty separators.** `split("abc", "")` → `["a", "b", "c"]`.
- **Overlapping matches.** `count("aaaa", "aa")` → 2 (non-overlapping). For overlapping, use `re` with capturing groups.
- **Locale-independence.** `upper` / `lower` use Unicode default tables, not locale. Use `upper-locale` / `lower-locale` for locale-aware behavior.
- **Performance.** Character-aware operations on multi-byte strings are O(N) at minimum. Implementations may cache an ASCII-fast-path flag per string. Byte-level hot loops should drop to [`cx-stdlib/bytes`](bytes.md).

## §5. Error codes

Every code below is raised as an `[err code=… message=…]` value — the value every other verb refuses with, which propagates, fails an uncaught run and is seen by `[case [err] …]` and `[?else]` — never as a plain `[result status=err …]` element (GAPS-1; strings-101, strings-102, strings-045c).

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER2900` | `E_STRINGS_INDEX_OUT_OF_RANGE` | `at` with out-of-bounds codepoint position |
| `CXER2901` | `E_STRINGS_FORMAT_TEMPLATE_INVALID` | `format` with unparseable template |
| `CXER2902` | `E_STRINGS_FORMAT_ARG_MISSING` | `format` template referencing missing arg |
| `CXER2903` | `E_STRINGS_FORMAT_TYPE_MISMATCH` | `format` arg incompatible with format spec |
| `CXER2904` | `E_STRINGS_INVALID_UTF8` | Safety net for in-spec CX strings |
| `CXER2905` | `E_STRINGS_NUMERAL_OUT_OF_RANGE` | `to-float` / `to-number` given a numeral whose float is not finite (§3.11); an integer numeral past int64 is no longer refused — it reads as the bigint it spells (cx-private#1818 §6) |
| `CXER2906` | `E_STRINGS_NOT_ONE_CODE_POINT` | `code-point` given a string of zero code points or of more than one (§3.1) |
| `CXER2907` | `E_STRINGS_CODE_POINT_OUT_OF_RANGE` | `from-code-point` given an int that is not a Unicode scalar value — negative, past `0x10FFFF`, a surrogate `0xD800`–`0xDFFF` — or a bigint (§3.1) |
| `CXER2908` | `E_STRINGS_TRANSLATE_TABLE_INVALID` | `translate` given a malformed table — `$from` / `$to` of unequal code-point lengths, a `$from` without `$to`, a map key that is not one code point, a non-string replacement (§3.6) |

## §6. Conformance fixtures

Under `conformance/stdlib/strings.cxd`:

- **Length char vs byte:** `length("héllo")` = 5; `length-bytes("héllo")` = 6.
- **Multi-byte slice:** slice respects codepoint boundaries.
- **Search:** find / rfind / contains / count / find-all on multi-byte strings.
- **Case:** `upper("straße")` = `"STRASSE"`; `lower('ΑΒΓ')` = `'αβγ'`, and a case per script — Greek, Cyrillic, Armenian, Georgian, Deseret — for `upper` / `lower` / `title` / `case-fold` / `swap-case` / `is-upper` / `is-lower` (`strings-101` … `strings-111`).
- **Title UAX-29:** `title("jean-paul sartre")` = `"Jean-Paul Sartre"`.
- **Trim:** Unicode whitespace (U+00A0, U+2028, etc.) trimmed.
- **Split-lines:** all three line-end conventions handled; trailing-empty dropped.
- **Pad:** correct width; multi-char pad truncated.
- **Format type-chars:** positional `{}` / named `{name}`; `{x:d}` / `{x:f}` / `{x:s}` / `{x:b}` / `{x:o}` / `{x:x}` / `{x:X}` / `{x:e}` / `{x:E}`, the four radix chars over an int and a bigint (`strings-gap1818-233` … `strings-gap1818-233c`); `to-radix` in base 2–36 (`strings-gap1818-233d`, `strings-gap1818-233e`); a precision with f, e or E (`{x:.2f}`, `{x:.3e}`).
- **Format width / fill / align:** `{:02}`, `{:5}`, `{:>8}`, `{:<8}`, `{:^8}`, `{:*>8}`; the zero flag on a string raises `CXER2903`, beside an alignment `CXER2901` (`strings-114` … `strings-117`).
- **Format error:** missing arg raises `CXER2902`.
- **HTML escape:** `escape-html` emits the five metacharacters; `unescape-html` decodes the full HTML5 named set (`&hellip;`, `&mdash;`, `&copy;`) plus numeric entities.
- **Predicates:** Unicode digit categories included in `is-digit`.
- **Empty string:** all predicates return true for `""`.

## §7. Cross-references

- [`spec/03-approved/stdlib/re.md`](re.md) — regex-based search and replace; canonical `escape`.
- [`spec/03-approved/stdlib/bytes.md`](bytes.md) — byte-level operations on UTF-8-encoded form.
- [`spec/03-approved/stdlib/locale.md`](locale.md) — locale-aware case mapping and collation.
- [`spec/03-approved/stdlib/format.md`](format.md) — CX-value-to-CX-text emission (distinct from the `strings` module's `[$strings:format]` template substitution).

## §8. Companion directive — `[?str]` string interpolation

Compile-time string interpolation ships as the `[?str]` **directive** (not a function in this module). It complements the runtime `[$strings:format]` function:

| Use case | Mechanism |
|---|---|
| Static text with bindings / data navigation | `[?str "..."]` directive — compile-time, type-checked |
| Runtime template (loaded from config / file / user input) | `[$strings:format $template $args]` — runtime substitution |

`[?str]` interpolates bindings and CXPath expressions inside `{...}`:

```
[?str "Hello {$name}, you have {$user/unread-count} unread"]
[?str "Active users: {$users//u[@active]/@email}"]
```

What's allowed inside `{...}` is a CXPath expression (a `$binding`, a path navigation `$x/child`, or a filtered query `$x//y[@pred]`). Full CX expressions (function calls inside `{...}`) are not currently in scope — bind first, then interpolate:

```
[?let [= $upper [$strings:upper $name]]
  [?str "Hello {$upper}"]]
```

The `[?str]` directive's normative spec is [`spec/03-approved/core/code.md`](../core/code.md) §8.12 (registered in §4.1; grammar `[127r]`). It does not appear in this module's `[?def]` surface because it is scope-aware (resolves `$`-bindings in the enclosing environment) and is therefore directive territory.
