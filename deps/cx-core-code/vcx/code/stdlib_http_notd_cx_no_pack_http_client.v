@[has_globals]
module code

import cx
import encoding.base64
import io
import os
import net
import net.mbedtls
import compress.gzip
import compress.zstd
import sync
import time

// stdlib_http.v — the RING-1 CLIENT half of `cx-platform/http`
// (cx-platform-net:spec/03-approved/platform/http.md; #651/#516 I3 seam H). This is the
// http-client PACK of the §4 cli profile (cx_partition.md): one-shot
// verbs, generic request, pooled send, PURE message construction +
// introspection (§3.4), and the SSE CLIENT (sse-connect / sse-events /
// source-open / last-event-id). The SERVE half — listen/accept/respond/
// stop, [$http:serve], serializers, SSE server push — lives in
// stdlib_http_serve.v (Ring 2, "http/net serve" per cx_partition.md §2).
//
// The client reaches the network two ways, both Ring-1-clean: the
// one-shot/pooled path dials V `net`/`net.mbedtls` directly
// (HttpPoolConn), and the SSE client rides the net-core buffered handle
// table (net_core.v — dial/read/close + §4.5 SSRF guard). Every network
// verb requires the `net` capability — http introduces NO new
// capability (§5).
//
// ── CAPABILITY ENFORCEMENT (§4.1, §5) ───────────────────────────────
//   The network verbs (get/post/put/del/patch/head/options/request/send,
//   sse-connect/sse-events) are impure and every effect point is gated
//   on `net` (the resource is the request URL's canonical host:port).
//   The FIRST thing every gated primitive does — after the pure
//   URL-shape / arg-shape validation that can surface CXER4525/CXER4539
//   even under a grant — is `cap_guard('net', resource)`, fail-closed
//   BEFORE any socket touch. Under the conformance harness's empty
//   capability set the guard returns the CXER0271 err VALUE and the verb
//   short-circuits, so the deterministic deny-lane suite sees CXER0271.
//   The capability-GRANTED live paths (real dial/request/stream) run
//   only behind a granted `net` cap (implementation-phase granted
//   harness / manual demo).
//
//   Capability-FREE (no guard — PURE introspection over a materialized
//   message value, §3.4): status, ok, header, headers, headers-named,
//   has-body, body-bytes, body-bytes-wire, body-text. Also capability-free
//   (pool/handle bookkeeping, no net access, §3.1/§5): client, close.
//
// ── ERROR BAND (§8) ─────────────────────────────────────────────────
//   http owns cx-err:CXER4525–CXER4543 (E_HTTP_*) — the next free block
//   above cx-platform/net's CXER4500–4524 (governance.md §9.6). The rev-5
//   draft proposed 4500-4518, which collided with net's final band; this
//   impl + the spec §8 table + the governance registry use 4525-4543.
//
// ── CX value model ──────────────────────────────────────────────────
//   int/string/bool/bytes/null scalars; sequence = Element{'__cx_seq__'};
//   bytes are a string ScalarValue carrying data_type=.bytes_type.
//   A [response]/[request] is a homoiconic element built by the caller as
//   a literal; introspection reads its attrs (status) + child elements
//   ([headers]/[header]/[body]). A client/server/exchange is an opaque
//   handle element ([http-client]/[http-server]/[exchange]).

// ── error codes (§8) — http owns CXER4525–CXER4543 ───────────────────
pub const http_err_url_invalid = 'cx-err:CXER4525' // E_HTTP_URL_INVALID
const http_err_invalid_response = 'cx-err:CXER4526' // E_HTTP_INVALID_RESPONSE
const http_err_redirect_loop = 'cx-err:CXER4527' // E_HTTP_REDIRECT_LOOP
const http_err_too_many_redirects = 'cx-err:CXER4528' // E_HTTP_TOO_MANY_REDIRECTS
const http_err_redirect_invalid = 'cx-err:CXER4529' // E_HTTP_REDIRECT_INVALID
const http_err_body_too_large = 'cx-err:CXER4530' // E_HTTP_BODY_TOO_LARGE
const http_err_request_timeout = 'cx-err:CXER4534' // E_HTTP_REQUEST_TIMEOUT (§4.5 whole-request deadline)
const http_err_content_decode = 'cx-err:CXER4532' // E_HTTP_CONTENT_DECODE
pub const http_err_arg_invalid = 'cx-err:CXER4539' // E_HTTP_ARG_INVALID
pub const http_err_respond_invalid = 'cx-err:CXER4541' // E_HTTP_RESPOND_INVALID
pub const http_err_no_request = 'cx-err:CXER4542' // E_HTTP_NO_REQUEST — clean EOF/idle: peer sent nothing (not a framing error)

// ── value builders ───────────────────────────────────────────────────
fn http_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn http_bytes(buf []u8) cx.Node {
	return bytes_node(buf)
}

pub fn http_int(i i64) cx.Node {
	return cx.mk_int(i)
}

pub fn http_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

pub fn http_null() cx.Node {
	return cx.mk_null()
}

fn http_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// http_empty_nodeset is http's "absence channel" value (§2.5): an empty
// node-set (no result). Used by `header` on an absent field name.
fn http_empty_nodeset() cx.Node {
	return http_seq([])
}

// ── argument readers ─────────────────────────────────────────────────
pub fn http_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	return none
}

fn http_arg_bytes(n cx.Node) ?[]u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	note_operand_fault('http', 'http-', 'bytes', n)
	return none
}

// ── message introspection helpers (operate on a [request]/[response]) ─
//
// http_elem returns the Element if n is one, else none.
pub fn http_elem(n cx.Node) ?cx.Element {
	if n.is_element() {
		return *n.element()
	}
	return none
}

// http_attr reads a named attribute's string value off an element, or none.
pub fn http_attr(e cx.Element, name string) ?string {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return none
}

// http_child returns the first child element with the given tag name.
pub fn http_child(e cx.Element, name string) ?cx.Element {
	for it in e.items {
		if it.is_element() {
			it_el := it.element()
			if it_el.name == name {
				return *it.element()
			}
		}
	}
	return none
}

// http_is_response / http_is_request classify the message kind.
pub fn http_is_response(e cx.Element) bool {
	return e.name == 'response'
}

fn http_is_message(e cx.Element) bool {
	return e.name == 'response' || e.name == 'request'
}

// http_headers_block returns the [headers] child's [header …] elements, or
// an empty list. A message may carry headers either as a [headers] wrapper
// (the §2.2 locked shape: [response [headers [header …]]]) or, defensively,
// as direct [header …] children.
pub fn http_header_elems(e cx.Element) []cx.Element {
	mut out := []cx.Element{}
	if hb := http_child(e, 'headers') {
		for it in hb.items {
			if it.is_element() {
				it_el := it.element()
				if it_el.name == 'header' {
					out << *it.element()
				}
			}
		}
		return out
	}
	for it in e.items {
		if it.is_element() {
			it_el := it.element()
			if it_el.name == 'header' {
				out << *it.element()
			}
		}
	}
	return out
}

// http_body_bytes returns the [body] child's raw octets (total, §2.5):
// empty bytes for a missing or empty body. The [body] child holds a
// bytes/string scalar item (the §2.3 octets-only body rule).
pub fn http_body_octets(e cx.Element) []u8 {
	bb := http_child(e, 'body') or { return []u8{} }
	for it in bb.items {
		if it.is_scalar_node() {
			v := it.scalar_value()
			if v.is_string() {
				return scalar_octets(it, v)
			}
		}
	}
	return []u8{}
}

// http_body_string answers the body when the [body] child holds a string-kind
// scalar — the text itself, no copy. A bytes-kind body (an image to decode)
// answers none; http_body_octets reads it.
fn http_body_string(e cx.Element) ?string {
	bb := http_child(e, 'body') or { return none }
	for it in bb.items {
		if it.is_scalar_node() {
			v := it.scalar_value()
			if v.is_string() && it.scalar_kind() != .bytes_type {
				return v.string_value()
			}
		}
	}
	return none
}

// http_has_body — structural body presence (§2.5): true iff a [body] child
// is framed (regardless of whether it is empty).
fn http_struct_has_body(e cx.Element) bool {
	if _ := http_child(e, 'body') {
		return true
	}
	return false
}

// http_header_value_ci answers the value of the message's first [header] whose
// name is `lname` (lower-case ASCII) compared case-insensitively — none when
// there is no such header or it carries no value. It reads the headers in
// place: body-text asked http_header_elems for a copy of every header (an
// array grown by doubling) and lower-cased each name to find Content-Type
// (cx-private#1910: ~1.4 KB a request on the JSON echo service).
fn http_header_value_ci(e cx.Element, lname string) ?string {
	items := if hb := http_child(e, 'headers') { hb.items } else { e.items }
	for it in items {
		if !it.is_element() {
			continue
		}
		h := it.element()
		if h.name != 'header' {
			continue
		}
		name := http_attr(*h, 'name') or { continue }
		if http_ascii_eq_lower(name, lname) {
			return http_attr(*h, 'value')
		}
	}
	return none
}

// http_ascii_eq_lower: `s` equals the lower-case ASCII `lname` ignoring ASCII case.
@[inline]
fn http_ascii_eq_lower(s string, lname string) bool {
	if s.len != lname.len {
		return false
	}
	for i in 0 .. s.len {
		mut c := s[i]
		if c >= `A` && c <= `Z` {
			c += 32
		}
		if c != lname[i] {
			return false
		}
	}
	return true
}

// http_charset extracts the charset token from the Content-Type header
// (a minimal inline scan, §3.4). Defaults to utf-8.
fn http_charset(e cx.Element) string {
	val := http_header_value_ci(e, 'content-type') or { return 'utf-8' }
	low := val.to_lower()
	idx := low.index('charset=') or { return 'utf-8' }
	mut cs := low[idx + 'charset='.len..].trim_space()
	// stop at the next parameter separator
	if sc := cs.index(';') {
		cs = cs[..sc]
	}
	return cs.trim('"').trim_space()
}

// ── primitive dispatch ────────────────────────────────────────────────
//
// Gated network primitives of the CLIENT half — every name maps to the
// `net` capability and is guarded fail-closed AFTER the pure URL-shape /
// arg-shape validation (so a malformed URL surfaces CXER4525 / a bad arg
// CXER4539 even under a grant) but BEFORE any socket touch. The PURE
// introspection primitives (status/ok/header/headers/headers-named/
// has-body/body-*) and the pool-bookkeeping ones (client/close) are
// intentionally absent. The serve half's list is
// http_serve_gated_prims (stdlib_http_serve.v, seam H).
const http_gated_prims = ['http-get', 'http-post', 'http-put', 'http-del', 'http-patch',
	'http-head', 'http-options', 'http-request', 'http-send']

// ── closed options key sets (README §4.1; cx-private#1812 gap-172, RULED:
// GAPS-1) — every key any code path of the verb reads plus every key http.md
// documents for it; any other key is refused by name, CXER0100, before the
// `net` guard and before anything dials. The `headers` VALUE is not closed:
// it is the caller's own pass-through header map. The `tls` value is closed
// to net's `tls::map` keys and `proxy` must be a string (http_opts_refuse,
// cx-private#1826).
//
// http_client_opt_keys: http.md §3.1's table, the `client` set.
const http_client_opt_keys = ['base-url', 'headers', 'follow-redirects', 'max-redirects', 'timeout',
	'tls', 'proxy', 'max-body-bytes', 'max-header-bytes', 'max-headers', 'auto-decompress',
	'user-agent', 'legacy-post-redirect', 'raise-for-status']
// http_req_opt_keys: the one-shot verbs (§3.2): §3.1's keys plus
// `content-type` and `query`, and the top-level `verify`/`ca` TLS shorthand
// http_opts_tls reads. `head`/`options`/`del` answer an `opts.body` with
// §3.2's CXER4539; `get`/`post`/`put`/`patch` have no `body` key.
const http_req_opt_keys = ['base-url', 'headers', 'follow-redirects', 'max-redirects', 'timeout',
	'tls', 'proxy', 'max-body-bytes', 'max-header-bytes', 'max-headers', 'auto-decompress',
	'user-agent', 'legacy-post-redirect', 'raise-for-status', 'content-type', 'query', 'verify',
	'ca']
// http_request_opt_keys: the generic `request` — §3.2's keys plus `body`.
const http_request_opt_keys = ['base-url', 'headers', 'follow-redirects', 'max-redirects',
	'timeout', 'tls', 'proxy', 'max-body-bytes', 'max-header-bytes', 'max-headers',
	'auto-decompress', 'user-agent', 'legacy-post-redirect', 'raise-for-status', 'content-type',
	'query', 'verify', 'ca', 'body']
// http_sse_opt_keys: `sse-connect` — §3.6's keys plus the parent client keys.
const http_sse_opt_keys = ['base-url', 'headers', 'follow-redirects', 'max-redirects', 'timeout',
	'tls', 'proxy', 'max-body-bytes', 'max-header-bytes', 'max-headers', 'auto-decompress',
	'user-agent', 'legacy-post-redirect', 'raise-for-status', 'content-type', 'query', 'verify',
	'ca', 'last-event-id', 'reconnect', 'max-reconnect', 'retry', 'idle-timeout', 'max-event-bytes']
// http_ws_connect_opt_keys: `ws-connect` — §3.7's table plus the parent
// client keys.
const http_ws_connect_opt_keys = ['base-url', 'headers', 'follow-redirects', 'max-redirects',
	'timeout', 'tls', 'proxy', 'max-body-bytes', 'max-header-bytes', 'max-headers',
	'auto-decompress', 'user-agent', 'legacy-post-redirect', 'raise-for-status', 'content-type',
	'query', 'verify', 'ca', 'subprotocols', 'extensions', 'heartbeat', 'max-payload-bytes',
	'max-message-bytes']
// http_tls_opt_keys: net.md §3.6's `tls::map` — the key set the `tls` value is
// closed to (cx-private#1826, STREAM-1): `tls` is net's map, not the caller's
// own pass-through map, so README §4.1's closed rule reaches inside it — a
// misspelled `pins:` for `pin:` or `min-verison:` turned pinning or the floor
// off silently.
const http_tls_opt_keys = ['verify', 'server-name', 'ca', 'cert', 'key', 'require-client-cert',
	'alpn', 'alpn-required', 'min-version', 'pin']

// http_opts_refuse closes a verb's options map (README §4.1) and, inside it,
// the `tls` value (net.md §3.6's keys) and the `proxy` value (a URL string —
// a map or any non-string read as "no proxy" and dialled the target direct,
// past the deployment's egress proxy). Each refusal names the key, CXER0100,
// before the `net` guard (cx-private#1826, STREAM-1).
fn http_opts_refuse(verb string, opts cx.Node, allowed []string) ?cx.Node {
	if e := opts_refuse_unknown(verb, 'cx-err:CXER0100', opts, allowed) {
		return e
	}
	if tls := net_map_get(opts, 'tls') {
		if !(tls.is_map_node() || (tls.is_element() && tls.element_head().name == 'map')) {
			return mk_err('cx-err:CXER0100', '${verb}: tls: must be a map of net.md §3.6\'s keys, got ${operand_kind_label(tls)} — the tls map takes ${http_tls_opt_keys.map(it + ':').join(', ')}')
		}
		if e := opts_refuse_unknown('${verb} tls', 'cx-err:CXER0100', tls, http_tls_opt_keys) {
			return e
		}
	}
	if px := net_map_get(opts, 'proxy') {
		pm := meta_unwrap(px)
		is_str := (pm.is_scalar_node() && pm.scalar_value().is_string()) || pm.is_text_node()
			|| (pm.is_scalar_node() && pm.scalar_kind() == cx.ScalarType.null_type)
		if !is_str {
			return mk_err('cx-err:CXER0100', '${verb}: proxy: must be the proxy URL as a string (http://[user:pass@]host[:port]), got ${operand_kind_label(px)} — a proxy that is not read is never "no proxy"')
		}
	}
	return none
}

// The pure halves (§3.7): what each decision reads. ws-accept and ws-connect
// call the impls with their own maps, so these sets are checked at the
// dispatch arm only.
const http_ws_handshake_opt_keys = ['subprotocols']
const http_ws_confirm_opt_keys = ['subprotocols', 'extensions']

// http_client_stdlib_builtin — the env-free dispatch slice for the http
// CLIENT pack (Ring 1, cx_partition.md §4 cli profile). Chained directly
// in stdlib_dispatch.v; the serve half (http_serve_stdlib_builtin,
// stdlib_http_serve.v) registers on the Ring-1 registry instead (seam H).
// Name sets are disjoint, so dispatch order between the halves is
// behavior-neutral.
fn http_client_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// not an http primitive → let the dispatch chain continue
	if !name.starts_with('http-') {
		return none
	}

	match name {
		// ── §3.1 client construction (PURE bookkeeping, no net) ──────────
		'http-client' {
			if args.len > 0 {
				if e := http_opts_refuse('[\$http-client:client]', args[0], http_client_opt_keys) {
					return e
				}
			}
			return http_client_impl(args)
		}
		'http-close' {
			// §5: no capability — release a pool/server/exchange handle.
			// Idempotent (§2.1) — double close never raises CXER4535.
			// cx-home/cx-core-code#149: a live [sse-stream], [exchange] or [ws-conn]
			// carries its net registry id (fd=); closing it tears the connection
			// down through net_close_id (the sse max-streams slot released, the
			// socket closed), so the response ends, the peer reads end-of-stream and
			// a later send-event is CXER4544. net_close_id is idempotent itself.
			if args.len > 0 {
				if e := http_elem(args[0]) {
					if e.name in ['sse-stream', 'exchange', 'ws-conn'] {
						if id := net_handle_id(args[0]) {
							net_close_id(id)
						}
					}
				}
			}
			return http_null()
		}

		// ── §3.4 introspection (PURE, §3.4 — no cap, total accessors) ────
		'http-status' {
			return http_status_impl(args)
		}
		'http-ok' {
			return http_ok_impl(args)
		}
		'http-header' {
			return http_header_impl(args)
		}
		'http-headers' {
			return http_headers_impl(args)
		}
		'http-headers-named' {
			return http_headers_named_impl(args)
		}
		'http-has-body' {
			e := http_elem(args[0]) or { return http_bool(false) }
			if !http_is_message(e) {
				return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: has-body expects a [request]/[response]')
			}
			return http_bool(http_struct_has_body(e))
		}
		'http-body-bytes', 'http-body-bytes-wire' {
			// total accessor (§2.5/§3.4): empty bytes for no/empty body.
			// body-bytes returns the DECODED entity (the [body] child);
			// body-bytes-wire returns the on-wire/compressed entity — the
			// [body-wire] child when §4.4 decoding ran, else the same [body]
			// (no decode happened → they coincide).
			e := http_elem(args[0]) or { return http_bytes([]u8{}) }
			if !http_is_message(e) {
				return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: body accessor expects a [request]/[response]')
			}
			if name == 'http-body-bytes-wire' {
				if w := http_child(e, 'body-wire') {
					for it in w.items {
						if it.is_scalar_node() {
							v := it.scalar_value()
							if v.is_string() {
								return http_bytes(scalar_octets(it, v))
							}
						}
					}
				}
			}
			return http_bytes(http_body_octets(e))
		}
		'http-body-text' {
			return http_body_text_impl(args)
		}

		// ── §3.2 one-shot verbs / §3.3 send (GATED on net) ───────────────
		'http-get', 'http-head', 'http-options', 'http-del' {
			return http_client_verb(name, args, false)
		}
		'http-post', 'http-put', 'http-patch' {
			return http_client_verb(name, args, true)
		}
		'http-request' {
			return http_request_verb(args)
		}
		'http-send' {
			return http_send_impl(args)
		}

		// ── §3.7 WebSocket upgrade (client half; 1461-a) ─────────────────
		'http-ws-connect' {
			return http_ws_connect_impl(args)
		}
		'http-ws-handshake' {
			if args.len > 1 {
				if e := opts_refuse_unknown('[\$http-client:ws-handshake]', 'cx-err:CXER0100', args[1], http_ws_handshake_opt_keys) {
					return e
				}
			}
			return http_ws_handshake_impl(args)
		}
		'http-ws-confirm' {
			if args.len > 2 {
				if e := opts_refuse_unknown('[\$http-client:ws-confirm]', 'cx-err:CXER0100', args[2], http_ws_confirm_opt_keys) {
					return e
				}
			}
			return http_ws_confirm_impl(args)
		}
		'http-ws-send' {
			return http_ws_send_impl(args)
		}
		'http-ws-messages' {
			return http_ws_messages_impl(args)
		}
		'http-ws-ping' {
			return http_ws_ping_impl(args)
		}
		'http-ws-close' {
			return http_ws_close_impl(args)
		}
		'http-ws-open' {
			return http_ws_open_impl(args)
		}
		'http-ws-subprotocol' {
			return http_ws_subprotocol_impl(args)
		}
		'http-ws-state' {
			return http_ws_state_impl(args)
		}

		// ── §3.6 SSE / streaming (client read half) ──────────────────────
		'http-sse-connect' {
			return http_sse_connect_impl(args)
		}
		'http-sse-events' {
			return http_sse_events_impl(args)
		}
		'http-source-open' {
			return http_source_open_impl(args)
		}
		'http-last-event-id' {
			return http_last_event_id_impl(args)
		}
		'http-sse-state' {
			return http_sse_state_impl(args)
		}
		else {
			return none
		}
	}
}

// ── §3.4 introspection impls (PURE) ──────────────────────────────────

fn http_status_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: status expects a [response]')
	}
	if !http_is_response(e) {
		// status/ok on a [request] → CXER4539 (§3.4)
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: status is response-only')
	}
	s := http_attr(e, 'status') or { return http_int(0) }
	return http_int(s.i64())
}

fn http_ok_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ok expects a [response]')
	}
	if !http_is_response(e) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ok is response-only')
	}
	s := http_attr(e, 'status') or { return http_bool(false) }
	n := s.int()
	return http_bool(n >= 200 && n <= 299)
}

pub fn http_header_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: header expects a [request]/[response]')
	}
	want := http_arg_str(args[1]) or { return http_empty_nodeset() }
	wl := want.to_lower()
	// case-insensitive (RFC 9110); returns the FIRST match (receive order),
	// or the absence channel (empty node-set) when absent (§2.5/§3.4).
	for h in http_header_elems(e) {
		hn := http_attr(h, 'name') or { continue }
		if hn.to_lower() == wl {
			return cx.mk_element(h)
		}
	}
	return http_empty_nodeset()
}

fn http_headers_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: headers expects a [request]/[response]')
	}
	mut out := []cx.Node{}
	for h in http_header_elems(e) {
		out << cx.mk_element(h)
	}
	return http_seq(out)
}

fn http_headers_named_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: headers-named expects a [request]/[response]')
	}
	want := http_arg_str(args[1]) or { return http_seq([]) }
	wl := want.to_lower()
	mut out := []cx.Node{}
	for h in http_header_elems(e) {
		hn := http_attr(h, 'name') or { continue }
		if hn.to_lower() == wl {
			out << cx.mk_element(h)
		}
	}
	return http_seq(out)
}

pub fn http_body_text_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: body-text expects a [request]/[response]')
	}
	if !http_is_message(e) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: body-text expects a [request]/[response]')
	}
	cs := http_charset(e)
	// v1 guarantees utf-8 / ascii / latin-1 (§3.4). latin-1 is total over any
	// byte sequence; utf-8/ascii must validate or → CXER4532.
	match cs {
		'utf-8', 'utf8', 'ascii', 'us-ascii', '' {
			// A string-kind body IS the text already (the serve path forwards
			// the wire body as a string scalar): validate it in place and
			// answer it — cx-private#1910: this verb copied every request body
			// twice (scalar_octets, then bytestr) before validating, 1.5 KB of
			// the echo server's per-request garbage for a 765-byte body. A
			// bytes-kind body decodes its image below.
			if s := http_body_string(e) {
				if !utf8_str_is_valid(s) {
					return mk_err('cx-err:CXER4532', 'E_HTTP_CONTENT_DECODE: body is not valid ${cs}')
				}
				return http_str(s)
			}
			s := http_body_octets(e).bytestr()
			if !utf8_str_is_valid(s) {
				return mk_err('cx-err:CXER4532', 'E_HTTP_CONTENT_DECODE: body is not valid ${cs}')
			}
			return http_str(s)
		}
		'latin-1', 'latin1', 'iso-8859-1' {
			octets := http_body_octets(e)
			mut sb := []rune{}
			for b in octets {
				sb << rune(b)
			}
			return http_str(sb.string())
		}
		else {
			// other charsets: defined behavior is "use body-bytes + caller
			// decode" (§3.4); body-text does not silently mojibake.
			return mk_err('cx-err:CXER4532', 'E_HTTP_CONTENT_DECODE: charset ${cs} not supported by body-text v1')
		}
	}
}

