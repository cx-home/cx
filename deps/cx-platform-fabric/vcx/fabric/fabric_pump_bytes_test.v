module fabric

import cx
import code { BusPattern, bus_str, is_err_value, render_canonical }
import store
import sync

// cx-platform-fabric#35 (the 100 x 4 MB walk of cx-platform-connector#55, box-p
// dc55b-t7 / t8: every run lost its link, the daemon logging "outbound queue
// wedged — closing"): the pump paced a subscription by a COUNT of events, and
// an unwindowed one by none (fs_pump_window journal entries a round), while the
// wedged bound is fs_out_cap_bytes octets queued. Sixteen 4 MB events filled
// the bound before the subscriber's writer had written one, and a subscriber
// reading at full speed was closed. The pump now stops at fs_pump_out_mark
// octets queued on the connection (the cursor stays before the event) and the
// connection's writer pumps it again once the queue drains to fs_pump_out_low.

const pb_event_bytes = 4 * 1024 * 1024

const pb_events = 32

fn pb_server(name string) (&FabricServer, &FsSub) {
	return pb_server_sizes(name, []int{len: pb_events, init: pb_event_bytes})
}

// pb_server_sizes — pb_server with one event a payload size, in that order
fn pb_server_sizes(name string, sizes []int) (&FabricServer, &FsSub) {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://${name}'), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	assert !is_err_value(jn), render_canonical(jn)
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	for i, size in sizes {
		payload := 'x'.repeat(size)
		pdoc := cx.parse('[m i="${i}" p="${payload}"]') or { panic(err) }
		doc := pdoc.elements[0]
		r := fabric_publish([fb, bus_str('big'), doc, cx.mk_map([cx.mk_entry('actor', bus_str('did:key:pub')),
			cx.mk_entry('authority', bus_str('fabric:publish'))])])
		assert !is_err_value(r), render_canonical(r)
	}
	srv.mounts['t'] = &FsMount{
		name:         'main'
		tenant:       't'
		journal_elem: jn
		fab_elem:     fb
		store_url:    'mem://${name}'
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		principal:   'did:key:pub'
		tenant:      't'
	}
	mut s := &FsSub{
		id:      7
		conn_id: 1
		tenant:  't'
		stream:  'big'
		pattern: BusPattern{
			kind: .all
		}
		active:  true
		cursor:  1
	}
	srv.subs[7] = s
	return srv, s
}

// pb_writer_pass — one pass of the connection's writer (fs_conn_writer) with
// no socket: its flight written, it takes the step the writer takes
// (fs_writer_step_locked) — pumps the parked again, or takes queued frames
// (here: counts them and keeps their lengths in `written`), or finds nothing
// to do. cx-platform-fabric#37: the #35 tests drained the whole queue before
// they resumed, which the writer does not do — they now run its own step.
fn pb_writer_pass(mut srv FabricServer, mut c FsConn, mut written []int) FsWriterStep {
	c.oq_mu.lock()
	c.oq_flight_bytes = 0
	step := fs_writer_step_locked(c)
	match step {
		.resume {
			parked := fs_writer_take_parked_locked(mut c)
			c.oq_mu.unlock()
			fs_pump_resume(mut srv, parked)
		}
		.take {
			held, _ := fs_writer_take_locked(mut c)
			c.oq_mu.unlock()
			for f in held {
				written << f.len
			}
		}
		.idle {
			c.oq_mu.unlock()
		}
	}

	return step
}

// pb_write_all — the writer's passes until it idles with nothing parked, at
// most `max_steps`; the frame lengths written, in order
fn pb_write_all(mut srv FabricServer, mut c FsConn, max_steps int) ([]int, int) {
	mut written := []int{}
	for k in 0 .. max_steps {
		step := pb_writer_pass(mut srv, mut c, mut written)
		if step == .idle && c.oq_parked.len == 0 {
			return written, k + 1
		}
	}
	return written, max_steps
}

fn test_a_pump_of_large_events_stops_at_the_byte_mark_and_keeps_the_connection() {
	mut srv, s := pb_server('pb-mark')
	fs_pump(mut srv, 7)
	mut c := srv.conns[1] or { panic('no connection') }
	assert c.open, '${pb_events} events of ${pb_event_bytes} octets to a subscriber whose writer has not yet written closed its connection as wedged'
	assert c.oq_bytes <= fs_pump_out_mark + pb_event_bytes + 4096, 'the pump queued ${c.oq_bytes} octets'
	assert c.oq_parked == [7], 'the stopped pump is not recorded for the writer: ${c.oq_parked}'
	delivered := c.oq.len - c.oq_at
	assert delivered > 0 && delivered < pb_events
	assert s.cursor == i64(delivered + 1), 'cursor ${s.cursor} after ${delivered} events'
}

fn test_the_writers_drain_delivers_every_large_event_once_in_order() {
	mut srv, s := pb_server('pb-drain')
	fs_pump(mut srv, 7)
	mut c := srv.conns[1] or { panic('no connection') }
	mut written := []int{}
	mut peak := c.oq_bytes
	for _ in 0 .. 8 * pb_events {
		if c.oq_bytes > peak {
			peak = c.oq_bytes
		}
		step := pb_writer_pass(mut srv, mut c, mut written)
		if step == .idle && c.oq_parked.len == 0 {
			break
		}
	}
	got := written.len
	assert c.open
	assert got == pb_events, 'delivered ${got} of ${pb_events}'
	assert s.cursor == i64(pb_events + 1)
	assert peak < fs_out_cap_bytes, 'peak queue ${peak}'
}

