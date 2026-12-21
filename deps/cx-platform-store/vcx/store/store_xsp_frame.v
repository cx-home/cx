@[has_globals]
module store

import code {
	NetHandle,
	NetReadKind,
	net_arm_read_deadline,
	net_h_read_step,
}

// store_xsp_frame.v — reading ONE whole XSP frame off a connection.
//
// RS-24 (owner D28a, D34a): this was fabric-serve's frame reader
// (fs_read_exact / xsp_read_frame, XspReadStatus in fabric_service.v). The
// store's XSP client, peer and server read their frames with it too, and a
// store may not import fabric (fabric pins store, never the reverse), so it
// moved DOWN into the store with its body unchanged — here rather than in
// Ring 1 because it reads a socket. Fabric's daemon and client call
// store.xsp_read_frame.

pub enum XspReadStatus {
	frame  // a complete frame was read
	idle   // no bytes arrived within one deadline tick (poll shutdown, handshake budget)
	closed // EOF / fault / oversized frame — tear the connection down
}

// xsp_read_exact reads exactly n bytes off the buffered handle, re-arming the
// read deadline per transport pull. `allow_idle` (first read of a frame):
// a deadline tick with NOTHING buffered is a clean idle poll; once any frame
// byte is in flight the budget is `ticks` deadline laps before the peer is
// declared dead (a trickling frame is tolerated, a stalled one is not).
// xsp_read_bufs_made / xsp_read_bytes_copied count xsp_read_exact's read buffers and the
// bytes it copies out of the connection's buffer (cx-platform-store#61's garbage per read;
// store_xsp_read_buf_test.v reads them). They count only while store_counting is on (a
// test turns it on; it is never written otherwise; every process counter of the store is gated on it): every reading thread writing the same two
// globals is the only run-path change of 10c0113, the commit box-1's bisect names for the ownership
// move's 5-8 s append stall (cx-platform-store#69).
__global (
	xsp_read_bufs_made    u64
	xsp_read_bytes_copied u64
	store_counting        bool
	// store_lin_heads_read counts the sealed lineage head records materialized
	// whole (LinCold.heads()); store_open_chain_bound_test.v reads it
	// (cx-private#2033: an open must not read one per journal entry)
	store_lin_heads_read u64
	// sx_request_text_parses counts the request payload texts the daemon reads through the text
	// parser (cx-platform-store#60: store_xsp_docs_put_request_read_test.v)
	sx_request_text_parses u64
)

// xsp_fill reads off the handle until its buffer holds at least n bytes, consuming none of
// them. It reads straight into the buffer's spare capacity (cx-platform-store#61, store-read-a
// 11-28): the 4 KiB read buffer each frame's first read made, and the copy of its bytes into
// the connection's buffer, are gone; the buffer grows once (to the bytes still wanted, 4 KiB up
// to 256 KiB at a time) and its capacity is kept between frames, so a connection that has read
// one small frame reads the next with nothing allocated.
fn xsp_fill(mut h NetHandle, n int, allow_idle bool, ticks int) XspReadStatus {
	mut lapses := 0
	for h.rbuf.len < n {
		if h.eof {
			return XspReadStatus.closed
		}
		mut want := n - h.rbuf.len
		if want < 4096 {
			want = 4096
		} else if want > 262144 {
			want = 262144
		}
		have := h.rbuf.len
		if h.rbuf.cap - have < want {
			h.rbuf.ensure_cap(have + want)
			if store_counting {
				xsp_read_bufs_made++
			}
		}
		spare := h.rbuf.cap - have
		// the read lands in the buffer's own memory past its length; the length then moves over
		// the bytes read (grow_len never reallocates here: the capacity is already there)
		mut room := unsafe { (&u8(h.rbuf.data) + have).vbytes(spare) }
		net_arm_read_deadline(mut h)
		kind, rd := net_h_read_step(mut h, mut room)
		match kind {
			.timeout {
				if allow_idle && h.rbuf.len == 0 {
					return XspReadStatus.idle
				}
				lapses++
				if lapses >= ticks {
					return XspReadStatus.closed
				}
			}
			.eof {
				return XspReadStatus.closed
			}
			.data {
				unsafe {
					h.rbuf.grow_len(rd)
				}
			}
		}
	}
	return XspReadStatus.frame
}

// xsp_frame_span — how many bytes the buffer must hold for its first frame to be whole, as far as
// the bytes already in it say (cx-platform-store#192): 13 (the head's fixed part), then 17 + P
// (the principal and the payload length), then 17 + P + L. 0 = a head xsp_read_frame refuses (a
// wrong version, a payload over `max_bytes`): the read that follows answers closed at once.
fn xsp_frame_span(h &NetHandle, max_bytes i64) int {
	if h.rbuf.len < 13 {
		return 13
	}
	if h.rbuf[0] != code.xsp_version {
		return 0
	}
	plen := (int(h.rbuf[11]) << 8) | int(h.rbuf[12])
	if h.rbuf.len < 17 + plen {
		return 17 + plen
	}
	mut paylen := i64(0)
	for i in 13 + plen .. 17 + plen {
		paylen = (paylen << 8) | i64(h.rbuf[i])
	}
	if paylen > max_bytes {
		return 0
	}
	return 17 + plen + int(paylen)
}

// xsp_frame_buffered — the buffer holds its first frame whole (or a head the frame read refuses):
// xsp_read_frame / xsp_read_frame_parts then answer without reading the connection
fn xsp_frame_buffered(h &NetHandle, max_bytes i64) bool {
	return h.rbuf.len >= xsp_frame_span(h, max_bytes)
}

