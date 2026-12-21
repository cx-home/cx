module xap

import store

import code {
	AuthzDelegation,
	bytes_stdlib_builtin,
	crypto_stdlib_builtin,
	cx_code_tier2_hash,
	did_stdlib_builtin,
	el_attr_str,
	map_get_node,
	mk_attr,
	mk_elem,
	mk_err,
	module_loader_scan_directives,
	render_canonical,
	time_stdlib_builtin,
	vc_stdlib_builtin,
}

// stdlib_xap_dist.v — native primitives backing the cx-xap DISTRIBUTION
// surface (spec/02-working/xap_feature_distribution_market.md §6.1, P0):
//
//   pkg-tree / pkg-seal / pkg-sign / pkg-publish / pkg-fetch / pkg-verify /
//   pkg-install / pkg-requires-closure
//
// §9 absence discipline (fixture-checked): this engine introduces NO parallel
// primitive — every store interaction goes through store_stdlib_builtin (the
// guarded public dispatcher: hashing, aliases, content addressing are the
// store's), signing/verification through crypto_stdlib_builtin /
// did_stdlib_builtin / vc_stdlib_builtin, and the feature install gate IS
// xap_compose_builtin (the one W1-W6 gate — no second compose gate).

import cx
import os

const xap_err_pkg_invalid = 'cx-err:CXER4880' // E_XAP_PKG_INVALID
const xap_err_pkg_hash_mismatch = 'cx-err:CXER4881' // E_XAP_PKG_HASH_MISMATCH
const xap_err_pkg_sig_invalid = 'cx-err:CXER4882' // E_XAP_PKG_SIG_INVALID
const xap_err_pkg_vc_invalid = 'cx-err:CXER4883' // E_XAP_PKG_VC_INVALID
const xap_err_pkg_gate_rejected = 'cx-err:CXER4884' // E_XAP_PKG_GATE_REJECTED
const xap_err_pkg_not_found = 'cx-err:CXER4886' // E_XAP_PKG_NOT_FOUND
const xap_err_pkg_alias_immutable = 'cx-err:CXER4887' // E_XAP_PKG_ALIAS_IMMUTABLE
const xap_err_pkg_pin_mismatch = 'cx-err:CXER4888' // E_XAP_PKG_PIN_MISMATCH / E_XAP_PKG_PUBLISHER_* (cx-platform-xap#33)
const xap_err_pkg_schema_reinterprets = 'cx-err:CXER4890' // E_XAP_PKG_SCHEMA_REINTERPRETS (RULED: SEA-1)
const xap_err_pkg_coverage_gap = 'cx-err:CXER4891' // E_XAP_PKG_COVERAGE_GAP (RULED: SEA-1)
const xap_err_pkg_contract_reinterprets = 'cx-err:CXER4892' // E_XAP_PKG_CONTRACT_REINTERPRETS (RULED: AD-2, #1182)

// ── dispatch ─────────────────────────────────────────────────────────────────

fn xap_dist_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if refusal := xap_closed_runtime_refusal(name, args) {
		return refusal
	}
	match name {
		'xap-pkg-tree' { return xap_pkg_tree(args) }
		'xap-pkg-seal' { return xap_pkg_seal(args) }
		'xap-pkg-sign' { return xap_pkg_sign(args) }
		'xap-pkg-publish' { return xap_pkg_publish(args) }
		'xap-pkg-fetch' { return xap_pkg_fetch(args) }
		'xap-pkg-verify' { return xap_pkg_verify(args) }
		'xap-pkg-install' { return xap_pkg_install(args) }
		'xap-pkg-requires-closure' { return xap_pkg_requires_closure(args) }
		'xap-pkg-catalog' { return xap_pkg_catalog(args) }
		'xap-license-issue' { return xap_license_issue(args) }
		'xap-license-verify' { return xap_license_verify(args) }
		'xap-bundle-members' { return xap_bundle_members(args) }
		else { return none }
	}
}

// ── entitlements (§5/§5.1): license = attenuating VC ─────────────────────────
//
// A license is an ORDINARY VC whose claim is a §22.2 [delegation] carrying an
// [entitlement …] rider — no DRM subsystem, no new trust primitive (§9): the
// enable-time check is a PEP-style question ("does a verifying entitlement VC
// cover enabling this package?") answered by vc-verify + coverage. Every §5.1
// commercial model is an attenuation SHAPE of the same VC:
//   perpetual     — no expires; versions= range attenuation
//   subscription  — short-lived expires= + grace-until= (offline holders keep
//                   verifying through term + grace; lapse fails the NEXT
//                   verify point, never a running XAP — N-DIST-1)
//   per-seat      — an org VC (seats=N) delegated into principal-bound seat
//                   VCs (seat=k, parent embedded); the chain IS the count,
//                   each seat offline-verifiable, k>N fails attenuation
//   trial/gratis  — a time-boxed / subset-attenuated VC; not a special case
//   bundle        — [members …] set coverage; install stays per-package

// xap_license_issue (issuer-did, issuer-key, subject-did, terms-map) — builds
// the delegation+entitlement claim and issues the VC through the vc module.
// terms: package= versions= kind= seats= seat= grace-until= expires= bundle=
// members=([member package=… versions=…]…) parent=<org VC for seat issuance>.
fn xap_license_issue(args []cx.Node) ?cx.Node {
	if args.len < 4 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: license-issue expects (issuer-did, issuer-key, subject-did, terms)')
	}
	terms := args[3]
	package := xap_map_get_str(terms, 'package')
	bundle := xap_map_get_str(terms, 'bundle')
	if package == '' && bundle == '' {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: license terms need package= or bundle=')
	}
	mut ent_attrs := []cx.Attribute{}
	if package != '' {
		ent_attrs << mk_attr('package', package)
	}
	if bundle != '' {
		ent_attrs << mk_attr('bundle', bundle)
	}
	for k in ['versions', 'kind', 'seats', 'seat', 'grace-until', 'bundle-version'] {
		v := xap_map_get_str(terms, k)
		if v != '' {
			ent_attrs << mk_attr(k, v)
		}
	}
	mut ent_items := []cx.Node{}
	if ms := map_get_node(terms, 'members') {
		mut mitems := []cx.Node{}
		for m in xap_gc_flatten(ms) {
			if m.is_element() && m.element().name == 'member' {
				mitems << m
			}
		}
		if mitems.len > 0 {
			ent_items << mk_elem('members', [], mitems)
		}
	}
	if pv := map_get_node(terms, 'parent') {
		if p := xd_find_elem(pv, 'vc') {
			ent_items << mk_elem('parent', [], [cx.mk_element(p)])
		}
	}
	over := if package != '' { 'pkg:${package}' } else { 'bundle:${bundle}' }
	claim := mk_elem('delegation', [], [
		mk_elem('capabilities', [], [mk_elem('enable', [], [])]),
		mk_elem('over', [], [xap_str(over)]),
		mk_elem('entitlement', ent_attrs, ent_items),
	])
	mut vc_opts_items := []cx.MapEntry{}
	if ex := map_get_node(terms, 'expires') {
		vc_opts_items << cx.mk_entry('expires', ex)
	}
	vc_opts := cx.mk_map(vc_opts_items)
	vc := vc_stdlib_builtin('vc-issue', [args[0], args[1], args[2], claim,
		vc_opts]) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: license issuance rejected its arguments')
	}
	return vc
}

// xap_license_ent extracts the [entitlement] rider from a license VC.
fn xap_license_ent(vc cx.Element) ?cx.Element {
	cl := xap_gc_child(vc, 'claim') or { return none }
	for it in cl.items {
		if it.is_element() && it.element().name == 'delegation' {
			return xap_gc_child(it.element(), 'entitlement')
		}
	}
	return none
}

// ── version ranges: ONE function (cx-platform-xap#33 row 4, DESIGN-33 §4) ──
//
// §6.1's range forms, used by the license coverage check and the requires
// resolver alike: exact (`1.2.0`), `M.x`, `M.N.x`, `*` or empty (every
// version). Any other spelling is refused by the resolver (CXER4880) — never
// looked up as an alias. Order is numeric per segment; a pre-release
// (`1.3.0-rc.1`) sorts below its release.

// xap_version_range_error: '' when `r` is a range spelling §6.1 defines, else
// why not.
fn xap_version_range_error(r string) string {
	if r == '' || r == '*' {
		return ''
	}
	parts := r.split('.')
	if parts.len >= 2 && parts.len <= 3 && parts.last() == 'x' {
		for seg in parts[..parts.len - 1] {
			if !xap_version_is_num(seg) {
				return 'range "${r}" — a wildcard range is M.x or M.N.x with numeric M and N'
			}
		}
		return ''
	}
	core := r.all_before('-')
	cparts := core.split('.')
	if cparts.len < 1 || cparts.len > 3 {
		return 'range "${r}" is not exact (M.N.P), M.x, M.N.x or *'
	}
	for seg in cparts {
		if !xap_version_is_num(seg) {
			return 'range "${r}" is not exact (M.N.P), M.x, M.N.x or *'
		}
	}
	if r.contains('-') && r.all_after('-') == '' {
		return 'range "${r}" has an empty pre-release'
	}
	return ''
}

fn xap_version_is_num(s string) bool {
	if s == '' {
		return false
	}
	for ch in s {
		if ch < `0` || ch > `9` {
			return false
		}
	}
	return true
}

// xap_version_in_range: does `version` fall in range `r`? A spelling outside
// §6.1's forms covers nothing.
fn xap_version_in_range(version string, r string) bool {
	if xap_version_range_error(r) != '' {
		return false
	}
	if r == '' || r == '*' {
		return true
	}
	if r.ends_with('.x') {
		want := r.all_before_last('.x').split('.')
		have := version.all_before('-').split('.')
		if have.len <= want.len {
			return false
		}
		for i, w in want {
			if have[i].int() != w.int() || !xap_version_is_num(have[i]) {
				return false
			}
		}
		return true
	}
	return xap_version_cmp(version, r) == 0
}

// xap_version_cmp: numeric per segment over the release part; equal releases
// order a pre-release below the release, pre-releases by their dot segments
// (numeric where both are numbers).
fn xap_version_cmp(a string, b string) int {
	ac := a.all_before('-').split('.')
	bc := b.all_before('-').split('.')
	n := if ac.len > bc.len { ac.len } else { bc.len }
	for i in 0 .. n {
		x := if i < ac.len { ac[i].int() } else { 0 }
		y := if i < bc.len { bc[i].int() } else { 0 }
		if x != y {
			return if x < y { -1 } else { 1 }
		}
	}
	ap := if a.contains('-') { a.all_after('-') } else { '' }
	bp := if b.contains('-') { b.all_after('-') } else { '' }
	if ap == bp {
		return 0
	}
	if ap == '' {
		return 1
	}
	if bp == '' {
		return -1
	}
	as_ := ap.split('.')
	bs := bp.split('.')
	m := if as_.len > bs.len { as_.len } else { bs.len }
	for i in 0 .. m {
		if i >= as_.len {
			return -1
		}
		if i >= bs.len {
			return 1
		}
		if as_[i] == bs[i] {
			continue
		}
		if xap_version_is_num(as_[i]) && xap_version_is_num(bs[i]) {
			return if as_[i].int() < bs[i].int() { -1 } else { 1 }
		}
		return if as_[i] < bs[i] { -1 } else { 1 }
	}
	return 0
}

// xap_license_version_in_range — the license coverage check reads the one
// range function the resolver reads (DESIGN-33 §4).
fn xap_license_version_in_range(version string, range_ string) bool {
	return xap_version_in_range(version, range_)
}

// xap_license_covers — package/version coverage against an entitlement rider
// (direct package= or bundle [members] membership).
fn xap_license_covers(ent cx.Element, package string, version string) bool {
	p := el_attr_str(ent, 'package')
	if p != '' {
		return p == package
			&& xap_license_version_in_range(version, el_attr_str(ent, 'versions'))
	}
	if ms := xap_gc_child(ent, 'members') {
		for m in xap_gc_children(ms, 'member') {
			if el_attr_str(m, 'package') == package
				&& xap_license_version_in_range(version, el_attr_str(m, 'versions')) {
				return true
			}
		}
	}
	return false
}

// xap_license_vc_check runs vc-verify with the §5.1 grace window: 'valid' is
// ok; 'expired' is still ok while now ≤ the rider's grace-until (offline
// subscription holders); anything else fails.
fn xap_license_vc_check(vc cx.Element, now cx.Node) (string, string) {
	res := vc_stdlib_builtin('vc-verify', [cx.mk_element(vc), now,
		cx.mk_empty_map()]) or { return '', 'malformed' }
	status := if e := xd_elem_of(res, 'vc-verification') {
		el_attr_str(e, 'status')
	} else {
		''
	}
	if status == 'valid' {
		return 'ok', ''
	}
	if status == 'expired' {
		if ent := xap_license_ent(vc) {
			grace := el_attr_str(ent, 'grace-until')
			if grace != '' && xd_str_of(now) <= grace {
				return 'grace', ''
			}
		}
	}
	return '', status
}

// xap_license_verify (vc, package, version, opts{now}) — the enable-time
// entitlement check: VC verifies (window + grace), the coverage holds, and a
// seat VC's chain attenuates correctly (seat ≤ parent seats; parent covers).
fn xap_license_verify(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: license-verify expects (vc, package, version, opts?)')
	}
	vc := xd_find_elem(args[0], 'vc') or {
		return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: not a [vc …] credential',
			[], [])
	}
	package := xap_arg_name(args[1])
	version := xap_arg_name(args[2])
	opts := if args.len > 3 { args[3] } else { cx.mk_empty_map() }
	now := if n := map_get_node(opts, 'now') {
		n
	} else {
		time_stdlib_builtin('time-now', []) or {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: no clock for entitlement verification (pass opts.now)')
		}
	}
	status, fail := xap_license_vc_check(vc, now)
	if status == '' {
		return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: entitlement VC status "${fail}"',
			[mk_attr('status', fail)], [])
	}
	ent := xap_license_ent(vc) or {
		return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: credential carries no [entitlement] rider',
			[], [])
	}
	seat := el_attr_str(ent, 'seat')
	if seat != '' {
		// per-seat chain: the org VC rides inside; issuer/subject must chain
		// (parent.subject == seat issuer) and the seat index must attenuate.
		pwrap := xap_gc_child(ent, 'parent') or {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: seat VC carries no parent org credential',
				[], [])
		}
		parent := xap_gc_child(pwrap, 'vc') or {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: seat VC parent is not a [vc …]',
				[], [])
		}
		pstatus, pfail := xap_license_vc_check(parent, now)
		if pstatus == '' {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: org credential status "${pfail}"',
				[mk_attr('status', pfail)], [])
		}
		org_subject := if s := xap_gc_child(parent, 'subject') {
			xd_text_content(s)
		} else {
			''
		}
		seat_issuer := if s := xap_gc_child(vc, 'issuer') {
			xd_text_content(s)
		} else {
			''
		}
		if org_subject == '' || org_subject != seat_issuer {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: seat issuer "${seat_issuer}" is not the org credential subject "${org_subject}"',
				[], [])
		}
		pent := xap_license_ent(parent) or {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: org credential carries no [entitlement] rider',
				[], [])
		}
		seats := el_attr_str(pent, 'seats').int()
		if seats <= 0 || seat.int() < 1 || seat.int() > seats {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: seat ${seat} exceeds the org entitlement (seats=${seats}) — attenuation violated',
				[mk_attr('seat', seat), mk_attr('seats', '${seats}')], [])
		}
		if !xap_license_covers(pent, package, version) {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: org entitlement does not cover ${package}@${version}',
				[mk_attr('package', package), mk_attr('version', version)], [])
		}
	} else if !xap_license_covers(ent, package, version) {
		// bundle-REFERENCE form (§5.3 "the suite as it grows"): the VC binds a
		// bundle id + version and carries no [members]; the member set is
		// resolved from the CATALOG OBJECT at verify time (opts.store).
		bref := el_attr_str(ent, 'bundle')
		bver := el_attr_str(ent, 'bundle-version')
		// THE DERIVATION RULE (§5.3). A tenant's entitled member set is the
		// CLOSURE of the bundles its VCs name. An enumerated-members VC
		// entitles the set as purchased, closed under nothing — that is the
		// branch above, and it is why it is checked first. A bundle-reference
		// VC entitles the closure the referenced bundle VERSION defines,
		// includes and all, so a member that arrived through an include
		// enables under it. Reading [$xap:bundle-members] here rather than the
		// bundle's own [members] is what makes "members are dependencies, not
		// line items" computable instead of a slogan.
		mut covered := false
		if bref != '' && bver != '' {
			if _ := xap_gc_child(ent, 'members') {
			} else if storen := map_get_node(opts, 'store') {
				closure := xap_bundle_members([storen, xap_str('${bref}@${bver}')]) or {
					mk_elem('members', [], [])
				}
				if cl := xd_elem_of(closure, 'members') {
					for mm in xap_gc_children(cl, 'member') {
						if el_attr_str(mm, 'package') == package
							&& xap_license_version_in_range(version, el_attr_str(mm, 'versions')) {
							covered = true
							break
						}
					}
				}
			}
		}
		if !covered {
			return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: entitlement does not cover ${package}@${version}',
				[mk_attr('package', package), mk_attr('version', version)], [])
		}
	}
	return mk_elem('entitlement-verification', [mk_attr('status', status),
		mk_attr('package', package), mk_attr('version', version)], [])
}

