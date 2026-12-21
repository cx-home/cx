module picoev

import net
import os
import transport.pico_http_parser
import time

// maximum size of the event queue.
pub const max_queue = 4096

// event for incoming data ready to be read on a socket.
pub const picoev_read = 1

// event for socket ready for writing.
pub const picoev_write = 2

// event indicating a timeout has occurred.
pub const picoev_timeout = 4

// flag for adding a file descriptor to the event loop.
pub const picoev_add = 0x40000000

// flag for removing a file descriptor from the event loop.
pub const picoev_del = 0x20000000

// event read/write.
pub const picoev_readwrite = 3

// Target is a data representation of everything that needs to be associated with a single file descriptor (connection).
pub struct Target {
pub mut:
	fd      int // file descriptor
	loop_id int = -1
	events  u32
	cb      fn (int, int, voidptr) = unsafe { nil }
	// used internally by the kqueue implementation
	backend int
	// cx patch (cx-private#1869): the connection is counted in its member's
	// live connections (inbox mode); delete uncounts it
	cx_live bool
	// cx patch (cx-platform-net#29): a TLS connection counted as fresh — in its
	// handshake or past it but not yet answered once, or answered for the last
	// time (Connection: close) and not yet gone (CxAcceptGroup.shaking); its
	// first answer on a connection kept open, or delete, uncounts it
	cx_shaking bool
}

// Config configures the Picoev instance with server settings and callbacks.
pub struct Config {
pub:
	port         int = 8080
	cb           fn (voidptr, pico_http_parser.Request, mut pico_http_parser.Response)         = unsafe { nil }
	err_cb       fn (voidptr, pico_http_parser.Request, mut pico_http_parser.Response, IError) = default_error_callback
	raw_cb       fn (mut Picoev, int, int) = unsafe { nil }
	user_data    voidptr                   = unsafe { nil }
	timeout_secs int                       = 8
	max_headers  int                       = 100
	max_read     int                       = 4096
	// max_body bounds one request BODY (Content-Length) above max_read: the
	// per-fd buffer grows to hold a body up to it, and a body over it is
	// answered through err_cb with RequestBodyTooLargeError before any of it
	// is read, then the connection closes (cx-private#1734). 0 keeps the
	// max_read bound for the whole request.
	max_body  int
	max_write int            = 8192
	family    net.AddrFamily = .ip6
	host      string
	// tls: the cx layer's TLS server context — set, every accepted connection
	// is TLS terminated on the reactor (cx_shared_listener.v, CX_TLS_REACTOR)
	tls voidptr
}

// Core structure for managing the event loop and connections.
// Contains event loop, file descriptor table, timeouts, buffers, and configuration.
@[heap]
// FdTable is a Picoev's per-fd state, allocated with C.calloc (outside the
// collector, its zero pages resident only once touched) — cx-private#1897.
// Every field is plain memory: a Target is C.calloc'd too (an fd, ints and a
// fn pointer), request and response buffers are C.malloc'd.
struct FdTable {
mut:
	// One Target per fd, allocated when the fd is first added (target_of); nil
	// until then (cx-private#1880).
	file_descriptors [max_fds]&Target
	// One request buffer per LIVE connection, allocated on the fd's first read
	// and freed with the socket: an up-front `max_fds * max_read` block was
	// 64 MiB of resident memory per reactor at a 64 KiB request bound (#1394,
	// measured against the #57 RSS ceiling), and the bound has to be 64 KiB
	// because a SAML response form POST is 6–20 KB and the old 4096 answered
	// it with nothing.
	bufs [max_fds]&u8
	idx  [max_fds]int
	// caps is each live buffer's capacity: max_read until a request whose
	// Content-Length needs more grows it (bounded by max_body, #1734); the
	// grown block is released with the socket like any other.
	caps [max_fds]int
	// outs is each live connection's response buffer (max_write bytes),
	// allocated with its request buffer's lifetime: one `max_fds * max_write`
	// block was 512 MiB of address space per reactor at max_fds 65536
	// (cx-private#1880).
	outs [max_fds]&u8
}

// new_fd_table allocates a zeroed FdTable outside the collector's heap.
fn new_fd_table() &FdTable {
	t := unsafe { &FdTable(C.calloc(1, sizeof(FdTable))) }
	if isnil(t) {
		panic('picoev: cannot allocate the per-fd tables')
	}
	return t
}

pub struct Picoev {
	cb             fn (voidptr, pico_http_parser.Request, mut pico_http_parser.Response)         = unsafe { nil }
	error_callback fn (voidptr, pico_http_parser.Request, mut pico_http_parser.Response, IError) = default_error_callback
	raw_callback   fn (mut Picoev, int, int) = unsafe { nil }

	timeout_secs int
	max_headers  int = 100
	max_read     int = 4096
	max_body     int
	max_write    int = 8192
mut:
	loop &LoopType = unsafe { nil }
	// t holds the per-fd tables (FdTable) OUTSIDE the collector's heap: as
	// fixed arrays inside this struct they were ~2.25 MiB of pointers and ints
	// the collector scanned conservatively on every cycle once max_fds went to
	// 65536 (cx-private#1880) — +7.5 % instructions on a webhook door's
	// requests (cx-private#1897). Nothing in it points into the GC heap.
	t                &FdTable = unsafe { nil }
	timeouts         map[int]i64
	num_loops        int

	date string
	tls  voidptr // Config.tls
	// cx patch (cx-platform-net#25): the accept-token group this reactor is a
	// member of (nil: it watches the listening descriptor on its own)
	accept_group  &CxAcceptGroup = unsafe { nil }
	accept_member int
	// cx patch (cx-platform-net#26): this reactor is the listening
	// descriptor's only watcher, so one wake-up accepts the whole backlog
	accept_alone bool
pub mut:
	// cx patch (cx-platform-net#29, lever 9): reactor-inline dispatch with the
	// stuck-reactor handoff (cx_shared_listener.v). cx_run is the loop's owner
	// word: 0 while its owner runs the loop, the monotonic time (ns, > 1) the
	// owner began a request inline, 1 once the cx layer handed the loop to a
	// spare thread; cx_slot is the cx layer's inline slot (-1: requests go to
	// the dispatch pool)
	cx_run  u64
	cx_slot int = -1
pub:
	user_data voidptr = unsafe { nil }
}

