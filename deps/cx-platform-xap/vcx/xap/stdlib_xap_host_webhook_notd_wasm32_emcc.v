module xap

import cx
import cxnet
import code {
	Closure,
	el_attr_str,
	mk_attr,
	mk_elem,
	MatchEnv,
	invoke_closure,
	load_module,
	register_module_members,
}

// stdlib_xap_host_webhook_notd_wasm32_emcc.v — the deployment host MOUNTS a
// bound feature's `kind=webhook` gateway route (composition.md S-29: "the kit
// mounts a route on a service the deployment bound"; cx-private#1735 item 1;
// RULED: STREAM-1). The listener, its address and its TLS are the
// deployment's (connector.md §3.10.7); the feature owns the PATH; the binding
// may PREFIX it (`mount-prefix=`, §3.10.6) and never replace it.
//
// One push on a mounted route is: the kit's `door-delivery` reads the
// `[request]` into the `[delivery]` by the headers the gateway declares, the
// feature's OWN `apply` (§1.2) runs the act `[do '<f>/<verb>' DELIVERY]` —
// the verb the feature routes through this gateway (`via=`, `effect=act`),
// which the kit plans as `op=receive` — and the kit's `door-answer` writes
// the verdict back to the sender (connector.md §3.10.10). The route is
// authenticated by the GATEWAY's own verification (the MAC over the raw
// body, §3.10.1), never by the host's XSP-AUTH session: a vendor pushing a
// webhook holds no session, and the kit refuses an unverified push
// (CXER6328, 401) before the body is decoded.

struct XapHostHook {
	feature string
	gateway string
	verb    string // the qualified act verb, '<f>/<verb>'
	method  string
	gw      cx.Node // the declared [gateway] element
}

const xap_host_hook_driver = "[?lib 'cx-platform/connector' as=cxconnector]
[?def delivery scope=public pure [returns element] (\$g \$req) [\$cxconnector:door-delivery \$g \$req]]
[?def answer scope=public pure [returns element] (\$v) [\$cxconnector:door-answer \$v]]
"

// the host's own routes: a mounted webhook route beneath one of these, or
// equal to one, would shadow it or be shadowed by it.
const xap_host_owned_exact = ['/intent', '/grammar', '/features', '/surface', '/stream', '/attach']
const xap_host_owned_prefix = ['/surface/', '/.cx/']

fn xap_host_hook_route(prefix string, path string) string {
	p := prefix.trim_right('/')
	q := if path.starts_with('/') { path } else { '/${path}' }
	return '${p}${q}'
}

// xap_host_hook_collision names what a mounted route would collide with, or
// none: the host's own surface, an adapter route, a flow [on kind=webhook]
// row's path, or another mounted gateway's route.
fn xap_host_hook_collision(route string, h &XapHost, flow_paths map[string]bool, mounted map[string]XapHostHook) ?string {
	if route in xap_host_owned_exact {
		return 'the host\'s own route ${route}'
	}
	for p in xap_host_owned_prefix {
		if route.starts_with(p) {
			return 'the host\'s own routes beneath ${p}'
		}
	}
	for k, _ in h.routes {
		if k == route || (k.ends_with('/') && route.starts_with(k)) {
			return 'the adapter route ${k}'
		}
	}
	if route in flow_paths {
		return 'a flow [on kind=webhook] row\'s path'
	}
	if m := mounted[route] {
		return 'gateway ${m.feature}/${m.gateway}\'s mounted route'
	}
	return none
}

