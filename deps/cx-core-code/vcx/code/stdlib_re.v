@[has_globals]
module code

import cx
import os

// stdlib_re.v — native primitives backing the `cx-stdlib/re` module
// (spec/03-approved/stdlib/re.md). Regex matching is RE2-backed (spec §1) via the
// libcx RE2 shim (vcx/cx/regex_re2.v + vcx/deps/re2_shim/); it is not
// expressible as a pure CX `[?def]` body, so the bundle bodies forward to
// the `re-*` primitives dispatched here (see stdlib_dispatch.v).
//
// ── value model ──────────────────────────────────────────────────────
//   compiled pattern → [regex pattern=$str ci=.. ml=.. ds=.. uni=.. lit=..
//                       mmb=..] (an opaque element, spec §3; carries the
//                       source pattern + effective flags. spec §3 says
//                       `compile` memoizes nothing at the VALUE level and
//                       names compile-once-and-reuse as the performance
//                       path — the reuse is real: ops resolve (pattern,
//                       flags) to a live RE2 handle through the shim's
//                       per-thread cache, vcx/cx/regex_re2_cache.v, #1080).
//   match            → [match start=$int end=$int <pattern+flag attrs>
//                       [g start=$int end=$int]...] (group 0 first; an
//                       unset group has start=-1). The subject string is
//                       carried as the `subject` attr so group-i text is
//                       a span slice. find returns this; a miss answers
//                       absence () (spec §4.2; GAPS-1, #1818 §37).
//   sequence         → [__cx_seq__ ...] (renders `(a, b, c)`).
//   map              → a map value, one `cx.MapEntry` per field (renders
//                       `{k: v}`).
//
// Errors are VALUE nodes (mk_err, eval.v): the spec §6 codes
// CXER3200..CXER3203. The conformance runner matches the bare code in
// `out-err`.

// ── flag / arg helpers ───────────────────────────────────────────────

fn re_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn re_int(i i64) cx.Node {
	return cx.mk_int(i)
}

fn re_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

fn re_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// re_miss is find's answer on a miss: absence (), the one "not found"
// answer of the lookup verbs (map:get, strings:find), so [?if], [?else] and
// $present read it (GAPS-1, #1818 §37, gap-256). It was a truthy
// [no-match] element.
fn re_miss() cx.Node {
	return cx.mk_element(cx.Element{
		name: '__cx_seq__'
	})
}

// re_items extracts the materialized item list of any sequence-shaped
// node: a __cx_seq__ / __cx_arr__ element, or an (eager) IteratorNode
// whose memo carries the items (core [$map] returns the latter).
fn re_items(n cx.Node) []cx.Node {
	if n.is_array_node() {
		return n.array_items() // cx-examples#249: the compact array value
	}
	match n.kind() {
		.element {
			n_el := n.element()
			if n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' {
				return n_el.items
			}
		}
		.iterator_node {
			// #1238: a combinator iterator is LAZY — force it; its memo alone was only
			// complete under the retired eager construction.
			return iterate(n)
		}
		else {}
	}
	return []cx.Node{}
}

fn re_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('re', 're-', 'string', n)
	return none
}

fn re_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else {}
		}
	}
	if v := index_from_bigint(n) {
		return v
	}
	note_operand_fault('re', 're-', 'int', n)
	return none
}

// re_scalar_bool reads a bool/int/string flag value from a map entry.
fn re_scalar_bool(n cx.Node) bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.bool_kind { return v.bool_value() }
			.string_kind { return v.string_value() == 'true' }
			.int_kind { return v.int_value() != 0 }
			else {}
		}
	}
	return false
}

// re_flag_keys is compile-with-flags' closed flag key set (re.md §4.1 table);
// any other key is refused by name (README §4.1, cx-private#1812, case
// re-069; RULED: GAPS-1).
const re_flag_keys = ['case-insensitive', 'multiline', 'dotall', 'unicode', 'literal',
	'longest-match', 'max-match-bytes']

// re_read_flags parses a map flags argument into Re2Flags, applying the
// spec §4.1 defaults (unicode=true, the rest false; mmb=0).
fn re_read_flags(n cx.Node) cx.Re2Flags {
	mut f := cx.Re2Flags{
		unicode: true
	}
	for entry in n.map_entries() {
		if entry.is_decl() {
			continue
		}
		val := entry.value
		match entry.key_str() {
			'case-insensitive' { f.case_insensitive = re_scalar_bool(val) }
			'multiline' { f.multiline = re_scalar_bool(val) }
			'dotall' { f.dotall = re_scalar_bool(val) }
			'unicode' { f.unicode = re_scalar_bool(val) }
			'literal' { f.literal = re_scalar_bool(val) }
			'longest-match' { f.longest_match = re_scalar_bool(val) }
			'max-match-bytes' {
				if mb := re_arg_int(val) {
					f.max_match_bytes = mb
				}
			}
			else {}
		}
	}
	return f
}

// ── compiled-pattern element <-> (pattern, flags) ─────────────────────

fn re_bool_attr(name string, b bool) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(b)
	}
}

fn re_compiled_element(pattern string, f cx.Re2Flags) cx.Node {
	el := cx.mk_element(cx.Element{
		name:  'regex'
		attrs: [
			cx.Attribute{
				name:  'pattern'
				value: cx.sv_of(pattern)
			},
			re_bool_attr('ci', f.case_insensitive),
			re_bool_attr('ml', f.multiline),
			re_bool_attr('ds', f.dotall),
			re_bool_attr('uni', f.unicode),
			re_bool_attr('lit', f.literal),
			cx.Attribute{
				name:  'mmb'
				value: cx.sv_of(f.max_match_bytes)
			},
		]
	})
	return re_with_longest(el, f)
}

// re_with_longest adds the `lng=true` attribute to a [regex …] / [match …]
// element compiled with `longest-match` (re.md §4.1; cx-private#1870 §4). The
// attribute is written only when true, so every leftmost-first value renders
// exactly as before; an absent `lng` reads false.
fn re_with_longest(n cx.Node, f cx.Re2Flags) cx.Node {
	if !f.longest_match {
		return n
	}
	mut el := *n.element()
	mut attrs := el.attrs.clone()
	attrs << re_bool_attr('lng', true)
	el.attrs = attrs
	return cx.mk_element(el)
}

fn re_attr_bool(el cx.Element, name string) bool {
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value) == 'true'
		}
	}
	return false
}

fn re_attr_str(el cx.Element, name string) string {
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

fn re_attr_int(el cx.Element, name string) i64 {
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value).i64()
		}
	}
	return 0
}

// re_regex_expected is the expected-kind phrase of the operand-kind refusal
// a verb taking a compiled regex answers for any other operand.
const re_regex_expected = 'a compiled regex from [\$re:compile] (compile the pattern string first)'

// re_unpack_compiled reads (pattern, flags) off a [regex …] element.
//
// Any other operand — a pattern string is the common one — records the R-A8
// operand fault before answering none, so the dispatch terminal
// (stdlib_operand_fault.v) answers CXER0100 naming the verb AS WRITTEN, the
// argument, the compiled regex expected and the kind given. A bare none read
// as a NAME miss: `E_NO_CALLABLE: no callable "re-find-all"`, an internal
// native the writer never wrote, which read as "find-all does not exist"
// (re.md §3; GAPS-1, cx-private#1813 §20 — the #1543 shape for the group
// verbs, re_match_arg). Every caller bails on none; none probes and recovers.
fn re_unpack_compiled(n cx.Node) ?(string, cx.Re2Flags) {
	if n.is_element() && n.element_head().name == 'regex' {
		f := cx.Re2Flags{
			case_insensitive: re_attr_bool(*n.element(), 'ci')
			multiline:        re_attr_bool(*n.element(), 'ml')
			dotall:           re_attr_bool(*n.element(), 'ds')
			unicode:          re_attr_bool(*n.element(), 'uni')
			literal:          re_attr_bool(*n.element(), 'lit')
			longest_match:    re_attr_bool(*n.element(), 'lng')
			max_match_bytes:  re_attr_int(*n.element(), 'mmb')
		}
		return re_attr_str(*n.element(), 'pattern'), f
	}
	note_operand_fault('re', 're-', re_regex_expected, n)
	return none
}

