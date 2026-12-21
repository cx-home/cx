module code

import cx
import encoding.base58
import crypto.ed25519
import crypto.sha256

// stdlib_vc.v — native primitives backing the cx-stdlib/vc module
// (spec/03-approved/stdlib/vc.md). A verifiable credential IS a portable, signed,
// attenuating §22.2 delegation (xap.md R9): the decentralized way to carry
// authority between DIDs, verifiable offline against the issuer's DID with no
// callback. The PEP (§22.3) and N-TRUST-1 are unchanged — vc is the transport.
//
// Signing payload = render_canonical(credential-without-proof) (the lossless,
// deterministic CX canonical form), signed with the issuer's Ed25519 key.
// Reuses this module's own helpers (arg_*/mk_err, crypto_* node builders,
// mk_elem/mk_attr/map_get_node, render_canonical) — siblings in `module code`
// rather than an import since RS-14 moved the four pure verbs into Ring 1.
// The two verbs that wrote to a journal — `revoke` and `revoked-set` — left
// for `cx-platform/vc-revocation` (vcx/platform/stdlib_vc_revocation.v), which
// is the whole of what kept this file above the rings.

// CXER codes per spec/03-approved/stdlib/vc.md §8.
const vc_err_key   = 'cx-err:CXER-VC-KEY-INVALID'
const vc_err_claim = 'cx-err:CXER-VC-CLAIM-INVALID'

// ── helpers ───────────────────────────────────────────────────────────────

pub fn vc_find_child(e cx.Element, name string) ?cx.Element {
	for it in e.items {
		if it.is_element() {
			if it.element_head().name == name {
				return *it.element()
			}
		}
	}
	return none
}

pub fn vc_child_text(e cx.Element, name string) ?string {
	c := vc_find_child(e, name) or { return none }
	if c.items.len == 0 {
		return none
	}
	// A freshly ISSUED credential carries ScalarNode strings, but a PARSED one
	// (file, store, wire — the offline-portability path every committed VC
	// takes) carries barewords as TextNodes and dates as typed scalars.
	// Accepting only ScalarNode-strings made every round-tripped VC verify as
	// "malformed" while the same claim verified fresh — VCs must verify
	// offline by construction, so extract the text of whatever node shape the
	// parser produced.
	first := c.items[0]
	match first.kind() {
		.scalar_node {
			return cx.scalar_value_str_public(first.scalar_value())
		}
		.text_node {
			return first.text_node().value
		}
		else {
			return none
		}
	}
}

// vc_strip_proof returns the credential element with any `proof` child removed
// — the exact subject of the signature.
fn vc_strip_proof(e cx.Element) cx.Element {
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			if it.element_head().name == 'proof' {
				continue
			}
		}
		items << it
	}
	return cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	}
}

fn vc_status(s string) cx.Node {
	return mk_elem('vc-verification', [mk_attr('status', s)], [])
}

fn vc_status_full(s string, id string, issuer string) cx.Node {
	return mk_elem('vc-verification', [
		mk_attr('status', s),
		mk_attr('id', id),
		mk_attr('issuer', issuer),
	], [])
}

// vc_is_revoked accepts opts.revoked as a scalar id, a sequence of ids, or a
// [revoked-set [id …]] fold (the output of revoked-set).
// vc_text_of extracts text from a node however the tree was built — string
// scalars from constructed docs, atom scalars / text nodes from parsed ones
// (the §5.1 round-trip: VC content read back from a registry file).
pub fn vc_text_of(n cx.Node) ?string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_node().value)
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	return none
}

fn vc_is_revoked(opts cx.Node, id string) bool {
	// cx-examples#249: a sequence or array of ids may be a cx.ArrayNode
	r := arr_marker_view(map_get_node(opts, 'revoked') or { return false })
	if s := vc_text_of(r) {
		return s == id
	}
	if r.is_element() {
		for it in r.element().items {
			if s := vc_text_of(it) {
				if s == id {
					return true
				}
			} else if it.is_element() {
				// [id "…"] inside a [revoked-set …]
				if it.element().items.len > 0 {
					if s := vc_text_of(it.element().items[0]) {
						if s == id {
							return true
						}
					}
				}
			}
		}
	}
	return false
}

