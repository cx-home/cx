module code

import cx
import encoding.base58
import crypto.ed25519

// stdlib_did.v — native primitives backing the cx-stdlib/did module
// (spec/03-approved/stdlib/did.md). DIDs are the decentralized identity source named in
// xap.md §22.1 (R9): a DID identifies a principal. did:key and did:peer are
// self-describing and resolved entirely OFFLINE, which is the whole of this
// file: RS-14 moved it into Ring 1 and left the ONE verb that dials —
// `resolve` of a `did:web` — above the rings as `cx-platform/did-web`
// (vcx/platform/stdlib_did_web.v). `[$did:resolve]` on a `did:web` here
// refuses by name and says where the resolver lives.
//
// Bodies in /stdlib/did.cx call these primitives under unique `did-*` names.
// Reuses this module's own helpers (arg_bytes/arg_string/mk_err from
// bytes+eval, crypto_string_node/crypto_bytes_node/crypto_bool_node from
// crypto, mk_elem/mk_attr from the node accessors), which are siblings in
// `module code` rather than an import now.

// CXER codes per spec/03-approved/stdlib/did.md §8 (symbolic, matching xap.md's
// CXER-UNAUTHORIZED style for the trust stack).
pub const did_err_malformed     = 'cx-err:CXER-DID-MALFORMED'
pub const did_err_method_unsup  = 'cx-err:CXER-DID-METHOD-UNSUPPORTED'
const did_err_not_self_desc = 'cx-err:CXER-DID-NOT-SELF-DESCRIBING'
pub const did_err_doc_mismatch  = 'cx-err:CXER-DID-DOC-MISMATCH'
// #740: reaching the document is a different failure from the document
// being wrong about itself. DOC-MISMATCH is spec'd for "resolved did:web
// document id != the requested DID" (did.md §8) and was being raised when
// no document had been fetched at all — a capability denial, a non-2xx
// status, an unreachable host. RESOLVE-FAILED covers those.
pub const did_err_resolve_failed = 'cx-err:CXER-DID-RESOLVE-FAILED'
const did_err_key_unsup     = 'cx-err:CXER-DID-KEY-UNSUPPORTED'
// RS-14: `resolve` is a Ring-1 verb over the self-describing methods. A
// `did:web` needs a network fetch, which is `cx-platform/did-web`'s, and
// the refusal names it rather than leaving a Ring-1 module with a verb that
// resolves only when the platform module happens to be linked.
const did_err_web_elsewhere = 'cx-err:CXER-DID-WEB-ELSEWHERE'

// Ed25519 multicodec prefix (unsigned-varint 0xed 0x01) for did:key (§2.1).
const did_ed25519_multicodec = [u8(0xed), u8(0x01)]

pub struct DidParts {
pub:
	method string
	id     string // method-specific identifier (everything after `did:<method>:`)
}

// did_split decomposes `did:<method>:<id>`; the id may itself contain ':'
// (did:web path segments).
pub fn did_split(s string) ?DidParts {
	if !s.starts_with('did:') {
		return none
	}
	rest := s[4..]
	idx := rest.index(':') or { return none }
	method := rest[..idx]
	id := rest[idx + 1..]
	if method == '' || id == '' {
		return none
	}
	return DidParts{
		method: method
		id:     id
	}
}

// did_self_desc_mb returns the `z<base58btc>` multibase key identifier for a
// SELF-DESCRIBING DID — did:key (id = `z…`) or did:peer numalgo-0 (id = `0z…`,
// xap_identity_model §1: the same multicodec/multibase encoding as did:key with
// a `0` numalgo prefix; it is resolved by the SAME offline synthesis and
// differs only in its usage contract — a pairwise DID never published). Errors
// for methods that need the network (did:web).
pub fn did_self_desc_mb(parts DidParts) !string {
	match parts.method {
		'key' {
			if !parts.id.starts_with('z') {
				return error(did_err_malformed)
			}
			return parts.id
		}
		'peer' {
			// v1 supports numalgo-0 only: `did:peer:0z…`.
			if !parts.id.starts_with('0z') {
				return error(did_err_method_unsup)
			}
			return parts.id[1..] // strip the '0' numalgo prefix → `z…`
		}
		else {
			return error(did_err_not_self_desc)
		}
	}
}

// did_key_bytes recovers the 32-byte Ed25519 public key from a self-describing
// DID (did:key or did:peer:0).
pub fn did_key_bytes(s string) !([]u8) {
	parts := did_split(s) or { return error(did_err_malformed) }
	mb := did_self_desc_mb(parts)!
	decoded := base58.decode_bytes(mb[1..].bytes()) or { return error(did_err_malformed) }
	if decoded.len != 34 || decoded[0] != did_ed25519_multicodec[0]
		|| decoded[1] != did_ed25519_multicodec[1] {
		return error(did_err_key_unsup)
	}
	return decoded[2..].clone()
}

// did_key_document synthesizes the DID Document for a did:key — fully offline
// (§4). `mb` is the multibase identifier (parts.id, including the leading 'z').
pub fn did_key_document(did string, mb string) cx.Node {
	frag := did + '#' + mb
	vm := mk_elem('vm', [
		mk_attr('id', frag),
		mk_attr('type', 'Ed25519VerificationKey2020'),
		mk_attr('controller', did),
		mk_attr('public-key-multibase', mb),
	], [])
	return mk_elem('did-document', [], [
		mk_elem('id', [], [crypto_string_node(did)]),
		mk_elem('verification-method', [], [vm]),
		mk_elem('authentication', [], [crypto_string_node(frag)]),
		mk_elem('assertion-method', [], [crypto_string_node(frag)]),
	])
}

