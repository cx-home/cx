// cxnet_test.v — the in-module tests of cx-platform-net's V module (`module cxnet`).
//
// RS-24 (owner D28a, #1591): vcx/platform's one V package split by product,
// and a test that reaches a product's private internals moves with the
// product. The sections below are carried byte-for-byte from the platform
// umbrellas that held them (the `// ── source:` stamp names each original file,
// as the umbrellas do). The #705 content-type pins at the end followed with
// xap's split, when platform_misc_umbrella_test.v gave up its last non-store
// sections; their calls read content_type_for bare, in-module here.

module cxnet

import code { ClosureTable, mk_closure_sentinel }
import cx
import os
import sync

// ── source: vcx/platform/serve_file_fastpath_test.v ──
// Verifies the static-file fast-path DETECTION (static_serve_file_spec) only
// fires for a bare `[$serve-file]` / `[$serve-file "PATH"]` resource body and
// never for anything that would behave differently through the eval path.
// End-to-end byte correctness of the served responses is covered by
// v08_http_service_real_socket_test.v (which now routes through the fast path).

fn sf_call(args []cx.ProgramNode) cx.ProgramNode {
	return cx.program_call(cx.ProgramCallFields{
		name: 'serve-file'
		args: args
	})
}

fn str_lit(s string) cx.ProgramNode {
	return cx.program_literal(cx.ProgramLiteralFields{
		kind:    .string_lit
		str_val: s
	})
}

// #1058 T1.8 (RULED: 1058-T1.8-a): the Content-Type FALLBACK lives in the WIRE
// layer, once. A response that declares no type — a handler's [response] or a
// built-in refusal, the static-file builtin's included — takes the service's
// declared `[default-headers Content-Type=…]`; `text/plain; charset=utf-8` only
// when neither declares one AND the body is non-empty. Before this ruling
// `mk_serve_response` stamped `text/plain` itself, and because a response
// header beats a service default in `cx_response_to_wire`, a JSON `[$serve-file]`
// service answered `text/plain` on a missing file — T1.7's defect one path over.
// Pure: no socket; the raw-bytes pair for the same rule is in
// vcx/tests/http_service_real_socket_test.v.
fn ct_of(w WireResp) []string {
	mut out := []string{}
	for h in w.headers {
		if h.name.to_lower() == 'content-type' {
			out << h.value
		}
	}
	return out
}

fn test_wire_content_type_fallback_is_the_wire_layers_1058_t18() {
	json_default := [
		cx.new_attribute('Content-Type', cx.sv_of('application/json'), cx.AttributeMeta{
			data_type: ?string(none) }),
	]
	// 1. the static-file builtin's own 404 takes the service's declared type —
	//    exactly once (the duplicate is the half a map-shaped reader cannot see).
	w404 := cx_response_to_wire(mk_serve_response(404, '', 'not found: /missing.json'), json_default)
	assert ct_of(w404) == ['application/json'], 'a JSON service\'s static-file 404 must carry the declared type once, got ${ct_of(w404)}'
	// 2. with no declaration the fallback stays text/plain — exactly once.
	wplain := cx_response_to_wire(mk_serve_response(404, '', 'not found: /missing.txt'), [])
	assert ct_of(wplain) == ['text/plain; charset=utf-8'], 'a declaration-free static-file 404 keeps text/plain, got ${ct_of(wplain)}'
	// 3. a resolved MIME type still wins over the service default.
	wcss := cx_response_to_wire(mk_serve_response(200, 'text/css', 'a{}'), json_default)
	assert ct_of(wcss) == ['text/css'], 'the resolved MIME type must beat the default, got ${ct_of(wcss)}'
	// 4. an EMPTY body grows no media type: a 204-shaped handler response with
	//    no declared type and no defaults leaves the wire without Content-Type.
	w204 := cx_response_to_wire(cx.mk_element(cx.Element{
		name:  'response'
		attrs: [cx.new_attribute('status', cx.sv_of(i64(204)), cx.AttributeMeta{ data_type: ?string('int') })]
	}), [])
	assert ct_of(w204).len == 0, 'an empty body must not grow a Content-Type, got ${ct_of(w204)}'
	// 5. a handler [response] with a body and no declared type, on a service with
	//    no defaults, now carries text/plain — the one behavior 1058-T1.8-a DELETES
	//    is the header-less wire this shape used to produce.
	wbody := cx_response_to_wire(cx.mk_element(cx.Element{
		name:  'response'
		attrs: [cx.new_attribute('status', cx.sv_of(i64(200)), cx.AttributeMeta{ data_type: ?string('int') })]
		items: [cx.mk_element(cx.Element{
			name:  'body'
			items: [cx.mk_scalar_node(cx.ScalarNode{ value: cx.sv_of('hi'), data_type: cx.ScalarType.string_type })]
		})]
	}), [])
	assert ct_of(wbody) == ['text/plain; charset=utf-8'], 'a typed-nothing body must take the wire fallback, got ${ct_of(wbody)}'
}