// vc_build_unsigned assembles the credential element WITHOUT a proof, in a
// fixed field order so issue and verify canonicalize identically.
fn vc_build_unsigned(id string, issuer string, subject string, claim cx.Node, opts cx.Node) cx.Element {
	mut items := []cx.Node{}
	items << mk_elem('issuer', [], [crypto_string_node(issuer)])
	items << mk_elem('subject', [], [crypto_string_node(subject)])
	if n := map_get_node(opts, 'issued-at') {
		items << mk_elem('issued-at', [], [n])
	}
	if n := map_get_node(opts, 'expires') {
		items << mk_elem('expires', [], [n])
	}
	items << mk_elem('claim', [], [claim])
	return cx.Element{
		name:  'vc'
		attrs: [mk_attr('id', id)]
		items: items
	}
}

// vc_do_verify is the shared verification routine behind `verify` and `valid`.
pub fn vc_do_verify(args []cx.Node) cx.Node {
	if args.len < 2 {
		return vc_status('malformed')
	}
	vc_node := args[0]
	now := arg_string(args[1]) or { return vc_status('malformed') }
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	if !vc_node.is_element() {
		return vc_status('malformed')
	}
	e := vc_node.element()
	id := el_attr_str(e, 'id')
	issuer := vc_child_text(e, 'issuer') or { return vc_status('malformed') }
	proof := vc_find_child(e, 'proof') or { return vc_status('malformed') }
	// I1 stream 19 (L36/#702): the verifier READS the proof suite and
	// FAILS CLOSED on anything the registry does not verify — it
	// previously ignored `type=` and attempted ed25519 regardless.
	proof_type := el_attr_str(proof, 'type')
	// The signer emits the W3C `Ed25519Signature2020` spelling; the registry
	// key is the bare suite name. An ABSENT type= is NOT defaulted: a
	// stripped suite tag over a still-valid signature is the L36 downgrade
	// attack (crypto_agility §1.4, #691 §10) — '' falls through to the gate
	// and fails closed as :unsupported-suite.
	suite := match proof_type {
		'Ed25519Signature2020', 'ed25519-2020' { 'ed25519' }
		else { proof_type }
	}
	cx.cx_suite_verify_gate(suite) or { return vc_status('unsupported-suite') }
	sig_mb := vc_child_text(proof, 'signature') or { return vc_status('malformed') }
	if !sig_mb.starts_with('z') {
		return vc_status('bad-signature')
	}
	sig := base58.decode_bytes(sig_mb[1..].bytes()) or { return vc_status('bad-signature') }
	// did:key issuer ⇒ offline key recovery; did:web ⇒ resolve first (malformed here).
	key := did_key_bytes(issuer) or { return vc_status('malformed') }
	if sig.len != 64 {
		return vc_status('bad-signature')
	}
	canon := render_canonical(cx.mk_element(vc_strip_proof(e)))
	ok := ed25519.verify(ed25519.PublicKey(key), canon.bytes(), sig) or {
		return vc_status('bad-signature')
	}
	if !ok {
		return vc_status('bad-signature')
	}
	// validity window (ISO-8601 UTC lexical comparison)
	if ia := vc_child_text(e, 'issued-at') {
		if now < ia {
			return vc_status('not-yet-valid')
		}
	}
	if ex := vc_child_text(e, 'expires') {
		if now > ex {
			return vc_status('expired')
		}
	}
	if vc_is_revoked(opts, id) {
		return vc_status('revoked')
	}
	return vc_status_full('valid', id, issuer)
}

