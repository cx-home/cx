module cxstore

import cx
import os

// load_wrap_174_test.v — https://github.com/cx-home/cx-platform-store/issues/174 piece (3) (the
// judge's order, NOTE design-store151aa 06:36): the load of a 12,000-child seq pays, past the object
// reads and node_from_bin of each child, (a) a re-wrap — load_item copied each decoded Element by
// value and wrapped the copy with mk_element, a second Element on the heap a child (2.6 MB at
// e83c18db) — and (b) the walk — collect_via cloned each 32-byte child hash into an array of its
// own (1.5 MB). The rows: load_seq allocates at most the reads + node_from_bin + its out array +
// one flat hash buffer + 16 B a child; the loaded tree carries the flags mk_element computes (an
// [err] child marks every ancestor); the walk keeps sequence order.

const lw_n = 12000

fn lw_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

// lw_index is a 12,000-child [index]; with err_at > 0 the child at that position is an [err]
fn lw_index(n int, err_at int) cx.Document {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n}'.bytes()
	for i in 1 .. n + 1 {
		if i == err_at {
			sb << ' [err code="E1" message="bad row ${i}"]'.bytes()
			continue
		}
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
}

// lw_check_flags walks a loaded tree: every element's flags are the ones mk_element computes
// from its name, items and table
fn lw_check_flags(n cx.Node, path string) {
	if !n.is_element() {
		return
	}
	el := n.element()
	want := cx.mk_element(*el).flags
	assert n.flags == want, '${path}/${el.name}: flags ${n.flags} want ${want}'
	for i, it in el.items {
		lw_check_flags(it, '${path}/${el.name}[${i}]')
	}
}