// xsp_read_more reads the connection ONCE into the buffer's spare capacity, under the handle's read
// deadline, consuming nothing (cx-platform-store#192): .data when bytes came (the buffer has grown
// by them), .timeout when the deadline lapsed, .eof when the connection ended. `want` is the room
// to make: 4 KiB at least, 256 KiB at most, as xsp_fill makes it.
fn xsp_read_more(mut h NetHandle, want_ int) NetReadKind {
	if h.eof {
		return NetReadKind.eof
	}
	mut want := want_
	if want < 4096 {
		want = 4096
	} else if want > 262144 {
		want = 262144
	}
	have := h.rbuf.len
	if h.rbuf.cap - have < want {
		h.rbuf.ensure_cap(have + want)
		if store_counting {
			xsp_read_bufs_made++
		}
	}
	spare := h.rbuf.cap - have
	mut room := unsafe { (&u8(h.rbuf.data) + have).vbytes(spare) }
	net_arm_read_deadline(mut h)
	kind, rd := net_h_read_step(mut h, mut room)
	if kind == .data {
		unsafe {
			h.rbuf.grow_len(rd)
		}
	}
	return kind
}

// xsp_take answers the buffer's first n bytes (xsp_fill holds them) as one copy; the bytes after
// them move down in place (no slice of the buffer is taken, so V's shared-slice rule never makes
// the trim copy it)
fn xsp_take(mut h NetHandle, n int) []u8 {
	mut out := []u8{len: n}
	rest := h.rbuf.len - n
	unsafe {
		if n > 0 {
			vmemcpy(out.data, h.rbuf.data, n)
		}
		if rest > 0 {
			vmemmove(h.rbuf.data, &u8(h.rbuf.data) + n, rest)
		}
	}
	if rest == 0 && h.rbuf.cap > 1048576 {
		// a large reply's buffer is not kept for the connection's small frames after it
		h.rbuf = []u8{}
	} else {
		h.rbuf.trim(rest)
	}
	if store_counting {
		xsp_read_bytes_copied += u64(n)
	}
	return out
}

fn xsp_read_exact(mut h NetHandle, n int, allow_idle bool, ticks int) (XspReadStatus, []u8) {
	st := xsp_fill(mut h, n, allow_idle, ticks)
	if st != .frame {
		return st, []u8{}
	}
	return XspReadStatus.frame, xsp_take(mut h, n)
}

// xsp_read_frame reads ONE self-delimiting XSP frame (17+P+L, xsp.md §2) and
// returns its raw bytes. Header sanity (version/type/lengths) fails closed.
// The frame is read from the connection's buffer by its lengths and taken whole,
// as ONE copy (cx-platform-store#61: it was read as its head, its principal +
// length and its payload, then joined into a fourth array).
pub fn xsp_read_frame(mut h NetHandle, max_bytes i64) (XspReadStatus, []u8) {
	// version(1) type(1) stream(8) flags(1) principal-len(2)
	st := xsp_fill(mut h, 13, true, 30)
	if st != .frame {
		return st, []u8{}
	}
	if h.rbuf[0] != code.xsp_version {
		return XspReadStatus.closed, []u8{}
	}
	plen := (int(h.rbuf[11]) << 8) | int(h.rbuf[12])
	if xsp_fill(mut h, 17 + plen, false, 30) != .frame {
		return XspReadStatus.closed, []u8{}
	}
	mut paylen := i64(0)
	for i in 13 + plen .. 17 + plen {
		paylen = (paylen << 8) | i64(h.rbuf[i])
	}
	if paylen > max_bytes {
		return XspReadStatus.closed, []u8{}
	}
	total := 17 + plen + int(paylen)
	if xsp_fill(mut h, total, false, 30) != .frame {
		return XspReadStatus.closed, []u8{}
	}
	return XspReadStatus.frame, xsp_take(mut h, total)
}

// xsp_read_frame_parts reads ONE frame as xsp_read_frame does and answers it as its head (the
// 17+P bytes before the payload: version, type, stream, flags, principal, payload length) and its
// payload, each its own array (cx-platform-store#61): a client that reads a reply's payload
// decodes it from its own bytes (the ast_bin parser aliases its input) with no copy of the whole
// frame and no [frame …] element made to read four of its fields.
pub fn xsp_read_frame_parts(mut h NetHandle, max_bytes i64) (XspReadStatus, []u8, []u8) {
	st := xsp_fill(mut h, 13, true, 30)
	if st != .frame {
		return st, []u8{}, []u8{}
	}
	if h.rbuf[0] != code.xsp_version {
		return XspReadStatus.closed, []u8{}, []u8{}
	}
	plen := (int(h.rbuf[11]) << 8) | int(h.rbuf[12])
	if xsp_fill(mut h, 17 + plen, false, 30) != .frame {
		return XspReadStatus.closed, []u8{}, []u8{}
	}
	mut paylen := i64(0)
	for i in 13 + plen .. 17 + plen {
		paylen = (paylen << 8) | i64(h.rbuf[i])
	}
	if paylen > max_bytes {
		return XspReadStatus.closed, []u8{}, []u8{}
	}
	if xsp_fill(mut h, 17 + plen + int(paylen), false, 30) != .frame {
		return XspReadStatus.closed, []u8{}, []u8{}
	}
	head := xsp_take(mut h, 17 + plen)
	payload := xsp_take(mut h, int(paylen))
	return XspReadStatus.frame, head, payload
}
