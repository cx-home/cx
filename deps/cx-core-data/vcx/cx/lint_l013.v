@[has_globals]
module cx

// lint_l013.v — CX-L013: a `[?def]` body reads a variable nothing in scope
// binds (cx-private#1821 §13, gap-289; GAPS-2).
//
// `$y` in `[?def f ($x) [+ $y 1]]` is resolvable without running: a def body
// sees its parameters, the binders of the forms around each read, and its
// module's (or program's) consts and defs — "nothing else" (code.md §12.2.2;
// eval_def captures no bindings, a call frame's free names resolve in the
// defining scope). `cx lint` reported nothing; the refusal (CXER0001
// "unbound variable $y") waited for the call. The finding names the variable
// and the def.
//
// NO FALSE POSITIVES is the design rule, so the walk OVER-approximates every
// scope rather than modelling evaluation order:
//   - a binding form's binders are in scope for its WHOLE subtree (a [?let]'s
//     clauses see each other, a [?match]'s arms see every arm's captures);
//   - the forms whose binders are read here are the ones the evaluator binds
//     with: [?fn] / [?def] parameters, [?let] and [?loop] `[= $x V]` and
//     `[= PATTERN V]` clauses, [?match] patterns (`[case P …]` and the chain's
//     odd positionals), and [?for] generator / binding clauses and their
//     patterns, with the group-by names ($key $count $group);
//   - a directive this check does not know binds every `$name` written
//     anywhere inside it, so nothing under it is ever flagged;
//   - a `[?def]` nested in another form keeps the enclosing binders too;
//   - module and program `[?const]` and `[?def]` names, a qualified name
//     (`$m:pi`), the reserved `$_`-family, the names the evaluator and the
//     platform bind implicitly (l013_implicit_names) and every name the
//     evaluator resolves as a function VALUE (a bare `$floor`) are bound.
// Path predicates, computed step names, slices, CXPath expressions, quoted
// templates (except their unquote holes) and patterns are not read at all.
//
// WHICH FUNCTION VALUES. Lint is Ring 0 and cannot import the evaluator, so
// the evaluator registers its function-value predicate (builtin_fn_name, the
// rule eval_binding_opt's D1 fallback applies) at init through
// register_lint_fn_value_names, as CX-L012's builtin names are registered. A
// build without the evaluator registers none and this check reports nothing
// rather than guessing which bare names are callables.

__global (
	g_lint_fn_value_set  bool
	g_lint_fn_value_pred fn (string) bool
)

// register_lint_fn_value_names installs the predicate CX-L013 asks whether a
// bare `$name` that nothing binds is a function value the evaluator resolves
// (code.md §6.3, D1). Called once, at init, before any lint runs.
pub fn register_lint_fn_value_names(pred fn (string) bool) {
	g_lint_fn_value_pred = pred
	g_lint_fn_value_set = true
}

// l013_implicit_names are bound without a binder the program writes: `$doc` /
// `$input` (the block and the select lane bind the input document), `$err`
// ([?fallback]'s recover-with body), `$key` / `$count` / `$group` ([?for]'s
// group-by frame), and the platform's `$request` (a served handler),
// `$test-target` and `$store` (a coordination defining scope).
const l013_implicit_names = ['doc', 'input', 'err', 'key', 'count', 'group', 'request', 'test-target',
	'store']

// l013_transparent_directives bind nothing a program names: every `$name` read
// under them is read in the enclosing scope (`[?pipe]` binds only `$_`).
const l013_transparent_directives = ['if', 'else', 'do', 'pipe', 'str', 'attr', 'entry', 'map',
	'reduce', 'filter', 'take', 'drop', 'zip', 'enumerate', 'chunks', 'concat', 'cycle', 'scan',
	'flatten', 'partition', 'group-by', 'to-sequence', 'to-array', 'to-map', 'view', 'views', 'unquote',
	'splice', 'meta']

struct L013Ctx {
	input string
mut:
	global   map[string]bool
	def_name string
	reported map[string]bool
	findings []Finding
}