// ── compile-time error mapping ────────────────────────────────────────
//
// re2_compile_checked surfaces an err whose message starts CXER3200
// (unsupported PCRE feature) or CXER3201 (syntax error). Map onto the
// spec §6 value nodes.
fn re_compile_err(msg string) cx.Node {
	if msg.starts_with('CXER3200') {
		return mk_err('cx-err:CXER3200', 'E_RE_FEATURE_UNSUPPORTED: ${msg}')
	}
	return mk_err('cx-err:CXER3201', 'E_RE_PATTERN_INVALID: ${msg}')
}

// ── match element <-> spans ───────────────────────────────────────────

fn re_match_element(pattern string, f cx.Re2Flags, subject string, spans []cx.Re2Span) cx.Node {
	// one match: a short subject is walked from byte 0 as before (an ASCII
	// scan of the whole subject would cost more than the walk to this match);
	// a long one starts from its long-string index (re_cursor_at)
	mut cur := re_cursor_at(subject)
	return re_match_element_cur(pattern, f, subject, spans, mut cur)
}

// re_cursor_at answers the cursor one match's positions start from
// (cx-core-code#401): a subject of str_idx_min_len bytes or more reads the
// long-string index (stdlib_strings.v StrIndex, built once and kept by
// buffer): an ASCII one answers its byte offsets with no walk (any other is
// walked as before: the index steps an ill-formed byte as the decoder does,
// the cursor counts lead bytes, and the answers must not move) — so a caller stepping find / find-from
// through a long text does not walk it from byte 0 at every match (10,000
// find-from steps through 1 MB of ASCII: 181 G instructions, quadratic).
fn re_cursor_at(subject string) ReCpCursor {
	if subject.len < str_idx_min_len {
		return ReCpCursor{
			ascii: 2
		}
	}
	return ReCpCursor{
		ascii: if str_idx_of(subject).ascii { 1 } else { 2 }
	}
}

// ReCpCursor maps byte offsets of one subject to codepoint counts by walking
// from the last offset it answered, forward or back, so find-all's matches
// cost their distance apart, not their offset from the start (counting from
// byte 0 per match was quadratic in the subject: cx-private#1836,
// regex-redux). An ASCII subject answers the byte offset itself.
struct ReCpCursor {
mut:
	byte  i64
	cp    i64
	ascii int // 0 unknown, 1 ascii, 2 not
}

fn (mut c ReCpCursor) before(subject string, byte_off i64) i64 {
	if byte_off <= 0 {
		return 0
	}
	off := if byte_off > subject.len { i64(subject.len) } else { byte_off }
	if c.ascii == 0 {
		c.ascii = if ascii7(subject) { 1 } else { 2 }
	}
	if c.ascii == 1 {
		return off
	}
	mut i := c.byte
	mut n := c.cp
	for i < off {
		if subject[i] & 0xC0 != 0x80 {
			n++
		}
		i++
	}
	for i > off {
		i--
		if subject[i] & 0xC0 != 0x80 {
			n--
		}
	}
	c.byte = off
	c.cp = n
	return n
}

fn (mut c ReCpCursor) pos_start(subject string, byte_off i64) i64 {
	if byte_off < 0 {
		return -1
	}
	return c.before(subject, byte_off) + 1
}

fn (mut c ReCpCursor) pos_end(subject string, byte_off i64) i64 {
	if byte_off < 0 {
		return -1
	}
	return c.before(subject, byte_off)
}

fn re_match_element_cur(pattern string, f cx.Re2Flags, subject string, spans []cx.Re2Span, mut cur ReCpCursor) cx.Node {
	mut group_children := []cx.Node{cap: spans.len}
	for sp in spans {
		group_children << cx.mk_element(cx.Element{
			name:  'g'
			attrs: [
				cx.Attribute{
					name:  'start'
					value: cx.sv_of(cur.pos_start(subject, sp.start))
				},
				cx.Attribute{
					name:  'end'
					value: cx.sv_of(cur.pos_end(subject, sp.end))
				},
				// Groups carry the byte span too, because the module's own
				// span reconstruction (re_match_spans) slices the subject by
				// BYTES. Without these the codepoint positions would be fed
				// back in as byte offsets — the exact confusion #1177 exists
				// to end, reintroduced internally.
				cx.Attribute{
					name:  'start-bytes'
					value: cx.sv_of(sp.start)
				},
				cx.Attribute{
					name:  'end-bytes'
					value: cx.sv_of(sp.end)
				},
			]
		})
	}
	full := spans[0]
	el := cx.mk_element(cx.Element{
		name:  'match'
		attrs: [
			cx.Attribute{
				name:  'start'
				value: cx.sv_of(cur.pos_start(subject, full.start))
			},
			cx.Attribute{
				name:  'end'
				value: cx.sv_of(cur.pos_end(subject, full.end))
			},
			// The BYTE offsets stay available under their own names
			// (re.md §4.2): one word must not mean two things, and a byte
			// offset belongs to cx-stdlib/bytes' 0-based half-open space —
			// code.md §D4's sole declared exception — not to the value
			// surface.
			cx.Attribute{
				name:  'start-bytes'
				value: cx.sv_of(full.start)
			},
			cx.Attribute{
				name:  'end-bytes'
				value: cx.sv_of(full.end)
			},
			cx.Attribute{
				name:  'subject'
				value: cx.sv_of(subject)
			},
			cx.Attribute{
				name:  'pattern'
				value: cx.sv_of(pattern)
			},
			re_bool_attr('ci', f.case_insensitive),
			re_bool_attr('ml', f.multiline),
			re_bool_attr('ds', f.dotall),
			re_bool_attr('uni', f.unicode),
			re_bool_attr('lit', f.literal),
		]
		items: [cx.mk_element(cx.Element{
			name:  'groups'
			items: group_children
		})]
	})
	return re_with_longest(el, f)
}

// re_match_flags reads the flags carried on a [match …] element.
fn re_match_flags(el cx.Element) cx.Re2Flags {
	return cx.Re2Flags{
		case_insensitive: re_attr_bool(el, 'ci')
		multiline:        re_attr_bool(el, 'ml')
		dotall:           re_attr_bool(el, 'ds')
		unicode:          re_attr_bool(el, 'uni')
		literal:          re_attr_bool(el, 'lit')
		longest_match:    re_attr_bool(el, 'lng')
	}
}

// re_match_spans returns the per-group [start,end) spans of a [match …]
// element (index 0 = full match).
fn re_match_spans(el cx.Element) []cx.Re2Span {
	mut spans := []cx.Re2Span{}
	for it in el.items {
		if it.is_element() && it.element_head().name == 'groups' {
			it_el := it.element()
			for g in it_el.items {
				if g.is_element() && g.element_head().name == 'g' {
					// BYTE span — this feeds subject slicing, which is a byte
					// operation. `start` / `end` are now 1-based CODEPOINT
					// positions for callers (#1177) and must not be used here.
					spans << cx.Re2Span{
						start: re_attr_int(*g.element(), 'start-bytes')
						end:   re_attr_int(*g.element(), 'end-bytes')
					}
				}
			}
		}
	}
	return spans
}

