module xap

import cx
import encoding.base64
import os
import cxnet
import xsp {
	xsp_auth_stdlib_builtin,
}
import code {
	AuthzDelegation,
	MatchEnv,
	arg_bytes,
	authz_grants_rlock,
	authz_grants_runlock,
	authz_scalar_text,
	is_err_value,
	value_tier1_address,
	bytes_node,
	xsp_stdlib_builtin,
	authz_register,
	authz_store_element,
	el_attr_str,
	invoke_closure,
	load_module,
	mk_attr,
	mk_closure_sentinel,
	mk_elem,
	mk_err,
	register_module_members,
	render_canonical,
}

// stdlib_xap_host_flow_notd_wasm32_emcc.v — the deployment host EMBEDS the
// flow runner (RULED: XAP-1a, XAP-1b, WF-28b, WF-29; distribution spec §6.3.1;
// flow.md §4.9, §4.23, §4.24, §11; composition.md S-41).
//
// THE ROWS. A deployment document may carry the rows a `[runner]` document
// carries — `[on …]`, `[courier …]`, `[docs …]` — as direct children of its
// root, spelled exactly as `cx flow serve` reads them, so a binding moves
// between the two faces with no edit. The host serves `kind=schedule`,
// `kind=intent` and `kind=webhook`; `fold` refuses naming its landing (WF-36)
// and `file` naming the reason. The rows are validated BESIDE step 2's run
// assembly — before any pump consumes and before any socket binds — and every
// refusal is CXER4965, the binding row's own caller-fault code on both faces
// (flow.md §8, WF-33).
//
// THE COURIER (XAP-1b). At boot the host arms
// `[$sched:every D courier-tick {mode: :fixed-delay}]` on the fiber that ran
// `rearm` — the boot fiber — and the host's blocking park is that fiber's
// sched safepoint (1358-a), so the courier, the runs' re-armed `deadline=`
// timers and the `schedule` occurrences share ONE lineage. Each turn:
//
//   1. drains the deliveries the reactor threads POSTED to the boot fiber's
//      `[?channel]` — webhook deliveries and acts at the reserved path — and
//      performs each (a `start`, or the correlated / operator act);
//   2. ticks every `schedule` and `intent` binding, re-issuing each `start`
//      with the nonce its own event derives (WF-31: a terminal run answers
//      `[deduped …]`, a live one resumes);
//   3. advances exactly the runs `rearm`'s pending `[sched-intent …]` fold
//      names (WF-32) — never through `fleet`.
//
// A reactor thread never runs the law: it posts and answers `202`, so the
// host is serial with its courier as `cx flow serve` is (1411-a), and a
// delivery is answered at enqueue, not after advancing — a reply that differs
// from serve's; the transitions do not (the §11 gate).
//
// THE ONE LAW. The runner the host embeds is flow's own verbs — `start`,
// `advance`, `rearm`, `status` and the operator acts — over the deployment's
// journal (`$host/journal`, the same chain the runtime commits to); acts
// resolve through ρ over the composed grammar to the CK-3 projected command
// defs (X1), which are the defs `cx flow serve` loads for the same package;
// every step is admitted against the RUN's recorded basis (1265-WF-40b) at
// the one seam, `flow-perform`, which this host hands its runtime's authority
// store (X2) and the deployment context as the projected verbs' store slot.
//
// THE DRIVER. What is the same whatever the rows say is ONE CX module,
// `xap_flow_driver_helpers` below, loaded once per hosted runtime; the rows
// are handed to it as DATA (a `[bindings …]` element), never generated as
// code. The one generated token is the courier's cadence literal.

const xap_flow_act_path = '/.cx/flow/act'

// §4.24's CLOSED set; the host serves three of them (XAP-1a).
const xap_flow_kinds = ['schedule', 'intent', 'fold', 'webhook', 'file']

// The host's standard surface (§6.3) — a webhook row may claim none of it.
const xap_flow_surface = ['/grammar', '/features', '/surface', '/stream', '/intent']

// The 1ms floor, as under `cx flow serve`: an occurrence instant is bucketed
// in MILLISECONDS (an epoch instant in ns is past f64's exact range).
const xap_flow_min_tick_ns = i64(1_000_000)

struct XapFlowBinding {
	kind     string
	start    string
	binder   string
	authority string // the run's recorded basis: `authority=cap:…` when the row names one, else the binder (RULED: SEED-1)
	path     string
	intent   string
	act      string // intent — `act=`, the qualified intent name the row selects (RULED: AA-2); '' selects every entry
	every_ms i64
	at_ms    i64
}

// XapHostFlow is the runner a deployment embeds: its validated rows, the
// verified documents, and — once booted — the delivery channel.
struct XapHostFlow {
mut:
	bindings  []XapFlowBinding
	courier_ms i64
	docs_dir  string
	bound     []string // the verified bytes of each distinct start= document
	rest      []string // every other [flow …] document [docs] holds (§4.20)
	paths     map[string]bool
	prefix    string // the driver module's registration prefix
	channel   cx.Node
	report    cx.Node
	trust     []string // the did:web domains [runtime [trust-domains …]] names (RULED: XCO-4)
	seed_principal string   // `[authz principal=…]` — the root the runtime store is seeded with (RULED: HOST-4, SEED-1)
	seed_caps      []string // `[authz capabilities=…]` — the capabilities seeded beside the root grant (RULED: SEED-1)
	// cx-platform-secrets#2 — `[snapshots every=N key='handle:…']`: the
	// embedded runner's anchoring policy and its signing key's HANDLE, resolved
	// through the deployment's keystore at each anchor (flow.md §4.23).
	snap_every int
	snap_key   string
	// RULED: AA-4, AA-5, AA-9 — the automations plane (ux.md P0-130) and the
	// tenant's automation stream (distribution spec §6.3.1).
	embedded   bool                // the document carries runner rows ([on …], [courier …] or [docs …])
	auto       []XapFlowBinding    // the [on …] rows the automation stream's fold binds, beside `bindings`
	skeletons  []cx.Node           // every [skeleton …] document [docs] holds (composition.md §3.10)
	claims_map cx.Node             // the document's [claims-map …] (ux.md §6.5), the plane's claim
	roles      []string            // the roles ladder as `role:<name>` — the plane's role pick-list
	roster     map[string]string   // [host-auth principals]: DID → role — the principal pick-list and each session's claims
	rows       cx.Node             // the executing environment's resolver rows, for the plane's validate
}

fn xap_flow_refusal(msg string) cx.Node {
	return mk_err('cx-err:CXER4965', 'E_COORD_ARG_INVALID: ${msg}')
}

// xap_flow_host_fault answers the host's ONE code for an INTERNAL boot
// fault — the runtime vanishing, a bound journal row with no handle, the
// runner driver failing to load, register or boot, or the driver's boot
// answer carrying no `[flow-host …]` element (RULED: HOST-2, its Letter 33
// note, xap.md §8: `CXER4907 E_XAP_FLOW_HOST_FAULT`). Kept apart from
// `xap_flow_refusal`'s `CXER4965`, which stays the caller-fault code for a
// binding-row or delivery-shape refusal — these facts are about the
// MECHANISM under a document that already validated, never about what the
// document said.
fn xap_flow_host_fault(msg string) cx.Node {
	return mk_err('cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: ${msg}')
}

// xap_flow_duration_ns reads a `::duration` literal the way the surface
// spells one (`30s`, `1d`, `500ms`) — `cx flow serve`'s reader, verbatim.
fn xap_flow_duration_ns(s string) ?i64 {
	if s == '' {
		return none
	}
	suffixes := ['ns', 'us', 'ms', 'd', 'h', 'm', 's']
	scales := [i64(1), i64(1_000), i64(1_000_000), i64(86_400_000_000_000),
		i64(3_600_000_000_000), i64(60_000_000_000), i64(1_000_000_000)]
	for i, suffix in suffixes {
		if !s.ends_with(suffix) {
			continue
		}
		head := s[..s.len - suffix.len]
		if head == '' {
			return none
		}
		for c in head {
			if c < `0` || c > `9` {
				return none
			}
		}
		return head.i64() * scales[i]
	}
	return none
}

// xap_flow_clock_ns reads an `at="HH:MM"` phase inside the period.
fn xap_flow_clock_ns(s string) ?i64 {
	parts := s.split(':')
	if parts.len != 2 {
		return none
	}
	for p in parts {
		if p.len != 2 {
			return none
		}
		for c in p {
			if c < `0` || c > `9` {
				return none
			}
		}
	}
	h := parts[0].i64()
	m := parts[1].i64()
	if h > 23 || m > 59 {
		return none
	}
	return (h * 3600 + m * 60) * 1_000_000_000
}

// xap_flow_act_name_ok is the `act=` spelling (flow.md §4.24, RULED: AA-2): a
// qualified intent name `ns/verb`, each side a lower-case name — the rule
// `fill` holds an `act` slot's answer to (composition.md §3.10), and
// `cx flow serve`'s reader, verbatim.
fn xap_flow_act_name_ok(s string) bool {
	parts := s.split('/')
	if parts.len != 2 {
		return false
	}
	for p in parts {
		if p == '' || p[0] < `a` || p[0] > `z` {
			return false
		}
		for c in p {
			if !((c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-` || c == `_`) {
				return false
			}
		}
	}
	return true
}

// xap_flow_root_rows answers the deployment document's direct children of
// one name.
fn xap_flow_root_rows(xdoc cx.Element, name string) []cx.Element {
	mut out := []cx.Element{}
	for it in xdoc.items {
		if it.is_element() && it.element().name == name {
			out << *it.element()
		}
	}
	return out
}

// xap_flow_gateway_paths answers every route a pinned feature DECLARES for a
// gateway (`[gateway … path=]`, connector.md §3.10.1) — the routes a
// deployment mounts, which a webhook binding may not claim.
fn xap_flow_gateway_paths(specs []cx.Node) map[string]string {
	mut out := map[string]string{}
	for s in specs {
		if !s.is_element() {
			continue
		}
		fname := el_attr_str(s.element(), 'name')
		xap_flow_walk_gateways(s.element(), fname, mut out)
	}
	return out
}

fn xap_flow_walk_gateways(e cx.Element, fname string, mut out map[string]string) {
	if e.name == 'gateway' {
		p := el_attr_str(e, 'path')
		if p != '' {
			out[p] = fname
		}
	}
	for it in e.items {
		if it.is_element() {
			xap_flow_walk_gateways(it.element(), fname, mut out)
		}
	}
}

// xap_flow_row validates one `[on …]` row: the kind against the CLOSED five
// first, then that kind's required attributes (WF-35), then — for a webhook —
// the path against everything else this host answers.
fn xap_flow_row(e cx.Element, surface_paths []string, routes map[string]cx.Node, gateways map[string]string) !XapFlowBinding {
	kind := el_attr_str(e, 'kind')
	if kind == '' {
		return error('an [on …] row in the deployment document carries no kind=; a binding row is all-attribute and its kind is one of ${xap_flow_kinds.join(', ')} (flow.md §4.24)')
	}
	if kind !in xap_flow_kinds {
		return error('an [on …] row in the deployment document names kind=`${kind}`; the kinds are CLOSED: ${xap_flow_kinds.join(', ')} (flow.md §4.24). A queue delivery is `intent` over a fabric subscription, never a sixth kind')
	}
	if kind == 'fold' {
		return error('an [on kind=fold …] row: the deployment host serves schedule, intent and webhook (RULED: XAP-1a). A fold binding is a NAMED LANDING on both runners (flow.md §4.24, RULED: 789-WF-36) — `live:observe` needs a quoted planar comprehension and a bind map of open source handles, and there is no open-by-name; a row that parsed and never fired would be the partial surface')
	}
	if kind == 'file' {
		return error('an [on kind=file …] row: the deployment host serves schedule, intent and webhook (RULED: XAP-1a), and `file` is REFUSED on the deployment face — a deployment has no filesystem to watch; a hosted flow that must react to a file is fed by a runner or an adapter that does (flow.md §4.24, RULED: WF-29)')
	}
	start := el_attr_str(e, 'start')
	if start == '' {
		return error('an [on kind=${kind} …] row carries no start=; start= is the flow\'s Tier-1 address (flow.md §4.24)')
	}
	binder := el_attr_str(e, 'as')
	if binder == '' {
		return error('an [on kind=${kind} …] row carries no as=; as= is the BINDER, whose own act the start is admitted as (flow.md §4.9, X2)')
	}
	// RULED: SEED-1 — a row may name the run's recorded basis as the `cap:`
	// address of a delegation (`authority=cap:…`, flow.md §4.24), which the
	// flow PEP then decides a `[requires]` step against; absent, the basis is
	// the `as=` binder, as before. `cap:` is the ONE spelling of a trust input
	// (core/commands_effects.md §6), so anything else refuses here, at boot.
	mut authority := el_attr_str(e, 'authority')
	if authority == '' {
		authority = binder
	} else if !authority.starts_with('cap:') {
		return error('an [on kind=${kind} …] row carries authority=`${authority}`; authority= names the run\'s recorded basis by the `cap:` address of a delegation — `authority=cap:…` (flow.md §4.24, RULED: SEED-1) — and is left off when the binder\'s own basis is meant')
	}
	mut every_ms := i64(0)
	mut at_ms := i64(0)
	mut path := ''
	mut intent := ''
	mut act := ''
	match kind {
		'schedule' {
			if el_attr_str(e, 'cron') != '' {
				return error('kind `schedule` carries cron=, the calendar form this host does not serve yet — `cx flow serve` does; a deployment spells the cadence every=/at= (flow.md §4.24, cx-platform-flow#19)')
			}
			every := el_attr_str(e, 'every')
			if every == '' {
				return error('kind `schedule` requires every= (flow.md §4.24)')
			}
			ens := xap_flow_duration_ns(every) or {
				return error('kind `schedule` carries every=`${every}`, which is not a duration (30s, 5m, 1d)')
			}
			if ens < xap_flow_min_tick_ns {
				return error('kind `schedule` carries every=`${every}`; the floor is 1ms, because an occurrence instant is bucketed in MILLISECONDS')
			}
			at := el_attr_str(e, 'at')
			mut ans := i64(0)
			if at != '' {
				ans = xap_flow_clock_ns(at) or {
					return error('kind `schedule` carries at=`${at}`, which is not an HH:MM time of day')
				}
				if ans >= ens {
					return error('kind `schedule` carries at=`${at}` with every=`${every}` — the phase must fall INSIDE the period, and this one does not')
				}
			}
			every_ms = ens / 1_000_000
			at_ms = ans / 1_000_000
		}
		'intent' {
			intent = el_attr_str(e, 'intent')
			if intent == '' {
				return error('kind `intent` requires intent= (flow.md §4.24) — a stream of the deployment\'s journal')
			}
			// RULED: AA-2 — `act=` SELECTS which committed acts start a run (the
			// entry's qualified intent name, the do-form's string, KIT-2); a value
			// that is no `ns/verb` would select nothing, so it refuses at boot, as
			// under `cx flow serve`.
			act = el_attr_str(e, 'act')
			if e.has_attr('act') && !xap_flow_act_name_ok(act) {
				return error('kind `intent` carries act=`${act}`; act= is the qualified intent name a committed entry carries — `act=\'ns/verb\'` (flow.md §4.24, RULED: AA-2) — and a selection naming no act would start nothing')
			}
		}
		'webhook' {
			path = el_attr_str(e, 'path')
			if path == '' {
				return error('kind `webhook` requires path= (flow.md §4.24)')
			}
			if !path.starts_with('/') {
				return error('kind `webhook` carries path=`${path}`; an ingress path begins with `/`')
			}
			if path == xap_flow_act_path {
				return error('an [on kind=webhook …] row claims `${xap_flow_act_path}`, the RESERVED act path: it carries correlated acts and operator acts on a run, which is what lets a :principal or :peer step complete against the host (flow.md §4.23, §8)')
			}
			if path in surface_paths || path.starts_with('/surface/') {
				return error('an [on kind=webhook …] row claims path=`${path}`, which collides with the standard surface this host serves (distribution spec §6.3: ${surface_paths.join(', ')}, /surface/<feature>)')
			}
			for k, _ in routes {
				if path == k || (k.ends_with('/') && path.starts_with(k)) {
					return error('an [on kind=webhook …] row claims path=`${path}`, which collides with an OPTS route `${k}` the host\'s adapters register (distribution spec §6.3.1)')
				}
			}
			if f := gateways[path] {
				return error('an [on kind=webhook …] row claims path=`${path}`, which collides with a mounted gateway route — the feature `${f}` declares that route for its [gateway] (connector.md §3.10.1; distribution spec §6.3.1)')
			}
		}
		else {}
	}
	return XapFlowBinding{
		kind:      kind
		start:     start
		binder:    binder
		authority: authority
		path:     path
		intent:   intent
		act:      act
		every_ms: every_ms
		at_ms:    at_ms
	}
}

