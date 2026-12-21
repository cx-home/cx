module xap

import cx
import json
import store
import time
import fabric { fab_sub_contract_receive, fabric_stdlib_builtin, fabric_stdlib_builtin_env }
import code {
	ClosureTable,
	Frame,
	frame_child_of_map,
	MatchEnv,
	ProgramState,
	Scope,
	bus_pattern_all,
	bus_str,
	el_attr_str,
	is_err_value,
	map_get_node,
	mk_attr,
	mk_elem,
	mk_err,
	seq_element_leaves,
}

// stdlib_xap_push_consume_notd_wasm32_emcc.v — the Web Push fan-out consumer
// (cx-platform-xap#21, xap.md §29.2): `[$xap:serve … {push: {… from: {fabric:
// … stream: "…" group: "…"}}}]` subscribes the bridge to a fabric stream in a
// consumer group, and every `[notify to=… …]` published there becomes one
// push-notify over the runtime's subscription set. The deliveries outlive the
// request that queued them: a producer publishes and returns, the consumer
// delivers, and the group's offset is acknowledged only once the batch's
// notifies have answered, so a crash between receive and delivery redelivers
// (at-least-once; `topic=` lets the push service replace a duplicate).

const xap_push_from_keys = ['fabric', 'stream', 'group', 'pattern', 'concurrency', 'retries']

struct XapPushConsumer {
mut:
	rt_id    int
	sub      cx.Node
	stream   string
	remote   bool
	pool     cx.Node // concurrency / retries, handed to every notify
	carry    code.CapCarry
	bindings map[string]cx.Node
	closures ClosureTable
	state    &ProgramState = unsafe { nil }
	scope    &Scope        = unsafe { nil }
}

// xap_push_from_check reads the shape of serve's `push: {from: …}` at boot: a
// malformed one refuses the serve before anything binds.
fn xap_push_from_check(pn cx.Node) ?cx.Node {
	fv := map_get_node(pn, 'from') or { return none }
	if !fv.is_map_node() {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: serve push: from: expects {fabric: … stream: "…" group: "…"} (xap.md §29.2)')
	}
	if bad := xap_push_opts_closed(fv, xap_push_from_keys, 'serve push: from:') {
		return bad
	}
	if _ := map_get_node(fv, 'fabric') {
	} else {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: serve push: from: needs fabric: (an xsp:// daemon, a journal url, or a [\$fabric:open] handle)')
	}
	for k in ['stream', 'group'] {
		if xap_map_get_str(fv, k) == '' {
			return mk_err(xap_err_arg_invalid, 'E_XAP: serve push: from: needs ${k}:')
		}
	}
	return xap_push_pool_bounds(fv, 'serve push: from:')
}

// xap_push_consumer_start opens the `from:` subscription and starts its
// consumer. The thread and the subscription are the runtime's, beside its
// §3.1.2 source pumps: its close joins the one and releases the other.
fn xap_push_consumer_start(rt_id int, tenant string, opts cx.Node, mut env MatchEnv) ?cx.Node {
	pn := map_get_node(opts, 'push') or { return none }
	fv := map_get_node(pn, 'from') or { return none }
	if _ := xap_push_reg_of(rt_id) {
	} else {
		return none
	}
	stream := xap_map_get_str(fv, 'stream')
	group := xap_map_get_str(fv, 'group')
	fnode := map_get_node(fv, 'fabric') or { return none }
	is_handle := fnode.is_element()
		&& (fnode.element().name == 'fabric' || fnode.element().name == 'fabric-remote')
	mut fab := fnode
	mut remote := is_handle && fnode.element().name == 'fabric-remote'
	if !is_handle {
		furl := xap_arg_name(fnode)
		if furl == '' {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: serve push: from: fabric: must be a url or a [\$fabric:open] handle')
		}
		if furl.starts_with('xsp://') || furl.starts_with('xsps://') {
			fab = fabric_stdlib_builtin('fabric-open', [bus_str(furl), fv]) or {
				return mk_err(xap_err_arg_invalid,
					'E_XAP: serve push: from: fabric-open unavailable')
			}
			remote = true
		} else {
			jrn := store.journal_stdlib_builtin('journal-open', [
				bus_str(furl),
				bus_str(tenant),
			]) or {
				return mk_err(xap_err_arg_invalid,
					'E_XAP: serve push: from: journal-open unavailable')
			}
			if is_err_value(jrn) {
				return mk_err(xap_err_arg_invalid,
					'E_XAP: serve push: from: ${xap_err_message(jrn)}')
			}
			fab = fabric_stdlib_builtin('fabric-open', [jrn]) or {
				return mk_err(xap_err_arg_invalid,
					'E_XAP: serve push: from: fabric-open unavailable')
			}
		}
		if is_err_value(fab) {
			return mk_err(xap_err_arg_invalid, 'E_XAP: serve push: from: ${xap_err_message(fab)}')
		}
	}
	pattern := map_get_node(fv, 'pattern') or { bus_pattern_all() }
	sub := fabric_stdlib_builtin_env('fabric-subscribe', [fab, bus_str(stream), pattern,
		xap_map_node(['group'], [bus_str(group)])], mut env) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: serve push: from: subscribe unavailable')
	}
	if is_err_value(sub) {
		return mk_err(xap_err_arg_invalid, 'E_XAP: serve push: from: ${xap_err_message(sub)}')
	}
	mut pk := []string{}
	mut pv := []cx.Node{}
	for k in ['concurrency', 'retries'] {
		if n := map_get_node(fv, k) {
			pk << k
			pv << n
		}
	}
	c := XapPushConsumer{
		rt_id:    rt_id
		sub:      sub
		stream:   stream
		remote:   remote
		pool:     xap_map_node(pk, pv)
		carry:    code.cap_thread_carry()
		bindings: env.bind_snapshot()
		closures: env.closures.clone()
		state:    unsafe { env.state }
		scope:    env.scope
	}
	xap_pump_lock.lock()
	mut owned := xap_pump_subs[rt_id] or { []XapPumpSub{} }
	owned << XapPumpSub{
		sub:      sub
		fab:      fab
		owns_fab: !is_handle
	}
	xap_pump_subs[rt_id] = owned
	mut running := xap_running_pumps[rt_id] or { []thread{} }
	running << spawn xap_push_consume_loop(c)
	xap_running_pumps[rt_id] = running
	xap_pump_lock.unlock()
	return none
}

