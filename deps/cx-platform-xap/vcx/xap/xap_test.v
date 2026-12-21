// xap_test.v — the in-module tests of cx-platform-xap's V module (`module xap`).
//
// RS-24 (owner D28a, #1591): vcx/platform's one V package split by product,
// and a test that reaches a product's private internals moves with the
// product. The sections below are carried byte-for-byte from
// platform_misc_umbrella_test.v, which held them (the `// ── source:` stamp
// names each original file, as the umbrellas do).

module xap

import code { AuthzDelegation, AuthzStore, cap_thread_net_denies, caps_set_all, caps_set_empty, cx_code_tier2_hash, el_attr_str, eval_code, mk_attr, mk_elem, net_ssrf_check, render_canonical }
import cx
import cxnet
import os
import store
import time

// ── source: vcx/platform/xap_dist_exports_identity_test.v ──
// A4 (RULED 2026-08-08): the xap-dist [exports] `identity=` claim is
// recomputed via the ONE pure relation (cx_code_tier2_hash — the same fn
// behind [$cx:computation-id]), spelled `computes-as:<algo>:<hex>` (A1: a
// distinct token, never a parseable address). These pins are the live
// consumer for the check: a matching claim passes, a mismatched claim
// refuses naming the def, an alpha-variant of the SAME function still
// matches (the relation is computation identity, not byte identity).

fn xei_tree(def_source string) cx.Element {
	return cx.Element{
		name:  'tree'
		items: [
			cx.mk_element(cx.Element{
				name:  'entry'
				attrs: [cx.Attribute{
					name:  'path'
					value: cx.sv_of('lib.cx')
				}]
				items: [cx.mk_text_node(cx.TextNode{ value: def_source })]
			}),
		]
	}
}

fn xei_exports(name string, identity string) cx.Element {
	mut attrs := [cx.Attribute{
		name:  'name'
		value: cx.sv_of(name)
	}]
	if identity != '' {
		attrs << cx.Attribute{
			name:  'identity'
			value: cx.sv_of(identity)
		}
	}
	return cx.Element{
		name:  'exports'
		items: [
			cx.mk_element(cx.Element{
				name:  'def'
				attrs: attrs
			}),
		]
	}
}

fn test_exports_identity_claim_matches() {
	src := '[?def f (\$x) \$x]'
	hash := cx_code_tier2_hash(src) or { panic('hash: ${err}') }
	res := xap_pkg_exports_check(xei_tree(src), xei_exports('f', 'computes-as:${hash}'))
	if r := res {
		panic('matching claim must pass the gate, got: ${render_canonical(r)}')
	}
}

fn test_exports_identity_alpha_variant_matches() {
	// the claim is COMPUTATION identity: an alpha-variant of the packaged
	// def still satisfies a claim computed from the original spelling.
	hash := cx_code_tier2_hash('[?def f (\$x) \$x]') or { panic('hash: ${err}') }
	res := xap_pkg_exports_check(xei_tree('[?def f (\$y) \$y]'), xei_exports('f', 'computes-as:${hash}'))
	if r := res {
		panic('alpha-variant claim must pass the gate, got: ${render_canonical(r)}')
	}
}

fn test_exports_identity_mismatch_refuses() {
	res := xap_pkg_exports_check(xei_tree('[?def f (\$x) [+ \$x 1]]'), xei_exports('f',
		'computes-as:sha2-256:0000000000000000000000000000000000000000000000000000000000000000'))
	r := res or { panic('mismatched claim must REFUSE') }
	rendered := render_canonical(r)
	assert rendered.contains('computation identity'), 'refusal must name the claim class: ${rendered}'
	assert rendered.contains('computes-as:'), 'refusal must carry the recomputed claim spelling: ${rendered}'
}

// ── source: vcx/platform/xap_log_reduce_test.v ──
// xap_log_reduce_test.v — #606 (owner ruling b, 4b: log-cap absorbed into
// fold-side compaction): the run-level `log-reduce` opt compacts the
// in-process log through its declared pure reducer, and log READERS (the
// governance-fold surface, via xap_log_view) observe summary + the
// most-recent `window` events. Engine-level pin: the public surface drives
// ([$xap:run {log-reduce: …}] + emits), the runtime registry is inspected
// directly — no public read of the raw log exists by design.

fn test_log_reduce_compacts_and_composes_the_view() {
	prog := "[?lib 'cx-platform/xap' as=xap]\n" +
		'[\$xap:component lr {bind: "/lr" emits: ([do :tick [n :string]])\n' +
		'  view: [?fn (\$rs) [panel [list]]] working-panel: :none}]\n' +
		'[?let [= \$rt [\$xap:run {tenant: "lr"\n' +
		'    log-reduce: {window: 2, fn: [?fn (\$s \$r) [+ [?else \$s 0] 1]]}}]]\n' +
		'[?let [= \$a [\$xap:emit \$rt [do :tick [n "1"]] {actor: "u"}]]\n' +
		'[?let [= \$b [\$xap:emit \$rt [do :tick [n "2"]] {actor: "u"}]]\n' +
		'[?let [= \$c [\$xap:emit \$rt [do :tick [n "3"]] {actor: "u"}]]\n' +
		'[?let [= \$d [\$xap:emit \$rt [do :tick [n "4"]] {actor: "u"}]]\n' +
		'[?let [= \$e [\$xap:emit \$rt [do :tick [n "5"]] {actor: "u"}]]\n' +
		'  [\$count [\$xap:state \$rt "/lr"]]]]]]]]\n'
	out := eval_code('[empty]', prog, 'text') or { panic('eval failed: ${err}') }
	assert out.contains('5'), 'state fold regressed under log-reduce: ${out}'

	reg := xap_reg()
	mut found := false
	for _, rt in reg.runtimes {
		if rt.tenant == 'lr' {
			found = true
			// 5 committed events, window 2 → 3 folded into the summary,
			// the most-recent 2 kept as detail.
			assert rt.has_log_reduce, 'log-reduce not armed'
			assert rt.log.len == 2, 'log not compacted to the window: len ${rt.log.len}'
			assert rt.has_log_summary, 'no log summary after overflow'
			sv := rt.log_summary
			if sv.is_scalar_node() {
				assert cx.scalar_value_str_public(sv.scalar_node().value) == '3', 'summary count wrong'
			} else {
				assert false, 'summary is not the reducer scalar'
			}
			view := xap_log_view(rt)
			assert view.len == 3, 'log view must compose summary + window: len ${view.len}'
		}
	}
	assert found, 'runtime not registered'
}

// ── source: HOST-3 (RULED: HOST-3, xap.md §313) ──
// The auth-enabled host's /.cx/flow/act admission: a claimed actor= is
// admitted only when it IS the session principal, or is one the session's
// own delegation chain (issued [$xap:dial] rows) reaches, walked
// breadth-first so a multi-hop delegation is a chain and not one edge.
// White-box (module xap): xap_flow_claimed_actor and xap_flow_actor_admitted
// are the seam stdlib_xap_host_notd_wasm32_emcc.v's xap_host_dispatch calls
// before ever posting a delivery — exercised here directly, without a live
// XSP-AUTH handshake, over the same data shape `[$xap:dial]` produces.

fn xht_deleg(id string, from string, to string) cx.Node {
	return mk_elem('delegation', [mk_attr('id', id), mk_attr('from', from), mk_attr('to', to)], [])
}

fn test_flow_claimed_actor_reads_a_correlated_act() {
	got := xap_flow_claimed_actor("[act run='flow:x' step='reserve' actor='principal:did:key:z6MkShop' authority='principal:did:key:z6MkShop']")
	assert got == 'principal:did:key:z6MkShop', 'correlated-act actor= not read: "${got}"'
}

fn test_flow_claimed_actor_reads_an_operator_act() {
	got := xap_flow_claimed_actor("[cancel run='flow:x' actor='principal:did:key:z6MkShop' authority='principal:did:key:z6MkShop']")
	assert got == 'principal:did:key:z6MkShop', 'operator-act actor= not read: "${got}"'
}

fn test_flow_claimed_actor_empty_on_no_claim() {
	got := xap_flow_claimed_actor("[act run='flow:x' step='reserve']")
	assert got == '', 'an act with no actor= must answer empty, not a default'
}

