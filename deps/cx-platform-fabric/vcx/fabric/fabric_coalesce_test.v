module fabric

import code { NetHandle }
import net
import sync
import time

// cx-platform-fabric#11 (the transient rows' rate, 1 KB events to 10
// subscribers): every frame sent was a push on its connection's channel and
// every push signalled the writer's condition — 44 % of the publisher's reader
// thread was pthread_cond_signal (box-p, release d8c7b15a3, rate 16k events/s
// against NATS core's 134k), and the writer wrote each frame with its own
// write. A send wakes a writer only when it is parked; a writer that wakes
// writes everything queued in one write; and a reader with another whole
// frame already buffered holds its wakes until the last of them.

struct CoPair {
mut:
	l      &net.TcpListener
	client &net.TcpConn
	srv    &FabricServer
}

fn co_pair() !CoPair {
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
	return CoPair{
		l:      l
		client: client
		srv:    srv
	}
}

// co_read — everything the client end receives until `ms` pass with nothing
fn co_read(mut c net.TcpConn, ms int) string {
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

fn test_a_send_wakes_a_parked_writer_once_not_once_a_frame() {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:   1
		open: true
	}
	mut c := srv.conns[1] or { panic('no connection') }
	c.oq_idle = true // the writer is parked on its semaphore
	for i in 0 .. 3 {
		fs_send_locked(mut srv, 1, 'frame-${i}'.bytes())
	}
	assert c.oq.len == 3
	assert c.oq_sem.try_wait(), 'the parked writer was not woken'
	assert !c.oq_sem.try_wait(), 'the writer was woken more than once for three frames'
}

fn test_a_writer_writes_what_is_queued_in_one_write_and_in_order() {
	mut p := co_pair() or { panic(err) }
	mut c := p.srv.conns[1] or { panic('no connection') }
	p.srv.mu.lock()
	for i in 0 .. 5 {
		fs_send_locked(mut p.srv, 1, 'f${i};'.bytes())
	}
	p.srv.mu.unlock()
	spawn fs_conn_writer(mut p.srv, mut c)
	assert co_read(mut p.client, 300) == 'f0;f1;f2;f3;f4;'
	assert c.out_writes == 1, 'five queued frames took ${c.out_writes} writes'
	p.srv.mu.lock()
	fs_send_locked(mut p.srv, 1, 'f5;'.bytes())
	p.srv.mu.unlock()
	assert co_read(mut p.client, 300) == 'f5;', 'a frame sent to the parked writer was not written'
	p.srv.mu.lock()
	fs_close_conn_locked(mut p.srv, 1)
	p.srv.mu.unlock()
}

fn test_wakes_held_while_the_reader_has_another_frame_buffered_go_out_with_the_last() {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:   1
		open: true
	}
	mut c := srv.conns[1] or { panic('no connection') }
	c.oq_idle = true
	srv.wake_defer = true
	fs_send_locked(mut srv, 1, 'frame-1'.bytes())
	assert !c.oq_sem.try_wait(), 'a held wake reached the writer'
	srv.wake_defer = false
	fs_flush_wakes_locked(mut srv)
	assert c.oq_sem.try_wait(), 'the held wake was never posted'
	assert srv.wakes.len == 0
}

fn test_a_reader_knows_when_a_whole_frame_is_already_buffered() {
	// version(1) type(1) stream(8) flags(1) principal-len(2) principal payload-len(4) payload
	mut f := []u8{len: 13}
	f[0] = 1
	f[12] = 2
	f << 'ab'.bytes()
	f << [u8(0), 0, 0, 3]
	f << 'xyz'.bytes()
	mut h := &NetHandle{
		kind: 'socket'
	}
	assert !fs_frame_buffered(h)
	h.rbuf = f[..f.len - 1].clone()
	assert !fs_frame_buffered(h), 'a frame one byte short read as whole'
	h.rbuf = f.clone()
	assert fs_frame_buffered(h)
}

fn test_a_full_queue_still_closes_the_connection_as_wedged() {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:   1
		open: true
	}
	kib := []u8{len: 1024}
	for _ in 0 .. fs_out_cap_bytes / kib.len {
		fs_send_locked(mut srv, 1, kib)
	}
	mut c := srv.conns[1] or { panic('no connection') }
	assert c.open
	fs_send_locked(mut srv, 1, 'one more'.bytes())
	assert !c.open, 'a connection ${fs_out_cap_bytes} bytes behind was not closed'
}
