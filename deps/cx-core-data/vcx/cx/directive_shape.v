module cx

// directive_shape.v — the ONE clause-grammar check for the directives whose
// SHAPE the evaluator refuses (RULED: TRAP-1 / CXF-4, #1533; #1526's `[?let]`
// check is the half this generalizes).
//
// WHY RING 0. `cx lint` must refuse everything the run refuses before
// evaluation, with the run's OWN diagnostic — and lint (`vcx/cx`) cannot
// import the evaluator (`vcx/code`). #1526 answered that by writing the
// `[?let]` rule a second time inside lint.v, which is exactly the "second
// copy of the check would be a second thing to forget, which is how this one
// came to exist" that `validate_if_clauses`'s own comment warns about. Every
// check below was already a PURE function of the Ring-0 program AST, so it
// lives here and BOTH rings call it: `eval.v` maps a fault to the `EvalError`
// it has always raised (same code, same sentence, byte for byte), and lint
// reports it as a REFUSAL — never a finding, because a finding is style and
// this program cannot run at all.
//
// WHAT IS NOT HERE. A shape the PROGRAM PARSER already refuses is not a lint
// parity gap: `[?for]`'s missing `[yield …]` clause, a misspelled `[inn …]` /
// `[cas …]` clause head and a bare `[?for]` body all refuse at `parse_program`,
// so lint (which parses the same program) already answers 2 for them. They are
// measured in `conformance/lint.cxd` beside these so the parity is pinned from
// both sides rather than assumed.

// DirectiveShapeFault is one refusal: the evaluator's code and sentence, plus
// the position of the offending clause when the fault names one (0 = the
// directive itself carries no more precise position than its own). The
// evaluator's messages carry no position today — #1545 is the carrier for that
// — so the position is the CALLER's to print, and lint prints it.
pub struct DirectiveShapeFault {
pub:
	code    string
	message string
	line    int
	col     int
}

// The shape refusals' codes (#1565). code.md §9.4 reserves CXER0001 for the
// `!` panic and says no directive raises it, so each directive's clause-shape
// refusal carries its own code from the core-directive-shape band 0106–0119
// (§9.5's wire-code map names them). Public because the evaluator raises the
// same code for the [?let] shapes it refuses itself (eval_let) — one code per
// directive whichever ring refuses.
pub const if_shape_code = 'cx-err:CXER0111' // E_IF_CLAUSE_SHAPE

pub const let_shape_code = 'cx-err:CXER0112' // E_LET_SHAPE

pub const match_chain_shape_code = 'cx-err:CXER0113' // E_MATCH_CHAIN_SHAPE

// match_chain_yield_message is the single-arm `[?match]`'s missing-`[yield]`
// sentence, ONE copy for both rings. It names the form to write, never a slot
// as an atom (`:yield` read as an atom, not as the clause — cx-private#1812
// gap-178, GAPS-1).
pub const match_chain_yield_message = '[?match] requires a body — the single-arm form is [?match VALUE PATTERN BODY], the body bare or written [yield BODY]: write the body after the pattern, or wrap the body in [yield …]'

// directive_shape_fault answers the fault the evaluator raises for `d`'s
// clause grammar, or `none` when the shape is well formed. A directive this
// function does not name has no eval-time shape refusal of its own.
pub fn directive_shape_fault(d ProgramDirective) ?DirectiveShapeFault {
	match d.name {
		'if' { return if_clause_fault(d) }
		'match' { return match_clause_fault(d) }
		'fn' { return fn_body_fault(d) }
		'def' { return def_shape_fault(d) }
		'let' { return let_binding_fault(d) }
		else { return none }
	}
	return none
}

// ── [?if] ───────────────────────────────────────────────────────────────────
//
// `[?if]`'s branches are `[then …]` / `[else …]` clause children. A
// misspelled clause head (`[thn …]`) and a bare positional branch
// (`[?if C 'a' 'b']`) are the two shapes #1533 measured passing lint and
// refusing at run.
fn if_clause_fault(d ProgramDirective) ?DirectiveShapeFault {
	for i := 1; i < d.slots().len; i++ {
		s := d.slots()[i]
		if s.kind == .labeled {
			if s.label != 'then' && s.label != 'else' {
				p := program_node_position(s.value)
				return DirectiveShapeFault{
					code:    if_shape_code
					message: '[?if] expects [then …] / [else …] clause children — unrecognized :${s.label} slot'
					line:    p.line
					col:     p.col
				}
			}
			continue
		}
		if s.kind != .positional {
			continue
		}
		v := s.value
		mut offending := ''
		if v is ProgramLiteral {
			if v.kind == .cx_element && (v.name() == 'then' || v.name() == 'else') {
				continue
			}
			if v.kind == .cx_element {
				offending = '[${v.name()} …]'
			}
		}
		if offending == '' {
			offending = 'a bare positional branch expression'
		}
		p := program_node_position(v)
		return DirectiveShapeFault{
			code:    if_shape_code
			message: '[?if] expects [then …] / [else …] clause children after the condition — got ${offending}; write [?if cond [then thenExpr] [else elseExpr]?]'
			line:    p.line
			col:     p.col
		}
	}
	return none
}

