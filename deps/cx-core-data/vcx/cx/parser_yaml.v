module cx

import strconv
import math

// ── YAML → CX / AST Parser ───────────────────────────────────────────────────
//
// THE CX YAML SUBSET (RULED: TF-2, #1111 —
// `ledger/rulings_2026_08_30_text_format_surface.md`; the normative statement
// lives in `conversions.md` §5.1). Before this the reader was a private
// dialect that never refused: anchors and merge keys corrupted structure,
// block scalars silently lost their content, multi-document streams merged
// into one map, and `country: no` was `false` — the Norway problem, shipped
// (audit F10).
//
// **Dialect: YAML 1.2 core schema.** `true`/`false` (with the core schema's
// case variants) are the only booleans; `yes`/`no`/`on`/`off` in ANY case are
// plain strings. That kills the Norway problem in both directions.
//
// **In the subset:** plain and quoted scalars, block and flow maps and
// sequences, comments (whole-line and inline), block scalars (`|`, `>`) with
// all three chomping modes and explicit indentation indicators,
// multi-document `---` streams, anchors and aliases within the alias size
// guard (cx-examples#319, YAML-1 = (a)), and the lossless `$tag` / `!!cx:T` /
// `!!binary` envelope (`conversions.md` §0.2).
//
// **Refused, loudly — nothing outside the subset parses silently:**
//   unsupported : aliases past the size guard, merge keys (`<<:`),
//                 explicit-key syntax (`? `), non-CX tags, `%` directives,
//                 and `.inf`/`.nan` (CX floats are finite-only)
//   malformed   : unterminated flow collections and quotes, tab indentation,
//                 indentation matching no open collection, a mapping-body
//                 line that is not a mapping entry, and trailing content no
//                 collection can hold
// Both classes ride `cx-err:CXER0100` with the class NAMED in the message —
// the #1100 malformed-vs-unsupported rule, which tracks whose fault it is —
// and a `line:column`, so a caller multiplexing formats can dispatch without
// parsing prose (audit F13).

// yaml_error is the ONE refusal shape for this reader. `line` and `col` are
// 0-based; the message reports them 1-based.
fn yaml_error(line int, col int, class string, what string) IError {
	return error('cx-err:CXER0100 PARSE_ERROR: YAML — ${line + 1}:${col + 1}: ${class}: ${what}')
}

fn yaml_malformed(line int, col int, what string) IError {
	return yaml_error(line, col, 'malformed', what)
}

fn yaml_unsupported(line int, col int, what string) IError {
	return yaml_error(line, col, 'unsupported', what)
}

// yaml_empty_key refuses a mapping entry whose key is an empty or null node:
// valid YAML (an empty node is null under the core schema) with no CX map key,
// as a collection key has none (cxdm.md §2.6; cx-private#1881 §1).
fn yaml_empty_key(line int, col int) IError {
	return yaml_unsupported(line, col, 'an empty or null mapping key — YAML reads it as null, and a CX map key cannot be null (cxdm.md §2.6)')
}

// yaml_key_is_null reports a key token that is a null node: empty, or tagged
// `!!null` with no text after the tag.
fn yaml_key_is_null(tok string) bool {
	if tok.len == 0 {
		return true
	}
	if name, rest := yaml_split_tag(tok) {
		return rest.len == 0 && name == 'null'
	}
	return false
}

struct YReader {
mut:
	lines []string
	pos   int
	limit int    // one past the last line of THIS document (multi-doc streams)
	g     YGuard // #1106: shared nesting guard across the block/flow/tag lanes
}

// YGuard is the #1106 nesting guard (audit F3): ONE counter shared by every
// recursion lane in this parser — block (parse_block), flow (flow_value),
// and tagged-scalar (yaml_parse_scalar_str ↔ yaml_parse_tagged) — bounded by
// the same ruled limits.md §2 constant the cx text parser enforces
// (max_recursion_depth). Exceeding the bound is a refusal like any other
// since TF-2 gave this reader a real error channel; before that it unwound
// with placeholders and a flag. A ~100k-deep flow string was a SIGSEGV.
struct YGuard {
mut:
	depth int
	// cx-examples#319 (YAML-1 = (a)): the document's anchors (YAML 1.2 §3.2.2.2,
	// §6.9.2, §7.1) and the nodes its aliases have expanded so far
	anchors  map[string]YAnchor
	expanded u64
}

// YAnchor is one anchored node: its value and its node count (capped).
struct YAnchor {
	v JV
	n u64
}

// yaml_alias_expansion_limit is the size guard conversions.md §5.0 makes
// mandatory with aliases (an alias repeats its node, so a few lines of aliases
// to aliases are YAML's billion-laughs bomb): the nodes a document's aliases
// may expand to in all, counted at each alias. Past it the document is
// declined as unsupported.
const yaml_alias_expansion_limit = u64(1000000)

// yaml_jv_nodes counts a value's nodes, stopping once past `cap`.
fn yaml_jv_nodes(v JV, cap u64) u64 {
	mut n := u64(1)
	match v {
		[]JV {
			for x in v {
				if n > cap {
					return n
				}
				n += yaml_jv_nodes(x, cap - n)
			}
		}
		map[string]JV {
			for _, x in v {
				if n > cap {
					return n
				}
				n += yaml_jv_nodes(x, cap - n)
			}
		}
		else {}
	}
	return n
}

// anchor records `&name`'s node; a later anchor of the same name replaces it
// for the aliases after it (YAML 1.2 §7.1).
fn (mut g YGuard) anchor(name string, v JV) {
	g.anchors[name] = YAnchor{
		v: v
		n: yaml_jv_nodes(v, yaml_alias_expansion_limit + 1)
	}
}

// alias answers the node `*name` repeats: the last node anchored `&name`
// before it. An alias with no anchor before it is malformed (YAML 1.2 §7.1);
// past the size guard the document is declined.
fn (mut g YGuard) alias(name string, line int, col int) !JV {
	a := g.anchors[name] or {
		return yaml_malformed(line, col, 'the alias `*${name}` names no anchor before it — YAML 1.2 §7.1')
	}
	g.expanded += a.n
	if g.expanded > yaml_alias_expansion_limit {
		return yaml_unsupported(line, col, 'the aliases expand past ${yaml_alias_expansion_limit} nodes — the size guard against alias amplification (conversions.md §5.0)')
	}
	return a.v
}

// yaml_anchor_name_end answers where an anchor or alias name starting at
// `from` ends: a name is any non-space characters but the flow indicators
// (YAML 1.2 §6.9.2 ns-anchor-char — `:` and `*` among them).
fn yaml_anchor_name_end(t string, from int) int {
	mut i := from
	for i < t.len && t[i] !in [` `, `\t`, `,`, `[`, `]`, `{`, `}`] {
		i++
	}
	return i
}

// yaml_take_anchor splits a leading `&name` off a token: the name and the
// rest of the token.
fn yaml_take_anchor(t string) ?(string, string) {
	if t.len < 2 || t[0] != `&` {
		return none
	}
	e := yaml_anchor_name_end(t, 1)
	if e == 1 {
		return none
	}
	return t[1..e], t[e..].trim_left(' \t')
}

// yaml_strip_anchor takes the anchor out of a node's properties in either
// order (`&a !!str x`, `!!str &a x`), keeping the tag: the name and the token
// without it.
fn yaml_strip_anchor(t string) ?(string, string) {
	if name, rest := yaml_take_anchor(t) {
		return name, rest
	}
	if t.len > 0 && t[0] == `!` {
		mut i := 0
		for i < t.len && t[i] != ` ` && t[i] != `\t` {
			i++
		}
		if name, rest := yaml_take_anchor(t[i..].trim_left(' \t')) {
			if rest.len == 0 {
				return name, t[..i]
			}
			return name, t[..i] + ' ' + rest
		}
	}
	return none
}

// yaml_alias_name answers the name of a token that opens with an alias.
fn yaml_alias_name(t string) ?string {
	if t.len < 2 || t[0] != `*` {
		return none
	}
	e := yaml_anchor_name_end(t, 1)
	if e == 1 {
		return none
	}
	return t[1..e]
}

// yaml_alias_key answers the map key an alias in key position stands for: an
// aliased scalar's text. A collection has no CX map key; null is an empty key.
fn yaml_alias_key(v JV, line int, col int) !string {
	match v {
		string { return v }
		i64 { return v.str() }
		f64 { return v.str() }
		bool { return if v { 'true' } else { 'false' } }
		JVTyped { return v.text }
		JVNull { return yaml_empty_key(line, col) }
		else {
			return yaml_unsupported(line, col, 'an alias to a collection as a mapping key has no CX map key — map keys are scalars')
		}
	}
}

fn (mut g YGuard) enter() bool {
	g.depth++
	return g.depth <= max_recursion_depth
}

fn (mut g YGuard) exit() {
	g.depth--
}

// yaml_indent is a line's INDENTATION: its leading spaces. A tab is never
// indentation (YAML 1.2 §6.1); after the spaces it is separation white space
// (§6.2), which line_text judges (cx-private#1872 §7).
fn yaml_indent(line string) int {
	mut n := 0
	for n < line.len && line[n] == ` ` { n++ }
	return n
}

// yaml_is_seq_entry reports a block sequence entry: `-` alone or followed by
// white space — a space or a tab (cx-private#1872 §7: `-\t-1`).
fn yaml_is_seq_entry(t string) bool {
	return t == '-' || t.starts_with('- ') || t.starts_with('-\t')
}

// yaml_opens_block_node reports content that opens a block collection entry —
// a sequence entry, an explicit key, or an implicit `key:` — which white
// space holding a tab may not precede (YAML 1.2 §6.1, §8.2.1).
fn yaml_opens_block_node(t string) bool {
	if yaml_is_seq_entry(t) || t == '?' || t.starts_with('? ') || t.starts_with('?\t') {
		return true
	}
	_, _, is_entry := yaml_split_key(t)
	return is_entry
}

// yaml_has_tab_indent reports whether a line's indentation contains a TAB.
// YAML 1.2 §6.1 forbids tabs in indentation; accepting them silently means
// the same document nests differently in two readers.
fn yaml_has_tab_indent(line string) bool {
	for i := 0; i < line.len; i++ {
		if line[i] == `\t` { return true }
		if line[i] != ` ` { return false }
	}
	return false
}

fn yaml_is_blank(line string) bool {
	t := line.trim_space()
	return t.len == 0 || t.starts_with('#')
}