// ── pkg-catalog: discovery over any store, local or served (§4.2 stage 2) ────
//
// Discovery composes the store's own surfaces and nothing else: on a store
// that holds aliases (a local/file registry) the alias table is authoritative;
// on a served cx-store:// handle (no alias verbs on the wire) discovery falls
// back to CXPATH QUERY PUSHDOWN — `//publisher` matches every package
// manifest server-side and each result carries its manifest hash. Trust never
// rests on discovery either way: install/verify re-run the full §3 chain on
// the fetched artifact.
fn xap_pkg_catalog(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-catalog expects (store, opts?)')
	}
	store_node := args[0]
	opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
	term := xap_map_get_str(opts, 'term')
	want_name := xap_map_get_str(opts, 'name')
	want_version := xap_map_get_str(opts, 'version')
	// AD-4 (#1184) — planned supersession, read from [deprecated …] attestations.
	deprecations := xap_pkg_deprecation_index(opts)
	// 1. discovery — aliases when the store holds them, query pushdown otherwise.
	mut alias_of := map[string][]string{} // manifest hash → aliases
	mut hashes := []string{}
	aliases := xd_store('store-list-aliases', [store_node])
	for a in xap_gc_flatten(aliases) {
		if a.is_element() && a.element().name == 'alias' {
			h := el_attr_str(a.element(), 'hash')
			if h == '' {
				continue
			}
			alias_of[h] << el_attr_str(a.element(), 'name')
			if h !in hashes {
				hashes << h
			}
		}
	}
	if hashes.len == 0 {
		q := xd_store('store-query', [store_node, xap_str('//publisher')])
		if xd_is_err(q) {
			return q
		}
		for r in xap_gc_flatten(q) {
			if r.is_element() && r.element().name == 'result' {
				// L97 flat relation: `doc=` carries the containing document's
				// content address (one tuple per match — the `!in` dedup below
				// already collapses multi-match docs to one hash).
				h := el_attr_str(r.element(), 'doc')
				if h != '' && h !in hashes {
					hashes << h
				}
			}
		}
	}
	// 2. project each manifest into a catalog entry (non-manifest docs skip).
	// A [bundle …] doc is a CATALOG OBJECT (§5.3 — a commercial grouping,
	// never a composite feature): it lists as a [bundle] entry with its
	// member set; nothing about it exists at runtime.
	mut keyed := map[string]cx.Node{}
	for h in hashes {
		mdoc := xd_store('store-get-doc', [store_node, xap_str(h)])
		if b := xd_find_elem(mdoc, 'bundle') {
			bname := el_attr_str(b, 'name')
			bversion := el_attr_str(b, 'version')
			if want_name != '' && bname != want_name {
				continue
			}
			if want_version != '' && bversion != want_version {
				continue
			}
			if term != '' && !bname.contains(term) {
				continue
			}
			mut bitems := []cx.Node{}
			for mm in xap_bundle_own_members(b) {
				bitems << cx.mk_element(mm)
			}
			keyed['${bname}@${bversion}'] = mk_elem('bundle', [
				mk_attr('name', bname), mk_attr('version', bversion),
				mk_attr('manifest', h)], bitems)
			continue
		}
		m := xd_find_elem(mdoc, 'package') or { continue }
		name := el_attr_str(m, 'name')
		version := el_attr_str(m, 'version')
		if want_name != '' && name != want_name {
			continue
		}
		if want_version != '' && version != want_version {
			continue
		}
		mut surface := []string{}
		mut items := []cx.Node{}
		if g := xap_gc_child(m, 'grammar') {
			mut vitems := []cx.Node{}
			for v in xap_gc_children(g, 'verb') {
				vn := el_attr_str(v, 'name')
				surface << vn
				vitems << mk_elem('verb', [mk_attr('name', vn)], [])
			}
			for nn in xap_gc_children(g, 'noun') {
				surface << el_attr_str(nn, 'name')
			}
			if vitems.len > 0 {
				items << mk_elem('verbs', [], vitems)
			}
		}
		if ex := xap_gc_child(m, 'exports') {
			mut ditems := []cx.Node{}
			for d in xap_gc_children(ex, 'def') {
				dn := el_attr_str(d, 'name')
				surface << dn
				ditems << mk_elem('def', [mk_attr('name', dn)], [])
			}
			if ditems.len > 0 {
				items << mk_elem('exports', [], ditems)
			}
		}
		if term != '' {
			mut hit := name.contains(term)
			for sname in surface {
				if sname.contains(term) {
					hit = true
					break
				}
			}
			if !hit {
				continue
			}
		}
		pub_did := if p := xap_gc_child(m, 'publisher') {
			el_attr_str(p, 'did')
		} else {
			''
		}
		mut pkg_attrs := [mk_attr('name', name),
			mk_attr('version', version), mk_attr('kind', xap_pkg_kind_of(m)),
			mk_attr('manifest', h), mk_attr('hash', el_attr_str(m, 'hash')),
			mk_attr('publisher', pub_did)]
		// AD-4 (#1184): a deprecated release stays DISCOVERABLE and ranks
		// below its successor. That is the whole distinction from yank, which
		// removes the release from discovery: deprecation says "there is a
		// better one", yank says "do not adopt this". Collapsing them is the
		// misinformation fork the report names — a publisher with a healthy
		// successor should not have to assert a defect to say so.
		mut deprecated := false
		if d := deprecations['${name}@${version}'] {
			deprecated = true
			pkg_attrs << mk_attr('deprecated', 'true')
			pkg_attrs << mk_attr('successor', d.successor)
			if d.since != '' {
				pkg_attrs << mk_attr('deprecated-since', d.since)
			}
			if d.effective != '' {
				pkg_attrs << mk_attr('effective', d.effective)
			}
			if d.reason != '' {
				pkg_attrs << mk_attr('reason', d.reason)
			}
		}
		// The rank rides in the SORT KEY, not in the output: within one
		// package name live releases come first and deprecated ones after,
		// and the ordering stays a pure function of the catalog contents
		// (§3.1 determinism) rather than of store or alias iteration order.
		rank := if deprecated { '1' } else { '0' }
		keyed['${name}\t${rank}\t${version}'] = mk_elem('package', pkg_attrs,
			items)
	}
	mut keys := keyed.keys()
	keys.sort()
	mut out := []cx.Node{}
	for k in keys {
		out << keyed[k] or { continue } // k comes from keyed.keys(); absence impossible
	}
	return mk_elem('catalog', [], out)
}

// XapDeprecation is one `[deprecated …]` attestation, in the yank shape
// (AD-4, #1184): `[deprecated package=NAME version=V since=<version>
// successor=pkg:<name> effective=<date> reason='…']`.
//
// AD-4 refused a MANIFEST element on mechanics, not taste: the manifest is
// sealed and its hash IS the `of=`/`hash=` pin, while deprecation is by
// definition learned AFTER the release was sealed — v1 is deprecated when v2
// ships. A manifest element could only ever deprecate a package in advance of
// its own successor existing.
//
// It is an ATTESTATION for the same reason yank is, and inherits N-DIST-1 (no
// remote reach-in) for free: nothing reaches into an installed tree, the fact
// travels as a signed VC by the publisher DID and consumers read it where
// they already look.
struct XapDeprecation {
	successor string
	since     string
	effective string
	reason    string
}

// xap_pkg_deprecation_index reads `[deprecated …]` attestations supplied in
// `opts.deprecations`, keyed `name@version`.
//
// Surfacing is INFORMATIONAL, never a refusal (AD-4(a)): a deprecated release
// still composes, still enables, still installs. A consumer is told there is a
// successor at the two moments it can act on one — here at discovery, and at
// re-pin where the composer already diffs grammars — and is never stopped.
// Refusing would make deprecation a slower yank, which is exactly the fork
// the ruling closes.
fn xap_pkg_deprecation_index(opts cx.Node) map[string]XapDeprecation {
	mut out := map[string]XapDeprecation{}
	deps := map_get_node(opts, 'deprecations') or { return out }
	for n in xap_gc_flatten(deps) {
		if !n.is_element() {
			continue
		}
		e := n.element()
		if e.name != 'deprecated' {
			continue
		}
		pkg := el_attr_str(e, 'package')
		ver := el_attr_str(e, 'version')
		if pkg == '' || ver == '' {
			continue
		}
		out['${pkg}@${ver}'] = XapDeprecation{
			successor: el_attr_str(e, 'successor')
			since:     el_attr_str(e, 'since')
			effective: el_attr_str(e, 'effective')
			reason:    el_attr_str(e, 'reason')
		}
	}
	return out
}

// ── small helpers ────────────────────────────────────────────────────────────

// xd_store reports a store-surface result, mapping a dispatcher miss to a
// clean invalid-arg err (the store module owns every real error value).
fn xd_store(name string, args []cx.Node) cx.Node {
	if r := store.store_stdlib_builtin(name, args) {
		return r
	}
	return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: store surface "${name}" rejected its arguments')
}

fn xd_is_err(n cx.Node) bool {
	return n.is_element() && (n.element()).name == 'err'
}

fn xd_str_of(n cx.Node) string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_node().value)
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	return ''
}

// xd_elem_of returns the node as an element of the given name, or none.
fn xd_elem_of(n cx.Node, name string) ?cx.Element {
	if n.is_element() && n.element().name == name {
		return *n.element()
	}
	return none
}

// xd_find_elem finds an element of the given name in the node OR any
// sequence/array packing around it — so a path-projected value (e.g.
// `$doc//package`) is as good as the element itself at every pkg-* seam.
fn xd_find_elem(n cx.Node, name string) ?cx.Element {
	for it in xap_gc_flatten(n) {
		if it.is_element() && it.element().name == name {
			return *it.element()
		}
	}
	return none
}

// xd_text_content joins the text/scalar items of an element (an [entry …]'s
// payload, a manifest text field).
fn xd_text_content(e cx.Element) string {
	mut out := ''
	for it in e.items {
		out += xd_str_of(it)
	}
	return out
}

// xd_with_attr returns the element with attr `name` set to `val` (replacing).
fn xd_with_attr(e cx.Element, name string, val string) cx.Element {
	mut attrs := []cx.Attribute{}
	for a in e.attrs {
		if a.name != name {
			attrs << a
		}
	}
	attrs << mk_attr(name, val)
	return cx.Element{
		name:  e.name
		attrs: attrs
		items: e.items
	}
}

// xd_without_child returns the element with all children named `name` removed.
fn xd_without_child(e cx.Element, name string) cx.Element {
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() && it.element().name == name {
			continue
		}
		items << it
	}
	return cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	}
}

// ── pkg-tree (pure): entries → the canonical content document ────────────────

// xap_pkg_tree builds the canonical [package-tree …]: entries sorted by path,
// so the same entry SET yields byte-identical canonical form — its store hash
// IS the package's Tier-1 hash. Path discipline is fail-closed: empty,
// absolute, '..'-traversing, or duplicate paths are CXER4880.
fn xap_pkg_tree(args []cx.Node) ?cx.Node {
	mut entries := []cx.Element{}
	for a in args {
		for n in xap_gc_flatten(a) {
			e := xd_elem_of(n, 'entry') or {
				return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-tree takes [entry path=… CONTENT] elements, got: ${render_canonical(n)}',
					[], [])
			}
			entries << e
		}
	}
	mut seen := map[string]bool{}
	for e in entries {
		p := el_attr_str(e, 'path')
		if p == '' {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: entry with empty path', [],
				[])
		}
		if p.starts_with('/') || p.split('/').contains('..') {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: entry path "${p}" must be relative and traversal-free',
				[mk_attr('path', p)], [])
		}
		if seen[p] {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: duplicate entry path "${p}"',
				[mk_attr('path', p)], [])
		}
		seen[p] = true
	}
	entries.sort_with_compare(fn (a &cx.Element, b &cx.Element) int {
		pa := el_attr_str(*a, 'path')
		pb := el_attr_str(*b, 'path')
		if pa < pb {
			return -1
		}
		if pa > pb {
			return 1
		}
		return 0
	})
	mut items := []cx.Node{}
	for e in entries {
		items << cx.mk_element(e)
	}
	return mk_elem('package-tree', [], items)
}

// ── manifest validation (kind-aware, §2) ─────────────────────────────────────

// xap_pkg_kind_of reads the manifest kind, defaulting to feature (§1.1).
fn xap_pkg_kind_of(m cx.Element) string {
	k := el_attr_str(m, 'kind')
	if k == '' {
		return 'feature'
	}
	return k
}

// xap_pkg_validate_draft is the kind-aware §2 structural check shared by seal
// (draft: hash/signature not yet present) and publish (sealed+signed form).
fn xap_pkg_validate_draft(m cx.Element) ?cx.Node {
	if el_attr_str(m, 'name') == '' || el_attr_str(m, 'version') == '' {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest requires name= and version=',
			[], [])
	}
	kind := xap_pkg_kind_of(m)
	if kind !in ['feature', 'library', 'client', 'vocabulary'] {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: kind "${kind}" is not feature|library|client|vocabulary',
			[mk_attr('kind', kind)], [])
	}
	pub_el := xap_gc_child(m, 'publisher') or {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest requires a [publisher did=…]',
			[], [])
	}
	if el_attr_str(pub_el, 'did') == '' {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: publisher requires did=', [],
			[])
	}
	if kind == 'library' {
		if _ := xap_gc_child(m, 'needs') {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: a kind=library package MUST NOT declare [needs] — libraries hold no authority (N-DIST-2)',
				[], [])
		}
		if _ := xap_gc_child(m, 'exports') {
		} else {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: a kind=library package requires an [exports] listing',
				[], [])
		}
	}
	// kind=vocabulary (§1.1, §2; composition spec §4.14; RULED: STREAM-1,
	// cx-private#1199) — a declared key vocabulary holds no authority and
	// carries no code: no [needs], no [exports]. Its [keys] listing is seal's
	// to project.
	if kind == 'vocabulary' {
		for forbidden in ['needs', 'exports'] {
			if _ := xap_gc_child(m, forbidden) {
				return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: a kind=vocabulary package MUST NOT declare [${forbidden}] — a vocabulary declares what keys mean and holds no authority and no code (§1.1)',
					[], [])
			}
		}
	}
	return none // valid — no error value
}

