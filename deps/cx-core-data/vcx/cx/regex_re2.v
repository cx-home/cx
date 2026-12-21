@[has_globals]
module cx

// V FFI binding to the libcx RE2 shim (vcx/deps/re2_shim/).
//
// Locked by spec/03-approved/core/schema.md §7 + spec/03-approved/core/abi.md §3 — all `[pattern '...']`
// constraint checking goes through libcx-side RE2, not the host
// language's regex engine. This eliminates per-binding regex-flavor
// drift; bindings call cx_validate / cx_validate_apply_defaults and
// receive identical match results across V/Python/Go/Rust/etc.
//
// Ships with VENDORED RE2 (#573): third_party/re2, submodule-pinned to
// the last pre-abseil release (2023-03-01) and linked as a STATIC
// archive built in-tree (vcx/Makefile re2-static) — no system-re2
// runtime dependency on any platform, and full source determinism
// (the previously queued post-tag item). The shim uses only the stable
// compile/match/replace API; the wire-level FullMatch semantics are
// identical across the pin and later releases.
//
// WHERE THE ARCHIVES ARE (RULED: RS-7, RS-12). The module is compiled from
// wherever its repository is checked out -- this tree once, a pinned
// deps/cx-core-data/ in a consumer -- so every path below is @DIR-relative
// (@VMODROOT resolves from the nearest v.mod above the file and stops at a
// .git, so inside a pinned checkout it names nothing and V refuses the file).
// The shim header travels with the module (vcx/deps/re2_shim/ is the same
// repository's). The two ARCHIVES are build products, and their defaults are
// where the repository's own build writes them; a consumer whose build writes
// them elsewhere says where with `-d cx_re2_lib_dir=<dir>` and
// `-d cx_re2_static=<libre2.a>` (the front door's vcx/Makefile does, in
// VFLAGS). A build that says nothing from a pinned checkout fails to link,
// naming the archive path it did not find.

#flag -I @DIR/../deps/re2_shim
#flag -L $d('cx_re2_lib_dir', '@DIR/../target')
#flag -lcx_re2_shim
#flag $d('cx_re2_static', '@DIR/../../third_party/re2/obj/libre2.a')
#flag darwin -lc++
#flag linux -lstdc++ -lpthread

#include "re2_shim.h"

@[typedef]
pub struct C.cx_re2 {}

fn C.cx_re2_compile(pattern &char) &C.cx_re2
fn C.cx_re2_full_match(re &C.cx_re2, text &char, text_len u64) int
fn C.cx_re2_partial_match(re &C.cx_re2, text &char, text_len u64) int
fn C.cx_re2_find(re &C.cx_re2, text &char, text_len u64, start_offset u64,
	out_start &u64, out_end &u64) int
fn C.cx_re2_replace_all(re &C.cx_re2, text &char, text_len u64,
	replacement &char, replacement_len u64) &char
fn C.cx_re2_free_string(s &char)
fn C.cx_re2_destroy(re &C.cx_re2)

// cx-stdlib/re full surface (spec/03-approved/stdlib/re.md).
fn C.cx_re2_compile_opts(pattern &char, case_insensitive int, multiline int,
	dotall int, literal int, longest_match int) &C.cx_re2
fn C.cx_re2_num_groups(re &C.cx_re2) int
fn C.cx_re2_group_names(re &C.cx_re2) &char
fn C.cx_re2_match_at(re &C.cx_re2, text &char, text_len u64, startpos u64,
	out_starts &i64, out_ends &i64, max_groups int) int
fn C.cx_re2_match_at_first(re &C.cx_re2, text &char, text_len u64, startpos u64,
	anchored_first int, out_starts &i64, out_ends &i64, max_groups int) int
fn C.cx_re2_quote_meta(s &char, s_len u64) &char

// re2_full_match returns true when `text` fully matches `pattern`
// per RE2 FullMatch semantics. Returns false on pattern-compile
// failure (the schema validator surfaces compile failures as
// schema-load errors S009 elsewhere).
//
// The validator's S008 callsite uses this directly. Other CX features
// that want regex semantics (none today; reserved for future use)
// would call this same helper.
pub fn re2_full_match(pattern string, text string) bool {
	if pattern == '' { return true }  // permissive default — empty pattern allows anything
	mut e := re2_cache_acquire_raw(pattern) or { return false }
	defer { re2_cache_release(mut e) }
	rc := C.cx_re2_full_match(e.handle, text.str, u64(text.len))
	return rc == 1
}

// SchemaPatternMatch is the schema validator's `[pattern …]` facet test:
// RE2 FullMatch of a value's text against the facet's pattern.
pub type SchemaPatternMatch = fn (pattern string, text string) bool

