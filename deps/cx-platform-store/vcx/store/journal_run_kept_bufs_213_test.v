module store

// journal_run_kept_bufs_213_test.v — https://github.com/cx-home/cx-platform-store/issues/213 C2:
// a laned file:// append's two buffers.
// (1) the frame's record: each append's commit staged a new run record, its body a new buffer
//     (jrn_run_enc_start); the log writes it and lets it go. Green: the encoder fills a body the
//     log has written (the backend keeps a few, cxstore run_body), so an emit allocates that
//     buffer's bytes less.
// (2) the entry's canonical text: written into the kept writer's buffer by a push a string and a
//     push a byte (the padding's ~60), the old path; green: sized once and written in place.
// The bytes do not move: the same records through the old paths (g_jrn_run_exp bit 32) end on
// the same chain head, payload for payload, on file:// and on mem://; and four writers on one
// store, each its own handle and stream, read back every payload after a reopen.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

const kb213_n = 400

// kb213_frame — the bytes the frame's buffer was an append at this record (its body's size,
// jrn_run_enc_start's sizing: ~32 + the names + the payload + 96); the file:// arm must save
// at least this much an emit
const kb213_frame = 300

// kb213_mem_tol — what two runs of one build read apart on mem:// (no record buffer there)
const kb213_mem_tol = 96

fn kb213_dir(tag string) string {
	return os.join_path(os.temp_dir(), 'cx-kb213-${tag}-${os.getpid()}')
}

fn kb213_open(url string) cx.Node {
	caps_set_all()
	opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string('background')),
		cx.mk_entry('flush-interval-ms', cx.mk_string('10'))])
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17'),
		opts]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

// the connector's kept bus-publish row, as the issue's program builds it
fn kb213_rec(i int) cx.Node {
	return (cx.parse("[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='2026-12-16T04:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000000:06}Z' [detail [outbound gateway='order-events' verb='order-events/publish-order' attempts=1]]]") or {
		panic('parse audit')
	}).elements[0]
}

struct Kb213Run {
	per  i64
	head string
	pays []string
}

fn kb213_run(tag string, file bool, exp int) Kb213Run {
	was := g_jrn_run_exp
	g_jrn_run_exp = was | exp
	defer {
		g_jrn_run_exp = was
	}
	dir := kb213_dir(tag)
	os.rmdir_all(dir) or {}
	j := kb213_open(if file { 'file://${dir}' } else { 'mem://kb213-${tag}-${os.getpid()}' })
	b := audit_bind_install([j, cx.mk_string('tenant-17'), cx.mk_string('cx:audit')])
	assert !is_err_value(b), render_canonical(b)
	mut recs := []cx.Node{cap: kb213_n + 50}
	for i in 0 .. kb213_n + 50 {
		recs << kb213_rec(i)
	}
	for i in 0 .. 50 {
		r := audit_emit_bound_fast([recs[i]])
		assert r.is_element() && r.element().name == 'audit-receipt', render_canonical(r)
	}
	mut lists := [][]cx.Node{cap: kb213_n}
	for i in 50 .. kb213_n + 50 {
		lists << [recs[i]]
	}
	a0 := gc_thread_allocated()
	for l in lists {
		r := audit_emit_bound_fast(l)
		if !r.is_element() || r.element().name != 'audit-receipt' {
			panic(render_canonical(r))
		}
	}
	a1 := gc_thread_allocated()
	sid := kb213_store(j)
	mut pays := []string{cap: kb213_n + 50}
	for s in 1 .. kb213_n + 51 {
		p, a := jrn_run_payload_at(sid, 'tenant-17', 'cx:audit', s) or {
			panic('no laned frame ${s}')
		}
		assert a == jrn_run_payload_addr(p)
		pays << p
	}
	head := render_canonical(journal_stdlib_builtin('journal-head', [j, cx.mk_string('cx:audit')]) or {
		panic('head')
	})
	audit_bind_release()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	os.rmdir_all(dir) or {}
	return Kb213Run{
		per:  i64(a1 - a0) / kb213_n
		head: head.all_after('sha2-256:')[..64]
		pays: pays
	}
}

fn kb213_store(j cx.Node) int {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jj.store_id
}

fn test_a_file_emit_fills_a_kept_record_buffer_213() {
	new := kb213_run('fnew', true, 0)
	old := kb213_run('fold', true, 32)
	println('kept-bufs 213 file://: ${new.per} B an emit (the old paths: ${old.per} B; saved ${old.per - new.per}, bar ${kb213_frame})')
	assert new.pays == old.pays, 'a payload moved'
	assert new.head == old.head, 'the chain moved: ${new.head} against ${old.head}'
	assert old.per - new.per >= kb213_frame, 'an emit allocates ${new.per} B against ${old.per} B on the old paths: the record buffer is still new an append (bar: ${kb213_frame} B less)'
}