fn test_flow_actor_admitted_matches_the_session_principal() {
	admitted := xap_flow_actor_admitted([]cx.Node{}, 'principal:did:key:z6MkShop', 'principal:did:key:z6MkShop')
	assert admitted, 'the session principal itself must be admitted'
}

fn test_flow_actor_admitted_refuses_a_mismatched_actor() {
	admitted := xap_flow_actor_admitted([]cx.Node{}, 'principal:did:key:z6MkShop', 'principal:did:key:z6MkOther')
	assert !admitted, 'an actor outside the session and its chain must refuse'
}

fn test_flow_actor_admitted_reaches_a_one_hop_delegate() {
	dials := [xht_deleg('d1', 'principal:did:key:z6MkShop', 'agent:did:key:z6MkClerk')]
	admitted := xap_flow_actor_admitted(dials, 'principal:did:key:z6MkShop', 'agent:did:key:z6MkClerk')
	assert admitted, 'a principal the session directly delegates to must be admitted'
}

fn test_flow_actor_admitted_reaches_a_multi_hop_delegate() {
	dials := [
		xht_deleg('d1', 'principal:did:key:z6MkShop', 'agent:did:key:z6MkClerk'),
		xht_deleg('d2', 'agent:did:key:z6MkClerk', 'agent:did:key:z6MkBot'),
	]
	admitted := xap_flow_actor_admitted(dials, 'principal:did:key:z6MkShop', 'agent:did:key:z6MkBot')
	assert admitted, 'a chain of delegations must be walked, not just one hop'
}

fn test_flow_actor_admitted_refuses_a_delegation_to_someone_else() {
	dials := [xht_deleg('d1', 'principal:did:key:z6MkShop', 'agent:did:key:z6MkClerk')]
	admitted := xap_flow_actor_admitted(dials, 'principal:did:key:z6MkShop', 'agent:did:key:z6MkUnused')
	assert !admitted, 'a dial to a DIFFERENT delegate must not admit an unrelated actor'
}

// ── source: HOSTB-1 (RULED: HOSTB-1, Letter 49 = (a); cx-platform-xap#5) ──
// The basis of a session principal's act at /.cx/flow/act is DERIVED by the
// host: the `cap:` address of the deployment's grant for the act's actor over
// its verb (the dial xap_host_auth_wire issues), the actor itself where
// nothing is granted (a client-written authority= that differs is refused —
// HOSTAC-1, below). The live
// proof is the flow host lane's case-host-auth-actor (:done) and
// case-host-auth-ungranted (CXER4700); these pin the derivation's branches.

const xhb_client = 'did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw'

fn xhb_grant(to string, verb string, revoked bool) &AuthzDelegation {
	deleg := mk_elem('delegation', [mk_attr('id', 'd-dial-${verb}'), mk_attr('from', 'principal:vessel'),
		mk_attr('to', to)], [mk_elem('scope', [], [xap_str(verb)]), mk_elem('setting', [], [])])
	return &AuthzDelegation{
		id:           'd-dial-${verb}'
		tenant:       'shop-host'
		from_kind:    'principal'
		from_id:      'principal:vessel'
		to_kind:      'did'
		to_id:        to
		capabilities: [verb]
		revocable:    true
		revoked:      revoked
		assurance:    't0'
		value:        deleg
	}
}

fn xhb_cap(d &AuthzDelegation) string {
	return 'cap:' + code.authz_scalar_text(code.value_tier1_address(d.value))
}

fn test_session_basis_is_the_grant_for_the_actor_and_verb() {
	g := xhb_grant(xhb_client, 'shop/confirm', false)
	got := xap_flow_session_basis([xhb_grant(xhb_client, 'shop/place', false), g], xhb_client, 'shop/confirm')
	assert got == xhb_cap(g), 'the basis must be the cap: address of the grant over THIS verb, got "${got}"'
	assert got.starts_with('cap:sha2-256:'), 'the basis is spelled cap:<Tier-1 address>, got "${got}"'
}

fn test_session_basis_is_the_actor_when_nothing_is_granted() {
	others := [xhb_grant('did:key:z6MkOther', 'shop/confirm', false),
		xhb_grant(xhb_client, 'shop/place', false),
		xhb_grant(xhb_client, 'shop/confirm', true)]
	got := xap_flow_session_basis(others, xhb_client, 'shop/confirm')
	assert got == xhb_client, 'another principal\'s grant, another verb\'s, or a revoked one must not become the basis, got "${got}"'
	assert xap_flow_session_basis([xhb_grant(xhb_client, 'shop/confirm', false)], xhb_client, '') == xhb_client, 'a verb-less act keeps the actor as its authority'
}

// ── source: HOSTAC-1 (RULED: HOSTAC-1, Letter 61 = (a)) ──
// What a session act claims, the host refuses or stamps: an authority= that
// differs from the derived basis is refused (the caller answers it 403, as
// HOST-3 answers a claimed actor), one equal to it stands; an act naming no
// actor= is the session principal's and says so; the one dial id every
// grantee of a verb shares, d-dial-<verb>, admits only through a grant whose
// delegate is the act's actor. The live proof is the flow host lane's
// case-host-auth-claims and case-host-auth-ungranted.

fn xhb_rt(delegs []&AuthzDelegation) &XapRuntime {
	return &XapRuntime{
		authz: &AuthzStore{
			tenant:      'shop-host'
			is_open:     true
			delegations: delegs
		}
	}
}

// cx-platform-xap#36: the session act's actor check walks rt.dials, which
// xap_dial_publish appends to under authz_grants_lock on another thread — a
// live [$xap:dial], or a courier turn that issues one while the act route is
// answered outside the serve gate (cx-platform-flow#46). The check must not
// read the dials while a writer holds that lock: here the test holds it, and
// the check stays parked until it is released.
fn test_session_act_actor_check_waits_for_a_dial_being_published() {
	rt := xhb_rt([]&AuthzDelegation{})
	done := chan bool{cap: 1}
	authz_grants_lock.lock()
	th := spawn fn (rt &XapRuntime, done chan bool) {
		_ = xap_flow_act_actor_ok(rt, 'did:key:zSession', 'did:key:zOther')
		done <- true
	}(rt, done)
	time.sleep(300 * time.millisecond)
	parked := done.len == 0
	authz_grants_lock.unlock()
	th.wait()
	assert parked, 'the actor check read rt.dials while a dial was being published under authz_grants_lock (cx-platform-xap#36)'
}

// cx-platform-xap#37: revocation is absence (§22.2). xap_revoke flags the
// authority store's record and leaves the display row in rt.dials, so the
// session act's actor check must not admit a claimed actor through a row
// whose delegation is revoked — A's session claiming actor=B after the dial
// A -> B is revoked is refused (403 CXER-XSP-AUTH-PRINCIPAL-MISMATCH at the
// act route). A row counts only while a live record of the store with the
// same id and delegate backs it.
fn x37_dial(mut rt XapRuntime, id string, from string, to string, children []cx.Node) &AuthzDelegation {
	row := mk_elem('delegation', [mk_attr('id', id), mk_attr('from', from), mk_attr('to', to)],
		children)
	real := &AuthzDelegation{
		id:        id
		tenant:    'shop-host'
		from_id:   from
		to_id:     to
		revocable: true
		value:     row
	}
	xap_dial_publish(mut rt, real, row)
	return real
}

fn test_actor_check_refuses_through_a_revoked_dial() {
	mut rt := xhb_rt([]&AuthzDelegation{})
	a := 'did:key:zSession'
	b := 'did:key:zClerk'
	x37_dial(mut rt, 'd-x37', a, b, [])
	before := xap_flow_act_actor_ok(rt, a, b)
	found := code.authz_grants_mark_revoked(mut rt.authz, 'd-x37')
	after := xap_flow_act_actor_ok(rt, a, b)
	println('X37 before=${before} revoked_found=${found} dials_rows=${rt.dials.len} after=${after}')
	assert before, 'a live dial A -> B must admit actor=B for A\'s session'
	assert found, 'the revoke must find the dial'
	assert !after, 'the actor check still admits actor=B through the revoked dial d-x37 (cx-platform-xap#37)'
}