// ── pkg-seal: store the tree, pin its hash, store the manifest beside ────────

fn xap_pkg_seal(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-seal expects (store, tree, draft)')
	}
	tree := xd_find_elem(args[1], 'package-tree') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-seal expects a [package-tree …] (see pkg-tree)')
	}
	draft0 := xd_find_elem(args[2], 'package') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-seal expects a [package …] manifest draft')
	}
	if verr := xap_pkg_validate_draft(draft0) {
		return verr
	}
	// §1.2 runtime contract, at the CHEAPEST moment (RULED: 1195-a). Seal is
	// the one operation handed both the tree and the draft directly, and it is
	// already the §2 kind-aware manifest-validity moment — so it is where a
	// manifest's claim ABOUT a specific tree can first be false. Without this a
	// publisher seals, signs, publishes and verifies a package no host can
	// install and hears nothing (#1195, measured through registry/publish.cx,
	// which never installs).
	//
	// FEATURES ONLY, and deliberately: §1.2 is the FEATURE runtime contract.
	// A library's module-surface check belongs to §2 and the install gate
	// (fixture 017) — extending seal to it was tried and REVERTED here,
	// because fixture 004 (`seal-pins-tree-hash`) seals a toy `kind=library`
	// whose tree entry is the literal text 'code' while its manifest exports
	// `toylib/id`. That fixture is a prior ruling about what seal IS — the
	// tree-hash pin — and it outranks a widening #1195 never asked for. The
	// library half is a separate change with its own fixture work; nothing
	// about it is made harder by this one.
	// §2 [compatibility] (#1272, RULED: 1272-a1) — seal is the moment the claim
	// can be made truthfully, so seal COMPUTES it: the §1.2 contract revision
	// this toolchain implements, and the toolchain VERSION beside it. A
	// hand-authored block is overwritten, never merged — it is a claim about a
	// validation the author did not perform. The stamp lands BEFORE the contract
	// check below, so seal's own check reads the value it just wrote and the
	// three points that run that function stay one function.
	mut draft := xap_pkg_compatibility_stamp(draft0)
	// kind=vocabulary — the [keys] listing is PROJECTED from the tree's one
	// <name>.vocab.cxd, never honored from the draft (§2; RULED: STREAM-1).
	if xap_pkg_kind_of(draft) == 'vocabulary' {
		draft = xap_pkg_seal_vocabulary(tree, draft) or {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: ${err.msg()}', [],
				[])
		}
	}
	if xap_pkg_kind_of(draft) == 'feature' {
		if cerr := xap_pkg_contract_check(tree, draft) {
			return cerr
		}
	}
	tput := xd_store('store-put-doc', [args[0], cx.mk_element(tree)])
	if xd_is_err(tput) {
		return tput
	}
	tier1 := xd_str_of(tput)
	sealed := xd_with_attr(draft, 'hash', tier1)
	mput := xd_store('store-put-doc', [args[0], cx.mk_element(sealed)])
	if xd_is_err(mput) {
		return mput
	}
	return mk_elem('sealed', [mk_attr('hash', tier1), mk_attr('manifest', xd_str_of(mput))],
		[])
}

// ── pkg-sign (pure): ed25519 over the WHOLE manifest (cx-platform-xap#33) ───
//
// DESIGN-33 §1 (https://github.com/cx-home/cx-platform-xap/issues/33): the
// signature covers the manifest, not only its content hash. The signed
// message is `cx-pkg-sig-2:` + the store's canonical hash of the manifest with
// its [signature] child removed — that hash covers every attribute and child
// (name, version, kind, publisher, requires, needs, exports, compatibility,
// and hash= itself, which binds the content tree), so content and manifest are
// bound by one signature. Before #33 the message was the bare hash= string:
// a registry could keep the genuine signed content and serve other requires /
// exports beside it, and verify answered ok.

const xap_pkg_sig_prefix = 'cx-pkg-sig-2:'

// xap_pkg_sig_message: the message a package signature covers.
fn xap_pkg_sig_message(m cx.Element) !string {
	h := store.store_doc_hash(cx.mk_element(xd_without_child(m, 'signature')))!
	return xap_pkg_sig_prefix + h
}

// xap_pkg_key_id: the key id `pkg-sign` writes as key= — the publisher DID's
// key (for did:key, the one key, `<did>#<multibase>`).
fn xap_pkg_key_id(did string) string {
	return '${did}#${did.all_after_last(':')}'
}

// xap_pkg_key_of_did: does key= name a key of `did`? A did:key has exactly one
// key; any other method's key id is `<did>#<fragment>`.
fn xap_pkg_key_of_did(key string, did string) bool {
	if did.starts_with('did:key:') {
		return key == xap_pkg_key_id(did)
	}
	return key.starts_with('${did}#') && key.len > did.len + 1
}

fn xap_pkg_sign(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-sign expects (manifest, private-key)')
	}
	m := xd_find_elem(args[0], 'package') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-sign expects a sealed [package …] manifest')
	}
	tier1 := el_attr_str(m, 'hash')
	if tier1 == '' {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-sign requires a SEALED manifest (hash= present; seal first)')
	}
	pub_el := xap_gc_child(m, 'publisher') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-sign requires a [publisher did=…] on the manifest')
	}
	did := el_attr_str(pub_el, 'did')
	if did == '' {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-sign requires a [publisher did=…] on the manifest')
	}
	unsigned := xd_without_child(m, 'signature')
	msg := xap_pkg_sig_message(unsigned) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest hash failed: ${err.msg()}')
	}
	sig := crypto_stdlib_builtin('crypto-ed25519-sign', [args[1], xap_str(msg)]) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: signing rejected its arguments')
	}
	if xd_is_err(sig) {
		return sig
	}
	// The private key must be the publisher DID's key: nobody signs under a
	// name they do not hold by mistake (DESIGN-33 §1). Checked the way verify
	// will check it — the signature verifies against the DID, or it is refused.
	held := did_stdlib_builtin('did-verify-control', [xap_str(did), xap_str(msg), sig]) or {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: publisher DID "${did}" is not verifiable — pkg-sign cannot check the key is its key',
			[mk_attr('publisher', did)], [])
	}
	if xd_str_of(held) != 'true' {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: the private key given is not the key of the manifest\'s publisher "${did}" — sign with the publisher\'s key',
			[mk_attr('publisher', did)], [])
	}
	hexv := bytes_stdlib_builtin('bytes-to-hex', [sig]) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: signature encoding failed')
	}
	mut items := unsigned.items.clone()
	// I1 stream 19 (L36 rule 2): the provenance suite slot is an ATOM —
	// type-strict, closed-vocabulary, never confusable with a data string.
	items << mk_elem('signature', [cx.new_attribute('alg', cx.sv_of('ed25519'),
		cx.AttributeMeta{ data_type: ?string('atom') }), mk_attr('covers', 'manifest'),
		mk_attr('key', xap_pkg_key_id(did)), mk_attr('value', xd_str_of(hexv))], [])
	return cx.mk_element(cx.Element{
		name:  unsigned.name
		attrs: unsigned.attrs
		items: items
	})
}

// ── pkg-publish: alias name@version → manifest hash (immutably) ─────────────

fn xap_pkg_publish(args []cx.Node) ?cx.Node {
	if args.len < 4 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-publish expects (store, name, version, manifest-hash)')
	}
	name := xap_arg_name(args[1])
	version := xap_arg_name(args[2])
	mhash := xap_arg_name(args[3])
	if name == '' || version == '' || mhash == '' {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: publish requires name, version, manifest-hash')
	}
	mdoc := xd_store('store-get-doc', [args[0], xap_str(mhash)])
	if xd_is_err(mdoc) {
		return mk_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: no manifest object ${mhash} in the store')
	}
	m := xd_elem_of(mdoc, 'package') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: object ${mhash} is not a [package …] manifest')
	}
	if _ := xap_gc_child(m, 'signature') {
	} else {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: publish requires a SIGNED manifest — sign from day one (§4.1)')
	}
	// Schema-lineage stage (RULED: SEA-1, §6 step 3): against the previous
	// released version, changed schema entries classify via schema.md §16.5 —
	// derivable changes derive their claim; a reinterpreting change uncovered
	// by an authored in-tree claim refuses CXER4890 BEFORE anything stages.
	lerr, lhas_err, lchildren := xap_pkg_publish_lineage_stage(args[0], name, version, m)
	if lhas_err {
		return lerr
	}
	// Contract-lineage stage (RULED: AD-2, #1182) — the same treatment for
	// the .feature.cxd CONTRACT that the schema stage above gives *.cxs.
	// Runs AFTER it so a package changing both reports the schema first,
	// which is the half an adopter can act on without re-composing.
	cerr, chas_err, cchildren := xap_pkg_publish_contract_stage(args[0], name, version, m)
	if chas_err {
		return cerr
	}
	alias := '${name}@${version}'
	existing := xd_store('store-get-alias', [args[0], xap_str(alias)])
	prev := xd_str_of(existing)
	if prev != '' && prev != mhash && !xap_pkg_is_resign(args[0], prev, m) {
		return xap_gc_err(xap_err_pkg_alias_immutable, 'E_XAP_PKG_ALIAS_IMMUTABLE: released alias "${alias}" already names ${prev} — a new artifact is a new version',
			[mk_attr('alias', alias)], [])
	}
	// one name, one publisher in this store (DESIGN-33 §2): a guard for an
	// honest registry, not a trust source — verify's anchor is the trust.
	if perr := xap_pkg_publisher_guard(args[0], name, version, m) {
		return perr
	}
	if prev != mhash {
		aset := xd_store('store-set-alias', [args[0], xap_str(alias), xap_str(mhash)])
		if xd_is_err(aset) {
			return aset
		}
	}
	return mk_elem('published', [mk_attr('alias', alias), mk_attr('manifest', mhash)],
		xap_pkg_merge_children(lchildren, cchildren))
}

// xap_pkg_is_resign — the one more idempotent publish DESIGN-33 §5 admits: a
// re-signed manifest is a new object (the signature is inside it) but the
// same artifact. The alias may move to it when the new manifest equals the
// one it names in everything but [signature], the old one does not pass the
// signature stage under the present rules and the new one does. Anything
// else stays CXER4887.
fn xap_pkg_is_resign(store_node cx.Node, prev string, m cx.Element) bool {
	pm := xd_elem_of(xd_store('store-get-doc', [store_node, xap_str(prev)]), 'package') or {
		return false
	}
	ph := store.store_doc_hash(cx.mk_element(xd_without_child(pm, 'signature'))) or {
		return false
	}
	nh := store.store_doc_hash(cx.mk_element(xd_without_child(m, 'signature'))) or {
		return false
	}
	if ph != nh {
		return false
	}
	if _ := xap_pkg_check_signature(pm) {
		// the old manifest fails today's signature stage …
		if _ := xap_pkg_check_signature(m) {
			return false
		}
		return true // … and the new one passes it
	}
	return false
}

// xap_pkg_publisher_guard: a new version of a name whose released versions in
// this store carry another publisher refuses CXER4888 naming both.
fn xap_pkg_publisher_guard(store_node cx.Node, name string, version string, m cx.Element) ?cx.Node {
	pub_el := xap_gc_child(m, 'publisher') or { return none }
	did := el_attr_str(pub_el, 'did')
	aliases := xd_store('store-list-aliases', [store_node])
	for a in xap_gc_flatten(aliases) {
		if !a.is_element() || a.element().name != 'alias' {
			continue
		}
		an := el_attr_str(a.element(), 'name')
		if !an.starts_with('${name}@') || an == '${name}@${version}' {
			continue
		}
		om := xd_elem_of(xd_store('store-get-doc', [store_node, xap_str(el_attr_str(a.element(),
			'hash'))]), 'package') or { continue }
		if el_attr_str(om, 'name') != name {
			continue
		}
		ope := xap_gc_child(om, 'publisher') or { continue }
		odid := el_attr_str(ope, 'did')
		if odid != '' && odid != did {
			return xap_gc_err(xap_err_pkg_pin_mismatch, 'E_XAP_PKG_PUBLISHER_MISMATCH: "${name}@${version}" names publisher "${did}"; "${an}" in this store is published by "${odid}" — one name, one publisher',
				[mk_attr('name', name), mk_attr('publisher', did), mk_attr('accepted', odid)], [])
		}
	}
	return none
}

// ── the publish-time schema-lineage stage (RULED: SEA-1, §6 step 3) ─────────

// xap_pkg_schema_entries: path → text for every `*.cxs` tree entry.
fn xap_pkg_schema_entries(tree cx.Element) map[string]string {
	mut out := map[string]string{}
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry' {
			p := el_attr_str(it.element(), 'path')
			if p.ends_with('.cxs') {
				out[p] = xd_text_content(it.element())
			}
		}
	}
	return out
}

// xap_pkg_authored_lineage_claims collects [schema-lineage] claims authored
// into the package tree (entries whose path ends `lineage.cx` — SEA-1d).
fn xap_pkg_authored_lineage_claims(tree cx.Element) []cx.Element {
	mut out := []cx.Element{}
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry'
			&& el_attr_str(it.element(), 'path').ends_with('lineage.cx') {
			doc := cx.parse(xd_text_content(it.element())) or { continue }
			for n in doc.elements {
				if n.is_element() && n.element().name == 'schema-lineage' {
					out << n.element()
				}
			}
		}
	}
	return out
}

// xap_pkg_claim_endpoint reads a claim's [from]/[to] child text.
fn xap_pkg_claim_endpoint(c cx.Element, which string) string {
	for it in c.items {
		if it.is_element() && it.element().name == which {
			if it.element().items.len > 0 {
				v := it.element().items[0]
				if v.is_scalar_node() {
					return cx.scalar_value_str_public(v.scalar_node().value)
				}
				if v.is_text_node() {
					return v.text_node().value
				}
			}
		}
	}
	return ''
}

// xap_pkg_prev_version: the highest released version of `name` below
// `version` — ('', '') when none. Lineage aliases (`+lineage`) never count.
fn xap_pkg_prev_version(store_node cx.Node, name string, version string) (string, string) {
	new_key := xap_pkg_semver_key(version)
	mut best := ''
	mut best_key := ''
	mut best_hash := ''
	aliases := xd_store('store-list-aliases', [store_node])
	for a in xap_gc_flatten(aliases) {
		if a.is_element() && a.element().name == 'alias' {
			an := el_attr_str(a.element(), 'name')
			if !an.starts_with('${name}@') || an.contains('+') {
				continue
			}
			v := an.all_after('${name}@')
			k := xap_pkg_semver_key(v)
			if k < new_key && (best == '' || k > best_key) {
				best = v
				best_key = k
				best_hash = el_attr_str(a.element(), 'hash')
			}
		}
	}
	return best, best_hash
}

