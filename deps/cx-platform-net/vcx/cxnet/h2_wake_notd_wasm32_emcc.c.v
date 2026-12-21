module cxnet

import net.mbedtls

$if !windows {
	#include <poll.h>
	#include <fcntl.h>
	#include <unistd.h>
}

// h2_wake_notd_wasm32_emcc.c.v — the h2 owner loop's wake-up (cx-platform-xap#20's
// throughput row). mbedtls permits one thread per ssl context, so an h2
// connection's owner thread does all its socket I/O and executors only queue
// frames; the owner used to find them on its next 5 ms read tick (h2s_tick),
// which put ~2.5 ms on the median response and capped a connection at a few
// hundred exchanges a second. Now the owner sleeps in poll() on the socket
// AND a per-connection pipe; a queue that was empty writes one byte to the
// pipe, so the frames go out as soon as they are queued. Windows keeps the
// read-tick pacing (no pipe is opened there).

struct C.pollfd {
mut:
	fd      int
	events  i16
	revents i16
}

fn C.poll(fds &C.pollfd, nfds u32, timeout int) int
fn C.mbedtls_ssl_get_bytes_avail(ssl &C.mbedtls_ssl_context) usize
fn C.mbedtls_ssl_check_pending(ssl &C.mbedtls_ssl_context) int

struct H2Wake {
mut:
	r int = -1
	w int = -1
}

fn h2_wake_open() H2Wake {
	$if windows {
		return H2Wake{}
	} $else {
		mut fds := [2]int{}
		if C.pipe(&fds[0]) != 0 {
			return H2Wake{} // no pipe: the read tick paces the loop, as before
		}
		C.fcntl(fds[0], C.F_SETFL, C.O_NONBLOCK)
		C.fcntl(fds[1], C.F_SETFL, C.O_NONBLOCK)
		return H2Wake{
			r: fds[0]
			w: fds[1]
		}
	}
}

// signal: one byte; a full pipe already holds a pending wake (EAGAIN is fine)
fn (w &H2Wake) signal() {
	if w.w >= 0 {
		b := u8(1)
		C.write(w.w, &b, 1)
	}
}

fn (w &H2Wake) drain() {
	if w.r < 0 {
		return
	}
	mut buf := [64]u8{}
	for C.read(w.r, &buf[0], 64) > 0 {
	}
}

fn (mut w H2Wake) close() {
	if w.r >= 0 {
		C.close(w.r)
	}
	if w.w >= 0 {
		C.close(w.w)
	}
	w.r = -1
	w.w = -1
}

// h2_wait_readable blocks until the socket has bytes for mbedtls (true: read
// now) or the wake pipe fired / `timeout_ms` passed (false: collect the
// queued frames first). A record mbedtls already holds decrypted, or a
// partial one in its input buffer, is "readable" without asking the socket.
fn h2_wait_readable(mut ssl mbedtls.SSLConn, w &H2Wake, timeout_ms int) bool {
	if w.r < 0 {
		return true
	}
	$if windows {
		return true
	} $else {
		if C.mbedtls_ssl_get_bytes_avail(&ssl.ssl) > 0 || C.mbedtls_ssl_check_pending(&ssl.ssl) != 0 {
			return true
		}
		mut fds := [C.pollfd{
			fd:     ssl.server_fd.fd
			events: i16(C.POLLIN)
		}, C.pollfd{
			fd:     w.r
			events: i16(C.POLLIN)
		}]!
		r := C.poll(&fds[0], 2, timeout_ms)
		if r <= 0 {
			return false
		}
		return fds[0].revents != 0
	}
}
