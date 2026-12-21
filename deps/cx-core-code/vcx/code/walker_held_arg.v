module code

import cx

// ── change 14 (cx-examples#249): a def call's tree answer held as the walker's argument ──
// The walker's `[$check [$tree $n]]` — one argument, itself a call of a
// compiled pure def over plain values, inside a body the compiled tree bails
// on (binary-trees' main, its stretch line in a [?str]) — runs the inner call
// with its native tree answer held in its arena (lever 8b's NativeHeld, as a
// [?let] binding and a compiled call's argument hold it), hands that answer to
// the outer def's compiled run, whose native unit takes it by its handle, and
// gives the arena back when the call answers. Before, the answer was read back
// as nested arrays and then copied into the check's arena, both live at once
// (the stretch tree of depth 22: 821 MB). Any path other than the outer def's
// own native unit reads the answer forced (held_read), as a binding's general
// reader does; a call of any other shape takes eval_call's path unchanged.
// performance_budget.md §6 "A native answer held by a binding".

// walker_held_arg_shape: the call's shape (no evaluation): one unlabelled
// argument that is a def call over literals and plain reads, both names
// compiled pure defs (not bindings, not forwarding verbs)
fn walker_held_arg_shape(c &cx.ProgramCall, mut env MatchEnv) bool {
	if native_is_off() || c.args().len != 1 || c.must_succeed() || c.path().len > 0
		|| c.arg_labels().any(it != '') || !isnil(env.eval_budget) {
		return false
	}
	a := c.args()[0]
	if a !is cx.ProgramCall {
		return false
	}
	ia := a as cx.ProgramCall
	if ia.args().len == 0 || ia.args().len > 4 || ia.must_succeed() || ia.path().len > 0
		|| ia.arg_labels().any(it != '') {
		return false
	}
	for x in ia.args() {
		if x is cx.ProgramLiteral {
			continue
		}
		if x is cx.ProgramCall {
			if x.args().len == 0 && !x.explicit_call() && x.path().len == 0 && x.name != cx.program_hole_name
				&& x.name != cx.program_spread_name {
				continue
			}
		}
		return false
	}
	return walker_held_closure_ok(c.name, mut env) && walker_held_closure_ok(ia.name, mut env)
}

fn walker_held_closure_ok(name string, mut env MatchEnv) bool {
	if env.bind_has(name) {
		return false
	}
	pcl := closure_ptr_of(name, &env)
	if pcl == unsafe { nil } {
		return false
	}
	cl := unsafe { &Closure(pcl) }
	return cl.partial_target().len == 0 && cl.operator_head() == '' && cl.builtin_name == ''
		&& cl.fwd_native() == '' && !cl.has_effects && !cl.declared_impure && !isnil(cl.compiled())
		&& !cl.compiled().bind && !cl.compiled().effectful && cl.captured_len() == 0
		&& !(env.state.strict && cl.returns_type != '')
}

// walker_scalar_args: every argument is an int, float or bool scalar (a held
// answer's call takes scalars only, native_holdable)
fn walker_scalar_args(args []cx.Node) bool {
	for a in args {
		if !a.is_scalar_node() {
			return false
		}
		t := a.scalar_node().data_type
		if t != cx.ScalarType.int_type && t != cx.ScalarType.float_type && t != cx.ScalarType.bool_type {
			return false
		}
	}
	return true
}

// eval_call_held_arg runs a call of walker_held_arg_shape's shape
fn eval_call_held_arg(c &cx.ProgramCall, mut env MatchEnv) !cx.Node {
	ia := c.args()[0] as cx.ProgramCall
	mut iargs := []cx.Node{cap: ia.args().len}
	for x in ia.args() {
		iargs << eval_call_arg(x, mut env)!
	}
	mut h := cx.Node{}
	mut got := false
	if walker_scalar_args(iargs) {
		ic := unsafe { *closure_ptr_of(ia.name, &env) }
		call_stack_push(&env, ia.name, ia.pos())
		env.native_hold = true
		if v := run_compiled(ic.compiled(), ic.defining_scope, ic.captured_ptr(), iargs, mut env) {
			h = v
			got = true
		}
		env.native_hold = false
		call_stack_pop(&env)
	}
	if !got {
		// the inner call as eval_call makes it (its arguments are plain
		// values: evaluating them again reads the same)
		h = eval_call(ia, mut env)!
	}
	if !h.is_native_held() {
		// nothing held: the outer call as eval_call makes it over this value
		if h.is_element() && is_err_value(h) && !call_arg_binds_err_param(*c, 0, env) {
			return call_err_arg_answer(*c, [h], h, mut env)
		}
		return eval_call_dispatch(*c, [h], mut env)
	}
	oc := unsafe { *closure_ptr_of(c.name, &env) }
	call_stack_push(&env, c.name, c.pos())
	mut res := cx.Node{}
	if v := run_compiled(oc.compiled(), oc.defining_scope, oc.captured_ptr(), [h], mut env) {
		res = v
	} else {
		// the compiled run bailed: the walker's path over the answer forced
		forced := held_read(h)
		res = invoke_closure_walk(&oc, [forced], []string{}, mut env) or {
			call_stack_pop(&env)
			walker_held_release(h)
			return err
		}
	}
	call_stack_pop(&env)
	walker_held_release(h)
	return res
}

fn walker_held_release(h cx.Node) {
	if h.is_native_held() {
		mut hh := h.native_held_mut()
		hh.release()
	}
}