// xap_flow_docs_dir reads the `[docs url=…]` row as the directory it names:
// `file://` today, exactly as under `cx flow serve`.
fn xap_flow_docs_dir(url string) !string {
	if !url.starts_with('file://') {
		return error('[docs url=`${url}`] — the host reads a `file://` document source today, as `cx flow serve` does; a store:// or remote source is the connector kit\'s landing (#728)')
	}
	p := url['file://'.len..]
	if p == '' {
		return error('[docs url=…] names no path')
	}
	return p
}

// xap_flow_fetch_doc answers the verbatim bytes of the document `start=`
// addresses, HASHED on both lookup paths (RULED: WF-30) — `cx flow serve`'s
// reader, verbatim: the address-named file first, else a scan of the
// directory for the file whose own content address matches.
fn xap_flow_fetch_doc(dir string, addr string) !string {
	named := os.join_path(dir, addr + '.cx')
	if os.exists(named) {
		src := os.read_file(named) or {
			return error('[docs …] holds `${named}` for start=`${addr}` but it could not be read: ${err}')
		}
		got := cx.cx_text_hash(src) or {
			return error('[docs …] holds `${named}` for start=`${addr}` but it does not parse as CX: ${err.msg()}')
		}
		if got != addr {
			return error('[docs …] holds `${named}` for start=`${addr}`, but those bytes hash to `${got}` — a Tier-1 address is VERIFIED against the bytes it fetches, never trusted because a file was named for it (RULED: 789-WF-30)')
		}
		return src
	}
	if !os.is_dir(dir) {
		return error('[docs url=…] names `${dir}`, which is not a directory')
	}
	mut seen := []string{}
	entries := os.ls(dir) or { return error('[docs url=…] names `${dir}`, which could not be read: ${err}') }
	for name in entries {
		if !name.ends_with('.cx') {
			continue
		}
		p := os.join_path(dir, name)
		if !os.is_file(p) {
			continue
		}
		src := os.read_file(p) or { continue }
		got := cx.cx_text_hash(src) or { continue }
		if got == addr {
			return src
		}
		seen << '${name} → ${got}'
	}
	held := if seen.len == 0 { 'no .cx document' } else { seen.join('; ') }
	return error('no document in [docs url=…] (`${dir}`) has the address start=`${addr}`; the directory holds ${held}. A start= is a Tier-1 address and this is where its bytes are fetched and verified against it (RULED: 789-WF-30)')
}

// xap_flow_docs_rest answers every OTHER document the `[docs …]` store holds —
// each `[flow …]` and `[business-calendar …]`, in file-name order: the documents
// a `flow=` step may reference (flow.md §4.20) and the calendars a `calendar=`
// may name (§4.22), as under `cx flow serve`.
fn xap_flow_docs_rest(dir string, have []string) []string {
	if !os.is_dir(dir) {
		return []string{}
	}
	mut names := os.ls(dir) or { return []string{} }
	names.sort()
	mut out := []string{}
	for name in names {
		if !name.ends_with('.cx') {
			continue
		}
		p := os.join_path(dir, name)
		if !os.is_file(p) {
			continue
		}
		src := os.read_file(p) or { continue }
		addr := cx.cx_text_hash(src) or { continue }
		if addr in have {
			continue
		}
		doc := cx.parse(src) or { continue }
		for n in doc.elements {
			if n.is_element() {
				if n.element().name in ['flow', 'business-calendar'] {
					out << src
				}
				break
			}
		}
	}
	return out
}

// xap_flow_rows reads and VALIDATES the deployment document's flow rows —
// beside step 2's run assembly, before any pump consumes (§6.3.1). An empty
// answer (no `[on …]`, `[courier …]` or `[docs …]` row) embeds no runner.
fn xap_flow_rows(xdoc cx.Element, specs []cx.Node, routes map[string]cx.Node, has_auth bool) !XapHostFlow {
	ons := xap_flow_root_rows(xdoc, 'on')
	couriers := xap_flow_root_rows(xdoc, 'courier')
	docs := xap_flow_root_rows(xdoc, 'docs')
	authzs := xap_flow_root_rows(xdoc, 'authz')
	if ons.len == 0 && couriers.len == 0 && docs.len == 0 {
		if authzs.len > 0 {
			return error('the deployment document carries an [authz principal=…] row and no [on …] row — the row seeds the embedded runner\'s authority store, and a host embeds no runner without a binding (flow.md §4.23, RULED: SEED-1)')
		}
		return XapHostFlow{}
	}
	// RULED: AA-9 — a `[courier …]` or `[docs …]` row with no `[on …]` row
	// beside it is no longer refused HERE: the tenant's automation stream may
	// bind one, and that stream is folded at the runner's boot, where the host
	// holds its journal (xap_flow_boot) — the refusal stands there, before any
	// socket binds, when neither the document nor the fold binds a row.
	mut surface := xap_flow_surface.clone()
	if has_auth {
		surface << '/attach'
	}
	gateways := xap_flow_gateway_paths(specs)
	mut out := XapHostFlow{
		embedded: true
	}
	// what the refusals below name: the document's own rows, or — a deployment
	// whose only bindings are its automations (RULED: AA-9) — the runner rows
	// that embed a runner for them.
	what := if ons.len > 0 { '[on …] rows' } else { 'a [courier …] or [docs …] row' }
	for row in ons {
		b := xap_flow_row(row, surface, routes, gateways)!
		if b.kind == 'webhook' {
			if b.path in out.paths {
				return error('two [on kind=webhook …] rows claim path=`${b.path}`; one path starts one binding')
			}
			out.paths[b.path] = true
		}
		out.bindings << b
	}
	rt := xap_gc_child(xdoc, 'runtime') or {
		return error('the deployment document carries ${what} and no [runtime [journal …]] — a hosted run is the fold over the deployment\'s journal, and a host with none has nowhere to append a transition (distribution spec §6.3.1)')
	}
	if _ := xap_gc_child(rt, 'journal') {
	} else {
		return error('the deployment document carries ${what} and its [runtime …] block binds no journal — a binding needs [runtime [journal …]]: a hosted run is the fold over the deployment\'s journal (distribution spec §6.3.1)')
	}
	if couriers.len == 0 {
		return error('the deployment document carries ${what} and names no [courier every=…] — how often the courier ticks is the deployment\'s own statement about its liveness (flow.md §4.23; distribution spec §6.3.1)')
	}
	if couriers.len > 1 {
		return error('the deployment document carries more than one [courier …] row; a hosted runner has one cadence')
	}
	cev := el_attr_str(couriers[0], 'every')
	cns := xap_flow_duration_ns(cev) or {
		return error('[courier every="${cev}"] is not a duration (30s, 5m, 1d)')
	}
	if cns < xap_flow_min_tick_ns {
		return error('[courier every="${cev}"] is below the 1ms floor a cadence can honor')
	}
	out.courier_ms = cns / 1_000_000
	if docs.len == 0 {
		return error('the deployment document carries ${what} and names no [docs url=…] — start= is a Tier-1 address and [docs …] is where its bytes are fetched and verified against it (RULED: 789-WF-30)')
	}
	if docs.len > 1 {
		return error('the deployment document carries more than one [docs …] row; a hosted runner has one document source')
	}
	durl := el_attr_str(docs[0], 'url')
	if durl == '' {
		return error('[docs …] carries no url=')
	}
	out.docs_dir = xap_flow_docs_dir(durl)!
	// RULED: HOST-4, SEED-1 — the `[runner]` document's `[authz principal=…
	// capabilities=…]` row, carried by the deployment document beside its
	// other runner rows ([docs], [courier], [on]): the root the embedded
	// runner acts as and the capabilities it holds, seeded into the runtime's
	// authority store at boot (xap_flow_boot) exactly as `cx flow serve` seeds
	// its own — so a binding row's `authority=cap:…` resolves to the same
	// delegation on both faces.
	if authzs.len > 1 {
		return error('the deployment document carries more than one [authz …] row; a hosted runner acts under one root')
	}
	if authzs.len == 1 {
		out.seed_principal = el_attr_str(authzs[0], 'principal')
		if out.seed_principal == '' {
			return error('[authz …] carries no principal=')
		}
		out.seed_caps = el_attr_str(authzs[0], 'capabilities').fields()
	}
	// cx-platform-secrets#2 — the `[snapshots …]` row, one grammar with the
	// `[runner]` document's: the key is named by its HANDLE and resolved through
	// the keystore the deployment's `[runtime [secrets …]]` rows open.
	snaps := xap_flow_root_rows(xdoc, 'snapshots')
	if snaps.len > 1 {
		return error('the deployment document carries more than one [snapshots …] row; a hosted runner anchors under one policy')
	}
	if snaps.len == 1 {
		ev := el_attr_str(snaps[0], 'every')
		out.snap_every = ev.int()
		if out.snap_every <= 0 || out.snap_every.str() != ev {
			return error('[snapshots every="${ev}"] is not a positive count of transitions (flow.md §4.23)')
		}
		out.snap_key = el_attr_str(snaps[0], 'key')
		if !out.snap_key.starts_with('handle:') {
			return error('[snapshots key="${out.snap_key}"] names the signing key by its secrets handle, handle:<provider>/<path>, never the key itself (flow.md §4.23, secrets.md §3)')
		}
		if _ := xap_gc_child(rt, 'secrets') {
		} else {
			return error('[snapshots key=…] names a handle and the deployment carries no [runtime [secrets …]] block to resolve it through (flow.md §4.23, secrets.md §2)')
		}
	}
	if tdr := xap_gc_child(rt, 'trust-domains') {
		for d in xap_gc_children(tdr, 'domain') {
			out.trust << xd_text_content(d).trim_space()
		}
	}
	mut have := []string{}
	for b in out.bindings {
		src := xap_flow_fetch_doc(out.docs_dir, b.start)!
		if b.start in have {
			continue
		}
		have << b.start
		out.bound << src
	}
	out.rest = xap_flow_docs_rest(out.docs_dir, have)
	// RULED: AA-4, AA-5 — the automations plane's inputs, read with the rest
	// of the runner rows: the automation skeletons the `[docs]` store holds
	// (a `ux:automate` names one by its Tier-1 address), the document's §6.5
	// `[claims-map …]` (the `ux:automate` claim), the roles ladder and the
	// `[host-auth principals]` roster (the role and principal pick-lists, and
	// the claims a session presents).
	out.skeletons = xap_flow_docs_skeletons(out.docs_dir)
	out.claims_map = mk_elem('claims-map', [], [])
	for cm in xap_flow_root_rows(xdoc, 'claims-map') {
		out.claims_map = cx.mk_element(cm)
	}
	for container in ['roles', 'principals'] {
		if rl := xap_gc_child(xdoc, container) {
			for r in xap_gc_children(rl, 'role') {
				rn := el_attr_str(r, 'name')
				if rn != '' && 'role:${rn}' !in out.roles {
					out.roles << 'role:${rn}'
				}
			}
		}
	}
	if ab := xap_gc_child(xdoc, 'host-auth') {
		if ps := xap_gc_child(ab, 'principals') {
			for p in xap_gc_children(ps, 'principal') {
				did := el_attr_str(p, 'did')
				if did != '' {
					out.roster[did] = el_attr_str(p, 'role')
				}
			}
		}
	}
	return out
}

// xap_flow_docs_skeletons answers every `[skeleton …]` document the `[docs …]`
// store holds, parsed — the automation skeletons of composition.md §3.10 the
// deployment ships (data/skeletons/ in cx-platform-flow), in file-name order.
// A skeleton is addressed by the Tier-1 address of its `[skeleton …]`
// element, which the plane recomputes (ux.md P0-130), so no name is trusted.
fn xap_flow_docs_skeletons(dir string) []cx.Node {
	if !os.is_dir(dir) {
		return []cx.Node{}
	}
	mut names := os.ls(dir) or { return []cx.Node{} }
	names.sort()
	mut out := []cx.Node{}
	for name in names {
		if !name.ends_with('.cx') {
			continue
		}
		p := os.join_path(dir, name)
		if !os.is_file(p) {
			continue
		}
		src := os.read_file(p) or { continue }
		doc := cx.parse(src) or { continue }
		for n in doc.elements {
			if n.is_element() && n.element().name == 'skeleton' {
				out << n
				break
			}
		}
	}
	return out
}

// xap_flow_first_element parses one document's verbatim bytes to its root.
fn xap_flow_first_element(src string) ?cx.Node {
	doc := cx.parse(src) or { return none }
	for n in doc.elements {
		if n.is_element() {
			return n
		}
	}
	return none
}

// xap_flow_resolver_rows answers the act rows of the executing environment's
// ONE resolver on the deployment face (flow.md §4.1, X1): one row per verb
// of the COMPOSED grammar — the name ρ resolves — whose feature's module
// carries the CK-3 projected def, in the row shape `cx flow serve` builds
// from the same def (`[act name= resolved= compensates=? idempotent=? effect=?
// requires=? [fn $cmd]]`), so the two faces hand the law one resolver.
fn xap_flow_resolver_rows(h &XapHost, gram cx.Element, env MatchEnv) cx.Node {
	mut rows := []cx.Node{}
	for f in h.feats {
		if !f.has_code {
			continue
		}
		verbs_el := xap_gc_child(f.spec, 'verbs') or { continue }
		for v in xap_gc_children(verbs_el, 'verb') {
			vn := el_attr_str(v, 'name')
			if vn == '' {
				continue
			}
			q := '${f.name}/${vn}'
			resolved := xap_resolve_builtin([cx.mk_element(gram), xap_str(q)]) or { continue }
			if xd_is_err(resolved) || xd_str_of(resolved) != q {
				continue
			}
			id := '${f.name}:${vn}'
			cl := xap_member(id, env) or { continue }
			if !xap_ck3_is_projection(cl) {
				continue
			}
			// the command's metadata through Closure.command_meta: a module
			// command the core builds lazily (cx-core-code#378 P4) has a nil
			// cmd_meta field until its first force, and a read of the field
			// dropped every feature verb of a host that had not called one yet
			cm := cl.command_meta()
			if cm == unsafe { nil } {
				continue
			}
			mut attrs := [mk_attr('name', q), mk_attr('resolved', cm.src_addr)]
			if cm.compensates != '' {
				attrs << mk_attr('compensates', '${f.name}/${cm.compensates}')
			}
			if cl.is_idempotent {
				attrs << cx.Attribute{
					name:  'idempotent'
					value: cx.sv_of(true)
				}
			}
			if cm.requires.len > 0 {
				attrs << mk_attr('requires', cm.requires.join(' '))
			}
			// the verb's `effect=`, copied from the feature through the
			// projection (RULED: PIVOT-2) — the row `cx flow serve` builds
			// through the `pkg:` import carries the same value, so §4.7's
			// pre-pivot read answers the same on both faces.
			eff := xap_ck3_verb_effect(cl, vn)
			if eff != '' {
				attrs << mk_attr('effect', eff)
			}
			rows << mk_elem('act', attrs, [mk_elem('fn', [], [mk_closure_sentinel(id)])])
		}
	}
	return mk_elem('rows', [], rows)
}