// init fills the `file_descriptors` array.
pub fn (mut pv Picoev) init() {
	pv.num_loops = 0
}

// target_of answers the fd's Target, allocating it on the fd's first use
// (cx-private#1880). The caller has checked 0 <= fd < max_fds.
@[direct_array_access; inline]
fn (mut pv Picoev) target_of(fd int) &Target {
	if isnil(pv.t.file_descriptors[fd]) {
		// C.calloc'd, outside the collector like the table (a Target holds no
		// GC pointer); loop_id is Target's -1 default.
		mut t := unsafe { &Target(C.calloc(1, sizeof(Target))) }
		t.loop_id = -1
		pv.t.file_descriptors[fd] = t
	}
	return pv.t.file_descriptors[fd]
}

// add a file descriptor to the event loop.
@[direct_array_access]
pub fn (mut pv Picoev) add(fd int, events int, timeout int, callback voidptr) int {
	if pv == unsafe { nil } || fd < 0 || fd >= max_fds {
		return -1 // Invalid arguments
	}
	mut target := pv.target_of(fd)
	target.fd = fd
	target.cb = callback
	target.loop_id = pv.loop.id
	target.events = 0
	if pv.update_events(fd, events | picoev_add) != 0 {
		if pv.delete(fd) != 0 {
			elog('Error during del')
		}
		return -1
	}
	pv.set_timeout(fd, timeout)
	return 0
}

// remove a file descriptor from the event loop.
@[direct_array_access]
pub fn (mut pv Picoev) delete(fd int) int {
	if fd < 0 || fd >= max_fds {
		return -1 // Invalid fd
	}
	if isnil(pv.t.file_descriptors[fd]) {
		return -1 // never added
	}
	mut target := pv.t.file_descriptors[fd]
	trace_fd('remove ${fd}')
	if target.cx_shaking {
		// cx patch (cx-platform-net#29): it went in its handshake
		target.cx_shaking = false
		if !isnil(pv.accept_group) {
			pv.accept_group.shake_done(pv.accept_member)
		}
	}
	if target.cx_live {
		// cx patch (cx-private#1869): the member no longer holds this connection
		target.cx_live = false
		if !isnil(pv.accept_group) {
			pv.accept_group.live_drop(pv.accept_member)
		}
	}
	if pv.update_events(fd, picoev_del) != 0 {
		elog('Error during update_events. event: `picoev.picoev_del`')
		return -1
	}
	pv.set_timeout(fd, 0)
	target.loop_id = -1
	target.fd = 0
	target.cb = unsafe { nil } // Clear callback to prevent accidental invocations
	return 0
}

fn (mut pv Picoev) loop_once(max_wait_in_sec int) int {
	pv.loop.now = get_time()
	if !isnil(pv.accept_group) {
		pv.accept_group.set_idle(pv.accept_member, true)
	}
	polled := pv.poll_once(max_wait_in_sec)
	if polled == cx_handed_off {
		// cx patch (cx-platform-net#29): the loop went to a spare thread while
		// this one ran a request; it is that thread's now
		return cx_handed_off
	}
	if !isnil(pv.accept_group) {
		pv.accept_group.set_idle(pv.accept_member, false)
	}
	if polled != 0 {
		$if !windows {
			if C.errno == net.error_eintr {
				// Signal-driven wakeups are transient. The caller should keep serving,
				// instead of spinning on a logged "error" until the signal source stops.
				return 0
			}
		}
		elog('Error during poll_once')
		return -1
	}
	if max_wait_in_sec == 0 {
		// If no waiting, skip timeout handling for potential performance optimization
		return 0
	}
	// Update loop start time again if waiting occurred
	pv.loop.now = get_time()
	pv.handle_timeout()
	return 0
}

// set_timeout sets the timeout in seconds for a file descriptor. If a timeout occurs
// the file descriptors target callback is called with a timeout event.
@[direct_array_access; inline]
fn (mut pv Picoev) set_timeout(fd int, secs int) {
	assert fd < max_fds
	if secs == 0 {
		pv.timeouts.delete(fd)
	} else {
		pv.timeouts[fd] = pv.loop.now + secs
	}
}

// handle_timeout loops over all file descriptors and removes them from the loop
// if they are timed out. Also the file descriptors target callback is called with a
// timeout event.
@[direct_array_access; inline]
fn (mut pv Picoev) handle_timeout() {
	mut to_remove := []int{}
	for fd, timeout in pv.timeouts {
		// cx patch (§24): held-open SSE fds are exempt from the idle timeout —
		// they live across many pushes and are closed by the cx SSE layer.
		if timeout <= pv.loop.now && !cx_is_held(fd) {
			to_remove << fd
		}
	}
	for fd in to_remove {
		target := pv.t.file_descriptors[fd]
		// Drop the timeout entry first.
		pv.timeouts.delete(fd)
		if isnil(target) {
			continue
		}
		// A timed-out fd whose target was already torn down by delete() (loop_id
		// reset to -1, cb cleared to nil) can still leave a residual timeouts entry
		// in a high connection-churn window (Connection: close teardown). Mirror
		// poll_once's stale-target guard instead of asserting: the cb is nil and the
		// slot is no longer ours, so invoking it would crash. (Was
		// `assert target.loop_id == pv.loop.id`, which aborted the reactor.)
		if target.loop_id != pv.loop.id {
			continue
		}
		unsafe { target.cb(fd, picoev_timeout, &pv) }
	}
}