// g_schema_pattern_match is that test in the link kit, set by code's re slot
// installer (code_slot_re); nil when the slot is not linked. cx build links
// the slot whenever its program's closure can validate against a schema
// (build_closure_fill), so an executable that never validates links no RE2
// (cx-private#2008). Block form without an initializer, as regex_re2_cache.v's
// globals are: V zero-initializes it to nil.
__global (
	g_schema_pattern_match SchemaPatternMatch
)

// schema_pattern_match_install sets g_schema_pattern_match (code_slot_re).
pub fn schema_pattern_match_install(f SchemaPatternMatch) {
	g_schema_pattern_match = f
}

// schema_pattern_match is the validator's `[pattern …]` facet test (schema.md
// S008): re2_full_match outside the link kit; in it, through
// g_schema_pattern_match, so RE2 links only with the re slot.
fn schema_pattern_match(pattern string, text string) bool {
	$if cx_kit ? {
		if pattern == '' {
			return true
		}
		if isnil(g_schema_pattern_match) {
			panic('cx: a schema [pattern] facet is tested, but this executable links no RE2 — cx build links the re slot for every closure that can validate against a schema (cx-private#2008)')
		}
		return g_schema_pattern_match(pattern, text)
	} $else {
		return re2_full_match(pattern, text)
	}
}

// re2_compiles is a cheap "does this pattern compile under RE2?"
// probe used by schema-load to surface S008 compile failures at
// schema parse time (rather than at every document validation).
// TODO(phase-7.74d): wire this into parse_schema's per-AttrRule.pat
// validation pass.
pub fn re2_compiles(pattern string) bool {
	if pattern == '' { return true }
	re := C.cx_re2_compile(pattern.str)
	if re == unsafe { nil } { return false }
	C.cx_re2_destroy(re)
	return true
}

// ── XPath 4.0 fn:matches / fn:tokenize / fn:replace backings (C5) ────────────
// These wrap the shim additions (partial-match, find, replace-
// all) so cx evaluator's [?matches] / [?tokenize] / [?regex-replace]
// directives go through libcx-vendored RE2 — same engine as a schema
// `[pattern …]` clause, identical semantics across all bindings.

// re2_partial_match: returns true when `pattern` matches anywhere in
// `text`. Backs fn:matches semantics. Errors on bad pattern surface
// to the caller as a compile failure (returns ? / error).
pub fn re2_partial_match(pattern string, text string) !bool {
	if pattern == '' { return true }
	mut e := re2_cache_acquire_raw(pattern) or {
		return error('cx-err:FORX0002:invalid regex pattern: ${pattern}')
	}
	defer { re2_cache_release(mut e) }
	rc := C.cx_re2_partial_match(e.handle, text.str, u64(text.len))
	return rc == 1
}

// re2_tokenize: split `text` on each non-overlapping match of
// `pattern`. Mirrors XQuery fn:tokenize 2-arg form. Empty matches
// at the same position advance one char to avoid infinite loops
// (RE2's standard fix for `()` / `\b` empty-match patterns).
pub fn re2_tokenize(pattern string, text string) ![]string {
	if pattern == '' {
		return error('cx-err:FORX0003:tokenize pattern must not be empty (would match between every character)')
	}
	mut e := re2_cache_acquire_raw(pattern) or {
		return error('cx-err:FORX0002:invalid regex pattern: ${pattern}')
	}
	defer { re2_cache_release(mut e) }
	mut parts := []string{}
	mut cursor := u64(0)
	tlen := u64(text.len)
	for cursor <= tlen {
		mut match_start := u64(0)
		mut match_end := u64(0)
		found := C.cx_re2_find(e.handle, text.str, tlen, cursor, &match_start, &match_end)
		if found != 1 {
			parts << text[int(cursor)..text.len]
			break
		}
		parts << text[int(cursor)..int(match_start)]
		if match_end == match_start {
			// Empty match — advance one char to avoid spinning.
			cursor = match_start + 1
			if cursor > tlen {
				break
			}
		} else {
			cursor = match_end
		}
	}
	return parts
}

// re2_replace_all: replace every non-overlapping match of `pattern`
// with `replacement`. RE2 replacement syntax — `\1`..`\9` for capture
// back-refs. Backs XQuery fn:replace 3-arg form.
pub fn re2_replace_all(pattern string, replacement string, text string) !string {
	mut e := re2_cache_acquire_raw(pattern) or {
		return error('cx-err:FORX0002:invalid regex pattern: ${pattern}')
	}
	defer { re2_cache_release(mut e) }
	out := C.cx_re2_replace_all(e.handle, text.str, u64(text.len),
		replacement.str, u64(replacement.len))
	if out == unsafe { nil } {
		return error('cx-err:CXER0003:RE2 replace_all internal failure (likely OOM)')
	}
	defer { C.cx_re2_free_string(out) }
	return unsafe { cstring_to_vstring(out) }
}

