module store

import code {
	caps_set_all,
	is_err_value,
	render_canonical,
}
import cx
import os

// cx-private#784 row D2 (the bars, §7 Durability and audit; distributed_store.md
// §5.4): `cx:placement` replays to the live slot map and overrides, byte for
// byte. A daemon folds the placement journal as its entries arrive (each fold
// takes the entries past its position, place_refresh); a fresh fold of the
// whole stream — and a fold after the store is reopened — renders the same
// placement: the slot map with each group's voters, the overrides, the moves'
// last steps and the position. A fold of an entry at or before the position
// (one delivered again) changes nothing. The substrates (cx-private#2035, the
// design §4.4): every substrate an aggregate touched — a node, a moved-from
// node, a cold object, a registered offline replica — is a [substrate] entry,
// a moved-from copy destroyed at the move's cleanup a [substrate-gone] one;
// they replay with the rest, byte for byte.

fn gpr_ev(text string) cx.Node {
	return (cx.parse(text) or { panic(err) }).elements[0]
}

fn gpr_open(root string) (cx.Node, cx.Node) {
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	ph := jrn_attach([h, cx.mk_string(grp_placement_tenant)]) or { panic('attach: ${err}') }
	if is_err_value(ph) {
		panic('attach: ${render_canonical(ph)}')
	}
	return h, ph
}

// the placement's history: a slot map, an override, an ownership move's
// steps, a replica move's steps, a split (a new slot map), an override drop
fn gpr_history() []cx.Node {
	return [
		gpr_ev('[slot-map b="2" [range from="0" to="1" group="g1"] [range from="2" to="3" group="g2"] [group name="g1" voters="a b c"] [group name="g2" voters="d e f"]]'),
		gpr_ev('[override tenant="t1" stream="s1" group="g2"]'),
		grp_move_step('m1', 't1', 's2', 'g1', 'g2', 'precopy'),
		grp_move_step('m1', 't1', 's2', 'g1', 'g2', 'freeze'),
		gpr_ev('[override tenant="t1" stream="s2" group="g2"]'),
		grp_move_step('m1', 't1', 's2', 'g1', 'g2', 'done'),
		gpr_ev('[move id="r1" kind="replica" group="g1" from="c" to="x" step="learner"]'),
		gpr_ev('[move id="r1" kind="replica" group="g1" from="c" to="x" step="done"]'),
		gpr_ev('[slot-map b="3" [range from="0" to="2" group="g1"] [range from="3" to="5" group="g3"] [range from="6" to="7" group="g2"] [group name="g1" voters="a b x"] [group name="g2" voters="d e f"] [group name="g3" voters="a d x"]]'),
		gpr_ev('[override-drop tenant="t1" stream="s1"]'),
		gpr_ev('[override tenant="t2" stream="" group="g3"]'),
	]
}

fn test_the_placement_journal_replays_to_the_live_placement_byte_for_byte() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_place_replay_a_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, ph := gpr_open(root)
	mut live := &GrpPlacement{}
	hist := gpr_history()
	for ev in hist {
		grp_move_note(ph, ev, live.position()) or { panic('append: ${err}') }
		grp_placement_fold_journal(mut live, ph)
	}
	assert live.position() == i64(hist.len), 'the live fold took ${live.position()} of ${hist.len} entries'
	want := live.text()
	// what the history says, read off the live fold
	assert want.contains('b="3"') && want.contains('[group name="g3" voters="a d x"]'), want
	assert !want.contains('stream="s1"'), 'the dropped override is gone: ${want}'
	assert want.contains('[override tenant="t1" stream="s2" group="g2"]'), want
	assert want.contains('[override tenant="t2" stream="" group="g3"]'), want
	assert want.contains('kind="replica" group="g1" from="c" to="x" step="done"'), want
	assert live.group_for('t1', 's2') == 'g2' && live.group_for('t2', 'any') == 'g3'
	// a fresh fold of the whole stream
	mut replay := &GrpPlacement{}
	grp_placement_fold_journal(mut replay, ph)
	assert replay.text() == want, 'replay:\n${replay.text()}\nlive:\n${want}'
	// and after the store is reopened
	jrn_close([ph]) or {}
	store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_string('') }
	h2, ph2 := gpr_open(root)
	mut reopened := &GrpPlacement{}
	grp_placement_fold_journal(mut reopened, ph2)
	assert reopened.text() == want, 'after a reopen:\n${reopened.text()}\nlive:\n${want}'
	jrn_close([ph2]) or {}
	store_stdlib_builtin_inner('store-close', [h2]) or { cx.mk_string('') }
}

