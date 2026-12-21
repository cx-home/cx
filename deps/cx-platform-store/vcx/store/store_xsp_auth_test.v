module store

import code {
	caps_set_all,
	bytes_node,
	crypto_string_node,
	el_attr_str,
	is_err_value,
	mk_attr,
	x25519_clamp,
	x25519_scalar_base_mult,
	// #1612: all three were module-local to `platform` until RS-13 moved the
	// authz DECISION half and RS-14 moved did/vc's pure verbs to vcx/code, and
	// this file was not updated with them. An unresolved selective-import name
	// types as `void` in V, so the checker reported `t.trim_left(':') used as
	// value` and an `assert … found void` two hundred lines apart instead of
	// the missing import. `code.authz_err_escalation` is spelled QUALIFIED
	// below: V refuses a selective import of a constant.
	authz_node_text,
	did_key_from_seed,
	vc_stdlib_builtin,
	xsp_auth_child
xsp_auth_child_text,
}
import xsp {
	xsp_auth_stdlib_builtin,
}

import cx
import os
import time

// store_xsp_auth_test.v — the store server's AUTHENTICATION path, offline
// (RULED: RS-6, #1591 item 8). RS-6: "the store server authenticates through
// the Ring-1 trust primitives (did/vc verify, the authz decision) and its own
// `[grants]`, not through session tables."
//
// These are the OFFLINE conformance cases for that path — no socket, no
// daemon, no session store. They drive the shipped functions the listener and
// the gRPC edge both call: sx_authority_new / sx_seat_config_roots (the
// `[grants]` document compiled into the session's authority basis),
// sx_present_locked (did/vc-verified presentation → compiled delegations) and
// sx_pep_decide (the one authz decision per verb). The real-socket siblings —
// floor-cannot-present, malformed carriage, unrecognized root, cross-tenant —
// live in vcx/tests/store_remote_umbrella_test.v and stay there; what is new
// here is the four cases the brief names as the `[grants]` corpus (accept /
// refuse / expired / escalation) plus the Ring-1 confirm primitive itself.
//
// Case ids (RESULTS.md census): store-auth-001 … store-auth-019.

// sa_seed mints a fixed 32-byte Ed25519 seed from one filler byte, so every
// identity below is deterministic and the cases run offline.
fn sa_seed(b u8) []u8 {
	return []u8{len: 32, init: b}
}

// sa_did is the did:key for that seed (offline resolution — did.md §2).
fn sa_did(b u8) string {
	return did_key_from_seed(sa_seed(b)) or { panic('sa_did: ${err}') }
}

// sa_cfg renders the daemon's `[xsp]` configuration as the parser produces it:
// an identity (attach is XSP-AUTH, so an enabled listener REQUIRES one,
// N-IDENT-2) plus the `[grants]` table under test.
fn sa_cfg(grants []XspGrant) XspConfig {
	return XspConfig{
		enabled:       true
		addr:          '127.0.0.1:0'
		identity_did:  sa_did(0x21)
		identity_seed: sa_seed(0x21)
		mutual:        true
		grants:        grants
	}
}

// sa_conn stands up one ESTABLISHED session carrying exactly the authority
// basis the real M3 attach seats — through sx_seat_config_roots, the ONE entry
// point, so the case cannot drift from the listener.
fn sa_conn(cfg XspConfig, mount string, principal string, mutual bool) &SxConn {
	mut c := &SxConn{
		id:          1
		open:        true
		established: true
		principal:   principal
		mutual:      mutual
		mount:       mount
	}
	if cfg.grants.len > 0 {
		sx_seat_config_roots(mut c, cfg)
	}
	return c
}

// sa_decide runs the REAL per-verb decision the dispatch path runs.
fn sa_decide(mut c SxConn, cap_name string) cx.Node {
	return sx_pep_decide(mut c, cap_name, '', map[string]bool{})
}

fn sa_permits(mut c SxConn, cap_name string) bool {
	if c.authz == unsafe { nil } {
		return true // the open posture — no [grants] configured
	}
	d := sa_decide(mut c, cap_name)
	return d.is_element() && (d.element()).name == 'permit'
}

// sa_deny_reason reads the `[deny [reason :x]]` value's reason atom.
fn sa_deny_reason(n cx.Node) string {
	if !n.is_element() {
		return ''
	}
	for it in (n.element()).items {
		if it.is_element() && (it.element()).name == 'reason' {
			for r in (it.element()).items {
				t := authz_node_text(r)
				if t != '' {
					return t.trim_left(':')
				}
			}
		}
	}
	return ''
}

