module xap

import identity {
	// cx-platform-identity, vcx/identity/ (module identity) since identity's split (RULED: RS-24)
	session_attach_xsp_impl,
	session_kv,
}

import cxnet
import code {
	MatchEnv,
	arg_bytes,
	bytes_node,
	crypto_random_octets,
	crypto_string_node,
	did_key_bytes,
	invoke_closure,
	load_module,
	register_module_members,
	secret_consume,
	el_attr_str,
	mk_attr,
	mk_err,
	render_canonical,
	x25519_clamp,
	x25519_scalar_base_mult,
	xsp_stdlib_builtin,
	xsp_auth_child_text,
}
import xsp {
	xsp_auth_stdlib_builtin,
	xsp_auth_ct_eq,
	xsp_auth_child_bytes,
	xsp_auth_derive,
	xsp_auth_proof_bytes,
	xsp_auth_seed_bytes,
}

// stdlib_xap_host_auth_notd_wasm32_emcc.v — the deployment host's auth layer
// (identity model §4.12, issue #394): an [host-auth] block in the deployment
// document turns [$xap:host] into the XSP-AUTH responder.
//
//   [host-auth
//     [identity did="did:key:…" seed-env="CX_XAP_HOST_SEED"]
//     [policy mode="mutual"]                 ; or mode="floor" floor="dev" role="guest"
//     [principals [principal did="…" role="helm"]*]
//     [public [route "/"] [route "/static/"]*]]
//
// Absent block ⇒ the host behaves byte-for-byte as before (the xap.md §22.1
// dev-floor — the N-IMPL-1 one-seam promise). Present ⇒
//   POST /attach carries the XSP-AUTH M1–M4 handshake as stream-0 frames
//   (base64 of the XSP v1 encoding — the same codec the envelope=xsp intent
//   path speaks), terminating in [$session:attach-xsp];
//   every non-[public] request must carry XSP-Channel/-Counter/-Proof and
//   verify against the handshake-derived k_proof_i (§4.8 rule 2, strict
//   counter monotonicity, atomic verify-and-advance);
//   the committing actor of an admitted intent is the channel's session
//   principal via [$xsp-auth:frame-check] — claimed author=/role= demoted to
//   checked labels, the resolve-actor adapter hook not consulted.
//
// No new trust primitive: everything here composes the shipped xsp-auth
// calculus + session attach; the PEP stays the single enforcement point.
// Compiles only on the native build, like the host it extends.

import cx
import os
import sync
import time
import crypto.ed25519
import encoding.base64
import encoding.hex

// one handshake awaiting its M3, keyed by chan-id (§4.5 — the
// non-connection locator; both sides can derive it after M1/M2).
struct XapHostAuthPend {
	m1        cx.Element
	m2        cx.Element
	eph_priv  []u8
	proof_key []u8
	created   i64
}

// one established channel: the §4.8 rule-2 verification state.
struct XapHostAuthChan {
mut:
	proof_key []u8
	counter   u64 // high-water; a request must carry counter > this
	principal string
	session   string
	features  string // the transcript-covered confirmed semantic features (xsp.md §5.0)
}

const xap_host_auth_pend_ttl = i64(60) // seconds; expired handshakes re-run
const xap_host_auth_pend_cap = 64

@[heap]
struct XapHostAuth {
mut:
	did     string   // the host's responder DID (offline-resolvable, or did:web with a handle-held key — XCO-5)
	seed    []u8     // its Ed25519 seed (from the [identity] seed-env), when not held by handle
	// RULED: XCO-3, XCO-5, SEC-1 — `[identity key=handle:<provider>/<path>]`:
	// the key is reached ONLY through cx-platform/secrets' seam, resolved for
	// the one operation that signs (an M2, an outbound M3, a step-ack), by the
	// identity driver registered under `id_prefix` over the booted `keystore`.
	key_handle string
	keystore   cx.Node
	id_prefix  string
	// the semantic features the host OFFERS inside the signed transcript
	// (xsp.md §5.0): `flow` exactly when it embeds a runner with an
	// `[on kind=intent …]` row — the counterparty half (RULED: XCO-3).
	offer   string
	mutual  bool     // policy mode=mutual (anonymous M3 refused)
	floor   string   // policy mode=floor: 'floor:<name>' — the anonymous principal
	tenant  string   // the deployment tenant every attach binds to
	public  []string // [public] routes served without a channel ('/x/' = prefix)
	mu      &sync.Mutex
	pending map[string]XapHostAuthPend
	chans   map[string]XapHostAuthChan
}

