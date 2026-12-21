module store

// https://github.com/cx-home/cx-platform-store/issues/224 S1 (DESIGN-224, piece P2;
// issuecomment-7880541359, scope issuecomment-7880652167, correction issuecomment-7880692208):
// a stream's run list is a spine plus chunks of at most K = 256 rows, so a seal decodes and
// encodes the tail chunk and the spine, not every run the stream ever sealed.
//   (1) 10,000 runs of one stream, the last 1,000 one run a seal: the last seal's list writer
//       decodes + encodes <= K + 10,000/K + 1 = 296 rows (red before S1: ~20,000); the list
//       reads back whole and in order; the stream's span comes from it.
//   (2) a sealed read at the first and at the last seq of that stream holds <= K + 40 list
//       rows in the directory's cache (one chunk + the spine of 40 chunks; red before S1:
//       10,000).
//   (3) that stream's list written 250 runs a seal (40 seals), each beside 1 MB of other
//       blobs of 32 KB (the active log rotates into segments at 8 MB, so segments come and
//       fold): the folds' held buffers (entry + unpacked) stay <= 256 KB (red before S1:
//       the whole list blob, ~1.5 MB).
//   (4) an erase in the middle of a 1,000-run stream rewrites at most 2 chunks plus the
//       spine (red before S1: the whole list, 1,000 rows).
// Cases (1)-(3) put list rows directly (synthetic run addresses: no run object is read);
// case (4) seals real runs.
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import cxstore
import os

const jls_tenant = 'tenant-l'
const jls_k = 256
const jls_runs = 10000
const jls_span = 16 // seqs a synthetic run

// jls_note — a number this test read, appended to $CX_S224_OUT when set (a passing test's
// stdout is not shown)
fn jls_note(line string) {
	out := os.getenv('CX_S224_OUT')
	if out == '' {
		return
	}
	mut f := os.open_append(out) or { return }
	f.writeln(line) or {}
	f.close()
}

fn jls_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_ls224_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jls_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jls_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jls_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

fn jls_append(j cx.Node, stream string, i int) string {
	ev := (cx.parse('[fact n=${i} k="v${i}"]') or { panic('parse') }).elements[0]
	kv := [cx.mk_entry('actor', cx.mk_string('did:key:l')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none'))]
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(kv)]) or {
		panic('append ${stream}')
	}
	assert !is_err_value(r) && r.is_element(), 'append ${stream}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn jls_journal(j cx.Node) &Journal {
	jj, _, _ := jrn_get_open(j)
	return jj
}

fn jls_ms(j cx.Node) &MemStore {
	return store_lookup(jls_journal(j).store_id) or { panic('store') }
}

fn jls_seal(j cx.Node) {
	mut ms := jls_ms(j)
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	ok := store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	assert ok, 'the seal did not run'
}

fn jls_row(stream string, i int) JrunSealed {
	return JrunSealed{
		tenant:    jls_tenant
		stream:    stream
		first_seq: i * jls_span + 1
		count:     jls_span
		head:      sha256.sum256('${stream}/h/${i}'.bytes()).hex()
		key:       'sha2-256:' + sha256.sum256('${stream}/k/${i}'.bytes()).hex()
	}
}

// jls_put — runs lo..hi of `stream` listed as a seal lists them (op-lock taken), the commit flushed
fn jls_put(mut ms MemStore, stream string, lo int, hi int, whole bool) {
	mut rows := []JrunSealed{cap: hi - lo}
	for i in lo .. hi {
		rows << jls_row(stream, i)
	}
	store_lock_enter(mut ms)
	jrun_seal_list(mut ms, JrunListOut{
		tenant: jls_tenant
		stream: stream
		rows:   rows
		whole:  whole
	}) or { panic('list: ${err.msg()}') }
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	store_lock_exit(mut ms)
}

fn jls_rows(mut ms MemStore, stream string) []JrunSealed {
	key := jrun_list_key(mut ms, jls_tenant, stream)
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	return jrun_list_rows(ms, key) or { panic('rows: ${err.msg()}') }
}

// a store with runs (one real sealed run), then `stream` listed: runs 0..9,000 at once, the
// rest one run a seal. Answers the last seal's rows and the most any of those seals took.
fn jls_build(j cx.Node, stream string, ones int) (u64, u64) {
	jls_append(j, 'real', 1)
	jls_seal(j)
	mut ms := jls_ms(j)
	jls_put(mut ms, stream, 0, jls_runs - ones, true)
	mut worst := u64(0)
	mut last := u64(0)
	for i in jls_runs - ones .. jls_runs {
		g_jrun_list_rows_rw = 0
		jls_put(mut ms, stream, i, i + 1, false)
		last = g_jrun_list_rows_rw
		if last > worst {
			worst = last
		}
	}
	return last, worst
}