// xap_pkg_publish_lineage_stage diffs the new version's schema entries
// against the previous released version's (path-matched), derives Lane-2
// [schema-lineage] claims for derivable changes (via cx.schema_compat,
// schema.md §16.5), accepts authored in-tree claims covering a
// reinterpreting pair, and otherwise refuses CXER4890 carrying the
// classifier's [missing-rule …] prompts. Accepted claims are stored as one
// lineage document aliased `NAME@VERSION+lineage` (SEA-1d). Returns
// (err, has_err, result-children).
fn xap_pkg_publish_lineage_stage(store_node cx.Node, name string, version string, m cx.Element) (cx.Node, bool, []cx.Node) {
	prev_v, prev_mhash := xap_pkg_prev_version(store_node, name, version)
	if prev_v == '' {
		return store.jrn_null(), false, []cx.Node{}
	}
	new_tree := xap_pkg_tree_of(store_node, m) or { return store.jrn_null(), false, []cx.Node{} }
	prev_mdoc := xd_store('store-get-doc', [store_node, xap_str(prev_mhash)])
	prev_m := xd_elem_of(prev_mdoc, 'package') or { return store.jrn_null(), false, []cx.Node{} }
	prev_tree := xap_pkg_tree_of(store_node, prev_m) or { return store.jrn_null(), false, []cx.Node{} }
	old_schemas := xap_pkg_schema_entries(prev_tree)
	new_schemas := xap_pkg_schema_entries(new_tree)
	authored := xap_pkg_authored_lineage_claims(new_tree)
	mut paths := []string{}
	for p, _ in old_schemas {
		if p in new_schemas {
			paths << p
		}
	}
	paths.sort()
	mut claims := []cx.Node{}
	mut derived_n := 0
	mut authored_n := 0
	for p in paths {
		old_text := old_schemas[p]
		new_text := new_schemas[p]
		if old_text == new_text {
			continue
		}
		rep := cx.schema_compat(old_text, new_text, cx.SchemaCompatOpts{}) or {
			continue // not a loadable schema pair — nothing to classify
		}
		if rep.verdict == 'identical' {
			continue
		}
		if rep.verdict == 'derivable' {
			tdoc := cx.parse(rep.translator) or { continue }
			for n in tdoc.elements {
				if n.is_element() && n.element().name == 'schema-lineage' {
					claims << n
					derived_n++
				}
			}
			continue
		}
		// refused — an authored claim covering exactly this pair admits it.
		mut covered := false
		for ac in authored {
			if xap_pkg_claim_endpoint(ac, 'from') == rep.from_addr
				&& xap_pkg_claim_endpoint(ac, 'to') == rep.to_addr {
				claims << cx.mk_element(ac)
				authored_n++
				covered = true
				break
			}
		}
		if covered {
			continue
		}
		mut missing := []cx.Node{}
		for c in rep.changes {
			if c.prompt != '' {
				mut mattrs := [mk_attr('class', c.class), mk_attr('type', c.type_name)]
				if c.field != '' {
					mattrs << mk_attr('field', c.field)
				}
				mattrs << mk_attr('prompt', c.prompt)
				missing << mk_elem('missing-rule', mattrs, [])
			}
		}
		return xap_gc_err(xap_err_pkg_schema_reinterprets, 'E_XAP_PKG_SCHEMA_REINTERPRETS: schema ${p} changed ${prev_v} -> ${version} in a way that reinterprets data — publish refused; each [missing-rule] names the rule that would admit it (author the claim in a `lineage.cx` tree entry, or make the change derivable — schema.md §16.5, RULED: SEA-1)',
			[mk_attr('path', p), mk_attr('from', rep.from_addr),
			mk_attr('to', rep.to_addr)], missing), true, []cx.Node{}
	}
	if claims.len == 0 {
		return store.jrn_null(), false, []cx.Node{}
	}
	ldoc := mk_elem('lineage', [mk_attr('package', name), mk_attr('version', version)],
		claims)
	lput := xd_store('store-put-doc', [store_node, ldoc])
	if xd_is_err(lput) {
		return lput, true, []cx.Node{}
	}
	lhash := xd_str_of(lput)
	laset := xd_store('store-set-alias', [store_node, xap_str('${name}@${version}+lineage'),
		xap_str(lhash)])
	if xd_is_err(laset) {
		return laset, true, []cx.Node{}
	}
	return store.jrn_null(), false, [
		mk_elem('lineage', [mk_attr('doc', lhash),
			mk_attr('claims', claims.len.str()), mk_attr('derived', derived_n.str()),
			mk_attr('authored', authored_n.str())], []),
	]
}

// ── pkg-fetch: hash or name@version → the manifest document ─────────────────

fn xap_pkg_fetch(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-fetch expects (store, ref)')
	}
	ref := xap_arg_name(args[1])
	mut mhash := ref
	if ref.contains('@') {
		got := xd_store('store-get-alias', [args[0], xap_str(ref)])
		mhash = xd_str_of(got)
		if mhash == '' {
			return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: no published alias "${ref}"',
				[mk_attr('ref', ref)], [])
		}
	}
	mdoc := xd_store('store-get-doc', [args[0], xap_str(mhash)])
	if xd_is_err(mdoc) {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: no manifest object ${mhash}',
			[mk_attr('ref', ref)], [])
	}
	if _ := xd_elem_of(mdoc, 'package') {
		return mdoc
	}
	return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: object ${mhash} is not a [package …] manifest')
}

// ── pkg-verify: the §3 fail-closed chain ─────────────────────────────────────

// XapPkgAnchor — whose key the caller accepts (DESIGN-33 §2,
// cx-platform-xap#33). status=ok means "signed by a publisher the caller
// accepts", and the caller says who that is:
//   - by_hash: the package was named by its manifest hash (a `#hash` pin, an
//     installed deployment row, `pkg-verify STORE <hash>`) — the hash covers
//     the publisher since the signature covers the manifest, so the pin is the
//     anchor;
//   - publishers: name → DID ('*' = every name) — OPTS.publishers, a
//     deployment's [publishers] block, the CX_PKG_PUBLISHERS file.
// Neither, for a reference by name → CXER4888. Before #33 the publisher DID
// was read from the manifest being checked, so a manifest vouched for itself.
struct XapPkgAnchor {
mut:
	by_hash    bool
	publishers map[string]string
	source     string
}

// xap_pkg_publishers_into reads accepted publishers from either spelling: a
// `{<name>: <did>, …}` map, or a `[publishers [publisher name= did=] …]`
// element (also found inside a wrapper, e.g. a deployment document).
fn xap_pkg_publishers_into(n cx.Node, mut into map[string]string) {
	if n.is_element() && n.element().name != 'map' {
		for it in xap_gc_flatten(n) {
			if !it.is_element() {
				continue
			}
			e := it.element()
			if e.name == 'publishers' {
				for p in xap_gc_children(e, 'publisher') {
					name := el_attr_str(p, 'name')
					did := el_attr_str(p, 'did')
					if did != '' {
						into[if name == '' { '*' } else { name }] = did
					}
				}
			} else if e.name == 'publisher' {
				name := el_attr_str(e, 'name')
				did := el_attr_str(e, 'did')
				if did != '' {
					into[if name == '' { '*' } else { name }] = did
				}
			}
		}
		return
	}
	if n.is_map_node() || n.is_element() {
		for k in xap_pkg_map_keys(n) {
			if v := map_get_node(n, k) {
				did := xd_str_of(v)
				if did != '' {
					into[k] = did
				}
			}
		}
	}
}

// xap_pkg_map_keys: the keys of a `{…}` map value or a `[map …]` literal.
fn xap_pkg_map_keys(n cx.Node) []string {
	mut out := []string{}
	if n.is_map_node() {
		for e in n.map_entries() {
			out << cx.scalar_value_str_public(e.key_value)
		}
		return out
	}
	if n.is_element() && n.element().name == 'map' {
		for it in n.element().items {
			if it.is_element() {
				out << it.element().name
			}
		}
	}
	return out
}

// xap_pkg_anchor_of_opts: the anchor a by-name verify / install gets from its
// OPTS.publishers (and, for install, the deployment's [publishers] block).
fn xap_pkg_anchor_of_opts(opts cx.Node, by_hash bool) XapPkgAnchor {
	mut pubs := map[string]string{}
	if pn := map_get_node(opts, 'publishers') {
		xap_pkg_publishers_into(pn, mut pubs)
	}
	return XapPkgAnchor{
		by_hash:    by_hash
		publishers: pubs
		source:     'OPTS.publishers'
	}
}

// xap_pkg_ref_is_hash: a reference with no `@` is a manifest hash.
fn xap_pkg_ref_is_hash(ref string) bool {
	return !ref.contains('@')
}

// xap_pkg_check_anchor: the publisher stage (DESIGN-33 §2).
fn xap_pkg_check_anchor(m cx.Element, did string, anchor XapPkgAnchor) ?cx.Node {
	if anchor.by_hash {
		return none
	}
	name := el_attr_str(m, 'name')
	want := anchor.publishers[name] or { anchor.publishers['*'] or { '' } }
	if want == '' {
		return xap_gc_err(xap_err_pkg_pin_mismatch, 'E_XAP_PKG_PUBLISHER_UNANCHORED: no accepted publisher for "${name}" — name it by manifest hash, or say whose key is accepted (OPTS.publishers {${name}: <did>}, a [publishers [publisher name=${name} did=…]] block, or CX_PKG_PUBLISHERS); the manifest names "${did}", and a manifest does not vouch for itself',
			[mk_attr('name', name), mk_attr('publisher', did)], [])
	}
	if want != did {
		return xap_gc_err(xap_err_pkg_pin_mismatch, 'E_XAP_PKG_PUBLISHER_MISMATCH: "${name}" is signed by "${did}"; the accepted publisher (${anchor.source}) is "${want}"',
			[mk_attr('name', name), mk_attr('publisher', did), mk_attr('accepted', want)], [])
	}
	return none
}

// xap_pkg_check_signature: the signature stage (DESIGN-33 §1) — the
// signature covers the whole manifest, its key= names a key of the publisher
// DID, and it verifies against that DID. A signature in the pre-#33 form
// (no covers=manifest: it covered only the content hash) is refused, with no
// fallback — a fallback is the hole.
fn xap_pkg_check_signature(m cx.Element) ?cx.Node {
	pub_el := xap_gc_child(m, 'publisher') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest has no [publisher]')
	}
	did := el_attr_str(pub_el, 'did')
	sig_el := xap_gc_child(m, 'signature') or {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: manifest is unsigned',
			[mk_attr('publisher', did)], [])
	}
	// I1 stream 19 (L36/#702): pkg-verify is a REGISTRY LOOKUP, not a
	// hardcoded equality — unknown/reserved suites fail closed.
	cx.cx_suite_verify_gate(el_attr_str(sig_el, 'alg')) or {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: ${err.msg()}', [], [])
	}
	if el_attr_str(sig_el, 'covers') != 'manifest' {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: the signature is in the old form (it covers only the content hash, not the manifest) — re-sign the manifest with pkg-sign and publish it again',
			[mk_attr('publisher', did)], [])
	}
	key := el_attr_str(sig_el, 'key')
	if !xap_pkg_key_of_did(key, did) {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: the signature names key "${key}", which is not a key of publisher DID "${did}"',
			[mk_attr('publisher', did), mk_attr('key', key)], [])
	}
	sig_bytes := bytes_stdlib_builtin('bytes-from-hex', [xap_str(el_attr_str(sig_el,
		'value'))]) or {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: signature value is not hex',
			[], [])
	}
	if xd_is_err(sig_bytes) {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: signature value is not hex',
			[], [])
	}
	msg := xap_pkg_sig_message(m) or {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: manifest hash failed: ${err.msg()}',
			[], [])
	}
	ok := did_stdlib_builtin('did-verify-control', [xap_str(did), xap_str(msg), sig_bytes]) or {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: publisher DID "${did}" is not verifiable',
			[mk_attr('publisher', did)], [])
	}
	if xd_str_of(ok) != 'true' {
		return xap_gc_err(xap_err_pkg_sig_invalid, 'E_XAP_PKG_SIG_INVALID: signature does not verify against publisher DID "${did}" over this manifest',
			[mk_attr('publisher', did)], [])
	}
	return none
}

// xap_pkg_verify_manifest runs stages 1-3 for an already-fetched manifest.
fn xap_pkg_verify_manifest(store_node cx.Node, m cx.Element, opts cx.Node, anchor XapPkgAnchor) ?cx.Node {
	// (1) the pinned content loads and re-hashes to hash= — content addressing
	// is the store's own; a present-but-divergent object is CXER4881.
	tier1 := el_attr_str(m, 'hash')
	if tier1 == '' {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest is unsealed (no hash=)')
	}
	tdoc := xd_store('store-get-doc', [store_node, xap_str(tier1)])
	if xd_is_err(tdoc) {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content ${tier1} absent from the store',
			[mk_attr('hash', tier1)], [])
	}
	rehash := store.store_doc_hash(tdoc) or {
		return mk_err(xap_err_pkg_hash_mismatch, 'E_XAP_PKG_HASH_MISMATCH: content re-hash failed: ${err.msg()}')
	}
	if rehash != tier1 {
		return xap_gc_err(xap_err_pkg_hash_mismatch, 'E_XAP_PKG_HASH_MISMATCH: content re-hashes to ${rehash}, manifest pins ${tier1}',
			[mk_attr('expected', tier1), mk_attr('actual', rehash)], [])
	}
	// (2) the signature covers the manifest and verifies against the
	// publisher DID (DESIGN-33 §1) …
	if serr := xap_pkg_check_signature(m) {
		return serr
	}
	pub_el := xap_gc_child(m, 'publisher') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest has no [publisher]')
	}
	did := el_attr_str(pub_el, 'did')
	// (2.5) … and that publisher is one the caller accepts (DESIGN-33 §2).
	if aerr := xap_pkg_check_anchor(m, did, anchor) {
		return aerr
	}
	// (3) every supplied attestation VC verifies.
	if atts := map_get_node(opts, 'attestations') {
		now := if n := map_get_node(opts, 'now') {
			n
		} else {
			time_stdlib_builtin('time-now', []) or {
				return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: no clock for VC verification (pass opts.now)')
			}
		}
		for vcn in xap_gc_flatten(atts) {
			vres := vc_stdlib_builtin('vc-verify', [vcn, now, cx.mk_empty_map()]) or {
				return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: attestation is not a verifiable VC',
					[], [])
			}
			if xd_is_err(vres) {
				return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: attestation verification errored',
					[], [])
			}
			status := if ve := xd_elem_of(vres, 'vc-verification') {
				el_attr_str(ve, 'status')
			} else {
				''
			}
			if status != 'valid' && status != 'ok' {
				return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: attestation status "${status}"',
					[mk_attr('status', status)], [])
			}
		}
	}
	// (3.5) entitlement (§5, P2): a supplied license VC must verify AND cover
	// this package@version (grace-aware, seat-chain-aware); the consuming
	// XAP's policy may REQUIRE one (opts.require-entitlement) — price is a
	// market property, so the same artifact installs gratis where no policy
	// demands a VC (§5.1).
	mut has_ent := false
	if entn := map_get_node(opts, 'entitlement') {
		has_ent = true
		lv := xap_license_verify([entn, xap_str(el_attr_str(m, 'name')),
			xap_str(el_attr_str(m, 'version')), opts]) or {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: entitlement verification errored')
		}
		if xd_is_err(lv) {
			return lv
		}
	}
	if !has_ent && xap_map_get_str(opts, 'require-entitlement') == 'true' {
		return xap_gc_err(xap_err_pkg_vc_invalid, 'E_XAP_PKG_VC_INVALID: this install policy requires an entitlement VC and none was supplied',
			[mk_attr('name', el_attr_str(m, 'name'))], [])
	}
	return mk_elem('package-verification', [mk_attr('status', 'ok'),
		mk_attr('name', el_attr_str(m, 'name')), mk_attr('version', el_attr_str(m, 'version')),
		mk_attr('kind', xap_pkg_kind_of(m)), mk_attr('hash', tier1), mk_attr('publisher', did)],
		[])
}

