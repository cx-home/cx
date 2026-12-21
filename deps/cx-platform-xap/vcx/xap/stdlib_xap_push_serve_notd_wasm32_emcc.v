@[has_globals]
module xap

import cx
import cxnet
import encoding.base64
import json
import store
import sync
import time
import fabric { fabric_stdlib_builtin }
import code {

	bus_str,
	el_attr_str,
	is_err_value,
	map_get_node,
	mk_attr,
	mk_elem,
	mk_err,
}

// stdlib_xap_push_serve_notd_wasm32_emcc.v — Web Push on the bridge
// (cx-platform-xap#21 slice 2, xap.md §29.1): `[$xap:serve … {push: {vapid-key:
// … subject: …}}]` serves the browser half — the service worker
// (/xap-push-sw.js), the subscription flow (/xap-push.js, GET /push/key,
// POST /push/subscribe, POST /push/unsubscribe) — and keeps each principal's
// subscriptions; [$xap:push-notify $rt $principal $payload] sends to all of
// them and forgets the ones the push service says are gone. A journal-bound
// runtime records every subscribe/unsubscribe on its stream's `.push`
// companion and replays it when it is served again, so a restart keeps them.

struct XapPushSub {
	endpoint string
	p256dh   []u8
	auth     []u8
}

struct XapPushReg {
mut:
	vapid XapPushVapid
	subs  map[string][]XapPushSub // principal -> its subscriptions
}

__global (
	xap_push_regs map[int]&XapPushReg
	xap_push_mu   = sync.new_mutex()
)

fn xap_push_reg_of(rt_id int) ?&XapPushReg {
	xap_push_mu.lock()
	defer {
		xap_push_mu.unlock()
	}
	if r := xap_push_regs[rt_id] {
		return r
	}
	return none
}

// xap_push_add / xap_push_drop change one principal's set (an endpoint is
// one subscription: a re-subscribe replaces its keys).
fn xap_push_add(mut r XapPushReg, principal string, s XapPushSub) {
	xap_push_mu.lock()
	defer {
		xap_push_mu.unlock()
	}
	for p, list in r.subs {
		r.subs[p] = list.filter(it.endpoint != s.endpoint)
	}
	mut l := r.subs[principal] or { []XapPushSub{} }
	l << s
	r.subs[principal] = l
}

fn xap_push_drop(mut r XapPushReg, endpoint string) bool {
	xap_push_mu.lock()
	defer {
		xap_push_mu.unlock()
	}
	mut found := false
	for p, list in r.subs {
		kept := list.filter(it.endpoint != endpoint)
		if kept.len != list.len {
			found = true
		}
		r.subs[p] = kept
	}
	return found
}

fn xap_push_list(r &XapPushReg, principal string) []XapPushSub {
	xap_push_mu.lock()
	defer {
		xap_push_mu.unlock()
	}
	return (r.subs[principal] or { []XapPushSub{} }).clone()
}

fn xap_push_stream(rt &XapRuntime) string {
	return rt.journal_stream + '.push'
}

// xap_push_journal records one change on the runtime's `.push` stream (a
// journal-bound runtime only; an unbound one keeps them in memory).
fn xap_push_journal(rt &XapRuntime, ev cx.Node, principal string) {
	if !rt.has_journal_bind {
		return
	}
	mut keys := []string{}
	mut vals := []cx.Node{}
	if !rt.journal_remote {
		keys << 'actor'
		vals << bus_str(if principal == '' { 'anonymous' } else { principal })
		keys << 'authority'
		vals << bus_str('xap:push')
	}
	fabric_stdlib_builtin('fabric-publish', [rt.journal_fab, bus_str(xap_push_stream(rt)),
		mk_elem('event', [], [ev]), xap_map_node(keys, vals)]) or {}
}

fn xap_push_sub_event(principal string, s XapPushSub) cx.Node {
	return mk_elem('push-subscribed', [mk_attr('principal', principal), mk_attr('endpoint', s.endpoint),
		mk_attr('p256dh', base64.url_encode(s.p256dh)), mk_attr('auth', base64.url_encode(s.auth))],
		[])
}

fn xap_push_find(n cx.Node, names []string) ?cx.Element {
	if n.is_element() {
		el := n.element()
		if el.name in names {
			return *el
		}
		for it in el.items {
			if f := xap_push_find(it, names) {
				return f
			}
		}
	}
	return none
}