fn test_actor_check_refuses_only_the_revoked_delegate_and_admits_a_reissue() {
	mut rt := xhb_rt([]&AuthzDelegation{})
	a := 'did:key:zSession'
	b := 'did:key:zClerk'
	c := 'did:key:zBot'
	// one id, two delegates — the shared d-dial-<verb> spelling (HOSTAC-1)
	mut to_b := x37_dial(mut rt, 'd-dial-shop/confirm', a, b, [])
	x37_dial(mut rt, 'd-dial-shop/confirm', a, c, [])
	authz_grants_lock.lock()
	to_b.revoked = true
	authz_grants_lock.unlock()
	assert !xap_flow_act_actor_ok(rt, a, b), 'the revoked delegate B is still admitted (cx-platform-xap#37)'
	assert xap_flow_act_actor_ok(rt, a, c), 'C\'s live grant under the same id must still admit C'
	// a multi-hop chain through the revoked edge is cut there too
	x37_dial(mut rt, 'd-x37-hop', b, 'did:key:zDeep', [])
	assert !xap_flow_act_actor_ok(rt, a, 'did:key:zDeep'), 'a chain through the revoked edge A -> B still admits (cx-platform-xap#37)'
	// a re-issue after the revoke is a live grant again
	x37_dial(mut rt, 'd-dial-shop/confirm', a, b, [])
	assert xap_flow_act_actor_ok(rt, a, b), 'a dial re-issued after its revoke must admit again'
	assert xap_flow_act_actor_ok(rt, a, 'did:key:zDeep'), 'the re-issued edge carries the chain again'
}

fn test_actor_check_without_a_store_walks_every_row() {
	mut rt := &XapRuntime{}
	x37_dial(mut rt, 'd-x37-nostore', 'did:key:zSession', 'did:key:zClerk', [])
	assert xap_flow_act_actor_ok(rt, 'did:key:zSession', 'did:key:zClerk'), 'with no authority store the rows are the only record and must admit as before'
}

// cx-platform-xap#38 (#37 F4): the §20.1 manual pin is the [setting level=] of a
// dial's row in rt.dials, so the same question stands for the ramp: a revoked
// dial must not keep pinning the level.
fn test_ramp_level_drops_the_pin_of_a_revoked_dial() {
	mut rt := xhb_rt([]&AuthzDelegation{})
	x37_dial(mut rt, 'd-dial-ramp/x37comp/x37class', 'principal:', 'did:key:zClerk', [
		mk_elem('scope', [], [xap_str('ramp/x37comp/x37class')]),
		mk_elem('setting', [mk_attr('level', '3')], []),
	])
	before := xap_ramp_level(rt, 'x37comp', 'x37class')
	code.authz_grants_mark_revoked(mut rt.authz, 'd-dial-ramp/x37comp/x37class')
	after := xap_ramp_level(rt, 'x37comp', 'x37class')
	println('X37F4 before=${before} after=${after}')
	assert before == 3, 'a live pin must set the level, got ${before}'
	assert after == 0, 'a revoked dial still pins the ramp level at ${after} (cx-platform-xap#38)'
}

// cx-platform-flow#46: the act and webhook routes answer outside the serve
// gate because the one program code they evaluate is the driver's `post`, a
// locked channel enqueue that never waits. A post that waited would reach a
// safepoint and pump the sched timers on a request thread outside the gate —
// the courier's turn beside itself. This pins `post` to the no-wait send.
fn test_host_flow_post_is_a_no_wait_enqueue() {
	src := xap_flow_driver_helpers
	i := src.index('[?def post scope=public') or { panic('the host driver defines no post') }
	rest := src[i..]
	j := rest.index('\n\n') or { rest.len }
	assert rest[..j].trim_space() == '[?def post scope=public impure [returns element] (\$ch \$d)\n  [?try-send \$d to=\$ch timeout=0ms]]', 'the host driver\'s post is no longer the no-wait enqueue: ${rest[..j]}'
}

fn test_session_act_refuses_a_claimed_authority_that_differs() {
	g := xhb_grant(xhb_client, 'shop/confirm', false)
	if out := xap_flow_session_act(xhb_rt([g]), "[act run='flow:x' step=approve actor='${xhb_client}' authority='cap:sha2-256:00' [do 'shop/confirm' [order 'o-1']]]", xhb_client) {
		assert false, 'a claimed authority= the host does not derive must refuse, not be delivered: ${out.body}'
	} else {
		assert err.msg().contains('cap:sha2-256:00'), 'the refusal names the claim: ${err.msg()}'
		assert err.msg().contains(xhb_cap(g)), 'the refusal names the derived basis: ${err.msg()}'
		assert err.msg().contains('HOSTAC-1'), 'the refusal cites its decision: ${err.msg()}'
	}
}

fn test_session_act_refuses_a_claimed_authority_on_a_verb_less_act() {
	if out := xap_flow_session_act(xhb_rt([]&AuthzDelegation{}), "[cancel run='flow:x' authority='cap:sha2-256:00']", xhb_client) {
		assert false, 'a verb-less act\'s claimed authority= other than its actor must refuse: ${out.body}'
	}
}

fn test_session_act_admits_a_claimed_authority_equal_to_the_derived() {
	g := xhb_grant(xhb_client, 'shop/confirm', false)
	out := xap_flow_session_act(xhb_rt([g]), "[act run='flow:x' step=approve actor='${xhb_client}' authority='${xhb_cap(g)}' [do 'shop/confirm' [order 'o-1']]]", xhb_client) or {
		assert false, 'an authority= equal to the derived basis must stand: ${err.msg()}'
		return
	}
	assert out.body.contains(xhb_cap(g)), 'the derived basis rides: ${out.body}'
	assert out.body.contains("[do 'shop/confirm'"), 'the act itself rides unchanged: ${out.body}'
	assert out.actor == xhb_client, 'the act is admitted as its actor: ${out.actor}'
}

fn test_session_act_derives_the_basis_when_none_is_claimed() {
	g := xhb_grant(xhb_client, 'shop/confirm', false)
	out := xap_flow_session_act(xhb_rt([g]), "[act run='flow:x' step=approve actor='${xhb_client}' [do 'shop/confirm' [order 'o-1']]]", xhb_client) or {
		assert false, 'an act claiming no authority must be admitted: ${err.msg()}'
		return
	}
	assert out.body.contains(xhb_cap(g)), 'the derived basis is the act\'s authority: ${out.body}'
}

fn test_session_act_names_the_session_principal_when_the_act_claims_none() {
	out := xap_flow_session_act(&XapRuntime{}, "[act run='flow:x' step=approve status=:declined]", xhb_client) or {
		assert false, 'an act claiming nothing must be admitted: ${err.msg()}'
		return
	}
	assert out.actor == xhb_client, 'an act claiming no actor is stamped with the session principal: "${out.actor}"'
	assert out.body.contains("actor='${xhb_client}'") || out.body.contains('actor=${xhb_client}'), 'the stamped actor rides: ${out.body}'
	assert out.body.contains("authority='${xhb_client}'") || out.body.contains('authority=${xhb_client}'), 'a verb-less act keeps the actor as its authority: ${out.body}'
	assert out.body.contains('status=:declined'), 'the act\'s own attributes ride unchanged: ${out.body}'
}

fn test_shared_dial_id_is_one_per_verb_with_a_basis_per_delegate() {
	other := 'did:key:z6MkOther'
	a := xhb_grant(xhb_client, 'shop/confirm', false)
	b := xhb_grant(other, 'shop/confirm', false)
	assert a.id == b.id && a.id == 'd-dial-shop/confirm', 'every grantee of a verb holds the one dial id: ${a.id} ${b.id}'
	assert xhb_cap(a) != xhb_cap(b), 'the two grants are distinct delegations with distinct cap: addresses'
	assert xap_flow_session_basis([b, a], xhb_client, 'shop/confirm') == xhb_cap(a), 'the derivation picks the grant whose delegate is the actor'
	assert xap_flow_session_basis([b, a], other, 'shop/confirm') == xhb_cap(b), 'and the other principal\'s for the other principal'
}

