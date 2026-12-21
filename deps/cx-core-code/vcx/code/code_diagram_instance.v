module code

import cx
import strconv

// code_diagram_instance.v — the `instance` VIEW of `cx code-diagram`
// (cx-private#987): the occurrence graph the playground draws in its Graph
// pane under "instance" — every element / directive OCCURRENCE in document
// order as one box, nested under the box of the occurrence that contains
// it, its attributes (and a lone scalar body) as a name│value table, an
// operator-headed element (`[>= $score 80]`) as `head arg arg` on its
// caption. It is the same mermaid text, byte for byte, that the playground's
// buildInstanceGraph (scripts/gen_guide/playground/playground.js in the
// front door) emits for the same source and detail level: the walk reads
// the same `cx_code_tree` JSON contract (cx.code_tree), so the two can be
// compared on any input, and the playground can call this export instead of
// carrying a second copy.
//
// The rungs: `min` draws the occurrence names and their nesting only;
// `compact` caps each table at INSTANCE_ROW_CAP rows and each caption at
// INSTANCE_ARG_CAP arguments and says how many it withheld; `full` shows
// everything. Every rung draws at most INSTANCE_NODE_CAP boxes and says
// "showing N of M" past it. Values print as the playground prints them —
// strings quoted and clipped at INSTANCE_VALUE_CAP characters, numbers and
// booleans bare (in JavaScript's Number spelling, since that is what the
// playground's JSON.parse produces), atoms as `:name`, a `$ref` argument
// bare.

const instance_node_cap = 200
const instance_value_cap = 48
const instance_row_cap = 10
const instance_arg_cap = 4
const instance_word_operator_heads = ['and', 'or', 'not', 'union', 'intersect', 'except']

// ── the tree JSON, as the playground's JSON.parse reads it ────────────────

enum TjKind {
	null_
	boolean
	number
	str
	arr
	obj
}

struct Tj {
	kind  TjKind
	b     bool
	num   string // the number's JSON text, verbatim
	s     string
	items []Tj
	keys  []string
	vals  []Tj
}

fn (t Tj) get(k string) ?Tj {
	for i, key in t.keys {
		if key == k {
			return t.vals[i]
		}
	}
	return none
}

fn (t Tj) str_of(k string) string {
	v := t.get(k) or { return '' }
	return if v.kind == .str { v.s } else { tj_js_string(v) }
}

struct TjParser {
	src string
mut:
	pos int
}

fn (mut p TjParser) ws() {
	for p.pos < p.src.len && p.src[p.pos] in [` `, `\t`, `\n`, `\r`] {
		p.pos++
	}
}

fn (mut p TjParser) value() !Tj {
	p.ws()
	if p.pos >= p.src.len {
		return error('code-diagram instance: truncated tree JSON')
	}
	c := p.src[p.pos]
	if c == `{` {
		p.pos++
		mut keys := []string{}
		mut vals := []Tj{}
		p.ws()
		if p.pos < p.src.len && p.src[p.pos] == `}` {
			p.pos++
			return Tj{
				kind: .obj
			}
		}
		for {
			p.ws()
			k := p.string_lit()!
			p.ws()
			if p.pos >= p.src.len || p.src[p.pos] != `:` {
				return error('code-diagram instance: expected `:` in tree JSON')
			}
			p.pos++
			v := p.value()!
			keys << k
			vals << v
			p.ws()
			if p.pos < p.src.len && p.src[p.pos] == `,` {
				p.pos++
				continue
			}
			if p.pos < p.src.len && p.src[p.pos] == `}` {
				p.pos++
				break
			}
			return error('code-diagram instance: expected `,` or `}` in tree JSON')
		}
		return Tj{
			kind: .obj
			keys: keys
			vals: vals
		}
	}
	if c == `[` {
		p.pos++
		mut items := []Tj{}
		p.ws()
		if p.pos < p.src.len && p.src[p.pos] == `]` {
			p.pos++
			return Tj{
				kind: .arr
			}
		}
		for {
			items << p.value()!
			p.ws()
			if p.pos < p.src.len && p.src[p.pos] == `,` {
				p.pos++
				continue
			}
			if p.pos < p.src.len && p.src[p.pos] == `]` {
				p.pos++
				break
			}
			return error('code-diagram instance: expected `,` or `]` in tree JSON')
		}
		return Tj{
			kind:  .arr
			items: items
		}
	}
	if c == `"` {
		return Tj{
			kind: .str
			s:    p.string_lit()!
		}
	}
	if p.src[p.pos..].starts_with('true') {
		p.pos += 4
		return Tj{
			kind: .boolean
			b:    true
		}
	}
	if p.src[p.pos..].starts_with('false') {
		p.pos += 5
		return Tj{
			kind: .boolean
		}
	}
	if p.src[p.pos..].starts_with('null') {
		p.pos += 4
		return Tj{
			kind: .null_
		}
	}
	start := p.pos
	for p.pos < p.src.len && p.src[p.pos] in [`-`, `+`, `.`, `e`, `E`, `0`, `1`, `2`, `3`, `4`,
		`5`, `6`, `7`, `8`, `9`] {
		p.pos++
	}
	if p.pos == start {
		return error('code-diagram instance: unexpected byte in tree JSON')
	}
	return Tj{
		kind: .number
		num:  p.src[start..p.pos]
	}
}