// sa_delegation builds one `[delegation …]` claim value — the shape a VC
// carries and the shape `[grants]` compiles to.
fn sa_delegation(id string, tenant string, issuer string, subject string, caps []string, attenuates string, until i64) cx.Element {
	mut cap_items := []cx.Node{}
	for c in caps {
		cap_items << cx.mk_element(cx.Element{
			name: c
		})
	}
	mut items := [
		cx.mk_element(cx.Element{
			name:  'tenant'
			items: [crypto_string_node(tenant)]
		}),
		cx.mk_element(cx.Element{
			name:  'from'
			items: [
				cx.mk_element(cx.Element{
					name:  'principal'
					items: [crypto_string_node(issuer)]
				}),
			]
		}),
		cx.mk_element(cx.Element{
			name:  'to'
			items: [
				cx.mk_element(cx.Element{
					name:  'agent'
					items: [crypto_string_node(subject)]
				}),
			]
		}),
		cx.mk_element(cx.Element{
			name:  'capabilities'
			items: cap_items
		}),
	]
	if attenuates != '' {
		items << cx.mk_element(cx.Element{
			name:  'attenuates'
			items: [crypto_string_node(attenuates)]
		})
	}
	if until != 0 {
		items << cx.mk_element(cx.Element{
			name:  'until'
			items: [cx.mk_int(until)]
		})
	}
	return cx.Element{
		name:  'delegation'
		attrs: [mk_attr('id', id)]
		items: items
	}
}

// sa_vp issues a real Ed25519-signed credential over `claim` and wraps it in
// the `[vp …]` presentation envelope — the value sx_present_locked verifies.
fn sa_vp(issuer_byte u8, subject string, claim cx.Element) cx.Element {
	vc := vc_stdlib_builtin('vc-issue', [
		crypto_string_node(sa_did(issuer_byte)),
		bytes_node(sa_seed(issuer_byte)),
		crypto_string_node(subject),
		cx.mk_element(claim),
	]) or { panic('sa_vp: vc-issue did not dispatch') }
	if is_err_value(vc) {
		panic('sa_vp: vc-issue refused: ${vc}')
	}
	return cx.Element{
		name:  'vp'
		items: [vc]
	}
}

// ── (1) ACCEPT — a `[grants]` row compiles to a root delegation and the PEP
//        permits exactly the classes it names ────────────────────────────────

// store-auth-001: the accept lane. A grant naming the principal admits every
// capability class it lists, through the one decision function.
fn test_store_auth_001_grants_accept_permits_every_named_class() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['read', 'write']
	}])
	mut c := sa_conn(cfg, 'docs', alice, true)
	assert c.authz != unsafe { nil }, 'a configured [grants] table puts the session in the enforcing posture'
	assert c.authz.delegations.len == 1, 'one matching grant compiles to exactly one root delegation, got ${c.authz.delegations.len}'
	assert c.authz.delegations[0].from_id == cfg.identity_did, 'the root issuer is the DAEMON identity, not a session record'
	assert c.authz.delegations[0].to_id == alice, 'the root subject is the session principal'
	assert sa_permits(mut c, 'read'), 'the granted `read` class must permit'
	assert sa_permits(mut c, 'write'), 'the granted `write` class must permit'
}

// store-auth-002: the capability grammar is class-for-class — a verb resolves
// to its class and the grant is read at that class, never at the verb.
fn test_store_auth_002_verb_class_resolution_is_the_grant_grammar() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['read']
	}])
	mut c := sa_conn(cfg, 'docs', alice, true)
	assert sx_verb_capability('get') == 'read'
	assert sx_verb_capability('log') == 'read'
	assert sx_verb_capability('put') == 'write'
	assert sx_verb_capability('erase') == 'delete'
	assert sx_verb_capability('journal-fold') == 'compute'
	assert sx_verb_capability('a-verb-v1-never-named') == 'admin', 'an unknown verb resolves to admin — deny-by-default'
	assert sa_permits(mut c, sx_verb_capability('get')), 'a read-class verb passes under a read grant'
	assert !sa_permits(mut c, sx_verb_capability('put')), 'a write-class verb does not'
}

// ── (2) REFUSE — deny-by-default, with the refusal a VALUE the wire carries
//        verbatim ───────────────────────────────────────────────────────────