// ── cx-stdlib/re full surface (spec/03-approved/stdlib/re.md) ───────────────────────
//
// These back the cx-stdlib/re module. Compiled-pattern values carry only
// the source pattern + flags (spec §3: `compile` memoizes nothing at the
// VALUE level); handle reuse is an implementation detail behind the shim
// (regex_re2_cache.v, #1080) so the spec's "compile once and reuse"
// performance path is real. The unicode class rewrite and
// unsupported-feature pre-scan happen here so the C shim stays
// encoding-agnostic and so CXER3200 (unsupported PCRE feature) is
// distinguished from CXER3201 (plain syntax error).

// Re2Flags is the effective flag set for a compiled pattern (spec §4.1).
pub struct Re2Flags {
pub mut:
	case_insensitive bool
	multiline        bool
	dotall           bool
	unicode          bool = true
	literal          bool
	longest_match    bool // RE2's leftmost-longest (re.md §4.1 `longest-match`; cx-private#1870 §4)
	max_match_bytes  i64
}

// Re2Span is a byte [start, end) span for one capture group; an absent
// group has start == -1.
pub struct Re2Span {
pub:
	start i64
	end   i64
}

// re2_quote_end answers the index just past the `\Q...\E` region whose `\Q`
// starts at `i` — past the `\E`, or the pattern's end when no `\E` closes it
// (RE2 reads the rest of the pattern as literal text then). Every byte inside
// is literal, so no scan or rewrite below may read it as syntax.
fn re2_quote_end(pattern string, i int) int {
	mut j := i + 2
	for j < pattern.len {
		if pattern[j] == `\\` && j + 1 < pattern.len && pattern[j + 1] == `E` {
			return j + 2
		}
		j++
	}
	return pattern.len
}

// re2_unsupported_feature scans `pattern` for PCRE constructs RE2 rejects
// by design (spec §2 / §6 → CXER3200). Honours backslash + class context
// so an escaped metacharacter is not misread. Returns true on the first
// unsupported feature found.
//
// The dialect is RE2's (re.md §1, §2; cx-private#1870): `\1`..`\7` followed
// by an octal digit is RE2's octal escape (`\141` is `a`, `\608` is `\60`
// then `8`), not a backreference; `\Q...\E` is RE2's literal region and is
// skipped whole. A lone `\1`..`\9`, `\k` and `\g` stay refused.
pub fn re2_unsupported_feature(pattern string) bool {
	mut i := 0
	for i < pattern.len {
		c := pattern[i]
		if c == `\\` {
			if i + 1 < pattern.len {
				n := pattern[i + 1]
				if n == `Q` {
					i = re2_quote_end(pattern, i)
					continue
				}
				// \1..\9 numeric backreference — unless \1..\7 starts an
				// octal escape (RE2 parse.cc "Octal escapes").
				if n >= `1` && n <= `9` {
					octal := n <= `7` && i + 2 < pattern.len && pattern[i + 2] >= `0`
						&& pattern[i + 2] <= `7`
					if !octal {
						return true
					}
				}
				// \k<name> / \k{name} named backreference; \g back-ref.
				if n == `k` || n == `g` {
					return true
				}
			}
			i += 2
			continue
		}
		if c == `(` && i + 2 < pattern.len && pattern[i + 1] == `?` {
			n := pattern[i + 2]
			// (?=  (?!  positive/negative lookahead;
			// (?<= (?<! lookbehind; (?>  atomic group.
			if n == `=` || n == `!` || n == `>` {
				return true
			}
			if n == `<` && i + 3 < pattern.len {
				m := pattern[i + 3]
				// (?<= / (?<! lookbehind — but (?<name> is a named group.
				if m == `=` || m == `!` {
					return true
				}
			}
		}
		i++
	}
	return false
}

// re2_angle_named_groups spells a named group `(?<name>re)` as `(?P<name>re)`.
// Current RE2 (and Go 1.22) take both spellings; the vendored RE2 is the last
// pre-abseil release, whose parser knows only `(?P<`, so cx reads the newer
// spelling by rewriting it (cx-private#1870 §2). Escapes, `\Q...\E` regions and
// character classes are copied untouched; lookbehind `(?<=` / `(?<!` never
// reaches here (the pre-scan refused it). A malformed `(?<name` stays
// malformed as `(?P<name` and RE2 refuses it (CXER3201).
fn re2_angle_named_groups(pattern string) string {
	if !pattern.contains('(?<') {
		return pattern
	}
	mut out := []u8{cap: pattern.len + 4}
	mut i := 0
	for i < pattern.len {
		c := pattern[i]
		if c == `\\` && i + 1 < pattern.len {
			if pattern[i + 1] == `Q` {
				end := re2_quote_end(pattern, i)
				for j in i .. end {
					out << pattern[j]
				}
				i = end
				continue
			}
			out << c
			out << pattern[i + 1]
			i += 2
			continue
		}
		if c == `[` {
			end := re2_class_end(pattern, i)
			if end < 0 {
				for j in i .. pattern.len {
					out << pattern[j]
				}
				break
			}
			for j in i .. end + 1 {
				out << pattern[j]
			}
			i = end + 1
			continue
		}
		if c == `(` && i + 2 < pattern.len && pattern[i + 1] == `?` && pattern[i + 2] == `<` {
			out << '(?P<'.bytes()
			i += 3
			continue
		}
		out << c
		i++
	}
	return out.bytestr()
}

