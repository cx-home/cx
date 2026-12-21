module code

import cx

// ── A [?for] read as a prefix through a def boundary and a binding ───────────
//
// cx-private#1860 (RULED: STREAM-1). #1843 §26 lets a prefix consumer —
// `$first`, `$head`, `$exists`, `$empty`, `[?take N …]` — read a `[?for]`
// written as its argument only as far as it needs (for_comp_prefix_bounded
// adds a `[take k]` clause). A `[?for]` is the same value wherever it is
// written, so the same reading holds when the comprehension reaches the
// consumer
//   * through a `[?def]` call: the def's body answers the `[?for]` in tail
//     position (directly or as a `[?let]`'s body) — the call runs a copy of
//     the closure whose tail `[?for]` carries the bound;
//   * through a `[?let]` binding: every read of the name in the rest of the
//     let is a prefix consumer's argument — the bound value is evaluated
//     bounded by the largest prefix any of those reads takes.
// Nothing else changes: a def that recurses reaches its own unbounded closure,
// a memo / idempotent / return-typed def keeps its ordinary call (its cache
// and its check see whole answers), and a binding read any other way is
// evaluated whole.

const prefix_consumer_heads = ['first', 'head', 'exists', 'empty']

// prefix_bounded_tail is `n` with the `[?for]` it answers in tail position
// bounded to k yields, or none when `n` answers no `[?for]` there.
fn prefix_bounded_tail(n cx.ProgramNode, k int) ?cx.ProgramNode {
	match n {
		cx.ProgramForComp {
			if n.path.len > 0 {
				return none
			}
			return for_comp_prefix_bounded(n, k)
		}
		cx.ProgramDirective {
			if n.path().len > 0 || n.name != 'let' {
				return none
			}
			mut at := -1
			if _ := labeled_slot(n, 'bind') {
				for i, s in n.slots() {
					if s.kind == .labeled && s.label == 'body' {
						at = i
					}
				}
			} else {
				for i, s in n.slots() {
					if s.kind == .positional {
						at = i
					}
				}
			}
			if at < 0 {
				return none
			}
			body := prefix_bounded_tail(n.slots()[at].value, k)?
			mut slots := n.slots().clone()
			slots[at] = cx.ProgramSlot{
				...n.slots()[at]
				value: body
			}
			return cx.ProgramNode(cx.program_directive(cx.ProgramDirectiveFields{
				...n.fields()
				slots: slots
			}))
		}
		else {}
	}
	return none
}

// prefix_has_tail_for is prefix_bounded_tail's shape test, allocating nothing.
fn prefix_has_tail_for(n cx.ProgramNode) bool {
	match n {
		cx.ProgramForComp {
			return n.path.len == 0
		}
		cx.ProgramDirective {
			if n.path().len > 0 || n.name != 'let' {
				return false
			}
			mut last := cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
				kind: .int_lit
			}))
			mut found := false
			mut bind_form := false
			if _ := labeled_slot(n, 'bind') {
				bind_form = true
			}
			for s in n.slots() {
				if bind_form {
					if s.kind == .labeled && s.label == 'body' {
						last = s.value
						found = true
					}
				} else if s.kind == .positional {
					last = s.value
					found = true
				}
			}
			return found && prefix_has_tail_for(last)
		}
		else {}
	}
	return false
}

// prefix_def_closure is the closure a call `[$f …]` reaches when it is a
// [?def] (or, with `lambdas`, a bound [?fn]) whose body answers a `[?for]` in
// tail position — the shape whose call a prefix reader may bound. none for
// anything else (a builtin, a partial, an operator, a native forward, memo /
// idempotent / return-typed defs, spread or hole arguments, a stepped or
// must-succeed call). A let value asks without `lambdas`: its probe stays one
// closure-table lookup when the head is a builtin.
fn prefix_def_closure(c cx.ProgramCall, env &MatchEnv, lambdas bool) ?Closure {
	if c.path().len > 0 || c.must_succeed() || (!c.explicit_call() && c.args().len == 0) {
		return none
	}
	for a in c.args() {
		if a is cx.ProgramCall && a.name == cx.program_hole_name {
			return none
		}
		if call_arg_is_spread_or_splice(a) {
			return none
		}
	}
	// LEXICAL ORDER (#1135) — a binding wins over a [?def] of the same name,
	// as eval_call resolves the head (a top-level [?def] is reachable through
	// both). The probe is bind_peek, never bind_get: asking is not a read
	// (1537-a). The closure table is asked first only because a miss there
	// is cheap: a let value that calls a builtin costs one map probe.
	pcl := closure_ptr_of(c.name, env)
	if pcl != unsafe { nil } && !prefix_def_shape(pcl) {
		return none
	}
	if pcl == unsafe { nil } && !lambdas {
		return none
	}
	if bval := env.bind_peek(c.name) {
		rc := resolve_closure(bval, *env) or { return none }
		if !prefix_def_shape(&rc) {
			return none
		}
		return rc
	}
	if pcl == unsafe { nil } {
		return none
	}
	return unsafe { *pcl }
}

