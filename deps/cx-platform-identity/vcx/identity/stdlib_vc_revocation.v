module identity

import store
import code {
	bytes_int_node,
	crypto_string_node,
	el_attr_str,
	arg_string,
	mk_attr,
	mk_elem,
}

import cx

// stdlib_vc_revocation.v — the two vc verbs that WRITE (RULED: RS-14,
// ledger/rulings_2026_09_22_repo_split_followups.md; spec
// spec/03-approved/platform/vc-revocation.md).
//
// `issue` / `verify` / `valid` / `present` are signature arithmetic over CX
// values and resolve offline, so `cx-stdlib/vc` is Ring 1. Revocation is not:
// a revocation is a fact that must outlive the process and be visible to a
// second party, so it is an append to a journal and a fold over one — Ring 2
// by the membership test (cx_partition.md §10), and its own module rather
// than two verbs inside a Ring-1 one that resolve only when the platform
// module happens to be linked.
//
// `verify` and `valid` still take a `revoked:` set as DATA (vc.md §5): the
// Ring-1 half never learns a revocation by asking, it is told. This module is
// where that set comes from when the deployment keeps one.

// vc_revocation_stdlib_builtin — the `cx-platform/vc-revocation` dispatch
// family: `[$vc-revocation:revoke JOURNAL VC-ID OPTS]` appends the attributed
// `[revoke vc-id=…]` event, `[$vc-revocation:revoked-set JOURNAL]` folds the
// stream into the `[revoked-set …]` the Ring-1 verbs read.
pub fn vc_revocation_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'vc-revocation-revoke' {
			if args.len < 2 {
				return none
			}
			journal := args[0]
			vc_id := arg_string(args[1]) or { return none }
			// opts carries the journal attribution {actor, authority} — the
			// revoker must be attributed (journal forbids anonymous appends).
			attribution := if args.len > 2 {
				args[2]
			} else {
				cx.mk_empty_map()
			}
			event := mk_elem('revoke', [mk_attr('vc-id', vc_id)], [])
			return store.journal_stdlib_builtin('journal-append', [journal, event, attribution])
		}
		'vc-revocation-revoked-set' {
			if args.len < 1 {
				return none
			}
			journal := args[0]
			slice := store.journal_stdlib_builtin('journal-slice', [
				journal,
				bytes_int_node(0),
				bytes_int_node(i64(2147483647)),
				crypto_string_node(''),
			]) or { return none }
			mut ids := []cx.Node{}
			if slice.is_element() {
				for it in slice.element().items {
					rid := vc_revoke_event_id(it) or { continue }
					ids << mk_elem('id', [], [crypto_string_node(rid)])
				}
			}
			return mk_elem('revoked-set', [], ids)
		}
		else {
			return none
		}
	}
	return none
}

// vc_revoke_event_id pulls the vc-id from a journaled revoke event. Events may
// be wrapped (e.g. [event … [revoke vc-id=…]]); descend one level to find it.
fn vc_revoke_event_id(n cx.Node) ?string {
	if n.is_element() {
		if n.element().name == 'revoke' {
			v := el_attr_str(n.element(), 'vc-id')
			if v != '' {
				return v
			}
		}
		for it in n.element().items {
			if r := vc_revoke_event_id(it) {
				return r
			}
		}
	}
	return none
}