fn test_detects_bare_serve_file() {
	no_cl := ClosureTable{}
	no_bn := map[string]cx.Node{}

	// `[$serve-file]` → no-literal spec.
	spec0 := static_serve_file_spec(sf_call([]cx.ProgramNode{}), no_cl, no_bn) or {
		assert false, 'bare [\$serve-file] should be detected'
		return
	}
	assert spec0.has_literal == false

	// `[$serve-file "index.html"]` → literal spec.
	spec1 := static_serve_file_spec(sf_call([str_lit('index.html')]), no_cl, no_bn) or {
		assert false, 'literal [\$serve-file "index.html"] should be detected'
		return
	}
	assert spec1.has_literal == true
	assert spec1.literal == 'index.html'
}

fn test_rejects_non_static_bodies() {
	no_cl := ClosureTable{}
	no_bn := map[string]cx.Node{}

	// A different builtin call → not a serve-file.
	if _ := static_serve_file_spec(cx.program_call(cx.ProgramCallFields{ name: 'concat' }), no_cl, no_bn) {
		assert false, 'non-serve-file call must not be detected'
	}

	// serve-file with a `!`/`?` postfix → slow path (conservative).
	if _ := static_serve_file_spec(cx.program_call(cx.ProgramCallFields{ name: 'serve-file', must_succeed: true }),
		no_cl, no_bn) {
		assert false, '[\$serve-file]! must not be fast-pathed'
	}
	if _ := static_serve_file_spec(cx.program_call(cx.ProgramCallFields{ name: 'serve-file', fallible: true }),
		no_cl, no_bn) {
		assert false, '[\$serve-file]? must not be fast-pathed'
	}

	// More than one arg, or a non-literal arg → slow path.
	if _ := static_serve_file_spec(sf_call([str_lit('a'), str_lit('b')]), no_cl, no_bn) {
		assert false, 'multi-arg serve-file must not be fast-pathed'
	}
	non_lit := cx.program_call(cx.ProgramCallFields{ name: 'request-path' })
	if _ := static_serve_file_spec(sf_call([non_lit]), no_cl, no_bn) {
		assert false, 'serve-file with a computed arg must not be fast-pathed'
	}

	// A non-call body (e.g. an element literal) → not a serve-file.
	if _ := static_serve_file_spec(cx.program_literal(cx.ProgramLiteralFields{ kind: .cx_element, name: 'response' }),
		no_cl, no_bn) {
		assert false, 'non-call body must not be detected'
	}
}

// serve_file_outcome honors use_cache: default off stores nothing (always
// reads fresh — no staleness, no memory); opt-in populates + revalidates.
fn test_cache_opt_in_default_off() {
	dir := os.join_path(os.vtmp_dir(), 'cx_serve_cache_test_${os.getpid()}')
	os.mkdir_all(dir) or {
		assert false, 'mkdir failed: ${err}'
		return
	}
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'f.txt'), 'BODY-A') or {
		assert false, 'write failed: ${err}'
		return
	}

	// Isolate this file's key from any other test's cache state.
	key := os.join_path(dir, 'f.txt')
	mut c := serve_file_cache()
	c.lock.lock()
	c.m.delete(key)
	c.lock.unlock()

	// use_cache = false → correct body, but NOTHING cached.
	o_off := serve_file_outcome('f.txt', dir, false)
	assert o_off.status == 200
	assert o_off.body == 'BODY-A'
	c.lock.rlock()
	cached_off := key in c.m
	c.lock.runlock()
	assert !cached_off, 'cache OFF must not store an entry'

	// use_cache = true → body cached; a second call is a hit.
	o_on := serve_file_outcome('f.txt', dir, true)
	assert o_on.status == 200
	assert o_on.body == 'BODY-A'
	c.lock.rlock()
	cached_on := key in c.m
	c.lock.runlock()
	assert cached_on, 'cache ON must store an entry'
}

