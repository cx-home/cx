module cx

// emitter_program_json.v — the PROGRAM half of the `--ast` projection
// (RULED: 1536-a, #1536).
//
// `cx --ast` is the structural projection of a CX document. It used to be the
// DATA projection and nothing else, so `[$process:run ('sh', '-c', 'x')]` — the
// ordinary stdlib call shape `conformance/stdlib/process.cxd` is full of — was
// REFUSED by the one tool a writer reaches for to see the tree, while the run,
// `cx lint` and `cx fmt` all read it. RULED: TRAP-1 (#1529) already states why
// the data reader refuses it ("a call-shaped program document is always refused
// by the data reader") and [L83]-0 lists `[$` as the program-mode call opener:
// the two READERS are two grammars over one bracket syntax and stay so. What
// 1536-a fixes is the TOOL: `--ast` arbitrates the two readings the way
// `cx lint` has since #1546 — when the data reading refuses and the program
// reading succeeds, the PROGRAM tree is projected — so the four entry points
// answer one tree for one byte string, which is the CXF-5 invariant.
//
// The node names below are the ones the data AST schema has no production for;
// they are named in `spec/03-approved/core/ast.md` with their fields, in the
// same schema file, so a consumer reads one schema and not two.
//
//   Call      — `name`, `args`, `explicit`, `fallible`, `mustSucceed`
//   Directive — `name`, `slots` (each `{label?, value}`)
//   Hole      — `name`, `steps` (the [L25b] `$name` variable hole and its path)
//   Pattern / Wildcard / SliceAccess / SliceLiteral / PathExpr / ForComp —
//               the remaining program-only forms, each with its own `type` and
//               the fields it carries
//
// A node kind is NEVER projected as `null` or dropped: a projection that
// silently loses a form is worse than one that refuses, so every variant has an
// arm and the arms are exhaustive by the compiler's own match check.

// emit_program_ast_json projects a parsed Program as AST JSON. The envelope is
// the data projection's — `{"type":"Document","elements":[…]}` — because a
// consumer of `--ast` reads one document shape whichever reading answered; the
// program-only node types appear INSIDE it.
pub fn emit_program_ast_json(p Program) string {
	// A source with more than one top-level form parses to ONE body: a `block`
	// literal holding them. The data projection's envelope has an elements
	// ARRAY for exactly that, so the block is flattened into it rather than
	// wrapped a second time — `[?lib …]` followed by a call projects as two
	// elements, which is what the file is.
	body := p.body
	if body is ProgramLiteral {
		if body.kind == .block {
			return '{"type":"Document","elements":${json_program_nodes(body.items())}}'
		}
	}
	return '{"type":"Document","elements":[${json_program_node(p.body)}]}'
}

fn json_program_nodes(ns []ProgramNode) string {
	parts := ns.map(json_program_node(it))
	return '[${parts.join(',')}]'
}

fn json_program_node(n ProgramNode) string {
	return match n {
		Program { json_program_node(n.body) }
		ProgramBinding { json_program_hole(n) }
		ProgramCall { json_program_call(n) }
		ProgramDirective { json_program_directive(n) }
		ProgramLiteral { json_program_literal(n) }
		ProgramPattern { json_program_pattern(n) }
		ProgramForComp { json_program_for(n) }
		ProgramPathExpr { json_program_path_expr(n) }
		ProgramSliceAccess { json_program_slice_access(n) }
		ProgramSliceLiteral { json_program_slice_literal(n) }
		ProgramWildcard { json_program_wildcard(n) }
	}
}

// json_program_hole — the [L25b] VARIABLE HOLE `$name`, with the path steps a
// `$doc/a/@b` read carries. [L25b] calls it a STRUCTURAL node, "NOT a 12th
// scalar kind", which is why it is its own type here rather than a Scalar.
fn json_program_hole(b ProgramBinding) string {
	mut pairs := ['"type":"Hole"', '"name":${json_str(b.name)}']
	if b.path().len > 0 {
		pairs << '"steps":${json_program_steps(b.path())}'
	}
	return '{${pairs.join(',')}}'
}

