module cx

// ── Markdown → CX AST parser ──────────────────────────────────────────────────
//
// Entry point: pub fn parse_md_cx(src string) !ParseResult
//
// Block parsing is line-by-line state machine. Inline parsing uses a recursive
// marker-based approach. The result is wrapped in a doc element.

pub fn parse_md_cx(src0 string) !ParseResult {
	src := codec_text_boundary("MD", src0)!
	doc := parse_md_document(src)!
	return ParseResult{ single: doc, is_multi: false }
}

fn parse_md_document(src string) !Document {
	lines := src.split('\n')
	mut idx := 0

	// YAML frontmatter — only when a closing '---' or '...' exists after line 0
	mut fm_attrs := []Attribute{}
	has_fm_close := lines[1..].any(it.trim_space() == '---' || it.trim_space() == '...')
	if lines.len > 0 && lines[0].trim_space() == '---' && has_fm_close {
		idx = 1
		mut fm_lines := []string{}
		for idx < lines.len {
			line := lines[idx]
			idx++
			if line.trim_space() == '---' || line.trim_space() == '...' {
				break
			}
			fm_lines << line
		}
		fm_attrs = parse_yaml_frontmatter(fm_lines)
	}

	// Parse block elements
	mut block_nodes := []Node{}
	for idx < lines.len {
		node, new_idx := parse_md_block(lines, idx)
		idx = new_idx
		if node_val := node {
			block_nodes << node_val
		}
	}

	doc_elem := Element{
		name:  'doc'
		attrs: fm_attrs
		items: block_nodes
	}

	mut doc := Document{ elements: [mk_element(doc_elem)] }
	resolve_namespaces(mut doc)
	validate_reserved_ns_bindings(doc)!
	return doc
}

fn parse_yaml_frontmatter(lines []string) []Attribute {
	mut attrs := []Attribute{}
	for line in lines {
		colon_idx := line.index(':') or { continue }
		key := line[..colon_idx].trim_space()
		val := line[colon_idx + 1..].trim_space()
		if key.len > 0 {
			attrs << Attribute{ name: key, value: sv_of(val) }
		}
	}
	return attrs
}