// re_group_text returns the subject slice for group `i`, or none when the
// index is out of range or the group is unset.
fn re_group_text(el cx.Element, i int) ?string {
	return re_group_text_spans(re_attr_str(el, 'subject'), re_match_spans(el), i)
}

// re_group_view answers the text `[$re:group M I]` answers (§4.3) read in the
// subject the match was made over, not copied out of it — no NUL follows it,
// so only a reader of its bytes and length takes it (a replace written in place
// over the group: exec_fstr_reverse, strings.md §3.6, cx-examples#249). None
// for anything else the native answers: M not a match, I not an int, a group
// the pattern lacks, a group that took no part, an empty text; and in the link
// kit, where the re slot answers the call.
fn re_group_view(m cx.Node, iv cx.Node) ?string {
	$if cx_kit ? {
		return none
	}
	if !m.is_element() || m.element_head().name != 'match' || !iv.is_scalar_node()
		|| iv.scalar_kind() != .int_type {
		return none
	}
	el := m.element()
	i := iv.int_value()
	spans := re_match_spans(*el)
	if i < 0 || i >= i64(spans.len) {
		return none
	}
	sp := spans[int(i)]
	subject := re_attr_str(*el, 'subject')
	if sp.start < 0 || sp.end <= sp.start || sp.end > subject.len {
		return none
	}
	return unsafe { tos(subject.str + int(sp.start), int(sp.end - sp.start)) }
}

// re_group_text_spans is re_group_text over pre-extracted (subject,
// spans) — the replace hot path's shape (#1080).
fn re_group_text_spans(subject string, spans []cx.Re2Span, i int) ?string {
	if i < 0 || i >= spans.len {
		return none
	}
	sp := spans[i]
	if sp.start < 0 || sp.end < 0 {
		return none
	}
	if sp.start > subject.len || sp.end > subject.len {
		return none
	}
	return subject[int(sp.start)..int(sp.end)]
}

// ── find-all iteration (zero-width codepoint advance, spec §4.2/§5) ─────
//
// ReScan reads a subject's matches one at a time over one borrowed handle
// (cx-core-data#68's cursor: span buffers reused, a match that ended at `pos`
// makes the next try anchored there first). replace and find-all-text take
// each match as it is found and keep none of them (re.md §7, the matches are
// not all held at once — cx-examples#249: regex-redux's replace over a 50 MB
// text held its 830,000 span sets beside two copies of every segment, 344 MB
// peak). `err` is the max-match-bytes refusal that ended the scan.
struct ReScan {
	subject   string
	max_bytes i64
mut:
	cur        cx.Re2Cursor
	pos        int
	contiguous bool
	err        ?cx.Node
}

fn re_scan(cur cx.Re2Cursor, f cx.Re2Flags, subject string, from int) ReScan {
	return ReScan{
		subject:   subject
		max_bytes: f.max_match_bytes
		cur:       cur
		pos:       if from < 0 { 0 } else { from }
	}
}

// next answers the next match's spans, or none at the end (or on a
// max-match-bytes overrun, which sets err).
fn (mut sc ReScan) next() ?[]cx.Re2Span {
	if sc.pos > sc.subject.len {
		return none
	}
	spans := sc.cur.next(sc.subject, sc.pos, sc.contiguous)
	if spans.len == 0 {
		sc.pos = sc.subject.len + 1
		return none
	}
	full := spans[0]
	if sc.max_bytes > 0 && (full.end - full.start) > sc.max_bytes {
		sc.err = mk_err('cx-err:CXER3203',
			'E_RE_MATCH_BYTES_EXCEEDED: match of ${full.end - full.start} bytes exceeds budget ${sc.max_bytes}')
		sc.pos = sc.subject.len + 1
		return none
	}
	if full.end == full.start {
		// Zero-width match — advance one codepoint to guarantee
		// forward progress (spec §4.2 / §5).
		sc.pos = int(full.start) + cx.re2_utf8_advance(sc.subject, int(full.start))
		sc.contiguous = false
	} else {
		sc.pos = int(full.end)
		sc.contiguous = true
	}
	return spans
}

// re_collect_matches answers the list of per-match span sets, from byte
// `from` (find-from); on a max-match-bytes overrun, an err node via the
// (ok=false, err) channel. The verbs that answer every match (find-all,
// replace-fn's spans) collect; replace and find-all-text scan (ReScan).
fn re_collect_matches(pattern string, f cx.Re2Flags, subject string, from int) ([]([]cx.Re2Span), ?cx.Node) {
	mut out := [][]cx.Re2Span{}
	// #1080: ONE compile (or cache hit) per collect call; the loop below
	// runs over the borrowed handle — never a compile per match.
	mut ce := cx.re2_cache_acquire(pattern, f) or {
		return out, re_compile_err(err.msg())
	}
	defer { cx.re2_cache_release(mut ce) }
	mut sc := re_scan(cx.re2_cursor(ce.handle), f, subject, from)
	for {
		spans := sc.next() or { break }
		out << spans
	}
	if e := sc.err {
		return out, e
	}
	return out, none
}

// ── replace template substitution (spec §4.4 token table) ─────────────
//
// $0 = full match; $1.. = numbered group; ${name} = named group; $$ =
// literal $. The Perl/JS $& alias is NOT supported (spec §4.4) — a bare
// `$&` is emitted verbatim ($ then &).
fn re_apply_template(template string, el cx.Element, named map[string]int) string {
	return re_apply_template_spans(template, re_attr_str(el, 'subject'), re_match_spans(el),
		named)
}

// re_apply_template_spans is the span-direct applier (#1080): replace's
// per-match hot path — no transient [match …] element (which copies the
// whole subject into an attribute and is re-parsed per group reference).
fn re_apply_template_spans(template string, subject string, spans []cx.Re2Span, named map[string]int) string {
	mut out := []u8{cap: template.len}
	mut i := i64(0)
	for i < template.len {
		c := template[i]
		if c != `$` {
			out << c
			i++
			continue
		}
		// c == '$'
		if i + 1 >= template.len {
			out << c
			i++
			continue
		}
		nxt := template[i + 1]
		if nxt == `$` {
			out << `$`
			i += 2
			continue
		}
		if nxt == `{` {
			// ${name}
			mut j := i + 2
			for j < template.len && template[j] != `}` {
				j++
			}
			if j < template.len {
				name := template[i + 2..j]
				// `${N}` (all digits) is group N, like `$N`, so `${1}0` is group
				// 1 then a literal 0; any other `${name}` is the named group
				// (re.md §4.4; GAPS-1, cx-private#1813 §18). A reference the
				// pattern has no group for was refused before matching
				// (re_template_refusal); here an unset group is ''.
				idx := if re_all_digits(name) { name.int() } else { named[name] or { -1 } }
				if t := re_group_text_spans(subject, spans, idx) {
					out << t.bytes()
				}
				i = j + 1
				continue
			}
			// no closing brace — emit literally
			out << c
			i++
			continue
		}
		if nxt >= `0` && nxt <= `9` {
			// $N — greedily consume digits (spec uses $1.., $0)
			mut j := i + 1
			for j < template.len && template[j] >= `0` && template[j] <= `9` {
				j++
			}
			num := template[i + 1..j].int()
			if t := re_group_text_spans(subject, spans, num) {
				out << t.bytes()
			}
			i = j
			continue
		}
		// $ followed by anything else ($& etc.) — emit the $ verbatim.
		out << c
		i++
	}
	return out.bytestr()
}