// store-auth-003: the refuse lane, unnamed principal. A configured table is
// deny-by-default: a principal no grant names holds nothing.
fn test_store_auth_003_grants_refuse_a_principal_no_row_names() {
	caps_set_all()
	alice := sa_did(0x31)
	bob := sa_did(0x32)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['read', 'write', 'delete', 'admin']
	}])
	mut c := sa_conn(cfg, 'docs', bob, true)
	assert c.authz != unsafe { nil }, 'the enforcing posture is the TABLE\'s, not the principal\'s'
	assert c.authz.delegations.len == 0, 'no row names bob — his basis is empty'
	for cap_name in ['read', 'write', 'delete', 'admin', 'compute', 'peer'] {
		d := sa_decide(mut c, cap_name)
		assert d.is_element() && (d.element()).name == 'deny', '`${cap_name}` must DENY for an ungranted principal'
	}
}

// store-auth-004: the refuse lane, ungranted class. The deny is a [deny …]
// VALUE — the listener sends it verbatim in the error frame (§6.1 error
// transparency), so its shape is part of the wire.
fn test_store_auth_004_an_ungranted_class_denies_as_a_value() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['read']
	}])
	mut c := sa_conn(cfg, 'docs', alice, true)
	d := sa_decide(mut c, 'delete')
	assert d.is_element(), 'the decision is a value, never an exception'
	assert (d.element()).name == 'deny', 'an ungranted class denies, got [${(d.element()).name}]'
	assert !is_err_value(d), 'a deny is a [deny …] value the frame carries verbatim, not an err node'
}

// store-auth-005: the floor row matches ONLY the host-constructed anonymous
// floor principal, never a DID-proven one.
fn test_store_auth_005_floor_row_matches_only_the_floor_principal() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_cfg([XspGrant{
		did:  ''
		caps: ['read']
	}])
	mut anon := sa_conn(cfg, 'docs', 'floor:guest', false)
	assert sa_permits(mut anon, 'read'), 'the floor row admits the anonymous floor principal'
	mut named := sa_conn(cfg, 'docs', alice, true)
	assert named.authz.delegations.len == 0, 'a floor row must not seat authority for a DID-proven principal'
	assert !sa_permits(mut named, 'read'), 'a DID principal holds nothing under a floor-only table'
}

// ── (3) EXPIRED — a presented delegation past its `[until]` instant stops
//        permitting at the next decision ──────────────────────────────────────

// store-auth-006: a credential presented with a LIVE window compiles and
// permits — the control for store-auth-007. The session's own config grant is
// `write` ONLY, so `read` can come from the credential alone; the presented
// delegation is principal-rooted at the daemon identity (it conveys authority
// the grant table does not, which is the whole point of a presentation — a
// chain ATTENUATING a config root could never widen past it).
fn test_store_auth_006_presented_live_window_permits() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['write']
	}])
	mut srv := new_store_xsp_server(cfg, ServeContext{})
	mut c := sa_conn(cfg, 'docs', alice, true)
	assert !sa_permits(mut c, 'read'), 'the config table alone does not convey read'
	future := time.now().unix() + 3600
	claim := sa_delegation('d-live', 'docs', cfg.identity_did, alice, ['read'], '', future)
	pres := sx_present_locked(mut srv, mut c, sa_vp(0x21, alice, claim))
	assert !is_err_value(pres), 'a well-formed live presentation must compile: ${pres}'
	assert el_attr_str(pres.element(), 'compiled') == '1', 'one link compiles: ${pres}'
	assert sa_permits(mut c, 'read'), 'the presented capability permits inside its window'
}