fn test_load_seq_allocates_reads_bin_and_one_hash_buffer_174() {
	$if !vgc ? {
		eprintln('load wrap 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	n := lw_n
	doc := lw_index(n, 0)
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	g := Getter(sink)
	rp := g.get(root) or { panic('root') }
	assert rp[0] == obj_node
	seq_root := rp[2..34].clone()
	mut hs := [][]u8{}
	collect_via(g, seq_root, mut hs)
	assert hs.len == n
	// the parts the load cannot avoid: the object reads and node_from_bin of each child
	gc_collect()
	mut a0 := gc_total_allocated()
	mut pls := [][]u8{cap: hs.len}
	for h in hs {
		pls << g.get(h) or { panic('child') }
	}
	a_get := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut owns := []cx.Node{cap: pls.len}
	for p in pls {
		assert p[0] == obj_node_inline
		_, off := load_inline_items(g, p, 2) or { panic('inline') }
		owns << cx.node_from_bin(p[off..]) or { panic('bin') }
	}
	a_bin := gc_total_allocated() - a0
	assert owns.len == n
	gc_collect()
	a0 = gc_total_allocated()
	items := load_seq(g, seq_root) or { panic('load_seq: ${err}') }
	a_seq := gc_total_allocated() - a0
	assert items.len == n
	// the out array (24 B a Node) + one flat hash buffer (32 B a child) + 16 B a child of slack
	allow := a_get + a_bin + u64(n) * (24 + 32 + 16)
	lw_say('WRAP-174 n=${n} load_seq ${a_seq} B (${a_seq / u64(n)} B a child) | get ${a_get} + node_from_bin ${a_bin} | allow ${allow} (over by ${i64(a_seq) - i64(allow)} B)')
	assert a_seq <= allow, 'load_seq ${a_seq} B > reads ${a_get} + bin ${a_bin} + ${n} x 72 B: the re-wrap or the per-hash walk is back'
}

fn test_load_keeps_mk_element_flags_and_order_174() {
	n := lw_n
	err_at := 7777
	doc := lw_index(n, err_at)
	assert doc.elements[0].has_err()
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	g := Getter(sink)
	d2 := load_document_from(g, root) or { panic('load: ${err}') }
	top := d2.elements[0]
	assert top.has_err(), 'an [err] child at ${err_at} of a seq-tree load must mark the [index]'
	lw_check_flags(top, '')
	its := top.element().items
	assert its.len == n
	assert its[err_at - 1].element().name == 'err'
	assert its[err_at - 1].has_err()
	// the round trip: the loaded tree re-stores to the same root
	mut sink2 := ObjectSink{}
	root2 := store_document(mut sink2, d2, default_fanout)
	assert root2 == root
}

fn test_load_small_inline_children_keep_flags_174() {
	doc := cx.parse('[a [b x=1 [err code="E2"]] [c [d [e y=2]]]]') or { panic('p') }
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	g := Getter(sink)
	d2 := load_document_from(g, root) or { panic('load: ${err}') }
	a := d2.elements[0]
	assert a.has_err()
	lw_check_flags(a, '')
	assert !a.element().items[1].has_err()
	assert a.element().items[0].has_err()
}

// the judge's 10:29 rows (#174 piece (3)): collect_flat sizes nothing from a seqnode whose count
// overstates its bytes, and an honest root sizes at most collect_flat_cap_refs refs up front
fn lw_seqnode(level u8, count int, hashes int) []u8 {
	mut b := [obj_seqnode, u8(1), level]
	put_u16(mut b, u16(count))
	for i in 0 .. hashes {
		for _ in 0 .. 32 {
			b << u8(i + 1)
		}
	}
	return b
}

fn test_collect_flat_refuses_an_overstated_count_174() {
	mut sink := ObjectSink{}
	// level 3, count 60,000 in 64 bytes: refused before the buffer is sized
	r := sink.put(lw_seqnode(3, 60000, 2))
	g := Getter(sink)
	mut a0 := gc_total_allocated()
	collect_flat(g, r) or {
		assert err.msg().contains('overstates'), err.msg()
		a := gc_total_allocated() - a0
		$if vgc ? {
			assert a < 64 * 1024, 'a refused root allocated ${a} B'
		}
		// the load refuses it too
		load_seq(g, r) or {
			assert err.msg().contains('overstates')
			return
		}
		assert false, 'load_seq took an overstated seqnode'
	}
	assert false, 'collect_flat took an overstated seqnode'
}

fn test_collect_flat_caps_its_up_front_size_174() {
	mut sink := ObjectSink{}
	// level 3, an honest count of 2 (its two children absent): 2 x 32^3 = 65,536 refs, the cap
	r := sink.put(lw_seqnode(3, 2, 2))
	g := Getter(sink)
	gc_collect()
	a0 := gc_total_allocated()
	collect_flat(g, r) or { assert err.msg().contains('not found'), err.msg() }
	a := gc_total_allocated() - a0
	$if vgc ? {
		assert a <= u64(collect_flat_cap_refs) * 32 + 4096, 'an honest level-3 root sized ${a} B up front (cap 2 MB)'
		assert a >= u64(collect_flat_cap_refs) * 32, 'sized ${a} B: below the cap the 12,000-child row expects'
	}
	// a 2^16-ref cap: a level-3 root of count 40 would have asked 40 x 32^3 refs (40 MB) — the same 2 MB
	r2 := sink.put(lw_seqnode(3, 40, 40))
	gc_collect()
	b0 := gc_total_allocated()
	collect_flat(g, r2) or {}
	b := gc_total_allocated() - b0
	$if vgc ? {
		assert b <= u64(collect_flat_cap_refs) * 32 + 8192, 'a count-40 level-3 root sized ${b} B up front'
	}
}

// the judge's 11:00 row: load_inline_items sizes nothing from an inline count its bytes cannot hold
fn test_load_inline_items_refuses_an_overstated_count_174() {
	mut p := [obj_node_inline, u8(1)]
	put_u16(mut p, 60000)
	for _ in 0 .. 40 {
		p << u8(0)
	}
	mut sink := ObjectSink{}
	h := sink.put(p)
	g := Getter(sink)
	gc_collect()
	a0 := gc_total_allocated()
	load_inline_items(g, p, 2) or {
		assert err.msg().contains('overstates'), err.msg()
		a := gc_total_allocated() - a0
		$if vgc ? {
			assert a < 64 * 1024, 'a refused inline count allocated ${a} B'
		}
		load_item(g, h) or {
			assert err.msg().contains('overstates'), err.msg()
			return
		}
		assert false, 'load_item took an overstated inline count'
	}
	assert false, 'load_inline_items took an overstated inline count'
}
