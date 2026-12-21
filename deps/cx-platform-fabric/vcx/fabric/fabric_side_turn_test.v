module fabric

import cx
import code { bus_str, is_err_value, render_canonical, xsp_decode_at, xsp_frame_octets }
import store
import sync

// cx-platform-fabric#11 (memory with 100 subscribers, the peak under ten
// publishers): a subscriber's connection runs two turns of the general path
// in its life — its subscribe and its unsubscribe — and its reader thread
// lives as long as the connection. Run on the reader, the decode of those two
// frames, the parse of their requests and the turns leave the reader holding
// a span of its own in every size class they touched, for that whole life
// (box-p, the collector's trace: 1,844 one-page spans carved in the one cycle
// 100 connections subscribe in; resident 8 MB with 110 connections attached,
// 20 MB once 100 of them hold a subscription, 30 MB after the next turns).
// A subscribe / unsubscribe frame is read and run on a thread of its own that
// ends with it — as the attach turns are (fabric_attach_turn_test.v) — the
// reader waiting, order and locking unchanged; every other frame runs on the
// reader as before.

fn st_server(name string) &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.cfg.grants['did:key:sub'] = [FabricGrant{
		action: 'publish'
		scope:  'bench/s'
	}, FabricGrant{
		action: 'observe'
		scope:  '*'
	}]
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://${name}'), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	assert !is_err_value(jn), render_canonical(jn)
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	srv.mounts['t'] = &FsMount{
		name:         'main'
		tenant:       't'
		journal_elem: jn
		fab_elem:     fb
		store_url:    'mem://${name}'
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		principal:   'did:key:sub'
		tenant:      't'
	}
	return srv
}

fn st_raw(stream int, text string) []u8 {
	return xsp_frame_octets(1, u64(stream), '', false, false, text.bytes()) or { panic(err) }
}

fn st_queued(mut srv FabricServer) []string {
	mut c := srv.conns[1] or { panic('no connection') }
	mut out := []string{}
	for {
		b := c.out_pop() or { break }
		out << b.bytestr()
	}
	return out
}

// st_turn — what the reader does with one frame: a side frame is read on a
// thread of its own (fs_side_read), any other here; then the turn
fn st_turn(mut srv FabricServer, raw []u8) {
	mut c := srv.conns[1] or { panic('no connection') }
	mut pre := FsPre{}
	mut fe := st_decode(raw)
	if fs_side_verb(raw) {
		sd := fs_side_read(raw)
		assert sd.st == 0, 'a side frame decodes: ${sd.st}'
		fe = sd.fe
		pre = sd.pre
	} else {
		pre = fs_pre_parse(fe)
	}
	srv.mu.lock()
	fs_reader_turn_pre_locked(mut srv, mut c, fe, pre)
	srv.mu.unlock()
}

fn st_decode(raw []u8) cx.Element {
	node := xsp_decode_at(raw.clone(), 0)
	assert node.is_element()
	return *node.element()
}

fn test_the_side_verbs_are_subscribe_and_unsubscribe() {
	assert fs_side_verb(st_raw(9, '[subscribe channel="bench/s" [pattern "m"]]'))
	assert fs_side_verb(st_raw(9, '[subscribe channel="bench/s" window=1 [pattern "m"]]'))
	assert fs_side_verb(st_raw(8, '[unsubscribe sub=7]'))
	assert !fs_side_verb(st_raw(100, '[emit channel="bench/s" [value [m i="1"]]]'))
	assert !fs_side_verb(st_raw(9, '[subscribers channel="bench/s"]')), 'a longer name is another verb'
	assert !fs_side_verb(st_raw(9, '[publish stream="s" [value 1]]'))
	assert !fs_side_verb(st_raw(9, '[sub'))
	// a frame that names its principal, a binary one, one of another type: the general path's
	with_pr := xsp_frame_octets(1, u64(9), 'did:key:sub', false, false, '[subscribe channel="bench/s" [pattern "m"]]'.bytes()) or {
		panic(err)
	}
	assert !fs_side_verb(with_pr)
	ping := xsp_frame_octets(6, u64(9), '', false, false, '[subscribe channel="bench/s"]'.bytes()) or { panic(err) }
	assert !fs_side_verb(ping), 'only a request frame is a side frame'
	assert !fs_side_verb([]u8{})
}

fn test_a_subscribe_and_its_unsubscribe_run_on_a_thread_of_their_own() {
	mut srv := st_server('side-turn-a')
	mut c := srv.conns[1] or { panic('no connection') }
	g_fs_side_turn_tid = 0
	st_turn(mut srv, st_raw(9, '[subscribe channel="bench/s" [pattern "m"]]'))
	assert g_fs_side_turn_tid != 0, 'the subscribe turn did not run through fs_side_turn'
	assert g_fs_side_turn_tid != sync.thread_id(), 'the subscribe turn ran on the reader thread'
	assert c.side_turns == 1
	got := st_queued(mut srv)
	assert got.len == 1 && got[0].contains('id='), 'the subscribe is answered as before: ${got}'
	assert srv.subs.len == 1, 'the subscription stands'
	mut sid := 0
	for k, _ in srv.subs {
		sid = k
	}
	g_fs_side_turn_tid = 0
	st_turn(mut srv, st_raw(8, '[unsubscribe sub=${sid}]'))
	assert g_fs_side_turn_tid != 0 && g_fs_side_turn_tid != sync.thread_id(), 'the unsubscribe turn ran on the reader thread'
	assert c.side_turns == 2
	got2 := st_queued(mut srv)
	assert got2.len == 1 && !got2[0].contains('E_'), 'the unsubscribe is answered as before: ${got2}'
}

fn test_any_other_turn_runs_on_the_reader_thread() {
	mut srv := st_server('side-turn-b')
	mut c := srv.conns[1] or { panic('no connection') }
	g_fs_side_turn_tid = 0
	st_turn(mut srv, st_raw(100, '[emit channel="bench/s" [value [m i="1"]]]'))
	assert g_fs_side_turn_tid == 0, 'an emit spawned a turn thread'
	assert c.side_turns == 0
	got := st_queued(mut srv)
	assert got.len == 1, 'the emit is answered: ${got}'
}

fn test_a_side_frame_that_does_not_decode_says_so() {
	mut raw := st_raw(9, '[subscribe channel="bench/s" [pattern "m"]]')
	assert fs_side_read(raw).st == 0
	raw[0] = 0x7f // no version of the framing
	assert fs_side_read(raw).st != 0
}
