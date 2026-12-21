module fabric

import cx
import sync
import code { bus_attr, bus_attr_int, bus_null }
import time

// cx-platform-fabric#5 (fabric.md §10.1 group tenure, "A rolling upgrade"):
// a draining node releases its tenures and a sibling takes each, and delivery
// pauses for no group longer than one release-and-take. Both halves were a
// sleep: the holder's tenure thread looked for the shutdown (or its last
// subscriber leaving) once every lease-ms / 6 (500 ms), and a sibling read
// the tenure stream's head once every 500 ms, so a hand-over paused the
// group for up to a second with nothing failing. The holder now idles until
// it is woken (fs_tenure_hold_idle; cx-platform-fabric#28,
// fabric_tenure_wake_test.v) and a node waiting on
// another's tenure waits on the tenure stream itself (a waiting read,
// journal.md §3.3), for no longer than fs_tenure_wait_ms: until its next
// look, or until the lease it watches lapses.

fn tw_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.mounts['t'] = &FsMount{
		tenant: 't'
		placed: true
	}
	srv.subs[1] = &FsSub{
		id:     1
		tenant: 't'
		stream: 'jobs'
		group:  'g'
		active: true
	}
	srv.tenures[fs_assign_key('t', 'jobs', 'g')] = fs_tenure_new()
	return srv
}

fn test_a_node_waiting_on_anothers_tenure_waits_until_its_next_look_or_the_lapse() {
	take_after := i64(f64(fs_tenure_lease_ms) * (1.0 + fs_tenure_rho))
	// the head moved just now: one look-again interval on the stream
	assert fs_tenure_wait_ms(10_000, 10_000) == fs_tenure_lease_ms / 6
	assert fs_tenure_wait_ms(10_100, 10_000) == fs_tenure_lease_ms / 6
	// 2,900 ms since the head moved: the wait ends as the lease lapses (the
	// take needs more than lease-ms x (1 + rho) on this node's clock)
	assert fs_tenure_wait_ms(12_900, 10_000) == take_after - 2900 + 1
	// lapsed already: the shortest waiting read, never zero (zero is a plain read)
	assert fs_tenure_wait_ms(10_000 + take_after + 1, 10_000) == 1
	assert fs_tenure_wait_ms(99_000, 10_000) == 1
}

fn test_a_holder_idles_in_short_slices() {
	assert fs_tenure_tick_ms >= 5 && fs_tenure_tick_ms <= 50
	assert fs_tenure_tick_ms * 6 < fs_tenure_lease_ms / 6
}

fn test_a_holder_whose_last_subscriber_leaves_stops_idling_at_once() {
	mut srv := tw_server()
	spawn fn [mut srv] () {
		time.sleep(60 * time.millisecond)
		srv.mu.@lock()
		mut s := srv.subs[1] or { panic('no sub') }
		s.active = false
		fs_subs_moved_locked(mut srv) // as every subscription's coming or going does
		srv.mu.unlock()
	}()
	t0 := time.sys_mono_now()
	live := fs_tenure_hold_idle(mut srv, 't', 'jobs', 'g', fs_tenure_lease_ms / 6)
	ms := i64(time.sys_mono_now() - t0) / 1_000_000
	assert !live, 'the holder saw its last subscriber leave'
	assert ms >= 40 && ms < 250, 'it stopped idling ${ms} ms in (the subscriber left at 60; a whole interval is ${fs_tenure_lease_ms / 6})'
}

fn test_a_holder_with_a_live_subscriber_idles_the_whole_interval() {
	mut srv := tw_server()
	t0 := time.sys_mono_now()
	live := fs_tenure_hold_idle(mut srv, 't', 'jobs', 'g', 120)
	ms := i64(time.sys_mono_now() - t0) / 1_000_000
	assert live
	assert ms >= 110 && ms < 400, 'it idled ${ms} ms of 120'
}

// tw_entry: one `[entry seq= [event <record>]]` of a tenure stream's answer
fn tw_entry(seq i64, rec cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'entry'
		attrs: [bus_attr_int('seq', seq)]
		items: [
			cx.mk_element(cx.Element{
				name:  'event'
				items: [rec]
			}),
		]
	})
}

// The answer that ends a waiting node's wait is noted as the head, so the
// node takes a released tenure with one append and no read before it: the
// newest entry past the head it knew names the head's seq, the holder, the
// release and the committed offset; an answer with nothing past that head
// notes nothing.
fn test_a_waiting_nodes_answer_is_noted_as_the_head() {
	mut t := &FsTenure{
		mu:     sync.new_mutex()
		head:   6
		holder: 'aaaa'
		epoch:  3
		offset: 2
	}
	renewal := cx.mk_element(cx.Element{
		name:  'tenure'
		attrs: [bus_attr('node', 'aaaa'), bus_attr_int('epoch', 3), bus_attr_int('offset', 4),
			bus_attr_int('lease-ms', fs_tenure_lease_ms)]
	})
	release := cx.mk_element(cx.Element{
		name:  'tenure-release'
		attrs: [bus_attr('node', 'aaaa'), bus_attr_int('epoch', 3), bus_attr_int('offset', 4)]
	})
	answer := cx.mk_element(cx.Element{
		name:  'entries'
		items: [tw_entry(7, renewal), tw_entry(8, release)]
	})
	assert fs_tenure_note_answer(answer, mut t)
	assert t.head == 8 && t.released && t.holder == 'aaaa' && t.offset == 4 && t.epoch == 3
	assert t.moved_ms > 0
	// nothing past the head it knows: nothing noted
	moved := t.moved_ms
	assert !fs_tenure_note_answer(answer, mut t)
	assert t.head == 8 && t.moved_ms == moved
	empty := cx.mk_element(cx.Element{
		name: 'entries'
	})
	assert !fs_tenure_note_answer(empty, mut t)
	assert !fs_tenure_note_answer(bus_null(), mut t)
}
