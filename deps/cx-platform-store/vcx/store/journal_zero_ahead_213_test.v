module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import time

// https://github.com/cx-home/cx-platform-store/issues/213: a journal at `background` whose flusher keeps the
// log's space written ahead. The store's directory is copied while the journal is open and its flusher
// runs — what a killed process leaves — and the copy is opened: every append acknowledged before the
// copy is there, and the chain verifies. The rules of the log itself: cxstore/active_log_zero_*_213_test.v.

fn jza_open(url string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme'),
		cx.mk_map([cx.mk_entry('durability', cx.mk_string('background')),
			cx.mk_entry('flush-interval-ms', cx.mk_string('2'))])]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jza_append(j cx.Node, i int) {
	ev := (cx.parse('[fact n=${i} k="pv${i}q" pad="${'x'.repeat(i % 400)}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('a')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn jza_verify(url string) string {
	j := jza_open(url)
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or { panic('verify') }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return render_canonical(r)
}

fn jza_logs(dir string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		if os.is_dir(p) {
			out << jza_logs(p)
		} else if e == '.cxpack-active' {
			out << p
		}
	}
	return out
}

// the zeros a log ends in
fn jza_zeros(path string) int {
	d := os.read_bytes(path) or { return -1 }
	mut n := 0
	for n < d.len && d[d.len - 1 - n] == 0 {
		n++
	}
	return n
}

fn test_a_killed_background_journal_reopens_with_every_append() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jza213_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	j := jza_open('file://${root}/s')
	mut seen := 0
	mut n := 0
	puts := cxstore.held_map_puts()
	for round in 0 .. 12 {
		for _ in 0 .. 150 {
			n++
			jza_append(j, n)
		}
		time.sleep(6 * time.millisecond) // a pass or more of the flusher
		copy := '${root}/kill${round}'
		os.cp_all('${root}/s', copy, true) or { panic(err) }
		for l in jza_logs(copy) {
			if jza_zeros(l) >= 16384 {
				seen++
			}
		}
		v := jza_verify('file://${copy}')
		assert v.contains('valid=true') && v.contains('checked-to=${n}'), 'round ${round}: ${v}'
	}
	$if macos {
		assert seen > 0, 'no copy held space written ahead: the test read nothing'
		mapped := cxstore.held_map_puts() - puts
		println('killed journal 213: 12 copies, ${mapped} of ${n} appends through the map')
		assert mapped > u64(n / 2)
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	for l in jza_logs('${root}/s') {
		assert jza_zeros(l) < 64, 'a clean close leaves ${jza_zeros(l)} zeros on ${l}'
	}
	v := jza_verify('file://${root}/s')
	assert v.contains('valid=true') && v.contains('checked-to=${n}'), v
}

fn jza_files(dir string) i64 {
	mut total := i64(0)
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		total += if os.is_dir(p) { jza_files(p) } else { i64(os.file_size(p)) }
	}
	return total
}

// the record of the 60 B census (journal_run_seal_stream_151_test.v, which reads it at `none`)
fn jza_census_append(j cx.Node, i int) {
	ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:sync${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))])
	opts := cx.mk_map([
		cx.mk_entry('clock', cx.mk_string('2026-12-08T13:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000:03}Z')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at, opts]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

// a close at `background` leaves no space written ahead: the store's files stay under the census's
// gate, and the next open (which cuts what lies past the last record) finds nothing to cut
fn test_a_background_close_leaves_the_log_at_its_last_record() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jza213c_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jza_open(url)
	n := 12000
	mut open_len := u64(0)
	for i in 1 .. n + 1 {
		jza_census_append(j, i)
		if i % 1000 == 500 {
			time.sleep(6 * time.millisecond)
			for l in jza_logs('${root}/s') {
				if jza_zeros(l) >= 16384 {
					open_len++
				}
			}
		}
	}
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	// cx-platform-store#197 P5: the close does not wait for a running background seal (its
	// records stay in the log for the next open); this case reads the sealed store's files, so
	// the job in flight ends first and the close adopts it, as the close did before
	jrun_seal_bg_wait(ms)
	// the seal runs under the op-lock, as every seal of the log does (its caller holds it): the
	// background flusher holds it while it lands a commit's deferred flush (cx-platform-store#213 B)
	store_lock_enter(mut ms)
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	$if macos {
		assert open_len > 0, 'the open log never held space written ahead: the test read nothing'
	}
	per := f64(jza_files('${root}/s')) / f64(n)
	eprintln('zero-ahead 213: ${per:.1f} B a record on disk after a close at background, ${n} records, sealed')
	assert per <= 60.0, 'all store files ${per:.1f} B a record (gate 60)'
	// a log with records of its own: the zeros past them go at the close too
	j2 := jza_open(url)
	mut ahead := false
	for i in n + 1 .. n + 201 {
		jza_census_append(j2, i)
		if i % 50 == 0 {
			time.sleep(6 * time.millisecond)
			ahead = ahead || jza_logs('${root}/s').any(jza_zeros(it) >= 16384)
		}
	}
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	$if macos {
		assert ahead, 'the second log never held space written ahead: the test read nothing'
	}
	logs := jza_logs('${root}/s')
	assert logs.len == 1, '${logs}'
	before := os.stat(logs[0]) or { panic(err) }
	v := jza_verify(url)
	assert v.contains('valid=true') && v.contains('checked-to=${n + 200}'), v
	after := os.stat(logs[0]) or { panic(err) }
	assert after.size == before.size && after.inode == before.inode, 'the open cut the log: ${before.size} -> ${after.size} B'
}