// utf8_str_is_valid is a minimal UTF-8 validator (V's `str.bytes()` round
// trips, so we validate the decoded form).
fn utf8_str_is_valid(s string) bool {
	mut i := 0
	for i < s.len {
		c := s[i]
		if c < 0x80 {
			i++
		} else if c & 0xE0 == 0xC0 {
			if i + 1 >= s.len || s[i + 1] & 0xC0 != 0x80 {
				return false
			}
			i += 2
		} else if c & 0xF0 == 0xE0 {
			if i + 2 >= s.len || s[i + 1] & 0xC0 != 0x80 || s[i + 2] & 0xC0 != 0x80 {
				return false
			}
			i += 3
		} else if c & 0xF8 == 0xF0 {
			if i + 3 >= s.len || s[i + 1] & 0xC0 != 0x80 || s[i + 2] & 0xC0 != 0x80
				|| s[i + 3] & 0xC0 != 0x80 {
				return false
			}
			i += 4
		} else {
			return false
		}
	}
	return true
}

// ── §3.1 client construction (PURE — no net access at construction) ───
fn http_client_impl(args []cx.Node) cx.Node {
	// validate base-url eagerly (§3.1): if present it MUST be an absolute
	// http/https URL with an authority; else CXER4525. opts is the first arg
	// (defaulted {} positional, §3.1). No net touch here.
	mut base_url := ''
	if args.len > 0 {
		// a map entry ({base-url: …}) or the attribute form; reading the
		// attributes alone dropped a map's base-url (cx-core-code#370)
		base_url = http_map_entry_str(args[0], 'base-url')
	}
	if base_url != '' {
		if e := http_validate_absolute_url(base_url) {
			return e
		}
	}
	mut attrs := [cx.Attribute{ name: 'state', value: cx.sv_of('open') }]
	if base_url != '' {
		attrs << cx.Attribute{ name: 'base-url', value: cx.sv_of(base_url) }
	}
	attrs << cx.Attribute{ name: 'on-close', value: cx.sv_of('http/close') }
	// cx-core-code#370: the client keeps its whole options map — §3.1's
	// "shared config" that every send through it reads (http_client_opts).
	// Kept only when it says more than base-url, so `[$http-client:client]`
	// and `[$http-client:client {}]` read as before.
	mut items := []cx.Node{}
	if args.len > 0 && http_opts_beyond_base_url(args[0]) {
		items << cx.mk_element(cx.Element{
			name:  http_client_opts_child
			items: [args[0]]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'http-client'
		attrs: attrs
		items: items
	})
}

// http_client_opts_child — the [http-client]'s child that holds the options
// map it was built with (cx-core-code#370).
const http_client_opts_child = 'opts'

// http_opts_beyond_base_url — the options map names a key other than
// base-url (as a map entry or, in the attribute form, an attribute).
fn http_opts_beyond_base_url(opts cx.Node) bool {
	for e in opts.map_entries() {
		if !e.is_decl() && !e.key_image_is('base-url') {
			return true
		}
	}
	if opts.is_element() {
		for a in opts.element().attrs {
			if a.name != 'base-url' {
				return true
			}
		}
	}
	return false
}

// http_client_opts — the options a send through `client` reads
// (cx-core-code#370): the map the client was built with, or, for an
// [http-client] that carries none (built by hand, or with no options), the
// element itself, whose attributes http_map_entry_str reads (the attribute
// form a caller may write: base-url=, timeout=, …).
fn http_client_opts(client cx.Element) cx.Node {
	for it in client.items {
		if it.is_element() {
			el := it.element()
			if el.name == http_client_opts_child && el.items.len == 1 {
				return el.items[0]
			}
		}
	}
	return cx.mk_element(client)
}

// http_map_entry_str reads `key` from a `{k: v}` map literal — a map value
// carrying one `cx.MapEntry` per field (eval.v eval_map). Returns '' when
// absent / not a map. Bool/num values stringify (true → 'true'). An
// element's attributes are read too (the attribute form a caller may write
// on an [http-client]).
pub fn http_map_entry_str(opts cx.Node, key string) string {
	for e in opts.map_entries() {
		if !e.is_decl() && e.key_image_is(key) && e.value.is_scalar_node() {
			return cx.scalar_value_str_public(e.value.scalar_value())
		}
	}
	if opts.is_element() {
		opts_el := opts.element()
		for a in opts_el.attrs {
			if a.name == key {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// ── real HTTP/1.1 client engine (on the net TCP core) ────────────────
// Opens an ephemeral TCP connection via V `net`, serializes the request,
// reads the full response (Connection: close), and parses it into the
// canonical [response …] value. https:// awaits the TLS sub-layer and fails
// honestly until then (no synthetic response — the no-stub rule).

fn http_verb_method(name string) string {
	return match name {
		'http-head' { 'HEAD' }
		'http-options' { 'OPTIONS' }
		'http-del' { 'DELETE' }
		'http-post' { 'POST' }
		'http-put' { 'PUT' }
		'http-patch' { 'PATCH' }
		else { 'GET' }
	}
}

// http_url_parts → (scheme, host, port, path?query); default port by scheme.
pub fn http_url_parts(url string) (string, string, int, string) {
	scheme, rest := http_split_scheme(url)
	host, port_s := http_authority(rest)
	mut path := '/'
	if sl := rest.index('/') {
		path = rest[sl..]
	}
	mut port := port_s.int()
	if port == 0 {
		port = if scheme == 'https' { 443 } else { 80 }
	}
	return scheme, host, port, path
}

fn http_arg_octets(n cx.Node) []u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	return []u8{}
}

// http_opts_headers collects request headers from the opts map: the
// `user-agent` key (§3.1's User-Agent default; cx-core-code#370: no path read
// it), an explicit `content-type` key + any `headers` sub-map (name→value).
// A name the `headers` map gives too is the map's (http_headers_over).
fn http_opts_headers(opts cx.Node) [][]string {
	mut out := [][]string{}
	ua := http_map_entry_str(opts, 'user-agent')
	if ua != '' {
		out << ['User-Agent', ua]
	}
	ct := http_map_entry_str(opts, 'content-type')
	if ct != '' {
		out << ['Content-Type', ct]
	}
	mut named := [][]string{}
	for e in opts.map_entries() {
		if e.is_decl() || e.key_str() != 'headers' {
			continue
		}
		for he in e.value.map_entries() {
			if he.is_decl() || !he.value.is_scalar_node() {
				continue
			}
			vv := he.value.scalar_value()
			if vv.is_string() {
				named << [he.key_str(), vv.string_value()]
			}
		}
	}
	return http_headers_over(out, named)
}

// http_headers_over — `base` with every header `over` names replaced by
// over's (names compared case-insensitively, RFC 9110 §5.1): a client's
// default headers under a request's own (§3.1 "every key is also a
// per-request override"; cx-core-code#370).
fn http_headers_over(base [][]string, over [][]string) [][]string {
	if over.len == 0 {
		return base
	}
	mut out := [][]string{cap: base.len + over.len}
	for b in base {
		lb := b[0].to_lower()
		if !over.any(it[0].to_lower() == lb) {
			out << b
		}
	}
	out << over
	return out
}

// HttpFraming is a response head's body framing, read by ONE reader
// (http_header_framing) for both the completeness check and the parser, so the
// two never disagree (https://github.com/cx-home/cx-core-code/issues/331).
// content_length is -1 without the header; bad is a Content-Length that is not
// all digits. Chunked wins over Content-Length (RFC 9112 §6.3).
struct HttpFraming {
	content_length int = -1
	chunked        bool
	bad            bool
}

// http_header_framing reads the framing headers of a response head (the text
// before CRLFCRLF; its first line, the status line, is skipped).
fn http_header_framing(head string) HttpFraming {
	mut content_length := -1
	mut chunked := false
	mut bad := false
	lines := head.split('\r\n')
	for i in 1 .. lines.len {
		ln := lines[i]
		ci := ln.index(':') or { continue }
		hn := ln[..ci].trim_space().to_lower()
		hv := ln[ci + 1..].trim_space()
		if hn == 'content-length' {
			if hv.len == 0 || hv.len > 15 || !hv.bytes().all(it >= `0` && it <= `9`)
				|| hv.i64() > i64(max_int) {
				bad = true
			} else {
				content_length = hv.int()
			}
		} else if hn == 'transfer-encoding' && hv.to_lower().contains('chunked') {
			chunked = true
		}
	}
	return HttpFraming{
		content_length: content_length
		chunked:        chunked
		bad:            bad
	}
}

// http_response_complete reports whether `raw` already holds a full HTTP/1.1
// response: headers (CRLFCRLF) + either the chunked terminator or the whole
// Content-Length body (chunked wins, as in the parser). This lets the client
// stop WITHOUT waiting for the server to close the socket — a keep-alive
// server (e.g. picoev) never sends EOF, so a read-to-EOF client would hang.
// With neither length nor chunking, or a Content-Length that is not a number,
// it returns false and the caller reads until the socket closes; the parser
// then refuses a bad or short framing (CXER4536).
fn http_response_complete(raw []u8) bool {
	s := raw.bytestr()
	he := s.index('\r\n\r\n') or { return false }
	body_start := he + 4
	f := http_header_framing(s[..he])
	if f.chunked {
		return s.ends_with('\r\n0\r\n\r\n') || s.ends_with('\n0\r\n\r\n')
	}
	if f.bad {
		return false
	}
	if f.content_length >= 0 {
		return raw.len >= body_start + f.content_length
	}
	return false
}

// HttpReqOpts bundles the per-request behavior knobs (§3.1) that the verb layer
// parses from the opts map and threads through the request + redirect loop.
pub struct HttpReqOpts {
pub mut:
	tls_verify           bool = true
	tls_ca               string
	follow_redirects     bool = true
	max_redirects        int  = 10
	legacy_post_redirect bool
	auto_decompress      bool = true
	max_body_bytes       int  = 67108864 // 64 MiB (§3.1)
	// §3.1's response-head bounds and §2.4's opt-in escalation
	// (cx-core-code#372: accepted by every verb, read by none)
	max_header_bytes     int  = 65536 // 64 KiB: the head's size, CXER4531 past it
	max_headers          int  = 100 // the head's header count, CXER4531 past it
	raise_for_status     bool // a non-2xx final response is CXER4533 carrying it
	// timeout: the §4.5 WHOLE-REQUEST deadline (connect + every redirect hop +
	// body read), default 30s, surfaced as CXER4534. Distinct from (and the
	// reason for existing despite) the net layer's bounds: connect is
	// select-bounded at 5s and each single read at the 30s socket default, but
	// a response that keeps dribbling bytes resets the per-read clock every
	// time — an LLM upstream streaming a generation holds a connection (and on
	// a served path, its reactor — cx #275) for MINUTES with no single read
	// ever timing out. Only a whole-request budget bounds that.
	timeout_ms           i64 = 30_000
	// timeout_fault: a `timeout` opt that is not a duration (`{timeout: 10}`),
	// named so the request refuses it, CXER0100, at http_do_request — the ONE
	// funnel every verb reaches (RULED: HTTPTO-1, #1702). Empty when absent or
	// a duration.
	timeout_fault        string
	// deadline_at: absolute time.ticks() cutoff, stamped ONCE by
	// http_do_request so all redirect hops spend from the same budget. 0 =
	// not yet stamped.
	deadline_at          i64
	// tls: the net `tls::map` §3.1 already promised was "passed verbatim to
	// net" (RULED: 1396-a §2). tls_verify/tls_ca above stay as the
	// documented top-level SHORTHAND and are folded into this struct by
	// http_parse_req_opts, so the dial reads one thing.
	tls                  NetTlsClientOpts
	// proxy: the forward proxy this request goes through, as
	// `http://[user:pass@]host:port` (§3.1, RULED: 1396-a §4). Empty = a
	// direct dial. An https target tunnels with CONNECT; an http target is
	// forwarded with an absolute-form request line.
	proxy                string
}

// HttpProxy is a parsed `proxy` URL. `auth` is the already-encoded
// `Proxy-Authorization` header VALUE (empty when the URL carried no
// userinfo).
struct HttpProxy {
	host string
	port int
	auth string
}

// http_parse_proxy_url parses `http://[user:pass@]host[:port]`. A
// malformed or non-http proxy URL yields none — the caller then dials
// direct rather than silently reaching a host the grant never named.
fn http_parse_proxy_url(u string) ?HttpProxy {
	mut rest := u.trim_space()
	if rest == '' {
		return none
	}
	mut scheme := 'http'
	if idx := rest.index('://') {
		scheme = rest[..idx].to_lower()
		rest = rest[idx + 3..]
	}
	if scheme != 'http' {
		return none
	}
	if sl := rest.index('/') {
		rest = rest[..sl]
	}
	mut auth := ''
	if at := rest.last_index('@') {
		userinfo := rest[..at]
		rest = rest[at + 1..]
		if userinfo != '' {
			auth = 'Basic ' + base64.encode_str(http_proxy_userinfo_decode(userinfo))
		}
	}
	host, port_s := http_authority(rest)
	if host == '' {
		return none
	}
	port := if port_s == '' { 80 } else { port_s.int() }
	if port <= 0 {
		return none
	}
	return HttpProxy{
		host: host
		port: port
		auth: auth
	}
}

// http_env_proxy_for is the CONVENIENCE layer of RULED: 1396-a §4: an
// explicit `transport.proxy` always wins, and only when there is none do
// `HTTPS_PROXY` / `HTTP_PROXY` (and their lowercase spellings) apply —
// under the `env` grant ALONE, because reading the environment is an
// effect. `NO_PROXY` is the usual host / `.suffix` / `*` list and takes
// the target back off the proxy.
//
// Without `--allow-env` nothing here is read and a program's reach is
// exactly what its opts say — which is the property a test lane needs:
// it must not silently inherit the developer's corporate proxy.
fn http_env_proxy_for(scheme string, host string) string {
	if !cap_allowed('env') {
		return ''
	}
	if _ := cap_guard('env', 'HTTPS_PROXY') {
		return ''
	}
	names := if scheme == 'https' {
		['HTTPS_PROXY', 'https_proxy']
	} else {
		['HTTP_PROXY', 'http_proxy']
	}
	mut url := ''
	for n in names {
		v := os.getenv(n)
		if v != '' {
			url = v
			break
		}
	}
	if url == '' {
		return ''
	}
	no := if v := http_first_env(['NO_PROXY', 'no_proxy']) { v } else { '' }
	if http_no_proxy_matches(no, host) {
		return ''
	}
	return url
}

fn http_first_env(names []string) ?string {
	for n in names {
		v := os.getenv(n)
		if v != '' {
			return v
		}
	}
	return none
}

// http_no_proxy_matches implements the de-facto NO_PROXY list: `*`
// disables the proxy entirely, an entry matches the host exactly, and a
// leading-dot (or bare suffix) entry matches any sub-domain of it. Ports
// on entries are ignored — the list is about hosts.
fn http_no_proxy_matches(list string, host string) bool {
	if list.trim_space() == '' {
		return false
	}
	h := host.to_lower()
	for raw in list.split(',') {
		mut e := raw.trim_space().to_lower()
		if e == '' {
			continue
		}
		if e == '*' {
			return true
		}
		if ci := e.index(':') {
			e = e[..ci]
		}
		if e.starts_with('.') {
			if h == e[1..] || h.ends_with(e) {
				return true
			}
			continue
		}
		if h == e || h.ends_with('.' + e) {
			return true
		}
	}
	return false
}

// http_proxy_userinfo_decode percent-decodes the userinfo before it is
// base64'd: a password with an `@` or `:` in it can only appear in the
// URL percent-encoded, and encoding the ESCAPE rather than the character
// would authenticate as the wrong credential.
fn http_proxy_userinfo_decode(s string) string {
	mut out := []u8{cap: s.len}
	mut i := 0
	for i < s.len {
		if s[i] == `%` && i + 2 < s.len {
			hi := http_hex_val(s[i + 1])
			lo := http_hex_val(s[i + 2])
			if hi >= 0 && lo >= 0 {
				out << u8(hi * 16 + lo)
				i += 3
				continue
			}
		}
		out << s[i]
		i++
	}
	return out.bytestr()
}

fn http_hex_val(c u8) int {
	return match true {
		c >= `0` && c <= `9` { int(c - `0`) }
		c >= `a` && c <= `f` { int(c - `a`) + 10 }
		c >= `A` && c <= `F` { int(c - `A`) + 10 }
		else { -1 }
	}
}

// http_req_opts_no_redirect parses a transport map and then forces
// redirect-following OFF, whatever the map said (RULED: 1396-a §5).
//
// It exists so that "a token-endpoint POST never follows a redirect" is
// a property of ONE function an offline test can call, rather than of a
// call site that only a live 3xx could catch. oidc's token POST is its
// only caller; the wire behaviour is graded by the interop lane's
// `token-post-no-redirect` row.
pub fn http_req_opts_no_redirect(opts cx.Node) HttpReqOpts {
	mut o := http_parse_req_opts(opts)
	o.follow_redirects = false
	return o
}

// http_parse_req_opts reads the redirect/decompress/tls opts off the per-call
// (or client) opts map; absent keys keep the §3.1 defaults.
fn http_parse_req_opts(opts cx.Node) HttpReqOpts {
	mut o := HttpReqOpts{}
	o.tls_verify, o.tls_ca = http_opts_tls(opts)
	// §3.1's `tls` map, read by net's OWN parser (net_core.v) so the
	// http client and `[$net:dial-tls]` cannot disagree about a key
	// (RULED: 1396-a §2). The top-level `verify`/`ca` remain the
	// documented shorthand: they seed the map, and an explicit `tls.*`
	// key wins because it is the more specific spelling.
	mut t := net_parse_tls_client_opts(opts)
	if !net_opts_tls_has(opts, 'verify') {
		t.verify = o.tls_verify
	}
	if t.ca == '' {
		t.ca = o.tls_ca
	}
	o.tls = t
	o.tls_verify = t.verify
	o.tls_ca = t.ca
	o.proxy = http_map_entry_str(opts, 'proxy')
	if v := http_map_entry_bool(opts, 'follow-redirects') {
		o.follow_redirects = v
	}
	if v := http_map_entry_int(opts, 'max-redirects') {
		o.max_redirects = v
	}
	if v := http_map_entry_bool(opts, 'legacy-post-redirect') {
		o.legacy_post_redirect = v
	}
	if v := http_map_entry_bool(opts, 'auto-decompress') {
		o.auto_decompress = v
	}
	if v := http_map_entry_int(opts, 'max-body-bytes') {
		o.max_body_bytes = v
	}
	if v := http_map_entry_int(opts, 'max-header-bytes') {
		o.max_header_bytes = v
	}
	if v := http_map_entry_int(opts, 'max-headers') {
		o.max_headers = v
	}
	if v := http_map_entry_bool(opts, 'raise-for-status') {
		o.raise_for_status = v
	}
	// `timeout` is a duration scalar ({timeout: 5s} / {timeout: 1500ms}); an
	// absent or non-positive value keeps the 30s §3.1 default. A value that is
	// not a duration at all (`{timeout: 10}` — an int, ambiguous between ms and
	// s on its face) is REFUSED by name, CXER0100, never read as some unit and
	// never a panic (RULED: HTTPTO-1, #1702; http.md §3.1). There is
	// deliberately no infinite opt-out — §3.1 bounds are "never unbounded"; a
	// caller that needs longer states how long.
	tstr := http_map_entry_str(opts, 'timeout')
	if tstr != '' {
		if ns := duration_to_ns(tstr) {
			if ns > 0 {
				o.timeout_ms = ns / 1_000_000
			}
		} else {
			o.timeout_fault = tstr
		}
	}
	return o
}

// http_map_entry_bool / _int read a typed opt off the {k: v} map (or attrs),
// returning none when absent so the caller keeps its default.
fn http_map_entry_bool(opts cx.Node, key string) ?bool {
	s := http_map_entry_str(opts, key)
	if s == '' {
		return none
	}
	return s == 'true' || s == '1'
}

fn http_map_entry_int(opts cx.Node, key string) ?int {
	s := http_map_entry_str(opts, key)
	if s == '' {
		return none
	}
	return s.int()
}

// http_do_request performs a request and follows redirects per §4.3, then
// applies §4.4 content-decoding to the final response. The single-hop transport
// is http_do_single; this wraps it with the redirect state machine (method/body
// matrix, cross-origin Authorization/Cookie scrub, cycle + max-redirect bounds).
fn http_do_request(method string, url string, extra_headers [][]string, body []u8, opts HttpReqOpts) cx.Node {
	if opts.timeout_fault != '' {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: the `timeout` opt wants a duration (`10s`, `1500ms`), got `${opts.timeout_fault}` — an int is no unit, so it is refused rather than read as one (http.md §3.1, RULED: HTTPTO-1)')
	}
	mut cur_method := method
	mut cur_url := url
	mut cur_body := body.clone()
	mut cur_headers := extra_headers.clone()
	// §4.4: a client that decodes gzip asks for it (cx-core-code#381) — a
	// server that compresses only on request otherwise always answers raw. A
	// caller's own Accept-Encoding is sent as given; auto-decompress false adds
	// none (the body is then the caller's to decode, so nothing is asked for).
	if opts.auto_decompress && !cur_headers.any(it[0].to_lower() == 'accept-encoding') {
		cur_headers << ['Accept-Encoding', 'gzip']
	}
	mut visited := []string{}
	// §4.5: one whole-request budget, stamped here so every redirect hop —
	// connects, writes, and reads alike — spends from the same clock.
	mut dopts := opts
	dopts.deadline_at = time.ticks() + dopts.timeout_ms
	for hop := 0; ; hop++ {
		if time.ticks() >= dopts.deadline_at {
			return mk_err(http_err_request_timeout, 'E_HTTP_REQUEST_TIMEOUT: whole-request timeout (${dopts.timeout_ms}ms) exceeded after ${hop} redirect hop(s)')
		}
		resp := http_do_single(cur_method, cur_url, cur_headers, cur_body, dopts)
		if is_err_value(resp) {
			return resp
		}
		status := http_response_status(resp)
		if !opts.follow_redirects || status !in [301, 302, 303, 307, 308] {
			return http_raise_for_status(http_decode_response(resp, opts), opts)
		}
		// followable 3xx — enforce the redirect bound BEFORE the next hop.
		if hop >= opts.max_redirects {
			return mk_err(http_err_too_many_redirects, 'E_HTTP_TOO_MANY_REDIRECTS: exceeded max-redirects (${opts.max_redirects})')
		}
		loc := http_response_header(resp, 'location')
		if loc == '' {
			return mk_err(http_err_redirect_invalid, 'E_HTTP_REDIRECT_INVALID: 3xx with no Location')
		}
		next_url := http_join_url(cur_url, loc)
		if next_url == '' {
			return mk_err(http_err_redirect_invalid, 'E_HTTP_REDIRECT_INVALID: unparseable Location "${loc}"')
		}
		if next_url in visited || next_url == cur_url {
			return mk_err(http_err_redirect_loop, 'E_HTTP_REDIRECT_LOOP: cycle at ${next_url}')
		}
		visited << cur_url
		// §4.3 method/body matrix.
		mut next_method := cur_method
		mut next_body := cur_body.clone()
		match status {
			303 {
				// → GET (HEAD stays HEAD); body dropped.
				if cur_method != 'HEAD' {
					next_method = 'GET'
				}
				next_body = []u8{}
			}
			301, 302 {
				// preserve, unless legacy POST→GET rewrite is requested.
				if opts.legacy_post_redirect && cur_method == 'POST' {
					next_method = 'GET'
					next_body = []u8{}
				}
			}
			else {} // 307/308: method + body invariant
		}
		// cross-origin (scheme+host+port) → drop Authorization + Cookie (§4.3).
		if http_origin(next_url) != http_origin(cur_url) {
			cur_headers = http_drop_auth_cookie(cur_headers)
		}
		cur_method = next_method
		cur_body = next_body.clone()
		cur_url = next_url
	}
	return mk_err(http_err_redirect_loop, 'E_HTTP_REDIRECT_LOOP: redirect loop did not terminate')
}

// http_raise_for_status — §2.4's opt-in escalation (cx-core-code#372): under
// `raise-for-status` a final response that is not 2xx is
// `[err code=cx-err:CXER4533 status=N [response …]]`, the response whole as its
// child; otherwise the response (or an err) passes as it is.
fn http_raise_for_status(resp cx.Node, opts HttpReqOpts) cx.Node {
	if !opts.raise_for_status || is_err_value(resp) {
		return resp
	}
	st := http_response_status(resp)
	if st >= 200 && st <= 299 {
		return resp
	}
	mut e := mk_err('cx-err:CXER4533', 'E_HTTP_STATUS: the response status is ${st} and raise-for-status is set').element()
	e.attrs << cx.Attribute{
		name:  'status'
		value: cx.sv_of(st.str())
	}
	e.items << resp
	return cx.mk_element(e)
}

// http_head_limits — §3.1's max-header-bytes / max-headers over a response
// head (cx-core-code#372), CXER4531 past either; none within both (or with no
// head, which http_parse_response refuses itself).
fn http_head_limits(raw []u8, opts HttpReqOpts) ?cx.Node {
	term := http_head_end(raw)
	if term < 0 {
		return none
	}
	if opts.max_header_bytes > 0 && term > opts.max_header_bytes {
		return mk_err('cx-err:CXER4531', 'E_HTTP_HEADERS_TOO_LARGE: the response head is ${term} bytes, over max-header-bytes (${opts.max_header_bytes})')
	}
	if opts.max_headers > 0 {
		mut n := 0
		for i := 0; i + 1 < term; i++ {
			if raw[i] == `\r` && raw[i + 1] == `\n` {
				n++
			}
		}
		// a head of N headers holds N CRLFs before its terminator: one after
		// the status line and one between each two headers
		if n > opts.max_headers {
			return mk_err('cx-err:CXER4531', 'E_HTTP_HEADERS_TOO_LARGE: the response carries ${n} headers, over max-headers (${opts.max_headers})')
		}
	}
	return none
}

// http_response_status reads the numeric status off a parsed [response].
fn http_response_status(resp cx.Node) int {
	if e := http_elem(resp) {
		if s := http_attr(e, 'status') {
			return s.int()
		}
	}
	return 0
}

// http_response_header returns the first response header whose name matches
// `name` case-insensitively, or '' (the parsed [response] carries [header
// name= value=] children under [headers], §2.2).
fn http_response_header(resp cx.Node, name string) string {
	e := http_elem(resp) or { return '' }
	ln := name.to_lower()
	for h in http_header_elems(e) {
		hn := http_attr(h, 'name') or { continue }
		if hn.to_lower() == ln {
			return http_attr(h, 'value') or { '' }
		}
	}
	return ''
}

// http_origin returns scheme://host:port (the effective port) for cross-origin
// comparison (§4.3 Authorization/Cookie scrub).
fn http_origin(url string) string {
	scheme, host, port, _ := http_url_parts(url)
	return '${scheme}://${host.to_lower()}:${port}'
}

// http_drop_auth_cookie removes Authorization + Cookie request headers (dropped
// on a cross-origin redirect, §4.3 — http carries no cookie state).
fn http_drop_auth_cookie(headers [][]string) [][]string {
	mut out := [][]string{}
	for h in headers {
		ln := h[0].to_lower()
		if ln == 'authorization' || ln == 'cookie' {
			continue
		}
		out << h
	}
	return out
}

// http_join_url resolves a (possibly relative) Location against the current URL
// per RFC 3986 §5 (the cases redirects use): absolute URL passes through; an
// absolute-path ("/x") replaces the path; a bare relative ref resolves against
// the current directory. Returns '' on an unusable Location.
fn http_join_url(base string, loc string) string {
	l := loc.trim_space()
	if l == '' {
		return ''
	}
	lscheme, _ := http_split_scheme(l)
	if lscheme == 'http' || lscheme == 'https' {
		return l // absolute
	}
	if l.starts_with('//') {
		// scheme-relative: inherit the base scheme.
		bscheme, _ := http_split_scheme(base)
		return '${bscheme}:${l}'
	}
	bscheme, brest := http_split_scheme(base)
	bauth := brest.all_before('/')
	if bauth == '' {
		return ''
	}
	if l.starts_with('/') {
		return '${bscheme}://${bauth}${l}' // absolute-path
	}
	// relative reference: resolve against the base's directory.
	mut bpath := '/'
	if sl := brest.index('/') {
		bpath = brest[sl..]
	}
	// strip query/fragment, then drop the last segment to get the directory.
	mut dir := bpath
	if q := dir.index('?') {
		dir = dir[..q]
	}
	if li := dir.last_index('/') {
		dir = dir[..li + 1]
	} else {
		dir = '/'
	}
	return '${bscheme}://${bauth}${dir}${l}'
}

// http_decode_response applies §4.4 content-decoding to the final response. A
// gzip/zstd Content-Encoding (incl. a stacked list, undone in reverse order of
// application) is decoded: the decoded octets become [body] (so body-bytes /
// body-text see the decoded entity), the compressed octets are preserved as
// [body-wire] (body-bytes-wire), the response gains content-decoded=true, and
// the wire headers (Content-Encoding + the original Content-Length) are left
// verbatim and inspectable. An unsupported coding (deflate/br/unknown) leaves the
// body raw with NO marker — the raw-passthrough fallback, no partial decode.
// Decode failure → CXER4532; a decoded length over max-body-bytes → CXER4530.
fn http_decode_response(resp cx.Node, opts HttpReqOpts) cx.Node {
	if !opts.auto_decompress {
		return resp
	}
	e := http_elem(resp) or { return resp }
	enc := http_response_header(resp, 'content-encoding').trim_space().to_lower()
	if enc == '' || enc == 'identity' {
		return resp
	}
	mut codings := []string{}
	for c in enc.split(',') {
		cc := c.trim_space()
		if cc != '' {
			codings << cc
		}
	}
	for c in codings {
		if c !in ['gzip', 'zstd', 'identity'] {
			return resp // raw-passthrough: any unsupported coding leaves the body raw
		}
	}
	wire := http_body_octets(e)
	mut data := wire.clone()
	for i := codings.len - 1; i >= 0; i-- {
		c := codings[i]
		if c == 'identity' {
			continue
		}
		decoded := if c == 'gzip' {
			gzip.decompress(data) or {
				return mk_err(http_err_content_decode, 'E_HTTP_CONTENT_DECODE: gzip decode failed: ${err.msg()}')
			}
		} else {
			zstd.decompress(data) or {
				return mk_err(http_err_content_decode, 'E_HTTP_CONTENT_DECODE: zstd decode failed: ${err.msg()}')
			}
		}
		if decoded.len > opts.max_body_bytes {
			return mk_err(http_err_body_too_large, 'E_HTTP_BODY_TOO_LARGE: decoded body exceeds max-body-bytes (${opts.max_body_bytes})')
		}
		data = decoded.clone()
	}
	return http_response_decoded(e, data, wire)
}

// http_response_decoded rebuilds a [response] with the decoded body as [body],
// the compressed entity preserved as [body-wire], and a content-decoded=true
// marker; all other attrs + the [headers] block are kept verbatim.
fn http_response_decoded(e cx.Element, decoded []u8, wire []u8) cx.Node {
	mut attrs := e.attrs.clone()
	attrs << cx.Attribute{
		name:  'content-decoded'
		value: cx.sv_of(true)
	}
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() && it.element_head().name == 'body' {
			continue // replaced below
		}
		items << it
	}
	items << cx.mk_element(cx.Element{
		name:  'body'
		items: [cx.mk_string(decoded.bytestr())]
	})
	items << cx.mk_element(cx.Element{
		name:  'body-wire'
		items: [cx.mk_string(wire.bytestr())]
	})
	return cx.mk_element(cx.Element{
		name:  'response'
		attrs: attrs
		items: items
	})
}

// ── #234 client connection pool (§5.2 keep-alive reuse) ───────────────────────
//
// http_do_single keeps the connection OPEN after a fully-framed keep-alive
// response and parks it in a process-global pool keyed by
// scheme://host:port + TLS identity (verify flag + CA), so the next request to
// the same origin reuses the TCP (and TLS session) instead of re-dialing —
// the client half of the §5.2 keep-alive the server has honored since #234.1.
// Discipline:
//   - a conn is poolable only when the response was DEFINITELY framed
//     (Content-Length satisfied / chunked terminator seen — never read-to-EOF)
//     AND the server did not say `Connection: close` AND it spoke HTTP/1.1;
//   - a pooled conn that proves stale (write fails, or zero response bytes —
//     the server closed it while parked) is dropped and the request REDIALS
//     ONCE on a fresh conn. The retry fires only when no response byte was
//     received, so a request is never replayed after a partial response;
//   - idle conns are evicted after http_pool_idle_ms (§5.2 60s) — lazily on
//     take, and by an opportunistic sweep on every park;
//   - per-key and total caps bound parked fds; per-key overflow closes the new
//     conn, total overflow evicts the least recently parked idle conn (#336).
// The pool holds only IDLE conns (a taken conn is owned exclusively by its
// request), so no two requests ever share a socket.

const http_pool_idle_ms = i64(60000) // §5.2: idle keep-alive eviction window
const http_pool_max_per_key = 8
const http_pool_max_total = 64

// HttpPoolConn — one client connection (plain TCP, or TLS when ssl is set).
@[heap]
struct HttpPoolConn {
mut:
	tcp     &net.TcpConn
	ssl     &mbedtls.SSLConn = unsafe { nil } // non-nil ⇒ https (TLS over tcp)
	last_ms i64 // time.ticks() when parked (idle-eviction clock)
	// a read or write on it failed: the close sends no close_notify (a write
	// to a reset socket can raise SIGPIPE; the peer is gone either way)
	dead bool
}

__global (
	g_http_pool_mu    &sync.Mutex
	g_http_pool       map[string][]&HttpPoolConn
	g_http_pool_total int
)

// (the pool mutex/map are initialized in the module init() in stdlib_codec.v —
// one init per module — once, before any thread, so locking is race-free
// thereafter; same pattern as the store discovery globals.)

// http_pool_key — pooled conns are origin- AND trust-scoped: two requests with
// different verify/CA settings never share a socket. The CA PEM rides in the
// key verbatim (a handful of origins at most — compactness is irrelevant,
// correctness is not).
// http_pool_key identifies a REUSABLE connection. Every transport
// setting that changes what the socket IS belongs in it (RULED: 1396-a
// §2/§4): a conn dialled with a client certificate, a different trust
// anchor, a pin, an SNI override or through a proxy must never be handed
// to a request that asked for none of those.
fn http_pool_key(scheme string, host string, port int, o HttpReqOpts) string {
	t := o.tls
	return '${scheme}://${host}:${port}|v=${t.verify}|ca=${t.ca}|cert=${t.cert.len}:${t.key.len}|pin=${t.pins.join(',')}|mv=${t.min_version}|sni=${t.server_name}|px=${o.proxy}'
}

fn (mut c HttpPoolConn) pool_close() {
	if c.ssl != unsafe { nil } {
		// cx-core-code#332: end the TLS stream in-protocol, so a peer that
		// reads to the end of an unframed stream sees a clean end
		if !c.dead {
			net_tls_close_notify(mut c.ssl)
		}
		c.ssl.close() or {}
	}
	c.tcp.close() or {}
}

fn (mut c HttpPoolConn) pool_write_string(s string) ! {
	if c.ssl != unsafe { nil } {
		c.ssl.write_string(s) or {
			c.dead = true
			return err
		}
		return
	}
	c.tcp.write_string(s) or {
		c.dead = true
		return err
	}
}

fn (mut c HttpPoolConn) pool_write(b []u8) ! {
	if c.ssl != unsafe { nil } {
		c.ssl.write(b) or {
			c.dead = true
			return err
		}
		return
	}
	c.tcp.write(b) or {
		c.dead = true
		return err
	}
}

fn (mut c HttpPoolConn) pool_read(mut buf []u8) !int {
	if c.ssl != unsafe { nil } {
		return c.ssl.read(mut buf) or {
			c.dead = true
			return err
		}
	}
	return c.tcp.read(mut buf) or {
		c.dead = true
		return err
	}
}

// http_pool_take pops the freshest idle conn for `key` (LIFO — the most
// recently parked is the least likely to have been closed by the server),
// closing any idle-expired ones it walks past.
fn http_pool_take(key string) ?&HttpPoolConn {
	g_http_pool_mu.lock()
	now := time.ticks()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if key !in g_http_pool {
		g_http_pool_mu.unlock()
		return none
	}
	mut list := unsafe { g_http_pool[key] }
	mut expired := []&HttpPoolConn{}
	mut found := &HttpPoolConn(unsafe { nil })
	for list.len > 0 {
		mut pc := list.pop()
		g_http_pool_total--
		if now - pc.last_ms <= http_pool_idle_ms {
			found = pc
			break
		}
		expired << pc
	}
	g_http_pool[key] = list
	g_http_pool_mu.unlock()
	for mut pc in expired {
		pc.pool_close()
	}
	if found == unsafe { nil } {
		return none
	}
	return found
}

// http_pool_put parks a conn for reuse, sweeping idle-expired conns across the
// whole pool while it holds the lock. Per-key overflow closes the conn instead
// of parking it; at the total cap the least recently parked idle conn (any
// key) is closed and this one parked (cx-core-code#336).
fn http_pool_put(key string, mut pc HttpPoolConn) {
	now := time.ticks()
	pc.last_ms = now
	mut to_close := []&HttpPoolConn{}
	g_http_pool_mu.lock()
	// opportunistic sweep: drop idle-expired conns everywhere.
	for k, list in g_http_pool {
		mut kept := []&HttpPoolConn{cap: list.len}
		for c in list {
			if now - c.last_ms <= http_pool_idle_ms {
				kept << c
			} else {
				to_close << c
				g_http_pool_total--
			}
		}
		g_http_pool[k] = kept
	}
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	key_len := if key in g_http_pool { unsafe { g_http_pool[key] }.len } else { 0 }
	if key_len >= http_pool_max_per_key {
		g_http_pool_mu.unlock()
		for mut c in to_close {
			c.pool_close()
		}
		pc.pool_close()
		return
	}
	if g_http_pool_total >= http_pool_max_total {
		// cx-core-code#336: at the total cap, evict the least recently parked
		// idle conn and park the new one. Closing the new one instead left a
		// pool full of conns to origins no longer used, and every later
		// request dialled and closed its own conn for up to the idle window.
		// Each key's list is in park order, so its [0] is that key's oldest.
		mut victim_key := ''
		mut victim_ms := i64(0)
		for k, l in g_http_pool {
			if l.len > 0 && (victim_key == '' || l[0].last_ms < victim_ms) {
				victim_key = k
				victim_ms = l[0].last_ms
			}
		}
		if victim_key == '' {
			// no idle conn to evict (the count says full): close the new one
			g_http_pool_mu.unlock()
			for mut c in to_close {
				c.pool_close()
			}
			pc.pool_close()
			return
		}
		vl := unsafe { g_http_pool[victim_key] }
		to_close << vl[0]
		g_http_pool[victim_key] = vl[1..].clone()
		g_http_pool_total--
	}
	mut list := unsafe { if key in g_http_pool { g_http_pool[key] } else { []&HttpPoolConn{} } }
	list << pc
	g_http_pool[key] = list
	g_http_pool_total++
	g_http_pool_mu.unlock()
	for mut c in to_close {
		c.pool_close()
	}
}

// http_conn_exchange writes one request and reads its response off `pc`.
// Returns (raw, complete, werr): werr != '' ⇒ the WRITE failed (no response
// byte consumed — safe to redial); werr == 'too-large' ⇒ the response blew the
// cap (hard error, never retried); werr 'read: …' ⇒ the read ended abnormally
// after response bytes arrived — a reset, a socket error, or a TLS connection
// closed with no close_notify (cx-core-code#332): the response is cut, never
// parsed and never sent again; otherwise raw holds whatever arrived
// (possibly empty ⇒ the conn was dead — a pooled caller redials, a fresh
// caller parses the empty read into the honest invalid-response error, exactly
// as before) and `complete` reports definite framing (poolability input).
fn http_conn_exchange(mut pc HttpPoolConn, method string, head string, body []u8, max_resp int, deadline_at i64) ([]u8, bool, string) {
	pc.pool_write_string(head) or { return []u8{}, false, 'write request: ${err.msg()}' }
	if body.len > 0 {
		pc.pool_write(body) or { return []u8{}, false, 'write body: ${err.msg()}' }
	}
	// cx-core-code#369 (https://github.com/cx-home/cx-platform-net/issues/33):
	// the read is linear in the response. One read buffer is reused for every
	// read; the head is found once (HttpRespScan scans only bytes not yet
	// searched) and completeness after it is a length compare (Content-Length)
	// or a look at the last bytes (chunked) — never a copy of what was read.
	// Before, every 8 KB read copied the whole buffer to a string twice to ask
	// "complete?": a 50 MB body took 10.8 s, 86 % of it memmove + GC zeroing.
	mut raw := []u8{cap: http_read_chunk}
	mut tmp := []u8{len: http_read_chunk}
	mut sc := HttpRespScan{}
	mut complete := false
	for {
		// §4.5 whole-request budget: each read may spend at most what remains
		// of THIS REQUEST's deadline — a per-read socket timeout alone is
		// defeated by a dribbling upstream (every arriving byte resets it).
		// The socket read timeout is (re)armed to the shrinking remainder
		// before every read, and a read failure PAST the deadline is the
		// timeout regardless of the error's shape (tcp and tls surface
		// deadline lapses differently; wall-clock classification covers both).
		rem_ms := deadline_at - time.ticks()
		if rem_ms <= 0 {
			return raw, complete, 'timeout'
		}
		pc.tcp.set_read_timeout(rem_ms * time.millisecond)
		if pc.ssl != unsafe { nil } {
			pc.ssl.read_timeout = rem_ms * time.millisecond
		}
		n := pc.pool_read(mut tmp) or {
			if time.ticks() >= deadline_at {
				return raw, complete, 'timeout'
			}
			// A TLS-layer failure before the first response byte is the
			// peer refusing the session, not an empty response: under TLS
			// 1.3 the client's side of the handshake completes before the
			// server has read the client's Certificate, so a listener that
			// requires one refuses on the FIRST read (cx-home/v#81).
			if pc.ssl != unsafe { nil } && raw.len == 0 && http_tls_refusal_code(err.code()) {
				return raw, false, 'tls: ${err.msg()} (mbedtls -0x${(-err.code()):04X})'
			}
			if err.code() == net.err_timed_out_code
				|| (pc.ssl != unsafe { nil } && err.code() == -0x6800) {
				return raw, complete, 'timeout'
			}
			// No byte yet: the conn was dead (a pooled caller redials, a
			// fresh caller parses the empty read), as before.
			if raw.len == 0 {
				break
			}
			// cx-core-code#332: the reason the read ended decides whether the
			// bytes are a response. A plain EOF is the peer's clean end (the
			// parser judges the framing). On TLS, io.Eof is the TCP side
			// closing with NO close_notify (mbedtls turns CONN_EOF into a
			// read of 0, the V wrapper into io.Eof): a truncation, as is a
			// reset or any other socket or record error.
			if err is io.Eof {
				if pc.ssl == unsafe { nil } {
					break
				}
				return raw, false, 'read: the TLS connection closed with no close_notify after ${raw.len} bytes'
			}
			return raw, false, 'read: ${err.msg()} after ${raw.len} bytes'
		}
		if n <= 0 {
			break
		}
		raw << tmp[..n]
		done := sc.complete(mut raw, method, max_resp)
		// The ceiling bounds the BODY (a 64 MiB body is admitted, its head
		// on top); before the head has ended it bounds what was read.
		if (sc.head_end < 0 && raw.len > max_resp)
			|| (sc.head_end >= 0 && raw.len - sc.body_start > max_resp) {
			return raw, false, 'too-large'
		}
		if done {
			complete = true
			break
		}
	}
	return raw, complete, ''
}

// http_read_chunk — the exchange loop's read size (cx-core-code#369).
const http_read_chunk = 65536

// HttpRespScan — what the exchange loop knows about the response read so far
// (cx-core-code#369): where the head ends (found once, by scanning only the
// bytes not searched before) and the framing it declares.
struct HttpRespScan {
mut:
	scanned    int
	head_end   int = -1
	body_start int
	no_body    bool
	chunked    bool
	bad        bool
	cl         int = -1
}

// complete — http_exchange_complete's answer for `raw` without copying it: a
// HEAD response and 204/304 are complete at the header terminator, chunked at
// its terminating chunk (the last bytes), Content-Length at head + length;
// anything else (no framing, a bad Content-Length) reads until the socket
// ends, as before. When the head first ends and a Content-Length within
// `max_resp` is declared, `raw` is sized once to hold the whole response.
fn (mut sc HttpRespScan) complete(mut raw []u8, method string, max_resp int) bool {
	if sc.head_end < 0 {
		mut i := if sc.scanned > 3 { sc.scanned - 3 } else { 0 }
		for i + 3 < raw.len {
			if raw[i] == `\r` && raw[i + 1] == `\n` && raw[i + 2] == `\r` && raw[i + 3] == `\n` {
				sc.head_end = i
				break
			}
			i++
		}
		if sc.head_end < 0 {
			sc.scanned = raw.len
			return false
		}
		sc.body_start = sc.head_end + 4
		head := raw[..sc.head_end].bytestr()
		if method == 'HEAD' {
			sc.no_body = true
		} else {
			sl := head.all_before('\r\n').split(' ')
			if sl.len >= 2 {
				st := sl[1].int()
				if st == 204 || st == 304 {
					sc.no_body = true
				}
			}
		}
		f := http_header_framing(head)
		sc.chunked = f.chunked
		sc.bad = f.bad
		sc.cl = f.content_length
		if !sc.no_body && !sc.chunked && !sc.bad && sc.cl > 0 && sc.cl <= max_resp {
			// cx-core-code#380: sized EXACTLY (+1: the NUL the response's
			// bytes node keeps after the body, http_body_node_of) — ensure_cap
			// rounds up to a power of two (a 49.3 MiB body took a 64 MiB
			// buffer). One move of the bytes read so far (the head and the
			// first read's body), never a doubling.
			need := sc.body_start + sc.cl + 1
			if raw.cap < need {
				mut sized := []u8{cap: need}
				sized << raw
				unsafe {
					raw = sized
				}
			}
		}
	}
	if sc.no_body {
		return true
	}
	if sc.chunked {
		// s.ends_with('\n0\r\n\r\n') on the bytes (http_response_complete)
		return raw.len >= 6 && raw[raw.len - 6] == `\n` && raw[raw.len - 5] == `0`
			&& raw[raw.len - 4] == `\r` && raw[raw.len - 3] == `\n` && raw[raw.len - 2] == `\r`
			&& raw[raw.len - 1] == `\n`
	}
	if sc.bad {
		return false
	}
	if sc.cl >= 0 {
		return raw.len >= sc.body_start + sc.cl
	}
	return false
}

// http_tls_refusal_code — an mbedtls SSL-module error (the -0x6000..-0x7F80
// band of ssl.h) other than its timeout: the record layer or an alert ended
// the session. A network-module code (connection reset, -0x0050) and the
// orderly EOF are not refusals — the exchange keeps reading those as an
// empty or short response, as before.
fn http_tls_refusal_code(c int) bool {
	return c <= -0x6000 && c >= -0x7FFF && c != -0x6800
}

// http_exchange_complete — response completeness for the exchange loop. A HEAD
// response and the 204/304 statuses are complete at the header terminator:
// they NEVER carry a body, even when a Content-Length is advertised, so
// waiting on framing would hang against a keep-alive server (the old
// `Connection: close` client was rescued by the server's EOF; a pooled client
// must not rely on one). Everything else defers to http_response_complete
// (Content-Length / chunked framing).
fn http_exchange_complete(raw []u8, method string) bool {
	s := raw.bytestr()
	he := s.index('\r\n\r\n') or { return false }
	if method == 'HEAD' {
		return true
	}
	sl := s[..he].split('\r\n')[0].split(' ')
	if sl.len >= 2 {
		st := sl[1].int()
		if st == 204 || st == 304 {
			return true
		}
	}
	return http_response_complete(raw)
}

// http_conn_poolable — the response permits reuse: definitely framed (never
// read-to-EOF), HTTP/1.1, and no `Connection: close` from the server.
fn http_conn_poolable(raw []u8, complete bool) bool {
	if !complete {
		return false
	}
	// cx-core-code#380: only the head becomes a string — raw.bytestr() copied
	// the whole response (a third body-size block for a 49.3 MiB page)
	he := http_head_end(raw)
	if he < 0 {
		return false
	}
	lines := raw[..he].bytestr().split('\r\n')
	if lines.len == 0 || !lines[0].starts_with('HTTP/1.1') {
		return false
	}
	for i in 1 .. lines.len {
		ln := lines[i]
		ci := ln.index(':') or { continue }
		if ln[..ci].trim_space().to_lower() == 'connection' {
			return !ln[ci + 1..].trim_space().to_lower().contains('close')
		}
	}
	return true // HTTP/1.1 default: persistent
}

// http_dial_conn dials (and TLS-handshakes) a fresh connection. The error
// nodes are byte-identical to the pre-pool http_do_single dial paths.
//
// RULED: 1396-a §2/§4 — the dial is where the §3.1 `tls` map finally
// lands (client certificate, SPKI pin, min-version, SNI override) and
// where a `proxy` is honoured: an https target is tunnelled with
// CONNECT and the TLS handshake then runs INSIDE the tunnel against the
// TARGET's name, so the proxy sees a hostname and never the session.
fn http_dial_conn(scheme string, host string, cands []string, port int, opts HttpReqOpts) (&HttpPoolConn, cx.Node, bool) {
	nilconn := &HttpPoolConn(unsafe { nil })
	px := http_parse_proxy_url(opts.proxy) or { HttpProxy{} }
	via_proxy := px.host != ''
	// `cands` are the §4.5-admitted addresses of whichever host THIS process
	// dials (the proxy when there is one, the origin otherwise), in the
	// resolver's order: each is tried until one connects (net.md §4.4,
	// #1776), and the error on total failure names every one with its reason.
	dial_port := if via_proxy { px.port } else { port }
	mut tcp, _ := net_dial_tcp_candidates(cands, dial_port) or {
		hostlbl := if via_proxy { px.host } else { host }
		return nilconn, mk_err(net_dial_err_code(err), 'E_HTTP: connect ${hostlbl}:${dial_port}: ${err.msg()}'), false
	}
	if scheme != 'https' {
		// A plaintext target through a proxy needs no tunnel — the request
		// line carries the absolute URL instead (http_do_single builds it).
		return &HttpPoolConn{
			tcp: tcp
		}, http_null(), true
	}
	if via_proxy {
		if e := http_proxy_connect(mut tcp, host, port, px, opts.deadline_at) {
			tcp.close() or {}
			return nilconn, e, false
		}
	}
	// real TLS via mbedTLS — ONE config builder, net_core.v's, shared with
	// [$net:dial-tls] (§3.1 "passed verbatim to net"). verify defaults true
	// against the OS trust store (§3.6); tls.ca / tls.verify override, and
	// tls.cert + tls.key present a client certificate.
	mut t := opts.tls
	mut os_ca := ''
	if t.ca == '' && t.verify {
		path, pem, berr := http_os_ca_bundle_or_err()
		if e := berr {
			tcp.close() or {}
			return nilconn, e, false
		}
		if pem != '' {
			t.ca = pem
		} else if t.cert != '' || t.key != '' {
			// mbedTLS reads verify/cert/cert_key from memory together, so a
			// client certificate forces the trust store in as CONTENT.
			t.ca = os.read_file(path) or { '' }
		} else {
			os_ca = path
		}
	}
	// http.md §4.7: the client offers ALPN `http/1.1` only by default; a
	// caller's `tls.alpn` replaces that list verbatim.
	if t.alpn.len == 0 {
		t.alpn = ['http/1.1']
	}
	cfg := net_tls_connect_config(t, os_ca)
	sni := if t.server_name != '' { t.server_name } else { host }
	mut ssl := mbedtls.new_ssl_conn(cfg) or {
		tcp.close() or {}
		return nilconn, mk_err('cx-err:CXER4512', 'E_HTTP: TLS init: ${err.msg()}'), false
	}
	ssl.connect(mut tcp, sni) or {
		tcp.close() or {}
		return nilconn, mk_err('cx-err:CXER4512', 'E_HTTP: TLS handshake ${host}:${port}: ${err.msg()}'), false
	}
	if t.pins.len > 0 {
		got := net_tls_peer_spki_sha256(mut ssl)
		if !net_tls_pin_ok(t.pins, got) {
			ssl.close() or {}
			tcp.close() or {}
			e := mk_err('cx-err:CXER4513', 'E_NET_TLS_PIN_MISMATCH: ${host}:${port} presented SPKI sha256 ${got}, none of the ${t.pins.len} configured pin(s) match')
			return nilconn, e, false
		}
	}
	// http.md §4.7: a caller's `tls.alpn` replaces the offer (net reads it,
	// cx-platform-net#9), and this client frames HTTP/1.1 only — a server that
	// selects h2/h3 is refused, never spoken to in the wrong framing.
	proto := ssl.negotiated_alpn()
	if proto == 'h2' || proto == 'h3' {
		ssl.close() or {}
		tcp.close() or {}
		return nilconn, mk_err('cx-err:CXER4536', 'E_HTTP_PROTOCOL: ${host}:${port} negotiated ALPN ${proto}; this client speaks http/1.1 (http.md §4.7)'), false
	}
	if t.alpn_required && t.alpn.len > 0 && proto == '' {
		ssl.close() or {}
		tcp.close() or {}
		return nilconn, mk_err('cx-err:CXER4512', 'E_HTTP: TLS handshake ${host}:${port}: alpn-required and the server selected none of ${t.alpn}'), false
	}
	return &HttpPoolConn{
		tcp: tcp
		ssl: ssl
	}, http_null(), true
}

// http_proxy_connect drives the CONNECT handshake on an already-dialled
// proxy socket (RULED: 1396-a §4). Returns none on a 2xx; otherwise the
// refusal, with the proxy's own status line in the message — "the proxy
// said no" without saying what it said is not debuggable.
fn http_proxy_connect(mut tcp net.TcpConn, host string, port int, px HttpProxy, deadline_at i64) ?cx.Node {
	target := net_join_host_port(host, port)
	mut req := 'CONNECT ${target} HTTP/1.1\r\nHost: ${target}\r\n'
	if px.auth != '' {
		req += 'Proxy-Authorization: ${px.auth}\r\n'
	}
	req += 'Proxy-Connection: keep-alive\r\n\r\n'
	tcp.write_string(req) or {
		return mk_err('cx-err:CXER4508', 'E_HTTP: proxy ${px.host}:${px.port}: CONNECT write: ${err.msg()}')
	}
	// Read exactly the CONNECT response head. Reading past the blank line
	// would swallow the first TLS record the tunnel then carries.
	mut raw := []u8{}
	mut one := [u8(0)]
	for {
		// §4.5: the CONNECT exchange spends from the SAME whole-request
		// budget as everything after it, and the socket timeout is
		// re-armed to the shrinking remainder before each read — a proxy
		// that accepts the connection and then says nothing must fail on
		// the request's own clock, not hang on a blocking read.
		if deadline_at != 0 {
			rem_ms := deadline_at - time.ticks()
			if rem_ms <= 0 {
				return mk_err(http_err_request_timeout, 'E_HTTP_REQUEST_TIMEOUT: no CONNECT response from proxy ${px.host}:${px.port}')
			}
			tcp.set_read_timeout(rem_ms * time.millisecond)
		}
		n := tcp.read(mut one) or {
			if deadline_at != 0 && time.ticks() >= deadline_at {
				return mk_err(http_err_request_timeout, 'E_HTTP_REQUEST_TIMEOUT: no CONNECT response from proxy ${px.host}:${px.port}')
			}
			return mk_err('cx-err:CXER4508', 'E_HTTP: proxy ${px.host}:${px.port}: CONNECT read: ${err.msg()}')
		}
		if n <= 0 {
			return mk_err('cx-err:CXER4508', 'E_HTTP: proxy ${px.host}:${px.port}: the tunnel closed before the CONNECT response completed')
		}
		raw << one[0]
		if raw.len > 8192 {
			return mk_err('cx-err:CXER4531', 'E_HTTP_HEADERS_TOO_LARGE: the CONNECT response head from ${px.host}:${px.port} exceeds 8192 bytes')
		}
		if raw.len >= 4 && raw[raw.len - 4] == `\r` && raw[raw.len - 3] == `\n`
			&& raw[raw.len - 2] == `\r` && raw[raw.len - 1] == `\n` {
			break
		}
	}
	s := raw.bytestr()
	status_line := s.all_before('\r\n')
	parts := status_line.split(' ')
	status := if parts.len > 1 { parts[1].int() } else { 0 }
	if status / 100 != 2 {
		return mk_err('cx-err:CXER4508', 'E_HTTP: proxy ${px.host}:${px.port} refused CONNECT ${target}: ${status_line}')
	}
	return none
}

// http_do_single performs one real request/response, reusing a pooled
// keep-alive connection to the origin when one is parked (#234; fresh dial
// otherwise, redial-once when a pooled conn proves stale).
pub fn http_do_single(method string, url string, extra_headers [][]string, body []u8, opts_in HttpReqOpts) cx.Node {
	// Defensive stamp: http_do_request seeds the whole-request deadline; a
	// future direct caller that forgets must still get §4.5's bounded default
	// rather than an already-expired (or unbounded) budget.
	mut opts := opts_in
	if opts.deadline_at == 0 {
		opts.deadline_at = time.ticks() + opts.timeout_ms
	}
	scheme, host, port, path := http_url_parts(url)
	if scheme != 'http' && scheme != 'https' {
		return mk_err(http_err_url_invalid, 'E_HTTP_URL_INVALID: unsupported scheme ${scheme}')
	}
	// The env convenience layer (§4): only when opts named no proxy, and
	// only under the `env` grant. Resolved BEFORE the guards, because
	// which guard the target gets depends on whether a proxy is in the way.
	if opts.proxy == '' {
		opts.proxy = http_env_proxy_for(scheme, host)
	}
	// RULED: 1396-a §4 — BOTH hosts are within the `net` grant or neither
	// request happens: a proxy that could launder the reach would make
	// `--allow-net=idp.example` mean nothing. The PROXY is checked first,
	// so the refusal names the host an operator would otherwise never
	// think to grant.
	mut cands := [host]
	if opts.proxy != '' {
		px := http_parse_proxy_url(opts.proxy) or {
			return mk_err(http_err_url_invalid, 'E_HTTP_URL_INVALID: proxy "${opts.proxy}" is not an http://[user:pass@]host:port URL')
		}
		if d := cap_guard('net', '${px.host}:${px.port}') {
			return d
		}
		// The PROXY is the host this process dials, so IT gets the full
		// §4.5 resolve-and-pin guard — and it goes FIRST, so a refusal
		// names the host an operator would otherwise never think to
		// grant. The target then gets the by-name grant check, because
		// the proxy is what resolves and dials it.
		ppin, perr := net_ssrf_check_all(px.host, px.port)
		if e := perr {
			return e
		}
		if d := net_grant_check_name(host, port) {
			return d
		}
		cands = ppin.clone()
	} else {
		// §4.5 SSRF / rebinding guard (shared with net dial): resolve +
		// canonicalize + capability host match + deny-set/override; EVERY admitted candidate, in the
		// resolver's order — the dial pins the one that connects (#1776).
		p, derr := net_ssrf_check_all(host, port)
		if e := derr {
			return e
		}
		cands = p.clone()
	}
	// A plaintext target through a proxy is forwarded with an ABSOLUTE-form
	// request line (RFC 9112 §3.2.2) — the origin-form path would leave the
	// proxy no way to know where to send it.
	authority := if (scheme == 'http' && port == 80) || (scheme == 'https' && port == 443) {
		host
	} else {
		net_join_host_port(host, port)
	}
	req_target := if opts.proxy != '' && scheme == 'http' {
		'${scheme}://${authority}${path}'
	} else {
		path
	}
	mut head := '${method} ${req_target} HTTP/1.1\r\nHost: ${host}\r\n'
	// Proxy-Authorization on the FORWARDED (plaintext) path; on a CONNECT
	// tunnel it rides the CONNECT request instead, never the inner one —
	// the inner request is the origin's and the proxy must not see it.
	if opts.proxy != '' && scheme == 'http' {
		if px := http_parse_proxy_url(opts.proxy) {
			if px.auth != '' {
				head += 'Proxy-Authorization: ${px.auth}\r\n'
			}
		}
	}
	mut have_ct := false
	for h in extra_headers {
		head += '${h[0]}: ${h[1]}\r\n'
		if h[0].to_lower() == 'content-type' {
			have_ct = true
		}
	}
	if body.len > 0 {
		head += 'Content-Length: ${body.len}\r\n'
		if !have_ct {
			head += 'Content-Type: application/octet-stream\r\n'
		}
	}
	// #234: advertise keep-alive (the HTTP/1.1 default, stated explicitly) so a
	// fully-framed exchange leaves the conn reusable; http_conn_poolable decides.
	head += 'Connection: keep-alive\r\n\r\n'
	// §3.1 max-body-bytes bounds the wire body too, not only a decoded one
	// (cx-core-code#370: the read always used the 64 MiB default)
	max_resp := if opts.max_body_bytes > 0 { opts.max_body_bytes } else { 64 * 1024 * 1024 }
	key := http_pool_key(scheme, host, port, opts)
	// Pooled attempt (§5.2 reuse). A stale parked conn — write failure or zero
	// response bytes (the server closed it while idle) — is dropped and the
	// request falls through to ONE fresh dial. The retry fires only when no
	// response byte arrived, so a request is never replayed mid-response.
	if mut ppc := http_pool_take(key) {
		raw, complete, werr := http_conn_exchange(mut ppc, method, head, body, max_resp,
			opts.deadline_at)
		if werr == 'too-large' {
			ppc.pool_close()
			return mk_err('cx-err:CXER4530', 'E_HTTP_BODY_TOO_LARGE: response over ${max_resp} bytes')
		}
		if werr == 'timeout' {
			// The budget is spent — a redial could only time out again with
			// less budget. Fail the request here (§4.5).
			ppc.pool_close()
			return mk_err(http_err_request_timeout, 'E_HTTP_REQUEST_TIMEOUT: no complete response within the whole-request timeout')
		}
		if werr.starts_with('read: ') {
			// cx-core-code#332: response bytes arrived and the read then
			// failed — the response is cut. Never a redial: the server has
			// already acted on the request.
			ppc.pool_close()
			return mk_err('cx-err:CXER4508', 'E_HTTP: read response: ${werr[6..]}')
		}
		if werr == '' && raw.len > 0 {
			if http_conn_poolable(raw, complete) {
				http_pool_put(key, mut ppc)
			} else {
				ppc.pool_close()
			}
			if e := http_head_limits(raw, opts) {
				return e
			}
			return http_parse_response(raw, method)
		}
		ppc.pool_close() // stale — redial once below
	}
	mut pc, errn, ok := http_dial_conn(scheme, host, cands, port, opts)
	if !ok {
		return errn
	}
	raw, complete, werr := http_conn_exchange(mut pc, method, head, body, max_resp,
		opts.deadline_at)
	if werr == 'too-large' {
		pc.pool_close()
		return mk_err('cx-err:CXER4530', 'E_HTTP_BODY_TOO_LARGE: response over ${max_resp} bytes')
	}
	if werr == 'timeout' {
		pc.pool_close()
		return mk_err(http_err_request_timeout, 'E_HTTP_REQUEST_TIMEOUT: no complete response within the whole-request timeout')
	}
	if werr.starts_with('tls: ') {
		// net.md §9: client-cert (and every other handshake refusal) is
		// CXER4512, whether it ends the handshake or the first read.
		pc.pool_close()
		return mk_err('cx-err:CXER4512', 'E_HTTP: TLS handshake ${host}:${port}: the server refused the session on the first read: ${werr[5..]}')
	}
	if werr.starts_with('read: ') {
		pc.pool_close()
		return mk_err('cx-err:CXER4508', 'E_HTTP: read response: ${werr[6..]}')
	}
	if werr != '' {
		pc.pool_close()
		return mk_err('cx-err:CXER4508', 'E_HTTP: ${werr}')
	}
	if http_conn_poolable(raw, complete) {
		http_pool_put(key, mut pc)
	} else {
		pc.pool_close()
	}
	if e := http_head_limits(raw, opts) {
		return e
	}
	return http_parse_response(raw, method)
}

// http_ca_fixed_paths is the platform trust-store probe order. It reads
// no environment, so it stays ungated (§3.6).
const http_ca_fixed_paths = ['/etc/ssl/cert.pem', '/etc/ssl/certs/ca-certificates.crt',
	'/etc/pki/tls/certs/ca-bundle.crt', '/opt/homebrew/etc/openssl@3/cert.pem',
	'/usr/local/etc/openssl@3/cert.pem']

// http_os_ca_bundle locates the platform CA trust store for https verify (§3.6
// verify defaults true). Empty when none found → a verify=true handshake then
// fails honestly rather than silently trusting anything. This is the PATH
// form; an `SSL_CERT_DIR` bundle has no path and so is invisible here — the
// dial uses http_os_ca_bundle_or_err, which returns both shapes.
pub fn http_os_ca_bundle() string {
	path, _, _ := http_os_ca_bundle_or_err()
	return path
}

// http_os_ca_bundle_or_err is the probe RULED: 1396-a §3 defines:
// `SSL_CERT_FILE` then `SSL_CERT_DIR` — both under the `env` capability,
// because reading the environment is an effect (security.md §2) — and
// only then the five fixed paths, which read no environment and so stay
// ungated as they always were. When `env` is NOT granted the probe
// silently falls through to the paths rather than refusing: a program
// that never asked for env should still reach a normal trust store.
//
// It returns (path, pem, err): exactly one of the first two is set. An
// `SSL_CERT_DIR` is concatenated into an in-memory PEM — mbedTLS takes
// one verify source, not a directory, and materialising a scratch file
// for it would be a disk write nobody granted.
//
// A completely empty probe is CXER4512 that NAMES every path it tried
// and says the two environment variables are honoured under
// `--allow-env`, so the failure is legible rather than "TLS init failed".
pub fn http_os_ca_bundle_or_err() (string, string, ?cx.Node) {
	mut from_env := []string{}
	if cap_allowed('env') {
		if d := cap_guard('env', 'SSL_CERT_FILE') {
			return '', '', d
		}
		f := os.getenv('SSL_CERT_FILE')
		if f != '' {
			from_env << 'SSL_CERT_FILE=${f}'
			if os.exists(f) {
				return f, '', none
			}
		}
		dir := os.getenv('SSL_CERT_DIR')
		if dir != '' {
			from_env << 'SSL_CERT_DIR=${dir}'
			if pem := http_ca_dir_bundle(dir) {
				return '', pem, none
			}
		}
	}
	for p in http_ca_fixed_paths {
		if os.exists(p) {
			return p, '', none
		}
	}
	envnote := if from_env.len > 0 {
		' (${from_env.join(', ')} named nothing readable)'
	} else {
		''
	}
	return '', '', mk_err('cx-err:CXER4512', 'E_HTTP: no CA trust store${envnote}: tried ${http_ca_fixed_paths.join(', ')} — SSL_CERT_FILE and SSL_CERT_DIR are honoured under --allow-env, or pass the trust anchor as opts.tls.ca')
}

// http_ca_dir_bundle concatenates every *.pem / *.crt in `dir` into one
// in-memory PEM bundle (OpenSSL's `SSL_CERT_DIR` shape). None when the
// directory holds no certificate.
fn http_ca_dir_bundle(dir string) ?string {
	if !os.is_dir(dir) {
		return none
	}
	mut names := os.ls(dir) or { return none }
	names.sort()
	mut buf := ''
	for n in names {
		if !n.ends_with('.pem') && !n.ends_with('.crt') {
			continue
		}
		c := os.read_file(os.join_path(dir, n)) or { continue }
		if !c.contains('-----BEGIN CERTIFICATE-----') {
			continue
		}
		buf += c
		if !buf.ends_with('\n') {
			buf += '\n'
		}
	}
	if buf == '' {
		return none
	}
	return buf
}

// ── Retry-After (RULED: 1396-a §6) ──────────────────────────────────────
//
// SURFACED, NEVER SLEPT ON. The two wire spellings of RFC 9110 §10.2.3 —
// delta-seconds and an HTTP-date — normalise to one number of seconds,
// and the refusal carries it as an attribute. What to do with it is the
// caller's: a verb that slept would turn `complete` into a double-redeem
// of an authorization code after the interval, which is the exact hazard
// #1396 opened with.

// http_retry_after_secs parses a Retry-After field value. `now_secs` is
// the epoch second an HTTP-date is measured against (0 = read the clock,
// which the pure fixtures never do — they pass their own now). A date
// already in the past normalises to 0, not to a negative wait. None for
// anything unparseable, so a malformed header is simply absent rather
// than a second failure mode.
pub fn http_retry_after_secs(value string, now_secs i64) ?i64 {
	v := value.trim_space()
	if v == '' {
		return none
	}
	mut all_digits := true
	for c in v {
		if c < `0` || c > `9` {
			all_digits = false
			break
		}
	}
	if all_digits {
		return v.i64()
	}
	t := time.parse_rfc2822(v) or { return none }
	// An HTTP-date is the only form that needs a clock, and reading one is
	// an effect (security.md §2). Without the grant the header is simply
	// absent rather than a refusal — the delta-seconds form, which is what
	// every IdP in the compatibility matrix sends, needs no clock at all.
	if now_secs == 0 && !cap_allowed('clock') {
		return none
	}
	now := if now_secs != 0 { now_secs } else { time.now().unix() }
	d := t.unix() - now
	return if d > 0 { d } else { i64(0) }
}

// http_resp_retry_after reads the header off a [response …] value.
pub fn http_resp_retry_after(resp cx.Node, now_secs i64) ?i64 {
	return http_retry_after_secs(http_response_header(resp, 'retry-after'), now_secs)
}

// http_opts_tls reads the https trust settings from the opts map: `verify`
// (default true; `false` = audited dev opt-out, §3.6) and an in-memory `ca` PEM.
fn http_opts_tls(opts cx.Node) (bool, string) {
	mut verify := true
	if http_map_entry_str(opts, 'verify') == 'false' {
		verify = false
	}
	return verify, http_map_entry_str(opts, 'ca')
}

// http_parse_response parses status line + headers + body (Content-Length /
// chunked / read-to-EOF) into the canonical [response …] value. A body shorter
// than its declared framing — fewer bytes than Content-Length, a chunked body
// with no terminating zero-size chunk, a chunk size line that is not hex, chunk
// data not followed by CRLF — or a Content-Length that is not a number is an
// [err] CXER4536, never a response
// (https://github.com/cx-home/cx-core-code/issues/331). HEAD, 1xx, 204 and 304
// carry no body whatever their headers say; a body with no framing ends at EOF.
fn http_parse_response(raw []u8, method string) cx.Node {
	// cx-core-code#369: only the head becomes a string — the body is never
	// copied to text on the way (a 50 MB body was copied whole here).
	term := http_head_end(raw)
	if term < 0 {
		return mk_err(http_err_invalid_response, 'E_HTTP_INVALID_RESPONSE: no header terminator')
	}
	head := raw[..term].bytestr()
	body_start := term + 4
	lines := head.split('\r\n')
	if lines.len == 0 {
		return mk_err(http_err_invalid_response, 'E_HTTP_INVALID_RESPONSE: empty response')
	}
	sl := lines[0].split(' ')
	if sl.len < 2 {
		return mk_err(http_err_invalid_response, 'E_HTTP_INVALID_RESPONSE: bad status line')
	}
	status := sl[1].int()
	mut headers := [][]string{}
	for i in 1 .. lines.len {
		ln := lines[i]
		ci := ln.index(':') or { continue }
		headers << [ln[..ci].trim_space(), ln[ci + 1..].trim_space()]
	}
	mut body := []u8{}
	no_body := method == 'HEAD' || (status >= 100 && status < 200) || status == 204 || status == 304
	if !no_body && body_start <= raw.len {
		rest := raw[body_start..]
		f := http_header_framing(head)
		if f.chunked {
			body = http_dechunk(rest) or {
				return mk_err('cx-err:CXER4536', 'E_HTTP_PROTOCOL: ${err.msg()}')
			}
		} else if f.bad {
			return mk_err('cx-err:CXER4536', 'E_HTTP_PROTOCOL: Content-Length is not a number')
		} else if f.content_length >= 0 {
			if rest.len < f.content_length {
				return mk_err('cx-err:CXER4536',
					'E_HTTP_PROTOCOL: body shorter than Content-Length (got ${rest.len} of ${f.content_length} bytes)')
			}
			// cx-core-code#380: the body slice goes straight to the node —
			// assigned to the `mut body` above, V cloned it (a body-size copy
			// before http_body_node's own). The read buffer was sized to head +
			// body + 1 (HttpRespScan.complete) and nothing else will read it,
			// so the response's bytes node takes the body where it lies. Only
			// when the buffer is that exact size: the body ends the bytes read
			// (nothing pipelined after it) and the block holds just the NUL
			// past it — a small response read into the 64 KiB first buffer is
			// copied out once, so a held small body never keeps a 64 KiB block
			// alive.
			cl := f.content_length
			if cl > 0 && body_start + cl == raw.len && raw.cap == raw.len + 1 {
				return http_build_response_node_with(status, headers, http_body_node_in_place(rest[..cl]))
			}
			return http_build_response_node(status, headers, rest[..cl])
		} else {
			// no framing: the body runs to EOF (no clone, as above)
			return http_build_response_node(status, headers, raw[body_start..])
		}
	}
	return http_build_response_node(status, headers, body)
}

// http_head_end — the offset of the first CRLFCRLF in `raw`, -1 when there is
// none (cx-core-code#369: a byte scan, no copy of the response).
fn http_head_end(raw []u8) int {
	for i := 0; i + 3 < raw.len; i++ {
		if raw[i] == `\r` && raw[i + 1] == `\n` && raw[i + 2] == `\r` && raw[i + 3] == `\n` {
			return i
		}
	}
	return -1
}

// http_dechunk decodes a chunked body. It fails unless it reaches the zero-size
// chunk: a body cut at a chunk boundary, inside a chunk, or before a chunk's
// CRLF ends with no terminating chunk; a size line must be hex (an empty or
// non-hex one is a protocol error, never size 0). Trailers after the zero-size
// chunk are ignored.
fn http_dechunk(raw []u8) ![]u8 {
	// sized once: the data is never longer than the chunked body (cx-core-code#369)
	mut out := []u8{cap: raw.len}
	mut pos := 0
	for {
		mut le := pos
		for le + 1 < raw.len && !(raw[le] == `\r` && raw[le + 1] == `\n`) {
			le++
		}
		if le + 1 >= raw.len {
			return error('chunked body ended with no terminating chunk')
		}
		size := http_hex(raw[pos..le].bytestr().all_before(';').trim_space()) or {
			return error('chunk size line is not hex')
		}
		data := le + 2
		if size == 0 {
			return out
		}
		if i64(data) + size + 2 > i64(raw.len) {
			return error('chunked body ended with no terminating chunk')
		}
		end := data + int(size)
		if raw[end] != `\r` || raw[end + 1] != `\n` {
			return error('chunk data not followed by CRLF')
		}
		out << raw[data..end]
		pos = end + 2
	}
	return out
}

// http_hex parses a chunk size: 1..15 hex digits, else none.
fn http_hex(s string) ?i64 {
	if s.len == 0 || s.len > 15 {
		return none
	}
	mut v := i64(0)
	for c in s {
		d := if c >= `0` && c <= `9` {
			i64(c - `0`)
		} else if c >= `a` && c <= `f` {
			i64(c - `a` + 10)
		} else if c >= `A` && c <= `F` {
			i64(c - `A` + 10)
		} else {
			return none
		}
		v = v * 16 + d
	}
	return v
}

// http_body_node — the response body as a bytes value held as its octets
// (bytes_node_of_octets, cx-private#2052), copied once into a block of its own
// (cx-core-code#369): bytes_node's `0x…` image was a second, twice-as-large
// copy of the body (100 MB of hex for a 50 MB body), encoded byte by byte here
// and decoded again by every reader of the octets.
fn http_body_node(body []u8) cx.Node {
	unsafe {
		p := malloc_noscan(body.len + 1)
		if body.len > 0 {
			vmemcpy(p, body.data, body.len)
		}
		p[body.len] = 0
		return bytes_node_of_octets(tos(p, body.len))
	}
}

// http_body_node_in_place — cx-core-code#380: the body as a bytes value over
// the octets where they already lie (the exchange's read buffer), with no
// copy. The caller guarantees the byte after the body is inside the same
// block and read by nothing else (http_parse_response: the buffer was sized
// to head + body + 1 and the body ends the bytes read); it becomes the NUL a
// bytes node's octets carry (http_body_node's shape). The node keeps the
// whole buffer reachable — the head in front of the body is the only bytes
// it holds beyond the body.
fn http_body_node_in_place(body []u8) cx.Node {
	unsafe {
		p := &u8(body.data)
		p[body.len] = 0
		return bytes_node_of_octets(tos(p, body.len))
	}
}

fn http_build_response_node(status int, headers [][]string, body []u8) cx.Node {
	return http_build_response_node_with(status, headers, http_body_node(body))
}

fn http_build_response_node_with(status int, headers [][]string, body_node cx.Node) cx.Node {
	mut hdr_items := []cx.Node{}
	for h in headers {
		hdr_items << cx.mk_element(cx.Element{
			name:  'header'
			attrs: [
				cx.Attribute{
					name:  'name'
					value: cx.sv_of(h[0])
				},
				cx.Attribute{
					name:  'value'
					value: cx.sv_of(h[1])
				},
			]
		})
	}
	mut items := []cx.Node{}
	items << cx.mk_element(cx.Element{
		name:  'headers'
		items: hdr_items
	})
	items << cx.mk_element(cx.Element{
		name:  'body'
		items: [
			body_node,
		]
	})
	return cx.mk_element(cx.Element{
		name:  'response'
		attrs: [
			cx.Attribute{
				name:  'status'
				value: cx.sv_of(i64(status))
			},
		]
		items: items
	})
}

// ── client verbs (GATED) ──────────────────────────────────────────────
//
// http_client_verb handles get/head/options/del (no body arg) and
// post/put/patch (a body arg at index 1). It validates the URL scheme
// (pure, §2.6) — non-http(s) → CXER4525 even under a grant — then guards
// `net` on the canonical host:port. Behind the grant it would open an
// ephemeral client, dial via net, write the request, parse the response.
fn http_client_verb(name string, args []cx.Node, has_body bool) cx.Node {
	url := http_arg_str(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ${name} expects a URL string')
	}
	// CONNECT is out of scope v1 (§2.5) — but method here is fixed by verb.
	if e := http_validate_absolute_url(url) {
		return e
	}
	// the options map (args[1], or args[2] after a body) is closed — an
	// unknown key is refused by name before the net guard (cx-private#1812
	// gap-172). `head`/`options`/`del` carry no body, and an `opts.body`
	// there is §3.2's CXER4539, not an unknown key.
	oi := if has_body { 2 } else { 1 }
	if args.len > oi {
		short := name.all_after('http-')
		if !has_body && short != 'get' && 'body' in opts_keys(args[oi]) {
			return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ${short} carries no body, and opts.body is refused (http.md §3.2)')
		}
		if e := http_opts_refuse('[\$http-client:${short}]', args[oi], http_req_opt_keys) {
			return e
		}
	}
	resource := http_url_resource(url)
	if d := cap_guard('net', resource) {
		return d
	}
	// real path: ephemeral client → dial → request/response over the net
	// TCP core. get/head/options/del carry opts at args[1]; post/put/patch
	// carry the body at args[1] and opts at args[2].
	method := http_verb_method(name)
	mut body := []u8{}
	mut opts_idx := 1
	if has_body {
		if args.len > 1 {
			body = http_arg_octets(args[1])
		}
		opts_idx = 2
	}
	mut hdrs := [][]string{}
	mut opts := HttpReqOpts{}
	if args.len > opts_idx {
		hdrs = http_opts_headers(args[opts_idx])
		opts = http_parse_req_opts(args[opts_idx])
	}
	return http_do_request(method, url, hdrs, body, opts)
}

// http_request_verb is the generic verb: ($method $url $opts{}). Validates
// the method + URL, then guards net.
pub fn http_request_verb(args []cx.Node) cx.Node {
	method := http_arg_str(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: request expects a method string')
	}
	url := http_arg_str(args[1]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: request expects a URL string')
	}
	if !http_method_valid(method) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: invalid method ${method}')
	}
	if method.to_upper() == 'CONNECT' {
		// CONNECT tunnelling out of scope v1 (§2.5)
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: CONNECT is out of scope v1')
	}
	if e := http_validate_absolute_url(url) {
		return e
	}
	if args.len > 2 {
		if e := http_opts_refuse('[\$http-client:request]', args[2], http_request_opt_keys) {
			return e
		}
	}
	if d := cap_guard('net', http_url_resource(url)) {
		return d
	}
	mut hdrs := [][]string{}
	mut body := []u8{}
	mut opts := HttpReqOpts{}
	if args.len > 2 {
		hdrs = http_opts_headers(args[2])
		opts = http_parse_req_opts(args[2])
		bs := http_map_entry_str(args[2], 'body')
		if bs != '' {
			body = bs.bytes()
		}
	}
	return http_do_request(method.to_upper(), url, hdrs, body, opts)
}

// http_send_impl issues a client-form [request] (url=) through a pooled
// [http-client]. Validates that the request carries url= (not path=) and
// resolves a relative url against the client base-url; then guards net.
fn http_send_impl(args []cx.Node) cx.Node {
	client := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: send expects an [http-client]')
	}
	req := http_elem(args[1]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: send expects a [request]')
	}
	if req.name != 'request' {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: send expects a [request]')
	}
	// client-issued [request] MUST carry url= and MUST NOT carry path= (§2.2)
	has_url := if _ := http_attr(req, 'url') { true } else { false }
	has_path := if _ := http_attr(req, 'path') { true } else { false }
	if has_path {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: a client-issued [request] carries url=, not path=')
	}
	if !has_url {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: send [request] missing url=')
	}
	url := http_attr(req, 'url') or { '' }
	base := http_attr(client, 'base-url') or { '' }
	abs := http_resolve_url(url, base) or {
		return mk_err(http_err_url_invalid, 'E_HTTP_URL_INVALID: relative url= with no base-url')
	}
	if e := http_validate_absolute_url(abs) {
		return e
	}
	if d := cap_guard('net', http_url_resource(abs)) {
		return d
	}
	method := http_attr(req, 'method') or { 'GET' }
	mut hdrs := [][]string{}
	for h in http_header_elems(req) {
		hn := http_attr(h, 'name') or { continue }
		mut hv := http_attr(h, 'value') or { '' }
		has_value := if _ := http_attr(h, 'value') { true } else { false }
		if !has_value && h.items.len > 0 {
			hv = http_header_children_value(h.items)
			if hv.contains('\r') || hv.contains('\n') || hv.contains('\0') {
				return mk_err(http_err_field_invalid, 'E_HTTP_HEADER_INVALID: CR, LF or NUL in the value of header "${hn}" — it would split the request, and it is refused before anything is written (the value is not shown)')
			}
		}
		hdrs << [hn, hv]
	}
	body := http_body_octets(req)
	// the client's options (cx-core-code#370): timeout / proxy / tls /
	// max-body-bytes / redirects / decompression, and its default headers
	// (headers, user-agent, content-type) under the [request]'s own
	copts := http_client_opts(client)
	return http_do_request(method.to_upper(), abs, http_headers_over(http_opts_headers(copts),
		hdrs), body, http_parse_req_opts(copts))
}









// ── URL validation + resource canonicalization (PURE, §2.6/§5) ────────
//
// http_validate_absolute_url returns a CXER4525 err NODE when the URL is
// not an absolute http/https URL with an authority, else none (valid).
fn http_validate_absolute_url(url string) ?cx.Node {
	scheme, rest := http_split_scheme(url)
	if scheme != 'http' && scheme != 'https' {
		return mk_err(http_err_url_invalid, 'E_HTTP_URL_INVALID: non-http(s) or relative URL ${url}')
	}
	host, _ := http_authority(rest)
	if host == '' {
		return mk_err(http_err_url_invalid, 'E_HTTP_URL_INVALID: URL has no authority/host ${url}')
	}
	return none
}


// http_split_scheme returns (scheme, rest-after-scheme://). For a schemeless
// (relative) URL returns ('', url).
pub fn http_split_scheme(url string) (string, string) {
	if url.contains('://') {
		return url.all_before('://'), url.all_after('://')
	}
	return '', url
}

// http_authority extracts (host, port-string) from the authority portion
// (everything up to the first '/'); port '' when absent. Handles bracketed
// IPv6. host '' when the authority is empty.
pub fn http_authority(rest string) (string, string) {
	mut auth := rest
	if sl := auth.index('/') {
		auth = auth[..sl]
	}
	if auth == '' {
		return '', ''
	}
	if auth.starts_with('[') {
		// [::1]:443
		close := auth.index(']') or { return '', '' }
		host := auth[1..close]
		after := auth[close + 1..]
		if after.starts_with(':') {
			return host, after[1..]
		}
		return host, ''
	}
	if li := auth.last_index(':') {
		return auth[..li], auth[li + 1..]
	}
	return auth, ''
}

// http_url_resource returns the canonical host:port for the capability
// match (§5): lowercased host + the effective port (explicit, or the scheme
// default http→80 / https→443; net's parse-addr does NOT infer defaults).
fn http_url_resource(url string) string {
	scheme, rest := http_split_scheme(url)
	host, port := http_authority(rest)
	mut eff_port := port
	if eff_port == '' {
		eff_port = if scheme == 'https' { '443' } else { '80' }
	}
	return '${host.to_lower()}:${eff_port}'
}

// http_bind_resource returns the bind host:port for a net transport URL.
pub fn http_bind_resource(url string) string {
	_, rest := http_split_scheme(url)
	host, port := http_authority(rest)
	return '${host.to_lower()}:${port}'
}

// http_handle_resource returns a resource label for a handle-bound effect
// (accept-iter/respond/stop) where the target was checked at bind/dial.
pub fn http_handle_resource(args []cx.Node, op string) string {
	if args.len > 0 {
		if e := http_elem(args[0]) {
			if u := http_attr(e, 'url') {
				return http_bind_resource(u)
			}
			if u := http_attr(e, 'base-url') {
				return http_url_resource(u)
			}
		}
	}
	return op
}

// http_resolve_url resolves a possibly-relative url against base (§3.3).
// An absolute http(s) url passes through; a relative url with an empty base
// is an error (none → caller raises CXER4525).
fn http_resolve_url(url string, base string) ?string {
	sc, _ := http_split_scheme(url)
	if sc == 'http' || sc == 'https' {
		return url
	}
	if base == '' {
		return none
	}
	// minimal join: base authority + relative path (§3.3 defers full RFC-3986
	// join to cx-stdlib/url in the granted path; here we concat for the
	// resource derivation).
	if url.starts_with('/') {
		bscheme, brest := http_split_scheme(base)
		bhost, _ := http_authority(brest)
		// reuse base authority verbatim
		bauth := brest.all_before('/')
		_ = bhost
		return '${bscheme}://${bauth}${url}'
	}
	return base.trim_right('/') + '/' + url
}

// http_method_valid checks the method is an RFC 9110 token (no controls /
// separators). Methods are uppercase strings (§2.2); any non-empty token is
// accepted (custom methods allowed via `request`).
fn http_method_valid(m string) bool {
	if m == '' {
		return false
	}
	for c in m {
		if c <= 0x20 || c >= 0x7F {
			return false
		}
		if c in [`(`, `)`, `<`, `>`, `@`, `,`, `;`, `:`, `\\`, `"`, `/`, `[`, `]`, `?`,
			`=`, `{`, `}`] {
			return false
		}
	}
	return true
}



// ════════════════════════════════════════════════════════════════════
// §3.6 SSE / streaming — held-open server push + client read.
//
// Both halves share ONE pure `[event]` value: what the server frames with
// `send-event` parses back equal on the client via `sse-events` (the
// symmetry invariant, vcx/tests/http_sse_test.v). The framing codec
// (http_sse_frame_event / http_sse_parse_event) is the single shared
// implementation that makes the invariant hold by construction.
//
// The live held-open socket transport is REAL (built on the net layer, like the
// one-shot verbs + the low-level server loop): `sse` writes the event-stream
// prelude on the exchange's connection and holds it open; `send-event`/
// `heartbeat` flush real frames; `sse-connect` opens a real streaming GET and
// holds the response connection; `sse-events` reads live frames off it (a
// single-use streamed iterator with auto-reconnect). The pure accessors
// (stream-open/source-open/last-event-id) and the pure event-validation (empty →
// CXER4539, CR/LF → CXER4531) are exact. Behavioral coverage:
// vcx/tests/v08_http_sse_real_test.v (server push + client read over loopback).
// ════════════════════════════════════════════════════════════════════

// http_open_sse_streams counts live server-side SSE streams against the §3.6
// max-streams bound (default 1024). Incremented by `sse`, decremented when the
// stream's connection is closed.
__global (
	http_open_sse_streams int
)

pub const http_max_sse_streams = 1024

// http_sse_stream_closed releases a live SSE stream's slot against the §3.6
// max-streams bound (called by net_close_id when an sse-backed connection
// closes). Floored at 0 (idempotent double-close never underflows).
fn http_sse_stream_closed() {
	if http_open_sse_streams > 0 {
		http_open_sse_streams--
	}
}

// http_sse_streams_at_cap / http_sse_stream_opened — the serve half's
// (stdlib_http_serve.v, Ring 2) window onto the stream-count global. The
// counter lives HERE, beside net_close_id's release hook, because the
// close path is Ring-1 net-core territory; the Ring-2 server increments
// through these accessors instead of touching the global across the
// module seam (#651/#516 I3 seam H).
pub fn http_sse_streams_at_cap() bool {
	return http_open_sse_streams >= http_max_sse_streams
}

pub fn http_sse_stream_opened() {
	http_open_sse_streams++
}

// http_node_str extracts the string payload of a scalar node (the framing codec
// returns the wire frame as a string ScalarNode).
pub fn http_node_str(n cx.Node) string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return ''
}

