module cx

import strings

// ── Markdown Emitter ──────────────────────────────────────────────────────────
//
// CX AST → Markdown output.
// Entry points: emit_md(doc Document) string
//               emit_md_docs(docs []Document) string
//
// ── Builder sink (#1242 "Agent B") ────────────────────────────────────────────
// Same shape as emitter_semantic.v: the whole document is written into ONE
// strings.Builder owned by the public entry points instead of accumulating a
// `[]string` of fragments that is joined at the end. The byte sequence written
// is exactly the byte sequence the old `out.join('')` produced.
//
// md_table_cell / md_table_cell_escape / md_render_scalar / md_render_inline_*
// deliberately stay string-returning: their results are used as VALUES (a cell
// rendering is escaped before it is written), not merely appended.

const md_sb_cap = 4096

pub fn emit_md(doc Document) string {
	mut b := strings.new_builder(md_sb_cap)
	md_write_doc(doc, mut b)
	return b.str()
}

pub fn emit_md_docs(docs []Document) string {
	mut b := strings.new_builder(md_sb_cap)
	for i, d in docs {
		if i > 0 {
			b.write_string('\n---\n')
		}
		md_write_doc(d, mut b)
	}
	return b.str()
}

// md_write_doc writes one document's markdown image and drops the trailing
// newline run the block writers append — the builder-side spelling of the old
// `out.join('').trim_right('\n')`.
fn md_write_doc(doc Document, mut b strings.Builder) {
	start := b.len
	for n in doc.prolog {
		if n.is_comment_node() { continue }
	}
	for n in doc.elements {
		emit_md_top(n, mut b)
	}
	sb_trim_trailing_nl(mut b, start)
}

fn emit_md_top(n Node, mut b strings.Builder) {
	match n.kind() {
		.element {
			e := n.element()
			if e.name == 'doc' || e.name == 'article' {
				if e.attrs.len > 0 {
					emit_md_yaml_frontmatter(e.attrs, mut b)
				}
				for child in e.items {
					emit_md_block(child, mut b)
				}
			} else {
				emit_md_block(n, mut b)
			}
		}
		else {
			emit_md_block(n, mut b)
		}
	}
}

