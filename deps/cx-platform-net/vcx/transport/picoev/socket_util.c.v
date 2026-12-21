module picoev

import net
import transport.pico_http_parser

#include <errno.h>
$if windows {
	#include <winsock2.h>
	#include <ws2tcpip.h>
} $else $if freebsd || macos {
	#include <sys/types.h>
	#include <sys/socket.h>
	#include <netinet/in.h>
	#include <netinet/tcp.h>
} $else {
	#include <netinet/tcp.h>
	#include <sys/resource.h>
}

@[inline]
fn get_time() i64 {
	// time.now() is slow
	return i64(C.time(C.NULL))
}

@[inline]
fn accept(fd int) int {
	return C.accept(fd, 0, 0)
}

@[inline]
fn close_socket(fd int) {
	trace_fd('close ${fd}')
	cx_tls_detach_fd(fd)
	$if windows {
		C.closesocket(fd)
	} $else {
		C.close(fd)
	}
}

@[inline]
fn setup_sock(fd int) ! {
	flag := 1
	if C.setsockopt(fd, C.IPPROTO_TCP, C.TCP_NODELAY, &flag, sizeof(int)) < 0 {
		return error('setup_sock.setup_sock failed')
	}
	$if freebsd || macos {
		// Accepted sockets do not inherit SO_NOSIGPIPE from the listener on the
		// BSDs; without it a write() after a peer RST raises SIGPIPE instead of
		// returning EPIPE. Belt to the process-wide signal_ignore in new() —
		// either alone suffices, together they survive callers that re-arm
		// SIGPIPE handlers.
		if C.setsockopt(fd, C.SOL_SOCKET, C.SO_NOSIGPIPE, &flag, sizeof(int)) < 0 {
			return error('setup_sock: SO_NOSIGPIPE failed')
		}
	}
	$if freebsd {
		if C.fcntl(fd, C.F_SETFL, C.SOCK_NONBLOCK) != 0 {
			return error('fcntl failed')
		}
	} $else $if windows {
		non_blocking_mode := u32(1)
		if C.ioctlsocket(fd, C.FIONBIO, &non_blocking_mode) == C.SOCKET_ERROR {
			return error('icotlsocket failed')
		}
	} $else {
		// linux and macos
		if C.fcntl(fd, C.F_SETFL, C.O_NONBLOCK) != 0 {
			return error('fcntl failed')
		}
	}
}

@[inline]
fn req_read(fd int, buffer &u8, max_len int, offset int) int {
	// use `recv` instead of `read` for windows compatibility
	return unsafe { C.recv(fd, buffer + offset, max_len - offset, 0) }
}

fn fatal_socket_error(fd int) bool {
	if C.errno == C.EAGAIN {
		// try again later
		return false
	}
	$if windows {
		if C.errno == C.WSAEWOULDBLOCK {
			// try again later
			return false
		}
	} $else {
		if C.errno == C.EWOULDBLOCK {
			// try again later
			return false
		}
	}
	trace_fd('fatal error ${fd}: ${C.errno}')
	return true
}

// listen_backlog: the listen queue a listener asks for. C.SOMAXCONN is the
// header's constant (128 on macOS), not the box's limit, so a box raised to
// kern.ipc.somaxconn 4096 (or net.core.somaxconn on Linux) still queued 128
// and a 1,000-client burst dropped connections (cx-private#2056, box-p
// rc02/rc11/rc12). The kernel clamps a larger request to its own limit on
// macOS, Linux and the BSDs, so the listener asks for the most a macOS queue
// length holds (a short) and gets what the box allows. Windows keeps its
// SOMAXCONN, which already means 'the provider's maximum'.
fn listen_backlog() int {
	$if windows {
		return int(C.SOMAXCONN)
	} $else {
		return 32767
	}
}

// listen creates a listening tcp socket and returns its file descriptor.
fn listen(config Config) !int {
	// the soft open-file limit bounds the connections a server can accept (http.md §3.5, Open-file limit)
	raise_open_file_limit()
	// not using the `net` modules sockets, because not all socket options are defined
	fd := C.socket(i32(config.family), i32(net.SocketType.tcp), 0)
	if fd == -1 {
		return error('Failed to create socket')
	}
	trace_fd('listen: ${fd}')
	// Setting flags for socket
	flag := 1
	flag_zero := 0
	net.socket_error(C.setsockopt(fd, C.SOL_SOCKET, C.SO_REUSEADDR, &flag, sizeof(int)))!
	if config.family == .ip6 {
		// set socket to dualstack so connections to both ipv4 and ipv6 addresses
		// can be accepted
		net.socket_error(C.setsockopt(fd, C.IPPROTO_IPV6, C.IPV6_V6ONLY, &flag_zero, sizeof(int)))!
	}
	$if linux || termux {
		// epoll socket options
		net.socket_error(C.setsockopt(fd, C.SOL_SOCKET, C.SO_REUSEPORT, &flag, sizeof(int)))!
		net.socket_error(C.setsockopt(fd, C.IPPROTO_TCP, C.TCP_QUICKACK, &flag, sizeof(int)))!
		$if !support_wsl1 ? {
			net.socket_error(C.setsockopt(fd, C.IPPROTO_TCP, C.TCP_DEFER_ACCEPT,
				&config.timeout_secs, sizeof(int)))!
			queue_len := max_queue
			net.socket_error(C.setsockopt(fd, C.IPPROTO_TCP, C.TCP_FASTOPEN, &queue_len,
				sizeof(int)))!
		}
	}
	// addr settings
	saddr := '${config.host}:${config.port}'
	addrs := net.resolve_addrs(saddr, config.family, .tcp) or {
		panic('Error while resolving `${saddr}`, err: ${err}')
	}
	addr := addrs[0]
	alen := addr.len()
	net.socket_error_message(C.bind(fd, voidptr(&addr), alen), 'binding to ${saddr} failed')!
	backlog := listen_backlog()
	net.socket_error_message(C.listen(fd, backlog),
		'listening on ${saddr} with maximum backlog pending queue of ${backlog}, failed')!
	setup_sock(fd) or {
		config.err_cb(config.user_data, pico_http_parser.Request{}, mut
			&pico_http_parser.Response{}, err)
	}
	return fd
}
