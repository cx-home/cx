module cx

// lint_l014.v — CX-L014: a reserved operator head given an operand count it
// refuses (cx-private#1821 §14, gap-290; GAPS-2).
//
// `[= $a 0 0]` is refused when it runs — comparisons are exactly binary
// (code.md §6.5) — and its arity is known without running. `cx lint` said
// nothing, so the refusal waited for the line to execute. The count each head
// admits is read from operator_arity (operator_arity.v), the table the
// evaluator's eval_operator_element refuses by, so lint and the run agree by
// construction.
//
// Flagged exactly where the evaluator dispatches the operator: an element
// literal in program position whose head is a reserved operator, with no
// attributes and no `_` hole (a hole makes a partial, §6.3a) and no spread
// among its items (a spread's count is not known statically). Walked: the
// program body and every `[?def]` body (positions mapped back into the file,
// as CX-L011 maps them). Not walked: quoted templates (except their unquote
// holes) and patterns. Only a document that is a program is checked — a data
// document's elements are data.

fn check_l014_operator_arity(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	l014_walk(prog.body, -1, input, mut findings)
}

fn l014_items_static(items []ProgramNode) bool {
	for it in items {
		if it is ProgramBinding && it.is_rest() {
			return false
		}
		if it is ProgramCall && (it.name == program_hole_name || it.name == program_spread_name) {
			return false
		}
	}
	return true
}

fn l014_check(n ProgramLiteral, base int, input string, mut findings []Finding) {
	if n.kind != .cx_element || n.attrs().len > 0 || n.slots().len > 0 {
		return
	}
	ar := operator_arity(n.name()) or { return }
	if ar.admits(n.items().len) || !l014_items_static(n.items()) {
		return
	}
	line, col := l011_position(n.pos(), base, input)
	suggestion := if (n.name() == '=' || n.name() == '!=') && n.items().len > 2 {
		'compare two operands at a time — [and [${n.name()} a b] [${n.name()} b c]]'
	} else {
		'give [${n.name()}] ${ar.expected} operand(s)'
	}
	findings << Finding{
		check:      'CX-L014'
		severity:   .warn
		message:    '[${n.name()} …] has ${n.items().len} operand(s), and [${n.name()}] takes ${ar.expected}: the evaluator refuses it — [${n.name()}] wrong arity — expected ${ar.expected} operand(s)'
		line:       line
		col:        col
		suggestion: suggestion
	}
}

fn l014_walk(node ProgramNode, base int, input string, mut findings []Finding) {
	match node {
		ProgramLiteral {
			l014_check(node, base, input, mut findings)
			if ne := node.name_expr() {
				l014_walk(ne, base, input, mut findings)
			}
			for it in node.items() {
				l014_walk(it, base, input, mut findings)
			}
			for a in node.attrs() {
				l014_walk(a.value, base, input, mut findings)
			}
			for s in node.slots() {
				l014_walk(s.value, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l014_walk(a, base, input, mut findings)
			}
		}
		ProgramDirective {
			match node.name {
				'quote' {
					for s in node.slots() {
						l014_holes(s.value, base, input, mut findings)
					}
				}
				'def' {
					if base >= 0 {
						return
					}
					raw := l011_raw_source(node) or { return }
					def := parse_def(raw) or { return }
					mut rel := def.body_start
					if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
						rel = raw.index(def.body) or { return }
					}
					body := parse_program(def.body) or { return }
					l014_walk(body.body, node.pos().offset + rel, input, mut findings)
				}
				'lib', 'const' {}
				'match' {
					// [case P …] and the chain's odd positionals are patterns.
					mut pi := 0
					for s in node.slots() {
						if s.kind == .labeled {
							if s.label != 'case' {
								l014_walk(s.value, base, input, mut findings)
							}
						} else {
							if pi % 2 == 0 {
								l014_walk(s.value, base, input, mut findings)
							}
							pi++
						}
					}
				}
				'let' {
					// A destructuring clause's first argument is a pattern.
					for s in node.slots() {
						v := s.value
						if v is ProgramCall && v.name == program_let_destructure_name && v.args().len == 2 {
							l014_walk(v.args()[1], base, input, mut findings)
							continue
						}
						l014_walk(v, base, input, mut findings)
					}
				}
				else {
					for s in node.slots() {
						l014_walk(s.value, base, input, mut findings)
					}
				}
			}
		}
		ProgramForComp {
			for c in node.clauses {
				if src := c.source {
					if src !is ProgramPattern {
						l014_walk(src, base, input, mut findings)
					}
				}
				if c.kind != .generator {
					for e in c.expr_nodes() {
						l014_walk(e, base, input, mut findings)
					}
				}
			}
			l014_walk(node.yield, base, input, mut findings)
			if yv := node.yield_value {
				l014_walk(yv, base, input, mut findings)
			}
		}
		Program {
			l014_walk(node.body, base, input, mut findings)
		}
		else {}
	}
}

fn l014_holes(node ProgramNode, base int, input string, mut findings []Finding) {
	match node {
		ProgramDirective {
			if node.name == 'unquote' || node.name == 'splice' {
				for s in node.slots() {
					l014_walk(s.value, base, input, mut findings)
				}
				return
			}
			for s in node.slots() {
				l014_holes(s.value, base, input, mut findings)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l014_holes(ne, base, input, mut findings)
			}
			for it in node.items() {
				l014_holes(it, base, input, mut findings)
			}
			for a in node.attrs() {
				l014_holes(a.value, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l014_holes(a, base, input, mut findings)
			}
		}
		else {}
	}
}