fn test_small_events_never_reach_the_mark() {
	// 1 KB events: a round of fs_pump_window is 256 KB, far under the mark
	assert fs_pump_window * 1100 < fs_pump_out_mark
	assert fs_pump_out_mark + 16 * 1024 * 1024 < fs_out_cap_bytes, 'a pump at the mark plus one max-frame event must stay inside the wedged bound'
}

// ── cx-platform-fabric#37: an event above the pump's room behind a queued frame ──
//
// The pump parks an event when the connection's queue is not empty and the
// event would take it past fs_pump_out_mark (16 MiB). The writer resumed the
// parked pump whenever its queue was at fs_pump_out_low (8 MiB) or under —
// BEFORE it wrote that queue — so an event over 8 MiB behind a small queued
// frame parked again on every resume, and the writer never wrote: the fabric
// umbrella's raised-bound consumer was handed 0 of 3 events (box-1, fabric
// dc71739 and d4dda63, red 3/3).

const pb_big = 17 * 1024 * 1024

fn test_a_writer_writes_its_queue_before_it_resumes_a_pump_that_would_park_again() {
	mut c := &FsConn{
		id:   1
		open: true
	}
	c.oq << []u8{len: 200}
	c.oq_sid << i64(-1)
	c.oq_bytes = 200
	c.oq_parked << 7
	c.oq_park_need = pb_big
	c.oq_mu.lock()
	step := fs_writer_step_locked(c)
	c.oq_mu.unlock()
	assert step == .take, 'a 200-octet queue ahead of a parked ${pb_big}-octet event: the writer must write it, not resume a pump that parks again (step ${step})'
	c.oq_bytes = 0
	c.oq.clear()
	c.oq_sid.clear()
	c.oq_mu.lock()
	step2 := fs_writer_step_locked(c)
	c.oq_mu.unlock()
	assert step2 == .resume, 'an empty queue resumes the parked pump whatever its frame (step ${step2})'
}

fn test_an_event_above_the_mark_between_small_ones_is_written_in_order() {
	sizes := [1024, pb_big, 1024]
	mut srv, s := pb_server_sizes('pb-big', sizes)
	fs_pump(mut srv, 7)
	mut c := srv.conns[1] or { panic('no connection') }
	written, steps := pb_write_all(mut srv, mut c, 64)
	assert c.open
	assert written.len == 3, 'the writer wrote ${written.len} of 3 frames in ${steps} steps (lengths ${written})'
	assert written[0] < 4096 && written[1] > pb_big && written[2] < 4096, 'in seq order: ${written}'
	assert s.cursor == i64(4), 'cursor ${s.cursor}'
}

fn test_events_of_every_size_up_to_a_raised_bound_are_written_in_order() {
	big := [8 * 1024 * 1024 + 1, 16 * 1024 * 1024, pb_big, 40 * 1024 * 1024]
	mut sizes := []int{}
	for b in big {
		sizes << 100
		sizes << b
	}
	sizes << 100
	mut srv, s := pb_server_sizes('pb-sizes', sizes)
	fs_pump(mut srv, 7)
	mut c := srv.conns[1] or { panic('no connection') }
	written, steps := pb_write_all(mut srv, mut c, 256)
	assert c.open
	assert written.len == sizes.len, 'the writer wrote ${written.len} of ${sizes.len} frames in ${steps} steps (lengths ${written})'
	for k, size in sizes {
		assert written[k] > size && written[k] < size + 4096, 'frame ${k}: ${written[k]} octets for a ${size}-octet payload (order ${written})'
	}
	assert s.cursor == i64(sizes.len + 1), 'cursor ${s.cursor}'
}

// ── cx-platform-fabric#37 slice E: a drain reads each large entry about once ──
//
// A pump pass read and rendered its whole window and admitted the ~4 events
// the 16 MiB mark takes; every resume read the rest again. 100 x 4 MB walked
// with ~5 GB rendered for 400 MB delivered, on the writer's thread, and the
// walk's poll timed out once in 3 (box-p d37a/walkpin run 2: CXER4934).

fn test_a_drain_of_large_events_reads_each_entry_about_once() {
	mut srv, s := pb_server('pb-reads')
	g_fs_pump_read = 0
	fs_pump(mut srv, 7)
	mut c := srv.conns[1] or { panic('no connection') }
	written, steps := pb_write_all(mut srv, mut c, 16 * pb_events)
	assert c.open
	assert written.len == pb_events, 'the writer wrote ${written.len} of ${pb_events} in ${steps} steps'
	assert s.cursor == i64(pb_events + 1), 'cursor ${s.cursor}'
	assert g_fs_pump_read <= 2 * pb_events, 'draining ${pb_events} events of ${pb_event_bytes} octets read ${g_fs_pump_read} journal entries (bound ${2 * pb_events}): each resume re-read the window'
}