fn xap_pkg_verify(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-verify expects (store, ref, opts?)')
	}
	fetched := xap_pkg_fetch(args[..2]) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: fetch failed')
	}
	if xd_is_err(fetched) {
		return fetched
	}
	m := fetched.element()
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	ref := xap_arg_name(args[1])
	by_hash := xap_pkg_ref_is_hash(ref)
	if by_hash {
		if herr := xap_pkg_check_pinned_hash(m, ref) {
			return herr
		}
	}
	mut walk := XapPkgWalk{}
	return xap_pkg_verified_manifest(args[0], m, opts, xap_pkg_anchor_of_opts(opts, by_hash), mut
		walk)
}

// xap_pkg_check_pinned_hash: a manifest fetched BY HASH re-hashes to that
// hash — the pin is the publisher anchor, so a store answering a pin with
// another document must not pass (an honest content-addressed store cannot).
fn xap_pkg_check_pinned_hash(m cx.Element, pin string) ?cx.Node {
	got := store.store_doc_hash(cx.mk_element(m)) or {
		return mk_err(xap_err_pkg_hash_mismatch, 'E_XAP_PKG_HASH_MISMATCH: manifest re-hash failed: ${err.msg()}')
	}
	if got != pin {
		return xap_gc_err(xap_err_pkg_hash_mismatch, 'E_XAP_PKG_HASH_MISMATCH: the manifest served for pin ${pin} re-hashes to ${got}',
			[mk_attr('expected', pin), mk_attr('actual', got)], [])
	}
	return none
}

// ── code-plane loading (§6.2): pkg: module references ───────────────────────
//
// xap_pkg_module_source resolves a `pkg:<name>@<version>[#<manifest-hash>]`
// [?lib] reference to verified module source text (the module loader's
// .pkg_url arm). The registry is bound by CX_REGISTRY (a store URL — the
// same binding the publish tooling uses); the store opens READ-ONLY (the
// `read` capability, like every file-path [?lib]). The bare form resolves
// name@version through the registry's alias table; the pinned #hash form
// fetches the manifest BY HASH — the alias table is never consulted, so a
// re-pointed or hostile registry cannot substitute code — and requires the
// manifest's name/version to match the reference (CXER4888). The full §3
// verify chain runs on EVERY load; the source is the tree's <name>.cx code
// entry (§1 layout). Errors carry the distribution-spec codes in-message so
// the loader's failure names the exact refusal lane.
fn xap_pkg_module_source(ref string) !string {
	spec := ref.all_after('pkg:')
	frag := if spec.contains('#') { spec.all_after_last('#') } else { '' }
	nv := if frag != '' { spec.all_before_last('#') } else { spec }
	if !nv.contains('@') || nv.all_before('@') == '' || nv.all_after('@') == '' {
		return error('MODULE_PKG_REF_MALFORMED: `${ref}` (want pkg:<name>@<version>[#<manifest-hash>]) (cx-err:CXER4880)')
	}
	name := nv.all_before('@')
	version := nv.all_after('@')
	reg_url := os.getenv('CX_REGISTRY')
	if reg_url == '' {
		return error('MODULE_PKG_REGISTRY_UNBOUND: CX_REGISTRY is unset — no registry bound for `${ref}` (cx-err:CXER4889)')
	}
	ro := mk_elem('opts', [mk_attr('read-only', 'true')], [])
	sh := xd_store('store-open-opts', [xap_str(reg_url), ro])
	if xd_is_err(sh) {
		return error('MODULE_PKG_REGISTRY_OPEN_FAILED: ${xd_err_message(sh)} (registry=${reg_url})')
	}
	mut m := cx.Element{}
	if frag != '' {
		mdoc := xd_store('store-get-doc', [sh, xap_str(frag)])
		me := xd_elem_of(mdoc, 'package') or {
			return error('MODULE_PKG_PIN_NOT_FOUND: no package manifest at pinned hash ${frag} for `${ref}` (cx-err:CXER4886)')
		}
		if el_attr_str(me, 'name') != name || el_attr_str(me, 'version') != version {
			return error('MODULE_PKG_PIN_MISMATCH: pinned manifest is ${el_attr_str(me, 'name')}@${el_attr_str(me, 'version')}, reference says ${name}@${version} (cx-err:CXER4888)')
		}
		if herr := xap_pkg_check_pinned_hash(me, frag) {
			return error('MODULE_PKG_VERIFY_FAILED: ${xd_err_message(herr)} (cx-err:CXER4881)')
		}
		m = me
	} else {
		fetched := xap_pkg_fetch([sh, xap_str(nv)]) or {
			return error('MODULE_PKG_NOT_FOUND: fetch of `${nv}` failed (cx-err:CXER4886)')
		}
		if xd_is_err(fetched) {
			return error('MODULE_PKG_NOT_FOUND: ${xd_err_message(fetched)} (cx-err:CXER4886)')
		}
		m = *fetched.element()
	}
	// whose key is accepted (DESIGN-33 §2): a `#hash` pin is its own anchor;
	// a bare name needs the CX_PKG_PUBLISHERS file.
	anchor := if frag != '' {
		XapPkgAnchor{
			by_hash: true
		}
	} else {
		xap_pkg_anchor_of_env() or { return error('${err.msg()} (cx-err:CXER4888)') }
	}
	empty_opts := cx.mk_empty_map()
	mut walk := XapPkgWalk{}
	verified := xap_pkg_verified_manifest(sh, m, empty_opts, anchor, mut walk) or {
		return error('MODULE_PKG_VERIFY_FAILED: verify chain errored for `${ref}`')
	}
	if xd_is_err(verified) {
		return error('MODULE_PKG_VERIFY_FAILED: ${xd_err_message(verified)} (${xd_err_code(verified)})')
	}
	tree := xap_pkg_tree_of(sh, m) or {
		return error('MODULE_PKG_TREE_ABSENT: pinned content tree absent for `${ref}` (cx-err:CXER4886)')
	}
	src := xap_pkg_entry_exact_text(tree, '${name}.cx')
	if src == '' {
		return error('MODULE_PKG_NO_CODE_ENTRY: package `${nv}` has no ${name}.cx code entry (cx-err:CXER4880)')
	}
	return xap_pkg_module_projection(tree, name, src)
}

// xap_pkg_anchor_of_env: the accepted publishers of a bare `pkg:name@ver`
// load — the file CX_PKG_PUBLISHERS names (a path or a file:// URL), holding a
// `[publishers [publisher name=<name> did=<did>] …]` document (name='*' or no
// name: every package). Unset, the anchor is empty and a bare load refuses
// CXER4888 naming the binding (DESIGN-33 §2). An unreadable or unparsable
// file is an error, never an empty list.
fn xap_pkg_anchor_of_env() !XapPkgAnchor {
	raw := os.getenv('CX_PKG_PUBLISHERS')
	if raw == '' {
		return XapPkgAnchor{
			source: 'CX_PKG_PUBLISHERS (unset)'
		}
	}
	path := if raw.starts_with('file://') { raw.all_after('file://') } else { raw }
	text := os.read_file(path) or {
		return error('MODULE_PKG_PUBLISHERS_UNREADABLE: CX_PKG_PUBLISHERS names ${path}: ${err.msg()}')
	}
	doc := cx.parse(text) or {
		return error('MODULE_PKG_PUBLISHERS_MALFORMED: CX_PKG_PUBLISHERS file ${path} does not parse: ${err.msg()}')
	}
	mut pubs := map[string]string{}
	for e in doc.elements {
		xap_pkg_publishers_into(e, mut pubs)
	}
	return XapPkgAnchor{
		publishers: pubs
		source:     'CX_PKG_PUBLISHERS ${path}'
	}
}

// xap_pkg_module_projection: the module source a `pkg:` reference loads as,
// given the package's verified tree, its manifest name and its code entry's
// text. RULED: CK-3 — a FEATURE package loaded as a module projects one
// command def per grammar verb, the same projection the deployment host
// loads (xap_ck3_projection.v). A library package has no feature spec
// layer and loads its code entry unchanged. The verbs are qualified by the
// FEATURE the package carries, never by the package's name (RULED:
// FDISP-1): a package's name stays free of its feature's, and the projected
// def hands `apply` the verb its feature's own `apply` dispatches on — the
// same name the host's load projects under.
fn xap_pkg_module_projection(tree cx.Element, name string, src string) !string {
	if fdoc := xap_pkg_feature_doc(tree) {
		fname := el_attr_str(fdoc, 'name')
		return xap_ck3_project(fdoc, if fname != '' { fname } else { name }, src) or {
			return error('MODULE_PKG_PROJECTION_REFUSED: ${err.msg()} (cx-err:CXER4880)')
		}
	}
	return src
}

// xap_pkg_entry_exact_text: the text of the entry at exactly `path` ('' when absent).
fn xap_pkg_entry_exact_text(tree cx.Element, path string) string {
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry' && el_attr_str(it.element(), 'path') == path {
			return xd_text_content(it.element())
		}
	}
	return ''
}

// xd_err_message: the message= of an err value ('' when not an err).
fn xd_err_message(n cx.Node) string {
	if n.is_element() {
		if n.element().name == 'err' {
			return el_attr_str(n.element(), 'message')
		}
	}
	return ''
}

// ── tree readers shared by the install gates ────────────────────────────────

// xap_pkg_tree_of loads the manifest's pinned content tree.
fn xap_pkg_tree_of(store_node cx.Node, m cx.Element) ?cx.Element {
	tdoc := xd_store('store-get-doc', [store_node, xap_str(el_attr_str(m, 'hash'))])
	return xd_elem_of(tdoc, 'package-tree')
}

// xap_pkg_entry_text returns the text content of the first tree entry whose
// path ends with `suffix` ('' when none).
fn xap_pkg_entry_text(tree cx.Element, suffix string) string {
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry' && el_attr_str(it.element(), 'path').ends_with(suffix) {
			return xd_text_content(it.element())
		}
	}
	return ''
}

// xap_pkg_has_entry: true iff the tree carries an entry at exactly `path`.
fn xap_pkg_has_entry(tree cx.Element, path string) bool {
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry' && el_attr_str(it.element(), 'path') == path {
			return true
		}
	}
	return false
}

// xap_pkg_feature_doc extracts and parses the packaged feature spec
// (<name>.feature.cxd) into its [feature …] grammar document.
fn xap_pkg_feature_doc(tree cx.Element) ?cx.Element {
	src := xap_pkg_entry_text(tree, '.feature.cxd')
	if src == '' {
		return none
	}
	doc := cx.parse(src) or { return none }
	for n in doc.elements {
		if n.is_element() && n.element().name == 'feature' {
			return *n.element()
		}
	}
	return none
}

// xap_pkg_feature_docs: EVERY packaged feature spec (each `*.feature.cxd`
// entry), in tree order. A package may carry several features, and its name
// stays free of theirs (RULED: FDISP-1, KIT4-2): the host builds its
// feature→package map from these, and the compose gate composes all of them.
fn xap_pkg_feature_docs(tree cx.Element) []cx.Element {
	mut out := []cx.Element{}
	for it in tree.items {
		if !it.is_element() || it.element().name != 'entry'
			|| !el_attr_str(it.element(), 'path').ends_with('.feature.cxd') {
			continue
		}
		doc := cx.parse(xd_text_content(it.element())) or { continue }
		for n in doc.elements {
			if n.is_element() && n.element().name == 'feature' {
				out << *n.element()
				break
			}
		}
	}
	return out
}

// ── per-kind install gates (§1.1) ────────────────────────────────────────────

// xap_pkg_gate_feature: THE compose gate — W1-W6 over enabled ∪ {candidate}
// via xap_compose_builtin (no second gate, §9 absence 6). `xap` is the
// deployment document; each enabled [feature] pin's tree contributes its
// packaged feature spec.
fn xap_pkg_gate_feature(xdoc cx.Element, store_node cx.Node, m cx.Element) ?cx.Node {
	tree := xap_pkg_tree_of(store_node, m) or {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content tree absent',
			[], [])
	}
	// every feature the candidate carries meets the gate, not its first alone
	// (RULED: FDISP-1, KIT4-2 — a package may carry several features).
	cands := xap_pkg_feature_docs(tree)
	if cands.len == 0 {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: a kind=feature package must carry its *.feature.cxd spec layer',
			[], [])
	}
	mut feats := []cx.Node{}
	if fl := xap_gc_child(xdoc, 'features') {
		for p in xap_gc_children(fl, 'feature') {
			ph := el_attr_str(p, 'hash')
			if ph == '' {
				continue
			}
			ptdoc := xd_store('store-get-doc', [store_node, xap_str(ph)])
			ptree := xd_elem_of(ptdoc, 'package-tree') or { continue }
			for pf in xap_pkg_feature_docs(ptree) {
				feats << cx.mk_element(pf)
			}
		}
	}
	for cand in cands {
		feats << cx.mk_element(cand)
	}
	// §4.14 (RULED: STREAM-1, cx-private#1199) — the deployment's installed
	// vocabularies meet the candidate here exactly as they meet it at boot.
	vopts := xap_pkg_xdoc_vocab_opts(xdoc, fn [store_node] (h string) ?cx.Element {
		return xd_elem_of(xd_store('store-get-doc', [store_node, xap_str(h)]), 'package-tree')
	}) or {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: ${err.msg()}',
			[mk_attr('stage', 'compose-gate')], [])
	}
	if vopts.len > 0 {
		feats << mk_elem('map', [], vopts)
	}
	composed := xap_compose_builtin(feats) or {
		return mk_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: compose gate errored')
	}
	if xd_is_err(composed) {
		ce := composed.element()
		// carry the gate's own [conflict …] values through (behavior, §6.1)
		mut conflicts := []cx.Node{}
		for it in ce.items {
			conflicts << it
		}
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: the W1-W6 compose gate rejected the candidate',
			[mk_attr('stage', 'compose-gate')], conflicts)
	}
	// §1.2 runtime contract — the SAME check seal and host boot run (RULED:
	// 1195-a); see xap_pkg_contract_check.
	if d := xap_pkg_contract_check(tree, m) {
		return d
	}
	return none // gate passed
}

