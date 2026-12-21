module store

import code { caps_set_all, codec_program_value, new_env, render_canonical }
import cx
import cxstore
import encoding.hex
import os

// store_doc_alloc_174_test.v — https://github.com/cx-home/cx-platform-store/issues/174 (DESIGN-174
// piece 174-a): put-doc and get-doc of an [index] element of n [at identity= address= at=] children
// (connector#75's sync index, the issue's micro) each allocate at most 4x the element's canonical
// bytes, linear in n, with the address equal for the same element and get's answer equal to the
// element put. It prints M1: the bytes each step of the two calls allocates (the census the fixes
// stand or fall by), on a file:// store as the micro opens it.

const sda_bar = 4.0 // bytes allocated / canonical bytes, put and get each


// sda_say prints a census line and, with CX_T174_OUT set, appends it there (a passing test's
// stdout is not shown)
fn sda_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn sda_index(n int) cx.Node {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	d := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	return d.elements[0]
}

fn sda_settle() {
	gc_collect()
}

fn sda_mb(b u64) string {
	x := f64(b) / 1e6
	return '${x:.2f}'
}

fn sda_x(b u64, c int) string {
	x := f64(b) / f64(c)
	return '${x:.1f}'
}

struct SdaRead {
	canon   int
	put     u64
	get     u64
	node    u64
	nhash   u64
	address string
}

// the addresses of the 2,400- and 12,000-child index on store main 97b05a8a (M1): a fix keeps them
const sda_golden = {
	2400:  'sha2-256:cf22a17dff7343f1447cdcbb29e6aa9f41dfb86ed68d1dd5a218fb35e37a3969'
	12000: 'sha2-256:210f002685ce61e05f22d42b7a99b734af59fe940f77929c6dc79dc0d643ab4c'
}

// sda_run puts and gets the index of n children on a fresh file:// store and prints M1's rows
fn sda_run(n int) SdaRead {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_sda174_${os.getpid()}_${n}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	ms := store_for_guard(h) or { panic('guard') }
	ix := sda_index(n)
	sda_settle()
	// put side: the steps the prepare and the store make, alone
	mut a0 := gc_total_allocated()
	text := render_canonical(ix)
	a_canon := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	nh := cx.cx_node_hash(ix) or { panic('node hash') }
	a_nhash := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	th, _ := cx.cx_text_hash_doc(text) or { panic('text hash doc') }
	a_thash := gc_total_allocated() - a0
	sda_settle()
	a0 = gc_total_allocated()
	r := store_stdlib_builtin('store-put-doc', [h, ix]) or { panic('put') }
	a_put := gc_total_allocated() - a0
	address := r.string_value()
	assert address.starts_with('sha2-256:'), render_canonical(r)
	// get side: the steps get-doc makes on a local store, alone, then the whole call
	sda_settle()
	a0 = gc_total_allocated()
	node := store_doc_node(ms, address) or { panic('doc node: ${err}') }
	a_node := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	gtext := store_doc_text(ms, address) or { panic('doc text: ${err}') }
	a_text := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	rh := cx.cx_text_hash(gtext) or { panic('rehash') }
	a_rehash := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	parsed := cx.parse(gtext) or { panic('parse') }
	a_parse := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	pv := codec_program_value(parsed.elements[0])
	a_pv := gc_total_allocated() - a0
	sda_settle()
	mut env := new_env()
	a0 = gc_total_allocated()
	g := store_stdlib_builtin_env('store-get-doc', [h, cx.mk_string(address)], mut env) or {
		panic('get')
	}
	a_get := gc_total_allocated() - a0
	c := text.len
	sda_say('M1-174 n=${n} backend=${ms.backend} model=${ms.model} canonical=${c} B address=${address}')
	sda_say('M1-174 n=${n} put  render_canonical ${sda_mb(a_canon)} MB | cx_node_hash ${sda_mb(a_nhash)} MB | cx_text_hash_doc ${sda_mb(a_thash)} MB | put-doc WHOLE ${sda_mb(a_put)} MB = ${sda_x(a_put, c)}x canonical (bar ${sda_bar}x)')
	sda_say('M1-174 n=${n} get  store_doc_node ${sda_mb(a_node)} MB | store_doc_text ${sda_mb(a_text)} MB | cx_text_hash ${sda_mb(a_rehash)} MB | cx.parse ${sda_mb(a_parse)} MB | codec_program_value ${sda_mb(a_pv)} MB | get-doc WHOLE ${sda_mb(a_get)} MB = ${sda_x(a_get, c)}x canonical (bar ${sda_bar}x)')
	sda_say('M1-174 n=${n} hashes node=${nh == address} text=${th == address} rehash=${rh == address} gettext_eq=${gtext == text} node_eq=${render_canonical(node) == text} pv_eq=${render_canonical(pv) == render_canonical(g)}')
	assert render_canonical(g) == render_canonical(codec_program_value(ix)), 'get answers the element put'
	return SdaRead{
		canon:   c
		put:     a_put
		get:     a_get
		node:    a_node
		nhash:   a_nhash
		address: address
	}
}