// ── §8 SSE error codes (CXER4544–4551; 4531 = CR/LF-in-field) ────────
// All raised by the live transport:
//   4531 (CR/LF in a field, frame side), 4544 (send/heartbeat on a closed or
//   disconnected stream), 4545 (server max-streams bound), 4546 (write
//   backpressure — a stalled consumer past stream-write-timeout), 4547 (client
//   sse-connect got a 2xx that is not text/event-stream), 4548 (client
//   idle-timeout — no event/heartbeat within idle-timeout), 4549 (client
//   auto-reconnect exhausted past max-reconnect), 4550 (frame over
//   max-event-bytes), 4551 (malformed wire frame, parse side).
const http_err_field_invalid = 'cx-err:CXER4531' // E_HTTP_SSE_FIELD_INVALID (CR/LF in event/id/data)
pub const http_err_stream_closed = 'cx-err:CXER4544' // E_HTTP_STREAM_CLOSED
pub const http_err_stream_limit = 'cx-err:CXER4545' // E_HTTP_STREAM_LIMIT (server max-streams)
const http_err_stream_backpressure = 'cx-err:CXER4546' // E_HTTP_STREAM_BACKPRESSURE (best-effort, §3.6)
const http_err_sse_not_stream = 'cx-err:CXER4547' // E_HTTP_SSE_NOT_STREAM (2xx non-event-stream)
const http_err_sse_idle_timeout = 'cx-err:CXER4548' // E_HTTP_SSE_IDLE_TIMEOUT (best-effort, §3.6)
const http_err_sse_reconnect_exhausted = 'cx-err:CXER4549' // E_HTTP_SSE_RECONNECT_EXHAUSTED