fn test_an_entry_folded_again_changes_nothing() {
	hist := gpr_history()
	mut p := &GrpPlacement{}
	for i, ev in hist {
		p.fold(i64(i + 1), ev.element())
	}
	want := p.text()
	// entries 2..5 delivered again after the position moved past them (two
	// folds that read from one position): the override of t1/s1 stays dropped,
	// the slot map stays the split one
	for i in 1 .. 5 {
		p.fold(i64(i + 1), hist[i].element())
	}
	p.fold(1, hist[0].element())
	assert p.text() == want, 'a fold of entries at or before the position changed the placement:\n${p.text()}\nwant:\n${want}'
	assert p.position() == i64(hist.len)
}

// the substrates an aggregate touched, on top of the history above: each kind
// once, one written twice (an idempotent re-note), and a moved-from copy
// destroyed at the move's cleanup
fn gpr_substrates() []cx.Node {
	return [
		grp_substrate_el('substrate', 't1', 's2', 'node', 'a'),
		grp_substrate_el('substrate', 't1', 's2', 'node', 'b'),
		grp_substrate_el('substrate', 't1', 's2', 'moved-from', 'c'),
		grp_substrate_el('substrate', 't1', 's2', 'cold', 'obj/7f3a'),
		grp_substrate_el('substrate', 't1', 's2', 'replica', 'laptop-9'),
		grp_substrate_el('substrate', 't2', '', 'node', 'd'),
		grp_substrate_el('substrate', 't1', 's2', 'node', 'a'),
		grp_substrate_el('substrate-gone', 't1', 's2', 'moved-from', 'c'),
		grp_substrate_el('substrate', 't1', 's2', 'moved-from', 'e'),
	]
}

fn test_the_substrates_replay_to_the_live_placement_byte_for_byte() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_place_replay_s_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, ph := gpr_open(root)
	mut live := &GrpPlacement{}
	mut hist := gpr_history()
	hist << gpr_substrates()
	for ev in hist {
		grp_move_note(ph, ev, live.position()) or { panic('append: ${err}') }
		grp_placement_fold_journal(mut live, ph)
	}
	want := live.text()
	// the live fold names every substrate the history left, once, sorted
	assert want.contains('[substrate tenant="t1" stream="s2" kind="cold" id="obj/7f3a"]'), want
	assert want.contains('[substrate tenant="t1" stream="s2" kind="replica" id="laptop-9"]'), want
	assert want.contains('[substrate tenant="t2" stream="" kind="node" id="d"]'), want
	assert want.count('kind="node" id="a"') == 1, 'a re-noted substrate is one substrate: ${want}'
	assert !want.contains('kind="moved-from" id="c"'), 'a destroyed moved-from copy is gone: ${want}'
	assert want.contains('[substrate tenant="t1" stream="s2" kind="moved-from" id="e"]'), want
	assert live.substrates_of('t1', 's2') == ['cold obj/7f3a', 'moved-from e', 'node a', 'node b',
		'replica laptop-9'], '${live.substrates_of('t1', 's2')}'
	// a fresh fold of the whole stream
	mut replay := &GrpPlacement{}
	grp_placement_fold_journal(mut replay, ph)
	assert replay.text() == want, 'replay:\n${replay.text()}\nlive:\n${want}'
	// and after the store is reopened
	jrn_close([ph]) or {}
	store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_string('') }
	h2, ph2 := gpr_open(root)
	mut reopened := &GrpPlacement{}
	grp_placement_fold_journal(mut reopened, ph2)
	assert reopened.text() == want, 'after a reopen:\n${reopened.text()}\nlive:\n${want}'
	jrn_close([ph2]) or {}
	store_stdlib_builtin_inner('store-close', [h2]) or { cx.mk_string('') }
	// a substrate entry delivered again after the position passed it changes nothing
	mut p := &GrpPlacement{}
	for i, ev in hist {
		p.fold(i64(i + 1), ev.element())
	}
	before := p.text()
	p.fold(i64(hist.len - 6), hist[hist.len - 7].element()) // the moved-from c again
	assert p.text() == before, 'a re-delivered substrate entry changed the placement'
	assert before == want
}
