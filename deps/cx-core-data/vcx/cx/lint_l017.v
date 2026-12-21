module cx

// lint_l017.v — CX-L017: a parameter-list entry written without its `$`
// (cx-private#1821 §7, gap-283; GAPS-2).
//
// Every parameter carries the `$` sigil ([153]). An entry `alphabet='ab'`
// after `$x` in `($x alphabet='ab')` is not a parameter: the §12.2.4 reader
// takes the whitespace-separated value after `$x` as `$x`'s POSITIONAL default
// ([153b]), so the def loads, declares no `$alphabet` — a call's
// `alphabet='z'` is ignored and the body's `$alphabet` is unbound — and `cx
// lint` said nothing. The batch brief's own `($n precision=1000)` was the same
// silent spelling. A positional default whose source begins `name=` is that
// shape (a default value expression never does), and the finding names the
// entry and the `$name=default` spelling. Read on every `[?def]` and `[?fn]`
// parameter list outside a quoted template.

fn check_l017_parameter_without_sigil(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	l017_walk(prog.body, -1, input, mut findings)
}

// l017_name_eq answers the `name` of a default source that reads `name=…`.
fn l017_name_eq(src string) ?string {
	s := src.trim_space()
	if s.len == 0 || !(s[0].is_letter() || s[0] == `_`) {
		return none
	}
	mut i := 0
	for i < s.len && (s[i].is_letter() || s[i].is_digit() || s[i] == `_` || s[i] == `-`) {
		i++
	}
	if i < s.len && s[i] == `=` && (i + 1 >= s.len || s[i + 1] != `=`) {
		return s[..i]
	}
	return none
}

fn l017_params(params []DefParam, what string, pos Position, base int, input string, mut findings []Finding) {
	line, col := l011_position(pos, base, input)
	for p in params {
		if p.is_named || p.is_rest {
			continue
		}
		src := p.default or { continue }
		name := l017_name_eq(src) or { continue }
		entry := src.trim_space()
		findings << Finding{
			check:      'CX-L017'
			severity:   .warn
			message:    'parameter-list entry `${entry}` of ${what} has no `\$`: it is read as \$${p.name}\'s positional default and declares no parameter — a call\'s ${name}= is ignored and \$${name} is unbound in the body'
			line:       line
			col:        col
			suggestion: 'write `\$${entry}` — a named parameter with its default ([153c])'
		}
	}
}

fn l017_walk(node ProgramNode, base int, input string, mut findings []Finding) {
	match node {
		ProgramLiteral {
			if node.def_params().len > 0 {
				l017_params(node.def_params(), 'a [?fn]', node.pos(), base, input, mut findings)
			}
			if ne := node.name_expr() {
				l017_walk(ne, base, input, mut findings)
			}
			for it in node.items() {
				l017_walk(it, base, input, mut findings)
			}
			for a in node.attrs() {
				l017_walk(a.value, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l017_walk(a, base, input, mut findings)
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
					l017_params(def.params, '[?def ${def.name}]', node.pos(), base, input, mut findings)
					// a [?fn] in the body carries its own list
					mut rel := def.body_start
					if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
						rel = raw.index(def.body) or { return }
					}
					body := parse_program(def.body) or { return }
					l017_walk(body.body, node.pos().offset + rel, input, mut findings)
				}
				else {
					for s in node.slots() {
						l017_walk(s.value, base, input, mut findings)
					}
				}
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l017_walk(item.node, base, input, mut findings)
			}
		}
		Program {
			l017_walk(node.body, base, input, mut findings)
		}
		else {}
	}
}
