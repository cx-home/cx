module store

// journal_run_held_212_test.v — https://github.com/cx-home/cx-platform-store/issues/212:
// once a page's run record is in the log, no stream holds its bytes.
//   (1) pages on several streams, durability none, settled: no stream's encoder has a buffer
//       (red: one whole page record a stream, for as long as the store is open);
//   (2) a record staged and not yet flushed still takes the next append's frame: single
//       appends under one flush hold are one run, and every record reads back after a reopen.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const jrh_page = 200
const jrh_streams = 5

fn jrh_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-1')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jrh_add(j cx.Node, stream string, from int, n int) {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none')), cx.mk_entry('stream', cx.mk_string(stream))]
	mut evs := []cx.Node{cap: n}
	for i in from .. from + n {
		evs << (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"]]]') or {
			panic('parse')
		}).elements[0]
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

fn jrh_held(store_id int) (int, int) {
	dir := jrn_run_dir(store_id, false)
	mut bytes := 0
	for _, st in dir.streams {
		bytes += st.enc.buf.cap
	}
	return dir.streams.len, bytes
}

fn test_no_stream_holds_a_written_record_212() {
	root := os.join_path(os.temp_dir(), 'cx_jrun_held212_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrh_open(url)
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	for p in 0 .. 3 {
		for s in 0 .. jrh_streams {
			jrh_add(j, 's${s}', 1 + p * jrh_page, jrh_page)
		}
	}
	// single appends and a small page after the big ones: the frame-at-a-time path
	for i in 0 .. 3 {
		jrh_add(j, 's0', 1 + 3 * jrh_page + i, 1)
	}
	ms.obj_pack.leadio_settle() or { panic(err) }
	n, held := jrh_held(jj.store_id)
	eprintln('held 212: ${n} streams hold ${held} B of written run records')
	assert n >= jrh_streams
	assert held == 0, '${n} streams hold ${held} B of run records already in the log'
	c := journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
	assert !is_err_value(c), render_canonical(c)
	j2 := jrh_open(url)
	for s in 0 .. jrh_streams {
		want := 3 * jrh_page + if s == 0 { 3 } else { 0 }
		v := journal_stdlib_builtin('journal-verify', [j2, cx.mk_map([
			cx.mk_entry('stream', cx.mk_string('s${s}')),
		])]) or { panic('verify') }
		txt := render_canonical(v)
		assert !is_err_value(v), txt
		assert txt.contains('${want}'), 's${s}: ${txt}'
	}
	journal_stdlib_builtin('journal-close', [j2]) or { panic('close') }
}

// the staged record is the encoder's only copy of its bytes: a second frame goes on it
fn test_a_staged_record_takes_the_next_frame_212() {
	root := os.join_path(os.temp_dir(), 'cx_jrun_held212b_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jrh_open('file://${root}/s')
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	mut dir := jrn_run_dir(jj.store_id, true)
	dir.mu.lock()
	mut st := jrn_run_stream_locked(mut dir, ms, jj.tenant, 'f')
	mut want := jrn_run_enc_start(jj.tenant, 'f', jj.hash_algo, 1, '', 0) or { panic(err) }
	mut prev := ''
	for i in 0 .. 5 {
		h := 'sha2-256:' + '${i:064x}'
		f := JrnRunFrame{
			actor:     'a${i % 2}'
			authority: 'b'
			ts:        '2026-12-16T12:00:0${i}Z'
			payload:   '[n ${i}]'
			hash:      h
		}
		assert jrn_run_put_frame_locked(mut st, jj, mut ms, 'f', 1 + i, prev, f, 5 - i)
		want.add(f.actor, f.authority, f.ts, f.payload, f.hash) or { panic(err) }
		prev = h
		assert st.enc.buf.cap == 0, 'frame ${i}: the encoder holds the staged bytes too'
	}
	assert st.runs.len == 1 && st.runs[0].count == 5
	assert ms.obj_pack.run_staged(st.runs[0].staged) == want.buf
	ms.obj_pack.run_drop()
	st.runs.clear()
	dir.mu.unlock()
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
}
