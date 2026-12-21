module cx

// lint_l018.v — CX-L018: an attribute value written sigil-free whose text is a
// `[?const]` or `[?def]` name declared in the program or module (cx-core-data#40's
// sibling #39, routed from cx-core-code#42).
//
// ATTRU-1: a sigil-free attribute value is the STRING, so
// `[?const BOX-W 168] [rect a=BOX-W]` builds `a="BOX-W"`, not `a="168"` — the
// evaluator is right and nothing told the author. The finding names the
// declared name and the `$` spelling that reads its value. A quoted value
// (`a='BOX-W'`) is the author saying string and is never flagged; an
// attribute in a `[?quote]` template is data and is not walked.

struct L018Scope {
mut:
	consts map[string]bool
	defs   map[string]bool
	bodies []L011Def
}

fn check_l018_bare_attr_names_declaration(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	mut scope := L018Scope{}
	l018_collect(prog.body, mut scope)
	if scope.consts.len == 0 && scope.defs.len == 0 {
		return
	}
	l018_walk(prog.body, scope, -1, input, mut findings)
	for d in scope.bodies {
		body := parse_program(d.body) or { continue }
		l018_walk(body.body, scope, d.offset, input, mut findings)
	}
}

fn l018_collect(node ProgramNode, mut scope L018Scope) {
	match node {
		ProgramDirective {
			if node.name == 'const' {
				raw := l011_raw_source(node) or { return }
				c := parse_const(raw) or { return }
				scope.consts[c.name] = true
				return
			}
			if node.name == 'def' {
				raw := l011_raw_source(node) or { return }
				def := parse_def(raw) or { return }
				scope.defs[def.name] = true
				mut rel := def.body_start
				if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
					rel = raw.index(def.body) or { -1 }
				}
				if rel >= 0 {
					scope.bodies << L011Def{
						name:   def.name
						body:   def.body
						offset: node.pos().offset + rel
					}
				}
				return
			}
			if node.name == 'quote' {
				return
			}
			for s in node.slots() {
				l018_collect(s.value, mut scope)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l018_collect(it, mut scope)
			}
		}
		Program {
			l018_collect(node.body, mut scope)
		}
		else {}
	}
}

fn l018_walk(node ProgramNode, scope L018Scope, base int, input string, mut findings []Finding) {
	match node {
		ProgramLiteral {
			if node.kind == .cx_element {
				for a in node.attrs() {
					l018_check_attr(node, a, scope, base, input, mut findings)
				}
			}
			if ne := node.name_expr() {
				l018_walk(ne, scope, base, input, mut findings)
			}
			for it in node.items() {
				l018_walk(it, scope, base, input, mut findings)
			}
			for a in node.attrs() {
				l018_walk(a.value, scope, base, input, mut findings)
			}
		}
		ProgramDirective {
			if node.name == 'quote' || node.name == 'def' || node.name == 'const' {
				return
			}
			for s in node.slots() {
				l018_walk(s.value, scope, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l018_walk(a, scope, base, input, mut findings)
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l018_walk(item.node, scope, base, input, mut findings)
			}
		}
		Program {
			l018_walk(node.body, scope, base, input, mut findings)
		}
		else {}
	}
}

fn l018_check_attr(el ProgramLiteral, a ProgramAttr, scope L018Scope, base int, input string, mut findings []Finding) {
	v := a.value
	if v !is ProgramLiteral {
		return
	}
	lit := v as ProgramLiteral
	if lit.kind != .string_lit {
		return
	}
	name := lit.str_val()
	what := if name in scope.consts {
		'[?const ${name}]'
	} else if name in scope.defs {
		'[?def ${name}]'
	} else {
		return
	}
	// A quoted value is the author saying string: read the source byte the
	// value starts at.
	abs := if base < 0 { lit.pos().offset } else { base + lit.pos().offset }
	if abs >= 0 && abs < input.len && (input[abs] == `'` || input[abs] == `"`) {
		return
	}
	if abs < 0 || abs + name.len > input.len || input[abs..abs + name.len] != name {
		// The position does not land on the bare text: do not guess.
		return
	}
	line, col := l011_position(lit.pos(), base, input)
	findings << Finding{
		check:      'CX-L018'
		severity:   .warn
		message:    '`${a.name}=${name}` is the string \'${name}\' (a sigil-free attribute value is text, ATTRU-1), not the value of ${what}; write `${a.name}=\$${name}` for its value'
		line:       line
		col:        col
		suggestion: 'write ${a.name}=\$${name} to read ${what}, or quote it (${a.name}=\'${name}\') to keep the string'
	}
}