fn test_a_mem_emit_hashes_the_same_and_allocates_no_more_213() {
	new := kb213_run('mnew', false, 0)
	old := kb213_run('mold', false, 32)
	println('kept-bufs 213 mem://: ${new.per} B an emit (the old paths: ${old.per} B)')
	assert new.pays == old.pays, 'a payload moved'
	assert new.head == old.head, 'the chain moved: ${new.head} against ${old.head}'
	// (two runs of the same code read up to ~50 B apart: 2,934 against 2,888 at 58af29dc)
	assert new.per <= old.per + kb213_mem_tol, 'an emit allocates ${new.per} B against ${old.per} B on the old paths'
}

// ── four writers on one store ─────────────────────────────────────────────

const kb213_w = 4
const kb213_wn = 300

struct Kb213Arg {
	k int
	j cx.Node
mut:
	gate &u64
	bad  &u64
	done &u64 // the entries this writer has appended
}

// a reader in the same process while the writers run: every entry a writer has answered for
// reads back as its payload (a body the log wrote and the next encoder refilled would show
// here, before any reopen)
struct Kb213Read {
	sid int
mut:
	gate  &u64
	stop  &u64
	dones []&u64
	wrong &u64
	reads &u64
}

fn kb213_read(a Kb213Read) {
	for stdatomic.load_u64(a.gate) == 0 {
	}
	for stdatomic.load_u64(a.stop) == 0 {
		for k in 0 .. kb213_w {
			n := int(stdatomic.load_u64(a.dones[k]))
			// the newest entries (their records the ones staged and published while this runs)
			from := if n > 64 { n - 64 } else { 0 }
			for i in from .. n {
				want, _ := jrn_run_payload(kb213_ev(k, i)) or { panic('payload') }
				p, _ := jrn_run_payload_at(a.sid, 'tenant-17', 'w${k}', i + 1) or {
					stdatomic.add_u64(a.wrong, 1)
					continue
				}
				if p != want {
					stdatomic.add_u64(a.wrong, 1)
				}
				stdatomic.add_u64(a.reads, 1)
			}
		}
	}
}

fn kb213_read_all(sid int) int {
	mut wrong := 0
	for k in 0 .. kb213_w {
		for i in 0 .. kb213_wn {
			want, _ := jrn_run_payload(kb213_ev(k, i)) or { panic('payload') }
			p, a := jrn_run_payload_at(sid, 'tenant-17', 'w${k}', i + 1) or {
				wrong++
				continue
			}
			if p != want || a != jrn_run_payload_addr(p) {
				wrong++
			}
		}
	}
	return wrong
}

fn kb213_ev(k int, i int) cx.Node {
	return (cx.parse('[turn w="${k}" i="${i}" pad="${'x'.repeat((k * 37 + i) % 90)}"]') or {
		panic('parse')
	}).elements[0]
}

fn kb213_write(a Kb213Arg) {
	for stdatomic.load_u64(a.gate) == 0 {
	}
	for i in 0 .. kb213_wn {
		at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:w${a.k}')),
			cx.mk_entry('authority', cx.mk_string('binding:t')),
			cx.mk_entry('stream', cx.mk_string('w${a.k}'))])
		r := journal_stdlib_builtin('journal-append', [a.j, kb213_ev(a.k, i), at]) or {
			stdatomic.add_u64(a.bad, 1)
			continue
		}
		if is_err_value(r) {
			stdatomic.add_u64(a.bad, 1)
		}
		stdatomic.store_u64(a.done, u64(i + 1))
	}
}

