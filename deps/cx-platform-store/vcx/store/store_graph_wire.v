module store

import code { http_body_octets, is_err_value, mk_err }
import cx

// store_graph_wire.v — the store wire's `graph` op (store.md §6.10;
// cx-platform-store#41): [$graph:match-store], [$graph:join-store] and
// [$graph:reach-store] on a `cx-store://` handle run on the daemon, against
// the mount's own triple index, and answer what the same verb answers on the
// mount locally.
//
//   request  [graph verb=match|join|reach [args::bytes 0x…]]   the verb's arguments after the
//            store (a sequence), framed ast_bin
//   reply    [graph-rows n=K [rows::bytes 0x…]]                 the answer, framed ast_bin
//
// One request, one reply, on the XSP store profile (cx-store://,
// cx-store+xsp://) and the gRPC edge (`Graph`, the ObjWire carrier). Read-class.
// A session bound below the mount's top class is refused CXER1149 by name
// (no class form yet, store.md §6.7).

fn store_graph_wire_request(verb string, args []cx.Node) string {
	a := cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: args
	})
	return '[graph verb=${verb} [args::bytes 0x${sxj_image(a)}]]'
}

// store_graph_wire_answer runs one `graph` request against the mount `local`.
fn store_graph_wire_answer(local cx.Node, req cx.Element) cx.Node {
	a := sxj_decode_value(req, 'args') or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: graph needs an [args::bytes 0x…] child (framed ast_bin)')
	}
	mut args := [local]
	args << code.graph_members(a)
	verb := req.attr('verb')
	r := match verb {
		'match' { graph_match_store(args) }
		'join' { graph_join_store(args) }
		'reach' { graph_reach_store(args) }
		else { return mk_err(sx_err_body, 'E_XSP_STORE_BODY: graph verb= is match, join or reach — got `${verb}`') }
	}
	return r or {
		// the verb refused an operand: the in-memory verb's CXER0100, slot named
		code.graph_fault_value('graph-${verb}-store', args)
	}
}

fn store_graph_wire_reply(r cx.Node) string {
	n := if r.is_element() { r.element().items.len } else { 0 }
	return '[graph-rows n=${n} [rows::bytes 0x${sxj_image(r)}]]'
}

fn store_graph_wire_rows(rep cx.Element) cx.Node {
	if rep.name != 'graph-rows' {
		return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: the reply is `${rep.name}`, not [graph-rows]')
	}
	return sxj_decode_value(rep, 'rows') or {
		mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: [graph-rows] carries no [rows::bytes 0x…]')
	}
}

// store_remote_graph sends one graph verb to the daemon behind `rb`.
fn store_remote_graph(rb &RemoteBackend, verb string, args []cx.Node) cx.Node {
	body := store_graph_wire_request(verb, args)
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			r, ok := xcl_exchange(rb, 'graph', body)
			if !ok || is_err_value(r) {
				return r
			}
			if !r.is_element() {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: the reply is no element')
			}
			return store_graph_wire_rows(*r.element())
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			res, errn, ok := grpc_client_call(rb, 'Graph', pb_encode_objwire_request(GrpcObjWireRequest{
				store: rb.dir
				body:  body.bytes()
			}))
			if !ok {
				return errn
			}
			if res.grpc_status == 12 {
				return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the gRPC server does not support the graph op')
			}
			if res.grpc_status != 0 {
				return grpc_client_status_err('graph', '', res)
			}
			if res.messages.len == 0 {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: an empty gRPC reply')
			}
			m := pb_decode_objwire_response(res.messages[0]) or {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: a malformed gRPC reply')
			}
			doc := cx.parse(m.body.bytestr()) or {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: an unparseable reply')
			}
			if doc.elements.len == 0 || !doc.elements[0].is_element() {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: graph: an empty reply')
			}
			return store_graph_wire_rows(*doc.elements[0].element())
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the graph verbs are not supported by the ${rb.scheme}:// backend (no daemon to run them)')
		}
	}
}

// sx_graph_locked serves `graph` on the XSP store profile (request→reply).
// Caller holds the mount op lock.
fn sx_graph_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	r := store_graph_wire_answer(local, req)
	if is_err_value(r) {
		sx_error_locked(mut srv, c.id, stream, r)
		return
	}
	sx_reply_locked(mut srv, c.id, stream, store_graph_wire_reply(r))
}

// svc_profile_graph serves `graph` on the profile pipeline (the gRPC edge).
fn svc_profile_graph(req cx.Element, local cx.Node) cx.Node {
	body := http_body_octets(req).bytestr()
	doc := cx.parse(body) or { return sw_resp(400, '[err code="cx-err:CXER5011"]') }
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return sw_resp(400, '[err code="cx-err:CXER5011"]')
	}
	r := store_graph_wire_answer(local, *doc.elements[0].element())
	if is_err_value(r) {
		ecode := if r.is_element() { sw_attr(r.element(), 'code') } else { '' }
		emsg := if r.is_element() { sw_attr(r.element(), 'message') } else { '' }
		return sw_resp(400, '[err code="${ecode}" message="${sw_msg_esc(emsg)}"]')
	}
	return sw_resp(200, store_graph_wire_reply(r))
}
