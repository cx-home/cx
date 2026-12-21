module arrow

import cx

// table_doc.v — a table document's columns beside its text (columnar.md §4.8; store.md §11.1;
// owner decision 100 (a), cx-core-data#83 row 5).
//
// At put, table_doc_columns writes the column object of a document whose value holds shaped record
// lists: each list taken is one Arrow IPC file (ipc_file_bytes) with the span of its text in the
// stored text. At a read, table_doc_read maps the lists back from their IPC files and parses only
// the text outside their spans: the spans are replaced by placeholders (`$__cxcol<i>`), the masked
// text is parsed by the store's own parse, and each placeholder in the parsed value is replaced by
// its list — no parse of the lists' text and no canonical pass.
//
// The renderer and the parser are the store's (the text it writes and the parse its get-doc runs),
// passed in, so the spans are spans of the very text stored and the value read is the value its
// get-doc answers. table_doc_columns stores no columns (answers no bytes) unless the read of the
// object it built answers, for this document, the value its parse of the whole text answers: the
// same canonical bytes and the same rendering (key order included).

const td_magic = 'CXCOL1'

const td_hole = '__cxcol'

pub type TableDocRender = fn (cx.Node) string

pub type TableDocParse = fn (string) !cx.Node

// TdIndex is one list's entry in a column object: its span in the text and its IPC file.
struct TdIndex {
	start int
	end   int
	off   int
	len   int
}

fn td_u64(b []u8, p int) u64 {
	mut v := u64(0)
	for k in 0 .. 8 {
		v |= u64(b[p + k]) << (8 * k)
	}
	return v
}

fn td_put_u64(mut b []u8, v u64) {
	for k in 0 .. 8 {
		b << u8(v >> (8 * k))
	}
}

// TdMask is one masking walk of a document. With `only` below zero every shaped record list whose
// columns §4.5's IPC writer maps is replaced by a placeholder hole and collected with its IPC file
// and its place among the lists met (`occs`); with `only` at or above zero the walk replaces just
// the list met `only`-th, by the hole `$__cxcol0`, and writes no file.
struct TdMask {
	only int = -1
mut:
	met   int
	lists []&cx.ShapedRecordList
	files [][]u8
	occs  []int
}

// td_mask answers `n` with its lists masked as `m` says, in the order met (a map's values, an
// element's items, a sequence's items, depth first).
fn td_mask(n cx.Node, mut m TdMask) cx.Node {
	if l := n.shaped_record_list() {
		o := m.met
		m.met++
		if m.only >= 0 {
			if o != m.only {
				return n
			}
			return cx.mk_hole_node(cx.HoleNode{
				name: '${td_hole}0'
			})
		}
		f := ipc_file_bytes(l) or { return n }
		m.lists << l
		m.files << f
		m.occs << o
		return cx.mk_hole_node(cx.HoleNode{
			name: '${td_hole}${m.lists.len - 1}'
		})
	}
	match n.kind() {
		.map_node {
			mut es := []cx.MapEntry{cap: n.map_len()}
			before := m.met
			for i in 0 .. n.map_len() {
				e := n.map_entry_at(i)
				if e.decl_kind() != '' {
					es << e
					continue
				}
				es << cx.MapEntry{
					...e
					value: td_mask(e.value, mut m)
				}
			}
			return if m.met == before { n } else { cx.mk_map(es) }
		}
		.element {
			el := n.element()
			mut items := []cx.Node{cap: el.items.len}
			before := m.met
			for it in el.items {
				items << td_mask(it, mut m)
			}
			if m.met == before {
				return n
			}
			return cx.mk_element(cx.Element{
				...*el
				items: items
			})
		}
		.sequence_node {
			sq := n.sequence_node()
			mut items := []cx.Node{cap: sq.items.len}
			before := m.met
			for it in sq.items {
				items << td_mask(it, mut m)
			}
			if m.met == before {
				return n
			}
			return cx.mk_sequence_node(cx.SequenceNode{
				items: items
			})
		}
		else {
			return n
		}
	}
}

// td_span answers where a list's text stands in `text`, from `one` — the rendering of the
// document with only that list masked, as the hole `$__cxcol0`: `one` is `text` with the span
// replaced by the hole. A list's span is its text in value position, its sequence `( … )`
// (columnar.md §4.8), which the list rendered on its own need not be: the store's renderer writes
// a list alone as a document of its items.
fn td_span(one string, text string) ?(int, int) {
	needle := '\$${td_hole}0'
	at := one.index(needle) or { return none }
	after := at + needle.len
	if after < one.len && one[after] >= `0` && one[after] <= `9` {
		return none
	}
	if _ := one.index_after(needle, after) {
		return none
	}
	end := text.len - (one.len - after)
	if end <= at || one[..at] != text[..at] || one[after..] != text[end..] {
		return none
	}
	return at, end
}