// re_all_digits reports whether `s` is one or more ASCII digits.
fn re_all_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for c in s {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

// re_template_refusal refuses a replace template that references a group
// the pattern does not have — `$N` / `${N}` past the pattern's group count,
// or a `${name}` it has no group of that name for — with CXER3202
// E_RE_GROUP_NOT_FOUND, as re:group / re:group-named refuse the same
// reference (re.md §4.3, §4.4). It is decided on the template and the
// pattern alone, before matching, so the answer does not depend on whether
// the subject happens to match. Such a reference was silently replaced by
// '' (GAPS-1, cx-private#1813 §18).
fn re_template_refusal(template string, ngroups int, named map[string]int) ?cx.Node {
	mut i := 0
	for i < template.len {
		if template[i] != `$` || i + 1 >= template.len {
			i++
			continue
		}
		nxt := template[i + 1]
		if nxt == `$` {
			i += 2
			continue
		}
		if nxt == `{` {
			mut j := i + 2
			for j < template.len && template[j] != `}` {
				j++
			}
			if j >= template.len {
				// no closing brace — emitted literally by the applier
				i++
				continue
			}
			name := template[i + 2..j]
			if re_all_digits(name) {
				if name.int() > ngroups || name.len > 9 {
					return mk_err('cx-err:CXER3202', 'E_RE_GROUP_NOT_FOUND: the replace template references \${${name}}, group ${name} — the pattern has groups 0..${ngroups}')
				}
			} else if name !in named {
				return mk_err('cx-err:CXER3202', 'E_RE_GROUP_NOT_FOUND: the replace template references \${${name}} — the pattern has no group named "${name}"')
			}
			i = j + 1
			continue
		}
		if nxt >= `0` && nxt <= `9` {
			mut j := i + 1
			for j < template.len && template[j] >= `0` && template[j] <= `9` {
				j++
			}
			digits := template[i + 1..j]
			if digits.int() > ngroups || digits.len > 9 {
				return mk_err('cx-err:CXER3202', 'E_RE_GROUP_NOT_FOUND: the replace template references \$${digits}, group ${digits} — the pattern has groups 0..${ngroups} (write \${N} to follow a group with a digit)')
			}
			i = j
			continue
		}
		i++
	}
	return none
}

// re_named_map recovers the name→index mapping for a pattern. Every
// resolve is a shim-cache hit after the first (#1080) — the old shape
// paid a full RE2 compile per name on top of the group-names compile.
// ReNamedGroup is a named capture group with its group index, sortable by a
// plain comparator.
struct ReNamedGroup {
	name string
	idx  int
}

fn re_named_group_by_idx(a &ReNamedGroup, b &ReNamedGroup) int {
	return a.idx - b.idx
}

fn re_named_map(pattern string, f cx.Re2Flags) map[string]int {
	mut m := map[string]int{}
	names := cx.re2_group_names(pattern, f) or { return m }
	for name in names {
		idx := cx.re2_named_index(pattern, f, name) or { continue }
		m[name] = idx
	}
	return m
}

// ── dispatch ───────────────────────────────────────────────────────────

fn re_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		// ── §4.1 compilation ────────────────────────────────────────
		're-compile' {
			pattern := re_arg_str(args[0]) or { return none }
			f := cx.Re2Flags{
				unicode: true
			}
			cx.re2_validate(pattern, f) or { return re_compile_err(err.msg()) }
			return re_compiled_element(pattern, f)
		}
		're-compile-with-flags' {
			pattern := re_arg_str(args[0]) or { return none }
			// only a `{…}` map is read (re_read_flags), so only a `{…}` map is checked
			if args[1].is_map_node() {
				if e := opts_refuse_unknown_map_only('[\$re:compile-with-flags]', 'cx-err:CXER0100',
					args[1], re_flag_keys)
				{
					return e
				}
			}
			f := re_read_flags(args[1])
			cx.re2_validate(pattern, f) or { return re_compile_err(err.msg()) }
			return re_compiled_element(pattern, f)
		}

		// ── §4.2 matching ───────────────────────────────────────────
		're-matches' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			r := cx.re2_full_match_flags(pattern, f, s) or { return re_compile_err(err.msg()) }
			return re_bool(r)
		}
		're-find' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			return re_find_impl(pattern, f, s, 0)
		}
		're-find-from' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			from := re_arg_int(args[2]) or { return none }
			// §4.2 (RULED: #1177): `$from` is a 1-based codepoint position, the
			// space a match's start= names (cx-core-code#401); the engine takes
			// a byte offset. Below 1 reads as 1, as strings:find-from's does.
			at := re_from_byte(s, if from < 1 { i64(0) } else { from - 1 })
			if at < 0 {
				return re_miss()
			}
			return re_find_impl(pattern, f, s, at)
		}
		're-find-all', 're-find-iter' {
			// find-iter yields lazily; mem-bounded conformance materializes
			// to the same span set, so both share the eager collector.
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			matches, errn := re_collect_matches(pattern, f, s, 0)
			if e := errn {
				return e
			}
			mut items := []cx.Node{cap: matches.len}
			mut cur := ReCpCursor{}
			for spans in matches {
				items << re_match_element_cur(pattern, f, s, spans, mut cur)
			}
			return re_seq(items)
		}
		're-find-all-text' {
			// §4.2 find-all-text (GAPS-1, cx-private#1813 §8): the whole-match
			// texts of find-all's matches, in order — Python's `re.findall`
			// without groups — so the common case pays no comprehension over
			// `[$re:group $m 0]`. Same collector, same zero-width advance.
			// Each match's text is taken as the match is found (ReScan); the
			// span sets are never all held (cx-examples#249: reverse-complement
			// cut a 125 MB text into 2,080,000 lines of 60 beside their spans).
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			mut ce := cx.re2_cache_acquire(pattern, f) or { return re_compile_err(err.msg()) }
			defer { cx.re2_cache_release(mut ce) }
			mut sc := re_scan(cx.re2_cursor(ce.handle), f, s, 0)
			mut items := []cx.Node{}
			for {
				spans := sc.next() or { break }
				items << re_str(re_group_text_spans(s, spans, 0) or { '' })
			}
			if e := sc.err {
				return e
			}
			return re_seq(items)
		}

		// ── §4.3 groups ─────────────────────────────────────────────
		're-group' {
			el := re_match_arg(args[0]) or { return none }
			i := re_arg_int(args[1]) or { return none }
			// gap-139 (cx-private#1809, RULED: GAPS-1): a group the pattern has
			// that took no part in the match answers '', as re:groups-all does —
			// one rule for both; only a group the pattern lacks refuses.
			ngroups := re_match_spans(el).len
			if i < 0 || i >= i64(ngroups) {
				return mk_err('cx-err:CXER3202', 'E_RE_GROUP_NOT_FOUND: group ${i} — the pattern has groups 0..${ngroups - 1}')
			}
			t := re_group_text(el, int(i)) or { '' }
			return re_str(t)
		}
		're-group-named' {
			el := re_match_arg(args[0]) or { return none }
			gname := re_arg_str(args[1]) or { return none }
			f := re_match_flags(el)
			pattern := re_attr_str(el, 'pattern')
			named := re_named_map(pattern, f)
			idx := named[gname] or {
				return mk_err('cx-err:CXER3202', 'E_RE_GROUP_NOT_FOUND: name "${gname}"')
			}
			// gap-139: a named group that took no part in the match answers ''.
			t := re_group_text(el, idx) or { '' }
			return re_str(t)
		}
		're-groups-all' {
			el := re_match_arg(args[0]) or { return none }
			spans := re_match_spans(el)
			mut items := []cx.Node{cap: spans.len}
			for i in 0 .. spans.len {
				if t := re_group_text(el, i) {
					items << re_str(t)
				} else {
					items << re_str('')
				}
			}
			return re_seq(items)
		}
		're-groups-map' {
			el := re_match_arg(args[0]) or { return none }
			f := re_match_flags(el)
			pattern := re_attr_str(el, 'pattern')
			named := re_named_map(pattern, f)
			// group order through a plain comparator over (name, index) pairs,
			// not a closure over the map (#1374: V closures do not run under
			// wasm32).
			mut groups := []ReNamedGroup{cap: named.len}
			for k, idx in named {
				groups << ReNamedGroup{
					name: k
					idx:  idx
				}
			}
			groups.sort_with_compare(re_named_group_by_idx)
			mut entries := []cx.MapEntry{}
			for g in groups {
				k := g.name
				idx := g.idx
				val := re_group_text(el, idx) or { '' }
				entries << cx.mk_entry(k, re_str(val))
			}
			return cx.mk_map(entries)
		}

		// ── §4.4 replace ────────────────────────────────────────────
		're-replace' {
			return re_replace_impl(args, false)
		}
		're-replace-first' {
			return re_replace_impl(args, true)
		}
		// replace-fn is composed in pure CX (the bundle body maps the
		// callable over find-all then splices) — re-replace-splice does the
		// byte-offset splice with the precomputed per-match replacements.
		're-replace-splice' {
			return re_replace_splice(args)
		}
		're-match-spans' {
			// Helper for replace-fn: the per-match full-match [start,end)
			// spans of (re, s) as a sequence of [span start end] elements,
			// so the CX splice aligns 1:1 with find-all's match order.
			// It runs first in replace-fn's body, so its refusal of a
			// non-regex names the verb the writer wrote — re:replace-fn —
			// never this helper (cx-private#1813 §20).
			pattern, f := re_unpack_compiled(args[0]) or {
				clear_operand_fault()
				return mk_err('cx-err:CXER0100', 're:replace-fn: argument 1 expects ${re_regex_expected}, got ${operand_kind_label(args[0])} — operand-kind fault (E_ARG)')
			}
			s := re_arg_str(args[1]) or { return none }
			matches, errn := re_collect_matches(pattern, f, s, 0)
			if e := errn {
				return e
			}
			mut items := []cx.Node{cap: matches.len}
			for spans in matches {
				full := spans[0]
				items << cx.mk_element(cx.Element{
					name:  'span'
					attrs: [
						cx.Attribute{
							name:  'start'
							value: cx.sv_of(full.start)
						},
						cx.Attribute{
							name:  'end'
							value: cx.sv_of(full.end)
						},
					]
				})
			}
			return re_seq(items)
		}

		// ── §4.5 split ──────────────────────────────────────────────
		're-split' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			return re_split_impl(pattern, f, s, -1)
		}
		're-split-limit' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			s := re_arg_str(args[1]) or { return none }
			max := re_arg_int(args[2]) or { return none }
			return re_split_impl(pattern, f, s, int(max))
		}

		// ── §4.6 inspection ─────────────────────────────────────────
		're-group-count' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			n := cx.re2_num_groups(pattern, f) or { return re_compile_err(err.msg()) }
			return re_int(i64(n))
		}
		're-group-names' {
			pattern, f := re_unpack_compiled(args[0]) or { return none }
			names := cx.re2_group_names(pattern, f) or { return re_compile_err(err.msg()) }
			mut items := []cx.Node{cap: names.len}
			for nm in names {
				items << re_str(nm)
			}
			return re_seq(items)
		}
		're-pattern-text' {
			pattern, _ := re_unpack_compiled(args[0]) or { return none }
			return re_str(pattern)
		}
		're-pattern-flags' {
			_, f := re_unpack_compiled(args[0]) or { return none }
			entries := [
				cx.mk_entry('case-insensitive', re_bool(f.case_insensitive)),
				cx.mk_entry('multiline', re_bool(f.multiline)),
				cx.mk_entry('dotall', re_bool(f.dotall)),
				cx.mk_entry('unicode', re_bool(f.unicode)),
				cx.mk_entry('literal', re_bool(f.literal)),
				cx.mk_entry('longest-match', re_bool(f.longest_match)),
				cx.mk_entry('max-match-bytes', re_int(f.max_match_bytes)),
			]
			return cx.mk_map(entries)
		}
		're-escape' {
			s := re_arg_str(args[0]) or { return none }
			return re_str(cx.re2_escape(s))
		}

		// ── generic map accessor (shared with other stdlib modules) ──
		// `map-get` is referenced by the re + ft conformance fixtures but
		// is not a language-core builtin; it has no core name clash. Reached
		// here only when otherwise unresolved (the stdlib chain runs after
		// the core builtin set). See SPEC-FINDINGS §H.
		'map-get' {
			// exactly map:get's two arguments (map.md §3): a third is no
			// default — the walker refuses it, and so does this arm
			// (cx-core-code#388)
			if args.len != 2 {
				return none
			}
			m := args[0]
			key := re_arg_str(args[1]) or { return none }
			return m.map_get(key)
		}
		else {
			return none
		}
	}
}

