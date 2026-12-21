module store

import code { el_attr_str, http_body_octets, is_err_value, mk_err, render_canonical, xsp_payload_value }
import cx
import math

// store_ft_wire.v — the store wire's `ft-search` op (store.md §6.4, §6.9;
// cx-platform-store#39): `[$ft:search-store]` on a `cx-store://` handle runs
// on the daemon, against the mount's own Index, and answers what a local
// search of the same documents answers.
//
//   request  [ft-search limit=N [query::bytes 0x…] [opts::bytes 0x…]?]
//            the [query …] element and, for search-store-with-opts, the
//            options map, each framed ast_bin (limit= is then unused)
//   reply    [ft-hits n=K [hits::bytes 0x…]]          the hit sequence, framed ast_bin
//
// The hits ride as one framed ast_bin value so every score, id and snippet
// field comes back exactly (no text round trip of a float). One request, one
// reply, on the XSP store profile (cx-store://, cx-store+xsp://) and the
// gRPC edge (`FtSearch`, the ObjWire carrier: the same request text in, the
// same reply text out). Read-class. A session bound below the mount's top
// class is refused CXER1149 by name (no class form yet, store.md §6.7).

// store_ft_wire_request is the request text for `q` (a [query …] element).
fn store_ft_wire_request(q cx.Node, f FtStoreSearch) string {
	o := if f.has_opts { ' [opts::bytes 0x${sxj_image(f.opts)}]' } else { '' }
	return '[ft-search limit=${f.limit} form=packed [query::bytes 0x${sxj_image(q)}]${o}]'
}

// store_ft_wire_answer runs one `ft-search` request against the mount
// `local`: the search a local [$ft:search-store] runs there. A malformed
// request is CXER5011 (the wire's body fault); a refusal of the search is
// its own err value, verbatim.
fn store_ft_wire_answer(local cx.Node, req cx.Element) cx.Node {
	q := sxj_decode_value(req, 'query') or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: ft-search needs a [query::bytes 0x…] child (framed ast_bin)')
	}
	ls := req.attr('limit')
	digits := if ls.starts_with('-') { ls[1..] } else { ls }
	if digits == '' || !digits.bytes().all(it.is_digit()) {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: ft-search needs limit=N, an integer — got `${ls}`')
	}
	if opts := sxj_decode_value(req, 'opts') {
		return ft_search_store_with_opts([local, q, opts]) or {
			mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: ft-search failed')
		}
	}
	return ft_search_store([local, q, cx.mk_int(ls.i64())]) or {
		mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: ft-search failed')
	}
}

// store_ft_wire_reply is the reply text for the hits `r`: the packed rows
// when the request asked for them (form=packed) and every hit is a plain
// result row, else the hit sequence as one framed ast_bin value.
fn store_ft_wire_reply(r cx.Node, packed bool) string {
	n := if r.is_element() { r.element().items.len } else { 0 }
	if packed {
		if b := store_ft_pack(r) {
			return '[ft-hits n=${n} form=packed [packed::bytes 0x${b.hex()}]]'
		}
	}
	return '[ft-hits n=${n} [hits::bytes 0x${sxj_image(r)}]]'
}

// store_ft_pack writes the hit rows (xsp_store_profile.md ft-search, form=
// packed): the count, then per row a flags byte (1 = it names its doc-index),
// its doc-id's length and bytes, its score's 8 bytes (IEEE 754 binary64,
// little-endian), its matches, and its doc-index when flagged — every value
// as a search built it, so the rows read back to the same result elements.
// none for a hit that is no such row (the caller sends the ast_bin form).
fn store_ft_pack(r cx.Node) ?[]u8 {
	if !r.is_element() {
		return none
	}
	items := r.element().items
	mut b := []u8{cap: 32 * items.len + 8}
	sft_uv(mut b, u64(items.len))
	for it in items {
		if !it.is_element() {
			return none
		}
		e := it.element()
		if e.name != 'result' || e.items.len != 0 || e.attrs.len < 3 || e.attrs.len > 4
			|| e.attrs[0].name != 'doc-id' || e.attrs[1].name != 'score'
			|| e.attrs[2].name != 'matches' {
			return none
		}
		idv := e.attrs[0].value
		scv := e.attrs[1].value
		mv := e.attrs[2].value
		if idv.kind() != .string_kind || scv.kind() != .float_kind || mv.kind() != .int_kind
			|| mv.int_value() < 0 {
			return none
		}
		mut flags := u8(0)
		mut dix := i64(-1)
		if e.attrs.len == 4 {
			dv := e.attrs[3].value
			if e.attrs[3].name != 'doc-index' || dv.kind() != .int_kind || dv.int_value() < 0 {
				return none
			}
			flags = 1
			dix = dv.int_value()
		}
		b << flags
		sft_text(mut b, idv.string_value())
		bits := math.f64_bits(scv.float_value())
		for k in 0 .. 8 {
			b << u8(bits >> (8 * k))
		}
		sft_uv(mut b, u64(mv.int_value()))
		if flags == 1 {
			sft_uv(mut b, u64(dix))
		}
	}
	return b
}