fn json_program_steps(steps []ProgramPathStep) string {
	mut parts := []string{cap: steps.len}
	for s in steps {
		parts << '{"step":${json_str(s.kind.str())},"name":${json_str(s.name)}}'
	}
	return '[${parts.join(',')}]'
}

fn json_program_call(c ProgramCall) string {
	mut pairs := ['"type":"Call"', '"name":${json_str(c.name)}']
	if c.args().len > 0 {
		pairs << '"args":${json_program_nodes(c.args())}'
	}
	// `explicit` distinguishes `[name …]` from the bareword that self-evaluates
	// to its own text (eval.v's bareword-data arm) — the same distinction the
	// evaluator reads, so the projection does not flatten two forms into one.
	if c.explicit_call() {
		pairs << '"explicit":true'
	}
	if c.fallible() {
		pairs << '"fallible":true'
	}
	if c.must_succeed() {
		pairs << '"mustSucceed":true'
	}
	if c.path().len > 0 {
		pairs << '"steps":${json_program_steps(c.path())}'
	}
	return '{${pairs.join(',')}}'
}

fn json_program_directive(d ProgramDirective) string {
	mut slots := []string{cap: d.slots().len}
	for s in d.slots() {
		if s.kind == .labeled {
			slots << '{"label":${json_str(s.label)},"value":${json_program_node(s.value)}}'
		} else {
			slots << '{"value":${json_program_node(s.value)}}'
		}
	}
	mut pairs := ['"type":"Directive"', '"name":${json_str(d.name)}']
	if d.slots().len > 0 {
		pairs << '"slots":[${slots.join(',')}]'
	}
	if d.path().len > 0 {
		pairs << '"steps":${json_program_steps(d.path())}'
	}
	return '{${pairs.join(',')}}'
}

// json_program_literal projects the forms the DATA schema already names —
// an element, a scalar, a sequence, an array, a map — under those same type
// names, so a `[$a:b ('x','y')]` projection reads as one Call whose single
// argument is the ordinary `Sequence` a data consumer already knows.
fn json_program_literal(l ProgramLiteral) string {
	return match l.kind {
		.cx_element { json_program_element(l) }
		.string_lit { '{"type":"Scalar","dataType":"string","value":${json_str(l.str_val())}}' }
		.int_lit { '{"type":"Scalar","dataType":"int","value":${l.int_val()}}' }
		.float_lit { '{"type":"Scalar","dataType":"float","value":${json_float(l.flt_val())}}' }
		.bool_lit { '{"type":"Scalar","dataType":"bool","value":${l.bool_val()}}' }
		.bigint_lit { '{"type":"Scalar","dataType":"bigint","value":${json_str(l.str_val())}}' }
		.decimal_lit { '{"type":"Scalar","dataType":"decimal","value":${json_str(l.str_val())}}' }
		.date_lit { '{"type":"Scalar","dataType":"date","value":${json_str(l.str_val())}}' }
		.datetime_lit { '{"type":"Scalar","dataType":"datetime","value":${json_str(l.str_val())}}' }
		.time_lit { '{"type":"Scalar","dataType":"time","value":${json_str(l.str_val())}}' }
		.duration_lit { '{"type":"Scalar","dataType":"duration","value":${json_str(l.dur_val())}}' }
		.period_lit { '{"type":"Scalar","dataType":"period","value":${json_str(l.dur_val())}}' }
		.atom_lit { '{"type":"Scalar","dataType":"atom","value":${json_str(l.str_val())}}' }
		.sequence_lit { '{"type":"Sequence","items":${json_program_nodes(l.items())}}' }
		.array_lit { '{"type":"Array","items":${json_program_nodes(l.items())}}' }
		.map_lit { json_program_map(l) }
		// A `node_lit` is a DATA node the program carries verbatim across the
		// DATA↔PROGRAM seam (`[#…#]`, a `[?cx …]` PI, an already-typed scalar):
		// its image is the data projection's own, which is exactly the point of
		// the seam.
		.node_lit { json_program_node_lit(l) }
		// A nested block — a multi-form body inside a directive slot — keeps
		// its own type so the forms are not flattened into their container.
		.block { '{"type":"Block","items":${json_program_nodes(l.items())}}' }
	}
}