fn check_l013_unbound_variable(input string, mut findings []Finding) {
	if !g_lint_fn_value_set {
		return
	}
	prog := parse_program(input) or { return }
	mut ctx := L013Ctx{
		input: input
	}
	l013_collect_globals(prog.body, mut ctx.global)
	for n in l013_implicit_names {
		ctx.global[n] = true
	}
	l013_walk(prog.body, map[string]bool{}, false, -1, mut ctx)
	findings << ctx.findings
}

// l013_collect_globals gathers every `[?const]` and `[?def]` name the file
// declares, at any depth outside a quoted template: module scope is
// order-independent (§12.5) and a program's consts live in its scope.
fn l013_collect_globals(node ProgramNode, mut out map[string]bool) {
	match node {
		ProgramDirective {
			if node.name == 'quote' {
				return
			}
			if node.name == 'def' || node.name == 'const' {
				if raw := l011_raw_source(node) {
					if node.name == 'def' {
						if def := parse_def(raw) {
							out[def.name.trim_left('$')] = true
						}
					} else {
						if cst := parse_const(raw) {
							out[cst.name.trim_left('$')] = true
						}
					}
				}
				return
			}
			for s in node.slots() {
				l013_collect_globals(s.value, mut out)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l013_collect_globals(it, mut out)
			}
			for s in node.slots() {
				l013_collect_globals(s.value, mut out)
			}
		}
		ProgramCall {
			for a in node.args() {
				l013_collect_globals(a, mut out)
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l013_collect_globals(item.node, mut out)
			}
		}
		Program {
			l013_collect_globals(node.body, mut out)
		}
		else {}
	}
}

// l013_all_names collects every name the subtree could bind: each `$name`
// written anywhere in it (a pattern's captures included), a pattern head's or
// attribute rest's bind, a [?for] clause's bind, and a parameter list's
// names. Used for binder positions and, generously, for unknown directives.
fn l013_all_names(node ProgramNode, mut out map[string]bool) {
	match node {
		ProgramBinding {
			out[node.name] = true
		}
		ProgramPattern {
			if node.head.bind != '' {
				out[node.head.bind] = true
			}
			for a in node.attrs {
				if a.bind != '' {
					out[a.bind] = true
				}
				if v := a.value {
					l013_all_names(v, mut out)
				}
			}
			for b in node.body {
				l013_all_names(b, mut out)
			}
		}
		ProgramDirective {
			for s in node.slots() {
				l013_all_names(s.value, mut out)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l013_all_names(ne, mut out)
			}
			for it in node.items() {
				l013_all_names(it, mut out)
			}
			for a in node.attrs() {
				l013_all_names(a.value, mut out)
			}
			for s in node.slots() {
				l013_all_names(s.value, mut out)
			}
			for p in node.def_params() {
				out[p.name] = true
				l013_pattern_param_names(p, mut out)
			}
		}
		ProgramCall {
			for a in node.args() {
				l013_all_names(a, mut out)
			}
		}
		ProgramForComp {
			for c in node.clauses {
				if c.bind != '' {
					out[c.bind] = true
				}
			}
			for item in for_comp_children(node) {
				l013_all_names(item.node, mut out)
			}
		}
		Program {
			l013_all_names(node.body, mut out)
		}
		else {}
	}
}

fn l013_extend(scope map[string]bool, names map[string]bool) map[string]bool {
	mut out := scope.clone()
	for k, _ in names {
		out[k] = true
	}
	return out
}

fn l013_read(name string, pos Position, scope map[string]bool, check bool, base int, mut ctx L013Ctx) {
	if !check || name == '' || name.starts_with('_') || name.contains(':') {
		return
	}
	if name in scope || name in ctx.global {
		return
	}
	if g_lint_fn_value_pred(name) {
		return
	}
	key := '${ctx.def_name}\x00${name}'
	if key in ctx.reported {
		return
	}
	ctx.reported[key] = true
	line, col := l011_position(pos, base, ctx.input)
	ctx.findings << Finding{
		check:      'CX-L013'
		severity:   .warn
		message:    '[?def ${ctx.def_name}] reads \$${name}, which nothing in scope binds — no parameter, no [?let] / [?for] / [?match] / [?fn] binder around it and no [?const] or [?def] of that name; a call refuses it as an unbound variable (CXER0001)'
		line:       line
		col:        col
		suggestion: 'declare \$${name} as a parameter of ${ctx.def_name}, bind it with [?let [= \$${name} …] …], or correct the spelling'
	}
}