fn test_shared_dial_id_admits_only_through_the_actors_own_grant() {
	third := 'did:key:z6MkThird'
	a := xhb_grant(xhb_client, 'shop/confirm', false)
	b := xhb_grant('did:key:z6MkOther', 'shop/confirm', false)
	s := &AuthzStore{
		tenant:      'shop-host'
		is_open:     true
		delegations: [a, b]
	}
	assert code.authz_pep_permits(s, '', xhb_client, 'shop/confirm', '', 'shop-host', xhb_cap(a)), 'the grantee under its own basis is admitted'
	assert !code.authz_pep_permits(s, '', third, 'shop/confirm', '', 'shop-host', xhb_cap(a)), 'another principal\'s basis admits no actor it was not issued to — the shared id is safe because the delegate must also match'
	assert !code.authz_pep_permits(s, '', third, 'shop/confirm', '', 'shop-host', third), 'an ungranted actor under its own name is refused'
}


// ── source: HOST-2 (RULED: HOST-2, xap.md §8) ──
// The host's internal boot faults answer ONE new code, CXER4907
// E_XAP_FLOW_HOST_FAULT, kept apart from xap_flow_refusal's CXER4965 (the
// caller-fault code). Empirically, all four of xap_flow_boot's named fault
// sites sit BEHIND compose-time / runtime-level gates that already refuse a
// malformed document with an EXISTING code before boot ever reaches them
// (measured: a `[runtime [journal url=]]` naming an unwritable path refuses
// CXER4852 at run assembly, and a doc with no `[runtime [journal]]` row at
// all already refuses CXER4965 at xap-dist-073 — both ahead of
// xap_flow_boot). No authored `.xap.cxd` document reaches
// `xap_flow_host_fault` in this measurement, so this white-box pair is the
// fault code's only direct coverage; a socket-level xap-dist case is not
// added (Flag, RESULTS.md).
fn test_flow_host_fault_answers_cxer4907() {
	n := xap_flow_host_fault('the hosted runtime vanished before the runner booted')
	assert n.is_element(), 'xap_flow_host_fault must answer an [err] element'
	err_code := el_attr_str(n.element(), 'code')
	assert err_code == 'cx-err:CXER4907', 'xap_flow_host_fault must answer CXER4907, got ${err_code}'
}

fn test_flow_refusal_still_answers_cxer4965() {
	// the caller-fault code is UNCHANGED by HOST-2 — the two codes are two
	// different helpers, on purpose, so a caller-fault refusal (a binding row,
	// a delivery-shape mismatch) never drifts onto the host-fault code.
	n := xap_flow_refusal('this host declares no binding at that path')
	err_code := el_attr_str(n.element(), 'code')
	assert err_code == 'cx-err:CXER4965', 'xap_flow_refusal must still answer CXER4965, got ${err_code}'
}

// ── source: HOST-2's Letter 33 note (RULED: HOST-2, xap.md §8) ──
// The fifth internal boot-fault site — the driver's `boot` answering
// something that is not `[flow-host …]` — is the SAME class as the four
// above and now answers CXER4907 too (it answered the caller-fault CXER4965
// before this note). `xap_flow_boot_answer` is that site factored out of
// `xap_flow_boot` so it is directly, white-box testable rather than only
// through the pure helpers it calls.
fn test_flow_boot_answer_passes_a_well_formed_flow_host_through() {
	out := mk_elem('flow-host', [], [])
	n := xap_flow_boot_answer(out)
	assert !xd_is_err(n), 'a well-formed [flow-host …] answer must pass through unchanged'
	assert n.is_element() && n.element().name == 'flow-host', 'the passed-through answer must still be the driver\'s own [flow-host …] element'
}

fn test_flow_boot_answer_answers_cxer4907_for_a_malformed_boot_answer() {
	// red-then-green (this pair, manufactured): flipping this function's body
	// back to `xap_flow_refusal(...)` — what the fifth site called before the
	// Letter 33 note — turns this assertion red (CXER4965), which is what
	// pinned the fix rather than a tautology over the helper alone.
	out := mk_elem('not-flow-host', [], [])
	n := xap_flow_boot_answer(out)
	assert xd_is_err(n), 'a driver answer that is not [flow-host …] must be an [err] element'
	err_code := el_attr_str(n.element(), 'code')
	assert err_code == 'cx-err:CXER4907', 'the fifth boot-fault site must answer CXER4907, got ${err_code}'
}

// ── source: SEED-1 (RULED: SEED-1, Letter 48 = (a); distribution spec §1.2,
// flow.md §4.23, §4.24) ──
// HOST-4's seed made real on the deployment face. (1) The CK-3 projection
// carries `apply`'s declared `[requires …]` onto every projected verb, as it
// carries `apply`'s `[effects]` — so a `[requires]` feature verb is decided at
// the flow PEP on the host exactly as under `cx flow serve` (before SEED-1 the
// projection dropped the clause and the verb ran undecided). (2) A binding row
// may name the run's basis as a `cap:` address (`authority=cap:…`); absent,
// the basis is the `as=` binder as before, and anything that is not a `cap:`
// address refuses CXER4965. (3) The deployment document's `[authz principal=
// capabilities=]` row seeds the runtime's authority store with the SAME two
// delegations `cx flow serve` issues — the root grant and, beside it, the
// capabilities — so one `cap:` address resolves on both faces.
// The flow host lane's `case-seed-granted` / `case-seed-ungranted` grade the
// whole path over real processes; these pin each seam white-box.

fn xs1_first(src string) cx.Element {
	doc := cx.parse(src) or { panic(err) }
	for n in doc.elements {
		if n.is_element() {
			return *n.element()
		}
	}
	panic('no element in ${src}')
}

const xs1_spec = "[feature name=gated version=1.0.0 [verbs [verb name=pass effect=act scope=shared consequence=reversible [intent [do :pass [order]]]]]]"

fn test_ck3_projection_carries_apply_requires() {
	src := '[?def apply scope=public impure [effects] [requires cap:shop/gated] [returns element] (\$verb::string \$act::element \$host::element)\n  [applied verb=\$verb]]\n'
	out := xap_ck3_project(xs1_first(xs1_spec), 'gated', src) or { panic(err) }
	assert out.contains('[?def pass scope=public impure [effects] [requires cap:shop/gated] ('), 'the projected verb must carry apply\'s [requires] clause verbatim: ${out}'
}

fn test_ck3_projection_adds_no_requires_apply_does_not_declare() {
	src := '[?def apply scope=public impure [effects] [returns element] (\$verb::string \$act::element \$host::element)\n  [applied verb=\$verb]]\n'
	out := xap_ck3_project(xs1_first(xs1_spec), 'gated', src) or { panic(err) }
	assert out.contains('[?def pass scope=public impure [effects] ('), 'a projected verb whose apply declares no [requires] must carry none: ${out}'
	assert !out.contains('[requires'), 'no [requires] clause may be invented: ${out}'
}

// RULED: PIVOT-2 (Letter 57 = (b)) — a verb's `effect=` reaches the resolver
// row from the FEATURE, never from a def clause: the projection records each
// verb's declared `effect=` in the module it generates, beside the marker, and
// both faces copy it from there onto the verb's row — `cx flow validate`/`run`/
// `serve` through the `pkg:` import, the host through `xap_flow_resolver_rows`.
// A hand-written def has no feature behind it and so no `effect=` on its row:
// a write, which owes a compensator before the pivot (flow.md §4.7). The flow
// host lane's `case-pkg-observe` / `case-host-observe` grade both faces over
// real processes; these pin the projection's half white-box.
const pv2_spec = "[feature name=peek version=1.0.0 [verbs [verb name=look effect=observe scope=local consequence=none [intent [do :look [order]]]] [verb name=commit effect=act scope=shared consequence=reversible [intent [do :commit [order]]]]]]"

const pv2_apply = '[?def apply scope=public impure [effects] [returns element] (\$verb::string \$act::element \$host::element)\n  [applied verb=\$verb]]\n'

fn test_ck3_projection_records_each_verb_effect() {
	out := xap_ck3_project(xs1_first(pv2_spec), 'peek', pv2_apply) or { panic(err) }
	assert out.contains("[?const cx--effects [effects [verb name='look' effect='observe'] [verb name='commit' effect='act']]]"), 'the projection must record each verb\'s declared effect= beside its marker: ${out}'
	assert out.contains('[?def look scope=public impure [effects] ($order='), 'the projected def carries no clause for the effect (Letter 57 (a) rejected): ${out}'
}

