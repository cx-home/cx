module store

// cx-platform-store#151 ADDENDUM 6, P13 jrn-ts-and-reserve (2): the active
// log's block reservation (cxstore HeldAppend.append_place, F_PREALLOCATE)
// grows with what the log owns, so the file:// row — 12,000 entries written
// as 60 `journal-append-all` calls of 200 at durability none — makes at most
// 8 reservations, lane on and lane off (box-p 12-08 18:18 ET, store main
// 390fa6c3: 19-22 a row). Every entry reads back after a reopen and the
// chain verifies (the log's readers are unchanged; its bytes are pinned in
// cxstore/held_append_reserve_151_test.v).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn jrs_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}]]]') or {
		panic('parse')
	}).elements[0]
}

fn jrs_open(url string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-1')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jrs_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

// jrs_row — the 12k row; answers the reservations it made (under the op-lock + owed)
fn jrs_row(lane bool, dir string, n int) u64 {
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = false
	}
	j := jrs_open('file://${dir}')
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:sync')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('sync/x')),
		cx.mk_entry('durability', cx.mk_string('none'))])
	mut evs := []cx.Node{cap: n}
	for i in 0 .. n {
		evs << jrs_ev(i)
	}
	a0, b0, f0 := cxstore.res_counts()
	for i := 0; i < n; i += 200 {
		end := if i + 200 < n { i + 200 } else { n }
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs[i..end]), at]) or {
			panic('append-all')
		}
		assert !is_err_value(r), render_canonical(r)
	}
	jrs_close(j)
	a1, b1, f1 := cxstore.res_counts()
	assert f1 == f0, 'a reservation failed'
	return (a1 - a0) + (b1 - b0)
}

fn jrs_check_reopen(lane bool, dir string, n int) {
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = false
	}
	j := jrs_open('file://${dir}')
	defer {
		jrs_close(j)
	}
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('sync/x')]) or { panic('head') }
	assert h.is_element()
	assert jrn_entry_attr(h.element(), 'seq') == '${n}', 'head after reopen: ${render_canonical(h)}'
	for seq in 1 .. n + 1 {
		r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string('sync/x')]) or {
			panic('read')
		}
		assert r.is_element(), 'seq ${seq} reads back nothing after a reopen'
		assert jrn_entry_attr(r.element(), 'seq') == '${seq}'
	}
	v := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([
		cx.mk_entry('stream', cx.mk_string('sync/x')),
	])]) or { panic('verify') }
	assert v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true', render_canonical(v)
}

fn test_the_12k_file_row_makes_at_most_8_reservations_151() {
	$if !macos {
		return
	}
	caps_set_all()
	n := 12_000
	for lane in [true, false] {
		dir := os.join_path(os.temp_dir(), 'jrs-151-${os.getpid()}-${lane}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		res := jrs_row(lane, dir, n)
		println('JRS lane=${lane} n=${n} reservations=${res}')
		jrs_check_reopen(lane, dir, n)
		assert res <= 8, 'lane=${lane}: the ${n}-entry file:// row made ${res} reservations; the gate is 8 (store#151 ADDENDUM 6 F3)'
	}
}