// ── Unicode shorthand rewrite (spec §5, #924 / RULED: PYE-4) ─────────────
//
// With unicode=true the Perl shorthands carry Unicode semantics:
// \d = \p{Nd}, \w = \p{L}+\p{Nd}+_, \s = \s+\p{Z}+U+000B+U+0085 (and the negated
// \D/\W/\S as complements). RE2's own shorthands are ASCII-only, so the
// pattern is rewritten before compile.
//
// OUTSIDE a character class each shorthand substitutes to an equivalent
// class expression (unchanged since the original rewrite; byte-identical).
//
// INSIDE `[...]` textual substitution is wrong — classes do not nest — and
// was defect #924 ([\s] / [\w] / [^\S\n] silently matched nothing). There:
//   - positive shorthands splice as class ITEMS (\d → \p{Nd} etc.);
//   - NEGATED shorthands are complement SETS, which a class item list
//     cannot express, so they expand to explicit codepoint ranges computed
//     by interval arithmetic (union → complement) over the engine's own
//     group tables (regex_re2_unicode_tables.v, generated from the pinned
//     third_party/re2 unicode_groups.cc).
// Only five fixed sets are involved: \p{Nd}, \p{L}, \p{Z}, perl \s, `_`.

// Re2CpRange is one inclusive codepoint interval [lo, hi].
struct Re2CpRange {
	lo u32
	hi u32
}

// perl \s per the engine (third_party/re2/re2/perl_groups.cc, code2):
// {\t, \n, \f, \r, space} — 0x0B is NOT included.
const re2_perl_s_flat = [u32(0x09), 0x0a, 0x0c, 0x0d, 0x20, 0x20]

// re2_s_extra_flat (cx-core-code#172): the two White_Space codepoints neither
// perl \s nor \p{Z} carries — U+000B LINE TABULATION and U+0085 NEXT LINE —
// so the Unicode \s is exactly the UCD's White_Space (re.md §5: "\s is
// Unicode whitespace"; PropList.txt).
const re2_s_extra_flat = [u32(0x0b), 0x0b, 0x85, 0x85]

// re2_s_items / re2_s_class: the Unicode \s as class items and as a class
const re2_s_items = '\\s\\p{Z}\\x0B\\x{85}'
const re2_s_class = '[\\s\\p{Z}\\x0B\\x{85}]'
const re2_not_s_class = '[^\\s\\p{Z}\\x0B\\x{85}]'

// UTF-16 surrogates — unencodable in UTF-8, folded into every union before
// complementing so negated-set expansions never name them.
const re2_surrogates_flat = [u32(0xd800), 0xdfff]

// Class-item expansions for the two shorthands whose sets are complements of
// a union (inexpressible as positive class items):
// \S = ¬(\s ∪ \p{Z}), \W = ¬(\p{L} ∪ \p{Nd} ∪ {_}).
//
// #1055 — these were `const`s whose initialisers were function CALLS, so V
// emitted them into `_vinit` and EVERY process paid the interval arithmetic
// before dispatch: `cx --version` walked \p{L}'s ~560 intervals, rendered them
// to \x{...} items, and threw the result away. Measured at 78% of a cold
// `--version` on the artifact that reded the UDP delivery lane. They are now
// computed ON DEMAND, at the only two call sites that can want them: a `[...]`
// class containing \S or \W under unicode=true — rare enough that per-call is
// cheaper than any cached-at-boot arrangement, and it needs no shared mutable
// state (so no lock, and no benign-race string tear under the reactor).
//
// The rendering itself is allocation-lean (see re2_class_items_for): one
// output buffer, sized up front, no per-interval temporaries. Boot pays zero;
// a caller that actually writes `[\S]` pays tens of microseconds.
fn re2_class_not_s_items() string {
	return re2_class_items_for(re2_complement_ranges(re2_union_ranges([
		re2_ranges_from_flat(re2_perl_s_flat),
		re2_ranges_from_flat(re2_s_extra_flat),
		re2_ranges_from_flat(re2_ucd_z),
		re2_ranges_from_flat(re2_surrogates_flat),
	])))
}