// http_sse_cut_err — cx-core-code#333: an event stream whose read failed (a
// reset, a socket error, a TLS close with no close_notify: NetHandle.read_failed)
// with reconnect off ends in this error after the whole events read, never in
// the clean end. The code is the one #332 gives a response body cut the same way.
fn http_sse_cut_err() cx.Node {
	return mk_err('cx-err:CXER4508', 'E_HTTP: read event stream: the connection failed mid-stream (a reset or read error, reconnect off)')
}
const http_err_sse_frame_too_large = 'cx-err:CXER4550' // E_HTTP_SSE_FRAME_TOO_LARGE
const http_err_sse_parse = 'cx-err:CXER4551' // E_HTTP_SSE_PARSE

// http_sse_frame_event renders one [event …] as the canonical SSE wire
// frame (field lines + terminating blank line). Returns the wire text, or
// an error node when the [event] is empty / carries CR/LF in event|id.
// Field order: id, event, data (one `data:` line per \n split), retry.
// Exposed pub for the symmetry-invariant unit test (http_sse_test.v).
pub fn http_sse_frame_event(ev cx.Element) cx.Node {
	id := http_attr(ev, 'id') or { '' }
	event := http_attr(ev, 'event') or { '' }
	retry := http_attr(ev, 'retry') or { '' }
	has_data := if _ := http_attr(ev, 'data') { true } else { false }
	data := http_attr(ev, 'data') or { '' }
	// empty [event] (no SSE-meaningful field) → CXER4539. Unknown attrs do NOT
	// count as content: `[event foo="bar"]` carries nothing the wire can frame,
	// so it must fault rather than silently emit an empty frame (the prior
	// `&& ev.attrs.len == 0` let any unknown-attr event slip through as empty).
	if id == '' && event == '' && retry == '' && !has_data {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: empty [event] has nothing to send')
	}
	// CR/LF in event/id, OR CR in data, corrupts the line-framed wire → CXER4531.
	// LF in data is the legitimate multi-line separator (one `data:` line each);
	// a CR is not, and the prior framer left it unguarded so a `data` value
	// ending in CR was silently lost on parse (trim_right('\r')) — breaking the
	// frame↔parse symmetry invariant. Reject CR in data, both directions.
	if id.contains('\n') || id.contains('\r') || event.contains('\n') || event.contains('\r')
	   || data.contains('\r') {
		return mk_err(http_err_field_invalid, 'E_HTTP_SSE_FIELD_INVALID: CR/LF not allowed in event/id; CR not allowed in data')
	}
	mut sb := []string{}
	if id != '' {
		sb << 'id: ${id}'
	}
	if event != '' {
		sb << 'event: ${event}'
	}
	if has_data {
		// multi-line data splits on \n into one `data:` line each
		for line in data.split('\n') {
			sb << 'data: ${line}'
		}
	}
	if retry != '' {
		sb << 'retry: ${retry}'
	}
	return http_str(sb.join('\n') + '\n\n')
}