// re_match_arg resolves a [match …] element argument; a miss (absence)
// and other shapes yield none.
// re_match_arg reads the `[match …]` operand of the §4.3 group verbs.
//
// #1543: a bare `return none` here made the R-A8 operand-fault terminal
// (stdlib_operand_fault.v) see a plain NAME miss, so `[$re:group [$re:find
// RX s] 0]` on a miss answered `E_NO_CALLABLE: no callable "re-group"` — the
// wrong subject (the callable, which is fine, instead of the argument, which
// is not) under a flattened name the writer never wrote and grep cannot
// find. §4.1 answers `[match …]` OR absence on a miss (GAPS-1, gap-256); an
// unguarded read hands the
// absence straight here: the expected-kind phrase names the test to make
// first, since that is the next step the writer needs.
fn re_match_arg(n cx.Node) ?cx.Element {
	if n.is_element() && n.element_head().name == 'match' {
		return *n.element()
	}
	note_operand_fault('re', 're-', 'a [match] element (a miss answers absence: test [\$present \$m] before reading a group)',
		n)
	return none
}

// re_from_byte answers the byte offset of 0-based codepoint `k` of `s`
// (k == the codepoint count answers s.len, the end), or -1 past the end
// (cx-core-code#401). A long subject reads the long-string index
// (stdlib_strings.v StrIndex: built once, kept by buffer, an ASCII text needs
// no walk), so a caller stepping find-from through a text pays no walk from
// byte 0 a call; a short one is walked as strings:find-from walks it.
fn re_from_byte(s string, k i64) int {
	if k > s.len {
		return -1
	}
	if s.len >= str_idx_min_len {
		ix := str_idx_of(s)
		if k > ix.nrunes {
			return -1
		}
		return ix.byte_of(int(k))
	}
	mut b := 0
	mut n := i64(0)
	for n < k && b < s.len {
		b += str_step_len(s, b)
		n++
	}
	if n < k {
		return -1
	}
	return b
}