// l013_walk walks `node` with `scope` (the binders around it). `check` is true
// inside a `[?def]` body; outside one nothing is reported and the walk only
// carries scope down to the defs it reaches. `base` maps a def body's
// positions back into the file (l011_position).
fn l013_walk(node ProgramNode, scope map[string]bool, check bool, base int, mut ctx L013Ctx) {
	match node {
		ProgramBinding {
			l013_read(node.name, node.pos(), scope, check, base, mut ctx)
		}
		ProgramCall {
			for a in node.args() {
				l013_walk(a, scope, check, base, mut ctx)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l013_walk(ne, scope, check, base, mut ctx)
			}
			for it in node.items() {
				l013_walk(it, scope, check, base, mut ctx)
			}
			for a in node.attrs() {
				l013_walk(a.value, scope, check, base, mut ctx)
			}
			for s in node.slots() {
				l013_walk(s.value, scope, check, base, mut ctx)
			}
		}
		ProgramDirective {
			l013_directive(node, scope, check, base, mut ctx)
		}
		ProgramForComp {
			l013_for(node, scope, check, base, mut ctx)
		}
		Program {
			l013_walk(node.body, scope, check, base, mut ctx)
		}
		else {}
	}
}

fn l013_directive(d ProgramDirective, scope map[string]bool, check bool, base int, mut ctx L013Ctx) {
	match d.name {
		'quote' {
			for s in d.slots() {
				l013_holes(s.value, scope, check, base, mut ctx)
			}
		}
		'def' {
			// A def inside a function body is refused at load (CXER0204) and by
			// lint's own def-body pass; only a def reached outside one is read.
			if check {
				return
			}
			l013_def(d, scope, mut ctx)
		}
		'lib', 'const' {}
		'fn' {
			mut params := map[string]bool{}
			mut body_from := 0
			positionals := d.slots().filter(it.kind == .positional)
			if positionals.len >= 2 {
				first := positionals[0]
				if first.value is ProgramLiteral || first.value is ProgramBinding {
					l013_all_names(first.value, mut params)
					body_from = 1
				}
			}
			inner := l013_extend(scope, params)
			mut pi := 0
			for s in d.slots() {
				if s.kind == .positional {
					pi++
					if pi <= body_from {
						continue
					}
				}
				l013_walk(s.value, inner, check, base, mut ctx)
			}
		}
		'let', 'loop' {
			mut binders := map[string]bool{}
			for s in d.slots() {
				v := s.value
				if s.kind == .labeled && s.label == 'bind' {
					if v is ProgramLiteral && v.kind == .string_lit {
						binders[v.str_val()] = true
					}
					continue
				}
				if v is ProgramLiteral && v.kind == .cx_element && v.name() == '=' && v.items().len > 0 {
					l013_all_names(v.items()[0], mut binders)
				} else if v is ProgramCall && v.name == program_let_destructure_name && v.args().len > 0 {
					l013_all_names(v.args()[0], mut binders)
				}
			}
			inner := l013_extend(scope, binders)
			for s in d.slots() {
				l013_walk(s.value, inner, check, base, mut ctx)
			}
		}
		'match' {
			mut binders := map[string]bool{}
			mut pi := 0
			for s in d.slots() {
				if s.kind == .labeled && s.label == 'case' {
					l013_all_names(s.value, mut binders)
				} else if s.kind == .positional {
					if pi % 2 == 1 {
						l013_all_names(s.value, mut binders)
					}
					pi++
				}
			}
			inner := l013_extend(scope, binders)
			pi = 0
			for s in d.slots() {
				if s.kind == .labeled {
					if s.label in ['case', 'of', 'else'] {
						continue
					}
					l013_walk(s.value, inner, check, base, mut ctx)
				} else {
					if pi % 2 == 0 {
						l013_walk(s.value, inner, check, base, mut ctx)
					}
					pi++
				}
			}
		}
		else {
			if d.name in l013_transparent_directives {
				for s in d.slots() {
					l013_walk(s.value, scope, check, base, mut ctx)
				}
				return
			}
			// Not a form this check models: every name written inside it may
			// be one it binds, so nothing under it is reported — the walk
			// still reaches the defs it holds.
			mut names := map[string]bool{}
			l013_all_names(ProgramNode(d), mut names)
			inner := l013_extend(scope, names)
			for s in d.slots() {
				l013_walk(s.value, inner, check, base, mut ctx)
			}
		}
	}
}

