module code

import cx
import os

// ── source: #1235 (#1236 W3) — a [?fn] captures its FREE names only ──────────
//
// EV-CLOSURE-CAP rules capture BY SNAPSHOT: a lambda sees the VALUES its free
// names had when it was created (observable through `[?loop]` rebinding). The
// snapshot used to be the WHOLE frame — `snapshot_bindings(env)` flattened
// everything visible into `Closure.captured_bindings`, so a lambda created per
// row under a fat frame copied that frame per row and re-inserted every key at
// every call. The semantics only require the free names' values, so that is
// what is captured now: fn_free_names walks the body once at creation and
// fn_capture snapshots the names that are both referenced and bound.
//
// Conservative by construction (ledger/rulings_2026_09_03_flat_frames_1236.md,
// the W3 notes): every `$name` reference and every call head is a candidate
// (a call on a bound fn value resolves through the frame, a builtin head is
// simply not bound and captures nothing); a path step's `computed_name` is a
// binding name; names bound INSIDE the body (a nested lambda's params, a
// `[?let]`, a `[?for]` clause, a pattern bind) are not subtracted — capturing
// a name that turns out to be shadowed is harmless (the old snapshot carried
// it too), missing one would be the only error. The evaluator's runtime
// binding reads are all by a statically known name (a path step's
// computed_name, a pattern's bind, a for-clause bind); the one construct that
// evaluates DATA AS CODE against the current frame — the `cx-stdlib/cx`
// members that parse and run program text (select / propose / the command
// commit path) — makes the walk answer capture_all, and the lambda then
// snapshots the whole frame exactly as before. `[?=EXPR]` interpolation nodes
// inside node literals are not evaluated by the program evaluator at all.
//
// The differ: `CX_FN_CAPTURE_ALL=1` (ProgramState.fn_capture_all, read once in
// new_env) forces the old whole-frame capture, and
// test_fn_capture_byte_identity runs every `[?fn` fixture both ways in one
// process, byte-compared on both channels.

// fn_capture_all_marker is the #1235 differ hook's env var.
const fn_capture_all_marker = 'CX_FN_CAPTURE_ALL'

// fn_capture_all_default seeds ProgramState.fn_capture_all.
fn fn_capture_all_default() bool {
	return os.getenv(fn_capture_all_marker) == '1'
}

// FreeNameWalk accumulates the candidate free names of one lambda body.
struct FreeNameWalk {
mut:
	names       map[string]bool
	capture_all bool
	state       &ProgramState = unsafe { nil }
	// cx-private#1869: every reference to `group` the walk meets, and those
	// that are a column read `$group/NAME…` (a plain first child step, no
	// kind test, no computed name) with the NAME of each. Equal counts =
	// the walked code reads $group only by column (for_rest_group_columns).
	group_refs     int
	group_col_refs int
	group_cols     map[string]bool
	// per column NAME: its column reads, and those that are the one argument
	// of a [$sum …] call with a plain one-step `$group/NAME` (no predicate);
	// equal counts and no directive in the walked code = the column is only
	// ever summed (for_rest_group_columns' sum_only, the folded column)
	group_col_n  map[string]int
	group_sum_n  map[string]int
	// cx-core-code#249: those that are the first argument of an [$avg …] call (one argument, or
	// the rounding context after it) — a column read only by $sum and $avg folds too
	group_avg_n  map[string]int
	// cx-platform-store#93: those that are the one argument of a [$first …] call — a column read
	// only so keeps its group's first value alone (fused_group_fold.v)
	group_first_n map[string]int
	directives   int
	// cx-private#2046 (family C, futures; CCtx.async_admits): AWAIT_OF set,
	// a plain `[?await $AWAIT_OF]` outside any [?fn] counts in AWAIT_N and
	// records no reference to the name (every other occurrence does); with
	// TRACK_HEADS, HEADS collects each call head the walk meets (no `$`)
	await_of    string
	await_n     int
	fn_depth    int
	track_heads bool
	heads       map[string]bool
}

// fn_capture is what eval_fn stores in Closure.captured_bindings: the values,
// at creation, of the body's free names that are bound in `env` — or the whole
// frame when the walk cannot bound the body's reads (or the differ forces it).
fn fn_capture(body cx.ProgramNode, params []string, env MatchEnv) map[string]cx.Node {
	if env.state != unsafe { nil } && env.state.fn_capture_all {
		return env.bind_snapshot()
	}
	mut w := FreeNameWalk{
		names: map[string]bool{}
		state: env.state
	}
	w.node(body)
	if w.capture_all {
		return env.bind_snapshot()
	}
	mut out := map[string]cx.Node{}
	for name, _ in w.names {
		if name in params {
			// A parameter shadows the outer binding for the whole body.
			continue
		}
		if v := env.bind_get(name) {
			out[name] = v
		}
	}
	return out
}

// name_ref records one candidate reference. A call head may carry the `$`
// value-position sigil in some source shapes; both spellings are candidates.
fn (mut w FreeNameWalk) name_ref(raw string) {
	if raw == '' {
		return
	}
	w.names[raw] = true
	if raw.starts_with('$') && raw.len > 1 {
		w.names[raw[1..]] = true
	}
	if raw == 'group' || raw == '\$group' {
		w.group_refs++
	}
}