fn test_respects_shadowing() {
	// serve-file shadowed by a closure-valued binding → must NOT fast-path
	// (the eval path would invoke the user closure, not the builtin).
	mut bn := map[string]cx.Node{}
	bn['serve-file'] = mk_closure_sentinel('user-serve-file')
	if _ := static_serve_file_spec(sf_call([]cx.ProgramNode{}), ClosureTable{}, bn) {
		assert false, 'closure-shadowed serve-file must not be fast-pathed'
	}
}

// ── source: vcx/platform/store_grpc_h2_test.v ──
// store_grpc_h2_test.v — HTTP/2 frame codec (brick 3a). Pure, deterministic.

fn test_h2_frame_header_roundtrip() {
	f := H2Frame{
		typ:       h2_headers
		flags:     h2_flag_end_headers | h2_flag_end_stream
		stream_id: 5
		payload:   [u8(1), 2, 3, 4]
	}
	mut r := H2FrameReader{}
	r.feed(h2_frame_encode(f))
	got := r.next() or { panic('frame') }
	assert got.typ == h2_headers
	assert got.has_flag(h2_flag_end_headers)
	assert got.has_flag(h2_flag_end_stream)
	assert got.stream_id == 5
	assert got.payload == [u8(1), 2, 3, 4]
}

fn test_h2_reserved_bit_cleared() {
	// the high bit of the stream-id word is reserved and must be masked off.
	f := H2Frame{
		typ:       h2_data
		stream_id: 0x80000003
	}
	mut r := H2FrameReader{}
	r.feed(h2_frame_encode(f))
	got := r.next() or { panic('frame') }
	assert got.stream_id == 3, 'reserved bit must be cleared: ${got.stream_id}'
}

fn test_h2_multi_frame_and_partial() {
	mut buf := []u8{}
	buf << h2_frame_encode(H2Frame{
		typ:     h2_data
		payload: 'aa'.bytes()
	})
	buf << h2_frame_encode(H2Frame{
		typ:     h2_data
		payload: 'bbbb'.bytes()
	})
	mut r := H2FrameReader{}
	// feed in two arbitrary chunks straddling a frame boundary
	r.feed(buf[..5])
	if _ := r.next() {
		assert false, 'partial header must not yield'
	}
	r.feed(buf[5..])
	a := r.next() or { panic('a') }
	b := r.next() or { panic('b') }
	assert a.payload.bytestr() == 'aa'
	assert b.payload.bytestr() == 'bbbb'
	assert r.pending() == 0
}

fn test_h2_settings_roundtrip() {
	settings := [
		H2Setting{h2_settings_max_concurrent_streams, 128},
		H2Setting{h2_settings_initial_window_size, 1048576},
	]
	frame := h2_settings_frame(settings)
	assert frame.typ == h2_settings
	assert frame.stream_id == 0
	parsed := h2_parse_settings(frame.payload) or { panic('parse') }
	assert parsed.len == 2
	assert parsed[0].id == h2_settings_max_concurrent_streams && parsed[0].value == 128
	assert parsed[1].id == h2_settings_initial_window_size && parsed[1].value == 1048576
}

fn test_h2_settings_malformed_length() {
	if _ := h2_parse_settings([u8(0), 1, 2]) { // 3 bytes, not a multiple of 6
		assert false, 'malformed SETTINGS length must be rejected'
	}
}

fn test_h2_settings_ack() {
	ack := h2_settings_ack()
	assert ack.typ == h2_settings
	assert ack.has_flag(h2_flag_ack)
	assert ack.payload.len == 0
}

fn test_h2_control_frames() {
	wu := h2_window_update(0, 65535)
	assert wu.typ == h2_window_update && wu.payload.len == 4

	rst := h2_rst_stream(7, 0)
	assert rst.typ == h2_rst_stream && rst.stream_id == 7 && rst.payload.len == 4

	ga := h2_goaway(9, 0)
	assert ga.typ == h2_goaway && ga.payload.len == 8

	pa := h2_ping_ack('12345678'.bytes())
	assert pa.typ == h2_ping && pa.has_flag(h2_flag_ack) && pa.payload.bytestr() == '12345678'
}

