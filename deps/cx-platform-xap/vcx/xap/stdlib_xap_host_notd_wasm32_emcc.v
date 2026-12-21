@[has_globals]
module xap

import fabric {
	// cx-platform-fabric, vcx/fabric/ (module fabric) since fabric's split (RULED: RS-24)
	fab_remote_url_is_remote,
}

import store
import cxnet
import code {
	xsp_stdlib_builtin,
	bus_str,
	el_attr_str,
	map_get_node,
	mk_attr,
	mk_elem,
	Frame,
	frame_child_of_map,
	Closure,
	ClosureTable,
	MatchEnv,
	ProgramState,
	bytes_stdlib_builtin,
	cap_guard,
	caps_thread_pop_net_denies,
	caps_thread_push_net_denies,
	invoke_closure,
	load_module,
	mk_closure_sentinel,
	mk_err,
	register_module_members,
	render_canonical,
	resolve_closure,
	Scope,
}
import xsp {
	xsp_auth_stdlib_builtin,
}

// stdlib_xap_host_notd_wasm32_emcc.v — the deployment host (`[$xap:host]`),
// distribution spec §6.3: a XAP server is data plus adapters.
//
// The host boots a COMPLETE XAP from its deployment document: acquire every
// pinned feature from the CX_REGISTRY-bound store (fail closed — a pin
// mismatch or failed §3 verification refuses to boot), compose the grammar
// (W1–W6 at load), load each feature's §1.2 contract module from its verified
// tree, attach the grammar + the document's runtime bindings to a runtime
// ([$xap:run] semantics), translate the deployment's [roles] ladder + each
// spec's [governance] grants + the [agents] capability/autonomy rows into
// runtime dials, and serve the standard surface. Deployment-specific transport
// lives in OPTS adapters (extra routes, an actor-resolution hook) that register
// ONTO the host — they never fork it.
//
// The durable plane is DATA, not opts (#982, RULED: CO-9): the document's
// [runtime …] block declares journal / sources / resolver / log-reduce / bounds, and
// [principals [deriver …]] declares the derived nouns' producers. Both compile
// into the same run opts [$xap:run] already validates — see
// xap_host_runtime_bindings below.
//
// Routes (the standard surface):
//   GET  /grammar      → the composed [grammar …] projection (application/cx)
//   GET  /features     → [features [feature name= version=]*] (from the pins)
//   GET  /surface      → [surface <every contract readout>]
//   GET  /surface/<f>  → the feature's contract readout
//   POST /intent       → envelope-decode → the act [do …] (bare or in [event actor= focus= …]) → ρ-resolve →
//                        runtime emit (PEP; N-COMPOSE-2; the act journaled whole) → contract apply over the committed act →
//                        [ack …]; refusals name unknown-verb / ambiguous
//                        (+candidates) / the PEP denial
//   GET  /stream       → held-open SSE; one named `event: <feature>` frame
//                        (the fresh readout) per admitted act
//   <adapter routes>   → OPTS.routes closures ([request …] → [response …])
//
// Compiles only on the native build (the `_notd_wasm32_emcc` suffix), like
// the serve bridge it extends.

import cx
import os
import time

// one pinned, verified, loaded feature — a row of the feature→package map the
// host builds at boot (RULED: FDISP-1): `name` is the FEATURE, read off the
// feature document the package carries, and `pkg` the package that carries
// it. A package carrying several features gives one row per feature
// (KIT4-2), and a package's name stays free of its features' names.
struct XapHostFeat {
	name    string
	pkg     string // the package carrying the feature (its manifest name)
	version string // the package's version
	mhash   string // manifest Tier-1 hash (the pin)
	// the acquired `[feature …]` document — §6.3 step 1's fulfilment check asks
	// it whether the feature declares a `[source]` of its own (RULED: 1359-a).
	spec cx.Element
mut:
	// tree carries <name>.cx → contract module loaded. A kit feature adopts the
	// SELECTED fulfilment's module (§6 dispatch; RULED: 1359-a), so this is
	// written once more after the selection is bound.
	has_code bool
}

// one verified fulfilment package, as §6.3 step 1 acquired it.
struct XapHostFulfil {
	spec     cx.Element
	tree     cx.Element
	version  string
	mhash    string
	has_code bool
}

@[heap]
struct XapHost {
mut:
	rt_id    int
	// #1210 (RULED: HC-1): the DEPLOYMENT CONTEXT every §1.2 contract entry
	// point receives — `[host tenant= [store <handle>] [journal <handle>
	// stream=]]`, built once at boot (xap_host_context below). It replaces the
	// bare OPTS.store handle the entry points used to take: same position,
	// same arity, the store handle now a child.
	ctx      cx.Node
	feats    []XapHostFeat
	envelope string            // '' = raw application/cx intents; 'xsp' = b64+XSP frames
	routes   map[string]cx.Node // adapter routes: exact path → closure value
	actor    cx.Node            // resolve-actor closure (OPTS), or empty element
	has_actor bool
	// the boot env's closure/binding tables — the feature contract closures
	// (<f>:readout, <f>:apply) live here. A push/render from ANY caller (a
	// deployment worker on another thread) must render through THIS env, not
	// the caller's, or the contract closures are absent (empty readouts).
	// Captured at boot, mirroring the listener's enclosing_* snapshot.
	henv_bindings map[string]cx.Node
	henv_closures ClosureTable
	henv_dyn      []cx.MapEntry
	henv_state    &ProgramState = unsafe { nil }
	// the boot env's program scope: since cx-private#1934 a [?lib] or a
	// registered driver / contract module is an import ALIAS of this scope, not
	// a copy in henv_closures, so the render env reads `<f>:readout` through it
	// (cx-platform-xap#32)
	henv_scope    &Scope = unsafe { nil }
	// §4.12 (issue #394): the deployment's [auth] block, parsed at boot — the
	// host as XSP-AUTH responder. has_auth=false ⇒ prior behavior verbatim.
	auth     &XapHostAuth = unsafe { nil }
	has_auth bool
	// RULED: XAP-1a, XAP-1b — the flow runner this deployment embeds through its
	// [on …] rows (stdlib_xap_host_flow_notd_wasm32_emcc.v); has_flow=false ⇒ a
	// deployment with no flow rows, byte-for-byte the prior host.
	flow     XapHostFlow
	has_flow bool
	// RULED: SYNC-6 — the deployment's [sync source= every=|cron=] sources, each
	// opened at the binding boot and armed at the ARM point
	// (stdlib_xap_host_sync_notd_wasm32_emcc.v); none ⇒ the prior host verbatim.
	syncs       []XapHostSync
	// cx-private#1735 item 1 (RULED: STREAM-1) — the bound features' kind=webhook
	// gateway routes this host MOUNTS, by route (stdlib_xap_host_webhook_*.v).
	hooks       map[string]XapHostHook
	hook_prefix string
	sync_prefix string
	// cx-private#747 (RULED: CK-10) — per feature, the hosts bound to every
	// OTHER feature's gateways: the scoped net denies each of its contract
	// calls runs under (xap_host_feature_net_denies; computed at the binding
	// boot, so empty for a deployment with no [connectors] rows).
	feat_net_denies map[string][]string
}

__global (
	xap_hosts map[int]&XapHost
)

// ── boot ─────────────────────────────────────────────────────────────────────

// ── §6.3 step 1 — the fulfilment check and the acquisition it shares ────────
//
// The fourth of the kit ↔ fulfilment binding's four checks (RULED: 1359-a; its
// three compose-time siblings are `xap_grammar_composition.md` §4.3b and run in
// `xap_gc_fulfilment_checks`). It lives HERE rather than at the compose gate
// because it is a fact about a DEPLOYMENT: `[$xap:compose]` receives ordinary
// feature documents and cannot see a selection that was never made.

// xap_host_acquire runs one row's fetch → pin cross-check → §3 verify → tree →
// spec chain. It is shared by the `[feature]` rows and the `[fulfilment]` rows
// because a fulfilment is hash-pinned by install exactly as a feature is: what
// stands behind a contract is verified to the same depth as the contract.
struct XapHostAcq {
	tree cx.Element
	spec cx.Element
	// every `*.feature.cxd` document the package carries, in tree order — a
	// package may carry several features (RULED: FDISP-1, KIT4-2); `spec` is
	// the first, the one a `[fulfilment]` row reads.
	specs    []cx.Element
	has_code bool
}

fn xap_host_acquire(regsh cx.Node, kind string, name string, version string, mhash string, thash string) (XapHostAcq, cx.Node, bool) {
	mdoc := xd_store('store-get-doc', [regsh, xap_str(mhash)])
	m := xd_elem_of(mdoc, 'package') or {
		return XapHostAcq{}, mk_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: no manifest at pinned hash for "${name}@${version}"'), false
	}
	if el_attr_str(m, 'name') != name || el_attr_str(m, 'version') != version
		|| el_attr_str(m, 'hash') != thash {
		return XapHostAcq{}, mk_err('cx-err:CXER4888', 'E_XAP_PKG_PIN_MISMATCH: manifest at pin is ${el_attr_str(m, 'name')}@${el_attr_str(m, 'version')} (tree ${el_attr_str(m, 'hash')}); the deployment ${kind} row says ${name}@${version} (tree ${thash})'), false
	}
	// the row pins the manifest by hash: the pin is the publisher anchor
	// (cx-platform-xap#33, DESIGN-33 §2), checked by re-hashing what came back.
	if herr := xap_pkg_check_pinned_hash(m, mhash) {
		return XapHostAcq{}, herr, false
	}
	empty_opts := cx.mk_empty_map()
	mut walk := XapPkgWalk{}
	verified := xap_pkg_verified_manifest(regsh, m, empty_opts, XapPkgAnchor{ by_hash: true }, mut
		walk) or {
		return XapHostAcq{}, mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: verify chain errored for "${name}@${version}"'), false
	}
	if xd_is_err(verified) {
		return XapHostAcq{}, verified, false
	}
	tree := xap_pkg_tree_of(regsh, m) or {
		return XapHostAcq{}, mk_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content tree absent for "${name}@${version}"'), false
	}
	spec := xap_pkg_feature_doc(tree) or {
		return XapHostAcq{}, mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: "${name}@${version}" carries no feature spec layer'), false
	}
	// §1.2 runtime contract — REFUSE AT ENABLE, not at read (RULED:
	// 1195-a). Before has_code is consulted below, ask the manifest the
	// question the install gate asks. Without this the next line is the
	// whole bug of #1195: a feature whose module basename differs from its
	// name yields has_code=false, the module-load loop is skipped,
	// '<f>:readout' is never registered, and xap_host_readout serves the
	// bare [readout feature=…] wrapper — indistinguishable from a feature
	// that correctly has nothing to show — for the life of the deployment.
	// A host that cannot serve a feature's declared surface does not boot
	// it, exactly as it fails closed at every other acquisition stage.
	if cerr := xap_pkg_contract_check(tree, m) {
		return XapHostAcq{}, cerr, false
	}
	return XapHostAcq{
		tree:     tree
		spec:     spec
		specs:    xap_pkg_feature_docs(tree)
		has_code: xap_pkg_has_entry(tree, '${name}.cx')
	}, cx.mk_element(cx.Element{}), true
}

// xap_host_acquire_vocab — §6.3 step 2 (composition spec §4.14; RULED:
// STREAM-1, cx-private#1199): one INSTALLED [vocabulary] row through the
// step-1 chain a [feature] row takes — fetch BY manifest hash, cross-check the
// row, kind=vocabulary, the §3 verification, the pinned tree — and the one
// valid vocabulary document it seals.
fn xap_host_acquire_vocab(regsh cx.Node, row cx.Element) (cx.Element, cx.Node, bool) {
	name := el_attr_str(row, 'name')
	version := el_attr_str(row, 'version')
	mhash := el_attr_str(row, 'manifest')
	thash := el_attr_str(row, 'hash')
	if name == '' || version == '' || mhash == '' || thash == '' {
		return cx.Element{}, mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: [vocabulary] row "${name}" is in the AUTHORED form — a host boots the INSTALLED form, which carries name/version/manifest/hash. Install it first: `[\$xap:pkg-install <xap> <store> "<name>@<version>"]` (distribution spec §6.3).'), false
	}
	mdoc := xd_store('store-get-doc', [regsh, xap_str(mhash)])
	m := xd_elem_of(mdoc, 'package') or {
		return cx.Element{}, mk_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: no manifest at pinned hash for vocabulary "${name}@${version}"'), false
	}
	if el_attr_str(m, 'name') != name || el_attr_str(m, 'version') != version
		|| el_attr_str(m, 'hash') != thash || xap_pkg_kind_of(m) != 'vocabulary' {
		return cx.Element{}, mk_err('cx-err:CXER4888', 'E_XAP_PKG_PIN_MISMATCH: manifest at pin is ${el_attr_str(m, 'name')}@${el_attr_str(m, 'version')} kind=${xap_pkg_kind_of(m)} (tree ${el_attr_str(m, 'hash')}); the deployment vocabulary row says ${name}@${version} (tree ${thash})'), false
	}
	if herr := xap_pkg_check_pinned_hash(m, mhash) {
		return cx.Element{}, herr, false
	}
	mut walk := XapPkgWalk{}
	verified := xap_pkg_verified_manifest(regsh, m, cx.mk_empty_map(), XapPkgAnchor{ by_hash: true }, mut
		walk) or {
		return cx.Element{}, mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: verify chain errored for vocabulary "${name}@${version}"'), false
	}
	if xd_is_err(verified) {
		return cx.Element{}, verified, false
	}
	if gerr := xap_pkg_gate_vocabulary(regsh, m) {
		return cx.Element{}, gerr, false
	}
	tree := xap_pkg_tree_of(regsh, m) or {
		return cx.Element{}, mk_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content tree absent for vocabulary "${name}@${version}"'), false
	}
	_, doc := xap_pkg_vocab_of_tree(tree, m) or {
		return cx.Element{}, mk_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: ${err.msg()}'), false
	}
	return doc, cx.mk_element(cx.Element{}), true
}

// xap_host_declares_source — does this feature document serve itself? A
// `[source …]` block is the feature's own runtime binding, so a document that
// carries one is nobody's contract and needs no fulfilment.
fn xap_host_declares_source(spec cx.Element) bool {
	if _ := xap_gc_child(spec, 'source') {
		return true
	}
	return false
}

// xap_host_stands_behind — does any `[fulfilment]` row of the selection stand
// behind this kit feature? `features='*'` stands behind every contract the
// package claims; PASS A (before acquisition) cannot ask the package what it
// claims, so it reads `*` as standing behind any named feature and leaves the
// exact question to pass B.
fn xap_host_stands_behind(fulfil_rows []cx.Element, name string, pre bool, fulfils map[string]XapHostFulfil) bool {
	for row in fulfil_rows {
		fs := el_attr_str(row, 'features')
		if fs == '*' {
			if pre {
				return true
			}
			for k in xap_host_fulfilled_names(row, fulfils) {
				if k == name {
					return true
				}
			}
			continue
		}
		if name in xap_gc_split_names(fs) {
			return true
		}
	}
	return false
}

// xap_host_fulfilled_names — the kit features one `[fulfilment]` row stands
// behind: its `features=` list, or, for `*`, every contract the selected
// package's document claims with a `[fulfils feature=…]` row.
fn xap_host_fulfilled_names(row cx.Element, fulfils map[string]XapHostFulfil) []string {
	fs := el_attr_str(row, 'features')
	if fs != '*' {
		return xap_gc_split_names(fs)
	}
	pkg := el_attr_str(row, 'package')
	ff := fulfils[pkg] or { return []string{} }
	mut out := []string{}
	for c in xap_gc_children(ff.spec, 'fulfils') {
		n := el_attr_str(c, 'feature')
		if n != '' {
			out << n
		}
	}
	return out
}

