module cx

// lint_l019.v — CX-L019: a call whose head is a parameter that also names a
// `[?def]` or a builtin (cx-private#1843 §2).
//
// A non-callable binding never captures a call (code.md §6.1, #1135; cases
// program-shadow-007/008): `[$f 2]` whose `$f` holds a plain value falls
// through to the `[?def f]` or the builtin of that name. So in
//   [?def f ($m) [* $m 10]] [?def g ($f) ($f, [$f 2])] [$g 'x']
// the same `$f` reads as the parameter's value and calls the def, answering
// `(x, 20)` at exit 0, where a file with no `[?def f]` refuses the call as not
// callable. The run keeps the ruled parity; lint names the hazard.
//
// WHICH BINDERS. Only parameters — of the `[?def]` itself and of each `[?fn]`
// inside its body — are read: they are the binders in scope across the whole
// body, so a parameter written as a call head is a parameter called (or, when
// it holds a value, the def/builtin reached through it). Other binders are
// left alone, so a finding never names a binding a call cannot see.

fn check_l019_param_call_head(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	mut defs := map[string]bool{}
	l019_collect_defs(prog.body, mut defs)
	l019_walk_top(prog.body, defs, input, mut findings)
}

fn l019_collect_defs(node ProgramNode, mut out map[string]bool) {
	match node {
		ProgramDirective {
			if node.name == 'quote' {
				return
			}
			if node.name == 'def' {
				if raw := l011_raw_source(node) {
					if def := parse_def(raw) {
						out[def.name.trim_left('$')] = true
					}
				}
				return
			}
			for s in node.slots() {
				l019_collect_defs(s.value, mut out)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l019_collect_defs(it, mut out)
			}
		}
		Program {
			l019_collect_defs(node.body, mut out)
		}
		else {}
	}
}

fn l019_walk_top(node ProgramNode, defs map[string]bool, input string, mut findings []Finding) {
	match node {
		ProgramDirective {
			if node.name == 'quote' {
				return
			}
			if node.name == 'def' {
				l019_def(node, defs, input, mut findings)
				return
			}
			for s in node.slots() {
				l019_walk_top(s.value, defs, input, mut findings)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l019_walk_top(it, defs, input, mut findings)
			}
		}
		Program {
			l019_walk_top(node.body, defs, input, mut findings)
		}
		else {}
	}
}

struct L019Ctx {
	input    string
	def_name string
	base     int
	defs     map[string]bool
mut:
	reported map[string]bool
}

fn l019_def(d ProgramDirective, defs map[string]bool, input string, mut findings []Finding) {
	raw := l011_raw_source(d) or { return }
	def := parse_def(raw) or { return }
	mut rel := def.body_start
	if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
		rel = raw.index(def.body) or { return }
	}
	body := parse_program(def.body) or { return }
	mut params := map[string]bool{}
	for p in def.params {
		params[p.name.trim_left('$')] = true
		l013_pattern_param_names(p, mut params)
	}
	mut ctx := L019Ctx{
		input:    input
		def_name: def.name
		base:     d.pos().offset + rel
		defs:     defs
	}
	l019_walk(body.body, params, mut ctx, mut findings)
}

fn l019_walk(node ProgramNode, params map[string]bool, mut ctx L019Ctx, mut findings []Finding) {
	match node {
		ProgramCall {
			name := node.name.trim_left('$')
			if name in params && (name in ctx.defs || l012_is_builtin(name))
				&& name !in ctx.reported {
				ctx.reported[name] = true
				target := if name in ctx.defs { 'the [?def ${name}]' } else { 'the builtin `${name}`' }
				line, col := l011_position(node.pos(), ctx.base, ctx.input)
				findings << Finding{
					check:      'CX-L019'
					severity:   .warn
					message:    '[?def ${ctx.def_name}] calls its parameter \$${name}, which ${target} also names: when \$${name} holds a value that is not callable the call reaches ${target} instead of refusing (code.md §6.1: a non-callable binding never captures a call)'
					line:       line
					col:        col
					suggestion: 'rename the parameter, or the def'
				}
			}
			for a in node.args() {
				l019_walk(a, params, mut ctx, mut findings)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l019_walk(ne, params, mut ctx, mut findings)
			}
			for it in node.items() {
				l019_walk(it, params, mut ctx, mut findings)
			}
			for a in node.attrs() {
				l019_walk(a.value, params, mut ctx, mut findings)
			}
			for s in node.slots() {
				l019_walk(s.value, params, mut ctx, mut findings)
			}
		}
		ProgramDirective {
			if node.name in ['quote', 'def'] {
				return
			}
			if node.name == 'fn' {
				mut inner := params.clone()
				mut body_from := 0
				positionals := node.slots().filter(it.kind == .positional)
				if positionals.len >= 2 {
					first := positionals[0]
					if first.value is ProgramLiteral || first.value is ProgramBinding {
						l013_all_names(first.value, mut inner)
						body_from = 1
					}
				}
				mut pi := 0
				for s in node.slots() {
					if s.kind == .positional {
						pi++
						if pi <= body_from {
							continue
						}
					}
					l019_walk(s.value, inner, mut ctx, mut findings)
				}
				return
			}
			for s in node.slots() {
				l019_walk(s.value, params, mut ctx, mut findings)
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l019_walk(item.node, params, mut ctx, mut findings)
			}
		}
		Program {
			l019_walk(node.body, params, mut ctx, mut findings)
		}
		else {}
	}
}
