module store

// https://github.com/cx-home/cx-platform-store/issues/189 (DESIGN design-store151v 08:57, step 3): a
// file:// journal of 1,200 appends holds 1,200 log records of one frame each, so the laned read
// guard's 1,200 row read every entry through a whole run decode — a JrnRun, its frames array
// and its names, kept in the read's run cache — and the log's path a record read: 980 B an
// entry for the frame, 3,486 B an entry for the guard (bar 3,072). The frame of a one-frame
// record is now decoded from the record's bytes alone, with the same answer.
import code { caps_set_all, render_canonical }
import cx
import os

const jof189_tenant = 'acme'

// the frame of a one-frame record, per entry: was 980 B
const jof189_frame_max = 600

fn jof189_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	return journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jof189_tenant)]) or {
		panic('open ${url}')
	}
}

fn jof189_append(j cx.Node, i int) {
	ev := (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [qty ${i * 7}]] [amount ${i}]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('service:a')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
	journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
}

// jof189_ref_frame — frame `seq` as the whole run decode answers it (the reference)
fn jof189_ref_frame(store_id int, r &JrnRunRef, seq int) JrunFrame {
	msh := store_lookup(store_id) or { panic('store') }
	be := msh.obj_pack
	body := be.run_blob(r.log) or { panic('run blob ${r.log}') }
	run := jrn_run_decode_owned(body, r.count) or { panic('decode') }
	return jrun_frame_from_run(&run, seq - r.first_seq)
}

fn test_a_one_frame_record_reads_its_frame_alone_with_the_same_answer_189() {
	root := os.join_path(os.temp_dir(), 'cx_jof189_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = false
	}
	n := 1200
	j := jof189_open('file://${root}/s')
	for i in 1 .. n + 1 {
		jof189_append(j, i)
	}
	jj, _, _ := jrn_get_open(j)
	sid := jj.store_id
	tn := jj.tenant
	// the shape: every entry its own log record
	mut refs := []&JrnRunRef{}
	{
		mut dir := jrn_run_dir(sid, false)
		assert dir != unsafe { nil }
		st := dir.streams[jrn_run_key(tn, '')] or { panic('no stream') }
		for r in st.runs {
			assert r.count == 1 && r.sealed == '' && r.log >= 0, 'not a one-frame log record: count ${r.count} sealed `${r.sealed}` log ${r.log}'
			refs << r
		}
	}
	assert refs.len == n
	// the same answer as the whole run decode, every field
	for s in 1 .. n + 1 {
		f := jrun_frame_of(sid, tn, '', s) or { panic('frame ${s}') }
		w := jof189_ref_frame(sid, refs[s - 1], s)
		assert f.seq == w.seq && f.tenant == w.tenant && f.stream == w.stream
		assert f.actor == w.actor && f.authority == w.authority && f.ts == w.ts
		assert f.prev_hash == w.prev_hash && f.hash == w.hash
		assert f.payload_addr == w.payload_addr && f.payload == w.payload && f.gone == w.gone
		assert f.lazy == w.lazy
	}
	// the bytes of the frame, an entry
	gc_collect()
	a0 := gc_total_allocated()
	for s in 1 .. n + 1 {
		_ := jrun_frame_of(sid, tn, '', s) or { panic('frame ${s}') }
	}
	b := (gc_total_allocated() - a0) / u64(n)
	println('JOF-189 one-frame records x${n}: ${b} B an entry for the frame (bound ${jof189_frame_max})')
	assert b <= jof189_frame_max, 'a one-frame record frame reads in ${b} B, over ${jof189_frame_max}'
}

