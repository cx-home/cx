module code

import cx

// ── `$any` / `$every` — the sequence predicates (cx-private#1809 §1, GAPS-1) ──
//
// [$any SEQ PRED]   → true iff PRED answers truthy (EBV) for SOME item
// [$every SEQ PRED] → true iff PRED answers truthy for EVERY item
//
// PRED is any callable value (a [?fn], a `_`-hole partial such as `[> _ 2]`,
// a [?def] reference, a builtin). Both stop at the FIRST item that decides
// the answer — `$any` at the first truthy verdict, `$every` at the first
// falsy one — so a later item is never handed to PRED, and a lazy iterator is
// pulled one item at a time and never past the deciding item. Over nothing
// `$any` answers false and `$every` true (the empty disjunction / conjunction).
// An err ITEM, or an err VERDICT, ends the walk and is the answer, unchanged —
// errors are values and propagate as a direct call given one does (code.md
// §9.2). A verdict that has no EBV (an iterator) answers the #388 CXER0100.
// SEQ is read as the sequence builtins read it: a sequence, an array's
// members, an iterator's items, a single value as a one-item sequence.
fn core_seq_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if name != 'any' && name != 'every' {
		return none
	}
	if args.len != 2 {
		return mk_err('cx-err:CXER0100',
			'[\$${name}] expects (sequence, predicate); got ${args.len} argument(s)')
	}
	seq := args[0]
	pred := args[1]
	// cx-private#1843 §7: an err ARGUMENT is the answer, unchanged (code.md
	// §9.2: the first err-valued operand short-circuits the form) — never a
	// refusal that names the verb and hides the err.
	for a in args {
		if is_err_value(a) {
			return a
		}
	}
	if !is_fn_value(pred) {
		return mk_err('cx-err:CXER0100',
			'[\$${name}] the predicate (argument 2) must be callable — a [?fn], a `_` partial such as [> _ 2], or a function reference')
	}
	want_any := name == 'any'
	if seq.is_iterator_node() {
		// Lazy: pull one item at a time through the env-bearing pull core.
		mut idx := i64(0)
		for {
			item, ended := iter_read_or_end(seq, idx, mut env) or {
				return closure_err_to_value(err)
			}
			if ended {
				break
			}
			if decided := seq_predicate_step(name, item, pred, want_any, mut env) {
				iter_single_use_walked(seq)
				return decided
			}
			idx++
		}
		iter_single_use_walked(seq)
		return cx.mk_bool(!want_any)
	}
	for item in iterate(seq) {
		if decided := seq_predicate_step(name, item, pred, want_any, mut env) {
			return decided
		}
	}
	return cx.mk_bool(!want_any)
}

// seq_predicate_step applies PRED to one item and answers the DECIDED result
// (true for any / false for every, or a propagating err), or none to go on.
fn seq_predicate_step(name string, item cx.Node, pred cx.Node, want_any bool, mut env MatchEnv) ?cx.Node {
	if is_err_value(item) {
		return item
	}
	verdict := apply_fn_value(pred, [item], mut env) or { return closure_err_to_value(err) }
	if is_err_value(verdict) {
		return verdict
	}
	truthy := node_ebv(verdict) or { return iterator_ebv_err() }
	if want_any && truthy {
		return cx.mk_bool(true)
	}
	if !want_any && !truthy {
		return cx.mk_bool(false)
	}
	return none
}