// ── [?match] ────────────────────────────────────────────────────────────────
//
// The two forms are told apart by the POSITIONALS plus the dispatch arms
// (RULED: 1175-b) — `match_is_multi_arm` is that decision, and it is the
// reason this check cannot be a slot count alone: the multi-arm form carries
// at most ONE positional and needs no `[yield]`, so demanding either of it
// would refuse programs that run. Only the CHAIN form's two refusals belong
// to this check.
fn match_clause_fault(d ProgramDirective) ?DirectiveShapeFault {
	if match_is_multi_arm(d) {
		return none
	}
	mut positionals := 0
	for s in d.slots() {
		if s.kind == .positional {
			positionals++
		}
	}
	dp := d.pos()
	if positionals < 2 {
		return DirectiveShapeFault{
			code:    'cx-err:CXER0100'
			message: '[?match] requires value + pattern slots'
			line:    dp.line
			col:     dp.col
		}
	}
	if _ := match_chain_yield_slot(d) {
		return none
	}
	return DirectiveShapeFault{
		code:    match_chain_shape_code
		message: match_chain_yield_message
		line:    dp.line
		col:     dp.col
	}
}

// match_is_multi_arm is `eval_match`'s dispatch (RULED: 1175-b), which is a
// pure function of the slots: `[case …]` / `[when …]` means multi-arm, and so
// does a positional count below two — no scrutinee at all is the
// predicate-only form and ONE positional with an `[else]` is the else-only
// multi-arm. Everything else is the chain.
pub fn match_is_multi_arm(d ProgramDirective) bool {
	mut is_multi := false
	mut has_else := false
	mut positional_count := 0
	for slot in d.slots() {
		if slot.kind == .positional {
			positional_count++
			continue
		}
		if slot.label == 'case' || slot.label == 'when' {
			is_multi = true
		}
		if slot.label == 'else' {
			has_else = true
		}
	}
	if positional_count == 0 || (positional_count == 1 && has_else) {
		is_multi = true
	}
	return is_multi
}

// match_chain_yield_slot is the chain's `[yield]` lookup: the first `yield`
// labeled slot that does not follow an `[else]` placeholder (the one after
// `[else]` is the else clause's result).
pub fn match_chain_yield_slot(d ProgramDirective) ?ProgramNode {
	mut prev_else := false
	for s in d.slots() {
		if s.kind != .labeled {
			continue
		}
		if s.label == 'yield' && !prev_else {
			return s.value
		}
		prev_else = s.label == 'else'
	}
	return none
}

// ── [?fn] ───────────────────────────────────────────────────────────────────
//
// RULED: 1558-b — `code.md` §8.6's POSITIONAL form `[?fn (params) body]` is the
// WHOLE grammar: `[?fn]` has no labeled slots. The first positional is the
// parameter list, the second is the body, and a THIRD is a second body, which
// a function literal cannot have — that is the shape that used to answer the
// atom `:body` at exit 0 when a writer spelled `[?fn ($x) :body $x]` (#1558).
// The PARAMETER shapes are `extract_param_names`' own refusals and are not
// clause grammar, so they stay with the evaluator.

// fn_body_required_message is the sentence `extract_params_and_body`
// (`vcx/code/eval.v`) raises when no positional supplies a body. It lives here
// so lint and the evaluator refuse with ONE sentence rather than two copies of
// it. RULED: 1558-b gave it a code — it was one of two refusals in the whole
// surface with none, which made "did this fail with a CX diagnostic?"
// unanswerable for them, the same gap CXER0136 was minted to close for
// `E_NO_CALLABLE`. The code is the directive shape/arity code the band already
// uses (`[?match] requires value + pattern slots`, `[?def] parse: …`), so
// nothing is minted and `governance.md` §9.6 needs no row.
pub const fn_body_required_code = 'cx-err:CXER0100'

pub const fn_body_required_message = '[?fn]/[?def] requires a body: the form is [?fn (params) body] (code.md §8.6) — the SECOND positional is the body, and there are no :body / :params slots'