// jof189_ref_at — frame `seq` as the whole run decode answers it, from whichever run holds it
// now: the directory's run (a one-frame log record), else the sealed run the store's catalog
// names (a sealed stream leaves the directory: its reads go through its list)
fn jof189_ref_at(sid int, tn string, seq int) JrunFrame {
	mut ms := store_lookup(sid) or { panic('store') }
	mut dir := jrn_run_dir(sid, false)
	assert dir != unsafe { nil }
	if st := dir.streams[jrn_run_key(tn, '')] {
		if r := jrn_run_at(st.runs, seq) {
			run := if r.sealed != '' {
				jrun_sealed_read_n(ms, r.sealed, r.count) or { panic('sealed read: ${err}') }
			} else {
				body := ms.obj_pack.run_blob(r.log) or { panic('run blob ${r.log}') }
				jrn_run_decode_owned(body, r.count) or { panic('decode') }
			}
			return jrun_frame_from_run(&run, seq - run.first_seq)
		}
	}
	for c in jrun_catalog(mut ms) or { panic(err) } {
		if c.tenant == tn && seq >= c.first_seq && seq < c.first_seq + c.count {
			run := jrun_sealed_read_n(ms, c.key, c.count) or { panic('sealed read: ${err}') }
			return jrun_frame_from_run(&run, seq - run.first_seq)
		}
	}
	panic('no run holds ${seq}')
}

fn jof189_same(f JrunFrame, w JrunFrame, what string) {
	assert f.seq == w.seq && f.tenant == w.tenant && f.stream == w.stream, what
	assert f.actor == w.actor && f.authority == w.authority && f.ts == w.ts, what
	assert f.prev_hash == w.prev_hash && f.hash == w.hash, what
	assert f.payload_addr == w.payload_addr && f.payload == w.payload, what
	assert f.gone == w.gone && f.lazy == w.lazy, what
}

// JUDGE-189 (design-store151w 10:36) (1): an erasure crosses the one-frame read and its kept
// frame: read k (the directory keeps its frame), erase k, read k again, seal, read k again —
// each the whole run decode's answer, `gone` included; the kept frame is let go at the erase and
// never holds the erased payload after it
fn test_a_one_frame_read_answers_an_erased_entry_as_the_whole_decode_189() {
	root := os.join_path(os.temp_dir(), 'cx_jof189e_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_jrun_seal_bytes = 1 << 30 // seals only where this case makes them
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jof189_open('file://${root}/e')
	for i in 1 .. 31 {
		jof189_append(j, i)
	}
	jj, _, _ := jrn_get_open(j)
	sid := jj.store_id
	tn := jj.tenant
	mut ms := store_lookup(sid) or { panic('store') }
	assert (jrun_catalog(mut ms) or { panic(err) }).len == 0, 'nothing sealed yet'
	k := 5
	f0 := jrun_frame_of(sid, tn, '', k) or { panic('frame ${k}') }
	jof189_same(f0, jof189_ref_at(sid, tn, k), 'seq ${k} before the erase')
	mut dir := jrn_run_dir(sid, false)
	assert dir.f1_ref != unsafe { nil } && dir.f1.seq == k, 'the directory keeps the frame it read'
	r := store_stdlib_builtin('store-delete-doc', [jrn_store_handle(sid), cx.mk_string(f0.payload_addr)]) or {
		panic('delete')
	}
	assert render_canonical(r) == 'true', 'delete-doc: ${render_canonical(r)}'
	assert dir.f1_ref == unsafe { nil } && dir.f1.payload == '', 'the erase let the kept frame go'
	f1 := jrun_frame_of(sid, tn, '', k) or { panic('frame ${k} after the erase') }
	jof189_same(f1, jof189_ref_at(sid, tn, k), 'seq ${k} after the erase')
	assert dir.f1_ref == unsafe { nil }, 'the directory keeps no erased payload'
	for s in [k - 1, k + 1] {
		g := jrun_frame_of(sid, tn, '', s) or { panic('frame ${s}') }
		jof189_same(g, jof189_ref_at(sid, tn, s), 'seq ${s} after the erase')
	}
	assert store_jrun_seal(mut ms) or { panic(err) }
	f2 := jrun_frame_of(sid, tn, '', k) or { panic('frame ${k} after the seal') }
	w2 := jof189_ref_at(sid, tn, k)
	jof189_same(f2, w2, 'seq ${k} after the seal')
	assert f2.gone && f2.payload == '', 'the seal holds seq ${k} erased'
	for s in [k - 1, k + 1] {
		g := jrun_frame_of(sid, tn, '', s) or { panic('frame ${s}') }
		jof189_same(g, jof189_ref_at(sid, tn, s), 'seq ${s} after the seal')
		assert !g.gone
	}
}