// td_holes answers the placeholders of the masked text in text order: (index, start, end).
fn td_holes(masked string, n int) ?[][]int {
	mut out := [][]int{}
	needle := '\$${td_hole}'
	mut p := 0
	for {
		at := masked.index_after(needle, p) or { break }
		mut q := at + needle.len
		for q < masked.len && masked[q] >= `0` && masked[q] <= `9` {
			q++
		}
		if q == at + needle.len {
			return none
		}
		out << [masked[at + needle.len..q].int(), at, q]
		p = q
	}
	if out.len != n {
		return none
	}
	mut seen := []bool{len: n}
	for h in out {
		if h[0] < 0 || h[0] >= n || seen[h[0]] {
			return none
		}
		seen[h[0]] = true
	}
	return out
}

// table_doc_columns answers the column object (columnar.md §4.8) of the document `v` whose stored
// text is `text` — render(v) — or no bytes when it holds no list the column form takes or the
// object does not read back as `text` does.
pub fn table_doc_columns(v cx.Node, text string, render TableDocRender, parse TableDocParse) []u8 {
	mut m := TdMask{}
	masked_v := td_mask(v, mut m)
	lists := m.lists
	files := m.files
	if lists.len == 0 {
		return []u8{}
	}
	masked := render(masked_v)
	holes := td_holes(masked, lists.len) or { return []u8{} }
	// align the masked text with the text: equal outside the placeholders, each list's span at
	// its placeholder's place (td_span; with one list the masked text is that list's own mask)
	mut idx := []TdIndex{len: lists.len}
	mut mp := 0
	mut tp := 0
	for h in holes {
		seg := h[1] - mp
		if tp + seg > text.len || masked[mp..h[1]] != text[tp..tp + seg] {
			return []u8{}
		}
		tp += seg
		mut one := masked
		if lists.len > 1 {
			mut m1 := TdMask{
				only: m.occs[h[0]]
			}
			one = render(td_mask(v, mut m1))
		}
		start, end := td_span(one, text) or { return []u8{} }
		if start != tp {
			return []u8{}
		}
		idx[h[0]] = TdIndex{
			start: start
			end:   end
		}
		tp = end
		mp = h[2]
	}
	if masked[mp..] != text[tp..] {
		return []u8{}
	}
	// the object: header, the index in text order, the IPC files 8-aligned
	order := holes.map(it[0])
	mut obj := []u8{}
	obj << td_magic.bytes()
	obj << [u8(0), 0]
	n := u32(lists.len)
	obj << [u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24), 0, 0, 0, 0]
	mut off := 16 + 32 * lists.len
	for k in order {
		for off % 8 != 0 {
			off++
		}
		idx[k] = TdIndex{
			...idx[k]
			off: off
			len: files[k].len
		}
		off += files[k].len
	}
	for k in order {
		td_put_u64(mut obj, u64(idx[k].start))
		td_put_u64(mut obj, u64(idx[k].end))
		td_put_u64(mut obj, u64(idx[k].off))
		td_put_u64(mut obj, u64(idx[k].len))
	}
	for k in order {
		for obj.len < idx[k].off {
			obj << 0
		}
		obj << files[k]
	}
	// the read of this object answers what the parse of the text answers
	whole := parse(text) or { return []u8{} }
	back := table_doc_read(text, obj, parse) or { return []u8{} }
	cw := cx.cx_node_canonical(whole) or { return []u8{} }
	cb := cx.cx_node_canonical(back) or { return []u8{} }
	if cw != cb || render(back) != render(whole) {
		return []u8{}
	}
	return obj
}

fn td_refuse(why string) IError {
	return error('cx-err:CXER1120 E_STORE_INTEGRITY_MISMATCH: table columns: ${why}')
}

// td_index reads and checks a column object's header and index against a text of `tlen` bytes.
fn td_index(obj []u8, tlen int) ![]TdIndex {
	if obj.len < 16 || obj[0..6].bytestr() != td_magic || obj[6] != 0 || obj[7] != 0 {
		return td_refuse('the object does not open with CXCOL1')
	}
	n := td_u64(obj, 8) & 0xffffffff
	if td_u64(obj, 8) >> 32 != 0 || n == 0 || u64(16) + 32 * n > u64(obj.len) {
		return td_refuse('the object counts ${n} list(s) it cannot hold')
	}
	mut out := []TdIndex{cap: int(n)}
	mut prev := 0
	mut lastf := 16 + 32 * int(n)
	for i in 0 .. int(n) {
		p := 16 + 32 * i
		s, e, o, l := td_u64(obj, p), td_u64(obj, p + 8), td_u64(obj, p + 16), td_u64(obj, p + 24)
		if s < u64(prev) || e <= s || e > u64(tlen) || o % 8 != 0 || o < u64(lastf) || l < 18
			|| o + l > u64(obj.len) {
			return td_refuse('list ${i}: its span or its file does not hold')
		}
		out << TdIndex{int(s), int(e), int(o), int(l)}
		prev = int(e)
		lastf = int(o + l)
	}
	return out
}

fn C.memcpy(voidptr, voidptr, usize) voidptr

