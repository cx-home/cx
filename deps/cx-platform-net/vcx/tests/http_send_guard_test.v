// http_send_guard_test.v — cx-platform-xap#20: the serve path's socket sends
// go out one thread at a time on darwin (cx_send_guard.h). Darwin delivers
// every loopback packet through one kernel input thread with a 256-packet
// queue; sixteen executors sending the responses that queued during a
// collection pause overflowed it, and the drops (16 % of the loopback packets
// at 10,000 TLS connections) cost retransmission timeouts of 200 ms and up.
// Sixteen writer threads here send through write_all_fd — the cleartext
// response writer, and the same guard the TLS record writer sends through —
// at once: every byte arrives, and on darwin no two sends were ever in flight
// together.
module main

import cxnet
import math
import time

#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>

fn C.socketpair(domain int, typ int, protocol int, sv &int) int
fn C.read(fd int, buf voidptr, n usize) isize
fn C.close(fd int) int
fn C.fcntl(fd int, cmd int, arg int) int
fn C.pthread_mutex_init(m voidptr, a voidptr) int
fn C.pthread_mutex_lock(m voidptr) int
fn C.pthread_mutex_unlock(m voidptr) int
fn C.write(fd int, b voidptr, n usize) isize
fn C.usleep(u u32) int

const sg_writers = 16
const sg_writes = 2000
const sg_chunk = 512

fn sg_write(fd int, payload string, done chan bool) {
	for _ in 0 .. sg_writes {
		if !cxnet.write_all_fd(fd, payload) {
			done <- false
			return
		}
	}
	done <- true
}

fn sg_drain(fd int, want int, got chan int) {
	mut buf := []u8{len: 65536}
	mut total := 0
	for total < want {
		n := C.read(fd, buf.data, usize(buf.len))
		if n <= 0 {
			break
		}
		total += int(n)
	}
	got <- total
}

fn test_concurrent_writers_send_one_at_a_time() {
	payload := 'x'.repeat(sg_chunk)
	mut pairs := [][]int{}
	for _ in 0 .. sg_writers {
		mut sv := [2]int{}
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0, 'socketpair failed'
		// the writer's end is NONBLOCKING, as a reactor-held descriptor is
		flags := C.fcntl(sv[0], C.F_GETFL, 0)
		C.fcntl(sv[0], C.F_SETFL, flags | C.O_NONBLOCK)
		pairs << [sv[0], sv[1]]
	}
	done := chan bool{cap: sg_writers}
	got := chan int{cap: sg_writers}
	cxnet.send_guard_reset()
	for p in pairs {
		spawn sg_drain(p[1], sg_writes * sg_chunk, got)
	}
	for p in pairs {
		spawn sg_write(p[0], payload, done)
	}
	for _ in 0 .. sg_writers {
		assert <-done, 'a write_all_fd failed'
	}
	for _ in 0 .. sg_writers {
		n := <-got
		assert n == sg_writes * sg_chunk, 'a reader got ${n} of ${sg_writes * sg_chunk} bytes'
	}
	peak := cxnet.send_guard_peak()
	for p in pairs {
		C.close(p[0])
		C.close(p[1])
	}
	assert peak >= 1, 'no send was counted (${peak}): write_all_fd does not send through the guard'
	$if macos {
		assert peak == 1, '${peak} sends were in flight at once; darwin sends one at a time (cx-platform-xap#20)'
		assert cxnet.send_guard_serial()
	}
}

// cx-private#1910 (cx-examples scaling/http-json-echo at 8 executors): the
// guard must not cost the senders it serializes more than the sends
// themselves. A guard that hands the lock to the longest waiter (darwin's
// default pthread mutex, FAIRSHARE) puts a sleep and a wake-up between every
// two sends once the senders contend, so eight executors sent half of what
// they sent unguarded under load (95k -> 47k req/s, 51 -> 80 CPU us/req). The
// same bytes through eight contending writers must take about the time one
// writer takes for them alone.
const sg_rate_bytes = 128
const sg_rate_total = 64000

fn sg_rate_write(fd int, n int, payload string, done chan bool) {
	for _ in 0 .. n {
		if !cxnet.write_all_fd(fd, payload) {
			done <- false
			return
		}
	}
	done <- true
}