fn json_program_node_lit(l ProgramLiteral) string {
	if nd := l.node() {
		return json_node(nd)
	}
	return '{"type":"ProgramLiteral","kind":"node","src":${json_str(l.src())}}'
}

fn json_program_element(l ProgramLiteral) string {
	mut pairs := ['"type":"Element"', '"name":${json_str(l.name())}']
	if l.attrs().len > 0 {
		mut attrs := []string{cap: l.attrs().len}
		for a in l.attrs() {
			attrs << '{"name":${json_str(a.name)},"value":${json_program_node(a.value)}}'
		}
		pairs << '"attrs":[${attrs.join(',')}]'
	}
	if l.items().len > 0 {
		pairs << '"items":${json_program_nodes(l.items())}'
	}
	if l.slots().len > 0 {
		mut slots := []string{cap: l.slots().len}
		for s in l.slots() {
			slots << '{"label":${json_str(s.label)},"value":${json_program_node(s.value)}}'
		}
		pairs << '"slots":[${slots.join(',')}]'
	}
	if l.data_type() != '' {
		pairs << '"dataType":${json_str(l.data_type())}'
	}
	return '{${pairs.join(',')}}'
}

fn json_program_map(l ProgramLiteral) string {
	mut entries := []string{cap: l.keys().len}
	for i, k in l.keys() {
		mut pairs := ['"key":${json_str(k)}']
		if i < l.key_kinds().len && l.key_kinds()[i] != '' {
			pairs << '"keyType":${json_str(l.key_kinds()[i])}'
		}
		if i < l.decl_kinds().len && l.decl_kinds()[i] != '' {
			// RULED: MSS-4 — a declaration-only entry has a declared KIND and
			// no value; it is projected as such rather than as a null.
			pairs << '"declared":${json_str(l.decl_kinds()[i])}'
		} else if i < l.items().len {
			pairs << '"value":${json_program_node(l.items()[i])}'
		}
		entries << '{${pairs.join(',')}}'
	}
	return '{"type":"Map","entries":[${entries.join(',')}]}'
}

fn json_program_pattern(p ProgramPattern) string {
	mut pairs := ['"type":"Pattern"', '"head":${json_str(p.head.kind.str())}']
	if p.head.value != '' {
		pairs << '"value":${json_str(p.head.value)}'
	}
	if p.head.bind != '' {
		pairs << '"bind":${json_str(p.head.bind)}'
	}
	if p.direct {
		pairs << '"direct":true'
	}
	if p.attrs.len > 0 {
		mut as_ := []string{cap: p.attrs.len}
		for a in p.attrs {
			mut ap := ['"name":${json_str(a.name)}', '"test":${json_str(a.kind.str())}']
			if a.op != '' {
				ap << '"op":${json_str(a.op)}'
			}
			if av := a.value {
				ap << '"value":${json_program_node(av)}'
			}
			as_ << '{${ap.join(',')}}'
		}
		pairs << '"attrs":[${as_.join(',')}]'
	}
	if p.body.len > 0 {
		pairs << '"body":${json_program_nodes(p.body)}'
	}
	return '{${pairs.join(',')}}'
}

fn json_program_for(f ProgramForComp) string {
	mut pairs := ['"type":"ForComp"', '"yieldForm":${json_str(f.yield_form.str())}']
	pairs << '"clauses":${f.clauses.len}'
	pairs << '"yield":${json_program_node(f.yield)}'
	return '{${pairs.join(',')}}'
}

fn json_program_path_expr(p ProgramPathExpr) string {
	mut names := []string{cap: p.steps.len}
	for st in p.steps {
		names << json_str(st.name)
	}
	return '{"type":"PathExpr","leading":${json_str(p.leading.str())},"steps":[${names.join(',')}]}'
}

fn json_program_slice_access(s ProgramSliceAccess) string {
	return '{"type":"SliceAccess","target":${json_program_hole(s.binding)},"axes":${s.axes.len}}'
}

fn json_program_slice_literal(s ProgramSliceLiteral) string {
	return '{"type":"SliceLiteral","axes":${s.axes.len}}'
}

fn json_program_wildcard(w ProgramWildcard) string {
	return '{"type":"Wildcard","deep":${w.deep}}'
}
