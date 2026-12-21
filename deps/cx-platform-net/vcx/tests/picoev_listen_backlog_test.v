// picoev_listen_backlog_test.v — a listener's queue is the box's, not 128.
// picoev's listen() asked the kernel for C.SOMAXCONN, which <sys/socket.h>
// fixes at 128 on macOS (and Linux headers at 4096 while a box may allow
// more): on a box raised to kern.ipc.somaxconn 4096, a 1,000-client TLS wave
// still overflowed a 128-entry queue and dropped connections (box-p cells
// rc02/rc11/rc12, cx-private#2056: not every client answered, no row graded).
// The kernel clamps a larger backlog to its own limit, so the listener asks
// for the most and gets what the box allows. This test reads the kernel's
// queue limit for a listening socket (macOS: the socket's own kernel record,
// soi_qlimit through proc_pidfdinfo — netstat run from the test lists no
// sockets on macOS 27.2, so it read -1 on both arms, cx-platform-net#29;
// Linux: ss Send-Q) and asserts it equals the box's limit. On a box whose limit is 128
// the old and new code agree (the line says so); the red side is a box with
// a higher limit (box-p: 4096).
module main

import os
import transport.picoev

$if macos {
	#include <libproc.h>
}

// the fields of <sys/proc_info.h> the test reads: the socket's queue limit.
struct C.socket_info {
	soi_qlimit i16
}

struct C.socket_fdinfo {
	psi C.socket_info
}

fn C.proc_pidfdinfo(pid i32, fd i32, flavor i32, buffer voidptr, buffersize i32) i32

const proc_pidfdsocketinfo = 3

fn box_limit() int {
	$if macos {
		return os.execute('sysctl -n kern.ipc.somaxconn').output.trim_space().int()
	} $else {
		return os.read_file('/proc/sys/net/core/somaxconn') or { '0' }.trim_space().int()
	}
}

fn listener_queue(port int, fd int) int {
	$if macos {
		mut si := C.socket_fdinfo{}
		n := C.proc_pidfdinfo(i32(os.getpid()), i32(fd), proc_pidfdsocketinfo, &si, i32(sizeof(C.socket_fdinfo)))
		if n == i32(sizeof(C.socket_fdinfo)) {
			return int(si.psi.soi_qlimit)
		}
	} $else {
		res := os.execute("ss -ltnH 'sport = :${port}'")
		for line in res.output.split_into_lines() {
			f := line.fields()
			if f.len >= 4 && f[3].ends_with(':${port}') {
				return f[2].int()
			}
		}
	}
	return -1
}

fn test_a_listener_queue_is_the_box_limit() {
	limit := box_limit()
	assert limit > 0, 'could not read the box listen-queue limit'
	mut fd := -1
	mut port := 0
	for p in 28900 .. 29000 {
		fd = picoev.listen_socket(picoev.Config{
			port:   p
			family: .ip
			host:   '127.0.0.1'
		}) or { continue }
		port = p
		break
	}
	assert fd >= 0, 'no free port in 28900..28999'
	got := listener_queue(port, fd)
	os.fd_close(fd)
	assert got >= 0, 'could not read the queue limit of the listener on 127.0.0.1:${port}'
	want := if limit > 32767 { 32767 } else { limit }
	eprintln('picoev_listen_backlog: box limit ${limit}, listener queue ${got}' +
		if limit <= 128 { ' (a 128 box: the old and the new listen agree here; box-p 4096 is the red side)' } else { '' })
	assert got == want, 'the listener queue is ${got}, the box allows ${want}'
}
