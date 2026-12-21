module store

// cx-platform-store#151 (design-store151a change 2, piece P3): the append's run
// lane on mem:// (the lane is off by default until its readers (P4) and seal
// (P5) join; these cases turn it on).
//   (1) differential: the same appends into a laned and a classic journal answer
//       the same receipts, the same head, and every laned entry (rebuilt from its
//       frame) is the classic entry document byte for byte — default and named
//       streams, fixed and synthetic clocks;
//   (2) on the lane an append writes no payload document, no entry document and
//       no entry alias, and no head document or head alias (design-store151b
//       10:13: a laned commit writes none; the stream's head is its run
//       directory's, the handle's cached head the same);
//   (3) out of the lane's scope (a keep-newest stream, a lane switched off) the
//       append keeps the classic form;
//   (4) a READ (no bar here): 12,000 appends on mem://, lane vs classic, wall and
//       bytes allocated an append (the design's numbers: <= 2 KB over the request,
//       mem:// 12,000 <= 0.10 s on box-2).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

fn jrl_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-1')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jrl_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}]]]') or {
		panic('parse')
	}).elements[0]
}

fn jrl_append(j cx.Node, i int, stream string, keep string) cx.Node {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	if keep != '' {
		at << cx.mk_entry('keep', cx.mk_string(keep))
	}
	mut opts := []cx.MapEntry{}
	if i % 2 == 0 {
		opts << cx.mk_entry('clock', cx.mk_string('2026-12-08T13:04:${(i % 60):02}.${(i % 1000):03}Z'))
	}
	r := journal_stdlib_builtin('journal-append', [j, jrl_event(i), cx.mk_map(at),
		cx.mk_map(opts)]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
	return r
}

fn jrl_alias(store_id int, name string) string {
	h, found, _ := jrn_store_get_alias_err(store_id, name)
	return if found { h } else { '' }
}

// jrl_heads_equal — the classic journal's head (its alias's document) is the
// laned one's: the run directory's last run ends at `seq` with the same chain
// hash, the laned handle caches that head, and the lane wrote no head alias
fn jrl_heads_equal(mut c Journal, mut l Journal, stream string, seq int) {
	hc := jrl_alias(c.store_id, jrn_head_alias_s(c.tenant, stream))
	ce := jrn_parse_entry(jrn_store_get_doc_text(c.store_id, hc) or { panic('classic head') }) or {
		panic('ch')
	}
	assert jrn_entry_attr(ce, 'seq') == '${seq}'
	want := jrn_entry_attr(ce, 'hash')
	assert jrl_alias(l.store_id, jrn_head_alias_s(l.tenant, stream)) == '', '${stream}: the lane wrote a head alias'
	first, last := jrn_run_span(l.store_id, l.tenant, stream)
	assert first == 1 && last == seq
	dir := jrn_run_dir(l.store_id, false)
	assert dir != unsafe { nil }
	st := dir.streams[jrn_run_key(l.tenant, stream)] or { panic('no stream in the directory') }
	assert st.runs.last().head == want, '${stream}: the directory head'
	hs, hh := jrn_cached_head(mut l, stream)
	assert hs == seq && hh == want, '${stream}: the handle head ${hs} ${hh}'
}

fn test_lane_differential_mem_151() {
	for stream in ['', 'sync/x'] {
		g_jrn_run_lane = false
		jc := jrl_open('mem://jrl-classic-${stream.len}')
		g_jrn_run_lane = true
		jl := jrl_open('mem://jrl-lane-${stream.len}')
		defer {
			g_jrn_run_lane = false
		}
		mut c, _, _ := jrn_get_open(jc)
		mut l, _, _ := jrn_get_open(jl)
		for i in 0 .. 40 {
			g_jrn_run_lane = false
			rc := jrl_append(jc, i, stream, '')
			g_jrn_run_lane = true
			rl := jrl_append(jl, i, stream, '')
			assert render_canonical(rl) == render_canonical(rc), '${stream} append ${i}: the receipts differ'
		}
		g_jrn_run_lane = false
		for seq in 1 .. 41 {
			want := jrn_store_entry_text(c.store_id, c.tenant, stream, seq) or {
				panic('classic ${seq}')
			}
			got := jrn_run_entry_at(l.store_id, l.tenant, stream, seq) or {
				panic('${stream}: no frame for seq ${seq}')
			}
			assert render_canonical(got) == want, '${stream} seq ${seq}:\n  lane    ${render_canonical(got)}\n  classic ${want}'
			// (2) no entry alias, no payload / entry document on the lane
			assert jrl_alias(l.store_id, jrn_entry_alias_s(l.tenant, stream, seq)) == '', '${stream} seq ${seq}: the lane wrote an entry alias'
			e := jrn_parse_entry(want) or { panic('p') }
			addr := jrn_entry_attr(e, 'payload')
			assert (jrn_store_get_doc_text(l.store_id, addr) or { '' }) == '', '${stream} seq ${seq}: the lane wrote a payload document'
			p, pa := jrn_run_payload_at(l.store_id, l.tenant, stream, seq) or { panic('payload') }
			assert pa == addr
			assert p == (cx.cx_text_canonical(jrn_store_get_doc_text(c.store_id, addr) or {
				''
			}) or { '' }), '${stream} seq ${seq}: the payload bytes'
		}
		// the head: the same seq and hash, from the run directory and the
		// handle; the lane wrote no head alias
		jrl_heads_equal(mut c, mut l, stream, 40)
	}
}

fn jrl_all(j cx.Node, from int, n int, stream string) cx.Node {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << jrl_event(i)
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
	return r
}

// (1b) append-all (store#151 Row A's unit, P3b): the same batches into a laned
// and a classic journal answer the same entries, every laned entry is the
// classic entry document byte for byte, the head is the same, and the lane
// wrote no entry alias and no payload document; a single append after the
// batches chains on them on both
fn test_lane_differential_append_all_mem_151() {
	for stream in ['', 'sync/x'] {
		g_jrn_run_lane = false
		jc := jrl_open('mem://jrl-all-classic-${stream.len}')
		g_jrn_run_lane = true
		jl := jrl_open('mem://jrl-all-lane-${stream.len}')
		defer {
			g_jrn_run_lane = false
		}
		mut c, _, _ := jrn_get_open(jc)
		mut l, _, _ := jrn_get_open(jl)
		mut at := 0
		for b in [7, 1, 12] {
			g_jrn_run_lane = false
			rc := jrl_all(jc, at, b, stream)
			g_jrn_run_lane = true
			rl := jrl_all(jl, at, b, stream)
			assert render_canonical(rl) == render_canonical(rc), '${stream} batch at ${at}: the answers differ'
			at += b
		}
		g_jrn_run_lane = false
		rc := jrl_append(jc, at, stream, '')
		g_jrn_run_lane = true
		rl := jrl_append(jl, at, stream, '')
		assert render_canonical(rl) == render_canonical(rc), '${stream} the append after the batches'
		at++
		g_jrn_run_lane = false
		for seq in 1 .. at + 1 {
			want := jrn_store_entry_text(c.store_id, c.tenant, stream, seq) or {
				panic('classic ${seq}')
			}
			got := jrn_run_entry_at(l.store_id, l.tenant, stream, seq) or {
				panic('${stream}: no frame for seq ${seq}')
			}
			assert render_canonical(got) == want, '${stream} seq ${seq}:\n  lane    ${render_canonical(got)}\n  classic ${want}'
			assert jrl_alias(l.store_id, jrn_entry_alias_s(l.tenant, stream, seq)) == '', '${stream} seq ${seq}: the lane wrote an entry alias'
			e := jrn_parse_entry(want) or { panic('p') }
			addr := jrn_entry_attr(e, 'payload')
			assert (jrn_store_get_doc_text(l.store_id, addr) or { '' }) == '', '${stream} seq ${seq}: the lane wrote a payload document'
		}
		jrl_heads_equal(mut c, mut l, stream, at)
	}
}

fn test_lane_scope_151() {
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = false
	}
	j := jrl_open('mem://jrl-scope')
	mut jj, _, _ := jrn_get_open(j)
	// a keep-newest stream keeps the classic form
	jrl_append(j, 1, 'k/x', 'newest')
	jrl_append(j, 2, 'k/x', '')
	f, _ := jrn_run_span(jj.store_id, jj.tenant, 'k/x')
	assert f == 0, 'a keep-newest stream took the lane'
	// the lane off: the classic form
	g_jrn_run_lane = false
	jrl_append(j, 3, 'off/x', '')
	assert jrl_alias(jj.store_id, jrn_entry_alias_s(jj.tenant, 'off/x', 1)) != '', 'the lane off writes the entry alias'
	f2, _ := jrn_run_span(jj.store_id, jj.tenant, 'off/x')
	assert f2 == 0
}