// store_ft_pack_rows writes a search's rows (code.ft_search_rows) in the same
// packed form, without their result elements ever being built
fn store_ft_pack_rows(rows []code.FtRow, doc_index bool) []u8 {
	mut b := []u8{cap: 32 * rows.len + 8}
	sft_uv(mut b, u64(rows.len))
	for row in rows {
		b << if doc_index { u8(1) } else { u8(0) }
		sft_text(mut b, row.id)
		bits := math.f64_bits(row.score)
		for k in 0 .. 8 {
			b << u8(bits >> (8 * k))
		}
		sft_uv(mut b, u64(row.matches))
		if doc_index {
			sft_uv(mut b, u64(row.place))
		}
	}
	return b
}

// store_ft_wire_packed_reply answers a form=packed ft-search on a mount whose
// stored Index is the compact form straight from its rows (no result element
// built, no ast_bin); none for any other request or mount, which takes the
// general path (and its refusals)
fn store_ft_wire_packed_reply(local cx.Node, req cx.Element) ?[]u8 {
	if req.attr('form') != 'packed' || sx_bytes_child(req, 'opts') != none {
		return none
	}
	ls := req.attr('limit')
	digits := if ls.starts_with('-') { ls[1..] } else { ls }
	if digits == '' || !digits.bytes().all(it.is_digit()) {
		return none
	}
	ms, _, ok := store_get_open(local)
	if !ok || ms.placed || store_remote_active(ms) || ms.ft_ix == unsafe { nil } {
		return none
	}
	q := sxj_decode_value(req, 'query') or { return none }
	if !q.is_element() || q.element().name != 'query' {
		return none
	}
	mut fx := unsafe { ms.ft_ix }
	fx.catch_up(ms) or { return none }
	n, packed, err := code.ft_search_packed(fx.idx, q, code.FtSearchOpts{
		limit: int(ls.i64())
	}) or { return none }
	if is_err_value(err) {
		return none
	}
	// the reply text written once: its head, the rows' hex, its close (a
	// large answer's bytes are allocated once, not as a hex string, then a
	// reply string, then the frame's copy of each)
	head := '[ft-hits n=${n} form=packed [packed::bytes 0x'
	mut out := []u8{cap: head.len + 2 * packed.len + 2}
	out << head.bytes()
	hexd := '0123456789abcdef'
	for c in packed {
		out << hexd[c >> 4]
		out << hexd[c & 0xf]
	}
	out << `]`
	out << `]`
	return out
}

// store_ft_unpack reads packed rows back into the result sequence.
fn store_ft_unpack(b []u8) ?cx.Node {
	mut r := SftDec{
		d: b
	}
	n := int(r.uv() or { return none })
	if n < 0 || n > b.len {
		return none
	}
	mut out := []cx.Node{cap: n}
	for _ in 0 .. n {
		if r.at >= b.len {
			return none
		}
		flags := b[r.at]
		r.at++
		id := r.text() or { return none }
		if b.len - r.at < 8 {
			return none
		}
		mut bits := u64(0)
		for k in 0 .. 8 {
			bits |= u64(b[r.at + k]) << (8 * k)
		}
		r.at += 8
		m := r.uv() or { return none }
		mut dix := -1
		if flags == 1 {
			dix = int(r.uv() or { return none })
		} else if flags != 0 {
			return none
		}
		out << code.ft_result_node(id, math.f64_from_bits(bits), int(m), dix)
	}
	if r.at != b.len {
		return none
	}
	return code.ft_result_seq(out)
}

// store_ft_wire_hits reads a reply element back into the hit sequence.
fn store_ft_wire_hits(rep cx.Element, op string) cx.Node {
	if rep.name != 'ft-hits' {
		return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ${op}: the reply is `${rep.name}`, not [ft-hits]')
	}
	if pb := sx_bytes_child(rep, 'packed') {
		return store_ft_unpack(pb) or {
			mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ${op}: [ft-hits] carries unreadable packed rows')
		}
	}
	return sxj_decode_value(rep, 'hits') or {
		mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ${op}: [ft-hits] carries no [hits::bytes 0x…]')
	}
}

// store_ft_wire_hits_text reads a reply's text `[ft-hits n=K [hits::bytes
// 0x…]]` (store_ft_wire_reply's exact shape) into the hit sequence; none for
// any other text, which the caller reads as CX.
fn store_ft_wire_hits_text(t string) ?cx.Node {
	head := '[ft-hits n='
	if !t.starts_with(head) || !t.ends_with(']]') {
		return none
	}
	pmark := ' form=packed [packed::bytes 0x'
	packed := t.contains(pmark)
	mark := if packed { pmark } else { ' [hits::bytes 0x' }
	at := t.index(mark) or { return none }
	if at <= head.len {
		return none
	}
	for c in t[head.len..at].bytes() {
		if !c.is_digit() {
			return none
		}
	}
	from := at + mark.len
	to := t.len - 2
	if (to - from) % 2 != 0 {
		return none
	}
	b := sft_unhex(t, from, to) or { return none }
	if packed {
		return store_ft_unpack(b)
	}
	doc := cx.bin_to_doc(b) or { return none }
	if doc.elements.len == 0 {
		return none
	}
	return doc.elements[0]
}