fn test_h2_preface_constant() {
	// the exact RFC 7540 §3.5 client preface octets.
	assert h2_preface == 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'
	assert h2_preface.len == 24
}

// ── source: vcx/platform/store_grpc_hpack_test.v ──
// store_grpc_hpack_test.v — HPACK core (brick 3b): integer + literal string +
// dynamic table + RFC 7541 Appendix C (literal) examples. Huffman is the next
// sub-brick; here we assert it fails honestly rather than guessing.

fn b(bytes ...u8) []u8 {
	return bytes
}

fn test_hpack_integer_roundtrip() {
	for prefix in [5, 7] {
		for v in [0, 1, 10, 30, 31, 127, 128, 1337, 100000] {
			mut out := []u8{}
			hpack_encode_integer(mut out, v, prefix, 0)
			got, p := hpack_decode_integer(out, 0, prefix) or { panic('decode ${v}/${prefix}') }
			assert got == v, 'int ${v} prefix ${prefix} -> ${got}'
			assert p == out.len
		}
	}
}

// RFC 7541 C.2.4 — Indexed Header Field (:method GET = static index 2 → 0x82).
fn test_hpack_indexed_static() {
	mut d := new_hpack_decoder(4096)
	hs := d.decode(b(0x82)) or { panic('decode') }
	assert hs.len == 1
	assert hs[0].name == ':method' && hs[0].value == 'GET'
}

// RFC 7541 C.2.2 — Literal without Indexing (:path /sample/path).
fn test_hpack_literal_without_indexing() {
	mut block := [u8(0x04), 0x0c] // 0x04 = literal w/o indexing, name index 4 (:path)
	block << '/sample/path'.bytes() // 12 bytes = 0x0c
	mut d := new_hpack_decoder(4096)
	hs := d.decode(block) or { panic('decode') }
	assert hs.len == 1
	assert hs[0].name == ':path' && hs[0].value == '/sample/path'
	assert d.dyn.len == 0, 'literal-without-indexing must not touch the dynamic table'
}

// RFC 7541 C.2.1 — Literal with Incremental Indexing, new name (custom-key:
// custom-header) → also inserted into the dynamic table.
fn test_hpack_literal_incremental_new_name() {
	mut block := [u8(0x40), 0x0a] // literal w/ incremental indexing, name index 0
	block << 'custom-key'.bytes() // 10
	block << u8(0x0d)
	block << 'custom-header'.bytes() // 13
	mut d := new_hpack_decoder(4096)
	hs := d.decode(block) or { panic('decode') }
	assert hs.len == 1
	assert hs[0].name == 'custom-key' && hs[0].value == 'custom-header'
	assert d.dyn.len == 1, 'incremental indexing must insert into the dynamic table'
	// the new entry is now addressable at index 62 (most recent)
	got := d.at(62) or { panic('dyn at 62') }
	assert got.name == 'custom-key' && got.value == 'custom-header'
}

// RFC 7541 C.3.1 — a full (literal, non-Huffman) request header set.
fn test_hpack_full_request_c31() {
	mut block := [u8(0x82), 0x86, 0x84, 0x41, 0x0f] // GET, http, /, :authority(idx1)+literal
	block << 'www.example.com'.bytes() // 15 = 0x0f
	mut d := new_hpack_decoder(4096)
	hs := d.decode(block) or { panic('decode') }
	assert hs.len == 4
	assert hs[0].name == ':method' && hs[0].value == 'GET'
	assert hs[1].name == ':scheme' && hs[1].value == 'http'
	assert hs[2].name == ':path' && hs[2].value == '/'
	assert hs[3].name == ':authority' && hs[3].value == 'www.example.com'
}

fn test_hpack_dynamic_table_eviction() {
	// max_size too small to hold two ~ (10+13+32)=55-byte entries → eviction.
	mut d := new_hpack_decoder(60)
	mut blk1 := [u8(0x40), 0x0a]
	blk1 << 'custom-key'.bytes()
	blk1 << u8(0x0d)
	blk1 << 'custom-header'.bytes()
	d.decode(blk1) or { panic('1') }
	assert d.dyn.len == 1
	// insert a second entry → the first is evicted (table holds only one ~55B entry)
	mut blk2 := [u8(0x40), 0x09]
	blk2 << 'other-key'.bytes() // 9
	blk2 << u8(0x05)
	blk2 << 'other'.bytes() // 5
	d.decode(blk2) or { panic('2') }
	assert d.dyn.len == 1, 'older entry must be evicted; dyn=${d.dyn.len}'
	assert (d.at(62) or { panic('x') }).name == 'other-key'
}

