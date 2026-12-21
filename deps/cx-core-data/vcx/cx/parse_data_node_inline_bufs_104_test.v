module cx

import os

// parse_data_node_inline_bufs_104_test.v — parse_data_node keeps the parser's buffers inside the
// Parser, in its own frame (https://github.com/cx-home/cx-core-data/issues/104, DESIGN-104): a
// result that pointed into one would read the frame's next occupant once the call returned. Each
// node is parsed, the dead frame is overwritten (16 KB of stack, twice), and the node then reads
// the same as the same source parsed with every buffer on the heap (parse_data_node_in(src, false)),
// in full (its AST JSON). The shapes sit at each buffer's edge: 63, 64 and 65 bytes of text, of a
// quoted value and of an attribute token (the 64-byte scratches); 8 and 9 names (the name pool);
// 8 and 9 atoms (the scalar list); 4, 8 and 9 items in a body; nesting 1 to 12; and every element
// of the conformance corpus.

// pd104b_scrub writes 16 KB of stack below its caller, where parse_data_node's frame was.
@[noinline]
fn pd104b_scrub(fill u8) int {
	mut buf := [16384]u8{}
	for i in 0 .. buf.len {
		buf[i] = fill ^ u8(i)
	}
	mut sum := 0
	for i in 0 .. buf.len {
		sum += buf[i]
	}
	return sum
}

@[noinline]
fn pd104b_parse(src string) !Node {
	return parse_data_node(src)!
}

// pd104b_same parses `src` with the buffers inside the Parser, overwrites the dead frame and
// compares the node with the heap-buffer parse; false when the source is no data node.
fn pd104b_same(src string) bool {
	want_node := parse_data_node_in(src, false) or { return false }
	want := emit_ast_json_node(want_node)
	n := pd104b_parse(src) or { panic('${src}: inline parse failed: ${err.msg()}') }
	assert pd104b_scrub(0xa5) != 0
	assert pd104b_scrub(0x5a) != 0
	got := emit_ast_json_node(n)
	assert got == want, 'the node of `${src}` changed when the frame it was parsed in was overwritten'
	return true
}

// pd104b_letters is `n` bytes of letters with a space every eighth byte (prose), or none (`word`).
fn pd104b_letters(n int, word bool) string {
	mut b := []u8{cap: n}
	for i in 0 .. n {
		b << if !word && i % 8 == 7 && i < n - 1 { u8(` `) } else { u8(`a` + i % 26) }
	}
	return b.bytestr()
}

fn test_a_shapes_at_each_buffer_edge_read_the_same_after_the_frame_is_overwritten_104() {
	mut srcs := []string{}
	for n in [1, 62, 63, 64, 65, 66, 128, 200] {
		srcs << '[a ${pd104b_letters(n, false)}]' // body text (text stack)
		srcs << '[a "${pd104b_letters(n, false)}"]' // quoted body value (quote scratch)
		srcs << '[a k="${pd104b_letters(n, false)}"]' // quoted attribute value (quote scratch)
		srcs << '[a k=${pd104b_letters(n, true)}]' // bare attribute token (attr scratch)
		srcs << '[a k=${'7'.repeat(n)}]' // a numeric attribute token, int or bigint
		srcs << '[a ${'9'.repeat(n)}]' // a lone number token typed from the text stack
		srcs << '[a [b ${pd104b_letters(n, false)}] [c "${pd104b_letters(n, false)}"] tail]'
	}
	for k in [1, 7, 8, 9, 10, 20] {
		// k + 1 names: the element's and k attributes', then the same names again in a child
		mut attrs := []string{}
		for i in 0 .. k {
			attrs << 'n${i}=${i}'
		}
		srcs << '[e ${attrs.join(' ')} [e ${attrs.join(' ')}]]'
		// k distinct atoms, then each again (scalar list hits; past 8 the map)
		mut atoms := []string{}
		for i in 0 .. k {
			atoms << ':t${i}'
		}
		srcs << '[a ${atoms.join(' ')} ${atoms.join(' ')}]'
		srcs << '[a x=:t0 ${atoms.join(' ')} [b y=:t${k - 1}]]'
		// k items in a body: children, scalars, mixed
		mut kids := []string{}
		mut nums := []string{}
		mut mixed := []string{}
		for i in 0 .. k {
			kids << '[b${i} v=${i}]'
			nums << '${i * 11}'
			mixed << if i % 3 == 0 { '"s${i}"' } else if i % 3 == 1 { '[c ${i}]' } else { '${i}' }
		}
		srcs << '[a ${kids.join(' ')}]'
		srcs << '[a ${nums.join(' ')}]'
		srcs << '[a ${mixed.join(' ')}]'
		srcs << '[a some text ${kids.join(' ')} more text]'
	}
	for depth in 1 .. 13 {
		mut s := ''
		for d in 0 .. depth {
			s += '[e${d} x=${d} id="r-${d}" word${d} '
		}
		s += '"leaf"' + ']'.repeat(depth)
		srcs << s
	}
	srcs << '[delta op=:create identity="r-1000" [record [id "r-1000"] [qty 7000]] [amount 10000]]'
	for min in [1024, 16384] {
		mut s := '[page kind=items'
		mut i := 0
		for s.len < min - 1 {
			s += ' [item id=${i} name="item ${i}" [qty ${i * 7}] [note "n-${i}"]]'
			i++
		}
		srcs << s + ']'
	}
	for src in srcs {
		assert pd104b_same(src), 'not a data node: ${src}'
	}
}

