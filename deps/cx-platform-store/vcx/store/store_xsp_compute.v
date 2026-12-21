module store

import code {
	MatchEnv,
	apply_fn_value,
	builtin_is_impure,
	err_to_node,
	is_err_value,
	mk_err,
	node_calls_impure_builtin,
	resolve_closure,
}
import cx

// store_xsp_compute.v — the DOCUMENT pushdown verb family on the XSP store
// profile listener (xsp_store_profile.md §4.4; cx-private#800 member 1, the
// generalization #751 asked for). §4.3 brought pushdown evaluation — pure
// client-supplied code moving to daemon-resident data — to ONE data plane,
// the journal. These two verbs apply the same concept to store-resident
// DOCUMENTS: the relation a `query` verb would stream (path= — the L97 flat
// `[result doc= source= …]` tuples; comp= — a quoted planar comprehension's
// rows) is folded or mapped daemon-side by a pure fn, and only the result
// crosses the wire.
//
//   query-fold  request→reply: `[fold-result rows=N [state::bytes 0x…]]` —
//               the fn is ($acc $row), called once per row in relation order.
//   query-map   credit-governed event stream: one `[item [body::bytes 0x…]]`
//               per row (the comp= row framing), the fn ($row)'s answer.
//
// Everything else is §4.3's substrate VERBATIM, reused rather than restated:
// the F3a fn carriage (sxj_load_fn: fn= blob address, the mandatory
// computes-as claim recomputed daemon-side — CXER5023, defs-only documents —
// CXER5025, entry=), the F4 budget armed on a fresh env (CXER5024 with
// [conjunct …]), the `compute` capability row (§6.1), the mount op lock. Two
// checks are this family's own and both answer CXER5025 (the fn violation
// row): the entry def must take the verb's arity, and it must be pure —
// established before the first row, so an impure fn never runs once.
// ERR-TOTALITY (the campaign's invariant 2, code.md §7.2's whole-comprehension
// rule): an err the fn answers for ANY row ends the verb and crosses VERBATIM
// as the error frame — never a skipped row, never a partial relation (the map
// materializes every answer before its first frame).

const sxc_verbs = ['query-fold', 'query-map']

// sxc_gate enforces the transcript-confirmed `store-compute` token (§4.4 —
// the family changes verb vocabulary, so it is transcript-bound; §3).
fn sxc_gate(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) bool {
	if !c.confirmed_features.split(' ').contains('store-compute') {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_unsupported,
			'E_XSP_STORE_UNSUPPORTED: [${req.name}] is un-negotiated on this session — the transcript did not confirm store-compute (§4.4)'))
		return false
	}
	return true
}

// sxc_rows materializes the relation the verb's query names — exactly the
// relation `query` with the same path= / comp= streams, in its order.
// none = the handler already answered a refusal.
fn sxc_rows(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) ?[]cx.Node {
	cxpath := req.attr('path')
	comp := req.attr('comp')
	if (cxpath == '') == (comp == '') {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: ${req.name} needs exactly one of path= / comp='))
		return none
	}
	if comp != '' {
		rows, perr, pok := store_server_query_planar_rows(local, comp)
		if !pok {
			sx_error_locked(mut srv, c.id, stream, perr)
			return none
		}
		return rows
	}
	r := store_stdlib_builtin_inner('store-query', [local, store_str(cxpath)]) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
			'E_XSP_STORE_INTERNAL: query failed'))
		return none
	}
	if is_err_value(r) {
		sx_error_locked(mut srv, c.id, stream, r)
		return none
	}
	mut rows := []cx.Node{}
	if r.is_element() {
		for result in r.element().items {
			if result.is_element() && result.element().name == 'result' {
				rows << result
			}
		}
	}
	return rows
}