// xap_flow_bindings_element renders the validated rows as ONE element the
// driver reads as data — the shape `cx flow serve` hands its own driver.
fn xap_flow_bindings_element(fl XapHostFlow) cx.Node {
	return mk_elem('bindings', [], fl.bindings.map(xap_flow_binding_row(it)))
}

// xap_flow_automation_set renders the bindings the automation stream's fold
// holds as the `[automation-set [b …]…]` the driver keeps in its one-slot cell
// beside the document's own `[bindings …]` (RULED: AA-5): a publish adds one
// and a retire removes one while the host runs, so the set is the driver's
// to hold and the courier's to read, never a document row.
fn xap_flow_automation_set(fl XapHostFlow) cx.Node {
	return mk_elem('automation-set', [], fl.auto.map(xap_flow_binding_row(it)))
}

// xap_flow_binding_row is one validated row as the driver reads it.
fn xap_flow_binding_row(b XapFlowBinding) cx.Node {
	mut attrs := [mk_attr('kind', b.kind), mk_attr('addr', b.start), mk_attr('as', b.binder),
		mk_attr('authority', b.authority)]
	match b.kind {
		'schedule' {
			attrs << mk_attr('every', b.every_ms.str())
			attrs << mk_attr('at', b.at_ms.str())
		}
		'intent' {
			attrs << mk_attr('stream', b.intent)
			if b.act != '' {
				attrs << mk_attr('act', b.act)
			}
		}
		'webhook' {
			attrs << mk_attr('path', b.path)
		}
		else {}
	}
	return mk_elem('b', attrs, [])
}

// xap_flow_rearm_set answers one `[r addr= as=]` row per DISTINCT bound
// document — `rearm` takes one `opts.flow`, and each registry entry it builds
// is a call to `advance`, a function of ONE document (flow.md §4.15).
fn xap_flow_rearm_set(fl XapHostFlow) cx.Node {
	mut rows := []cx.Node{}
	mut seen := []string{}
	mut all := fl.bindings.clone()
	all << fl.auto
	for b in all {
		if b.start in seen {
			continue
		}
		seen << b.start
		rows << mk_elem('r', [mk_attr('addr', b.start), mk_attr('as', b.binder)], [])
	}
	return mk_elem('rearm-set', [], rows)
}

// xap_flow_boot_answer is the fifth internal boot-fault site (RULED: HOST-2's
// Letter 33 note), factored out of xap_flow_boot so it is independently
// testable: the driver's `boot` closure must answer a `[flow-host …]`
// element, and an answer that is not one is the SAME class as the other four
// sites above it — a fact about the driver's own mechanism, never about what
// the deployment document said — so it answers CXER4907 too, not the
// caller-fault CXER4965. A well-formed answer passes through unchanged.
fn xap_flow_boot_answer(out cx.Node) cx.Node {
	if !out.is_element() || out.element().name != 'flow-host' {
		return xap_flow_host_fault('the host\'s runner answered no [flow-host …] at boot')
	}
	return out
}

// xap_flow_boot loads the driver, builds the resolver and the base opts, and
// calls the driver's `boot`: `rearm` per bound document, the delivery
// channel, and the courier armed on THIS fiber. A refusal is the boot's.
fn xap_flow_boot(mut h XapHost, gram cx.Element, xdoc cx.Element, mut env MatchEnv) ?cx.Node {
	reg := xap_reg()
	rt := reg.runtimes[h.rt_id] or { return xap_flow_host_fault('the hosted runtime vanished before the runner booted') }
	// the deployment's journal, as `$host/journal` carries it at every tier
	// (RULED: HC-1, 1271-c1): the SAME chain the runtime commits to.
	mut jrn := mk_elem('', [], [])
	mut has_jrn := false
	if h.ctx.is_element() {
		for it in h.ctx.element().items {
			if it.is_element() && it.element().name == 'journal' && it.element().items.len > 0 {
				jrn = it.element().items[0]
				has_jrn = true
			}
		}
	}
	if !has_jrn {
		return xap_flow_host_fault('the deployment document binds [runtime [journal …]] but the host holds no journal handle for it — a hosted run is the fold over the deployment\'s journal (distribution spec §6.3.1)')
	}
	// X2: the runtime's own authority store is the PEP the runner's seam
	// decides against, as a handle `flow-perform` can open (RULED: 1265-WF-40b).
	mut oentries := [cx.mk_entry('store', h.ctx)]
	mut azh := cx.mk_element(cx.Element{})
	if rt.authz != unsafe { nil } {
		azh = authz_store_element(authz_register(rt.authz), rt.authz)
		oentries << cx.mk_entry('authz', azh)
	}
	h.flow.prefix = 'xap-host-flow-${h.rt_id}'
	src := xap_flow_driver_src(h.flow.courier_ms, h.rt_id)
	mod := load_module(src, 'xap-host-flow:${h.rt_id}', mut env.state.module_table) or {
		return xap_flow_host_fault('the host\'s runner driver failed to load: ${err.msg()}')
	}
	register_module_members(mod, h.flow.prefix, none, mut env) or {
		return xap_flow_host_fault('the host\'s runner driver failed to register: ${err.msg()}')
	}
	// cx-platform-secrets#2 — a `[snapshots …]` row hands the runner the host's
	// ONE keystore (the identity driver's when it opened one, RULED: XCO-5,
	// KIT-4; else opened here from the same `[runtime [secrets …]]` rows in the
	// SERVED profile) beside the signing key's HANDLE: flow resolves the key
	// through the seam for `cx-platform/flow` at each anchor (flow.md §4.23),
	// so the deployment's `[authz]` grants that module `secrets:resolve` over it.
	if h.flow.snap_key != '' {
		mut ks := cx.mk_element(cx.Element{})
		if h.has_auth && h.auth != unsafe { nil } && h.auth.keystore.is_element()
			&& h.auth.keystore.element().name == 'keystore' {
			ks = h.auth.keystore
		} else {
			okeys := xap_member('${h.flow.prefix}:open-keys', env) or {
				return xap_flow_host_fault('the host\'s runner driver registered no open-keys')
			}
			ks = invoke_closure(okeys, [cx.mk_element(xdoc)], mut env) or {
				return xap_flow_host_fault('the keystore did not open: ${err.msg()}')
			}
			if xd_is_err(ks) {
				return ks
			}
		}
		oentries << cx.mk_entry('keystore', ks)
		oentries << cx.mk_entry('snapshot-key', cx.mk_string(h.flow.snap_key))
		oentries << cx.mk_entry('snapshot-every', cx.mk_int(h.flow.snap_every))
	}
	opts := cx.mk_map(oentries)
	boot := xap_member('${h.flow.prefix}:boot', env) or {
		return xap_flow_host_fault('the host\'s runner driver registered no boot')
	}
	// RULED: AA-5, AA-9 — the host's binding set is the document's `[on …]`
	// rows PLUS the fold of the tenant's automation stream, and the boot check
	// counts the fold: every automation in force binds its `[on …]` row to the
	// flow `[docs]` serves by its address, verified as a document row's
	// `start=` is (WF-30); a document whose rows bind nothing boots only when
	// the fold binds something.
	xap_flow_fold_automations(mut h, jrn, mut env) or { return xap_flow_refusal(err.msg()) }
	if h.flow.bindings.len == 0 && h.flow.auto.len == 0 {
		return xap_flow_refusal('the deployment document carries a [courier …] or [docs …] row and neither it nor the tenant\'s automation stream binds an [on …] row — the host embeds the flow runner THROUGH [on …] rows, and a courier with no binding ticks nothing (distribution spec §6.3.1, RULED: AA-9; flow.md §4.23)')
	}
	h.flow.rows = xap_flow_resolver_rows(h, gram, env)
	mut bound := []cx.Node{}
	for s in h.flow.bound {
		if n := xap_flow_first_element(s) {
			bound << n
		}
	}
	mut rest := []cx.Node{}
	for s in h.flow.rest {
		if n := xap_flow_first_element(s) {
			rest << n
		}
	}
	docs := mk_elem('runner-docs', [], [mk_elem('bound', [], bound), mk_elem('sub-flows', [],
		rest)])
	// RULED: HOST-4, SEED-1 — the deployment's `[authz principal=…
	// capabilities=…]` row seeds the runtime's authority store BEFORE the
	// runner boots: the driver's `seed` issues the root grant and, beside it,
	// the capabilities the row names — the SAME values `cx flow serve` issues,
	// built as program values the same way, so their `cap:` addresses agree
	// across faces. A seed the store refuses is the document's fault.
	mut seeded_report := []string{}
	if h.flow.seed_principal != '' {
		if rt.authz == unsafe { nil } {
			return xap_flow_host_fault('the deployment document carries an [authz principal=…] row and the hosted runtime holds no authority store to seed')
		}
		authz_grants_rlock()
		before := rt.authz.delegations.len
		authz_grants_runlock()
		seed := xap_member('${h.flow.prefix}:seed', env) or {
			return xap_flow_host_fault('the host\'s runner driver registered no seed')
		}
		caps := cx.mk_sequence_node(cx.SequenceNode{
			items: h.flow.seed_caps.map(xap_str(it))
		})
		seeded := invoke_closure(seed, [azh, xap_str(rt.tenant), xap_str(h.flow.seed_principal), caps], mut env) or {
			return xap_flow_host_fault('the host\'s runner failed to seed its authority store: ${err.msg()}')
		}
		if xd_is_err(seeded) {
			return xap_flow_refusal('the deployment document\'s [authz principal="${h.flow.seed_principal}"] row seeds no delegation: ${xd_err_message(seeded)} (flow.md §4.23, RULED: SEED-1)')
		}
		authz_grants_rlock()
		seeded_report = xap_flow_seeded_report(rt.authz.delegations, before)
		authz_grants_runlock()
	}
	peers := xap_flow_open_peers(mut h, docs, mut env) or { return xap_flow_host_fault(err.msg()) }
	out := invoke_closure(boot, [jrn, h.flow.rows, docs, xap_flow_bindings_element(h.flow), opts,
		xap_flow_rearm_set(h.flow), peers, xap_flow_automation_set(h.flow)], mut env) or {
		return xap_flow_host_fault('the host\'s runner failed to boot: ${err.msg()}')
	}
	if xd_is_err(out) {
		return out
	}
	sync_timers := h.syncs.map(it.timer)
	checked := xap_flow_boot_answer(out)
	if xd_is_err(checked) {
		return checked
	}
	for it in out.element().items {
		if !it.is_element() {
			continue
		}
		match it.element().name {
			'channel-handle' { h.flow.channel = it }
			'restore-report' {
				// RULED: SYNC-6 — the host's own [sync] timers are not orphans.
				h.flow.report = xap_host_sync_unorphan(it, sync_timers)
			}
			else {}
		}
	}
	// The boot report, on the log sink like `cx flow serve`'s: an operator
	// watching a host that has not stopped needs it now.
	eprintln('cx-xap host: flow runner embedded — ${h.flow.bindings.len} binding(s) and ${h.flow.auto.len} automation(s), courier every ${h.flow.courier_ms}ms, ${render_canonical(h.flow.report).trim_space()}')
	for line in seeded_report {
		eprintln('cx-xap host: ${line}')
	}
	return none
}

// xap_flow_seeded_report is CAPADR-1's boot-report line (RULED: CAPADR-1,
// Letter 58.3 = (a); xap.md §8): one `[seeded basis=cap:… for=…]` per
// delegation the deployment's `[authz principal= capabilities=]` row seeded
// that carries a capability — `basis=` the `cap:` address a binding row's
// `authority=` names (the Tier-1 address of the issued value, which the flow
// PEP resolves: authz_basis_delegation_id), `for=` its delegate. The author
// reads the address here and writes the row; the seeded value's shape stays
// the runner's. The root grant carries no capability and conveys nothing as
// a basis, so it is not reported. `delegs` from index `from` on are the
// ones the seed appended; read under the caller's #997 read bracket.
fn xap_flow_seeded_report(delegs []&AuthzDelegation, from int) []string {
	mut out := []string{}
	for i := from; i < delegs.len; i++ {
		d := delegs[i]
		if d.revoked || d.capabilities.len == 0 {
			continue
		}
		addr := value_tier1_address(d.value)
		if is_err_value(addr) {
			continue
		}
		a := authz_scalar_text(addr)
		if a == '' {
			continue
		}
		out << render_canonical(mk_elem('seeded', [mk_attr('basis', 'cap:${a}'), mk_attr('for', d.to_id)],
			[])).trim_space()
	}
	return out
}

// xap_flow_claimed_actor answers the actor= claim on a posted /.cx/flow/act
// body's root element — [act run= step= actor= …] (a correlated act) or an
// operator act (`[cancel run= actor= …]`, …) — '' when the body carries none
// or does not parse (HOST-3; both shapes read `$a@actor` identically inside
// the driver below, so one reader here answers for both).
fn xap_flow_claimed_actor(body string) string {
	doc := cx.parse(body) or { return '' }
	for n in doc.elements {
		if n.is_element() {
			return el_attr_str(n.element(), 'actor')
		}
	}
	return ''
}

// xap_flow_actor_admitted is HOST-3's check — the xap.md §313 no-claimed-
// attribution rule, applied to /.cx/flow/act on an auth-enabled host: the
// claimed actor= must be the session principal, or a principal the
// session's OWN delegation chain reaches. Walked over the runtime's issued
// dials (`[$xap:dial]`, §21.3 — `[delegation id= from= to=]` rows),
// breadth-first from the session, so a multi-hop delegation is a chain and
// not just one edge.
// xap_flow_act_actor_ok is HOST-3's check for a session act at
// /.cx/flow/act: the claimed actor is the session principal or one its
// delegation chain reaches through the runtime's issued dials. rt.dials grows
// under authz_grants_lock (xap_dial_publish) on another thread, so the walk
// reads a snapshot taken under the read lock — the lock is held for the copy
// only, never across the admission (cx-platform-xap#36; the read bracket the
// manual-pin walk in stdlib_xap.v takes, #997). Revocation is absence
// (§22.2): xap_revoke flags the store's record and leaves the row in
// rt.dials, so the snapshot keeps only the rows a live record of the
// runtime's authority store backs — same id, same delegate, not revoked —
// read under the same bracket so a revoke lands wholly before or wholly after
// the copy (cx-platform-xap#37). With no store the rows are the only record
// and every one is kept.
fn xap_flow_act_actor_ok(rt &XapRuntime, principal string, claimed string) bool {
	authz_grants_rlock()
	dials := xap_dials_live(rt)
	authz_grants_runlock()
	return xap_flow_actor_admitted(dials, principal, claimed)
}

fn xap_flow_actor_admitted(dials []cx.Node, session string, claimed string) bool {
	if claimed == session {
		return true
	}
	mut seen := map[string]bool{}
	seen[session] = true
	mut frontier := [session]
	for frontier.len > 0 {
		mut next := []string{}
		for d in dials {
			if !d.is_element() || d.element().name != 'delegation' {
				continue
			}
			from := el_attr_str(d.element(), 'from')
			to := el_attr_str(d.element(), 'to')
			if from in frontier && !seen[to] {
				if to == claimed {
					return true
				}
				seen[to] = true
				next << to
			}
		}
		frontier = next.clone()
	}
	return false
}

