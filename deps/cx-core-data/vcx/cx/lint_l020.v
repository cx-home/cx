@[has_globals]
module cx

// lint_l020.v — CX-L020: a pure `[?def]` (pure by default or spelled) whose
// body calls an impure builtin or an impure def (cx-core-code#195).
//
// The run refuses such a def when it is registered (CXER0233
// E_PURITY_VIOLATION, code.md §6.5.x): the missing `impure` is decidable from
// the call's target, so lint says it before the program runs.
//
// WHICH CALLS. Lint is Ring 0 and cannot import the evaluator's purity
// classification, so the evaluator REGISTERS its static purity check here at
// init (register_lint_def_purity), as it registers CX-L012's builtin names: the
// one checker the def's registration runs, handed the def and its sibling
// defs. A build without the evaluator registers none and the check reports
// nothing rather than guessing.

__global (
	g_lint_def_purity_set bool
	g_lint_def_purity     fn (&DefNode, []&DefNode) string
)

// register_lint_def_purity installs the check CX-L020 asks of each pure def:
// it answers the purity refusal's reason, or '' when the def is pure. Called
// once, at init, before any lint runs.
pub fn register_lint_def_purity(f fn (&DefNode, []&DefNode) string) {
	g_lint_def_purity = f
	g_lint_def_purity_set = true
}

struct L020Def {
	def  &DefNode
	line int
	col  int
}

fn check_l020_pure_def_calls_impure(input string, mut findings []Finding) {
	if !g_lint_def_purity_set {
		return
	}
	prog := parse_program(input) or { return }
	mut defs := []L020Def{}
	l020_collect(prog.body, mut defs)
	mut all := []&DefNode{cap: defs.len}
	for d in defs {
		all << d.def
	}
	for d in defs {
		if d.def.purity != .pure_ {
			continue
		}
		reason := g_lint_def_purity(d.def, all)
		if reason == '' {
			continue
		}
		spelled := if d.def.purity_explicit { 'declared pure' } else { 'pure by default' }
		findings << Finding{
			check:      'CX-L020'
			severity:   .error_severity
			message:    '[?def ${d.def.name}] is ${spelled} but its body is not: ${reason} — the run refuses it (CXER0233)'
			line:       d.line
			col:        d.col
			suggestion: 'declare it impure: [?def ${d.def.name} impure (…) …]'
		}
	}
}

fn l020_collect(node ProgramNode, mut out []L020Def) {
	match node {
		ProgramDirective {
			if node.name == 'quote' {
				return
			}
			if node.name == 'def' {
				raw := l011_raw_source(node) or { return }
				def := parse_def(raw) or { return }
				out << L020Def{
					def:  &def
					line: node.pos().line
					col:  node.pos().col
				}
				return
			}
			for s in node.slots() {
				l020_collect(s.value, mut out)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l020_collect(it, mut out)
			}
		}
		Program {
			l020_collect(node.body, mut out)
		}
		else {}
	}
}