// prefix_def_shape: a closure applied through its body (no builtin, operator,
// partial or native forward) that is not memo, idempotent or return-typed —
// its cache, dedup and check see whole answers — whose one body answers a
// [?for] in tail position.
fn prefix_def_shape(cl &Closure) bool {
	return cl.builtin_name == '' && cl.partial_target().len == 0 && cl.operator_head() == ''
		&& cl.fwd_native() == '' && !cl.is_memo && !cl.is_idempotent && cl.returns_type == ''
		&& cl.body().len == 1 && prefix_has_tail_for(cl.body()[0])
}

// prefix_def_shape_unlocked is prefix_def_shape for the compiled tree, which
// builds a def under lazy_def_mu (LazyDef.force_compiled, and a module def's
// LazyDef.force): it builds no lazy def, since that takes the same lock, which
// is not reentrant (cx-private#2049: `cx flow validate` and
// `[$first [$upto 3]]` inside a compiled def waited on it for ever). A module
// def not yet built answers false, so it compiles as it did before the
// prefix rule reached the compiled tree; a program def whose body is
// deferred (lever 6) is read from a parse of its own, published nowhere.
fn prefix_def_shape_unlocked(cl &Closure) bool {
	if isnil(cl.lazy) {
		return prefix_def_shape(cl)
	}
	l := unsafe { cl.lazy }
	if !isnil(l.mod) {
		p := C.atomic_load_ptr(unsafe { voidptr(&l.forced) })
		if p == unsafe { nil } {
			return false
		}
		return prefix_def_shape(unsafe { &Closure(p) })
	}
	if cl.builtin_name != '' || cl.partial_target().len > 0 || cl.operator_head() != ''
		|| cl.fwd_native_ != '' || cl.is_memo || cl.is_idempotent || cl.returns_type != '' {
		return false
	}
	if !l.body_deferred() {
		return cl.body_.len == 1 && prefix_has_tail_for(cl.body_[0])
	}
	pb := C.atomic_load_ptr(unsafe { voidptr(&l.body) })
	if pb != unsafe { nil } {
		b := unsafe { &LazyBody(pb) }.body
		return b.len == 1 && prefix_has_tail_for(b[0])
	}
	prog := if l.body_bin.len > 0 {
		cx.parse_program_bin(l.body_bin) or { return false }
	} else {
		code_parse_program_at(l.body_src, l.body_at) or { return false }
	}
	return prefix_has_tail_for(prog.body)
}

// prefix_evaluable reports whether prefix_eval can bound `n`: a `[?for]`
// (direct or a let's tail) or a call prefix_def_closure accepts.
fn prefix_evaluable(n cx.ProgramNode, env &MatchEnv, lambdas bool) bool {
	match n {
		cx.ProgramForComp, cx.ProgramDirective {
			return prefix_has_tail_for(n)
		}
		cx.ProgramCall {
			if _ := prefix_def_closure(n, env, lambdas) {
				return true
			}
		}
		else {}
	}
	return false
}

