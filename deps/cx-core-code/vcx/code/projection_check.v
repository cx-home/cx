module code

import cx

// projection_check.v — cx-core-code#262 (cx pivots projection; code.md §7.2): "A name that is not
// a field is an error at check time when the row type is known, and at run time otherwise." Before
// the program runs, every [?for] whose [select …]/[rename …] shape a record whose fields are known
// from the program text is checked, wherever it stands (a branch that never runs too):
//   - the [yield] is a record literal ({k: v, …}, plain keys) — its keys are the record's fields;
//   - the [yield] is the generator's own $r over a [?let]-bound (or inline) sequence of record
//     literals that all carry the same keys — the row type is those keys.
// Anything else (a parameter, a call's answer, a read file) is checked when it runs
// (project_record). A refusal here is the run-time refusal's message with the check-time note.

const projection_check_note = " (refused before the program runs: the record's fields are known)"

// projection_check refuses the program's first projection that names a field its known record
// does not carry, or renames onto one it carries.
fn projection_check(n cx.ProgramNode) ! {
	pc_walk(n, map[string][]string{})!
}

fn pc_name(s string) string {
	return s.trim_left('$')
}

// pc_record_keys answers a record literal's plain (string) keys, or none.
fn pc_record_keys(n cx.ProgramNode) ?[]string {
	if n is cx.ProgramLiteral && n.kind == .map_lit {
		ks := n.keys()
		if ks.len == 0 || ks.len != n.items().len || n.key_kinds().any(it !in ['', 'string'])
			|| n.decl_kinds().any(it != '') {
			return none
		}
		for item in n.items() {
			if item is cx.ProgramBinding && item.is_rest() {
				return none
			}
		}
		return ks.clone()
	}
	return none
}

// pc_rows_keys answers the fields every record of a sequence literal of record literals carries
// (the same set in each), or none.
fn pc_rows_keys(n cx.ProgramNode) ?[]string {
	if n is cx.ProgramLiteral && n.kind in [.sequence_lit, .array_lit] && n.items().len > 0 {
		first := pc_record_keys(n.items()[0])?
		for item in n.items()[1..] {
			ks := pc_record_keys(item)?
			if ks.len != first.len || ks.any(it !in first) {
				return none
			}
		}
		return first
	}
	return none
}

fn pc_walk(n cx.ProgramNode, env map[string][]string) ! {
	match n {
		cx.Program {
			pc_walk(n.body, env)!
		}
		cx.ProgramCall {
			for a in n.args() {
				pc_walk(a, env)!
			}
		}
		cx.ProgramPattern {
			for c in n.body {
				pc_walk(c, env)!
			}
		}
		cx.ProgramLiteral {
			for c in n.items() {
				pc_walk(c, env)!
			}
			for a in n.attrs() {
				pc_walk(a.value, env)!
			}
		}
		cx.ProgramDirective {
			if n.name == 'let' {
				// [?let [= $x v] … body]: each clause's value read in the frame so far; a binding of
				// a sequence of record literals carries its row type into the later clauses and body
				mut e := env.clone()
				mut pos := []cx.ProgramNode{}
				for s in n.slots() {
					if s.kind == .positional {
						pos << s.value
					} else {
						pc_walk(s.value, e)!
					}
				}
				for i, p in pos {
					if i == pos.len - 1 {
						pc_walk(p, e)!
						continue
					}
					name, v := binding_clause(p) or {
						// a destructuring [= PATTERN v] may rebind any name: nothing known survives it
						pc_walk(p, e)!
						e = map[string][]string{}
						continue
					}
					pc_walk(v, e)!
					if ks := pc_rows_keys(v) {
						e[pc_name(name)] = ks
					} else {
						e.delete(pc_name(name))
					}
				}
				return
			}
			for s in n.slots() {
				pc_walk(s.value, env)!
			}
		}
		cx.ProgramForComp {
			mut e := env.clone()
			mut row := ''
			mut row_keys := []string{}
			mut grouped := false
			for c in n.clauses {
				if src := c.source {
					pc_walk(src, e)!
				}
				if x := c.expr {
					pc_walk(x, e)!
				}
				for k in c.order_keys {
					pc_walk(k.expr, e)!
				}
				if c.kind == .group_by {
					grouped = true
				}
				if _ := c.pattern {
					// a pattern generator or a destructuring clause may rebind any name
					e = map[string][]string{}
					row = ''
					continue
				}
				if c.kind == .generator && c.bind != '' {
					b := pc_name(c.bind)
					mut ks := []string{}
					if src := c.source {
						if k := pc_rows_keys(src) {
							ks = k.clone()
						} else if src is cx.ProgramBinding && src.path().len == 0 {
							ks = e[pc_name(src.name)] or { []string{} }
						}
					}
					if row == '' && ks.len > 0 {
						row = b
						row_keys = ks.clone()
					} else if b == row {
						row = ''
					}
					e.delete(b)
				} else if c.bind != '' {
					// a binding clause shadows the name (and the row binding)
					b := pc_name(c.bind)
					if b == row {
						row = ''
					}
					e.delete(b)
				}
			}
			pc_walk(n.yield, e)!
			if yv := n.yield_value {
				pc_walk(yv, e)!
			}
			if n.projection.len == 0 {
				return
			}
			mut fields := []string{}
			if ks := pc_record_keys(n.yield) {
				fields = ks.clone()
			} else {
				y := n.yield
				if grouped || row == '' || y !is cx.ProgramBinding {
					return
				}
				yb := y as cx.ProgramBinding
				if yb.path().len != 0 || pc_name(yb.name) != row {
					return
				}
				fields = row_keys.clone()
			}
			for st in n.projection {
				if st.rename {
					for i := 0; i + 1 < st.names.len; i += 2 {
						old, new := st.names[i], st.names[i + 1]
						at := fields.index(old)
						if at < 0 {
							return error("[rename] names '${old}', which the yielded record does not carry${projection_check_note}")
						}
						if old != new && new in fields {
							return error("[rename] of '${old}' to '${new}': the yielded record already carries '${new}'${projection_check_note}")
						}
						fields[at] = new
					}
					continue
				}
				for name in st.names {
					if name !in fields {
						return error("[select] names '${name}', which the yielded record does not carry${projection_check_note}")
					}
				}
				fields = st.names.clone()
			}
		}
		else {}
	}
}
