@[has_globals]
module xap

import cx
import cxnet
import encoding.base64
import sync
import time
import code {
	attr_octets,
	bytes_node,
	cap_guard,
	map_get_node,
	mk_attr,
	mk_elem,
	mk_err,
	scalar_octets,
	secret_consume,
}

// stdlib_xap_push_notd_wasm32_emcc.v — Web Push from an xap deployment
// (cx-platform-xap#21, xap.md §29): the four verbs a server needs to notify a
// user whose page is closed. The message layer (RFC 8291 encryption, RFC 8292
// VAPID, P-256 keys) is cxnet's webpush_notd_wasm32_emcc.v; the delivery is one
// RFC 8030 POST through the http-client transport, so the `net` grant and the
// proxy rules are http-client's own.

// xap_push_field reads a key or subscription field as octets: an attribute
// (bytes, or a base64url string as the Push API hands p256dh/auth), or a child
// element holding one value (a [?secret] consumed).
fn xap_push_field(el cx.Element, name string) ?[]u8 {
	for a in el.attrs {
		if a.name == name {
			if (a.data_type() or { '' }) == 'bytes' {
				return attr_octets(el, name)
			}
			return xap_push_b64(cx.scalar_value_str_public(a.value))
		}
	}
	for it in el.items {
		if it.is_element() && it.element().name == name && it.element().items.len > 0 {
			mut v := it.element().items[0]
			if inner := secret_consume(v) {
				v = inner
			}
			if v.is_scalar_node() {
				sv := v.scalar_node().value
				if v.scalar_node().data_type == .bytes_type {
					return scalar_octets(v, sv)
				}
				return xap_push_b64(cx.scalar_value_str_public(sv))
			}
		}
	}
	return none
}

fn xap_push_b64(s string) ?[]u8 {
	t := s.trim_space().trim_right('=').replace('+', '-').replace('/', '_')
	if t == '' {
		return none
	}
	for c in t {
		if !(c.is_alnum() || c == `-` || c == `_`) {
			return none
		}
	}
	return base64.url_decode(t)
}

fn xap_push_octets(n cx.Node) ?[]u8 {
	mut v := n
	if inner := secret_consume(v) {
		v = inner
	}
	if v.is_scalar_node() {
		return scalar_octets(v, v.scalar_node().value)
	}
	return none
}

// xap_push_subscription reads a PushSubscription: the Push API's JSON shape
// as a map ({endpoint: …, keys: {p256dh: …, auth: …}}), or a
// [push-subscription endpoint=… p256dh=… auth=…] element.
fn xap_push_subscription(n cx.Node) !(string, []u8, []u8) {
	mut endpoint := ''
	mut p256dh := []u8{}
	mut auth := []u8{}
	if n.is_element() && n.element().name == 'push-subscription' {
		el := n.element()
		endpoint = cx.scalar_value_str_public(el.attr_val('endpoint') or { cx.sv_of('') })
		p256dh = xap_push_field(el, 'p256dh') or { []u8{} }
		auth = xap_push_field(el, 'auth') or { []u8{} }
	} else if _ := map_get_node(n, 'endpoint') {
		endpoint = xap_map_get_str(n, 'endpoint')
		if keys := map_get_node(n, 'keys') {
			p256dh = xap_push_b64(xap_map_get_str(keys, 'p256dh')) or { []u8{} }
			auth = xap_push_b64(xap_map_get_str(keys, 'auth')) or { []u8{} }
		}
	} else {
		return error('a subscription is the Push API map {endpoint: …, keys: {p256dh: …, auth: …}} or a [push-subscription endpoint= p256dh= auth=] element')
	}
	if !endpoint.starts_with('https://') && !endpoint.starts_with('http://') {
		return error('the subscription endpoint is not an http(s) URL: `${endpoint}`')
	}
	if p256dh.len != 65 {
		return error('the subscription p256dh is the 65-byte P-256 point, base64url (got ${p256dh.len} bytes)')
	}
	if auth.len != 16 {
		return error('the subscription auth secret is 16 bytes, base64url (got ${auth.len} bytes)')
	}
	return endpoint, p256dh, auth
}

