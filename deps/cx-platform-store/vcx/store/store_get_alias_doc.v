@[has_globals]
module store

import code { is_err_value, mk_err, render_canonical }
import cx

// store_get_alias_doc.v — `[$store:get-alias-doc S NAME]` (store.md §6.2;
// cx-platform-store#61): the document the alias NAME names — what
// `[$store:get-doc S [$store:get-alias S NAME]]` answers — or absence `()`
// when NAME is unbound. On a cx-store:// handle it is ONE round trip: the
// store wire's `get` takes `alias=` in place of `hash=` and the daemon
// resolves it (xsp_store_profile.md), the reply naming the address it read,
// which the client checks the text against as `get-doc` does. Every other
// handle answers the two calls.
fn store_get_alias_doc(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: get-alias-doc takes a store and an alias name')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	name := store_arg_str(args[1]) or { return none }
	if store_remote_active(ms) && ms.remote.scheme in ['cx-store', 'cx-store+xsp'] {
		r, hash, gerr, gok, present := xsp_client_get_alias_reply(ms.remote, name)
		if !gok {
			return gerr
		}
		if !present {
			return store_empty() // the daemon's asserted miss: absence (§9.1.2)
		}
		return gad_wire_reply(r, hash)
	}
	ar := store_stdlib_builtin_inner('store-get-alias', [args[0], args[1]]) or { return none }
	if is_err_value(ar) || !ar.is_scalar_node() {
		return ar
	}
	return store_stdlib_builtin_inner('store-get-doc', [args[0], ar])
}

// gad_text_parses counts the parses of a wire read's document text in
// gad_wire_doc (cx-platform-store#61: the text was parsed once for the
// value and once more inside the integrity rehash; store_get_alias_doc_onehash_test.v)
__global (
	gad_text_parses u64
	// gad_lane_answers counts the wire reads answered from the reply's decoded tree by the node
	// lane (gad_wire_reply; store_get_alias_doc_lane_test.v)
	gad_lane_answers u64
)

// gad_wire_reply answers a wire get-alias-doc's document from the daemon's reply `r` for the
// address `hash` (cx-platform-store#61): a `[doc … present=true [body::bytes …]]` reply whose
// body decodes to ONE element in the node lane's class (store_render_exact) is checked against
// the address from that tree (store_node_hash answers the text lane's address, byte for byte)
// and answered as the tree — no render_canonical, no parse, no second emit; the tree is the
// daemon's parse of the stored text carried through ast_bin, the tree the text path parses back.
// Every other reply (a body outside the class, an address the lane does not reach, the
// tombstone, absence) answers through the text path, from the body already decoded.
fn gad_wire_reply(r cx.Node, hash string) cx.Node {
	if r.is_element() {
		re := r.element()
		if re.name == 'doc' && sw_attr(re, 'present') == 'true' {
			if body := sx_bytes_child(re, 'body') {
				doc := cx.bin_to_doc(body) or {
					return mk_err('cx-err:CXER1120', 'E_STORE_INTEGRITY_MISMATCH: undecodable doc at ${hash}')
				}
				if doc.elements.len == 1 {
					root := doc.elements[0]
					if h := store_node_hash(root) {
						if h == hash {
							if store_counting {
								gad_lane_answers++
							}
							return root
						}
					}
				}
				mut parts := []string{cap: doc.elements.len}
				for el in doc.elements {
					parts << render_canonical(el)
				}
				return gad_wire_doc(hash, parts.join('\n'))
			}
		}
	}
	text, err, ok := xsp_client_get_reply(r, hash)
	if !ok {
		return err
	}
	return gad_wire_doc(hash, text)
}

// gad_wire_doc answers a wire get-alias-doc's document from the reply's
// text and the address the daemon read: the [erased …] tombstone verbatim
// (§7b.1), else the document after its text rehashes to that address.
fn gad_wire_doc(hash string, text string) cx.Node {
	// one parse answers the address and the document (cx_text_hash_doc,
	// cx-core-data#70); its tree is the text's parse, never a rewrite
	if store_counting {
		gad_text_parses++
	}
	rehash, mut parsed := cx.cx_text_hash_doc(text) or {
		return mk_err('cx-err:CXER1120', 'E_STORE_INTEGRITY_MISMATCH: undecodable doc at ${hash}')
	}
	if parsed.elements.len == 0 {
		return mk_err('cx-err:CXER1120', 'E_STORE_INTEGRITY_MISMATCH: empty doc at ${hash}')
	}
	// cx-core-code#422 S6: the tree is cx.parse_view's (its strings views of `text`, unterminated)
	// and it goes to the program, which keeps it and hands its values to C: it owns its strings
	// first (a tree that holds no source is left alone)
	cx.doc_own(mut parsed)
	root := parsed.elements[0]
	if root.is_element() && root.element().name == 'erased' && root.element().attr('hash') == hash {
		return root // §7b.1: the lawful-shred tombstone, verbatim
	}
	if rehash != hash {
		return mk_err('cx-err:CXER1120',
			'E_STORE_INTEGRITY_MISMATCH: stored ${hash} rehashes to ${rehash}')
	}
	return root
}