fn test_ck3_projection_refuses_a_module_declaring_the_effects_name() {
	src := pv2_apply + "[?const cx--effects 'mine']\n"
	if out := xap_ck3_project(xs1_first(pv2_spec), 'peek', src) {
		assert false, 'a contract module declaring cx--effects must be refused, got: ${out}'
	}
}

fn test_flow_row_reads_a_cap_authority() {
	e := xs1_first('[on kind=webhook path="/gated" start="sha2-256:aa" as=principal:did:key:z6MkShop authority=cap:sha2-256:bb]')
	b := xap_flow_row(e, xap_flow_surface, map[string]cx.Node{}, map[string]string{}) or { panic(err) }
	assert b.binder == 'principal:did:key:z6MkShop'
	assert b.authority == 'cap:sha2-256:bb', 'authority= must become the run\'s basis, got "${b.authority}"'
}

fn test_flow_row_authority_defaults_to_the_binder() {
	e := xs1_first('[on kind=webhook path="/gated" start="sha2-256:aa" as=principal:did:key:z6MkShop]')
	b := xap_flow_row(e, xap_flow_surface, map[string]cx.Node{}, map[string]string{}) or { panic(err) }
	assert b.authority == 'principal:did:key:z6MkShop', 'a row with no authority= keeps the as= binder as the basis, got "${b.authority}"'
}

fn test_flow_row_refuses_an_authority_that_is_no_cap_address() {
	e := xs1_first('[on kind=webhook path="/gated" start="sha2-256:aa" as=principal:did:key:z6MkShop authority=principal:did:key:z6MkShop]')
	if b := xap_flow_row(e, xap_flow_surface, map[string]cx.Node{}, map[string]string{}) {
		assert false, 'authority= that is not a cap: address must refuse, got ${b.authority}'
	} else {
		assert err.msg().contains('cap:'), 'the refusal must name the cap: spelling: ${err.msg()}'
	}
}

const xs1_on = '[on kind=webhook path="/gated" start="sha2-256:aa" as=principal:did:key:z6MkShop authority=cap:sha2-256:bb]'

fn xs1_rows(body string) !XapHostFlow {
	return xap_flow_rows(xs1_first('[xap name=shop-host [runtime [journal url="mem://j" stream=acts]] ${body}]'), []cx.Node{}, map[string]cx.Node{}, false)
}

fn test_flow_rows_refuse_an_authz_row_with_no_binding() {
	if _ := xs1_rows('[authz principal="principal:did:key:z6MkShop" capabilities="shop/gated"]') {
		assert false, 'an [authz] row with no [on] row seeds a runner that is never embedded — it must refuse, never be ignored'
	} else {
		assert err.msg().contains('[authz principal='), 'the refusal must name the row: ${err.msg()}'
	}
}

fn test_flow_rows_refuse_an_authz_row_with_no_principal() {
	if _ := xs1_rows('[docs url="file:///nonexistent-seed1"] [courier every=150ms] ${xs1_on} [authz capabilities="shop/gated"]') {
		assert false, 'an [authz] row naming no principal must refuse'
	} else {
		assert err.msg().contains('no principal='), 'the refusal must say the principal is missing: ${err.msg()}'
	}
}

fn test_flow_rows_refuse_two_authz_rows() {
	if _ := xs1_rows('[docs url="file:///nonexistent-seed1"] [courier every=150ms] ${xs1_on} [authz principal="principal:a"] [authz principal="principal:b"]') {
		assert false, 'two [authz] rows must refuse — a hosted runner acts under one root'
	} else {
		assert err.msg().contains('one root'), 'the refusal must say one root: ${err.msg()}'
	}
}

// ── source: SYNC-6 (RULED: SYNC-6; the distribution spec §6.3.1) ──
// A [sync] timer is durable over the host's journal, the SAME journal the
// embedded flow runner's `rearm` folds; `rearm` reports every pending intent
// flow did not arm as an orphan. The host owns its sync timers and re-arms
// them by name at the ARM point, so the boot [restore-report …] must not
// name them — while a real orphan (a run pinned to a document the host does
// not hold) is still reported, and its count kept.
fn test_sync_timers_are_not_orphans_of_the_flow_boot_report() {
	rep := cx.parse('[restore-report rearmed=1 skipped=0 orphaned=2 [orphaned [orphan name=\'sync:demo/toy/api\'] [orphan name=\'flow:r-1:s:deadline\']]]') or {
		panic(err)
	}.elements[0]
	out := xap_host_sync_unorphan(rep, ['sync:demo/toy/api'])
	txt := render_canonical(out)
	assert !txt.contains('sync:demo/toy/api'), 'the host\'s own sync timer is reported as an orphan: ${txt}'
	assert txt.contains('flow:r-1:s:deadline'), 'a real orphan must stay reported: ${txt}'
	assert el_attr_str(out.element(), 'orphaned') == '1', 'orphaned= must count only the real orphan: ${txt}'
	only := cx.parse('[restore-report rearmed=0 skipped=0 orphaned=1 [orphaned [orphan name=\'sync:demo/toy/api\']]]') or {
		panic(err)
	}.elements[0]
	none_left := render_canonical(xap_host_sync_unorphan(only, ['sync:demo/toy/api']))
	assert !none_left.contains('[orphaned'), 'with no orphan left the [orphaned] block goes, as the driver writes an orphan-free report: ${none_left}'
	assert none_left.contains('orphaned=0'), none_left
	same := xap_host_sync_unorphan(rep, []string{})
	assert render_canonical(same) == render_canonical(rep), 'a host with no [sync] source leaves the report byte-for-byte'
}

// ── source: OPXAP-1 (RULED: OPXAP-1, KIT-4; connector.md §3.18.6) ──
// A kind=bus gateway bound to an EMBEDDED fabric (`fabric='mem://…'` or
// `'file://…'`) is performed over the ONE fabric the deployment composed over
// its own journal — the kit's `open` carries the `[fabric]` handle it is
// handed, because a fabric the kit opened per gateway would be a bus no other
// feature could reach. The deployment host builds the context the kit reads at
// boot (xap_host_connectors_context), so at the embedded tier it hands the
// runtime's fabric in; a runtime with no journal binding has no fabric to hand.
// Measured before this: order-pipeline's scenario under the host refused every
// bus act CXER6320 "the host handed open no [fabric]".
fn opx1_runtime(tenant string, journal string) int {
	prog := "[?lib 'cx-platform/xap' as=xap]\n" + '[\$xap:run {tenant: "${tenant}"${journal}}]\n'
	eval_code('[empty]', prog, 'text') or { panic('eval failed: ${err}') }
	reg := xap_reg()
	for id, rt in reg.runtimes {
		if rt.tenant == tenant {
			return id
		}
	}
	panic('runtime ${tenant} not registered')
}

fn opx1_fabrics(ctx cx.Node) []cx.Node {
	mut out := []cx.Node{}
	for it in ctx.element().items {
		if it.is_element() && it.element().name == 'fabric' {
			out << it
		}
	}
	return out
}

fn test_connectors_context_hands_the_kit_the_embedded_fabric() {
	id := opx1_runtime('opx1-emb', ' journal: {url: "mem://opxap1-emb" stream: "acts"}')
	base := xap_host_context(mk_elem('store', [], []), 'opx1-emb', id, mk_elem('none', [],
		[]), false)
	xdoc := mk_elem('xap', [mk_attr('name', 'demo')], []).element()
	rtb := mk_elem('runtime', [], []).element()
	ctx := xap_host_connectors_context(base, xdoc, rtb, []cx.Node{}, id)
	fs := opx1_fabrics(ctx)
	assert fs.len == 1, 'the embedded tier must hand the kit ONE [fabric], the runtime\'s own: ${render_canonical(ctx)}'
	reg := xap_reg()
	rt := reg.runtimes[id] or { panic('runtime gone') }
	assert render_canonical(fs[0]) == render_canonical(rt.journal_fab), 'the [fabric] handed in must be the one the runtime composed over its journal: ${render_canonical(fs[0])}'
}

fn test_connectors_context_hands_no_fabric_without_a_journal() {
	id := opx1_runtime('opx1-none', '')
	base := xap_host_context(mk_elem('store', [], []), 'opx1-none', id, mk_elem('none', [],
		[]), false)
	xdoc := mk_elem('xap', [mk_attr('name', 'demo')], []).element()
	rtb := mk_elem('runtime', [], []).element()
	ctx := xap_host_connectors_context(base, xdoc, rtb, []cx.Node{}, id)
	assert opx1_fabrics(ctx).len == 0, 'a runtime with no journal binding has no fabric to hand: ${render_canonical(ctx)}'
}

