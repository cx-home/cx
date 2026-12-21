module store

import code
import net
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/196 — the #192 trace leaves the daemon.
// The fix for https://github.com/cx-home/cx-platform-store/issues/192 (c2e116ce) kept the trace
// that found its causes: the liveness sweeper ran three trace loops over every connection at each
// 250 ms sweep, said `stream stalled` for a windowed stream waiting on its peer's credits (normal
// operation), and printed `(cx-platform-store#192 trace)` lines with no variable set. With
// CX_STORE_TRACE_192 unset, a daemon's sweeper over a credit-starved windowed stream for 3 s says
// none of them and runs no trace pass.

#include <unistd.h>

fn C.dup(fd int) int
fn C.dup2(fd int, fd2 int) int
fn C.fflush(f voidptr) int

fn tq196_conn(mine &net.TcpConn) &SxConn {
	now := sx_now_ms()
	mut c := &SxConn{
		id:          1
		open:        true
		established: true
		registered:  true
		last_seen:   now
		heard:       u64(now)
		created:     now - 1000
		out:         sx_out_queue()
	}
	mut h := &code.NetHandle{
		kind:      'socket'
		transport: 'tcp'
		is_open:   true
		conn:      unsafe { mine }
	}
	h.read_deadline_ms = 50
	c.handle = h
	// a windowed query stream with no credits left: 90 results unsent, nothing pushed or written
	// for 2.1 s — its peer has not granted more yet (xsp.md §5: the daemon waits; not a stall)
	mut items := []string{cap: 100}
	for i in 0 .. 100 {
		items << '[r n=${i}]'
	}
	c.streams[7] = &SxStream{
		items:     items
		sent:      10
		credits:   0
		windowed:  true
		pushed_at: now - 2100
	}
	stdatomic.store_u64(&c.fed, u64(now - 2100))
	return c
}

fn test_a_credit_starved_windowed_stream_for_3s_gets_no_trace_from_the_sweeper_without_the_variable() {
	os.unsetenv('CX_STORE_TRACE_192')
	os.unsetenv('CX_STORE_X192')
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr') }).port() or { panic('port') }
	mut peer := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	mut mine := l.accept() or { panic('accept: ${err}') }
	l.close() or {}
	cfg := XspConfig{
		liveness_ms:     60000
		handshake_ms:    30000
		max_frame_bytes: 16777216
	}
	mut srv := new_store_xsp_server(cfg, ServeContext{})
	mut c := tq196_conn(mine)
	srv.mu.lock()
	srv.conns[c.id] = c
	srv.mu.unlock()
	// the daemon's stderr goes to a file for the 3 s
	errf := os.join_path(os.temp_dir(), 'cx-tq196-${os.getpid()}.err')
	os.rm(errf) or {}
	mut f := os.create(errf) or { panic('create: ${err}') }
	C.fflush(C.stderr)
	saved := C.dup(2)
	C.dup2(f.fd, 2)
	passes0 := stdatomic.load_u64(&sx_sweep_trace_passes)
	spawn store_xsp_liveness_sweeper(mut srv)
	t0 := sx_now_ms()
	for sx_now_ms() - t0 < 3000 {
		// the peer is not silent: a frame heard every 100 ms
		stdatomic.store_u64(&c.heard, u64(sx_now_ms()))
		time.sleep(100 * time.millisecond)
	}
	passes := stdatomic.load_u64(&sx_sweep_trace_passes) - passes0
	C.fflush(C.stderr)
	C.dup2(saved, 2)
	f.close()
	said := os.read_file(errf) or { '' }
	os.rm(errf) or {}
	peer.close() or {}
	lines := said.split_into_lines().filter(it.contains('cx store-serve[xsp]'))
	println('tq196: ${lines.len} daemon lines in 3 s, ${passes} trace passes; ${lines}')
	assert !said.contains('#192 trace'), 'the daemon said a #192 trace line with CX_STORE_TRACE_192 unset: ${lines}'
	assert !said.contains('stream stalled'), 'a windowed stream waiting on its peer\'s credits is said as a stall (normal operation): ${lines}'
	assert !said.contains('pushed nothing'), 'the sweeper traced a credit-starved stream with the variable unset: ${lines}'
	assert !said.contains('writer silent'), 'the sweeper traced a writer waiting on credits with the variable unset: ${lines}'
	assert passes == 0, 'the sweeper ran ${passes} trace passes in 3 s with CX_STORE_TRACE_192 unset (want 0)'
	assert c.open, 'the connection was closed: its peer was heard every 100 ms'
}

fn test_the_experiment_arms_are_gone() {
	// CX_STORE_X192=bufs,nobatch switched the product's sockets and writer (#192 cause reads):
	// the batched write stays on whatever the environment says
	os.setenv('CX_STORE_X192', 'bufs,nobatch', true)
	defer {
		os.unsetenv('CX_STORE_X192')
	}
	assert sx_writer_batches(), 'CX_STORE_X192=nobatch still turns the batched write off'
}