// xap_host_unfulfilled raises CXER4906 naming EVERY kit feature left with
// neither a runtime module of its own nor a selected fulfilment — report-every,
// never the first. `pre` selects the pass: pass A (before acquisition) knows
// only the deployment document, so it judges a row that names no package and
// carries no pin — a row that can acquire no module at all; pass B judges every
// acquired document through `moduleless`.
fn xap_host_unfulfilled(rows []cx.Element, fulfil_rows []cx.Element, moduleless map[string]bool, fulfils map[string]XapHostFulfil, pre bool) ?cx.Node {
	if fulfil_rows.len == 0 {
		// MEASURED, and the boundary of the check (RULED: 1359-a's check 4 is
		// about a KIT feature): a deployment that names NO fulfilment has no
		// kit, and a feature declaring neither a `[source]` nor a module is
		// then the ordinary spec-only feature the host has always booted — it
		// serves the bare `[readout feature=…]` wrapper and says nothing more,
		// which is a legitimate if empty surface (`porch` in
		// xap_umbrella_test.v's toy deployment is exactly that shape and boots
		// on the head). §6.3 step 1 words the check as "the host checks the
		// deployment's [fulfilment] rows against its [feature] rows", and with
		// no [fulfilment] row there is nothing to check against. A deployment
		// that DOES select is a deployment that has kit features, and every one
		// of them is checked, pass A and pass B alike.
		return none
	}
	mut named := []string{}
	for row in rows {
		name := el_attr_str(row, 'name')
		if name == '' {
			continue
		}
		if pre {
			if el_attr_str(row, 'package') != '' || el_attr_str(row, 'manifest') != ''
				|| el_attr_str(row, 'hash') != '' {
				continue
			}
		} else if !moduleless[name] {
			continue
		}
		if xap_host_stands_behind(fulfil_rows, name, pre, fulfils) {
			continue
		}
		named << name
	}
	if named.len == 0 {
		return none
	}
	return mk_err(xap_err_feature_unfulfilled, 'E_XAP_FEATURE_UNFULFILLED: ${named.len} feature(s) declare no [source]/runtime module of their own and no [fulfilment] row stands behind them — ${named.join(', ')}. A contract nobody fulfils never boots (distribution spec §6.3 step 1; RULED: 1359-a).')
}

// xap_host_undeclared_grants raises CXER4906 listing EVERY grant of the
// deployment document — an `[agents [agent [capability feature= verb=]]]` or
// `[autonomy [allow feature= verb=]]` row — whose verb belongs to a feature no
// package declares, so no module could ever be dispatched for it (RULED:
// FDISP-1). The feature→package map's keys are the declared features; `*`
// (an effect-class row) names none. Each refused row is one
// `[refusal feature= code= message=]` child, in document order, and the boot
// answers the first refusal's code (KIT4-3's shape).
fn xap_host_undeclared_grants(xdoc cx.Element, feats []XapHostFeat) ?cx.Node {
	mut declared := map[string]bool{}
	for f in feats {
		declared[f.name] = true
	}
	mut refusals := []cx.Node{}
	mut words := []string{}
	ags := xap_gc_child(xdoc, 'agents') or { return none }
	for a in xap_gc_children(ags, 'agent') {
		mut rows := xap_gc_children(a, 'capability')
		if au := xap_gc_child(a, 'autonomy') {
			rows << xap_gc_children(au, 'allow')
		}
		for c in rows {
			cf := el_attr_str(c, 'feature')
			cv := el_attr_str(c, 'verb')
			if cf == '' || cf == '*' || cv == '' || declared[cf] {
				continue
			}
			msg := 'E_XAP_FEATURE_UNFULFILLED: agent "${el_attr_str(a, 'name')}" is granted `${cf}/${cv}`, and no package of the deployment declares the feature `${cf}` — a verb reaches the package that carries its feature, and nothing carries this one (distribution spec §6.3 step 4; RULED: FDISP-1)'
			refusals << mk_elem('refusal', [mk_attr('feature', cf), mk_attr('code', xap_err_feature_unfulfilled),
				mk_attr('message', msg)], [])
			words << '${cf}/${cv}'
		}
	}
	if refusals.len == 0 {
		return none
	}
	return mk_elem('err', [mk_attr('code', xap_err_feature_unfulfilled),
		mk_attr('message', 'E_XAP_FEATURE_UNFULFILLED: ${refusals.len} grant(s) name a verb of a feature no package declares — ${words.join(', ')} (distribution spec §6.3 step 4; RULED: FDISP-1)')],
		refusals)
}