// prefix_eval evaluates `n` for a reader of its first k items. The bool is
// false (and nothing was evaluated) when `n` is not a shape prefix_evaluable
// accepts; the caller then evaluates it whole.
fn prefix_eval(n cx.ProgramNode, k int, mut env MatchEnv) !(cx.Node, bool) {
	if n is cx.ProgramCall {
		pcl := prefix_def_closure(n, &env, true) or { return cx.Node{}, false }
		body := prefix_bounded_tail(pcl.body()[0], k) or { return cx.Node{}, false }
		// cx-private#1877: the copy drops the def's compiled body
		// (cx-private#1836) — invoke_closure_l runs a compiled body in
		// preference to `body`, so the bounded tail was never the one run
		// and the [?for] walked its whole source.
		cl := Closure{
			...pcl
			body_:     [body]
			compiled_: unsafe { nil }
			lazy:      unsafe { nil }
		}
		// Arguments eager, in source order, as eval_call evaluates them; an
		// err argument is the call's answer. The application is the
		// closure's own (invoke_closure_l: effects narrowing, param specs,
		// positional binding) over the bounded body.
		mut args := []cx.Node{}
		for a in n.args() {
			args << eval_call_arg(a, mut env)!
		}
		for ai, a in args {
			if a.is_element() && is_err_value(a) && !err_param_receives(&cl, ai, n.arg_labels()) {
				return a, true
			}
		}
		return invoke_closure_l(cl, args, n.arg_labels(), mut env)!, true
	}
	b := prefix_bounded_tail(n, k) or { return cx.Node{}, false }
	return eval_node(b, mut env)!, true
}

// prefix_only_reads is the largest prefix any read of `name` in `rest` takes,
// when every read is a prefix consumer's argument (`[$first $name]`,
// `[$head $name]`, `[$exists $name]`, `[$empty $name]` — one item;
// `[?take N $name]` with N an integer literal — N items). none when a read is
// anything else, or when nothing reads the name.
fn prefix_only_reads(rest []cx.ProgramNode, name string, env &MatchEnv) ?int {
	for h in prefix_consumer_heads {
		if h in env.closures || env.bind_has(h) {
			return none
		}
	}
	mut acc := PrefixReads{}
	for r in rest {
		prefix_reads_walk(r, name, mut acc)
		if acc.other {
			return none
		}
	}
	if acc.k <= 0 {
		return none
	}
	return acc.k
}

fn prefix_is_read_of(n cx.ProgramNode, name string) bool {
	if n is cx.ProgramBinding {
		return n.name == name && n.path().len == 0 && n.type_test() == ''
	}
	return false
}

struct PrefixReads {
mut:
	k     int
	other bool
}

fn prefix_reads_walk(n cx.ProgramNode, name string, mut acc PrefixReads) {
	if acc.other {
		return
	}
	match n {
		cx.ProgramCall {
			if n.name in prefix_consumer_heads && n.args().len == 1 && n.path().len == 0
				&& prefix_is_read_of(n.args()[0], name) {
				if acc.k < 1 {
					acc.k = 1
				}
				return
			}
		}
		cx.ProgramDirective {
			if n.name == 'take' && n.path().len == 0 && n.slots().len == 2
				&& n.slots()[0].kind == .positional && n.slots()[1].kind == .positional
				&& prefix_is_read_of(n.slots()[1].value, name) {
				cnt := n.slots()[0].value
				if cnt is cx.ProgramLiteral && cnt.kind == .int_lit && cnt.int_val() >= 0
					&& cnt.int_val() <= i64(max_i32) {
					if int(cnt.int_val()) > acc.k {
						acc.k = int(cnt.int_val())
					}
					return
				}
			}
		}
		else {}
	}
	// Any other read of the name — a binding node, a step's computed name or
	// predicate, a slice — is a whole read.
	mut free := map[string]bool{}
	match n {
		cx.ProgramBinding, cx.ProgramSliceAccess, cx.ProgramPattern, cx.Program {
			planar_free_bindings(n, map[string]bool{}, mut free)
			if name in free {
				acc.other = true
			}
			return
		}
		cx.ProgramCall {
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if name in free {
				acc.other = true
				return
			}
			for a in n.args() {
				prefix_reads_walk(a, name, mut acc)
			}
		}
		cx.ProgramDirective {
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if name in free {
				acc.other = true
				return
			}
			for s in n.slots() {
				prefix_reads_walk(s.value, name, mut acc)
			}
		}
		cx.ProgramLiteral {
			for child in n.items() {
				prefix_reads_walk(child, name, mut acc)
			}
			for s in n.slots() {
				prefix_reads_walk(s.value, name, mut acc)
			}
			for a in n.attrs() {
				prefix_reads_walk(a.value, name, mut acc)
			}
		}
		cx.ProgramForComp {
			// A comprehension that binds the name shadows it for its children.
			for c in n.clauses {
				if c.bind == name {
					return
				}
				if pex := c.expr {
					if c.kind == .generator {
						mut pb := map[string]bool{}
						planar_pattern_binds(pex, mut pb)
						if name in pb {
							return
						}
					}
				}
			}
			for item in cx.for_comp_children(n) {
				prefix_reads_walk(item.node, name, mut acc)
			}
		}
		else {
			// A node kind this walk does not know: count it as a whole read
			// when it reads the name at all.
			planar_free_bindings(n, map[string]bool{}, mut free)
			if name in free {
				acc.other = true
			}
		}
	}
}