// xap_pkg_contract_check: the §1.2 runtime contract over (tree, manifest) —
// a feature's code entry (<name>.cx, at exactly that path) and its [exports]
// listing imply each other, and every declared surface must exist in the
// packaged code. Spec-only features (no code entry, no exports) pass
// untouched.
//
// RULED: 1195-a (ledger/rulings_2026_09_07_contract_check_at_seal_and_boot_1195.md).
// This is a property of the PACKAGE, so it is asked at every point that
// ASSEMBLES or ENABLES one, from this one function:
//
//   pkg-seal      the first moment the tree and the manifest are both in hand
//   pkg-install   the per-kind gate (unchanged; a hand-assembled or older
//                 package still meets it — defense in depth, not redundancy)
//   host boot     beside the verify chain, BEFORE has_code is consulted
//
// #1195 measured what the missing seal/boot arms cost: a feature named
// `acme-party` whose module lives in `party.cx` SEALED, PUBLISHED and VERIFIED
// clean, and a host booted it, listed it under /features, served its verbs on
// /grammar — and then answered every read with the bare `[readout feature=…]`
// wrapper, because the host's `has_code` looked for `acme-party.cx`, found
// nothing, skipped the module load, and left `<f>:readout` unregistered. An
// empty readout is exactly what a feature with no rows returns, so nothing
// anywhere said which one it was, for the life of the deployment.
//
// The basename is load-bearing and stays so: three readers resolve the entry
// point by that exact path (pkg: module resolution §6.2, the install gate,
// the host), and a tree may legitimately carry more than one .cx entry.
fn xap_pkg_contract_check(tree cx.Element, m cx.Element) ?cx.Node {
	name := el_attr_str(m, 'name')
	has_code := xap_pkg_has_entry(tree, '${name}.cx')
	if ex := xap_gc_child(m, 'exports') {
		if !has_code {
			return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: the manifest declares [exports] but the tree has no ${name}.cx code entry (§1.2)',
				[mk_attr('stage', 'exports')], [])
		}
		if d := xap_pkg_exports_check(tree, ex) {
			return d
		}
	} else {
		if has_code {
			return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: the tree carries a code entry but the manifest declares no [exports] (§1.2)',
				[mk_attr('stage', 'exports')], [])
		}
	}
	if has_code {
		if d := xap_pkg_revision_check(m) {
			return d
		}
	}
	return none
}

// xap_pkg_revision_check — the §1.2 CONTRACT REVISION floor (#1272,
// RULED: 1272-a1, 1272-a2).
//
// The surface half of §1.2 (the basename, the exports listing) says the module
// is SHAPED right. It cannot say the module was written against the shape this
// host calls: #1210 HC-1 changed every entry point to take `$host` instead of a
// bare store handle, and a feature packaged before that installed clean and
// failed at its first read, inside the deployment, at runtime. The revision is
// the identifier that answers it, and this is where it is compared — the same
// function §1.2's other checks live in, so all three points that hold both the
// tree and the manifest (`pkg-seal`, the per-kind install gate, host boot) ask
// it once, and none of them can drift from the others.
//
// SCOPED TO A CODE-CARRYING PACKAGE, and that scoping is load-bearing rather
// than cautious: §1.2 is the FEATURE RUNTIME CONTRACT, and a package with no
// `<name>.cx` entry implements none of it. A blanket floor would refuse
// `packages/gtin` — `kind=library`, `[compatibility toolchain=0.12.0]`, its
// manifest baked into the committed immutable registry store that
// `xap-dist-025-git-registry-consume` installs from and pins by hash. That
// fixture is a prior ruling about what a library install IS, and it outranks a
// widening #1272 never asked for; the alias is immutable (`CXER4887`), so it
// could not be "fixed" by editing the manifest either.
//
// ABSENCE IS NOT A PASS (ruled). A code-carrying feature whose manifest
// declares no `[compatibility]` block, or declares one without
// `contract-revision=`, is refused exactly like one declaring an old revision —
// otherwise every package sealed before this landed would sail through the very
// check written because it was invisible, which is how `[compatibility]` came
// to be specified-but-inert in the first place.
//
// The comparison is TWO-sided (RULED: 1272-a3). Below the host's revision
// refuses because the module calls entry points with the wrong shape; ABOVE it
// refuses because the host does not implement the surface the module was built
// against. Only exact agreement passes, and the refusal names the direction so
// an operator knows whether to re-seal the package or upgrade the host.
fn xap_pkg_revision_check(m cx.Element) ?cx.Node {
	name := el_attr_str(m, 'name')
	host := xap_contract_revision
	compat := xap_gc_child(m, 'compatibility') or {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: "${name}" carries a ${name}.cx code entry and its manifest declares no [compatibility] block — the §1.2 feature runtime contract revision is required for a code-carrying package, and absence is not a pass (this host implements contract-revision ${host}; seal the package with this toolchain to stamp it)',
			[mk_attr('stage', 'contract-revision'), mk_attr('host-revision', '${host}')],
			[])
	}
	declared := el_attr_str(compat, 'contract-revision')
	if declared == '' {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: "${name}" declares a [compatibility] block with no contract-revision= — the §1.2 feature runtime contract revision is required for a code-carrying package (this host implements contract-revision ${host})',
			[mk_attr('stage', 'contract-revision'), mk_attr('host-revision', '${host}')],
			[])
	}
	n := declared.int()
	if n < 1 || declared != '${n}' {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: "${name}" declares contract-revision="${declared}", which is not a positive integer (§1.2)',
			[mk_attr('stage', 'contract-revision'), mk_attr('host-revision', '${host}')],
			[])
	}
	if n != host {
		// RULED: 1272-a3 — BOTH directions refuse, and the message names which
		// one it is. A host cannot run a contract it does not implement, so a
		// package from a NEWER toolchain is refused exactly as an older one is:
		// accepting it would be the same silent lie this issue was filed to
		// end, with the arrow reversed. The two clauses differ only in what an
		// operator should do about it, which is the whole reason to name the
		// direction rather than print an inequality.
		detail := if n < host {
			'a module built against ${n} calls the entry points with the wrong shape and fails at its first read, not here — re-seal the package with this toolchain'
		} else {
			'the package needs contract ${n} and this host implements ${host}: it was built against a §1.2 surface this binary does not provide — upgrade the host, or seal the package against ${host}'
		}
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: "${name}" was validated against §1.2 contract-revision ${n} and this host implements ${host} — ${detail} (see the contract-revision history in the distribution spec §1.2 for what changed)',
			[mk_attr('stage', 'contract-revision'), mk_attr('package-revision', '${n}'),
				mk_attr('host-revision', '${host}'),
				mk_attr('direction', if n < host { 'below' } else { 'above' })], [])
	}
	return none
}

// xap_pkg_compatibility_stamp rewrites a draft's [compatibility] block to the
// values THIS toolchain validated against — computed, never honored from the
// draft. Same discipline as `hash=` and the grammar/exports projections: a
// hand-authored floor is a claim about a tree the author cannot verify, and the
// one moment the claim can be made truthfully is the seal that validates it.
fn xap_pkg_compatibility_stamp(draft cx.Element) cx.Element {
	stamped := mk_elem('compatibility', [
		mk_attr('contract-revision', '${xap_contract_revision}'),
		mk_attr('toolchain', xap_contract_toolchain),
	], [])
	mut items := []cx.Node{cap: draft.items.len + 1}
	mut replaced := false
	for it in draft.items {
		if it.is_element() && it.element().name == 'compatibility' {
			if !replaced {
				items << stamped
				replaced = true
			}
			continue
		}
		items << it
	}
	if !replaced {
		items << stamped
	}
	return cx.Element{
		name:  draft.name
		attrs: draft.attrs
		items: items
	}
}

// xap_pkg_gate_library: the module-surface check — every [exports] def is
// present among the tree's top-level [?def]s; a declared computation-identity
// identity= claim must match the code's (recomputed via the ONE pure
// relation, never a parallel hasher — A4).
fn xap_pkg_gate_library(store_node cx.Node, m cx.Element) ?cx.Node {
	tree := xap_pkg_tree_of(store_node, m) or {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content tree absent',
			[], [])
	}
	exports := xap_gc_child(m, 'exports') or {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: library manifest has no [exports]',
			[], [])
	}
	return xap_pkg_exports_check(tree, exports)
}

// xap_pkg_exports_check: the module-surface check shared by the library gate
// and the §1.2 feature runtime-contract gate — every [exports] def is present
// among the tree's top-level [?def]s (via the module loader's OWN pass-1
// declaration scanner, never a parallel one; full load_module is wrong here:
// it resolves [?lib] imports the gate neither needs nor can satisfy), and a
// declared computation-identity `identity=` CLAIM must match the code's —
// recomputed via the ONE pure relation (cx_code_tier2_hash, the same fn
// behind [$cx:computation-id]; A4, 2026-08-08 — the retired scratch-store
// put-def detour is gone). The claim is spelled `computes-as:<algo>:<hex>`
// (A1: a distinct token, never a parseable address).
fn xap_pkg_exports_check(tree cx.Element, exports cx.Element) ?cx.Node {
	mut def_src := map[string]string{}
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry' && el_attr_str(it.element(), 'path').ends_with('.cx') {
			src := xd_text_content(it.element())
			directives := module_loader_scan_directives(src) or { continue }
			for d in directives {
				if d.kind == .def {
					n := cx.parse_def(d.text) or { continue }
					def_src[n.name] = n.source or { d.text }
				}
			}
		}
	}
	for ex in xap_gc_children(exports, 'def') {
		dn := el_attr_str(ex, 'name')
		local := if dn.contains('/') { dn.all_after_last('/') } else { dn }
		if local !in def_src {
			return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: exported def "${dn}" is absent from the packaged code',
				[mk_attr('stage', 'exports'), mk_attr('def', dn)], [])
		}
		want := el_attr_str(ex, 'identity')
		if want != '' {
			hash := cx_code_tier2_hash(def_src[local]) or {
				return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: def "${dn}" computation identity cannot be derived: ${err.msg()}',
					[mk_attr('stage', 'exports'), mk_attr('def', dn)], [])
			}
			got := 'computes-as:${hash}'
			if got != want {
				return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: def "${dn}" computation identity ${got} does not match the declared ${want}',
					[mk_attr('stage', 'exports'), mk_attr('def', dn)], [])
			}
		}
	}
	return none
}

// xap_pkg_gate_client: the packaged client spec layer must be present and
// structurally a [client …] document.
fn xap_pkg_gate_client(store_node cx.Node, m cx.Element) ?cx.Node {
	tree := xap_pkg_tree_of(store_node, m) or {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: pinned content tree absent',
			[], [])
	}
	src := xap_pkg_entry_text(tree, 'client.cxd')
	if src == '' {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: a kind=client package must carry client.cxd',
			[mk_attr('stage', 'client-spec')], [])
	}
	doc := cx.parse(src) or {
		return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: client.cxd does not parse: ${err.msg()}',
			[mk_attr('stage', 'client-spec')], [])
	}
	for n in doc.elements {
		if n.is_element() && n.element().name == 'client' {
			return none
		}
	}
	return xap_gc_err(xap_err_pkg_gate_rejected, 'E_XAP_PKG_GATE_REJECTED: client.cxd carries no [client …] document',
		[mk_attr('stage', 'client-spec')], [])
}

// ── pkg-install: fetch → verify → gate → consent=grants → enable ─────────────

// ── the install-time journal-coverage gate (RULED: SEA-1, L151) ─────────────

// xd_err_code: the code= of an err value ('' when not an err).
fn xd_err_code(n cx.Node) string {
	if n.is_element() {
		if n.element().name == 'err' {
			return el_attr_str(n.element(), 'code')
		}
	}
	return ''
}

// xap_pkg_collect_declared tallies the distinct declared schema= addresses
// (journal.md §2.10) across one stream's entries into `declared`.
fn xap_pkg_collect_declared(journal cx.Node, stream string, mut declared map[string]int) ?cx.Node {
	mut args := [journal, store.jrn_int(1)]
	if stream != '' {
		args << store.jrn_str(stream)
	}
	entries := store.journal_stdlib_builtin('journal-since', args) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: opts.journal is not a readable journal handle')
	}
	if xd_is_err(entries) {
		return entries
	}
	for n in xap_gc_flatten(entries) {
		if n.is_element() && n.element().name == 'entry' {
			sch := store.jrn_entry_schema(n.element())
			if sch != '' {
				declared[sch]++
			}
		}
	}
	return none
}

// xap_pkg_coverage_gate — the L151 coverage pre-flight ("is every event kind
// in the journal covered by the current fold+upcasters?") productized at
// install (RULED: SEA-1): a pure query over (declared schema= addresses) ×
// (the package's lineage graph). Scope (SEA-1e): an address is IN SCOPE when
// it appears in the package's history — a published version's schema
// content-hash, a lineage-claim endpoint (every `NAME@*+lineage` document,
// plus OPTS.lineage claims), or a current address; each in-scope non-current
// address must admit the unique lineage path to a current address, else the
// install refuses CXER4891 naming every uncovered address and its entry
// count. Entries declaring no schema are out of scope.
fn xap_pkg_coverage_gate(store_node cx.Node, m cx.Element, journal cx.Node, opts cx.Node) ?cx.Node {
	name := el_attr_str(m, 'name')
	tree := xap_pkg_tree_of(store_node, m) or { return none } // no tree → nothing declared
	mut current := map[string]bool{}
	for _, text in xap_pkg_schema_entries(tree) {
		h := cx.schema_content_hash(text) or { continue }
		current['sha2-256:' + h.hex()] = true
	}
	mut in_scope := map[string]bool{}
	for a2, _ in current {
		in_scope[a2] = true
	}
	mut claims := []cx.Node{}
	mut seen_edge := map[string]bool{}
	aliases := xd_store('store-list-aliases', [store_node])
	for a in xap_gc_flatten(aliases) {
		if a.is_element() && a.element().name == 'alias' {
			an := el_attr_str(a.element(), 'name')
			if !an.starts_with('${name}@') {
				continue
			}
			h := el_attr_str(a.element(), 'hash')
			if an.ends_with('+lineage') {
				ldoc := xd_store('store-get-doc', [store_node, xap_str(h)])
				if le := xd_find_elem(ldoc, 'lineage') {
					for c in le.items {
						if c.is_element() && c.element().name == 'schema-lineage' {
							f := xap_pkg_claim_endpoint(c.element(), 'from')
							t := xap_pkg_claim_endpoint(c.element(), 'to')
							key := '${f} -> ${t}'
							if key in seen_edge {
								continue
							}
							seen_edge[key] = true
							in_scope[f] = true
							in_scope[t] = true
							claims << c
						}
					}
				}
				continue
			}
			if an.contains('+') {
				continue
			}
			// a released version: its schema addresses are package history.
			vmdoc := xd_store('store-get-doc', [store_node, xap_str(h)])
			vm := xd_elem_of(vmdoc, 'package') or { continue }
			vtree := xap_pkg_tree_of(store_node, vm) or { continue }
			for _, text in xap_pkg_schema_entries(vtree) {
				vh := cx.schema_content_hash(text) or { continue }
				in_scope['sha2-256:' + vh.hex()] = true
			}
		}
	}
	if extra := map_get_node(opts, 'lineage') {
		for n in xap_gc_flatten(extra) {
			if n.is_element() && n.element().name == 'schema-lineage' {
				f := xap_pkg_claim_endpoint(n.element(), 'from')
				t := xap_pkg_claim_endpoint(n.element(), 'to')
				key := '${f} -> ${t}'
				if key in seen_edge {
					continue
				}
				seen_edge[key] = true
				in_scope[f] = true
				in_scope[t] = true
				claims << n
			}
		}
	}
	// declared addresses: the default chain + every named stream.
	mut declared := map[string]int{}
	if derr := xap_pkg_collect_declared(journal, '', mut declared) {
		return derr
	}
	streams := store.journal_stdlib_builtin('journal-streams', [journal]) or { store.jrn_empty() }
	if !xd_is_err(streams) {
		for sn in xap_gc_flatten(streams) {
			if sn.is_element() && sn.element().name == 'stream' {
				sname := el_attr_str(sn.element(), 'name')
				if sname != '' {
					if derr := xap_pkg_collect_declared(journal, sname, mut declared) {
						return derr
					}
				}
			}
		}
	}
	mut addrs := []string{}
	for a3, _ in declared {
		addrs << a3
	}
	addrs.sort()
	mut curs := []string{}
	for c4, _ in current {
		curs << c4
	}
	curs.sort()
	mut uncovered := []cx.Node{}
	for a4 in addrs {
		if a4 in current {
			continue
		}
		if a4 !in in_scope {
			continue // another feature's vocabulary — out of this gate's scope
		}
		mut covered := false
		for cur in curs {
			r := store.jrn_lineage_path([store.jrn_seq(claims), store.jrn_str(a4), store.jrn_str(cur)]) or { continue }
			ecode := xd_err_code(r)
			if ecode == '' {
				covered = true
				break
			}
			if ecode != 'cx-err:CXER4644' {
				// ambiguous graph / malformed claims: fail-closed, loudly.
				return r
			}
		}
		if !covered {
			uncovered << mk_elem('uncovered', [mk_attr('address', a4),
				mk_attr('entries', declared[a4].str())], [])
		}
	}
	if uncovered.len > 0 {
		return xap_gc_err(xap_err_pkg_coverage_gap, 'E_XAP_PKG_COVERAGE_GAP: the journal holds event kinds the current fold+upcasters do not cover — each [uncovered] names a declared schema address with no lineage path to a current schema; publish the missing lineage (cx schema compat derives it for derivable changes) or supply opts.lineage (RULED: SEA-1)',
			[mk_attr('package', name)], uncovered)
	}
	return none
}