// td_map maps one list's IPC file: a private anonymous mapping holding a copy of its bytes, which
// the list's columns read in place and which is unmapped once they are all collected.
fn td_map(b []u8, what string) !&cx.ShapedRecordList {
	flags := $if macos { 0x1000 | 2 } $else { 0x20 | 2 } // MAP_ANON(YMOUS) | MAP_PRIVATE
	base := C.mmap(unsafe { nil }, usize(b.len), 3, flags, -1, 0) // PROT_READ | PROT_WRITE
	if base == unsafe { nil } || i64(base) == -1 {
		return td_refuse('${what} could not be mapped')
	}
	unsafe { C.memcpy(base, b.data, usize(b.len)) }
	return ipc_map_view(base, i64(b.len), what) or {
		C.munmap(base, usize(b.len))
		return td_refuse(err.msg())
	}
}

// td_unmask answers `n` with each placeholder replaced by its list, counting each one met.
fn td_unmask(n cx.Node, lists []cx.Node, mut met []int) cx.Node {
	match n.kind() {
		.hole_node {
			name := n.hole_node().name
			if name.starts_with(td_hole) {
				k := name[td_hole.len..].int()
				if k >= 0 && k < lists.len && name == '${td_hole}${k}' {
					met[k]++
					return lists[k]
				}
			}
			return n
		}
		.map_node {
			mut es := []cx.MapEntry{cap: n.map_len()}
			before := met.clone()
			for i in 0 .. n.map_len() {
				e := n.map_entry_at(i)
				if e.decl_kind() != '' {
					es << e
					continue
				}
				es << cx.MapEntry{
					...e
					value: td_unmask(e.value, lists, mut met)
				}
			}
			return if met == before { n } else { cx.mk_map(es) }
		}
		.element {
			if _ := n.shaped_record_list() {
				return n
			}
			el := n.element()
			before := met.clone()
			items := el.items.map(td_unmask(it, lists, mut met))
			if met == before {
				return n
			}
			return cx.mk_element(cx.Element{
				...*el
				items: items
			})
		}
		.sequence_node {
			before := met.clone()
			items := n.sequence_node().items.map(td_unmask(it, lists, mut met))
			if met == before {
				return n
			}
			return cx.mk_sequence_node(cx.SequenceNode{
				items: items
			})
		}
		else {
			return n
		}
	}
}

// table_doc_read answers the value of the document stored as `text` with the column object `obj`
// (columnar.md §4.8): the lists mapped back from their IPC files, the text outside their spans
// parsed by `parse`. A malformed object, a list that does not map, or a placeholder the parsed
// text does not hold exactly once refuses CXER1120.
pub fn table_doc_read(text string, obj []u8, parse TableDocParse) !cx.Node {
	return td_read(text, false, obj, parse)
}

// table_doc_read_outside is table_doc_read over the outside text (columnar.md §4.8 "The text
// outside the lists"): the stored text with each list's span cut down to its opening byte, the
// spans still offsets into the whole text. An outside text a span does not fit refuses CXER1120.
pub fn table_doc_read_outside(outside string, obj []u8, parse TableDocParse) !cx.Node {
	return td_read(outside, true, obj, parse)
}

// table_doc_outside answers the outside text of `text` for its column object `obj`: `text` with each
// list's span cut down to its opening byte.
pub fn table_doc_outside(text string, obj []u8) !string {
	idx := td_index(obj, text.len)!
	mut cut := 0
	for e in idx {
		cut += e.end - e.start - 1
	}
	mut b := []u8{cap: text.len - cut}
	mut tp := 0
	for e in idx {
		b << text[tp..e.start + 1].bytes()
		tp = e.end
	}
	b << text[tp..].bytes()
	return b.bytestr()
}

// td_read reads a table document from its text — the whole text, or with `outside` the outside text,
// where a list's opening byte stands at its span's start less the bytes cut before it.
fn td_read(text string, outside bool, obj []u8, parse TableDocParse) !cx.Node {
	zc_init()
	release_collected()
	idx := td_index(obj, if outside { max_int } else { text.len })!
	mut keep := text.len
	if !outside {
		for e in idx {
			keep -= e.end - e.start
		}
	}
	mut masked := []u8{cap: keep + 16 * idx.len}
	mut lists := []cx.Node{cap: idx.len}
	mut tp := 0
	mut cut := 0
	for i, e in idx {
		s := e.start - cut
		if s >= text.len {
			return td_refuse('list ${i}: its span does not fit the text')
		}
		masked << text[tp..s].bytes()
		masked << '\$${td_hole}${i}'.bytes()
		marker := match text[s] {
			`(` { '__cx_seq__' }
			`[` { '__cx_arr__' }
			else { return td_refuse('list ${i}: its span does not open a list') }
		}

		if outside {
			tp = s + 1
			cut += e.end - e.start - 1
		} else {
			tp = e.end
		}
		l := td_map(obj[e.off..e.off + e.len], 'list ${i}')!
		lists << cx.mk_shaped_record_list(marker, l)
	}
	masked << text[tp..].bytes()
	v := parse(masked.bytestr())!
	mut met := []int{len: idx.len}
	out := td_unmask(v, lists, mut met)
	for i, m in met {
		if m != 1 {
			return td_refuse('list ${i}: the text holds its place ${m} time(s)')
		}
	}
	return out
}