// C1 (the step): get-doc of an object-graph document answers the tree its objects load to,
// checked by that tree's node hash, so the whole call allocates at most 1.1x what the load and
// one cx_node_hash allocate alone (store main 97b05a8a: 88.01 MB against 22.04 + 33.61 MB at
// 12,000 — render + rehash through text + parse on top of the load); the
// address is the golden one and the answer equals the element put (asserted in sda_run). The
// issue's bar (put and get each <= 4x the canonical bytes) is printed, not asserted, until the
// pieces after C1 reach it: M1 put the floor of a parsed tree alone at 4.9x.
fn test_get_doc_of_a_large_index_allocates_no_more_than_loading_and_hashing_its_tree_174() {
	$if !vgc ? {
		eprintln('doc alloc 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	for n in [2400, 12000] {
		rd := sda_run(n)
		assert rd.address == sda_golden[n], 'n=${n}: address ${rd.address}'
		assert f64(rd.get) <= 1.1 * f64(rd.node + rd.nhash), 'n=${n}: get-doc allocates ${rd.get} B, the load ${rd.node} B + a node hash ${rd.nhash} B'
		put_ok := f64(rd.put) <= sda_bar * f64(rd.canon)
		get_ok := f64(rd.get) <= sda_bar * f64(rd.canon)
		sda_say('BAR-174 n=${n} put ${sda_x(rd.put, rd.canon)}x get ${sda_x(rd.get, rd.canon)}x (bar ${sda_bar}x) ${if put_ok && get_ok { 'MET' } else { 'NOT MET' }}')
	}
}

// the getter's object reads (WHERE row 2, issuecomment-7650849216): reading each object of the
// 12,000-child index through the store's getter, page cache off, allocates at most its payload
// bytes + 64 B an object (judge 06:36); store main e83c18db:
// 7.25 MB for 12,389 objects of ~215 B — an os.join_path per active-log read and an object_name
// digest per verify on top of the payload
fn test_the_store_getters_object_reads_allocate_their_payloads_174() {
	$if !vgc ? {
		eprintln('doc alloc 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	caps_set_all()
	n := 12000
	root := os.join_path(os.temp_dir(), 'cx_store_sdr174_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	mut ms := store_for_guard(h) or { panic('guard') }
	address := (store_stdlib_builtin('store-put-doc', [h, sda_index(n)]) or { panic('put') }).string_value()
	r := store_root(ms, address) or { panic('root') }
	g := store_graph_getter(ms)
	mut hs := [][]u8{}
	mut pay := u64(0)
	for k, p in cxstore.mark_live(g, [r]) {
		hs << hex.decode(k) or { panic('hex') }
		pay += u64(p.len)
	}
	ms.obj_cache = map[string][]u8{}
	gc_collect()
	cold_nofill_enter()
	a0 := gc_total_allocated()
	for x in hs {
		g.get(x) or { panic('get') }
	}
	a := gc_total_allocated() - a0
	cold_nofill_exit()
	bound := pay + u64(64 * hs.len)
	sda_say('READS-174 n=${n} objects=${hs.len} payload=${pay} B reads allocate ${a} B (bound ${bound} B = payload + 64 B an object)')
	store_stdlib_builtin('store-close', [h]) or {}
	assert a <= bound, 'the getter reads of ${hs.len} objects allocate ${a} B for ${pay} B of payload'
}