fn re2_class_not_w_items() string {
	return re2_class_items_for(re2_complement_ranges(re2_union_ranges([
		re2_ranges_from_flat(re2_ucd_l),
		re2_ranges_from_flat(re2_ucd_nd),
		re2_ranges_from_flat([u32(0x5f), 0x5f]),
		re2_ranges_from_flat(re2_surrogates_flat),
	])))
}

// re2_ranges_from_flat converts a flat [lo, hi, lo, hi, ...] table into
// interval structs.
fn re2_ranges_from_flat(flat []u32) []Re2CpRange {
	mut out := []Re2CpRange{cap: flat.len / 2}
	for i := 0; i + 1 < flat.len; i += 2 {
		out << Re2CpRange{
			lo: flat[i]
			hi: flat[i + 1]
		}
	}
	return out
}

// re2_union_ranges merges interval lists into one sorted, coalesced list
// (overlapping or adjacent intervals fuse).
fn re2_union_ranges(lists [][]Re2CpRange) []Re2CpRange {
	mut all := []Re2CpRange{}
	for l in lists {
		all << l
	}
	all.sort_with_compare(fn (a &Re2CpRange, b &Re2CpRange) int {
		if a.lo < b.lo {
			return -1
		}
		if a.lo > b.lo {
			return 1
		}
		return 0
	})
	mut out := []Re2CpRange{cap: all.len}
	for r in all {
		if out.len > 0 && u64(r.lo) <= u64(out.last().hi) + 1 {
			if r.hi > out.last().hi {
				out[out.len - 1] = Re2CpRange{
					lo: out.last().lo
					hi: r.hi
				}
			}
			continue
		}
		out << r
	}
	return out
}

// re2_complement_ranges complements a sorted, coalesced interval list over
// the codepoint space [0, 0x10FFFF].
fn re2_complement_ranges(sorted []Re2CpRange) []Re2CpRange {
	mut out := []Re2CpRange{}
	mut next := u32(0)
	for r in sorted {
		if r.lo > next {
			out << Re2CpRange{
				lo: next
				hi: r.lo - 1
			}
		}
		if r.hi >= 0x10ffff {
			return out
		}
		next = r.hi + 1
	}
	out << Re2CpRange{
		lo: next
		hi: 0x10ffff
	}
	return out
}

// re2_cp_hex_into appends a codepoint as minimal lowercase hex (no padding —
// deterministic input for RE2's \x{...} parser) to an existing byte buffer.
//
// #1055 — this used to be `re2_cp_hex(cp u32) string`, which allocated a
// reversal array, an output array and a string PER CODEPOINT; every caller
// then called `.bytes()` on the result, allocating a fourth time. Rendering
// \p{L}'s complement (~560 intervals, two codepoints each) therefore burned
// ~4500 allocations through the vgc span allocator to produce one ~12 KB
// string. Writing digits straight into the caller's buffer through a fixed
// scratch array drops that to zero.
fn re2_cp_hex_into(mut sb []u8, cp u32) {
	if cp == 0 {
		sb << `0`
		return
	}
	digits := '0123456789abcdef'
	// A u32 codepoint is at most 8 hex digits; Unicode caps it at 6.
	mut scratch := [8]u8{}
	mut n := 0
	mut v := cp
	for v > 0 {
		scratch[n] = digits[v & 0xf]
		n++
		v >>= 4
	}
	for i := n - 1; i >= 0; i-- {
		sb << scratch[i]
	}
}

// re2_class_items_for renders intervals as class items: \x{lo}-\x{hi}
// (or a single \x{cp}).
fn re2_class_items_for(ranges []Re2CpRange) string {
	// Worst case per interval: `\x{10ffff}-\x{10ffff}` = 20 bytes.
	mut sb := []u8{cap: ranges.len * 20 + 1}
	for r in ranges {
		sb << `\\`
		sb << `x`
		sb << `{`
		re2_cp_hex_into(mut sb, r.lo)
		sb << `}`
		if r.hi > r.lo {
			sb << `-`
			sb << `\\`
			sb << `x`
			sb << `{`
			re2_cp_hex_into(mut sb, r.hi)
			sb << `}`
		}
	}
	return sb.bytestr()
}

// re2_class_end returns the index of the `]` closing the character class
// that starts at pattern[start] == `[`, or -1 when unterminated. Skips
// escape pairs and POSIX named classes ([:alpha:]) whose `]` does not
// close the class. RE2 has no nested classes and no first-position
// literal-`]` rule (`[]` is a syntax error), so no other cases exist.
fn re2_class_end(pattern string, start int) int {
	mut i := start + 1
	if i < pattern.len && pattern[i] == `^` {
		i++
	}
	for i < pattern.len {
		c := pattern[i]
		if c == `\\` && i + 1 < pattern.len {
			i += 2
			continue
		}
		if c == `[` && i + 1 < pattern.len && pattern[i + 1] == `:` {
			mut j := i + 2
			for j + 1 < pattern.len && !(pattern[j] == `:` && pattern[j + 1] == `]`) {
				j++
			}
			if j + 1 < pattern.len {
				i = j + 2
				continue
			}
			i++
			continue
		}
		if c == `]` {
			return i
		}
		i++
	}
	return -1
}