// did_key_from_seed derives the did:key identifier for a 32-byte Ed25519
// seed (the offline-resolvable identity form the store client + gRPC edge
// use). Pure; the inverse of did_key_bytes for keys this process holds.
pub fn did_key_from_seed(seed []u8) !string {
	if seed.len != 32 {
		return error('seed must be 32 bytes, got ${seed.len}')
	}
	priv := ed25519.new_key_from_seed(seed)
	pubkey := []u8(priv.public_key())
	mut prefixed := []u8{cap: 34}
	prefixed << did_ed25519_multicodec
	prefixed << pubkey
	return 'did:key:z' + base58.encode_bytes(prefixed).bytestr()
}

pub fn did_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'did-key-create' {
			if args.len != 1 {
				return none
			}
			pubkey := arg_bytes(args[0]) or { return none }
			if pubkey.len != 32 {
				return mk_err(did_err_key_unsup, 'did/key-create: Ed25519 public key must be 32 bytes, got ${pubkey.len}')
			}
			mut prefixed := []u8{cap: 34}
			prefixed << did_ed25519_multicodec
			prefixed << pubkey
			mb := 'z' + base58.encode_bytes(prefixed).bytestr()
			return crypto_string_node('did:key:' + mb)
		}
		'did-peer-create' {
			// did:peer numalgo-0 (§1): same ed25519 multibase as did:key, with a
			// `0` numalgo prefix. Pairwise identity — never published.
			if args.len != 1 {
				return none
			}
			pubkey := arg_bytes(args[0]) or { return none }
			if pubkey.len != 32 {
				return mk_err(did_err_key_unsup, 'did/peer-create: Ed25519 public key must be 32 bytes, got ${pubkey.len}')
			}
			mut prefixed := []u8{cap: 34}
			prefixed << did_ed25519_multicodec
			prefixed << pubkey
			mb := 'z' + base58.encode_bytes(prefixed).bytestr()
			return crypto_string_node('did:peer:0' + mb)
		}
		'did-parse' {
			if args.len != 1 {
				return none
			}
			s := arg_string(args[0]) or { return none }
			parts := did_split(s) or {
				return mk_err(did_err_malformed, 'did/parse: not a valid DID: ${s}')
			}
			return mk_elem('did', [
				mk_attr('method', parts.method),
				mk_attr('id', parts.id),
				mk_attr('raw', s),
			], [])
		}
		'did-method' {
			if args.len != 1 {
				return none
			}
			s := arg_string(args[0]) or { return none }
			parts := did_split(s) or {
				return mk_err(did_err_malformed, 'did/method: not a valid DID: ${s}')
			}
			return crypto_string_node(parts.method)
		}
		'did-key-of' {
			if args.len != 1 {
				return none
			}
			s := arg_string(args[0]) or { return none }
			kb := did_key_bytes(s) or {
				return mk_err(err.msg(), 'did/key-of: ${err.msg()} for ${s}')
			}
			return crypto_bytes_node(kb)
		}
		'did-document' {
			if args.len != 1 {
				return none
			}
			s := arg_string(args[0]) or { return none }
			parts := did_split(s) or {
				return mk_err(did_err_malformed, 'did/document: not a valid DID: ${s}')
			}
			mb := did_self_desc_mb(parts) or {
				return mk_err(err.msg(), 'did/document: ${parts.method} is not self-describing — use resolve')
			}
			// validate the key decodes before synthesizing
			did_key_bytes(s) or { return mk_err(err.msg(), 'did/document: ${err.msg()}') }
			return did_key_document(s, mb)
		}
		'did-verify-control' {
			if args.len != 3 {
				return none
			}
			s := arg_string(args[0]) or { return none }
			challenge := arg_bytes(args[1]) or { return none }
			sig := arg_bytes(args[2]) or { return none }
			kb := did_key_bytes(s) or {
				return mk_err(err.msg(), 'did/verify-control: ${err.msg()}')
			}
			if sig.len != 64 {
				return crypto_bool_node(false)
			}
			ok := ed25519.verify(ed25519.PublicKey(kb), challenge, sig) or {
				return crypto_bool_node(false)
			}
			return crypto_bool_node(ok)
		}
		'did-resolve' {
			if args.len < 1 {
				return none
			}
			// README §4.1 (RULED: GAPS-1; cx-private#1812, case did-026): the
			// options key set is closed, and `resolve` reads no key — the
			// self-describing methods need none and did:web is refused
			// (RS-14). A key handed to it would be dropped silently; it is
			// refused by name under `cx-err:CXER0100` instead (either spelling
			// of the map, `{…}` or `[map …]`).
			if args.len > 1 {
				no_keys := []string{}
				if e := opts_refuse_unknown('[\$did:resolve]', 'cx-err:CXER0100', args[1], no_keys) {
					return e
				}
			}
			s := arg_string(args[0]) or { return none }
			parts := did_split(s) or {
				return mk_err(did_err_malformed, 'did/resolve: not a valid DID: ${s}')
			}
			match parts.method {
				'key', 'peer' {
					mb := did_self_desc_mb(parts) or {
						return mk_err(err.msg(), 'did/resolve: ${err.msg()}')
					}
					did_key_bytes(s) or { return mk_err(err.msg(), 'did/resolve: ${err.msg()}') }
					return did_key_document(s, mb)
				}
				'web' {
					return mk_err(did_err_web_elsewhere,
						'did/resolve: did:web resolution dials the network and is not part of Ring-1 `cx-stdlib/did` — use [?lib \'cx-platform/did-web\'] and [\$did-web:resolve ${s}] (RULED: RS-14)')
				}
				else {
					return mk_err(did_err_method_unsup, 'did/resolve: unsupported method ${parts.method}')
				}
			}
		}
		else {
			return none
		}
	}
	return none
}