// xap_host_webhook_mount reads every `[connector feature=F]` row's F for its
// `kind=webhook` gateways and mounts each one's route on this host. Every
// refusal is listed (KIT4-3's shape) and none boots: a gateway whose feature
// routes no act verb through it, a feature whose package ships no `apply`,
// and a route that collides with one this host already answers.
fn xap_host_webhook_mount(mut h XapHost, xdoc cx.Element, specs []cx.Node, flow_paths map[string]bool, mut env MatchEnv) ?cx.Node {
	rtb := xap_gc_child(xdoc, 'runtime') or { return none }
	cb := xap_gc_child(rtb, 'connectors') or { return none }
	tenant := el_attr_str(h.ctx.element(), 'tenant')
	mut mounted := map[string]XapHostHook{}
	mut order := []string{}
	mut refusals := []cx.Node{}
	for row in xap_gc_children(cb, 'connector') {
		feature := el_attr_str(row, 'feature')
		mut spec := cx.Element{}
		mut found := false
		for sn in specs {
			if sn.is_element() && sn.element().name == 'feature' && el_attr_str(sn.element(), 'name') == feature {
				spec = *sn.element()
				found = true
			}
		}
		if !found {
			continue // the kit's own open refused this row by name already
		}
		for src in xap_gc_children(spec, 'source') {
			for g in xap_gc_children(src, 'gateway') {
				if el_attr_str(g, 'kind').trim_left(':') != 'webhook' {
					continue
				}
				gname := el_attr_str(g, 'name')
				mut prefix := ''
				for b in xap_gc_children(row, 'gateway') {
					if el_attr_str(b, 'name') == gname {
						prefix = el_attr_str(b, 'mount-prefix')
					}
				}
				route := xap_host_hook_route(prefix, el_attr_str(g, 'path'))
				mut verb := ''
				for vb in xap_gc_children(spec, 'verbs') {
					for v in xap_gc_children(vb, 'verb') {
						if verb == '' && el_attr_str(v, 'via') == gname
							&& el_attr_str(v, 'effect').trim_left(':') == 'act' {
							verb = '${feature}/${el_attr_str(v, 'name')}'
						}
					}
				}
				if verb == '' {
					refusals << xap_host_hook_refusal(feature, tenant, 'gateway ${feature}/${gname} is kind=webhook and the feature routes no act verb through it (via=${gname} effect=act) — a mounted route admits each push as one act, so there is nothing to admit it as')
					continue
				}
				if !xap_has_member('${feature}:apply', env) {
					refusals << xap_host_hook_refusal(feature, tenant, 'gateway ${feature}/${gname} is kind=webhook and package of feature ${feature} ships no apply — a mounted route hands each push to the feature\'s own apply (§1.2), which runs and lands it')
					continue
				}
				if why := xap_host_hook_collision(route, &h, flow_paths, mounted) {
					refusals << xap_host_hook_refusal(feature, tenant, 'gateway ${feature}/${gname} mounts ${route}, which collides with ${why} — a delivery must never be shadowed or shadow (composition.md S-29)')
					continue
				}
				method := el_attr_str(g, 'method').trim_left(':').to_upper()
				mounted[route] = XapHostHook{
					feature: feature
					gateway: gname
					verb:    verb
					method:  if method == '' { 'POST' } else { method }
					gw:      cx.mk_element(g)
				}
				order << route
			}
		}
	}
	if refusals.len > 0 {
		return xap_host_binding_refused(refusals)
	}
	if mounted.len == 0 {
		return none
	}
	prefix := 'xap-host-hooks-${h.rt_id}'
	mod := load_module(xap_host_hook_driver, 'xap-host-hooks:${h.rt_id}', mut env.state.module_table) or {
		return xap_flow_host_fault('the host\'s webhook driver failed to load: ${err.msg()}')
	}
	register_module_members(mod, prefix, none, mut env) or {
		return xap_flow_host_fault('the host\'s webhook driver failed to register: ${err.msg()}')
	}
	h.hooks = mounted.clone()
	h.hook_prefix = prefix
	for r in order {
		m := mounted[r] or { continue }
		eprintln('cx-xap host: webhook ${m.feature}/${m.gateway} mounted at ${m.method} ${r} for ${tenant} — each push admitted as ${m.verb}')
	}
	return none
}