// accept_callback accepts a new connection from `listen_fd` and adds it to the event loop.
fn accept_callback(listen_fd int, _events int, cb_arg voidptr) {
	mut pv := unsafe { &Picoev(cb_arg) }
	if !isnil(pv.accept_group) && pv.accept_group.inbox {
		// cx patch (cx-platform-net#25): the acceptor drains the backlog and
		// hands each connection to a member through that member's inbox
		pv.accept_group.accept_into_inboxes(mut pv, listen_fd)
		return
	}
	if isnil(pv.accept_group) && pv.accept_alone {
		pv.accept_backlog(listen_fd)
		return
	}
	accepted_fd := accept(listen_fd)
	if !isnil(pv.accept_group) {
		// cx patch (cx-platform-net#25): the holder passes the accept token on
		pv.accept_group.after_accept(pv.accept_member, accepted_fd != -1)
	}
	if accepted_fd == -1 {
		if fatal_socket_error(accepted_fd) == false {
			cx_note_accept_empty()
			return
		}
		elog('Error during accept')
		return
	}
	if accepted_fd >= max_fds {
		// should never happen
		elog('Error during accept, accepted_fd >= max_fd')
		close_socket(accepted_fd)
		return
	}
	pv.adopt_accepted(accepted_fd, listen_fd)
}

// adopt_accepted makes a freshly accepted descriptor one of this reactor's
// connections: socket options, the recycle guards, the TLS attach, the loop.
// It runs on the reactor that serves the connection (cx-platform-net#25: in
// inbox mode the acceptor hands accepted descriptors to other reactors).
fn (mut pv Picoev) adopt_accepted(accepted_fd int, listen_fd int) {
	trace_fd('accept ${accepted_fd}')
	// cx patch (cx-private#1869): in inbox mode the acceptor counted this
	// connection as this member's when it picked it (pick_locked)
	counted := !isnil(pv.accept_group) && pv.accept_group.inbox
	// cx patch (cx-platform-net#29): and as still in its handshake when TLS
	shaking := !isnil(pv.tls)
	setup_sock(accepted_fd) or {
		elog('setup_sock failed, fd: ${accepted_fd}, listen_fd: ${listen_fd}, err: ${err.code()}')
		pv.error_callback(pv.user_data, pico_http_parser.Request{}, mut
			&pico_http_parser.Response{}, err)
		close_socket(accepted_fd) // Close fd on failure
		if counted {
			pv.accept_group.live_drop(pv.accept_member)
			if shaking {
				pv.accept_group.shake_done(pv.accept_member)
			}
		}
		return
	}
	// cx patch (#873): defensive recycle guard — whatever closed this fd
	// number last, no SSE registry may still hold it when a fresh
	// connection takes the number. No-op when nothing holds it.
	cx_notify_sse_close(accepted_fd)
	cx_release_fd(accepted_fd)
	if !isnil(pv.tls) && !pv.tls_attach_accepted(accepted_fd) {
		close_socket(accepted_fd)
		if counted {
			pv.accept_group.live_drop(pv.accept_member)
			if shaking {
				pv.accept_group.shake_done(pv.accept_member)
			}
		}
		return
	}
	if pv.add(accepted_fd, picoev_read, pv.timeout_secs, raw_callback) != 0 {
		if counted {
			pv.accept_group.live_drop(pv.accept_member)
			if shaking {
				pv.accept_group.shake_done(pv.accept_member)
			}
		}
		return
	}
	if counted {
		mut t := pv.target_of(accepted_fd)
		t.cx_live = true
		t.cx_shaking = shaking
	}
}

// shake_done: `fd`'s first request is answered — the TLS connection counts as
// one its member holds (cx-platform-net#29, CxAcceptGroup.held_of). Until then
// it is work its member is doing now (the handshake, then the request a client
// asks as soon as its handshake is done), which the idle signal sees.
@[inline]
fn (mut pv Picoev) shake_done(fd int) {
	if isnil(pv.t.file_descriptors[fd]) {
		return
	}
	mut t := pv.t.file_descriptors[fd]
	if t.cx_shaking {
		t.cx_shaking = false
		if !isnil(pv.accept_group) {
			pv.accept_group.shake_done(pv.accept_member)
		}
	}
}

// close_conn closes the socket `fd` and removes it from the loop.
@[inline]
pub fn (mut pv Picoev) close_conn(fd int) {
	// cx patch (#275): a dispatch job in flight on an executor DEFERS the socket
	// close — deregister the fd from the loop (no further events) but keep the
	// fd number allocated so the executor's late response write cannot land on
	// a recycled fd. The executor performs the final close (cx_close_socket_fd)
	// when the job completes; it also owns clearing the held mark.
	if cx_dispatch_defer_close != unsafe { nil } && cx_dispatch_defer_close(fd) {
		if pv.delete(fd) != 0 {
			elog('Error during del (deferred close)')
		}
		return
	}
	// cx patch (§24/#873): notify EVERY registered SSE registry to drop the fd
	// (under their push locks) BEFORE the socket closes, so a concurrent push
	// from another reactor can't write to a reused fd. Unconditional, not
	// held-gated: the held mark and the subscriber sets are updated by
	// different actors, and a subscribed-but-unmarked window would leak.
	cx_notify_sse_close(fd)
	if cx_is_held(fd) {
		cx_release_fd(fd)
	}
	if pv.delete(fd) != 0 {
		elog('Error during del')
	}
	close_socket(fd)
	pv.release_request_buffer(fd)
}