// the outcome of the per-request gate: pass with the channel's principal, or
// the wire refusal to send.
struct XapAuthAdmit {
	ok        bool
	resp      cxnet.WireResp
	principal string
	features  string // the channel's confirmed semantic features (RULED: XCO-3)
}

// ── boot: parse + fail-closed identity check + authority wiring ─────────────

// xap_host_auth_build parses a PRESENT [host-auth] block (the caller checks
// presence — absent means auth off, today's behavior verbatim). Any defect is
// a boot refusal (error), never a latent runtime denial.
fn xap_host_auth_build(ab cx.Element, tenant string) !&XapHostAuth {
	ident := xap_gc_child(ab, 'identity') or {
		return error('[host-auth] needs [identity did=… seed-env=…] — there is no anonymous responder (N-IDENT-2)')
	}
	did := el_attr_str(ident, 'did')
	seed_env := el_attr_str(ident, 'seed-env')
	key := el_attr_str(ident, 'key')
	// RULED: XCO-5 — a host may be did:web, its domain publishing the
	// document, when its key is held by handle through cx-platform/secrets
	// (SEC-1); an offline-resolvable DID may hold its key either way. The key
	// is resolved per operation, so nothing is read here: the identity driver
	// opens the keystore once the runtime exists (xap_host_identity_boot).
	if did != '' && key != '' {
		if seed_env != '' {
			return error('[host-auth identity] names both key= and seed-env= — the identity key is held one way: by handle (key=handle:<provider>/<path>, RULED: SEC-1) or by the seed variable')
		}
		if !key.starts_with('handle:') {
			return error('[host-auth identity] key="${key}" is not a handle — a deployment names its identity key `handle:<provider>/<path>` and never carries the value (secrets.md §1)')
		}
		if !did.starts_with('did:web:') {
			did_key_bytes(did) or {
				return error('[host-auth identity] did "${did}" is neither offline-resolvable (did:key/did:peer:0) nor a did:web (RULED: XCO-5)')
			}
		}
		mut hauth := &XapHostAuth{
			did:        did
			key_handle: key
			mutual:     true
			tenant:     tenant
			mu:         sync.new_mutex()
		}
		xap_host_auth_policy(ab, mut hauth)!
		return hauth
	}
	if did.starts_with('did:web:') {
		return error('[host-auth identity] did "${did}" is a did:web, whose key its identifier does not carry: a did:web host holds its key by handle, [identity did=… key=handle:<provider>/<path>] (RULED: XCO-5, SEC-1)')
	}
	if did == '' || seed_env == '' {
		return error('[host-auth identity] needs did= and either key=handle:… or seed-env=')
	}
	seed_hex := os.getenv(seed_env)
	if seed_hex == '' {
		return error('[host-auth identity] seed-env "${seed_env}" is unset')
	}
	seed := hex.decode(seed_hex) or {
		return error('[host-auth identity] seed-env "${seed_env}" is not hex: ${err.msg()}')
	}
	if seed.len != 32 {
		return error('[host-auth identity] seed must be a 32-byte Ed25519 seed (got ${seed.len} bytes)')
	}
	// the seed must re-derive the declared DID — a wrong env var refuses boot.
	declared := did_key_bytes(did) or {
		return error('[host-auth identity] did "${did}" is not offline-resolvable (did:key/did:peer:0 in v1)')
	}
	priv := ed25519.new_key_from_seed(seed)
	derived := []u8(priv.public_key())
	if !xsp_auth_ct_eq(declared, derived) {
		return error('[host-auth identity] seed-env "${seed_env}" does not derive did "${did}"')
	}
	mut auth := &XapHostAuth{
		did:    did
		seed:   seed
		mutual: true
		tenant: tenant
		mu:     sync.new_mutex()
	}
	xap_host_auth_policy(ab, mut auth)!
	return auth
}

