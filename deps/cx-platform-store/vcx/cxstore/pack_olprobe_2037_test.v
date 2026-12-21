module cxstore

import os
import time

// cx-private#2037 P21X (CX_2037_OLPROBE): the group-commit leader's flush
// asked every held pack, under the store's lock, whether each staged object
// was durable already — on the W2 10 M kit 48 packs, ~1.0 ms of a 10.6 ms
// round (pp2037-p7xd out/gc2.sample: 219 of 298 under-lock flush samples in
// packs_have). With the switch on the appending thread asks them off the lock
// and leaves its answers at G, the pack-set generation; the leader takes an
// answer only at an unchanged G. Counted, no timing.

fn olp_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cxstore_olp_${os.getpid()}_${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn olp_hx(s string) string {
	return object_name(s.bytes()).hex()
}

// the leader's stage of `keys` (persist_objects_from's pack path)
fn olp_stage(mut b PackObjectBackend, keys []string) {
	mut sink := ObjectSink{}
	for k in keys {
		sink.put(k.bytes())
	}
	mut ob := ObjectBackend(b)
	persist_objects_from(mut ob, sink, 0) or { panic(err) }
}

// (i) dedup kept: an object in a sealed pack, probed off the lock at G, is not
// staged again, and the leader asks no pack for it
fn test_i_an_object_a_held_pack_holds_probed_at_g_is_not_staged_again_2037() {
	dir := olp_dir('i')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.put_object('held'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olprobe_set(true)
	defer {
		olprobe_set(false)
	}
	c0 := olprobe_counts()
	mut p := b.olp_begin([olp_hx('held')])
	p.run()
	olp_stage(mut b, ['held'])
	c1 := olprobe_counts()
	assert b.pending_count() == 0, 'an object a held pack holds was staged again'
	assert c1.probes - c0.probes == 1, 'off-lock probes ${c1.probes - c0.probes}'
	assert c1.taken - c0.taken == 1, 'answers taken ${c1.taken - c0.taken}'
	assert c1.ul_probes - c0.ul_probes == 0, 'the leader asked the packs ${c1.ul_probes - c0.ul_probes} times'
}

// (ii) a pack retired between the probe and the stage (a compaction drops it
// and the object): G differs, the leader probes again under the lock, and the
// object is staged — never counted durable in a gone pack; a reopen reads it
fn test_ii_a_pack_retired_between_the_probe_and_the_stage_is_probed_again_2037() {
	dir := olp_dir('ii')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.put_object('gone'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olprobe_set(true)
	defer {
		olprobe_set(false)
	}
	g0 := b.pack_set_gen()
	c0 := olprobe_counts()
	mut p := b.olp_begin([olp_hx('gone')])
	p.run()
	b.write_compacted(['kept'.bytes()]) or { panic(err) }
	assert b.pack_set_gen() != g0, 'a compaction left G at ${g0}'
	olp_stage(mut b, ['gone'])
	c1 := olprobe_counts()
	assert c1.taken - c0.taken == 0, 'a G-stale answer was taken'
	assert c1.stale - c0.stale == 1, 'G-stale re-probes ${c1.stale - c0.stale}'
	assert b.pending_count() == 1, 'the object of a retired pack was not staged'
	b.flush_segment() or { panic(err) }
	mut r := open_pack_object_backend(dir)
	assert r.has_object(object_name('gone'.bytes())), 'a reopen does not read the object'
	assert r.has_object(object_name('kept'.bytes()))
}

// (iii) a pack sealed between an 'absent' answer and the stage, holding the
// key: G differs, the leader finds it, no second copy is staged
fn test_iii_a_pack_sealed_after_an_absent_answer_stages_no_second_copy_2037() {
	dir := olp_dir('iii')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.put_object('first'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olprobe_set(true)
	defer {
		olprobe_set(false)
	}
	c0 := olprobe_counts()
	mut p := b.olp_begin([olp_hx('late')])
	p.run()
	b.put_object('late'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olp_stage(mut b, ['late'])
	c1 := olprobe_counts()
	assert c1.stale - c0.stale == 1, 'G-stale re-probes ${c1.stale - c0.stale}'
	assert b.pending_count() == 0, 'a second copy of an object a newer pack holds was staged'
}

// (iv) a batch with the switch on and G steady asks no pack under the lock;
// with it off every staged object is a pack probe under the lock
fn test_iv_under_lock_pack_probes_are_zero_with_the_switch_on_and_g_steady_2037() {
	dir := olp_dir('iv')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	for i in 0 .. 8 {
		b.put_object('old ${i}'.bytes()) or { panic(err) }
	}
	b.flush_segment() or { panic(err) }
	b.put_object('older'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	mut keys := []string{}
	for i in 0 .. 8 {
		keys << 'old ${i}'
		keys << 'new ${i}'
	}
	olprobe_set(true)
	c0 := olprobe_counts()
	mut p := b.olp_begin(keys.map(olp_hx(it)))
	p.run()
	olp_stage(mut b, keys)
	c1 := olprobe_counts()
	assert c1.ul_probes - c0.ul_probes == 0, 'under-lock pack probes ${c1.ul_probes - c0.ul_probes} with the switch on'
	assert c1.ul_searches - c0.ul_searches == 0 && c1.searches - c0.searches >= 8, 'index searches under the lock ${c1.ul_searches - c0.ul_searches}, off it ${c1.searches - c0.searches}'
	assert c1.taken - c0.taken == 16, 'answers taken ${c1.taken - c0.taken} of 16'
	assert c1.packs_held == 2
	assert b.pending_count() == 8, 'staged ${b.pending_count()}, want the 8 new'
	b.flush_segment() or { panic(err) }
	olprobe_set(false)
	mut keys2 := []string{}
	for i in 0 .. 8 {
		keys2 << 'new ${i}'
		keys2 << 'newer ${i}'
	}
	c2 := olprobe_counts()
	mut q := b.olp_begin(keys2.map(olp_hx(it)))
	q.run()
	olp_stage(mut b, keys2)
	c3 := olprobe_counts()
	assert c3.probes - c2.probes == 0, 'the probe ran with the switch off'
	assert c3.ul_probes - c2.ul_probes >= 16, 'under-lock pack probes ${c3.ul_probes - c2.ul_probes} with the switch off'
	assert c3.ul_searches - c2.ul_searches >= 8, 'under-lock index searches ${c3.ul_searches - c2.ul_searches}: the 8 held keys are found by a search each'
	assert b.pending_count() == 8
}

// GUARD: a change of the pack set (here a close) waits for a prober inside
// its read section; the answer it leaves is then G-stale
fn test_a_close_of_the_packs_waits_for_a_prober_inside_2037() {
	dir := olp_dir('guard')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.put_object('x'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olprobe_set(true)
	defer {
		olprobe_set(false)
	}
	mut p := b.olp_begin([olp_hx('x')])
	t := spawn fn (mut b PackObjectBackend) {
		b.release()
	}(mut b)
	time.sleep(30 * time.millisecond)
	assert b.packs.len == 1, 'the packs were closed under a prober inside its section'
	p.run()
	t.wait()
	assert b.packs.len == 0 && b.released
	// a released backend is not probed off the lock
	c0 := olprobe_counts()
	mut q := b.olp_begin([olp_hx('x')])
	q.run()
	assert olprobe_counts().probes == c0.probes
}

// answers published after a stage took the earlier ones are the next stage's
// (W2 smoke 01:37: the second publish of a process panicked on the map the
// take had moved out)
fn test_answers_published_after_a_take_serve_the_next_stage_2037() {
	dir := olp_dir('twice')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.put_object('a'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olprobe_set(true)
	defer {
		olprobe_set(false)
	}
	c0 := olprobe_counts()
	for round in 0 .. 3 {
		mut p := b.olp_begin([olp_hx('a'), olp_hx('n${round}')])
		p.run()
		olp_stage(mut b, ['a', 'n${round}'])
	}
	c1 := olprobe_counts()
	assert c1.taken - c0.taken == 6, 'answers taken ${c1.taken - c0.taken} of 6 over three stages'
	assert c1.ul_probes - c0.ul_probes == 0
	assert b.pending_count() == 3
}

// the answer map is bounded (design-private2037u 02:27 / 02:37: <= 1 MB, an
// answer leaves it when its batch is staged): past the bound an append's
// answers are not kept (its keys are probed under the lock, counted), and a
// stage leaves no answer behind
fn test_the_answer_map_is_bounded_and_empties_when_its_batch_is_staged_2037() {
	dir := olp_dir('bound')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.put_object('held'.bytes()) or { panic(err) }
	b.flush_segment() or { panic(err) }
	olprobe_set(true)
	assert olp_map_cap() <= 1 << 20, 'the bound is ${olp_map_cap()} bytes'
	olp_map_cap_set(u64(10 * olp_entry_bytes(64)))
	defer {
		olprobe_set(false)
		olp_map_cap_set(0)
	}
	mut keys := []string{}
	for i in 0 .. 25 {
		keys << 'k ${i}'
	}
	c0 := olprobe_counts()
	mut p := b.olp_begin(keys.map(olp_hx(it)))
	p.run()
	n, by := b.olp_map_held()
	assert n == 10 && by <= 10 * olp_entry_bytes(64), 'held ${n} answers, ${by} bytes, past a bound of 10'
	c1 := olprobe_counts()
	assert c1.map_full - c0.map_full == 15, 'answers not kept ${c1.map_full - c0.map_full} of 15'
	assert c1.map_max_n >= 10 && c1.map_max_b >= u64(10 * olp_entry_bytes(64))
	olp_stage(mut b, keys)
	c2 := olprobe_counts()
	assert c2.taken - c1.taken == 10 && c2.ul_probes - c1.ul_probes == 15, 'taken ${c2.taken - c1.taken}, under the lock ${c2.ul_probes - c1.ul_probes}'
	n2, by2 := b.olp_map_held()
	assert n2 == 0 && by2 == 0, 'the staged batch left ${n2} answers (${by2} bytes)'
	// a late answer (its batch staged already) leaves at the next stage
	mut q := b.olp_begin([olp_hx('k 0')])
	q.run()
	n3, _ := b.olp_map_held()
	assert n3 == 1
	olp_stage(mut b, ['other'])
	n4, _ := b.olp_map_held()
	assert n4 == 0, 'a late answer outlived the next stage'
	assert b.pending_count() == 26
}