// re_find_impl runs `find` / `find-from`: first match at or after byte
// `from`. Honours max-match-bytes (spec §4.1/§7).
fn re_find_impl(pattern string, f cx.Re2Flags, s string, from int) cx.Node {
	mut start := from
	if start < 0 {
		start = 0
	}
	spans := cx.re2_match_at(pattern, f, s, start) or { return re_compile_err(err.msg()) }
	if spans.len == 0 {
		return re_miss()
	}
	full := spans[0]
	if f.max_match_bytes > 0 && (full.end - full.start) > f.max_match_bytes {
		return mk_err('cx-err:CXER3203',
			'E_RE_MATCH_BYTES_EXCEEDED: match of ${full.end - full.start} bytes exceeds budget ${f.max_match_bytes}')
	}
	return re_match_element(pattern, f, s, spans)
}

// re_join_find_all_text answers [$strings:join [$re:find-all-text RX S] SEP]
// with find-all-text written in place (eval_call; cx-examples#249): the text
// of each match is written into the answer as the match is found, SEP
// between, so neither a member nor the sequence is made. The answer is the
// join's over find-all-text's sequence of strings (strings.md §3.5, re.md
// §4.2): the matches' texts in order, '' for an empty match, SEP between
// every two. none = not answered here, nothing read: anything other than a
// compiled pattern with no max-match-bytes, a plain string subject and a plain
// string separator, or a pattern that does not compile (the call's own path
// answers those, with its own refusals). A case verb that asked for the
// join's buffer (env.join_want) reads it as str_join_stream's.
// ReJoinFindAllText is re_join_find_all_text's shape: the join over
// re:find-all-text written in place (cx-examples#249).
type ReJoinFindAllText = fn (rx cx.Node, sv cx.Node, sepv cx.Node, pre string, suf string, mut env MatchEnv) ?cx.Node

// g_re_join_find_all_text is that join in the link kit, set by the re slot's
// installer (code_slot_re); nil when the slot is not linked. eval_call reads
// the join from the core evaluator, which every executable links, so in the
// kit it goes through this hook and RE2 links only with the re slot — a
// program with no re call and no closure that validates links none
// (cx-private#2008).
__global g_re_join_find_all_text = ReJoinFindAllText(unsafe { nil })

// re_join_find_all_text_linked reports whether the fused join can answer:
// always outside the link kit; in it, only when the re slot is linked.
fn re_join_find_all_text_linked() bool {
	$if cx_kit ? {
		return !isnil(g_re_join_find_all_text)
	} $else {
		return true
	}
}

// re_join_find_all_text_call is the fused join: direct outside the link kit;
// in it, through g_re_join_find_all_text (none when the slot is not linked).
// `pre` and `suf` are written before and after the joined text in the same
// buffer (a $concat over the join in place, strings.md §3.5; '' otherwise).
fn re_join_find_all_text_call(rx cx.Node, sv cx.Node, sepv cx.Node, pre string, suf string, mut env MatchEnv) ?cx.Node {
	$if cx_kit ? {
		if isnil(g_re_join_find_all_text) {
			env.join_fresh = unsafe { nil }
			return none
		}
		return g_re_join_find_all_text(rx, sv, sepv, pre, suf, mut env)
	} $else {
		return re_join_find_all_text(rx, sv, sepv, pre, suf, mut env)
	}
}

fn re_join_find_all_text(rx cx.Node, sv cx.Node, sepv cx.Node, pre string, suf string, mut env MatchEnv) ?cx.Node {
	env.join_fresh = unsafe { nil }
	// the join's buffer is its own only with no text around it
	want := env.join_want && pre.len == 0 && suf.len == 0
	if !rx.is_element() || rx.element_head().name != 'regex' {
		return none
	}
	for v in [sv, sepv] {
		if !v.is_scalar_node() || v.scalar_kind() == .bytes_type || !v.scalar_value().is_string() {
			return none
		}
	}
	pattern, f := re_unpack_compiled(rx) or { return none }
	if f.max_match_bytes > 0 {
		return none
	}
	s := scalar_text(sv, sv.scalar_value())
	sep := sepv.scalar_value().string_value()
	w := re_line_cut_width(pattern, f)
	if w > 0 && !isnil(env.own) && voidptr(s.str) == env.own.buf {
		// the subject is a let's new text no one reads after this join
		// (exec_let_own): the answer is written in its buffer, of the size
		// the let recorded
		cap := env.own.cap
		env.own = unsafe { nil }
		if total := re_join_line_cut_own(s, sep, w, pre, suf, cap) {
			if want {
				env.join_fresh = voidptr(s.str)
			}
			return cx.mk_string(unsafe { tos(s.str, total) })
		}
	}
	if w > 0 {
		if cut := re_join_line_cut(s, sep, w, pre, suf) {
			if cut.len == 0 {
				return cx.mk_string('')
			}
			if want {
				env.join_fresh = cut.data
			}
			return cx.mk_string(unsafe { tos(&u8(cut.data), cut.len - 1) })
		}
	}
	mut ce := cx.re2_cache_acquire(pattern, f) or { return none }
	defer { cx.re2_cache_release(mut ce) }
	mut sc := re_scan(cx.re2_cursor(ce.handle), f, s, 0)
	mut b := []u8{cap: pre.len + s.len + suf.len + 1}
	if pre.len > 0 {
		unsafe { b.push_many(pre.str, pre.len) }
	}
	mut i := 0
	for {
		spans := sc.next() or { break }
		if i > 0 && sep.len > 0 {
			unsafe { b.push_many(sep.str, sep.len) }
		}
		full := spans[0]
		if full.start >= 0 && full.end > full.start {
			unsafe { b.push_many(s.str + int(full.start), int(full.end - full.start)) }
		}
		i++
	}
	if suf.len > 0 {
		unsafe { b.push_many(suf.str, suf.len) }
	}
	if b.len == 0 {
		return cx.mk_string('')
	}
	b << u8(0)
	if want {
		env.join_fresh = b.data
	}
	return cx.mk_string(unsafe { tos(&u8(b.data), b.len - 1) })
}

// re_line_cut_width answers N when `pattern` is `.{1,N}` (1 ≤ N ≤ 1000, RE2's
// largest repeat) and `.` stops at a newline — not dotall, not literal (re.md
// §4.1; case-insensitive, multiline, longest-match and unicode do not change
// what `.` matches): each match is then the next run of up to N codepoints
// within one line. 0 for any other pattern.
fn re_line_cut_width(pattern string, f cx.Re2Flags) int {
	if f.dotall || f.literal || pattern.len < 6 || pattern.len > 9 || !pattern.starts_with('.{1,')
		|| pattern[pattern.len - 1] != `}` || pattern[4] == `0` {
		return 0
	}
	mut n := 0
	for c in pattern[4..pattern.len - 1] {
		if !c.is_digit() {
			return 0
		}
		n = n * 10 + int(c - `0`)
	}
	return if n >= 1 && n <= 1000 { n } else { 0 }
}