// store-auth-007: THE EXPIRED LANE. The same chain with an `[until]` already
// past must NOT permit. The PEP is the enforcement point (authz.md §2.5:
// "in check, expiry is a [deny [reason :expired]] value"), and the daemon's
// clock is what the decision is taken against — a store PEP that never fed a
// clock could not expire anything, which is the defect this pins shut (#1606).
fn test_store_auth_007_presented_expired_window_denies_at_the_pep() {
	caps_set_all()
	alice := sa_did(0x31)
	// the session's OWN config grant is `write` only, so `read` can come from
	// the presented credential alone — otherwise the root would permit and the
	// expiry would be invisible.
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['write']
	}])
	mut srv := new_store_xsp_server(cfg, ServeContext{})
	mut c := sa_conn(cfg, 'docs', alice, true)
	past := time.now().unix() - 3600
	claim := sa_delegation('d-stale', 'docs', cfg.identity_did, alice, ['read'], '', past)
	pres := sx_present_locked(mut srv, mut c, sa_vp(0x21, alice, claim))
	assert !is_err_value(pres), 'an expired-but-well-formed credential COMPILES — expiry is a decision-time fact, not an issue-time one (§6.1): ${pres}'
	d := sa_decide(mut c, 'read')
	assert (d.element()).name == 'deny', 'a delegation past its [until] must DENY at the next decision, got [${(d.element()).name}]'
	assert sa_deny_reason(d).contains('expired'), 'the deny must name the expiry as its reason, got "${sa_deny_reason(d)}"'
	assert sa_permits(mut c, 'write'), 'the unexpired config root is untouched by the stale credential'
}

// ── (4) ESCALATION — a presented link conveying more than its issuer holds is
//        refused, verbatim CXER4703 ───────────────────────────────────────────

// store-auth-008: the escalation lane. The chain names the config root as its
// parent and claims a class the root does not hold.
fn test_store_auth_008_presented_escalation_refuses_cxer4703() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['read']
	}])
	mut srv := new_store_xsp_server(cfg, ServeContext{})
	mut c := sa_conn(cfg, 'docs', alice, true)
	claim := sa_delegation('d-esc', 'docs', cfg.identity_did, alice, ['read', 'delete'],
		'grant-1', 0)
	pres := sx_present_locked(mut srv, mut c, sa_vp(0x21, alice, claim))
	assert is_err_value(pres), 'a link conveying more than its parent holds must REFUSE'
	assert el_attr_str(pres.element(), 'code') == code.authz_err_escalation, 'escalation is CXER4703 verbatim, got ${el_attr_str(pres.element(), 'code')}'
	assert !sa_permits(mut c, 'delete'), 'a refused presentation compiles NOTHING — never a half-applied chain'
}

// store-auth-009: the terminal subject of the chain must BE the session
// principal, byte-for-byte — the handshake is the proof of possession, so no
// bearer credential exists in this model.
fn test_store_auth_009_presented_chain_subject_must_be_the_session_principal() {
	caps_set_all()
	alice := sa_did(0x31)
	bob := sa_did(0x32)
	cfg := sa_cfg([XspGrant{
		did:  alice
		caps: ['read', 'write']
	}])
	mut srv := new_store_xsp_server(cfg, ServeContext{})
	mut c := sa_conn(cfg, 'docs', alice, true)
	claim := sa_delegation('d-other', 'docs', cfg.identity_did, bob, ['read'], 'grant-1',
		0)
	pres := sx_present_locked(mut srv, mut c, sa_vp(0x21, bob, claim))
	assert is_err_value(pres), 'a credential issued to another subject must refuse'
	assert el_attr_str(pres.element(), 'code') == 'cx-err:CXER-XSP-AUTH-SUBJECT', 'the subject mismatch is its own code, got ${el_attr_str(pres.element(), 'code')}'
}


// ── (5) the Ring-1 confirm primitive ────────────────────────────────────────

