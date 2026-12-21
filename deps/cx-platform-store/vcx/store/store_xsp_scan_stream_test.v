module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import sync
import time

// store_xsp_scan_stream_test.v — cx-platform-store#55 (the path and geo rows): a path query's
// results ride their event frames while the scan runs, not after it. The query verb evaluated
// the whole scan before its first frame: on cx-platform-reference#22's 1,000,000-document store
// the path query (//doc[= $_/status "held"], 333,333 matches) and the geo query (a lat/lon box,
// 2,311 matches) scan every document — 17-25 s on box-2, past the client's 30 s per-frame budget
// on box-1 (s55d: both rows 'xsp query: stream timeout', every run). The client's budget is per
// frame (xcl_stream_ticks resets on progress), so a scan that streams its matches as it goes is
// bounded by the gap between two matches, not by the store's size.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn ss_server(h cx.Node) (&StoreXspServer, int) {
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{}
		ctx: ServeContext{
			mounts: {
				'main': h
			}
		}
	}
	srv.next_conn++
	id := srv.next_conn
	srv.conns[id] = &SxConn{
		id:          id
		out:         chan &SxOutFrame{cap: 1024}
		open:        true
		established: true
		mount:       'main'
	}
	return srv, id
}

fn ss_store(name string, n int, every int) cx.Node {
	caps_set_all()
	h := store_open_impl('mem://${name}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	for i in 0 .. n {
		st := if i % every == every / 2 { 'held' } else { 'open' }
		lat := if i % every == every / 2 { '15.000' } else { '1.000' }
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=d${i} lat=${lat} lon=${lat} [status ${st}] [title \'amber basin cedar delta\'] [body \'ember fjord grove heath inlet jetty\']]')]) or {
			panic('put: ${err}')
		}
		assert !is_err_value(r), render_canonical(r)
	}
	return h
}

struct SsRun {
mut:
	srv    &StoreXspServer = unsafe { nil }
	id     int
	req    cx.Element
	h      cx.Node
	done   u64
	end_us i64
}

fn ss_scan(mut run SsRun, sw time.StopWatch) {
	mut c := run.srv.conns[run.id] or { panic('no connection') }
	run.srv.mu.lock()
	sx_stream_start_locked(mut run.srv, mut c, 3, run.req, run.h)
	run.srv.mu.unlock()
	run.end_us = sw.elapsed().microseconds()
	run.done = 1
}

// one query: when its first frame reached the outbound queue, when the turn ended (µs), and the
// frames it sent (results, then the eos)
fn ss_query(h cx.Node, path string) (i64, i64, []string) {
	mut srv, id := ss_server(h)
	mut c := srv.conns[id] or { panic('no connection') }
	doc := cx.parse('[query path="${sw_msg_esc(path)}"]') or { panic('parse: ${err}') }
	mut run := &SsRun{
		srv: srv
		id:  id
		req: doc.elements[0].element()
		h:   h
	}
	sw := time.new_stopwatch()
	t := spawn ss_scan(mut run, sw)
	mut first_us := i64(-1)
	for run.done == 0 {
		if first_us < 0 && c.out.len > 0 {
			first_us = sw.elapsed().microseconds()
		}
		time.sleep(100 * time.microsecond)
	}
	t.wait()
	if first_us < 0 {
		first_us = run.end_us
	}
	mut frames := []string{}
	for _ in 0 .. 100_000 {
		mut b := []u8{}
		if !sx_out_try_pop(c, mut b) {
			break
		}
		frames << b.bytestr()
		sx_conn_wrote(mut srv, mut c)
	}
	return first_us, run.end_us, frames
}

fn ss_count(frames []string) (int, string) {
	mut results := 0
	mut eos := ''
	for t in frames {
		if t.contains('[eos count=') {
			eos = t[t.index('[eos count=') or { 0 }..].all_before(']') + ']'
		} else if t.contains('[result ') {
			results++
		}
	}
	return results, eos
}

fn test_a_path_query_streams_its_matches_while_it_scans_55() {
	n := 40_000
	h := ss_store('sx-scan-path', n, 400)
	path := '//doc[= \$_/status "held"]'
	first_us, end_us, frames := ss_query(h, path)
	results, eos := ss_count(frames)
	assert results == n / 400, '${results} results of ${n / 400}'
	assert eos == '[eos count=${n / 400}]', 'the stream ended `${eos}`'
	// the relation is the store's own, row for row, in order
	local := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query') }
	mut want := []string{}
	for r in local.element().items {
		want << sw_attr(r.element(), 'doc')
	}
	mut got := []string{}
	for t in frames {
		if t.contains('[result ') {
			got << t
		}
	}
	assert got.len == want.len
	for i, w in want {
		assert w != '' && got[i].contains(w), 'result ${i} is not the local query`s document ${w}'
	}
	assert end_us > 20_000, 'the scan of ${n} documents took ${end_us} µs: too short to read'
	assert first_us * 4 < end_us, 'the first result reached the connection at ${first_us} µs of a ${end_us} µs scan: the scan sends nothing until it ends (cx-platform-store#55)'
}

fn test_a_geo_box_streams_its_matches_while_it_scans_55() {
	n := 40_000
	h := ss_store('sx-scan-geo', n, 400)
	path := '//doc[and [>= \$_@lat 10] [< \$_@lat 20] [>= \$_@lon 10] [< \$_@lon 20]]'
	first_us, end_us, frames := ss_query(h, path)
	results, eos := ss_count(frames)
	assert results == n / 400, '${results} results of ${n / 400}'
	assert eos == '[eos count=${n / 400}]', 'the stream ended `${eos}`'
	assert end_us > 20_000, 'the scan of ${n} documents took ${end_us} µs: too short to read'
	assert first_us * 4 < end_us, 'the first result reached the connection at ${first_us} µs of a ${end_us} µs scan: the scan sends nothing until it ends (cx-platform-store#55)'
}

// a scan answering more results than the queue holds keeps the queue's room for replies while it
// runs, and the stream sends every result once the turn is over (the writer drains it)
fn test_a_streaming_scan_leaves_the_queue_room_and_sends_every_result_55() {
	n := 6000
	h := ss_store('sx-scan-many', n, 2)
	_, _, frames := ss_query(h, '//doc[= \$_/status "held"]')
	results, eos := ss_count(frames)
	assert results == n / 2, '${results} results of ${n / 2}'
	assert eos == '[eos count=${n / 2}]', 'the stream ended `${eos}`'
}

// an empty answer is a bare eos, and a path the evaluator refuses is an error frame, no eos
fn test_a_streaming_scan_ends_empty_or_refuses_as_before_55() {
	h := ss_store('sx-scan-none', 300, 400)
	_, _, frames := ss_query(h, '//doc[= \$_/status "lost"]')
	results, eos := ss_count(frames)
	assert results == 0 && eos == '[eos count=0]', '${results} results, `${eos}`'
	_, _, bad := ss_query(h, '//doc[[[')
	assert bad.len == 1 && bad[0].contains('CXER5012') && !bad[0].contains('[eos '), 'a refused path answered ${bad}'
}