// re2_class_has_shorthand reports whether the class source (brackets
// included) contains any of \d \D \w \W \s \S at an escape position.
fn re2_class_has_shorthand(cls string) bool {
	mut i := 0
	for i < cls.len {
		if cls[i] == `\\` && i + 1 < cls.len {
			n := cls[i + 1]
			if n == `d` || n == `D` || n == `w` || n == `W` || n == `s` || n == `S` {
				return true
			}
			i += 2
			continue
		}
		i++
	}
	return false
}

// re2_rewrite_class rewrites ONE character class (brackets included, `]`
// guaranteed last by re2_class_end). Classes without shorthands return
// byte-identical. A `-` immediately following an expanded shorthand is
// pinned literal as \x{2D}: RE2 natively treats a dash after a Perl class
// item as literal (measured: `[\d-x]` matches '-'), and without pinning it
// could bind to the expansion's trailing range endpoint as a range.
fn re2_rewrite_class(cls string) string {
	if !re2_class_has_shorthand(cls) {
		return cls
	}
	mut out := []u8{cap: cls.len + 64}
	out << `[`
	mut i := 1
	if i < cls.len - 1 && cls[i] == `^` {
		out << `^`
		i++
	}
	for i < cls.len - 1 {
		c := cls[i]
		if c == `\\` && i + 1 < cls.len {
			n := cls[i + 1]
			mut expanded := true
			match n {
				`d` { out << '\\p{Nd}'.bytes() }
				`D` { out << '\\P{Nd}'.bytes() }
				`w` { out << '\\p{L}\\p{Nd}_'.bytes() }
				`s` { out << re2_s_items.bytes() }
				`S` { out << re2_class_not_s_items().bytes() }
				`W` { out << re2_class_not_w_items().bytes() }
				else {
					out << c
					out << n
					expanded = false
				}
			}
			i += 2
			if expanded && i < cls.len - 1 && cls[i] == `-` {
				out << '\\x{2d}'.bytes()
				i++
			}
			continue
		}
		if c == `[` && i + 1 < cls.len - 1 && cls[i + 1] == `:` {
			mut j := i + 2
			for j + 1 < cls.len && !(cls[j] == `:` && cls[j + 1] == `]`) {
				j++
			}
			if j + 1 < cls.len {
				for k in i .. j + 2 {
					out << cls[k]
				}
				i = j + 2
				continue
			}
			out << c
			i++
			continue
		}
		out << c
		i++
	}
	out << `]`
	return out.bytestr()
}

// re2_apply_unicode_classes rewrites Perl shorthand classes to their
// Unicode-aware RE2 equivalents (spec §5): \d→\p{Nd}, \w→[\p{L}\p{Nd}_],
// \s→[\s\p{Z}] (and the negated \D/\W/\S). Skips escaped backslashes so
// `\\d` (literal backslash + d) is left untouched. Character classes are
// delegated to re2_rewrite_class (see above — #924). Only applied when the
// `unicode` flag is true; with unicode=false RE2's default ASCII classes
// stand.
fn re2_apply_unicode_classes(pattern string) string {
	mut out := []u8{cap: pattern.len + 16}
	mut i := 0
	for i < pattern.len {
		c := pattern[i]
		if c == `\\` && i + 1 < pattern.len && pattern[i + 1] == `Q` {
			// A `\Q...\E` region is literal text: `\d` inside it is a
			// backslash and a `d`, never a class (cx-private#1870 §3).
			end := re2_quote_end(pattern, i)
			for j in i .. end {
				out << pattern[j]
			}
			i = end
			continue
		}
		if c == `\\` && i + 1 < pattern.len {
			n := pattern[i + 1]
			match n {
				`d` { out << '\\p{Nd}'.bytes() }
				`D` { out << '\\P{Nd}'.bytes() }
				`w` { out << '[\\p{L}\\p{Nd}_]'.bytes() }
				`W` { out << '[^\\p{L}\\p{Nd}_]'.bytes() }
				`s` { out << re2_s_class.bytes() }
				`S` { out << re2_not_s_class.bytes() }
				else {
					out << c
					out << n
				}
			}
			i += 2
			continue
		}
		if c == `[` {
			end := re2_class_end(pattern, i)
			if end < 0 {
				// Unterminated class — copy the tail verbatim; RE2 itself
				// reports the syntax error (CXER3201) at compile.
				for j in i .. pattern.len {
					out << pattern[j]
				}
				break
			}
			out << re2_rewrite_class(pattern[i..end + 1]).bytes()
			i = end + 1
			continue
		}
		out << c
		i++
	}
	return out.bytestr()
}