// store-auth-010: the handshake the store server runs is the Ring-1 XSP-AUTH
// calculus END TO END — hello / challenge / prove / confirm / finish — and its
// responder half needs nothing but the daemon's own identity. This is the
// composition RS-6 puts the store server on: nothing stands between the proven
// initiator DID and the session principal, and no session record is minted.
// Before RS-6 this path went through `session_attach_xsp_impl`, which ran the
// same confirm verb and then wrote a SessionRecord to a session store the
// server never read back — the store→session→store cycle.
fn test_store_auth_010_confirm_is_the_ring1_primitive_end_to_end() {
	caps_set_all()
	i_seed := sa_seed(0x41)
	i_did := sa_did(0x41)
	r_seed := sa_seed(0x21)
	r_did := sa_did(0x21)
	i_eph_priv := sa_seed(0x51)
	r_eph_priv := sa_seed(0x52)
	mut isk := i_eph_priv.clone()
	x25519_clamp(mut isk)
	mut rsk := r_eph_priv.clone()
	x25519_clamp(mut rsk)

	m1 := xsp_auth_stdlib_builtin('xsp-auth-hello', [
		cx.mk_map([
			sw_kv('did', crypto_string_node(i_did)),
			sw_kv('nonce', bytes_node(sa_seed(0x01))),
			sw_kv('eph', bytes_node(x25519_scalar_base_mult(isk))),
			sw_kv('endpoint', crypto_string_node('tcps://sa.local/xsp')),
			sw_kv('offer-profiles', crypto_string_node('store')),
			sw_kv('offer-features', crypto_string_node('credit')),
		]),
	]) or { panic('hello did not dispatch') }
	assert !is_err_value(m1), 'M1: ${m1}'

	m2 := xsp_auth_stdlib_builtin('xsp-auth-challenge', [
		m1,
		cx.mk_map([
			sw_kv('did', crypto_string_node(r_did)),
			sw_kv('nonce', bytes_node(sa_seed(0x02))),
			sw_kv('eph', bytes_node(x25519_scalar_base_mult(rsk))),
			sw_kv('key', bytes_node(r_seed)),
			sw_kv('offer-profiles', crypto_string_node('store')),
			sw_kv('offer-features', crypto_string_node('credit')),
		]),
	]) or { panic('challenge did not dispatch') }
	assert !is_err_value(m2), 'M2: ${m2}'

	m3 := xsp_auth_stdlib_builtin('xsp-auth-prove', [
		m1,
		m2,
		cx.mk_map([
			sw_kv('eph-priv', bytes_node(i_eph_priv)),
			sw_kv('key', bytes_node(i_seed)),
			sw_kv('attach', cx.mk_element(cx.Element{
				name:  'attach'
				items: [
					cx.mk_element(cx.Element{
						name:  'tenant'
						items: [crypto_string_node('docs')]
					}),
				]
			})),
		]),
	]) or { panic('prove did not dispatch') }
	assert !is_err_value(m3), 'M3: ${m3}'

	// the responder half — exactly what the store listener now runs itself.
	m4 := sx_attach_confirm(m1, m2, m3, r_eph_priv, true, i_did, 'docs', 7)
	assert !is_err_value(m4), 'M4: ${m4}'
	assert xsp_auth_child_text(m4.element(), 'confirmed-profiles') or { '' } == 'store', 'the confirmed intersection is COMPUTED from the signed offers, never asserted'

	// the initiator verifies the responder's key-confirmation tag: the store
	// server's M4 is a conformant M4, not a store-shaped one.
	done := xsp_auth_stdlib_builtin('xsp-auth-finish', [
		m1,
		m2,
		m4,
		cx.mk_map([sw_kv('eph-priv', bytes_node(i_eph_priv))]),
	]) or { panic('finish did not dispatch') }
	assert !is_err_value(done), 'the peer must accept the store server\'s M4: ${done}'

	// RS-6: the [session] M4 carries is derived from the CONNECTION (mount plus
	// connection id) — a label for the peer's logs, never a row in a table.
	sess := xsp_auth_child(m4.element(), 'session') or { panic('M4 carries no [session]') }
	assert el_attr_str(sess, 'id') == 'xsp:docs:7', 'the session id is the connection\'s own name, got "${el_attr_str(sess, 'id')}"'
	assert xsp_auth_child_text(sess, 'principal') or { '' } == i_did, 'the session element names the PROVEN initiator DID'
}