// xap_push_key reads an [ec-private-key crv=P-256 …] (d, and x/y when given).
fn xap_push_key(n cx.Node, what string) !cxnet.WebPushKey {
	mut v := n
	if inner := secret_consume(v) {
		v = inner
	}
	if !v.is_element() || v.element().name != 'ec-private-key' {
		return error('${what} is an [ec-private-key crv="P-256" …] element ([\$xap:push-keypair] makes one)')
	}
	el := v.element()
	crv := cx.scalar_value_str_public(el.attr_val('crv') or { cx.sv_of('P-256') })
	if crv != 'P-256' {
		return error('${what} is on P-256 (got crv=${crv})')
	}
	d := xap_push_field(el, 'd') or { return error('${what} lacks its private scalar d') }
	mut q := []u8{}
	if x := xap_push_field(el, 'x') {
		if y := xap_push_field(el, 'y') {
			if x.len == 32 && y.len == 32 {
				q << u8(4)
				q << x
				q << y
			}
		}
	}
	derived := cxnet.webpush_public_of(d) or { return error('${what}: ${err.msg()}') }
	if q.len == 65 && q != derived {
		return error('${what}: x/y are not the public point of d')
	}
	return cxnet.WebPushKey{
		d: d
		q: derived
	}
}

fn xap_push_key_node(k cxnet.WebPushKey) cx.Node {
	return mk_elem('ec-private-key', [mk_attr('crv', 'P-256'),
		mk_attr('application-server-key', base64.url_encode(k.q))], [
		mk_elem('x', [], [bytes_node(k.q[1..33])]),
		mk_elem('y', [], [bytes_node(k.q[33..65])]),
		mk_elem('d', [], [bytes_node(k.d)]),
	])
}

// [$xap:push-keypair] — a fresh P-256 key: the VAPID key a deployment keeps
// (its application-server-key attribute is the base64url value a page passes
// to pushManager.subscribe), and the shape every push verb reads.
fn xap_push_keypair(args []cx.Node) ?cx.Node {
	if d := cap_guard('random', 'xap-push-keypair') {
		return d
	}
	k := cxnet.webpush_keypair() or { return mk_err(xap_err_arg_invalid, 'E_XAP: push-keypair: ${err.msg()}') }
	return xap_push_key_node(k)
}

fn xap_push_payload(n cx.Node) ?[]u8 {
	if n.is_scalar_node() {
		return scalar_octets(n, n.scalar_node().value)
	}
	return none
}

// [$xap:push-encrypt $subscription $payload $opts] — RFC 8291's aes128gcm
// body for one subscription. opts: sender-key (an [ec-private-key]) and salt
// (16 bytes) pin the two values RFC 8291 makes fresh per message — for its
// test vector, never for a deployment; record-size (default 4096).
fn xap_push_encrypt(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-encrypt expects (subscription, payload, opts?)')
	}
	_, p256dh, auth := xap_push_subscription(args[0]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-encrypt: ${err.msg()}')
	}
	payload := xap_push_payload(args[1]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-encrypt: the payload is a string or bytes')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }
	if bad := xap_push_opts_closed(opts, ['sender-key', 'salt', 'record-size'], 'push-encrypt') {
		return bad
	}
	mut sender := cxnet.WebPushKey{}
	if kn := map_get_node(opts, 'sender-key') {
		sender = xap_push_key(kn, 'push-encrypt sender-key:') or {
			return mk_err(xap_err_arg_invalid, 'E_XAP: ${err.msg()}')
		}
	}
	mut salt := []u8{}
	if sn := map_get_node(opts, 'salt') {
		salt = xap_push_octets(sn) or { []u8{} }
		if salt.len != 16 {
			return mk_err(xap_err_arg_invalid, 'E_XAP: push-encrypt salt: is 16 bytes (got ${salt.len})')
		}
	}
	if sender.d.len == 0 || salt.len == 0 {
		if d := cap_guard('random', 'xap-push-encrypt') {
			return d
		}
	}
	rs := xap_push_int(opts, 'record-size', 4096)
	if rs < 18 || rs > 0xffffffff {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-encrypt record-size: ${rs} is outside 18..4294967295')
	}
	body := cxnet.webpush_encrypt(p256dh, auth, payload, sender, salt, u32(rs)) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-encrypt: ${err.msg()}')
	}
	return bytes_node(body)
}

