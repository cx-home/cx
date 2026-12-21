@[has_globals]
module cxnet

import sync
import transport.picoev

// sse_vsink — VIRTUAL SSE DESCRIPTORS (cx-platform-xap#20).
//
// The application host's /events feed (`[$xap:serve]`, xap.md §24) keeps its
// subscribers as picoev fds and writes each frame with write_all_fd: a
// subscriber IS a socket. Over TLS a subscriber is not a socket the host may
// write — a TLS-h1 feed is a frame queue its connection thread drains, an h2
// feed is a stream on a multiplexed connection — so the TLS listeners refused the
// feed (an "sse promotion unsupported" refusal).
//
// A virtual descriptor is an int at or above sse_vsink_base that names such a
// sink. The listener registers its sink and hands the host the id where it would
// hand an fd; write_all_fd / send_all route an id to the sink (enqueue only —
// a publisher never blocks on a connection's I/O, the pend cap drops a slow
// feed, as the topic registries do); when the feed ends the listener drops the id
// and notifies the SSE close hooks with it, exactly as picoev notifies them
// with a closing fd, so the host's subscriber set forgets it. Ids are never
// reused, so a late write to a dropped id finds nothing — never another feed.

pub const sse_vsink_base = 1 << 30

@[heap]
struct SseVSink {
mut:
	tls &TlsSseSink  = unsafe { nil }
	h2c &H2ServeConn = unsafe { nil }
	sid u32
}

__global (
	cx_sse_vsink_lock &sync.Mutex
	cx_sse_vsinks     map[int]&SseVSink
	cx_sse_vsink_next int
)

fn sse_vsink_init_globals() {
	cx_sse_vsink_lock = sync.new_mutex()
	cx_sse_vsinks = map[int]&SseVSink{}
	cx_sse_vsink_next = sse_vsink_base
}

// sse_vsink_register names `s` by a fresh virtual descriptor.
fn sse_vsink_register(s &SseVSink) int {
	cx_sse_vsink_lock.lock()
	id := cx_sse_vsink_next
	cx_sse_vsink_next++
	cx_sse_vsinks[id] = s
	cx_sse_vsink_lock.unlock()
	return id
}

// sse_vsink_drop forgets `id` and runs the SSE close hooks for it (the host's
// subscriber set drops it). Idempotent.
fn sse_vsink_drop(id int) {
	cx_sse_vsink_lock.lock()
	had := id in cx_sse_vsinks
	cx_sse_vsinks.delete(id)
	cx_sse_vsink_lock.unlock()
	if had {
		picoev.cx_notify_sse_close(id)
	}
}

// sse_vsink_send enqueues `data` on the sink `id` names; false when the id
// names nothing, the feed is closed, or it is over the pend cap (the slow
// consumer's feed is dropped, its siblings keep flowing).
fn sse_vsink_send(id int, data string) bool {
	cx_sse_vsink_lock.lock()
	s := cx_sse_vsinks[id] or {
		cx_sse_vsink_lock.unlock()
		return false
	}
	cx_sse_vsink_lock.unlock()
	if data.len == 0 {
		// nothing to carry (a Last-Event-ID resume's empty ack,
		// cx-platform-xap#20): the feed stays as it is
		return true
	}
	if s.tls != unsafe { nil } {
		mut sink := unsafe { &TlsSseSink(s.tls) }
		sink.mu.lock()
		if sink.closed || sink.bytes + data.len > h2s_stream_pend_cap {
			sink.closed = true
			sink.mu.unlock()
			return false
		}
		sink.q << data.bytes()
		sink.bytes += data.len
		sink.mu.unlock()
		return true
	}
	if s.h2c != unsafe { nil } {
		mut c := unsafe { &H2ServeConn(s.h2c) }
		return c.enqueue_data(s.sid, data.bytes(), false)
	}
	return false
}

// is_sse_vsink — `fd` is a virtual descriptor, not a socket.
@[inline]
pub fn is_sse_vsink(fd int) bool {
	return fd >= sse_vsink_base
}