// fn_one_body_message — a function literal has exactly ONE body.
pub const fn_one_body_message = '[?fn]/[?def] takes exactly one body: the form is [?fn (params) body] (code.md §8.6), and a third positional is a second body — a `:body` here is the ATOM :body in body position, not a slot (1558-b, #1558)'

// fn_param_list_message — the parameter-list shape, sharing the same code so
// the refusal is matchable.
pub const fn_param_list_message = '[?fn]/[?def] parameter list must be a \$binding or a paren-list of \$bindings: the form is [?fn (params) body] (code.md §8.6) — write ($x) or ($x, $y), or $x for the one-argument sugar'

// fn_param_list_shape_ok mirrors `extract_param_names` (`vcx/code/eval.v`): a
// parameter list is a `$binding` or a sequence/array literal whose every item
// is one. Checked FIRST, because that is the order the evaluator checks in —
// it reads the first positional before it looks for a body — so lint reports
// the same sentence for the same program instead of a second opinion.
fn fn_param_list_shape_ok(n ProgramNode) bool {
	if n is ProgramBinding {
		return true
	}
	if n is ProgramLiteral {
		if n.kind !in [ProgramLiteralKind.sequence_lit, .array_lit] {
			return false
		}
		for it in n.items() {
			if it !is ProgramBinding {
				return false
			}
		}
		return true
	}
	return false
}

fn fn_body_fault(d ProgramDirective) ?DirectiveShapeFault {
	mut positionals := 0
	mut first := ?ProgramNode(none)
	for s in d.slots() {
		if s.kind == .positional {
			positionals++
			if first == none {
				first = s.value
			}
		}
	}
	dp := d.pos()
	if p0 := first {
		if !fn_param_list_shape_ok(p0) {
			return DirectiveShapeFault{
				code:    fn_body_required_code
				message: fn_param_list_message
				line:    dp.line
				col:     dp.col
			}
		}
	}
	if positionals > 2 {
		return DirectiveShapeFault{
			code:    fn_body_required_code
			message: fn_one_body_message
			line:    dp.line
			col:     dp.col
		}
	}
	if positionals >= 2 {
		return none
	}
	return DirectiveShapeFault{
		code:    fn_body_required_code
		message: fn_body_required_message
		line:    dp.line
		col:     dp.col
	}
}

// ── [?def] ──────────────────────────────────────────────────────────────────
//
// `[?def]`'s whole header is `parse_def`'s (`vcx/cx/def_parser.v`) — already
// Ring 0, already the sole reader of that grammar — and `eval_def` refuses
// with `[?def] parse: <its message>`. Lint asks the same parser the same
// question, so a missing name, a missing parameter list, an unknown modifier
// and a missing body all refuse before evaluation instead of at load.
fn def_shape_fault(d ProgramDirective) ?DirectiveShapeFault {
	raw := def_raw_source(d) or { return none }
	parse_def(raw) or {
		dp := d.pos()
		return DirectiveShapeFault{
			code:    'cx-err:CXER0100'
			message: '[?def] parse: ${err.msg()}'
			line:    dp.line
			col:     dp.col
		}
	}
	return none
}

// def_raw_source reads the `raw-source` slot the program parser attaches to a
// `[?def]` / `[?lib]` directive — the bytes `parse_def` reads.
fn def_raw_source(d ProgramDirective) ?string {
	node := labeled_slot_value(d, 'raw-source') or { return none }
	if node is ProgramLiteral && node.kind == .string_lit {
		return node.str_val()
	}
	return none
}

// ── [?let] ──────────────────────────────────────────────────────────────────
//
// #1526's rule, moved here so the six live together. `[?let]`'s positional
// form is zero or more `[= $x V]` binding clauses followed by the body;
// `eval_let` refuses a non-last positional that is not one. Two shapes are
// flagged: a non-last positional spelled `[= …]` whose child count is not 2,
// and a non-last positional that is not a `[= …]` at all — a second body form
// (cx-private#1843 §11). `[?let [= $a $b]]` (equality as the body) and every
// legal binding stay untouched. The legacy `:bind`/`:value`/`:body`
// slot form has its own refusals in `eval_let` and is not checked here.
fn let_binding_fault(d ProgramDirective) ?DirectiveShapeFault {
	mut positionals := []ProgramNode{}
	for s in d.slots() {
		if s.kind == .labeled {
			return none
		}
		positionals << s.value
	}
	for i := 0; i < positionals.len - 1; i++ {
		if malformed_let_binding_node(positionals[i]) || !let_clause_like(positionals[i]) {
			p := program_node_position(positionals[i])
			return DirectiveShapeFault{
				code:    let_shape_code
				message: '[?let] expected [= \$x V] binding clause before the body'
				line:    p.line
				col:     p.col
			}
		}
	}
	return none
}