fn xap_host(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host expects (xap-doc, opts)')
	}
	xdoc := xd_elem_of(args[0], 'xap') or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host expects an [xap …] deployment document')
	}
	opts := args[1]
	url := xap_map_get_str(opts, 'url')
	if url == '' {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host opts need url: (the bind address)')
	}
	store_node := map_get_node(opts, 'store') or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host opts need store: (the deployment working store)')
	}
	// #982 (RULED: CO-9): the four durable-plane run options have ONE hosted
	// spelling — the deployment document's [runtime …] block. Spelling one in
	// the host's opts map is a deployment mistake, and the host says so: the
	// class this issue reports is exactly a run option silently unreachable,
	// so a misplaced key REFUSES, it never rides along or drops quietly.
	for misplaced in xap_host_document_only_opts {
		if _ := map_get_node(opts, misplaced) {
			return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_MISPLACED: `${misplaced}:` is a HOSTED binding — a deployment declares it as DATA in its document ([xap … [runtime [${misplaced} …]]], distribution spec §6.3.1), not in `[\$xap:host]` opts; the opts map is the direct `[\$xap:run]` surface (xap.md §3.1)')
		}
	}
	// registry binding — the same CX_REGISTRY the pkg: loader uses (§6.2).
	pinned := xap_gc_child(xdoc, 'features') or { cx.Element{
		name: 'features'
	} }
	rows := xap_gc_children(pinned, 'feature')
	// §6.3 step 1 (RULED: 1359-a) — the DEPLOYMENT's fulfilment selection, read
	// off the SAME `[features]` block as the `[feature]` rows and used three
	// ways below: the unfulfilled-contract check (CXER4906), the acquisition of
	// the packages that stand behind the contracts, and the `{selection: …}`
	// argument compose's three sibling checks need (RULED: 1359-b).
	fulfil_rows := xap_gc_children(pinned, 'fulfilment')
	// §6.3 step 2 (composition spec §4.14; RULED: STREAM-1, cx-private#1199) —
	// the deployment's declared key vocabularies: its opt-in to holding every
	// key registration to them.
	vsec := xap_gc_child(xdoc, 'vocabularies') or { cx.Element{
		name: 'vocabularies'
	} }
	vocab_rows := xap_gc_children(vsec, 'vocabulary')
	// The check, pass A — the half that is decidable from the deployment
	// document alone, taken BEFORE acquisition so a contract nobody fulfils is
	// named for what it is rather than for the pin it happens to be missing. A
	// row naming no package and carrying no pin declares no runtime module of
	// its own by construction; pass B below re-asks the question of every
	// acquired document, where `[source]` and the §1.2 module are in hand.
	if u := xap_host_unfulfilled(rows, fulfil_rows, map[string]bool{}, map[string]XapHostFulfil{}, true) {
		return u
	}
	reg_url := os.getenv('CX_REGISTRY')
	if (rows.len > 0 || fulfil_rows.len > 0 || vocab_rows.len > 0) && reg_url == '' {
		return mk_err('cx-err:CXER4889', 'E_XAP_PKG_REGISTRY_UNBOUND: CX_REGISTRY is unset — the host cannot acquire pinned features')
	}
	ro := mk_elem('opts', [mk_attr('read-only', 'true')], [])
	// Open the registry store ONLY when there is a pin to acquire. The guard
	// above refuses an unset CX_REGISTRY when `rows.len > 0`, but the open used
	// to run unconditionally — so a deployment declaring NO `[features]` (a
	// legal document: the block is optional and read with an empty default)
	// passed `''` to `store-open-opts` and the host returned that store's own
	// refusal as its boot error:
	//
	//   E_STORE_UNRESOLVED_BACKEND: unknown URL scheme in
	//
	// with an empty URL and no mention of a registry, which is unreadable as a
	// diagnosis. Measured: `[$store:open '']` reproduces that message
	// byte-for-byte. `regsh` is referenced only inside the `for row in rows`
	// loop below, so when there are no rows there is nothing to open and
	// nothing downstream that wants it.
	mut regsh := cx.mk_element(cx.Element{})
	if rows.len > 0 || fulfil_rows.len > 0 || vocab_rows.len > 0 {
		regsh = xd_store('store-open-opts', [xap_str(reg_url), ro])
		if xd_is_err(regsh) {
			return regsh
		}
	}
	// acquire every pin: fetch BY manifest hash, cross-check the row, run the
	// full §3 chain, pull the sealed spec layer. Fail closed at each step.
	mut feats := []XapHostFeat{}
	mut specs := []cx.Node{}
	mut trees := map[string]cx.Element{}
	// §6.3 step 1 (RULED: 1359-a) — the SELECTED packages, acquired through the
	// same fetch → cross-check → verify → tree chain the `[feature]` rows take:
	// a fulfilment is hash-pinned by install exactly as a `[feature package=]`
	// row is, or it is not pinned at all, and what stands behind a contract at
	// runtime is verified to the same depth as the contract itself.
	mut fulfils := map[string]XapHostFulfil{}
	for row in fulfil_rows {
		name := el_attr_str(row, 'package')
		version := el_attr_str(row, 'version')
		mhash := el_attr_str(row, 'manifest')
		thash := el_attr_str(row, 'hash')
		if name == '' || version == '' || mhash == '' || thash == '' {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: [fulfilment] row "${name}" is in the AUTHORED form — a host boots the INSTALLED form, which carries package/version/manifest/hash. A fulfilment is hash-pinned by install exactly as a [feature package=] row is (distribution spec §6; RULED: 1359-a).')
		}
		acq, aerr, ok := xap_host_acquire(regsh, 'fulfilment', name, version, mhash, thash)
		if !ok {
			return aerr
		}
		fulfils[name] = XapHostFulfil{
			spec:     acq.spec
			tree:     acq.tree
			version:  version
			mhash:    mhash
			has_code: acq.has_code
		}
		specs << cx.mk_element(acq.spec)
	}
	for row in rows {
		name := el_attr_str(row, 'name')
		version := el_attr_str(row, 'version')
		mhash := el_attr_str(row, 'manifest')
		thash := el_attr_str(row, 'hash')
		if name == '' || version == '' || mhash == '' || thash == '' {
			// RULED: 1196-a — name the missing STEP, not a manual act. A row
			// carrying only name=/package= is the AUTHORED stage of the
			// document (xap.cxs describes both); the pins are written by
			// pkg-install's enable step, never by hand — hash= is a Tier-1
			// content address. "re-pin the deployment doc" told an author to
			// do something no author can do correctly.
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: [feature] row "${name}" is in the AUTHORED form — a host boots the INSTALLED form, which carries name/version/manifest/hash. Install the deployment first: `[\$xap:pkg-install <xap> <store> "<name>@<version>"]` returns the document with the pins merged in (distribution spec §6.3, the §7 lockfile view).')
		}
		acq, aerr, ok := xap_host_acquire(regsh, 'feature', name, version, mhash, thash)
		if !ok {
			return aerr
		}
		// THE FEATURE→PACKAGE MAP (RULED: FDISP-1, KIT4-2). The row names a
		// PACKAGE — `name=` is the manifest's name, as pkg-install writes it —
		// and the package declares its features: one map row per feature
		// document its tree carries, keyed by the FEATURE's name. Every surface
		// below reads a feature by that key (`<f>:apply`, `<f>:readout`,
		// `GET /surface/<f>`, the flow resolver's `<f>/<verb>` rows), so a verb
		// reaches the module of the package that carries its feature, whatever
		// the package is called, and a package carrying two features answers
		// both.
		trees[name] = acq.tree
		for fspec in acq.specs {
			specs << cx.mk_element(fspec)
			feats << XapHostFeat{
				name:     el_attr_str(fspec, 'name')
				pkg:      name
				version:  version
				mhash:    mhash
				has_code: acq.has_code
				spec:     fspec
			}
		}
	}
	// §6.3 step 1 (RULED: 1359-a), the check's pass B — the exact half, over
	// the documents acquisition put in hand. A feature that declares no
	// `[source]`, ships no §1.2 module of its own, and that no `[fulfilment]`
	// row stands behind is a contract nobody fulfils, and a contract nobody
	// fulfils never boots. Report-every, never the first.
	mut moduleless := map[string]bool{}
	for f in feats {
		if !f.has_code && !xap_host_declares_source(f.spec) {
			moduleless[f.name] = true
		}
	}
	// pass B judges FEATURES — the map's keys — not the rows that name their
	// packages (RULED: FDISP-1).
	mut feat_rows := []cx.Element{}
	for f in feats {
		feat_rows << *mk_elem('feature', [mk_attr('name', f.name)], []).element()
	}
	if u := xap_host_unfulfilled(feat_rows, fulfil_rows, moduleless, fulfils, false) {
		return u
	}
	// a verb the deployment grants must be a verb of a feature some package
	// declares (RULED: FDISP-1): a grant naming a feature absent from the map
	// — a package's own name, above all, now that it stays free of its
	// features' — would dial authority over a verb nothing can dispatch.
	// Refused at boot, every such row listed (KIT4-3's shape).
	if u := xap_host_undeclared_grants(xdoc, feats) {
		return u
	}
	// §6 dispatch (RULED: 1359-a) — a kit feature's verbs run the SELECTED
	// fulfilment's §1.2 entry points under the KIT feature's name and grants.
	// The binding is made here, once: the fulfilment's module is registered
	// under the kit feature's name below, so `<kit>:readout` / `<kit>:apply` /
	// `<kit>:simulate` resolve to the rival's defs and every surface above —
	// the readout, the PEP's apply, the UX and tool-descriptor projections —
	// keeps reading the KIT and never sees what stands behind it.
	mut bound := map[string]string{} // kit feature name → the package behind it
	for row in fulfil_rows {
		pkg := el_attr_str(row, 'package')
		for kit in xap_host_fulfilled_names(row, fulfils) {
			bound[kit] = pkg
		}
	}
	for mut f in feats {
		if p := bound[f.name] {
			ff := fulfils[p] or { XapHostFulfil{} }
			f.has_code = ff.has_code
		}
	}
	// compose (the W1–W6 gate at load — §8.2: attach time is gate time).
	// A deployment that declares no [features] is LEGAL and boots (RULED:
	// 1271-c1 — the registry store is opened only when there are pinned
	// features, 4d21eb8a2). It has nothing to compose: `compose` over the
	// empty set refuses E_XAP_COMPOSE_EMPTY because a GATE over nothing
	// verifies nothing (§3.1 identity), and that refusal is right for the
	// gate and wrong here — the host is not gating a composition, it is
	// booting a runtime whose grammar is empty, so the runtime bindings
	// (journal, sources) and the 1271-c2 store-mismatch check still run.
	// Measured before this: `[xap … [runtime [journal …]]]` with no
	// [features] died at E_XAP_COMPOSE_EMPTY and never reached the check
	// (xap_umbrella_test.v:2679, red at 699dfea4d/3ae64d274/d7b95bc53).
	// (a reference, like `composed.element()` below — the release build refuses
	// a reference assigned into a value binding; the dev build only demotes it)
	mut gram := mk_elem('grammar', [], []).element()
	if specs.len > 0 {
		// RULED: 1359-b — the host hands the `[features]` element it read at
		// step 1, `[feature]` and `[fulfilment]` rows alike, to compose as its
		// optional `{selection: …}` argument, so both halves of the fulfilment
		// check read the same block once and compose's calling convention is
		// unchanged for every other caller. With no `[fulfilment]` row the
		// selection is still passed and §4.3b's checks find nothing to say.
		mut cargs := specs.clone()
		mut copts := []cx.Node{}
		if fulfil_rows.len > 0 {
			copts << mk_elem('selection', [], [cx.mk_element(pinned)])
		}
		// §4.14 item 4 — the installed vocabularies, acquired to the depth a
		// feature is, handed to compose with the section's policy.
		if vocab_rows.len > 0 {
			mut vdocs := []cx.Node{}
			for vrow in vocab_rows {
				vdoc, verr, vok := xap_host_acquire_vocab(regsh, vrow)
				if !vok {
					return verr
				}
				vdocs << cx.mk_element(vdoc)
			}
			copts << mk_elem('vocabularies', [], [mk_elem('vocabularies', [], vdocs)])
			pol := el_attr_str(vsec, 'policy')
			if pol != '' {
				copts << mk_elem('policy', [], [xap_str(pol)])
			}
		}
		if copts.len > 0 {
			cargs << mk_elem('map', [], copts)
		}
		composed := xap_compose_builtin(cargs) or {
			return mk_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: compose errored at host boot')
		}
		if xd_is_err(composed) {
			return composed
		}
		gram = composed.element()
	}
	// load each feature's §1.2 contract module from its VERIFIED tree; its
	// public defs register under the feature name (closures '<f>:readout' …).
	//
	// This runs BEFORE run assembly (#982): a `[runtime [log-reduce fn=…]]`
	// document binding names its reducer as DATA — a public def of a pinned
	// feature's contract module (§6.3 step 4) — so the closure table has to
	// carry the feature defs by the time the run opts are compiled. Nothing
	// here depends on the runtime, and failing before the runtime exists is
	// the stricter order, not the looser one.
	for f in feats {
		if !f.has_code {
			continue
		}
		// §6 dispatch (RULED: 1359-a): a kit feature's module is the SELECTED
		// fulfilment's, loaded from the fulfilment's own verified tree and
		// registered UNDER THE KIT FEATURE'S NAME. That one substitution is the
		// whole of dispatch — `<kit>:readout` and `<kit>:apply` are the names
		// every surface above already calls, the kit feature's grants are the
		// slice the call runs under, and nothing downstream learns the rival's
		// name.
		// The module is the PACKAGE's (`<package>.cx`, the manifest's name) and
		// registers under the FEATURE's name — the map row's key (RULED:
		// FDISP-1). A package carrying several features is loaded once per
		// feature, each load projecting that feature's verbs (CK-3), so the
		// module-table key names the feature whenever it is not the package.
		mut mname := f.pkg
		mut mver := f.version
		mut mpin := f.mhash
		mut tree := trees[f.pkg] or { cx.Element{} }
		if p := bound[f.name] {
			ff := fulfils[p] or { XapHostFulfil{} }
			mname = p
			mver = ff.version
			mpin = ff.mhash
			tree = ff.tree
		}
		// RULED: CK-3, XAP-1a — the module loads THROUGH the command-def
		// projection the program face loads it through (xap_ck3_projection.v),
		// so `<f>:<verb>` sits beside `<f>:apply` and the flow runner this host
		// embeds resolves a step's act, through ρ over the composed grammar, to
		// the one def `cx flow serve` resolves it to (X1). The verbs projected
		// are the FEATURE's — for a kit feature, the kit's verbs over the
		// selected fulfilment's `apply`, under the kit's name (§6 dispatch).
		src := xap_ck3_project(f.spec, f.name, xap_pkg_entry_exact_text(tree, '${mname}.cx')) or {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: contract module of "${mname}" cannot be projected: ${err.msg()}')
		}
		mkey := if f.name == mname { 'pkg:${mname}@${mver}#${mpin}' } else { 'pkg:${mname}@${mver}#${mpin}/${f.name}' }
		mod := load_module(src, mkey, mut env.state.module_table) or {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: contract module of "${mname}" failed to load: ${err.msg()}')
		}
		register_module_members(mod, f.name, none, mut env) or {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: contract module of "${mname}" failed to register: ${err.msg()}')
		}
	}
	// runtime with the grammar attached (xap_run semantics, §8.2).
	tenant0 := xap_map_get_str(opts, 'tenant')
	tenant := if tenant0 == '' { el_attr_str(xdoc, 'name') } else { tenant0 }
	mut run_items := [
		mk_elem('tenant', [], [xap_str(tenant)]),
		mk_elem('grammar', [], [cx.mk_element(gram)]),
	]
	// §4.2 (#977 direct-run parity path): the deployment's deriver bindings
	// ride into run assembly UNCHANGED — the value carried here is exactly
	// what `[$xap:run {… derivers: (…)}]` accepts, so the hosted and direct
	// lanes bind the same producers (composition spec §4.2; the shape is
	// validated ONCE, by xap_run_derivers, never re-parsed here). Without the
	// forward a grammar carrying ANY derived=true noun cannot boot hosted at
	// all: run assembly refuses with CXER4875 (no bound deriver).
	//
	// #982 / RULED: CO-9 — the DOCUMENT's `[principals [deriver …]]` rows,
	// when present, SUPERSEDE that opts key: composition spec §4.2 rule 1
	// puts the deriver beside `[role]`/`[agent]` precisely so "run assembly
	// reads ONE block to know every actor", and a merge would make two.
	// Superseding is announced on stderr — a dropped binding is never silent.
	doc_derivers := xap_host_doc_derivers(xdoc)
	if doc_derivers.len > 0 {
		if _ := map_get_node(opts, 'derivers') {
			eprintln('cx-xap host: the deployment document binds ${doc_derivers.len} [deriver] principal(s); the opts `derivers:` key is SUPERSEDED (composition spec §4.2 rule 1 — run assembly reads ONE block to know every actor)')
		}
		run_items << mk_elem('derivers', [], [
			mk_elem('__cx_seq__', [], doc_derivers),
		])
	} else if dv := map_get_node(opts, 'derivers') {
		run_items << mk_elem('derivers', [], [dv])
	}
	// #982 / RULED: CO-9 — the document's [runtime …] block compiles into the
	// SAME run opts xap_run validates (one validator, never two).
	//
	// RULED: KIT-4, SEC-1 — the same block's DEPLOYMENT BINDING rows
	// (`[secrets]`, `[authz]`, `[connectors]`: connector.md §4.6's binding,
	// secrets.md §2's providers and the seam's grants) are no run option; they
	// are collected here and booted below, once the host holds its journal.
	mut deploy_rows := []string{}
	if brf := xap_host_runtime_bindings(xdoc, mut run_items, mut deploy_rows, env) {
		return brf
	}
	// adapters: the extra routes (the actor-resolution hook is read below).
	// Read BEFORE run assembly (RULED: XAP-1a): a webhook binding's path= is
	// refused at boot on a collision with an OPTS route, so the routes are in
	// hand where the flow rows are validated.
	mut routes := map[string]cx.Node{}
	if rn := map_get_node(opts, 'routes') {
		// RULED: RP-3 (#1206) — the routes value is a MAP `{"/path": closure}`.
		// It used to be a `__cx_map__` ELEMENT whose entries the element walk
		// below read by name; without this arm every adapter route was
		// silently dropped and the host answered 404 on all of them.
		for e in rn.map_entries() {
			if !e.is_decl() {
				routes['/${e.key_str().trim_left('/')}'] = e.value
			}
		}
		if rn.is_element() {
			for it in rn.element().items {
				if it.is_element() && it.element().items.len > 0 {
					routes['/${it.element().name.trim_left('/')}'] = it.element().items[0]
				}
			}
		}
	}
	// RULED: XAP-1a, XAP-1b — the flow binding rows ([on …], [courier …],
	// [docs …]) are validated HERE, beside step 2's run assembly: before any
	// pump consumes, before any socket binds, with nothing assembled yet
	// (distribution spec §6.3.1). A deployment with none embeds no runner.
	mut host_auth_present := false
	if _ := xap_gc_child(xdoc, 'host-auth') {
		host_auth_present = true
	}
	flw := xap_flow_rows(xdoc, specs, routes, host_auth_present) or {
		return xap_flow_refusal(err.msg())
	}
	// RULED: AA-9 — the runner is embedded by its rows ([on …], [courier …],
	// [docs …]); a document whose only bindings are the tenant's automations
	// embeds one too, and its boot counts the automation stream's fold.
	has_flow := flw.embedded
	run_opts := xap_fields_map(run_items)
	// #994 — run assembly is step 2; GOVERN is step 3. A `[runtime [sources …]]`
	// binding's pump consuming between them meets a PEP with no dials yet, and
	// a §3.1.2 denial is skip-and-ack: a pre-seeded stream's first entries were
	// lost on thread-start timing. So the host takes the deferral: the
	// subscriptions open here (a bad binding still refuses at boot) and NOTHING
	// is consumed until step 3 — and step 4's [host-auth] dials — are wired.
	rt_handle := xap_run_composed([run_opts], mut env, true, false) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host runtime creation failed')
	}
	if xd_is_err(rt_handle) {
		return rt_handle
	}
	rt_id := el_attr_str(rt_handle.element(), 'id').int()
	// … and the deferral is a DEBT: every path out of this function from here
	// either arms the pumps or abandons them. A boot that refuses below (a bad
	// [host-auth] block, a portless url, a denied net capability, a listener
	// that will not bind) never consumed an entry and never acked one, so the
	// bound group's entries stay redeliverable to the next boot — announced,
	// not dropped quietly.
	mut pumps_armed := false
	defer {
		if !pumps_armed {
			xap_abandon_source_pumps(rt_id, 'the hosted boot refused after run assembly')
		}
	}
	// govern: roles ladder × spec grants; agent capabilities + autonomy allows.
	xap_host_wire_dials(rt_handle, xdoc, specs, gram)
	// §4.12 (issue #394): a present [host-auth] block makes this host the
	// XSP-AUTH responder — parse fail-closed and compile its DID→role authority
	// map into dials. Absent ⇒ auth off, today's behavior byte-for-byte. The
	// block name is [host-auth], NOT [auth]: a deployment may already carry an
	// [auth] element for its own login/credential config (xap-marine does), a
	// distinct concern from this channel handshake — squatting on [auth] would
	// break the auth-off invariant for those deployments.
	mut auth := &XapHostAuth(unsafe { nil })
	mut has_auth := false
	if ab := xap_gc_child(xdoc, 'host-auth') {
		mut a := xap_host_auth_build(ab, tenant) or {
			return mk_err('cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH_BOOT: ${err.msg()}')
		}
		xap_host_auth_wire(rt_handle, xdoc, specs, a) or {
			return mk_err('cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH_BOOT: ${err.msg()}')
		}
		// RULED: XCO-3 — the host OFFERS `flow` inside the signed transcript
		// exactly when it embeds the counterparty half: a runner with an
		// `[on kind=intent …]` row, the stream a delegated intent is
		// performed on. A host without one confirms no `flow`, and a
		// cross-company step naming it is refused at validation (CXER4962).
		for b in flw.bindings {
			if b.kind == 'intent' {
				a.offer = 'flow'
			}
		}
		// RULED: XCO-5, SEC-1 — a handle-held identity key: the keystore
		// opens now, from the deployment's own [runtime [secrets …]] rows, and
		// a refusal (a provider row, an unbound audit sink, a did:key the
		// handle does not derive) refuses boot, never a later attach.
		xap_host_identity_boot(mut a, xdoc, rt_id, mut env) or {
			return mk_err('cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH_BOOT: ${err.msg()}')
		}
		auth = a
		has_auth = true
	}
	// envelope: the deployment's declared intent codec.
	mut envelope := ''
	if tr := xap_gc_child(xdoc, 'transport') {
		if en := xap_gc_child(tr, 'envelope') {
			envelope = el_attr_str(en, 'codec')
		}
	}
	mut actor := mk_elem('', [], [])
	mut has_actor := false
	if an := map_get_node(opts, 'resolve-actor') {
		actor = an
		has_actor = true
	}
	// RULED: 1271-c1/c2 — the SERVED tier's `$host/journal`, and the invariant
	// that lets it exist, checked BEFORE the listener binds. A refusal here is
	// clean: run assembly's pump debt is discharged by the `pumps_armed` defer
	// above (nothing was consumed and nothing acked, so every entry stays
	// redeliverable to the next boot, §6.3.1), and no socket is open yet.
	//
	// One attach serves both the check and the child — a second one would be a
	// second journal over the same store for the same tenant.
	mut served_jrn := mk_elem('', [], [])
	mut has_served := false
	hreg := xap_reg()
	if rtx := hreg.runtimes[rt_id] {
		if rtx.has_journal_bind && !rtx.has_journal_handle && rtx.journal_remote {
			served_jrn = xap_host_served_journal(store_node, tenant, rt_id) or {
				return mk_err(xap_err_arg_invalid, err.msg())
			}
			has_served = true
		}
	}
	mut h := &XapHost{
		rt_id:    rt_id
		ctx:      xap_host_context(store_node, tenant, rt_id, served_jrn, has_served)
		feats:    feats
		envelope: envelope
		routes:   routes
		actor:    actor
		has_actor: has_actor
		henv_bindings: env.bind_snapshot()
		henv_closures: env.closures.clone()
		henv_dyn:      env.dyn_context.clone()
		henv_state:    unsafe { env.state }
		henv_scope:    env.scope
		auth:          auth
		has_auth:      has_auth
	}
	xap_hosts[rt_id] = h
	// RULED: KIT-4, KIT4-3, SEC-1 — the deployment binding boots HERE, on the
	// journal the host now holds and before the embedded runner or the
	// listener: the audit sink bound on the host's journal, the keystore opened
	// in the SERVED profile (the host listens), and every `[connector]` row
	// opened for this host's tenant. Every refusal is listed and none boots —
	// a refusal here is clean for the same reasons as the flow boot below.
	if deploy_rows.len > 0 {
		if r := xap_host_connectors_boot(mut h, xdoc, specs, mut env) {
			return r
		}
		if r := xap_host_webhook_mount(mut h, xdoc, specs, flw.paths, mut env) {
			return r
		}
	}
	// RULED: XAP-1a, XAP-1b — the embedded runner boots on THIS fiber, before the
	// listener binds: `rearm` per bound document, the delivery channel the
	// reactors will post to, and the courier armed as a sched cadence whose
	// safepoint is this fiber's park below. A refusal here is clean — no socket
	// is open and the pump debt is discharged by the defer above.
	if has_flow {
		h.flow = flw
		h.has_flow = true
		if r := xap_flow_boot(mut h, gram, xdoc, mut env) {
			return r
		}
	}
	// listener — same engine, gate `net` before binding (like xap_serve).
	host, port := xap_serve_authority(url)
	if port == 0 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host URL needs an explicit port: ${url}')
	}
	if d := cap_guard('net', '${host}:${port}') {
		return d
	}
	block := xap_map_get_str(opts, 'block') != 'false'
	// #994: the listener comes up NON-blocking even for a blocking host — the
	// park moves below the arming step, so the last thing that can refuse this
	// boot (the reactor bind) still refuses with nothing consumed and nothing
	// acked. The transport handle is unused either way: a blocking host parks
	// here, and a non-blocking one returns the [xap-runtime …] handle instead
	// (see below).
	// cx-platform-xap#22 slice 5: the document's [runtime [limits …]] — the
	// listener reads the runtime's limiter at start, as serve's does.
	xap_host_limits(xdoc, rt_id)
	_ := start_xap_listener(rt_id, host, port, false, '', '', mut env) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_FAILED: ${err.msg()}')
	}
	// #994 — ARM. GOVERN (step 3), the §4.12 [host-auth] dials and the
	// transport are all up; nothing left in this boot can refuse. Only now do
	// the deployment's §3.1.2 source pumps consume, so a stream that was
	// pre-seeded before boot meets exactly the PEP every later entry meets —
	// deterministically, never on thread-start timing (distribution spec
	// §6.3.1; RULED: CO-9).
	pumps_armed = true
	xap_arm_source_pumps(rt_id)
	// RULED: SYNC-6 — and the deployment's [sync] sources, opened at the
	// binding boot, are armed through sched on THIS fiber, whose park below
	// is the safepoint their ticks fire at (xap_host_sync_arm).
	xap_host_sync_arm(mut h, mut env)
	// A blocking host parks forever (the return never reaches the caller). A
	// non-blocking host RETURNS the [xap-runtime …] handle — not the transport
	// handle — so the deployment's own workers can reference the running XAP
	// ([$xap:host-push …], [$xap:why-allowed …]); the reactors keep serving in
	// the background regardless of what the handle carries.
	if block {
		// The boot fiber's park is its sched SAFEPOINT (RULED: XAP-1b,
		// 1358-a; cx-home/cx-platform-xap#2), exactly as `[$xap:serve …
		// block]`'s is: a deployment host IS the scheduler (#1313), so every
		// timer this fiber armed — the courier's cadence, a run's re-armed
		// `deadline=`, a `schedule` occurrence, a feature's own
		// `[$sched:after]` — fires here, on the lineage that armed it. It was
		// a one-hour park, which fired nothing: every timer in a blocking
		// hosted XAP was inert.
		for {
			mut step_ms := i64(1000)
			$if !cx_no_pack_sched ? {
				cap_ms := code.sched_slice_cap_ms(env)
				if cap_ms > 0 && cap_ms < step_ms {
					step_ms = cap_ms
				}
			}
			time.sleep(step_ms * time.millisecond)
			$if !cx_no_pack_sched ? {
				code.sch_pump(mut env)
			}
		}
	}
	// #1772 (xap.md §2.1, §4.7): the non-blocking host's runtime carries the
	// same closeable contract `[$xap:run]`'s does — `[?with-open]`-able, never
	// CXER0108; the close is xap_runtime_close.
	return xap_stamp_runtime_closeable(mk_elem('xap-runtime', [mk_attr('id', rt_id.str()),
		mk_attr('tenant', tenant)], if h.has_flow { [h.flow.report] } else { []cx.Node{} }), mut
		env)
}