// store-auth-011: an anonymous initiator against a mutual-only listener is
// refused by the primitive itself — fail-closed, and the refusal is the
// XSP-AUTH code, not a store one.
fn test_store_auth_011_anonymous_refused_under_require_mutual() {
	caps_set_all()
	r_seed := sa_seed(0x21)
	r_did := sa_did(0x21)
	i_eph_priv := sa_seed(0x53)
	r_eph_priv := sa_seed(0x54)
	mut isk := i_eph_priv.clone()
	x25519_clamp(mut isk)
	mut rsk := r_eph_priv.clone()
	x25519_clamp(mut rsk)

	m1 := xsp_auth_stdlib_builtin('xsp-auth-hello', [
		cx.mk_map([
			sw_kv('nonce', bytes_node(sa_seed(0x03))),
			sw_kv('eph', bytes_node(x25519_scalar_base_mult(isk))),
			sw_kv('endpoint', crypto_string_node('tcps://sa.local/xsp')),
			sw_kv('offer-profiles', crypto_string_node('store')),
			sw_kv('offer-features', crypto_string_node('credit')),
		]),
	]) or { panic('hello did not dispatch') }
	m2 := xsp_auth_stdlib_builtin('xsp-auth-challenge', [
		m1,
		cx.mk_map([
			sw_kv('did', crypto_string_node(r_did)),
			sw_kv('nonce', bytes_node(sa_seed(0x04))),
			sw_kv('eph', bytes_node(x25519_scalar_base_mult(rsk))),
			sw_kv('key', bytes_node(r_seed)),
			sw_kv('offer-profiles', crypto_string_node('store')),
			sw_kv('offer-features', crypto_string_node('credit')),
		]),
	]) or { panic('challenge did not dispatch') }
	m3 := xsp_auth_stdlib_builtin('xsp-auth-prove', [
		m1,
		m2,
		cx.mk_map([
			sw_kv('eph-priv', bytes_node(i_eph_priv)),
			sw_kv('attach', cx.mk_element(cx.Element{
				name:  'attach'
				items: [
					cx.mk_element(cx.Element{
						name:  'tenant'
						items: [crypto_string_node('docs')]
					}),
				]
			})),
		]),
	]) or { panic('prove did not dispatch') }
	refused := sx_attach_confirm(m1, m2, m3, r_eph_priv, true, 'floor:guest', 'docs', 8)
	assert is_err_value(refused), 'an anonymous peer must not attach to a mutual-only listener'
	permitted := sx_attach_confirm(m1, m2, m3, r_eph_priv, false, 'floor:guest', 'docs', 8)
	assert !is_err_value(permitted), 'the same peer attaches under the floor posture: ${permitted}'
}

// ── store-auth-012…015 — the `[grants]` DOCUMENT grammar (§6.2) ─────────────
// 001…011 above drive what a row COMPILES TO and what the decision answers.
// These four drive the reader: svc_parse_xsp, through the public
// parse_service_config, on a config document that differs only in its
// `[grant …]` row. They are what §6.2's grammar sentences cite — the
// operator-facing half of the shape, which until now no case exercised at all.
// Offline and file-free: a string in, a refusal out.

// sa_cfg_src renders the smallest enabled-listener config that parses, with
// the `[grants …]` stanza under test spliced in verbatim.
fn sa_cfg_src(grants string) string {
	return '[cxstore-service [bind addr="127.0.0.1:19990"] [stores [store name="docs" url="mem://sa-docs"]] [xsp enabled=true addr="127.0.0.1:19991" [identity did="${sa_did(0x21)}" seed-env="CX_SA_XSP_SEED"] ${grants}]]'
}

// sa_cfg_refusal parses and returns the refusal message, or '' when the
// document was ACCEPTED — so a case that means to refuse cannot pass by
// accident on a parser that stopped refusing.
fn sa_cfg_refusal(grants string) string {
	// the identity is validated BEFORE the grants table, and a seed-env that
	// is unset refuses first (CXER1711) — so the seed the fixed 0x21 identity
	// derives from is exported here, in-process, and nothing is read from disk.
	os.setenv('CX_SA_XSP_SEED', sa_seed(0x21).hex(), true)
	parse_service_config(sa_cfg_src(grants)) or { return err.msg() }
	return ''
}

// store-auth-012: the four spellable attributes are the whole row, and an
// unrecognized one is refused BY NAME rather than ignored — an operator's
// typo in an authority table must never be silently dropped (§6.2).
fn test_store_auth_012_an_unrecognized_grant_attribute_is_refused_by_name() {
	caps_set_all()
	ok := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="read"]]')
	assert ok == '', 'the four-attribute row must parse: ${ok}'
	over := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="read" over="/orders"]]')
	assert over == '', 'over= is spellable: ${over}'
	bad := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="read" scope="/orders"]]')
	assert bad.contains('unknown attribute `scope`'), 'an unrecognized attribute is named: ${bad}'
	assert bad.contains('recognized: did, floor, caps, over'), 'the refusal quotes the row grammar: ${bad}'
	child := sa_cfg_refusal('[grants [rule did="${sa_did(0x31)}" caps="read"]]')
	assert child.contains('holds [grant …] entries'), '[grants] holds [grant] children only: ${child}'
}

// store-auth-013: did= XOR floor=true — a row that names both principals, or
// neither, is refused. A grant with no subject is not a wildcard (§6.2).
fn test_store_auth_013_a_grant_row_names_did_xor_floor() {
	caps_set_all()
	both := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" floor=true caps="read"]]')
	assert both.contains('did= OR floor=true, not both'), 'both is refused: ${both}'
	neither := sa_cfg_refusal('[grants [grant caps="read"]]')
	assert neither.contains('needs did= (or floor=true)'), 'neither is refused: ${neither}'
	floor_only := sa_cfg_refusal('[grants [grant floor=true caps="read"]]')
	assert floor_only == '', 'a floor row alone parses: ${floor_only}'
}