// xap_push_replay folds the `.push` stream back into the registry.
fn xap_push_replay(rt &XapRuntime, mut r XapPushReg) {
	if !rt.has_journal_handle {
		return
	}
	entries := store.journal_stdlib_builtin('journal-since', [rt.journal_handle, store.jrn_int(1),
		store.jrn_str(xap_push_stream(rt))]) or { return }
	if is_err_value(entries) {
		return
	}
	for n in xap_gc_flatten(entries) {
		ev := xap_push_find(n, ['push-subscribed', 'push-unsubscribed']) or { continue }
		endpoint := el_attr_str(ev, 'endpoint')
		if ev.name == 'push-unsubscribed' {
			xap_push_drop(mut r, endpoint)
			continue
		}
		p256dh := xap_push_b64(el_attr_str(ev, 'p256dh')) or { continue }
		auth := xap_push_b64(el_attr_str(ev, 'auth')) or { continue }
		xap_push_add(mut r, el_attr_str(ev, 'principal'), XapPushSub{endpoint, p256dh, auth})
	}
}

// xap_serve_push_configure reads serve's `push:` option at boot: a malformed
// one refuses the serve before anything binds.
fn xap_serve_push_configure(mut rt XapRuntime, opts cx.Node) ?cx.Node {
	pn := map_get_node(opts, 'push') or { return none }
	if !pn.is_map_node() {
		return mk_err(xap_err_arg_invalid, 'E_XAP: serve push: expects {vapid-key: [ec-private-key …] subject: "mailto:…"}')
	}
	if bad := xap_push_opts_closed(pn, ['vapid-key', 'subject', 'expires', 'from'], 'serve push:') {
		return bad
	}
	if bad := xap_push_from_check(pn) {
		return bad
	}
	v := xap_push_vapid_prep(pn, 'serve push:') or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: ${err.msg()}')
	}
	mut r := &XapPushReg{
		vapid: v
	}
	xap_push_replay(rt, mut r)
	xap_push_mu.lock()
	xap_push_regs[rt.id] = r
	xap_push_mu.unlock()
	return none
}

struct XapPushSubKeysJson {
	p256dh string
	auth   string
}

struct XapPushSubJson {
	endpoint string
	keys     XapPushSubKeysJson
}

const xap_push_sw_js = "// cx-xap Web Push service worker (xap.md §29.1)
self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.title || 'cx-xap', { body: d.body || '', tag: d.tag, data: { url: d.url || '/' } }));
});
self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const u = (e.notification.data && e.notification.data.url) || '/';
  e.waitUntil(clients.matchAll({ type: 'window', includeUncontrolled: true }).then((ws) => {
    for (const w of ws) { if (new URL(w.url).pathname === u && 'focus' in w) return w.focus(); }
    return clients.openWindow(u);
  }));
});
"

const xap_push_client_js = "// cx-xap Web Push subscription flow (xap.md §29.1): call xapPush.subscribe() from a user gesture.
window.xapPush = {
  supported() { return 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window; },
  async subscribe() {
    if (!this.supported()) throw new Error('Web Push is not supported here');
    const reg = await navigator.serviceWorker.register('/xap-push-sw.js');
    const k = (await (await fetch('/push/key')).json()).applicationServerKey;
    const s = k.replace(/-/g, '+').replace(/_/g, '/');
    const key = Uint8Array.from(atob(s + '='.repeat((4 - s.length % 4) % 4)), (c) => c.charCodeAt(0));
    const sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: key });
    const r = await fetch('/push/subscribe', { method: 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(sub) });
    if (!r.ok) throw new Error('the server refused the subscription: ' + r.status);
    return sub;
  },
  async unsubscribe() {
    const reg = await navigator.serviceWorker.getRegistration('/xap-push-sw.js');
    const sub = reg && await reg.pushManager.getSubscription();
    if (!sub) return false;
    await fetch('/push/unsubscribe', { method: 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ endpoint: sub.endpoint }) });
    return sub.unsubscribe();
  },
};
"

fn xap_push_wire(status int, ctype string, body string) cxnet.WireResp {
	return cxnet.WireResp{
		status:  status
		headers: [cxnet.WireHeader{
			name:  'Content-Type'
			value: ctype
		}, cxnet.WireHeader{
			name:  'Cache-Control'
			value: 'no-cache'
		}]
		body:    body
	}
}