// l013_holes walks a quoted template for the holes that re-enter evaluation.
fn l013_holes(node ProgramNode, scope map[string]bool, check bool, base int, mut ctx L013Ctx) {
	match node {
		ProgramDirective {
			if node.name == 'unquote' || node.name == 'splice' {
				for s in node.slots() {
					l013_walk(s.value, scope, check, base, mut ctx)
				}
				return
			}
			for s in node.slots() {
				l013_holes(s.value, scope, check, base, mut ctx)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l013_holes(ne, scope, check, base, mut ctx)
			}
			for it in node.items() {
				l013_holes(it, scope, check, base, mut ctx)
			}
			for a in node.attrs() {
				l013_holes(a.value, scope, check, base, mut ctx)
			}
		}
		ProgramCall {
			for a in node.args() {
				l013_holes(a, scope, check, base, mut ctx)
			}
		}
		else {}
	}
}

fn l013_for(f ProgramForComp, scope map[string]bool, check bool, base int, mut ctx L013Ctx) {
	mut binders := map[string]bool{}
	for c in f.clauses {
		if c.bind != '' {
			binders[c.bind] = true
		}
		if pat := c.pattern {
			l013_all_names(pat, mut binders)
		}
		if c.kind == .generator {
			// `[in PATTERN SRC]` carries its pattern in `expr`; a bare pattern
			// generator carries it as the source.
			if e := c.expr {
				l013_all_names(e, mut binders)
			}
			if src := c.source {
				if src is ProgramPattern {
					l013_all_names(src, mut binders)
				}
			}
		}
	}
	inner := l013_extend(scope, binders)
	for c in f.clauses {
		if src := c.source {
			if src !is ProgramPattern {
				l013_walk(src, inner, check, base, mut ctx)
			}
		}
		if c.kind != .generator {
			for e in c.expr_nodes() {
				l013_walk(e, inner, check, base, mut ctx)
			}
		}
	}
	l013_walk(f.yield, inner, check, base, mut ctx)
	if yv := f.yield_value {
		l013_walk(yv, inner, check, base, mut ctx)
	}
}

// l013_def checks one `[?def]`: its parameters join the enclosing scope and
// its body — raw source in the program reading — is parsed and walked with
// its positions mapped back into the file, as CX-L011 maps them.
fn l013_def(d ProgramDirective, scope map[string]bool, mut ctx L013Ctx) {
	raw := l011_raw_source(d) or { return }
	def := parse_def(raw) or { return }
	mut rel := def.body_start
	if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
		rel = raw.index(def.body) or { return }
	}
	body := parse_program(def.body) or { return }
	mut params := map[string]bool{}
	for p in def.params {
		params[p.name] = true
		l013_pattern_param_names(p, mut params)
	}
	saved := ctx.def_name
	ctx.def_name = def.name
	l013_walk(body.body, l013_extend(scope, params), true, d.pos().offset + rel, mut ctx)
	ctx.def_name = saved
}

// l013_pattern_param_names adds the names a DESTRUCTURING parameter binds
// (cx-private#1843 §9; GAPS-2's pattern parameter `[?def f (($a, $b)) …]`):
// its pattern's captures are in scope in the body, so a read of one is never
// an unbound name.
fn l013_pattern_param_names(p DefParam, mut out map[string]bool) {
	pat := p.pattern or { return }
	prog := parse_program(pat) or { return }
	l013_all_names(prog.body, mut out)
}