// parse_md_block parses one block element starting at lines[idx].
// Returns (optional node, new_idx). new_idx is the next line to process.
fn parse_md_block(lines []string, idx int) (?Node, int) {
	if idx >= lines.len {
		return none, idx
	}
	line := lines[idx]
	trimmed := line.trim_space()

	// Blank line — skip
	if trimmed.len == 0 {
		return none, idx + 1
	}

	// ATX headings: # ## ### #### ##### ######
	if trimmed.starts_with('#') {
		mut level := 0
		for level < trimmed.len && trimmed[level] == `#` {
			level++
		}
		// gap-138 (RULED: GAPS-1): CommonMark's ATX heading is 1–6 hashes then
		// a space or the end of the line (`#` alone is an empty heading); any
		// other hash line — seven hashes, `#5` — is paragraph text (below).
		if md_is_atx_heading(trimmed) {
			text := if level < trimmed.len { trimmed[level + 1..] } else { '' }
			elem_name := 'h${level}'
			inline_nodes := parse_md_inline(text)
			elem := Element{ name: elem_name, items: inline_nodes }
			return mk_element(elem), idx + 1
		}
	}

	// Fenced code block: ```lang
	if trimmed.starts_with('```') {
		lang := trimmed[3..].trim_space()
		mut code_lines := []string{}
		mut new_idx := idx + 1
		for new_idx < lines.len {
			l := lines[new_idx]
			new_idx++
			if l.trim_space().starts_with('```') {
				break
			}
			code_lines << l
		}
		code_text := code_lines.join('\n')
		mut attrs := []Attribute{}
		if lang.len > 0 {
			attrs << Attribute{ name: 'lang', value: sv_of(lang) }
		}
		// Use RawTextNode ([#..#]) unless content contains #] which would
		// prematurely terminate it. In that case use BlockContentNode ([|..|])
		// which re-parses inner [..] as CX — correct for lang=cx blocks.
		code_item := if code_text.contains('#]') {
			mk_block_content_node(BlockContentNode{ items: [mk_text(code_text)] })
		} else {
			mk_raw_text_node(RawTextNode{ value: code_text })
		}
		elem := Element{ name: 'code', attrs: attrs, items: [code_item] }
		return mk_element(elem), new_idx
	}

	// Horizontal rule: --- or *** or ___ (3+ chars, all same)
	if is_md_hr(trimmed) {
		elem := Element{ name: 'hr' }
		return mk_element(elem), idx + 1
	}

	// Blockquote: > text
	if trimmed.starts_with('> ') {
		text := trimmed[2..]
		inline_nodes := parse_md_inline(text)
		elem := Element{ name: 'blockquote', items: inline_nodes }
		return mk_element(elem), idx + 1
	}
	if trimmed == '>' {
		elem := Element{ name: 'blockquote', items: [] }
		return mk_element(elem), idx + 1
	}

	// Unordered list: collect consecutive - / * / + items
	if trimmed.len >= 2 && (trimmed[0] == `-` || trimmed[0] == `*` || trimmed[0] == `+`) && trimmed[1] == ` ` {
		mut li_nodes := []Node{}
		mut new_idx := idx
		for new_idx < lines.len {
			l := lines[new_idx].trim_space()
			if l.len >= 2 && (l[0] == `-` || l[0] == `*` || l[0] == `+`) && l[1] == ` ` {
				item_text := l[2..]
				inline_nodes := parse_md_inline(item_text)
				li_elem := Element{ name: 'li', items: inline_nodes }
				li_nodes << mk_element(li_elem)
				new_idx++
			} else if l.trim_space().len == 0 {
				new_idx++
				break
			} else {
				break
			}
		}
		ul_elem := Element{ name: 'ul', items: li_nodes }
		return mk_element(ul_elem), new_idx
	}

	// Ordered list: N. text
	if is_md_ol_item(trimmed) {
		mut li_nodes := []Node{}
		mut new_idx := idx
		for new_idx < lines.len {
			l := lines[new_idx].trim_space()
			if is_md_ol_item(l) {
				dot_idx := l.index('. ') or { break }
				item_text := l[dot_idx + 2..]
				inline_nodes := parse_md_inline(item_text)
				li_elem := Element{ name: 'li', items: inline_nodes }
				li_nodes << mk_element(li_elem)
				new_idx++
			} else if l.trim_space().len == 0 {
				new_idx++
				break
			} else {
				break
			}
		}
		ol_elem := Element{ name: 'ol', items: li_nodes }
		return mk_element(ol_elem), new_idx
	}

	// Pipe table: lines starting with |
	if trimmed.starts_with('|') {
		mut table_lines := []string{}
		mut new_idx := idx
		for new_idx < lines.len {
			l := lines[new_idx].trim_space()
			if l.starts_with('|') {
				table_lines << lines[new_idx]
				new_idx++
			} else if l.len == 0 {
				new_idx++
				break
			} else {
				break
			}
		}
		raw_content := table_lines.join('\n')
		table_elem := Element{ name: 'table', items: [mk_raw_text_node(RawTextNode{ value: raw_content })] }
		return mk_element(table_elem), new_idx
	}

	// HTML comment: <!-- ... --> — possibly CX element
	if trimmed.starts_with('<!--') && trimmed.ends_with('-->') {
		inner := trimmed[4..trimmed.len - 3].trim_space()
		if inner.starts_with('[') {
			// Try to parse as CX
			if cx_result := parse_cx(inner) {
				if cx_doc := cx_result.single {
					if cx_doc.elements.len > 0 {
						return cx_doc.elements[0], idx + 1
					}
				}
			}
		}
		// Keep as comment
		comment_val := trimmed[4..trimmed.len - 3]
		return mk_comment_node(CommentNode{ value: comment_val }), idx + 1
	}

	// Paragraph: collect consecutive non-blank non-special lines
	mut para_lines := []string{}
	mut new_idx := idx
	for new_idx < lines.len {
		l := lines[new_idx]
		lt := l.trim_space()
		if lt.len == 0 {
			new_idx++
			break
		}
		// Stop if the next line starts a new block type
		if new_idx > idx && (md_is_atx_heading(lt) || lt.starts_with('```') || lt.starts_with('>') ||
		   is_md_hr(lt) || is_md_list_item(lt) || lt.starts_with('|') ||
		   (lt.starts_with('<!--') && lt.ends_with('-->'))) {
			break
		}
		para_lines << lt
		new_idx++
	}
	if para_lines.len == 0 {
		return none, idx + 1
	}
	full_text := para_lines.join(' ')
	inline_nodes := parse_md_inline(full_text)
	p_elem := Element{ name: 'p', items: inline_nodes }
	return mk_element(p_elem), new_idx
}