// xap_host_auth_policy reads the [policy] and [public] rows onto a built
// auth object — the same whichever way the identity key is held.
fn xap_host_auth_policy(ab cx.Element, mut auth XapHostAuth) ! {
	if pol := xap_gc_child(ab, 'policy') {
		mode := el_attr_str(pol, 'mode')
		match mode {
			'', 'mutual' {}
			'floor' {
				fname := el_attr_str(pol, 'floor')
				frole := el_attr_str(pol, 'role')
				if fname == '' || frole == '' {
					return error('[host-auth policy mode=floor] needs floor= and role=')
				}
				auth.mutual = false
				// host-constructed prefix: never a bare name, so the floor can
				// never collide with the PEP's inherent-authority `principal:` kind.
				auth.floor = 'floor:${fname}'
			}
			else {
				return error('[host-auth policy] unknown mode "${mode}" (mutual|floor)')
			}
		}
	}
	if pb := xap_gc_child(ab, 'public') {
		for r in xap_gc_children(pb, 'route') {
			p := xd_text_content(r).trim_space()
			if p != '' {
				auth.public << p
			}
		}
	}
}

// ── the handle-held identity key (RULED: XCO-3, XCO-5, SEC-1) ───────────────
//
// The host reaches a handle-held key ONLY through cx-platform/secrets' one
// resolve seam, for ONE operation each time: the M2 signature of an attach it
// answers, the M3 of an outbound attach it makes, the signature of a step-ack
// it answers. The seam is a CX module's, so the host carries a small driver
// module of its own — the flow driver's shape — whose defs hand the resolved
// value straight to the operation that consumes it (xsp-auth's signing seed,
// `xap-host-sign`); the value never returns to V. The consumer module the
// deployment's `[authz]` must grant `secrets:resolve` over the handle is
// `cx-platform/xap`.
const xap_host_identity_src = "[?lib 'cx-platform/secrets' as=cxsecrets]
[?lib 'cx-platform/xsp-auth' as=cxauth]

[?def open scope=public impure [returns element] (\$xdoc)
  [\$cxsecrets:open \$xdoc {served: true}]]