fn test_a_seal_rewrites_the_tail_chunk_and_the_spine_only_224() {
	d := jls_root('rw')
	defer {
		os.rmdir_all(d) or {}
	}
	j := jls_open('file://${d}')
	defer {
		jls_close(j)
	}
	last, worst := jls_build(j, 'big', 1000)
	bound := u64(jls_k + jls_runs / jls_k + 1)
	jls_note('S224 rw last=${last} worst=${worst} bar=${bound} worst_bar=${2 * bound}')
	assert last <= bound, 'the 10,000th run\'s seal decoded + encoded ${last} list rows (bar ${bound})'
	assert worst <= 2 * bound, 'a seal of one run decoded + encoded ${worst} list rows (bar ${2 * bound})'
	mut ms := jls_ms(j)
	rows := jls_rows(mut ms, 'big')
	assert rows.len == jls_runs, 'the list reads back ${rows.len} rows'
	for i, r in rows {
		w := jls_row('big', i)
		assert r.first_seq == w.first_seq && r.count == w.count && r.head == w.head
			&& r.key == w.key, 'row ${i} reads back ${r}'
	}
	first, lastseq := jrn_run_span(jls_journal(j).store_id, jls_tenant, 'big')
	assert first == 1 && lastseq == jls_runs * jls_span, 'span ${first}..${lastseq}'
}

fn test_a_sealed_read_holds_one_chunk_and_the_spine_224() {
	d := jls_root('rd')
	defer {
		os.rmdir_all(d) or {}
	}
	j := jls_open('file://${d}')
	defer {
		jls_close(j)
	}
	jls_build(j, 'big', 1)
	mut ms := jls_ms(j)
	mut dir := jrn_run_dir(jls_journal(j).store_id, true)
	// K + runs/K, the chunks counted whole (10,000 runs: 39 full chunks and a tail = 40)
	bar := jls_k + (jls_runs + jls_k - 1) / jls_k
	for seq in [1, jls_runs * jls_span / 2, jls_runs * jls_span] {
		store_lock_enter(mut ms)
		dir.mu.lock()
		mut need := JrnRunNeed{}
		// (the run objects are synthetic: the read fails after the list lookup)
		if _, _ := jrn_run_find_held(mut dir, mut ms, jls_tenant, 'big', seq, mut need) {
		}
		held := dir.lrows.len + dir.lspine.len
		looked := dir.lkey != ''
		dir.mu.unlock()
		store_lock_exit(mut ms)
		jls_note('S224 read seq=${seq} held=${held} bar=${bar}')
		assert looked, 'seq ${seq}: the read did not look the list up'
		assert held <= bar, 'a sealed read at seq ${seq} holds ${held} list rows (bar ${bar})'
	}
}

// jls_filler — 32 incompressible blobs of 32 KB (put #`n`), flushed
fn jls_filler(mut ms MemStore, n int) {
	store_lock_enter(mut ms)
	for b in 0 .. 32 {
		mut raw := []u8{cap: 32 * 1024}
		mut h := sha256.sum256('filler/${n}/${b}'.bytes())
		for raw.len < 32 * 1024 {
			raw << h
			h = sha256.sum256(h)
		}
		store_put_blob_local(mut ms, raw.bytestr()) or { panic('filler: ${err.msg()}') }
	}
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	store_lock_exit(mut ms)
}

fn test_a_fold_holds_no_whole_run_list_224() {
	d := jls_root('fold')
	defer {
		os.rmdir_all(d) or {}
	}
	j := jls_open('file://${d}')
	defer {
		jls_close(j)
	}
	// (from before the build: a flush there may hand a fold to the background worker)
	g_fold_before := cxstore.fold_held_folds()
	cxstore.fold_held_reset()
	jls_append(j, 'real', 1)
	jls_seal(j)
	mut ms := jls_ms(j)
	for i := 0; i < jls_runs; i += 250 {
		jls_put(mut ms, 'big', i, i + 250, i == 0)
		jls_filler(mut ms, i)
	}
	store_lock_enter(mut ms)
	ms.obj_pack.fold_drain() or { panic('fold: ${err.msg()}') }
	store_lock_exit(mut ms)
	folds := cxstore.fold_held_folds() - g_fold_before
	peak := cxstore.fold_held_peak()
	jls_note('S224 fold peak=${peak} folds=${folds} bar=262144')
	assert folds > 0, 'no fold ran'
	assert peak <= 256 * 1024, 'the fold held ${peak} B of entry + unpacked buffers over ${folds} folds (bar 262144)'
}

fn test_an_erase_mid_stream_rewrites_two_chunks_and_the_spine_224() {
	d := jls_root('er')
	defer {
		os.rmdir_all(d) or {}
	}
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
	}
	j := jls_open('file://${d}')
	defer {
		jls_close(j)
	}
	n := 1000
	mut mid := ''
	for i in 1 .. n + 1 {
		a := jls_append(j, 'e', i)
		if i == n / 2 {
			mid = a
		}
		jls_seal(j)
	}
	mut ms := jls_ms(j)
	assert jls_rows(mut ms, 'e').len == n, 'one run a seal'
	jj := jls_journal(j)
	r := store_stdlib_builtin('store-delete-doc', [jrn_store_handle(jj.store_id),
		cx.mk_string(mid)]) or { panic('delete') }
	assert render_canonical(r) == 'true', 'the delete: ${render_canonical(r)}'
	g_jrun_list_rows_put = 0
	jrun_erase_reseal(mut ms) or { panic('reseal: ${err.msg()}') }
	put := g_jrun_list_rows_put
	bar := u64(2 * jls_k + n / jls_k + 1)
	jls_note('S224 erase put=${put} bar=${bar}')
	assert put > 0, 'the reseal rewrote no list'
	assert put <= bar, 'the erase rewrote ${put} list rows (bar ${bar})'
	assert jls_rows(mut ms, 'e').len == n
}