fn is_md_hr(s string) bool {
	if s.len < 3 { return false }
	ch := s[0]
	if ch != `-` && ch != `*` && ch != `_` { return false }
	for b in s.bytes() {
		if b != ch && b != ` ` { return false }
	}
	mut count := 0
	for b in s.bytes() {
		if b == ch { count++ }
	}
	return count >= 3
}

fn is_md_ol_item(s string) bool {
	if s.len < 3 { return false }
	mut i := 0
	for i < s.len && s[i] >= `0` && s[i] <= `9` {
		i++
	}
	if i == 0 { return false }
	if i >= s.len { return false }
	if s[i] != `.` { return false }
	if i + 1 >= s.len { return false }
	return s[i + 1] == ` `
}

fn is_md_list_item(s string) bool {
	if s.len >= 2 && (s[0] == `-` || s[0] == `*` || s[0] == `+`) && s[1] == ` ` {
		return true
	}
	return is_md_ol_item(s)
}

// ── Inline parser ─────────────────────────────────────────────────────────────

fn parse_md_inline(src string) []Node {
	nodes, _ := parse_md_inline_inner(src, 0, '')
	return nodes
}

// parse_md_inline_inner parses inline content from src[start..], stopping when
// the closing marker is found (or end of string). Returns (nodes, end_pos).
fn parse_md_inline_inner(src string, start int, stop_marker string) ([]Node, int) {
	mut nodes := []Node{}
	mut text_buf := ''
	mut i := start

	for i < src.len {
		// Check stop marker
		if stop_marker.len > 0 && i + stop_marker.len <= src.len &&
		   src[i..i + stop_marker.len] == stop_marker
		   && (stop_marker[0] != `_` || md_underscore_can_close(src, i, stop_marker.len))
		   && (stop_marker[0] != `*` || md_star_can_close(src, i)) {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			return md_merge_text(nodes), i + stop_marker.len
		}

		b := src[i]

		// a `*` run that is not left-flanking (`a * b`, a run at the end) is
		// text, the whole run at once, so no shorter run inside it opens.
		if b == `*` {
			mut r := i
			for r < src.len && src[r] == `*` {
				r++
			}
			if !md_star_can_open(src, r) {
				text_buf += src[i..r]
				i = r
				continue
			}
		}

		// *** bold+italic
		if b == `*` && i + 2 < src.len && src[i + 1] == `*` && src[i + 2] == `*` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + 3, '***')
			if end > i + 3 {
				em_elem := Element{ name: 'em', items: inner_nodes }
				strong_elem := Element{ name: 'strong', items: [mk_element(em_elem)] }
				nodes << mk_element(strong_elem)
				i = end
				continue
			}
			text_buf += '***'
			i += 3
			continue
		}

		// ** bold
		if b == `*` && i + 1 < src.len && src[i + 1] == `*` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + 2, '**')
			if end > i + 2 {
				strong_elem := Element{ name: 'strong', items: inner_nodes }
				nodes << mk_element(strong_elem)
				i = end
				continue
			}
			text_buf += '**'
			i += 2
			continue
		}

		// * italic
		if b == `*` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + 1, '*')
			if end > i + 1 {
				em_elem := Element{ name: 'em', items: inner_nodes }
				nodes << mk_element(em_elem)
				i = end
				continue
			}
			text_buf += '*'
			i++
			continue
		}

		// ~~ strikethrough
		if b == `~` && i + 1 < src.len && src[i + 1] == `~` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + 2, '~~')
			if end > i + 2 {
				del_elem := Element{ name: 'del', items: inner_nodes }
				nodes << mk_element(del_elem)
				i = end
				continue
			}
			text_buf += '~~'
			i += 2
			continue
		}

		// ~ subscript
		if b == `~` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + 1, '~')
			if end > i + 1 {
				sub_elem := Element{ name: 'sub', items: inner_nodes }
				nodes << mk_element(sub_elem)
				i = end
				continue
			}
			text_buf += '~'
			i++
			continue
		}

		// ^ superscript
		if b == `^` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + 1, '^')
			if end > i + 1 {
				sup_elem := Element{ name: 'sup', items: inner_nodes }
				nodes << mk_element(sup_elem)
				i = end
				continue
			}
			text_buf += '^'
			i++
			continue
		}

		// __ strong and _ em (gap-138, cx-private#1809, RULED: GAPS-1): CommonMark
		// reads `__x__` as strong emphasis and `_x_` as emphasis — the same as
		// `**x**` / `*x*` — and an underscore inside a word (snake_case) opens
		// nothing: an underscore run opens only where the character before it
		// is not alphanumeric and the one after it is not whitespace. The
		// former reading mapped `__x__` to [u] (Markdown has no underline; the
		// emitter writes [u] as <u>…</u>) and left `_x_` as text.
		if b == `_` && md_underscore_can_open(src, i) {
			run := if i + 1 < src.len && src[i + 1] == `_` { 2 } else { 1 }
			marker := if run == 2 { '__' } else { '_' }
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			inner_nodes, end := parse_md_inline_inner(src, i + run, marker)
			if end > i + run {
				name := if run == 2 { 'strong' } else { 'em' }
				nodes << mk_element(Element{ name: name, items: inner_nodes })
				i = end
				continue
			}
			text_buf += marker
			i += run
			continue
		}

		// ` inline code
		if b == `\`` {
			if text_buf.len > 0 {
				nodes << mk_text(text_buf)
				text_buf = ''
			}
			mut j := i + 1
			mut code_text := ''
			for j < src.len && src[j] != `\`` {
				code_text += src[j..j + 1]
				j++
			}
			if j < src.len {
				code_elem := Element{ name: 'code', items: [mk_text(code_text)] }
				nodes << mk_element(code_elem)
				i = j + 1
			} else {
				text_buf += '\`'
				i++
			}
			continue
		}

		// ![alt](url) image
		if b == `!` && i + 1 < src.len && src[i + 1] == `[` {
			// find matching ]
			mut j := i + 2
			mut alt := ''
			for j < src.len && src[j] != `]` {
				alt += src[j..j + 1]
				j++
			}
			if j < src.len && j + 1 < src.len && src[j + 1] == `(` {
				// find closing )
				mut k := j + 2
				mut url := ''
				for k < src.len && src[k] != `)` {
					url += src[k..k + 1]
					k++
				}
				if k < src.len {
					if text_buf.len > 0 {
						nodes << mk_text(text_buf)
						text_buf = ''
					}
					img_attrs := [
						Attribute{ name: 'src', value: sv_of(url) },
						Attribute{ name: 'alt', value: sv_of(alt) },
					]
					img_elem := Element{ name: 'img', attrs: img_attrs }
					nodes << mk_element(img_elem)
					i = k + 1
					continue
				}
			}
		}

		// [text](url) link
		if b == `[` {
			mut j := i + 1
			mut link_text := ''
			mut depth := 1
			for j < src.len && depth > 0 {
				if src[j] == `[` { depth++ }
				if src[j] == `]` { depth-- }
				if depth > 0 { link_text += src[j..j + 1] }
				j++
			}
			if j < src.len && src[j] == `(` {
				mut k := j + 1
				mut url := ''
				for k < src.len && src[k] != `)` {
					url += src[k..k + 1]
					k++
				}
				if k < src.len {
					if text_buf.len > 0 {
						nodes << mk_text(text_buf)
						text_buf = ''
					}
					link_inner := parse_md_inline(link_text)
					a_attrs := [Attribute{ name: 'href', value: sv_of(url) }]
					a_elem := Element{ name: 'a', attrs: a_attrs, items: link_inner }
					nodes << mk_element(a_elem)
					i = k + 1
					continue
				}
			}
		}

		// regular character
		text_buf += src[i..i + 1]
		i++
	}

	if text_buf.len > 0 {
		nodes << mk_text(text_buf)
	}
	// an opener with no closer stays literal (CommonMark §6.2, cx-private#1847):
	// answering the end of the text here made `a *b` read [em b]; `start` makes
	// every caller's `end > i + n` false, so it keeps the marker as text and
	// reads on from just after it.
	if stop_marker.len > 0 {
		return nodes, start
	}
	return md_merge_text(nodes), i
}

