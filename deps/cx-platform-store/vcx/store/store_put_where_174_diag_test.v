module store

import code { caps_set_all, find_err_at_rest }
import cx
import cxstore
import os

// store_put_where_174_diag_test.v — https://github.com/cx-home/cx-platform-store/issues/174
// (census only, no bound): where put-doc WHOLE of the issue's [index] element allocates — its
// prep (node lane: address + canonical text), its run (the checks, store_document into the
// store's sink, the root insert, the feed, the follows), and store_document alone into a fresh
// sink as the control. Rows go to stdout and, with CX_T174_OUT set, to that file.

fn spw_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

// the issue's element, as store_doc_alloc_174_test.v builds it
fn spw_index(n int) cx.Node {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	d := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	return d.elements[0]
}

fn spw_mb(b u64) string {
	x := f64(b) / 1e6
	return '${x:.2f}'
}

fn spw_run(n int) {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_spw174_${os.getpid()}_${n}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	ms := store_for_guard(h) or { panic('guard') }
	ix := spw_index(n)
	gc_collect()
	mut a0 := gc_total_allocated()
	_ = find_err_at_rest(ix)
	a_err := gc_total_allocated() - a0
	a0 = gc_total_allocated()
	_ = vis_put_check(ms, ix)
	a_vis := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	// the prep the put-doc verb takes: the hash-only one where it applies (store_put_prep_hash)
	prep := store_put_prep_hash(ms, ix) or { store_put_prep_doc(ms, ix, []cx.Node{}, unsafe { nil }) }
	a_prep := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	r := store_stdlib_builtin_with('store-put-doc', [h, ix], prep) or { panic('put') }
	a_run := gc_total_allocated() - a0
	gc_collect()
	mut sink := cxstore.ObjectSink{}
	a0 = gc_total_allocated()
	sroot := cxstore.store_document(mut sink, cx.Document{
		elements: prep.elems
	}, cxstore.default_fanout)
	a_sd := gc_total_allocated() - a0
	c := prep.canonical.len
	line := 'WHERE-PUT-174 n=${n} canonical=${c} B | find_err_at_rest ${spw_mb(a_err)} | vis_put_check ${spw_mb(a_vis)} | prep ${spw_mb(a_prep)} MB | run ${spw_mb(a_run)} MB (store_document alone ${spw_mb(a_sd)} MB, ${sink.len()} objects) | prep+run ${spw_mb(
		a_prep + a_run)} MB = ${f64(a_prep + a_run) / f64(c):.2f}x | address ${r.string_value() == prep.hash} root ${sroot.hex()}'
	spw_say(line)
	store_stdlib_builtin('store-close', [h]) or {}
}

fn test_put_doc_where_174() {
	$if !vgc ? {
		eprintln('put where 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	for n in [2400, 12000] {
		spw_run(n)
	}
}