// ── deployment-document runtime bindings (#982, RULED: CO-9) ─────────────────
//
// The four §3.1 run options a hosted XAP could not otherwise reach —
// `journal`, `sources`, `resolver`, `log-reduce` — are declared in the
// DEPLOYMENT DOCUMENT, not in the host's opts map: a XAP with a durable
// journal stays "zero server code" (distribution spec §6.3), which is only
// true if the durable binding is deployment DATA. The wiring layer is already
// where the composition spec puts the deriver principals (§4.2), so this is
// the same layer, not a new one. The opts map stays the DIRECT `[$xap:run]`
// surface.
//
// The block is `[runtime …]`, one child per run option, each child named for
// its opt key verbatim:
//
//   [runtime
//     [journal url='file:///var/acme/acts' stream=acts checkpoint='file:///var/acme/ckpt']
//     [sources [source fabric='xsp://127.0.0.1:8447' stream=evidence
//               verb=record group=acme-xap actor='role:operator']]
//     [resolver [affinity component='orders/order-list' when='context[deadline]'
//                class=:orders.urgent rank=1]]
//     [log-reduce window=500 fn='orders:compact']]
//
// The host COMPILES this data into exactly the values `[$xap:run]` accepts and
// hands them to the same validator — nothing below re-checks a run-option
// shape, it only turns attributes into map keys. One validator, never two.

// the run options whose ONLY hosted spelling is the deployment document.
const xap_host_document_only_opts = ['journal', 'sources', 'resolver', 'log-reduce', 'bounds', 'limits']

// xap_host_attr_map compiles one document binding element into the run-option
// `{k: v …}` map: EVERY attribute becomes a map key, verbatim. That is the
// spec's own shape, not a convenience — §3.1.1 spells the journal binding
// `{url, stream, …}` with "the map's remaining keys as the client opts", and
// §3.1.2's source map likewise carries the fabric client opts beside
// fabric/stream/verb/group. Attribute-for-attribute therefore also means a run
// option that GAINS a key needs no change here.
fn xap_host_attr_map(e cx.Element) cx.Node {
	mut items := []cx.MapEntry{cap: e.attrs.len}
	for a in e.attrs {
		items << cx.mk_entry(a.name, xap_str(cx.scalar_value_str_public(a.value)))
	}
	return cx.mk_map(items)
}

// xap_host_doc_derivers compiles `[principals [deriver name= produces= reads=]]`
// into the `{derivers: (…)}` run-option entries (composition spec §4.2, R8.1–
// R8.3). `reads=` is the whitespace-separated read set — the same spelling
// `[role features='orders shipments']` already uses — and is the document's
// half of §4.2 rule 3 (the read set must resolve inside the produced noun's
// `[from …]` envelope). `package=`/`doc=` are documentation for the human
// reader and for tooling; run assembly binds name↔noun.
fn xap_host_doc_derivers(xdoc cx.Element) []cx.Node {
	mut out := []cx.Node{}
	pr := xap_gc_child(xdoc, 'principals') or { return out }
	for d in xap_gc_children(pr, 'deriver') {
		mut items := [
			mk_elem('name', [], [xap_str(el_attr_str(d, 'name'))]),
			mk_elem('produces', [], [xap_str(el_attr_str(d, 'produces'))]),
		]
		reads := el_attr_str(d, 'reads')
		if reads != '' {
			mut rs := []cx.Node{}
			for r in reads.fields() {
				rs << xap_str(r)
			}
			items << mk_elem('reads', [], [mk_elem('__cx_seq__', [], rs)])
		}
		out << xap_fields_map(items)
	}
	return out
}

// xap_host_source_tier_notice announces the TIER SPLIT of one `[source …]` row
// at boot (#993, RULED: CO-9). It is a notice, never a refusal: an embedded
// (journal-url) source binding is legitimate and fully working within its tier
// — it ingests everything the bound stream carries — so refusing it would break
// a shape §3.1.2 explicitly admits ("any journal url"). What it CANNOT do is
// observe an append another process makes after it subscribes, and a deployment
// that believes otherwise is silently mis-wired.
//
// The reason is the SUBSTRATE's write discipline, not a missing feature. The
// supported cross-process shape on a local root is ONE writer + N READ-ONLY
// readers (stdlib_journal.v jrn_head_fresh; pinned by journal_head_fresh_test).
// A §3.1.2 source binding is required to carry `group:` — "the runtime owns
// committed offsets" — so it commits offsets into that same root and is
// therefore itself a WRITER. A producer in another process is a second writer,
// and #628 records what two independent writers on one root do: they collide on
// segment numbering and the second flush clobbers the first's segment file. The
// shipped remedy (store_open_shared_or_conflict) shares ONE live MemStore and
// is in-process by construction — it cannot span processes. Measured on this
// tree: the next open of such a root refuses E_STORE_INTEGRITY_MISMATCH, 5 runs
// of 5. So the missing delivery is not a reader that failed to follow; it is an
// arrangement the substrate does not support, and teaching the reader to follow
// it would build live delivery over a store that is being destroyed.
//
// `xsp://` is the cross-process path, and it is not a workaround: the
// fabric-serve daemon is the single sequencer for the streams it mounts
// (fabric.md §10) and the single writer of their root, which is exactly the
// discipline a local root cannot provide across processes.
fn xap_host_source_tier_notice(r cx.Element) {
	furl := el_attr_str(r, 'fabric')
	if furl == '' || fab_remote_url_is_remote(furl) {
		return
	}
	stream := el_attr_str(r, 'stream')
	eprintln('cx-xap: source "${stream}" is EMBEDDED-tier (${furl}): it will NEVER observe entries another process appends after boot — bind an xsp:// fabric for live cross-process ingest (distribution spec §6.3.1).')
}

// xap_host_runtime_bindings compiles the document's `[runtime …]` block onto
// `run_items`. Returns the refusal err VALUE, or none when every declared
// binding compiled. Every refusal is NAMED and loud: a declared binding the
// host cannot honor must never boot a XAP that silently lacks it — that is the
// exact failure #982 reports.
fn xap_host_runtime_bindings(xdoc cx.Element, mut run_items []cx.Node, mut deploy_rows []string, env MatchEnv) ?cx.Node {
	rtb := xap_gc_child(xdoc, 'runtime') or { return none }
	mut bound := []string{}
	for it in rtb.items {
		if !it.is_element() {
			continue
		}
		el := it.element()
		// one binding per run option (the run opts map has one key each): a
		// second row would be read past and lost — the silent drop this whole
		// section exists to stop.
		if el.name in bound {
			return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime …] declares [${el.name} …] twice — one binding per `[\$xap:run]` option; a second row cannot be honored and is never dropped quietly')
		}
		bound << el.name
		match el.name {
			'journal' {
				// §3.1.1: `{url: …, stream: …}` (+ the client opts / checkpoint
				// keys). A LIVE `[$journal:open]`/`[$fabric:open]` handle is a
				// value, not data — it belongs to the direct run lane.
				if el_attr_str(el, 'url') == '' {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [journal …]] needs url= — the durable binding is a {url, stream, …} map (xap.md §3.1.1); an open journal/fabric HANDLE is a value, not deployment data, and binds through the direct `[\$xap:run]` lane')
				}
				run_items << mk_elem('journal', [], [xap_host_attr_map(el)])
			}
			'sources' {
				// §3.1.2: each `[source …]` row is one binding map. The row
				// element is the singular of its container, the same shape
				// `[features [feature …]]` / `[principals [role …]]` already use.
				rows := xap_gc_children(el, 'source')
				if rows.len == 0 {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [sources …]] declares no [source …] row — a binding block that binds nothing is a deployment mistake, never a silent no-op (xap.md §3.1.2)')
				}
				mut srcs := []cx.Node{cap: rows.len}
				for r in rows {
					xap_host_source_tier_notice(r)
					mut row := xap_host_attr_map(r)
					// §3.1.2 (RULED: 1268-c1) — `fields` is the ONE source
					// binding key that is not a scalar: one entry per declared
					// parameter, each a CXPath. Attribute-for-attribute cannot
					// carry a nested map, so the document spells it as a CHILD
					// element, `[fields [<param> '<cxpath>'] …]`, the same
					// singular-rows shape this block already uses one level
					// up. Without it the deployment face could not express a
					// key §3.1.2 REQUIRES, and no document-form deployment
					// could bind a source to a verb that declares parameters.
					if fe := xap_gc_child(r, 'fields') {
						mut fk := []string{}
						mut fv := []cx.Node{}
						for fit in fe.items {
							if !fit.is_element() {
								continue
							}
							pe := fit.element()
							expr := if pe.items.len > 0 {
								xap_arg_name(pe.items[0])
							} else {
								el_attr_str(pe, 'path')
							}
							if pe.name == '' || expr == '' {
								return mk_err(xap_err_arg_invalid,
									'E_XAP_HOST_BINDING_INVALID: [source [fields …]] rows are [<parameter> \'<CXPath>\'] — one per parameter the verb declares (xap.md §3.1.2, RULED: 1268-c1)')
							}
							fk << pe.name
							fv << xap_str(expr)
						}
						if fk.len == 0 {
							return mk_err(xap_err_arg_invalid,
								'E_XAP_HOST_BINDING_INVALID: [source [fields]] declares no parameter row — a mapping block that maps nothing is a deployment mistake, never a silent no-op (xap.md §3.1.2)')
						}
						mut ents := []cx.MapEntry{}
						for en in row.map_entries() {
							ents << en
						}
						ents << cx.mk_entry('fields', xap_map_node(fk, fv))
						row = cx.mk_map(ents)
					}
					srcs << row
				}
				run_items << mk_elem('sources', [], [
					mk_elem('__cx_seq__', [], srcs),
				])
			}
			'resolver' {
				// §3.1/§3.6: the two DATA-expressible resolvers are `:scripted`
				// (the default) and a rule set — `[$xap:resolver-default $rules]`
				// yields `[scripted-resolver [affinity …]…]` as a first-class
				// value that `[$xap:run {resolver: …}]` accepts, so the document
				// carries the rules and the host wraps them in that same head.
				// A CLOSURE resolver is code, not data: the direct lane owns it.
				kind := el_attr_str(el, 'kind')
				if kind != '' && kind != 'scripted' {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [resolver kind="${kind}"]] — a deployment declares :scripted, optionally with [affinity …] rules (xap.md §3.1/§3.6); a closure resolver is code, not deployment data, and binds through the direct `[\$xap:run]` lane')
				}
				rules := xap_gc_children(el, 'affinity')
				if rules.len > 0 {
					mut rs := []cx.Node{cap: rules.len}
					for r in rules {
						rs << cx.mk_element(r)
					}
					run_items << mk_elem('resolver', [], [
						mk_elem('scripted-resolver', [], rs),
					])
				} else {
					run_items << mk_elem('resolver', [], [xap_str('scripted')])
				}
			}
			'log-reduce' {
				// §3.1 (#606): `{window: N, fn: <pure reducer>}`. `window` is
				// data; the reducer is named as data — a public def of a PINNED
				// feature's §1.2 contract module (`<feature>:<def>`, registered
				// by §6.3 step 4 above), so the compaction the deployment
				// declares still ships inside a verified package and the
				// deployment stays zero server code. `window` itself is left to
				// xap_run: it owns the ≥ 1 rule.
				fname := el_attr_str(el, 'fn')
				if fname == '' {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [log-reduce …]] needs fn= — the pure reducer, named as `<feature>:<def>` (xap.md §3.1; distribution spec §1.2)')
				}
				if !xap_has_member(fname, env) {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_UNRESOLVED: [runtime [log-reduce fn="${fname}"]] names no loaded contract def — the reducer is a public def of a pinned feature\'s §1.2 contract module, spelled `<feature>:<def>` (distribution spec §6.3 step 4); the deployment DECLARES the compaction, it never ships the code')
				}
				run_items << mk_elem('log-reduce', [], [
					xap_map_node(['window', 'fn'], [
						xap_str(el_attr_str(el, 'window')),
						mk_closure_sentinel(fname),
					]),
				])
			}
			'bounds' {
				// cx-private#1497 (xap_schema_as_data.md §5): a deployment's
				// tightening of a declared ceiling, one attribute per ceiling
				// (`[bounds max-tenant-fields=2]`), compiled into the
				// `{bounds: {…}}` map xap_run validates — a ceiling lowered,
				// never raised. Without this row the run option was honored by
				// xap_run and unreachable from the host (#982's guard).
				if el.attrs.len == 0 {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [bounds]] names no ceiling — the row is [bounds <ceiling>=N …], one attribute per bound a deployment lowers (xap_schema_as_data.md §5)')
				}
				run_items << mk_elem('bounds', [], [xap_host_attr_map(el)])
			}
			'secrets', 'authz' {
				// RULED: SEC-1, XCO-5, KIT-4 (secrets.md §2, §9.2 (2)): the
				// keystore's provider rows and the grants its PEP decides
				// against sit in the deployment's [runtime] beside [journal].
				// They are not a run option: the host opens the keystore from
				// them at boot — the identity driver for a handle-held key
				// (xap_host_identity_boot), the binding boot for the connectors
				// (xap_host_connectors_boot) — so they compile into no run opts.
				deploy_rows << el.name
			}
			'trust-domains' {
				// RULED: XCO-4 — the deployment's honor-list of did:web domains
				// (xap_identity_model.md §3.2: an attach-policy input; an
				// initiator pins the domains it will dial): one
				// `[domain '<the did:web domain segment>']` row per domain,
				// read by the outbound attach (xap_flow_trust_domains).
				for d in el.items {
					if !d.is_element() || d.element().name != 'domain' || xd_text_content(d.element()).trim_space() == '' {
						return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [trust-domains …]] holds [domain \'<did:web domain>\'] rows, one per domain the deployment dials — the method-specific domain as the DID spells it, a port percent-encoded (`carrier.example`, `127.0.0.1%3A8443`)')
					}
				}
			}
			'connectors' {
				// RULED: KIT-4 — connector.md §4.6's binding block. Every
				// `[connector feature=…]` row is opened at boot for this
				// host's tenant; a block that binds nothing is refused like
				// an empty `[sources]`, never booted as a silent no-op.
				rows := xap_gc_children(el, 'connector')
				if rows.len == 0 {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [connectors …]] declares no [connector feature=…] row — a binding block that binds nothing is a deployment mistake, never a silent no-op (connector.md §4.6)')
				}
				for r in rows {
					if el_attr_str(r, 'feature') == '' {
						return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: a [runtime [connectors [connector …]]] row names no feature= — a binding binds one feature of this deployment (connector.md §4.6)')
					}
				}
				deploy_rows << el.name
			}
			'audit' {
				// RULED: AUDIT-FLUSH (a), cx-platform-xap#39 (connector.md §4.4):
				// the deployment's audit sink journal of its own, ONE
				// `[journal url=… durability=… flush-interval-ms=…]` row, so the
				// §4.4 records flush as a group while the acts chain keeps its
				// durability. Not a run option: the binding boot opens it and
				// binds the sink there (xap_host_connectors_driver `sink`); a
				// level the store does not know refuses that open CXER1100.
				js := xap_gc_children(el, 'journal')
				if js.len != 1 || el_attr_str(js[0], 'url') == '' {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [audit …]] names exactly one [journal url=…] row — the audit sink journal of its own (connector.md §4.4)')
				}
				if jr := xap_gc_child(rtb, 'journal') {
					if el_attr_str(jr, 'url') == el_attr_str(js[0], 'url') {
						return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [audit [journal url=…]]] names the acts journal\'s url — two writers on one root; name a journal of its own, or no [audit] row to keep the sink on the acts journal')
					}
				}
				deploy_rows << el.name
			}
			'limits' {
				// cx-platform-xap#22 slice 5 (xap.md §3.1, `limits`): the
				// deployment's inbound request limits — serve's `limits:` as DATA,
				// the same `[limit …]` rows (http.md §14.4). Validated here so a
				// malformed or empty block refuses before anything binds; the
				// listener takes them once the runtime exists (xap_host_limits).
				if _ := xap_host_limits_of(el) {
				} else {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: ${err.msg()}')
				}
				has_jrn := if _ := xap_gc_child(rtb, 'journal') { true } else { false }
				if el_attr_str(el, 'share') != '' && !has_jrn {
					return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_INVALID: [runtime [limits share=…]] needs a [runtime [journal …]] binding — the nodes share their counts on the deployment\'s journal stream')
				}
			}
			else {
				return mk_err(xap_err_arg_invalid, 'E_XAP_HOST_BINDING_UNKNOWN: [runtime [${el.name} …]] is not a runtime binding — the block declares journal / sources / resolver / log-reduce / bounds, one child per `[\$xap:run]` option (xap.md §3.1), and the deployment rows secrets / authz (the keystore, secrets.md §2), trust-domains (the did:web honor-list), connectors (the connector binding, connector.md §4.6), audit (the audit sink journal, connector.md §4.4) and limits (the inbound request limits, http.md §14.4)')
			}
		}
	}
	return none
}