// http_sse_block_malformed reports whether a wire frame block is structurally
// corrupt: a line carrying an embedded CR (a CR that is not the CRLF line
// terminator stripped by trim_right). Our framer never emits such a byte (it
// rejects CR in every field, CXER4531), so its presence on the wire is a
// genuine framing fault → CXER4551. Comment/heartbeat/unknown-field frames are
// NOT malformed (they parse to `none` and are consumed silently).
pub fn http_sse_block_malformed(block string) bool {
	for raw in block.split('\n') {
		if raw.trim_right('\r').contains('\r') {
			return true
		}
	}
	return false
}

// http_sse_parse_event parses one SSE wire frame (a block of field lines)
// into an [event …]. Comment (`:`-leading) lines are dropped; a block with
// no event fields → none (a heartbeat/comment-only frame, consumed
// silently). data lines re-join with \n. Exposed pub for the
// symmetry-invariant unit test (http_sse_test.v).
pub fn http_sse_parse_event(block string) ?cx.Element {
	mut id := ''
	mut event := ''
	mut retry := ''
	mut data := []string{}
	mut any_field := false
	mut has_data := false
	for raw in block.split('\n') {
		line := raw.trim_right('\r')
		if line == '' {
			continue
		}
		if line.starts_with(':') {
			continue // comment / heartbeat
		}
		mut field := line
		mut value := ''
		if ci := line.index(':') {
			field = line[..ci]
			value = line[ci + 1..]
			if value.starts_with(' ') {
				value = value[1..]
			}
		}
		match field {
			'id' { id = value any_field = true }
			'event' { event = value any_field = true }
			'retry' { retry = value any_field = true }
			'data' { data << value has_data = true any_field = true }
			else {} // unknown field ignored per SSE spec
		}
	}
	if !any_field {
		return none
	}
	mut attrs := []cx.Attribute{}
	if id != '' {
		attrs << cx.Attribute{ name: 'id', value: cx.sv_of(id) }
	}
	if event != '' {
		attrs << cx.Attribute{ name: 'event', value: cx.sv_of(event) }
	}
	if has_data {
		attrs << cx.Attribute{ name: 'data', value: cx.sv_of(data.join('\n')) }
	}
	if retry != '' {
		// retry is the integer reconnect hint
		ri := retry.i64()
		attrs << cx.Attribute{ name: 'retry', value: cx.sv_of(ri) }
	}
	return cx.Element{
		name:  'event'
		attrs: attrs
	}
}






