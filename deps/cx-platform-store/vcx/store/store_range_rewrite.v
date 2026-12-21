module store

import code
import cx

// store_range_rewrite.v — store.md §6.5 (cx-platform-store#42): a quoted
// planar query's `[where]` (and so a SQL WHERE, which runs as one, §6.6) over
// an indexed attribute seeks the range index. A generator
// `[in $x [$store:source H "PATH"]]` whose `[where]` — reached by every row the
// generator yields — holds a conjunct `[OP $x@attr LITERAL]` (or the mirrored
// `[OP LITERAL $x@attr]`), PATH/@attr a declared index, runs with its path
// narrowed to `PATH[OP $_@attr LITERAL]`: the path form's seek (§6.5, its
// admission), the `[where]` kept, so the relation is the scan's row for row —
// the narrowed path yields exactly the matches the `[where]` keeps, one
// evaluator (§12). Applied after the L96 rewrites; reported as
// [applied kind=range-seek detail='$x: PATH[…]'].

const store_rw_mirror = {
	'=':  '='
	'<':  '>'
	'<=': '>='
	'>':  '<'
	'>=': '<='
}

// StoreRangeConjunct is one `[OP $x@attr LITERAL]` conjunct, normalized to
// the binding on the left.
struct StoreRangeConjunct {
	op   string
	attr string
	lit  string // the literal's source spelling
}

// store_rw_op_form reads an operator form `[OP a b …]` as (OP, args): the
// parser answers an operator-headed S-expression as a cx_element literal
// (eval_operator_element evaluates it), a call spelling as a ProgramCall. An
// element with attributes or a computed head is a constructed element, not
// an operator form.
fn store_rw_op_form(n cx.ProgramNode) ?(string, []cx.ProgramNode) {
	if n is cx.ProgramCall {
		if n.fallible() || n.must_succeed() {
			return none
		}
		return n.name, n.args()
	}
	if n is cx.ProgramLiteral {
		if n.kind == .cx_element && n.attrs().len == 0 && n.name() != '' {
			if _ := n.name_expr() {
				return none
			}
			return n.name(), n.items()
		}
	}
	return none
}

// store_rw_conjuncts lists a filter expression's conjuncts: the members of an
// `[and …]` (nested ones flattened), or the expression itself.
fn store_rw_conjuncts(e cx.ProgramNode, mut out []cx.ProgramNode) {
	name, args := store_rw_op_form(e) or { '', []cx.ProgramNode{} }
	if name == 'and' {
		for a in args {
			store_rw_conjuncts(a, mut out)
		}
		return
	}
	out << e
}

// store_rw_attr_of: the attribute name when `n` is `$bind@attr` — the bare
// binding with exactly one attribute step.
fn store_rw_attr_of(n cx.ProgramNode, bind string) ?string {
	if n is cx.ProgramBinding {
		if n.name.trim_left('$') == bind && n.path().len == 1 && n.path()[0].kind == .attr
			&& n.path()[0].computed_name == '' && n.path()[0].name != '' && n.type_test() == '' && !n.is_rest() {
			return n.path()[0].name
		}
	}
	return none
}

// store_rw_literal_of: the source spelling of a scalar literal (a number or
// a string), the forms a path predicate's range conjunct reads.
fn store_rw_literal_of(n cx.ProgramNode) ?string {
	if n is cx.ProgramLiteral {
		if n.kind in [.string_lit, .int_lit, .bigint_lit, .decimal_lit, .float_lit] {
			return cx.program_node_to_source(n)
		}
	}
	return none
}

// store_rw_range_conjunct reads `[OP $bind@attr LIT]` / `[OP LIT $bind@attr]`.
fn store_rw_range_conjunct(n cx.ProgramNode, bind string) ?StoreRangeConjunct {
	name, args := store_rw_op_form(n) or { return none }
	if name !in store_rw_mirror || args.len != 2 {
		return none
	}
	if attr := store_rw_attr_of(args[0], bind) {
		lit := store_rw_literal_of(args[1])?
		return StoreRangeConjunct{
			op:   name
			attr: attr
			lit:  lit
		}
	}
	if attr := store_rw_attr_of(args[1], bind) {
		lit := store_rw_literal_of(args[0])?
		return StoreRangeConjunct{
			op:   store_rw_mirror[name] or { return none }
			attr: attr
			lit:  lit
		}
	}
	return none
}

// store_rw_indexed: a declared, ready index covers PATH/@attr.
fn store_rw_indexed(ms &MemStore, path string, attr string) bool {
	if ms.range_ix == unsafe { nil } {
		return false
	}
	if path.contains('/@') {
		return false
	}
	p, _ := store_query_plan(path) or { return false }
	for ix in ms.range_ix.ixs {
		if ix.rx_ready && ix.attr == attr && store_range_path_eq(ix.path, p) {
			return true
		}
	}
	return false
}

// store_range_rewrite narrows every eligible generator's path; the report
// gains one applied range-seek entry per narrowing.
fn store_range_rewrite(ms &MemStore, comp cx.ProgramForComp, mut report code.PlanarRewriteReport) cx.ProgramForComp {
	if ms.range_ix == unsafe { nil } || ms.range_ix.ixs.len == 0 {
		return comp
	}
	mut clauses := comp.clauses.clone()
	mut changed := false
	for gi, g in comp.clauses {
		if g.kind != .generator {
			continue
		}
		src := g.source or { continue }
		if src !is cx.ProgramCall {
			continue
		}
		call := src as cx.ProgramCall
		if call.name != 'store:source' || call.args().len != 2 {
			continue
		}
		plit := call.args()[1]
		if plit !is cx.ProgramLiteral {
			continue
		}
		lit := plit as cx.ProgramLiteral
		if lit.kind != .string_lit {
			continue
		}
		bind := g.bind.trim_left('$')
		mut path := lit.str_val()
		mut details := []string{}
		// the [where]s every row of this generator reaches: after it, with
		// only generators, bindings and filters between, the binding not
		// rebound
		for j in gi + 1 .. comp.clauses.len {
			c := comp.clauses[j]
			if c.kind in [.generator, .binding] {
				if c.bind.trim_left('$') == bind {
					break
				}
				continue
			}
			if c.kind != .filter {
				break
			}
			e := c.expr or { continue }
			mut conj := []cx.ProgramNode{}
			store_rw_conjuncts(e, mut conj)
			for k in conj {
				rc := store_rw_range_conjunct(k, bind) or { continue }
				if !store_rw_indexed(ms, lit.str_val(), rc.attr) {
					continue
				}
				pred := '[${rc.op} \$_@${rc.attr} ${rc.lit}]'
				path += pred
				details << pred
			}
		}
		if details.len == 0 {
			continue
		}
		clauses[gi] = cx.ProgramForClause{
			...g
			source: cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
				...call.fields()
				args: [call.args()[0], cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
					...lit.fields()
					str_val: path
					src:     ''
				}))]
			}))
		}
		changed = true
		report.applied << code.PlanarRewriteEntry{
			kind:   'range-seek'
			detail: '\$${bind}: ${path}'
		}
	}
	if !changed {
		return comp
	}
	return cx.ProgramForComp{
		...comp
		clauses: clauses
	}
}