// re2_effective_pattern assembles the pattern RE2 actually compiles:
// inline flag prefix ((?i)/(?m)/(?s)) + optional unicode class rewrite.
// Literal patterns are passed through verbatim (the literal Option makes
// every byte literal, so flags + class rewrites do not apply).
fn re2_effective_pattern(pattern string, flags Re2Flags) string {
	if flags.literal {
		return pattern
	}
	mut body := re2_angle_named_groups(pattern)
	if flags.unicode {
		body = re2_apply_unicode_classes(body)
	}
	mut inline := ''
	if flags.case_insensitive {
		inline += 'i'
	}
	if flags.multiline {
		inline += 'm'
	}
	if flags.dotall {
		inline += 's'
	}
	if inline.len > 0 {
		return '(?${inline})${body}'
	}
	return body
}

// re2_compile_checked compiles (pattern, flags), distinguishing the two
// compile-time error classes: an err whose message begins `CXER3200`
// (unsupported PCRE feature) or `CXER3201` (syntax error). The caller maps
// these onto the spec error nodes.
fn re2_compile_checked(pattern string, flags Re2Flags) !&C.cx_re2 {
	if re2_unsupported_feature(pattern) {
		return error('CXER3200:E_RE_FEATURE_UNSUPPORTED: ${pattern}')
	}
	eff := re2_effective_pattern(pattern, flags)
	ci := if flags.case_insensitive { 1 } else { 0 }
	ml := if flags.multiline { 1 } else { 0 }
	ds := if flags.dotall { 1 } else { 0 }
	lit := if flags.literal { 1 } else { 0 }
	lng := if flags.longest_match { 1 } else { 0 }
	re := C.cx_re2_compile_opts(eff.str, ci, ml, ds, lit, lng)
	if re == unsafe { nil } {
		return error('CXER3201:E_RE_PATTERN_INVALID: ${pattern}')
	}
	return re
}

// re2_validate compiles (through the cache — a subsequent op on the same
// pattern is a hit), surfacing the compile-time error class (CXER3200 /
// CXER3201) or ok. Backs `compile` / the flag validation path.
pub fn re2_validate(pattern string, flags Re2Flags) ! {
	mut e := re2_cache_acquire(pattern, flags)!
	re2_cache_release(mut e)
}

// re2_num_groups returns the number of capturing groups (excluding group
// 0) for (pattern, flags).
pub fn re2_num_groups(pattern string, flags Re2Flags) !int {
	mut e := re2_cache_acquire(pattern, flags)!
	defer { re2_cache_release(mut e) }
	return C.cx_re2_num_groups(e.handle)
}

// re2_group_names returns the named capturing groups in ascending group-
// index order (spec §4.6 group-names ordering follows pattern order).
pub fn re2_group_names(pattern string, flags Re2Flags) ![]string {
	mut e := re2_cache_acquire(pattern, flags)!
	defer { re2_cache_release(mut e) }
	raw := C.cx_re2_group_names(e.handle)
	if raw == unsafe { nil } {
		return error('CXER3201:E_RE_PATTERN_INVALID: group-names OOM')
	}
	defer { C.cx_re2_free_string(raw) }
	text := unsafe { cstring_to_vstring(raw) }
	mut pairs := [][]string{} // [name, idx]
	for line in text.split('\n') {
		if line.len == 0 {
			continue
		}
		parts := line.split('\t')
		if parts.len == 2 {
			pairs << [parts[0], parts[1]]
		}
	}
	pairs.sort_with_compare(fn (a &[]string, b &[]string) int {
		ia := a[1].int()
		ib := b[1].int()
		return ia - ib
	})
	mut names := []string{cap: pairs.len}
	for p in pairs {
		names << p[0]
	}
	return names
}

// re2_named_index returns the 1-based group index for a named group, or
// -1 when no such name exists.
pub fn re2_named_index(pattern string, flags Re2Flags, name string) !int {
	mut e := re2_cache_acquire(pattern, flags)!
	defer { re2_cache_release(mut e) }
	raw := C.cx_re2_group_names(e.handle)
	if raw == unsafe { nil } {
		return -1
	}
	defer { C.cx_re2_free_string(raw) }
	text := unsafe { cstring_to_vstring(raw) }
	for line in text.split('\n') {
		parts := line.split('\t')
		if parts.len == 2 && parts[0] == name {
			return parts[1].int()
		}
	}
	return -1
}

