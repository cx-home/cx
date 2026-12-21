module fabric

import cx
import code { bus_attr }
import sync

// cx-platform-fabric#11 (memory with 100 subscribers): a connection's attach
// turns (M1 → M2, M3 → M4, the $xsp-auth calculus and the session layer's
// attach verification) run on a thread of their own that ends with the turn,
// never on the connection's reader thread. The reader thread lives as long as
// the connection; a turn run on it leaves the stack pages the calculus touched
// resident for that whole life. Read on the transient rows' memory part (110
// connections, release head 6f13e5b9d, vmmap): 104 reader stacks at 64 KB
// resident against 16 KB for every writer — ~48 KB a connection that only
// the two attach turns ever used.

fn at_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:   1
		open: true
	}
	return srv
}

// at_frame — a request frame on stream 0 with no payload: the dispatch
// answers it with an error frame
fn at_frame() cx.Element {
	return cx.Element{
		name:  'frame'
		attrs: [bus_attr('type', 'request'), bus_attr('stream', '0')]
	}
}

fn at_queued(mut srv FabricServer) []string {
	mut c := srv.conns[1] or { panic('no connection') }
	mut out := []string{}
	for {
		b := c.out_pop() or { break }
		out << b.bytestr()
	}
	return out
}

fn test_an_attach_turn_runs_on_a_thread_of_its_own() {
	mut srv := at_server()
	mut c := srv.conns[1] or { panic('no connection') }
	g_fs_attach_turn_tid = 0
	srv.mu.lock()
	fs_reader_turn_locked(mut srv, mut c, at_frame())
	srv.mu.unlock()
	assert g_fs_attach_turn_tid != 0, 'the attach turn did not run through fs_attach_turn'
	assert g_fs_attach_turn_tid != sync.thread_id(), 'the attach turn ran on the reader thread'
	got := at_queued(mut srv)
	assert got.len == 1 && got[0].contains('E_FABRIC_WIRE: request frame has no payload'), 'the turn answers as before: ${got}'
}

fn test_a_verb_turn_after_attach_runs_on_the_reader_thread() {
	mut srv := at_server()
	mut c := srv.conns[1] or { panic('no connection') }
	c.established = true
	g_fs_attach_turn_tid = 0
	srv.mu.lock()
	fs_reader_turn_locked(mut srv, mut c, cx.Element{
		name:  'frame'
		attrs: [bus_attr('type', 'ping'), bus_attr('stream', '5')]
	})
	srv.mu.unlock()
	assert g_fs_attach_turn_tid == 0, 'an established connection spawned a turn thread'
	got := at_queued(mut srv)
	assert got.len == 1, 'the ping is answered: ${got}'
}