// call_head records a call head and asks whether it is a data-as-code member.
fn (mut w FreeNameWalk) call_head(raw string) {
	w.name_ref(raw)
	if w.track_heads && raw != '' {
		head := if raw.starts_with('$') { raw[1..] } else { raw }
		w.heads[head] = true
	}
	if w.capture_all || w.state == unsafe { nil } {
		return
	}
	name := if raw.starts_with('$') { raw[1..] } else { raw }
	idx := name.index(':') or { return }
	prefix := name[..idx]
	mut st := unsafe { w.state }
	if cx_stdlib_alias(mut st, prefix) {
		w.capture_all = true
	}
}

fn (mut w FreeNameWalk) node(n cx.ProgramNode) {
	match n {
		cx.Program {
			w.node(n.body)
		}
		cx.ProgramBinding {
			w.name_ref(n.name)
			if (n.name == 'group' || n.name == '\$group') && n.path().len > 0 {
				st0 := n.path()[0]
				if st0.kind == .child && st0.kind_test == .none && st0.computed_name == ''
					&& st0.name != '' {
					w.group_col_refs++
					w.group_cols[st0.name] = true
					w.group_col_n[st0.name]++
				}
			}
			w.steps(n.path())
		}
		cx.ProgramCall {
			w.call_head(n.name)
			if (n.name == 'sum' || n.name == '\$sum') && n.args().len == 1 {
				if col := group_plain_column_name(n.args()[0]) {
					w.group_sum_n[col]++
				}
			}
			if (n.name == 'first' || n.name == '\$first') && n.args().len == 1 {
				if col := group_plain_column_name(n.args()[0]) {
					w.group_first_n[col]++
				}
			}
			if (n.name == 'avg' || n.name == '\$avg') && n.args().len in [1, 2] {
				if col := group_plain_column_name(n.args()[0]) {
					w.group_avg_n[col]++
				}
			}
			for a in n.args() {
				w.node(a)
			}
			w.steps(n.path())
		}
		cx.ProgramPattern {
			for a in n.attrs {
				if v := a.value {
					w.node(v)
				}
			}
			for b in n.body {
				w.node(b)
			}
		}
		cx.ProgramDirective {
			if w.await_of != '' && w.fn_depth == 0 && n.name == 'await' && n.path().len == 0
				&& n.slots().len == 1 && n.slots()[0].kind == .positional {
				av := n.slots()[0].value
				if av is cx.ProgramBinding {
					if av.path().len == 0 && av.type_test() == '' && !av.is_rest()
						&& (av.name == w.await_of || av.name == '$' + w.await_of) {
						w.await_n++
						return
					}
				}
			}
			if n.name == 'fn' {
				w.fn_depth++
			}
			w.directives++
			for s in n.slots() {
				w.node(s.value)
			}
			if n.name == 'fn' {
				w.fn_depth--
			}
			w.steps(n.path())
		}
		cx.ProgramForComp {
			// THE ONE walk (L100): every clause node — an [order-by]
			// clause's keys included (RULED: ORDK-1) — then the yields.
			for item in cx.for_comp_children(n) {
				w.node(item.node)
			}
			w.steps(n.path)
		}
		cx.ProgramLiteral {
			for it in n.items() {
				w.node(it)
			}
			if ne := n.name_expr() {
				w.node(ne)
			}
			for s in n.slots() {
				w.node(s.value)
			}
			for a in n.attrs() {
				w.node(a.value)
			}
			w.steps(n.path())
		}
		cx.ProgramPathExpr {
			for st in n.steps {
				w.preds(st.predicates)
			}
		}
		cx.ProgramSliceAccess {
			w.name_ref(n.binding.name)
			w.steps(n.binding.path())
			for ax in n.axes {
				w.axis(ax)
			}
		}
		cx.ProgramSliceLiteral {
			for ax in n.axes {
				w.axis(ax)
			}
			w.steps(n.path)
		}
		cx.ProgramWildcard {}
	}
}

fn (mut w FreeNameWalk) steps(steps []cx.ProgramPathStep) {
	for s in steps {
		// A computed step (`$doc/$key`) reads the binding named by
		// computed_name at evaluation time.
		w.name_ref(s.computed_name)
		w.preds(s.predicates)
	}
}

fn (mut w FreeNameWalk) preds(ps []cx.ProgramPathPredicate) {
	for p in ps {
		if v := p.attr_value {
			w.node(v)
		}
		if b := p.body {
			w.node(b)
		}
	}
}

fn (mut w FreeNameWalk) axis(ax cx.SliceAxis) {
	if s := ax.start {
		w.node(s)
	}
	if s := ax.stop {
		w.node(s)
	}
	if s := ax.step {
		w.node(s)
	}
}

// group_plain_column_name — the NAME of a `$group/NAME` read with exactly one
// plain child step and no predicate (the folded-sum column's only shape).
fn group_plain_column_name(a cx.ProgramNode) ?string {
	if a is cx.ProgramBinding {
		if (a.name == 'group' || a.name == '\$group') && a.path().len == 1 {
			st0 := a.path()[0]
			if st0.kind == .child && st0.kind_test == .none && st0.computed_name == ''
				&& st0.name != '' && st0.predicates.len == 0 {
				return st0.name
			}
		}
	}
	return none
}
