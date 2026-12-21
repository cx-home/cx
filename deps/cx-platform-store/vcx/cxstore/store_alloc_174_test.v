module cxstore

import cx
import os

// store_alloc_174_test.v — https://github.com/cx-home/cx-platform-store/issues/174 piece (4)
// (C3, DESIGN-174: the per-child store cost of put): store_document of a 12,000-child [index] on an
// ObjectSink, whole and split by part — the shallow element wrap (mk_element), its binary form
// (emit_node_bin), the payload buffer, and sink.put (object name, hex key, order entry, the
// payload clone, the map entry) — census; then the C3 bound. CX_T174_OUT=<file> gets the lines.

fn sad_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn sad_mb(b u64) string {
	x := f64(b) / 1e6
	return '${x:.2f}'
}

fn test_where_the_store_of_a_large_index_allocates_174() {
	$if !vgc ? {
		eprintln('store alloc 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	n := 12000
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	doc := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	its := doc.elements[0].element().items
	gc_collect()
	mut a0 := gc_total_allocated()
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	a_whole := gc_total_allocated() - a0
	assert root.len == 32
	// the parts, a child at a time, as store_element makes them
	a0 = gc_total_allocated()
	mut wraps := []cx.Node{cap: n}
	for it in its {
		e := it.element()
		shallow := cx.Element{
			...*e
			items: []cx.Node{}
		}
		wraps << cx.mk_element(shallow)
	}
	a_wrap := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut owns := [][]u8{cap: n}
	for w in wraps {
		owns << cx.emit_node_bin(w)
	}
	a_bin := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut pls := [][]u8{cap: n}
	for o in owns {
		mut payload := []u8{cap: 4 + o.len}
		payload << obj_node_inline
		payload << u8(1)
		put_u16(mut payload, 0)
		payload << o
		pls << payload
	}
	a_pl := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut names := [][]u8{cap: n}
	for p in pls {
		names << object_name(p)
	}
	a_name := gc_total_allocated() - a0
	mut s2 := ObjectSink{}
	a0 = gc_total_allocated()
	for p in pls {
		s2.put(p)
	}
	a_put := gc_total_allocated() - a0
	mut s3 := ObjectSink{}
	a0 = gc_total_allocated()
	for p in pls {
		s3.put_owned(p)
	}
	a_owned := gc_total_allocated() - a0
	mut plen := 0
	for p in pls {
		plen += p.len
	}
	sad_say('STORE-174 n=${n} objects=${sink.len()} store_document WHOLE ${sad_mb(a_whole)} MB = ${a_whole / u64(n)} B a child; payload bytes ${plen} (${plen / n} a child)')
	sad_say('STORE-174 n=${n} wrap(mk_element shallow) ${sad_mb(a_wrap)} MB | emit_node_bin ${sad_mb(a_bin)} MB | payload ${sad_mb(a_pl)} MB | object_name ${sad_mb(a_name)} MB | sink.put ${sad_mb(a_put)} MB (put_owned ${sad_mb(a_owned)} MB)')
}

// the C3 row (a bound, not census): store_document of the 12,000-child [index] allocates at most
// the parts a child's object needs — its own binary form, its payload, and the sink's own entry
// (put_owned: name, hex key, order entry, map entry) — plus 48 B a child for the seq-tree spine
// and the child-hash list. At dab23fe0: 20.10 MB against 13.14 (the shallow wrap's heap Element
// and the payload clone a child over it)
fn test_store_document_allocates_the_objects_and_their_entries_174() {
	$if !vgc ? {
		return
	}
	n := 12000
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	doc := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	its := doc.elements[0].element().items
	mut wraps := []cx.Node{cap: n}
	for it in its {
		wraps << cx.mk_element(cx.Element{
			...*it.element()
			items: []cx.Node{}
		})
	}
	gc_collect()
	mut a0 := gc_total_allocated()
	mut owns := [][]u8{cap: n}
	for w in wraps {
		owns << cx.emit_node_bin(w)
	}
	a_bin := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut pls := [][]u8{cap: n}
	for o in owns {
		mut payload := []u8{cap: 4 + o.len}
		payload << obj_node_inline
		payload << u8(1)
		put_u16(mut payload, 0)
		payload << o
		pls << payload
	}
	a_pl := gc_total_allocated() - a0
	mut s3 := ObjectSink{}
	a0 = gc_total_allocated()
	for p in pls {
		s3.put_owned(p)
	}
	a_owned := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	a_whole := gc_total_allocated() - a0
	allow := a_bin + a_pl + a_owned + u64(n) * 48
	sad_say('STORE-174 C3 n=${n} store_document ${sad_mb(a_whole)} MB | allow ${sad_mb(allow)} MB (bin ${sad_mb(a_bin)} + payload ${sad_mb(a_pl)} + put_owned ${sad_mb(a_owned)} + ${n} x 48 B)')
	assert a_whole <= allow, 'store_document ${a_whole} B > ${allow} B: a per-child copy is back'
	// the sink row (store-b1 step, 12-14): a new object's sink entry is its hex key once for the
	// order list and once for the map, the map's slot and the order slot — at most 470 B (at
	// f24c17cd: 518 B, the key copied a third time when pushed onto the order list as a variable);
	// and a child's name goes straight into the parent's flat list or child list, so the whole is
	// at most its parts with no per-child allowance (at f24c17cd: 12.71 MB against 12.56)
	sad_say('STORE-174 SINK n=${n} put_owned ${a_owned / u64(n)} B an object (bound 470) | store_document ${sad_mb(a_whole)} MB against its parts ${sad_mb(
		a_bin + a_pl + a_owned)} MB')
	assert a_owned <= u64(n) * 470, 'put_owned ${a_owned / u64(n)} B an object > 470'
	assert a_whole <= a_bin + a_pl + a_owned, 'store_document ${a_whole} B > its parts ${a_bin +
		a_pl + a_owned} B: a per-child name or list slot is back'

	// the same objects, the same root
	mut sink0 := ObjectSink{}
	for p in pls {
		sink0.put(p)
	}
	for k in sink0.hex_keys(0) {
		assert sink.has_hex(k)
	}
	d2 := load_document_from(Getter(sink), root) or { panic('load: ${err}') }
	mut sink2 := ObjectSink{}
	assert store_document(mut sink2, d2, default_fanout) == root
}