fn xap_push_int(opts cx.Node, key string, dflt i64) i64 {
	if n := map_get_node(opts, key) {
		if n.is_scalar_node() {
			sv := n.scalar_node().value
			if sv.kind() == .int_kind {
				return sv.int_value()
			}
		}
		return -1
	}
	return dflt
}

fn xap_push_opts_closed(opts cx.Node, allowed []string, verb string) ?cx.Node {
	for k in xap_map_key_images(opts) {
		if k !in allowed {
			return mk_err('cx-err:CXER0100', 'E_XAP: ${verb} does not take option "${k}" — it takes {${allowed.join(', ')}}')
		}
	}
	return none
}

// xap_push_origin is RFC 8292 §2's audience: the push resource's origin.
fn xap_push_origin(endpoint string) string {
	scheme := endpoint.all_before('://')
	rest := endpoint.all_after('://')
	host := rest.all_before('/').all_before('?')
	return '${scheme}://${host}'
}

struct XapPushVapid {
	key     cxnet.WebPushKey
	subject string
	ttl     i64
}

// xap_push_vapid_prep reads the VAPID options (before any grant is asked,
// so a malformed call refuses as such even without the clock).
fn xap_push_vapid_prep(opts cx.Node, verb string) !XapPushVapid {
	kn := map_get_node(opts, 'vapid-key') or { return error('${verb} needs vapid-key: (an [ec-private-key], [\$xap:push-keypair])') }
	key := xap_push_key(kn, '${verb} vapid-key:')!
	subject := xap_map_get_str(opts, 'subject')
	if !subject.starts_with('mailto:') && !subject.starts_with('https:') {
		return error('${verb} needs subject: a mailto: or https: URI the push service can reach the sender at (RFC 8292 §2.1)')
	}
	ttl := xap_push_int(opts, 'expires', 43200)
	if ttl < 1 || ttl > 86400 {
		return error('${verb} expires: is 1..86400 seconds (RFC 8292 §2: at most 24 hours)')
	}
	return XapPushVapid{
		key:     key
		subject: subject
		ttl:     ttl
	}
}

// xap_push_vapid_sign signs for `endpoint`'s origin; it reads the clock for exp.
fn xap_push_vapid_sign(endpoint string, v XapPushVapid) !string {
	return cxnet.webpush_vapid(xap_push_origin(endpoint), v.subject, time.now().unix() + v.ttl, v.key)!
}

struct XapVapidTok {
	tok string
	exp i64
}

__global (
	xap_vapid_cache map[string]XapVapidTok
	xap_vapid_mu    = sync.new_mutex()
)

// xap_push_vapid_cached is the delivery path's Authorization (push-send,
// push-notify, the §29.2 consumer): one token per push-service origin,
// subject and key, signed once and reused while at least half its lifetime
// is left (RFC 8292 §2: a JWT may be reused for any request to the same
// origin before it expires). Every push used to sign its own — an ES256
// signature per delivery, a third of a fan-out's cost.
fn xap_push_vapid_cached(endpoint string, v XapPushVapid) !string {
	origin := xap_push_origin(endpoint)
	now := time.now().unix()
	k := '${origin}|${v.subject}|${v.ttl}|${base64.url_encode(v.key.q)}'
	xap_vapid_mu.lock()
	if t := xap_vapid_cache[k] {
		if now < t.exp - v.ttl / 2 {
			xap_vapid_mu.unlock()
			return t.tok
		}
	}
	xap_vapid_mu.unlock()
	exp := now + v.ttl
	tok := cxnet.webpush_vapid(origin, v.subject, exp, v.key)!
	xap_vapid_mu.lock()
	if xap_vapid_cache.len >= 4096 {
		xap_vapid_cache.clear()
	}
	xap_vapid_cache[k] = XapVapidTok{tok, exp}
	xap_vapid_mu.unlock()
	return tok
}