// every element of the conformance corpus, at every depth, rendered and read back through
// parse_data_node
fn test_b_the_conformance_corpus_reads_the_same_after_the_frame_is_overwritten_104() {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len >= 20, 'no conformance corpus at ${dir}'
	mut checked := 0
	mut docs := 0
	for f in files {
		src := os.read_file(f) or { continue }
		doc := parse(src) or { continue }
		docs++
		mut stack := doc.elements.clone()
		for stack.len > 0 {
			n := stack.pop()
			if !n.is_element() {
				continue
			}
			e := n.element()
			for it in e.items {
				stack << it
			}
			if pd104b_same(cx_emit_node_str(n, true)) {
				checked++
			}
		}
	}
	eprintln('PD104B corpus: ${checked} elements of ${docs} files read the same')
	assert docs >= 20
	assert checked > 1000
}

fn pd104b_page(min int) string {
	mut s := '[page kind=items'
	mut i := 0
	for s.len < min - 1 {
		s += ' [item id=${i} name="item ${i}" [qty ${i * 7}] [note "n-${i}"]]'
		i++
	}
	return s + ']'
}

// The collector sees the nodes on the item stack inside the Parser: a 16 KB node is parsed 200
// times under four pacings — the default, the smallest GOGC term (1 %), the store's bulk budget
// (144 MB) and the smallest flat budget (1 MB, a collection about every five parses, inside one)
// — and every node, the four last kept alive, reads as the heap-buffer parse does.
fn test_c_nodes_on_the_in_parser_item_stack_survive_collections_inside_the_parse_104() {
	src := pd104b_page(16384)
	want := emit_ast_json_node(parse_data_node_in(src, false) or { panic(err) })
	for setting in ['default', 'percent 1', 'store budget 144 MB', 'budget 1 MB'] {
		mut prev_pct := 0
		match setting {
			'percent 1' { prev_pct = gc_set_percent(1) }
			'store budget 144 MB' { gc_set_flat_budget_mb(144) }
			'budget 1 MB' { gc_set_flat_budget_mb(1) }
			else {}
		}
		c0 := gc_cycles()
		mut keep := []Node{len: 4}
		for i in 0 .. 200 {
			keep[i % 4] = pd104b_parse(src) or { panic(err) }
			assert emit_ast_json_node(keep[i % 4]) == want, '${setting}: parse ${i}'
		}
		assert pd104b_scrub(0x3c) != 0
		for k in keep {
			assert emit_ast_json_node(k) == want, '${setting}: a kept node'
		}
		cycles := gc_cycles() - c0
		match setting {
			'percent 1' { gc_set_percent(prev_pct) }
			'store budget 144 MB', 'budget 1 MB' { gc_set_flat_budget_mb(0) }
			else {}
		}
		eprintln('PD104B collector ${setting}: ${cycles} collections over 200 parses')
		$if vgc ? {
			if setting == 'budget 1 MB' {
				assert cycles >= 10, 'the 1 MB budget ran ${cycles} collections'
			}
		}
	}
}

// A parsed node can be changed after the parse as before: items and attributes appended to an
// element whose items sit in its own block (1-4), in an exact copy (5-8 and past the in-Parser
// stack, 9+), read back as the source that holds them.
fn test_d_a_parsed_element_takes_appended_items_and_attributes_104() {
	extra := parse_data_node('[added "x" 1]') or { panic(err) }
	for k in [1, 4, 5, 8, 9, 40] {
		mut kids := []string{}
		for i in 0 .. k {
			kids << '[b${i} ${i}]'
		}
		src := '[a x=1 ${kids.join(' ')}]'
		want := emit_ast_json_node(parse_data_node_in('[a x=1 y="v" ${kids.join(' ')} [added "x" 1] [added "x" 1]]',
			false) or { panic(err) })
		n := pd104b_parse(src) or { panic(err) }
		assert pd104b_scrub(0x77) != 0
		mut e := n.element()
		e.attrs << new_attribute('y', sv_of('v'), AttributeMeta{})
		e.items << extra
		e.items << extra
		assert pd104b_scrub(0x99) != 0
		assert emit_ast_json_node(n) == want, '${k} items'
	}
}