fn xap_host_hook_refusal(feature string, tenant string, msg string) cx.Node {
	return mk_elem('refusal', [mk_attr('feature', feature), mk_attr('tenant', tenant),
		mk_attr('code', xap_err_arg_invalid), mk_attr('message', 'E_XAP_HOST_BINDING_INVALID: ${msg} (distribution spec §6.3.1; connector.md §3.10.6, §3.10.10; cx-private#1735)')],
		[])
}

// xap_host_hook_serve answers one request on a mounted route.
fn xap_host_hook_serve(mut h XapHost, hook XapHostHook, method string, path string, body string, query_nodes []cx.Node, wire_hdrs []cxnet.WireHeader, mut env MatchEnv) cxnet.WireResp {
	if method != hook.method {
		return cxnet.mk_wire(405, [cx.Attribute{
			name:  'Allow'
			value: cx.sv_of(hook.method)
		}], 'method ${method} not allowed: ${path} is a mounted ${hook.method} webhook route\n')
	}
	dcl := xap_member('${h.hook_prefix}:delivery', env) or {
		return cxnet.mk_wire(500, [], 'the host\'s webhook driver is not loaded\n')
	}
	acl := xap_member('${h.hook_prefix}:answer', env) or {
		return cxnet.mk_wire(500, [], 'the host\'s webhook driver is not loaded\n')
	}
	apply := xap_member('${hook.feature}:apply', env) or {
		return cxnet.mk_wire(500, [], 'the feature ${hook.feature} has no apply\n')
	}
	req := build_host_request(method, path, body, query_nodes, wire_hdrs)
	delivery := invoke_closure(dcl, [hook.gw, cx.mk_element(req)], mut env) or {
		return cxnet.mk_wire(500, [], 'the door could not read the push: ${err.msg()}\n')
	}
	if xd_is_err(delivery) {
		return xap_host_hook_answer(acl, xap_host_hook_refused_parts(delivery), mut env)
	}
	act := mk_elem('do', [], [xap_str(hook.verb), delivery])
	// CK-10 (cx-private#747): the ingest's apply runs under this feature's
	// network reach only.
	reach_prev := xap_host_reach_push(h.feat_net_denies, hook.feature)
	out := invoke_closure(apply, [xap_str(hook.verb), act, h.ctx], mut env) or {
		xap_host_reach_pop(reach_prev)
		return cxnet.mk_wire(500, [], 'the feature\'s apply failed: ${err.msg()}\n')
	}
	xap_host_reach_pop(reach_prev)
	if xd_is_err(out) {
		return xap_host_hook_answer(acl, xap_host_hook_refused_parts(out), mut env)
	}
	mut parts := []cx.MapEntry{}
	if out.is_element() {
		parts << cx.mk_entry('delivery', xap_str(el_attr_str(out.element(), 'delivery')))
		parts << cx.mk_entry('duplicate', xap_str(el_attr_str(out.element(), 'duplicate')))
	}
	return xap_host_hook_answer(acl, cx.mk_map(parts), mut env)
}

// the refusal's parts as door-answer reads them: the err itself is never
// handed to a call (code.md §9.2).
fn xap_host_hook_refused_parts(e cx.Node) cx.Node {
	ee := e.element()
	mut parts := [cx.mk_entry('code', xap_str(el_attr_str(ee, 'code')))]
	ra := el_attr_str(ee, 'retry-after')
	if ra != '' {
		parts << cx.mk_entry('retry-after', xap_str(ra))
	}
	st := el_attr_str(ee, 'status')
	if st != '' {
		parts << cx.mk_entry('status', xap_str(st))
	}
	return cx.mk_map(parts)
}

fn xap_host_hook_answer(acl Closure, parts cx.Node, mut env MatchEnv) cxnet.WireResp {
	resp := invoke_closure(acl, [parts], mut env) or {
		return cxnet.mk_wire(500, [], 'the door could not answer: ${err.msg()}\n')
	}
	if xd_is_err(resp) {
		return cxnet.mk_wire(500, [], 'the door could not answer: ${xd_err_message(resp)}\n')
	}
	return cxnet.cx_response_to_wire(resp, [])
}