// xap_push_route answers the bridge's push routes (none when the runtime has
// no `push:` or the path is not one of them). `principal` is the request's
// admitted principal ('' when it proved no one); a runtime that attributes
// requests (auth: or session:) refuses an anonymous subscription, 401.
fn xap_push_route(rt_id int, method string, path string, body string, principal string, attributed bool) ?cxnet.WireResp {
	if path != '/xap-push-sw.js' && path != '/xap-push.js' && !path.starts_with('/push/') {
		return none
	}
	mut r := xap_push_reg_of(rt_id) or { return none }
	reg := xap_reg()
	rt := reg.runtimes[rt_id] or { return none }
	if method == 'GET' && path == '/xap-push-sw.js' {
		return xap_push_wire(200, 'text/javascript; charset=utf-8', xap_push_sw_js)
	}
	if method == 'GET' && path == '/xap-push.js' {
		return xap_push_wire(200, 'text/javascript; charset=utf-8', xap_push_client_js)
	}
	if method == 'GET' && path == '/push/key' {
		return xap_push_wire(200, 'application/json', '{"applicationServerKey":"${base64.url_encode(r.vapid.key.q)}"}')
	}
	if method == 'POST' && (path == '/push/subscribe' || path == '/push/unsubscribe') {
		if attributed && principal == '' {
			return xap_push_wire(401, 'text/plain; charset=utf-8', 'a push subscription needs a principal: sign in first\n')
		}
		who := if principal == '' { 'anonymous' } else { principal }
		j := json.decode(XapPushSubJson, body) or {
			return xap_push_wire(400, 'text/plain; charset=utf-8', 'the body is not a PushSubscription JSON object\n')
		}
		if !j.endpoint.starts_with('https://') && !j.endpoint.starts_with('http://') {
			return xap_push_wire(400, 'text/plain; charset=utf-8', 'the subscription endpoint is not an http(s) URL\n')
		}
		if path == '/push/unsubscribe' {
			if xap_push_drop(mut r, j.endpoint) {
				xap_push_journal(rt, mk_elem('push-unsubscribed', [mk_attr('principal', who),
					mk_attr('endpoint', j.endpoint)], []), who)
			}
			return xap_push_wire(200, 'text/plain; charset=utf-8', 'ok\n')
		}
		p256dh := xap_push_b64(j.keys.p256dh) or { []u8{} }
		auth := xap_push_b64(j.keys.auth) or { []u8{} }
		if p256dh.len != 65 || auth.len != 16 {
			return xap_push_wire(400, 'text/plain; charset=utf-8', 'keys.p256dh is a 65-byte P-256 point and keys.auth 16 bytes, base64url\n')
		}
		s := XapPushSub{j.endpoint, p256dh, auth}
		xap_push_add(mut r, who, s)
		xap_push_journal(rt, xap_push_sub_event(who, s), who)
		return xap_push_wire(201, 'text/plain; charset=utf-8', 'subscribed\n')
	}
	return xap_push_wire(405, 'text/plain; charset=utf-8', 'method not allowed\n')
}

// [$xap:push-notify $runtime $principals $payload $opts] — one push to every
// subscription the principal(s) hold on a runtime served with `push:`: a
// principal string, a sequence of them, or :all. The deliveries run on a
// bounded pool (opts concurrency, default 8, at most 256: the backpressure —
// no more than that many POSTs are in flight), each retried up to `retries`
// times (default 2, at most 10) when the push service answers 429 or 5xx or
// the transport fails, after its Retry-After (else 1 s, 2 s, 4 s …, at most
// 30 s); ttl, urgency, topic as push-send. A subscription answered 404/410 is
// forgotten (and journaled so). Answers [push-notified sent= expired= failed=
// retried=] holding the push-expired and push-failed results (a sent push is
// counted, not listed: the answer stays small at any fan-out).
fn xap_push_notify(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-notify expects (runtime, principals, payload, opts?)')
	}
	rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	mut r := xap_push_reg_of(rt.id) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-notify: the runtime is not served with push: (xap.md §29.1)')
	}
	mut who := []string{}
	mut all := false
	mut label := ''
	pa := args[1]
	if pa.is_scalar_node() && pa.scalar_node().data_type == .atom_type
		&& cx.scalar_value_str_public(pa.scalar_node().value).trim_left(':') == 'all' {
		all = true
		label = ':all'
	} else if pa.is_scalar_node() {
		label = cx.scalar_value_str_public(pa.scalar_node().value)
		who << label
	} else {
		for it in xap_gc_flatten(pa) {
			if it.is_scalar_node() {
				who << cx.scalar_value_str_public(it.scalar_node().value)
			}
		}
		if who.len == 0 {
			return mk_err(xap_err_arg_invalid, 'E_XAP: push-notify: the principals are a string, a sequence of strings, or :all')
		}
	}
	payload := xap_push_payload(args[2]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: push-notify: the payload is a string or bytes')
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_map([]cx.MapEntry{}) }
	if bad := xap_push_opts_closed(opts, ['ttl', 'urgency', 'topic', 'concurrency', 'retries'],
		'push-notify') {
		return bad
	}
	if bad := xap_push_pool_bounds(opts, 'push-notify') {
		return bad
	}
	return xap_push_notify_run(rt, mut r, who, all, label, payload, opts)
}

// xap_push_pool_bounds: concurrency 1..256, retries 0..10.
fn xap_push_pool_bounds(opts cx.Node, verb string) ?cx.Node {
	conc := xap_push_int(opts, 'concurrency', 8)
	if conc < 1 || conc > 256 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: ${verb} concurrency: is 1..256')
	}
	retries := xap_push_int(opts, 'retries', 2)
	if retries < 0 || retries > 10 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: ${verb} retries: is 0..10')
	}
	return none
}