fn xap_pkg_install(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-install expects (xap, store, ref, opts?)')
	}
	// accept the [xap …] doc directly, a previous [installed …] report
	// (chaining: the report carries the updated doc), or a wrapper around
	// either (variadic/sequence packing).
	mut xdoc := cx.Element{}
	mut got_xap := false
	for n in xap_gc_flatten(args[0]) {
		if n.is_element() {
			if n.element().name == 'xap' {
				xdoc = *n.element()
				got_xap = true
				break
			}
			if n.element().name == 'installed' {
				for it in n.element().items {
					if it.is_element() && it.element().name == 'xap' {
						xdoc = *it.element()
						got_xap = true
						break
					}
				}
				if got_xap {
					break
				}
			}
		}
	}
	if !got_xap {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-install expects the [xap …] deployment document (or a previous [installed …] report) first')
	}
	store_node := args[1]
	opts := if args.len > 3 { args[3] } else { cx.mk_empty_map() }
	fetched := xap_pkg_fetch([store_node, args[2]]) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: fetch failed')
	}
	if xd_is_err(fetched) {
		return fetched
	}
	m := fetched.element()
	iref := xap_arg_name(args[2])
	iby_hash := xap_pkg_ref_is_hash(iref)
	if iby_hash {
		if herr := xap_pkg_check_pinned_hash(m, iref) {
			return herr
		}
	}
	// whose key is accepted (DESIGN-33 §2): OPTS.publishers, then the
	// deployment document's own [publishers] block (OPTS wins on a name both
	// carry — the caller is the more specific statement).
	mut ianchor := xap_pkg_anchor_of_opts(opts, iby_hash)
	if xpubs := xap_gc_child(xdoc, 'publishers') {
		mut from_doc := map[string]string{}
		xap_pkg_publishers_into(cx.mk_element(xpubs), mut from_doc)
		for k, v in from_doc {
			if k !in ianchor.publishers {
				ianchor.publishers[k] = v
			}
		}
		has_opt := if _ := map_get_node(opts, 'publishers') { true } else { false }
		if !has_opt && from_doc.len > 0 {
			ianchor.source = 'the deployment\'s [publishers] block'
		}
	}
	mut iwalk := XapPkgWalk{}
	ver := xap_pkg_verified_manifest(store_node, m, opts, ianchor, mut iwalk) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: verification errored')
	}
	if xd_is_err(ver) {
		return ver
	}
	kind := xap_pkg_kind_of(m)
	// per-kind gate — a library never meets the compose gate; a feature never
	// skips it (§1.1).
	gate_err := match kind {
		'feature' { xap_pkg_gate_feature(xdoc, store_node, m) }
		'library' { xap_pkg_gate_library(store_node, m) }
		'vocabulary' { xap_pkg_gate_vocabulary(store_node, m) }
		else { xap_pkg_gate_client(store_node, m) }
	}
	if ge := gate_err {
		return ge
	}
	// journal-coverage gate (RULED: SEA-1, L151): when the installing
	// deployment supplies its journal (opts.journal), every declared schema=
	// address in scope of this package's lineage graph must be current or
	// admit the unique lineage path to a current address — else CXER4891.
	// Without a journal there is no history to check (the gate is vacuous).
	if jn := map_get_node(opts, 'journal') {
		if cerr := xap_pkg_coverage_gate(store_node, m, jn, opts) {
			return cerr
		}
	}
	// consent = grants (§6.6): issue EXACTLY the needs set into the runtime's
	// authority store; enabling IS granting. Libraries have no needs and
	// receive nothing (N-DIST-2).
	mut granted := []cx.Node{}
	if kind == 'feature' {
		if needs := xap_gc_child(m, 'needs') {
			mut caps := []string{}
			for r in xap_gc_children(needs, 'reads') {
				caps << el_attr_str(r, 'noun')
			}
			for s in xap_gc_children(needs, 'subscribes') {
				caps << el_attr_str(s, 'channel')
			}
			for g in xap_gc_children(needs, 'gateways') {
				caps << el_attr_str(g, 'kind')
			}
			caps = caps.filter(it != '')
			if caps.len > 0 {
				if rtn := map_get_node(opts, 'runtime') {
					mut rt := xap_runtime_of(rtn) or {
						return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle in opts.runtime')
					}
					grantee := if g := map_get_node(opts, 'grantee') {
						xap_arg_name(g)
					} else {
						''
					}
					if grantee == '' {
						return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: consent requires opts.grantee alongside opts.runtime')
					}
					id := 'd-needs-${el_attr_str(m, 'name')}@${el_attr_str(m, 'version')}'
					deleg := mk_elem('delegation', [mk_attr('id', id), mk_attr('from', 'principal:'),
						mk_attr('to', grantee)], [])
					real := &AuthzDelegation{
						id:           id
						tenant:       rt.tenant
						from_kind:    'principal'
						from_id:      'principal:'
						to_kind:      xap_actor_kind(grantee)
						to_id:        grantee
						capabilities: caps
						over:         ''
						attenuates:   ''
						revocable:    true
						assurance:    't0'
						value:        deleg
					}
					// #997 — same act, same publication helper as [$xap:dial]:
					// enabling a feature on a RUNNING runtime is a live authority
					// write, and the pump/reactor threads deciding against that
					// basis must see the grant and its display element together.
					xap_dial_publish(mut rt, real, deleg)
				}
				for c in caps {
					granted << mk_elem('grant', [mk_attr('capability', c)], [])
				}
			}
		}
	}
	// enable: pin into the deployment document the requires closure the
	// verified walk above resolved and verified (DESIGN-33 §3) — a closure
	// is never pinned from manifests nobody verified.
	closure := xap_pkg_closure_of(iwalk)
	mhash := store.store_doc_hash(cx.mk_element(m)) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: manifest re-hash failed')
	}
	section := match kind {
		'feature' { 'features' }
		'library' { 'libraries' }
		'vocabulary' { 'vocabularies' }
		else { 'clients' }
	}
	entry_name := match kind {
		'feature' { 'feature' }
		'library' { 'library' }
		'vocabulary' { 'vocabulary' }
		else { 'client' }
	}
	mut pin_items := []cx.Node{}
	if closure.is_element() {
		for it in closure.element().items {
			pin_items << it
		}
	}
	pin_attrs := [mk_attr('version', el_attr_str(m, 'version')),
		mk_attr('manifest', mhash), mk_attr('hash', el_attr_str(m, 'hash'))]
	pin_children := if pin_items.len > 0 {
		[mk_elem('requires', [], pin_items)]
	} else {
		[]cx.Node{}
	}
	mut pin_all_attrs := [mk_attr('name', el_attr_str(m, 'name'))]
	pin_all_attrs << pin_attrs
	pin := mk_elem(entry_name, pin_all_attrs, pin_children)
	// rebuild the xap doc with the pin MERGED into (or appended to / creating)
	// its section — one entry per name: an existing same-name row (a stage-0
	// path ref) is updated in place, its foreign attrs (package=, status=)
	// preserved and its prior pin attrs + [requires] closure replaced
	// (fixture xap-dist-045; a duplicated name would leave the deployment
	// doc ill-formed).
	pkg_name := el_attr_str(m, 'name')
	mut new_items := []cx.Node{}
	mut placed := false
	for it in xdoc.items {
		if it.is_element() && it.element().name == section {
			mut sec_items := []cx.Node{}
			mut merged := false
			for se in it.element().items {
				// §6 stage 1 (RULED: 1359-a) — the row this install pins is
				// the same-name `[feature]`/`[library]`/`[client]` row, OR,
				// for a feature package, a `[fulfilment package=<that name>]`
				// row of the SAME `[features]` block: "a fulfilment is
				// hash-pinned by install exactly as a `[feature package=]` row
				// is, or it is not pinned at all". `package=` and `features=`
				// are preserved exactly as `package=`/`status=` are on a
				// feature row — the stages are additive — and matching the
				// fulfilment row also stops a `[feature name=<the fulfilment>]`
				// row being appended beside it: the deployment selected the
				// package to STAND BEHIND a contract, it did not enable it as a
				// feature of its own.
				mut row_match := false
				if !merged && se.is_element() {
					if se.element().name == entry_name
						&& el_attr_str(se.element(), 'name') == pkg_name {
						row_match = true
					} else if entry_name == 'feature' && se.element().name == 'fulfilment'
						&& el_attr_str(se.element(), 'package') == pkg_name {
						row_match = true
					}
				}
				if row_match {
					mut kept_attrs := []cx.Attribute{}
					for a in se.element().attrs {
						if a.name !in ['version', 'manifest', 'hash'] {
							kept_attrs << a
						}
					}
					kept_attrs << pin_attrs
					mut kept_items := []cx.Node{}
					for ch in se.element().items {
						if ch.is_element() && ch.element().name == 'requires' {
							continue
						}
						kept_items << ch
					}
					kept_items << pin_children
					sec_items << cx.mk_element(cx.Element{
						name:  se.element().name
						attrs: kept_attrs
						items: kept_items
					})
					merged = true
				} else {
					sec_items << se
				}
			}
			if !merged {
				sec_items << pin
			}
			new_items << cx.mk_element(cx.Element{
				name:  it.element().name
				attrs: it.element().attrs
				items: sec_items
			})
			placed = true
		} else {
			new_items << it
		}
	}
	if !placed {
		new_items << mk_elem(section, [], [pin])
	}
	updated := cx.Element{
		name:  xdoc.name
		attrs: xdoc.attrs
		items: new_items
	}
	return mk_elem('installed', [mk_attr('name', el_attr_str(m, 'name')),
		mk_attr('version', el_attr_str(m, 'version')), mk_attr('kind', kind),
		mk_attr('hash', el_attr_str(m, 'hash')), mk_attr('manifest', mhash)], [
		mk_elem('granted', [], granted),
		cx.mk_element(updated),
	])
}

// ── pkg-requires-closure: the code plane, hash-resolved (§1.1/§7) ────────────

// xap_pkg_semver_key builds a sortable key from a semver-ish version string
// (numeric segments zero-padded; good enough for the P0 "latest in store").
fn xap_pkg_semver_key(v string) string {
	mut out := []string{}
	for seg in v.split('.') {
		mut digits := ''
		for ch in seg {
			if ch >= `0` && ch <= `9` {
				digits += ch.ascii_str()
			} else {
				break
			}
		}
		if digits == '' {
			digits = '0'
		}
		out << digits
	}
	mut padded := []string{}
	for d in out {
		mut p := d
		for p.len < 10 {
			p = '0' + p
		}
		padded << p
	}
	return padded.join('.')
}

// xap_pkg_resolve_version picks the published manifest for `library` in range
// `versions` (DESIGN-33 §4): the highest published version in range, in
// xap_version_cmp's order. ('', '') when none is in range; the caller has
// already refused a spelling outside §6.1's forms.
fn xap_pkg_resolve_version(store_node cx.Node, library string, versions string) (string, string) {
	aliases := xd_store('store-list-aliases', [store_node])
	mut best_v := ''
	mut best_h := ''
	for a in xap_gc_flatten(aliases) {
		if a.is_element() && a.element().name == 'alias' {
			an := el_attr_str(a.element(), 'name')
			if an.starts_with('${library}@') {
				v := an.all_after('@')
				if !xap_version_in_range(v, versions) {
					continue
				}
				if best_v == '' || xap_version_cmp(v, best_v) > 0 {
					best_v = v
					best_h = el_attr_str(a.element(), 'hash')
				}
			}
		}
	}
	return best_v, best_h
}

// ── §5.3 the bundle DOCUMENT: nesting, the closure, the derivation rule ─────
//
// A bundle is a CATALOG OBJECT — a named, versioned member set with its own
// listing and terms — and nothing about it exists at runtime. It is emphatic-
// ally not a composite feature: composites join grammars, bundles join price
// tags, and the two are kept apart here by the fact that no part of this walk
// touches the compose gate.
//
// `[$xap:bundle-members STORE BUNDLE-REF OPTS?]` computes the set a bundle
// DEFINES: its own `[members]` plus the closure of every bundle its
// `[includes]` names, duplicates collapsed on member identity (`package=`, or
// `name=` for an instance binding) and sorted by that identity, so one graph
// has ONE canonical value. The schema grades the DOCUMENT and this grades the
// GRAPH — a `.cxs` clause vocabulary is closed, and neither reachability nor a
// cycle is a local constraint.
//
// NO CODE IS ADDED TO ANY BAND. An `[include]` cycle is the cycle CXER4880
// already names (a document whose own closure does not terminate is
// structurally invalid — the `requires` cycle, one level up); an include or an
// uncatalogued member pin that does not resolve is the absent-from-the-store
// CXER4886. Each is one more condition under a meaning the band carries.

// xap_bundle_own_members — the members a bundle ENUMERATES, read from the
// `[members]` block bundle.cxs declares. One spelling for one thing.
fn xap_bundle_own_members(b cx.Element) []cx.Element {
	block := xap_gc_child(b, 'members') or { return [] }
	return xap_gc_children(block, 'member')
}

// xap_bundle_member_id — §5.3's member identity: the package name for a
// package pin, the instance's feature name for an instance binding.
fn xap_bundle_member_id(m cx.Element) string {
	p := el_attr_str(m, 'package')
	if p != '' {
		return p
	}
	return el_attr_str(m, 'name')
}

// xap_bundle_resolve — BUNDLE-REF is a bundle document's Tier-1 hash or a
// `name@version` alias. Aliases are consulted only to discover hashes, exactly
// as pkg-fetch does: trust never rests on one.
fn xap_bundle_resolve(store_node cx.Node, ref string) ?cx.Element {
	mut h := ref
	aliased := xd_str_of(xd_store('store-get-alias', [store_node, xap_str(ref)]))
	if aliased != '' {
		h = aliased
	}
	return xd_find_elem(xd_store('store-get-doc', [store_node, xap_str(h)]), 'bundle')
}

