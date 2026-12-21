module store

// cx-private#2037 piece P6X (L-briefs.txt §P6X): the group commit's two
// stages. S-A (CX_2037_PIPE): the next batch is gathered, staged and written
// to the active log while the current batch's device sync is in flight; a
// batch is answered only after ITS sync returns. S-C (CX_2037_WAKE): a
// journal append whose batch has synced leaves without taking the commit
// mutex again (a per-waiter wake, not one broadcast every waiter re-takes the
// mutex after). Counters, not timings, except the device's busy share.
// CX_2037_WAKE is on unless =0; CX_2037_PIPE is off unless =1.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn gp_store(root string) &MemStore {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn gp_writer(root string, w int, rounds int, dur string) int {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open ${w}') }
	mut ok := 0
	for i in 0 .. rounds {
		ev := (cx.parse('[turn w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:writer-${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
			cx.mk_entry('stream', cx.mk_string('s${w}')),
			cx.mk_entry('durability', cx.mk_string(dur)),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { continue }
		assert !is_err_value(r), 'append: ${render_canonical(r)}'
		ok++
	}
	return ok
}

// gp_run — `writers` appenders on one fresh store, `rounds` appends each at
// `dur`; the counters cover the appends after every writer's first two
fn gp_run(tag string, writers int, rounds int, dur string) GcStats {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_gc_pipe_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	ms := gp_store(root)
	// warm-up: every writer's stream exists and the first flushes are over
	mut wt := []thread int{}
	for w in 0 .. writers {
		wt << spawn gp_writer(root, w, 2, dur)
	}
	for t in wt {
		t.wait()
	}
	store_gc_stats_reset(ms)
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn gp_writer(root, w, rounds, dur)
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * rounds
	st := store_gc_stats(ms)
	share := if st.span_ns > 0 { f64(st.sync_ns) / f64(st.span_ns) } else { 0.0 }
	eprintln('[p6x ${tag}] writers=${writers} rounds=${rounds} dur=${dur} flushes=${st.flushes} sync-share=${share:.3f} overlapped=${st.overlapped} acked=${st.acked} wake-takes=${st.wake_takes} pipe=${g_gc_pipe_env()} wake=${g_gc_wake_env()}')
	return st
}

fn g_gc_pipe_env() string {
	return os.getenv('CX_2037_PIPE')
}

fn g_gc_wake_env() string {
	return os.getenv('CX_2037_WAKE')
}

// S-C red: an acked journal append takes the commit mutex 0 times after its
// wake (base: once a wake, every waiter re-takes it after the broadcast)
fn test_an_acked_append_leaves_without_the_commit_mutex() {
	st := gp_run('wake', 16, 20, 'full')
	assert st.acked > 0, 'no append waited for a batch: ${st}'
	assert st.wake_takes == 0, 'acked appends re-took the commit mutex ${st.wake_takes} times after their wake (${st.acked} acked)'
}

// gp_share — one 64-appender run at CX_2037_PIPE=`pipe`: its stats and the
// device's busy share of the commit span
fn gp_share(tag string, pipe string) (GcStats, f64) {
	os.setenv('CX_2037_PIPE', pipe, true)
	defer {
		os.unsetenv('CX_2037_PIPE')
	}
	st := gp_run(tag, 64, 30, 'full')
	share := if st.span_ns > 0 { f64(st.sync_ns) / f64(st.span_ns) } else { 0.0 }
	return st, share
}

// S-A red: with 64 appenders the device is syncing >= 90 % of the time (the
// next batch is gathered and written while the current one syncs), and most
// batches are gathered and written while the previous batch's sync is in
// flight
// (base: ~62 % on box-2's W2 profile; no write ever overlaps a sync)
// cx-platform-store#205: under load (the premerge row inside a merge; every
// run under taskpolicy -b on box-1, 0 of 10) the appenders' CPU work between
// syncs stretches, the device waits for it and the pipe's share fell to
// 0.70-0.83 with the pipelining intact. The counter (`overlapped`) stays the
// pipelining proof on every run. The share is read beside the base
// (CX_2037_PIPE=0) under the same load, interleaved in this process: the bar
// as written (0.90) holds, or the pipe's share beats the base's of the same
// round by `gp_pipe_margin`. A pipe that does not pipeline reads the base's
// share and fails every round.
const gp_pipe_margin = 0.15

fn test_the_next_batch_is_written_while_the_current_one_syncs() {
	// CX_2037_PIPE is off unless =1 (RULING LEVERS-ALL: default = today's
	// behaviour)
	mut reads := []string{}
	for round in 0 .. 3 {
		_, base := gp_share('base${round}', '0')
		st, share := gp_share('pipe${round}', '1')
		assert st.flushes > 4, 'too few batches to read: ${st}'
		assert st.overlapped * 2 >= st.flushes, 'only ${st.overlapped} of ${st.flushes} batches were gathered and written while a sync was in flight'
		eprintln('[p6x share] round ${round}: pipe ${share:.3f} base ${base:.3f} (bar 0.90, or base + ${gp_pipe_margin:.2f})')
		if share >= 0.90 || share >= base + gp_pipe_margin {
			return
		}
		reads << 'pipe ${share:.3f} / base ${base:.3f}'
	}
	assert false, 'the device synced under 0.90 of the commit span and under the base + ${gp_pipe_margin:.2f} in each of 3 rounds: ${reads}'
}

// both switches off restore the base: no write overlaps a sync, every wake
// re-takes the mutex
fn test_the_switches_off_restore_the_one_stage_commit() {
	os.setenv('CX_2037_PIPE', '0', true)
	os.setenv('CX_2037_WAKE', '0', true)
	defer {
		os.unsetenv('CX_2037_PIPE')
		os.unsetenv('CX_2037_WAKE')
	}
	st := gp_run('off', 16, 20, 'full')
	assert st.overlapped == 0, 'a write overlapped a sync with CX_2037_PIPE=0: ${st}'
	assert st.acked > 0 && st.wake_takes >= st.acked, 'CX_2037_WAKE=0 is the broadcast wake: ${st}'
}
