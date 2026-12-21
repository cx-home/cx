module main

import cx
import code

// ── The post-FILE cx-flag warning (#1424, RULED: OL-10) ──────────────────────
//
// The positional rule (PYE-2, spec/03-approved/misc/cli.md §3.7) stops flag parsing AT the
// resource: in `cx prog.cx --allow-read` the grant is the PROGRAM's argv. That
// grammar is not changing — a CX program may legitimately take an argument
// spelled like a cx flag — but the spelling reads as a grant, grants nothing,
// and the program then fails closed with `CXER0271` and no usage error at all,
// while `cx --help` promised "nothing is ignored". #1424 measured exactly that.
//
// So the trap speaks: ONE line on stderr naming the argument and the binding
// order. argv, stdout and the exit status are untouched — a program parsing its
// own argv never sees the line.
//
// It stays SILENT when the program's own `[argspec]` declares the argument
// (`stdlib/env.md` §3.2): a program that takes `--strict` on purpose
// (`scripts/compare_bench.cx` does) is using its argv exactly as designed, and
// a diagnostic there would be noise, not news.

// cx_run_flag_names returns every flag name the run surface accepts BEFORE the
// resource. It is DERIVED from the parse loop's own tables — run_mode_flags,
// run_switch_flags, run_value_flags (main.v) and code.capability_names() —
// because membership in those tables is what makes a token a cx flag: the loop
// accepts exactly them and exits 2 on everything else. One table, two readers,
// so the warning can neither name a flag the parser rejects nor miss one it
// takes.
fn cx_run_flag_names() []string {
	mut names := []string{}
	for m in run_mode_flags {
		names << '--' + m
	}
	for s in run_switch_flags {
		names << s
	}
	for v in run_value_flags {
		names << v
	}
	for c in code.capability_names() {
		names << '--allow-' + c
	}
	return names
}

// warn_post_file_cx_flags prints one stderr line per post-FILE argument spelled
// like a cx flag, unless the program's [argspec] declares it. The program source
// is parsed only when there is something to say.
fn warn_post_file_cx_flags(prog_args []string, program_src string) {
	names := cx_run_flag_names()
	mut suspect := []string{}
	for a in prog_args {
		// cx-core-code#144: after a `--` nothing is a cx flag (the end-of-options
		// convention) — a program forwarding a cx command line is not warned about
		// it. argv still carries the `--`.
		if a == '--' {
			break
		}
		if !a.starts_with('--') {
			continue
		}
		if a.all_before('=') in names {
			suspect << a
		}
	}
	if suspect.len == 0 {
		return
	}
	declared := argspec_declared_flags(program_src)
	for a in suspect {
		nm := a.all_before('=')[2..]
		if nm in declared {
			continue
		}
		eprintln("cx: '${a}' after FILE is program argv, not a cx flag — flags bind before FILE (cx [flags] FILE [args])")
	}
}

// argspec_declared_flags collects the long flag names a program's `[argspec]`
// declares — `[flag name=…]` per stdlib/env.md §3.2. The PROGRAM reading is
// parsed (the data reading rejects most programs outright), and a source that
// does not parse declares nothing: the warning then prints, which is the
// fail-loud side of the choice.
fn argspec_declared_flags(src string) []string {
	prog := cx.parse_program(src) or { return []string{} }
	mut out := []string{}
	collect_argspec_flags(prog.body, mut out)
	return out
}

// collect_argspec_flags walks the program AST for `[argspec]` element literals.
// The node shapes that can CARRY one are descended — the directive slots
// (`[?let [= $spec [argspec …]]]`), call arguments (`[$env:parse-args
// [argspec …]]`), element items and element attribute values — plus the two
// module directives whose body the program parser keeps as a RAW SOURCE span
// rather than as AST (`[?const ARG_SPEC [argspec …]]`, the spelling every
// script in this repo uses, and `[?def]`): those re-parse through their own
// parser, exactly as eval does.
fn collect_argspec_flags(node cx.ProgramNode, mut out []string) {
	match node {
		cx.Program {
			collect_argspec_flags(node.body, mut out)
		}
		cx.ProgramDirective {
			if node.name == 'const' || node.name == 'def' {
				collect_argspec_flags_in_module_directive(node, mut out)
				return
			}
			for s in node.slots() {
				collect_argspec_flags(s.value, mut out)
			}
		}
		cx.ProgramCall {
			for a in node.args() {
				collect_argspec_flags(a, mut out)
			}
		}
		cx.ProgramLiteral {
			if node.name() == 'argspec' {
				for it in node.items() {
					if it is cx.ProgramLiteral {
						if it.name() == 'flag' {
							for at in it.attrs() {
								if at.name == 'name' {
									if v := program_attr_text(at.value) {
										out << v
									}
								}
							}
						}
					}
				}
			}
			for it in node.items() {
				collect_argspec_flags(it, mut out)
			}
			for at in node.attrs() {
				collect_argspec_flags(at.value, mut out)
			}
		}
		else {}
	}
}

// collect_argspec_flags_in_module_directive re-parses a `[?const]` / `[?def]`
// raw-source span. The program parser defers those two to the module loader's
// own parsers (program_parser.v parse_module_directive), so their bodies reach
// the AST as ONE string literal; reading them any other way would mean a second
// grammar for the same directive.
fn collect_argspec_flags_in_module_directive(node cx.ProgramDirective, mut out []string) {
	for s in node.slots() {
		if s.label != 'raw-source' {
			continue
		}
		raw := program_attr_text(s.value) or { continue }
		mut body := ''
		if node.name == 'const' {
			cn := cx.parse_const(raw) or { continue }
			body = cn.value_source
		} else {
			dn := cx.parse_def(raw) or { continue }
			body = dn.body
		}
		if body == '' {
			continue
		}
		inner := cx.parse_program(body) or { continue }
		collect_argspec_flags(inner.body, mut out)
	}
}

// program_attr_text reads an element attribute's value as text — the quoted
// (`name="strict"`) and bare (`name=verbose`) spellings both reach here as a
// string literal; a computed attribute value (`name=$x`) has no text at parse
// time and declares nothing.
fn program_attr_text(n cx.ProgramNode) ?string {
	if n is cx.ProgramLiteral {
		if n.str_val() != '' {
			return n.str_val()
		}
		if n.src() != '' {
			return n.src()
		}
	}
	return none
}