struct XapPushEvent {
	who     []string
	all     bool
	label   string
	payload []u8
	opts    cx.Node
}

// xap_push_event reads one published `[notify to=… …]`: `to=` the principals
// (space-separated) or `:all`; the payload a `[payload …]` child's text, else
// the JSON `{title, body, tag, url}` of those attributes (the service worker's
// notification, §29.1); `ttl=`, `urgency=`, `topic=` as push-send's options.
fn xap_push_event(ev cx.Node, pool cx.Node) !XapPushEvent {
	if !ev.is_element() || ev.element().name != 'notify' {
		name := if ev.is_element() { ev.element().name } else { 'a scalar' }
		return error('not a [notify …] event (got ${name})')
	}
	el := ev.element()
	to := el_attr_str(el, 'to').trim_space()
	if to == '' {
		return error('[notify] needs to= (principals, space-separated, or :all)')
	}
	mut who := []string{}
	all := to == ':all'
	if !all {
		who = to.split(' ').filter(it != '')
	}
	mut payload := []u8{}
	mut has := false
	for it in el.items {
		if it.is_element() && it.element().name == 'payload' {
			for x in it.element().items {
				if t := code.vc_text_of(x) {
					payload = t.bytes()
					has = true
					break
				}
			}
		}
	}
	if !has {
		mut m := map[string]string{}
		for k in ['title', 'body', 'tag', 'url'] {
			v := el_attr_str(el, k)
			if v != '' {
				m[k] = v
			}
		}
		if m.len == 0 {
			return error('[notify] carries no title=, body=, tag=, url= or [payload …]')
		}
		payload = json.encode(m).bytes()
	}
	mut ok := []string{}
	mut ov := []cx.Node{}
	for k in ['concurrency', 'retries'] {
		if n := map_get_node(pool, k) {
			ok << k
			ov << n
		}
	}
	for k in ['ttl', 'urgency', 'topic'] {
		v := el_attr_str(el, k)
		if v == '' {
			continue
		}
		ok << k
		if k == 'ttl' && v.len > 0 && v.bytes().all(it >= `0` && it <= `9`) {
			ov << xap_int_node(v.i64())
		} else {
			ov << bus_str(v)
		}
	}
	return XapPushEvent{
		who:     who
		all:     all
		label:   if all { ':all' } else { who.join(' ') }
		payload: payload
		opts:    xap_map_node(ok, ov)
	}
}

