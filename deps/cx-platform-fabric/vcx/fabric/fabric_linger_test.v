module fabric

import code { NetHandle }
import net
import sync
import time

// cx-platform-fabric#11 (the transient rows' rate, 1 KB events to 10
// subscribers, box-p): with the coalescing writer (4081b95) the publisher's
// reader thread was still ~32 % pthread_cond_signal — a frame read takes at
// most 4 KiB ahead (three 1 KB events), so each subscriber's writer drained
// its queue, parked, and was woken again for the next three. A writer whose
// last take was more than one frame (a stream is flowing) lingers up to
// writer_linger_ns for more before it parks, and a send in that window wakes
// nothing; a writer whose take was one frame (a paced event) parks at once.

// li_pair — a fabric server whose connection 1 is one end of a loopback TCP
// pair (each _test.v builds alone: fabric_coalesce_test.v's co_pair is not here)
struct LiPair {
mut:
	l      &net.TcpListener
	client &net.TcpConn
	srv    &FabricServer
}

fn li_pair() !LiPair {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := l.addr()!
	mut client := net.dial_tcp(addr.str())!
	mut side := l.accept()!
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		handle:      &NetHandle{
			kind:      'socket'
			transport: 'tcp'
			is_open:   true
			conn:      side
		}
	}
	return LiPair{
		l:      l
		client: client
		srv:    srv
	}
}

// li_read — everything the client end receives until `ms` pass with nothing
fn li_read(mut c net.TcpConn, ms int) string {
	c.set_read_timeout(ms * time.millisecond)
	mut got := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
	}
	return got.bytestr()
}

// li_wait_writes — waits (at most 2 s) for the writer's `n`th write
fn li_wait_writes(c &FsConn, n i64) {
	t0 := time.sys_mono_now()
	for c.out_writes < n && time.sys_mono_now() - t0 < 2_000_000_000 {
		time.sleep(50 * time.microsecond)
	}
}

fn test_a_writer_that_took_a_flowing_stream_lingers_and_a_send_then_wakes_nothing() {
	mut p := li_pair() or { panic(err) }
	p.srv.writer_linger_ns = 2_000_000_000
	mut c := p.srv.conns[1] or { panic('no connection') }
	p.srv.mu.lock()
	fs_send_locked(mut p.srv, 1, 'f0;'.bytes())
	fs_send_locked(mut p.srv, 1, 'f1;'.bytes())
	p.srv.mu.unlock()
	spawn fs_conn_writer(mut p.srv, mut c)
	li_wait_writes(c, 1)
	p.srv.mu.lock()
	fs_send_locked(mut p.srv, 1, 'f2;'.bytes())
	p.srv.mu.unlock()
	assert li_read(mut p.client, 300) == 'f0;f1;f2;'
	assert c.oq_wakes == 0, 'a send while the writer lingered woke it (${c.oq_wakes} wakes)'
	p.srv.mu.lock()
	fs_close_conn_locked(mut p.srv, 1)
	p.srv.mu.unlock()
}

fn test_a_writer_that_took_one_frame_parks_at_once() {
	mut p := li_pair() or { panic(err) }
	p.srv.writer_linger_ns = 2_000_000_000
	mut c := p.srv.conns[1] or { panic('no connection') }
	p.srv.mu.lock()
	fs_send_locked(mut p.srv, 1, 'f0;'.bytes())
	p.srv.mu.unlock()
	spawn fs_conn_writer(mut p.srv, mut c)
	li_wait_writes(c, 1)
	t0 := time.sys_mono_now()
	for time.sys_mono_now() - t0 < 1_000_000_000 {
		c.oq_mu.lock()
		idle := c.oq_idle
		c.oq_mu.unlock()
		if idle {
			break
		}
		time.sleep(100 * time.microsecond)
	}
	assert time.sys_mono_now() - t0 < 500_000_000, 'a writer that wrote one frame lingered'
	p.srv.mu.lock()
	fs_send_locked(mut p.srv, 1, 'f1;'.bytes())
	p.srv.mu.unlock()
	assert li_read(mut p.client, 300) == 'f0;f1;'
	assert c.oq_wakes == 1, 'the parked writer was woken ${c.oq_wakes} times for one frame'
	p.srv.mu.lock()
	fs_close_conn_locked(mut p.srv, 1)
	p.srv.mu.unlock()
}