// xap_push_notify_run is push-notify past its argument checks: the fan-out to
// every subscription `who` (or :all) holds, on the bounded pool. The §29.2
// consumer calls it once per stream entry.
fn xap_push_notify_run(rt &XapRuntime, mut r XapPushReg, who []string, all bool, label string, payload []u8, opts cx.Node) cx.Node {
	conc := xap_push_int(opts, 'concurrency', 8)
	retries := xap_push_int(opts, 'retries', 2)
	mut jobs := []XapPushJob{}
	xap_push_mu.lock()
	if all {
		for p, list in r.subs {
			for sub in list {
				jobs << XapPushJob{p, sub}
			}
		}
	} else {
		for p in who {
			for sub in r.subs[p] or { []XapPushSub{} } {
				jobs << XapPushJob{p, sub}
			}
		}
	}
	xap_push_mu.unlock()
	mut fan := &XapPushFan{
		jobs:    jobs
		results: []cx.Node{len: jobs.len}
		tries:   []int{len: jobs.len}
		payload: payload
		vapid:   r.vapid
		opts:    opts
		retries: int(retries)
	}
	fan.mu.init()
	n := if jobs.len < int(conc) { jobs.len } else { int(conc) }
	if n <= 1 {
		xap_push_fan_worker(mut fan, code.cap_thread_carry(), false)
	} else {
		mut ths := []thread{}
		for _ in 0 .. n {
			ths << spawn xap_push_fan_worker(mut fan, code.cap_thread_carry(), true)
		}
		ths.wait()
	}
	mut sent := 0
	mut expired := 0
	mut failed := 0
	mut retried := 0
	mut kept := []cx.Node{}
	for i, res in fan.results {
		if fan.tries[i] > 1 {
			retried++
		}
		if is_err_value(res) {
			return res
		}
		match res.element().name {
			'push-sent' {
				sent++
			}
			'push-expired' {
				expired++
				j := jobs[i]
				if xap_push_drop(mut r, j.sub.endpoint) {
					xap_push_journal(rt, mk_elem('push-unsubscribed', [mk_attr('principal', j.principal),
						mk_attr('endpoint', j.sub.endpoint), mk_attr('reason', 'expired')], []), j.principal)
				}
				kept << res
			}
			else {
				failed++
				kept << res
			}
		}
	}
	return mk_elem('push-notified', [mk_attr(if all || who.len == 1 { 'principal' } else { 'principals' },
		if all || who.len == 1 { label } else { who.join(' ') }), xap_push_int_attr('sent', sent),
		xap_push_int_attr('expired', expired), xap_push_int_attr('failed', failed),
		xap_push_int_attr('retried', retried)], kept)
}

struct XapPushJob {
	principal string
	sub       XapPushSub
}

@[heap]
struct XapPushFan {
mut:
	mu      sync.Mutex
	next    int
	jobs    []XapPushJob
	results []cx.Node
	tries   []int
	payload []u8
	vapid   XapPushVapid
	opts    cx.Node
	retries int
}

fn xap_push_int_attr(name string, v int) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_int(v)
	}
}

// xap_push_retryable: a 429, a 5xx, or a transport failure (status 0).
fn xap_push_retryable(res cx.Node) bool {
	if !res.is_element() || res.element().name != 'push-failed' {
		return false
	}
	st := el_attr_str(res.element(), 'status').int()
	return st == 0 || st == 429 || st >= 500
}

fn xap_push_fan_worker(mut f XapPushFan, carry code.CapCarry, spawned bool) {
	mut nd := false
	if spawned {
		nd = code.caps_thread_adopt(carry)
	}
	defer {
		if spawned {
			if nd {
				code.caps_thread_pop_net_denies([]string{})
			}
			code.caps_thread_unadopt()
		}
	}
	for {
		f.mu.lock()
		i := f.next
		f.next++
		f.mu.unlock()
		if i >= f.jobs.len {
			return
		}
		mut res := cx.mk_null()
		mut tries := 0
		for {
			tries++
			res = xap_push_deliver(f.jobs[i].sub, f.payload, f.vapid, f.opts) or {
				err_node_of(err)
			}
			if tries > f.retries || !xap_push_retryable(res) {
				break
			}
			ra := el_attr_str(res.element(), 'retry-after').int()
			mut wait := if ra > 0 { ra } else { 1 << (tries - 1) }
			if wait > 30 {
				wait = 30
			}
			time.sleep(wait * time.second)
		}
		f.mu.lock()
		f.results[i] = res
		f.tries[i] = tries
		f.mu.unlock()
	}
}

fn err_node_of(e IError) cx.Node {
	return mk_err(xap_err_arg_invalid, 'E_XAP: push-notify: ${e.msg()}')
}