// request_buffer_of answers the fd's request buffer, allocating it on the
// connection's first read. It holds bytes, never pointers, so it lives outside
// the collector and is freed explicitly by release_request_buffer when the
// socket closes (a deferred close keeps it until the fd number is reused —
// listener_callback copies the request strings out before dispatch).
//
// It starts at req_buf_initial (or max_read when that is smaller) and doubles
// up to max_read as a request head needs it (grow_head_room): a full max_read
// block per connection was the larger part of a held connection's memory —
// 64 KiB malloc'd for a JSON request of under 1 KiB, ~16 KiB of it resident
// (one page), times 10,000 connections (cx-platform-net#17).
@[direct_array_access]
fn (mut pv Picoev) request_buffer_of(fd int) &u8 {
	if isnil(pv.t.bufs[fd]) {
		first := if pv.max_read < req_buf_initial { pv.max_read } else { req_buf_initial }
		pv.t.bufs[fd] = unsafe { &u8(C.malloc(first + 1)) }
		pv.t.caps[fd] = first
	}
	return pv.t.bufs[fd]
}

// req_buf_initial — a connection's first request-buffer size (see request_buffer_of).
const req_buf_initial = 4096

// grow_head_room doubles a full buffer, up to max_read, before the next read:
// false when it is already max_read (the request is too long) or the
// allocation failed. Only while no parsed view points into the buffer (the
// head is not parsed yet), or the caller parses again over the moved block.
@[direct_array_access]
fn (mut pv Picoev) grow_head_room(fd int) bool {
	if pv.t.caps[fd] >= pv.max_read {
		return false
	}
	mut want := pv.t.caps[fd] * 2
	if want > pv.max_read {
		want = pv.max_read
	}
	return !isnil(pv.grow_request_buffer(fd, want))
}

// grow_request_buffer widens the fd's buffer to hold `need` bytes — the
// request head plus the whole Content-Length body — keeping what was read so
// far. It is called only once the head has parsed and the body is known to be
// within max_body, so the growth is bounded by the service's own body cap and
// never by what a peer merely claims (#1734).
@[direct_array_access]
fn (mut pv Picoev) grow_request_buffer(fd int, need int) &u8 {
	if need <= pv.t.caps[fd] {
		return pv.t.bufs[fd]
	}
	grown := unsafe { &u8(C.realloc(pv.t.bufs[fd], need + 1)) }
	if isnil(grown) {
		return unsafe { nil }
	}
	pv.t.bufs[fd] = grown
	pv.t.caps[fd] = need
	return grown
}

// response_buffer_of answers the fd's response buffer (max_write bytes),
// allocated on the connection's first request and released with its request
// buffer (cx-private#1880; it was the fd's slice of one max_fds * max_write
// block). Bytes only, outside the collector.
@[direct_array_access]
fn (mut pv Picoev) response_buffer_of(fd int) &u8 {
	if isnil(pv.t.outs[fd]) {
		pv.t.outs[fd] = unsafe { &u8(C.malloc(pv.max_write + 1)) }
	}
	return pv.t.outs[fd]
}

@[direct_array_access]
fn (mut pv Picoev) release_request_buffer(fd int) {
	if fd < 0 || fd >= max_fds {
		return
	}
	if !isnil(pv.t.bufs[fd]) {
		unsafe { C.free(pv.t.bufs[fd]) }
		pv.t.bufs[fd] = unsafe { nil }
	}
	if !isnil(pv.t.outs[fd]) {
		unsafe { C.free(pv.t.outs[fd]) }
		pv.t.outs[fd] = unsafe { nil }
	}
	pv.t.idx[fd] = 0
	pv.t.caps[fd] = 0
}

// RequestFraming is how a request's body is delimited (RFC 9112 §6.3): by a
// Content-Length, by the chunked transfer coding, or not at all. `err` names a
// framing the server refuses (answered 400 by err_cb, then the connection
// closes — the unread bytes are never parsed as a next request).
struct RequestFraming {
	content_length int
	chunked        bool
	err            string
}

// transfer_codings_known are the transfer codings RFC 9112 §7 registers that
// may precede the final `chunked` (the body is handed over still coded, as
// llhttp does). Any other name — `pigeons`, `chunkedchunked` — is refused.
const transfer_codings_known = ['chunked', 'gzip', 'x-gzip', 'deflate', 'compress', 'x-compress']

// request_framing reads the request's framing headers strictly
// (cx-platform-net#16, the request-smuggling shapes of RFC 9112 §6.1/§6.3):
// - every Content-Length is 1*DIGIT (an empty or signed value is refused) and
//   all of them agree;
// - Transfer-Encoding is the comma-joined list of EVERY such header line (two
//   lines `deflate` + `chunked` are `deflate, chunked`, whose body is chunked);
//   an empty list or member, an unknown coding, `chunked` twice or not last is
//   refused — a request has no other way to end its body;
// - Transfer-Encoding beside Content-Length is refused (§6.1: the server MUST
//   reject or let TE win; a proxy that let CL win is the CL.TE smuggling).
@[direct_array_access]
fn request_framing(req pico_http_parser.Request) RequestFraming {
	mut cl := -1
	mut cl_seen := false
	mut te_seen := false
	mut codings := []string{}
	for i in 0 .. req.num_headers {
		h := req.headers[i]
		if h.name.len == 14 && h.name.to_lower() == 'content-length' {
			v := h.value.trim(' \t')
			if v.len == 0 || v.len > 18 {
				return RequestFraming{
					err: 'RequestInvalidError: Content-Length is not a length'
				}
			}
			for c in v {
				if !c.is_digit() {
					return RequestFraming{
						err: 'RequestInvalidError: Content-Length is not a length'
					}
				}
			}
			n := v.i64()
			if n > i64(max_int) {
				return RequestFraming{
					err: 'RequestInvalidError: Content-Length is not a length'
				}
			}
			if cl_seen && int(n) != cl {
				return RequestFraming{
					err: 'RequestInvalidError: conflicting Content-Length'
				}
			}
			cl_seen = true
			cl = int(n)
		} else if h.name.len == 17 && h.name.to_lower() == 'transfer-encoding' {
			te_seen = true
			for part in h.value.to_lower().split(',') {
				codings << part.trim(' \t')
			}
		}
	}
	if te_seen {
		if cl_seen {
			return RequestFraming{
				err: 'RequestInvalidError: Transfer-Encoding beside Content-Length'
			}
		}
		for i, c in codings {
			if c == '' {
				return RequestFraming{
					err: 'RequestInvalidError: an empty transfer coding'
				}
			}
			// a coding's parameters (`gzip;q=…` is not one, but `x;a=b` is the
			// grammar) do not make an unknown name known
			name := c.all_before(';').trim(' \t')
			if name !in transfer_codings_known {
				return RequestFraming{
					err: 'RequestInvalidError: transfer coding "${name}" is not implemented'
				}
			}
			if name == 'chunked' && i != codings.len - 1 {
				return RequestFraming{
					err: 'RequestInvalidError: chunked is not the final transfer coding'
				}
			}
		}
		if codings.len == 0 || codings[codings.len - 1] != 'chunked' {
			return RequestFraming{
				err: 'RequestInvalidError: chunked is not the final transfer coding'
			}
		}
		return RequestFraming{
			chunked: true
		}
	}
	return RequestFraming{
		content_length: if cl > 0 { cl } else { 0 }
	}
}