[?def challenge scope=public impure [returns element] (\$ks \$handle::string \$m1 \$opts::map)
  [\$cxsecrets:with-resolved \$ks \$handle \"cx-platform/xap\" [?fn (\$k) [\$cxauth:challenge \$m1 [\$map-put \$opts \"key\" \$k]]]]]

[?def sign scope=public impure [returns any] (\$ks \$handle::string \$msg)
  [\$cxsecrets:with-resolved \$ks \$handle \"cx-platform/xap\" [?fn (\$k) [\$xap-host-sign \$k \$msg]]]]
"

// xap_host_identity_boot loads the identity driver and opens the keystore
// from the deployment's `[runtime [secrets …] [authz …]]` rows as a SERVED
// deployment (an `env` provider refuses, CXER7005 — secrets.md §9.2 (5)). An
// offline-resolvable DID's handle must re-derive it: a probe challenge is
// signed through the seam and verified under the DID's own key, so a wrong
// handle refuses boot rather than every attach. A did:web's key is its
// domain's to publish, and every peer checks it at attach (§3).
fn xap_host_identity_boot(mut auth XapHostAuth, xdoc cx.Element, rt_id int, mut env MatchEnv) ! {
	if auth.key_handle == '' {
		return
	}
	auth.id_prefix = 'xap-host-id-${rt_id}'
	mod := load_module(xap_host_identity_src, 'xap-host-identity:${rt_id}', mut env.state.module_table) or {
		return error('the host identity driver failed to load: ${err.msg()}')
	}
	register_module_members(mod, auth.id_prefix, none, mut env) or {
		return error('the host identity driver failed to register: ${err.msg()}')
	}
	open := xap_member('${auth.id_prefix}:open', env) or {
		return error('the host identity driver registered no open')
	}
	ks := invoke_closure(open, [cx.mk_element(xdoc)], mut env) or {
		return error('the keystore did not open: ${err.msg()}')
	}
	if xd_is_err(ks) {
		return error(render_canonical(ks).trim_space())
	}
	auth.keystore = ks
	declared := did_key_bytes(auth.did) or { return }
	eph_priv := crypto_random_octets(32) or { return error('entropy unavailable') }
	mut sk := eph_priv.clone()
	x25519_clamp(mut sk)
	nonce := crypto_random_octets(32) or { return error('entropy unavailable') }
	m1 := xsp_auth_stdlib_builtin('xsp-auth-hello', [cx.mk_map([
		session_kv('nonce', bytes_node(nonce)),
		session_kv('eph', bytes_node(x25519_scalar_base_mult(sk))),
		session_kv('endpoint', crypto_string_node('')),
	])]) or { return error('the identity probe could not build an M1') }
	m2 := xap_host_auth_challenge(mut auth, m1.element(), mut env)!
	probe := xsp_auth_stdlib_builtin('xsp-auth-prove', [m1, cx.mk_element(m2), cx.mk_map([
		session_kv('eph-priv', bytes_node(eph_priv)),
		session_kv('responder-key', bytes_node(declared)),
		session_kv('attach', cx.mk_element(cx.Element{ name: 'attach' })),
	])]) or { return error('the identity probe could not be verified') }
	if xd_is_err(probe) {
		return error('[host-auth identity] key="${auth.key_handle}" does not derive did "${auth.did}" — ${render_canonical(probe).trim_space()}')
	}
}

// xap_host_auth_challenge answers M2 for an M1: signed with the seed, or — a
// handle-held key — through the identity driver's `challenge`, the seam
// resolving the key for this one signature.
fn xap_host_auth_challenge(mut auth XapHostAuth, m1 cx.Element, mut env MatchEnv) !cx.Element {
	nonce := crypto_random_octets(32) or { return error('entropy unavailable') }
	eph_priv := crypto_random_octets(32) or { return error('entropy unavailable') }
	return xap_host_auth_challenge_with(mut auth, m1, nonce, eph_priv, mut env)
}

fn xap_host_auth_challenge_with(mut auth XapHostAuth, m1 cx.Element, nonce []u8, eph_priv []u8, mut env MatchEnv) !cx.Element {
	mut sk := eph_priv.clone()
	x25519_clamp(mut sk)
	eph_pub := x25519_scalar_base_mult(sk)
	base := [
		session_kv('did', crypto_string_node(auth.did)),
		session_kv('nonce', bytes_node(nonce)),
		session_kv('eph', bytes_node(eph_pub)),
		// §4.4a: the host's semantic token set, offered inside the signed
		// transcript. The xap host serves the XAP profile; its session
		// features negotiate per-surface below the profile — `flow` when it
		// embeds the counterparty half (RULED: XCO-3).
		session_kv('offer-profiles', crypto_string_node('xap')),
		session_kv('offer-features', crypto_string_node(auth.offer)),
	]
	mut m2 := cx.mk_element(cx.Element{})
	if auth.key_handle != '' {
		ch := xap_member('${auth.id_prefix}:challenge', env) or {
			return error('the host identity driver is not booted')
		}
		m2 = invoke_closure(ch, [auth.keystore, crypto_string_node(auth.key_handle),
			cx.mk_element(m1), cx.mk_map(base)], mut env) or {
			return error('challenge failed: ${err.msg()}')
		}
	} else {
		mut items := base.clone()
		items << session_kv('key', bytes_node(auth.seed))
		m2 = xsp_auth_stdlib_builtin('xsp-auth-challenge', [cx.mk_element(m1), cx.mk_map(items)]) or {
			return error('challenge failed')
		}
	}
	if xd_is_err(m2) || !m2.is_element() {
		return error(render_canonical(m2).trim_space())
	}
	return *m2.element()
}

// xap_host_sign_bytes signs bytes with the host's identity key — the seed, or
// the handle through the identity driver's `sign` (RULED: XCO-3): the one
// signature a step-ack this host answers carries.
fn xap_host_sign_bytes(mut auth XapHostAuth, msg []u8, mut env MatchEnv) ![]u8 {
	if auth.key_handle == '' {
		priv := ed25519.new_key_from_seed(auth.seed)
		return priv.sign(msg) or { return error('signing failed') }
	}
	sg := xap_member('${auth.id_prefix}:sign', env) or {
		return error('the host identity driver is not booted')
	}
	out := invoke_closure(sg, [auth.keystore, crypto_string_node(auth.key_handle), bytes_node(msg)], mut env) or {
		return error('signing failed: ${err.msg()}')
	}
	if xd_is_err(out) {
		return error(render_canonical(out).trim_space())
	}
	return arg_bytes(out) or { return error('the identity driver answered no signature') }
}

// xap_host_sign — `[$xap-host-sign KEY BYTES]`, the host identity driver's
// ONE module-internal primitive (the flow-perform precedent): Ed25519 over the
// bytes, the key a `[?secret]` CONSUMED here where it signs (cxdm.md §12.3,
// Letter 34.3) or plain bytes, a seed given as text read as its 64-hex-digit
// spelling (xsp_auth_seed_bytes). It answers the signature, never the key.
fn xap_host_sign(args []cx.Node) ?cx.Node {
	if args.len != 2 {
		return none
	}
	kn := secret_consume(args[0]) or { args[0] }
	kb := arg_bytes(kn) or { return none }
	seed := xsp_auth_seed_bytes(kb)
	if seed.len != 32 {
		return mk_err('cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: the identity key is not a 32-byte Ed25519 seed (got ${seed.len} bytes) — a handle-held seed is its 64 hex digits')
	}
	msg := arg_bytes(args[1]) or { return none }
	priv := ed25519.new_key_from_seed(seed)
	sig := priv.sign(msg) or {
		return mk_err('cx-err:CXER4907', 'E_XAP_FLOW_HOST_FAULT: signing failed')
	}
	return bytes_node(sig)
}

// xap_host_auth_wire compiles the [host-auth] authority map into runtime dials,
// mirroring xap_host_wire_dials: every [governance] grant that reaches a
// mapped principal's role= is dialed to the DID itself (the actor id IS the
// DID; its `did:` kind keeps it PEP-checked, never `principal:` inherent
// authority). The floor principal is wired the same way through its role.
fn xap_host_auth_wire(rt cx.Node, xdoc cx.Element, specs []cx.Node, auth &XapHostAuth) ! {
	ab := xap_gc_child(xdoc, 'host-auth') or { return }
	mut role_rank := map[string]f64{}
	for container in ['roles', 'principals'] {
		if rl := xap_gc_child(xdoc, container) {
			for r in xap_gc_children(rl, 'role') {
				rn := el_attr_str(r, 'name')
				if rn == '' || rn in role_rank {
					continue
				}
				role_rank[rn] = el_attr_str(r, 'rank').f64()
			}
		}
	}
	// actor id → its granted role, from [principals] rows + the floor policy.
	mut actor_role := map[string]string{}
	if ps := xap_gc_child(ab, 'principals') {
		for p in xap_gc_children(ps, 'principal') {
			pdid := el_attr_str(p, 'did')
			prole := el_attr_str(p, 'role')
			if pdid == '' || prole == '' {
				return error('[host-auth principals] rows need did= and role=')
			}
			if prole !in role_rank {
				return error('[host-auth principals] role "${prole}" is not in the deployment ladder')
			}
			actor_role[pdid] = prole
		}
	}
	if auth.floor != '' {
		if pol := xap_gc_child(ab, 'policy') {
			frole := el_attr_str(pol, 'role')
			if frole !in role_rank {
				return error('[host-auth policy mode=floor] role "${frole}" is not in the deployment ladder')
			}
			actor_role[auth.floor] = frole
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
			for aid, arole in actor_role {
				rank := role_rank[arole] or { 0.0 }
				if to == 'any' || rank >= need {
					xap_host_dial(rt, 'principal:vessel', aid, '${fname}/${verb}')
				}
			}
		}
	}
}

// ── the wire: frame codec glue ───────────────────────────────────────────────

// xap_host_auth_decode_msg unwraps a base64 stream-0 frame body into the
// xsp-auth payload element (xsp.md §4.1 — base64 for the text-only path).
fn xap_host_auth_decode_msg(raw_body string) ?cx.Element {
	bytes := base64.decode(raw_body.trim_space())
	if bytes.len == 0 {
		return none
	}
	frame := xsp_stdlib_builtin('xsp-decode', [bytes_node(bytes)]) or { return none }
	if xd_is_err(frame) || !frame.is_element() {
		return none
	}
	fe := frame.element()
	for it in fe.items {
		if it.is_element() && it.element().name == 'payload' {
			if it.element().items.len > 0 && it.element().items[0].is_element() {
				return *it.element().items[0].element()
			}
		}
	}
	return none
}

// xap_host_auth_encode_msg wraps a handshake reply as base64(frame(M)).
fn xap_host_auth_encode_msg(m cx.Node) ?string {
	frame := cx.Element{
		name:  'frame'
		attrs: [mk_attr('type', 'reply'), mk_attr('stream', '0')]
		items: [cx.mk_element(cx.Element{
			name:  'payload'
			items: [m]
		})]
	}
	wire := xsp_stdlib_builtin('xsp-encode', [cx.mk_element(frame)]) or { return none }
	b := arg_bytes(wire) or { return none }
	return base64.encode(b)
}

fn xap_host_auth_wire_err(status int, n cx.Node) cxnet.WireResp {
	return cxnet.WireResp{
		status:  status
		headers: [cxnet.WireHeader{
			name:  'Content-Type'
			value: 'application/cx; charset=utf-8'
		}]
		body:    render_canonical(n) + '\n'
	}
}

fn xap_host_auth_refuse(status int, ecode string, msg string) cxnet.WireResp {
	return xap_host_auth_wire_err(status, mk_err(ecode, msg))
}

// ── POST /attach: the responder side of XSP-AUTH over SSE+POST ──────────────

fn xap_host_attach(mut h XapHost, raw_body string, hdrs cxnet.XspReqHdrs, mut env MatchEnv) cxnet.WireResp {
	return xap_auth_attach(mut h.auth, raw_body, hdrs, mut env)
}

// xap_auth_attach is the handshake endpoint decoupled from XapHost (#839
// R7.2): [$xap:serve {auth: [host-auth …]}] runs the SAME M1–M4 attach the
// deployment host runs, over the same auth object.
fn xap_auth_attach(mut auth XapHostAuth, raw_body string, hdrs cxnet.XspReqHdrs, mut env MatchEnv) cxnet.WireResp {
	msg := xap_host_auth_decode_msg(raw_body) or {
		return xap_host_auth_refuse(400, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: /attach body must be a base64 XSP stream-0 frame carrying an [xsp-auth …] payload')
	}
	phase := el_attr_str(msg, 'phase')
	match phase {
		'hello' {
			return xap_host_attach_m1(mut auth, msg, mut env)
		}
		'prove' {
			return xap_host_attach_m3(mut auth, msg, hdrs)
		}
		else {
			return xap_host_auth_refuse(400, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: /attach expects phase=hello or phase=prove (got "${phase}")')
		}
	}
}

// M1 → M2: generate the responder nonce/ephemeral, sign — with the seed, or
// the handle-held key through the seam (RULED: XCO-3, XCO-5) — derive the
// §4.5 schedule, pend the handshake by chan-id.
fn xap_host_attach_m1(mut auth XapHostAuth, m1 cx.Element, mut env MatchEnv) cxnet.WireResp {
	nonce := crypto_random_octets(32) or {
		return xap_host_auth_refuse(500, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: entropy unavailable')
	}
	eph_priv := crypto_random_octets(32) or {
		return xap_host_auth_refuse(500, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: entropy unavailable')
	}
	m2e := xap_host_auth_challenge_with(mut auth, m1, nonce, eph_priv, mut env) or {
		return xap_host_auth_refuse(403, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: challenge failed: ${err.msg()}')
	}
	m2 := cx.mk_element(m2e)
	// derive the schedule now: chan-id keys the pending entry, proof-i is the
	// §4.8 rule-2 verification key once the channel establishes.
	i_eph := xsp_auth_child_bytes(m1, 'eph') or { []u8{} }
	i_nonce := xsp_auth_child_bytes(m1, 'nonce') or { []u8{} }
	keys := xsp_auth_derive(eph_priv, i_eph, i_nonce, nonce) or {
		return xap_host_auth_refuse(403, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: key derivation failed: ${err.msg()}')
	}
	chan_hex := keys.chan_id.hex()
	now := time.now().unix()
	auth.mu.lock()
	// prune expired handshakes; bound the table (eviction is silent — the
	// client simply re-runs the handshake).
	mut dead := []string{}
	for k, p in auth.pending {
		if now - p.created > xap_host_auth_pend_ttl {
			dead << k
		}
	}
	for k in dead {
		auth.pending.delete(k)
	}
	if auth.pending.len >= xap_host_auth_pend_cap {
		auth.mu.unlock()
		return xap_host_auth_refuse(429, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: too many pending handshakes')
	}
	auth.pending[chan_hex] = XapHostAuthPend{
		m1:        m1
		m2:        m2.element()
		eph_priv:  eph_priv
		proof_key: keys.proof_i
		created:   now
	}
	auth.mu.unlock()
	wire := xap_host_auth_encode_msg(m2) or {
		return xap_host_auth_refuse(500, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: frame encode failed')
	}
	return cxnet.WireResp{
		status:  200
		headers: [cxnet.WireHeader{
			name:  'Content-Type'
			value: 'text/plain; charset=utf-8'
		}, cxnet.WireHeader{
			name:  'XSP-Channel'
			value: chan_hex
		}]
		body:    wire
	}
}

// M3 → M4: verify via [$session:attach-xsp] (the full §4 verification — no
// second implementation), establish the session, move the channel to the
// established table, and reply with the session-spliced M4.
fn xap_host_attach_m3(mut auth XapHostAuth, m3 cx.Element, hdrs cxnet.XspReqHdrs) cxnet.WireResp {
	chan_hex := hdrs.channel.trim_space()
	if chan_hex == '' {
		return xap_host_auth_refuse(400, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: M3 needs the XSP-Channel header (the chan-id from M2)')
	}
	auth.mu.lock()
	pend := auth.pending[chan_hex] or {
		auth.mu.unlock()
		return xap_host_auth_refuse(403, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: no pending handshake for that channel (expired? re-run the handshake)')
	}
	auth.pending.delete(chan_hex)
	auth.mu.unlock()
	mut cfg_items := [
		session_kv('eph-priv', bytes_node(pend.eph_priv)),
		session_kv('tenant', crypto_string_node(auth.tenant)),
	]
	if auth.mutual {
		cfg_items << session_kv('require-mutual', crypto_string_node('true'))
	} else {
		cfg_items << session_kv('anonymous-floor', crypto_string_node(auth.floor))
	}
	cfg := cx.mk_map(cfg_items)
	attached := session_attach_xsp_impl([cx.mk_element(pend.m1), cx.mk_element(pend.m2), cx.mk_element(m3),
		cfg])
	if xd_is_err(attached) {
		// the exact CXER-XSP-AUTH-* / session err value, verbatim — fail-closed,
		// nothing binds (§8.6).
		return xap_host_auth_wire_err(403, attached)
	}
	ae := attached.element()
	mut session_id := ''
	mut m4 := cx.mk_element(cx.Element{ name: 'xsp-auth' })
	for it in ae.items {
		if it.is_element() {
			if it.element().name == 'session' {
				session_id = el_attr_str(it.element(), 'id')
			} else if it.element().name == 'confirm' && it.element().items.len > 0 {
				m4 = it.element().items[0]
			}
		}
	}
	// the proven principal: the authenticated initiator DID, or the floor.
	mut principal := xsp_auth_child_text(pend.m1, 'initiator') or { '' }
	if principal == '' {
		principal = auth.floor
	}
	// the transcript-covered confirmed features M4 carries (xsp.md §5.0): the
	// channel may carry a delegated intent only when `flow` is among them.
	mut features := ''
	if m4.is_element() {
		features = xsp_auth_child_text(m4.element(), 'confirmed-features') or { '' }
	}
	auth.mu.lock()
	auth.chans[chan_hex] = XapHostAuthChan{
		proof_key: pend.proof_key
		counter:   0
		principal: principal
		session:   session_id
		features:  features
	}
	auth.mu.unlock()
	wire := xap_host_auth_encode_msg(m4) or {
		return xap_host_auth_refuse(500, 'cx-err:CXER-XSP-AUTH-STATE', 'E_XAP_AUTH: frame encode failed')
	}
	return cxnet.WireResp{
		status:  200
		headers: [cxnet.WireHeader{
			name:  'Content-Type'
			value: 'text/plain; charset=utf-8'
		}]
		body:    wire
	}
}

// ── per-request enforcement (§4.8 rule 2) ────────────────────────────────────

fn xap_host_auth_public(auth &XapHostAuth, path string) bool {
	for p in auth.public {
		// A route longer than '/' and ending in '/' is a prefix ('/static/'
		// serves /static/…). Bare '/' is the root page — EXACT only; treating
		// it as a prefix would make every path public (it is a prefix of all).
		if p.len > 1 && p.ends_with('/') {
			if path.starts_with(p) {
				return true
			}
		} else if path == p {
			return true
		}
	}
	return false
}

// xap_host_auth_admit verifies the three headers against the channel state:
// proof = HMAC-SHA256(k_proof_i, counter-be8 ‖ sha256(raw body)) and strict
// counter monotonicity — verify-and-advance atomic under the registry lock.
// A GET proves the empty body. Every failure is the §4.10 proof error.
fn xap_host_auth_admit(mut h XapHost, hdrs cxnet.XspReqHdrs, raw_body string) XapAuthAdmit {
	return xap_auth_admit(mut h.auth, hdrs, raw_body)
}

// xap_auth_admit is the §4.8 rule-2 possession-proof check decoupled from
// XapHost (#839 R7.2) — serve and host verify identically.
fn xap_auth_admit(mut auth XapHostAuth, hdrs cxnet.XspReqHdrs, raw_body string) XapAuthAdmit {
	if hdrs.channel == '' || hdrs.counter == '' || hdrs.proof == '' {
		return xap_host_auth_deny('request needs XSP-Channel/-Counter/-Proof (attach first: POST /attach)')
	}
	counter := hdrs.counter.u64()
	if counter < 1 {
		return xap_host_auth_deny('counter must be a positive integer')
	}
	proof := base64.decode(hdrs.proof)
	if proof.len == 0 {
		return xap_host_auth_deny('proof must be base64')
	}
	auth.mu.lock()
	defer {
		auth.mu.unlock()
	}
	mut ch := auth.chans[hdrs.channel] or {
		return xap_host_auth_deny('unknown channel (expired? re-run the handshake)')
	}
	if counter <= ch.counter {
		return xap_host_auth_deny('replayed or reordered counter (§8.1)')
	}
	want := xsp_auth_proof_bytes(ch.proof_key, counter, raw_body.bytes()) or {
		return xap_host_auth_deny('proof computation failed')
	}
	if !xsp_auth_ct_eq(want, proof) {
		return xap_host_auth_deny('possession proof does not verify')
	}
	ch.counter = counter
	auth.chans[hdrs.channel] = ch
	return XapAuthAdmit{
		ok:        true
		principal: ch.principal
		features:  ch.features
	}
}

fn xap_host_auth_deny(msg string) XapAuthAdmit {
	return XapAuthAdmit{
		ok:   false
		resp: xap_host_auth_refuse(401, 'cx-err:CXER-XSP-AUTH-PROOF', 'E_XAP_AUTH: ${msg}')
	}
}