fn (mut p TjParser) string_lit() !string {
	if p.pos >= p.src.len || p.src[p.pos] != `"` {
		return error('code-diagram instance: expected a string in tree JSON')
	}
	p.pos++
	mut sb := []u8{}
	for p.pos < p.src.len {
		c := p.src[p.pos]
		if c == `"` {
			p.pos++
			return sb.bytestr()
		}
		if c == `\\` && p.pos + 1 < p.src.len {
			e := p.src[p.pos + 1]
			p.pos += 2
			match e {
				`n` { sb << `\n` }
				`t` { sb << `\t` }
				`r` { sb << `\r` }
				`b` { sb << 8 }
				`f` { sb << 12 }
				`u` {
					if p.pos + 4 > p.src.len {
						return error('code-diagram instance: short \\u escape')
					}
					mut cp := u32(strconv.parse_uint(p.src[p.pos..p.pos + 4], 16, 32) or { 0 })
					p.pos += 4
					// a surrogate pair is one code point
					if cp >= 0xD800 && cp < 0xDC00 && p.pos + 6 <= p.src.len
						&& p.src[p.pos] == `\\` && p.src[p.pos + 1] == `u` {
						lo := u32(strconv.parse_uint(p.src[p.pos + 2..p.pos + 6], 16, 32) or { 0 })
						if lo >= 0xDC00 && lo < 0xE000 {
							cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
							p.pos += 6
						}
					}
					sb << rune(cp).str().bytes()
				}
				else { sb << e }
			}
			continue
		}
		sb << c
		p.pos++
	}
	return error('code-diagram instance: unterminated string in tree JSON')
}

// tj_js_number: JavaScript's String(Number(text)) for a JSON number — an
// integral value below 1e21 prints with no fraction (`2.0` → `2`), any other
// in the shortest spelling that reads back (`2.50` → `2.5`).
fn tj_js_number(text string) string {
	if !text.contains('.') && !text.contains('e') && !text.contains('E') {
		mut t := text
		neg := t.starts_with('-')
		if neg {
			t = t[1..]
		}
		t = t.trim_left('0')
		if t == '' {
			return '0'
		}
		return if neg { '-' + t } else { t }
	}
	f := strconv.atof64(text) or { return text }
	if f == 0 {
		return '0'
	}
	if f == f64(i64(f)) && (if f < 0 { -f } else { f }) < 1e21 {
		return i64(f).str()
	}
	return strconv.f64_to_str_l(f).trim_right('0').trim_right('.')
}

fn tj_js_string(v Tj) string {
	return match v.kind {
		.null_ { 'null' }
		.boolean { if v.b { 'true' } else { 'false' } }
		.number { tj_js_number(v.num) }
		.str { v.s }
		else { '' }
	}
}

// ── the graph ─────────────────────────────────────────────────────────────