// let_value_eval evaluates a [?let] binding's value `v` for the name `name`
// that `rest` (the let's remaining clauses and body) reads: bounded when every
// read is a prefix (prefix_only_reads), whole otherwise.
fn let_value_eval(v cx.ProgramNode, name string, rest []cx.ProgramNode, mut env MatchEnv) !cx.Node {
	// cx-core-code#309 piece P19: a map read by [$map:get] alone (fused_stmt_scratch.v)
	if (v is cx.ProgramDirective || (v is cx.ProgramForComp && v.outer_form == .map)) && !ss_env_off
		&& !g_ss_off && g_ss_tid != 0 {
		sprev, sn0 := ss_bind_begin(v, name, rest, &env)
		val := let_value_eval_x(v, name, rest, mut env) or {
			ss_bind_end(sprev, sn0, cx.Node{}, false)
			return err
		}
		ss_bind_end(sprev, sn0, val, true)
		return val
	}
	return let_value_eval_x(v, name, rest, mut env)
}

// let_value_eval_x is let_value_eval's evaluation, the statement scratch's hint aside.
fn let_value_eval_x(v cx.ProgramNode, name string, rest []cx.ProgramNode, mut env MatchEnv) !cx.Node {
	// cx-core-code#270: a positional [?let] of the walker's (eval_let, eval_let_tail) drops the
	// folds of a join answered from its matches when its body is done; only there may the hint
	// carry sums (fused_join_sum.v). Read once, before the value is evaluated.
	sums := g_fj_sum_let
	g_fj_sum_let = false
	if (v is cx.ProgramForComp || v is cx.ProgramCall || v is cx.ProgramDirective)
		&& prefix_evaluable(v, &env, false) {
		if k := prefix_only_reads(rest, name, &env) {
			val, ok := prefix_eval(v, k, mut env)!
			if ok {
				return val
			}
		}
	}
	// cx-core-code#309: a join every read of whose name is a field read gathers only the fields
	// read (fused_join_keep.v: the hint is the join kernel's alone)
	if !fj_keep_off && !g_fj_keep_test_off && (v is cx.ProgramForComp || v is cx.ProgramDirective) {
		if jc := fj_keep_comp_of(v) {
			if kh := fj_keep_hint(jc, rest, name, &env, sums) {
				prev := unsafe { g_fj_keep }
				g_fj_keep = kh
				val := eval_node(v, mut env) or {
					g_fj_keep = prev
					return err
				}
				g_fj_keep = prev
				return val
			}
		}
		// cx-core-code#270: a bound [$join … as: :records] (fj_keep_join_hint)
		if kh := fj_keep_join_hint(v, rest, name, &env, sums) {
			prev := unsafe { g_fj_keep }
			g_fj_keep = kh
			val := eval_node(v, mut env) or {
				g_fj_keep = prev
				g_sj_keep_comp = unsafe { nil }
				return err
			}
			g_fj_keep = prev
			g_sj_keep_comp = unsafe { nil }
			return val
		}
	}
	return eval_node(v, mut env)
}

// prefix_arg_value is eval_call_arg's answer for a value prefix_eval produced.
fn prefix_arg_value(v cx.Node) !cx.Node {
	if v.is_lazy_record() {
		v_lr := v.lazy_record()
		return cx.mk_element(v_lr.force()!)
	}
	return v
}

// let_value_eval1 is let_value_eval for the :bind form, whose rest is its one
// body (the array is built only when the value has a boundable shape).
fn let_value_eval1(v cx.ProgramNode, name string, body cx.ProgramNode, mut env MatchEnv) !cx.Node {
	if (v is cx.ProgramForComp || v is cx.ProgramCall || v is cx.ProgramDirective)
		&& prefix_evaluable(v, &env, false) {
		return let_value_eval(v, name, [body], mut env)
	}
	return eval_node(v, mut env)
}