// request_asks_close: the request ends its connection — `Connection: close`,
// or HTTP/1.0 without `Connection: keep-alive` (RFC 9112 §9.3, §9.6). The bytes
// after such a request are not read as another one.
fn request_asks_close(req pico_http_parser.Request) bool {
	mut keep := false
	for i in 0 .. req.num_headers {
		h := req.headers[i]
		if h.name.len == 10 && h.name.to_lower() == 'connection' {
			for tok in h.value.split(',') {
				t := tok.trim_space().to_lower()
				if t == 'close' {
					return true
				}
				if t == 'keep-alive' {
					keep = true
				}
			}
		}
	}
	return req.minor_version == 0 && !keep
}

// raw_callback handles raw events (read, write, timeout) for a file descriptor.
@[direct_array_access]
fn raw_callback(fd int, events int, context voidptr) {
	mut pv := unsafe { &Picoev(context) }
	// By default the per-fd read buffer is reset once this callback returns. But
	// when a request is only partially read (headers or body still in flight on a
	// later TCP segment), we must PRESERVE the accumulated bytes so the next read
	// event resumes the same request rather than re-parsing a fragment. The read
	// path sets `keep_buffer` before its EAGAIN return in that case.
	mut keep_buffer := false
	defer {
		if !keep_buffer {
			pv.t.idx[fd] = 0
		}
	}
	if events & picoev_timeout != 0 {
		trace_fd('timeout ${fd}')
		if !isnil(pv.raw_callback) {
			pv.raw_callback(mut pv, fd, events)
			return
		}
		pv.close_conn(fd)
		return
	}
	if cx_fd_tls_state(fd) == 1 {
		// a TLS connection still handshaking: the event is the handshake's;
		// once it completes the read path runs (the request may follow it)
		pv.set_timeout(fd, pv.timeout_secs)
		mut step_t0 := u64(0)
		if !isnil(pv.accept_group) {
			// cx patch (cx-platform-net#25): never hold the accept token
			// through a handshake step's private-key operation, and time the
			// step (the inbox sizes its batches from what a step costs)
			pv.accept_group.before_long(pv.accept_member)
			step_t0 = time.sys_mono_now()
		}
		stepped := pv.tls_step_handshake(fd)
		if step_t0 != 0 {
			pv.accept_group.note_step(time.sys_mono_now() - step_t0)
		}
		if !stepped {
			return
		}
	}
	if events & picoev_read != 0 || (cx_fd_tls_state(fd) == 2 && events & picoev_write != 0) {
		pv.set_timeout(fd, pv.timeout_secs)
		if !isnil(pv.raw_callback) {
			pv.raw_callback(mut pv, fd, events)
			return
		}
		mut request_buffer := pv.request_buffer_of(fd)
		// cx-platform-net#23: one read can carry more than one request (HTTP/1.1
		// pipelining, RFC 9112 §9.3.2). Each round parses one request from the
		// buffer and hands it to the callback; the bytes after it move to the
		// front and the next round parses them before reading again (the old
		// path reset the buffer after the callback, and a request that came in
		// the same read as the one before it was never answered). Bounded per
		// event so one connection cannot hold the loop.
		mut buffered := false
		for round := 0; round < 64; round++ {
			mut req := pico_http_parser.Request{}
			// Response init
			mut response_buffer := pv.response_buffer_of(fd)
			mut res := pico_http_parser.Response{
				fd:        fd
				buf_start: response_buffer
				buf:       response_buffer
				date:      pv.date.str
			}
			// Request parsing loop. picohttpparser's `pret` only covers the request
			// line + headers — NOT the body. So once the headers parse (`pret > 0`)
			// we must keep reading until the full Content-Length body is buffered
			// before invoking the callback; otherwise a body that lands in a later
			// TCP segment is seen as empty (the intermittent empty-POST-body bug).
			mut header_len := -1
			mut content_length := 0
			mut chunked := false
			mut chunked_end := 0
			for {
				if header_len < 0 && pv.t.idx[fd] >= pv.t.caps[fd] {
					// the head outgrew the buffer: double it (up to max_read) first
					if !pv.grow_head_room(fd) {
						pv.error_callback(pv.user_data, req, mut &res, error('RequestIsTooLongError'))
						return
					}
					request_buffer = pv.t.bufs[fd]
				}
				if buffered {
					// cx-platform-net#23: a pipelined request already in the
					// buffer is parsed before the socket is read again — its
					// bytes came in the read before, and no further read event
					// may ever come
					buffered = false
					mut s0 := unsafe { tos(request_buffer, pv.t.idx[fd]) }
					pret0 := req.parse_request(s0) or {
						pv.error_callback(pv.user_data, req, mut &res, err)
						pv.close_conn(fd)
						return
					}
					if pret0 > 0 {
						header_len = pret0
						framing0 := request_framing(req)
						if framing0.err != '' {
							pv.error_callback(pv.user_data, req, mut &res, error(framing0.err))
							pv.close_conn(fd)
							return
						}
						content_length = framing0.content_length
						chunked = framing0.chunked
						if pv.max_body > 0 && content_length > pv.max_body {
							pv.error_callback(pv.user_data, req, mut &res,
								error('RequestBodyTooLargeError'))
							pv.close_conn(fd)
							return
						}
						if !chunked && content_length <= pv.t.idx[fd] - header_len {
							req.body = unsafe {
								(&request_buffer[header_len]).vstring_literal_with_len(content_length)
							}
							break
						}
						if chunked {
							st0, decoded0, end0 := decode_chunked_body(request_buffer,
								header_len, pv.t.idx[fd], pv.max_body)
							if st0 == 1 {
								req.body = decoded0
								chunked_end = end0
								break
							}
						}
					}
					// the buffered bytes are not a whole request: read the rest
					req = pico_http_parser.Request{}
					header_len = -1
					content_length = 0
					chunked = false
				}
				// get data from the socket (decrypted on a TLS connection)
				r := pv.conn_read(fd, request_buffer, pv.t.caps[fd], pv.t.idx[fd])
				if r == 0 {
					// connection closed by peer
					pv.close_conn(fd)
					return
				} else if r == -1 {
					if fatal_socket_error(fd) == false {
						// EAGAIN/EWOULDBLOCK: no more data available right now. Keep the
						// bytes read so far (partial headers, or a body still arriving in a
						// later segment) and resume on the next read event.
						keep_buffer = true
						return
					}
					elog('Error during req_read')
					// fatal error
					pv.close_conn(fd)
					return
				}
				pv.t.idx[fd] += r
				if header_len < 0 {
					// Headers not yet complete — try to parse them.
					mut s := unsafe { tos(request_buffer, pv.t.idx[fd]) }
					pret := req.parse_request(s) or {
						// Parse error: answered (400 by the listener's err_cb), then the
						// connection closes — the bytes after a malformed head have no
						// trustworthy start (cx-platform-net#16)
						pv.error_callback(pv.user_data, req, mut &res, err)
						pv.close_conn(fd)
						return
					}
					if pret > 0 {
						header_len = pret
						framing := request_framing(req)
						if framing.err != '' {
							pv.error_callback(pv.user_data, req, mut &res, error(framing.err))
							pv.close_conn(fd)
							return
						}
						content_length = framing.content_length
						chunked = framing.chunked
						// #1734: a body over the listener's cap is answered (413, by
						// err_cb) BEFORE any of it is read, and the connection closes —
						// the unread body would otherwise be parsed as the next request.
						if pv.max_body > 0 && content_length > pv.max_body {
							pv.error_callback(pv.user_data, req, mut &res,
								error('RequestBodyTooLargeError'))
							pv.close_conn(fd)
							return
						}
						// A body within the cap that the buffer cannot hold widens the
						// buffer to exactly head + body. realloc may MOVE the block, and
						// the parsed head is views into it, so the head is parsed again
						// over the moved bytes.
						if pv.max_body > 0 && header_len + content_length > pv.t.caps[fd] {
							grown := pv.grow_request_buffer(fd, header_len + content_length)
							if isnil(grown) {
								pv.error_callback(pv.user_data, req, mut &res,
									error('RequestBodyTooLargeError'))
								pv.close_conn(fd)
								return
							}
							request_buffer = grown
							req = pico_http_parser.Request{}
							mut s2 := unsafe { tos(request_buffer, pv.t.idx[fd]) }
							req.parse_request(s2) or {
								pv.error_callback(pv.user_data, req, mut &res, err)
								return
							}
						}
					} else {
						assert pret == -2
						// request headers incomplete, continue the loop
						if pv.t.idx[fd] >= pv.max_read {
							pv.error_callback(pv.user_data, req, mut &res,
								error('RequestIsTooLongError'))
							return
						}
						continue
					}
				}
				// cx-platform-net#2: a `Transfer-Encoding: chunked` body carries no
				// Content-Length. It is DECODED here and bounded by the same cap
				// (code.md §10.3.1: the cap is on the body, whatever its framing):
				// the decoded body over max_body is a 413 before the handler runs, a
				// malformed chunk a 400, and an incomplete one keeps reading — the
				// buffer growing up to head + cap + one read of framing slack.
				if chunked {
					st, decoded, dend := decode_chunked_body(request_buffer, header_len, pv.t.idx[fd],
						pv.max_body)
					if st == 1 {
						req.body = decoded
						chunked_end = dend
						break
					}
					if st == -1 {
						pv.error_callback(pv.user_data, req, mut &res,
							error('RequestChunkedMalformedError'))
						pv.close_conn(fd)
						return
					}
					if st == -2 {
						pv.error_callback(pv.user_data, req, mut &res,
							error('RequestBodyTooLargeError'))
						pv.close_conn(fd)
						return
					}
					if pv.t.idx[fd] >= pv.t.caps[fd] {
						cap_body := if pv.max_body > 0 { pv.max_body } else { 1 << 30 }
						limit := header_len + cap_body + pv.max_read
						if pv.t.caps[fd] >= limit {
							pv.error_callback(pv.user_data, req, mut &res,
								error('RequestBodyTooLargeError'))
							pv.close_conn(fd)
							return
						}
						mut want := pv.t.caps[fd] * 2
						if want > limit {
							want = limit
						}
						grown := pv.grow_request_buffer(fd, want)
						if isnil(grown) {
							pv.error_callback(pv.user_data, req, mut &res,
								error('RequestBodyTooLargeError'))
							pv.close_conn(fd)
							return
						}
						request_buffer = grown
						req = pico_http_parser.Request{}
						mut s3 := unsafe { tos(request_buffer, pv.t.idx[fd]) }
						req.parse_request(s3) or {
							pv.error_callback(pv.user_data, req, mut &res, err)
							return
						}
					}
					continue
				}
				// Headers are complete. Wait until the whole Content-Length body has
				// arrived, then bind `req.body` to its full extent (parse_request's
				// is_complete fast path never re-sets the body, so we set it here).
				have_body := pv.t.idx[fd] - header_len
				if content_length <= have_body {
					req.body = unsafe {
						(&request_buffer[header_len]).vstring_literal_with_len(content_length)
					}
					break
				}
				if pv.t.idx[fd] >= pv.t.caps[fd] {
					// no max_body: the body is bounded by max_read, as the buffer was
					if pv.max_body > 0 || !pv.grow_head_room(fd) {
						pv.error_callback(pv.user_data, req, mut &res, error('RequestIsTooLongError'))
						return
					}
					request_buffer = pv.t.bufs[fd]
					req = pico_http_parser.Request{}
					mut s4 := unsafe { tos(request_buffer, pv.t.idx[fd]) }
					req.parse_request(s4) or {
						pv.error_callback(pv.user_data, req, mut &res, err)
						return
					}
				}
				// body incomplete — keep reading
			}
			// cx patch (cx-platform-net#29, lever 7): answered once, a TLS
			// connection counts as one its member holds (held_of) — unless it
			// was its last answer (lever 8): a Connection: close connection
			// stays in the loop until the client's FIN, brings no more
			// requests, and counted as held it dealt a wave of short TLS
			// clients over every serving member; it stays counted as fresh
			// until delete uncounts it. Lever 12: uncounted before the answer
			// goes out, so a client that opens its next connection the moment
			// it has the answer never finds this member still handshaking (the
			// acceptor stacks handshakes on a member that is, shake_depth)
			if !request_asks_close(req) {
				pv.shake_done(fd)
			}
			// Callback (should call .end() itself)
			pv.cb(pv.user_data, req, mut &res)
			used := if chunked { chunked_end } else { header_len + content_length }
			left := pv.t.idx[fd] - used
			if left == 0 && used > 0 && cx_fd_tls_state(fd) == 2 && !isnil(cx_tls_hooks.buffered)
				&& pv.t.bufs[fd] == request_buffer && !request_asks_close(req)
				&& cx_tls_hooks.buffered(fd) > 0 && round < 63 {
				// cx-platform-net#29: the TLS read path read a record ahead
				// (pipelined behind this request) that no read event will
				// announce: read it now
				pv.t.idx[fd] = 0
				continue
			}
			if left <= 0 || used <= 0 || isnil(pv.t.bufs[fd]) || pv.t.bufs[fd] != request_buffer
				|| request_asks_close(req) {
				// nothing pipelined behind it, the callback closed the
				// connection or replaced its buffer, or the request closes the
				// connection (the bytes after it are never answered, RFC 9112
				// §9.6)
				return
			}
			unsafe { C.memmove(request_buffer, &request_buffer[used], left) }
			pv.t.idx[fd] = left
			buffered = true
			if round == 63 {
				// the round bound: the rest waits in the buffer for the next
				// read event
				keep_buffer = true
			}
		}
	} else if events & picoev_write != 0 {
		pv.set_timeout(fd, pv.timeout_secs)
		if !isnil(pv.raw_callback) {
			pv.raw_callback(mut pv, fd, events)
			return
		}
	}
}