// sft_unhex decodes t[from..to] (lowercase hex digits) through a table; none
// at the first other byte
@[direct_array_access]
fn sft_unhex(t string, from int, to int) ?[]u8 {
	mut tab := [256]u8{}
	for i in 0 .. 256 {
		tab[i] = 0xff
	}
	for i in 0 .. 10 {
		tab[`0` + i] = u8(i)
	}
	for i in 0 .. 6 {
		tab[`a` + i] = u8(10 + i)
	}
	mut b := []u8{len: (to - from) / 2}
	for i := 0; i < b.len; i++ {
		hi := tab[t[from + 2 * i]]
		lo := tab[t[from + 2 * i + 1]]
		if hi == 0xff || lo == 0xff {
			return none
		}
		b[i] = (hi << 4) | lo
	}
	return b
}

// store_remote_ft_search sends one search to the daemon behind `rb`.
fn store_remote_ft_search(rb &RemoteBackend, q cx.Node, f FtStoreSearch) cx.Node {
	body := store_ft_wire_request(q, f)
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			fe, errn, fok := xcl_exchange_frame(rb, 'ft-search', body)
			if !fok {
				return errn
			}
			// the reply's hits read straight from its text: the one framed
			// ast_bin value's hex decoded where it sits, never the whole
			// reply parsed as CX first (a large answer is mostly that hex)
			if el_attr_str(fe, 'type') == 'reply' && el_attr_str(fe, 'binary') != 'true' {
				if pv := xsp_payload_value(fe) {
					if pv.is_scalar_node() && pv.scalar_value().is_string() {
						if hits := store_ft_wire_hits_text(pv.scalar_value().string_value()) {
							return hits
						}
					}
				}
			}
			r := xcl_frame_payload_node(fe) or {
				return xcl_unreachable('ft-search', 'unreadable reply payload')
			}
			if is_err_value(r) {
				return r
			}
			if !r.is_element() {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ft-search: the reply is no element')
			}
			return store_ft_wire_hits(*r.element(), 'ft-search')
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			res, errn, ok := grpc_client_call(rb, 'FtSearch', pb_encode_objwire_request(GrpcObjWireRequest{
				store: rb.dir
				body:  body.bytes()
			}))
			if !ok {
				return errn
			}
			if res.grpc_status == 12 {
				return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the gRPC server does not support the ft-search op')
			}
			if res.grpc_status != 0 {
				// a refusal of the search is the daemon's error verbatim
				// (xsp_store_profile.md ft-search): its exact code and message
				if res.grpc_status == 2 && res.cx_err.starts_with('cx-err:CXER')
					&& res.grpc_message != '' {
					return mk_err(res.cx_err, res.grpc_message)
				}
				return grpc_client_status_err('ft-search', '', res)
			}
			if res.messages.len == 0 {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ft-search: an empty gRPC reply')
			}
			m := pb_decode_objwire_response(res.messages[0]) or {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ft-search: a malformed gRPC reply')
			}
			doc := cx.parse(m.body.bytestr()) or {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ft-search: an unparseable reply')
			}
			if doc.elements.len == 0 || !doc.elements[0].is_element() {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: ft-search: an empty reply')
			}
			return store_ft_wire_hits(*doc.elements[0].element(), 'ft-search')
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: full-text search is not supported by the ${rb.scheme}:// backend (no daemon to run it)')
		}
	}
}

// sx_ft_search_locked serves `ft-search` on the XSP store profile
// (request→reply). Caller holds the mount op lock.
fn sx_ft_search_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	if txt := store_ft_wire_packed_reply(local, req) {
		tcode := code.xsp_type_code_of('reply') or { 0 }
		if b := code.xsp_frame_octets(tcode, u64(stream), '', false, false, txt) {
			sx_send_locked(mut srv, c.id, b)
			return
		}
	}
	r := store_ft_wire_answer(local, req)
	if is_err_value(r) {
		sx_error_locked(mut srv, c.id, stream, r)
		return
	}
	sx_reply_locked(mut srv, c.id, stream, store_ft_wire_reply(r, req.attr('form') == 'packed'))
}

// svc_profile_ft_search serves `ft-search` on the profile pipeline (the gRPC
// edge's FtSearch): the request text is the body, the reply text the answer.
fn svc_profile_ft_search(req cx.Element, local cx.Node) cx.Node {
	body := http_body_octets(req).bytestr()
	doc := cx.parse(body) or { return sw_resp(400, '[err code="cx-err:CXER5011"]') }
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return sw_resp(400, '[err code="cx-err:CXER5011"]')
	}
	r := store_ft_wire_answer(local, *doc.elements[0].element())
	if is_err_value(r) {
		// the refusal rendered whole (its message quoted as written), so the
		// gRPC edge carries it verbatim, as the XSP error frame does
		return sw_resp(400, render_canonical(r))
	}
	return sw_resp(200, store_ft_wire_reply(r, doc.elements[0].element().attr('form') == 'packed'))
}