// sxc_check_fn holds the family's own two fn checks (§4.4): the entry def
// takes exactly `arity` arguments, and it is pure (the purity check the
// journal fold applies, answered here as the fn violation row CXER5025).
fn sxc_check_fn(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, fv cx.Node, env MatchEnv, arity int) bool {
	cl := resolve_closure(fv, env) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sxj_err_fn,
			'E_XSP_STORE_PUSHDOWN_FN: the entry def does not resolve to a callable'))
		return false
	}
	if cl.is_variadic || cl.params.len != arity {
		want := if arity == 2 { '(\$acc \$row)' } else { '(\$row)' }
		sx_error_locked(mut srv, c.id, stream, mk_err(sxj_err_fn,
			'E_XSP_STORE_PUSHDOWN_FN: ${req.name} calls its fn as ${want} — the entry def takes ${cl.params.len} parameter(s)${if cl.is_variadic {
				' (variadic)'
			} else {
				''
			}}'))
		return false
	}
	mut impure := false
	if cl.builtin_name != '' {
		impure = builtin_is_impure(cl.builtin_name)
	} else if cl.body().len > 0 {
		impure = node_calls_impure_builtin(cl.body_node())
	}
	if impure {
		sx_error_locked(mut srv, c.id, stream, mk_err(sxj_err_fn,
			'E_XSP_STORE_PUSHDOWN_FN: ${req.name} runs only a pure fn — the entry def calls an impure operation (§4.4)'))
		return false
	}
	return true
}

// sxc_apply calls the fn once; a thrown engine error becomes its err value
// (CXER0273 — the budget — included: sxj_send_result maps it to CXER5024).
fn sxc_apply(fv cx.Node, args []cx.Node, mut env MatchEnv) cx.Node {
	return apply_fn_value(fv, args, mut env) or { err_to_node(err) }
}

// sxc_fold_rows is the fold itself, shared by the daemon and the test oracle
// so "pushed-down ≡ client-eval" compares one definition against the wire:
// acc := init; per row acc := fn(acc, row); the first err ends it.
fn sxc_fold_rows(rows []cx.Node, fv cx.Node, init cx.Node, mut env MatchEnv) cx.Node {
	mut acc := init
	for row in rows {
		acc = sxc_apply(fv, [acc, row], mut env)
		if is_err_value(acc) {
			return acc
		}
	}
	return acc
}

// sxc_map_rows maps every row; (answers, err, ok) — the first err ends it.
fn sxc_map_rows(rows []cx.Node, fv cx.Node, mut env MatchEnv) ([]cx.Node, cx.Node, bool) {
	mut out := []cx.Node{cap: rows.len}
	for row in rows {
		r := sxc_apply(fv, [row], mut env)
		if is_err_value(r) {
			return []cx.Node{}, r, false
		}
		out << r
	}
	return out, cx.mk_scalar_node(cx.ScalarNode{}), true
}

// sxc_load loads and checks the fn for a family verb. none = answered.
fn sxc_load(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node, arity int) ?(cx.Node, MatchEnv) {
	fv, env0 := sxj_load_fn(mut srv, mut c, stream, req, local)?
	if !sxc_check_fn(mut srv, mut c, stream, req, fv, env0, arity) {
		return none
	}
	return fv, env0
}

// sxc_fold_verb serves `query-fold` (request→reply). Caller holds the mount
// op lock (the F4 memory meter is attributable to ONE evaluation, §4.3).
fn sxc_fold_verb(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	if !sxc_gate(mut srv, mut c, stream, req) {
		return
	}
	init := sxj_decode_value(req, 'init') or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: query-fold needs an [init::bytes 0x…] child (framed ast_bin)'))
		return
	}
	fv, env0 := sxc_load(mut srv, mut c, stream, req, local, 2) or { return }
	mut env := env0
	rows := sxc_rows(mut srv, mut c, stream, req, local) or { return }
	r := sxc_fold_rows(rows, fv, init, mut env)
	n := rows.len
	sxj_send_result(mut srv, mut c, stream, r, fn [n] (s cx.Node) string {
		return '[fold-result rows=${n} [state::bytes 0x${sxj_image(s)}]]'
	})
}

// sxc_map_items materializes `query-map`'s answers as the stream's frames
// for the shared credit-governed tail (sx_stream_start_locked). none = the
// handler already answered a refusal; an err answer is one error frame and
// no item frame ever precedes it.
fn sxc_map_items(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) ?[]string {
	if !sxc_gate(mut srv, mut c, stream, req) {
		return none
	}
	fv, env0 := sxc_load(mut srv, mut c, stream, req, local, 1)?
	mut env := env0
	rows := sxc_rows(mut srv, mut c, stream, req, local)?
	out, merr, mok := sxc_map_rows(rows, fv, mut env)
	if !mok {
		sxj_send_result(mut srv, mut c, stream, merr, fn (s cx.Node) string {
			return ''
		})
		return none
	}
	return store_planar_wrap_rows(out)
}