// The control: the same sends behind darwin's default pthread mutex (the
// FAIRSHARE lock the guard replaced), each send under the lock and a full
// socket's wait outside it, as the guard does. `mu` is the mutex's address
// (a voidptr does not cross spawn).
fn sg_fair_write(fd int, n int, payload string, mu u64, done chan bool) {
	m := voidptr(usize(mu))
	for _ in 0 .. n {
		mut off := 0
		for off < payload.len {
			C.pthread_mutex_lock(m)
			k := C.write(fd, unsafe { &payload.str[off] }, usize(payload.len - off))
			C.pthread_mutex_unlock(m)
			if k > 0 {
				off += int(k)
			} else {
				C.usleep(50)
			}
		}
	}
	done <- true
}

fn sg_rate_run(writers int, fair bool) i64 {
	mut mu := unsafe { nil }
	if fair {
		mu = unsafe { voidptr(malloc(256)) }
		C.pthread_mutex_init(mu, unsafe { nil })
	}
	payload := 'y'.repeat(sg_rate_bytes)
	per := sg_rate_total / writers
	mut pairs := [][]int{}
	for _ in 0 .. writers {
		mut sv := [2]int{}
		assert C.socketpair(C.AF_UNIX, C.SOCK_STREAM, 0, &sv[0]) == 0, 'socketpair failed'
		flags := C.fcntl(sv[0], C.F_GETFL, 0)
		C.fcntl(sv[0], C.F_SETFL, flags | C.O_NONBLOCK)
		pairs << [sv[0], sv[1]]
	}
	done := chan bool{cap: writers}
	got := chan int{cap: writers}
	for p in pairs {
		spawn sg_drain(p[1], per * sg_rate_bytes, got)
	}
	sw := time.new_stopwatch()
	for p in pairs {
		if fair {
			spawn sg_fair_write(p[0], per, payload, u64(usize(mu)), done)
		} else {
			spawn sg_rate_write(p[0], per, payload, done)
		}
	}
	for _ in 0 .. writers {
		assert <-done, 'a write_all_fd failed'
	}
	for _ in 0 .. writers {
		assert <-got == per * sg_rate_bytes
	}
	us := sw.elapsed().microseconds()
	for p in pairs {
		C.close(p[0])
		C.close(p[1])
	}
	return us
}

fn test_contending_writers_keep_one_writers_rate() {
	// best of three each way, interleaved: a descheduled run on a loaded box
	// is not the guard. On a box loaded past its cores (a gate's socket steps
	// four at a time, load 28) one writer's sends finish between the others'
	// time slices and eight writers' cannot, so the wall ratio alone read 2.13x
	// there (the 18089bf30 tick) and 1.2-1.6x quiet. The control is what the
	// ratio is FOR: the same eight writers behind the FAIRSHARE mutex, run in
	// the same seconds under the same load. The guard keeps one writer's rate
	// (<= 2x), or — on a loaded box — stays clearly ahead of the lock that
	// queues its waiters (<= 3/4 of its time; a guard that queued would read
	// about 1x of it, at any load). Darwin only for the control: elsewhere the
	// guard IS a default pthread mutex (cx-private#1910 FLAKE-1).
	mut one := i64(max_i64)
	mut eight := i64(max_i64)
	mut fair := i64(max_i64)
	for _ in 0 .. 3 {
		one = math.min(one, sg_rate_run(1, false))
		eight = math.min(eight, sg_rate_run(8, false))
		$if macos {
			fair = math.min(fair, sg_rate_run(8, true))
		}
	}
	println('send guard: ${sg_rate_total} sends, 1 writer ${one} us, 8 writers ${eight} us (${f64(eight) / f64(one):.2}x), 8 behind the FAIRSHARE mutex ${fair} us')
	ahead := fair != max_i64 && eight * 4 <= fair * 3
	assert eight <= 2 * one || ahead, '8 contending writers took ${eight} us for the sends 1 writer makes in ${one} us, and the FAIRSHARE control ${fair} us: the guard queues its waiters (cx-private#1910)'
}