// xap_flow_session_basis is HOSTB-1's derivation (RULED: HOSTB-1, Letter 49 =
// (a); cx-platform-xap#5): on an auth-enabled host the basis a session's act
// presents is the deployment's GRANT for its actor — the live delegation of
// the runtime's authority store whose delegate is that actor and whose
// capabilities carry the act's verb, which is the `[$xap:dial]` the host
// wired at boot from the `[host-auth principals]` row and the feature's
// `[governance]` (xap_host_auth_wire) — named by its `cap:` address, the one
// spelling the flow PEP resolves (authz_basis_delegation_id; flow.md §4.24).
// The store is the runtime's own, so the tenant is the session's: attach
// binds a session to (principal, tenant) and a host serves one tenant. With
// no such grant — an act with no feature verb, or a principal the deployment
// grants nothing — it answers the actor itself, which addresses no
// delegation: a feature verb is then refused CXER4700 at the PEP exactly
// where nothing was granted, and a verb-less act (a decline, an operator act)
// keeps the actor as its recorded authority. `delegs` is read under the
// caller's #997 read bracket.
fn xap_flow_session_basis(delegs []&AuthzDelegation, actor string, verb string) string {
	if verb != '' && actor != '' {
		for d in delegs {
			if d.revoked || d.to_id != actor || verb !in d.capabilities {
				continue
			}
			addr := value_tier1_address(d.value)
			if is_err_value(addr) {
				continue
			}
			a := authz_scalar_text(addr)
			if a != '' {
				return 'cap:${a}'
			}
		}
	}
	return actor
}

// xap_flow_act_verb answers the feature verb a posted act performs — the
// head of its `[do …]` child (the offered act with its fields filled), ''
// when it carries none.
fn xap_flow_act_verb(root cx.Element) string {
	for it in root.items {
		if it.is_element() && it.element().name == 'do' && it.element().items.len > 0 {
			return xap_verb_name(it.element().items[0])
		}
	}
	return ''
}

// XapFlowSessionAct is a posted /.cx/flow/act body made the SESSION's: the
// body the driver is delivered, and the actor it was admitted as — the one
// the ack names ('' for a body that does not parse, which is passed on
// unchanged for the driver to refuse).
struct XapFlowSessionAct {
	body  string
	actor string
}

// xap_flow_session_act makes a posted /.cx/flow/act body the SESSION's on an
// auth-enabled host (RULED: HOST-3, HOSTB-1, HOSTAC-1): its `actor=` is the
// actor HOST-3 admitted, stamped with the session principal when the body
// claims none, and its `authority=` is the basis xap_flow_session_basis
// derives from the session and the deployment's grant. A client-written
// `authority=` is a CLAIM, treated as HOST-3 treats a claimed actor: one
// that differs from the derived basis is refused (the error names both, and
// the caller answers it 403 before anything is posted); one equal to it
// stands. The verb is ρ-qualified over the composed grammar when the act
// writes it bare, as `/intent` qualifies it. A body that does not parse is
// passed through unchanged, and the driver refuses it as it always has.
fn xap_flow_session_act(rt &XapRuntime, body string, principal string) !XapFlowSessionAct {
	doc := cx.parse(body) or { return XapFlowSessionAct{
		body: body
	} }
	mut root := cx.Element{}
	mut found := false
	for n in doc.elements {
		if n.is_element() {
			root = *n.element()
			found = true
			break
		}
	}
	if !found {
		return XapFlowSessionAct{
			body: body
		}
	}
	mut actor := el_attr_str(root, 'actor')
	if actor == '' {
		actor = principal
	}
	mut verb := xap_flow_act_verb(root)
	if verb != '' && !verb.contains('/') {
		if q := xap_resolve_builtin([cx.mk_element(rt.grammar), xap_str(verb)]) {
			if !xd_is_err(q) {
				verb = xd_str_of(q)
			}
		}
	}
	mut basis := actor
	authz_grants_rlock()
	if rt.authz != unsafe { nil } {
		basis = xap_flow_session_basis(rt.authz.delegations, actor, verb)
	}
	authz_grants_runlock()
	mut attrs := []cx.Attribute{}
	mut set_actor := false
	mut set_basis := false
	for a in root.attrs {
		if a.name == 'actor' {
			attrs << mk_attr('actor', actor)
			set_actor = true
		} else if a.name == 'authority' {
			claimed := el_attr_str(root, 'authority')
			if claimed != basis {
				over := if verb != '' { ' over ${verb}' } else { '' }
				return error('E_XAP_AUTH: claimed authority "${claimed}" is not the basis this host derives for the act of "${actor}"${over}, "${basis}" — a session act\'s basis is the host\'s to derive from the session and the deployment\'s grant, never the client\'s to name (xap.md §14.1, RULED: HOSTAC-1)')
			}
			attrs << mk_attr('authority', basis)
			set_basis = true
		} else {
			attrs << a
		}
	}
	if !set_actor {
		attrs << mk_attr('actor', actor)
	}
	if !set_basis {
		attrs << mk_attr('authority', basis)
	}
	root.attrs = attrs
	return XapFlowSessionAct{
		body:  render_canonical(cx.mk_element(root))
		actor: actor
	}
}

// xap_flow_post posts one delivery to the boot fiber's channel from a
// reactor thread and answers 202: the courier's next turn performs it
// (RULED: XAP-1b). The reactor never runs the law. `actor`, when not empty, is the
// actor a session act was admitted as, and the ack names it — so an act that
// named none learns the session principal it was stamped with (RULED:
// HOSTAC-1); a webhook and an act on a host with no auth name none.
fn xap_flow_post(mut h XapHost, kind string, path string, body string, actor string, mut env MatchEnv) cxnet.WireResp {
	post := xap_member('${h.flow.prefix}:post', env) or {
		return cxnet.mk_wire(503, [], 'xap-host: the embedded runner is not booted\n')
	}
	d := mk_elem('delivery', [mk_attr('kind', kind), mk_attr('path', path)], [
		mk_elem('body', [], [xap_str(body)]),
	])
	r := invoke_closure(post, [h.flow.channel, d], mut env) or {
		return cxnet.mk_wire(503, [], 'xap-host: the delivery could not be posted: ${err.msg()}\n')
	}
	if xd_is_err(r) {
		return xap_wire_cx(503, render_canonical(r))
	}
	mut ack := [mk_attr('kind', kind), mk_attr('path', path)]
	if actor != '' {
		ack << mk_attr('actor', actor)
	}
	return xap_wire_cx(202, render_canonical(mk_elem('accepted', ack, [])))
}

// ── the tenant's automations (RULED: AA-4, AA-5, AA-6, AA-9; distribution
//    spec §6.3.1; ux.md P0-130) ─────────────────────────────────────────────
//
// THE BINDING SET is the deployment document's `[on …]` rows plus the fold of
// the tenant's automation stream — the stream `automations` of the
// deployment's journal (one host per tenant, KIT4-2) — whose entries the
// automations plane appends: `[automation-published skeleton= flow= [answers
// …] [on …]]`, actor-stamped, and `[automation-retired flow=]`. The fold is
// cx-platform/ux's (`automations`); the host reads it at boot, verifying each
// automation's flow against `[docs]` exactly as a document row's `start=` is
// verified (WF-30), and keeps it current while it runs: a publish or a retire
// at /intent appends its entry and posts it to the driver, which applies it
// on its next turn. A publish never rewrites the deployment document.
//
// THE PLANE. `ux:automate` and `ux:retire-automation` arrive at /intent as
// studio commands on the shipped intent wire (P0-118). They are the
// SESSION's: the gate is the `ux:automate` claim the document's §6.5
// `[claims-map …]` grants the session principal's role, the row's `as=` is
// that principal, and the pick-lists are this deployment's — the verbs ρ
// resolves that the principal's grants carry (the runtime's authority store,
// as HOSTB-1 derives a session act's basis), the composed grammar's noun
// fields, the roles ladder and the `[host-auth principals]` roster.

// xap_flow_automation_binding validates one `[automation-published …]`
// entry's `[on …]` row as a document row is validated and fetches the flow it
// starts from `[docs]`, verified against its address.
fn xap_flow_automation_binding(fl XapHostFlow, entry cx.Element) !(XapFlowBinding, string) {
	flow := el_attr_str(entry, 'flow')
	on := xap_gc_child(entry, 'on') or {
		return error('the tenant\'s automation stream publishes flow=`${flow}` with no [on …] row (distribution spec §6.3.1, RULED: AA-5)')
	}
	b := xap_flow_row(on, xap_flow_surface, map[string]cx.Node{}, map[string]string{}) or {
		return error('the tenant\'s automation `${flow}`: ${err.msg()}')
	}
	if b.kind !in ['intent', 'schedule'] {
		return error('the tenant\'s automation `${flow}` binds kind=`${b.kind}`; an automation skeleton\'s row is `intent` or `schedule` (composition.md §3.10, RULED: AA-2)')
	}
	if b.start != flow {
		return error('the tenant\'s automation `${flow}` carries an [on …] row that starts `${b.start}`, not the flow it publishes (RULED: AA-5)')
	}
	src := xap_flow_fetch_doc(fl.docs_dir, flow) or {
		return error('the tenant\'s automation stream binds flow=`${flow}`: ${err.msg()}')
	}
	return b, src
}

// xap_flow_fold_automations folds the tenant's automation stream at boot into
// the binding set (RULED: AA-5, AA-9).
fn xap_flow_fold_automations(mut h XapHost, jrn cx.Node, mut env MatchEnv) ! {
	live := xap_member('${h.flow.prefix}:automations-live', env) or {
		return error('the host\'s runner driver registered no automations-live')
	}
	out := invoke_closure(live, [jrn], mut env) or {
		return error('the tenant\'s automation stream could not be folded: ${err.msg()}')
	}
	if xd_is_err(out) {
		return error('the tenant\'s automation stream could not be folded: ${xd_err_message(out)}')
	}
	if !out.is_element() {
		return
	}
	for it in out.element().items {
		if !it.is_element() || it.element().name != 'automation-published' {
			continue
		}
		b, src := xap_flow_automation_binding(h.flow, *it.element())!
		h.flow.auto << b
		if src !in h.flow.bound {
			h.flow.bound << src
		}
	}
}

// xap_flow_post_delivery hands one delivery element to the boot fiber's
// channel; the courier's next turn applies it.
fn xap_flow_post_delivery(mut h XapHost, d cx.Node, mut env MatchEnv) ! {
	post := xap_member('${h.flow.prefix}:post', env) or { return error('the embedded runner is not booted') }
	r := invoke_closure(post, [h.flow.channel, d], mut env) or { return error(err.msg()) }
	if xd_is_err(r) {
		return error(xd_err_message(r))
	}
}

fn xap_flow_str_seq(xs []string) cx.Node {
	return cx.mk_sequence_node(cx.SequenceNode{
		items: xs.map(xap_str(it))
	})
}

// xap_flow_plane_caps is the §6.5 claims mapping, evaluated for a session: the
// capabilities the document's `[claims-map …]` grants the claims the session
// principal presents — its role on the `[host-auth principals]` roster.
fn xap_flow_plane_caps(h &XapHost, principal string, mut env MatchEnv) cx.Node {
	role := h.flow.roster[principal] or { '' }
	mut claims := []cx.Node{}
	if role != '' {
		claims << mk_elem('role', [], [xap_str(role)])
	}
	cc := xap_member('${h.flow.prefix}:claims-caps', env) or { return xap_flow_str_seq([]string{}) }
	return invoke_closure(cc, [h.flow.claims_map, mk_elem('claims', [], claims)], mut env) or {
		xap_flow_str_seq([]string{})
	}
}

// xap_flow_plane_ctx is the plane's context map for one session (ux.md
// P0-130): its claims, the principal the row's `as=` names, the four closed
// pick-lists and the executing environment `validate` and `simulate`
// resolve acts through.
fn xap_flow_plane_ctx(h &XapHost, rt &XapRuntime, principal string, caps cx.Node) cx.Node {
	mut acts := []string{}
	mut rows := []cx.Node{}
	if h.flow.rows.is_element() {
		rows = h.flow.rows.element().items.clone()
		authz_grants_rlock()
		for r in rows {
			if !r.is_element() || r.element().name != 'act' {
				continue
			}
			q := el_attr_str(r.element(), 'name')
			if rt.authz != unsafe { nil } && xap_flow_session_basis(rt.authz.delegations, principal, q).starts_with('cap:') {
				acts << q
			}
		}
		authz_grants_runlock()
	}
	mut fields := []string{}
	if ns := xap_gc_child(rt.grammar, 'nouns') {
		for ne in xap_gc_children(ns, 'noun') {
			for fe in xap_gc_children(ne, 'field') {
				fname := el_attr_str(fe, 'name')
				if fname != '' && fname !in fields {
					fields << fname
				}
			}
		}
	}
	mut principals := []string{}
	for did, _ in h.flow.roster {
		principals << 'principal:${did}'
	}
	principals.sort()
	as_ := if principal.starts_with('principal:') { principal } else { 'principal:${principal}' }
	return cx.mk_map([cx.mk_entry('caps', caps), cx.mk_entry('principal', xap_str(as_)),
		cx.mk_entry('acts', xap_flow_str_seq(acts)), cx.mk_entry('fields', xap_flow_str_seq(fields)),
		cx.mk_entry('roles', xap_flow_str_seq(h.flow.roles)), cx.mk_entry('principals', xap_flow_str_seq(principals)),
		cx.mk_entry('env', mk_elem('resolver', [], rows))])
}

// xap_flow_plane_refused answers a plane refusal: 403 when the session lacks
// the claim, 422 for every other refusal the build returned — the rows, the
// flow codes and the simulation it carries, rendered as the value it is.
fn xap_flow_plane_refused(out cx.Node) cxnet.WireResp {
	text := render_canonical(out)
	status := if text.contains('ux-automate-unclaimed') { 403 } else { 422 }
	return xap_wire_cx(status, text + '\n')
}