fn default_error_callback(_data voidptr, _req pico_http_parser.Request, mut res pico_http_parser.Response, error IError) {
	elog('picoev: ${error}')
	res.end()
}

// new creates a `Picoev` struct and initializes the main loop.
pub fn new(config Config) !&Picoev {
	// A server must not die on a peer RST: a write to a connection the client
	// already reset delivers SIGPIPE, whose default action terminates the
	// process SILENTLY (no panic, no crash report). Long-held fds (SSE) make
	// this routine rather than rare — a subscriber that disconnects between
	// pushes turns the next push into a process kill. Ignore it process-wide
	// once a server event loop exists; write()/send() then report EPIPE and
	// the caller drops the fd. Belt to setup_sock's SO_NOSIGPIPE braces.
	$if !windows {
		os.signal_ignore(.pipe)
	}
	listening_socket_fd := listen(config) or {
		elog('Error during listen: ${err}')
		return err
	}
	mut pv := &Picoev{
		num_loops:      1
		cb:             config.cb
		error_callback: config.err_cb
		raw_callback:   config.raw_cb
		user_data:      config.user_data
		timeout_secs:   config.timeout_secs
		max_headers:    config.max_headers
		max_read:       config.max_read
		max_body:       config.max_body
		max_write:      config.max_write
		tls:            config.tls
	}
	pv.t = new_fd_table()
	if isnil(pv.raw_callback) {
	}
	// epoll on linux
	// kqueue on macos and bsd
	// select on windows and others
	$if linux || termux {
		pv.loop = create_epoll_loop(0) or { panic(err) }
	} $else $if freebsd || macos || openbsd {
		pv.loop = create_kqueue_loop(0) or { panic(err) }
	} $else {
		pv.loop = create_select_loop(0) or { panic(err) }
	}
	if pv.loop == unsafe { nil } {
		elog('Failed to create loop')
		close_socket(listening_socket_fd)
		return unsafe { nil }
	}
	pv.init()
	pv.add(listening_socket_fd, picoev_read, 0, accept_callback)
	return pv
}