fn tj_is_atom(s string) bool {
	if s.len < 2 || s[0] != `:` {
		return false
	}
	if !(s[1].is_letter() || s[1] == `_`) {
		return false
	}
	for c in s[2..] {
		if !(c.is_letter() || c.is_digit() || c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

fn tj_is_ref(s string) bool {
	if s.len < 2 || s[0] != `$` {
		return false
	}
	if !(s[1].is_letter() || s[1] == `_`) {
		return false
	}
	for c in s[2..] {
		if !(c.is_letter() || c.is_digit() || c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

// the playground slices a string in UTF-16 code units; this clips in the
// same units so a value past the BMP is cut where the playground cuts it.
fn tj_clip(s string) string {
	units := s.runes().map(if it > 0xFFFF { 2 } else { 1 })
	mut total := 0
	for u in units {
		total += u
	}
	if total <= instance_value_cap {
		return s
	}
	mut out := []rune{}
	mut n := 0
	for r in s.runes() {
		w := if r > 0xFFFF { 2 } else { 1 }
		if n + w > instance_value_cap - 1 {
			break
		}
		out << r
		n += w
	}
	return out.string() + '…'
}

fn instance_value_text(v Tj) string {
	match v.kind {
		.null_ {
			return 'null'
		}
		.number, .boolean {
			return tj_js_string(v)
		}
		else {}
	}
	s := tj_js_string(v)
	if tj_is_atom(s) {
		return s
	}
	return "'${tj_clip(s)}'"
}

fn instance_arg_text(v Tj) string {
	if v.kind == .str && tj_is_ref(v.s) {
		return v.s
	}
	return instance_value_text(v)
}

fn tj_is_identifier_name(n string) bool {
	if n.len == 0 || !(n[0].is_letter() || n[0] == `_`) {
		return false
	}
	for c in n[1..] {
		if !(c.is_letter() || c.is_digit() || c in [`_`, `:`, `.`, `-`]) {
			return false
		}
	}
	return true
}

fn instance_is_operator_head(n string) bool {
	if n == '' || n == '_' {
		return false
	}
	return n in instance_word_operator_heads || !tj_is_identifier_name(n)
}

fn tj_children(node Tj) []Tj {
	kids := node.get('children') or { return []Tj{} }
	return if kids.kind == .arr { kids.items } else { []Tj{} }
}

fn tj_name(node Tj) string {
	n := node.str_of('name')
	return if n == '' { '_' } else { n }
}

fn tj_kind(node Tj) string {
	return node.str_of('kind')
}

fn instance_operator_caption(node Tj, level string) string {
	head := tj_name(node)
	if level == 'min' {
		return head
	}
	mut args := []string{}
	for c in tj_children(node) {
		if c.kind != .obj {
			continue
		}
		k := tj_kind(c)
		if k == 'element' || k == 'directive' {
			args << '[' + (if k == 'directive' { '?' } else { '' }) + tj_name(c) + ']'
		} else if k == 'attribute' {
			v := c.get('value') or { Tj{} }
			args << c.str_of('name') + '=' + instance_value_text(v)
		} else {
			v := c.get('value') or { Tj{} }
			args << instance_arg_text(v)
		}
	}
	if args.len == 0 {
		return head
	}
	cap := if level == 'full' { args.len } else { instance_arg_cap }
	mut shown := args[..(if cap < args.len { cap } else { args.len })].clone()
	hidden := args.len - shown.len
	if hidden > 0 {
		shown << '(+${hidden})'
	}
	return head + ' ' + shown.join(' ')
}

struct InstanceRow {
	k         string
	v         string
	synthetic bool
	overflow  bool
}

fn instance_rows(node Tj, level string) []InstanceRow {
	if level == 'min' {
		return []InstanceRow{}
	}
	if tj_kind(node) == 'element' && instance_is_operator_head(tj_name(node)) {
		return []InstanceRow{}
	}
	mut rows := []InstanceRow{}
	mut elems := 0
	mut usable := []Tj{}
	for c in tj_children(node) {
		if c.kind != .obj {
			continue
		}
		k := tj_kind(c)
		if k == 'attribute' {
			v := c.get('value') or { Tj{} }
			rows << InstanceRow{
				k: c.str_of('name')
				v: instance_value_text(v)
			}
		} else if k == 'element' || k == 'directive' {
			elems++
		} else if k == 'scalar' || k == 'text' {
			v := c.get('value') or { continue }
			if v.kind == .null_ || (v.kind == .str && v.s == '') {
				continue
			}
			usable << c
		}
	}
	if usable.len == 1 && elems == 0 {
		only := usable[0]
		v := only.get('value') or { Tj{} }
		rows << InstanceRow{
			k:         tj_kind(only)
			v:         instance_value_text(v)
			synthetic: true
		}
	}
	if level == 'full' || rows.len <= instance_row_cap {
		return rows
	}
	mut shown := rows[..instance_row_cap].clone()
	shown << InstanceRow{
		k:        '+${rows.len - instance_row_cap} more'
		overflow: true
	}
	return shown
}

fn instance_html_text(s string) string {
	mut out := s.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').replace('"',
		'&quot;')
	// a run of CR / LF / TAB is ONE space
	mut b := []u8{}
	mut in_ws := false
	for c in out.bytes() {
		if c in [`\r`, `\n`, `\t`] {
			if !in_ws {
				b << ` `
			}
			in_ws = true
			continue
		}
		in_ws = false
		b << c
	}
	return b.bytestr().replace('#', '#35;')
}

fn instance_node_html(node Tj, level string) string {
	if tj_kind(node) == 'element' && instance_is_operator_head(tj_name(node)) {
		c := instance_operator_caption(node, level)
		return "<span class='cxp-itbl-op'>${instance_html_text(c)}</span>"
	}
	title := (if tj_kind(node) == 'directive' { '?' } else { '' }) + tj_name(node)
	rows := instance_rows(node, level)
	if rows.len == 0 {
		return "<span class='cxp-itbl-name'>${instance_html_text(title)}</span>"
	}
	mut body := []string{}
	for r in rows {
		cls := if r.overflow {
			'cxp-itbl-more'
		} else if r.synthetic {
			'cxp-itbl-syn'
		} else {
			''
		}
		body << "<tr class='${cls}'><td class='cxp-itbl-k'>${instance_html_text(r.k)}</td><td class='cxp-itbl-v'>${instance_html_text(r.v)}</td></tr>"
	}
	return "<table class='cxp-itbl'><tr><th colspan='2'>${instance_html_text(title)}</th></tr>" +
		body.join('') + '</table>'
}

fn instance_mermaid_label(s string) string {
	mut out := s.replace('#', '#35;').replace('"', '#quot;').replace('<', '#lt;').replace('>',
		'#gt;').replace('[', '#91;').replace(']', '#93;').replace('(', '#40;').replace(')',
		'#41;').replace('{', '#123;').replace('}', '#125;')
	mut b := []u8{}
	mut in_nl := false
	for c in out.bytes() {
		if c in [`\r`, `\n`] {
			if !in_nl {
				b << ` `
			}
			in_nl = true
			continue
		}
		in_nl = false
		b << c
	}
	return b.bytestr()
}

struct InstanceWalk {
	level string
mut:
	lines  []string
	total  int
	drawn  int
	id_seq int
}

fn (mut w InstanceWalk) walk(node Tj, parent_id string) {
	if node.kind != .obj {
		return
	}
	mut child_parent := parent_id
	k := tj_kind(node)
	if k == 'element' || k == 'directive' {
		w.total++
		if w.drawn < instance_node_cap {
			my_id := 'i${w.id_seq}'
			w.id_seq++
			w.drawn++
			w.lines << '  ${my_id}["${instance_node_html(node, w.level)}"]'
			if parent_id != '' {
				w.lines << '  ${parent_id} --> ${my_id}'
			}
			child_parent = my_id
		} else {
			child_parent = ''
		}
	}
	for c in tj_children(node) {
		w.walk(c, child_parent)
	}
}

// instance_graph_from_tree — the graph for one `cx_code_tree` JSON document.
pub fn instance_graph_from_tree(tree_json string, level CodeDiagramLevel) !string {
	mut p := TjParser{
		src: tree_json
	}
	root := p.value()!
	if root.kind != .obj {
		return ''
	}
	mut w := InstanceWalk{
		level: code_diagram_level_str(level)
		lines: ['flowchart TD']
	}
	w.walk(root, '')
	if w.total == 0 {
		return 'flowchart TD\n  i0["(no element occurrences to graph)"]'
	}
	if w.total > w.drawn {
		w.lines << '  cap["${instance_mermaid_label('showing ${w.drawn} of ${w.total} element occurrences (node cap ${instance_node_cap})')}"]'
	}
	return w.lines.join('\n')
}

// instance_graph — the `instance` view: the source's tree, as the
// playground's Tree pane reads it, drawn as its occurrence graph.
pub fn instance_graph(source string, level CodeDiagramLevel) !string {
	return instance_graph_from_tree(cx.code_tree(source)!, level)!
}
