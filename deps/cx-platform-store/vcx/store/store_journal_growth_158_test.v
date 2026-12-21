module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// https://github.com/cx-home/cx-platform-store/issues/158 (P20 store158-growth):
// a process appending to one file:// stream holds memory independent of N.
// The live heap after a full collection stays near-flat (1.3 MB at 48k, 2.0 MB
// at 576k records); what grew was the collector's carved arenas — buffers the
// store allocates whole, carved once and then held by the collector on 16 KB
// pages. The pack writers' 1 MiB stage doubled to 2 MiB at a process's first
// seal (~171k records: 3.1 MB) and was held whole by its first fold (~342k:
// 1.9 MB).
//
// One-time steps (the first seal, the first fold) fall at fixed record counts,
// so the test reads two things (design-store151l JUDGED 20:18 / 20:53 ET 12-09):
//   (b) ASSERTED, a step guard: carved bytes at 192,000 records (past the first
//       seal) stay at most jg_step_cap — the 1 MiB stage read 14.2-15.7 MB
//       here, the 64 KiB stage 11.1-11.5;
//   (a) PRINTED, not asserted: the slope of carved bytes after a full
//       collection from 384,000 to 768,000 records (past the first fold, across
//       the next fold tier; the window's seals and folds are printed). It reads
//       1.0-3.1 B a record alone and 5.2 under a 4-job suite: the tier-2 fold
//       overlapping the main thread's background-seal stage carves 2.2-2.7 MB
//       once in about half the runs, and the live heap grows ~1.2 B a record.
//       Memory independent of N is still open on
//       https://github.com/cx-home/cx-platform-store/issues/158 (P20b); a gate
//       on this slope goes in with that piece.
// Pages of 200 (append-all), level barrier. Carved bytes never shrink.

const jg_page = 200
const jg_step_at = 192000
const jg_from = 384000
const jg_to = 768000
// carved bytes at jg_step_at, at most (the 1 MiB stage read 13.5 MB here, the fix 10.6)
const jg_step_cap = u64(12 * 1024 * 1024)

fn jg_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [name "Account x"] [email "u@example.test"]]]') or {
		panic('parse')
	}).elements[0]
}

fn jg_attr() cx.Node {
	return cx.mk_map([cx.mk_entry('stream', cx.mk_string('t/x')),
		cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('barrier'))])
}

fn jg_carved() u64 {
	gc_collect()
	gc_collect()
	gc_collect()
	return u64(gc_memory_use())
}

// jg_segments — the store's segment files (sealed packs)
fn jg_segments(dir string) int {
	mut k := 0
	for f in os.ls(dir) or { []string{} } {
		if f.ends_with('.cxpack') {
			k++
		}
	}
	return k
}

fn test_journal_append_carve_flat_in_n_158() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'jg158-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}/s'),
		cx.mk_string('acme')]) or { panic('open') }
	at := jg_attr()
	mut step := u64(0)
	mut from := u64(0)
	mut segs := 0
	mut events := []string{}
	mut n := 0
	for n < jg_to {
		mut evs := []cx.Node{cap: jg_page}
		for k in 0 .. jg_page {
			evs << jg_ev(n + k)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
			panic('append-all at ${n}')
		}
		assert !is_err_value(r), 'append-all at ${n}: ${render_canonical(r)}'
		n += jg_page
		sg := jg_segments('${root}/s')
		if n > jg_from && sg != segs {
			events << '${if sg > segs { 'seal' } else { 'fold' }}@${n}(${segs}->${sg})'
		}
		segs = sg
		if n == jg_step_at {
			step = jg_carved()
		}
		if n == jg_from {
			from = jg_carved()
		}
	}
	to := jg_carved()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	grown := i64(to) - i64(from)
	per := f64(grown) / f64(jg_to - jg_from)
	eprintln('jg158 (slope printed, not asserted: issues/158 P20b) carved step@${jg_step_at}=${step} from@${jg_from}=${from} to@${jg_to}=${to} grown=${grown} per-record=${per:.1f} B heap=${gc_heap_usage().total_bytes} window: ${events.join(' ')}')
	assert step <= jg_step_cap, 'the collector carved ${step} B by ${jg_step_at} records (cap ${jg_step_cap})'
}