fn jrl_row(lane bool, n int) (i64, u64) {
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = false
	}
	j := jrl_open('mem://jrl-row-${lane}')
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:sync')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('sync/x')),
		cx.mk_entry('durability', cx.mk_string('none'))])
	opts := cx.mk_map([])
	mut evs := []cx.Node{cap: n}
	for i in 0 .. n {
		evs << jrl_event(i)
	}
	a0 := gc_thread_allocated()
	t0 := time.sys_mono_now()
	for i in 0 .. n {
		r := journal_stdlib_builtin('journal-append', [j, evs[i], at, opts]) or { panic('a') }
		if i == 0 {
			assert !is_err_value(r), render_canonical(r)
		}
	}
	return i64(time.sys_mono_now() - t0) / 1000, gc_thread_allocated() - a0
}

fn test_lane_row_read_151() {
	n := 12000
	cus, cb := jrl_row(false, n)
	lus, lb := jrl_row(true, n)
	println('RUN-LANE READ mem:// ${n} appends: classic ${cus / 1000} ms ${cb / u64(n)} B an append; lane ${lus / 1000} ms ${lb / u64(n)} B an append')
	// READ: the lane's own pieces, 12,000 times each, off any store
	ev := jrl_event(7)
	a0 := gc_thread_allocated()
	t0 := time.sys_mono_now()
	for _ in 0 .. n {
		_, _ := jrn_run_payload(ev) or { panic('p') }
	}
	t1 := time.sys_mono_now()
	a1 := gc_thread_allocated()
	for i in 0 .. n {
		_ := jrn_chain_hash('sha2-256', i + 1, 'tenant-1', 'sync/x', 'service:sync', 'binding:t',
			'1970-01-01T00:00:01Z', 'genesis:', 'sha2-256:' + 'ab'.repeat(32)) or { panic('h') }
	}
	t2 := time.sys_mono_now()
	a2 := gc_thread_allocated()
	for i in 0 .. n {
		_ := jrn_head_doc(i, 'sha2-256:' + 'ab'.repeat(32))
	}
	t3 := time.sys_mono_now()
	a3 := gc_thread_allocated()
	println('RUN-LANE READ pieces x${n}: payload canon+addr ${(t1 - t0) / 1000000} ms ${(a1 - a0) / u64(n)} B; chain hash ${(t2 - t1) / 1000000} ms ${(a2 - a1) / u64(n)} B; head doc build ${(t3 - t2) / 1000000} ms ${(a3 - a2) / u64(n)} B')
}