// ── options key sets (README §4.1; cx-private#1812 section 1, case vc-020;
//    RULED: GAPS-1) ─────────────────────────────────────────────────────────
// An options map's key set is closed: `issue` reads `id`, `issued-at`,
// `expires` (vc_build_unsigned); `verify` / `valid` read `revoked`
// (vc_is_revoked); `present` reads nothing — its v1 is the passthrough
// envelope (§3), so a holder-binding key handed to it would be dropped
// silently and is refused instead. A key outside the set is refused under
// `cx-err:CXER0100` (the module has no options-error code). Both spellings
// map_get_node reads are checked: the `{…}` map and the `[map …]` element.
// Checked here, at the cx-facing dispatch; vc_do_verify called from V
// (session, store, xap) is not re-read.
fn vc_opts_gate(name string, args []cx.Node) ?cx.Node {
	match name {
		'vc-issue' {
			return vc_opts_at(args, 4, 'issue', ['id', 'issued-at', 'expires'])
		}
		'vc-verify' {
			return vc_opts_at(args, 2, 'verify', ['revoked'])
		}
		'vc-valid' {
			return vc_opts_at(args, 2, 'valid', ['revoked'])
		}
		'vc-present' {
			return vc_opts_at(args, 1, 'present', []string{})
		}
		else {
			return none
		}
	}
}

fn vc_opts_at(args []cx.Node, idx int, verb string, allowed []string) ?cx.Node {
	if idx >= args.len {
		return none
	}
	return opts_refuse_unknown('[\$vc:${verb}]', 'cx-err:CXER0100', args[idx], allowed)
}

pub fn vc_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if e := vc_opts_gate(name, args) {
		return e
	}
	match name {
		'vc-issue' {
			if args.len < 4 {
				return none
			}
			issuer := arg_string(args[0]) or { return none }
			issuer_key := arg_bytes(args[1]) or { return none }
			subject := arg_string(args[2]) or { return none }
			claim := args[3]
			opts := if args.len > 4 { args[4] } else { cx.mk_empty_map() }
			if issuer_key.len != 32 {
				return mk_err(vc_err_key, 'vc/issue: Ed25519 seed must be 32 bytes, got ${issuer_key.len}')
			}
			if !claim.is_element() || (claim.element()).name != 'delegation' {
				return mk_err(vc_err_claim, 'vc/issue: claim must be a [delegation …] (§22.2)')
			}
			default_id := 'urn:vc:' + sha256.sum(render_canonical(claim).bytes()).hex()[..32]
			id := if s := map_get_node(opts, 'id') {
				arg_string(s) or { default_id }
			} else {
				default_id
			}
			unsigned := vc_build_unsigned(id, issuer, subject, claim, opts)
			canon := render_canonical(cx.mk_element(unsigned))
			priv := ed25519.new_key_from_seed(issuer_key)
			sig := priv.sign(canon.bytes()) or {
				return mk_err(vc_err_key, 'vc/issue: signing failed')
			}
			sig_mb := 'z' + base58.encode_bytes(sig).bytestr()
			proof := mk_elem('proof', [mk_attr('type', 'Ed25519Signature2020')], [
				mk_elem('verification-method', [], [crypto_string_node(issuer + '#' +
					issuer.all_after_last(':'))]),
				mk_elem('signature', [], [crypto_string_node(sig_mb)]),
			])
			mut full := unsigned.items.clone()
			full << proof
			return cx.mk_element(cx.Element{
				name:  'vc'
				attrs: unsigned.attrs
				items: full
			})
		}
		'vc-verify' {
			return vc_do_verify(args)
		}
		'vc-valid' {
			res := vc_do_verify(args)
			if res.is_element() {
				return crypto_bool_node(el_attr_str(res.element(), 'status') == 'valid')
			}
			return crypto_bool_node(false)
		}
		'vc-present' {
			if args.len < 1 {
				return none
			}
			// v1: a [vp …] presentation envelope (holder proof-of-possession later).
			return mk_elem('vp', [], [args[0]])
		}
		else {
			return none
		}
	}
	return none
}