// http_sse_connect_impl — §3.6 client: open a REAL streaming GET. URL-first +
// net-gated like get. Dials (with the §4.5 SSRF guard), sends the GET with
// `Accept: text/event-stream` (+ `Last-Event-ID` on resume), reads the response
// status + headers, then HOLDS the connection open: a 2xx text/event-stream
// returns a live [sse-source fd=N] read handle; a 2xx that is NOT an event
// stream → CXER4547; a non-2xx is returned as a materialized [response] value
// (§2.4). The reconnect/idle/cap opts are carried on the source for sse-events.
fn http_sse_connect_impl(args []cx.Node) cx.Node {
	url := http_arg_str(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: sse-connect expects a URL string')
	}
	if e := http_validate_absolute_url(url) {
		return e
	}
	if args.len > 1 {
		if e := http_opts_refuse('[\$http-client:sse-connect]', args[1], http_sse_opt_keys) {
			return e
		}
	}
	if d := cap_guard('net', http_url_resource(url)) {
		return d
	}
	opts_node := if args.len > 1 { args[1] } else { http_null() }
	leid := http_map_entry_str(opts_node, 'last-event-id')
	return http_sse_open_source(url, opts_node, leid)
}

// http_sse_drain_chunked reads a chunked body off the held-open handle up to
// its terminating chunk, or to EOF, and dechunks it (cx-core-code#332 S3). No
// terminating chunk, or a body that does not dechunk, is an error.
fn http_sse_drain_chunked(mut h NetHandle) ![]u8 {
	max := 64 * 1024 * 1024
	mut raw := h.rbuf.clone()
	h.rbuf = []u8{}
	for !http_chunked_ended(raw) && !h.eof {
		if raw.len > max {
			return error('chunked body over ${max} bytes')
		}
		mut tmp := []u8{len: 8192}
		n := net_h_read(mut h, mut tmp) or {
			h.eof = true
			break
		}
		if n <= 0 {
			h.eof = true
			break
		}
		raw << tmp[..n]
	}
	if !http_chunked_ended(raw) {
		return error('chunked body with no terminating chunk (${raw.len} bytes)')
	}
	return http_dechunk(raw) or { return error('bad chunked body') }
}

// http_chunked_ended — the bytes end with the terminating (zero-size) chunk.
fn http_chunked_ended(raw []u8) bool {
	t := raw#[-6..].bytestr() // the tail only: the loop calls this per read
	return t == '0\r\n\r\n' || t == '\n0\r\n\r\n'
}

// http_sse_open_source performs the real streaming-GET handshake and returns the
// live [sse-source] (or a materialized [response] / an err). Shared by
// sse-connect and the sse-events auto-reconnect path (eval.v): `leid` is the
// Last-Event-ID to resume from (empty = none).
fn http_sse_open_source(url string, opts_node cx.Node, leid string) cx.Node {
	scheme, host, port, path := http_url_parts(url)
	cands, derr := net_ssrf_check_all(host, port)
	if e := derr {
		return e
	}
	// dial via the net layer so we get a buffered NetHandle for frame reads.
	dialed := if scheme == 'https' {
		verify, ca := http_opts_tls(opts_node)
		ca_eff := if ca != '' { ca } else if verify { http_os_ca_bundle() } else { '' }
		tls_opts := http_tls_opts_node(verify, ca_eff)
		net_dial_tls_real_any(cands, host, port, tls_opts, NetAddr{ host: host, port: port, scheme: 'tls' })
	} else {
		net_dial_tcp_real_any(cands, NetAddr{ host: host, port: port, scheme: 'tcp' }, cx.mk_empty_map())
	}
	if is_err_value(dialed) {
		return dialed
	}
	fd := net_handle_id(dialed) or {
		return mk_err('cx-err:CXER4506', 'E_HTTP: sse-connect produced no handle')
	}
	mut h := net_lookup(fd) or {
		return mk_err('cx-err:CXER4506', 'E_HTTP: sse-connect produced no handle')
	}
	mut head := 'GET ${path} HTTP/1.1\r\nHost: ${host}\r\nAccept: text/event-stream\r\n'
	// #661: opts.headers reaches the subscription GET, exactly as it reaches
	// every other request (§3.6 'plus the parent client keys'). Without this
	// a caller cannot authenticate a stream at all — xap_identity_model §4.12
	// requires `GET /stream` to carry the same three XSP proof headers as any
	// other request, and they had nowhere to ride.
	//
	// Managed fields are ignored, not errors (§4.6): Host / Connection /
	// Content-Length / Transfer-Encoding are the implementation's. `Accept`
	// and `Last-Event-ID` join them here because they ARE this verb — Accept
	// selects the event stream (a non-stream 2xx is CXER4547) and
	// Last-Event-ID is owned by opts.last-event-id and the auto-reconnect
	// path. CR/LF in a name or value is request-splitting → CXER4531.
	for hdr in http_opts_headers(opts_node) {
		lname := hdr[0].to_lower()
		if lname in ['host', 'connection', 'content-length', 'transfer-encoding', 'accept',
			'last-event-id'] {
			continue
		}
		joined := hdr[0] + hdr[1]
		if joined.contains('\r') || joined.contains('\n') {
			net_close_id(fd)
			return mk_err(http_err_field_invalid, 'E_HTTP_HEADER_INVALID: CR/LF in sse-connect header "${hdr[0]}"')
		}
		head += '${hdr[0]}: ${hdr[1]}\r\n'
	}
	if leid != '' {
		head += 'Last-Event-ID: ${leid}\r\n'
	}
	head += 'Connection: keep-alive\r\n\r\n'
	net_h_write(mut h, head.bytes()) or {
		net_close_id(fd)
		return mk_err('cx-err:CXER4508', 'E_HTTP: sse-connect write GET: ${err.msg()}')
	}
	// read the response status line + header block off the held-open connection.
	status_line := net_read_line_buf(mut h) or {
		net_close_id(fd)
		return mk_err('cx-err:CXER4526', 'E_HTTP_INVALID_RESPONSE: sse-connect: empty response')
	}
	sl_parts := status_line.split(' ')
	if sl_parts.len < 2 {
		net_close_id(fd)
		return mk_err('cx-err:CXER4526', 'E_HTTP_INVALID_RESPONSE: malformed status line "${status_line}"')
	}
	status := sl_parts[1].int()
	mut content_type := ''
	mut content_length := 0
	mut chunked := false
	mut resp_hdrs := []cx.Node{}
	for {
		line := net_read_line_buf(mut h) or {
			if h.timed_out {
				break // a deadline lapse inside the head: today's answer
			}
			// cx-core-code#333: the stream ended (FIN or reset) before the
			// blank line — the head is cut, never a source.
			net_close_id(fd)
			return mk_err('cx-err:CXER4526', 'E_HTTP_INVALID_RESPONSE: sse-connect: response head ended before its blank line')
		}
		if line == '' {
			break
		}
		ci := line.index(':') or { continue }
		hn := line[..ci].trim_space()
		hv := line[ci + 1..].trim_space()
		lname := hn.to_lower()
		if lname == 'content-type' {
			content_type = hv.to_lower()
		}
		if lname == 'content-length' {
			content_length = hv.int()
		}
		if lname == 'transfer-encoding' && hv.to_lower().contains('chunked') {
			chunked = true
		}
		resp_hdrs << cx.mk_element(cx.Element{
			name:  'header'
			attrs: [
				cx.Attribute{ name: 'name', value: cx.sv_of(hn) },
				cx.Attribute{ name: 'value', value: cx.sv_of(hv) },
			]
		})
	}
	if status < 200 || status >= 300 {
		// non-2xx → materialized [response] value (§2.4); drain the body.
		mut body := []u8{}
		if chunked {
			// cx-core-code#332 S3: a chunked non-2xx body is read to its
			// terminating chunk (or EOF) and dechunked, not dropped.
			body = http_sse_drain_chunked(mut h) or {
				net_close_id(fd)
				return mk_err('cx-err:CXER4536', 'E_HTTP_PROTOCOL: ${err.msg()}')
			}
		} else if content_length > 0 {
			body = net_read_exact_buf(mut h, content_length)
			if body.len < content_length {
				net_close_id(fd)
				return mk_err('cx-err:CXER4536', 'E_HTTP_PROTOCOL: body shorter than Content-Length (got ${body.len} of ${content_length} bytes)')
			}
		}
		net_close_id(fd)
		return cx.mk_element(cx.Element{
			name:  'response'
			attrs: [cx.Attribute{ name: 'status', value: cx.sv_of(i64(status)) }]
			items: [
				cx.mk_element(cx.Element{ name: 'headers', items: resp_hdrs }),
				cx.mk_element(cx.Element{
					name:  'body'
					items: [cx.mk_string(body.bytestr())]
				}),
			]
		})
	}
	if !content_type.starts_with('text/event-stream') {
		net_close_id(fd)
		return mk_err(http_err_sse_not_stream, 'E_HTTP_SSE_NOT_STREAM: 2xx response is ${content_type}, not text/event-stream')
	}
	// cx-core-code#377: a client session's close keeps what sse-state reads after it
	h.keeps_session = true
	mut attrs := [
		cx.Attribute{ name: 'fd', value: cx.sv_of(i64(fd)) },
		cx.Attribute{ name: 'url', value: cx.sv_of(url) },
		cx.Attribute{ name: 'open', value: cx.sv_of(true) },
		cx.Attribute{ name: 'on-close', value: cx.sv_of('http/close') },
	]
	if leid != '' {
		attrs << cx.Attribute{ name: 'last-event-id', value: cx.sv_of(leid) }
	}
	meb := http_map_entry_str(opts_node, 'max-event-bytes')
	if meb != '' {
		attrs << cx.Attribute{ name: 'max-event-bytes', value: cx.sv_of(meb.i64()) }
	}
	// reconnect policy (§3.6): default on, bounded by max-reconnect (default 10).
	reconnect := http_map_entry_str(opts_node, 'reconnect')
	if reconnect == 'false' {
		attrs << cx.Attribute{ name: 'reconnect', value: cx.sv_of('false') }
	}
	mr := http_map_entry_str(opts_node, 'max-reconnect')
	if mr != '' {
		attrs << cx.Attribute{ name: 'max-reconnect', value: cx.sv_of(mr.i64()) }
	}
	rt := http_map_entry_str(opts_node, 'retry')
	if rt != '' {
		attrs << cx.Attribute{ name: 'retry', value: cx.sv_of(rt.i64()) }
	}
	return cx.mk_element(cx.Element{
		name:  'sse-source'
		attrs: attrs
	})
}

// ── sse-events walker policy accessors (read off the [sse-source]) ──────
fn http_source_url(source cx.Node) string {
	if source.is_element() {
		return http_attr(*source.element(), 'url') or { '' }
	}
	return ''
}

fn http_source_leid(source cx.Node) string {
	if source.is_element() {
		return http_attr(*source.element(), 'last-event-id') or { '' }
	}
	return ''
}

// http_sse_retry_ms — reconnect backoff (the §3.6 `retry` opt; default 3000 ms).
fn http_sse_retry_ms(source cx.Node) int {
	if source.is_element() {
		if v := http_attr(*source.element(), 'retry') {
			return v.int()
		}
	}
	return 3000
}

// http_event_id reads the `id` attr off a parsed [event] (for Last-Event-ID
// resume across reconnects); '' when the event carries no id.
fn http_event_id(ev cx.Node) string {
	if ev.is_element() && ev.element_head().name == 'event' {
		return http_attr(*ev.element(), 'id') or { '' }
	}
	return ''
}

// http_sse_mark_consumed flips the source's connection handle to consumed so a
// second sse-events walk raises CXER0105 (single-use iterator, §3.6).
fn http_sse_mark_consumed(source cx.Node) {
	if id := net_handle_id(source) {
		if mut h := net_lookup(id) {
			h.consumed = true
		}
	}
}

// http_sse_is_source reports whether a node is a live [sse-source] (vs a
// materialized [response] / err returned by a reconnect attempt).
fn http_sse_is_source(n cx.Node) bool {
	return n.is_element() && n.element_head().name == 'sse-source'
}

// http_receive is [?receive] over an http-client handle: an SSE source's
// frames or a WebSocket connection's messages; none for any other value. In
// the link kit eval_receive reaches it through g_http_receive, which the
// http-client slot's installer sets (cx-private#2008).
fn http_receive(from cx.Node, max int, deadline i64) ?cx.Node {
	if http_sse_is_source(from) {
		return http_sse_receive(from, max, deadline)
	}
	if http_ws_is_conn(from) {
		return http_ws_receive(from, max, deadline)
	}
	return none
}

// http_sse_receive — `[?receive from=<sse-source> max=N deadline=ms]`.
// U1.8a ruled the sse-connect handle a delivery.md §4 subscription-contract
// value ("the general [?receive]/[?select] accept it" — http.md §3.6); this
// closes the spec-implementation gap W24 hit: `sse-events` is a SINGLE-USE
// whole-stream walk, so a long-lived consumer (a shell reading one event per
// select wake) had no legal spelling at all. Reads up to N framed events off
// the held-open stream; `deadline` bounds the WHOLE batch and expiry returns
// what arrived (a batch is a value, not a fault — §10.4.3). The
// single-message form (no max) does one blocking frame read. The per-read
// deadline rides the handle's own §3.7 mechanism and is restored after.
pub fn http_sse_receive(source cx.Node, max int, deadline i64) cx.Node {
	if !http_sse_is_source(source) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: receive expects an [sse-source]')
	}
	id := net_handle_id(source) or {
		return mk_err('cx-err:CXER0105', 'E_ITERATOR_EXHAUSTED: receive on a closed/unknown sse source')
	}
	mut h := net_lookup(id) or {
		return mk_err('cx-err:CXER0105', 'E_ITERATOR_EXHAUSTED: receive on a closed/unknown sse source')
	}
	max_eb := http_sse_max_event_bytes(source)
	want := if max > 0 { max } else { 1 }
	started := time.now()
	prior := h.read_deadline_ms
	mut out := []cx.Node{}
	for out.len < want {
		if deadline >= 0 {
			elapsed := time.since(started).milliseconds()
			remaining := deadline - elapsed
			if remaining <= 0 {
				break
			}
			net_set_read_deadline_id(id, remaining)
		}
		frame := http_sse_read_frame(mut h, max_eb) or {
			if h.read_failed && !h.timed_out && !http_sse_reconnect_enabled(source)
				&& out.len == 0 {
				// cx-core-code#333: the stream was cut, reconnect off — the
				// events already read went out in an earlier batch (or this
				// one); the end is an error, not a quiet empty batch.
				net_set_read_deadline_id(id, prior)
				return http_sse_cut_err()
			}
			break
		}
		if is_err_value(frame) {
			net_set_read_deadline_id(id, prior)
			if max > 0 {
				break
			}
			return frame
		}
		out << frame
	}
	net_set_read_deadline_id(id, prior)
	if max > 0 {
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			items: out
		})
	}
	if out.len > 0 {
		return out[0]
	}
	return mk_err(net_err_timeout, 'E_NET_TIMEOUT: no event before the receive deadline')
}

// http_tls_opts_node builds a {tls: {verify, ca}} opts map for net_dial_tls_real.
fn http_tls_opts_node(verify bool, ca string) cx.Node {
	mut tls_items := [cx.mk_entry('verify', cx.mk_bool(verify))]
	if ca != '' {
		tls_items << cx.mk_entry('ca', cx.mk_string(ca))
	}
	return cx.mk_map([cx.mk_entry('tls', cx.mk_map(tls_items))])
}

// http_sse_events_impl — §3.6 client: return the live single-use [iterator
// element] that yields parsed [event]s as they arrive on the held-open
// connection (the frame read + auto-reconnect run in the iter_sse_events walker,
// eval.v). A second walk of an already-consumed source → CXER0105. Clean
// end-of-stream is the absence channel (the walker simply stops).
fn http_sse_events_impl(args []cx.Node) cx.Node {
	source := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: sse-events expects an [sse-source]')
	}
	if source.name != 'sse-source' {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: sse-events expects an [sse-source]')
	}
	if d := cap_guard('net', http_handle_resource(args, 'sse-events')) {
		return d
	}
	// single-use: a second sse-events walk of the same source → CXER0105.
	if id := net_handle_id(cx.mk_element(source)) {
		if h := net_lookup(id) {
			if h.consumed {
				return mk_err('cx-err:CXER0105', 'E_ITERATOR_EXHAUSTED: sse-events is single-use; this source was already walked')
			}
		}
	}
	return cx.new_iterator(.iter_sse_events, [args[0]])
}

// http_sse_max_event_bytes / http_sse_reconnect_enabled / http_sse_max_reconnect
// read the §3.6 sse-events policy off the [sse-source] for the walker.
fn http_sse_max_event_bytes(source cx.Node) i64 {
	if source.is_element() {
		if v := http_attr(*source.element(), 'max-event-bytes') {
			return v.i64()
		}
	}
	return i64(1048576)
}

fn http_sse_reconnect_enabled(source cx.Node) bool {
	if source.is_element() {
		if v := http_attr(*source.element(), 'reconnect') {
			return v != 'false'
		}
	}
	return true
}

fn http_sse_max_reconnect(source cx.Node) int {
	if source.is_element() {
		if v := http_attr(*source.element(), 'max-reconnect') {
			return v.int()
		}
	}
	return 10
}

// http_sse_read_frame reads ONE SSE frame (field lines up to the blank-line
// boundary) off the live source connection and returns the parsed [event], or:
//   - an err node (CXER4550 over-cap / CXER4551 malformed)
//   - none at end-of-stream (h.eof) or when the read deadline lapsed (h.timed_out)
// Comment/heartbeat frames are consumed, counted on the handle (sse-state's
// heartbeats=), and the read continues to the next. cx-core-code#147: a deadline
// that lapses inside a frame keeps the lines read so far on the handle and the
// next read finishes that frame; the stream ending inside a frame discards it
// (the event-stream rule: an incomplete event is not dispatched). Neither case
// delivers a partial block as an event.
fn http_sse_read_frame(mut h NetHandle, max_event_bytes i64) ?cx.Node {
	for {
		mut lines := h.sse_partial.clone()
		mut frame_bytes := h.sse_partial_bytes
		h.sse_partial = []string{}
		h.sse_partial_bytes = 0
		for {
			line := net_read_line_buf(mut h) or {
				if h.timed_out && lines.len > 0 {
					h.sse_partial = lines
					h.sse_partial_bytes = frame_bytes
				}
				return none
			}
			if line == '' {
				break // frame boundary
			}
			frame_bytes += line.len + 1
			if max_event_bytes > 0 && i64(frame_bytes) > max_event_bytes {
				return mk_err(http_err_sse_frame_too_large,
					'E_HTTP_SSE_FRAME_TOO_LARGE: frame exceeds max-event-bytes (${max_event_bytes})')
			}
			lines << line
		}
		if lines.len == 0 {
			// a bare blank line (keep-alive) → keep reading.
			continue
		}
		block := lines.join('\n')
		if http_sse_block_malformed(block) {
			return mk_err(http_err_sse_parse, 'E_HTTP_SSE_PARSE: malformed SSE wire frame')
		}
		ev := http_sse_parse_event(block) or {
			// comment / heartbeat-only frame → count it, read the next.
			h.sse_heartbeats++
			continue
		}
		if id := http_attr(ev, 'id') {
			h.sse_last_id = id
		}
		return cx.mk_element(ev)
	}
	return none
}

// http_sse_state_impl — cx-core-code#147: the live state of an [sse-source],
// read from its connection (the element's own open= is fixed at connect):
// [sse-state open=<bool> heartbeats=<n> last-event-id=<id>]. open is false once
// the peer closed the stream and every buffered byte was read, or when the
// handle is closed or unknown; heartbeats counts the comment-only frames
// consumed since connect; last-event-id is the id of the last event delivered
// (the source's resume id before any), absent when there is none. A reader
// tells the three ends of a drained [?receive] apart with it: a clean close
// (open=false), a heartbeat-only window (open, heartbeats moved) and a silent
// one (open, heartbeats unmoved).
fn http_sse_state_impl(args []cx.Node) cx.Node {
	source := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: sse-state expects an [sse-source]')
	}
	if source.name != 'sse-source' {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: sse-state expects an [sse-source]')
	}
	mut open := false
	mut beats := i64(0)
	mut leid := http_attr(source, 'last-event-id') or { '' }
	if id := net_handle_id(args[0]) {
		if h := net_lookup(id) {
			open = h.is_open && !(h.eof && h.rbuf.len == 0)
			beats = h.sse_heartbeats
			if h.sse_last_id != '' {
				leid = h.sse_last_id
			}
		}
	}
	mut attrs := [
		cx.Attribute{
			name:  'open'
			value: cx.sv_of(open)
		},
		cx.Attribute{
			name:  'heartbeats'
			value: cx.sv_of(beats)
		},
	]
	if leid != '' {
		attrs << cx.Attribute{
			name:  'last-event-id'
			value: cx.sv_of(leid)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'sse-state'
		attrs: attrs
	})
}

// http_source_open_impl — §3.6 pure accessor.
fn http_source_open_impl(args []cx.Node) cx.Node {
	source := http_elem(args[0]) or { return http_bool(false) }
	if source.name != 'sse-source' {
		return http_bool(false)
	}
	if open := http_attr(source, 'open') {
		return http_bool(open != 'false')
	}
	return http_bool(false)
}