// malformed_let_binding_node reports whether `n` is a `[= …]` element whose
// child count is not the 2 a `[= $x V]` binding clause has.
fn malformed_let_binding_node(n ProgramNode) bool {
	if n is ProgramLiteral {
		return n.kind == .cx_element && n.name() == '=' && n.items().len != 2
	}
	return false
}

// let_clause_like reports whether `n` can stand before a `[?let]` body: a
// `[= …]` element (a `[= $x V]` binding, or a pattern the evaluator names the
// fault of itself) or the parser's `[= PATTERN value]` destructure clause.
// Anything else before the last positional is a second body form —
// `[?let [= $y 1] $y $x]` — which eval_let refuses at every run with this
// directive's shape sentence (cx-private#1843 §11), so lint and a [?def]'s
// load refuse it first.
fn let_clause_like(n ProgramNode) bool {
	if n is ProgramLiteral {
		return n.kind == .cx_element && n.name() == '='
	}
	if n is ProgramCall {
		return n.name == program_let_destructure_name
	}
	return false
}

// program_shape_fault answers the first directive-shape or call-argument
// fault anywhere under `node` — the walk `cx lint` makes over a program and
// the evaluator makes over a `[?def]` body when the def loads (cx-private#1843
// §11): a shape every call would refuse is refused where the def stands.
// A nested `[?def]`'s body is raw source here, walked when that def loads.
pub fn program_shape_fault(node ProgramNode) ?DirectiveShapeFault {
	match node {
		ProgramDirective {
			if f := directive_shape_fault(node) {
				return f
			}
			for s in node.slots() {
				if f := program_shape_fault(s.value) {
					return f
				}
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				if f := program_shape_fault(ne) {
					return f
				}
			}
			for it in node.items() {
				if f := program_shape_fault(it) {
					return f
				}
			}
			for a in node.attrs() {
				if f := program_shape_fault(a.value) {
					return f
				}
			}
		}
		ProgramCall {
			// #1686 (RULED: SPREAD-1): a `[?splice]` among a call's arguments.
			if f := call_arg_shape_fault(node) {
				return f
			}
			for a in node.args() {
				if f := program_shape_fault(a) {
					return f
				}
			}
		}
		ProgramForComp {
			// L100: THE ONE traversal (program_for_walk.v).
			for item in for_comp_children(node) {
				if f := program_shape_fault(item.node) {
					return f
				}
			}
		}
		Program {
			return program_shape_fault(node.body)
		}
		else {}
	}
	return none
}

// labeled_slot_value answers a directive's labeled slot by name.
fn labeled_slot_value(d ProgramDirective, label string) ?ProgramNode {
	for s in d.slots() {
		if s.kind == .labeled && s.label == label {
			return s.value
		}
	}
	return none
}

// ── a call's arguments (RULED: SPREAD-1, #1686) ─────────────────────────────
//
// `[?splice E]` adopts a sequence's members as an element's CHILDREN (code.md
// §6.4.3). A call's arguments are not children, so `[$f a [?splice $xs]]` is
// refused — the run always refused it, with CXER0100, while `cx lint` passed
// the same file at exit 0 (#1686, the lint-passes-what-the-run-refuses class).
// The argument-list idiom is the call spread `*$name` (§6.3), and the sentence
// names it. Both rings call this: the evaluator before it evaluates a single
// argument, lint over the whole program.

// call_arg_splice_message is the evaluator's sentence for a `[?splice]` in a
// call's argument list, byte for byte what `cx FILE` prints and lint reports.
pub const call_arg_splice_message = '[?splice …] is valid only in a multi-sibling slot (an element body, a (…) sequence literal or a [...] array literal — code.md §6.4.3); a call\'s arguments are not children — spread a sequence into them with *\$name (code.md §6.3)'

// call_arg_shape_fault answers the fault the evaluator raises for a call whose
// argument list carries a `[?splice …]`, or `none`.
pub fn call_arg_shape_fault(c ProgramCall) ?DirectiveShapeFault {
	for a in c.args() {
		if a is ProgramDirective && a.name == 'splice' {
			return DirectiveShapeFault{
				code:    'cx-err:CXER0100'
				message: call_arg_splice_message
				line:    a.pos().line
				col:     a.pos().col
			}
		}
	}
	return none
}
