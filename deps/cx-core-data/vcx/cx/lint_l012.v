@[has_globals]
module cx

// lint_l012.v — CX-L012: a `[?def]` that shadows a builtin (cx-private#1812
// gap-183, GAPS-1).
//
// A module-level or program-level `[?def div …]` rebinds `$div` for the WHOLE
// program or module (code.md §6.1: a user def shadows the builtin), so every
// `[$div …]` there — the def's own body included — calls the def. Nothing said
// so: `cx lint` reported nothing even for `[?def div ($p $q) [$div $p $q]]`,
// which is unbounded self-recursion, and the first symptom in the measured
// port was a `[?match] no match` deep inside a reduce. The finding names the
// shadowed builtin and the escape that always reaches it, `[$builtin:NAME …]`.
//
// WHICH NAMES. Lint is Ring 0 and cannot import the evaluator's builtin table,
// so the evaluator REGISTERS its names here at init (register_lint_builtin_names,
// called from `code`'s init with the §6.5.x builtin set — the table `cx:builtins`
// publishes), the way ring_registry.v turns a ring's references around. A build
// without the evaluator registers none and the check reports nothing rather
// than guessing.

//
// cx-core-data#54: the evaluator may register a PREDICATE instead
// (register_lint_builtin_pred) — so its builtin table is built on the first
// [?def] lint asks about, never at every process's start-up. A registered
// predicate wins over the name list; with neither, the check reports nothing.

__global (
	g_lint_builtin_names    map[string]bool
	g_lint_builtin_pred_set bool
	g_lint_builtin_pred     fn (string) bool
)

// register_lint_builtin_names installs the builtin names CX-L012 checks a
// `[?def]` name against. Called once, at init, before any lint runs.
pub fn register_lint_builtin_names(names []string) {
	mut m := map[string]bool{}
	for n in names {
		m[n] = true
	}
	g_lint_builtin_names = m.move()
}

// register_lint_builtin_pred installs the predicate CX-L012 asks whether a
// `[?def]` name is a builtin — the lazy twin of register_lint_builtin_names
// (cx-core-data#54), as register_lint_fn_value_names is CX-L013's. Called
// once, at init, before any lint runs; the predicate itself runs only when a
// lint meets a [?def].
pub fn register_lint_builtin_pred(pred fn (string) bool) {
	g_lint_builtin_pred = pred
	g_lint_builtin_pred_set = true
}

// l012_is_builtin answers from the registered predicate when there is one,
// else from the registered name list.
fn l012_is_builtin(name string) bool {
	if g_lint_builtin_pred_set {
		return g_lint_builtin_pred(name)
	}
	return name in g_lint_builtin_names
}

fn check_l012_def_shadows_builtin(input string, mut findings []Finding) {
	if g_lint_builtin_names.len == 0 && !g_lint_builtin_pred_set {
		return
	}
	prog := parse_program(input) or { return }
	l012_walk(prog.body, mut findings)
}

fn l012_walk(node ProgramNode, mut findings []Finding) {
	match node {
		ProgramDirective {
			if node.name == 'quote' {
				return
			}
			if node.name == 'def' {
				raw := l011_raw_source(node) or { return }
				def := parse_def(raw) or { return }
				if l012_is_builtin(def.name) {
					self_call := def.body.contains('[\$${def.name} ') || def.body.contains('[\$${def.name}]')
					tail := if self_call {
						' — its own body\'s [\$${def.name} …] calls this def, not the builtin'
					} else {
						''
					}
					findings << Finding{
						check:      'CX-L012'
						severity:   .warn
						message:    '[?def ${def.name}] shadows the builtin `${def.name}`: every [\$${def.name} …] in this program or module calls the def${tail}'
						line:       node.pos().line
						col:        node.pos().col
						suggestion: 'call the builtin as [\$builtin:${def.name} …], or rename the def'
					}
				}
				return
			}
			for s in node.slots() {
				l012_walk(s.value, mut findings)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l012_walk(it, mut findings)
			}
		}
		Program {
			l012_walk(node.body, mut findings)
		}
		else {}
	}
}
