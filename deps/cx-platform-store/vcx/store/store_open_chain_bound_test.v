module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_open_chain_bound_test.v — cx-private#2033 (the 10 M row of the
// ownership move): a journal's open must not cost memory in proportion to
// its chain. A journal entry is an alias of its own, and every alias is a
// stream of the store's lineage, so a sealed lineage holds one head record
// per entry. The open read every one of them into a map (LinStack.heads())
// only to pick out the `refs/` streams — none, for a journal — which was
// ~300 B of peak footprint per entry (box-2, read-only open of a 60 k-entry
// journal: 23.9 MB peak beside 12.7 MB at 20 k; ~3 GB projected at 10 M).
// The open now reads the `refs/` heads alone, by binary search over the
// sorted head index, so the head records an open materializes stay at the
// refs the store has, whatever the chain's length.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn cb_journal(root string, opts []cx.MapEntry) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t'), cx.mk_map(opts)]) or { panic('journal-open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn cb_store_of(j cx.Node) &MemStore {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return store_lookup(jj.store_id) or { panic('no store for the journal') }
}

// cb_build writes an n-entry journal whose refs checkpoints (floor 6) seal
// the lineage as it grows, the way a long-lived journal's do. The last
// `unsealed` entries are written with the checkpoint held off, as it is
// while a background seal or checkpoint is in flight on a loaded box (a
// checkpoint then waits until the refs delta passes twice the floor:
// store_gc_ckpt_freeze, store_seal_clear_for_checkpoint): their heads stay
// in the lineage's hot tier (advances / adv_pos) at close and at the reopen
// (cx-platform-store#84).
fn cb_build(root string, n int, unsealed int) {
	w := cb_journal(root, [cx.mk_entry('durability', cx.mk_string('none'))])
	mut ms := cb_store_of(w)
	ms.refs_floor = 6
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('a')), cx.mk_entry('stream', cx.mk_string('agg'))])
	for i in 1 .. n + 1 {
		if i == n + 1 - unsealed {
			ms.refs_floor = 1_000_000
		}
		e := cx.mk_element(cx.Element{
			name:  'like'
			attrs: [cx.Attribute{
				name:  'i'
				value: cx.sv_of('w${i}')
			}]
		})
		r := journal_stdlib_builtin('journal-append', [w, e, attr]) or { panic('append ${i}') }
		assert !is_err_value(r), render_canonical(r)
	}
	journal_stdlib_builtin('journal-close', [w]) or {}
}

// cb_open_reads answers how many lineage head records a reopen of the
// journal at `root` materialized (open + one 100-entry window), and how many
// head records its lineage holds: the sealed tier's and the hot tier's.
fn cb_open_reads(root string, read_only bool) (u64, int) {
	mut opts := [cx.mk_entry('create', cx.mk_string('false'))]
	if read_only {
		opts << cx.mk_entry('read-only', cx.mk_string('true'))
	}
	store_counting = true
	store_lin_heads_read = 0
	j := cb_journal(root, opts)
	s := journal_stdlib_builtin('journal-slice', [j, cx.mk_int(1),
		cx.mk_int(100), cx.mk_string('agg')]) or { panic('slice') }
	assert !is_err_value(s), render_canonical(s)
	reads := store_lin_heads_read
	store_counting = false
	ms := cb_store_of(j)
	assert ms.lin_cold != unsafe { nil }, 'the journal reopens from a sealed lineage'
	mut nheads := 0
	for sg in ms.lin_cold.segs {
		nheads += sg.nheads
	}
	// and the heads since the last seal, in the hot tier: how many depends on
	// when the last checkpoint ran, a deferred one leaves more (#84)
	nheads += ms.adv_pos.len
	journal_stdlib_builtin('journal-close', [j]) or {}
	return reads, nheads
}

fn test_a_journal_open_reads_no_lineage_head_per_entry() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	cb_check('', 0)
}

// cx-platform-store#84: under load (box-1 arm64 + amd64, the Linux sweep;
// 11-19 x86) the case above read '199 heads, 200 entries' — the entries
// written after the last seal that ran, with the checkpoint deferred
// behind a seal in flight
fn test_a_journal_whose_last_entries_are_not_sealed_yet_reads_no_lineage_head_at_open() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	cb_check('tail', 16)
}

fn cb_check(tag string, unsealed int) {
	caps_set_all()
	base := os.join_path(os.temp_dir(), 'cx_open_chain_bound_${os.getpid()}${tag}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	mut seen := []u64{}
	for n in [200, 800] {
		root := os.join_path(base, 'n${n}')
		cb_build(root, n, unsealed)
		for ro in [true, false] {
			reads, nheads := cb_open_reads(root, ro)
			assert nheads >= n, 'every entry is a stream of the lineage, sealed or since the seal (${nheads} heads, ${n} entries)'
			assert reads == 0, 'a ${if ro {
				'read-only'
			} else {
				'writable'
			}} open of a ${n}-entry journal read ${reads} of its ${nheads} lineage head records (a journal has no refs streams; the open must not walk the heads)'
			seen << reads
		}
	}
	assert seen.all(it == seen[0]), 'head records read at open grow with the chain: ${seen}'
}