// ── FDISP-1: a `pkg:` import projects its verbs under the FEATURE's name ─────
// RULED: FDISP-1, CK-3. A package's name stays free of its features' names, so
// the `pkg:` loader's command-def projection qualifies each verb by the name
// of the feature document the package carries — `order-events/publish` for
// the package `order-pipeline` — exactly as the host's load does, and the
// projected def hands `apply` the verb the feature's own `apply` dispatches on.
fn fdp_entry(path string, text string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'entry'
		attrs: [cx.Attribute{
			name:  'path'
			value: cx.sv_of(path)
		}]
		items: [cx.mk_text_node(cx.TextNode{ value: text })]
	})
}

fn test_pkg_module_projection_qualifies_verbs_by_the_feature_name() {
	spec := "[feature name=order-events version=1.0.0
 [nouns [noun name=order-event singular=true [field name=order type=string]]]
 [verbs [verb name=publish effect=act scope=shared consequence=reversible [intent [do :publish [order]]] [writes order-event]]]]"
	src := "[?def readout scope=public impure (\$host \$t) [readout]]
[?def apply scope=public impure [effects [write]] (\$verb \$intent \$host) [refused reason=\$verb]]"
	tree := cx.Element{
		name:  'package-tree'
		items: [fdp_entry('order-events.feature.cxd', spec), fdp_entry('order-pipeline.cx', src)]
	}
	out := xap_pkg_module_projection(tree, 'order-pipeline', src) or { panic(err) }
	assert out.contains("[?const cx--projected 'order-events']"), 'the pkg: projection must be marked with the FEATURE the package carries: ${out}'
	assert out.contains("[\$apply 'order-events/publish' [do 'order-events/publish'"), 'a projected verb must hand apply the feature-qualified verb: ${out}'
	assert !out.contains('order-pipeline/publish'), 'the package name must not qualify a feature verb: ${out}'
}

// ── cx-private#747 (RULED: CK-10): per-feature network reach ────────────────
//
// The distribution spec §6.3: a feature's contract calls run denied every host
// the deployment binds to ANOTHER feature's gateway. The reach is read from
// the binding rows; the narrowing is the calling thread's.

fn reach_747_runtime() cx.Element {
	doc := cx.parse("[runtime [connectors
  [auth-provider name=crm-oauth scheme=client-credentials token-url='https://auth.crm.example/oauth/token']
  [connector feature=crm [gateway name=crm-api base-url='http://127.0.0.1:8801' auth=provider:crm-oauth]]
  [connector feature=billing [gateway name=bill-api base-url='https://billing.example'] [gateway name=bill-drop host=sftp.billing.example port=2222]]
  [connector feature=shared [gateway name=s base-url='http://127.0.0.1:8801']]]]") or {
		panic(err)
	}
	for n in doc.elements {
		if n.is_element() && n.element().name == 'runtime' {
			return *n.element()
		}
	}
	panic('no [runtime]')
}

fn test_747_reach_is_every_other_features_hosts() {
	d := xap_host_feature_net_denies(reach_747_runtime())
	crm := d['crm'] or { []string{} }
	assert 'billing.example:443' in crm && 'sftp.billing.example:2222' in crm, 'crm is denied billing\'s hosts: ${crm}'
	assert '127.0.0.1:8801' !in crm, 'a feature is never denied its own host: ${crm}'
	assert 'auth.crm.example:443' !in crm, 'a provider row a gateway references is that feature\'s reach: ${crm}'
	bill := d['billing'] or { []string{} }
	assert '127.0.0.1:8801' in bill && 'auth.crm.example:443' in bill, 'billing is denied crm\'s hosts and its token endpoint: ${bill}'
	sh := d['shared'] or { []string{} }
	assert '127.0.0.1:8801' !in sh, 'a host two features share is denied to neither: ${sh}'
	assert 'billing.example:443' in sh
}

fn test_747_reach_url_reading() {
	r := xap_reach_of_url('https://user@[::1]:9443/x?y') or { panic('no reach') }
	assert r.host == '::1' && r.port == '9443' && r.spec() == '[::1]:9443'
	h := xap_reach_of_url('http://Api.Example') or { panic('no reach') }
	assert h.spec() == 'api.example:80'
	assert xap_reach_of_url('mem://fabric') == none
	assert xap_reach_of_url('/a/path') == none
}

fn test_747_a_feature_reaching_anothers_host_refuses_cxer0271() {
	caps_set_all()
	d := xap_host_feature_net_denies(reach_747_runtime())
	prev := xap_host_reach_push(d, 'crm')
	_, derr := net_ssrf_check('billing.example', 443)
	xap_host_reach_pop(prev)
	if e := derr {
		assert render_canonical(e).contains('CXER0271'), 'the other feature\'s host refuses: ${render_canonical(e)}'
		assert render_canonical(e).contains('billing.example:443'), 'the refusal names the host'
	} else {
		assert false, 'crm must not reach billing.example:443'
	}
	assert cap_thread_net_denies().len == 0, 'the call\'s narrowing ends with it'
	caps_set_empty()
}

// cx-platform-xap#21 slice 2 (xap.md §29.1): a journal-bound runtime records
// each push subscription on its stream's `.push` companion and a later serve
// replays it — subscribe, re-subscribe (keys replaced, one entry), another
// principal, unsubscribe.
fn test_push_subscriptions_round_trip_through_the_journal() {
	id := opx1_runtime('push-replay', ' journal: {url: "mem://push-replay" stream: "acts"}')
	reg := xap_reg()
	rt := reg.runtimes[id] or { panic('no runtime') }
	assert rt.has_journal_bind && rt.has_journal_handle
	p1 := []u8{len: 65, init: 4}
	a1 := []u8{len: 16, init: 1}
	a2 := []u8{len: 16, init: 2}
	xap_push_journal(rt, xap_push_sub_event('alice', XapPushSub{'https://push.example/a', p1, a1}), 'alice')
	xap_push_journal(rt, xap_push_sub_event('alice', XapPushSub{'https://push.example/a', p1, a2}), 'alice')
	xap_push_journal(rt, xap_push_sub_event('bob', XapPushSub{'https://push.example/b', p1, a1}), 'bob')
	mut r := &XapPushReg{}
	xap_push_replay(rt, mut r)
	al := xap_push_list(r, 'alice')
	assert al.len == 1 && al[0].auth == a2, 'a re-subscribe replaces the keys: ${al}'
	assert xap_push_list(r, 'bob').len == 1
	xap_push_journal(rt, mk_elem('push-unsubscribed', [mk_attr('principal', 'bob'), mk_attr('endpoint',
		'https://push.example/b')], []), 'bob')
	mut r2 := &XapPushReg{}
	xap_push_replay(rt, mut r2)
	assert xap_push_list(r2, 'bob').len == 0
	assert xap_push_list(r2, 'alice').len == 1
}

// cx-platform-xap#22 slice 4 (xap.md §3.1): serve's `limits:` on a journal-bound
// runtime records each bucket's refusal episode on the stream's `.limits`
// companion — its first refusal and its end with the count, attributed to the
// bucket's principal — never one record per refused request.
fn test_limit_refusals_are_journaled_per_episode() {
	id := opx1_runtime('limits-journal', ' journal: {url: "mem://limits-journal" stream: "acts"}')
	reg := xap_reg()
	rt := reg.runtimes[id] or { panic('no runtime') }
	assert rt.has_journal_bind && rt.has_journal_handle
	mut l := cxnet.new_inbound_limiter_of([
		cxnet.InboundLimit{
			key:    'principal'
			rate:   1
			per_ns: 300 * time.millisecond
			burst:  1
		},
	])
	xap_serve_limits_journal_start(id, rt, l)
	assert l.admit_principal_wire('alice', '10.0.0.9:4000', '/surface') == none
	for _ in 0 .. 5 {
		r := l.admit_principal_wire('alice', '10.0.0.9:4000', '/surface') or { panic('admitted') }
		assert r.status == 429
	}
	time.sleep(350 * time.millisecond)
	assert l.admit_principal_wire('alice', '10.0.0.9:4000', '/surface') == none
	mut j := xap_serve_limit_journals[id] or { panic('no journal') }
	xap_limits_journal_drain(mut j)
	entries := store.journal_stdlib_builtin('journal-since', [rt.journal_handle, store.jrn_int(1),
		store.jrn_str(xap_limits_stream(rt))]) or { panic(err) }
	text := render_canonical(entries)
	assert text.count('limit-refused') == 1, text
	assert text.count('limit-cleared') == 1, text
	assert text.contains("bucket='p:alice'") || text.contains('bucket=p:alice'), text
	assert text.contains("refused='5'") || text.contains('refused=5'), text
	assert text.contains('alice'), text
}