// re2_match_at runs one UNANCHORED match at byte `startpos` over `text`
// (full buffer passed for anchor context). Returns the per-group spans
// (index 0 = full match) on success, or an EMPTY slice on no-match (a
// successful match always carries at least group 0, so `len == 0`
// unambiguously signals no-match). Errors only on compile failure.
pub fn re2_match_at(pattern string, flags Re2Flags, text string, startpos int) ![]Re2Span {
	mut e := re2_cache_acquire(pattern, flags)!
	defer { re2_cache_release(mut e) }
	return re2_match_at_handle(e.handle, text, startpos)
}

// re2_match_at_handle is re2_match_at over an already-compiled handle —
// the per-iteration body of the find-all loop (#1080: one compile per op,
// never per match).
pub fn re2_match_at_handle(re &C.cx_re2, text string, startpos int) []Re2Span {
	ng := C.cx_re2_num_groups(re)
	max_groups := ng + 1
	mut starts := []i64{len: max_groups, init: -1}
	mut ends := []i64{len: max_groups, init: -1}
	rc := unsafe {
		C.cx_re2_match_at(re, text.str, u64(text.len), u64(startpos),
			&starts[0], &ends[0], max_groups)
	}
	if rc != 1 {
		return []Re2Span{}
	}
	mut spans := []Re2Span{cap: max_groups}
	for i in 0 .. max_groups {
		spans << Re2Span{
			start: starts[i]
			end:   ends[i]
		}
	}
	return spans
}

// Re2Cursor is the find-all loop's matcher over one borrowed handle
// (cx-core-data#68): the group count is read once and the span buffers are
// owned by the cursor, so a match costs one allocation (the returned spans)
// instead of three, and `next` tries an anchored match first when asked.
pub struct Re2Cursor {
	re         &C.cx_re2 = unsafe { nil }
	max_groups int
mut:
	starts []i64
	ends   []i64
}

// re2_cursor makes a Re2Cursor over an already-compiled handle.
pub fn re2_cursor(re &C.cx_re2) Re2Cursor {
	mg := C.cx_re2_num_groups(re) + 1
	return unsafe {
		Re2Cursor{
			re:         re
			max_groups: mg
			starts:     []i64{len: mg, init: -1}
			ends:       []i64{len: mg, init: -1}
		}
	}
}

// next answers what re2_match_at_handle answers at `startpos` (the per-group
// spans, or an empty slice on no match). With `anchored_first` it tries a
// match starting AT startpos first — the leftmost one when it exists, found
// with RE2's forward pass alone — and falls back to the unanchored search; a
// find-all passes true when the previous match ended at startpos (contiguous
// matches), where the anchored try almost always hits.
pub fn (mut c Re2Cursor) next(text string, startpos int, anchored_first bool) []Re2Span {
	rc := unsafe {
		C.cx_re2_match_at_first(c.re, text.str, u64(text.len), u64(startpos),
			if anchored_first { 1 } else { 0 }, &c.starts[0], &c.ends[0], c.max_groups)
	}
	if rc != 1 {
		return []Re2Span{}
	}
	mut spans := []Re2Span{len: c.max_groups}
	for i in 0 .. c.max_groups {
		spans[i] = Re2Span{
			start: c.starts[i]
			end:   c.ends[i]
		}
	}
	return spans
}

// re2_full_match_flags returns true iff `text` fully matches (pattern,
// flags) — backs `matches` (spec §4.2: true iff the ENTIRE string
// matches). Implemented by anchoring the effective pattern at both ends.
pub fn re2_full_match_flags(pattern string, flags Re2Flags, text string) !bool {
	mut e := re2_cache_acquire(pattern, flags)!
	defer { re2_cache_release(mut e) }
	rc := C.cx_re2_full_match(e.handle, text.str, u64(text.len))
	return rc == 1
}

// re2_escape returns RE2 QuoteMeta(s) — the canonical literal escape
// (spec §4.6).
pub fn re2_escape(s string) string {
	out := C.cx_re2_quote_meta(s.str, u64(s.len))
	if out == unsafe { nil } {
		return s
	}
	defer { C.cx_re2_free_string(out) }
	return unsafe { cstring_to_vstring(out) }
}

// re2_utf8_advance returns the byte length of the UTF-8 codepoint starting
// at byte `i` in `text` (1 for ASCII / invalid lead bytes). Used for the
// spec §4.2 one-codepoint zero-width advance.
pub fn re2_utf8_advance(text string, i int) int {
	if i >= text.len {
		return 1
	}
	b := text[i]
	if b < 0x80 {
		return 1
	} else if b & 0xe0 == 0xc0 {
		return 2
	} else if b & 0xf0 == 0xe0 {
		return 3
	} else if b & 0xf8 == 0xf0 {
		return 4
	}
	return 1
}