// md_merge_text — adjacent text nodes as one: a marker that opened nothing
// is kept as text after the text before it was already flushed (`a *b` is
// one text 'a *b', never 'a ' '*b').
fn md_merge_text(nodes []Node) []Node {
	mut out := []Node{cap: nodes.len}
	for n in nodes {
		if n.nkind == .text_node && out.len > 0 && out[out.len - 1].nkind == .text_node {
			out[out.len - 1] = mk_text(out[out.len - 1].text_node().value + n.text_node().value)
			continue
		}
		out << n
	}
	return out
}

// md_is_ws — a space, tab or newline: the whitespace the flanking rules read.
fn md_is_ws(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n` || c == `\r`
}

// md_star_can_open — a `*` run ending before `after` opens emphasis only when
// it is left-flanking (CommonMark §6.2, simplified as the underscore rule is):
// the character after the run exists and is not whitespace. `a * b` and a run
// at the end of the text open nothing (cx-private#1847).
fn md_star_can_open(src string, after int) bool {
	return after < src.len && !md_is_ws(src[after])
}

// md_star_can_close — a `*` run at i closes emphasis only when it is
// right-flanking: the character before it is not whitespace.
fn md_star_can_close(src string, i int) bool {
	return i > 0 && !md_is_ws(src[i - 1])
}

// md_is_alnum — an ASCII letter or digit, or any byte of a multi-byte UTF-8
// sequence (a non-ASCII letter counts as a word character for the flanking
// rules below).
fn md_is_alnum(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`) || c >= 0x80
}