fn share_test_limiter() &cxnet.InboundLimiter {
	return cxnet.new_inbound_limiter_of([
		cxnet.InboundLimit{
			key:    'route'
			route:  '/surface'
			rate:   1
			per_ns: 3600 * time.second
			burst:  10
		},
	])
}

// cx-platform-xap#22 slice 6 (xap.md §3.1, `limits-share`): two nodes on one
// journal stream exchange their consumption on `.limits-share`, so one route
// bucket of 10 admits 10 across both — node B sees node A's 6 and admits 4.
fn test_two_nodes_share_a_route_bucket_over_the_journal() {
	// two nodes of ONE deployment: the same tenant on the same (file) journal
	// stream — a mem:// journal is private to its handle
	jdir := os.join_path(os.temp_dir(), 'xap_limits_share_${os.getpid()}')
	os.mkdir_all(jdir) or {}
	caps_set_all()
	defer {
		caps_set_empty()
		os.rmdir_all(jdir) or {}
	}
	ida := share_test_node('file://${jdir}/journal')
	idb := share_test_node('file://${jdir}/journal')
	assert ida != idb
	reg := xap_reg()
	rta := reg.runtimes[ida] or { panic('no runtime a') }
	rtb := reg.runtimes[idb] or { panic('no runtime b') }
	assert rta.has_journal_handle && rtb.has_journal_handle, 'both nodes are bound to the file journal'
	mut la := share_test_limiter()
	mut lb := share_test_limiter()
	mut ja := xap_limits_journal_new(rta, la, 100)
	mut jb := xap_limits_journal_new(rtb, lb, 100)
	mut a_ok := 0
	for i in 0 .. 6 {
		if (la.admit_wire('10.0.0.${i}:1', '/surface') or { cxnet.WireResp{} }).status == 0 {
			a_ok++
		}
	}
	assert a_ok == 6
	xap_limits_share_step(mut ja)
	xap_limits_share_step(mut jb)
	mut b_ok := 0
	for i in 0 .. 6 {
		if (lb.admit_wire('10.0.1.${i}:1', '/surface') or { cxnet.WireResp{} }).status == 0 {
			b_ok++
		}
	}
	assert b_ok == 4, 'node B admits what node A left: ${b_ok}'
	xap_limits_share_step(mut jb)
	xap_limits_share_step(mut ja)
	refused := la.admit_wire('10.0.0.9:1', '/surface') or { cxnet.WireResp{} }
	assert refused.status == 429, 'node A sees node B\'s 4 and the bucket is spent'
}

// share_test_node runs one more runtime of tenant `share` on the journal `url`
// and answers its id (the newest).
fn share_test_node(url string) int {
	prog := "[?lib 'cx-platform/xap' as=xap]\n" + '[\$xap:run {tenant: "share" journal: {url: "${url}" stream: "acts"}}]\n'
	eval_code('[empty]', prog, 'text') or { panic('eval failed: ${err}') }
	reg := xap_reg()
	mut best := 0
	for id, rt in reg.runtimes {
		if rt.tenant == 'share' && id > best {
			best = id
		}
	}
	return best
}

// ── cx-platform-xap#29 (xap.md §3.1.1, "a commit is decided against the prefix
// it lands after") ──
// The corpus case xap-follow-004 asserts the race's outcome, which holds
// whichever way the timing falls; this pins the arm the timing decides. B's
// follow is held back (its thread joined), so B decides `pack` against a
// cursor A has already moved past: the decision read the order's status (a
// §4.11 transition), so B appends at that cursor, loses the stream (CXER1114),
// follows, decides again over A's pack and is refused CXER4868 — and appends
// nothing: B's cursor is the stream's head, 2, not 3.

const xf_shop = "[?lib 'cx-platform/xap' as=xap]\n" +
	"[?lib 'cx-platform/journal']\n" +
	"[?let [= \$shop [feature name=shop\n" +
	"   [types [type 'state::atom' [enum :open :packed]]]\n" +
	'   [keys [key name=order-id via=oid]]\n' +
	'   [nouns [noun name=order [field name=oid type=text] [field name=status type=state]]]\n' +
	'   [verbs\n' +
	"    [verb name=open-it effect=act scope=shared consequence=reversible [intent [do :open-it]] [writes order] [transition field=status to=':open']]\n" +
	"    [verb name=pack effect=act scope=shared consequence=reversible [intent [do :pack]] [writes order] [transition field=status from=':open' to=':packed']]]\n" +
	"   [requirements [requirement kind=functional as=user traces=pack [want 'to pack'] [so 'packed']]]]]\n"

fn xf_runtime(tenant string) &XapRuntime {
	reg := xap_reg()
	for _, rt in reg.runtimes {
		if rt.tenant == tenant {
			return unsafe { rt }
		}
	}
	panic('no runtime for tenant ${tenant}')
}

fn test_a_commit_that_read_the_fold_is_decided_again_after_another_writer() {
	caps_set_all()
	setup := xf_shop +
		' [= \$g [\$xap:compose \$shop]]\n' +
		' [= \$j [\$journal:open "mem://xf-cas-29" "demo"]]\n' +
		' [= \$a [\$xap:run {tenant: "xf-cas-a" grammar: \$g journal: \$j}]]\n' +
		' [= \$b [\$xap:run {tenant: "xf-cas-b" grammar: \$g journal: \$j}]]\n' +
		' [= \$o [\$xap:emit \$a [do :open-it [oid "a1"]] {actor: "ann" authority: "g"}]]\n' +
		' [= \$f [\$xap:follow \$b]]\n' +
		'  [ids a=[\$concat "" \$a@id] b=[\$concat "" \$b@id] seq=[\$concat "" \$f@seq]]]\n'
	out := eval_code('[empty]', setup, 'text') or { panic('setup failed: ${err}') }
	assert out.contains("seq='1'") || out.contains('seq=1'), 'B did not follow A\'s open-it: ${out}'
	mut a := xf_runtime('xf-cas-a')
	mut b := xf_runtime('xf-cas-b')
	// hold B's follow back: its thread stops at its next turn while B reads
	// as closing, and is joined; from here nothing folds into B but B's own
	// commits and their catch-up.
	b.closing = true
	xap_stop_source_pumps(b.id)
	b.closing = false
	pa := xf_shop + ' [= \$g [\$xap:compose \$shop]]\n' +
		'  [\$xap:emit [xap-runtime id=\'${a.id}\' tenant=\'xf-cas-a\'] [do :pack [oid "a1"]] {actor: "ann" authority: "g"}]]\n'
	oa := eval_code('[empty]', pa, 'text') or { panic('A pack failed: ${err}') }
	assert oa.contains(':packed'), 'A did not pack: ${oa}'
	assert a.journal_seq == 2, 'A\'s cursor ${a.journal_seq}'
	assert b.journal_seq == 1, 'B folded A\'s pack although its follow is held back: cursor ${b.journal_seq}'
	pb := xf_shop + ' [= \$g [\$xap:compose \$shop]]\n' +
		' [= \$r [\$xap:emit [xap-runtime id=\'${b.id}\' tenant=\'xf-cas-b\'] [do :pack [oid "a1"]] {actor: "bob" authority: "g"}]]\n' +
		'  [lost [\$string \$r@code] [\$string \$r@actual]]]\n'
	ob := eval_code('[empty]', pb, 'text') or { panic('B pack failed: ${err}') }
	assert ob.contains('CXER4868') && ob.contains('packed'), 'B was not refused by A\'s state: ${ob}'
	// B followed to the head (its re-decision read A's pack) and appended
	// nothing: a landed pack would have put the head, and B's cursor, at 3.
	assert b.journal_seq == 2, 'B\'s cursor after the lost race: ${b.journal_seq}'
}