// http_last_event_id_impl — §3.6 pure accessor; absent → absence channel.
fn http_last_event_id_impl(args []cx.Node) cx.Node {
	source := http_elem(args[0]) or { return http_empty_nodeset() }
	if source.name != 'sse-source' {
		return http_empty_nodeset()
	}
	if leid := http_attr(source, 'last-event-id') {
		if leid != '' {
			return http_str(leid)
		}
	}
	return http_empty_nodeset()
}

// ── §3.6 SSE client [?for] walkers (Ring 1 — the client pack owns its
// live read loop; seam H moved these back from iter_walks_net_http.v,
// where they briefly lived while ALL of http was censused Ring 2.
// Dispatched DIRECTLY at the [?for] sites in eval.v, like the other
// Ring-1 kinds (.iter_iterate / .iter_unfold) — not via the Ring-2
// iterator registry). ─────────────────────────────────────────────
// iter_sse_events_walk / _streamed — http.md §3.6 client read loop for
// `[?for [in $ev [$http:sse-events $src]] …]`. Each pull reads one SSE frame off
// the held-open [sse-source] connection (http_sse_read_frame) and yields the
// parsed [event]. Clean end-of-stream is absence (the loop stops, marking the
// source consumed → CXER0105 on a second walk). When auto-reconnect is enabled
// (default), a clean disconnect re-dials with Last-Event-ID up to max-reconnect
// (beyond → CXER4549); a read fault (over-cap/malformed) is emitted then stops.
fn iter_sse_events_walk(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut out []cx.Node, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	orig := source_val.source_args[0]
	mut cur_source := orig
	max_eb := http_sse_max_event_bytes(cur_source)
	reconnect := http_sse_reconnect_enabled(cur_source)
	max_rc := http_sse_max_reconnect(cur_source)
	retry_ms := http_sse_retry_ms(cur_source)
	url := http_source_url(cur_source)
	mut last_id := http_source_leid(cur_source)
	mut attempts := 0
	// 0-based ordinal of the emitted frame within this walk (#1141): what a
	// [129b] pattern-slot refusal names. Counted across reconnects, because
	// that is what the consumer sees as one stream.
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			http_sse_mark_consumed(orig)
			return
		}
		mut h := net_mut_handle(cur_source) or {
			http_sse_mark_consumed(orig)
			return
		}
		frame := http_sse_read_frame(mut h, max_eb) or {
			// cx-core-code#333: a stream cut by a failed read with reconnect
			// off ends in an error after the whole events, not in absence.
			if h.read_failed && !h.timed_out && !reconnect {
				gen_emit_item(c, http_sse_cut_err(), clauses, idx, spec, n, mut env, mut out, mut
					limit_state)!
				http_sse_mark_consumed(orig)
				return
			}
			// clean end-of-stream → reconnect (if enabled) or stop (absence).
			if reconnect && url != '' && attempts < max_rc {
				attempts++
				if retry_ms > 0 {
					time.sleep(retry_ms * time.millisecond)
				}
				reconn := http_sse_open_source(url, http_null(), last_id)
				if http_sse_is_source(reconn) {
					cur_source = reconn
					attempts = 0
					continue
				}
				if attempts >= max_rc {
					gen_emit_item(c, mk_err(http_err_sse_reconnect_exhausted,
						'E_HTTP_SSE_RECONNECT_EXHAUSTED: reconnect failed after ${max_rc} attempts'),
						clauses, idx, spec, n, mut env, mut out, mut limit_state)!
					return
				}
				continue
			}
			http_sse_mark_consumed(orig)
			return
		}
		if is_err_value(frame) {
			gen_emit_item(c, frame, clauses, idx, spec, n, mut env, mut out, mut limit_state)!
			http_sse_mark_consumed(orig)
			return
		}
		eid := http_event_id(frame)
		if eid != '' {
			last_id = eid
		}
		gen_emit_item(c, frame, clauses, idx, spec, n, mut env, mut out, mut limit_state)!
		n++
	}
}

fn iter_sse_events_walk_streamed(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut ctx StreamCtx, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	orig := source_val.source_args[0]
	mut cur_source := orig
	max_eb := http_sse_max_event_bytes(cur_source)
	reconnect := http_sse_reconnect_enabled(cur_source)
	max_rc := http_sse_max_reconnect(cur_source)
	retry_ms := http_sse_retry_ms(cur_source)
	url := http_source_url(cur_source)
	mut last_id := http_source_leid(cur_source)
	mut attempts := 0
	// See the buffered twin: the emitted-frame ordinal a [129b] pattern-slot
	// refusal names (#1141).
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			http_sse_mark_consumed(orig)
			return
		}
		mut h := net_mut_handle(cur_source) or {
			http_sse_mark_consumed(orig)
			return
		}
		frame := http_sse_read_frame(mut h, max_eb) or {
			// cx-core-code#333: see the buffered twin.
			if h.read_failed && !h.timed_out && !reconnect {
				gen_emit_item_streamed(c, http_sse_cut_err(), clauses, idx, spec, n, mut env, mut
					ctx, mut limit_state)!
				http_sse_mark_consumed(orig)
				return
			}
			if reconnect && url != '' && attempts < max_rc {
				attempts++
				if retry_ms > 0 {
					time.sleep(retry_ms * time.millisecond)
				}
				reconn := http_sse_open_source(url, http_null(), last_id)
				if http_sse_is_source(reconn) {
					cur_source = reconn
					attempts = 0
					continue
				}
				if attempts >= max_rc {
					gen_emit_item_streamed(c, mk_err(http_err_sse_reconnect_exhausted,
						'E_HTTP_SSE_RECONNECT_EXHAUSTED: reconnect failed after ${max_rc} attempts'),
						clauses, idx, spec, n, mut env, mut ctx, mut limit_state)!
					return
				}
				continue
			}
			http_sse_mark_consumed(orig)
			return
		}
		if is_err_value(frame) {
			gen_emit_item_streamed(c, frame, clauses, idx, spec, n, mut env, mut ctx,
				mut limit_state)!
			http_sse_mark_consumed(orig)
			return
		}
		eid := http_event_id(frame)
		if eid != '' {
			last_id = eid
		}
		gen_emit_item_streamed(c, frame, clauses, idx, spec, n, mut env, mut ctx, mut limit_state)!
		n++
	}
}

// ── §3.7 WebSocket upgrade — client dial, the two pure decisions, and the
//    held-open connection (#1086/#1461, RULED: INT-17, INT-19, 1461-a) ───────
//
// RFC 6455 over the EXISTING net TCP/TLS surface. This section adds no
// transport — a `ws://` dial is §2.6's `tcp://` and a `wss://` dial is its
// `tls://`, unchanged — and it adds NO CODEC: every frame written or read here
// is `cx-stdlib/ws`'s, and none of that module's refusals is re-coded.
//
// THE DECISION IS PURE AND THE CONNECTION IS NOT, which is the split §3.4
// already draws. The whole of what a handshake decides is a function of two
// messages, so `ws-handshake` (the server's decision) and `ws-confirm` (the
// client's) are pure and total, and `ws-accept` / `ws-connect` are the impure
// halves built ON them — neither re-decides anything.

const http_err_ws_upgrade = 'cx-err:CXER4552' // E_HTTP_WS_UPGRADE
const http_err_ws_accept = 'cx-err:CXER4553' // E_HTTP_WS_ACCEPT
const http_err_ws_key = 'cx-err:CXER4554' // E_HTTP_WS_KEY
const http_err_ws_version = 'cx-err:CXER4555' // E_HTTP_WS_VERSION
const http_err_ws_subprotocol = 'cx-err:CXER4556' // E_HTTP_WS_SUBPROTOCOL
const http_err_ws_extension = 'cx-err:CXER4557' // E_HTTP_WS_EXTENSION
const http_err_ws_redirect = 'cx-err:CXER4558' // E_HTTP_WS_REDIRECT
const http_err_ws_closed = 'cx-err:CXER4559' // E_HTTP_WS_CLOSED
const http_err_ws_idle = 'cx-err:CXER4560' // E_HTTP_WS_IDLE
const http_err_ws_limit = 'cx-err:CXER4561' // E_HTTP_WS_LIMIT

const http_ws_version = '13'
const http_ws_default_heartbeat_ms = 30000

// http_ws_hdr reads a request/response header case-insensitively (RFC 9110).
fn http_ws_hdr(e cx.Element, name string) string {
	wl := name.to_lower()
	for h in http_header_elems(e) {
		hn := http_attr(h, 'name') or { continue }
		if hn.to_lower() == wl {
			return http_attr(h, 'value') or { '' }
		}
	}
	return ''
}

fn http_ws_header_node(name string, value string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'header'
		attrs: [
			cx.Attribute{
				name:  'name'
				value: cx.sv_of(name)
			},
			cx.Attribute{
				name:  'value'
				value: cx.sv_of(value)
			},
		]
	})
}

// http_map_entry reads `key` from a `{k: v}` map literal as a NODE — the
// sibling of http_map_entry_str for the values that are not scalars (a list of
// subprotocols, a [request] handed back by a handler that already read it).
pub fn http_map_entry(opts cx.Node, key string) ?cx.Node {
	for e in opts.map_entries() {
		if !e.is_decl() && e.key_image_is(key) {
			return e.value
		}
	}
	return none
}

// http_ws_str_list reads an opts list key (`subprotocols`, `extensions`) as
// strings. An absent key is the empty list, which is what "offered nothing"
// means at both ends.
fn http_ws_str_list(opts cx.Node, key string) []string {
	mut out := []string{}
	v := http_map_entry(opts, key) or { return out }
	if s := http_arg_str(v) {
		if s != '' {
			out << s
		}
		return out
	}
	for it in http_ws_items(v) {
		if s := http_arg_str(it) {
			out << s
		}
	}
	return out
}

fn http_ws_items(n cx.Node) []cx.Node {
	if n.is_sequence_node() {
		return n.sequence_node().items
	}
	if n.is_array_node() {
		return n.array_items()
	}
	if n.is_element() {
		el := n.element()
		if el.name == '__cx_seq__' || el.name == '__cx_arr__' {
			return el.items
		}
	}
	return []cx.Node{}
}

// http_ws_csv splits a comma-separated header value into trimmed members.
fn http_ws_csv(v string) []string {
	mut out := []string{}
	for part in v.split(',') {
		p := part.trim_space()
		if p != '' {
			out << p
		}
	}
	return out
}

fn http_ws_connection_names_upgrade(v string) bool {
	for token in http_ws_csv(v) {
		if token.to_lower() == 'upgrade' {
			return true
		}
	}
	return false
}

// ── the two pure decisions ───────────────────────────────────────────────────

// http_ws_handshake_impl — the SERVER's decision over a received [request]: the
// [response status=101] it would write, or the err whose http code the answer
// is built from. `ws`'s own CXER6911 is what a malformed key raises inside the
// derivation; this surface raises CXER4554 because the blame is the REQUEST's
// and an operator reading a server log needs the code the 400 comes from.
pub fn http_ws_handshake_impl(args []cx.Node) cx.Node {
	req := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-handshake expects a [request]')
	}
	if req.name != 'request' {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-handshake expects a [request]')
	}
	opts := if args.len > 1 { args[1] } else { http_null() }
	method := http_attr(req, 'method') or { 'GET' }
	if method.to_upper() != 'GET' {
		return mk_err(http_err_ws_upgrade, 'E_HTTP_WS_UPGRADE: an upgrade is a GET and this request is a ${method}')
	}
	if http_ws_hdr(req, 'upgrade').to_lower() != 'websocket' {
		return mk_err(http_err_ws_upgrade, 'E_HTTP_WS_UPGRADE: the request carries no `Upgrade: websocket`')
	}
	if !http_ws_connection_names_upgrade(http_ws_hdr(req, 'connection')) {
		return mk_err(http_err_ws_upgrade, 'E_HTTP_WS_UPGRADE: the request\'s `Connection` does not name `Upgrade`')
	}
	key := http_ws_hdr(req, 'sec-websocket-key')
	if key == '' {
		return mk_err(http_err_ws_key, 'E_HTTP_WS_KEY: the request carries no Sec-WebSocket-Key')
	}
	version := http_ws_hdr(req, 'sec-websocket-version')
	if version != http_ws_version {
		return mk_err(http_err_ws_version, 'E_HTTP_WS_VERSION: Sec-WebSocket-Version is `${version}` and this surface speaks ${http_ws_version} — the answer names ${http_ws_version}')
	}
	derived := ws_accept([cx.mk_string(key)])
	if is_err_value(derived) {
		// The derivation refused the key; the blame is the REQUEST's.
		return mk_err(http_err_ws_key, 'E_HTTP_WS_KEY: Sec-WebSocket-Key `${key}` is not a base64-encoded sixteen-octet nonce')
	}
	mut hdrs := [http_ws_header_node('upgrade', 'websocket'),
		http_ws_header_node('connection', 'Upgrade'),
		http_ws_header_node('sec-websocket-accept', http_arg_str(derived) or { '' })]
	// The server SELECTS from what it will speak, in its own preference order,
	// intersected with what the client offered — a selection outside the
	// client's offer is a subprotocol the client cannot read.
	offered := http_ws_csv(http_ws_hdr(req, 'sec-websocket-protocol'))
	mut selected := ''
	for want in http_ws_str_list(opts, 'subprotocols') {
		if want in offered {
			selected = want
			break
		}
	}
	if selected != '' {
		hdrs << http_ws_header_node('sec-websocket-protocol', selected)
	}
	return cx.mk_element(cx.Element{
		name:  'response'
		attrs: [
			cx.Attribute{
				name:  'status'
				value: cx.sv_int(101)
			},
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'headers'
				items: hdrs
			}),
		]
	})
}

// http_ws_confirm_impl — the CLIENT's decision over the key it sent and the
// response it got: the negotiated subprotocol, the absence channel when none
// was selected, or an err.
fn http_ws_confirm_impl(args []cx.Node) cx.Node {
	key := http_arg_str(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-confirm expects the key it sent')
	}
	resp := http_elem(args[1]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-confirm expects a [response]')
	}
	if !http_is_response(resp) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-confirm expects a [response]')
	}
	opts := if args.len > 2 { args[2] } else { http_null() }
	status := (http_attr(resp, 'status') or { '0' }).int()
	if status >= 300 && status <= 399 {
		// Following one would carry the key, the Origin and whatever credential
		// the caller bound for the FIRST host onto a third host it never named,
		// with the connection then held open. §4.3's redirect matrix is the
		// materialized path's and does not reach here.
		return mk_err(http_err_ws_redirect, 'E_HTTP_WS_REDIRECT: the upgrade answered ${status} and a redirect is never followed on an upgrade')
	}
	if status != 101 {
		// A 401 on an upgrade is information, not a fault (§2.4).
		return cx.mk_element(resp)
	}
	if http_ws_hdr(resp, 'upgrade').to_lower() != 'websocket' {
		return mk_err(http_err_ws_upgrade, 'E_HTTP_WS_UPGRADE: the 101 carries no `Upgrade: websocket`')
	}
	if !http_ws_connection_names_upgrade(http_ws_hdr(resp, 'connection')) {
		return mk_err(http_err_ws_upgrade, 'E_HTTP_WS_UPGRADE: the 101\'s `Connection` does not name `Upgrade`')
	}
	derived := ws_accept([cx.mk_string(key)])
	if is_err_value(derived) {
		return mk_err(http_err_ws_key, 'E_HTTP_WS_KEY: the key this client sent is not a base64-encoded sixteen-octet nonce')
	}
	want := http_arg_str(derived) or { '' }
	got := http_ws_hdr(resp, 'sec-websocket-accept')
	if got != want {
		return mk_err(http_err_ws_accept, 'E_HTTP_WS_ACCEPT: Sec-WebSocket-Accept is `${got}` and the key this client sent derives `${want}`')
	}
	selected := http_ws_hdr(resp, 'sec-websocket-protocol')
	if selected != '' {
		offered := http_ws_str_list(opts, 'subprotocols')
		if !(selected in offered) {
			return mk_err(http_err_ws_subprotocol, 'E_HTTP_WS_SUBPROTOCOL: the server selected `${selected}`, which this client did not offer')
		}
	}
	for ext in http_ws_csv(http_ws_hdr(resp, 'sec-websocket-extensions')) {
		name := ext.all_before(';').trim_space()
		if name == '' {
			continue
		}
		if !(name in http_ws_str_list(opts, 'extensions')) {
			return mk_err(http_err_ws_extension, 'E_HTTP_WS_EXTENSION: the server selected the extension `${name}`, which this client did not offer')
		}
	}
	if selected == '' {
		return http_empty_nodeset()
	}
	return cx.mk_element(cx.Element{
		name:  'subprotocol'
		attrs: [
			cx.Attribute{
				name:  'name'
				value: cx.sv_of(selected)
			},
		]
	})
}

// ── the handle, and its two pure accessors ───────────────────────────────────

fn http_ws_is_conn(n cx.Node) bool {
	return n.is_element() && n.element_head().name == 'ws-conn'
}

fn http_ws_open_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or { return http_bool(false) }
	if e.name != 'ws-conn' {
		return http_bool(false)
	}
	if (http_attr(e, 'open') or { 'true' }) != 'true' {
		return http_bool(false)
	}
	id := net_handle_id(args[0]) or { return http_bool(false) }
	h := net_lookup(id) or { return http_bool(false) }
	return http_bool(h.is_open)
}

fn http_ws_subprotocol_impl(args []cx.Node) cx.Node {
	e := http_elem(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-subprotocol expects a [ws-conn]')
	}
	if e.name != 'ws-conn' {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-subprotocol expects a [ws-conn]')
	}
	name := http_attr(e, 'subprotocol') or { '' }
	if name == '' {
		// An absent subprotocol yields the absence channel (§2.5).
		return http_empty_nodeset()
	}
	return cx.mk_element(cx.Element{
		name:  'subprotocol'
		attrs: [
			cx.Attribute{
				name:  'name'
				value: cx.sv_of(name)
			},
		]
	})
}

pub fn http_ws_conn_node(fd int, role string, url string, subprotocol string, opts cx.Node) cx.Node {
	if role == 'client' {
		// cx-core-code#377: a client session's close keeps what ws-state reads after it
		if mut h := net_lookup(fd) {
			h.keeps_session = true
		}
	}
	mut attrs := [
		cx.Attribute{
			name:  'fd'
			value: cx.sv_int(i64(fd))
		},
		cx.Attribute{
			name:  'role'
			value: cx.sv_of(role)
		},
		cx.Attribute{
			name:  'url'
			value: cx.sv_of(url)
		},
		cx.Attribute{
			name:  'subprotocol'
			value: cx.sv_of(subprotocol)
		},
		cx.Attribute{
			name:  'open'
			value: cx.sv_of('true')
		},
		cx.Attribute{
			name:  'max-payload-bytes'
			value: cx.sv_int(i64(http_ws_opt_int(opts, 'max-payload-bytes', 16777216)))
		},
		cx.Attribute{
			name:  'max-message-bytes'
			value: cx.sv_int(i64(http_ws_opt_int(opts, 'max-message-bytes', 67108864)))
		},
		cx.Attribute{
			name:  'heartbeat-ms'
			value: cx.sv_int(i64(http_ws_opt_ms(opts, 'heartbeat', http_ws_default_heartbeat_ms)))
		},
	]
	return cx.mk_element(cx.Element{
		name:  'ws-conn'
		attrs: attrs
	})
}

fn http_ws_opt_int(opts cx.Node, key string, def int) int {
	s := http_map_entry_str(opts, key)
	if s == '' {
		return def
	}
	n := s.int()
	if n <= 0 {
		return def
	}
	return n
}

// http_ws_opt_ms reads a duration opt (`30s`, `0s`) as milliseconds. `0s` turns
// the heartbeat and its idle bound off, which is a real setting and not an
// absent one, so zero is preserved rather than defaulted.
fn http_ws_opt_ms(opts cx.Node, key string, def int) int {
	s := http_map_entry_str(opts, key)
	if s == '' {
		return def
	}
	mut v := s
	mut mult := 1
	if v.ends_with('ms') {
		v = v#[..-2]
	} else if v.ends_with('s') {
		v = v#[..-1]
		mult = 1000
	} else if v.ends_with('m') {
		v = v#[..-1]
		mult = 60000
	}
	n := v.int()
	if n < 0 {
		return def
	}
	return n * mult
}

fn http_ws_conn_attr_int(conn cx.Node, name string, def int) int {
	e := http_elem(conn) or { return def }
	s := http_attr(e, name) or { return def }
	n := s.int()
	if n <= 0 && name != 'heartbeat-ms' {
		return def
	}
	return n
}

fn http_ws_role(conn cx.Node) string {
	e := http_elem(conn) or { return 'client' }
	return http_attr(e, 'role') or { 'client' }
}

// ── the frame read, over the held-open connection ────────────────────────────
//
// A frame is self-delimiting, so the read takes the header first and then
// exactly what the header declares — never a guess and never a slurp. The
// octets then go to `ws:decode` unchanged: this surface frames nothing itself.
fn http_ws_read_frame(mut h NetHandle, max_payload int, from string, rsv int) ?cx.Node {
	head := net_read_exact_buf(mut h, 2)
	if head.len < 2 {
		return none
	}
	len7 := head[1] & 0x7f
	masked := (head[1] & 0x80) != 0
	mut extra := 0
	if len7 == 126 {
		extra = 2
	} else if len7 == 127 {
		extra = 8
	}
	if masked {
		extra += 4
	}
	mut buf := head.clone()
	if extra > 0 {
		more := net_read_exact_buf(mut h, extra)
		if more.len < extra {
			return none
		}
		buf << more
	}
	mut payload_len := i64(len7)
	if len7 == 126 {
		payload_len = (i64(buf[2]) << 8) | i64(buf[3])
	} else if len7 == 127 {
		mut v := i64(0)
		for i in 0 .. 8 {
			v = (v << 8) | i64(buf[2 + i])
		}
		payload_len = v
	}
	// The bound is checked against the DECLARED length and before the payload
	// is read — the only order that makes it worth having (ws.md §5).
	if payload_len < 0 || payload_len > i64(max_payload) {
		return ws_err_of(error('${ws_e_length}|ws: the frame declares ${payload_len} payload octets, over the bound ${max_payload}'))
	}
	if payload_len > 0 {
		body := net_read_exact_buf(mut h, int(payload_len))
		if body.len < int(payload_len) {
			return none
		}
		buf << body
	}
	mut opts_entries := []cx.MapEntry{}
	opts_entries << cx.mk_entry('max-payload-bytes', cx.mk_int(i64(max_payload)))
	if from != '' {
		opts_entries << cx.mk_entry('from', cx.mk_scalar(.atom_type, cx.sv_string(from)))
	}
	if rsv > 0 {
		opts_entries << cx.mk_entry('rsv-negotiated', cx.mk_int(i64(rsv)))
	}
	return ws_decode([bytes_node(buf), cx.mk_map(opts_entries)])
}

fn http_ws_write_frame(mut h NetHandle, frame cx.Node) ?cx.Node {
	encoded := ws_encode([frame])
	if is_err_value(encoded) {
		return encoded
	}
	octets := http_arg_octets(encoded)
	net_h_write(mut h, octets) or {
		return mk_err(http_err_ws_closed, 'E_HTTP_WS_CLOSED: the connection would not take the frame: ${err.msg()}')
	}
	return none
}

fn http_ws_mark_closed(conn cx.Node) {
	if id := net_handle_id(conn) {
		net_close_id(id)
	}
}

fn http_ws_mark_consumed(conn cx.Node) {
	if id := net_handle_id(conn) {
		if mut h := net_lookup(id) {
			h.consumed = true
		}
	}
}

