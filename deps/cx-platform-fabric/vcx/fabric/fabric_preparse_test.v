module fabric

import cx
import code { bus_attr, bus_str }
import sync

// cx-platform-fabric#11 (the transient rows' rate, 1 KB events to 10
// subscribers, lever 7 coalescing writer): the publisher's reader thread
// spent ~28 % in cx.parse of the request text and ~32 % in the writer wakes'
// pthread_cond_signal, both under srv.mu, the sequencer lock every other
// connection's verb turn waits on (box-p f11fp8 prof-C; ten publishers 31k
// events/s against NATS core's 320k). A text request frame is parsed by its
// reader before it takes srv.mu (fs_pre_parse), the turn dispatches the verb
// it was handed, and the writer wakes a turn holds are posted after the lock
// is let go (fs_take_wakes_locked, fs_post_wakes).

fn pp_frame(ftype string, text string, binary bool) cx.Element {
	mut attrs := [bus_attr('type', ftype), bus_attr('stream', '9')]
	if binary {
		attrs << bus_attr('binary', 'true')
	}
	return cx.Element{
		name:  'frame'
		attrs: attrs
		items: [
			cx.mk_element(cx.Element{
				name:  'payload'
				items: [bus_str(text)]
			}),
		]
	}
}

fn pp_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
	}
	return srv
}

fn pp_queued(mut srv FabricServer) []string {
	mut c := srv.conns[1] or { panic('no connection') }
	mut out := []string{}
	for {
		b := c.out_pop() or { break }
		out << b.bytestr()
	}
	return out
}

fn test_a_text_request_is_parsed_by_its_reader_before_the_lock() {
	p := fs_pre_parse(pp_frame('request', '[emit channel="c" [value 1]]', false))
	assert p.done && p.ok, 'a text request is parsed: ${p.err}'
	assert p.doc.elements.len == 1 && p.doc.elements[0].is_element()
	assert p.doc.elements[0].element().name == 'emit'
	bad := fs_pre_parse(pp_frame('request', '[emit channel="c"', false))
	assert bad.done && !bad.ok && bad.err != '', 'an unparseable request keeps its parse error'
	assert !fs_pre_parse(pp_frame('ping', '[emit]', false)).done, 'a ping is no request'
	assert !fs_pre_parse(pp_frame('request', '[emit]', true)).done, 'a binary request is refused by the turn, not parsed'
	assert !fs_pre_parse(cx.Element{
		name:  'frame'
		attrs: [bus_attr('type', 'request'), bus_attr('stream', '9')]
	}).done, 'a request with no payload is answered by the turn'
}

fn test_a_turn_handed_the_parse_dispatches_it_and_answers_as_the_turn_that_parses() {
	mut srv := pp_server()
	mut c := srv.conns[1] or { panic('no connection') }
	fe := pp_frame('request', '[emit channel="c"', false)
	srv.mu.lock()
	fs_reader_turn_locked(mut srv, mut c, fe)
	own := pp_queued(mut srv)
	fs_reader_turn_pre_locked(mut srv, mut c, fe, fs_pre_parse(fe))
	handed := pp_queued(mut srv)
	srv.mu.unlock()
	assert own.len == 1 && own[0].contains('E_FABRIC_WIRE: unparseable request payload'), '${own}'
	assert handed == own, 'the handed parse error answers byte for byte as the turn\'s own'
	// the turn dispatches the verb it was handed and parses nothing again
	srv.mu.lock()
	fs_reader_turn_pre_locked(mut srv, mut c, pp_frame('request', '[emit channel="c"', false),
		fs_pre_parse(pp_frame('request', '[nope-verb]', false)))
	got := pp_queued(mut srv)
	srv.mu.unlock()
	assert got.len == 1 && got[0].contains('unknown verb [nope-verb]'), 'the handed verb: ${got}'
}

fn test_the_writer_wakes_a_turn_holds_are_posted_after_the_lock() {
	mut srv := pp_server()
	mut c := srv.conns[1] or { panic('no connection') }
	c.oq_idle = true
	srv.mu.lock()
	srv.wake_defer = true
	fs_send_locked(mut srv, 1, 'frame'.bytes())
	srv.wake_defer = false
	assert !c.oq_sem.try_wait(), 'a held wake was posted under the lock'
	mut wakes := fs_take_wakes_locked(mut srv)
	srv.mu.unlock()
	assert wakes.len == 1 && srv.wakes.len == 0, 'the turn takes its wakes: ${wakes.len} / ${srv.wakes.len}'
	fs_post_wakes(mut wakes)
	assert c.oq_sem.try_wait(), 'the wake is posted once the lock is let go'
	assert !c.oq_sem.try_wait(), 'the wake is posted once'
}