// cx-core-code#211 (xap.md §3.1.1, §8.2a RULED: 1310-d): a bound runtime's own
// commit folds the very node it published, never the image the stream answers
// for it. Runtime B commits before each of A's commits, so A's append lands
// two past its cursor and A catches up through B's entry before it folds its
// own. Where the image and the published node differ — the empty text read
// back with no child, on a cx whose canonical render dropped it — a record
// folded from the image loses `note: ''` and the next intent that carries the
// stored value refuses CXER4867.
const xf_card = "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/journal' as=journal]\n[?lib 'cx-stdlib/map' as=map]\n" +
	"[?let [= \$card [feature name=card\n" +
	'   [keys [key name=card-id via=cid]]\n' +
	'   [nouns [noun name=card [field name=cid type=text] [field name=note type=text]]]\n' +
	"   [verbs [verb name=put-card effect=act scope=shared consequence=reversible [intent [do :put-card]] [writes card]]]\n" +
	"   [requirements [requirement kind=functional as=user traces=put-card [want 'to keep a card'] [so 'kept']]]]]\n" +
	' [= \$g [\$xap:compose \$card]]\n'

fn xf_card_emit(rt &XapRuntime, cid string) {
	p := xf_card + "  [\$xap:emit [xap-runtime id='${rt.id}' tenant='${rt.tenant}'] [do :put-card [cid '${cid}'] [note '']] {actor: \"ann\" authority: \"g\"}]]\n"
	o := eval_code('[empty]', p, 'text') or { panic('emit ${cid} failed: ${err}') }
	assert !o.contains('CXER'), 'emit ${cid} refused: ${o}'
}

fn test_a_runtimes_own_commit_folds_the_node_it_published_not_the_stream_image() {
	caps_set_all()
	setup := xf_card + ' [= \$j [\$journal:open "mem://xf-own-211" "demo"]]\n' +
		' [= \$a [\$xap:run {tenant: "xf-own-a" grammar: \$g journal: \$j}]]\n' +
		' [= \$b [\$xap:run {tenant: "xf-own-b" grammar: \$g journal: \$j}]]\n' +
		'  [ids [\$concat "" \$a@id] [\$concat "" \$b@id]]]\n'
	eval_code('[empty]', setup, 'text') or { panic('setup failed: ${err}') }
	a := xf_runtime('xf-own-a')
	b := xf_runtime('xf-own-b')
	n := 20
	for i in 0 .. n {
		xf_card_emit(b, 'b${i}')
		xf_card_emit(a, 'a${i}')
	}
	check := xf_card + " [= \$s [\$xap:state [xap-runtime id='${a.id}' tenant='xf-own-a'] \"/card\"]]\n" +
		"  [own kept=[\$count [?for [in \$r \$s] [where [and [\$str-starts-with [\$map:get \$r \"cid\"] 'a'] [= [\$map:get \$r \"note\"] '']]] [yield 1]]]]]\n"
	out := eval_code('[empty]', check, 'text') or { panic('check failed: ${err}') }
	assert out.contains('kept=${n}') || out.contains("kept='${n}'"), 'one of A\'s own records lost its empty note — folded from the stream image: ${out}'
}

// cx-platform-xap#30 (xap.md §3.1.1, the cursor): A's commit lands two past its
// cursor, so it catches up through B's entry first. The catch-up's first read
// answers no entry, as a store group's read does before its replica has applied
// what the leaseholder appended (xap_follow_lag_reads). The cursor must not move
// over B's entry undelivered: A folds B's record before its own, and holds both.
fn test_a_catch_up_does_not_move_the_cursor_over_an_entry_not_yet_delivered() {
	caps_set_all()
	setup := xf_card + ' [= \$j [\$journal:open "mem://xf-lag-30" "demo"]]\n' +
		' [= \$a [\$xap:run {tenant: "xf-lag-a" grammar: \$g journal: \$j}]]\n' +
		' [= \$b [\$xap:run {tenant: "xf-lag-b" grammar: \$g journal: \$j}]]\n' +
		'  [ids [\$concat "" \$a@id] [\$concat "" \$b@id]]]\n'
	eval_code('[empty]', setup, 'text') or { panic('setup failed: ${err}') }
	mut a := xf_runtime('xf-lag-a')
	b := xf_runtime('xf-lag-b')
	// hold A's follow thread back, so nothing but A's own catch-up reads B's entry
	a.closing = true
	xap_stop_source_pumps(a.id)
	a.closing = false
	xf_card_emit(b, 'b1')
	xap_follow_lag_reads = 1
	xf_card_emit(a, 'a1')
	xap_follow_lag_reads = 0
	check := xf_card + " [= \$s [\$xap:state [xap-runtime id='${a.id}' tenant='xf-lag-a'] \"/card\"]]\n" +
		"  [held [\$count \$s] b1=[\$count [?for [in \$r \$s] [where [= [\$map:get \$r \"cid\"] 'b1']] [yield 1]]]]]\n"
	out := eval_code('[empty]', check, 'text') or { panic('check failed: ${err}') }
	assert out.contains('b1=1') || out.contains("b1='1'"), 'A moved its cursor over B\'s entry without folding it: ${out}'
	assert a.journal_seq == 2, 'A\'s cursor ${a.journal_seq}'
}

// cx-platform-xap#31 (xap.md §3.1.1, the cursor; #30): a store group's replica
// lags its leaseholder in the head it answers too, not only in the entries it
// delivers. A already holds an entry (its cursor is past 0), B commits, and A's
// commit lands two past A's cursor; A's catch-up is answered a head no further
// than A's own cursor (xap_follow_lag_head) and, at first, no entry. The receipt
// says the stream holds k - 1 entries below A's commit whatever the replica's
// head says: A must read on to k - 1 and fold B's entry before its own. Taking
// the lagging head as the bound moved the cursor over B's entry for good — the
// social harness's three-node feed lost a goal on one node that way.
fn test_a_catch_up_reads_to_the_receipt_not_to_a_lagging_replicas_head() {
	caps_set_all()
	setup := xf_card + ' [= \$j [\$journal:open "mem://xf-lag-31" "demo"]]\n' +
		' [= \$a [\$xap:run {tenant: "xf-head-a" grammar: \$g journal: \$j}]]\n' +
		' [= \$b [\$xap:run {tenant: "xf-head-b" grammar: \$g journal: \$j}]]\n' +
		'  [ids [\$concat "" \$a@id] [\$concat "" \$b@id]]]\n'
	eval_code('[empty]', setup, 'text') or { panic('setup failed: ${err}') }
	mut a := xf_runtime('xf-head-a')
	b := xf_runtime('xf-head-b')
	a.closing = true
	xap_stop_source_pumps(a.id)
	a.closing = false
	xf_card_emit(a, 'a0')
	assert a.journal_seq == 1, 'A\'s cursor after its own first commit: ${a.journal_seq}'
	xf_card_emit(b, 'b1')
	xap_follow_lag_head = 1
	xap_follow_lag_reads = 1
	xf_card_emit(a, 'a1')
	xap_follow_lag_head = 0
	xap_follow_lag_reads = 0
	check := xf_card + " [= \$s [\$xap:state [xap-runtime id='${a.id}' tenant='xf-head-a'] \"/card\"]]\n" +
		"  [held [\$count \$s] b1=[\$count [?for [in \$r \$s] [where [= [\$map:get \$r \"cid\"] 'b1']] [yield 1]]]]]\n"
	out := eval_code('[empty]', check, 'text') or { panic('check failed: ${err}') }
	assert out.contains('b1=1') || out.contains("b1='1'"), 'A took a lagging replica\'s head as its catch-up bound and moved its cursor over B\'s entry: ${out}'
	assert a.journal_seq == 3, 'A\'s cursor ${a.journal_seq}'
	// the cursor did not skip it either: a barrier now folds nothing more
	f := xf_card + "  [\$xap:follow [xap-runtime id='${a.id}' tenant='xf-head-a']]]\n"
	of := eval_code('[empty]', f, 'text') or { panic('follow failed: ${err}') }
	assert of.contains("folded='0'") || of.contains('folded=0'), 'the barrier found entries the catch-up skipped: ${of}'
}
