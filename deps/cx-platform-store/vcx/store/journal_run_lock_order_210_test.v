module store

// https://github.com/cx-home/cx-platform-store/issues/210: the order of the two locks a laned
// read takes is the store's, then the run directory's, as an appender's. A read of a sealed run
// the directory does not hold decoded took the directory's lock first and then, for the run
// object, the store's: a group's backup image and its applier each held one and waited for the
// other, for good.
//
// The read of the order itself, no race to win: this thread holds the store's lock, as an
// appender does; a second thread reads a sealed entry and comes to wait for the store's lock.
// The directory's lock must be free then (the appender takes it next). The locks are tried,
// never waited for, so the test ends whichever way it reads.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic
import time

const jlo_tenant = 'acme'
const jlo_stream = 'orders'
const jlo_n = 40

fn jlo_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jlo_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jlo_append(j cx.Node, i int) {
	ev := (cx.parse('[turn i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:a')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string(jlo_stream)),
		cx.mk_entry('durability', cx.mk_string('none'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn jlo_seal(mut ms MemStore) {
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	ok := store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	assert ok, 'the seal did not run'
}

// jlo_cold — nothing decoded is held: every sealed read goes to its object (and, with
// `list`, a let-go stream's to its run list)
fn jlo_cold(mut dir JrnRunDir, list bool) {
	dir.mu.lock()
	for i in 0 .. dir.lru.len {
		mut l := dir.lru[i]
		l.run = unsafe { nil }
	}
	dir.lru = []&JrnRunRef{}
	dir.f1_let_go()
	if list {
		dir.lkey = ''
		dir.ltenant = ''
		dir.lstream = ''
		dir.lrows = []JrunSealed{}
	}
	dir.mu.unlock()
}

// jlo_free — with this thread holding the store's lock and `read` waiting for it, whether the
// directory's lock can be taken; and what `read` answered once the store's was let go
fn jlo_free(mut ms MemStore, mut dir JrnRunDir, what string, read fn () string) (bool, string) {
	store_lock_enter(mut ms)
	t := spawn read()
	until := time.sys_mono_now() + 20_000_000_000
	for stdatomic.load_u64(&ms.lock_waiters) == 0 && time.sys_mono_now() < until {
		time.sleep(time.millisecond)
	}
	waits := stdatomic.load_u64(&ms.lock_waiters) > 0
	mut free := false
	for _ in 0 .. 200 {
		if dir.mu.try_wlock() {
			free = true
			dir.mu.unlock()
			break
		}
		time.sleep(5 * time.millisecond)
	}
	store_lock_exit(mut ms)
	got := t.wait()
	assert waits, '${what}: the read never came to the store lock, so this row reads nothing'
	return free, got
}

fn test_a_sealed_read_waits_for_the_store_lock_with_the_directory_lock_free_210() {
	root := os.join_path(os.temp_dir(), 'cx_jlo210_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jlo_open('file://${root}/s')
	for i in 1 .. jlo_n + 1 {
		jlo_append(j, i)
	}
	jj, _, _ := jrn_get_open(j)
	sid := jj.store_id
	mut ms := store_lookup(sid) or { panic('store') }
	jlo_seal(mut ms)
	mut dir := jrn_run_dir(sid, true)
	entry := fn [sid] () string {
		r, i := jrn_run_find(sid, jlo_tenant, jlo_stream, 7) or { return 'none' }
		return r.frames[i].payload
	}
	want := entry()
	assert want.contains('7'), 'entry 7 reads `${want}` with no other thread'
	mut held := []string{}

	// (1) a stream the directory let go: its list, then its run object
	jlo_cold(mut dir, true)
	mut free, mut got := jlo_free(mut ms, mut dir, 'list read', entry)
	assert got == want, 'list read: `${got}`, want `${want}`'
	if !free {
		held << 'a run list read'
	}
	// (2) the list held, its run object not
	jlo_cold(mut dir, false)
	free, got = jlo_free(mut ms, mut dir, 'object read through a held list', entry)
	assert got == want, 'object read through a held list: `${got}`, want `${want}`'
	if !free {
		held << 'a run object read through a held list'
	}
	// (3) the sealed run in the directory itself (a stream appended to after its seal)
	jlo_cold(mut dir, true)
	rows := jrun_list_rows(ms, jrun_list_key(mut ms, jlo_tenant, jlo_stream)) or { panic(err) }
	assert rows.len > 0
	dir.mu.lock()
	dir.streams[jrn_run_key(jlo_tenant, jlo_stream)] = &JrnRunStream{
		runs: rows.map(&JrnRunRef{
			first_seq: it.first_seq
			count:     it.count
			head:      it.head
			sealed:    it.key
		})
	}
	dir.mu.unlock()
	free, got = jlo_free(mut ms, mut dir, 'object read of a directory run', entry)
	assert got == want, 'object read of a directory run: `${got}`, want `${want}`'
	if !free {
		held << 'a run object read of a directory run'
	}
	// (4) the audit window's read of many frames
	jlo_cold(mut dir, true)
	span := fn [sid] () string {
		mut cuts := []int{}
		fs := jrn_run_frames_from(sid, jlo_tenant, jlo_stream, 1, jlo_n, mut cuts)
		return '${fs.len}/${cuts.len}'
	}
	free, got = jlo_free(mut ms, mut dir, 'window read', span)
	assert got == '${jlo_n}/${rows.len}', 'window read: ${got} frames/runs, want ${jlo_n}/${rows.len}'
	if !free {
		held << 'a window read'
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	assert held.len == 0, 'the directory lock is held while the store lock is waited for, by: ${held.join(', ')}'
}
