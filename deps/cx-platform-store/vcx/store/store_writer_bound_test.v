module store

import code { caps_set_all, render_canonical }
import cx
import os

// cx-platform-store#16: a long-running writer's footprint is bounded by the
// floor, not by the history it has written. Two causes, two tests.

fn wb_map(pairs map[string]string) cx.Node {
	mut items := []cx.MapEntry{}
	for k, v in pairs {
		items << cx.mk_entry(k, cx.mk_string(v))
	}
	return cx.mk_map(items)
}

fn wb_event(i int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'event'
		items: [
			cx.mk_element(cx.Element{
				name:  'note'
				attrs: [cx.Attribute{
					name:  'id'
					value: cx.sv_of('${i % 100}')
				}, cx.Attribute{
					name:  'body'
					value: cx.sv_of('${i}')
				}]
			}),
		]
	})
}

fn wb_seq(n cx.Node) int {
	if n.is_element() {
		return jrn_entry_attr(n.element(), 'seq').int()
	}
	return -1
}

// Every merge — a pack fold, a refs level merge or rebase, a lineage segment
// merge — holds its inputs and the merged image in memory at once, and before
// #16 each kept merging until one image held the store's whole history (the
// 10^6-append writer peaked at 78.7 GB). Under small caps a long journal must
// write no image past the cap, still grow past it (the caps engaged), and
// read back whole after a reopen.
fn test_a_long_journal_writes_no_cold_image_past_the_cap_and_reads_back_whole() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_wb_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	cap := 96
	fold_cap := 64
	n := 1500
	attr := wb_map({
		'actor':     'principal:alice'
		'authority': 'xap:emit'
	})
	w := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	j, _, _ := jrn_get_open(w)
	mut ms := store_lookup(j.store_id) or { panic('store') }
	ms.refs_floor = 16
	ms.cold_cap = cap
	ms.obj_pack.set_fold_cap(fold_cap)
	ms.obj_pack.set_active_seal(8)
	mut max_levels := 0
	mut max_segs := 0
	mut max_packs := 0
	for i in 1 .. n + 1 {
		e := journal_stdlib_builtin('journal-append', [w, wb_event(i), attr]) or {
			panic('append ${i}')
		}
		assert wb_seq(e) == i
		if i % 50 == 0 {
			store_fold_quiesce_root(ms.root)
			if ms.cold != unsafe { nil } {
				for l in ms.cold.levels {
					assert l.size() <= cap, 'refs level of ${l.size()} records past the cap ${cap} at ${i}'
				}
				if ms.cold.levels.len > max_levels {
					max_levels = ms.cold.levels.len
				}
			}
			if ms.lin_cold != unsafe { nil } {
				for sg in ms.lin_cold.segs {
					assert sg.nacts <= cap, 'lineage segment of ${sg.nacts} acts past the cap ${cap} at ${i}'
				}
				if ms.lin_cold.segs.len > max_segs {
					max_segs = ms.lin_cold.segs.len
				}
			}
			sizes := ms.obj_pack.segment_sizes()
			for sz in sizes {
				assert sz <= fold_cap, 'pack segment of ${sz} objects past the fold cap ${fold_cap} at ${i}'
			}
			if sizes.len > max_packs {
				max_packs = sizes.len
			}
		}
	}
	// the caps engaged: the history outgrew one image of each kind
	assert max_levels >= 4, 'refs levels ${max_levels}'
	assert max_segs >= 4, 'lineage segments ${max_segs}'
	assert max_packs >= 4, 'pack segments ${max_packs}'
	journal_stdlib_builtin('journal-close', [w]) or { cx.mk_null() }

	r := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('reopen') }
	head := journal_stdlib_builtin('journal-head', [r]) or { panic('head') }
	assert wb_seq(head) == n
	v := journal_stdlib_builtin('journal-verify', [r]) or { panic('verify') }
	assert v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true', 'the chain verifies after the reopen: ${render_canonical(v)}'
	for s in [1, n / 3, n / 2, n - 1, n] {
		got := journal_stdlib_builtin('journal-read', [r, cx.mk_int(i64(s))]) or {
			panic('read ${s}')
		}
		assert wb_seq(got) == s
		assert render_canonical(got).contains("body='${s}'"), 'entry ${s} carries its event: ${render_canonical(got)}'
	}
	journal_stdlib_builtin('journal-close', [r]) or { cx.mk_null() }
}

// A V closure's captured context is allocated uncollectable (a pinned root
// for the life of the process, with everything it reaches), so a capturing
// closure on the write path keeps what it captured for ever: the refs
// encoder's `fn [docs]` sort and the lineage seal's `fn [tail]` / `fn [lo, hi,
// n]` getters kept every checkpoint's and every seal's whole record lists
// (a 40,000-append journal held 188 MB after the store closed). The write
// path's sources carry no capturing closure.
fn test_the_write_path_carries_no_capturing_closure() {
	store_dir := @DIR
	cxstore_dir := os.join_path(os.dir(store_dir), 'cxstore')
	mut files := [
		'store_refs_cold.v',
		'store_lineage_cold.v',
		'store_lineage.v',
		'store_cxpack.v',
		'store_cxpack_refs.v',
		'store_cxpack_fold.v',
		'store_objgraph.v',
		'store_graph.v',
		'store_refs.v',
		'store_cold_image.v',
		'stdlib_journal.v',
	].map(os.join_path(store_dir, it))
	for f in os.ls(cxstore_dir) or { []string{} } {
		if f.ends_with('.v') && !f.ends_with('_test.v') {
			files << os.join_path(cxstore_dir, f)
		}
	}
	mut hits := []string{}
	for f in files {
		text := os.read_file(f) or { panic('read ${f}') }
		for ln, line in text.split_into_lines() {
			t := line.trim_space()
			if t.starts_with('//') {
				continue
			}
			if t.contains('fn [') {
				hits << '${os.base(f)}:${ln + 1}: ${t}'
			}
		}
	}
	// the one subscription-scoped closure (a journal subscription's close
	// hook: one per subscription, released with it) is not a write path
	hits = hits.filter(!it.contains("'journal-unsubscribe'"))
	assert hits.len == 0, 'capturing closures on the write path:\n${hits.join('\n')}'
}
