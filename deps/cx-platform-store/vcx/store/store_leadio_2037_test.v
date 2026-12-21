module store

// cx-private#2037 piece P24X step 2 (L-briefs.txt §P24X, CX_2037_LEADIO): the
// group-commit leader's take does not wait on a file. The batch's log append
// is prepared (its place taken) under the store lock and its bytes are
// written by the leader after it lets the lock go; the objects are published
// (moved from the staged set into the log's) by the next use of the log,
// under the lock. Counted, not timed: the log / manifest writes made while a
// leader holds the store lock (GcStats.lockw).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn lio_writer(root string, w int, rounds int) int {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open ${w}') }
	mut ok := 0
	for i in 0 .. rounds {
		ev := (cx.parse('[turn w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:writer-${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
			cx.mk_entry('stream', cx.mk_string('s${w}')),
			cx.mk_entry('durability', cx.mk_string('full')),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { continue }
		assert !is_err_value(r), 'append: ${render_canonical(r)}'
		ok++
	}
	return ok
}

// lio_read_all — every entry 1..n of each writer's stream reads back
fn lio_read_all(root string, writers int, n int) {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	for w in 0 .. writers {
		for seq in 1 .. n + 1 {
			r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq)),
				cx.mk_string('s${w}')]) or { panic('read s${w} ${seq}: ${err.msg()}') }
			assert !is_err_value(r), 'stream s${w} entry ${seq} of ${n} acknowledged: ${render_canonical(r)}'
		}
	}
}

// lio_run — `writers` appenders on one fresh store, `rounds` each, with the
// switch as given; the counters cover the appends after a warm-up of two each
fn lio_run(tag string, on bool, writers int, rounds int) GcStats {
	caps_set_all()
	// cx-private#2037 L2 (landing defaults): CX_2037_W1LEAN (on by default
	// since L2) lowers a small store's checkpoint floor to a quarter, so a
	// checkpoint lands inside this window and writes under the lock; the
	// reads here are the leader's group commit — pinned off
	w1 := w1lean_set(false)
	defer {
		w1lean_set(w1)
	}
	os.setenv('CX_2037_LEADIO', if on { '1' } else { '0' }, true)
	defer {
		os.unsetenv('CX_2037_LEADIO')
	}
	root := os.join_path(os.temp_dir(), 'cx_leadio_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	ms := store_lookup(jj.store_id) or { panic('store') }
	mut wt := []thread int{}
	for w in 0 .. writers {
		wt << spawn lio_writer(root, w, 2)
	}
	for t in wt {
		t.wait()
	}
	store_gc_stats_reset(ms)
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn lio_writer(root, w, rounds)
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * rounds
	st := store_gc_stats(ms)
	// every acknowledged append reads back (the deferred appends published)
	lio_read_all(root, writers, rounds + 2)
	eprintln('[p24x ${tag}] writers=${writers} rounds=${rounds} leadio=${on} flushes=${st.flushes} appending=${st.wb} lockw=${st.lockw} lio=${st.lio}')
	return st
}

// red: with the switch on, a leader writes no log or manifest bytes while it
// holds the store lock, and every batch's append is written after the lock
// (base: one log append a batch, under the lock)
fn test_the_leader_writes_no_file_under_the_store_lock() {
	st := lio_run('on', true, 16, 20)
	assert st.wb > 4, 'too few batches appended to read: ${st}'
	assert st.lockw == 0, '${st.lockw} log / manifest writes under the leader\'s lock in ${st.wb} appending batches'
	assert st.lio == st.wb, 'only ${st.lio} of ${st.wb} appending batches wrote their append after the lock'
}

// off restores the base: each batch's append is written under the lock
fn test_the_switch_off_writes_under_the_lock() {
	st := lio_run('off', false, 16, 20)
	assert st.wb > 4, 'too few batches appended to read: ${st}'
	assert st.lio == 0
	assert st.lockw >= st.wb, '${st.lockw} writes under the lock for ${st.wb} appending batches'
}
