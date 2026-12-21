module store

import code
import cx

// cx-platform-store#69 (box-1's 100 k cell, 11-14): with 10c0113's two frame-read counters gated
// (e9f938b) the ownership move's stall read 537 and 385 ms, then 2,968 ms with no steady-state
// samples beside a loading cell — the same signature as the runs that carried the counters. The
// store has five more process-global test counters written by every thread on the run path
// (store_doc_decodes on each write's index follow, store_order_prefix_reads on an index's prefix
// check, xcl_reply_text_parses and xsp_ow_body_parses on the client's wire, gad_text_parses on a
// wire read). No process counter is written while counting is off; a test that reads one turns
// store_counting on.
fn test_no_process_counter_moves_while_counting_is_off() {
	assert !store_counting, 'counting is off by default'
	c0 := [store_doc_decodes, store_order_prefix_reads, xcl_reply_text_parses, xsp_ow_body_parses,
		gad_text_parses, xsp_read_bufs_made, xsp_read_bytes_copied]
	// a write's index follow decodes its document
	_ := store_decode_doc('[doc id=a [status open]]')
	// an index's prefix check
	mut ms := &MemStore{}
	ms.doc_order = ['a', 'b']
	assert store_order_prefix_is(ms, 2, 'a', 'b')
	// a reply payload read by the parser
	b := sx_frame_text('reply', 7, '[get-result [doc id=a]]', false) or { panic('frame') }
	_ := xcl_frame_payload_node(code.xsp_decode_at(b, 0).element()) or { panic('payload') }
	// an object-wire request text (unparseable: answered before any connection)
	rb, _, _ := store_remote_parse('cx-store+xsp://127.0.0.1:1/c69/')
	t := &XspObjWireTransport{
		rb: rb
	}
	_, _, _ := t.send('get', '', '[unclosed')
	// a wire read's document text
	text := '[doc id=d2 [status held] [n 2]]'
	hash := cx.cx_text_hash(text) or { panic('hash: ${err}') }
	_ := gad_wire_doc(hash, text)
	// a frame read
	f1 := sx_frame_text('reply', 1, '[get-result [doc id=a]]', false) or { panic('f1') }
	mut h := code.NetHandle{}
	h.rbuf << f1
	st, _ := xsp_read_frame(mut h, 1 << 20)
	assert st == .frame
	c1 := [store_doc_decodes, store_order_prefix_reads, xcl_reply_text_parses, xsp_ow_body_parses,
		gad_text_parses, xsp_read_bufs_made, xsp_read_bytes_copied]
	names := ['store_doc_decodes', 'store_order_prefix_reads', 'xcl_reply_text_parses',
		'xsp_ow_body_parses', 'gad_text_parses', 'xsp_read_bufs_made', 'xsp_read_bytes_copied']
	mut moved := []string{}
	for i, n in names {
		if c1[i] != c0[i] {
			moved << '${n} +${c1[i] - c0[i]}'
		}
	}
	assert moved.len == 0, 'process counters written with counting off: ${moved.join(', ')}'
}