fn test_hpack_encode_roundtrip() {
	headers := [
		HpackHeader{':status', '200'},
		HpackHeader{'content-type', 'application/grpc'},
		HpackHeader{'grpc-status', '0'},
	]
	mut d := new_hpack_decoder(4096)
	got := d.decode(hpack_encode_header_list(headers)) or { panic('decode') }
	assert got.len == 3
	assert got[0].name == ':status' && got[0].value == '200'
	assert got[1].name == 'content-type' && got[1].value == 'application/grpc'
	assert got[2].name == 'grpc-status' && got[2].value == '0'
}

fn test_hpack_huffman_value_decodes() {
	// RFC 7541 C.4.1: literal w/ incremental indexing, name index 1 (:authority),
	// Huffman-coded value (0x8c = H-bit + len 12) "www.example.com".
	mut block := [u8(0x41), 0x8c, 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90,
		0xf4, 0xff]
	mut d := new_hpack_decoder(4096)
	hs := d.decode(block) or { panic('decode huffman header: ${err}') }
	assert hs.len == 1
	assert hs[0].name == ':authority'
	assert hs[0].value == 'www.example.com'
}

// ── source: vcx/platform/store_grpc_huffman_test.v ──
// store_grpc_huffman_test.v — HPACK Huffman decode (brick 3b-huffman) validated
// against the RFC 7541 Appendix C.4/C.6 examples (canonical byte sequences →
// exact strings) plus a structural prefix-free / completeness check of the trie.

fn hb(bytes ...u8) []u8 {
	return bytes
}

// The trie must be a complete, prefix-free code: exactly 256 leaves, and no
// symbol node also has children (no code is a prefix of another). This catches
// any table transcription collision regardless of the example coverage.
fn huff_first_descendant_sym(nodes []HuffNode, start int) int {
	mut stack := [start]
	for stack.len > 0 {
		i := stack.pop()
		for b in 0 .. 2 {
			c := nodes[i].child[b]
			if c != -1 {
				if nodes[c].sym >= 0 {
					return nodes[c].sym
				}
				stack << c
			}
		}
	}
	return -1
}

fn test_huffman_trie_prefix_free_and_complete() {
	t := hpack_huff_trie()
	mut leaves := 0
	for idx, n in t.nodes {
		if n.sym >= 0 {
			leaves++
			if n.child[0] != -1 || n.child[1] != -1 {
				desc := huff_first_descendant_sym(t.nodes, idx)
				assert false, 'sym ${n.sym} (code 0x${hpack_huff_code[n.sym].hex()}/${hpack_huff_nbits[n.sym]}) is a prefix of sym ${desc} (code 0x${hpack_huff_code[desc].hex()}/${hpack_huff_nbits[desc]})'
			}
		}
	}
	assert leaves == 256, 'expected 256 symbols, got ${leaves}'
}

fn test_huffman_rfc_c4_examples() {
	// C.4.1 — "www.example.com"
	assert hpack_huffman_decode(hb(0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90,
		0xf4, 0xff))? == 'www.example.com'
	// C.4.2 — "no-cache"
	assert hpack_huffman_decode(hb(0xa8, 0xeb, 0x10, 0x64, 0x9c, 0xbf))? == 'no-cache'
	// C.4.3 — "custom-key" / "custom-value"
	assert hpack_huffman_decode(hb(0x25, 0xa8, 0x49, 0xe9, 0x5b, 0xa9, 0x7d, 0x7f))? == 'custom-key'
	assert hpack_huffman_decode(hb(0x25, 0xa8, 0x49, 0xe9, 0x5b, 0xb8, 0xe8, 0xb4, 0xbf))? == 'custom-value'
}