// xap_push_consume_loop: batched receive → one notify per [notify] entry →
// cumulative ack AFTER the batch's notifies answered. A malformed entry, or
// a notify that refuses (an option out of range, the net grant), is skipped
// and acknowledged — a poison entry must not wedge the group — and recorded
// in the runtime's log as [push-skipped …]; a notify with failed pushes left
// after its retries is recorded as [push-undelivered …] holding its answer.
// Neither is ever silent.
fn xap_push_consume_loop(cc XapPushConsumer) {
	c := cc
	nd := code.caps_thread_adopt(c.carry)
	defer {
		if nd {
			code.caps_thread_pop_net_denies([]string{})
		}
		code.caps_thread_unadopt()
	}
	mut idle_ms := 100
	for {
		if !xap_runtime_live(c.rt_id) {
			return
		}
		mut env := MatchEnv{
			frame:           frame_child_of_map(c.bindings)
			closures:        c.closures
			closures_shared: true
			state:           unsafe { c.state }
			scope:           c.scope
		}
		batch := fab_sub_contract_receive(c.sub, 32, 1000, mut env)
		if batch.is_element() && is_err_value(batch) {
			eprintln('cx-xap: push consumer "${c.stream}" receive: ${xap_err_message(batch)}')
			time.sleep(1000 * time.millisecond)
			continue
		}
		entries := seq_element_leaves(batch)
		if entries.len == 0 {
			if !c.remote {
				time.sleep(idle_ms * time.millisecond)
				if idle_ms < 1000 {
					idle_ms *= 2
				}
			}
			continue
		}
		idle_ms = 100
		reg := xap_reg()
		mut rt := reg.runtimes[c.rt_id] or { return }
		if rt.closing {
			// received after the close began: not delivered, not acked — the
			// group redelivers it to the next serve
			return
		}
		mut r := xap_push_reg_of(c.rt_id) or { return }
		mut last := i64(-1)
		for en in entries {
			if !en.is_element() || en.element().name != 'entry' {
				continue
			}
			seq := xap_entry_seq(en.element())
			if seq > last {
				last = seq
			}
			mut ev := cx.mk_null()
			for it in en.element().items {
				if it.is_element() && it.element().name == 'event' && it.element().items.len > 0 {
					ev = it.element().items[0]
					break
				}
			}
			pe := xap_push_event(ev, c.pool) or {
				eprintln('cx-xap: push consumer "${c.stream}" seq ${seq} skipped and acked: ${err.msg()}')
				rt.log << mk_elem('push-skipped', [mk_attr('stream', c.stream),
					mk_attr('seq', seq.str()), mk_attr('reason', err.msg())], [])
				continue
			}
			mut ans := cx.mk_null()
			if bad := xap_push_opts_closed(pe.opts, ['ttl', 'urgency', 'topic', 'concurrency',
				'retries'], 'push-notify')
			{
				ans = bad
			} else {
				ans = xap_push_notify_run(rt, mut r, pe.who, pe.all, pe.label, pe.payload, pe.opts)
			}
			if is_err_value(ans) {
				eprintln('cx-xap: push consumer "${c.stream}" seq ${seq} skipped and acked: ${xap_err_message(ans)}')
				rt.log << mk_elem('push-skipped', [mk_attr('stream', c.stream),
					mk_attr('seq', seq.str()), mk_attr('reason', xap_err_message(ans))], [])
			} else if el_attr_str(ans.element(), 'failed') != '0' {
				eprintln('cx-xap: push consumer "${c.stream}" seq ${seq} undelivered: ${xap_push_failed_line(ans)}')
				rt.log << mk_elem('push-undelivered', [mk_attr('stream', c.stream),
					mk_attr('seq', seq.str())], [ans])
			}
		}
		if last >= 0 {
			fabric_stdlib_builtin('fabric-ack', [c.sub, xap_int_node(last)]) or {
				cx.mk_element(cx.Element{})
			}
		}
	}
}

// xap_push_failed_line names a notify's failed pushes for the consumer's stderr
// line (xap.md §29.2): each push-failed's status, reason and the push service's
// host — never the endpoint's path, which is the subscription's capability.
fn xap_push_failed_line(ans cx.Node) string {
	mut why := []string{}
	for it in ans.element().items {
		if !it.is_element() || it.element().name != 'push-failed' {
			continue
		}
		fe := it.element()
		ep := el_attr_str(fe, 'endpoint')
		host := ep.all_after('://').all_before('/')
		reason := el_attr_str(fe, 'reason')
		why << 'status=${el_attr_str(fe, 'status')}${if reason != '' { ' ' + reason } else { '' }} (${host})'
	}
	return '${el_attr_str(ans.element(), 'failed')} failed: ${why.join('; ')}'
}
