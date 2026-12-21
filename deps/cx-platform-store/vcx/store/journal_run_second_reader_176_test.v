module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#176 (design-store151n, open item 2): what a second reader sees after a
// delete-doc erased a laned payload. The supported cross-process shape on a local root is ONE
// writer + N READ-ONLY readers (stdlib_store.v #1005 guard, journal.md §3.3): a second
// writable open in another process is refused, so "another process" is a read-only open. A
// read-only open is a MemStore of its own (never shared, store_find_shared) with a run
// directory of its own, the same objects a read-only open in another process holds; this file
// opens it in-process so the writer and the reader run in one test.
//
//   (1) reader A (read-only) loaded its directory (it read seq 3 and seq 119) before writer W
//       erased seq 3 (a sealed run), seq 60 and seq 119 (the active log). A's view is a snapshot until
//       journal:head-fresh retakes it: before that, A answers as a classic reader does (the
//       lane-off arm, payload documents, deleted by the same calls); after it, A reads both
//       payloads erased and verify counts the three erased (seq 3, 60, 119), with the chain
//       unchanged.
//   (2) a second WRITABLE handle in the same process shares the live store (#628) and its run
//       directory: it reads an erasure the moment W makes it.
// Printed as SECOND-READER-176.

struct SrSeen {
mut:
	pre  string // A reads seqs 3 / 119 / 4 before the delete
	mid  string // A, after W's delete, before head-fresh
	post string // A, after head-fresh
	vfy  string // A's verify after head-fresh: valid / head-hash equal / unattributed-missing
	w    string // W after its own delete
	w2   string // a second writable handle (lane on only)
}

fn sr_open(url string, ro bool, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	opts := if ro {
		cx.mk_map([cx.mk_entry('read-only', cx.mk_string('true'))])
	} else {
		cx.mk_map([])
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme'), opts]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url} ro=${ro}: ${render_canonical(j)}'
	return j
}

fn sr_append(j cx.Node, i int) string {
	ev := (cx.parse('[fact n=${i} k="v${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r) && r.is_element(), 'append ${i}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn sr_store(j cx.Node) cx.Node {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jrn_store_handle(jj.store_id)
}

fn sr_delete(j cx.Node, addr string) string {
	r := store_stdlib_builtin('store-delete-doc', [sr_store(j), cx.mk_string(addr)]) or {
		panic('delete')
	}
	return render_canonical(r)
}

// sr_has — 1 when seq reads with its event, 0 when it reads event-less, '-' no entry
fn sr_has(j cx.Node, seq int) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq))]) or { return 'x' }
	if !r.is_element() || r.element().name != 'entry' {
		return '-'
	}
	return if jrn_entry_event(*r.element()).is_element() { '1' } else { '0' }
}

fn sr_reads(j cx.Node, seqs []int) string {
	mut out := []string{}
	for s in seqs {
		out << sr_has(j, s)
	}
	return out.join('')
}

fn sr_verify(j cx.Node, head string) string {
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or { panic('verify') }
	assert r.is_element(), 'verify: ${render_canonical(r)}'
	v := *r.element()
	return 'valid=${jrn_entry_attr(v, 'valid')} head=${jrn_entry_attr(v, 'head-hash') == head} missing=${jrn_entry_attr(v, 'unattributed-missing')}'
}

fn sr_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn sr_arm(lane bool) SrSeen {
	tag := if lane { 'on' } else { 'off' }
	root := os.join_path(os.temp_dir(), 'cx_sr176_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 4 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	w := sr_open(url, false, lane)
	mut addrs := []string{}
	for i in 1 .. 121 {
		addrs << sr_append(w, i)
	}
	wj, _, _ := jrn_get_open(w)
	if lane {
		assert jrun_frame_of(wj.store_id, 'acme', '', 3) != none, 'the lane holds seq 3'
		mut ms := store_lookup(wj.store_id) or { panic('store') }
		cat := jrun_catalog(mut ms) or { panic(err) }
		assert cat.len > 0 && cat[0].first_seq <= 3
			&& cat.last().first_seq + cat.last().count - 1 < 119, 'seq 3 in a sealed run, seq 119 in the active log'
	}
	r0 := journal_stdlib_builtin('journal-verify', [w, cx.mk_map([])]) or { panic('verify') }
	head := jrn_entry_attr(r0.element(), 'head-hash')
	mut seen := SrSeen{}
	a := sr_open(url, true, lane)
	aj, _, _ := jrn_get_open(a)
	assert aj.store_id != wj.store_id
	ams := store_lookup(aj.store_id) or { panic('a store') }
	wms := store_lookup(wj.store_id) or { panic('w store') }
	assert voidptr(ams) != voidptr(wms), 'the read-only open is a store of its own'
	seen.pre = sr_reads(a, [3, 119, 4])
	mut w2 := cx.mk_null()
	if lane {
		w2 = sr_open(url, false, true)
		assert sr_has(w2, 60) == '1'
	}
	g_jrn_run_lane = lane
	assert sr_delete(w, addrs[2]) == 'true', 'W erases seq 3'
	assert sr_delete(w, addrs[118]) == 'true', 'W erases seq 119'
	seen.w = sr_reads(w, [3, 119, 4])
	assert sr_delete(w, addrs[59]) == 'true', 'W erases seq 60'
	if lane {
		seen.w2 = sr_reads(w2, [60, 3, 61])
		sr_close(w2)
	}
	seen.mid = sr_reads(a, [3, 119, 4])
	hf := journal_stdlib_builtin('journal-head-fresh', [a]) or { panic('head-fresh') }
	assert !is_err_value(hf), 'head-fresh: ${render_canonical(hf)}'
	seen.post = sr_reads(a, [3, 119, 4])
	seen.vfy = sr_verify(a, head)
	sr_close(a)
	sr_close(w)
	return seen
}

fn test_a_reader_loaded_before_a_delete_reads_it_erased_after_head_fresh() {
	on := sr_arm(true)
	off := sr_arm(false)
	println('SECOND-READER-176: lane on  pre=${on.pre} mid=${on.mid} post=${on.post} ${on.vfy} | W=${on.w} W2=${on.w2}')
	println('SECOND-READER-176: lane off pre=${off.pre} mid=${off.mid} post=${off.post} ${off.vfy} | W=${off.w}')
	// both arms: A read both payloads before the delete; W reads them erased after it
	assert on.pre == '111' && off.pre == '111'
	assert on.w == '001' && off.w == '001'
	// a second writable handle shares the directory: the erasure is there at once
	assert on.w2 == '001', 'a second writable handle reads seq 60 erased at once: ${on.w2}'
	// before head-fresh A answers from its snapshot as a classic reader does
	assert on.mid == off.mid, 'A before head-fresh: lane on ${on.mid}, lane off ${off.mid}'
	// after head-fresh A reads both erased, the sibling whole, and verify counts three erased
	assert on.post == '001', 'A after head-fresh reads seq 3 / 119 erased: ${on.post}'
	assert on.post == off.post
	assert on.vfy == 'valid=true head=true missing=3', on.vfy
	assert on.vfy == off.vfy, 'verify: lane on ${on.vfy}, lane off ${off.vfy}'
}
