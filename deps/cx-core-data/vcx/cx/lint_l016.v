module cx

// lint_l016.v — CX-L016: an unknown kind name after `::` (cx-private#1821 §1,
// gap-277; GAPS-2).
//
// A value-kind test `$x::T` / `_::T` / `@a::T` in a pattern and a `::T`
// parameter annotation are read by parse_type_expr — the evaluator's checker
// (value_matches_type) and the def parser alike — and a lowercase name that is
// not one of the [157] kind names (kind_names, the list `[cast … :kind]`'s
// vocabulary and the "value-kind name after ::" grammar share) does not parse
// there. The evaluator then ACCEPTS every value: `[case _::integer :y]` matched
// a string, a bool and a float at exit 0, and `($n::nubmer)` constrained
// nothing, and `cx lint` said nothing. The finding names the word and the
// known kinds, with parse_type_expr's own sentence. Capitalized names are
// element-name types and are not checked here.
//
// Walked: the program body and every `[?def]` body (positions mapped back into
// the file), every pattern (a [?match] arm, a [?let] / [?for] destructuring
// clause, a [?for] generator), every `[?def]` and `[?fn]` parameter list.
// Not walked: quoted templates.

fn check_l016_unknown_kind(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	l016_walk(prog.body, -1, input, mut findings)
}

// l016_kind_refusal answers parse_type_expr's refusal when `t` names an
// unknown lowercase kind, none otherwise.
fn l016_kind_refusal(t string) ?string {
	if t == '' {
		return none
	}
	_ := parse_type_expr(t) or {
		m := err.msg()
		if m.contains('unknown kind name') {
			return m
		}
		return none
	}
	return none
}

fn l016_flag(t string, where string, pos Position, base int, input string, mut findings []Finding) {
	refusal := l016_kind_refusal(t) or { return }
	line, col := l011_position(pos, base, input)
	findings << Finding{
		check:      'CX-L016'
		severity:   .warn
		message:    '`::${t}` ${where} is not a kind, and an unknown kind admits EVERY value — the test matches a string, a bool and a float alike (${refusal})'
		line:       line
		col:        col
		suggestion: 'write one of the kind names (int, number, float, string, bool, …) — `::number` admits every int and float'
	}
}

fn l016_params(params []DefParam, what string, pos Position, base int, input string, mut findings []Finding) {
	for p in params {
		src := p.type_expr_source or { continue }
		if _ := p.type_expr {
			continue
		}
		l016_flag(src.trim_space(), 'on parameter \$${p.name} of ${what}', pos, base, input, mut
			findings)
	}
}

fn l016_walk(node ProgramNode, base int, input string, mut findings []Finding) {
	match node {
		ProgramBinding {
			if node.type_test() != '' {
				l016_flag(node.type_test(), 'in a pattern', node.pos(), base, input, mut findings)
			}
		}
		ProgramPattern {
			for a in node.attrs {
				if a.kind == .type_test {
					l016_flag(a.type_name, 'on attribute @${a.name} in a pattern', node.pos,
						base, input, mut findings)
				}
				if v := a.value {
					l016_walk(v, base, input, mut findings)
				}
			}
			for b in node.body {
				l016_walk(b, base, input, mut findings)
			}
		}
		ProgramLiteral {
			if node.def_params().len > 0 {
				l016_params(node.def_params(), 'a [?fn]', node.pos(), base, input, mut findings)
			}
			if ne := node.name_expr() {
				l016_walk(ne, base, input, mut findings)
			}
			for it in node.items() {
				l016_walk(it, base, input, mut findings)
			}
			for a in node.attrs() {
				l016_walk(a.value, base, input, mut findings)
			}
			for s in node.slots() {
				l016_walk(s.value, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l016_walk(a, base, input, mut findings)
			}
		}
		ProgramDirective {
			match node.name {
				'quote', 'lib', 'const' {}
				'def' {
					if base >= 0 {
						return
					}
					raw := l011_raw_source(node) or { return }
					def := parse_def(raw) or { return }
					l016_params(def.params, '[?def ${def.name}]', node.pos(), base, input, mut
						findings)
					mut rel := def.body_start
					if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
						rel = raw.index(def.body) or { return }
					}
					body := parse_program(def.body) or { return }
					l016_walk(body.body, node.pos().offset + rel, input, mut findings)
				}
				else {
					for s in node.slots() {
						l016_walk(s.value, base, input, mut findings)
					}
				}
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l016_walk(item.node, base, input, mut findings)
			}
		}
		Program {
			l016_walk(node.body, base, input, mut findings)
		}
		else {}
	}
}
