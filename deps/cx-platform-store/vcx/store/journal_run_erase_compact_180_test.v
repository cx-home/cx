module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

// cx-platform-store#180 bar 3, the reads #176 left open (printed, not asserted: a read):
//   COMPACT-180 — the store compaction (store_cxpack_compact) of a file:// store reopened cold,
//     with one erased address against none: ms and bytes this thread allocated. With an erased
//     address the compaction re-seals every sealed run object holding it (jrun_erase_reseal);
//     a run whose address filter answers "no" is not read (cx-platform-store#180).
//   SEAL-180 — the seals of the records appended after the erasure (the seal writes an erased
//     frame in the erased form and holds each run's body whole), against the same records'
//     seals in the store with none: seals, ms, bytes allocated.
// Sizes 12,000 / 96,000 laned records in the store suite; the 768,000 row is read with
// CX_C180_SIZES=12000,96000,768000 (CX_C180_SIZES=a,b,c changes them). cx-platform-store#178:
// the 768,000 arms were ~88 % of this file's run (563 s of the TRAIN 517 premerge row, under
// load), and they assert nothing the two smaller sizes do not (a held payload's delete-doc, a
// compaction that answers); the read prints the same lines at any size.

fn c180_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn c180_fill(j cx.Node, from int, to int) []string {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')),
		cx.mk_entry('durability', cx.mk_string('none'))])
	mut addrs := []string{}
	for i in from .. to {
		ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]') or {
			panic('parse')
		}).elements[0]
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
		assert !is_err_value(r) && r.is_element()
		if addrs.len < 4 {
			addrs << jrn_entry_attr(r.element(), 'payload')
		}
	}
	return addrs
}

fn c180_sid(j cx.Node) int {
	jj, _, _ := jrn_get_open(j)
	return jj.store_id
}

struct C180Arm {
	seals    u64
	seal_ms  f64
	seal_b   u64
	comp_ms  f64
	comp_b   u64
	disk     i64
	disk_cmp i64
}

fn c180_dir_bytes(d string) i64 {
	mut n := i64(0)
	for f in os.walk_ext(d, '') {
		n += i64(os.file_size(f))
	}
	return n
}

// c180_arm — n records; with `erase` the payload of the 2nd record is deleted at n / 2 (its run
// sealed by then) and the second half's seals are counted in both arms
fn c180_arm(root string, n int, erase bool) C180Arm {
	dir := os.join_path(root, '${if erase { 'e' } else { 'n' }}${n}')
	url := 'file://${dir}'
	g_jrun_seal_sync = 1
	j := c180_open(url)
	addrs := c180_fill(j, 1, n / 2 + 1)
	if erase {
		r := store_stdlib_builtin('store-delete-doc', [jrn_store_handle(c180_sid(j)),
			cx.mk_string(addrs[1])]) or { panic('delete') }
		assert render_canonical(r) == 'true', 'delete-doc of a held payload: ${render_canonical(r)}'
	}
	s0, ns0, al0 := g_jrun_seals, g_jrun_seal_ns, g_jrun_seal_alloc
	c180_fill(j, n / 2 + 1, n + 1)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	seals, seal_ms, seal_b := g_jrun_seals - s0, f64(g_jrun_seal_ns - ns0) / 1e6, g_jrun_seal_alloc - al0
	g_jrun_seal_sync = -1
	disk := c180_dir_bytes(dir)
	// cold: the store reopened, no filter kept, then the compaction
	jrun_miss_cache_reset()
	j2 := c180_open(url)
	journal_stdlib_builtin('journal-head', [j2]) or { cx.mk_null() }
	mut ms := store_lookup(c180_sid(j2)) or { panic('store') }
	a0 := gc_thread_allocated()
	sw := time.new_stopwatch()
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	comp_ms := f64(sw.elapsed().microseconds()) / 1000.0
	comp_b := gc_thread_allocated() - a0
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	return C180Arm{
		seals:    seals
		seal_ms:  seal_ms
		seal_b:   seal_b
		comp_ms:  comp_ms
		comp_b:   comp_b
		disk:     disk
		disk_cmp: c180_dir_bytes(dir)
	}
}

fn test_compaction_and_seal_with_one_erased_address_against_none() {
	root := os.join_path(os.temp_dir(), 'cx_c180_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrn_run_lane = false
		g_jrun_seal_sync = -1
		os.rmdir_all(root) or {}
	}
	env := os.getenv('CX_C180_SIZES')
	sizes := if env != '' { env.split(',').map(it.int()) } else { [12000, 96000] }
	for n in sizes {
		a := c180_arm(root, n, false)
		b := c180_arm(root, n, true)
		println('SEAL-180: ${n} laned records, the second half\'s seals: none ${a.seals} seals ${a.seal_ms:.1f} ms ${a.seal_b} B; one erased ${b.seals} seals ${b.seal_ms:.1f} ms ${b.seal_b} B (${b.seal_ms / a.seal_ms:.2f}x ms, ${f64(b.seal_b) / f64(a.seal_b):.2f}x B)')
		println('COMPACT-180: ${n} laned records reopened cold, store_cxpack_compact: none ${a.comp_ms:.1f} ms ${a.comp_b} B; one erased ${b.comp_ms:.1f} ms ${b.comp_b} B (${b.comp_ms / a.comp_ms:.2f}x ms, ${f64(b.comp_b) / f64(a.comp_b):.2f}x B); disk ${a.disk} -> ${a.disk_cmp} B vs ${b.disk} -> ${b.disk_cmp} B')
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or {}
	}
}