fn emit_md_block(n Node, mut b strings.Builder) {
	match n.kind() {
		.element {
			e := n.element()
			// `[table]` block (#443, conversions.md §7): the table payload
			// lives in the pooled `table` field, NOT in `items` — without
			// this arm a table-bearing element fell through to the
			// unknown-element comment and every column and row was dropped.
			// Renders as a GFM pipe table; markdown is typed-lossy, so the
			// column types and the wrapper element name are dropped (same
			// convention as the collection-literal wrapper below).
			if td := e.table_opt() {
				emit_md_pipe_table(td, mut b)
				return
			}
			match e.name {
				'h1' { md_write_heading('# ', e.items, mut b) }
				'h2' { md_write_heading('## ', e.items, mut b) }
				'h3' { md_write_heading('### ', e.items, mut b) }
				'h4' { md_write_heading('#### ', e.items, mut b) }
				'h5' { md_write_heading('##### ', e.items, mut b) }
				'h6' { md_write_heading('###### ', e.items, mut b) }
				'p'  { md_write_heading('', e.items, mut b) }
				'blockquote' { md_write_heading('> ', e.items, mut b) }
				'hr' { b.write_string('---\n\n') }
				'br' { b.write_u8(`\n`) }
				'ul' {
					for child in e.items {
						if child.is_element() {
							ce := child.element()
							if ce.name == 'li' {
								b.write_string('- ')
								md_write_children_inline(ce.items, mut b)
								b.write_u8(`\n`)
							}
						}
					}
					b.write_u8(`\n`)
				}
				'ol' {
					mut num := 1
					for child in e.items {
						if child.is_element() {
							ce := child.element()
							if ce.name == 'li' {
								b.write_string(num.str())
								b.write_string('. ')
								md_write_children_inline(ce.items, mut b)
								b.write_u8(`\n`)
								num++
							}
						}
					}
					b.write_u8(`\n`)
				}
				'code' {
					has_block := e.items.any(it.is_block_content_node() || it.is_raw_text_node())
					if has_block {
						lang := find_attr_value(e.attrs, 'lang') or { '' }
						for item in e.items {
							if item.is_block_content_node() {
								md_write_fence_open(lang, mut b)
								md_write_block_content_text(item.block_content_node(), mut b)
								md_write_fence_close(mut b)
							} else if item.is_raw_text_node() {
								md_write_fence_open(lang, mut b)
								b.write_string(item.raw_text_node().value)
								md_write_fence_close(mut b)
							}
						}
					} else if e.items.len == 1 {
						// Multi-line scalar/text body (e.g. a $-bound string
						// from a CX program's `[code $s]` yield) → block-code
						// fence. Single-line falls through to inline `code`.
						first := e.items[0]
						body_str := if first.is_scalar_node() {
							scalar_value_str(first.scalar_node().value)
						} else if first.is_text_node() {
							first.text_node().value
						} else {
							''
						}
						if body_str.contains('\n') {
							lang := find_attr_value(e.attrs, 'lang') or { '' }
							md_write_fence_open(lang, mut b)
							b.write_string(body_str)
							md_write_fence_close(mut b)
						} else {
							md_write_inline_code(e.items, mut b)
						}
					} else {
						md_write_inline_code(e.items, mut b)
					}
				}
				'pre' {
					// `[pre [code …]]` is the standard block-code wrapper; the
					// inner `[code …]` carries the language attr. Delegate
					// each child to the block emitter so the code arm above
					// produces a fenced block.
					for child in e.items {
						emit_md_block(child, mut b)
					}
				}
				'a' {
					href := find_attr_value(e.attrs, 'href') or { '' }
					b.write_u8(`[`)
					md_write_children_inline(e.items, mut b)
					b.write_string('](')
					b.write_string(href)
					b.write_string(')\n\n')
				}
				'img' {
					src := find_attr_value(e.attrs, 'src') or { '' }
					alt := find_attr_value(e.attrs, 'alt') or { '' }
					b.write_string('![')
					b.write_string(alt)
					b.write_string('](')
					b.write_string(src)
					b.write_string(')\n\n')
				}
				'table' {
					for item in e.items {
						if item.is_block_content_node() {
							md_write_block_content_text(item.block_content_node(), mut b)
							b.write_u8(`\n`)
						} else if item.is_raw_text_node() {
							b.write_string(item.raw_text_node().value)
							b.write_u8(`\n`)
						}
					}
					b.write_u8(`\n`)
				}
				'doc', 'article' {
					if e.attrs.len > 0 {
						emit_md_yaml_frontmatter(e.attrs, mut b)
					}
					for child in e.items {
						emit_md_block(child, mut b)
					}
				}
				'strong', 'b', 'em', 'i', 'del', 's', 'c',
				'sub', 'sup', 'u' {
					md_write_inline(n, mut b)
					b.write_string('\n\n')
				}
				else {
					// an unknown element whose body is one
					// or more collection literals renders the collection
					// directly (sequence/array → bulleted list, map →
					// definition list). The wrapper element name is
					// dropped in MD since MD has no generic element
					// shape to map it to.
					if e.attrs.len == 0 && e.items.len > 0
						&& e.items.all(it.is_sequence_node() || it.is_array_node() || it.is_map_node()) {
						for item in e.items {
							emit_md_block(item, mut b)
						}
					} else {
						b.write_string('<!-- [')
						md_write_unknown_element(e, mut b)
						b.write_string('] -->\n\n')
					}
				}
			}
		}
		.text_node {
			v := n.text_node().value.trim_space()
			if v.len > 0 {
				b.write_string(v)
				b.write_string('\n\n')
			}
		}
		.comment_node {
			b.write_string('<!--')
			b.write_string(n.comment_node().value)
			b.write_string('-->\n\n')
		}
		// sequence/array render as bulleted lists; maps
		// render as definition lists. Block position uses indented forms.
		.sequence_node { emit_md_collection_list(n.sequence_node().items, mut b) }
		.array_node    { emit_md_collection_list(n.array_node().items, mut b) }
		.map_node      { emit_md_collection_deflist(n.map_node().entries(), mut b) }
		.iterator_node {
			// materialize then render as a bulleted list,
			// matching SequenceNode's md projection.
			emit_md_collection_list(iterator_to_sequence(n.iterator_node()).items, mut b)
		}
		else {}
	}
}

// md_write_heading writes `prefix` + the inline rendering of `items` + the
// blank-line terminator — the shared shape of the h1…h6 / p / blockquote arms.
fn md_write_heading(prefix string, items []Node, mut b strings.Builder) {
	b.write_string(prefix)
	md_write_children_inline(items, mut b)
	b.write_string('\n\n')
}

fn md_write_inline_code(items []Node, mut b strings.Builder) {
	b.write_string('\`')
	md_write_children_inline(items, mut b)
	b.write_string('\`\n\n')
}

fn md_write_fence_open(lang string, mut b strings.Builder) {
	b.write_string('\`\`\`')
	b.write_string(lang)
	b.write_u8(`\n`)
}