// serve starts the event loop for accepting new connections.
// See also picoev.new().
pub fn (mut pv Picoev) serve() {
	spawn update_date_string(mut pv)
	pv.cx_run_loop()
}

// update_date updates the date field of the Picoev instance every second for HTTP headers.
fn update_date_string(mut pv Picoev) {
	for {
		// get GMT (UTC) time for the HTTP Date header
		gmt := time.utc()
		pv.date = gmt.http_header_string()
		time.sleep(time.second)
	}
}

// decode_chunked_body decodes the chunked body that starts at `start` in the
// `end` bytes buffered so far (RFC 9112 §7.1): status 1 and the decoded body
// once the last chunk, any trailer fields and the final CRLF have arrived; 0
// while it is still incomplete; -1 on a malformed chunk (a size line that is
// not hex, a chunk not followed by CRLF); -2 when the decoded body exceeds
// `max_body` (> 0) — decided as soon as the sizes say so, before the rest of
// the body is read (cx-platform-net#2, code.md §10.3.1).
// The third answer is the offset just past the message (its last CRLF) when
// the body is complete — where a pipelined request after it starts.
fn decode_chunked_body(buf &u8, start int, end int, max_body int) (int, string, int) {
	s := unsafe { tos(buf, end) }
	mut pos := start
	mut out := []u8{}
	for {
		// chunk = chunk-size [ chunk-ext ] CRLF (RFC 9112 §7.1), read strictly:
		// 1*HEXDIG, then CRLF, or BWS ";" ext-name [ BWS "=" BWS ext-value ]…
		// A size followed by whitespace and no extension (`a \r\n`), a `;` with
		// no name (`2;`), and a size line broken by a lone CR (`5\r\r;…`) are
		// refused: each is read differently by some proxy (cx-platform-net#16).
		mut p := pos
		for p < end && s[p].is_hex_digit() {
			p++
		}
		if p == end {
			return 0, '', 0
		}
		if p == pos || p - pos > 16 {
			return -1, '', 0
		}
		line := s[pos..p]
		st := chunk_ext_end(s, p, end)
		if st == -2 {
			return 0, '', 0
		}
		if st < 0 {
			return -1, '', 0
		}
		crlf := st
		size := int(strconv_parse_hex(line))
		if size < 0 {
			return -1, '', 0
		}
		pos = crlf + 2
		if size == 0 {
			// trailer fields, then the empty line that ends the message
			for {
				tl := s.index_after('\r\n', pos) or { return 0, '', 0 }
				if tl == pos {
					return 1, out.bytestr(), tl + 2
				}
				// a trailer field line holds no bare CR or LF of its own
				for k in pos .. tl {
					if s[k] == `\r` || s[k] == `\n` {
						return -1, '', 0
					}
				}
				pos = tl + 2
			}
		}
		if max_body > 0 && out.len + size > max_body {
			return -2, '', 0
		}
		if pos + size + 2 > end {
			return 0, '', 0
		}
		if s[pos + size] != `\r` || s[pos + size + 1] != `\n` {
			return -1, '', 0
		}
		out << s[pos..pos + size].bytes()
		pos += size + 2
	}
	return 0, '', 0
}

