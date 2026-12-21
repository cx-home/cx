module code

import cx

// chan_handoff_test.v — cx-core-code#133: a rendezvous [?send] (code.md
// §10.4.1: a 0-buffer channel is synchronous, the send meets a receiver)
// queued its value and slept until a receiver took it, even when a receiver
// was already parked for it: a hand-off cost the sender a sleep and a wake on
// top of the receiver's. A plain [?receive] that parks commits to take
// whatever value comes next (ch_recv_commit), so a send that finds every
// queued value already handed and a committed receiver still free hands its
// value over under the channel's lock and answers at once (ch_handoff): the
// rendezvous is met when the value is handed. A committed receiver never
// leaves a handed value behind — one that leaves without a value (cancel,
// close) takes the value its count was holding (ch_recv_leave); a
// [?select] receive case or a timed receive never commits (it may take
// another case or time out), so it gets no hand-off.

fn handoff_channel() &ChannelRecord {
	return &ChannelRecord{
		name: 'h133', buffer: 0, closed: false, queue: []cx.Node{}
		mu: new_chan_waits_lock()
		sharing: 'group', sub_pos: map[int]i64{}, sub_closed: map[int]bool{}
	}
}

fn int_of(n cx.Node) i64 {
	return scalar_int(n) or { -1 }
}

fn test_a_send_to_a_parked_committed_receiver_is_handed_over_at_once() {
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	assert ch.recv_waiting == 1 && ch.recv_committed == 1
	assert ch_handoff(mut ch, cx.mk_int(7)) == .handed
	assert ch.handed == 1 && ch.queue.len == 1 && ch.tokens.len == 1
	v := ch_take_committed(mut ch) or { panic('the committed receiver found no value') }
	assert int_of(v) == 7
	assert ch.handed == 0 && ch.queue.len == 0 && ch.tokens.len == 0
	assert ch.recv_waiting == 0 && ch.recv_committed == 0, 'taking the value leaves the wait under the same lock'
}

fn test_no_committed_receiver_no_handoff() {
	mut ch := handoff_channel()
	assert ch_handoff(mut ch, cx.mk_int(1)) == .no_receiver
	assert ch.queue.len == 0 && ch.handed == 0
	// a [?select] receive case parks without committing
	ch_recv_park(mut ch, 1)
	assert ch_handoff(mut ch, cx.mk_int(1)) == .no_receiver
	assert ch.queue.len == 0
	ch_recv_park(mut ch, -1)
}

fn test_one_committed_receiver_takes_one_handed_value() {
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	assert ch_handoff(mut ch, cx.mk_int(1)) == .handed
	assert ch_handoff(mut ch, cx.mk_int(2)) == .no_receiver, 'a second value has no committed receiver left'
	assert ch.handed == 1 && ch.queue.len == 1
}

fn test_a_queued_unhanded_send_ahead_blocks_the_handoff() {
	// FIFO (§10.4.5): a value queued by a waiting sender is ahead; a hand-off
	// behind it would hand the receiver's count to the wrong value
	mut ch := handoff_channel()
	tok := ch_enqueue(mut ch, cx.mk_int(1))
	assert tok > 0
	ch_recv_commit(mut ch)
	ch_recv_commit(mut ch)
	assert ch_handoff(mut ch, cx.mk_int(2)) == .no_receiver
	assert ch.handed == 0 && ch.queue.len == 1
}

fn test_a_closed_channel_refuses_the_handoff() {
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	assert ch_mark_closed(mut ch)
	assert ch_handoff(mut ch, cx.mk_int(1)) == .closed
	assert ch.queue.len == 0
}

fn test_a_committed_receiver_leaving_takes_the_value_its_count_held() {
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	assert ch_handoff(mut ch, cx.mk_int(9)) == .handed
	// cancelled before it ran: the send has answered, so the value is its
	v := ch_recv_leave(mut ch) or { panic('the handed value was left behind') }
	assert int_of(v) == 9
	assert ch.queue.len == 0 && ch.handed == 0 && ch.recv_committed == 0 && ch.recv_waiting == 0
}

fn test_of_two_committed_receivers_leaving_exactly_one_takes_the_value() {
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	ch_recv_commit(mut ch)
	assert ch_handoff(mut ch, cx.mk_int(5)) == .handed
	a := ch_recv_leave(mut ch) or { cx.mk_int(-99) }
	b := ch_recv_leave(mut ch) or { cx.mk_int(-99) }
	// the first leaves empty-handed (the other receiver's count still covers
	// the value); the last committed receiver takes it
	assert int_of(a) == -99 && int_of(b) == 5
	assert ch.queue.len == 0 && ch.handed == 0 && ch.recv_committed == 0
}

fn test_a_leaving_receiver_with_no_handed_value_takes_nothing() {
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	tok := ch_enqueue(mut ch, cx.mk_int(3)) // a waiting sender's value: it can still retract
	assert tok > 0
	none_v := ch_recv_leave(mut ch) or { cx.mk_int(-99) }
	assert int_of(none_v) == -99, 'a leaving receiver took a value no hand-off had given it'
	assert ch.queue.len == 1 && ch.recv_committed == 0
}

fn test_any_receiver_may_take_a_handed_value_and_the_count_stays_covered() {
	// a fast-path [?receive] (it never parked) takes the handed value first;
	// the committed receiver then finds none and parks on
	mut ch := handoff_channel()
	ch_recv_commit(mut ch)
	assert ch_handoff(mut ch, cx.mk_int(4)) == .handed
	v := ch_try_dequeue(mut ch) or { panic('no value') }
	assert int_of(v) == 4
	assert ch.handed == 0 && ch.recv_committed == 1
	empty := ch_take_committed(mut ch) or { cx.mk_int(-99) }
	assert int_of(empty) == -99
	assert ch.recv_committed == 1, 'finding no value keeps the receiver committed'
	assert ch_handoff(mut ch, cx.mk_int(6)) == .handed
}
