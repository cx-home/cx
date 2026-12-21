module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

// cx-platform-store#177 cost row: what a file:// journal's reopen (journal-open, the
// active log's replay included) takes over a log of oc_n entries —
// whole, and with a torn tail (the log cut inside its last record, the case the fix's
// resync reads). Median of oc_rounds opens each, lane on and off; one OPEN-177 line each.
// Prints only; rated by the judge base against fix.

const oc_n = 2000
const oc_rounds = 15

fn oc_open(url string, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open none')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

// oc_log — the active log under `root` (os.walk_ext skips dot files)
fn oc_log(root string) string {
	for e in os.ls(root) or { []string{} } {
		p := os.join_path(root, e)
		if os.is_dir(p) {
			f := oc_log(p)
			if f != '' {
				return f
			}
		} else if e == '.cxpack-active' {
			return p
		}
	}
	return ''
}

fn oc_median(mut v []i64) i64 {
	v.sort()
	return v[v.len / 2]
}

fn oc_row(lane bool) {
	root := os.join_path(os.temp_dir(), 'cx_oc177_${lane}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := oc_open(url, lane)
	for i in 1 .. oc_n + 1 {
		ev := (cx.parse('[fact n=${i} k="pv${i}q"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('actor-${i}q')),
			cx.mk_entry('authority', cx.mk_string('g'))])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
		assert !is_err_value(r)
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	pristine := os.join_path(root, 'pristine')
	work := os.join_path(root, 'work')
	os.cp_all(os.join_path(root, 's'), pristine, true) or { panic(err) }
	lp0 := oc_log(pristine)
	assert lp0 != '', 'an active log'
	whole := os.read_bytes(lp0) or { panic(err) }
	wurl := 'file://${work}'
	// each round opens a fresh copy of the closed store (copy outside the clock): whole,
	// then torn — the copy's log cut 3 bytes short of its end
	mut tw := []i64{}
	mut tt := []i64{}
	for _ in 0 .. oc_rounds {
		for torn in [false, true] {
			os.rmdir_all(work) or {}
			os.cp_all(pristine, work, true) or { panic(err) }
			if torn {
				os.write_file_array(oc_log(work), whole[..whole.len - 3]) or { panic(err) }
			}
			t0 := time.sys_mono_now()
			jj := oc_open(wurl, lane)
			dt := i64(time.sys_mono_now() - t0)
			journal_stdlib_builtin('journal-close', [jj]) or { cx.mk_null() }
			if torn {
				tt << dt
			} else {
				tw << dt
			}
		}
	}
	println('OPEN-177 lane=${lane} entries=${oc_n} log=${whole.len} B: whole ${f64(oc_median(mut tw)) / 1000.0:.1f} us, torn tail ${f64(oc_median(mut tt)) / 1000.0:.1f} us (median of ${oc_rounds})')
}

fn test_open_cost_177() {
	defer {
		g_jrn_run_lane = false
	}
	oc_row(true)
	oc_row(false)
}
