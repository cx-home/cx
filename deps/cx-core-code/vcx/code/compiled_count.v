module code

import cx

// compiled_count.v — a count runs the compiled tree with the walker's step
// count (https://github.com/cx-home/cx-core-code/issues/438, DESIGN-438 slice S2).
//
// `[$perf:count …]` arms a count-only budget (EvalBudget.count_only: no limit).
// Before S2 every armed budget turned the compiled tree off, so a counted body
// ran on the walker: 157 MB against about 9.5 MB on the tree for the issue's
// tail-recursive def, 149 collections against 37. Under a count-only budget a
// def whose step count the tree can give exactly (CompiledDef.cexact) now runs
// on the tree; the kernel, native and fused paths stay off under any budget
// (they depend on warm-up and on the box). A limiting budget (F4) keeps the
// walker.
//
// The walker counts one step an eval_node entry. A form in a tail position is
// evaluated by eval_tail, not eval_node, and counts none: a def body's root
// (run_closure_body), [?if]'s branches, [?let]'s body, a [?match] arm, the last
// operand of [and] / [or], and so a call or a directive in one. A literal, an
// operator element or a binding in a tail position still goes through
// eval_node (eval_tail's last arms) and counts one.
//
// Each tree node carries its own entries (CN.sw, CN.swt in a tail position, set
// from its AST by CCtx.node) and the entries of its straight-line block
// (CN.cw: itself and every kid it always evaluates). A run adds its root's cw
// at entry and at each self tail hop; a branch point adds the cw of the kid it
// takes (if_'s clause, an and/or operand past the first, a match arm). A run
// that bails restores the count it entered with, before the walker evaluates
// the call again. A def using any node kind outside the set below stays on the
// walker under a count (cexact false).

// cn_self_weight answers the walker's eval_node entries for AST n itself, not
// in a tail position and in one (the node r it compiled to tells a call the
// tree hands back to the walker, wcall_args, from a call it makes).
fn cn_self_weight(n cx.ProgramNode, r &CN) (i8, i8) {
	match n {
		cx.ProgramCall {
			if cn_is_wcall(r) {
				// exec_wnode evaluates the call again with each argument a
				// binding: eval_node counts the call and each binding read in
				// the armed budget itself, where the walker counts the call
				// (not in a tail position) and the arguments' own subtrees
				// (the kids' weights)
				na := r.kids.len
				if na > 100 {
					return i8(0), i8(0)
				}
				return i8(-na), i8(-na - 1)
			}
			return i8(1), i8(0)
		}
		cx.ProgramDirective {
			return i8(1), i8(0)
		}
		cx.ProgramLiteral {
			if n.kind == .cx_element && n.slots().len == 0 && n.attrs().len == 0
				&& (n.name() == 'and' || n.name() == 'or') && n.items().len > 0 {
				return i8(1), i8(0)
			}
			if r.k == .cast {
				// eval_cx_element_inner's cast arm evaluates the `:tag` atom
				// too; the tree folded it into the node
				return i8(2), i8(2)
			}
			return i8(1), i8(1)
		}
		else {
			return i8(1), i8(1)
		}
	}
}

// cn_is_wcall: a wlit node wcall_args made — a pure builtin's call the tree
// hands to the walker with its arguments bound as __cx413_a<i>
fn cn_is_wcall(n &CN) bool {
	if isnil(n) || n.k != .wlit || n.c.asts.len != 1 || n.c.kinds.len != 0
		|| n.c.keys.len != n.kids.len {
		return false
	}
	if n.c.asts[0] !is cx.ProgramCall {
		return false
	}
	for k in n.c.keys {
		if !k.starts_with('__cx413_a') {
			return false
		}
	}
	return true
}

// cn_count_weights sets cw over the tree under n (tail: n is in a tail
// position) and answers whether every node's count is exact.
fn cn_count_weights(n &CN, tail bool) bool {
	if isnil(n) || n.wset != 1 {
		return false
	}
	mut w := i64(if tail { n.swt } else { n.sw })
	match n.k {
		.lit, .local, .free {}
		.op {
			if n.name in ['+', '-'] && n.kids.any(!isnil(it) && it.k == .op && it.name == '*') {
				// the walker fuses the product (eval_fused_arith): its own
				// count differs, so this def stays on the walker
				return false
			}
			for k in n.kids {
				if !cn_count_weights(k, false) {
					return false
				}
				w += k.cw
			}
		}
		.cast, .call_b {
			for k in n.kids {
				if !cn_count_weights(k, false) {
					return false
				}
				w += k.cw
			}
		}
		.call_d {
			// a fused join, a slice join, an array get, a fresh-string call:
			// the tree answers the callee's body its own way
			if n.jfat || n.jsl || n.jsg || n.fstr != 0 {
				return false
			}
			for k in n.kids {
				if !cn_count_weights(k, false) {
					return false
				}
				w += k.cw
			}
		}
		.wlit {
			if !cn_is_wcall(n) {
				return false
			}
			for k in n.kids {
				if !cn_count_weights(k, false) {
					return false
				}
				w += k.cw
			}
		}
		.logic {
			if n.name == 'not' {
				if n.kids.len != 1 || !cn_count_weights(n.kids[0], false) {
					return false
				}
				w += n.kids[0].cw
			} else {
				if n.kids.len == 0 {
					return false
				}
				for i, k in n.kids {
					if !cn_count_weights(k, tail && i == n.kids.len - 1) {
						return false
					}
				}
				w += n.kids[0].cw
			}
		}
		.if_ {
			if n.kids.len != 3 || !cn_count_weights(n.kids[0], false)
				|| !cn_count_weights(n.kids[1], tail) || !cn_count_weights(n.kids[2], tail) {
				return false
			}
			w += n.kids[0].cw
		}
		.let_ {
			if n.kids.len < 2 || n.slots.len != n.kids.len - 1 {
				return false
			}
			for i, k in n.kids {
				if !cn_count_weights(k, tail && i == n.kids.len - 1) {
					return false
				}
				w += k.cw
			}
		}
		.match_ {
			if n.kids.len < 2 || !cn_count_weights(n.kids[0], false) {
				return false
			}
			for i in 1 .. n.kids.len {
				if !cn_count_weights(n.kids[i], tail) {
					return false
				}
			}
			w += n.kids[0].cw
		}
		else {
			return false
		}
	}
	if w < -1_000_000 || w > 1_000_000 {
		return false
	}
	mut m := unsafe { &CN(n) }
	m.cw = i32(w)
	return true
}

// cd_budget_ok: the tree may run cd under env's budget — none armed, or a
// count-only one and cd's count is exact (a pure def's tree, no effect log)
@[inline]
fn cd_budget_ok(cd &CompiledDef, env &MatchEnv) bool {
	if isnil(env.eval_budget) {
		return true
	}
	return !isnil(cd) && cd.cexact && env.eval_budget.count_only && !cd.impure && !cd.tree_eff
		&& !cd.effectful
}

// crun_count adds w steps to a count-only budget (a no-op with none)
@[inline]
fn (mut r CRun) count_add(w i32) {
	if !isnil(r.cnt) {
		unsafe {
			r.cnt.steps += u64(i64(w))
		}
	}
}