fn test_four_writers_on_one_store_read_back_every_payload_213() {
	g_jrn_run_lane = true
	dir := kb213_dir('w4')
	os.rmdir_all(dir) or {}
	url := 'file://${dir}'
	mut js := []cx.Node{}
	for _ in 0 .. kb213_w {
		js << kb213_open(url)
	}
	sid0 := kb213_store(js[0])
	mut gate := u64(0)
	mut bad := u64(0)
	mut stop := u64(0)
	mut rwrong := u64(0)
	mut reads := u64(0)
	mut dones := []u64{len: kb213_w}
	mut dps := []&u64{}
	for k in 0 .. kb213_w {
		dps << unsafe { &dones[k] }
	}
	mut ts := []thread{}
	for k in 0 .. kb213_w {
		ts << spawn kb213_write(Kb213Arg{ k: k, j: js[k], gate: &gate, bad: &bad, done: dps[k] })
	}
	rt := spawn kb213_read(Kb213Read{ sid: sid0, gate: &gate, stop: &stop, dones: dps, wrong: &rwrong, reads: &reads })
	stdatomic.store_u64(&gate, 1)
	ts.wait()
	stdatomic.store_u64(&stop, 1)
	rt.wait()
	assert stdatomic.load_u64(&bad) == 0, 'an append was refused'
	// in process, before any close: every entry of every writer
	live := kb213_read_all(sid0)
	for j in js {
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	}
	r := kb213_open(url)
	wrong := kb213_read_all(kb213_store(r))
	journal_stdlib_builtin('journal-close', [r]) or { cx.mk_null() }
	os.rmdir_all(dir) or {}
	println('kept-bufs 213 four writers: ${stdatomic.load_u64(&rwrong)} wrong of ${stdatomic.load_u64(&reads)} read while writing; ${live} of ${kb213_w * kb213_wn} wrong in process before the close; ${wrong} wrong after the reopen')
	assert stdatomic.load_u64(&rwrong) == 0, '${stdatomic.load_u64(&rwrong)} payloads read wrong while the writers ran'
	assert live == 0, '${live} of ${kb213_w * kb213_wn} payloads did not read back in process before the close'
	assert wrong == 0, '${wrong} of ${kb213_w * kb213_wn} payloads did not read back after the reopen'
}

// ── a staged append across a publish ─────────────────────────────────────
// A's record is staged; the flush writes it (its body goes to the kept list); B's record, the
// next one staged, is filled in that same buffer; A (now read from the log), B (staged) and,
// after a second flush and a reopen, both again read back as their payloads.
fn kb213_append(j cx.Node, stream string, i int) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:h')),
		cx.mk_entry('authority', cx.mk_string('binding:t')), cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none'))])
	r := journal_stdlib_builtin('journal-append', [j, kb213_ev(9, i), at]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
}

fn kb213_flush(sid int) {
	mut ms := store_lookup(sid) or { panic('store') }
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	store_lock_exit(mut ms)
}

fn kb213_is(sid int, stream string, seq int, i int) bool {
	want, _ := jrn_run_payload(kb213_ev(9, i)) or { panic('payload') }
	p, _ := jrn_run_payload_at(sid, 'tenant-17', stream, seq) or { return false }
	return p == want
}

fn test_a_staged_append_across_a_publish_reads_back_213() {
	g_jrn_run_lane = true
	caps_set_all()
	dir := kb213_dir('pub')
	os.rmdir_all(dir) or {}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${dir}'), cx.mk_string('tenant-17')]) or {
		panic('open')
	}
	assert !is_err_value(j), render_canonical(j)
	sid := kb213_store(j)
	ms := store_lookup(sid) or { panic('store') }
	kb213_append(j, 'pa', 1)
	kb213_flush(sid)
	if ms.obj_pack.run_free_count() == 0 {
		// (a write the group commit deferred is published by the log's next use)
		kb213_flush(sid)
	}
	free0 := ms.obj_pack.run_free_count()
	kb213_append(j, 'pb', 2)
	free1 := ms.obj_pack.run_free_count()
	a_live := kb213_is(sid, 'pa', 1, 1)
	b_live := kb213_is(sid, 'pb', 1, 2)
	kb213_append(j, 'pa', 3)
	kb213_flush(sid)
	a2 := kb213_is(sid, 'pa', 1, 1) && kb213_is(sid, 'pa', 2, 3)
	b2 := kb213_is(sid, 'pb', 1, 2)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	r := kb213_open('file://${dir}')
	rs := kb213_store(r)
	after := kb213_is(rs, 'pa', 1, 1) && kb213_is(rs, 'pa', 2, 3) && kb213_is(rs, 'pb', 1, 2)
	journal_stdlib_builtin('journal-close', [r]) or { cx.mk_null() }
	os.rmdir_all(dir) or {}
	println('kept-bufs 213 across a publish: kept ${free0} -> ${free1} at the next stage; A ${a_live} B ${b_live} in process, ${a2 && b2} after the second flush, ${after} after the reopen')
	assert free0 >= 1 && free1 == free0 - 1, 'the next staged record did not take the written body (kept ${free0} -> ${free1})'
	assert a_live && b_live, 'a payload read wrong in process after its body was refilled'
	assert a2 && b2, 'a payload read wrong after the second flush'
	assert after, 'a payload read wrong after the reopen'
}