// ── the client dial ──────────────────────────────────────────────────────────
//
// `ws-connect` mints a sixteen-octet nonce, issues the GET with the four
// managed headers, and hands the response to `ws-confirm` — the pure half it is
// built ON and never re-decides. On success the fd is held; on failure the
// socket is CLOSED rather than leaked.
fn http_ws_connect_impl(args []cx.Node) cx.Node {
	url := http_arg_str(args[0]) or {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-connect expects a URL string')
	}
	scheme0, _, _, _ := http_url_parts(url)
	if scheme0 != 'ws' && scheme0 != 'wss' {
		// Two schemes, two surfaces, no overlap — which is what keeps a caller
		// from discovering mid-stream that it materialized a body it meant to
		// hold open (§2.6's table is the other verbs').
		return mk_err(http_err_url_invalid, 'E_HTTP_URL_INVALID: ws-connect takes ws:// or wss:// and `${url}` is neither')
	}
	if args.len > 1 {
		if e := http_opts_refuse('[\$http-client:ws-connect]', args[1], http_ws_connect_opt_keys) {
			return e
		}
	}
	if d := cap_guard('net', http_url_resource(url)) {
		return d
	}
	opts := if args.len > 1 { args[1] } else { http_null() }
	return http_ws_dial(url, opts)
}

fn http_ws_dial(url string, opts cx.Node) cx.Node {
	scheme, host, port0, path := http_url_parts(url)
	mut port := port0
	// §2.6's ports, read through this section's own table: ws is 80 and wss is
	// 443, which http_url_parts cannot know from a `ws`/`wss` scheme.
	if !url.all_after('://').all_before('/').contains(':') {
		port = if scheme == 'wss' { 443 } else { 80 }
	}
	cands, derr := net_ssrf_check_all(host, port)
	if e := derr {
		return e
	}
	// A sixteen-octet nonce, base64-encoded: `ws` deliberately ships no
	// generate-key, because a nonce is not pure (ws.md §4.4) and a random
	// source is already reachable here.
	nonce := http_ws_nonce(16)
	key := bytes_encode_base64(nonce)
	dialed := if scheme == 'wss' {
		verify, ca := http_opts_tls(opts)
		ca_eff := if ca != '' { ca } else if verify { http_os_ca_bundle() } else { '' }
		tls_opts := http_tls_opts_node(verify, ca_eff)
		net_dial_tls_real_any(cands, host, port, tls_opts, NetAddr{ host: host, port: port, scheme: 'tls' })
	} else {
		net_dial_tcp_real_any(cands, NetAddr{ host: host, port: port, scheme: 'tcp' }, cx.mk_empty_map())
	}
	if is_err_value(dialed) {
		return dialed
	}
	fd := net_handle_id(dialed) or {
		return mk_err('cx-err:CXER4506', 'E_HTTP: ws-connect produced no handle')
	}
	mut h := net_lookup(fd) or {
		return mk_err('cx-err:CXER4506', 'E_HTTP: ws-connect produced no handle')
	}
	mut head := 'GET ${path} HTTP/1.1\r\nHost: ${host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
	head += 'Sec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: ${http_ws_version}\r\n'
	subprotocols := http_ws_str_list(opts, 'subprotocols')
	if subprotocols.len > 0 {
		head += 'Sec-WebSocket-Protocol: ${subprotocols.join(', ')}\r\n'
	}
	extensions := http_ws_str_list(opts, 'extensions')
	if extensions.len > 0 {
		head += 'Sec-WebSocket-Extensions: ${extensions.join(', ')}\r\n'
	}
	// The managed fields are this verb's and are ignored, not errors (§4.6);
	// CR/LF in a name or value is request-splitting.
	for hdr in http_opts_headers(opts) {
		lname := hdr[0].to_lower()
		if lname in ['host', 'connection', 'content-length', 'transfer-encoding', 'upgrade',
			'sec-websocket-key', 'sec-websocket-version', 'sec-websocket-protocol',
			'sec-websocket-extensions'] {
			continue
		}
		joined := hdr[0] + hdr[1]
		if joined.contains('\r') || joined.contains('\n') {
			net_close_id(fd)
			return mk_err(http_err_field_invalid, 'E_HTTP_HEADER_INVALID: CR/LF in ws-connect header "${hdr[0]}"')
		}
		head += '${hdr[0]}: ${hdr[1]}\r\n'
	}
	head += '\r\n'
	net_h_write(mut h, head.bytes()) or {
		net_close_id(fd)
		return mk_err('cx-err:CXER4508', 'E_HTTP: ws-connect write GET: ${err.msg()}')
	}
	status_line := net_read_line_buf(mut h) or {
		net_close_id(fd)
		return mk_err(http_err_invalid_response, 'E_HTTP_INVALID_RESPONSE: ws-connect: empty response')
	}
	sl_parts := status_line.split(' ')
	if sl_parts.len < 2 {
		net_close_id(fd)
		return mk_err(http_err_invalid_response, 'E_HTTP_INVALID_RESPONSE: ws-connect: malformed status line')
	}
	status := sl_parts[1].int()
	mut hdr_nodes := []cx.Node{}
	for {
		line := net_read_line_buf(mut h) or {
			if h.timed_out {
				break // a deadline lapse inside the head: today's answer
			}
			// cx-core-code#333: the stream ended (FIN or reset) before the
			// blank line — the head is cut, never a connection.
			net_close_id(fd)
			return mk_err(http_err_invalid_response, 'E_HTTP_INVALID_RESPONSE: ws-connect: response head ended before its blank line')
		}
		if line == '' {
			break
		}
		ci := line.index(':') or { continue }
		hdr_nodes << http_ws_header_node(line[..ci].trim_space(), line[ci + 1..].trim_space())
	}
	resp := cx.mk_element(cx.Element{
		name:  'response'
		attrs: [
			cx.Attribute{
				name:  'status'
				value: cx.sv_int(i64(status))
			},
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'headers'
				items: hdr_nodes
			}),
		]
	})
	confirmed := http_ws_confirm_impl([cx.mk_string(key), resp, opts])
	if is_err_value(confirmed) {
		// The socket is closed rather than leaked.
		net_close_id(fd)
		return confirmed
	}
	if confirmed.is_element() && confirmed.element_head().name == 'response' {
		// A non-2xx that is not a 3xx is a [response] VALUE (§2.4): a 401 on an
		// upgrade is information, not a fault, and nothing is held open for it.
		net_close_id(fd)
		return confirmed
	}
	mut selected := ''
	if confirmed.is_element() && confirmed.element_head().name == 'subprotocol' {
		selected = http_attr(*confirmed.element(), 'name') or { '' }
	}
	return http_ws_conn_node(fd, 'client', url, selected, opts)
}

// crypto_random_bytes_or draws the handshake nonce. The entropy is crypto's,
// like every other draw in this tree.
fn http_ws_nonce(n int) []u8 {
	if b := crypto_random_octets(n) {
		if b.len == n {
			return b
		}
	}
	// crypto owns the entropy and there is no second source here; a draw that
	// does not answer n octets is a refusal the caller sees as a failed dial
	// rather than a weaker key.
	return []u8{}
}

// ── messages, liveness and close ─────────────────────────────────────────────

fn http_ws_conn_arg(args []cx.Node, verb string) !cx.Element {
	e := http_elem(args[0]) or {
		return error('E_HTTP_ARG_INVALID: ${verb} expects a [ws-conn]')
	}
	if e.name != 'ws-conn' {
		return error('E_HTTP_ARG_INVALID: ${verb} expects a [ws-conn]')
	}
	return e
}

fn http_ws_send_impl(args []cx.Node) cx.Node {
	http_ws_conn_arg(args, 'ws-send') or {
		return mk_err(http_err_arg_invalid, err.msg())
	}
	msg := args[1]
	if !msg.is_element() || msg.element_head().name != 'message' {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-send takes a [message opcode=:text|:binary [payload …]]')
	}
	// A text message whose payload is not valid UTF-8 is ws's CXER6907, raised
	// BEFORE a single octet is written — and before the net guard, so the fault
	// surfaces deterministically rather than behind a capability denial (the
	// discipline the SSE verbs on this page state in as many words).
	if (msg.element().attr('opcode')).trim_left(':') == 'text' {
		checked := ws_text_of([msg])
		if is_err_value(checked) {
			return checked
		}
	}
	if d := cap_guard('net', http_handle_resource(args, 'ws-send')) {
		return d
	}
	mut h := net_mut_handle(args[0]) or {
		return mk_err(http_err_ws_closed, 'E_HTTP_WS_CLOSED: this connection is closed')
	}
	if !h.is_open {
		return mk_err(http_err_ws_closed, 'E_HTTP_WS_CLOSED: this connection is closed')
	}
	bound := http_ws_conn_attr_int(args[0], 'max-payload-bytes', 16777216)
	framed := ws_fragment([msg, cx.mk_int(i64(bound)), cx.mk_empty_map()])
	if is_err_value(framed) {
		return framed
	}
	client := http_ws_role(args[0]) == 'client'
	for f in ws_frames_of(framed) {
		mut fe := f
		if client {
			// Every frame a CLIENT writes is masked (RFC 6455 §5.3); the key is
			// drawn here because a mask is entropy and `ws` draws none.
			fe.attrs << cx.Attribute{
				name:  'key'
				value: cx.sv_of(ws_hex(http_ws_nonce(4)))
			}
		}
		if e := http_ws_write_frame(mut h, cx.mk_element(fe)) {
			return e
		}
	}
	return http_null()
}

fn http_ws_ping_impl(args []cx.Node) cx.Node {
	http_ws_conn_arg(args, 'ws-ping') or {
		return mk_err(http_err_arg_invalid, err.msg())
	}
	data := if args.len > 1 { http_arg_str(args[1]) or { '' } } else { '' }
	// The 125-octet control bound is ws's and is checked before the guard.
	frame := ws_control([cx.mk_scalar(.atom_type, cx.sv_string('ping')), cx.mk_string(data)])
	if is_err_value(frame) {
		return frame
	}
	if d := cap_guard('net', http_handle_resource(args, 'ws-ping')) {
		return d
	}
	mut h := net_mut_handle(args[0]) or {
		return mk_err(http_err_ws_closed, 'E_HTTP_WS_CLOSED: this connection is closed')
	}
	if e := http_ws_write_frame(mut h, http_ws_maybe_mask(frame, args[0])) {
		return e
	}
	return http_null()
}

fn http_ws_maybe_mask(frame cx.Node, conn cx.Node) cx.Node {
	if http_ws_role(conn) != 'client' {
		return frame
	}
	mut fe := *frame.element()
	fe.attrs << cx.Attribute{
		name:  'key'
		value: cx.sv_of(ws_hex(http_ws_nonce(4)))
	}
	return cx.mk_element(fe)
}

// http_ws_close_impl writes the Close and drains. It is IDEMPOTENT — a second
// call on a closed handle is not an error, which is what makes it safe as
// `[?with-open]`'s exit.
fn http_ws_close_impl(args []cx.Node) cx.Node {
	http_ws_conn_arg(args, 'ws-close') or {
		return mk_err(http_err_arg_invalid, err.msg())
	}
	ccode := if args.len > 1 && args[1].is_scalar_node() && args[1].scalar_value().is_int() {
		int(args[1].scalar_value().int_value())
	} else {
		1000
	}
	reason := if args.len > 2 { http_arg_str(args[2]) or { '' } } else { '' }
	// The admitted close set is ws's, checked before the guard.
	frame := ws_close([cx.mk_int(i64(ccode)), cx.mk_string(reason)])
	if is_err_value(frame) {
		return frame
	}
	if d := cap_guard('net', http_handle_resource(args, 'ws-close')) {
		return d
	}
	id := net_handle_id(args[0]) or { return http_null() }
	mut h := net_lookup(id) or { return http_null() }
	if !h.is_open {
		return http_null()
	}
	http_ws_write_frame(mut h, http_ws_maybe_mask(frame, args[0])) or {}
	net_close_id(id)
	return http_null()
}

// http_ws_messages_impl — the live single-use iterator of assembled [message]s
// in arrival order. Ping and Pong are consumed and answered automatically: RFC
// 6455 §5.5.2 makes a Pong mandatory, and a surface that made the caller write
// it would be a surface whose every caller forgets.
fn http_ws_messages_impl(args []cx.Node) cx.Node {
	http_ws_conn_arg(args, 'ws-messages') or {
		return mk_err(http_err_arg_invalid, err.msg())
	}
	if d := cap_guard('net', http_handle_resource(args, 'ws-messages')) {
		return d
	}
	if id := net_handle_id(args[0]) {
		if h := net_lookup(id) {
			if h.consumed {
				return mk_err('cx-err:CXER0105', 'E_ITERATOR_EXHAUSTED: ws-messages is single-use; this connection was already walked')
			}
		}
	}
	return cx.new_iterator(.iter_ws_messages, [args[0]])
}

// ── the walkers, the mirror of iter_sse_events one protocol over ─────────────
//
// Each pull reads frames off the held-open [ws-conn] until a message is whole.
// A Ping is answered with a Pong and a Pong is consumed — neither joins the
// message; a Close ends the walk, and clean end-of-stream is ABSENCE (SAP §1 —
// not null, not [err]).

struct WsWalkState {
mut:
	opcode  string
	payload []u8
	open    bool
}

// http_ws_pull_message reads until one whole message is assembled. It answers
// none at a clean end of stream and an [err] value at a refusal.
fn http_ws_pull_message(conn cx.Node, mut st WsWalkState, bounded bool) ?cx.Node {
	max_payload := http_ws_conn_attr_int(conn, 'max-payload-bytes', 16777216)
	max_message := http_ws_conn_attr_int(conn, 'max-message-bytes', 67108864)
	// A client reads frames a SERVER sent, and a server reads a client's: the
	// role rule is the peer's, not this end's.
	from := if http_ws_role(conn) == 'client' { 'server' } else { 'client' }
	for {
		mut h := net_mut_handle(conn) or { return none }
		if !h.is_open {
			return none
		}
		// #148: a bounded receive reads a frame only once it is whole in the buffer, so a
		// deadline that lapses mid-frame loses no octet (h.timed_out says which end it was)
		if bounded && !http_ws_buffer_frame(mut h, max_payload) {
			return none
		}
		frame := http_ws_read_frame(mut h, max_payload, from, 0) or { return none }
		if is_err_value(frame) {
			return frame
		}
		fe := *frame.element()
		opcode := (fe.attr('opcode')).trim_left(':')
		if opcode == 'ping' {
			h.ws_heartbeats++
			pong := ws_control([cx.mk_scalar(.atom_type, cx.sv_string('pong')),
				http_ws_frame_payload_node(fe)])
			if !is_err_value(pong) {
				mut h2 := net_mut_handle(conn) or { return none }
				http_ws_write_frame(mut h2, http_ws_maybe_mask(pong, conn)) or {}
			}
			continue
		}
		if opcode == 'pong' {
			h.ws_heartbeats++
			continue
		}
		if opcode == 'close' {
			// The code the peer sent stays readable through ws:close-of on this
			// frame; the walk ends because the stream did.
			pl := http_ws_frame_payload(fe)
			h.ws_close_code = if pl.len >= 2 { (int(pl[0]) << 8) | int(pl[1]) } else { 1005 }
			net_close_id(net_handle_id(conn) or { -1 })
			return none
		}
		fin := (fe.attr('fin')) != 'false'
		part := http_ws_frame_payload(fe)
		if opcode == 'continuation' {
			if !st.open {
				return ws_err_of(error('${ws_e_fragment}|ws: a continuation frame with nothing before it'))
			}
		} else {
			if st.open {
				return ws_err_of(error('${ws_e_fragment}|ws: a data frame arrived inside a fragmented message'))
			}
			st.opcode = opcode
			st.payload = []u8{}
			st.open = true
		}
		if st.payload.len + part.len > max_message {
			return ws_err_of(error('${ws_e_message}|ws: the assembled message passes ${max_message} octets'))
		}
		st.payload << part
		if fin {
			st.open = false
			return cx.mk_element(cx.Element{
				name:  'message'
				attrs: [
					cx.Attribute{
						name:      'opcode'
						value:     cx.sv_string(st.opcode)
						has_dtype: true
						dtype:     .atom_type
					},
				]
				items: [
					cx.mk_element(cx.Element{
						name:  'payload'
						items: [bytes_node(st.payload.clone())]
					}),
				]
			})
		}
	}
	return none
}

// ws_frame_need answers the octets of the whole frame at the head of `b`, or 0
// while its header is not all there yet (#148).
fn ws_frame_need(b []u8) i64 {
	if b.len < 2 {
		return 0
	}
	len7 := b[1] & 0x7f
	mut hdr := 2
	if len7 == 126 {
		hdr += 2
	} else if len7 == 127 {
		hdr += 8
	}
	if (b[1] & 0x80) != 0 {
		hdr += 4
	}
	if b.len < hdr {
		return 0
	}
	mut pl := i64(len7)
	if len7 == 126 {
		pl = (i64(b[2]) << 8) | i64(b[3])
	} else if len7 == 127 {
		pl = 0
		for i in 0 .. 8 {
			pl = (pl << 8) | i64(b[2 + i])
		}
	}
	if pl < 0 {
		return i64(hdr)
	}
	return i64(hdr) + pl
}

// http_ws_buffer_frame reads until the handle's buffer holds one whole frame
// (#148). It answers false when the read deadline lapsed first (h.timed_out set,
// every octet read so far kept in the buffer for the next read) and true when a
// frame is whole, when the peer closed (the frame read then sees the short
// stream), or when the header declares more than max_payload (the frame read
// refuses it before reading the payload).
fn http_ws_buffer_frame(mut h NetHandle, max_payload int) bool {
	h.timed_out = false
	net_arm_read_deadline(mut h)
	for {
		need := ws_frame_need(h.rbuf)
		if need > 0 && (i64(h.rbuf.len) >= need || need > i64(max_payload) + 14) {
			return true
		}
		if h.eof {
			return true
		}
		mut tmp := []u8{len: 4096}
		kind, n := net_h_read_step(mut h, mut tmp)
		if kind == .timeout {
			h.timed_out = true
			return false
		}
		if kind == .eof {
			h.eof = true
			continue
		}
		h.rbuf << tmp[..n]
	}
	return false
}

// http_ws_receive — `[?receive from=<ws-conn> max=N deadline=ms]` (#148): up to N
// whole messages off the held-open connection; `deadline` bounds the whole batch
// and expiry answers what arrived. A message whose frames the deadline cut is
// finished by the next receive (its fragment state and octets stay on the
// handle). Pings are answered and pongs consumed, each counted on the handle; a
// Close ends the batch and its code stays readable through ws-state. The
// single-message form (no max) waits for one message.
pub fn http_ws_receive(conn cx.Node, max int, deadline i64) cx.Node {
	if !http_ws_is_conn(conn) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: receive expects a [ws-conn]')
	}
	id := net_handle_id(conn) or {
		return mk_err('cx-err:CXER0105', 'E_ITERATOR_EXHAUSTED: receive on a closed/unknown ws connection')
	}
	mut h := net_lookup(id) or {
		return mk_err('cx-err:CXER0105', 'E_ITERATOR_EXHAUSTED: receive on a closed/unknown ws connection')
	}
	want := if max > 0 { max } else { 1 }
	started := time.now()
	prior := h.read_deadline_ms
	mut out := []cx.Node{}
	for out.len < want {
		if deadline >= 0 {
			remaining := deadline - time.since(started).milliseconds()
			if remaining <= 0 {
				break
			}
			net_set_read_deadline_id(id, remaining)
		}
		msg := http_ws_pull_message(conn, mut h.ws_walk, deadline >= 0) or { break }
		if is_err_value(msg) {
			net_set_read_deadline_id(id, prior)
			if max > 0 && out.len > 0 {
				break
			}
			return msg
		}
		out << msg
	}
	net_set_read_deadline_id(id, prior)
	if max > 0 {
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			items: out
		})
	}
	if out.len > 0 {
		return out[0]
	}
	return mk_err(net_err_timeout, 'E_NET_TIMEOUT: no message before the receive deadline')
}

// http_ws_state_impl — #148: [ws-state open=<bool> close=<code> heartbeats=<n>]
// read off the live connection. open is false once the peer's Close arrived or
// the handle closed; close= is the peer's Close code (1005 for a Close without
// one), absent before any; heartbeats counts the pings and pongs consumed since
// connect. A reader tells a drained receive's ends apart: a Close (open=false,
// close= the code to classify), a heartbeat-only window (heartbeats moved) and a
// silent one (unmoved).
fn http_ws_state_impl(args []cx.Node) cx.Node {
	if !http_ws_is_conn(args[0]) {
		return mk_err(http_err_arg_invalid, 'E_HTTP_ARG_INVALID: ws-state expects a [ws-conn]')
	}
	mut open := false
	mut beats := i64(0)
	mut close_code := -1
	if id := net_handle_id(args[0]) {
		if h := net_lookup(id) {
			open = h.is_open && !(h.eof && h.rbuf.len == 0)
			beats = h.ws_heartbeats
			close_code = h.ws_close_code
		}
	}
	mut attrs := [
		cx.Attribute{
			name:  'open'
			value: cx.sv_of(open)
		},
	]
	if close_code >= 0 {
		attrs << cx.Attribute{
			name:  'close'
			value: cx.sv_of(i64(close_code))
		}
	}
	attrs << cx.Attribute{
		name:  'heartbeats'
		value: cx.sv_of(beats)
	}
	return cx.mk_element(cx.Element{
		name:  'ws-state'
		attrs: attrs
	})
}

fn http_ws_frame_payload(fe cx.Element) []u8 {
	for c in fe.items {
		if c.is_element() && c.element_head().name == 'payload' {
			mut out := []u8{}
			for it in c.element().items {
				out << http_arg_octets(it)
			}
			return out
		}
	}
	return []u8{}
}

fn http_ws_frame_payload_node(fe cx.Element) cx.Node {
	return bytes_node(http_ws_frame_payload(fe))
}

fn iter_ws_messages_walk(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut out []cx.Node, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	conn := source_val.source_args[0]
	mut st := WsWalkState{}
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			http_ws_mark_consumed(conn)
			return
		}
		msg := http_ws_pull_message(conn, mut st, false) or {
			http_ws_mark_consumed(conn)
			return
		}
		if is_err_value(msg) {
			gen_emit_item(c, msg, clauses, idx, spec, n, mut env, mut out, mut limit_state)!
			http_ws_mark_consumed(conn)
			return
		}
		gen_emit_item(c, msg, clauses, idx, spec, n, mut env, mut out, mut limit_state)!
		n++
	}
}

fn iter_ws_messages_walk_streamed(source_val cx.IteratorNode, c cx.ProgramForClause,
	clauses []cx.ProgramForClause, idx int, spec YieldSpec, mut env MatchEnv,
	mut ctx StreamCtx, mut limit_state ForLimitState) ! {
	if source_val.source_args.len != 1 {
		return
	}
	conn := source_val.source_args[0]
	mut st := WsWalkState{}
	mut n := 0
	for {
		if limit_state.remaining == 0 {
			http_ws_mark_consumed(conn)
			return
		}
		msg := http_ws_pull_message(conn, mut st, false) or {
			http_ws_mark_consumed(conn)
			return
		}
		if is_err_value(msg) {
			gen_emit_item_streamed(c, msg, clauses, idx, spec, n, mut env, mut ctx,
				mut limit_state)!
			http_ws_mark_consumed(conn)
			return
		}
		gen_emit_item_streamed(c, msg, clauses, idx, spec, n, mut env, mut ctx, mut limit_state)!
		n++
	}
}

// http_header_children_value is the wire value of a `[header name=…]` that
// carries no `value=`: its children in order — a string or text as written, a
// `[?secret]` value CONSUMED here, a `[base64 …]` child the base64 of its own
// children read the same way. This is how a credential reaches the wire from a
// secret-typed value without ever becoming a program value (RULED: SEC-1,
// Letter 34.3; cxdm.md §12.3): the adapter is the effect point, and a program
// that emits the same request sees '‹redacted›'.
fn http_header_children_value(items []cx.Node) string {
	mut b := []u8{}
	for it in items {
		if inner := secret_consume(it) {
			b << http_header_children_value([inner]).bytes()
			continue
		}
		if it.is_element() {
			el := it.element()
			if el.name == 'base64' {
				b << base64.encode_str(http_header_children_value(el.items)).bytes()
			}
			continue
		}
		if it.is_text_node() {
			b << it.text_node().value.bytes()
			continue
		}
		if it.is_scalar_node() {
			b << cx.scalar_value_str_public(it.scalar_value()).bytes()
		}
	}
	return b.bytestr()
}