fn jrl_append_full(j cx.Node, i int, stream string) cx.Node {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('full'))])
	r := journal_stdlib_builtin('journal-append', [j, jrl_event(i), at, cx.mk_map([])]) or {
		panic('append ${i}')
	}
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
	return r
}

// (5) file:// (P4's ask, store#151 ADDENDUM 3 §3): a read decodes a run from its
// log record and the directory holds at most jrn_run_lru_max decoded runs —
// eight runs (one a full commit) read back byte-equal to the classic entries
// with no more than four decoded at once. The runs are switched on by hand on
// the backend (P5's seal does it in the product).
fn test_lane_file_lru_151() {
	base := os.join_path(os.temp_dir(), 'cx_jrl_lru_${os.getpid()}')
	os.mkdir_all(base) or { panic(err) }
	defer {
		os.rmdir_all(base) or {}
		g_jrn_run_lane = false
	}
	g_jrn_run_lane = false
	jc := jrl_open('file://${base}/c')
	g_jrn_run_lane = true
	jl := jrl_open('file://${base}/l')
	mut c, _, _ := jrn_get_open(jc)
	mut l, _, _ := jrn_get_open(jl)
	mut msh := store_lookup(l.store_id) or { panic('store') }
	mut be := msh.obj_pack
	assert be != unsafe { nil }
	be.set_runs_on(true)
	be.set_runs_seal(true)
	for i in 0 .. 8 {
		g_jrn_run_lane = false
		jrl_append_full(jc, i, 'f/x')
		g_jrn_run_lane = true
		jrl_append_full(jl, i, 'f/x')
	}
	first, last := jrn_run_span(l.store_id, l.tenant, 'f/x')
	assert first == 1 && last == 8, 'the lane took ${first}..${last}'
	for round in 0 .. 2 {
		for seq in 1 .. 9 {
			want := jrn_store_entry_text(c.store_id, c.tenant, 'f/x', seq) or {
				panic('classic ${seq}')
			}
			got := jrn_run_entry_at(l.store_id, l.tenant, 'f/x', seq) or {
				panic('no frame for seq ${seq}')
			}
			assert render_canonical(got) == want, 'round ${round} seq ${seq}'
			dir := jrn_run_dir(l.store_id, false)
			assert dir.lru.len <= jrn_run_lru_max
			mut held := 0
			st := dir.streams[jrn_run_key(l.tenant, 'f/x')] or { panic('stream') }
			for r in st.runs {
				if r.run != unsafe { nil } {
					held++
				}
			}
			assert held <= jrn_run_lru_max, 'round ${round} seq ${seq}: ${held} runs decoded'
		}
	}
	be.set_runs_on(false)
	be.set_runs_seal(false)
}