// xap_flow_plane answers one studio command of the automations plane at
// /intent (RULED: AA-4, AA-5, AA-6; ux.md P0-130).
fn xap_flow_plane(mut h XapHost, root cx.Element, principal string, mut env MatchEnv) cxnet.WireResp {
	if !h.has_flow {
		return xap_wire_cx(409, render_canonical(xap_flow_refusal('`${root.name}` publishes to the tenant\'s automation stream, which the embedded flow runner binds, and this host embeds none — a deployment carries [courier …] and [docs …] rows to host automations (distribution spec §6.3.1, RULED: AA-5)')) + '\n')
	}
	if principal == '' {
		return xap_host_auth_refuse(401, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: `${root.name}` is the session\'s — the automations plane stamps the session principal as the row\'s as= (ux.md P0-130, RULED: AA-4), and this request carries no XSP-AUTH session')
	}
	reg := xap_reg()
	rt := reg.runtimes[h.rt_id] or { return cxnet.mk_wire(500, [], 'xap-host: unknown runtime\n') }
	jrn := xap_flow_host_journal(h) or {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault(err.msg())) + '\n')
	}
	caps := xap_flow_plane_caps(h, principal, mut env)
	if root.name == 'ux:retire-automation' {
		retire := xap_member('${h.flow.prefix}:retire', env) or {
			return xap_wire_cx(503, render_canonical(xap_flow_host_fault('the embedded runner is not booted')) + '\n')
		}
		out := invoke_closure(retire, [cx.mk_element(root), jrn, caps], mut env) or {
			return xap_wire_cx(500, render_canonical(xap_flow_host_fault(err.msg())) + '\n')
		}
		if xd_is_err(out) {
			return xap_flow_plane_refused(out)
		}
		return xap_flow_plane_append(mut h, jrn, out, principal, mk_elem('delivery', [mk_attr('kind',
			'retire'), mk_attr('flow', el_attr_str(out.element(), 'flow'))], []), mut env)
	}
	publish := xap_member('${h.flow.prefix}:publish', env) or {
		return xap_wire_cx(503, render_canonical(xap_flow_host_fault('the embedded runner is not booted')) + '\n')
	}
	out := invoke_closure(publish, [cx.mk_element(root), mk_elem('skeletons', [], h.flow.skeletons),
		xap_flow_plane_ctx(h, rt, principal, caps)], mut env) or {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault(err.msg())) + '\n')
	}
	if xd_is_err(out) {
		return xap_flow_plane_refused(out)
	}
	entry := xap_gc_child(out.element(), 'automation-published') or {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault('the plane answered no [automation-published …] entry')) + '\n')
	}
	flow_el := xap_gc_child(out.element(), 'flow') or {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault('the plane answered no flow document for the entry')) + '\n')
	}
	// the flow's bytes are served from [docs] by address (RULED: AA-5): the
	// file is named for the address and its bytes hash to it, as WF-30 will
	// verify on every later fetch.
	addr := el_attr_str(entry, 'flow')
	text := render_canonical(cx.mk_element(flow_el))
	got := cx.cx_text_hash(text) or { '' }
	if got != addr {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault('the filled flow renders to `${got}`, not the address `${addr}` its entry publishes')) + '\n')
	}
	os.write_file(os.join_path(h.flow.docs_dir, addr + '.cx'), text + '\n') or {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault('the filled flow could not be written to [docs]: ${err}')) + '\n')
	}
	b, _ := xap_flow_automation_binding(h.flow, entry) or {
		return xap_wire_cx(422, render_canonical(xap_flow_refusal(err.msg())) + '\n')
	}
	d := mk_elem('delivery', [mk_attr('kind', 'automation')], [xap_flow_binding_row(b),
		cx.mk_element(flow_el)])
	return xap_flow_plane_append(mut h, jrn, cx.mk_element(entry), principal, d, mut env)
}

// xap_flow_plane_append appends the plane's entry to the tenant's automation
// stream, stamped with the session principal (P0-52: actor at the command's
// record), posts the change to the driver and answers the entry.
fn xap_flow_plane_append(mut h XapHost, jrn cx.Node, entry cx.Node, principal string, d cx.Node, mut env MatchEnv) cxnet.WireResp {
	app := xap_member('${h.flow.prefix}:append-entry', env) or {
		return xap_wire_cx(503, render_canonical(xap_flow_host_fault('the embedded runner is not booted')) + '\n')
	}
	r := invoke_closure(app, [jrn, entry, xap_str(principal)], mut env) or {
		return xap_wire_cx(500, render_canonical(xap_flow_host_fault('the entry could not be appended: ${err.msg()}')) + '\n')
	}
	if xd_is_err(r) {
		return xap_wire_cx(500, render_canonical(r) + '\n')
	}
	xap_flow_post_delivery(mut h, d, mut env) or {
		return xap_wire_cx(503, render_canonical(xap_flow_host_fault('the entry is appended and the runner was not told: ${err.msg()}')) + '\n')
	}
	return xap_wire_cx(200, render_canonical(entry) + '\n')
}

// ── the cross-company profile on the host (RULED: XCO-3, XCO-4; flow.md
//    §4.12b, composition.md S-42) ──────────────────────────────────────────
//
// THE INITIATOR (XCO-4). For every `to=peer:did:…` a bound document
// delegates to, the host OPENS the outbound XSP-AUTH session before its
// runner boots: the did:web resolved through cx-platform/did-web, its domain
// on the deployment's `[runtime [trust-domains …]]`, its document's
// `XAPStreamEndpoint` the endpoint, its verification method the responder
// key M2 is verified under — then presents the session to the runner as the
// resolver's `[peer [xsp-auth-established responder= kid= key= doc-hash=
// resolved-at= …] [fn $carry]]` row (XCO-1), beside one `[act …]` row per
// verb of the counterparty's composed grammar (ρ over ITS grammar, fetched
// over the session). The runner emits through `$carry`; flow itself dials
// nothing. A session the host cannot open is announced and presented to no
// one: the runner then refuses the step CXER4962 at validation.
//
// THE COUNTERPARTY (XCO-3). A `[delegated-intent …]` arriving as an XSP
// request frame at the reserved act path over a session that confirmed
// `flow` is admitted only from its session principal (`from=` and the
// frame's principal both), committed through the host's own intent path —
// its PEP, its journal, the stream its `[on kind=intent …]` row names — and
// answered with a `:t1` `[step-ack …]` signed by the host's identity key.

// xap_flow_open_peers asks the driver to open a session per delegated DID.
fn xap_flow_open_peers(mut h XapHost, docs cx.Node, mut env MatchEnv) !cx.Node {
	op := xap_member('${h.flow.prefix}:open-peers', env) or {
		return error('the host\'s runner driver registered no open-peers')
	}
	mut ident := []cx.MapEntry{}
	if h.has_auth {
		ident << cx.mk_entry('did', xap_str(h.auth.did))
		if h.auth.key_handle != '' {
			ident << cx.mk_entry('handle', xap_str(h.auth.key_handle))
			ident << cx.mk_entry('keystore', h.auth.keystore)
		} else {
			ident << cx.mk_entry('seed', bytes_node(h.auth.seed))
		}
	}
	mut trust := []cx.Node{}
	for d in h.flow.trust {
		trust << mk_elem('domain', [], [xap_str(d)])
	}
	out := invoke_closure(op, [docs, cx.mk_map(ident), mk_elem('trust-domains', [], trust)], mut env) or {
		return error('the host\'s runner driver failed to open its peer sessions: ${err.msg()}')
	}
	if xd_is_err(out) {
		return error('the host\'s runner driver failed to open its peer sessions: ${render_canonical(out).trim_space()}')
	}
	if out.is_element() {
		for it in out.element().items {
			if it.is_element() {
				e := it.element()
				if e.name == 'peer-refused' {
					eprintln('cx-xap host: no session with ${el_attr_str(e, 'did')} — ${el_attr_str(e, 'reason')}; a step delegating to it is refused at validation (CXER4962)')
				} else if e.name == 'peer-open' {
					eprintln('cx-xap host: attached to ${el_attr_str(e, 'did')} (flow token confirmed)')
				}
			}
		}
	}
	return out
}

// the XSP request frame a delegated intent rides, and the intent it carries.
struct XapDelegated {
	frame  cx.Element
	intent cx.Element
}

// xap_flow_delegated_frame reads a body posted at the reserved act path as
// the base64 XSP request frame (xsp.md §4.1) whose payload is one
// `[delegated-intent …]` — none for anything else, which the act path
// handles as it always has.
fn xap_flow_delegated_frame(body string) ?XapDelegated {
	raw := base64.decode(body.trim_space())
	if raw.len == 0 {
		return none
	}
	frame := xsp_stdlib_builtin('xsp-decode', [bytes_node(raw)]) or { return none }
	if xd_is_err(frame) || !frame.is_element() {
		return none
	}
	fe := frame.element()
	for it in fe.items {
		if it.is_element() && it.element().name == 'payload' {
			for p in it.element().items {
				if p.is_element() && p.element().name == 'delegated-intent' {
					return XapDelegated{
						frame:  *fe
						intent: *p.element()
					}
				}
			}
		}
	}
	return none
}

fn xap_flow_delegated_refuse(status int, ecode string, msg string) cxnet.WireResp {
	return xap_wire_cx(status, render_canonical(mk_err(ecode, msg)))
}

// xap_flow_delegated performs the counterparty half of one delegated intent
// and answers the signed acknowledgment on the same exchange.
fn xap_flow_delegated(mut h XapHost, di XapDelegated, principal string, features string, mut env MatchEnv) cxnet.WireResp {
	if !h.has_auth || principal == '' {
		return xap_flow_delegated_refuse(403, 'cx-err:CXER4962', 'E_COORD_PEER_UNNEGOTIATED: a delegated intent rides an AUTHENTICATED XSP session, and this request carries none — attach first (POST /attach) and carry the intent over the session (flow.md §4.12b; RULED: XCO-3)')
	}
	if !' ${features} '.contains(' flow ') {
		return xap_flow_delegated_refuse(403, 'cx-err:CXER4962', 'E_COORD_PEER_UNNEGOTIATED: this session did not confirm the `flow` semantic-feature token — its transcript-covered confirmed set is `${features}` (xsp.md §5.0) — and a delegated intent rides only a session that did (flow.md §4.12b; RULED: XCO-3)')
	}
	// §4.8 rule 1 on the frame's principal field, verbatim.
	checked := xsp_auth_stdlib_builtin('xsp-auth-frame-check', [xap_str(principal),
		cx.mk_element(di.frame)]) or {
		mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH', 'E_XAP_AUTH: frame check failed')
	}
	if xd_is_err(checked) {
		return xap_host_auth_wire_err(403, checked)
	}
	from := el_attr_str(di.intent, 'from')
	if from != principal {
		return xap_host_auth_refuse(403, 'cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH', 'E_XAP_AUTH: the delegated intent names from="${from}", and the session principal is "${principal}" — a counterparty admits a delegated intent from its session principal only (flow.md §4.12b; RULED: XCO-3)')
	}
	mut stream := ''
	for b in h.flow.bindings {
		if b.kind == 'intent' {
			stream = b.intent
			break
		}
	}
	if stream == '' {
		return xap_flow_delegated_refuse(403, 'cx-err:CXER4962', 'E_COORD_PEER_UNNEGOTIATED: this host embeds no [on kind=intent …] row, so it holds no stream a delegated intent is performed on (RULED: XCO-3)')
	}
	mut act := cx.Element{}
	mut has_act := false
	for it in di.intent.items {
		if it.is_element() && it.element().name == 'do' {
			act = *it.element()
			has_act = true
			break
		}
	}
	if !has_act {
		return xap_flow_delegated_refuse(400, 'cx-err:CXER4965', 'E_COORD_ARG_INVALID: a delegated intent carries the act, [do \'ns/verb\' [field value]…] (flow.md §4.12b)')
	}
	// admitted at THIS host's PEP as the initiator's authority, committed to
	// THIS host's journal: the host's own intent path, under the session
	// principal (the act's `actor`), never a second admission path.
	resp := xap_host_intent_act(mut h, render_canonical(cx.mk_element(act)), principal, mut env)
	mut ok := false
	if resp.status == 200 {
		if ad := cx.parse(resp.body) {
			for n in ad.elements {
				if n.is_element() && n.element().name == 'ack' {
					ok = el_attr_str(n.element(), 'ok') == 'true'
				}
			}
		}
	}
	if !ok {
		eprintln('cx-xap host: a delegated intent from ${principal} was refused: ${resp.body.trim_space()}')
	}
	jrn := xap_flow_host_journal(h) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: ${err.msg()}')
	}
	claim_fn := xap_member('${h.flow.prefix}:claim', env) or {
		return xap_flow_delegated_refuse(503, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the embedded runner is not booted')
	}
	pre_fn := xap_member('${h.flow.prefix}:preimage', env) or {
		return xap_flow_delegated_refuse(503, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the embedded runner is not booted')
	}
	signed_fn := xap_member('${h.flow.prefix}:signed', env) or {
		return xap_flow_delegated_refuse(503, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the embedded runner is not booted')
	}
	claim := invoke_closure(claim_fn, [jrn, xap_str(stream), cx.mk_element(di.intent),
		xap_str(principal), xap_str(h.auth.did), cx.mk_bool(ok)], mut env) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the acknowledgment could not be built: ${err.msg()}')
	}
	if xd_is_err(claim) {
		return xap_wire_cx(500, render_canonical(claim))
	}
	pre := invoke_closure(pre_fn, [claim], mut env) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: ${err.msg()}')
	}
	msg := arg_bytes(pre) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the acknowledgment has no preimage')
	}
	sig := xap_host_sign_bytes(mut h.auth, msg, mut env) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the acknowledgment could not be signed: ${err.msg()}')
	}
	ack := invoke_closure(signed_fn, [claim, bytes_node(sig)], mut env) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: ${err.msg()}')
	}
	frame := cx.Element{
		name:  'frame'
		attrs: [mk_attr('type', 'reply'), mk_attr('stream', el_attr_str(di.frame, 'stream')),
			mk_attr('principal', h.auth.did)]
		items: [cx.mk_element(cx.Element{
			name:  'payload'
			items: [ack]
		})]
	}
	wire := xsp_stdlib_builtin('xsp-encode', [cx.mk_element(frame)]) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: frame encode failed')
	}
	wb := arg_bytes(wire) or {
		return xap_flow_delegated_refuse(500, 'cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: frame encode failed')
	}
	return cxnet.WireResp{
		status:  200
		headers: [cxnet.WireHeader{
			name:  'Content-Type'
			value: 'text/plain; charset=utf-8'
		}]
		body:    base64.encode(wb)
	}
}

// xap_flow_host_journal answers the deployment's journal handle — the
// `[journal …]` child of the deployment context, the chain the runtime
// commits to (RULED: HC-1).
fn xap_flow_host_journal(h &XapHost) !cx.Node {
	if h.ctx.is_element() {
		for it in h.ctx.element().items {
			if it.is_element() && it.element().name == 'journal' && it.element().items.len > 0 {
				return it.element().items[0]
			}
		}
	}
	return error('the deployment context holds no journal handle')
}