// md_underscore_can_open — CommonMark's rule for `_` / `__` (gap-138, RULED:
// GAPS-1, simplified to the cases a reader meets): the run opens emphasis only
// when the character before it is not a word character (the start of the
// text counts) and the character after the run is not whitespace.
fn md_underscore_can_open(src string, i int) bool {
	if i > 0 && md_is_alnum(src[i - 1]) {
		return false
	}
	mut j := i
	for j < src.len && src[j] == `_` {
		j++
	}
	if j >= src.len {
		return false
	}
	c := src[j]
	return c != ` ` && c != `\t` && c != `\n`
}

// md_underscore_can_close — the closing `_` / `__` run at i (length n): the
// character before it is not whitespace and the one after it is not a word
// character (the end of the text counts), so `snake_case` inside emphasised
// text closes nothing.
fn md_underscore_can_close(src string, i int, n int) bool {
	if i == 0 {
		return false
	}
	prev := src[i - 1]
	if prev == ` ` || prev == `\t` || prev == `\n` {
		return false
	}
	after := i + n
	return after >= src.len || !md_is_alnum(src[after])
}

// md_is_atx_heading — CommonMark's ATX heading opener (gap-138, RULED:
// GAPS-1): one to six `#` then a space or the end of the line. A line of
// seven hashes, or `#5 bolt`, is not one and reads as paragraph text.
fn md_is_atx_heading(s string) bool {
	mut level := 0
	for level < s.len && s[level] == `#` {
		level++
	}
	if level == 0 || level > 6 {
		return false
	}
	return level == s.len || s[level] == ` ` || s[level] == `\t`
}