// ── the deployment context (#1210, RULED: HC-1) ──────────────────────────────
//
// Every §1.2 contract entry point receives ONE element in the position the bare
// store handle used to hold:
//
//   [host tenant='acme' [store <handle>] [journal <handle> stream='acts']]
//
// built ONCE here and handed to every readout / apply / simulate call, so a
// feature holds the deployment it runs in:
//
//   • `tenant=` NAMES the deployment's tenant in the value itself. It used to
//     leave the host's hands entirely, so a feature that needed it re-stated it
//     from an environment variable with nothing checking agreement (#1210).
//   • `[store …]` is the very handle the argument carried before,
//     byte-for-byte — the capability-scoped OPTS.store, nothing re-opened.
//   • `[journal …]` is the deployment's own act chain, so a feature can own its
//     FOLD (journal.md fold / since / head) and append through the chain the
//     runtime commits to, instead of opening a journal of its own under a
//     re-stated tenant.
//
// The journal child is PRESENT exactly when the deployment declares
// `[runtime [journal …]]` (§6.3.1) — AT EVERY TIER (RULED: 1271-c1). It is
// ABSENT — the `()` channel, never a foreign default — only when the deployment
// declares no binding at all.
//
// The two tiers reach that one contract by different routes, and a feature
// never has to know which:
//
//   • EMBEDDED — the handle the runtime opened at run assembly, reused. Never
//     a second open: two writers on one local root corrupt it (#628/#993).
//   • SERVED (`xsp://`) — the log lives in the fabric daemon, so there is no
//     local handle to reuse. The host ATTACHES a journal to the deployment's
//     OWN `[store]` handle (`[$journal:attach]`, journal.md §3.1) — the same
//     capability-scoped handle `$host` already carries. Over a
//     `cx-store+xsp://` store every §3 verb runs through the daemon's object
//     model and the head rides its authoritative alias table (journal.md
//     §6.1), so the fold pushes DOWN and is never a client-side replay
//     (RULED: 1271-b2).
//
// That route is sound only because of an invariant the boot now CHECKS rather
// than assumes (RULED: 1271-c2): a served deployment's working store IS the
// store its act chain lives in. See xap_host_served_journal.
fn xap_host_context(store_node cx.Node, tenant string, rt_id int, served_jrn cx.Node, has_served bool) cx.Node {
	mut items := [mk_elem('store', [], [store_node])]
	reg := xap_reg()
	if rt := reg.runtimes[rt_id] {
		if rt.has_journal_bind {
			if rt.has_journal_handle {
				items << mk_elem('journal', [mk_attr('stream', rt.journal_stream)],
					[rt.journal_handle])
			} else if has_served {
				items << mk_elem('journal', [mk_attr('stream', rt.journal_stream)],
					[served_jrn])
			}
		}
	}
	return mk_elem('host', [mk_attr('tenant', tenant)], items)
}

// xap_host_served_journal is the SERVED tier's `$host/journal`, and the boot
// check that makes it honest (RULED: 1271-c1, 1271-c2).
//
// c1's mechanism is the EXISTING verb: `[$journal:attach]` over the
// deployment's own `[store]` handle. `jrn_open`'s signature does not move —
// widening `open` to accept a handle would have been a dual-accept of `attach`,
// which already means exactly this.
//
// c2 is the reason it is allowed to work. Attaching here assumes the
// deployment's working store is the store holding its act chain, and NOTHING
// established that: the fabric daemon opens the chain at its OWN configured
// `store=` (fabric_service.v), a url that never travels on the wire. If the two
// differ, an attach still succeeds and answers a coherent-looking fold — over
// the wrong chain. That is strictly worse than the absence it replaces, because
// absence is a value a feature can test for. So the invariant is declared in
// §1.2 and CHECKED here: both heads are read and compared, and a disagreement
// REFUSES THE BOOT naming both.
//
// `head == 0` from the fabric is not a claim — an empty stream and a daemon
// predating the `head=` attr are indistinguishable there (xap_replay_journal) —
// so it never refuses.
fn xap_host_served_journal(store_node cx.Node, tenant string, rt_id int) !cx.Node {
	reg := xap_reg()
	rt := reg.runtimes[rt_id] or { return error('unknown runtime') }
	stream := rt.journal_stream
	// The chain lives under the BINDING's tenant, not the deployment's (RULED:
	// 1271-c2; XapJournalBind.tenant): a `[runtime [journal … tenant=acme]]`
	// in a deployment named `toy` is compared under `acme`.
	chain_tenant := if rt.journal_tenant != '' { rt.journal_tenant } else { tenant }
	jh := store.journal_stdlib_builtin('journal-attach', [store_node, bus_str(chain_tenant), cx.mk_map([]cx.MapEntry{})]) or {
		return error('journal-attach unavailable for the served binding')
	}
	if xd_is_err(jh) {
		return error('the deployment store could not be attached as a journal for tenant "${chain_tenant}": ${el_attr_str(jh.element(),
			'message')}')
	}
	hn := store.journal_stdlib_builtin('journal-head', [jh, bus_str(stream)]) or {
		return error('journal-head unavailable for the served binding')
	}
	mut store_seq := u64(0)
	mut store_hash := 'genesis:'
	if hn.is_element() && hn.element().name == 'entry' {
		store_seq = el_attr_str(hn.element(), 'seq').u64()
		store_hash = el_attr_str(hn.element(), 'hash')
	}
	fabric_seq := rt.journal_bound_head
	if fabric_seq > 0 && store_seq != fabric_seq {
		return error('E_XAP_HOST_JOURNAL_STORE_MISMATCH: the deployment\'s working store is not the store its act chain lives in — the store answers head seq=${store_seq} hash=${store_hash} for tenant "${chain_tenant}" stream "${stream}", and the bound fabric reports head seq=${fabric_seq}. A feature folding `\$host/journal` here would read a DIFFERENT chain and get a coherent-looking wrong answer. Point [\$xap:host]\'s store: at the same store the fabric daemon mounts (distribution spec §1.2, RULED: 1271-c2)')
	}
	return jh
}

// ── the deployment binding at boot (RULED: KIT-4, KIT4-1…3, SEC-1) ───────────
//
// A deployment whose `[runtime …]` block carries the binding rows connector.md
// §4.6 spells — `[secrets [provider …]]`, the seam's `[authz …]` grants and
// `[connectors [connector feature= [gateway …] [tenant …]]]` — is booted HERE,
// once, before any socket binds:
//
//   1. the deployment context gains what a connector's `open` reads: the
//      installed feature documents as `[features …]` and the binding itself as
//      `[deployment name=<the xap's name> [runtime …]]` — the very block the
//      document declares, so the kit reads one shape (connector.md §4.6) and
//      nothing is re-spelled; at the embedded tier it gains the `[fabric …]`
//      the runtime composed over its journal, the one bus every kind=bus
//      gateway bound to an embedded fabric is performed over (RULED: OPXAP-1);
//   2. the audit sink is bound, stream `cx:audit`, on the deployment's AUDIT
//      journal when its `[runtime]` names one — `[audit [journal url=…
//      durability=… flush-interval-ms=…]]`, opened here for the host's tenant
//      with both keys forwarded to `journal:open` (journal.md §3.1), default
//      `background` every 10 ms, so the §4.4 records are flushed as a group
//      while the acts chain keeps its own durability (connector.md §4.4;
//      RULED: AUDIT-FLUSH (a); cx-platform-xap#39) — else on the HOST's
//      journal as before: every outbound record and every `[secret-resolved]`
//      record lands on the deployment's own chain (audit.md §2.6; secrets.md
//      §3.3) — unless the process already holds a sink, which is one per
//      process (§2.6) and never re-pointed under a record already emitted;
//   3. the keystore is opened in the SERVED profile, because this process
//      listens (secrets.md §9.2 (5)): an `env` provider refuses CXER7005, a
//      provider that cannot serve CXER7006, and the opened `[keystore …]` rides
//      on `$host` so every later `open` resolves through it (connector-351) —
//      one keystore per host: one the host already opened at boot is reused;
//   4. every `[connector feature=F]` row is OPENED for this host's tenant — one
//      host per tenant (RULED: KIT4-2) — so an unbound credential (CXER6309), a
//      raised bound (CXER6300), a handle whose provider no row names (CXER7002)
//      or that the grants do not cover (CXER7001) refuses at BOOT and never at
//      the first customer request (connector.md §4.2, §4.6; RULED: KIT4-3).
//
// Every refusal of step 4 is LISTED, never the first alone: the boot answers
// the first refusal's own code (a sibling fault propagates as-is, xap.md §8)
// carrying one `[refusal feature= tenant= code= message=]` child per refused
// row. A refusal of step 2 or 3 is the sibling's err verbatim.
//
// The work is the kit's and the keystore's, written in CX: the host loads a
// small driver module, as it loads the flow runner's (never a second
// implementation of `open` in V), and a driver that fails to load or answers
// no `[booted …]` is the host's internal boot fault, CXER4907 (RULED: HOST-2,
// Letter 33: one code for every such site).
const xap_host_connectors_driver = "[?lib 'cx-platform/secrets' as=cxsecrets]
[?lib 'cx-platform/audit' as=cxaudit]
[?lib 'cx-platform/journal' as=cxjournal]
[?lib 'cx-platform/connector' as=cxconnector]

[?def bound-features scope=private pure [returns any] (\$d)
  [?to-sequence [?for [in \$c \$d/runtime/connectors/connector] [yield [\$string \$c@feature]]]]]

[?def opened scope=private impure [returns any] (\$h \$f::string)
  [?let [= \$o [\$cxconnector:open \$h \$f {served: true}]]
    [?match \$o
      [case [err] [refusal feature=\$f tenant=[\$string \$h@tenant] code=[\$string \$o@code] message=[\$string \$o@message]]]
      [else ()]]]]

[?def audit-journal scope=private impure [returns any] (\$host \$a)
  [\$cxjournal:open [\$string \$a@url] [\$string \$host@tenant]
    {durability: [?if [\$present \$a@durability] [then [\$string \$a@durability]] [else 'background']]
     flush-interval-ms: [?if [\$present \$a@flush-interval-ms] [then [\$string \$a@flush-interval-ms]] [else '10']]}]]

