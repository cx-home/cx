module cxstore

import cx
import os

// load_alloc_174_diag_test.v — https://github.com/cx-home/cx-platform-store/issues/174 (WHERE of the
// load): load_document_from of a 12,000-child [index] allocates 22.04 MB (1.84 KB a child) where
// cx.parse of its text allocates 9.13 MB. This splits the load into its parts on an ObjectSink (no
// pack copy): the child-hash walk, the object reads, node_from_bin of each child's payload, the
// element re-wrap of load_item, and prints them. Census only: no bound.


// lad_say prints a census line and, with CX_T174_OUT set, appends it there (a passing test's
// stdout is not shown)
fn lad_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn lad_index(n int) cx.Document {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
}

fn lad_mb(b u64) string {
	x := f64(b) / 1e6
	return '${x:.2f}'
}

fn test_where_the_load_of_a_large_index_allocates_174() {
	$if !vgc ? {
		eprintln('load alloc 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	n := 12000
	doc := lad_index(n)
	mut sink := ObjectSink{}
	root := store_document(mut sink, doc, default_fanout)
	g := Getter(sink)
	gc_collect()
	mut a0 := gc_total_allocated()
	d2 := load_document_from(g, root) or { panic('load: ${err}') }
	a_load := gc_total_allocated() - a0
	assert d2.elements[0].element().items.len == n
	// the root's own object: its kind and the child list
	rp := g.get(root) or { panic('root') }
	lad_say('LOAD-174 n=${n} objects=${sink.len()} root kind=${rp[0]} len=${rp.len} load WHOLE ${lad_mb(a_load)} MB = ${a_load / u64(n)} B a child')
	if rp[0] != obj_node {
		lad_say('LOAD-174 root is not obj_node: no split')
		return
	}
	a0 = gc_total_allocated()
	mut hs := [][]u8{}
	collect_via(g, rp[2..34], mut hs)
	a_walk := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut pls := [][]u8{cap: hs.len}
	for h in hs {
		pls << g.get(h) or { panic('child') }
	}
	a_get := gc_total_allocated() - a0
	mut kinds := map[u8]int{}
	for p in pls {
		kinds[p[0]]++
	}
	a0 = gc_total_allocated()
	mut owns := []cx.Node{cap: pls.len}
	for p in pls {
		if p[0] == obj_node_inline {
			_, off := load_inline_items(g, p, 2) or { panic('inline') }
			owns << cx.node_from_bin(p[off..]) or { panic('bin') }
		} else if p[0] == obj_leaf {
			owns << leaf_node(p) or { panic('leaf') }
		}
	}
	a_bin := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut wr := []cx.Node{cap: owns.len}
	for o in owns {
		if o.is_element() {
			mut el := *o.element()
			wr << cx.mk_element(el)
		}
	}
	a_wrap := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	mut items := []cx.Node{cap: n}
	for p in pls {
		items << load_item_payload_174(g, p)
	}
	a_items := gc_total_allocated() - a0
	mut plen := 0
	for p in pls {
		plen += p.len
	}
	lad_say('LOAD-174 n=${n} children=${hs.len} kinds=${kinds} payload bytes=${plen} (${plen / n} a child)')
	lad_say('LOAD-174 n=${n} walk(collect_via) ${lad_mb(a_walk)} MB | get ${lad_mb(a_get)} MB | node_from_bin ${lad_mb(a_bin)} MB | re-wrap ${lad_mb(a_wrap)} MB | load_item of the payloads ${lad_mb(a_items)} MB')
	a0 = gc_total_allocated()
	txt := cx.parse(' [at identity="vendor/records/100001" address="sha256:0f3a9c1000000001b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]') or {
		panic('p')
	}
	a_one := gc_total_allocated() - a0
	lad_say('LOAD-174 one [at] parse ${a_one} B (${txt.elements.len} el)')
}

// load_item_payload_174 is load_item past its object read
fn load_item_payload_174(g Getter, payload []u8) cx.Node {
	match payload[0] {
		obj_leaf {
			return leaf_node(payload) or { panic('leaf') }
		}
		obj_node_inline {
			items, off := load_inline_items(g, payload, 2) or { panic('inline') }
			own := cx.node_from_bin(payload[off..]) or { panic('bin') }
			mut el := *own.element()
			el.items = items
			return cx.mk_element(el)
		}
		else {
			panic('kind ${payload[0]}')
		}
	}
}