fn md_write_fence_close(mut b strings.Builder) {
	b.write_string('\n\`\`\`\n\n')
}

// emit_md_pipe_table renders a TableData payload as a GFM pipe table
// (#443, conversions.md §7): header row from the declared column names,
// `---` separator row, then one row per data row with cells in column
// order. Null cells render empty (typed-lossy: null and the empty string
// coincide in MD); collection cells use the inline collection rendering.
fn emit_md_pipe_table(td TableData, mut b strings.Builder) {
	if td.cols.len == 0 {
		return
	}
	b.write_string('| ')
	for i, col in td.cols {
		if i > 0 {
			b.write_string(' | ')
		}
		b.write_string(md_table_cell_escape(col.name))
	}
	b.write_string(' |\n| ')
	for i, _ in td.cols {
		if i > 0 {
			b.write_string(' | ')
		}
		b.write_string('---')
	}
	b.write_string(' |\n')
	for row in td.rows {
		b.write_string('| ')
		for i, cell in row {
			if i > 0 {
				b.write_string(' | ')
			}
			b.write_string(md_table_cell(cell))
		}
		b.write_string(' |\n')
	}
	b.write_u8(`\n`)
}

// md_table_cell renders one table cell for the pipe-table body.
fn md_table_cell(v TableCellValue) string {
	return match v {
		NullValue    { '' }
		bool         { if v { 'true' } else { 'false' } }
		i64          { v.str() }
		f64          { format_float(v) }
		string       { md_table_cell_escape(v) }
		ArrayNode    { md_table_cell_escape(md_render_inline_list(v.items)) }
		SequenceNode { md_table_cell_escape(md_render_inline_list(v.items)) }
		MapNode      { md_table_cell_escape(md_render_inline_map(v.entries())) }
	}
}

// md_table_cell_escape makes arbitrary text safe inside a pipe-table
// cell: `|` delimits cells and a newline ends the row, so both must be
// neutralized (backslash first so the escapes themselves survive).
fn md_table_cell_escape(s string) string {
	return s.replace('\\', '\\\\').replace('|', '\\|').replace('\n', '<br>')
}

fn emit_md_collection_list(items []Node, mut b strings.Builder) {
	for item in items {
		b.write_string('- ')
		md_write_collection_value(item, mut b)
		b.write_u8(`\n`)
	}
	b.write_u8(`\n`)
}

fn emit_md_collection_deflist(entries []MapEntry, mut b strings.Builder) {
	for entry in entries {
		b.write_string(scalar_value_str(entry.key_value))
		b.write_string('\n: ')
		md_write_collection_value(entry.value, mut b)
		b.write_string('\n\n')
	}
}

// md_write_collection_value writes a value (scalar / nested collection /
// element) inline within a bullet or definition-list term.
fn md_write_collection_value(n Node, mut b strings.Builder) {
	match n.kind() {
		.scalar_node   { b.write_string(md_render_scalar(n.scalar_node())) }
		.text_node     { md_write_escape_text(n.text_node().value, mut b) }
		.raw_text_node { b.write_string(n.raw_text_node().value) }
		.entity_ref_node { b.write_string(entity_ref_str(n.entity_ref_node().name)) }
		.sequence_node { md_write_inline_list(n.sequence_node().items, mut b) }
		.array_node    { md_write_inline_list(n.array_node().items, mut b) }
		.map_node      { md_write_inline_map(n.map_node().entries(), mut b) }
		.iterator_node { md_write_inline_list(iterator_to_sequence(n.iterator_node()).items, mut b) }
		.element       { md_write_inline(n, mut b) }
		else           {}
	}
}

fn md_write_inline_list(items []Node, mut b strings.Builder) {
	b.write_u8(`[`)
	for i, item in items {
		if i > 0 {
			b.write_string(', ')
		}
		md_write_collection_value(item, mut b)
	}
	b.write_u8(`]`)
}

fn md_render_inline_list(items []Node) string {
	mut b := strings.new_builder(64)
	md_write_inline_list(items, mut b)
	return b.str()
}

fn md_write_inline_map(entries []MapEntry, mut b strings.Builder) {
	b.write_u8(`{`)
	for i, entry in entries {
		if i > 0 {
			b.write_string(', ')
		}
		b.write_string(scalar_value_str(entry.key_value))
		b.write_string(': ')
		md_write_collection_value(entry.value, mut b)
	}
	b.write_u8(`}`)
}

fn md_render_inline_map(entries []MapEntry) string {
	mut b := strings.new_builder(64)
	md_write_inline_map(entries, mut b)
	return b.str()
}