fn xap_bundle_members(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: bundle-members expects (store, bundle-ref, opts?)')
	}
	store_node := args[0]
	ref := xap_arg_name(args[1])
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	mut members := map[string]cx.Element{}
	mut on_path := map[string]bool{}
	e := xap_bundle_walk(store_node, ref, mut members, mut on_path)
	if ce := e {
		return ce
	}
	mut ids := members.keys()
	ids.sort()
	// OPTS.require-catalog — the market's own listing rule, asked for the way
	// pkg-install asks for OPTS.require-entitlement: members are DEPENDENCIES,
	// not line items, so every package pin resolves against the store's own
	// catalog. Composed from pkg-catalog; no second discovery path (§9).
	if xap_map_get_str(opts, 'require-catalog') == 'true' {
		mut listed := map[string]bool{}
		if cat := xap_pkg_catalog([store_node, cx.mk_empty_map()]) {
			if c := xd_find_elem(cat, 'catalog') {
				for p in xap_gc_children(c, 'package') {
					listed[el_attr_str(p, 'name')] = true
				}
			}
		}
		for id in ids {
			m := members[id] or { continue }
			pkg := el_attr_str(m, 'package')
			if pkg != '' && !listed[pkg] {
				return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: bundle member "${pkg}" names a package this store\'s catalog does not carry',
					[mk_attr('package', pkg)], [])
			}
		}
	}
	mut items := []cx.Node{}
	for id in ids {
		m := members[id] or { continue } // id comes from members.keys(); absence impossible
		items << cx.mk_element(m)
	}
	return mk_elem('members', [], items)
}

// xap_bundle_walk — depth-first over [includes], keyed on the RESOLVED bundle's
// own name@version so a hash reference and its alias are the same node of the
// graph. A bundle's own members win over an included bundle's on a duplicate
// identity: the including document is the more specific statement.
fn xap_bundle_walk(store_node cx.Node, ref string, mut members map[string]cx.Element, mut on_path map[string]bool) ?cx.Node {
	b := xap_bundle_resolve(store_node, ref) or {
		return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: bundle "${ref}" is absent from the store',
			[mk_attr('bundle', ref)], [])
	}
	key := '${el_attr_str(b, 'name')}@${el_attr_str(b, 'version')}'
	if on_path[key] {
		return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: include cycle through bundle "${key}"',
			[mk_attr('bundle', key)], [])
	}
	on_path[key] = true
	for m in xap_bundle_own_members(b) {
		id := xap_bundle_member_id(m)
		if id == '' || id in members {
			continue
		}
		members[id] = m
	}
	if incs := xap_gc_child(b, 'includes') {
		for inc in xap_gc_children(incs, 'include') {
			iname := el_attr_str(inc, 'bundle')
			iver := el_attr_str(inc, 'version')
			if iname == '' {
				continue
			}
			we := xap_bundle_walk(store_node, '${iname}@${iver}', mut members, mut on_path)
			if ce := we {
				on_path[key] = false
				return ce
			}
		}
	}
	on_path[key] = false
	return none
}

fn xap_pkg_requires_closure(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-requires-closure expects (store, manifest, opts?)')
	}
	m := xd_find_elem(args[1], 'package') or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: pkg-requires-closure expects a [package …] manifest')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	mut walk := XapPkgWalk{}
	walk.on_path[el_attr_str(m, 'name')] = true
	if e := xap_pkg_walk_requires(args[0], m, opts, mut walk) {
		return e
	}
	return xap_pkg_closure_of(walk)
}

// xap_pkg_closure_of: the [closure [pin …] …] of a finished walk, by name.
fn xap_pkg_closure_of(walk XapPkgWalk) cx.Node {
	mut keys := walk.pins.keys()
	keys.sort()
	mut items := []cx.Node{}
	for k in keys {
		items << walk.pins[k] or { continue } // k comes from pins.keys(); absence impossible
	}
	return mk_elem('closure', [], items)
}

// ── the ONE verified-manifest walk (cx-platform-xap#33 row 3, DESIGN-33 §3) ──
//
// Before #33 five callers each did part of "fetch a manifest and decide
// whether it is trusted": pkg-requires-closure pinned each required manifest
// read with store-get-doc (no re-hash, no signature, publisher= dropped), and
// pkg-verify, the pkg: loader and host boot never read `requires`. Now every
// one of them goes through xap_pkg_verified_manifest: the §3 stages on the
// manifest (xap_pkg_verify_manifest: content, signature over the manifest,
// accepted publisher, attestations / entitlement) and then every [require]
// resolved (the one range function, §4) and verified the same way,
// recursively. A required package that fails makes the requiring package fail
// with the dependency's own code, naming it; nothing is pinned or staged.
// Cycles stay CXER4880.

struct XapPkgWalk {
mut:
	pins    map[string]cx.Node
	on_path map[string]bool
}

// xap_pkg_verified_manifest: verify `m` under `anchor`, then walk its requires.
// Returns the root's [package-verification …] or the first refusal.
fn xap_pkg_verified_manifest(store_node cx.Node, m cx.Element, opts cx.Node, anchor XapPkgAnchor, mut walk XapPkgWalk) ?cx.Node {
	ver := xap_pkg_verify_manifest(store_node, m, opts, anchor) or {
		return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: verification errored')
	}
	if xd_is_err(ver) {
		return ver
	}
	walk.on_path[el_attr_str(m, 'name')] = true
	if e := xap_pkg_walk_requires(store_node, m, opts, mut walk) {
		return e
	}
	return ver
}

// xap_pkg_walk_requires: every [require] of `m`, resolved and verified.
// The anchor of a required package (DESIGN-33 §2): the row's publisher= —
// covered by the requiring manifest's signature — else the caller's
// OPTS.publishers entry for that exact name, else the requiring package's
// own publisher.
fn xap_pkg_walk_requires(store_node cx.Node, m cx.Element, opts cx.Node, mut walk XapPkgWalk) ?cx.Node {
	reqs := xap_gc_child(m, 'requires') or { return none }
	parent := el_attr_str(m, 'name')
	parent_did := if pe := xap_gc_child(m, 'publisher') { el_attr_str(pe, 'did') } else { '' }
	caller := xap_pkg_anchor_of_opts(opts, false)
	for r in xap_gc_children(reqs, 'require') {
		lib := el_attr_str(r, 'library')
		if lib == '' {
			continue
		}
		if walk.on_path[lib] {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: requires cycle through "${lib}"',
				[mk_attr('library', lib)], [])
		}
		if lib in walk.pins {
			continue
		}
		range_ := el_attr_str(r, 'versions')
		rerr := xap_version_range_error(range_)
		if rerr != '' {
			return xap_gc_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: "${parent}" requires "${lib}" with ${rerr} (§6.1: exact, M.x, M.N.x or *)',
				[mk_attr('library', lib), mk_attr('versions', range_)], [])
		}
		v, mh := xap_pkg_resolve_version(store_node, lib, range_)
		if mh == '' {
			shown := if range_ == '' { '*' } else { range_ }
			return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: no published version of required library "${lib}" in range ${shown}',
				[mk_attr('library', lib), mk_attr('versions', shown)], [])
		}
		dm_doc := xd_store('store-get-doc', [store_node, xap_str(mh)])
		dm := xd_elem_of(dm_doc, 'package') or {
			return xap_gc_err(xap_err_pkg_not_found, 'E_XAP_PKG_NOT_FOUND: manifest ${mh} for "${lib}" absent',
				[mk_attr('library', lib)], [])
		}
		if el_attr_str(dm, 'name') != lib || el_attr_str(dm, 'version') != v {
			return xap_gc_err(xap_err_pkg_pin_mismatch, 'E_XAP_PKG_PIN_MISMATCH: alias ${lib}@${v} names a manifest of ${el_attr_str(dm, 'name')}@${el_attr_str(dm, 'version')}',
				[mk_attr('library', lib)], [])
		}
		row_pub := el_attr_str(r, 'publisher')
		want := if row_pub != '' {
			row_pub
		} else if cp := caller.publishers[lib] {
			cp
		} else {
			parent_did
		}
		src := if row_pub != '' {
			'the [require] row of "${parent}"'
		} else if lib in caller.publishers {
			'OPTS.publishers'
		} else {
			'the publisher of "${parent}"'
		}
		mut danchor := XapPkgAnchor{
			source: src
		}
		if want != '' {
			danchor.publishers[lib] = want
		}
		dver := xap_pkg_verify_manifest(store_node, dm, cx.mk_empty_map(), danchor) or {
			return mk_err(xap_err_pkg_invalid, 'E_XAP_PKG_INVALID: verification of required "${lib}" errored')
		}
		if xd_is_err(dver) {
			return xap_pkg_dep_err(dver, lib, v, parent)
		}
		walk.pins[lib] = mk_elem('pin', [mk_attr('library', lib), mk_attr('version', v),
			mk_attr('manifest', mh), mk_attr('hash', el_attr_str(dm, 'hash'))], [])
		walk.on_path[lib] = true
		we := xap_pkg_walk_requires(store_node, dm, opts, mut walk)
		walk.on_path[lib] = false
		if ce := we {
			return ce
		}
	}
	return none
}

// xap_pkg_dep_err: a required package's refusal, carried by the requiring
// package with the dependency's own code and its name.
fn xap_pkg_dep_err(dver cx.Node, lib string, v string, parent string) cx.Node {
	dcode := xd_err_code(dver)
	return xap_gc_err(if dcode == '' { xap_err_pkg_invalid } else { dcode }, 'required package "${lib}@${v}" of "${parent}" refused: ${xd_err_message(dver)}',
		[mk_attr('library', lib), mk_attr('version', v)], [])
}

// ── the publish-time CONTRACT-lineage stage (RULED: AD-2, #1182) ────────────
//
// The schema stage above refuses a `*.cxs` that reinterprets data. This is the
// same treatment for the `.feature.cxd` CONTRACT, and AD-2 exists because the
// asymmetry was one-directional and backwards: the schema — which a consumer
// does not compose against — was fail-closed, while the contract — which is
// what consumers DO compose against — could ship a rename, a removal or a
// moved key silently. The publisher is the one party who can still fix such a
// change, and was the one party learning nothing.
//
// Same shape as its sibling on purpose: same walk, same claim mechanism
// (`…lineage.cx` tree entries, here carrying `[contract-lineage]`), same
// per-change `[missing-rule]` payload, its own code.

// xap_pkg_feature_entries: path → text for every `*.feature.cxd` tree entry.
fn xap_pkg_feature_entries(tree cx.Element) map[string]string {
	mut out := map[string]string{}
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry' {
			p := el_attr_str(it.element(), 'path')
			if p.ends_with('.feature.cxd') {
				out[p] = xd_text_content(it.element())
			}
		}
	}
	return out
}

// xap_pkg_authored_contract_claims: the `[contract-lineage]` claims authored
// in a `…lineage.cx` tree entry — the SEA-1d mechanism, extended per AD-2.
fn xap_pkg_authored_contract_claims(tree cx.Element) []cx.Element {
	mut out := []cx.Element{}
	for it in tree.items {
		if it.is_element() && it.element().name == 'entry'
			&& el_attr_str(it.element(), 'path').ends_with('lineage.cx') {
			doc := cx.parse(xd_text_content(it.element())) or { continue }
			for n in doc.elements {
				if n.is_element() && n.element().name == 'contract-lineage' {
					out << n.element()
				}
			}
		}
	}
	return out
}

fn xap_pkg_publish_contract_stage(store_node cx.Node, name string, version string, m cx.Element) (cx.Node, bool, []cx.Node) {
	prev_v, prev_mhash := xap_pkg_prev_version(store_node, name, version)
	if prev_v == '' {
		return store.jrn_null(), false, []cx.Node{}
	}
	new_tree := xap_pkg_tree_of(store_node, m) or { return store.jrn_null(), false, []cx.Node{} }
	prev_mdoc := xd_store('store-get-doc', [store_node, xap_str(prev_mhash)])
	prev_m := xd_elem_of(prev_mdoc, 'package') or { return store.jrn_null(), false, []cx.Node{} }
	prev_tree := xap_pkg_tree_of(store_node, prev_m) or { return store.jrn_null(), false, []cx.Node{} }
	old_feats := xap_pkg_feature_entries(prev_tree)
	new_feats := xap_pkg_feature_entries(new_tree)
	authored := xap_pkg_authored_contract_claims(new_tree)
	mut paths := []string{}
	for p, _ in old_feats {
		if p in new_feats {
			paths << p
		}
	}
	paths.sort()
	mut claims := []cx.Node{}
	for p in paths {
		old_text := old_feats[p]
		new_text := new_feats[p]
		if old_text == new_text {
			continue
		}
		rep := cx.feature_compat(old_text, new_text, cx.FeatureCompatOpts{}) or {
			continue // not a loadable contract pair — nothing to classify
		}
		if rep.verdict in ['identical', 'additive'] {
			continue
		}
		if rep.verdict == 'narrowing' {
			// Publishes CLASSIFIED: the old promises still hold, but the
			// publisher is told what they narrowed rather than finding out
			// from a consumer that is now refused.
			mut items := []cx.Node{}
			for c in rep.changes {
				items << mk_elem('narrowed', [mk_attr('kind', c.kind),
					mk_attr('member', c.member), mk_attr('detail', c.detail)], [])
			}
			claims << mk_elem('contract-classified', [mk_attr('path', p),
				mk_attr('from', rep.from_addr), mk_attr('to', rep.to_addr)], items)
			continue
		}
		// refused — an authored claim covering exactly this pair admits it.
		mut covered := false
		for ac in authored {
			if xap_pkg_claim_endpoint(ac, 'from') == rep.from_addr
				&& xap_pkg_claim_endpoint(ac, 'to') == rep.to_addr {
				claims << cx.mk_element(ac)
				covered = true
				break
			}
		}
		if covered {
			continue
		}
		mut missing := []cx.Node{}
		for c in rep.changes {
			if c.prompt != '' {
				missing << mk_elem('missing-rule', [mk_attr('class', c.class),
					mk_attr('kind', c.kind), mk_attr('member', c.member),
					mk_attr('prompt', c.prompt)], [])
			}
		}
		return xap_gc_err(xap_err_pkg_contract_reinterprets, 'E_XAP_PKG_CONTRACT_REINTERPRETS: contract ${p} changed ${prev_v} -> ${version} in a way that reinterprets what consumers compose against — publish refused; each [missing-rule] names the rule that would admit it (author a [contract-lineage] claim in a `lineage.cx` tree entry — RULED: AD-2)',
			[mk_attr('path', p), mk_attr('from', rep.from_addr),
			mk_attr('to', rep.to_addr)], missing), true, []cx.Node{}
	}
	return store.jrn_null(), false, claims
}

// xap_pkg_merge_children concatenates the two lineage stages' claim lists so
// a `[published]` receipt carries both halves — the schema claims SEA-1
// derives and the contract classifications AD-2 records.
fn xap_pkg_merge_children(a []cx.Node, b []cx.Node) []cx.Node {
	mut out := []cx.Node{cap: a.len + b.len}
	for n in a {
		out << n
	}
	for n in b {
		out << n
	}
	return out
}