// re_join_line_cut_own is re_join_line_cut written in the subject's own
// buffer of `cap` bytes (exec_let_own: a let's new text no one reads after
// the join), when the subject is one line of ASCII and the answer and its
// terminator fit: the runs are moved toward the buffer's end, the last first,
// `sep` before each but the first, then `pre` is written at its start — every
// run lands at or past where it was read, so nothing is written over a run
// not yet moved. Answers the answer's length; none (nothing written) for an
// empty subject, a newline or a byte of 0x80 or more in it, or an answer that
// does not fit.
fn re_join_line_cut_own(s string, sep string, n int, pre string, suf string, cap int) ?int {
	if s.len == 0 || n < 1 {
		return none
	}
	if !isnil(unsafe { C.memchr(s.str, `\n`, usize(s.len)) }) {
		return none
	}
	mut k := 0
	for k + 8 <= s.len {
		if unsafe { *(&u64(s.str + k)) } & u64(0x8080808080808080) != 0 {
			return none
		}
		k += 8
	}
	for k < s.len {
		if unsafe { s.str[k] } >= 0x80 {
			return none
		}
		k++
	}
	pieces := i64((s.len + n - 1) / n)
	total := i64(pre.len) + i64(s.len) + (pieces - 1) * i64(sep.len) + i64(suf.len)
	if total + 1 > i64(cap) || total > i64(max_i32) {
		return none
	}
	t := int(total)
	unsafe {
		mut p := &u8(s.str)
		p[t] = 0
		if suf.len > 0 {
			vmemcpy(p + t - suf.len, suf.str, suf.len)
		}
		for q := int(pieces) - 1; q >= 0; q-- {
			src := q * n
			m := if s.len - src < n { s.len - src } else { n }
			d := pre.len + q * (n + sep.len)
			vmemmove(p + d, p + src, m)
			if q > 0 && sep.len > 0 {
				vmemcpy(p + d - sep.len, sep.str, sep.len)
			}
		}
		if pre.len > 0 {
			vmemcpy(p, pre.str, pre.len)
		}
	}
	return t
}

// re_join_line_cut is the join over find-all-text of `.{1,n}` (re_line_cut_width)
// over an ASCII subject, where a codepoint is a byte: each line's runs of up
// to n bytes, `sep` between every two, in one buffer of the joined text's
// length and its terminator (empty when there is no match) — the first pass
// reads the subject's lines and the length, the second writes. none when the
// subject holds a byte of 0x80 or more (RE2 reads a codepoint, or no match,
// there); the scan answers it.
//
// `pre` and `suf` are written before and after the joined text in that buffer.
fn re_join_line_cut(s string, sep string, n int, pre string, suf string) ?[]u8 {
	mut pieces := i64(0)
	mut letters := i64(0)
	mut i := 0
	for i < s.len {
		p := unsafe { &u8(C.memchr(s.str + i, `\n`, usize(s.len - i))) }
		e := if isnil(p) { s.len } else { int(u64(p) - u64(s.str)) }
		// the line [i, e) holds ASCII only: eight bytes at a time
		mut k := i
		for k + 8 <= e {
			if unsafe { *(&u64(s.str + k)) } & u64(0x8080808080808080) != 0 {
				return none
			}
			k += 8
		}
		for k < e {
			if unsafe { s.str[k] } >= 0x80 {
				return none
			}
			k++
		}
		if e > i {
			pieces += i64((e - i + n - 1) / n)
			letters += i64(e - i)
		}
		i = e + 1
	}
	if pieces == 0 && pre.len + suf.len == 0 {
		return []u8{}
	}
	seps := if pieces > 0 { (pieces - 1) * i64(sep.len) } else { i64(0) }
	total := i64(pre.len) + letters + seps + i64(suf.len)
	mut b := []u8{cap: int(total + 1)}
	if pre.len > 0 {
		unsafe { b.push_many(pre.str, pre.len) }
	}
	i = 0
	mut first := true
	for i < s.len {
		p := unsafe { &u8(C.memchr(s.str + i, `\n`, usize(s.len - i))) }
		e := if isnil(p) { s.len } else { int(u64(p) - u64(s.str)) }
		for k := i; k < e; k += n {
			if !first && sep.len > 0 {
				unsafe { b.push_many(sep.str, sep.len) }
			}
			first = false
			m := if e - k < n { e - k } else { n }
			unsafe { b.push_many(s.str + k, m) }
		}
		i = e + 1
	}
	if suf.len > 0 {
		unsafe { b.push_many(suf.str, suf.len) }
	}
	b << u8(0)
	return b
}

// re_replace_impl backs replace / replace-first: per-match template
// substitution as each match is found (ReScan), the text between matches
// copied once, straight from the subject into the answer's one buffer
// (cx-examples#249: the collected span sets, two copies of every segment and
// a final copy of the answer peaked at 344 MB for regex-redux's first replace
// over a 50 MB text). The answers are as before: a compile refusal, then a
// max-match-bytes overrun anywhere in the subject (replace-first scans on for
// it, as the collected form did), then a template refusal (§4.4).
// ReOut is the text a replace writes: a block of its own, written from the front.
struct ReOut {
mut:
	buf   &u8 = unsafe { nil }
	cap   int
	len   int
	probe int // the subject's bytes read at which the text's rate is checked once; 0: not again
}

// re_out_probe_min is the least subject a replace checks its rate early for: a smaller one moves
// to a larger block at its first byte past the subject, as before.
const re_out_probe_min = 4 * 1024 * 1024

// CX_RE_OUT_PROBE=0: no early check (the A/B arm) — a growing text moves when it is full.
const re_out_probe_off = os.getenv('CX_RE_OUT_PROBE') == '0'

// g_re_out_bytes counts the bytes of the blocks replaces took for the texts they wrote (a test's).
__global g_re_out_bytes = u64(0)

// g_re_out_moved counts the bytes a text moving to a larger block copied into it (a test's).
__global g_re_out_moved = u64(0)

// re_out_new answers a text to write with room for CAP bytes (and a NUL).
//
// A subject of re_out_probe_min or more starts its text in a block of 1/32 of it and takes the
// block for the whole text when its first 64th is read (ReOut.put, o.probe): the text's block is
// sized from its rate, and what is resident at that move is the small block and the large one —
// not a block of the subject's length beside the one it moves to
// (https://github.com/cx-home/cx-private/issues/2052).
fn re_out_new(cap int) ReOut {
	probe := if cap >= re_out_probe_min && !re_out_probe_off { cap / 64 } else { 0 }
	first := if probe > 0 { cap / 32 + 64 } else { cap }
	g_re_out_bytes += u64(first) + 1
	return ReOut{
		buf:   str_buf_unfilled(first + 1)
		cap:   first
		probe: probe
	}
}

// put writes the N bytes at P. READ is how much of the subject's TOTAL bytes the text holds the
// answer for once they are written. A text that has no room for them moves to a block sized from
// what it has written over what it has read, applied to what is left to read — never more than
// twice its size (what a list's doubling took), never less than the subject's rest
// (https://github.com/cx-home/cx-private/issues/2052: regex-redux's one substitution that grows
// its 50 MB sequence doubled the answer's list to 100 MB at the first byte past the subject's
// length and copied it again to drop the unused half — 287 MB marked at that step, 192-199 MB at
// the others).
//
// A large subject's text checks its rate once, when the first 64th of the subject is read
// (o.probe): it moves then from its first block (1/32 of the subject, re_out_new) to the block
// that rate asks for the whole subject, copying that 64th's answer — not, at its first byte past
// a block of the subject's length, the ~90 % it had written into it
// (https://github.com/cx-home/cx-private/issues/2052: regex-redux in5m's growing step copied
// 48 MB there, both blocks resident at the run's peak). A text whose rate changes later moves
// again as below.
@[unsafe]
fn (mut o ReOut) put(p &u8, n int, read int, total int) {
	if n <= 0 {
		return
	}
	if o.probe > 0 && read >= o.probe {
		o.probe = 0
		written := i64(o.len) + i64(n)
		if read > 0 {
			mut est := written * i64(total) / i64(read)
			est += est / 32 + 64
			if est > i64(o.cap) && est <= i64(max_i32) - 2 {
				nb := str_buf_unfilled(int(est) + 1)
				g_re_out_bytes += u64(est) + 1
				g_re_out_moved += u64(o.len)
				unsafe { vmemcpy(nb, o.buf, o.len) }
				o.buf = nb
				o.cap = int(est)
			}
		}
	}
	if o.len + n > o.cap {
		written := i64(o.len) + i64(n)
		left := i64(total) - i64(read)
		mut est := written + left
		if read > 0 {
			est = written + left * written / i64(read)
		}
		est += est / 32 + 64
		twice := i64(o.cap) * 2
		if est > twice && twice >= written + left {
			est = twice
		}
		if est > i64(max_i32) - 2 {
			est = i64(max_i32) - 2
		}
		nb := str_buf_unfilled(int(est) + 1)
		g_re_out_bytes += u64(est) + 1
		g_re_out_moved += u64(o.len)
		unsafe { vmemcpy(nb, o.buf, o.len) }
		o.buf = nb
		o.cap = int(est)
	}
	unsafe { vmemcpy(o.buf + o.len, p, n) }
	o.len += n
}