fn test_huffman_rfc_c6_examples() {
	// C.6.1 response field values
	assert hpack_huffman_decode(hb(0x64, 0x02))? == '302'
	assert hpack_huffman_decode(hb(0xae, 0xc3, 0x77, 0x1a, 0x4b))? == 'private'
	assert hpack_huffman_decode(hb(0x9d, 0x29, 0xad, 0x17, 0x18, 0x63, 0xc7, 0x8f, 0x0b, 0x97,
		0xc8, 0xe9, 0xae, 0x82, 0xae, 0x43, 0xd3))? == 'https://www.example.com'
	// the C.6.1 date value
	assert hpack_huffman_decode(hb(0xd0, 0x7a, 0xbe, 0x94, 0x10, 0x54, 0xd4, 0x44, 0xa8, 0x20,
		0x05, 0x95, 0x04, 0x0b, 0x81, 0x66, 0xe0, 0x82, 0xa6, 0x2d, 0x1b, 0xff))? == 'Mon, 21 Oct 2013 20:13:21 GMT'
}

fn test_huffman_empty() {
	assert hpack_huffman_decode([]u8{})? == ''
}

fn test_huffman_invalid_padding_errors() {
	// all-zero bytes are not valid EOS padding (padding must be 1-bits) → error.
	if _ := hpack_huffman_decode(hb(0x00)) {
		assert false, 'zero padding must not decode'
	}
	// a full byte of 1s is >7 bits of padding → error.
	if _ := hpack_huffman_decode(hb(0xff, 0xff, 0xff, 0xff)) {
		assert false, 'over-long all-ones (EOS-ish) must not decode'
	}
}

// ── #705 — serve-file recognises CX's own formats ─────────────────────
//
// POST-APPLY umbrella addition to platform_misc_umbrella_test.v, moved here
// with net's other in-module tests by RS-24 (content_type_for is net's).
//
// `[$http:serve-file 'doc.cx']` handed out application/octet-stream: the
// mime table knew html, json, wasm, woff2 — and not one CX format. The
// engine failed to recognise its own data format over the wire.
//
// `application/cx`, never `text/cx`: a `text/*` intermediary may
// normalize line endings, and that corrupts a content address (the
// media-type ruling, grammar_lexicon_review §5).
fn test_content_type_knows_the_cx_formats() {
	assert content_type_for('doc.cx') == 'application/cx'
	assert content_type_for('corpus.cxd') == 'application/cx'
	assert content_type_for('schema.cxs') == 'application/cx'
	// case-insensitive, like every other row
	assert content_type_for('DOC.CX') == 'application/cx'
}

fn test_content_type_cx_is_not_a_text_subtype() {
	// Pinned as its own case because the REASON is the rule: a text/*
	// subtype invites charset / line-ending normalization by
	// intermediaries, which moves the content address.
	for name in ['doc.cx', 'corpus.cxd', 'schema.cxs'] {
		ct := content_type_for(name)
		assert !ct.starts_with('text/'), '${name} → ${ct}: CX must never be served as a text/* subtype'
	}
}

fn test_content_type_unknown_still_falls_back() {
	// The boundary: adding the CX rows must not turn the table into a
	// guesser for everything else.
	assert content_type_for('archive.zzz') == 'application/octet-stream'
	assert content_type_for('noextension') == 'application/octet-stream'
}

// cx-platform-net#13: the dispatch queue's depth is read enqueue cursor first,
// dequeue cursor second, so pops landing between the two loads leave the
// dequeue value past the enqueue value read. The depth is then 0 (the race
// under-counts), not the unsigned wrap (~2^64) that made try_push shed 503
// with the queue nearly empty.
fn test_dispatch_depth_never_wraps() {
	enq0 := cx_disp_enq_pad[0]
	deq0 := cx_disp_deq_pad[0]
	defer {
		cx_disp_enq_pad[0] = enq0
		cx_disp_deq_pad[0] = deq0
	}
	cx_disp_enq_pad[0] = 1000
	cx_disp_deq_pad[0] = 1003 // three pops overtook the stale enqueue read
	assert cx_disp_depth() == 0
	cx_disp_enq_pad[0] = 1003
	cx_disp_deq_pad[0] = 1000
	assert cx_disp_depth() == 3
	cx_disp_enq_pad[0] = 7
	cx_disp_deq_pad[0] = 7
	assert cx_disp_depth() == 0
}