fn xap_push_err_msg(d cx.Node) string {
	if d.is_element() {
		return cx.scalar_value_str_public(d.element().attr_val('message') or { cx.sv_of('denied') })
	}
	return 'denied'
}

// [$xap:push-vapid $endpoint $opts] — RFC 8292's `Authorization: vapid t=…,
// k=…` value for one push resource. opts: vapid-key, subject, expires
// (seconds, default 43200, at most 86400).
fn xap_push_vapid(args []cx.Node) ?cx.Node {
	if args.len < 2 || !args[0].is_scalar_node() {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-vapid expects (endpoint, opts)')
	}
	endpoint := cx.scalar_value_str_public(args[0].scalar_node().value)
	if bad := xap_push_opts_closed(args[1], ['vapid-key', 'subject', 'expires'], 'push-vapid') {
		return bad
	}
	prep := xap_push_vapid_prep(args[1], 'push-vapid') or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: ${err.msg()}')
	}
	if d := cap_guard('clock', 'xap-push-vapid') {
		return d
	}
	v := xap_push_vapid_sign(endpoint, prep) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-vapid: ${err.msg()}')
	}
	return cx.mk_string(v)
}

// [$xap:push-send $subscription $payload $opts] — encrypt, sign and POST one
// push (RFC 8030 §5). opts: vapid-key, subject (both required), ttl (seconds
// the push service keeps it, default 86400), urgency (very-low, low, normal,
// high), topic (at most 32 base64url characters: a newer push replaces an
// undelivered one), expires (the VAPID JWT's lifetime). Answers a value, not
// a fault, for every push-service reply: [push-sent status= endpoint=
// location=], [push-expired status=404|410 endpoint=] — the subscription is
// gone, delete it — or [push-failed status= endpoint= reason= retry-after=]
// (a 429 or 5xx is retried by the caller; status=0 is a transport failure).
fn xap_push_send(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-send expects (subscription, payload, opts)')
	}
	endpoint, p256dh, auth := xap_push_subscription(args[0]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-send: ${err.msg()}')
	}
	payload := xap_push_payload(args[1]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-send: the payload is a string or bytes')
	}
	opts := args[2]
	if bad := xap_push_opts_closed(opts, ['vapid-key', 'subject', 'ttl', 'urgency', 'topic', 'expires'],
		'push-send') {
		return bad
	}
	prep := xap_push_vapid_prep(opts, 'push-send') or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: ${err.msg()}')
	}
	return xap_push_deliver(XapPushSub{endpoint, p256dh, auth}, payload, prep, opts) or {
		mk_err(xap_err_arg_invalid, 'E_XAP: push-send: ${err.msg()}')
	}
}

// xap_push_deliver encrypts, signs and POSTs one push to one subscription:
// the ttl/urgency/topic options are read first, then the clock and random
// grants, then the POST (whose `net` grant is checked by name before it
// resolves anything). A grant refusal comes back as the [err] node itself.
fn xap_push_deliver(s XapPushSub, payload []u8, prep XapPushVapid, opts cx.Node) !cx.Node {
	ttl := xap_push_int(opts, 'ttl', 86400)
	if ttl < 0 {
		return error('ttl: is a non-negative int of seconds')
	}
	urgency := xap_map_get_str(opts, 'urgency').trim_left(':')
	if urgency != '' && urgency !in ['very-low', 'low', 'normal', 'high'] {
		return error('urgency: is very-low, low, normal or high (RFC 8030 §5.3), got `${urgency}`')
	}
	topic := xap_map_get_str(opts, 'topic')
	if topic != '' && (topic.len > 32 || (xap_push_b64(topic) or { []u8{} }).len == 0) {
		return error('topic: is at most 32 base64url characters (RFC 8030 §5.4)')
	}
	if d := cap_guard('clock', 'xap-push-send') {
		return d
	}
	if d := cap_guard('random', 'xap-push-send') {
		return d
	}
	authz := xap_push_vapid_cached(s.endpoint, prep)!
	body := cxnet.webpush_encrypt(s.p256dh, s.auth, payload, cxnet.WebPushKey{}, []u8{}, 4096)!
	mut hdrs := [['TTL', ttl.str()], ['Content-Encoding', 'aes128gcm'],
		['Content-Type', 'application/octet-stream'], ['Authorization', authz]]
	if urgency != '' {
		hdrs << ['Urgency', urgency]
	}
	if topic != '' {
		hdrs << ['Topic', topic]
	}
	return xap_push_post(s.endpoint, hdrs, body)
}