fn re_replace_impl(args []cx.Node, first_only bool) ?cx.Node {
	pattern, f := re_unpack_compiled(args[0]) or { return none }
	s := re_arg_str(args[1]) or { return none }
	template := re_arg_str(args[2]) or { return none }
	mut ce := cx.re2_cache_acquire(pattern, f) or { return re_compile_err(err.msg()) }
	defer { cx.re2_cache_release(mut ce) }
	// The name→index map is only consulted for ${name} template tokens —
	// skip the group-names round-trip entirely for the common name-free
	// template (#1080).
	named := if template.contains(r'${') {
		re_named_map(pattern, f)
	} else {
		map[string]int{}
	}
	plain := !template.contains('$')
	mut refusal := ?cx.Node(none)
	if !plain {
		ngroups := cx.re2_num_groups(pattern, f) or { return re_compile_err(err.msg()) }
		refusal = re_template_refusal(template, ngroups, named)
	}
	mut sc := re_scan(cx.re2_cursor(ce.handle), f, s, 0)
	mut out := re_out_new(s.len)
	mut cursor := 0
	mut done := refusal != none
	for {
		if done && f.max_match_bytes <= 0 {
			break
		}
		spans := sc.next() or { break }
		if done {
			continue
		}
		full := spans[0]
		st := int(full.start)
		if st > cursor {
			unsafe { out.put(s.str + cursor, st - cursor, st, s.len) }
		}
		// Span-direct template substitution — no transient [match …]
		// element per match (#1080).
		if plain {
			unsafe { out.put(template.str, template.len, int(full.end), s.len) }
		} else {
			t := re_apply_template_spans(template, s, spans, named)
			unsafe { out.put(t.str, t.len, int(full.end), s.len) }
		}
		cursor = int(full.end)
		done = first_only
	}
	if e := sc.err {
		return e
	}
	if e := refusal {
		return e
	}
	if cursor < s.len {
		unsafe { out.put(s.str + cursor, s.len - cursor, s.len, s.len) }
	}
	n := out.len
	if out.cap - n > n / 8 + 64 {
		// a buffer much larger than its text is not kept for it
		g_re_out_bytes += u64(n) + 1
		return re_str(unsafe { tos(out.buf, n) }.clone())
	}
	unsafe {
		out.buf[n] = 0
		return re_str(tos(out.buf, n))
	}
}

// re_replace_splice backs replace-fn: given (subject, spans-seq,
// replacements-seq), splices the original subject by byte offset,
// substituting each match span with the aligned replacement string.
fn re_replace_splice(args []cx.Node) ?cx.Node {
	s := re_arg_str(args[0]) or { return none }
	mut spans := []cx.Re2Span{}
	for it in re_items(args[1]) {
		if it.is_element() && it.element_head().name == 'span' {
			spans << cx.Re2Span{
				start: re_attr_int(*it.element(), 'start')
				end:   re_attr_int(*it.element(), 'end')
			}
		}
	}
	mut repls := []string{}
	for it in re_items(args[2]) {
		repls << re_arg_str(it) or { '' }
	}
	mut out := []u8{cap: s.len}
	mut cursor := 0
	for i, sp in spans {
		st := int(sp.start)
		en := int(sp.end)
		if st > cursor {
			out << s[cursor..st].bytes()
		}
		if i < repls.len {
			out << repls[i].bytes()
		}
		cursor = en
	}
	if cursor < s.len {
		out << s[cursor..].bytes()
	}
	return re_str(out.bytestr())
}

// re_split_impl backs split / split-limit. `max < 0` = unlimited;
// split-limit yields at most max+1 segments (spec §4.5). Empty (zero-
// width) separator matches are skipped for splitting so `\s+`-style splits
// behave intuitively; the remainder after the limit is kept intact.
fn re_split_impl(pattern string, f cx.Re2Flags, s string, max int) cx.Node {
	matches, errn := re_collect_matches(pattern, f, s, 0)
	if e := errn {
		return e
	}
	mut parts := []cx.Node{}
	mut cursor := 0
	mut taken := 0
	for spans in matches {
		full := spans[0]
		st := int(full.start)
		en := int(full.end)
		if en == st {
			// zero-width separator — does not split (spec §4.5 intent).
			continue
		}
		if max >= 0 && taken >= max {
			break
		}
		parts << re_str(s[cursor..st])
		cursor = en
		taken++
	}
	parts << re_str(s[cursor..])
	return re_seq(parts)
}

// ── #1177: byte offsets → 1-based codepoint positions ───────────────────
//
// RE2 reports BYTE offsets, 0-based half-open. `re.md` §4.2 (RULED:
// 1177-a) says a match position is a 1-based CODEPOINT position in the
// same space as cx-stdlib/strings, `[$substring]`, `[$nth]` and code.md
// §D4 — so a match position can be handed straight to a string
// operation, which is the whole point of the ruling.
//
// Before this, that composition was silently wrong for any subject
// carrying a multi-byte character before the match:
//
//   'héllo-WORLD'  re start=7  -> slice gives 'WORLD'   (passes BY LUCK:
//                                 byte 7 == codepoint 7 here)
//   'héllö-WORLD'  re start=8  -> slice gives 'ORLD'    (wrong)
//
// One multi-byte character is a VACUOUS test; it takes two to
// discriminate, which is why the ruling names that fixture explicitly.
//
// start: 1-based       = codepoints before the start byte, plus one.
// end:   INCLUSIVE     = codepoints before the (exclusive) end byte,
//                        which is already the inclusive 1-based end.
fn re_cp_before(subject string, byte_off i64) i64 {
	if byte_off <= 0 {
		return 0
	}
	mut n := i64(0)
	mut i := i64(0)
	for i < byte_off && i < subject.len {
		// Count only UTF-8 lead bytes: a continuation byte is 10xxxxxx.
		if subject[i] & 0xC0 != 0x80 {
			n++
		}
		i++
	}
	return n
}

// re_pos_start maps a byte start offset to its 1-based codepoint
// position. An UNSET group keeps its `-1` marker: that is not a position
// at all — it records that the group did not participate — so it is
// outside the sentinel retirement, which the ruling scopes to the `find`
// family and `[$position]`.
fn re_pos_start(subject string, byte_off i64) i64 {
	if byte_off < 0 {
		return -1
	}
	return re_cp_before(subject, byte_off) + 1
}

// re_pos_end maps a byte end offset (exclusive) to the INCLUSIVE 1-based
// codepoint end.
fn re_pos_end(subject string, byte_off i64) i64 {
	if byte_off < 0 {
		return -1
	}
	return re_cp_before(subject, byte_off)
}