// chunk_ext_end reads the rest of a chunk-size line from `p` (just past the
// size's hex digits): the index of its CRLF, -2 when the line is not complete
// in the `end` bytes buffered, -1 when it is malformed. Grammar (RFC 9112
// §7.1.1): *( BWS ";" BWS ext-name [ BWS "=" BWS ( token / quoted-string ) ] )
// then CRLF — no other byte, and never a CR without its LF.
fn chunk_ext_end(s string, start int, end int) int {
	mut p := start
	for {
		// BWS before ";" or the CRLF
		mut ws := false
		for p < end && (s[p] == ` ` || s[p] == `\t`) {
			p++
			ws = true
		}
		if p >= end {
			return -2
		}
		if s[p] == `\r` {
			if ws {
				return -1 // whitespace after the size with no extension
			}
			if p + 1 >= end {
				return -2
			}
			return if s[p + 1] == `\n` { p } else { -1 }
		}
		if s[p] != `;` {
			return -1
		}
		p++
		for p < end && (s[p] == ` ` || s[p] == `\t`) {
			p++
		}
		n0 := p
		for p < end && chunk_tchar(s[p]) {
			p++
		}
		if p >= end {
			return -2
		}
		if p == n0 {
			return -1 // `;` with no extension name
		}
		mut q := p
		for q < end && (s[q] == ` ` || s[q] == `\t`) {
			q++
		}
		if q >= end {
			return -2
		}
		if s[q] != `=` {
			continue
		}
		p = q + 1
		for p < end && (s[p] == ` ` || s[p] == `\t`) {
			p++
		}
		if p >= end {
			return -2
		}
		if s[p] == `"` {
			p++
			for {
				if p >= end {
					return -2
				}
				c := s[p]
				if c == `"` {
					p++
					break
				}
				if c == `\\` {
					p += 2
					continue
				}
				if c == `\r` || c == `\n` {
					return -1
				}
				p++
			}
		} else {
			v0 := p
			for p < end && chunk_tchar(s[p]) {
				p++
			}
			if p >= end {
				return -2
			}
			if p == v0 {
				return -1
			}
		}
	}
	return -1
}

// chunk_tchar is RFC 9110 §5.6.2's tchar.
@[inline]
fn chunk_tchar(c u8) bool {
	return c.is_alnum()
		|| c in [`!`, `#`, `$`, `%`, `&`, `'`, `*`, `+`, `-`, `.`, `^`, `_`, `\``, `|`, `~`]
}

// strconv_parse_hex parses a validated hex string (≤ 16 digits), -1 on overflow.
fn strconv_parse_hex(h string) i64 {
	mut v := u64(0)
	for c in h {
		d := if c >= `0` && c <= `9` {
			u64(c - `0`)
		} else if c >= `a` && c <= `f` {
			u64(c - `a` + 10)
		} else {
			u64(c - `A` + 10)
		}
		if v > (u64(0x7fffffffffffffff) >> 4) {
			return -1
		}
		v = v * 16 + d
	}
	return i64(v)
}