[?def sink scope=private impure [returns any] (\$host \$d)
  [?let [= \$as [?to-sequence [?for [in \$x \$d/runtime/audit/journal] [yield \$x]]]]
        [= \$js [?to-sequence [?for [in \$j \$host/journal] [in \$x \$j/*] [yield \$x]]]]
    [?if [\$present [\$cxaudit:sink]] [then [none]]
      [else [?if [> [\$count \$as] 0]
        [then [?let [= \$aj [\$audit-journal \$host [\$first \$as]]]
          [?match \$aj
            [case [err] \$aj]
            [else [\$cxaudit:bind \$aj {stream: 'cx:audit'}]]]]]
        [else [?if [= [\$count \$js] 0] [then [none]]
          [else [\$cxaudit:bind [\$first \$js] {stream: 'cx:audit'}]]]]]]]]]

[?def keystore scope=private impure [returns any] (\$d \$held)
  [?if [= [\$name \$held] 'keystore'] [then \$held] [else [\$cxsecrets:open \$d {served: true}]]]]

[?def boot scope=public impure [returns any] (\$host \$held)
  [?let [= \$d [\$first [?for [in \$x \$host/deployment] [yield \$x]]]]
        [= \$b [\$sink \$host \$d]]
    [?match \$b
      [case [err] \$b]
      [else [?let [= \$ks [\$keystore \$d \$held]]
        [?match \$ks
          [case [err] \$ks]
          [else [?let [= \$h [?element 'host' [?attr 'tenant' [\$string \$host@tenant]] [?splice \$host/*] \$ks]]
            [booted [?splice [?for [in \$f [\$bound-features \$d]] [yield [\$opened \$h \$f]]]] \$h]]]]]]]]]
"

// ── per-feature network reach (cx-private#747; RULED: CK-10) ────────────────
//
// The distribution spec §6.3: every invocation of a feature's `apply` and of
// its ingest runs under `[deny net <host>]` for every host the deployment
// binds to any OTHER feature's gateway; the process grant stays the union, so
// a host bound to no feature is the grant's to refuse. A feature's hosts are
// read from its `[connector feature=F …]` binding row: every URL-valued
// attribute anywhere under it (`base-url=`, `url=`, `token-url=`,
// `endpoint=`, `fabric=` when it names a network peer) and every `host=`
// (with its row's `port=`), plus the `token-url=` of each `[auth-provider]`
// row a gateway of F references by `auth=provider:<name>`. A host two
// features share is in both their reaches and denied to neither; a host named
// without a port, against a feature that reaches it on some port, is left to
// the grant rather than denied by a spec that would also cover the port the
// feature owns.
const xap_reach_url_attrs = ['base-url', 'url', 'token-url', 'endpoint', 'fabric', 'server']

struct XapReach {
	host string
	port string // '' = no port written and no default for the scheme
}

fn (r XapReach) spec() string {
	h := if r.host.contains(':') { '[${r.host}]' } else { r.host }
	return if r.port == '' { h } else { '${h}:${r.port}' }
}

fn xap_reach_default_port(scheme string) string {
	return match scheme {
		'http', 'ws' { '80' }
		'https', 'wss' { '443' }
		'ftp' { '21' }
		'sftp', 'ssh' { '22' }
		'smtp' { '25' }
		'smtps' { '465' }
		'imap' { '143' }
		'imaps' { '993' }
		'nats' { '4222' }
		'mqtt' { '1883' }
		'redis' { '6379' }
		'postgres', 'postgresql' { '5432' }
		else { '' }
	}
}

// xap_reach_of_url reads `scheme://[user@]host[:port][/…]` as a reach; none
// for a value that is not a network URL (`mem://`, `file://`, a bare path).
fn xap_reach_of_url(v string) ?XapReach {
	i := v.index('://') or { return none }
	scheme := v[..i].to_lower()
	if scheme in ['mem', 'file', 'journal', 'store'] {
		return none
	}
	mut rest := v[i + 3..]
	for sep in ['/', '?', '#'] {
		if j := rest.index(sep) {
			rest = rest[..j]
		}
	}
	if j := rest.last_index('@') {
		rest = rest[j + 1..]
	}
	if rest == '' {
		return none
	}
	mut host := rest
	mut port := ''
	if rest.starts_with('[') {
		e := rest.index(']') or { return none }
		host = rest[1..e]
		tail := rest[e + 1..]
		if tail.starts_with(':') {
			port = tail[1..]
		}
	} else if c := rest.last_index(':') {
		host = rest[..c]
		port = rest[c + 1..]
	}
	if port == '' {
		port = xap_reach_default_port(scheme)
	}
	return XapReach{
		host: host.to_lower()
		port: port
	}
}

fn xap_reach_collect(e cx.Element, providers map[string][]XapReach, mut out []XapReach) {
	for a in e.attrs {
		v := el_attr_str(e, a.name).trim_space()
		if a.name in xap_reach_url_attrs {
			if r := xap_reach_of_url(v) {
				out << r
			}
		} else if a.name == 'host' && v != '' {
			out << XapReach{
				host: v.trim('[]').to_lower()
				port: el_attr_str(e, 'port')
			}
		} else if a.name == 'auth' && v.starts_with('provider:') {
			out << providers[v.all_after('provider:')] or { []XapReach{} }
		}
	}
	for it in e.items {
		if it.is_element() {
			xap_reach_collect(*it.element(), providers, mut out)
		}
	}
}

// xap_host_feature_net_denies answers, per bound feature, the `host[:port]`
// specs its contract calls run denied (CK-10): the union of every feature's
// reach minus its own.
fn xap_host_feature_net_denies(rtb cx.Element) map[string][]string {
	mut out := map[string][]string{}
	conns := xap_gc_child(rtb, 'connectors') or { return out }
	mut providers := map[string][]XapReach{}
	for it in conns.items {
		if it.is_element() && it.element().name == 'auth-provider' {
			pe := it.element()
			mut rs := []XapReach{}
			xap_reach_collect(*pe, map[string][]XapReach{}, mut rs)
			providers[el_attr_str(*pe, 'name')] = rs
		}
	}
	mut reach := map[string][]XapReach{}
	mut order := []string{}
	for it in conns.items {
		if !it.is_element() || it.element().name != 'connector' {
			continue
		}
		ce := it.element()
		f := el_attr_str(*ce, 'feature')
		if f == '' {
			continue
		}
		mut rs := reach[f] or { []XapReach{} }
		xap_reach_collect(*ce, providers, mut rs)
		if f !in reach {
			order << f
		}
		reach[f] = rs
	}
	for f in order {
		own := reach[f] or { []XapReach{} }
		mut denied := []string{}
		for g in order {
			if g == f {
				continue
			}
			for r in reach[g] or { []XapReach{} } {
				mut mine := false
				for o in own {
					if o.host == r.host && (o.port == r.port || o.port == '' || r.port == '') {
						mine = true
						break
					}
				}
				sp := r.spec()
				if !mine && sp !in denied {
					denied << sp
				}
			}
		}
		if denied.len > 0 {
			out[f] = denied
		}
	}
	return out
}

// xap_host_reach_push narrows the calling thread to feature `f`'s reach
// (CK-10) and answers what xap_host_reach_pop restores. Thread-scoped: the
// host serves on many threads, and a narrowing must neither leak into a
// co-tenant's call nor be dropped by one (code: caps_thread_push_net_denies).
fn xap_host_reach_push(denies map[string][]string, f string) []string {
	return caps_thread_push_net_denies(denies[f] or { []string{} })
}

fn xap_host_reach_pop(prev []string) {
	caps_thread_pop_net_denies(prev)
}

// xap_host_connectors_context is step 1: the deployment context `$host` the
// kit's `open` reads — the host's own context, the installed feature documents
// as `[features …]`, the binding as `[deployment name= [runtime …]]` and, at the
// EMBEDDED tier, the `[fabric …]` the runtime composed over its own journal
// (RULED: OPXAP-1). A kind=bus gateway bound to an embedded fabric
// (`fabric='mem://…'` or `'file://…'`) is performed over the ONE fabric the
// deployment holds, the kit carrying the handle it is handed — a fabric the kit
// opened per gateway would be a new store no other feature could reach
// (connector.md §3.18.6). A served binding (`xsp://`) hands none: its log lives
// in the daemon, and a served gateway dials it itself.
fn xap_host_connectors_context(base cx.Node, xdoc cx.Element, rtb cx.Element, specs []cx.Node, rt_id int) cx.Node {
	mut items := []cx.Node{}
	for it in base.element().items {
		items << it
	}
	items << mk_elem('features', [], specs)
	items << mk_elem('deployment', [mk_attr('name', el_attr_str(xdoc, 'name'))], [
		cx.mk_element(rtb),
	])
	reg := xap_reg()
	if rt := reg.runtimes[rt_id] {
		if rt.has_journal_bind && !rt.journal_remote && rt.journal_fab.is_element()
			&& rt.journal_fab.element().name == 'fabric' {
			items << rt.journal_fab
		}
	}
	return mk_elem('host', [mk_attr('tenant', el_attr_str(base.element(), 'tenant'))], items)
}

fn xap_host_connectors_boot(mut h XapHost, xdoc cx.Element, specs []cx.Node, mut env MatchEnv) ?cx.Node {
	rtb := xap_gc_child(xdoc, 'runtime') or { return none }
	// CK-10: each feature's reach is its own gateways' hosts; every other
	// bound host is denied to its contract calls.
	h.feat_net_denies = xap_host_feature_net_denies(rtb)
	// step 1 — the context the kit reads.
	ctx := xap_host_connectors_context(h.ctx, xdoc, rtb, specs, h.rt_id)
	// steps 2–4 — the driver.
	prefix := 'xap-host-connectors-${h.rt_id}'
	mod := load_module(xap_host_connectors_driver, 'xap-host-connectors:${h.rt_id}', mut
		env.state.module_table) or {
		return xap_flow_host_fault('the host\'s connector driver failed to load: ${err.msg()}')
	}
	register_module_members(mod, prefix, none, mut env) or {
		return xap_flow_host_fault('the host\'s connector driver failed to register: ${err.msg()}')
	}
	boot := xap_member('${prefix}:boot', env) or {
		return xap_flow_host_fault('the host\'s connector driver registered no boot')
	}
	// one keystore per host (RULED: XCO-5, KIT-4): the identity driver opened
	// it already when the deployment holds its key by handle.
	mut held := mk_elem('none', [], [])
	if h.has_auth && h.auth != unsafe { nil } && h.auth.keystore.is_element()
		&& h.auth.keystore.element().name == 'keystore' {
		held = h.auth.keystore
	}
	out := invoke_closure(boot, [ctx, held], mut env) or {
		return xap_flow_host_fault('the host\'s connector driver failed to boot: ${err.msg()}')
	}
	if xd_is_err(out) {
		return out
	}
	if !out.is_element() || out.element().name != 'booted' {
		return xap_flow_host_fault('the host\'s connector driver answered no [booted …]: ${render_canonical(out)}')
	}
	mut refusals := []cx.Node{}
	mut booted := mk_elem('', [], [])
	mut has_host := false
	for it in out.element().items {
		if !it.is_element() {
			continue
		}
		match it.element().name {
			'refusal' { refusals << it }
			'host' {
				booted = it
				has_host = true
			}
			else {}
		}
	}
	if !has_host {
		return xap_flow_host_fault('the host\'s connector driver answered no [host …] context')
	}
	// RULED: SYNC-6 — each row's [sync source= every=|cron=] children are read
	// here, beside the row they ride on, and their refusals listed with the
	// rows' own in document order (KIT4-3).
	tenant := el_attr_str(h.ctx.element(), 'tenant')
	mut has_journal := false
	if _ := xap_flow_host_journal(h) {
		has_journal = true
	}
	mut rows := []cx.Element{}
	if cb := xap_gc_child(rtb, 'connectors') {
		rows = xap_gc_children(cb, 'connector')
	}
	mut syncs := []XapHostSync{}
	mut sync_refusals := [][]cx.Node{}
	for r in rows {
		ss, rs := xap_host_sync_rows(r, el_attr_str(xdoc, 'name'), tenant, specs, has_journal)
		syncs << ss
		sync_refusals << rs
	}
	all := xap_host_sync_merge(rows, refusals, sync_refusals)
	if all.len > 0 {
		return xap_host_binding_refused(all)
	}
	h.ctx = booted
	if syncs.len > 0 {
		if r := xap_host_sync_open(mut h, booted, syncs, mut env) {
			return r
		}
	}
	return none
}

// xap_host_wire_dials translates the deployment's authority DATA into runtime
// dials: [roles] rank ladder × each spec's [governance] grants (a grant to a
// role reaches every role of >= rank; to=any reaches all), plus [agents]
// [capability] rows (feature="*" verb=<effect> expands over the composed
// grammar's verbs of that effect) and autonomy-envelope [allow] rows.
fn xap_host_wire_dials(rt cx.Node, xdoc cx.Element, specs []cx.Node, gram cx.Element) {
	mut role_rank := map[string]f64{}
	mut role_names := []string{}
	// the roles ladder may live under [roles] or [principals] (deployment
	// schema variants — marine uses [principals] with [agent] rows beside).
	for container in ['roles', 'principals'] {
		if rl := xap_gc_child(xdoc, container) {
			for r in xap_gc_children(rl, 'role') {
				rn := el_attr_str(r, 'name')
				if rn == '' || rn in role_rank {
					continue
				}
				role_rank[rn] = el_attr_str(r, 'rank').f64()
				role_names << rn
			}
		}
	}
	for sn in specs {
		if !sn.is_element() {
			continue
		}
		spec := sn.element()
		fname := el_attr_str(spec, 'name')
		gov := xap_gc_child(spec, 'governance') or { continue }
		for g in xap_gc_children(gov, 'grant') {
			verb := el_attr_str(g, 'verb')
			to := el_attr_str(g, 'to')
			if verb == '' {
				continue
			}
			need := if to == 'any' { -1.0 } else { role_rank[to] or { 1e18 } }
			for rn in role_names {
				rank := role_rank[rn] or { 0.0 }
				if to == 'any' || rank >= need {
					xap_host_dial(rt, 'principal:vessel', 'role:${rn}', '${fname}/${verb}')
				}
			}
		}
	}
	if ags := xap_gc_child(xdoc, 'agents') {
		for a in xap_gc_children(ags, 'agent') {
			aid := 'agent:${el_attr_str(a, 'name')}'
			for c in xap_gc_children(a, 'capability') {
				cf := el_attr_str(c, 'feature')
				cv := el_attr_str(c, 'verb')
				if cf == '*' {
					// effect-class row: every composed verb of that effect.
					if vs := xap_gc_child(gram, 'verbs') {
						for v in xap_gc_children(vs, 'verb') {
							if el_attr_str(v, 'effect') == cv {
								xap_host_dial(rt, 'principal:vessel', aid, el_attr_str(v, 'name'))
							}
						}
					}
				} else if cf != '' && cv != '' {
					xap_host_dial(rt, 'principal:vessel', aid, '${cf}/${cv}')
				}
			}
			if au := xap_gc_child(a, 'autonomy') {
				for al in xap_gc_children(au, 'allow') {
					af := el_attr_str(al, 'feature')
					av := el_attr_str(al, 'verb')
					if af != '' && av != '' {
						xap_host_dial(rt, 'principal:vessel', aid, '${af}/${av}')
					}
				}
			}
		}
	}
}

fn xap_host_dial(rt cx.Node, from string, to string, scope string) {
	res := xap_dial([rt, mk_elem('from', [mk_attr('id', from)], []),
		mk_elem('to', [mk_attr('id', to)], []),
		mk_elem('scope', [], [cx.mk_text_node(cx.TextNode{
			value: scope
		})])]) or { cx.mk_element(cx.Element{ name: 'err' }) }
	if xd_is_err(res) {
		// a failed authority translation must be LOUD at boot, never a latent
		// runtime denial with no trace.
		eprintln('cx-xap host: dial ${from} -> ${to} over ${scope} failed: ${xd_err_message(res)}')
	}
}

// ── dispatch (the standard surface) ──────────────────────────────────────────

// xap_host_readout renders a feature's contract readout. The first argument is
// the deployment CONTEXT (#1210, RULED: HC-1 — `$host`, xap_host_context
// above), not the bare store handle. `actor` is the request's RESOLVED identity
// — the §4.12 proven principal on an auth-enabled host, '' (anonymous)
// otherwise — and reaches the readout as a THIRD parameter iff the feature
// declares one (#647):
//   [?def readout scope=public impure ($host $t)]         — the prior arity,
//                                                            identity-blind
//   [?def readout scope=public impure ($host $t $actor)]  — per-principal
//                                                            lens: the feature
//                                                            composes the lens
//                                                            as DATA, scoping
//                                                            happens where the
//                                                            fold happens, and
//                                                            the wire carries
//                                                            only what this
//                                                            principal may see
// The arity dispatch preserves every existing 2-param contract byte-for-byte.
fn xap_host_readout(mut h XapHost, fname string, has_code bool, actor string, mut env MatchEnv) string {
	if !has_code {
		return render_canonical(mk_elem('readout', [mk_attr('feature', fname)],
			[]))
	}
	c := xap_member('${fname}:readout', env) or {
		return render_canonical(mk_elem('readout', [mk_attr('feature', fname)],
			[]))
	}
	t := f64(time.sys_mono_now()) / 1e9 // vtime alias below
	// RULED: KIT-4, FIX-1 — `$t` is the INSTANT the read is served, as a
	// datetime, when this process holds the clock: a connector's `readout`
	// folds what it ingested as valid at `$t` (`journal:fold` … `{valid-at:
	// $t}`, connector.md §13.2), which a monotonic reading cannot answer — the
	// crm-rest readout refused CXER4610 under the host. A host run without the
	// clock capability has no instant to hand and keeps the monotonic reading,
	// byte-for-byte the prior contract.
	mut tv := cx.mk_float(t)
	$if !cx_no_pack_time ? {
		if denied := cap_guard('clock', 'xap-host-readout') {
			_ = denied
		} else if dt := code.time_stdlib_builtin('time-now', []) {
			if !xd_is_err(dt) {
				tv = dt
			}
		}
	}
	mut rargs := [h.ctx, tv]
	nparams := if c.param_specs.len > 0 { c.param_specs.len } else { c.params.len }
	if nparams >= 3 {
		rargs << xap_str(actor)
	}
	out := invoke_closure(c, rargs, mut env) or { mk_elem('readout', [
		mk_attr('feature', fname), mk_attr('error', err.msg())], []) }
	return render_canonical(out)
}

// xap_refusal_like_names — element names an apply result may carry when the
// feature meant a refusal but did not spell `[refused …]` (#1198). Named here
// so the host's "unrecognised apply result" ack has one closed list to read.
const xap_refusal_like_names = ['error', 'refuse', 'refusal', 'reject', 'rejected', 'deny',
	'denied', 'fail', 'failed', 'failure']

// xap_apply_result_words reads the reason-like text an unrecognised apply
// result carries — `reason=` first, then `message=`, then `detail=` — or ''.
fn xap_apply_result_words(e cx.Element) string {
	for k in ['reason', 'message', 'detail'] {
		v := el_attr_str(e, k)
		if v != '' {
			return v
		}
	}
	return ''
}

fn xap_host_ack(ok bool, verb string, extra []cx.Attribute) cxnet.WireResp {
	mut attrs := [cx.Attribute{
		name:  'ok'
		value: cx.sv_of(ok)
	}, mk_attr('verb', verb)]
	attrs << extra
	return xap_wire_cx(200, render_canonical(mk_elem('ack', attrs, [])))
}

// xap_host_gate_free answers whether net may serve this request without
// entering the serve gate (cx-platform-flow#46). The gate holds a request
// while a sched callback runs (cx-core-code#98), and the host's courier is
// one: its turn performs the flow law for as long as a step takes. The
// routes named here run none of the program — the XSP attach handshake under
// a seed-held key (a handle-held key resolves through the keystore driver),
// an act at the reserved path and a delivery on a declared webhook path, each
// admitted in V and POSTED to the boot fiber's channel (RULED: XAP-1b: the
// reactor 'posts and answers 202', 'answered at enqueue, not after
// advancing'). A delegated intent (XCO-3) is performed on the exchange and a
// mounted gateway's webhook runs its driver: both stay gated, as does every
// other route.
fn xap_host_gate_free(rt_id int, method string, raw_path string, body string) bool {
	if method != 'POST' {
		return false
	}
	h := xap_hosts[rt_id] or { return false }
	mut path := raw_path
	if q := path.index('?') {
		path = path[..q]
	}
	if path in h.hooks {
		return false
	}
	if h.has_auth && path == '/attach' {
		return h.auth != unsafe { nil } && h.auth.key_handle == ''
	}
	if h.has_flow {
		if path == xap_flow_act_path {
			if di := xap_flow_delegated_frame(body) {
				_ = di
				return false
			}
			return true
		}
		return path in h.flow.paths
	}
	return false
}

fn xap_host_dispatch(mut h XapHost, method string, raw_path string, body string, hdrs cxnet.XspReqHdrs, wire_hdrs []cxnet.WireHeader, mut env MatchEnv) cxnet.WireResp {
	reg := xap_reg()
	mut rt := reg.runtimes[h.rt_id] or { return cxnet.mk_wire(500, [], 'xap-host: unknown runtime\n') }
	mut path := raw_path
	mut query_nodes := []cx.Node{}
	if q := path.index('?') {
		// #627: the query rides adapter-route requests as parsed [query-params].
		query_nodes = cxnet.http_parse_query(path[q + 1..])
		path = path[..q]
	}
	// §4.12 (issue #394): on an auth-enabled host, POST /attach IS the
	// handshake (always open, host-owned — before adapter routes), and every
	// other non-[public] request — adapter routes included — must carry a
	// verifying §4.8 rule-2 possession proof. Auth off ⇒ this block vanishes
	// and the wire shape is the prior one, byte-for-byte.
	// cx-private#1735 item 1 (RULED: STREAM-1) — a MOUNTED kind=webhook route
	// is authenticated by its gateway's own verification (the MAC over the raw
	// body, connector.md §3.10.1), never by the XSP-AUTH session below: the
	// vendor pushing it holds none. Boot refused every mount that collides with
	// a route this host answers, so the order here is not a precedence.
	if hook := h.hooks[path] {
		return xap_host_hook_serve(mut h, hook, method, path, body, query_nodes, wire_hdrs, mut
			env)
	}
	mut auth_principal := ''
	mut auth_features := ''
	if h.has_auth {
		if method == 'POST' && path == '/attach' {
			return xap_host_attach(mut h, body, hdrs, mut env)
		}
		if !xap_host_auth_public(h.auth, path) {
			d := xap_host_auth_admit(mut h, hdrs, body)
			if !d.ok {
				return d.resp
			}
			auth_principal = d.principal
			auth_features = d.features
		}
	}
	// RULED: XAP-1a, XAP-1b — the embedded runner's two inputs: a webhook
	// delivery on a path an [on kind=webhook …] row declares, and an act at
	// the reserved /.cx/flow/act. Both are POSTED to the boot fiber and
	// answered 202 here; the courier's turn performs them. Boot refused every
	// path that could collide with a route below, so the order is not a
	// precedence, only the cheapest test first. Auth, above, applies to both.
	if h.has_flow && method == 'POST' {
		if path == xap_flow_act_path {
			// RULED: XCO-3 — the counterparty half: a DELEGATED INTENT, the
			// XSP message of the `flow` token (xsp.md §6), rides the reserved
			// act path as an XSP request frame over an authenticated session.
			if di := xap_flow_delegated_frame(body) {
				return xap_flow_delegated(mut h, di, auth_principal, auth_features, mut env)
			}
			// RULED: HOST-3 (xap.md §313's no-claimed-attribution rule): on
			// an auth-enabled host `/.cx/flow/act` is the SESSION's, not the
			// body's — a claimed actor= that is neither the session
			// principal nor one its delegation chain reaches refuses here,
			// before the delivery is ever posted (`cx flow serve` holds no
			// session and is unchanged — X2, flag 3 of the XAP-1 draft).
			if auth_principal != '' {
				claimed := xap_flow_claimed_actor(body)
				if claimed != '' && !xap_flow_act_actor_ok(rt, auth_principal, claimed) {
					return xap_host_auth_refuse(403, 'cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH', 'E_XAP_AUTH: claimed actor "${claimed}" is neither the session principal "${auth_principal}" nor one its delegation chain reaches (xap.md §313, RULED: HOST-3)')
				}
				// RULED: HOSTB-1, HOSTAC-1 — the act's basis is the host's to
				// derive, from the session and the deployment's grant for its
				// actor, never the client's to name on the wire: a claimed
				// authority= that differs refuses here as a claimed actor
				// does, and the ack names the actor the act was admitted as.
				sa := xap_flow_session_act(rt, body, auth_principal) or {
					return xap_host_auth_refuse(403, 'cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH',
						err.msg())
				}
				return xap_flow_post(mut h, 'act', path, sa.body, sa.actor, mut env)
			}
			return xap_flow_post(mut h, 'act', path, body, '', mut env)
		}
		if path in h.flow.paths {
			return xap_flow_post(mut h, 'webhook', path, body, '', mut env)
		}
	}
	// adapter routes FIRST (§6.3 extend): a deployment may enrich a standard
	// route without forking the host. Exact key match, or prefix match when
	// the registered key ends with '/' ('/history/' serves /history/…).
	if handler := xap_host_route_for(h, path) {
		req := build_host_request(method, path, body, query_nodes, wire_hdrs)
		if c := resolve_closure(handler, env) {
			out := invoke_closure(c, [cx.mk_element(req)], mut env) or {
				return cxnet.mk_wire(500, [], 'adapter route failed: ${err.msg()}\n')
			}
			return cxnet.cx_response_to_wire(out, [])
		}
		return cxnet.mk_wire(500, [], 'adapter route is not callable\n')
	}
	if method == 'GET' && path == '/grammar' {
		return xap_wire_cx(200, render_canonical(cx.mk_element(rt.grammar)))
	}
	if method == 'GET' && path == '/features' {
		mut items := []cx.Node{}
		for f in h.feats {
			items << mk_elem('feature', [mk_attr('name', f.name),
				mk_attr('version', f.version)], [])
		}
		return xap_wire_cx(200, render_canonical(mk_elem('features', [], items)))
	}
	if method == 'GET' && path == '/surface' {
		mut items := []cx.Node{}
		for f in h.feats {
			// #647: the resolved request identity reaches every readout that
			// declares an actor param — the per-principal lens folds server-side.
			ro := xap_host_readout(mut h, f.name, f.has_code, auth_principal, mut env)
			items << xap_host_first_elem(ro)
		}
		return xap_wire_cx(200, render_canonical(mk_elem('surface', [], items)))
	}
	if method == 'GET' && path.starts_with('/surface/') {
		fname := path.all_after('/surface/')
		for f in h.feats {
			if f.name == fname {
				return xap_wire_cx(200, xap_host_readout(mut h, fname, f.has_code,
					auth_principal, mut env))
			}
		}
		return cxnet.mk_wire(404, [], 'no such feature: ${fname}\n')
	}
	if method == 'GET' && path == '/stream' {
		// SSE-1 (xsp.md §4.1): ?envelope=xsp negotiates the XSP-envelope
		// carriage for THIS subscription (the downstream twin of the
		// deployment doc's [transport [envelope codec="xsp"]] upstream
		// opt-in). The initial heartbeat is an SSE comment — carriage-neutral.
		wants_xsp, env_refusal := xap_sse_envelope_of(raw_path)
		if env_refusal != '' {
			return cxnet.mk_wire(400, [], env_refusal)
		}
		return cxnet.WireResp{
			status:  200
			sse:     true
			sse_rt:  h.rt_id
			sse_xsp: wants_xsp
			body:    ': hb\n\n'
		}
	}
	if method == 'POST' && path == '/intent' {
		return xap_host_intent(mut h, body, auth_principal, mut env)
	}
	return cxnet.mk_wire(404, [], 'not found\n')
}

// xap_host_route_for: the adapter route for `path` — exact key, or prefix
// key (ends with '/').
fn xap_host_route_for(h XapHost, path string) ?cx.Node {
	if handler := h.routes[path] {
		return handler
	}
	for k, handler in h.routes {
		if k.ends_with('/') && path.starts_with(k) {
			return handler
		}
	}
	return none
}

// xap_host_first_elem re-parses one rendered readout into its root element
// (the canonical text is the transport form; /surface aggregates values).
fn xap_host_first_elem(ro string) cx.Node {
	doc := cx.parse(ro) or { return xap_str(ro) }
	for n in doc.elements {
		if n.is_element() {
			return n
		}
	}
	return xap_str(ro)
}

// build_host_request is the [request] an adapter route's closure receives — the
// shape a [?http-service] handler reads (http.md's locked server-received
// shape): method, path, the parsed [query-params], EVERY wire header as
// [header name= value=] in arrival order, and the body. Its [headers] used to
// be empty, so an adapter could not read Authorization, Content-Type, a cookie
// or a webhook's signature headers (cx-private#1735 item 2, #1814 §4; RULED:
// STREAM-1).
fn build_host_request(method string, path string, body string, query_nodes []cx.Node, wire_hdrs []cxnet.WireHeader) cx.Element {
	body_item := cx.mk_string(body)
	mut hdr_nodes := []cx.Node{cap: wire_hdrs.len}
	for wh in wire_hdrs {
		hdr_nodes << mk_elem('header', [mk_attr('name', wh.name), mk_attr('value', wh.value)], [])
	}
	return cx.Element{
		name:  'request'
		attrs: [
			cx.Attribute{ name: 'method', value: cx.sv_of(method) },
			cx.Attribute{ name: 'path', value: cx.sv_of(path) },
		]
		items: [
			cx.mk_element(cx.Element{ name: 'query-params', items: query_nodes }),
			cx.mk_element(cx.Element{ name: 'headers', items: hdr_nodes }),
			cx.mk_element(cx.Element{ name: 'body', items: [body_item] }),
		]
	}
}

// xap_host_intent: envelope-decode → the ACT → ρ (focus=) → runtime emit (the
// PEP; the qualified act journaled WHOLE) → contract apply over the COMMITTED
// act → ack. RULED: #1260 CA-1/CA-4 — there is ONE act form at every boundary,
// `[do 'ns/verb' [field value]…]`: the body is that act, bare or inside the
// wire envelope `[event actor=? focus=? [do …]]` whose attributes are envelope
// facts (the claimed actor, the ρ narrowing focus), never act fields. The
// `[intent verb= field=…]` attribute body is retired and refused by name — it
// journaled the head alone and handed the module a translated value.
// auth_principal ≠ '' ⇒ the §4.12 proven-actor path: the channel's session
// principal commits, a claimed actor= must equal it byte-for-byte (§4.8), and
// the adapter hook carries no authority.
fn xap_host_intent(mut h XapHost, raw_body string, auth_principal string, mut env MatchEnv) cxnet.WireResp {
	mut text := raw_body
	if h.envelope == 'xsp' {
		bytes := bytes_stdlib_builtin('bytes-from-base64', [xap_str(raw_body.trim_space())]) or {
			return xap_host_ack(false, '', [mk_attr('reason', 'envelope-decode-failed')])
		}
		frame := xsp_stdlib_builtin('xsp-decode', [bytes]) or {
			return xap_host_ack(false, '', [mk_attr('reason', 'envelope-decode-failed')])
		}
		if frame.is_element() {
			if auth_principal != '' {
				// §4.8 rule 1 on the decoded frame's principal field, verbatim.
				checked := xsp_auth_stdlib_builtin('xsp-auth-frame-check', [
					xap_str(auth_principal),
					frame,
				]) or { mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH', 'E_XAP_AUTH: frame check failed') }
				if xd_is_err(checked) {
					return xap_host_auth_wire_err(403, checked)
				}
			}
			mut payload := ''
			for it in frame.element().items {
				if it.is_element() && it.element().name == 'payload' {
					payload = xd_text_content(it.element())
				}
			}
			text = payload
		}
	}
	return xap_host_intent_act(mut h, text, auth_principal, mut env)
}

// xap_host_intent_act is /intent past its envelope: the act text → ρ → the PEP
// and the durable append → the contract apply → the ack. A delegated intent's
// act (RULED: XCO-3) is committed through exactly this path, under the session
// principal it arrived from, so the counterparty half admits and performs it
// the way it admits and performs any act its own session principals post.
fn xap_host_intent_act(mut h XapHost, text string, auth_principal string, mut env MatchEnv) cxnet.WireResp {
	idoc := cx.parse(text) or {
		return xap_host_ack(false, '', [mk_attr('reason', 'intent-parse-failed')])
	}
	mut root := cx.Element{}
	mut found := false
	for n in idoc.elements {
		// RULED: AA-4, AA-5 — a studio command of the automations plane rides
		// the shipped intent wire (ux.md P0-118, P0-130): the session's
		// `ux:automate` / `ux:retire-automation`, answered by the embedded
		// runner's plane (stdlib_xap_host_flow_notd_wasm32_emcc.v).
		if n.is_element() && n.element().name in ['ux:automate', 'ux:retire-automation'] {
			return xap_flow_plane(mut h, *n.element(), auth_principal, mut env)
		}
		if n.is_element() && n.element().name in ['do', 'event', 'intent'] {
			root = *n.element()
			found = true
		}
	}
	if !found {
		return xap_host_ack(false, '', [mk_attr('reason', 'no-act'),
			mk_attr('detail', "the body is the act [do 'ns/verb' [field value]…], bare or inside [event actor= focus= …] (#1260)")])
	}
	if root.name == 'intent' {
		// the retired attribute spelling — refused by name, never translated
		// (translation is where a field was dropped without a refusal).
		return xap_host_ack(false, el_attr_str(root, 'verb'), [
			mk_attr('reason', 'intent-form-retired'),
			mk_attr('detail', "post the act [do 'ns/verb' [field value]…], bare or inside [event actor= focus= …] — the [intent verb= field=] body is retired (#1260, RULED: CA-1)"),
		])
	}
	mut act := cx.Element{}
	mut claimed := ''
	mut focus := ''
	if root.name == 'event' {
		claimed = el_attr_str(root, 'actor')
		focus = el_attr_str(root, 'focus')
		mut has_do := false
		for it in root.items {
			if it.is_element() && it.element().name == 'do' {
				act = *it.element()
				has_do = true
			}
		}
		if !has_do {
			return xap_host_ack(false, '', [mk_attr('reason', 'no-act')])
		}
	} else {
		act = root
	}
	if act.items.len == 0 {
		return xap_host_ack(false, '', [mk_attr('reason', 'no-act')])
	}
	verb := xap_verb_name(act.items[0])
	reg := xap_reg()
	mut rt := reg.runtimes[h.rt_id] or { return cxnet.mk_wire(500, [], 'xap-host: unknown runtime\n') }
	// ρ — the pure resolver, context focus from the envelope's focus=.
	mut rargs := [cx.mk_element(rt.grammar), xap_str(verb)]
	if focus != '' {
		rargs << cx.mk_map([cx.mk_entry('focus', xap_str(focus))])
	}
	resolved := xap_resolve_builtin(rargs) or {
		return xap_host_ack(false, verb, [mk_attr('reason', 'unknown-verb')])
	}
	if xd_is_err(resolved) {
		re := resolved.element()
		ecode := el_attr_str(re, 'code')
		if ecode == 'cx-err:CXER4871' {
			return xap_host_ack(false, verb, [mk_attr('reason', 'ambiguous'),
				mk_attr('candidates', el_attr_str(re, 'candidates'))])
		}
		return xap_host_ack(false, verb, [mk_attr('reason', 'unknown-verb')])
	}
	qualified := xd_str_of(resolved)
	// actor — §4.12 proven path: the channel's session principal commits; a
	// claimed actor= must equal it byte-for-byte (xsp:auth-frame-check — the
	// §4.8 rule, with the envelope's claim as the frame label), and the
	// resolve-actor hook is NOT consulted (a proven principal is never
	// overridden by an adapter's claim). Auth off: the adapter hook over the
	// posted root, else the envelope's claimed actor=, else anonymous.
	mut actor := ''
	if auth_principal != '' {
		checked := xsp_auth_stdlib_builtin('xsp-auth-frame-check', [
			xap_str(auth_principal),
			xap_str(claimed),
		]) or { mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH', 'E_XAP_AUTH: actor check failed') }
		if xd_is_err(checked) {
			return xap_host_auth_wire_err(403, checked)
		}
		actor = auth_principal
	} else {
		if h.has_actor {
			if c := resolve_closure(h.actor, env) {
				out := invoke_closure(c, [cx.mk_element(root)], mut env) or { xap_str('') }
				actor = xd_str_of(out)
			}
		}
		if actor == '' {
			actor = claimed
		}
	}
	// the act, qualified — item 0 becomes the qualified name, and every field
	// child rides into the journal untouched (CA-1: the record IS the act).
	mut qitems := [xap_str(qualified)]
	for i, it in act.items {
		if i == 0 {
			continue
		}
		qitems << it
	}
	do_el := mk_elem('do', [], qitems)
	mut emit_opts := cx.mk_empty_map()
	if actor != '' {
		emit_opts = cx.mk_map([cx.mk_entry('actor', xap_str(actor))])
	}
	ev := xap_emit([mk_elem('xap-runtime', [mk_attr('id', h.rt_id.str())], []),
		do_el, emit_opts], mut env) or {
		return xap_host_ack(false, qualified, [mk_attr('reason', 'emit-failed')])
	}
	if xd_is_err(ev) {
		ee := ev.element()
		return xap_host_ack(false, qualified, [mk_attr('reason', el_attr_str(ee, 'code')),
			mk_attr('actor', actor)])
	}
	// the COMMITTED act — the [do …] the journal appended (the event's child;
	// the bare act on an anonymous emit) — is what the module receives:
	// same value, same Tier-1 address, no translation.
	mut committed := do_el
	if ev.is_element() {
		if ev.element().name == 'do' {
			committed = ev
		} else {
			for it in ev.element().items {
				if it.is_element() && it.element().name == 'do' {
					committed = it
				}
			}
		}
	}
	// admitted — the contract apply runs under the feature's granted slice.
	// The PEP admitted the VERB; the feature may still refuse the VALUES
	// (§1.2/§6.3: its own domain policy — bounds, device state) by returning
	// a [refused reason=…] value, acked ok=false with that reason.
	fname := if i := qualified.index('/') { qualified[..i] } else { qualified }
	if c := xap_member('${fname}:apply', env) {
		// CK-10: the apply runs under this feature's network reach only.
		reach_prev := xap_host_reach_push(h.feat_net_denies, fname)
		applied := invoke_closure(c, [xap_str(qualified), committed, h.ctx], mut env) or {
			xap_host_reach_pop(reach_prev)
			return xap_host_ack(false, qualified, [mk_attr('reason', 'apply-failed'),
				mk_attr('detail', err.msg())])
		}
		xap_host_reach_pop(reach_prev)
		if applied.is_element() {
			ae := applied.element()
			if ae.name == 'refused' {
				// The recognised refusal (§1.2, RULED 1198-a): its reason rides
				// the ack, and so do code= / detail= when the feature supplied
				// them — the absent ones are absent, never empty.
				mut extra := [mk_attr('reason', el_attr_str(ae, 'reason'))]
				rcode := el_attr_str(ae, 'code')
				if rcode != '' {
					extra << mk_attr('code', rcode)
				}
				rdetail := el_attr_str(ae, 'detail')
				if rdetail != '' {
					extra << mk_attr('detail', rdetail)
				}
				extra << mk_attr('actor', actor)
				return xap_host_ack(false, qualified, extra)
			}
			// An err VALUE returned by the contract apply is a FAILED act —
			// the error-as-value model means it arrives as a normal return,
			// and the or {} above only catches raises. Swallowing it acked
			// ok=true on acts that did nothing (same failure class as a
			// swallowed xap_dial error). #1198: an [err] whose words were
			// spelled reason= or detail= (not message=) keeps them — before
			// this the ack said code='' detail='', which reads as "the module
			// gave nothing" when it gave a sentence.
			if xd_is_err(applied) {
				mut detail := el_attr_str(ae, 'message')
				if detail == '' {
					detail = el_attr_str(ae, 'reason')
				}
				if detail == '' {
					detail = el_attr_str(ae, 'detail')
				}
				return xap_host_ack(false, qualified, [
					mk_attr('reason', 'apply-error'),
					mk_attr('code', el_attr_str(ae, 'code')),
					mk_attr('detail', detail),
					mk_attr('actor', actor),
				])
			}
			// #1198 (RULED 1198-a): any OTHER element that carries a reason=,
			// or is named like a refusal, is a refusal the host does not
			// recognise. It is acked ok=false and SAYS SO, with the words the
			// feature supplied — a supplied reason is never dropped silently,
			// and the ack names the shape that would have been understood.
			words := xap_apply_result_words(ae)
			if words != '' || ae.name in xap_refusal_like_names {
				return xap_host_ack(false, qualified, [
					mk_attr('reason', 'apply-error'),
					mk_attr('code', el_attr_str(ae, 'code')),
					mk_attr('detail', 'unrecognised apply result [${ae.name} …]: ${words} — a refusal is [refused reason=…]'),
					mk_attr('actor', actor),
				])
			}
		}
		// push the fresh readout as a named per-feature SSE event.
		xap_host_render_push(mut h, fname)
	}
	return xap_host_ack(true, qualified, [mk_attr('actor', actor)])
}

// xap_host_push_feature renders `fname`'s fresh readout and pushes it as a
// named SSE event — the same frame an admitted act pushes. Deployment
// workers whose changes bypass the intent path (source ingest, sim ticks)
// reach it via [$xap:host-push] (§6.3 extend).
fn xap_host_push_frame(rt_id int, fname string, payload string) {
	mut frame := 'event: ${fname}\n'
	for line in payload.trim_right('\n').split('\n') {
		frame += 'data: ${line}\n'
	}
	frame += '\n'
	// SSE-1 (xsp.md §4.1): the SAME event in both negotiated carriages — the
	// plain named frame to plain subscribers, and the XSP-envelope twin
	// (event name stays a plain SSE line; data = base64(XSP event frame)
	// carrying the identical readout text) to ?envelope=xsp subscribers.
	xap_sse_push(rt_id, frame, xap_sse_named_frame_xsp(fname, payload))
}

// xap_member reads `id` (`<prefix>:<member>`), a public member of a module the
// host registered with register_module_members — a driver (connector, runner,
// webhook, sync, identity) or a feature's contract module — through the core's
// own resolution: the env's tables, then the program scope's import alias.
// Since cx-private#1934 an env with a program scope records the import as an
// ALIAS and copies nothing into env.closures, so indexing that map missed every
// member and each driver boot refused "registered no boot" (cx-platform-xap#32).
fn xap_member(id string, env MatchEnv) ?Closure {
	return resolve_closure(mk_closure_sentinel(id), env)
}

// xap_has_member: whether `id` resolves, as xap_member reads it.
fn xap_has_member(id string, env MatchEnv) bool {
	if _ := xap_member(id, env) {
		return true
	}
	return false
}

// render `fname`'s contract readout in the HOST's boot env (its closures) —
// not the caller's — and push it as the named SSE event. This is what lets a
// deployment worker on another thread push a correct readout.
fn xap_host_render_push(mut h XapHost, fname string) {
	mut has_code := false
	for f in h.feats {
		if f.name == fname {
			has_code = f.has_code
		}
	}
	// #317 template-alias env (see dispatch_request): the host's boot env is
	// an immutable template; reads alias it, writes CoW via cow_bindings /
	// cow_closures.
	mut henv := MatchEnv{
		frame:        frame_child_of_map(h.henv_bindings) // child of the template (#1236 W2)
		closures:        h.henv_closures
		closures_shared: true
		state:           unsafe { h.henv_state }
		scope:           h.henv_scope
		anon_counter:    0
		dyn_context:     if h.henv_dyn.len > 0 { h.henv_dyn.clone() } else { h.henv_dyn }
	}
	// #647: SSE pushes FAN OUT to every /stream subscriber, so a lensed
	// (3-param) readout renders with the ANONYMOUS actor ('') — the feature's
	// lens yields its public subset, the broadcast can never carry one
	// principal's view to another, and a lensed client treats the named event
	// as a change SIGNAL and re-fetches GET /surface/<f> under its own proof.
	xap_host_push_frame(h.rt_id, fname, xap_host_readout(mut h, fname, has_code, '', mut henv))
}

// [$xap:host-push RT FEATURE] — the deployment-worker push surface (§6.3): the
// host renders the feature's contract readout (in its own env) and fans it out
// as the named event to every /stream subscriber, exactly as an admitted act
// does. For change-digest workers, source ingest, and simulation ticks whose
// state changes bypass the intent path.
fn xap_host_push(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: host-push expects (runtime, feature)')
	}
	rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	fname := xap_arg_name(args[1])
	if mut h := xap_hosts[rt.id] {
		xap_host_render_push(mut h, fname)
		return mk_elem('pushed', [mk_attr('feature', fname)], [])
	}
	return mk_err(xap_err_arg_invalid, 'E_XAP: runtime ${rt.id} is not hosted')
}

// xap_host_limits_of reads a `[runtime [limits [limit …] …]]` block: the same
// rows serve's `limits:` takes; an empty block refuses (a binding that binds
// nothing is a deployment mistake, never a silent no-op).
fn xap_host_limits_of(el cx.Element) ![]cxnet.InboundLimit {
	if el.items.len == 0 {
		return error('[runtime [limits]] declares no [limit …] row — a block that limits nothing is a deployment mistake, never a silent no-op (http.md §14.4)')
	}
	for a in el.attrs {
		if a.name != 'share' {
			return error('[runtime [limits …]] takes share= only (got `${a.name}=`)')
		}
	}
	xap_host_limits_share_ms(el)!
	return cxnet.inbound_limits_of(mk_elem('__cx_seq__', [], el.items), '[runtime [limits …]]')
}

// xap_host_limits_share_ms reads `[limits share=<duration> …]` (slice 6: the
// consumption shared across the nodes on the deployment's journal stream every
// <duration>, 50ms..60s); 0 when absent.
fn xap_host_limits_share_ms(el cx.Element) !i64 {
	txt := el_attr_str(el, 'share')
	if txt == '' {
		return 0
	}
	ns := cxnet.inbound_duration_of(txt) or {
		return error('[runtime [limits share=…]] must be a duration like 500ms or 1s (got `${txt}`)')
	}
	ms := ns / 1_000_000
	if ms < 50 || ms > 60_000 {
		return error('[runtime [limits share=…]] is 50ms..60s (got `${txt}`)')
	}
	return ms
}

// xap_host_limits installs the document's limits on runtime `rt_id` (validated
// at the binding read) and, on a journal-bound runtime, the refusal journal.
fn xap_host_limits(xdoc cx.Element, rt_id int) {
	rtb := xap_gc_child(xdoc, 'runtime') or { return }
	el := xap_gc_child(rtb, 'limits') or { return }
	lims := xap_host_limits_of(el) or { return }
	share_ms := xap_host_limits_share_ms(el) or { 0 }
	xap_serve_limiters[rt_id] = cxnet.new_inbound_limiter_of(lims)
	reg := xap_reg()
	if rt := reg.runtimes[rt_id] {
		xap_serve_limits_start(rt_id, rt, xap_serve_limiters[rt_id] or { unsafe { nil } },
			share_ms)
	}
}