fn xap_push_result(name string, endpoint string, status int, extra []cx.Attribute) cx.Node {
	mut attrs := [cx.Attribute{
		name:  'status'
		value: cx.sv_int(status)
	}, mk_attr('endpoint', endpoint)]
	attrs << extra
	return mk_elem(name, attrs, [])
}

// xap_push_post is the RFC 8030 §5 POST through http-client's transport (its
// `net` grant check, proxy rules and TLS verification), read into a result.
fn xap_push_post(endpoint string, hdrs [][]string, body []u8) cx.Node {
	$if cx_no_pack_http_client ? {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-send needs the http-client pack, which this build leaves out')
	} $else {
		// the `net` grant by name FIRST, as http-client's verbs check it: the
		// transport's §4.5 guard resolves the host before it matches the grant,
		// and a denied push must not even look its push service up
		_, host, port, _ := code.http_url_parts(endpoint)
		if d := cap_guard('net', '${host}:${port}') {
			return d
		}
		mut o := code.HttpReqOpts{}
		o.follow_redirects = false
		resp := code.http_do_single('POST', endpoint, hdrs, body, o)
		if !resp.is_element() || resp.element().name != 'response' {
			if resp.is_element() && resp.element().name == 'err' {
				code_s := cx.scalar_value_str_public(resp.element().attr_val('code') or { cx.sv_of('') })
				// a denied grant or a forbidden address (§4.5) is the deployment's,
				// not the push service's: it stays an error
				if code_s.ends_with('CXER0271') || code_s.ends_with('CXER0272') || code_s.ends_with('CXER4504') {
					return resp
				}
				return xap_push_result('push-failed', endpoint, 0, [mk_attr('reason', xap_push_err_msg(resp))])
			}
			return xap_push_result('push-failed', endpoint, 0, [mk_attr('reason', 'no response')])
		}
		rel := resp.element()
		status := cx.scalar_value_str_public(rel.attr_val('status') or { cx.sv_of('0') }).int()
		if status >= 200 && status < 300 {
			loc := xap_push_header(rel, 'location')
			return xap_push_result('push-sent', endpoint, status, if loc != '' { [mk_attr('location', loc)] } else { []cx.Attribute{} })
		}
		if status == 404 || status == 410 {
			return xap_push_result('push-expired', endpoint, status, [])
		}
		mut extra := [mk_attr('reason', code.http_body_octets(rel).bytestr().limit(200))]
		ra := xap_push_header(rel, 'retry-after')
		if ra != '' {
			extra << mk_attr('retry-after', ra)
		}
		return xap_push_result('push-failed', endpoint, status, extra)
	}
}

fn xap_push_header(rel cx.Element, name string) string {
	$if cx_no_pack_http_client ? {
		return ''
	} $else {
		for h in code.http_header_elems(rel) {
			hn := cx.scalar_value_str_public(h.attr_val('name') or { cx.sv_of('') })
			if hn.to_lower() == name {
				return cx.scalar_value_str_public(h.attr_val('value') or { cx.sv_of('') })
			}
		}
		return ''
	}
}