// cx-private#1869: by default (and with CX_HTTP_QUEUE=conns) the queue's
// capacity is the connection capacity — jobs past the ring wait in the spill, FIFO, instead
// of being shed 503 (4,000 keep-alive connections shed 1,204 of 300,000 at
// the 1,024-slot ring). Here: a 2-slot ring, a logical capacity of 6. Seven
// pushes admit six — two in the ring, four spilled — and the seventh sheds;
// once a job has spilled, a push spills too even after the ring frees, and
// the pops come back in push order across both. An explicit CX_HTTP_QUEUE
// (spill off) keeps the old contract: the ring's capacity is the bound.
fn spill_test_reset(spill bool, qcap u64) {
	cx_disp_ring = []DispatchSlot{len: 2}
	for i in 0 .. 2 {
		cx_disp_ring[i].seq = u64(i)
	}
	cx_disp_qmask = 1
	cx_disp_enq_pad[0] = 0
	cx_disp_deq_pad[0] = 0
	cx_disp_qcap = qcap
	cx_disp_spill_on = spill
	cx_disp_spill = []DispatchJob{}
	cx_disp_spill_hd = 0
	cx_disp_spill_n = 0
	cx_disp_spill_deq = 0
	cx_disp_spill_mu = sync.new_mutex()
}

fn test_dispatch_queue_spills_past_the_ring_in_order() {
	ring0 := cx_disp_ring.clone()
	qmask0, enq0, deq0, qcap0 := cx_disp_qmask, cx_disp_enq_pad[0], cx_disp_deq_pad[0], cx_disp_qcap
	defer {
		cx_disp_ring = ring0.clone()
		cx_disp_qmask = qmask0
		cx_disp_enq_pad[0] = enq0
		cx_disp_deq_pad[0] = deq0
		cx_disp_qcap = qcap0
		cx_disp_spill_on = false
		cx_disp_spill = []DispatchJob{}
		cx_disp_spill_hd = 0
		cx_disp_spill_n = 0
	}
	spill_test_reset(true, 6)
	for i in 0 .. 6 {
		assert cx_disp_try_push(DispatchJob{ fd: 100 + i }), 'push ${i} of 6 was shed with room in the queue'
	}
	assert cx_disp_depth() == 6
	assert cx_disp_spill_n == 4
	assert !cx_disp_try_push(DispatchJob{ fd: 999 }), 'a push past the logical capacity was admitted'
	mut job := DispatchJob{}
	assert cx_disp_try_pop(mut job) && job.fd == 100
	// the ring has a free slot now, but jobs wait in the spill: FIFO says spill
	assert cx_disp_try_push(DispatchJob{ fd: 106 })
	assert cx_disp_spill_n == 5
	mut got := []int{}
	for cx_disp_try_pop(mut job) {
		got << job.fd
	}
	assert got == [101, 102, 103, 104, 105, 106], 'pops out of push order: ${got}'
	assert cx_disp_depth() == 0
	assert cx_disp_spill_deq == 5
	// explicit CX_HTTP_QUEUE: no spill, the bound is exact
	spill_test_reset(false, 2)
	assert cx_disp_try_push(DispatchJob{ fd: 1 })
	assert cx_disp_try_push(DispatchJob{ fd: 2 })
	assert !cx_disp_try_push(DispatchJob{ fd: 3 }), 'an explicit queue bound admitted past itself'
	assert cx_disp_spill_n == 0
}

// cx-private#1869 (the owner's ruling of 2026-10-21, the Python bar governs):
// the default queue is the SPILL — every open connection's request waits, none
// is shed 503 below the connection capacity. An integer is the exact bound
// (the old contract, never a spill); `conns` names the default; anything else
// is the default.
fn test_dispatch_queue_default_is_the_spill_an_integer_is_the_bound() {
	qcap, spill := cx_disp_queue_config(none)
	assert qcap == 1024 && spill, 'unset CX_HTTP_QUEUE: got (${qcap}, ${spill}), want the spill'
	for v in ['', '0', '-3', 'unbounded', 'CONNS'] {
		q, sp := cx_disp_queue_config(v)
		assert q == 1024 && sp, 'CX_HTTP_QUEUE=${v}: got (${q}, ${sp}), want the default (the spill)'
	}
	q1, s1 := cx_disp_queue_config('1')
	assert q1 == 1 && !s1
	q2, s2 := cx_disp_queue_config('4096')
	assert q2 == 4096 && !s2
	q3, s3 := cx_disp_queue_config('conns')
	assert q3 == 1024 && s3, 'CX_HTTP_QUEUE=conns must turn the spill on'
	q4, s4 := cx_disp_queue_config(' conns ')
	assert q4 == 1024 && s4
}