// store-auth-014: caps= is REQUIRED and non-empty. A row granting nothing is
// not a row granting everything (§6.2, fail-closed).
fn test_store_auth_014_caps_is_required_and_non_empty() {
	caps_set_all()
	missing := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}"]]')
	assert missing.contains('needs caps='), 'an absent caps= is refused: ${missing}'
	empty := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="   "]]')
	assert empty.contains('needs caps='), 'a blank caps= is refused, not read as none: ${empty}'
	multi := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="read write delete"]]')
	assert multi == '', 'caps= is space-separated: ${multi}'
}

// sa_six_one_classes is §6.1's capability-class list, in §6.1's order — the
// seven the `[grants]` document may spell (§6.2 "The capability classes").
// It is written here ONCE, as the fixture's expectation, so a parser list that
// drifts from the spec reds store-auth-015/016 rather than passing silently.
const sa_six_one_classes = ['read', 'write', 'delete', 'admin', 'peer', 'compute', 'snapshot-sign']

// sa_parsed_cfg parses the config document with the `[grants …]` stanza
// spliced in and returns the `[xsp]` section the listener seats — the
// operator's DOCUMENT through svc_parse_xsp, not a hand-built XspGrant, so a
// case built on it measures what an operator can actually write.
fn sa_parsed_cfg(grants string) !XspConfig {
	os.setenv('CX_SA_XSP_SEED', sa_seed(0x21).hex(), true)
	sc := parse_service_config(sa_cfg_src(grants))!
	return sc.xsp
}

// store-auth-015: a capability outside the list is refused with the list
// quoted back — and the list quoted is §6.1's seven (#1607: the parser once
// quoted five, leaving `compute` and `snapshot-sign` live in the enforcement
// path but unspellable in the operator's table).
fn test_store_auth_015_an_unknown_capability_is_refused_with_the_list() {
	caps_set_all()
	bogus := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="read sudo"]]')
	assert bogus.contains('unknown capability "sudo"'), 'the class is named: ${bogus}'
	assert bogus.contains(sa_six_one_classes.join(' ')), 'the refusal quotes §6.1\'s seven classes: ${bogus}'
}

// store-auth-016: every §6.1 class is spellable in `[grants]` — each alone and
// all seven on one row — and the parsed row carries them verbatim. The
// parser's list IS §6.1's, class for class and in order (#1607, RULED: RS-26).
fn test_store_auth_016_every_six_one_class_is_spellable() {
	caps_set_all()
	for c in sa_six_one_classes {
		r := sa_cfg_refusal('[grants [grant did="${sa_did(0x31)}" caps="${c}"]]')
		assert r == '', 'every §6.1 class is spellable in [grants]: ${c} -> ${r}'
	}
	all := sa_six_one_classes.join(' ')
	cfg := sa_parsed_cfg('[grants [grant did="${sa_did(0x31)}" caps="${all}"]]') or {
		assert false, 'a row naming all seven classes must parse: ${err.msg()}'
		return
	}
	assert cfg.grants.len == 1, 'one row, one grant: ${cfg.grants.len}'
	assert cfg.grants[0].caps == sa_six_one_classes, 'the row carries its classes verbatim: ${cfg.grants[0].caps}'
	assert xsp_grant_caps == sa_six_one_classes, 'the parser\'s list is §6.1\'s seven, in order: ${xsp_grant_caps}'
}

