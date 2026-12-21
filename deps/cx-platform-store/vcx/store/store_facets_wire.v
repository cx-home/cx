module store

import code { http_body_octets, is_err_value, mk_err, render_canonical }
import cx

// store_facets_wire.v — the store wire's `facets` op (store.md §6.4, §6.5b;
// cx-platform-store#44): [$store:facets] on a cx-store:// handle counts on the
// daemon, against the mount's own range and full-text indexes, and answers
// what a local call over the same documents answers.
//
//   request  [facets [spec::bytes 0x…] [opts::bytes 0x…]?]
//            SPEC (a string) and OPTS (a map), each framed ast_bin
//   reply    [facets-reply [answer::bytes 0x…]]   the [facets …] element, framed ast_bin
//
// One request, one reply, on the XSP store profile (cx-store://,
// cx-store+xsp://) and the gRPC edge (`Facets`, the ObjWire carrier: the same
// request text in, the same reply text out). Read-class.

fn store_facets_wire_request(spec cx.Node, opts ?cx.Node) string {
	o := if v := opts { ' [opts::bytes 0x${sxj_image(v)}]' } else { '' }
	return '[facets [spec::bytes 0x${sxj_image(spec)}]${o}]'
}

// store_facets_wire_answer runs one `facets` request against the mount
// `local`: the call a local [$store:facets] makes there. A malformed request is
// CXER5011 (the wire's body fault); a refusal is its own err value, verbatim.
fn store_facets_wire_answer(local cx.Node, req cx.Element) cx.Node {
	spec := sxj_decode_value(req, 'spec') or {
		return mk_err(sx_err_body, 'E_XSP_STORE_BODY: facets needs a [spec::bytes 0x…] child (framed ast_bin)')
	}
	mut args := [local, spec]
	if opts := sxj_decode_value(req, 'opts') {
		args << opts
	}
	return store_facets(args) or { mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: facets failed') }
}

fn store_facets_wire_reply(r cx.Node) string {
	return '[facets-reply [answer::bytes 0x${sxj_image(r)}]]'
}

fn store_facets_wire_read(rep cx.Element) cx.Node {
	if rep.name != 'facets-reply' {
		return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: the reply is `${rep.name}`, not [facets-reply]')
	}
	return sxj_decode_value(rep, 'answer') or {
		mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: [facets-reply] carries no [answer::bytes 0x…]')
	}
}

// store_remote_facets sends one facets call to the daemon behind `rb`.
fn store_remote_facets(rb &RemoteBackend, spec cx.Node, opts ?cx.Node) cx.Node {
	body := store_facets_wire_request(spec, opts)
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			r, ok := xcl_exchange(rb, 'facets', body)
			if !ok || is_err_value(r) {
				return r
			}
			if !r.is_element() {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: the reply is no element')
			}
			return store_facets_wire_read(*r.element())
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			res, errn, ok := grpc_client_call(rb, 'Facets', pb_encode_objwire_request(GrpcObjWireRequest{
				store: rb.dir
				body:  body.bytes()
			}))
			if !ok {
				return errn
			}
			if res.grpc_status == 12 {
				return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the gRPC server does not support the facets op')
			}
			if res.grpc_status != 0 {
				// a refusal is the daemon's error verbatim: its exact code and message
				if res.grpc_status == 2 && res.cx_err.starts_with('cx-err:CXER')
					&& res.grpc_message != '' {
					return mk_err(res.cx_err, res.grpc_message)
				}
				return grpc_client_status_err('facets', '', res)
			}
			if res.messages.len == 0 {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: an empty gRPC reply')
			}
			m := pb_decode_objwire_response(res.messages[0]) or {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: a malformed gRPC reply')
			}
			doc := cx.parse(m.body.bytestr()) or {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: an unparseable reply')
			}
			if doc.elements.len == 0 || !doc.elements[0].is_element() {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: facets: an empty reply')
			}
			return store_facets_wire_read(*doc.elements[0].element())
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: facets are not supported by the ${rb.scheme}:// backend (no daemon to count them)')
		}
	}
}

// sx_facets_locked serves `facets` on the XSP store profile (request→reply).
// Caller holds the mount op lock.
fn sx_facets_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	r := store_facets_wire_answer(local, req)
	if is_err_value(r) {
		sx_error_locked(mut srv, c.id, stream, r)
		return
	}
	sx_reply_locked(mut srv, c.id, stream, store_facets_wire_reply(r))
}

// svc_profile_facets serves `facets` on the profile pipeline (the gRPC edge's
// Facets): the request text is the body, the reply text the answer.
fn svc_profile_facets(req cx.Element, local cx.Node) cx.Node {
	body := http_body_octets(req).bytestr()
	doc := cx.parse(body) or { return sw_resp(400, '[err code="cx-err:CXER5011"]') }
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return sw_resp(400, '[err code="cx-err:CXER5011"]')
	}
	r := store_facets_wire_answer(local, *doc.elements[0].element())
	if is_err_value(r) {
		return sw_resp(400, render_canonical(r))
	}
	return sw_resp(200, store_facets_wire_reply(r))
}