// (6) file://: a laned commit's run reaches the log at that commit's flush. A
// laned commit writes no head document, entry document or alias (design-store151b
// 10:13), so its staged run record is the commit's only write: it must still
// make the commit flush, or the record waits for some later write (or the close)
// and the appends it holds are not in the log when the append answers.
// Found on the P3c + P5 join (pjrn-p3d 11:4x): 12,000 laned file:// appends left
// a 412 B store and the seal never ran.
fn test_lane_file_commit_flushes_its_run_151() {
	base := os.join_path(os.temp_dir(), 'cx_jrl_fl_${os.getpid()}')
	os.mkdir_all(base) or { panic(err) }
	defer {
		os.rmdir_all(base) or {}
		g_jrn_run_lane = false
	}
	g_jrn_run_lane = true
	jl := jrl_open('file://${base}/l')
	mut l, _, _ := jrn_get_open(jl)
	mut msh := store_lookup(l.store_id) or { panic('store') }
	mut be := msh.obj_pack
	assert be != unsafe { nil }
	be.set_runs_on(true)
	be.set_runs_seal(true)
	for i in 0 .. 8 {
		at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:${i % 3}')),
			cx.mk_entry('authority', cx.mk_string('binding:t')),
			cx.mk_entry('stream', cx.mk_string('f/x')),
			cx.mk_entry('durability', cx.mk_string(if i % 2 == 0 { 'none' } else { 'full' }))])
		r := journal_stdlib_builtin('journal-append', [jl, jrl_event(i), at, cx.mk_map([])]) or {
			panic('append ${i}')
		}
		assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
		first, last := jrn_run_span(l.store_id, l.tenant, 'f/x')
		assert first == 1 && last == i + 1, 'the lane took ${first}..${last}'
		assert be.run_count() == i + 1, 'after append ${i + 1}: ${be.run_count()} run records in the log'
	}
	// each record is read back from the log file (pread), not from memory; a
	// reopen rebuilding the directory from them is P5's (journal_run_seal.v,
	// jrun_dir_load) and is read by its tests on the join
	for k in 0 .. 8 {
		rec := be.run_blob(k) or { panic('run record ${k} did not read from the log: ${err}') }
		assert rec.len > 0
	}
	be.set_runs_on(false)
	be.set_runs_seal(false)
}

// (7) a handle whose cached head is behind the laned appends (a handle opened
// after them, or a store reopened from its log) reads the head from the run
// directory: a laned commit moves no head alias (design-store151b 10:13), so a
// refresh that reads the alias alone answers a stream that never committed, and
// the next append forks the chain at seq 1. Here the handle's cache is wound
// back to nothing; the refresh brings it to 5 and the append chains at seq 6
// (the default stream and a named one).
fn test_lane_refresh_takes_the_directory_head_151() {
	defer {
		g_jrn_run_lane = false
	}
	g_jrn_run_lane = true
	ja := jrl_open('mem://jrl-refresh-${os.getpid()}')
	for s in ['', 'h/x'] {
		for i in 0 .. 5 {
			jrl_append(ja, i, s, '')
		}
	}
	mut a, _, _ := jrn_get_open(ja)
	for s in ['', 'h/x'] {
		hs, hh := jrn_cached_head(mut a, s)
		assert hs == 5, '${s}: the handle at ${hs}'
		jrn_set_cached_head(mut a, s, 0, '')
		jrn_refresh_head(mut a, s)
		bs, bh := jrn_cached_head(mut a, s)
		assert bs == 5 && bh == hh, '${s}: the refresh reads head ${bs}, want 5'
		jrl_append(ja, 5, s, '')
		as2, _ := jrn_cached_head(mut a, s)
		assert as2 == 6, '${s}: the append after the refresh at ${as2}'
		first, last := jrn_run_span(a.store_id, a.tenant, s)
		assert first == 1 && last == 6, '${s}: the directory holds ${first}..${last}'
	}
}