// store-auth-017: `compute` granted by an OPERATOR ROW — not a VC chain —
// authorizes the §4.3 compute-class pushdown verbs through the one decision
// function, and is DISTINCT both ways (§6.1): a compute row implies neither
// read nor write, and a read row does not imply compute.
fn test_store_auth_017_an_operator_compute_row_authorizes_the_pushdown_verbs() {
	caps_set_all()
	alice := sa_did(0x31)
	cfg := sa_parsed_cfg('[grants [grant did="${alice}" caps="compute"]]') or {
		assert false, 'a compute row must parse: ${err.msg()}'
		return
	}
	mut c := sa_conn(cfg, 'docs', alice, true)
	assert c.authz != unsafe { nil }, 'a configured [grants] table puts the session in the enforcing posture'
	assert c.authz.delegations.len == 1, 'the compute row compiles to one root delegation'
	assert c.authz.delegations[0].capabilities == ['compute'], 'the root carries the compute class: ${c.authz.delegations[0].capabilities}'
	for verb in ['journal-fold', 'journal-fold-slice', 'journal-replay', 'journal-dry-run'] {
		assert sx_verb_capability(verb) == 'compute', '${verb} is a compute-class verb'
		assert sa_permits(mut c, sx_verb_capability(verb)), 'an operator compute row permits ${verb}'
	}
	assert !sa_permits(mut c, sx_verb_capability('get')), 'compute never implies read'
	assert !sa_permits(mut c, sx_verb_capability('put')), 'compute never implies write'
	reader := sa_parsed_cfg('[grants [grant did="${alice}" caps="read"]]') or {
		assert false, 'a read row must parse: ${err.msg()}'
		return
	}
	mut r := sa_conn(reader, 'docs', alice, true)
	d := sa_decide(mut r, sx_verb_capability('journal-fold'))
	assert d.is_element() && (d.element()).name == 'deny', 'read never implies compute: ${d}'
}

// store-auth-018: `snapshot-sign` granted by an operator row compiles to a
// root delegation holding exactly that class — the F5b appointed-signer row
// (§4.3, §6.1) — and the decision permits it AT the row's slice (and below),
// the way the journal's appointed-signer check asks (a `[slice path=scope]`
// request), while it grants nothing else. A sliced row does not cover a
// request naming no slice, nor a sibling slice — the authz slice calculus
// fails closed (authz_slice_covers), and a class added to the list does not
// widen that.
fn test_store_auth_018_an_operator_snapshot_sign_row_compiles_and_permits() {
	caps_set_all()
	signer := sa_did(0x33)
	cfg := sa_parsed_cfg('[grants [grant did="${signer}" caps="snapshot-sign" over="/ledger"]]') or {
		assert false, 'a snapshot-sign row must parse: ${err.msg()}'
		return
	}
	mut c := sa_conn(cfg, 'docs', signer, true)
	assert c.authz.delegations.len == 1, 'the snapshot-sign row compiles to one root delegation'
	assert c.authz.delegations[0].capabilities == ['snapshot-sign'], 'the root carries the class: ${c.authz.delegations[0].capabilities}'
	assert c.authz.delegations[0].over == '/ledger', 'the row\'s slice rides through: ${c.authz.delegations[0].over}'
	no_rev := map[string]bool{}
	for at in ['/ledger', '/ledger/2026'] {
		d := sx_pep_decide(mut c, 'snapshot-sign', at, no_rev)
		assert d.is_element() && (d.element()).name == 'permit', 'an operator snapshot-sign row permits the class at ${at}: ${d}'
	}
	whole := sa_decide(mut c, 'snapshot-sign')
	assert whole.is_element() && (whole.element()).name == 'deny', 'a sliced row does not cover an unsliced request: ${whole}'
	other := sx_pep_decide(mut c, 'snapshot-sign', '/orders', no_rev)
	assert other.is_element() && (other.element()).name == 'deny', 'nor a sibling slice: ${other}'
	rd := sx_pep_decide(mut c, 'read', '/ledger', no_rev)
	assert rd.is_element() && (rd.element()).name == 'deny', 'snapshot-sign grants no read: ${rd}'
}

// store-auth-019: the offline mint (`cx store-mint-principal --caps`) checks
// against the SAME list, so it accepts every §6.1 class and quotes the seven
// back on a refusal — a stanza the mint prints can never name a class the
// daemon refuses, nor refuse one the daemon accepts.
fn test_store_auth_019_the_mint_accepts_the_six_one_classes() {
	caps_set_all()
	for c in sa_six_one_classes {
		svc_check_grant_caps([c]) or { assert false, 'the mint accepts ${c}: ${err.msg()}' }
	}
	svc_check_grant_caps(sa_six_one_classes) or {
		assert false, 'the mint accepts all seven on one row: ${err.msg()}'
	}
	svc_check_grant_caps(['read', 'sudo']) or {
		assert err.msg().contains('unknown capability "sudo"'), 'the class is named: ${err.msg()}'
		assert err.msg().contains(sa_six_one_classes.join(' ')), 'the refusal quotes the seven: ${err.msg()}'
		return
	}
	assert false, 'an unknown class must be refused by the mint'
}