// yaml_strip_comment removes a trailing `#` comment from a PLAIN line.
// Quote-aware, and it honors YAML's rule that a comment's `#` must be at the
// start of the line or preceded by whitespace — so `http://x/#frag` and
// `a#b` keep their `#`, while `port: 80 # the http port` does not. Block
// scalar CONTENT never comes through here (its reader consumes raw lines).
fn yaml_strip_comment(t string) string {
	mut i := 0
	for i < t.len {
		c := t[i]
		if c == `'` || c == `"` {
			q := c
			i++
			for i < t.len {
				if q == `"` && t[i] == `\\` {
					i += 2
					continue
				}
				if t[i] == q {
					if q == `'` && i + 1 < t.len && t[i + 1] == `'` {
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		if c == `#` && (i == 0 || t[i - 1] == ` ` || t[i - 1] == `\t`) {
			return t[..i].trim_space()
		}
		i++
	}
	return t
}

// yaml_split_key splits a trimmed line into a mapping key token and the
// remainder after the `:` separator. Quote-aware: a leading single/double
// quote is scanned to its closing quote first, so a quoted scalar containing
// `: ` (e.g. `'a: b'`) is NOT mistaken for a mapping entry, and a quoted key
// (`"items": 1` — the shape our own CX→YAML emitter produces) splits at the
// real separator. ok=false means the line is not a `key: value` / `key:`
// mapping entry.
fn yaml_split_key(t string) (string, string, bool) {
	if t.len == 0 {
		return '', '', false
	}
	if t[0] == `'` || t[0] == `"` {
		q := t[0]
		mut i := 1
		for i < t.len {
			if q == `"` && t[i] == `\\` {
				i += 2
				continue
			}
			if t[i] == q {
				if q == `'` && i + 1 < t.len && t[i + 1] == `'` {
					i += 2 // '' — escaped single quote inside a single-quoted key
					continue
				}
				break
			}
			i++
		}
		if i >= t.len {
			return '', '', false // unterminated quote — treat as scalar
		}
		// white space may sit between a quoted key and its `:` (YAML 1.2 §7.4,
		// cx-private#1872 §3: `"top1" : x`)
		rest := t[i + 1..].trim_left(' \t')
		if rest == ':' {
			return t[..i + 1], '', true
		}
		if rest.len >= 2 && rest[0] == `:` && (rest[1] == ` ` || rest[1] == `\t`) {
			return t[..i + 1], rest[2..].trim_space(), true
		}
		return '', '', false
	}
	// the mapping-value indicator is `:` followed by white space — a space OR
	// a tab (YAML 1.2 §6.2 separation; cx-private#1872 §7: `foo:\t bar`)
	if idx := yaml_value_indicator(t) {
		return t[..idx].trim_space(), t[idx + 2..].trim_space(), true
	}
	if t.ends_with(':') {
		return t[..t.len - 1].trim_space(), '', true
	}
	return '', '', false
}

// yaml_value_indicator answers the index of the first `:` followed by a space
// or a tab in a plain line, outside any flow brackets.
fn yaml_value_indicator(t string) ?int {
	mut depth := 0
	for i := 0; i + 1 < t.len; i++ {
		c := t[i]
		if c == `[` || c == `{` {
			depth++
		} else if (c == `]` || c == `}`) && depth > 0 {
			depth--
		} else if c == `:` && depth == 0 && (t[i + 1] == ` ` || t[i + 1] == `\t`) {
			return i
		}
	}
	return none
}

// yaml_key_text resolves a key token to its map-key text: quoted keys
// unquote (with escape processing), bare keys stay verbatim.
fn yaml_key_text(tok0 string, line int, col int) !string {
	mut tok := tok0
	// a core-schema tag on a key (`!!str a: b`): the key is the text
	if _, rest := yaml_split_tag(tok0) {
		tok = rest
	}
	if tok.len >= 2 && (tok[0] == `'` || tok[0] == `"`) {
		// throwaway guard: a QUOTED key token can never reach the flow or
		// tagged recursion lanes (both dispatch on the first byte), so this
		// call cannot recurse.
		mut g := YGuard{}
		v := yaml_parse_scalar_str(tok, line, col, mut g)!
		if v is string {
			return v
		}
	}
	return tok
}

// ── The subset boundary ──────────────────────────────────────────────────────

// yaml_check_indicator refuses the node properties TF-2 rules out — tags
// outside the core schema and merge keys (anchors and aliases are read since
// cx-examples#319, YAML-1 = (a); every reader strips them before this check). It runs on every scalar token, so it catches them wherever
// they appear: after a mapping key, on a sequence item, or as a flow member.
fn yaml_check_indicator(t string, line int, col int) ! {
	if t.len == 0 {
		return
	}
	match t[0] {
		`!` {
			// `!!cx:T` and `!!binary` are the subset's lossless envelope, and
			// the YAML 1.2 core schema's own tags (`!!str` `!!int` `!!float`
			// `!!bool` `!!null` `!!map` `!!seq`, verbatim or shorthand) and the
			// non-specific `!` are read (cx-private#1872 §2, ruling (a)); every
			// other tag (`!foo`, `!e!x`, a foreign verbatim tag) is refused
			// rather than carried verbatim, which is how a typed value used to
			// become text.
			if !yaml_is_cx_tag(t) && yaml_core_tag(t) == none {
				return yaml_unsupported(line, col, 'the tag `${t.all_before(' ')}` is outside the CX YAML subset — the core schema\'s tags, the non-specific `!`, `!!cx:<type>` and `!!binary` are read')
			}
		}
		else {}
	}
	if t == '<<' {
		return yaml_unsupported(line, col, 'merge keys (`<<:`) are outside the CX YAML subset — see conversions.md §5.1')
	}
}

// yaml_is_cx_tag reports whether a `!`-led token opens one of the two tags the
// lossless envelope defines.
fn yaml_is_cx_tag(t string) bool {
	if !t.starts_with('!!') {
		return false
	}
	mut i := 2
	for i < t.len && t[i] != ` ` && t[i] != `\t` { i++ }
	tag := t[2..i]
	if tag == 'binary' {
		return true
	}
	if !tag.starts_with('cx:') {
		return false
	}
	tname := tag[3..]
	match tname {
		'atom', 'decimal', 'bigint', 'date', 'datetime', 'time', 'duration', 'period' {
			return true
		}
		else {
			if _ := scalar_type_from_name(tname) {
				return true
			}
			return false
		}
	}
}

// yaml_core_tag answers the core-schema type a `!`-led token's tag names —
// `str` `int` `float` `bool` `null` `map` `seq` for `!!T` or the verbatim
// `!<tag:yaml.org,2002:T>`, and `!` for the non-specific tag — or none.
fn yaml_core_tag(t string) ?string {
	mut i := 0
	for i < t.len && t[i] != ` ` && t[i] != `\t` { i++ }
	tag := t[..i]
	if tag == '!' {
		return '!'
	}
	mut name := ''
	if tag.starts_with('!!') {
		name = tag[2..]
	} else if tag.starts_with('!<tag:yaml.org,2002:') && tag.ends_with('>') {
		name = tag['!<tag:yaml.org,2002:'.len..tag.len - 1]
	} else {
		return none
	}
	if name in ['str', 'int', 'float', 'bool', 'null', 'map', 'seq'] {
		return name
	}
	return none
}

// yaml_split_tag splits a leading core tag off a value token: the tag's type
// and the rest of the token ('' when the tag stands alone and the node follows
// on the next lines).
fn yaml_split_tag(t string) ?(string, string) {
	if t.len == 0 || t[0] != `!` {
		return none
	}
	name := yaml_core_tag(t) or { return none }
	mut i := 0
	for i < t.len && t[i] != ` ` && t[i] != `\t` { i++ }
	return name, t[i..].trim_space()
}

// yaml_apply_core_tag resolves a scalar's text under a core-schema tag: the
// tag names the type, so the text is not auto-typed (`!!str 1` is '1').
fn yaml_apply_core_tag(name string, raw string, line int, col int, mut g YGuard) !JV {
	if aname, arest := yaml_take_anchor(raw) {
		v := yaml_apply_core_tag(name, arest, line, col, mut g)!
		g.anchor(aname, v)
		return v
	}
	mut text := raw
	quoted := raw.len >= 2 && (raw[0] == `"` || raw[0] == `'`)
	if quoted {
		pv := yaml_parse_scalar_str(raw, line, col, mut g)!
		if pv is string {
			text = pv
		}
	}
	match name {
		'!', 'str' {
			return JV(text)
		}
		'int' {
			if iv := text.parse_int(10, 64) {
				return JV(iv)
			}
			if iv := yaml_radix_int(text) {
				return JV(iv)
			}
			if is_v34_decimal_int(text) {
				return JV(JVTyped{ typ: 'bigint', text: text.trim_string_left('+') })
			}
			return yaml_malformed(line, col, '`!!int ${raw}` — the text is not a core-schema integer')
		}
		'float' {
			if yaml_is_special_float(text) {
				return yaml_unsupported(line, col, '`${text}` — CX floats are finite-only (json.md §4.4), so YAML\'s .inf/.nan have no CX value')
			}
			if iv := text.parse_int(10, 64) {
				return JV(f64(iv))
			}
			if yaml_core_float_shape(text) {
				if fv := cx_atof64(text) {
					return JV(fv)
				}
			}
			return yaml_malformed(line, col, '`!!float ${raw}` — the text is not a core-schema float')
		}
		'bool' {
			if text in ['true', 'True', 'TRUE'] {
				return JV(true)
			}
			if text in ['false', 'False', 'FALSE'] {
				return JV(false)
			}
			return yaml_malformed(line, col, '`!!bool ${raw}` — the text is not a core-schema boolean')
		}
		'null' {
			if text in ['', '~', 'null', 'Null', 'NULL'] {
				return JV(JVNull{})
			}
			return yaml_malformed(line, col, '`!!null ${raw}` — the text is not a core-schema null')
		}
		else {
			// !!map / !!seq over a flow collection on the same line
			v := yaml_parse_scalar_str(raw, line, col, mut g)!
			return yaml_check_collection_tag(name, v, line, col)
		}
	}
}

// yaml_check_collection_tag holds a `!!map` / `!!seq` node to its kind.
fn yaml_check_collection_tag(name string, v JV, line int, col int) !JV {
	if name == 'map' && v !is map[string]JV {
		return yaml_malformed(line, col, '`!!map` tags a node that is not a mapping')
	}
	if name == 'seq' && v !is []JV {
		return yaml_malformed(line, col, '`!!seq` tags a node that is not a sequence')
	}
	return v
}

// yaml_is_special_float reports the core schema's non-finite float spellings.
// CX's value model is finite-only (`json.md` §4.4), so these are valid YAML
// this reader declines — the unsupported side of the #1100 split, and the
// same posture the JSON reader takes on an overflowing literal.
fn yaml_is_special_float(t string) bool {
	s := if t.len > 0 && (t[0] == `-` || t[0] == `+`) { t[1..] } else { t }
	return s in ['.inf', '.Inf', '.INF', '.nan', '.NaN', '.NAN']
}

fn yaml_parse_scalar_str(s string, line int, col int, mut g YGuard) !JV {
	if !g.enter() {
		return yaml_malformed(line, col, 'nesting exceeds limit (${max_recursion_depth})')
	}
	defer { g.exit() }
	t := s.trim_space()
	// an anchor names the node after it; an alias repeats an anchored node
	// (YAML 1.2 §3.2.2.2, §7.1; cx-examples#319)
	if name, rest := yaml_strip_anchor(t) {
		if rest.starts_with('*') {
			return yaml_malformed(line, col, 'an alias cannot carry an anchor (`&${name} ${rest}`) — YAML 1.2 §7.1')
		}
		v := yaml_parse_scalar_str(rest, line, col, mut g)!
		g.anchor(name, v)
		return v
	}
	if name := yaml_alias_name(t) {
		if t[1 + name.len..].trim_space().len > 0 {
			return yaml_malformed(line, col, 'an alias is a whole node — nothing may follow `*${name}` but a comment')
		}
		return g.alias(name, line, col)
	}
	yaml_check_indicator(t, line, col)!
	if t == 'null' || t == 'Null' || t == 'NULL' || t == '~' || t == '' {
		return JV(JVNull{})
	}
	// Empty flow containers: the CX → YAML emitter's own output for an empty
	// Array / Map, so import must close the round trip (#412).
	if t == '[]' { return JV([]JV{}) }
	if t == '{}' { return JV(map[string]JV{}) }
	// Non-empty flow collections (#440): `[1, 2]` / `{k: v}` parse to a real
	// Array / Map (nested, quote-aware). A malformed flow body is now a
	// REFUSAL, not a fall-through to a plain scalar (TF-2): `[` and `{` are
	// YAML indicator characters, so a plain scalar cannot start with one and
	// "it did not parse as flow" can only mean the flow is broken. This is
	// the fixture flip of yaml-022.
	if t[0] == `[` || t[0] == `{` {
		return yaml_parse_flow(t, line, col, mut g)
	}
	if t == 'true' || t == 'True' || t == 'TRUE'   { return JV(true) }
	if t == 'false' || t == 'False' || t == 'FALSE' { return JV(false) }
	// NOTE the absence of yes/no/on/off: YAML 1.2 core schema removed them and
	// TF-2 adopts that. `country: no` is the STRING 'no'.
	// double-quoted
	if t.len >= 2 && t[0] == `"` && t[t.len-1] == `"` {
		inner := t[1..t.len-1]
		return JV(yaml_dq_unescape(inner, line, col)!)
	}
	if t.len >= 2 && t[0] == `"` {
		return yaml_malformed(line, col, 'unterminated double-quoted scalar')
	}
	// single-quoted
	if t.len >= 2 && t[0] == `'` && t[t.len-1] == `'` {
		inner_s := t[1..t.len-1]
		return JV(inner_s.replace("''", "'"))
	}
	if t.len >= 1 && t[0] == `'` {
		return yaml_malformed(line, col, 'unterminated single-quoted scalar')
	}
	// tagged scalar — `!!cx:T payload` (conversions.md §0.2 native-tag
	// protocol, #444) and `!!binary payload` (bytes row, #458). Every other
	// tag was refused by yaml_check_indicator above.
	if name, rest := yaml_split_tag(t) {
		return yaml_apply_core_tag(name, rest, line, col, mut g)
	}
	if t.starts_with('!!') {
		return yaml_parse_tagged(t, line, col, mut g)
	}
	// A plain scalar never holds `: ` (YAML 1.2 §7.3.3: the mapping-value
	// indicator inside a plain scalar is refused — "mapping values are not
	// allowed in this context"). Reading `a: b: c` as the string 'b: c' was
	// a silent yes for a document every strict reader (GitHub's included)
	// refuses (cx-private#1704). Quoted scalars returned above; ` #` never
	// reaches here (yaml_strip_comment cut it as a comment).
	if t.contains(': ') || t.contains(':\t') {
		return yaml_malformed(line, col, 'a plain scalar cannot contain `: ` (YAML 1.2 §7.3.3) — quote the value (\'${t}\') or it reads as a nested mapping')
	}
	if yaml_is_special_float(t) {
		return yaml_unsupported(line, col, '`${t}` — CX floats are finite-only (json.md §4.4), so YAML\'s .inf/.nan have no CX value')
	}
	// try numeric
	if iv := t.parse_int(10, 64) { return JV(iv) }
	// core-schema hex / octal integers (`0x1A`, `0o755`)
	if iv := yaml_radix_int(t) { return JV(iv) }
	// over-i64 digit runs auto-promote to bigint (lexicon [L20]/D-H — the
	// same promotion the CX parser applies); reached only when parse_int
	// overflowed above
	if is_v34_decimal_int(t) {
		return JV(JVTyped{ typ: 'bigint', text: t.trim_string_left('+') })
	}
	// float — requires a digit (lexicon [L20b]: a digit-less `e`/`.` token is
	// text, and atof64 leniently returns 0.0 for those); on a failed parse
	// FALL THROUGH so datetimes with fractional seconds reach the date checks
	if (t.contains('.') || t.contains('e') || t.contains('E')) && yaml_core_float_shape(t) {
		if fv := cx_atof64(t) {
			// #1113 (audit F9), the same invariant one lane over: a literal
			// whose magnitude overflows f64 used to import as `+inf.0`, which
			// yaml_is_special_float already refuses in its SPELLED form.
			// Refusing `.inf` while admitting `1e400` would be the same value
			// arriving through two doors with two answers.
			if math.is_inf(fv, 0) || math.is_nan(fv) {
				return yaml_unsupported(line, col, '`${t}` is outside the finite float range — CX floats are finite-only (json.md §4.4)')
			}
			return JV(fv)
		}
	}
	// YAML-native date / datetime (conversions.md §5.1: "YAML date /
	// datetime → ScalarNode with date / datetime type")
	if is_datetime(t) { return JV(JVTyped{ typ: 'datetime', text: t }) }
	if is_date(t)     { return JV(JVTyped{ typ: 'date', text: t }) }
	// A plain `hh:mm:ss[.f]` stays a STRING (cx-private#1890, ruling (a)):
	// YAML 1.2's core schema has no time type and no YAML version reads one
	// (1.1 read it as a sexagesimal integer), so typing it would change other
	// tools' data silently. A cx time reaches YAML as `!!cx:time` (§0.2).
	// temporal spans (lexicon [L25]/[L26]) — §5.1 auto-typing; the CX→YAML
	// emitter writes them as plain scalars in default mode
	if tk := temporal_span_kind(t) {
		return JV(JVTyped{ typ: scalar_type_name_public(tk), text: t })
	}
	return JV(t)
}

// yaml_dq_unescape decodes a double-quoted scalar's escapes — every one YAML
// 1.2 §5.7 defines, and only those (cx-private#1872 §9: `\uXXXX`, `\xXX`,
// `\b`, `\/` and `\<TAB>` were kept as written, and an undefined `\.` or
// `\'` was accepted). A line break the folding left in `inner` is content.
fn yaml_dq_unescape(inner string, line int, col int) !string {
	mut result := []u8{}
	mut i := 0
	for i < inner.len {
		if inner[i] != `\\` {
			result << inner[i]
			i++
			continue
		}
		if i + 1 >= inner.len {
			return yaml_malformed(line, col, 'a double-quoted scalar ends inside an escape')
		}
		c := inner[i + 1]
		i += 2
		match c {
			`0` { result << u8(0) }
			`a` { result << u8(7) }
			`b` { result << u8(8) }
			`t`, `\t` { result << `\t` }
			`n` { result << `\n` }
			`v` { result << u8(11) }
			`f` { result << u8(12) }
			`r` { result << `\r` }
			`e` { result << u8(27) }
			` ` { result << ` ` }
			`"` { result << `"` }
			`/` { result << `/` }
			`\\` { result << `\\` }
			`N` { result << '\u0085'.bytes() }
			`_` { result << '\u00a0'.bytes() }
			`L` { result << '\u2028'.bytes() }
			`P` { result << '\u2029'.bytes() }
			`x`, `u`, `U` {
				n := match c {
					`x` { 2 }
					`u` { 4 }
					else { 8 }
				}
				if i + n > inner.len {
					return yaml_malformed(line, col, 'the escape `\\${c.ascii_str()}` needs ${n} hex digits')
				}
				hex := inner[i..i + n]
				cp := strconv.parse_uint(hex, 16, 32) or {
					return yaml_malformed(line, col, 'the escape `\\${c.ascii_str()}${hex}` is not hexadecimal')
				}
				if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
					return yaml_malformed(line, col, 'the escape `\\${c.ascii_str()}${hex}` names no Unicode scalar value')
				}
				result << utf32_to_str(u32(cp)).bytes()
				i += n
			}
			else {
				return yaml_malformed(line, col, 'the escape `\\${c.ascii_str()}` is not one YAML 1.2 §5.7 defines')
			}
		}
	}
	return result.bytestr()
}

// yaml_radix_int reads the core schema's `0x…` / `0o…` integer spellings.
fn yaml_radix_int(t string) ?i64 {
	mut s := t
	mut neg := false
	if s.len > 0 && (s[0] == `-` || s[0] == `+`) {
		neg = s[0] == `-`
		s = s[1..]
	}
	if s.len < 3 || s[0] != `0` {
		return none
	}
	base := match s[1] {
		`x`, `X` { 16 }
		`o`, `O` { 8 }
		else { 0 }
	}
	if base == 0 {
		return none
	}
	v := s[2..].parse_int(base, 64) or { return none }
	return if neg { -v } else { v }
}

// yaml_parse_tagged reads a `!!TAG payload` scalar. Recognized tags:
//   !!cx:atom / !!cx:decimal / !!cx:bigint / !!cx:date / !!cx:datetime /
//   !!cx:time / !!cx:duration / !!cx:period / !!cx:<sized-numeric>  (conversions.md §0.2)
//   !!binary                                            (bytes row)
// A quoted payload unquotes; the tag names the type, so the payload text is
// carried verbatim (no re-auto-typing). Unrecognized tags never reach here —
// yaml_check_indicator refuses them (TF-2), where they used to be carried
// through as literal text.
fn yaml_parse_tagged(t string, line int, col int, mut g YGuard) !JV {
	mut i := 2
	for i < t.len && t[i] != ` ` && t[i] != `\t` { i++ }
	tag := t[2..i]
	payload_raw := if i < t.len { t[i..].trim_space() } else { '' }
	// unquote a quoted payload (escape-processing via the scalar reader)
	mut payload := payload_raw
	if payload_raw.len >= 2 && (payload_raw[0] == `"` || payload_raw[0] == `'`) {
		pv := yaml_parse_scalar_str(payload_raw, line, col, mut g)!
		if pv is string {
			payload = pv
		}
	}
	return yaml_tagged_value(tag, payload, line, col)
}

// yaml_tagged_value types a lossless-envelope tag's payload text (`binary`
// or `cx:T`, the tag without its `!!`).
fn yaml_tagged_value(tag string, payload string, line int, col int) !JV {
	if tag == 'binary' {
		// base64 split across lines (a folded quoted scalar's spaces, a
		// literal block's line breaks) is one payload — YAML's binary type
		// ignores white space in it (Spec Example 2.23; cx-core-data#65 §2)
		b64 := payload.split_any(' \t\r\n').join('')
		if hex := base64_to_bytes_hex(b64) {
			return JV(JVTyped{ typ: 'bytes', text: hex })
		}
		return yaml_malformed(line, col, '`!!binary` payload is not valid base64')
	}
	tname := tag[3..] // yaml_is_cx_tag guaranteed the `cx:` prefix
	match tname {
		'atom' {
			name := payload.trim_string_left(':')
			// RULED: 1575-a: a malformed `!!cx:atom` payload refuses like a
			// malformed `!!binary` one — never an atom with no readable render.
			if why := atom_name_refusal(name) {
				return yaml_malformed(line, col, '`!!cx:atom` payload: ${why}')
			}
			return JV(JVTyped{ typ: 'atom', text: name })
		}
		'time' {
			if !is_time(payload) {
				return yaml_malformed(line, col, '`!!cx:time` payload `${payload}` is not a time of day hh:mm:ss[.f]')
			}
			return JV(JVTyped{ typ: 'time', text: payload })
		}
		else {
			return JV(JVTyped{ typ: tname, text: payload })
		}
	}
}

// ── Block scalars (`|`, `>`) — TF-2 ─────────────────────────────────────────
// New in TF-2. Before this a `msg: |` header imported as the STRING '|' and
// every content line was silently dropped — the single worst data loss in the
// codec, and block scalars are table stakes for the config-file class (k8s,
// compose, CI) this codec exists for.

// yaml_block_header parses a block-scalar header token into
// (style, chomping, explicit-indent). style is `|` (literal) or `>` (folded);
// chomping is `-` (strip), `+` (keep) or ` ` (clip, the default); an explicit
// indent of 0 means auto-detect. none = not a block-scalar header.
fn yaml_block_header(t string) ?(u8, u8, int) {
	if t.len == 0 || (t[0] != `|` && t[0] != `>`) {
		return none
	}
	style := t[0]
	mut chomp := u8(` `)
	mut ind := 0
	for i := 1; i < t.len; i++ {
		c := t[i]
		if c == `-` || c == `+` {
			if chomp != ` ` { return none }
			chomp = c
		} else if c >= `1` && c <= `9` {
			if ind != 0 { return none }
			ind = int(c - `0`)
		} else {
			return none
		}
	}
	return style, chomp, ind
}

// yaml_is_block_header reports whether a token opens a block scalar.
fn yaml_is_block_header(t string) bool {
	// `|` and `>` open a block scalar wherever they start a value — a plain
	// scalar cannot start with either — so a malformed header reaches
	// read_block_scalar and is refused there (cx-private#1872 §6)
	return t.len > 0 && (t[0] == `|` || t[0] == `>`) && !t.contains(' ')
}

// read_block_scalar consumes the content lines of a block scalar opened on the
// line at r.pos-1 (the header line is already consumed). `parent_indent` is
// the indentation of the node that owns the block; content must be indented
// further than that.
fn (mut r YReader) read_block_scalar(header string, parent_indent int) !JV {
	style, chomp, explicit := yaml_block_header(header) or {
		// `|` and `>` are indicators — a plain scalar cannot start with one —
		// so a header that does not parse is malformed, never the string it
		// spells (cx-private#1872 §6: `|0` and `|10` read as '|0', '|10')
		return yaml_malformed(r.pos, 0, 'malformed block-scalar header `${header}` — an indentation indicator is one digit 1–9 and a chomping indicator one of `-` `+`')
	}
	mut content_indent := if explicit > 0 { parent_indent + explicit } else { -1 }
	if content_indent < 0 {
		// auto-detect: the indentation of the first non-empty line; a leading
		// empty line may not be more indented than it (YAML 1.2 §8.1.1.1)
		mut most := 0
		for p := r.pos; p < r.limit; p++ {
			line := r.lines[p]
			if line.trim(' ').len == 0 {
				if line.len > most {
					most = line.len
				}
				continue
			}
			ind := yaml_indent(line)
			if ind <= parent_indent {
				break // an empty block scalar
			}
			if most > ind {
				return yaml_malformed(p, 0, 'a leading empty line of the block scalar is more indented than its first content line (YAML 1.2 §8.1.1.1)')
			}
			content_indent = ind
			break
		}
	}
	mut body := []string{}
	for r.pos < r.limit {
		line := r.lines[r.pos]
		sp := yaml_indent(line)
		if line.trim(' \t').len == 0 {
			// an empty line; spaces past the content indentation are content
			// in a block scalar (YAML 1.2 §8.1.1.1, spec example 8.8)
			if content_indent >= 0 && sp > content_indent && !line.contains('\t') {
				body << line[content_indent..]
			} else if line.contains('\t') && (content_indent < 0 || sp < content_indent) {
				return yaml_malformed(r.pos, sp, 'tab in indentation — YAML 1.2 §6.1 forbids tabs for indentation')
			} else if content_indent >= 0 && line.len > content_indent {
				body << line[content_indent..]
			} else {
				body << ''
			}
			r.pos++
			continue
		}
		if content_indent < 0 || sp < content_indent {
			if sp < line.len && line[sp] == `\t` && content_indent >= 0 && sp > parent_indent {
				return yaml_malformed(r.pos, sp, 'tab in indentation — YAML 1.2 §6.1 forbids tabs for indentation')
			}
			break
		}
		// a tab PAST the content indentation is content
		body << line[content_indent..]
		r.pos++
	}
	// trailing empty lines are the chomping question, not content
	mut end := body.len
	for end > 0 && body[end - 1].len == 0 { end-- }
	trailing := body.len - end
	content := body[..end]
	mut text := if style == `|` { content.join('\n') } else { yaml_fold(content) }
	match chomp {
		`-` {} // strip: no trailing break
		`+` {
			// keep: the content's own final break, then one per trailing empty
			// line (spec 8.6: empty content with one empty line is one break —
			// it gave two)
			if content.len > 0 {
				text += '\n'.repeat(1 + trailing)
			} else {
				text += '\n'.repeat(trailing)
			}
		}
		else {
			if content.len > 0 {
				text += '\n'
			}
		} // clip: exactly one
	}
	return JV(text)
}

// yaml_fold applies YAML 1.2 §8.1.3 line folding to a folded scalar's content
// lines (trailing empty lines already cut): a break between two non-empty
// lines that are not more-indented folds to a space, or — with empty lines
// between them — to one line feed per empty line; a break next to a
// more-indented line is kept, and so is each empty line beside it
// (cx-private#1872 §6: spec example 2.15 / 8.10–8.13 lost those breaks).
// Leading empty lines are line feeds.
fn yaml_fold(lines []string) string {
	mut out := ''
	mut i := 0
	for i < lines.len && lines[i].len == 0 {
		out += '\n'
		i++
	}
	if i >= lines.len {
		return out
	}
	out += lines[i]
	mut prev := lines[i]
	mut empties := 0
	for j := i + 1; j < lines.len; j++ {
		line := lines[j]
		if line.len == 0 {
			empties++
			continue
		}
		prev_more := prev[0] == ` ` || prev[0] == `\t`
		more := line[0] == ` ` || line[0] == `\t`
		if !prev_more && !more {
			out += if empties == 0 { ' ' } else { '\n'.repeat(empties) }
		} else {
			out += '\n'.repeat(empties + 1)
		}
		out += line
		prev = line
		empties = 0
	}
	return out
}

// ── Flow-style collections (#440) ─────────────────────────────────────────────
// A one-line recursive-descent reader for YAML flow syntax: `[a, b]` sequences
// and `{k: v}` mappings, nested to any depth, with single-/double-quoted
// members (commas, colons and brackets inside quotes are content, not
// structure). Plain flow scalars route through yaml_parse_scalar_str so typing
// matches the block parser. Since TF-2 a malformed flow REFUSES (unterminated,
// trailing garbage) instead of degrading to a plain scalar.

struct YFlowReader {
	s    string
	line int
	col  int
mut:
	pos int
}

fn yaml_parse_flow(t string, line int, col int, mut g YGuard) !JV {
	mut r := YFlowReader{ s: t, line: line, col: col, pos: 0 }
	v := r.flow_value(mut g)!
	r.skip_flow_ws()
	if r.pos < r.s.len {
		return yaml_malformed(line, col + r.pos, 'trailing content after the flow collection closed')
	}
	return v
}

fn (r YFlowReader) err(what string) IError {
	return yaml_malformed(r.line, r.col + r.pos, what)
}

fn (mut r YFlowReader) skip_flow_ws() {
	for r.pos < r.s.len && (r.s[r.pos] == ` ` || r.s[r.pos] == `\t`) { r.pos++ }
}

fn (r YFlowReader) peek() u8 {
	if r.pos < r.s.len { return r.s[r.pos] }
	return 0
}

fn (mut r YFlowReader) flow_value(mut g YGuard) !JV {
	if !g.enter() {
		return yaml_malformed(r.line, r.col, 'nesting exceeds limit (${max_recursion_depth})')
	}
	defer { g.exit() }
	r.skip_flow_ws()
	// an anchor names the flow node after it — on a single pair's key in a
	// flow sequence, the key (`[ &c c: d ]`; cx-examples#319)
	if r.peek() == `&` {
		e := yaml_anchor_name_end(r.s, r.pos + 1)
		if e > r.pos + 1 {
			name := r.s[r.pos + 1..e]
			r.pos = e
			v := r.flow_value(mut g)!
			g.anchor(name, v)
			return v
		}
	}
	if r.peek() == `!` {
		if v := r.tagged_flow_collection(mut g) {
			return v
		} else {
			if err.msg() != '' {
				return err
			}
		}
	}
	match r.peek() {
		`[` { return r.flow_seq(mut g) }
		`{` { return r.flow_map(mut g) }
		else { return r.flow_scalar(mut g) }
	}
}

// tagged_flow_collection reads a core tag before a nested flow collection
// (`{ k: !!seq [a, b] }`, `[ !!map {a: 1} ]`; the collection may open on a
// later line of the joined flow text — EHF6) and holds the collection to the
// tag, as parse_tagged_node does in block context (cx-private#1891). It
// answers an empty-message error, with r.pos unmoved, when the tag is not a
// core tag or no flow collection follows it: the member is then a tagged
// scalar, which flow_scalar reads.
fn (mut r YFlowReader) tagged_flow_collection(mut g YGuard) !JV {
	start := r.pos
	mut i := r.pos
	for i < r.s.len && r.s[i] !in [` `, `\t`, `,`, `[`, `]`, `{`, `}`] { i++ }
	tag := r.s[start..i]
	name := yaml_core_tag(tag) or { return error('') }
	mut j := i
	for j < r.s.len && r.s[j] in [` `, `\t`] { j++ }
	if j >= r.s.len || r.s[j] !in [`[`, `{`] {
		return error('')
	}
	r.pos = j
	v := if r.s[j] == `[` { r.flow_seq(mut g)! } else { r.flow_map(mut g)! }
	if name in ['map', 'seq'] {
		return yaml_check_collection_tag(name, v, r.line, r.col + start)
	}
	if name != '!' {
		return yaml_malformed(r.line, r.col + start, '`${tag}` tags a flow collection — a scalar tag on a collection')
	}
	return v
}

// flow_scalar scans a plain or quoted scalar member up to the next top-level
// `,` / `]` / `}` and types it via yaml_parse_scalar_str (quotes included in
// the token — the scalar reader unquotes).
fn (mut r YFlowReader) flow_scalar(mut g YGuard) !JV {
	start := r.pos
	tok := r.scan_flow_token()!
	if tok.len == 0 {
		return JV(JVNull{})
	}
	// a lone `-` is not a plain scalar: `-` followed by a flow indicator or
	// white space starts none (YAML 1.2 §7.3.3; cx-private#1872 §4: `[-]`)
	if tok == '-' {
		return yaml_malformed(r.line, r.col + start, '`-` is not a flow entry — a plain scalar cannot be a lone `-`')
	}
	// `#` is a comment only after white space; elsewhere it is an indicator
	// no plain scalar may start with (YAML 1.2 §7.3.3; cx-private#1881 §4:
	// `[ a, b, c,#invalid ]` read `'#invalid'` as an entry)
	if tok[0] == `#` {
		return yaml_malformed(r.line, r.col + start, 'a plain scalar cannot start with `#` — a comment needs white space before its `#`')
	}
	return yaml_parse_scalar_str(tok, r.line, r.col + start, mut g)
}

// scan_flow_token scans a plain or quoted member up to the next top-level `,`
// / `]` / `}`, or up to a `:` that is the mapping-value indicator (followed by
// white space or a flow indicator — `[ a : b ]` is a single-pair mapping).
fn (mut r YFlowReader) scan_flow_token() !string {
	start := r.pos
	// a quoted (JSON-like) token has ended and only separation has followed
	mut after_json_key := false
	for r.pos < r.s.len {
		c := r.s[r.pos]
		if c == `,` || c == `]` || c == `}` {
			break
		}
		if c == `:` && after_json_key {
			// `[ "foo" :bar ]` and `[ "foo":bar ]` are single pairs (§7.4.2, a
			// JSON-like key takes an adjacent value; cx-private#1883, 9MMW).
			// The same `:` on a later line is refused at the join (an implicit
			// key sits on one line).
			break
		}
		if c == `:` && r.pos > start
			&& (r.pos + 1 >= r.s.len || r.s[r.pos + 1] in [` `, `\t`, `,`, `]`, `}`]) {
			break
		}
		if c == `'` || c == `"` {
			pre := r.s[start..r.pos].trim_space()
			r.skip_quoted()!
			after_json_key = pre.len == 0
			continue
		}
		if c !in [` `, `\t`] {
			after_json_key = false
		}
		r.pos++
	}
	return r.s[start..r.pos].trim_space()
}

// skip_quoted advances past a quoted span starting at r.pos. Double quotes
// honor backslash escapes; single quotes honor `''` doubling.
fn (mut r YFlowReader) skip_quoted() ! {
	q := r.s[r.pos]
	open := r.pos
	r.pos++
	for r.pos < r.s.len {
		c := r.s[r.pos]
		if q == `"` && c == `\\` {
			r.pos += 2
			continue
		}
		if c == q {
			if q == `'` && r.pos + 1 < r.s.len && r.s[r.pos + 1] == `'` {
				r.pos += 2 // '' — escaped single quote
				continue
			}
			r.pos++
			return
		}
		r.pos++
	}
	return yaml_malformed(r.line, r.col + open, 'unterminated quoted scalar inside a flow collection')
}

fn (mut r YFlowReader) flow_seq(mut g YGuard) !JV {
	r.pos++ // '['
	mut arr := []JV{}
	r.skip_flow_ws()
	if r.peek() == `]` {
		r.pos++
		return JV(arr)
	}
	for {
		r.skip_flow_ws()
		// an empty entry is not YAML (cx-private#1872 §4: `[ , a]`, `[a, , ]`
		// read as null)
		if r.peek() == `,` {
			return r.err('an empty flow sequence entry — YAML 1.2 §7.4 has no empty entry between commas')
		}
		if r.peek() == `:` && (r.pos + 1 >= r.s.len || r.s[r.pos + 1] in [` `, `\t`, `,`, `]`]) {
			// `[ : x ]`: a single pair whose key is empty (cx-private#1881 §1)
			return yaml_empty_key(r.line, r.col + r.pos)
		}
		// `? key : value` — the explicit-key indicator makes the entry a
		// single pair, its key what follows the `?` (YAML 1.2 §7.4.1, CT4Q:
		// `[ ? foo bar : baz ]` is `[{foo bar: baz}]`; cx-core-data#65 §3)
		mut explicit := false
		if r.peek() == `?` && (r.pos + 1 >= r.s.len || r.s[r.pos + 1] in [` `, `\t`, `,`, `]`]) {
			explicit = true
			r.pos++
			r.skip_flow_ws()
			if r.peek() in [`:`, `,`, `]`] {
				return yaml_empty_key(r.line, r.col + r.pos)
			}
		}
		key_col := r.col + r.pos
		item := r.flow_value(mut g)!
		r.skip_flow_ws()
		if r.peek() == `:` || explicit {
			// a single-pair mapping inside a flow sequence (§7.4.1:
			// `[ YAML : separate ]` is `[{YAML: separate}]`)
			mut val := JV(JVNull{})
			if r.peek() == `:` {
				r.pos++
				val = r.flow_value(mut g)!
			}
			if item is map[string]JV || item is []JV {
				// valid YAML (a complex key) the reader declines — §5.0's
				// `unsupported`, not `malformed` (cx-core-data#65 §5, 4FJ6)
				return yaml_unsupported(r.line, key_col, 'a flow collection as a mapping key has no CX map key — map keys are scalars')
			}
			if item !is string {
				return r.err('a single-pair flow entry needs a scalar key — a CX map key is a scalar')
			}
			mut pair := map[string]JV{}
			pair[item as string] = val
			arr << JV(pair)
			r.skip_flow_ws()
		} else {
			arr << item
		}
		match r.peek() {
			`,` {
				r.pos++
				r.skip_flow_ws()
				// a trailing comma closes nothing new (§7.4: `[one, two, ]`
				// is two entries)
				if r.peek() == `]` {
					r.pos++
					return JV(arr)
				}
				continue
			}
			`]` {
				r.pos++
				return JV(arr)
			}
			else {
				return r.err('unterminated flow sequence — expected `,` or `]`')
			}
		}
	}
	return r.err('unterminated flow sequence')
}

fn (mut r YFlowReader) flow_map(mut g YGuard) !JV {
	r.pos++ // '{'
	mut obj := map[string]JV{}
	r.skip_flow_ws()
	if r.peek() == `}` {
		r.pos++
		return JV(obj)
	}
	for {
		r.skip_flow_ws()
		// key token: up to the `:` separator (quote-aware)
		key_start := r.pos
		// a quoted (JSON-like) key has ended and only separation — spaces,
		// tabs, line breaks — has followed it
		mut after_json_key := false
		for r.pos < r.s.len {
			c := r.s[r.pos]
			if c == `,` || c == `}` {
				break
			}
			// `:` is the value indicator before white space or a flow
			// indicator, or after a quoted (JSON-like) key — adjacent or past
			// separation, a line break included (§7.4.1; cx-private#1883:
			// `{ "foo"\n  :bar }`); inside a plain key it is text (YAML 1.2
			// §7.3.3, §7.4.2; cx-private#1881: `{ http://foo.com, a: b }`
			// split at `http`)
			if c == `:` && (r.pos + 1 >= r.s.len || r.s[r.pos + 1] in [` `, `\t`, `,`, `}`, `]`]
				|| after_json_key || (r.pos > key_start && r.s[r.pos - 1] in [`"`, `'`])) {
				break
			}
			if c == `'` || c == `"` {
				pre := r.s[key_start..r.pos].trim_space()
				r.skip_quoted()!
				after_json_key = pre.len == 0 || pre == '?'
				continue
			}
			if c !in [` `, `\t`, `\n`, `\r`] {
				after_json_key = false
			}
			r.pos++
		}
		mut key_tok := r.s[key_start..r.pos].trim_space()
		if key_tok.len == 0 && r.peek() == `,` {
			return r.err('an empty flow mapping entry — YAML 1.2 §7.4 has no empty entry between commas')
		}
		// an explicit key in a flow mapping (`{ ? k : v }`, `{ ? }`)
		if key_tok == '?' || key_tok.starts_with('? ') || key_tok.starts_with('?\t') {
			key_tok = key_tok[1..].trim_space()
		}
		// the key's anchor, or an alias as the key (cx-examples#319)
		mut fkey_anchor := ''
		if kn, kr := yaml_strip_anchor(key_tok) {
			if kr.starts_with('*') {
				return yaml_malformed(r.line, r.col + key_start, 'an alias cannot carry an anchor (`&${kn}`) — YAML 1.2 §7.1')
			}
			fkey_anchor = kn
			key_tok = kr
		}
		mut fkey := ''
		if kan := yaml_alias_name(key_tok) {
			fkey = yaml_alias_key(g.alias(kan, r.line, r.col + key_start)!, r.line, r.col + key_start)!
		} else {
			if yaml_key_is_null(key_tok) {
				return yaml_empty_key(r.line, r.col + key_start)
			}
			if key_tok.len > 0 && (key_tok[0] == `[` || key_tok[0] == `{`) {
				return yaml_unsupported(r.line, r.col + key_start, 'a flow collection as a mapping key has no CX map key — map keys are scalars')
			}
			yaml_check_indicator(key_tok, r.line, r.col + key_start)!
			fkey = yaml_key_text(key_tok, r.line, r.col + key_start)!
		}
		if fkey_anchor.len > 0 {
			g.anchor(fkey_anchor, JV(fkey))
		}
		mut val := JV(JVNull{})
		if r.peek() == `:` {
			r.pos++
			val = r.flow_value(mut g)!
		}
		if fkey in obj {
			return yaml_malformed(r.line, r.col + key_start, 'duplicate mapping key `${fkey}` — YAML 1.2 §3.2.1.1 requires mapping keys to be unique')
		}
		obj[fkey] = val
		r.skip_flow_ws()
		match r.peek() {
			`,` {
				r.pos++
				r.skip_flow_ws()
				// a trailing comma adds no entry (§7.4: `{ a: b, }` is one
				// pair — it read as a second key `''`)
				if r.peek() == `}` {
					r.pos++
					return JV(obj)
				}
				continue
			}
			`}` {
				r.pos++
				return JV(obj)
			}
			else {
				return r.err('unterminated flow mapping — expected `,` or `}`')
			}
		}
	}
	return r.err('unterminated flow mapping')
}

// ── Scalars and flow collections across lines (cx-private#1872 §3–§5) ───────
//
// The block reader is line-based; a quoted scalar, a flow collection or a
// plain scalar may continue on the lines after the one it opens on. These
// helpers read such a node to its end from r.pos (the line after the one the
// node opened on) and answer it as ONE token for the single-line readers,
// folded as YAML 1.2 §6.5 / §7.3 fold flow scalars: a line break between two
// non-empty lines is a space, each empty line a line feed, the white space
// around a break dropped; in a double-quoted scalar an escaped line break
// (`\` at the end of a line) joins with nothing.

// yaml_open_quote answers the quote a token that STARTS with one leaves open
// at its end, or 0 when it closes (or does not start with a quote).
fn yaml_open_quote(t string) u8 {
	if t.len == 0 || (t[0] != `"` && t[0] != `'`) {
		return 0
	}
	q := t[0]
	mut i := 1
	for i < t.len {
		if q == `"` && t[i] == `\\` {
			i += 2
			continue
		}
		if t[i] == q {
			if q == `'` && i + 1 < t.len && t[i + 1] == `'` {
				i += 2
				continue
			}
			return 0
		}
		i++
	}
	return q
}

// yaml_ends_escaped_break reports whether a double-quoted line ends in an
// escaped line break: an odd run of backslashes at its end.
fn yaml_ends_escaped_break(t string) bool {
	mut n := 0
	mut i := t.len - 1
	for i >= 0 && t[i] == `\\` {
		n++
		i--
	}
	return n % 2 == 1
}

// yaml_dq_trim_right drops the white space before a line break in a
// double-quoted scalar, except a white-space character a `\` escapes
// (`\<TAB>`, `\ `), which is content (YAML 1.2 §7.3.1).
fn yaml_dq_trim_right(t string) string {
	mut j := t.len
	for j > 0 && (t[j - 1] == ` ` || t[j - 1] == `\t`) {
		mut n := 0
		mut k := j - 2
		for k >= 0 && t[k] == `\\` {
			n++
			k--
		}
		if n % 2 == 1 {
			break
		}
		j--
	}
	return t[..j]
}

// join_quoted reads a quoted scalar that opened on the previous line (`first`,
// from its opening quote) through the line that closes it.
fn (mut r YReader) join_quoted(first string, q u8, open_line int, open_col int, owner_indent int) !string {
	mut out := first
	if q == `"` && yaml_ends_escaped_break(first) {
		// the line reader trimmed the white space after the opening line's
		// last `\`: there the `\` escapes that white space (`\<TAB>` is a
		// tab), it is not an escaped line break (YAML 1.2 §7.3.1, DE56;
		// cx-core-data#65 §2)
		raw0 := r.lines[open_line]
		rt := raw0.trim_right(' \t')
		if rt.len < raw0.len && rt.ends_with(first) {
			out = first + raw0[rt.len..]
		}
	}
	mut empties := 0
	for {
		if r.pos >= r.limit {
			kind := if q == `"` { 'double' } else { 'single' }
			return yaml_malformed(open_line, open_col, 'unterminated ${kind}-quoted scalar')
		}
		raw := r.lines[r.pos]
		r.pos++
		piece := if q == `"` { yaml_dq_trim_right(raw.trim_left(' \t')) } else { raw.trim(' \t') }
		if piece.len == 0 {
			empties++
			continue
		}
		yaml_check_continuation(raw, r.pos - 1, owner_indent, 'a quoted scalar')!
		if q == `"` && yaml_ends_escaped_break(out) {
			out = out[..out.len - 1] + '\n'.repeat(empties)
		} else {
			kept := if q == `"` { yaml_dq_trim_right(out) } else { out.trim_right(' \t') }
			out = kept + if empties > 0 { '\n'.repeat(empties) } else { ' ' }
		}
		out += piece
		empties = 0
		if yaml_open_quote(out) == 0 {
			break
		}
	}
	// what follows the closing quote on its line is a comment or nothing
	return yaml_strip_comment(out)
}

// YFlowScan carries a flow collection's bracket depth and open quote across
// the lines it spans.
struct YFlowScan {
mut:
	depth int
	quote u8
	stack []u8 // the open brackets, innermost last
}

// scan_flow_line advances the scan over one (trimmed) line and answers the
// line without its comment.
fn (mut st YFlowScan) scan_flow_line(t string) string {
	mut i := 0
	for i < t.len {
		c := t[i]
		if st.quote != 0 {
			if st.quote == `"` && c == `\\` {
				i += 2
				continue
			}
			if c == st.quote {
				if st.quote == `'` && i + 1 < t.len && t[i + 1] == `'` {
					i += 2
					continue
				}
				st.quote = 0
			}
			i++
			continue
		}
		match c {
			`"`, `'` { st.quote = c }
			`[`, `{` {
				st.depth++
				st.stack << c
			}
			`]`, `}` {
				st.depth--
				if st.stack.len > 0 {
					st.stack.delete_last()
				}
			}
			`#` {
				if i == 0 || t[i - 1] == ` ` || t[i - 1] == `\t` {
					return t[..i].trim_right(' \t')
				}
			}
			else {}
		}
		i++
	}
	return t
}

// join_flow reads a flow collection that opened on the previous line (`first`)
// through the line that closes it (cx-private#1872 §4: a flow mapping or
// sequence may span lines).
fn (mut r YReader) join_flow(first string, open_line int, open_col int, owner_indent int, first_commented bool) !string {
	mut st := YFlowScan{}
	mut out := st.scan_flow_line(first)
	mut commented := first_commented || out.len != first.len // a comment ended the last line
	for st.depth > 0 {
		if r.pos >= r.limit {
			kind := if first[0] == `[` { 'sequence — no closing `]`' } else { 'mapping — no closing `}`' }
			return yaml_malformed(open_line, open_col, 'unterminated flow ${kind} before the document ends')
		}
		raw := r.lines[r.pos]
		line_no := r.pos
		t := raw.trim(' \t')
		in_seq := st.stack.len > 0 && st.stack.last() == `[`
		quoted := st.quote != 0
		piece := st.scan_flow_line(t)
		r.pos++
		if t.len == 0 {
			continue
		}
		if t.starts_with('#') {
			commented = true
			continue
		}
		// a line holding only closing brackets may sit at the owner's column
		// (`i: [` … `]`): it continues nothing, and the shape is common
		if !(t[0] in [`]`, `}`] && t.trim_left(']}, \t').len == 0) {
			yaml_check_continuation(raw, line_no, owner_indent, 'a flow collection') or {
				if err.msg().contains('document marker') {
					return err
				}
				kind := if first[0] == `{` { 'mapping — no closing `}`' } else { 'sequence — no closing `]`' }
				return yaml_malformed(line_no, yaml_indent(raw), 'unterminated flow ${kind} before a line indented at or left of column ${owner_indent + 1} — a continuation line is indented past it with spaces, and a tab is never indentation (YAML 1.2 §6.1)')
			}
		}
		if piece.len > 0 && !quoted {
			last := out.trim_right(' \t')
			ends_node := last.len > 0 && last[last.len - 1] !in [`[`, `{`, `,`, `:`, `?`]
			// a comment ends a plain scalar: the next line cannot continue it
			// (YAML 1.2 §7.3.3; cx-private#1881 §4: `[ word1\n#  xxx\n  word2 ]`
			// read `['word1 word2']`)
			if commented && ends_node && piece[0] !in [`,`, `]`, `}`, `:`] {
				return yaml_malformed(line_no, yaml_indent(raw), 'a comment ended the flow scalar before this line — separate the entries with `,`')
			}
			// an implicit key in a flow sequence's single pair is on one line
			// with its `:` (YAML 1.2 §7.4.1; cx-private#1881 §4: `[ key\n  : value ]`)
			// — a quoted key's adjacent `:value` too (cx-private#1883, ZXT5:
			// `[ "foo"\n  :bar ]` was refused as an unterminated quote)
			if in_seq && ends_node && piece[0] == `:` && (piece.len == 1
				|| piece[1] in [` `, `\t`, `,`, `]`] || last[last.len - 1] in [`"`, `'`]) {
				return yaml_malformed(line_no, yaml_indent(raw), 'an implicit key in a flow sequence entry must sit on one line with its `:`')
			}
		}
		commented = piece.len != t.len
		if piece.len > 0 {
			out += ' ' + piece
		}
	}
	return out
}

// yaml_check_continuation refuses a continuation line of a multi-line flow
// node (a quoted scalar or a flow collection) that is not indented past the
// block node that owns it — a tab is never indentation — and a document
// marker at column 0 inside it (YAML 1.2 §6.1, §7, §9.1; cx-private#1881 §3,
// §4: `flow: [a,\nb]`, `foo: "bar\n\tbaz"`, `--- "a\n... x\nb"` were read).
fn yaml_check_continuation(raw string, line int, owner_indent int, what string) ! {
	if (raw.starts_with('---') || raw.starts_with('...'))
		&& (raw.len == 3 || raw[3] in [` `, `\t`]) {
		return yaml_malformed(line, 0, 'a document marker `${raw[..3]}` inside ${what} (YAML 1.2 §9.1)')
	}
	if owner_indent >= 0 && yaml_indent(raw) <= owner_indent {
		return yaml_malformed(line, yaml_indent(raw), 'a continuation line of ${what} must be indented past column ${owner_indent + 1} with spaces — a tab is never indentation (YAML 1.2 §6.1)')
	}
}

// join_plain reads the continuation lines of a plain scalar that opened on the
// previous line (`first`): every following line indented deeper than the
// node's owner, up to a line that ends it — a comment, a blank run followed
// by a shallower line, a line that opens an entry (cx-private#1872 §5:
// `a: b\n c` is `{a: 'b c'}`). `ended` is true when the opening line itself
// ended in a comment, which ends the scalar there.
fn (mut r YReader) join_plain(first string, owner_indent int, ended bool) string {
	if ended {
		return first
	}
	mut out := first
	mut empties := 0
	mut p := r.pos
	for p < r.limit {
		raw := r.lines[p]
		t := raw.trim(' \t')
		if t.len == 0 {
			empties++
			p++
			continue
		}
		if t.starts_with('#') || yaml_indent(raw) <= owner_indent {
			break
		}
		if t == '---' || t.starts_with('--- ') || t.starts_with('---\t') || t == '...' {
			break
		}
		piece := yaml_strip_comment(t)
		// a deeper line that starts `- ` or `? ` continues the scalar — no
		// entry opens inside a plain scalar (YAML 1.2 §7.3.3, AB8U:
		// `- single multiline\n - sequence entry` is one item;
		// cx-core-data#65 §4); an implicit key's `: ` ends it
		_, _, is_key := yaml_split_key(piece)
		if is_key || piece.ends_with(':') {
			break
		}
		// a value that itself opens with `- ` is a block sequence on its
		// key's line, never a plain scalar (5U3A: `key: - a` / `     - b`) —
		// its next entry is not continuation text either
		if yaml_is_seq_entry(first) && yaml_is_seq_entry(piece) {
			break
		}
		if _ := yaml_value_indicator(piece) {
			break
		}
		out += if empties > 0 { '\n'.repeat(empties) } else { ' ' }
		out += piece
		empties = 0
		p++
		r.pos = p
		if piece.len != t.len {
			break // a comment ends a plain scalar
		}
	}
	return out
}

// value_token completes a value token that opened on line `tok_line` (r.pos is
// the line after it) — a quoted scalar or a flow collection left open, or a
// plain scalar with continuation lines.
fn (mut r YReader) value_token(tok string, tok_line int, tok_col int, owner_indent int) !string {
	if tok.len == 0 {
		return tok
	}
	if q := yaml_open_quote_opt(tok) {
		return r.join_quoted(tok, q, tok_line, tok_col, owner_indent)
	}
	if tok[0] == `[` || tok[0] == `{` {
		mut st := YFlowScan{}
		st.scan_flow_line(tok)
		if st.depth > 0 {
			raw := r.lines[tok_line].trim(' \t')
			return r.join_flow(tok, tok_line, tok_col, owner_indent, yaml_strip_comment(raw).len != raw.len)
		}
		return tok
	}
	if tok[0] == `!` {
		// a tag, then its node on the same line: the node may continue on
		// the next lines as an untagged one would (`!!binary "\` then the
		// base64 lines, Spec Example 2.23; cx-core-data#65 §2)
		mut i := 0
		for i < tok.len && tok[i] != ` ` && tok[i] != `\t` { i++ }
		rest := tok[i..].trim_left(' \t')
		if rest.len == 0 || rest[0] in [`!`, `&`, `*`, `|`, `>`, `#`] {
			return tok
		}
		node := r.value_token(rest, tok_line, tok_col + tok.len - rest.len, owner_indent)!
		return tok[..i] + ' ' + node
	}
	if tok[0] == `&` {
		// an anchor, then its node on the same line, which may continue on the
		// next lines as an unanchored one would (cx-examples#319)
		if _, rest := yaml_take_anchor(tok) {
			if rest.len == 0 || rest[0] in [`&`, `*`, `|`, `>`, `#`] {
				return tok
			}
			node := r.value_token(rest, tok_line, tok_col + tok.len - rest.len, owner_indent)!
			return tok[..tok.len - rest.len].trim_right(' \t') + ' ' + node
		}
	}
	if tok[0] in [`"`, `'`, `|`, `>`, `&`, `*`, `%`, `@`, `\``] {
		return tok
	}
	raw := r.lines[tok_line].trim(' \t')
	ended := yaml_strip_comment(raw).len != raw.len
	return r.join_plain(tok, owner_indent, ended)
}

fn yaml_open_quote_opt(t string) ?u8 {
	q := yaml_open_quote(t)
	if q == 0 {
		return none
	}
	return q
}

// ── Block structure ──────────────────────────────────────────────────────────

// yaml_line_text returns a line's comment-stripped, trimmed content, refusing
// tab indentation on the way through.
fn (mut r YReader) line_text(idx int) !string {
	line := r.lines[idx]
	t := yaml_strip_comment(line.trim_space())
	// A tab in the leading white space is indentation — refused (YAML 1.2
	// §6.1) — when the line opens a block node there; before a scalar or a
	// flow collection it is separation white space (§6.2; cx-private#1872 §7:
	// `a:\n \tb` is `{a: b}`).
	if yaml_has_tab_indent(line) && yaml_opens_block_node(t) {
		return yaml_malformed(idx, 0, 'tab in indentation — YAML 1.2 §6.1 forbids tabs for indentation')
	}
	return t
}


fn (mut r YReader) parse_block(min_indent int) !JV {
	if !r.g.enter() {
		return yaml_malformed(r.pos, 0, 'nesting exceeds limit (${max_recursion_depth})')
	}
	defer { r.g.exit() }
	// skip blanks
	for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
	if r.pos >= r.limit { return JV(JVNull{}) }

	first_line := r.lines[r.pos]
	first_indent := yaml_indent(first_line)
	if first_indent < min_indent { return JV(JVNull{}) }

	first_trimmed := r.line_text(r.pos)!
	// an anchor among the node's properties (cx-examples#319): on a line that
	// is an implicit `key: value` entry it is the KEY's (`&a a: b`), which the
	// mapping reads; otherwise it names the node the rest of the line — or,
	// with nothing after it, the following lines — holds (`&s` then `- a`;
	// `&a !!map` then `k: v`). The anchor is taken out of the line and the
	// node read as it would be unanchored.
	if aname, arest := yaml_strip_anchor(first_trimmed) {
		// a block collection entry cannot follow node properties on their line
		// (`&a - x`, SY6V; YAML 1.2 §8.2.1)
		if yaml_is_seq_entry(arest) || arest == '?' || arest.starts_with('? ') {
			return yaml_malformed(r.pos, first_indent, 'a block collection entry cannot start on the line of its node\'s properties (`&${aname}`) — YAML 1.2 §8.2.1')
		}
		mut key_entry := false
		if arest.len > 0 && arest[0] !in [`[`, `{`] {
			_, _, key_entry = yaml_split_key(arest)
		}
		if key_entry {
			return r.parse_mapping(first_indent)
		}
		raw := r.lines[r.pos]
		ai := raw.index('&' + aname) or { -1 }
		if ai >= 0 {
			r.lines[r.pos] = raw[..ai] + raw[ai + 1 + aname.len..].trim_left(' \t')
		}
		v := r.parse_block(min_indent)!
		r.g.anchor(aname, v)
		return v
	}
	// an alias alone is the node it repeats; an alias before ` :` is a key
	// (`*b : *a`, E76Z) — its name may hold `:` (`*a:` is the alias `a:`)
	if aname := yaml_alias_name(first_trimmed) {
		arest := first_trimmed[1 + aname.len..].trim_left(' \t')
		if arest.len == 0 {
			r.pos++
			return r.g.alias(aname, r.pos - 1, first_indent)
		}
		if arest[0] == `:` {
			return r.parse_mapping(first_indent)
		}
		return yaml_malformed(r.pos, first_indent, 'an alias is a whole node — nothing may follow `*${aname}` but a comment')
	}
	// a core-schema tag alone on its line tags the node that follows on the
	// next lines — `- !!map` then `  foo: bar`, `--- !!seq` then `- a`
	// (YAML 1.2 §8.2.1, Examples 8.20 and 8.22; cx-core-data#65 §1)
	if tname, trest := yaml_split_tag(first_trimmed) {
		if trest.len == 0 {
			return r.parse_tagged_node(tname, min_indent)
		}
	}
	// detect sequence
	if yaml_is_seq_entry(first_trimmed) {
		return r.parse_seq(first_indent)
	}
	if first_trimmed.starts_with('? ') || first_trimmed == '?' || first_trimmed.starts_with('?\t') {
		return r.parse_mapping(first_indent)
	}
	// A block scalar at a value position (`- |` re-scoped, or a document whose
	// whole body is a block scalar).
	if yaml_is_block_header(first_trimmed) {
		hdr := first_trimmed
		r.pos++
		// The block's content must out-indent the node that OWNS it, not the
		// header's own column: for a `- |` item the owner is the `-` marker
		// (min_indent - 1), and its content sits at the same column as the
		// re-scoped header. Measuring against first_indent would read every
		// such block as empty.
		return r.read_block_scalar(hdr, min_indent - 1)
	}
	// A line that IS a flow collection (`{k: v}` / `[a, b]`) is a value, not a
	// block mapping — without this, yaml_split_key would split `{k: v}` at the
	// `: ` and misread `{k` as a mapping key (#440).
	if first_trimmed[0] == `[` || first_trimmed[0] == `{` {
		open_line := r.pos
		r.pos++
		tok := r.value_token(first_trimmed, open_line, first_indent, min_indent - 1)!
		if yaml_flow_is_key(tok) {
			return yaml_unsupported(open_line, first_indent, 'a flow collection as a mapping key has no CX map key — map keys are scalars')
		}
		return yaml_parse_flow(tok, open_line, first_indent, mut r.g)
	}
	// detect mapping (quote-aware — a quoted scalar containing ': ' is not a key)
	_, _, is_mapping := yaml_split_key(first_trimmed)
	if is_mapping {
		return r.parse_mapping(first_indent)
	}
	// scalar
	open_line := r.pos
	r.pos++
	tok := r.value_token(first_trimmed, open_line, first_indent, min_indent - 1)!
	return yaml_parse_scalar_str(tok, open_line, first_indent, mut r.g)
}

// parse_tagged_node reads the node a core tag standing alone on the line at
// r.pos tags: a block collection on the following lines is read as untagged
// and held to the tag; a scalar there is typed by the tag, not auto-typed
// (`!!str` then `1` is '1'); no node there is the tag's empty node.
fn (mut r YReader) parse_tagged_node(tname string, min_indent int) !JV {
	// an anchor alone on the next line is the tagged node's too (`!!str` then
	// `&a2` then `scalar2`, 9KAX): it is taken out and the node read under the tag
	mut p := r.pos + 1
	for p < r.limit && yaml_is_blank(r.lines[p]) { p++ }
	if p < r.limit && yaml_indent(r.lines[p]) >= min_indent {
		if an, ar := yaml_take_anchor(r.line_text(p)!) {
			if ar.len == 0 {
				r.lines[p] = ''
				v := r.parse_tagged_node_body(tname, min_indent)!
				r.g.anchor(an, v)
				return v
			}
		}
	}
	return r.parse_tagged_node_body(tname, min_indent)
}

fn (mut r YReader) parse_tagged_node_body(tname string, min_indent int) !JV {
	tag_line := r.pos
	tag_col := yaml_indent(r.lines[r.pos])
	r.pos++
	mut p := r.pos
	for p < r.limit && yaml_is_blank(r.lines[p]) { p++ }
	if p < r.limit && yaml_indent(r.lines[p]) >= min_indent {
		nt := r.line_text(p)!
		if tname in ['map', 'seq'] || yaml_opens_block_node(nt) || nt.len == 0
			|| nt[0] in [`[`, `{`, `|`, `>`] {
			r.pos = p
			v := r.parse_block(min_indent)!
			if tname in ['map', 'seq'] {
				return yaml_check_collection_tag(tname, v, tag_line, tag_col)
			}
			if tname == 'null' && v !is JVNull {
				return yaml_malformed(tag_line, tag_col, '`!!null` tags a node that is not null')
			}
			return v
		}
		r.pos = p + 1
		tok := r.value_token(nt, p, yaml_indent(r.lines[p]), min_indent - 1)!
		yaml_check_indicator(tok, p, yaml_indent(r.lines[p]))!
		return yaml_apply_core_tag(tname, tok, p, yaml_indent(r.lines[p]), mut r.g)
	}
	if tname == 'map' || tname == 'seq' {
		return yaml_check_collection_tag(tname, JV(JVNull{}), tag_line, tag_col)
	}
	return yaml_apply_core_tag(tname, '', tag_line, tag_col, mut r.g)
}

// yaml_flow_is_key reports a flow collection followed by `:` — a complex
// mapping key (`[a, b]: c`), which has no CX map key.
fn yaml_flow_is_key(t string) bool {
	mut depth := 0
	mut quote := u8(0)
	mut i := 0
	for i < t.len {
		c := t[i]
		if quote != 0 {
			if quote == `"` && c == `\\` {
				i += 2
				continue
			}
			if c == quote {
				if quote == `'` && i + 1 < t.len && t[i + 1] == `'` {
					i += 2
					continue
				}
				quote = 0
			}
			i++
			continue
		}
		i++
		match c {
			`"`, `'` {
				quote = c
			}
			`[`, `{` {
				depth++
			}
			`]`, `}` {
				depth--
				if depth == 0 {
					return t[i..].trim_left(' \t').starts_with(':')
				}
			}
			else {}
		}
	}
	return false
}

fn (mut r YReader) parse_mapping(base_indent int) !JV {
	mut obj := map[string]JV{}
	for r.pos < r.limit {
		// skip blanks
		for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
		if r.pos >= r.limit { break }
		line := r.lines[r.pos]
		indent := yaml_indent(line)
		if indent < base_indent { break }
		trimmed := r.line_text(r.pos)!
		if trimmed.len == 0 { r.pos++; continue }
		if yaml_is_seq_entry(trimmed) { break } // switch to seq
		mut compact := false // the explicit value is a block collection on its `:` line
		mut explicit_key_text := '' // an explicit key read past its line (a block scalar)
		mut explicit_key_set := false
		if indent > base_indent {
			// A deeper line here belongs to no open collection: the previous
			// entry's value already consumed everything indented under it.
			// This used to be swallowed (`continue`) — silent data loss.
			return yaml_malformed(r.pos, indent, 'unexpected indentation — this line is deeper than the mapping at column ${base_indent + 1} and no key opens a block here')
		}
		// the key's own anchor (`&a a: b`, `!!str &a10 key10: v`) comes off
		// before the split: an anchor name may hold `: ` (`&a: key: v`, 2SXE)
		mut key_anchor := ''
		mut ktrim := trimmed
		if kn, kr := yaml_strip_anchor(trimmed) {
			if kr.starts_with('*') {
				return yaml_malformed(r.pos, indent, 'an alias cannot carry an anchor (`&${kn}`) — YAML 1.2 §7.1')
			}
			key_anchor = kn
			ktrim = kr
		}
		// parse key: value (quote-aware split; quoted keys unquote)
		mut key_tok, mut after, mut is_entry := yaml_split_key(ktrim)
		// an alias as the key (`*b : *a`): its name runs to white space
		if kan := yaml_alias_name(ktrim) {
			krest := ktrim[1 + kan.len..].trim_left(' \t')
			if krest == ':' || krest.starts_with(': ') || krest.starts_with(':\t') {
				key_tok = '*' + kan
				after = krest[1..].trim_space()
				is_entry = true
			}
		}
		if trimmed == '?' || trimmed.starts_with('? ') || trimmed.starts_with('?\t') {
			// an explicit key whose key is a scalar (cx-private#1872 §2, ruling
			// (a)): `? k` then `: v` at the same indentation; with no `:` line
			// the value is null. A collection as the key has no CX map key.
			key_tok = trimmed[1..].trim_space()
			if key_tok.len == 0 || yaml_opens_block_node(key_tok) || key_tok[0] in [`[`, `{`] {
				return yaml_unsupported(r.pos, indent, 'an explicit key that is not a scalar on its line has no CX map key — map keys are scalars')
			}
			after = ''
			// the key scalar may run past its line (cx-examples#319): a block
			// scalar (`? |` then its lines, 5WE3) or a plain or quoted scalar
			// continued on deeper lines (`? a` / `  true` is the key 'a true',
			// JTV5) — read to its end; the `:` line follows it
			kline := r.pos
			r.pos++
			if yaml_is_block_header(key_tok) {
				kv := r.read_block_scalar(key_tok, indent)!
				explicit_key_text = if kv is string { kv } else { '' }
				explicit_key_set = true
			} else {
				key_tok = r.value_token(key_tok, kline, indent + 2, indent)!
			}
			next_line := r.pos
			r.pos = next_line - 1
			mut p := next_line
			for p < r.limit && yaml_is_blank(r.lines[p]) { p++ }
			if p < r.limit && yaml_indent(r.lines[p]) == indent {
				nt := r.line_text(p)!
				if nt == ':' || nt.starts_with(': ') || nt.starts_with(':\t') {
					after = nt[1..].trim_space()
					r.pos = p
					if yaml_opens_block_node(after) {
						// `: - b` — the value is a compact block collection
						// starting on the `:` line (YAML 1.2 §8.2.2, Example
						// 6.2 / A2M4; cx-core-data#65 §4): re-scope it in
						// place, as a sequence item's content is
						vline := r.lines[p]
						mut ccol := indent + 1
						for ccol < vline.len && (vline[ccol] == ` ` || vline[ccol] == `\t`) {
							ccol++
						}
						if vline[indent + 1..ccol].contains('\t') {
							return yaml_malformed(p, ccol, 'a tab before a nested block node — YAML 1.2 §6.1 forbids tabs for indentation')
						}
						r.lines[p] = ' '.repeat(ccol) + vline[ccol..]
						compact = true
					}
				}
			}
			is_entry = true
		} else if trimmed == ':' || trimmed.starts_with(': ') || trimmed.starts_with(':\t') {
			// an empty key is valid YAML — an empty node, null under the core
			// schema — and a CX map key cannot be null (cxdm.md §2.6): valid
			// input this reader declines (cx-private#1881 §1)
			return yaml_empty_key(r.pos, indent)
		}
		if !is_entry {
			return yaml_malformed(r.pos, indent, 'expected a `key: value` mapping entry')
		}
		mut key := ''
		if explicit_key_set {
			key = explicit_key_text
		} else if kan := yaml_alias_name(key_tok) {
			key = yaml_alias_key(r.g.alias(kan, r.pos, indent)!, r.pos, indent)!
		} else {
			yaml_check_indicator(key_tok, r.pos, indent)!
			if key_tok.len > 0 && (key_tok[0] == `[` || key_tok[0] == `{`) {
				return yaml_unsupported(r.pos, indent, 'a flow collection as a mapping key has no CX map key — map keys are scalars')
			}
			if yaml_key_is_null(key_tok) {
				return yaml_empty_key(r.pos, indent)
			}
			key = yaml_key_text(key_tok, r.pos, indent)!
		}
		if key_anchor.len > 0 {
			kv := yaml_parse_scalar_str(key_tok, r.pos, indent, mut r.g) or { JV(key) }
			r.g.anchor(key_anchor, if kv is string { JV(key) } else { kv })
		}
		key_line := r.pos
		if compact {
			val := r.parse_block(indent + 1)!
			if key in obj {
				return yaml_malformed(key_line, indent + 1, 'duplicate mapping key `${key}` — YAML 1.2 §3.2.1.1 requires mapping keys to be unique')
			}
			obj[key] = val
			continue
		}
		r.pos++
		mut val := JV(JVNull{})
		// the value's anchor (`a: &x`, `a: &x !!map`, `a: !!str &x v`): the
		// node is read as it would be unanchored, then named (cx-examples#319)
		mut val_anchor := ''
		if vn, vr := yaml_strip_anchor(after) {
			if vr.starts_with('*') {
				return yaml_malformed(r.pos - 1, indent, 'an alias cannot carry an anchor (`&${vn} ${vr}`) — YAML 1.2 §7.1')
			}
			val_anchor = vn
			after = vr
		}
		// a core-schema tag standing before a block node (`a: !!map` with the
		// mapping on the next lines, `a: !!str |`): the node is read as it would
		// be untagged, then held to the tag (cx-private#1872 §2)
		mut tag := ''
		if tname, trest := yaml_split_tag(after) {
			if trest.len == 0 || yaml_is_block_header(trest) {
				tag = tname
				after = trest
			}
		}
		// `!!binary |` — a lossless-envelope tag before a block scalar: the
		// block's text is the tag's payload (Spec Example 2.23's `generic:`;
		// cx-core-data#65 §2)
		mut env_tag := ''
		if after.starts_with('!!') && yaml_is_cx_tag(after) {
			mut ti := 2
			for ti < after.len && after[ti] != ` ` && after[ti] != `\t` { ti++ }
			trest := after[ti..].trim_left(' \t')
			if yaml_is_block_header(trest) {
				env_tag = after[2..ti]
				after = trest
			}
		}
		if yaml_is_block_header(after) {
			val = r.read_block_scalar(after, base_indent)!
			if env_tag.len > 0 {
				val = yaml_tagged_value(env_tag, if val is string { val } else { '' }, key_line, indent)!
			}
		} else if after.len == 0 {
			// value on next lines
			for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
			// an anchor alone on the next line names the value — a sequence
			// may then start at the key's own indentation (`seq:` / ` &a` /
			// `- a`, SKE5)
			if r.pos < r.limit && val_anchor.len > 0 && yaml_indent(r.lines[r.pos]) > base_indent {
				// `a: &x` then `  &y v`: one node with two anchors (4JVG) —
				// an anchor there belongs to a key (`  &k k: v`) or is an error
				if an, ar := yaml_take_anchor(r.line_text(r.pos)!) {
					_, _, ar_key := yaml_split_key(ar)
					if !ar_key {
						return yaml_malformed(r.pos, yaml_indent(r.lines[r.pos]), 'a node has at most one anchor — `&${val_anchor}` and `&${an}` name the same node (YAML 1.2 §6.9)')
					}
				}
			}
			if r.pos < r.limit && val_anchor.len == 0 && yaml_indent(r.lines[r.pos]) > base_indent {
				if an, ar := yaml_take_anchor(r.line_text(r.pos)!) {
					if ar.len == 0 {
						val_anchor = an
						r.pos++
						for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
					}
				}
			}
			if r.pos < r.limit {
				next_indent := yaml_indent(r.lines[r.pos])
				next_trimmed := r.line_text(r.pos)!
				// YAML: sequence items can be at the same indent as the key
				if next_indent >= base_indent && yaml_is_seq_entry(next_trimmed) {
					val = r.parse_seq(next_indent)!
				} else if next_indent > base_indent {
					val = r.parse_block(next_indent)!
				}
			}
		} else {
			vcol := indent + trimmed.len - after.len
			vtok := r.value_token(after, key_line, vcol, base_indent)!
			val = yaml_parse_scalar_str(vtok, key_line, vcol, mut r.g)!
		}
		if tag == 'str' && val is JVNull && after.len == 0 {
			// `b: !!str` — a tagged empty node is the empty string, not null
			// (YAML 1.2 §6.9.1; cx-private#1881)
			val = JV('')
		}
		if tag == 'map' || tag == 'seq' {
			val = yaml_check_collection_tag(tag, val, key_line, indent)!
		} else if tag == 'null' && val !is JVNull {
			return yaml_malformed(key_line, indent, '`!!null` tags a node that is not null')
		}
		// YAML 1.2 §3.2.1.1: mapping keys are unique — a repeated key refuses,
		// naming it, as JSON (CXER3106) and TOML do; merging the values into an
		// array was a silent data change no sentence states (cx-core-data#6;
		// RULED: STREAM-1)
		if val_anchor.len > 0 {
			r.g.anchor(val_anchor, val)
		}
		if key in obj {
			return yaml_malformed(key_line, indent + 1, 'duplicate mapping key `${key}` — YAML 1.2 §3.2.1.1 requires mapping keys to be unique')
		}
		obj[key] = val
	}
	return JV(obj)
}

fn (mut r YReader) parse_seq(base_indent int) !JV {
	mut arr := []JV{}
	for r.pos < r.limit {
		for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
		if r.pos >= r.limit { break }
		line := r.lines[r.pos]
		indent := yaml_indent(line)
		if indent < base_indent { break }
		trimmed := r.line_text(r.pos)!
		if !yaml_is_seq_entry(trimmed) { break }
		if indent > base_indent {
			return yaml_malformed(r.pos, indent, 'unexpected indentation — this item is deeper than the sequence at column ${base_indent + 1}')
		}
		if trimmed == '-' {
			// bare dash: the item body (if any) sits on the following
			// deeper-indented lines; parse_block returns null (without
			// consuming) when the next content line is not deeper.
			r.pos++
			arr << r.parse_block(indent + 1)!
			continue
		}
		// Inline content after the dash. Re-scope the item as its own block by
		// blanking the `- ` prefix in place, then let parse_block dispatch:
		// a compact mapping (`- k: v`, with continuation keys on the following
		// lines at the content column), a nested sequence (`- - x`), a block
		// scalar (`- |`), or a plain scalar. Previously the inline content was
		// always consumed as a one-line scalar, which collapsed a block
		// sequence of mappings to `['k: v']` and leaked the continuation keys
		// into the enclosing mapping (#412).
		mut content_col := indent + 1
		for content_col < line.len && (line[content_col] == ` ` || line[content_col] == `\t`) {
			content_col++
		}
		// a tab may separate `-` from a scalar, never from a nested block node
		// (YAML 1.2 §6.1, §8.2.1; cx-private#1872 §7: `-\t-` was accepted)
		if line[indent + 1..content_col].contains('\t') && yaml_opens_block_node(trimmed[1..].trim_left(' \t')) {
			return yaml_malformed(r.pos, content_col, 'a tab before a nested block node — YAML 1.2 §6.1 forbids tabs for indentation')
		}
		r.lines[r.pos] = ' '.repeat(content_col) + line[content_col..]
		arr << r.parse_block(indent + 1)!
	}
	return JV(arr)
}

// ── Documents ────────────────────────────────────────────────────────────────

// YSegment is one document of a `---` stream, as an index range into the
// shared line array, so every diagnostic reports the line number the AUTHOR
// sees rather than a per-document offset.
struct YSegment {
	start int
	end   int
	// a `%TAG !! <prefix>` directive re-bound the secondary handle to a
	// prefix other than the core schema's, so `!!x` here is a foreign tag
	rebound bool
	// named handles (`!yaml!`) a `%TAG` binds to the core schema's prefix
	// `tag:yaml.org,2002:` — `!yaml!str` is `!!str` (U3C3; cx-examples#319)
	core_handles []string
	// the document's first content sits on its `---` line
	marker_line bool
}

// yaml_split_documents cuts a stream at its `---` markers (TF-2: a
// multi-document YAML stream is a CX multi-document stream — before this the
// markers were skipped and every document merged into one map). `%` directives
// are read here, at the only place they can legally appear — a prologue.
fn yaml_split_documents(mut all []string) ![]YSegment {
	mut segs := []YSegment{}
	mut start := 0
	mut opened := false // the current segment was opened by a `---` marker
	mut ended := false  // a `...` marker closed the current segment
	mut directive_line := -1 // a directive waits for its `---`
	mut yaml_directive := false // this prologue already holds a `%YAML`
	mut pending_rebound := false // this prologue's `%TAG` re-binds `!!`
	mut cur_rebound := false // the current segment's `!!` is re-bound
	mut pending_handles := []string{} // this prologue's handles bound to the core prefix
	mut cur_handles := []string{}
	mut cur_marker := false // the current segment's content starts on its `---` line
	for i := 0; i < all.len; i++ {
		t := all[i].trim_space()
		// a `%` line at column 0 right after a `---` that opened a document
		// with no content yet: a directive after a document needs `...` first
		// (YAML 1.2 §9.2; cx-private#1881 §2: `%YAML 1.2\n---\n%YAML 1.2\n---`
		// read the second line as the first document's scalar)
		if opened && all[i].len > 0 && all[i][0] == `%` && !yaml_segment_has_content(all, start, i) {
			return yaml_malformed(i, 0, 'a directive after a document start — directives come before `---`, and a document before them ends with `...` (YAML 1.2 §9.2)')
		}
		// A `%` line is a DIRECTIVE only in a document's prologue — before any
		// content of the document it precedes (YAML 1.2 §9.2); inside content
		// it is content (cx-private#1872 §4: a flow mapping's `%` line). `%YAML`
		// and `%TAG` are read and dropped, a reserved directive is ignored as
		// YAML says (§6.8); the tags a `%TAG` handle names stay outside the
		// subset (cx-private#1872 §2, ruling (a)).
		if t.starts_with('%') && !opened && all[i].len > 0 && all[i][0] == `%`
			&& !yaml_segment_has_content(all, start, i) {
			if t.starts_with('%YAML') && (t.len == 5 || t[5] in [` `, `\t`]) {
				// `%YAML <major>.<minor>`, then nothing but a comment after
				// white space, once per document (YAML 1.2 §6.8.1;
				// cx-private#1881 §2: `%YAML 1.2 foo`, `%YAML 1.1#c` and a
				// second `%YAML` were read)
				if yaml_directive {
					return yaml_malformed(i, 0, 'a second `%YAML` directive for one document (YAML 1.2 §6.8.1)')
				}
				yaml_directive = true
				params := t[5..].trim_left(' \t')
				mut k := 0
				for k < params.len && params[k] != ` ` && params[k] != `\t` { k++ }
				ver := params[..k]
				after := params[k..].trim_left(' \t')
				if !yaml_version_ok(ver) || (after.len > 0 && !after.starts_with('#')) {
					return yaml_malformed(i, 0, '`${t}` — a `%YAML` directive is `%YAML <major>.<minor>`, then only a comment after white space (YAML 1.2 §6.8.1)')
				}
				if !ver.starts_with('1.') {
					return yaml_unsupported(i, 0, '`%YAML ${ver}` — this reader reads YAML 1.x')
				}
			}
			if t.starts_with('%TAG') && t.len > 4 && t[4] in [` `, `\t`] {
				f := t[4..].fields()
				if f.len >= 2 && f[0] == '!!' && f[1] != 'tag:yaml.org,2002:' {
					pending_rebound = true
				}
				if f.len >= 2 && f[0].len > 2 && f[0].starts_with('!') && f[0].ends_with('!')
					&& f[0] != '!!' && f[1] == 'tag:yaml.org,2002:' {
					pending_handles << f[0]
				}
			}
			all[i] = ''
			directive_line = i
			continue
		}
		if t == '---' || t.starts_with('--- ') || t.starts_with('---\t') {
			if opened || yaml_segment_has_content(all, start, i) {
				segs << YSegment{ start: start, end: i, rebound: cur_rebound, core_handles: cur_handles, marker_line: cur_marker }
			}
			cur_rebound = pending_rebound
			pending_rebound = false
			cur_handles = pending_handles.clone()
			pending_handles = []string{}
			rest := t[3..].trim_space()
			if rest.len > 0 {
				// `--- value`: the content sits on the marker line itself.
				all[i] = rest
				start = i
				cur_marker = true
			} else {
				start = i + 1
				cur_marker = false
			}
			opened = true
			ended = false
			directive_line = -1
			yaml_directive = false
			continue
		}
		if directive_line >= 0 && !yaml_is_blank(all[i]) {
			return yaml_malformed(directive_line, 0, 'a directive with no `---` after it — directives end with a document start marker (YAML 1.2 §9.2)')
		}
		if all[i].starts_with('...') && (all[i].len == 3 || all[i][3] in [` `, `\t`]) && t != '...' {
			// `... # comment` ends the document as `...` does; anything
			// else after the marker is not YAML (YAML 1.2 §9.1.4;
			// cx-private#1881 §4: `Document\n... # Suffix` read
			// `'Document ...'`)
			if yaml_strip_comment(t[3..].trim_left(' \t')).len > 0 {
				return yaml_malformed(i, 3, 'content after a document end marker `...` (YAML 1.2 §9.1.4)')
			}
			all[i] = '...'
		}
		if all[i].trim_space() == '...' {
			if opened || yaml_segment_has_content(all, start, i) {
				segs << YSegment{ start: start, end: i, rebound: cur_rebound, core_handles: cur_handles, marker_line: cur_marker }
			}
			cur_rebound = false
			cur_handles = []string{}
			cur_marker = false
			start = i + 1
			opened = false
			ended = true
			continue
		}
		if ended && !yaml_is_blank(all[i]) {
			// a bare document after `...` is the next document (YAML 1.2 §9.2;
			// cx-private#1872 §8)
			ended = false
		}
	}
	if directive_line >= 0 {
		return yaml_malformed(directive_line, 0, 'a directive with no `---` after it — directives end with a document start marker (YAML 1.2 §9.2)')
	}
	if opened || yaml_segment_has_content(all, start, all.len) {
		segs << YSegment{ start: start, end: all.len, rebound: cur_rebound, core_handles: cur_handles, marker_line: cur_marker }
	}
	return segs
}

// yaml_version_ok reports a `%YAML` version: digits, a point, digits.
fn yaml_version_ok(v string) bool {
	dot := v.index('.') or { return false }
	if dot == 0 || dot == v.len - 1 {
		return false
	}
	for i, c in v {
		if i != dot && !c.is_digit() {
			return false
		}
	}
	return true
}

// yaml_refuse_rebound_tags refuses a `!!` tag in a document whose prologue
// re-bound the `!!` handle: the tag resolves under the directive's prefix, a
// foreign tag — valid YAML outside the subset, §5.0's `unsupported`, never
// the core-schema tag the shorthand would otherwise name (P76L;
// cx-core-data#65 §5).
fn yaml_refuse_rebound_tags(lines []string, seg YSegment) ! {
	for i := seg.start; i < seg.end; i++ {
		t := yaml_strip_comment(lines[i])
		mut quote := u8(0)
		for k := 0; k + 1 < t.len; k++ {
			c := t[k]
			if quote != 0 {
				if quote == `"` && c == `\\` {
					k++
				} else if c == quote {
					quote = 0
				}
				continue
			}
			if c == `"` || c == `'` {
				quote = c
				continue
			}
			if c == `!` && t[k + 1] == `!` && (k == 0 || t[k - 1] in [` `, `\t`, `[`, `{`, `,`, `-`, `:`, `?`]) {
				mut e := k
				for e < t.len && t[e] !in [` `, `\t`, `,`, `]`, `}`] { e++ }
				return yaml_unsupported(i, k, '`${t[k..e]}` — a `%TAG !!` directive re-binds the secondary handle, so this is a foreign tag, outside the CX YAML subset (conversions.md §5.0)')
			}
		}
	}
}

// yaml_resolve_core_handles rewrites a tag under a named handle that the
// document's `%TAG` binds to the core schema's prefix into its `!!` shorthand
// (`%TAG !yaml! tag:yaml.org,2002:` then `!yaml!str` is `!!str` — the same
// tag, YAML 1.2 §6.8.2; U3C3, cx-examples#319). Only a tag position outside
// quotes is rewritten, as yaml_refuse_rebound_tags reads them.
fn yaml_resolve_core_handles(mut lines []string, seg YSegment) {
	for i := seg.start; i < seg.end; i++ {
		t := lines[i]
		mut out := []u8{cap: t.len}
		mut quote := u8(0)
		mut k := 0
		for k < t.len {
			c := t[k]
			if quote != 0 {
				out << c
				if quote == `"` && c == `\\` && k + 1 < t.len {
					out << t[k + 1]
					k += 2
					continue
				}
				if c == quote {
					quote = 0
				}
				k++
				continue
			}
			if c == `"` || c == `'` {
				quote = c
			} else if c == `#` && (k == 0 || t[k - 1] in [` `, `\t`]) {
				out << t[k..].bytes()
				break
			} else if c == `!` && (k == 0 || t[k - 1] in [` `, `\t`, `[`, `{`, `,`, `-`, `:`, `?`]) {
				mut hit := ''
				for h in seg.core_handles {
					if t[k..].starts_with(h) {
						hit = h
						break
					}
				}
				if hit.len > 0 {
					out << `!`
					out << `!`
					k += hit.len
					continue
				}
			}
			out << c
			k++
		}
		lines[i] = out.bytestr()
	}
}

fn yaml_segment_has_content(all []string, start int, end int) bool {
	for i := start; i < end; i++ {
		if !yaml_is_blank(all[i]) {
			return true
		}
	}
	return false
}

// yaml_parse_segment reads ONE document and refuses any trailing content the
// document's own structure could not hold — the whole-input check the reader
// never had (`a: 1` followed by a stray `oops` used to drop the stray line).
fn yaml_parse_segment(mut lines []string, seg YSegment) !Document {
	if seg.rebound {
		yaml_refuse_rebound_tags(lines, seg)!
	}
	if seg.core_handles.len > 0 {
		yaml_resolve_core_handles(mut lines, seg)
	}
	if seg.marker_line && seg.start < seg.end {
		// a block mapping cannot start on the `---` line (YAML 1.2 §9.1.3: the
		// marker line holds a scalar, a flow node or node properties; CXX2
		// `--- &anchor a: b`)
		mut ft := yaml_strip_comment(lines[seg.start].trim_space())
		if _, ar := yaml_strip_anchor(ft) {
			ft = ar
		}
		if _, tr := yaml_split_tag(ft) {
			ft = tr
		}
		if ft.len > 0 && ft[0] !in [`"`, `'`, `[`, `{`] {
			_, _, is_key := yaml_split_key(ft)
			if is_key {
				return yaml_malformed(seg.start, 0, 'a block mapping cannot start on the document start line (`--- ${ft}`) — YAML 1.2 §9.1.3')
			}
		}
	}
	mut r := YReader{ lines: lines, pos: seg.start, limit: seg.end }
	for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
	// an empty document is null (YAML 1.2 §9.1.3): `---` alone is one
	// document holding null, as `[$yaml:parse '---']` answers — parse-many
	// read it as an empty document (cx-private#1881 §5)
	val := if r.pos >= r.limit { JV(JVNull{}) } else { r.parse_block(0)! }
	for r.pos < r.limit && yaml_is_blank(r.lines[r.pos]) { r.pos++ }
	if r.pos < r.limit {
		return yaml_malformed(r.pos, yaml_indent(r.lines[r.pos]), 'trailing content that no open collection can hold')
	}
	// #4: import losslessly to the native value model (Map/Array/scalars),
	// matching the JSON codec — not synthesized elements. No XML namespaces in
	// YAML, so resolve_namespaces is not run on the value-model doc.
	//
	// #475: then reconstruct the reserved lossless-structure shapes
	// (conversions.md §5.1) — `$tag` envelopes, `$doc`, the `cx:seq` /
	// `cx:raw` / `cx:entity` / typed `cx:T` carriers, the `cx:key-type`
	// sidecar and `cx:k:` key escapes — unconditionally, the same reserved-
	// namespace contract as the JSON importer.
	root := apply_lossless_structure(jv_to_value_node(val))
	return Document{
		elements: lossless_root_to_elements(root)
	}
}

// parse_yaml reads a SINGLE-document YAML source. A `---` stream is refused
// here rather than silently merged (audit F10); read those through
// parse_yaml_cx / the codec surface, which returns the document stream.
pub fn parse_yaml(src0 string) !Document {
	src := codec_text_boundary("YAML", src0)!
	mut lines := src.split_into_lines()
	segs := yaml_split_documents(mut lines)!
	if segs.len == 0 { return Document{} }
	if segs.len > 1 {
		return yaml_unsupported(segs[1].start, 0, 'this entry point reads ONE document; the source is a multi-document (`---`) stream — read it through the yaml codec, which returns the whole stream')
	}
	return yaml_parse_segment(mut lines, segs[0])
}

pub fn parse_yaml_cx(src0 string) !ParseResult {
	src := codec_text_boundary("YAML", src0)!
	mut lines := src.split_into_lines()
	segs := yaml_split_documents(mut lines)!
	if segs.len == 0 {
		return ParseResult{ is_multi: false, single: Document{} }
	}
	if segs.len == 1 {
		return ParseResult{ is_multi: false, single: yaml_parse_segment(mut lines, segs[0])! }
	}
	mut docs := []Document{}
	for seg in segs {
		docs << yaml_parse_segment(mut lines, seg)!
	}
	return ParseResult{ is_multi: true, multi: docs }
}

// yaml_core_float_shape reports whether `t` is a YAML 1.2 core-schema float
// spelling — `[-+]? ( \. [0-9]+ | [0-9]+ ( \. [0-9]* )? ) ( [eE] [-+]? [0-9]+ )?`
// — the shape the reader types as a float and the writer quotes a string of.
// A token with no mantissa digit (`e5`, `.e1`, `e+1`) or no exponent digit
// (`1e`) is a plain string, never the 0.0 strconv.atof64 leniently answers
// (cx-core-data#30: the YAML twin of cx-private#1776 bug 1).
fn yaml_core_float_shape(t string) bool {
	mut i := 0
	if i < t.len && (t[i] == `-` || t[i] == `+`) {
		i++
	}
	mut int_digits := 0
	for i < t.len && t[i].is_digit() {
		i++
		int_digits++
	}
	mut frac_digits := 0
	if i < t.len && t[i] == `.` {
		i++
		for i < t.len && t[i].is_digit() {
			i++
			frac_digits++
		}
		if int_digits == 0 && frac_digits == 0 {
			return false
		}
	} else if int_digits == 0 {
		return false
	}
	if int_digits == 0 && frac_digits == 0 {
		return false
	}
	if i < t.len && (t[i] == `e` || t[i] == `E`) {
		i++
		if i < t.len && (t[i] == `-` || t[i] == `+`) {
			i++
		}
		mut exp_digits := 0
		for i < t.len && t[i].is_digit() {
			i++
			exp_digits++
		}
		if exp_digits == 0 {
			return false
		}
	}
	return i == t.len
}
