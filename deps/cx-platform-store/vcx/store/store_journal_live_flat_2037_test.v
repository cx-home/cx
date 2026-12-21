module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

// cx-private#2037 DESIGN rev 5 slice S2 (pp2037-p2xa): on W2 (64 writers appending
// to uniformly random aggregates of a 10 M store, reopened) the collector's live
// set grew from 11 MB to 290 MB in 60 s — about 580 bytes for every append — and
// never fell. A store reopened over many aggregates, each append touching one it
// has not touched since the open, must keep its live set flat after a warm-up:
// what an append leaves behind is bounded, not one record per aggregate touched.
//
// The test builds a base of jlf_base one-entry streams, reopens it (the named
// streams load on first touch), touches jlf_warm streams (more than a handle
// keeps loaded), takes the live bytes
// after a full collection, touches jlf_more other streams and takes them again.
// The touches append with a device flush each, as W2's do (W2 at `full`): here at
// `barrier`, the same per-append flush path with F_BARRIERFSYNC for F_FULLFSYNC — at
// `full` the 70,000 touches waited on the device for 93 % of the run (box-2 sample,
// cx-platform-store#178 slice 2); the live set is the store's, not the device's.
// The touch after the readings (the chain's continuity) appends at `full`.
// The refs checkpoint floor is lowered so the store's hot refs freeze many times
// over the run (their bound is the floor's, not the run's); each reading follows
// a full checkpoint and a seal of the active log, and the grade is the slope over
// eleven readings, 5,000 touches apart (two readings alone carried several MB of
// phase noise from bounded state).
//
// LEVERS P2X (pp2037-p2xb): the warm-up is 20,000 touches — past the cap's fill
// (a handle keeps 8,192 loaded streams; named reached 9,216 near 18,000 touches
// on the 10,000 warm-up, so the old first readings still rose while the cap
// filled: 223 B a touch on the green, flat 12.87 / 12.84 / 13.04 / 12.90 MB from
// 18,000 on) — then eleven readings over 50,000 more touches.

const jlf_base = 72000
const jlf_warm = 20000
const jlf_more = 50000
// the touches' durability: a device flush an append (see above)
const jlf_dur = 'barrier'
// bytes of live set an append to a not-yet-touched aggregate may leave, at most
const jlf_per_touch_cap = 64

fn jlf_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn jlf_append(j cx.Node, stream string, i int, dur string) {
	ev := (cx.parse('[turn i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string(dur)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${stream}') }
	assert !is_err_value(r), 'append ${stream}: ${render_canonical(r)}'
}

fn jlf_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// jlf_live — the collector's live bytes with the store's bounded state at one
// phase: a full refs checkpoint first (the hot refs fold into one base level,
// the tombstones empty) and the active log sealed, so a reading does not land at a random point of the
// checkpoint cycle (several MB apart at the 2,000 floor)
//
// cx-platform-store#191: the checkpoint and the seal run in a frame of their own
// (jlf_settle), which has returned before the collections: a -d vgc_rootdiag run on box-p
// read one word of the reading's own frame reaching 24,210,774 B (one object) and
// 70,997,576 B (918,073 objects) at the readings that read 41 and 88 MB against 16.8 MB at
// the next collection — a temporary the store's calls left in the frame the collection was
// asked from (a busy box sent the checkpoint's join a different way), not the store's state.
// A returned frame is dead stack, which gc_collect clears before it collects.
fn jlf_live(j cx.Node) u64 {
	jlf_settle(j)
	gc_collect()
	gc_collect()
	return u64(gc_heap_usage().total_bytes)
}

// jlf_settle — the full refs checkpoint and the seal of the active log, under the op-lock
@[noinline]
fn jlf_settle(j cx.Node) {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	store_lock_enter(mut ms)
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
}