// xap_flow_driver_src renders the driver module: the helpers, once, and the
// boot def carrying the courier's cadence literal and this runtime's channel.
fn xap_flow_driver_src(courier_ms i64, rt_id int) string {
	return xap_flow_driver_helpers + '
[; boot — `rearm` per bound document (flow.md §4.15), the delivery channel,
   and the courier armed on THIS fiber, :fixed-delay (RULED: XAP-1b, WF-28a). ]
[?def boot scope=public impure [returns element] (\$j \$rows \$docs \$bs \$o::map \$rs \$peers \$as0)
  [?let [= \$e [?element "resolver" [?splice \$rows/*] [?splice \$peers/peer-open/*] [?splice \$docs/*/flow] [?splice \$docs/*/business-calendar]]]
        [= \$fs [?to-sequence [?for [in \$f \$docs/bound/flow] [yield \$f]]]]
        [= \$reps [?to-sequence [?for [in \$r \$rs/*] [yield [\$rearm-one \$j \$e \$o [\$first [\$doc-by \$fs [\$string \$r@addr]]] \$r]]]]]
        [= \$ch [?channel name="xap-host-flow-${rt_id}" buffer=4096]]
        [= \$ac [?channel name="xap-host-automations-${rt_id}" buffer=1]]
        [= \$_a [?try-send \$as0 to=\$ac timeout=0ms]]
        [= \$t [\$cxsched:every ${courier_ms}ms [?fn () [\$turn \$j \$e \$fs \$o \$bs \$ch \$ac]] {mode: :fixed-delay name: "xap-host-courier-${rt_id}"}]]
    [flow-host courier=[\$string \$t@state] \$ch [\$boot-report \$reps]]]]
'
}

// xap_flow_driver_helpers — the driver's own vocabulary, the part that is the
// SAME whatever the rows say. It mirrors `cx flow serve`'s driver
// (vcx/cmd/flow_serve.v) helper for helper, so the one-law pair compares two
// drivers over ONE law; what differs is only what the host is: deliveries
// arrive on a channel and are answered at enqueue, the base opts carry the
// deployment context and the runtime's authority store, and no driver def
// declares `[effects]` — the acts it performs run under the deployment's
// grant, never narrowed to a set the driver chose.
const xap_flow_driver_helpers = "[?lib 'cx-platform/flow' as=cxflow]
[?lib 'cx-platform/secrets' as=cxsecrets]
[; open-keys — the keystore a [snapshots …] row resolves its key through, from
   the deployment's [runtime [secrets …] [authz …]] rows, SERVED (the host
   listens; secrets.md §9.2 (5)); cx-platform-secrets#2. ]
[?def open-keys scope=public impure [returns element] (\$xdoc)
  [\$cxsecrets:open \$xdoc {served: true}]]
[?lib 'cx-platform/journal' as=cxjournal]
[?lib 'cx-stdlib/sched' as=cxsched]
[?lib 'cx-stdlib/log' as=cxlog]
[?lib 'cx-platform/did-web' as=cxdidweb]
[?lib 'cx-platform/xsp-auth' as=cxauth]
[?lib 'cx-platform/secrets' as=cxsecrets]
[?lib 'cx-stdlib/xsp' as=cxxsp]
[?lib 'cx-stdlib/http-client' as=cxhc]
[?lib 'cx-stdlib/bytes' as=cxbytes]
[?lib 'cx-stdlib/crypto' as=cxcrypto]
[?lib 'cx-platform/authz-store' as=cxauthzstore]
[?lib 'cx-platform/ux' as=cxux]

[; ── the runner seed (RULED: HOST-4, SEED-1) - the deployment document
   carries the [authz principal= capabilities=] row of the [runner] document,
   and the host issues from it the SAME two delegations cx flow serve does:
   the self-issued root grant runner-root, carrying no capability, and beside
   it runner-caps over the capabilities named. They are built here as program
   values, as serve builds them, so their Tier-1 addresses agree across faces
   and a binding row naming authority=cap:... resolves to one delegation. ]
[?def seed scope=public impure [returns any] (\$az \$t::string \$p::string \$caps)
  [?let [= \$root [\$cxauthzstore:delegate \$az [delegation runner-root [tenant \$t] [from [principal \$p]] [to [principal \$p]] [capabilities] [over \"/\"] [assurance :t1] [signature \"runner-authz\"]]]]
    [?if [\$empty \$caps]
      [then [seeded \$root]]
      [else [seeded \$root [\$cxauthzstore:delegate \$az [delegation runner-caps [tenant \$t] [from [principal \$p]] [to [principal \$p]] [capabilities [?splice \$caps]] [over \"/\"] [assurance :t1] [signature \"runner-authz\"]]]]]]]]

[?def doc-by scope=private pure [returns any] (\$fs \$addr::string)
  [?to-sequence [?for [in \$f \$fs] [where [= [\$cx:hash \$f] \$addr]] [yield \$f]]]]

[; ── THE INSTANT a calendar document is driven from (flow.md §4.22, RULED:
   WF-24, 1358-e) — `cx flow serve`'s rule, verbatim, so a calendar flow is
   one law on both runners: flow keeps no clock, so every start, courier tick
   and delivered act of a document that names a `calendar=` carries this
   host's instant (`opts.at` on a start, the event's `at=` on an advance); a
   document with no calendar is driven exactly as before. ]
[?def has-cal scope=private pure [returns bool] (\$fl)
  [\$exists [\$cx:select \$fl \"//*[@calendar]\"]]]

[?def now scope=private impure [returns string] ()
  [\$string [\$time-now]]]

[?def at-opts scope=private impure [returns map] (\$fl \$o::map)
  [?if [\$has-cal \$fl] [then [\$map-put \$o \"at\" [\$now]]] [else \$o]]]

[?def tick-for scope=private impure [returns any] (\$fl)
  [?if [\$has-cal \$fl] [then [tick at=[\$now]]] [else ()]]]

[?def act-at scope=private impure [returns any] (\$fl \$a)
  [?if [or [not [\$has-cal \$fl]] [\$exists \$a@at]] [then \$a]
    [else [?let [= \$s [\$str-trim [\$cx:serialize \$a]]]
      [\$cx:parse [\$concat \"[act at=\\\"\" [\$now] \"\\\"\" [\$str-slice \$s 5 [\$str-length \$s]]]]]]]]

[?def no-doc scope=private pure [returns element] (\$addr::string)
  [err code='cx-err:CXER4965'
    message=[\$concat \"E_COORD_ARG_INVALID: this host holds no bound document at the address \" \$addr]]]

[; a webhook delivery IS the [args …] record (RULED: WF-31, flow.md §4.25). ]
[?def args-of scope=private pure [returns any] (\$text::string)
  [?let [= \$as [\$cx:select [\$cx:parse \$text] \"//args\"]]
    [?if [\$empty \$as]
      [then [err code='cx-err:CXER4965'
              message=\"E_COORD_ARG_INVALID: a delivery IS the [args …] record (flow.md §4.25) and this one carries none\"]]
      [else [\$first \$as]]]]]

[; a committed intent's payload (RULED: XAP-1a, flow.md §4.24): the fields of
   the committed act — [do 'ns/verb' [f v]…] starts with [args [f v]…], a
   fixed reading and no mapping language — else the entry's [args …] record. ]
[?def entry-args scope=private pure [returns any] (\$en)
  [?let [= \$ds [\$cx:select \$en \"//do\"]]
    [?if [not [\$empty \$ds]]
      [then [?let [= \$d [\$first \$ds]] [?element \"args\" [?splice \$d/*]]]]
      [else [?let [= \$as [\$cx:select \$en \"//args\"]]
        [?if [\$empty \$as]
          [then [err code='cx-err:CXER4965'
                  message=\"E_COORD_ARG_INVALID: a committed intent's payload is its act's fields — [do 'ns/verb' [f v]…] — or its [args …] record (flow.md §4.24), and this entry carries neither\"]]
          [else [\$first \$as]]]]]]]]

[?def err-text scope=private pure [returns string] (\$c \$m)
  [\$concat \"[err code=\" [\$string \$c] \" message=\" [\$string \$m] \"]\"]]

[; the run's opts: the host's base opts — the deployment context as the
   projected verbs' store slot and the runtime's authority store (X2) — with
   the resolver, the pinned document and the basis a step is admitted
   against (1265-WF-40b). ]
[?def with-run scope=private pure [returns map] (\$o::map \$e \$fl \$actor::string \$authority::string)
  [\$map-put [\$map-put [\$map-put [\$map-put \$o \"env\" \$e] \"flow\" \$fl] \"actor\" \$actor] \"authority\" \$authority]]

[; one start, with the nonce its own event derives; the binder is the actor,
   and the authority basis is the authority= of the row - the binder unless the
   row names a cap: basis (flow.md §4.24, §4.25, X2; RULED: SEED-1). ]
[?def start scope=private impure [returns element] (\$j \$e \$fs \$o::map \$b \$nonce::string \$args)
  [?let [= \$ds [\$doc-by \$fs [\$string \$b@addr]]]
    [?if [\$empty \$ds]
      [then [\$no-doc [\$string \$b@addr]]]
      [else [?let [= \$fl [\$first \$ds]]
        [\$cxflow:start \$j \$fl \$args
          [\$at-opts \$fl [\$map-put [\$with-run \$o \$e \$fl [\$string \$b@as] [\$string \$b@authority]] \"nonce\" \$nonce]]]]]]]]

[; schedule — the nonce is the OCCURRENCE INSTANT, in milliseconds. The
   event's payload is that instant (flow.md §4.24, cx-platform-flow#25): RFC
   3339 text in UTC, the run's `occurrence` argument when the flow's [args …]
   declaration names one, else the empty [args] — a fixed reading, never a
   mapping (§4.25), and `cx flow serve`'s verbatim. ]
[?def ms-iso scope=private pure [returns string] (\$ms::int)
  [?let [= \$d [\$time-add-seconds [\$time-datetime 1970 1 1 0 0 0] [\$idiv \$ms 1000]]]
    [= \$r [\$mod \$ms 1000]]
    [?if [= \$r 0] [then [\$time-format-iso8601 \$d]]
      [else [\$str-replace [\$time-format-iso8601 \$d] \"Z\" [\$concat \".\" [\$str-slice [\$string [+ 1000 \$r]] 2 4] \"Z\"]]]]]]

[?def declares-occ scope=private pure [returns bool] (\$ds)
  [?if [\$empty \$ds] [then false]
    [else [> [\$count [?to-sequence [?for [in \$c [\$first \$ds]/args/*] [where [= [\$name \$c] \"occurrence\"]] [yield \$c]]]] 0]]]]

[?def occ-args scope=private pure [returns element] (\$ds \$ms::int)
  [?if [\$declares-occ \$ds] [then [?element \"args\" [?element \"occurrence\" [\$ms-iso \$ms]]]] [else [args]]]]

[; a schedule payload the flow's declaration cannot take starts nothing
   (`start` refuses CXER4965), so the host SAYS so before the start — the
   start itself stays in tail position (cx-platform-flow#25). ]
[?def arg-names scope=private pure [returns any] (\$ds)
  [?if [\$empty \$ds] [then ()]
    [else [?to-sequence [?for [in \$c [\$first \$ds]/args/*] [yield [\$name \$c]]]]]]]

[?def warn-unfit scope=private impure [returns any] (\$fs \$b \$pay)
  [?let [= \$want [\$arg-names [\$doc-by \$fs [\$string \$b@addr]]]]
    [= \$have [?to-sequence [?for [in \$c \$pay/*] [yield [\$name \$c]]]]]
    [= \$miss [?to-sequence [?for [in \$w \$want] [where [not [\$exists [?to-sequence [?for [in \$h \$have] [where [= \$h \$w]] [yield \$h]]]]]] [yield \$w]]]]
    [?if [\$empty \$miss] [then ()]
      [else [\$cxlog:warn [\$concat \"cx-xap host: the schedule binding start=\" [\$string \$b@addr]
              \" starts no run: the flow requires [args\" [\$str-join [?for [in \$w \$miss] [yield [\$concat \" \" \$w]]] \"\"]
              \"] and a schedule's payload is its occurrence alone — declare [args [occurrence::string]] to read it (CXER4965, flow.md §4.24)\"]]]]]]

[?def tick-schedule scope=private impure [returns element] (\$j \$e \$fs \$o::map \$b)
  [?let [= \$ev [\$str-to-int [\$string \$b@every]]]
    [= \$at [\$str-to-int [\$string \$b@at]]]
    [= \$now [\$time-to-unix-ms [\$time-now]]]
    [= \$occ [- \$now [\$mod [- \$now \$at] \$ev]]]
    [= \$pay [\$occ-args [\$doc-by \$fs [\$string \$b@addr]] \$occ]]
    [= \$lg [\$warn-unfit \$fs \$b \$pay]]
    [\$start \$j \$e \$fs \$o \$b [\$string \$occ] \$pay]]]

[; intent — a journal consumer over a stream of the DEPLOYMENT's journal; the
   nonce is the committed intent's stream + seq. ]
[?def tick-intent-one scope=private impure [returns element] (\$j \$e \$fs \$o::map \$b \$stream::string \$en)
  [\$start \$j \$e \$fs \$o \$b [\$concat \$stream \":\" [\$string \$en@seq]] [\$entry-args \$en]]]

[; act= — a SELECTION, not a mapping (flow.md §4.24, RULED: AA-2): a row
   naming act= starts a run only for a committed entry whose do-form names
   that act — the entry's qualified intent name, the do-form's string (KIT-2)
   — and every other entry on the stream starts none; a row without act= is
   unchanged. `cx flow serve`'s reading, verbatim. ]
[?def entry-act scope=private pure [returns string] (\$en)
  [?let [= \$ds [\$cx:select \$en \"//do\"]]
    [?if [\$empty \$ds] [then \"\"] [else [\$string [\$first [\$first \$ds]/node()]]]]]]

[?def selects scope=private pure [returns bool] (\$b \$en)
  [?if [\$present \$b@act] [then [= [\$entry-act \$en] [\$string \$b@act]]] [else true]]]

[?def tick-intent scope=private impure [returns element] (\$j \$e \$fs \$o::map \$b)
  [?let [= \$s [\$string \$b@stream]]
    [ticked kind=intent n=[\$count [?to-sequence [?for [in \$en [\$cxjournal:since \$j 1 \$s]]
      [where [\$selects \$b \$en]]
      [yield [\$name [\$tick-intent-one \$j \$e \$fs \$o \$b \$s \$en]]]]]]]]]

[?def tick-one scope=private impure [returns any] (\$j \$e \$fs \$o::map \$b)
  [?match [\$string \$b@kind]
    [case \"schedule\" [\$tick-schedule \$j \$e \$fs \$o \$b]]
    [case \"intent\" [\$tick-intent \$j \$e \$fs \$o \$b]]
    [else ()]]]

[; ── the courier (RULED: WF-32): exactly rearm's pending [sched-intent …]
   fold; the runs this host started are carried by the ticks' re-issued
   starts, and nothing is enumerated through `fleet`. ]
[?def pending-fold scope=private pure [returns map] (\$acc::map \$xs)
  [?if [\$empty \$xs]
    [then \$acc]
    [else [?let [= \$x [\$first \$xs]]
      [= \$nm [\$string \$x/name]]
      [\$pending-fold
        [?if [= [\$string \$x/status] \"pending\"]
          [then [\$map-put \$acc \$nm \$nm]]
          [else [\$map-remove \$acc \$nm]]]
        [\$tail \$xs]]]]]]

[?def run-of scope=private pure [returns string] (\$nm::string)
  [?let [= \$i [\$str-rfind \$nm \":\"]]
    [?if [< \$i 2] [then \"\"] [else [\$str-slice \$nm 1 [- \$i 1]]]]]]

[?def courier-runs scope=private impure [returns any] (\$j)
  [?let [= \$ints [\$cx:select [\$cxjournal:since \$j 1 \"\"] \"//sched-intent\"]]
    [= \$pending [\$pending-fold {} \$ints]]
    [?to-sequence [?for [in \$nm [\$map-keys \$pending]]
      [where [\$str-starts-with [\$string \$nm] \"flow:\"]]
      [yield [\$run-of [\$string \$nm]]]]]]]

[; a run is advanced with ITS OWN pinned document and ITS OWN recorded
   basis, never a binding row's (RULED: 1265-PB-1, 1265-WF-40). ]
[?def advance-run scope=private impure [returns element] (\$j \$e \$fs \$o::map \$id::string)
  [?match [\$cxflow:status \$j \$id {}]
    [case [err @code=\$c] [skipped run=\$id reason=[\$string \$c]]]
    [else [?let [= \$rec [\$cxflow:status \$j \$id {}]]
      [= \$ds [\$doc-by \$fs [\$string \$rec@flow]]]
      [?if [\$empty \$ds]
        [then [skipped run=\$id reason=\"unbound-document\"]]
        [else [?match [\$cxflow:advance \$j \$id [\$tick-for [\$first \$ds]] [\$with-run \$o \$e [\$first \$ds] [\$string \$rec@actor] [\$string \$rec@authority]]]
          [case [err @code=\$c] [skipped run=\$id reason=[\$string \$c]]]
          [else [ticked run=\$id]]]]]]]]]

[?def courier scope=private impure [returns element] (\$j \$e \$fs \$o::map)
  [couriered n=[\$count [?to-sequence [?for [in \$id [\$courier-runs \$j]]
    [where [not [= \$id \"\"]]]
    [yield [\$name [\$advance-run \$j \$e \$fs \$o \$id]]]]]]]]

[; after a correlated act the run is DRIVEN ON under its own recorded basis
   until it parks or terminates (flow.md §4.6, §4.23; RULED: FW-1). ]
[?def drive-on scope=private impure [returns element] (\$j \$e \$o::map \$doc \$id::string \$rec \$n::int)
  [?if [< \$n 1] [then \$rec]
    [else [?let [= \$next [\$cxflow:advance \$j \$id [\$tick-for \$doc] [\$with-run \$o \$e \$doc [\$string \$rec@actor] [\$string \$rec@authority]]]]
      [?match \$next
        [case [err] \$rec]
        [else [?if [= [\$cx:hash \$next] [\$cx:hash \$rec]] [then \$next]
                [else [\$drive-on \$j \$e \$o \$doc \$id \$next [- \$n 1]]]]]]]]]]

[?def op-word scope=private pure [returns bool] (\$w::string)
  [\$str-contains \" cancel pause resume skip retry-now resolve \" [\$concat \" \" \$w \" \"]]]

[?def op-of scope=private pure [returns any] (\$text::string)
  [?match [\$cx:parse \$text]
    [case [err] ()]
    [else [?let [= \$d [\$cx:parse \$text]]
      [?if [not [\$str-starts-with [\$str-trim [\$cx:serialize \$d]] \"[\"]] [then ()]
        [else [?if [\$op-word [\$name \$d]] [then (\$d)] [else ()]]]]]]]]

[?def kid-of scope=private pure [returns any] (\$a \$n::string \$none)
  [?let [= \$ks [?to-sequence [?for [in \$k \$a/*] [where [= [\$name \$k] \$n]] [yield \$k]]]]
    [?if [\$empty \$ks] [then \$none] [else [\$first \$ks]]]]]

[; an OPERATOR ACT on a run (flow.md §4.21) — one call of the module verb of
   its name, under the ACT's own actor and authority. ]
[?def act-op scope=private impure [returns element] (\$j \$e \$fs \$o::map \$a)
  [?let [= \$id [\$string \$a@run]]
    [?match [\$cxflow:status \$j \$id {}]
      [case [err @code=\$c @message=\$m] [\$refused [\$err-text \$c \$m]]]
      [else [?let [= \$rec [\$cxflow:status \$j \$id {}]]
        [= \$ds [\$doc-by \$fs [\$string \$rec@flow]]]
        [?if [\$empty \$ds]
          [then [\$refused \"[err code=cx-err:CXER4956 message=E_COORD_RUN_NOT_FOUND: this host holds no bound document at the address this run pins]\"]]
          [else [?let [= \$ro [\$map-put [\$with-run \$o \$e [\$first \$ds] [\$string \$a@actor] [\$string \$a@authority]] \"at\" [\$time-now]]]
            [= \$why [\$kid-of \$a \"reason\" {}]]
            [= \$r [?match [\$name \$a]
                     [case \"cancel\"    [\$cxflow:cancel \$j \$id \$why \$ro]]
                     [case \"pause\"     [\$cxflow:pause \$j \$id \$why \$ro]]
                     [case \"resume\"    [\$cxflow:resume \$j \$id \$ro]]
                     [case \"skip\"      [\$cxflow:skip \$j \$id [\$string \$a@step] \$why \$ro]]
                     [case \"retry-now\" [\$cxflow:retry-now \$j \$id \$ro]]
                     [else              [\$cxflow:resolve \$j \$id [\$kid-of \$a \"resolution\" [resolution]] \$ro]]]]
            [?match \$r
              [case [err @code=\$c @message=\$m] [\$refused [\$err-text \$c \$m]]]
              [else [acted [\$cx:emit \$r]]]]]]]]]]]]

[; a CORRELATED ACT — [act run= step= …], the shape `advance` already takes;
   the run's own pinned document is the one it advances against. ]
[?def act-step scope=private impure [returns element] (\$j \$e \$fs \$o::map \$text::string)
  [?let [= \$acts [\$cx:select [\$cx:parse \$text] \"//act\"]]
    [?if [\$empty \$acts]
      [then [\$refused \"[err code=cx-err:CXER4965 message=E_COORD_ARG_INVALID: the reserved act path carries a correlated act [act run= step= …] or an operator act on the run]\"]]
      [else [?let [= \$a [\$first \$acts]]
        [= \$id [\$string \$a@run]]
        [?match [\$cxflow:status \$j \$id {}]
          [case [err @code=\$c @message=\$m] [\$refused [\$err-text \$c \$m]]]
          [else [?let [= \$rec [\$cxflow:status \$j \$id {}]]
            [= \$ds [\$doc-by \$fs [\$string \$rec@flow]]]
            [?if [\$empty \$ds]
              [then [\$refused \"[err code=cx-err:CXER4956 message=E_COORD_RUN_NOT_FOUND: this host holds no bound document at the address this run pins]\"]]
              [else [?let [= \$adv [\$cxflow:advance \$j \$id [\$act-at [\$first \$ds] \$a] [\$with-run \$o \$e [\$first \$ds] [\$string \$a@actor] [\$string \$a@authority]]]]
                [?match \$adv
                  [case [err @code=\$c @message=\$m] [\$refused [\$err-text \$c \$m]]]
                  [else [acted [\$cx:emit [\$drive-on \$j \$e \$o [\$first \$ds] \$id \$adv 256]]]]]]]]]]]]]]]]

[?def act scope=private impure [returns element] (\$j \$e \$fs \$o::map \$text::string)
  [?let [= \$ops [\$op-of \$text]]
    [?if [\$empty \$ops] [then [\$act-step \$j \$e \$fs \$o \$text]]
      [else [\$act-op \$j \$e \$fs \$o [\$first \$ops]]]]]]

[?def webhook-row scope=private pure [returns any] (\$bs \$path::string)
  [?to-sequence [?for [in \$b \$bs/*]
    [where [and [= [\$string \$b@kind] \"webhook\"] [= [\$string \$b@path] \$path]]]
    [yield \$b]]]]

[; a WEBHOOK delivery: the nonce is the delivery's content address, the
   bytes the [args …] record (RULED: WF-31) — the address of the RECORD the
   bytes spell, [\$cx:hash [\$cx:parse \$text]], as `cx flow serve` and
   `cx flow run` take it (cx-platform-flow#18). Hashing the text as a string
   (cx:hash takes a string as the string since cx-core-code #22) gave the host
   a different run id from serve's for the same delivery — ONE LAW, TWO
   RUNNERS diverged in test-flow-umbrella. ]
[?def hook scope=private impure [returns element] (\$j \$e \$fs \$o::map \$bs \$path::string \$text::string)
  [?let [= \$hits [\$webhook-row \$bs \$path]]
    [?if [\$empty \$hits]
      [then [\$refused \"[err code=cx-err:CXER4965 message=E_COORD_ARG_INVALID: this host declares no binding at that path]\"]]
      [else [?match [\$start \$j \$e \$fs \$o [\$first \$hits] [\$cx:hash [\$cx:parse \$text]] [\$args-of \$text]]
        [case [err @code=\$c @message=\$m] [\$refused [\$err-text \$c \$m]]]
        [else [started]]]]]]]

[; one posted delivery, performed on the courier's turn. The sender was
   answered 202 at enqueue, so a refusal here goes to the log sink — never
   dropped silently. ]
[; ── THE TENANT'S AUTOMATIONS (RULED: AA-5): the bindings the automation
   stream's fold holds live in a one-slot cell beside the document's own
   rows — `[automation-set [b …]… [flow …]…]`, a binding row per automation in
   force and every flow a publish added while the host ran (the ones folded
   at boot ride the bound documents) — and only the boot fiber touches it: a
   publish or a retire at /intent POSTS a delivery, and the turn applies it
   before it ticks. A retired automation starts nothing new; its flow stays,
   so an in-flight run keeps its pin (flow.md §4.10). ]
[?def peek-set scope=private impure [returns element] (\$ac)
  [?let [= \$x [\$first [?receive from=\$ac max=1 deadline=0]]]
        [= \$_s [?try-send \$x to=\$ac timeout=0ms]]
    \$x]]

[?def put-set scope=private impure [returns element] (\$ac \$x)
  [?let [= \$_r [?receive from=\$ac max=1 deadline=0]]
        [= \$_s [?try-send \$x to=\$ac timeout=0ms]]
    [automated bindings=[\$count [\$cx:select \$x \"b\"]]]]]

[?def add-automation scope=private pure [returns element] (\$s \$d)
  [?let [= \$nb [\$first [\$cx:select \$d \"b\"]]]
    [?element \"automation-set\"
      [?splice [?to-sequence [?for [in \$b [\$cx:select \$s \"b\"]] [where [not [= [\$string \$b@addr] [\$string \$nb@addr]]]] [yield \$b]]]]
      \$nb
      [?splice [\$cx:select \$s \"flow\"]]
      [?splice [\$cx:select \$d \"flow\"]]]]]

[?def drop-automation scope=private pure [returns element] (\$s \$addr::string)
  [?element \"automation-set\"
    [?splice [?to-sequence [?for [in \$b [\$cx:select \$s \"b\"]] [where [not [= [\$string \$b@addr] \$addr]]] [yield \$b]]]]
    [?splice [\$cx:select \$s \"flow\"]]]]

[; every document a run may pin: the bound documents and the automations' flows. ]
[?def all-docs scope=private impure [returns any] (\$fs \$ac)
  [?to-sequence [?concat \$fs [?to-sequence [?for [in \$f [\$cx:select [\$peek-set \$ac] \"flow\"]] [yield \$f]]]]]]

[?def deliver scope=private impure [returns element] (\$j \$e \$fs \$o::map \$bs \$ac \$d)
  [?match [\$string \$d@kind]
    [case \"automation\" [\$put-set \$ac [\$add-automation [\$peek-set \$ac] \$d]]]
    [case \"retire\" [\$put-set \$ac [\$drop-automation [\$peek-set \$ac] [\$string \$d@flow]]]]
    [else [?let [= \$text [\$string [\$text \$d/body]]]
                [= \$fs2 [\$all-docs \$fs \$ac]]
                [= \$out [?if [= [\$string \$d@kind] \"webhook\"]
                          [then [\$hook \$j \$e \$fs2 \$o \$bs [\$string \$d@path] \$text]]
                          [else [\$act \$j \$e \$fs2 \$o \$text]]]]
      [?if [= [\$name \$out] \"refused\"]
        [then [?let [= \$lg [\$cxlog:warn [\$concat \"cx-xap host: a \" [\$string \$d@kind] \" delivery at \" [\$string \$d@path] \" was refused: \" [\$string [\$text \$out]]]]] \$out]]
        [else \$out]]]]]]

[; the courier's TURN — deliveries first, then the binding ticks (the
   document's rows and the automations in force), then the WF-32 courier. It
   runs only on the boot fiber, at its safepoint. ]
[?def turn scope=private impure [returns element] (\$j \$e \$fs \$o::map \$bs \$ch \$ac)
  [?let [= \$ds [?receive from=\$ch max=256 deadline=0]]
        [= \$n [\$count [?to-sequence [?for [in \$d \$ds] [yield [\$name [\$deliver \$j \$e \$fs \$o \$bs \$ac \$d]]]]]]]
        [= \$as [\$peek-set \$ac]]
        [= \$fs2 [\$all-docs \$fs \$ac]]
        [= \$w [\$count [?to-sequence [?for [in \$b [?to-sequence [?concat [?to-sequence [?for [in \$x \$bs/*] [yield \$x]]] [\$cx:select \$as \"b\"]]]] [yield [\$tick-one \$j \$e \$fs2 \$o \$b]]]]]]
        [= \$c [\$string [\$courier \$j \$e \$fs2 \$o]@n]]
    [turned delivered=\$n bindings=\$w couriered=\$c]]]

[; ── THE AUTOMATIONS PLANE on the host (RULED: AA-4, AA-5, AA-6; ux.md
   P0-130): the law is cx-platform/ux's — the claim, the pick-lists, the
   server's fill → validate → simulate build, the stream's fold — and these
   are the host's calls into it. The reactor thread calls them: every one is
   pure but the append, which is the journal's own act under the session. ]
[?def claims-caps scope=public pure [returns any] (\$cmap \$claims)
  [\$cxux:claims-caps \$cmap \$claims]]

[?def publish scope=public pure [returns any] (\$cmd \$sks \$ctx::map)
  [?let [= \$hits [?to-sequence [?for [in \$s [\$cx:select \$sks \"skeleton\"]] [where [= [\$string [\$cx:hash \$s]] [\$string \$cmd@skeleton]]] [yield \$s]]]]
        [= \$sk [?if [\$empty \$hits] [then [skeleton]] [else [\$first \$hits]]]]
        [= \$r [\$cxux:automation-publish \$cmd \$sk \$ctx]]
    [?match \$r
      [case [err] \$r]
      [else [published \$r [\$cxux:automation-document \$sk \$r]]]]]]

[?def retire scope=public impure [returns any] (\$cmd \$j \$caps)
  [\$cxux:automation-retire \$cmd [\$cxjournal:since \$j 1 \"automations\"] \$caps]]

[?def append-entry scope=public impure [returns any] (\$j \$entry \$actor::string)
  [\$cxjournal:append \$j \$entry {stream: \"automations\" actor: \$actor authority: \$actor}]]

[?def automations-live scope=public impure [returns element] (\$j)
  [?element \"automations\" [?splice [\$cxux:automations [\$cxjournal:since \$j 1 \"automations\"]]]]]

[; post — the reactor thread's whole part: hand the delivery to the boot
   fiber's channel, never wait. A full channel refuses; nothing blocks. ]
[?def post scope=public impure [returns element] (\$ch \$d)
  [?try-send \$d to=\$ch timeout=0ms]]

[?def rearm-one scope=private impure [returns element] (\$j \$e \$o::map \$fl \$r)
  [\$cxflow:rearm \$j [\$with-run \$o \$e \$fl [\$string \$r@as] [\$string \$r@as]]]]

[; the boot [restore-report …]: the per-document reports summed, and an
   [orphan …] row for every pending timer NO bound document re-armed — a run
   that pinned a document the host does not hold (§6.3.1, flow.md §4.15). ]
[?def orphans-of scope=private pure [returns any] (\$r)
  [?to-sequence [?for [in \$x \$r/orphaned/orphan] [yield [\$string \$x@name]]]]]

[?def in-all scope=private pure [returns bool] (\$reps \$n::string)
  [\$empty [?to-sequence [?for [in \$r \$reps]
    [where [\$empty [?to-sequence [?for [in \$x [\$orphans-of \$r]] [where [= \$x \$n]] [yield \$x]]]]]
    [yield \$r]]]]]

[?def sum-rearmed scope=private pure [returns int] (\$reps)
  [?reduce [?to-sequence [?for [in \$r \$reps] [yield [\$str-to-int [\$string \$r@rearmed]]]]] [using [+ _ _]] [init 0]]]

[?def sum-skipped scope=private pure [returns int] (\$reps)
  [?reduce [?to-sequence [?for [in \$r \$reps] [yield [\$str-to-int [\$string \$r@skipped]]]]] [using [+ _ _]] [init 0]]]

[?def boot-report scope=private pure [returns element] (\$reps)
  [?let [= \$common [?to-sequence [?for [in \$n [\$orphans-of [\$first \$reps]]] [where [\$in-all \$reps \$n]] [yield \$n]]]]
        [= \$rows [?to-sequence [?for [in \$n \$common] [yield [orphan name=\$n]]]]]
    [?element \"restore-report\"
      [?attr \"rearmed\" [\$sum-rearmed \$reps]] [?attr \"skipped\" [\$sum-skipped \$reps]] [?attr \"orphaned\" [\$count \$common]]
      [?splice [?if [\$empty \$common] [then ()] [else ([orphaned [?splice \$rows]])]]]]]]

[; ── THE CROSS-COMPANY PROFILE, the host's half (RULED: XCO-3, XCO-4; flow.md
   §4.12b; composition.md S-42). The runner never holds a session: the HOST
   opens one per counterparty a bound document delegates to and presents it
   as the resolver's [peer …] row; the runner emits through its [fn …]. ]

[; the DIDs the bound documents delegate to — every `to=peer:did:…`. ]
[?def peer-dids scope=private pure [returns any] (\$docs)
  [\$distinct [?to-sequence [?for [in \$s [\$cx:select \$docs \"bound//step\"]]
    [where [\$str-starts-with [\$string \$s@to] \"peer:did:\"]]
    [yield [\$str-slice [\$string \$s@to] 6 [\$str-length [\$string \$s@to]]]]]]]]

[; a did:web's domain — its method-specific id up to the first path colon,
   a port percent-encoded as the DID spells it. ]
[?def web-domain scope=private pure [returns string] (\$did::string)
  [\$first [\$str-split [\$str-slice \$did 9 [\$str-length \$did]] \":\"]]]

[?def trusted scope=private pure [returns bool] (\$did::string \$trust)
  [> [\$count [?to-sequence [?for [in \$d \$trust/domain] [where [= [\$str-trim [\$string \$d]] [\$web-domain \$did]]] [yield \$d]]]] 0]]

[; the XSP v1 frame codec on the SSE+POST binding (xsp.md §4.1): base64 of
   the frame bytes. ]
[?def wrap scope=private pure [returns string] (\$type::string \$stream::string \$me::string \$m)
  [\$cxbytes:to-base64 [\$cxxsp:encode [?element \"frame\" [?attr \"type\" \$type] [?attr \"stream\" \$stream]
    [?attr [?if [= \$me \"\"] [then ()] [else \"principal\"]] \$me] [?element \"payload\" \$m]]]]]

[?def unwrap scope=private pure [returns any] (\$b64::string)
  [\$first [\$cx:select [\$cxxsp:decode [\$cxbytes:from-base64 [\$str-trim \$b64]]] \"//payload/*\"]]]

[; the next strictly increasing counter of a session (§4.8 rule 2): the cell
   is a one-slot channel holding the last one used, and only the boot fiber
   — the courier — ever takes from it. ]
[?def next-counter scope=private impure [returns int] (\$cell)
  [?let [= \$n [+ 1 [\$first [?receive from=\$cell max=1 deadline=0]]]]
        [= \$_s [?try-send \$n to=\$cell timeout=0ms]]
    \$n]]

[?def proven scope=private impure [returns map] (\$chan::string \$pk \$cell \$body::string)
  [?let [= \$n [\$next-counter \$cell]]
    {XSP-Channel: \$chan, XSP-Counter: [\$string \$n],
     XSP-Proof: [\$cxbytes:to-base64 [\$cxauth:proof \$pk \$n [\$cxbytes:from-string-utf8 \$body]]]}]]

[; the carriage of ONE delegated intent over the session (flow.md §4.12b):
   an XSP request frame under the session principal, POSTed to the
   counterparty's reserved act path with the §4.8 possession proof over its
   own body; the answer is the counterparty's signed [step-ack …] on the same
   exchange, or its refusal as the [err …] it sent. ]
[?def carry scope=public impure [returns any] (\$url::string \$chan::string \$pk \$cell \$me::string \$intent)
  [?let [= \$body [\$wrap \"request\" \"1\" \$me \$intent]]
        [= \$r [\$cxhc:post [\$concat \$url \"/.cx/flow/act\"] \$body {timeout: 10s, headers: [\$proven \$chan \$pk \$cell \$body]}]]
    [?if [= [\$cxhc:status \$r] 200]
      [then [\$unwrap [\$cxhc:body-text \$r]]]
      [else [?let [= \$d [\$cx:parse [\$cxhc:body-text \$r]]]
        [?match \$d
          [case [err] \$d]
          [else [err code='cx-err:CXER4962' message=[\$concat \"E_COORD_PEER_UNNEGOTIATED: the counterparty answered the delegated intent HTTP \" [\$string [\$cxhc:status \$r]] \": \" [\$cxhc:body-text \$r]]]]]]]]]]

[; the counterparty's composed grammar, fetched over the session (GET
   /grammar proves the empty body): ONE [act …] row per verb, resolved as ρ
   resolves over ITS grammar — the name, and the verb row's own content
   address. A delegated act performs nothing here, so the row carries no [fn]. ]
[?def grammar-rows scope=private impure [returns any] (\$url::string \$chan::string \$pk \$cell)
  [?let [= \$r [\$cxhc:get [\$concat \$url \"/grammar\"] {timeout: 5s, headers: [\$proven \$chan \$pk \$cell \"\"]}]]
    [?if [not [= [\$cxhc:status \$r] 200]] [then ()]
      [else [?to-sequence [?for [in \$v [\$cx:select [\$cx:parse [\$cxhc:body-text \$r]] \"//verbs/verb\"]]
        [yield [act name=[\$string \$v@name] resolved=[\$cx:hash \$v]]]]]]]]]

[; M3 under the host's own identity: its seed, or its handle-held key
   resolved for this one signature (RULED: XCO-5, SEC-1). ]
[?def prove-as scope=private impure [returns element] (\$ident::map \$m1 \$m2 \$opts::map)
  [?if [\$map-contains \$ident \"handle\"]
    [then [\$cxsecrets:with-resolved [\$map-get \$ident \"keystore\"] [\$string [\$map-get \$ident \"handle\"]] \"cx-platform/xap\"
            [?fn (\$k) [\$cxauth:prove \$m1 \$m2 [\$map-put \$opts \"key\" \$k]]]]]
    [else [\$cxauth:prove \$m1 \$m2 [\$map-put \$opts \"key\" [\$map-get \$ident \"seed\"]]]]]]

[?def refused scope=private pure [returns element] (\$did::string \$why::string)
  [peer-refused did=\$did reason=\$why]]

[; the verification method's multikey → its 32-byte Ed25519 key: base58btc
   after the `z`, the two-byte ed25519-pub multicodec prefix dropped. ]
[?def multikey-bytes scope=private pure [returns any] (\$mk::string)
  [?let [= \$raw [\$cxbytes:from-base58 [\$str-slice \$mk 2 [\$str-length \$mk]]]]
    [\$cxbytes:slice \$raw 2 [\$cxbytes:length \$raw]]]]

[?def endpoint-of scope=private pure [returns string] (\$src)
  [?let [= \$es [?to-sequence [?for [in \$s [\$map-get \$src \"service\"]] [where [= [\$string [\$map-get \$s \"type\"]] \"XAPStreamEndpoint\"]] [yield [\$string [\$map-get \$s \"serviceEndpoint\"]]]]]]
    [?if [\$empty \$es] [then \"\"] [else [\$first \$es]]]]]

[; the XSP-AUTH attach, initiator side (xap_identity_model.md §4, §4.12's
   `/attach` binding), against the endpoint the document names, the M2
   signature verified under the key the document publishes. ]
[?def attach-peer scope=private impure [returns element] (\$did::string \$doc \$ident::map)
  [?let [= \$src [\$first [\$cx:select \$doc \"source/node()\"]]]
        [= \$vm [\$first [\$map-get \$src \"verificationMethod\"]]]
        [= \$url [\$endpoint-of \$src]]
    [?if [= \$url \"\"]
      [then [\$refused \$did \"its document names no XAPStreamEndpoint service — the endpoint an attach is made to (xap_identity_model.md §2.3)\"]]
      [else [\$attach-at \$did \$url [\$string [\$map-get \$vm \"id\"]] [\$string [\$map-get \$vm \"publicKeyMultibase\"]] \$src \$ident]]]]]

[?def attach-at scope=private impure [returns element] (\$did::string \$url::string \$kid::string \$key::string \$src \$ident::map)
  [?let [= \$me [\$string [\$map-get \$ident \"did\"]]]
        [= \$ek [\$cxcrypto:x25519-keypair]]
        [= \$n-i [\$cxcrypto:x25519-keypair]@private]
        [= \$m1 [\$cxauth:hello {did: \$me, nonce: \$n-i, eph: \$ek@public, endpoint: \$url, offer-profiles: \"xap\", offer-features: \"flow\"}]]
        [= \$r1 [\$cxhc:post [\$concat \$url \"/attach\"] [\$wrap \"request\" \"0\" \$me \$m1] {timeout: 5s}]]
    [?if [not [= [\$cxhc:status \$r1] 200]]
      [then [\$refused \$did [\$concat \"the XSP-AUTH attach at \" \$url \" answered M1 with HTTP \" [\$string [\$cxhc:status \$r1]] \": \" [\$cxhc:body-text \$r1]]]]
      [else [?let [= \$chan [\$string [\$cxhc:header \$r1 \"XSP-Channel\"]@value]]
                  [= \$m2 [\$unwrap [\$cxhc:body-text \$r1]]]
                  [= \$m3 [\$prove-as \$ident \$m1 \$m2 {eph-priv: \$ek@private, responder-key: [\$multikey-bytes \$key], attach: [attach [session mirror]]}]]
        [?match \$m3
          [case [err] [\$refused \$did [\$concat \"M2 from \" \$url \" does not verify under the key its document publishes: \" [\$string \$m3@code] \" \" [\$string \$m3@message]]]]
          [else [?let [= \$r2 [\$cxhc:post [\$concat \$url \"/attach\"] [\$wrap \"request\" \"0\" \$me \$m3] {timeout: 5s, headers: {XSP-Channel: \$chan}}]]
            [?if [not [= [\$cxhc:status \$r2] 200]]
              [then [\$refused \$did [\$concat \"the XSP-AUTH attach at \" \$url \" answered M3 with HTTP \" [\$string [\$cxhc:status \$r2]] \": \" [\$cxhc:body-text \$r2]]]]
              [else [?let [= \$est [\$cxauth:finish \$m1 \$m2 [\$unwrap [\$cxhc:body-text \$r2]] {eph-priv: \$ek@private}]]
                [?match \$est
                  [case [err] [\$refused \$did [\$concat \"the XSP-AUTH attach at \" \$url \" did not finish: \" [\$string \$est@code] \" \" [\$string \$est@message]]]]
                  [else [\$peer-row \$did \$url \$kid \$key \$src \$me \$ek@private \$n-i \$m2 \$est]]]]]]]]]]]]]]

[?def peer-row scope=private impure [returns element] (\$did::string \$url::string \$kid::string \$key::string \$src \$me::string \$eph-priv \$n-i \$m2 \$est)
  [?let [= \$keys [\$cxauth:keys \$eph-priv [\$first [\$cx:select \$m2 \"eph/node()\"]] \$n-i [\$first [\$cx:select \$m2 \"nonce/node()\"]]]]
        [= \$pk [\$first [\$cx:select \$keys \"proof-i/node()\"]]]
        [= \$chan [\$string \$est@chan-id]]
        [= \$cell [?channel name=[\$concat \"xap-peer-\" \$chan] buffer=1]]
        [= \$_c [?try-send 0 to=\$cell timeout=0ms]]
        [= \$row [?element \"xsp-auth-established\"
                  [?attr \"responder\" [\$string \$est@responder]] [?attr \"chan-id\" \$chan]
                  [?attr \"kid\" \$kid] [?attr \"key\" \$key] [?attr \"doc-hash\" [\$cx:hash \$src]] [?attr \"resolved-at\" [\$string [\$time-now]]]
                  [?splice \$est/*]]]
        [= \$acts [\$grammar-rows \$url \$chan \$pk \$cell]]
    [peer-open did=\$did [peer \$row [fn [?fn (\$intent) [\$carry \$url \$chan \$pk \$cell \$me \$intent]]]] [?splice \$acts]]]]

[?def open-peer scope=private impure [returns element] (\$did::string \$ident::map \$trust)
  [?if [not [\$map-contains \$ident \"did\"]]
    [then [\$refused \$did \"the deployment holds no [host-auth [identity …]] to attach under — a delegated intent rides an authenticated session (flow.md §4.12b)\"]]
    [else [?if [not [\$str-starts-with \$did \"did:web:\"]]
      [then [\$refused \$did \"a self-describing DID carries no document, so nothing names the endpoint to attach to — the host dials a did:web (xap_identity_model.md §2.3, §3.4; RULED: XCO-4)\"]]
      [else [?if [not [\$trusted \$did \$trust]]
        [then [\$refused \$did [\$concat \"its domain `\" [\$web-domain \$did] \"` is not on the deployment's [runtime [trust-domains …]] — an initiator dials only the domains it pins (xap_identity_model.md §3.2; RULED: XCO-4)\"]]]
        [else [?let [= \$doc [\$cxdidweb:resolve \$did]]
          [?match \$doc
            [case [err] [\$refused \$did [\$concat \"did:web resolve: \" [\$string \$doc@code] \" \" [\$string \$doc@message]]]]
            [else [\$attach-peer \$did \$doc \$ident]]]]]]]]]]]

[?def open-peers scope=public impure [returns element] (\$docs \$ident::map \$trust)
  [peers [?splice [?for [in \$d [\$peer-dids \$docs]]
    [yield [?let [= \$r [\$open-peer \$d \$ident \$trust]]
      [?match \$r
        [case [err] [peer-refused did=\$d reason=[\$concat [\$string \$r@code] \" \" [\$string \$r@message]]]]
        [else \$r]]]]]]]]

[; ── the COUNTERPARTY's acknowledgment (RULED: XCO-3): what THIS host did,
   at ITS locator — the newest entry the session principal committed on the
   intent stream — signed as a `:t1` claim. A refused act is a `:failed`
   claim with no locator. ]
[?def last-of scope=private pure [returns any] (\$xs)
  [?reduce \$xs [using [?fn (\$a \$b) \$b]] [init ()]]]

[?def locate scope=private impure [returns any] (\$j \$stream::string \$actor::string)
  [?let [= \$es [?to-sequence [?for [in \$en [\$cxjournal:since \$j 1 \$stream]] [where [= [\$string \$en@actor] \$actor]] [yield \$en]]]]
    [?if [\$empty \$es] [then ()]
      [else [?let [= \$en [\$last-of \$es]]
        ([effect stream=\$stream seq=\$en@seq hash=[\$string \$en@hash]])]]]]]

[?def claim scope=public impure [returns element] (\$j \$stream::string \$intent \$actor::string \$me::string \$ok::bool)
  [?let [= \$loc [?if \$ok [then [\$locate \$j \$stream \$actor]] [else ()]]]
        [= \$done [> [\$count \$loc] 0]]
    [?element \"step-ack\" [?attr \"run\" [\$string \$intent@run]] [?attr \"step\" [\$string \$intent@step]]
      [?attr \"status\" [?if \$done [then :done] [else :failed]]]
      [?splice \$loc]
      [?splice [?to-sequence [?for [in \$a \$intent/acted-on] [yield \$a]]]]
      [by \$me] [tier :t1]]]]

[; vc.md §4's preimage, flow's own: the canonical bytes of the claim. ]
[?def preimage scope=public pure [returns any] (\$claim)
  [\$cxbytes:from-string-utf8 [\$format-canonical \$claim]]]

[?def signed scope=public pure [returns element] (\$claim \$sig)
  [?element \"step-ack\" [?attr \"run\" [\$string \$claim@run]] [?attr \"step\" [\$string \$claim@step]] [?attr \"status\" \$claim@status]
    [?splice \$claim/*] [signature suite=ed25519 [\$concat \"z\" [\$cxbytes:to-base58 \$sig]]]]]
"