fn md_render_scalar(s ScalarNode) string {
	// bytes → base64 text (conversions.md §0.2 MD column, #458). MD has no
	// type protocol, so this is one-way: the base64 text re-imports as a
	// plain string (documented import gap).
	if s.data_type == .bytes_type {
		if s.value.is_string() {
			return bytes_hex_to_base64(s.value.string_value())
		}
	}
	return match s.value.kind() {
		.int_kind    { s.value.int_value().str() }
		.float_kind  { format_float(s.value.float_value()) }
		.bool_kind   { if s.value.bool_value() { 'true' } else { 'false' } }
		.null_kind   { 'null' }
		.string_kind { s.value.string_value() }
	}
}

fn md_write_children_inline(items []Node, mut b strings.Builder) {
	for item in items {
		md_write_inline(item, mut b)
	}
}

fn md_write_inline(n Node, mut b strings.Builder) {
	match n.kind() {
		.text_node {
			md_write_escape_text(n.text_node().value, mut b)
		}
		.element {
			e := n.element()
			match e.name {
				'strong', 'b' { md_write_wrapped('**', e.items, '**', mut b) }
				'em', 'i'     { md_write_wrapped('*', e.items, '*', mut b) }
				'del', 's'    { md_write_wrapped('~~', e.items, '~~', mut b) }
				'sub'         { md_write_wrapped('~', e.items, '~', mut b) }
				'sup'         { md_write_wrapped('^', e.items, '^', mut b) }
				'u'           { md_write_wrapped('<u>', e.items, '</u>', mut b) }
				'code', 'c'   { md_write_wrapped('\`', e.items, '\`', mut b) }
				'a' {
					href := find_attr_value(e.attrs, 'href') or { '' }
					b.write_u8(`[`)
					md_write_children_inline(e.items, mut b)
					b.write_string('](')
					b.write_string(href)
					b.write_u8(`)`)
				}
				'img' {
					src := find_attr_value(e.attrs, 'src') or { '' }
					alt := find_attr_value(e.attrs, 'alt') or { '' }
					b.write_string('![')
					b.write_string(alt)
					b.write_string('](')
					b.write_string(src)
					b.write_u8(`)`)
				}
				else {
					b.write_string('<!-- [')
					md_write_unknown_element(e, mut b)
					b.write_string('] -->')
				}
			}
		}
		.scalar_node {
			b.write_string(md_render_scalar(n.scalar_node()))
		}
		else {}
	}
}

fn md_write_wrapped(open string, items []Node, close string, mut b strings.Builder) {
	b.write_string(open)
	md_write_children_inline(items, mut b)
	b.write_string(close)
}

fn md_write_unknown_element(e Element, mut b strings.Builder) {
	b.write_string(e.name)
	if a := e.anchor() {
		b.write_string(' &')
		b.write_string(a)
	}
	if m := e.merge() {
		b.write_string(' *')
		b.write_string(m)
	}
	for attr in e.attrs {
		b.write_u8(` `)
		b.write_string(attr.name)
		b.write_u8(`:`)
		b.write_string(cx_quote_attr_if_needed(attr.str_value()))
	}
	if e.items.len > 0 {
		b.write_u8(` `)
		md_write_children_inline(e.items, mut b)
	}
}

fn md_write_block_content_text(bc BlockContentNode, mut b strings.Builder) {
	for item in bc.items {
		match item.kind() {
			.text_node    { b.write_string(item.text_node().value) }
			.raw_text_node {
				b.write_string('[#')
				b.write_string(item.raw_text_node().value)
				b.write_string('#]')
			}
			.element {
				start := b.len
				cx_emit_element(item.element(), 0, false, mut b)
				sb_trim_trailing_nl(mut b, start)
			}
			else {}
		}
	}
}

// md_write_escape_text writes `s` with every literal backslash doubled. The
// old byte-at-a-time `result += ch.ascii_str()` rebuilt the string once per
// byte; the byte sequence is unchanged (ascii_str is the byte verbatim).
fn md_write_escape_text(s string, mut b strings.Builder) {
	for i := 0; i < s.len; i++ {
		c := s[i]
		if c == `\\` {
			b.write_string('\\\\')
		} else {
			b.write_u8(c)
		}
	}
}

fn emit_md_yaml_frontmatter(attrs []Attribute, mut b strings.Builder) {
	b.write_string('---\n')
	for a in attrs {
		b.write_string(a.name)
		b.write_string(': ')
		b.write_string(a.str_value())
		b.write_u8(`\n`)
	}
	b.write_string('---\n\n')
}