// jlf_slope — least-squares bytes per touch over (touches, live) readings
fn jlf_slope(xs []f64, ys []f64) f64 {
	n := f64(xs.len)
	mut sx := 0.0
	mut sy := 0.0
	for i in 0 .. xs.len {
		sx += xs[i]
		sy += ys[i]
	}
	mx := sx / n
	my := sy / n
	mut num := 0.0
	mut den := 0.0
	for i in 0 .. xs.len {
		num += (xs[i] - mx) * (ys[i] - my)
		den += (xs[i] - mx) * (xs[i] - mx)
	}
	return num / den
}

const jlf_step = 5000

fn jlf_floor(j cx.Node, floor int) {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	ms.refs_floor = floor
}

// jlf_census — the handle's and the store's per-key state beside a live reading
fn jlf_census(j cx.Node) string {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	ms := store_lookup(jj.store_id) or { panic('store') }
	return 'named=${jj.named.len} head_seen=${jj.head_seen.len} ${s2_store_fields(ms)} ${s2_gc()}'
}

fn test_live_set_flat_over_newly_touched_aggregates_2037() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case's subject is
	// not the device, and its thousands of device flushes stalled the tests beside it
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	caps_set_all()
	$if !vgc ? {
		eprintln('store_journal_live_flat_2037_test: no vgc collector in this build (-gc e) — live bytes are not read; skipped')
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_jrn_live_flat_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jlf_open(root)
	for k in 0 .. jlf_base {
		jlf_append(j, 'a${k}', 0, 'none')
	}
	jlf_close(j)
	j2 := jlf_open(root)
	jlf_floor(j2, 2000)
	// W2's order: a writer's next aggregate is one it has not touched since the open
	mut x := u64(7919)
	mut order := []int{len: jlf_base, init: index}
	for i := jlf_base - 1; i > 0; i-- {
		x = (x * 48271) % 2147483647
		r := int(x % u64(i + 1))
		order[i], order[r] = order[r], order[i]
	}
	for i in 0 .. jlf_warm {
		jlf_append(j2, 'a${order[i]}', 1, jlf_dur)
	}
	mut xs := []f64{}
	mut ys := []f64{}
	mut lives := []string{}
	for k := jlf_warm; true; k += jlf_step {
		live := jlf_live(j2)
		xs << f64(k)
		ys << f64(live)
		lives << '${k}:${live}'
		eprintln('store_journal_live_flat_2037_test: census at ${k} touches, live ${live} B: ${jlf_census(j2)}')
		if k >= jlf_warm + jlf_more {
			break
		}
		for i in k .. k + jlf_step {
			jlf_append(j2, 'a${order[i]}', 1, jlf_dur)
		}
	}
	sl := jlf_slope(xs, ys)
	per := if sl > 0 { u64(sl) } else { u64(0) }
	eprintln('store_journal_live_flat_2037_test: live by touches ${lives.join(' ')} -> slope ${sl:.1f} B per newly touched aggregate (cap ${jlf_per_touch_cap})')
	grew := i64(ys[ys.len - 1] - ys[0])
	// a stream touched first after the reopen continues its chain when touched again
	first := 'a${order[0]}'
	// this append at `full`, W2's level: the full-flush path runs here too
	jlf_append(j2, first, 2, 'full')
	h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string(first)]) or { panic('head') }
	assert h.is_element(), 'head of ${first}: ${render_canonical(h)}'
	assert jrn_entry_attr(h.element(), 'seq') == '3', 'head of ${first} after base + 2 touches: ${render_canonical(h)}'
	jlf_close(j2)
	j3 := jlf_open(root)
	h3 := journal_stdlib_builtin('journal-head', [j3, cx.mk_string(first)]) or { panic('head') }
	assert jrn_entry_attr(h3.element(), 'seq') == '3', 'head of ${first} after a reopen: ${render_canonical(h3)}'
	jlf_close(j3)
	assert per <= jlf_per_touch_cap, 'the live set grew ${per} B for each aggregate touched after the warm-up (slope over ${xs.len} readings; last - first ${grew} B over ${jlf_more}); cap ${jlf_per_touch_cap} B'
}
