module cx

// cx lint — style + correctness warnings.
//
// Per internal design record
//
// Public V API:
// cx_text_lint(input, opts) -> []Finding — run all enabled checks
// lint_render_text(findings) -> string — gcc-style "path:line:col: ..."
// lint_render_json(findings) -> string — JSON array
// lint_render_summary(findings) -> string — counts per severity
//
// The check IDs (a retired ID is never reused):
// CX-L001 — comment-style consistency (severity: info)
// CX-L002 — REMOVED (was long/short type-annotation mixing)
// CX-L003 — unused anchor (severity: warn)
// CX-L004 — dangling alias / merge (severity: error)
// CX-L005 — v3.4 deprecated patterns (severity: warn)
// CX-L006 — a nested [?let] (a [?let] whose body is another), 2+ levels (severity: info)
// CX-L007 — aggregation over a simple field accessor (severity: warn)
// CX-L008 — declared shape flow across [?pipe] stages (severity: warn)
// CX-L009 — [?match] exhaustiveness over [of T] (severity: warn / info)
// CX-L010 — [$exists …] over a single node (severity: warn)
// CX-L011 — a bare head that names a [?def] or an import's member (severity: warn)
// CX-L012 — a [?def] that shadows a builtin (severity: warn; lint_l012.v)
// CX-L013 — a [?def] body reads a variable nothing binds (severity: warn; lint_l013.v)
// CX-L014 — an operator head given an operand count it refuses (severity: warn; lint_l014.v)
// CX-L015 — a [?lib] import nothing in the file uses (severity: info; lint_l015.v)
// CX-L016 — an unknown kind name after `::` (severity: warn; lint_l016.v)
// CX-L017 — a parameter-list entry without its `$` (severity: warn; lint_l017.v)
// CX-L018 — a sigil-free attribute value naming a [?const]/[?def] (severity: warn; lint_l018.v)
//
// v0 limitations (documented; future enhancement):
// - CX-L005 implementation covers leading-zero round-trip warning;
// the sized-type-needed and explicit-bool-attr checks are
// stubs.

pub enum Severity {
	info
	warn
	error_severity
}

fn severity_str(s Severity) string {
	return match s {
		.info { 'info' }
		.warn { 'warn' }
		.error_severity { 'error' }
	}
}

// severity_str_pub exposes severity_str for external test runners.
pub fn severity_str_pub(s Severity) string {
	return severity_str(s)
}

// Finding is one lint result. `path` uses CXPath syntax; `line` and
// `col` point at the offending token in the source. `suggestion` is
// optional (set per-check, omitted when no actionable fix exists).
pub struct Finding {
pub:
	check string // 'CX-L001' etc.
	severity Severity
	message string
	path string // CXPath expression
	line int // 1-based
	col int // 1-based
	suggestion string // empty when no specific fix recommended
}

// LintSchema is ONE resolved schema handed to the lint core.
//
// RULED: EN-1 P17. The exhaustiveness checker (CX-L009) is Ring-0 — a
// pure function of (parsed AST, resolved schema bytes) with no
// evaluator import and no resolution I/O. Path resolution, lockfile
// pins and store reads all happen in the CLI / loader lane (Ring 1),
// which hands the resulting BYTES down. That is what lets the `data`
// profile get exhaustiveness feedback with no evaluator at all —
// editors and CI on untrusted input included.
pub struct LintSchema {
pub:
	origin string // path / pin name, for diagnostics
	text   string // the schema's verbatim source
}

pub struct LintOptions {
pub:
	disabled []string // e.g. ['CX-L003'] disables that check
	only string // e.g. 'CX-L004' runs only that one check ('' = all)
	severity_override map[string]Severity // CX-L00X → effective severity (config-driven)
	// schemas is the module's resolved schema scope (P17). Empty is
	// legal and is the OFFLINE case: CX-L009 then degrades to an
	// info-level "unresolvable" finding per `[of]` site rather than
	// going silent.
	schemas []LintSchema
	// modules is the program's resolved `[?lib]` scope (CX-L011, RULED:
	// LINTB-1): each module's source, keyed by its resolver string, handed
	// down by the CLI lane exactly as `schemas` is. An import with no entry is
	// unresolved, and CX-L011 then reads every local of its namespace.
	modules []LintModule
}

pub fn cx_text_lint(input string, opts LintOptions) ![]Finding {
	mut findings := []Finding{}
	mut have_doc := true
	doc := parse(input) or {
		// #921: the reader dispatch must agree with fmt/run (#391) — a
		// call-shaped PROGRAM document (`[$xap:component …]`) is not a
		// lint parse failure just because the DATA reading refuses it.
		// When the program reading accepts the source there is no data
		// tree for the doc-shaped checks (L001/L003/L004/L005 and the
		// [?cx lint-disable] scopes), but the PROGRAM-side checks parse the
		// program themselves and still apply (#1262: `[probe has=[$exists
		// [$first …]]]` — a node-valued attribute the data reading refuses —
		// used to get NO lint at all). A document BOTH readings refuse is
		// ARBITRATED — see `arbitrate_reader_refusals` (RULED: TRAP-1, #1529).
		data_err := err
		// The unterminated-construct enrichment is NOT applied here: it lives
		// in `parse` itself (RULED: 1058-T1.4-b), so `data_err` arrives already
		// carrying `(unterminated [head] opened at L:C)` and the CLI, the LSP
		// and the parser answer the same bytes for the same file.
		parse_program(input) or { return arbitrate_reader_refusals(data_err, err) }
		have_doc = false
		Document{}
	}

	// Lint parity (#1526, RULED: TRAP-1; CXF-4): a directive whose SHAPE the
	// evaluator refuses is refused HERE too, with the evaluator's own
	// diagnostic — never reported as a finding, because it is not a matter of
	// style: the program cannot run. `cx lint` used to answer exit 0 on
	// `[?let [= $x] BODY]` while `cx FILE` answered CXER0001, so a lint-clean
	// program still failed at load and lint's promise ("it parses and the
	// checks pass") was false for the one class it could have caught.
	check_directive_shapes(input)!

	// Lint parity for `[?def]` BODIES (cx-private#1777 bug 2): a def's body is
	// captured verbatim and parsed only when the def is evaluated (a program's
	// `[?def]`) or its module is imported (`[?lib]`), so a body neither the
	// run nor the loader can parse used to lint clean — exit 0 on a file
	// every `[?lib]` of it refuses. Lint parses each body the way they do,
	// at its place in the file, and refuses with the parser's own sentence
	// and the FILE's line:column.
	check_def_bodies(input)!

	// Lint parity, the other half (#1546, RULED: 1521-a; CXF-4). A SUCCESSFUL
	// data reading used to end the question: lint graded the data tree and
	// every program-side check below quietly returned when `parse_program`
	// refused, so `cx lint` answered 0 findings and exit 0 on bytes `cx FILE`
	// and `cx fmt` both refuse. The measured case is a same-quote region
	// nested one level deep (`[?element "entry" … '[feature [want 'to
	// unlock'] …]']`, #1546): the data reading takes the body as prose and
	// accepts it, the program reading refuses it as an unterminated string.
	//
	// WHICH reading governs is not a new rule and not lint's to invent — it is
	// fmt's and the eval boundary's (#391, RULED: 1391-a): a registered
	// `[?directive]` in the data reading is unambiguous PROGRAM intent, and a
	// program the program reader refuses cannot run. So lint refuses it, with
	// that reader's own diagnostic.
	//
	// Lint asks it of the document's OWN TOP LEVEL, which fmt does not have to:
	// fmt rewrites the whole file, so a directive at any depth is reason enough
	// not to treat it as data, while lint is deciding whose REFUSAL is the
	// document's answer. `conformance/code.cxd` is the case that separates
	// them — a data corpus whose case bodies quote directives, whose data
	// reading is the right one, and whose program reading refuses on an em-dash
	// inside a bare-prose `[title …]` body. The recursive question makes
	// `cx lint conformance/code.cxd` refuse a file nothing is wrong with; the
	// top-level question leaves every data document on its data reading.
	if have_doc {
		parse_program(input) or {
			if document_is_program_at_top_level(doc) {
				return err
			}
		}
	}

	if have_doc {
		if check_enabled('CX-L001', opts) {
			check_l001_comment_style(input, doc, mut findings)
		}
		// CX-L002 (long/short type-annotation mixing) deleted by
		// short aliases (`:i`/`:s`/…) are removed, so there is no long/short
		// mixing left to police.
		if check_enabled('CX-L003', opts) {
			check_l003_unused_anchors(doc, mut findings)
		}
		if check_enabled('CX-L004', opts) {
			check_l004_dangling_aliases(doc, mut findings)
		}
		if check_enabled('CX-L005', opts) {
			check_l005_deprecated_patterns(input, doc, mut findings)
		}
	}
	if check_enabled('CX-L006', opts) {
		check_l006_let_staircase(input, mut findings)
	}
	if check_enabled('CX-L008', opts) {
		check_l008_pipe_stage_flow(input, mut findings)
	}
	if check_enabled('CX-L007', opts) {
		check_l007_field_read_aggregation(input, mut findings)
	}
	if check_enabled('CX-L009', opts) {
		check_l009_match_exhaustiveness(input, opts, mut findings)
	}
	if check_enabled('CX-L010', opts) {
		check_l010_exists_over_a_node(input, mut findings)
	}
	if check_enabled('CX-L011', opts) {
		check_l011_bare_callable_head(input, opts, mut findings)
	}
	if check_enabled('CX-L012', opts) {
		check_l012_def_shadows_builtin(input, mut findings)
	}
	if check_enabled('CX-L013', opts) {
		check_l013_unbound_variable(input, mut findings)
	}
	// A data document's elements are data: the operator heads are read only
	// where the document is a program.
	if check_enabled('CX-L014', opts) && (!have_doc || document_is_program_at_top_level(doc)) {
		check_l014_operator_arity(input, mut findings)
	}
	if check_enabled('CX-L015', opts) {
		check_l015_unused_import(input, mut findings)
	}
	if check_enabled('CX-L016', opts) {
		check_l016_unknown_kind(input, mut findings)
	}
	if check_enabled('CX-L017', opts) {
		check_l017_parameter_without_sigil(input, mut findings)
	}
	if check_enabled('CX-L018', opts) {
		check_l018_bare_attr_names_declaration(input, mut findings)
	}
	if check_enabled('CX-L019', opts) {
		check_l019_param_call_head(input, mut findings)
	}
	if check_enabled('CX-L020', opts) {
		check_l020_pure_def_calls_impure(input, mut findings)
	}

	// Apply [?cx lint-disable=...] / lint-enable=... directive scopes.
	// The directives are scanned in document order; any finding whose
	// `path` is in scope of an active disable for that finding's check
	// is suppressed before return.
	if have_doc {
		suppressed_at_path := build_lint_suppression_map(doc)
		if suppressed_at_path.len > 0 {
			findings = filter_suppressed(findings, suppressed_at_path)
		}
	}

	return findings
}

// ── the two readings' arbitration (RULED: TRAP-1, #1529) ────────────────────
//
// A CX source is read two ways, and `cx lint` refuses only when BOTH readings
// refuse. Until #1529 the DATA reading's diagnostic was reported unconditionally
// — so a program whose only fault was ONE missing `]` was accused of whatever
// data-only rule its program surface tripped FIRST, which for a call-shaped
// document is a `{…}` map or `(…)` sequence literal in a collection slot. The
// measured case (#1259, reference/shop/cascade.cx) reported "a whitespace-
// separated map literal cannot join other content in one collection slot" on
// line 52, about a map that had been correct for a year, while the fault was an
// unclosed `[?let` on line 51. `cx FILE` named the real fault the whole time;
// only lint disagreed.
//
// The rule is REACH: the reading that got FURTHER into the source is the one
// whose diagnostic is reported. A refusal that ran out of input reached the
// END, whatever position it prints for the author (an unterminated-construct
// message names the OPENER, which is deliberately far back), so it outranks any
// mid-document complaint — that is the "unterminated-directive position over a
// far-away map complaint" half of the decision. Two refusals that reached the
// same place keep the DATA diagnostic, which is what #921 and `cx_text_fmt`
// already answer and what the 1058-T1.4-b fixtures pin.
//
// The other reading is NAMED on ONE trailing line, so the disagreement the two
// readings encode stays visible instead of being silently dropped — unless the
// two refusals agree on the position, in which case there is nothing to
// arbitrate and the message stays exactly one line.
struct ReaderRefusal {
	line int
	col  int
	body string // the sentence, position stripped
	eof  bool   // the reading consumed the source to its end
}

// reader_refusal_data reads the DATA parser's `L:C: sentence` message shape.
fn reader_refusal_data(e IError) ReaderRefusal {
	m := e.msg()
	head := m.all_before(': ')
	mut line := 0
	mut col := 0
	mut body := m
	if head.contains(':') {
		l, c := head.all_before(':'), head.all_after(':')
		if l.int() > 0 && c.int() > 0 {
			line = l.int()
			col = c.int()
			body = m.all_after(': ')
		}
	}
	return ReaderRefusal{
		line: line
		col:  col
		body: body
		eof:  body.contains('got EOF') || body.contains('end of input')
			|| body.contains('unterminated ')
	}
}

// reader_refusal_program reads the PROGRAM parser's typed ParseError (position
// and sentence carried as fields, so nothing is recovered from prose).
fn reader_refusal_program(e IError) ReaderRefusal {
	if e is ParseError {
		return ReaderRefusal{
			line: e.pos.line
			col:  e.pos.col
			body: '${e.message} (${e.code})'
			eof:  e.message.contains('end of input') || e.message.contains('unterminated ')
		}
	}
	return reader_refusal_data(e)
}

// reader_refusal_reached orders two refusals by how far each got: an
// end-of-input refusal reached the end, every other one reached its position.
fn reader_refusal_reached(a ReaderRefusal, b ReaderRefusal) bool {
	if a.eof != b.eof {
		return a.eof
	}
	if a.line != b.line {
		return a.line > b.line
	}
	return a.col > b.col
}

fn arbitrate_reader_refusals(data_err IError, prog_err IError) IError {
	d := reader_refusal_data(data_err)
	p := reader_refusal_program(prog_err)
	same_place := d.line == p.line && d.col == p.col
	if reader_refusal_reached(p, d) && !same_place {
		// A program refusal that carries no position (0:0 — the lexer's
		// unterminated-string sentence names its own `at line L:C`) is
		// reported as the run reports it, not under a 0:0 it never had
		// (cx-core-data#86: `[?element …]` reads as an EvalDirective, so its
		// data reading now refuses beside the program's).
		head := if p.line == 0 { prog_err.msg() } else { '${p.line}:${p.col}: ${p.body}' }
		return error('${head}\n  the data reading refuses at ${d.line}:${d.col}: ${d.body}')
	}
	if same_place {
		// The two readings agree on where the fault is — there is nothing to
		// arbitrate and nothing to add. Byte-identical to the pre-#1529 answer.
		return data_err
	}
	return error('${data_err.msg()}\n  the program reading refuses at ${p.line}:${p.col}: ${p.body}')
}

fn check_enabled(check string, opts LintOptions) bool {
	if opts.only != '' && opts.only != check {
		return false
	}
	for d in opts.disabled {
		if d == check { return false }
	}
	return true
}

// ── CX-L010 — `[$exists …]` over a single node asks content arity (#1262) ────
//
// `exists(seq)` is `count(seq) > 0` (code.md §6.5, RULED #584/#854): over a
// SINGLE element it answers that element's own child count, so an
// attribute-only `[grant verb=a to=b]` — the element `[$first $d//grant]` just
// returned and `[$name]` reads — tests FALSE. That is the silent-wrong-answer
// class: the page renders, the panel is missing, nothing says why (#1262 was
// found that way; stdlib/diagram.cx had been bitten twice and wrapped its
// optionals in a synthetic `[hit …]`). The presence test is `present`.
//
// The lint flags the shape whose argument is a single node BY CONSTRUCTION:
// a call that yields one item (`first`, `last`, `nth`, `find`, `head`) or an
// element literal. A bare `$binding` or a path is NOT flagged — either may
// legitimately hold a sequence, and `[$exists $_@name]` is the documented
// attribute-existence test. RULED: 1262-a.
const l010_single_node_heads = ['first', 'last', 'nth', 'find', 'head', 'cx:parse', 'store:get-doc']

fn check_l010_exists_over_a_node(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	l010_walk(prog.body, mut findings)
}

fn l010_walk(node ProgramNode, mut findings []Finding) {
	if node is ProgramCall {
		if node.name == 'exists' && node.args().len == 1 {
			a := node.args()[0]
			mut what := ''
			if a is ProgramCall && a.name in l010_single_node_heads {
				what = '[\$${a.name} …]'
			} else if a is ProgramLiteral && a.kind == .cx_element {
				what = 'an element literal'
			}
			if what != '' {
				findings << Finding{
					check:      'CX-L010'
					severity:   .warn
					message:    '[\$exists ${what}] asks the node\'s CONTENT ARITY (its child count), not whether it is present — a childless or attribute-only element reads false'
					line:       node.pos().line
					col:        node.pos().col
					suggestion: 'for presence write [\$present …]; keep [\$exists …] for "does this element have children" and for attribute / path existence ([\$exists \$_@name])'
				}
			}
		}
	}
	match node {
		ProgramDirective {
			for s in node.slots() {
				l010_walk(s.value, mut findings)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l010_walk(ne, mut findings)
			}
			for it in node.items() {
				l010_walk(it, mut findings)
			}
			for a in node.attrs() {
				l010_walk(a.value, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l010_walk(a, mut findings)
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l010_walk(item.node, mut findings)
			}
		}
		Program {
			l010_walk(node.body, mut findings)
		}
		else {}
	}
}


// ── CX-L011 — a bare head that names a callable (RULED: LINTB-1, BARE-1; #1664) ─
//
// Under BARE-1 a bare head is DATA, namespaced or not, and `$` is the only call
// sigil: `[f 1]` beside `[?def f …]` builds an element named `f`, and
// `[s:upper 'a']` beside `[?lib 'cx-stdlib/strings' as=s]` builds one named
// `s:upper`, both at exit 0. The writer almost always meant the call, and the
// class is the silent wrong answer CXF-8 files: #1664's
// `[f--fmt-ns [cast …]]` came to rest as data inside a def body and surfaced
// forty lines away as an attribute refusal about something else.
//
// The rule is SYNTACTIC over the program reading and evaluates nothing. It
// reads the tables the file itself declares:
//   - the `[?def]` names (module scope, order-independent — code.md §12.2.2);
//   - the prefixes the `[?lib]` directives bind (`:as`/`as=`, else the
//     resolver's last segment without `.cx` — §12.1.1, `lib_bound_name`),
//     each narrowed by `:only` exactly as the evaluator registers members (a
//     name `:only` leaves out is not callable as `prefix:name`).
// An import's MEMBERS are the `scope=public` `[?def]`s of its module (§12.6).
// Resolving a module is I/O, so — P17's shape, as for CX-L009's schemas — the
// CLI lane resolves each `[?lib]` it can and hands the module's source bytes
// down in `LintOptions.modules`; this core reads the public defs out of those
// bytes and flags a QName head only when its local is one. An import nobody
// resolved (the corpus graders, the data-only cx, a missing file) keeps every
// local of its namespace — a QName whose prefix an import binds names that
// module's namespace (a module IS a namespace, §12.1.1) — and the finding says
// the members were not resolved rather than claiming more.
//
// A bare head that carries ATTRIBUTES — `name=value` on the head or an
// `[?attr …]` child — is data by its own syntax: a call has no attribute form
// (`[$f n=1]` drops the attribute and refuses the missing argument, `[?attr]`
// in an argument list is refused), so the `$` rewrite this finding offers would
// not be a working call. That is the self-named constructor
// (`[?def point ($x $y) [point x=$x y=$y]]`, lint.cxd 109, 115 and 121) and the
// record a def returns under its own name. A def whose body IS an element of
// its own name is the same constructor with element members
// (`[?def frag (…) [frag [route $r] …]]`, 123): read as a call it would be
// unconditional self-recursion, so that root is not flagged (its children are).
// A `[?quote …]` template is data by
// construction and is not walked, except for the `[?unquote …]` / `[?splice …]`
// holes that re-enter evaluation (122). Walked: the program body and every
// `[?def]` body (a def body is raw source in the program reading, re-read here
// with `parse_program`, positions mapped back into the file). Patterns are
// never walked — a pattern head matches data. Warn severity: a data element
// named after a callable is legal, and `[?cx lint-disable=CX-L011]` or
// `--disable=CX-L011` says so out loud.

// LintModule is ONE resolved `[?lib]` module handed to the lint core: the
// resolver string exactly as the directive spells it, and the module's source.
pub struct LintModule {
pub:
	resolver string
	text     string
}

struct L011Import {
	resolver string
	only     []string
	has_only bool
	resolved bool
	members  map[string]bool
}

struct L011Def {
	name   string
	body   string
	offset int // absolute byte offset of `body` in the linted source
}

struct L011Scope {
mut:
	defs         map[string]bool
	prefixes     map[string]L011Import
}

// lib_bound_name is the prefix a `[?lib]` binds (code.md §12.1.1): its `:as`
// alias, else the resolver's last path segment with a `.cx` suffix dropped.
pub fn lib_bound_name(lib LibNode) string {
	if a := lib.alias {
		return a
	}
	mut seg := lib.resolver_source
	if idx := seg.last_index('/') {
		seg = seg[idx + 1..]
	}
	if seg.ends_with('.cx') {
		seg = seg[..seg.len - 3]
	}
	return seg.trim_right("'\"")
}

// scan_program_lib_resolvers lists the resolver string of every `[?lib]` the
// program declares, in source order, for the CLI lane to resolve before it
// calls `cx_text_lint` (CX-L011's member check). A source the program reader
// refuses declares none.
pub fn scan_program_lib_resolvers(src string) []string {
	prog := parse_program(src) or { return []string{} }
	mut out := []string{}
	l011_scan_libs(prog.body, mut out)
	return out
}

fn l011_scan_libs(node ProgramNode, mut out []string) {
	match node {
		ProgramDirective {
			if node.name == 'lib' {
				if raw := l011_raw_source(node) {
					if lib := parse_lib(raw) {
						if lib.resolver_source !in out {
							out << lib.resolver_source
						}
					}
				}
				return
			}
			for s in node.slots() {
				l011_scan_libs(s.value, mut out)
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l011_scan_libs(it, mut out)
			}
		}
		Program {
			l011_scan_libs(node.body, mut out)
		}
		else {}
	}
}

fn l011_raw_source(d ProgramDirective) ?string {
	for sl in d.slots() {
		if sl.label == 'raw-source' {
			v := sl.value
			if v is ProgramLiteral && v.kind == .string_lit {
				return v.str_val()
			}
		}
	}
	return none
}

// l011_public_defs reads the `scope=public` `[?def]` names out of a module's
// source — the members an importer can call as `prefix:name` (§12.6).
fn l011_public_defs(text string) map[string]bool {
	mut out := map[string]bool{}
	prog := parse_program(text) or { return out }
	l011_public_defs_walk(prog.body, mut out)
	return out
}

fn l011_public_defs_walk(node ProgramNode, mut out map[string]bool) {
	match node {
		ProgramDirective {
			if node.name == 'def' {
				if raw := l011_raw_source(node) {
					if def := parse_def(raw) {
						if sc := def.scope {
							if sc == 'public' {
								out[def.name] = true
							}
						}
					}
				}
			}
		}
		ProgramLiteral {
			for it in node.items() {
				l011_public_defs_walk(it, mut out)
			}
		}
		Program {
			l011_public_defs_walk(node.body, mut out)
		}
		else {}
	}
}

// l011_has_attributes reports whether an element literal carries attributes —
// on its head, or as an `[?attr …]` child — the syntax only data construction
// has.
fn l011_has_attributes(n ProgramLiteral) bool {
	if n.attrs().len > 0 {
		return true
	}
	for it in n.items() {
		if it is ProgramDirective && it.name == 'attr' {
			return true
		}
	}
	return false
}

// l011_walk_holes walks a `[?quote …]` template for the holes that re-enter
// evaluation — `[?unquote …]` and `[?splice …]` — and lints only those.
fn l011_walk_holes(node ProgramNode, scope L011Scope, base int, input string, mut findings []Finding) {
	match node {
		ProgramDirective {
			if node.name == 'unquote' || node.name == 'splice' {
				for s in node.slots() {
					l011_walk(s.value, scope, base, input, mut findings)
				}
				return
			}
			for s in node.slots() {
				l011_walk_holes(s.value, scope, base, input, mut findings)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l011_walk_holes(ne, scope, base, input, mut findings)
			}
			for it in node.items() {
				l011_walk_holes(it, scope, base, input, mut findings)
			}
			for a in node.attrs() {
				l011_walk_holes(a.value, scope, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l011_walk_holes(a, scope, base, input, mut findings)
			}
		}
		else {}
	}
}

fn check_l011_bare_callable_head(input string, opts LintOptions, mut findings []Finding) {
	prog := parse_program(input) or { return }
	mut modules := map[string]string{}
	for m in opts.modules {
		modules[m.resolver] = m.text
	}
	mut scope := L011Scope{}
	mut defs := []L011Def{}
	l011_collect(prog.body, modules, mut scope, mut defs)
	if scope.defs.len == 0 && scope.prefixes.len == 0 {
		return
	}
	l011_walk(prog.body, scope, -1, input, mut findings)
	for d in defs {
		body := parse_program(d.body) or { continue }
		root := body.body
		// A def whose body IS an element of its own name returns that element:
		// the self-named constructor (`[?def frag (…) [frag [route $r] …]]`).
		// Read as a call it would be unconditional self-recursion — a def that
		// never answers — so it cannot be the call the writer meant. Its
		// children are still walked; a self-call anywhere deeper (a recursion
		// under an [?if], lint.cxd 120) is not this shape and is flagged.
		if root is ProgramLiteral && root.kind == .cx_element && root.name() == d.name {
			l011_walk_children(root, scope, d.offset, input, mut findings)
			continue
		}
		l011_walk(root, scope, d.offset, input, mut findings)
	}
}

fn l011_collect(node ProgramNode, modules map[string]string, mut scope L011Scope, mut defs []L011Def) {
	match node {
		ProgramDirective {
			if node.name == 'def' || node.name == 'lib' {
				raw := l011_raw_source(node) or { return }
				if node.name == 'def' {
					def := parse_def(raw) or { return }
					scope.defs[def.name] = true
					mut rel := def.body_start
					if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
						rel = raw.index(def.body) or { -1 }
					}
					if rel >= 0 {
						defs << L011Def{
							name:   def.name
							body:   def.body
							offset: node.pos().offset + rel
						}
					}
				} else {
					lib := parse_lib(raw) or { return }
					mut only := []string{}
					mut has_only := false
					if o := lib.only_imports {
						only = o.clone()
						has_only = true
					}
					for _, export in lib.only_aliases {
						only << export // [only [NAME as=ALIAS]] refers NAME too
					}
					mut resolved := false
					mut members := map[string]bool{}
					if text := modules[lib.resolver_source] {
						resolved = true
						members = l011_public_defs(text)
					}
					scope.prefixes[lib_bound_name(lib)] = L011Import{
						resolver: lib.resolver_source
						only:     only
						has_only: has_only
						resolved: resolved
						members:  members
					}
				}
				return
			}
			for s in node.slots() {
				l011_collect(s.value, modules, mut scope, mut defs)
			}
		}
		ProgramLiteral {
			// A multi-statement program parses as one block literal — the
			// statements are its items.
			for it in node.items() {
				l011_collect(it, modules, mut scope, mut defs)
			}
		}
		Program {
			l011_collect(node.body, modules, mut scope, mut defs)
		}
		else {}
	}
}

// l011_position maps a node position to the file's line/col. `base < 0` is the
// program body itself; otherwise the node sits in a def body that starts at
// byte `base` of `input`, and its offset is relative to that body.
fn l011_position(pos Position, base int, input string) (int, int) {
	if base < 0 {
		return pos.line, pos.col
	}
	abs := base + pos.offset
	if abs < 0 || abs > input.len {
		return pos.line, pos.col
	}
	mut line := 1
	mut line_start := 0
	for i in 0 .. abs {
		if input[i] == `\n` {
			line++
			line_start = i + 1
		}
	}
	return line, abs - line_start + 1
}

fn l011_flag(n ProgramLiteral, why string, base int, input string, mut findings []Finding) {
	line, col := l011_position(n.pos(), base, input)
	findings << Finding{
		check:      'CX-L011'
		severity:   .warn
		message:    'bare head [${n.name()} …] builds DATA — ${why}, and a bare head is data (BARE-1); to call it write [\$${n.name()} …]'
		line:       line
		col:        col
		suggestion: 'write [\$${n.name()} …] to call it; if the element is meant as data, suppress the finding with [?cx lint-disable=CX-L011] or --disable=CX-L011'
	}
}

// l011_why answers why a bare head names a callable, or '' when it does not.
fn l011_why(name string, scope L011Scope) string {
	if name in scope.defs {
		return '`${name}` is a [?def] in scope'
	}
	idx := name.index(':') or { return '' }
	prefix := name[..idx]
	local := name[idx + 1..]
	imp := scope.prefixes[prefix] or { return '' }
	if local == '' || (imp.has_only && local !in imp.only) {
		return ''
	}
	if imp.resolved {
		if !imp.members[local] {
			return ''
		}
		return '`${local}` is a public member of the module [?lib \'${imp.resolver}\'] binds as `${prefix}`'
	}
	return '`${local}` is in the namespace of the module [?lib \'${imp.resolver}\'] binds as `${prefix}` (its members were not resolved here)'
}

fn l011_walk_children(node ProgramLiteral, scope L011Scope, base int, input string, mut findings []Finding) {
	if ne := node.name_expr() {
		l011_walk(ne, scope, base, input, mut findings)
	}
	for it in node.items() {
		l011_walk(it, scope, base, input, mut findings)
	}
	for a in node.attrs() {
		l011_walk(a.value, scope, base, input, mut findings)
	}
	for s in node.slots() {
		l011_walk(s.value, scope, base, input, mut findings)
	}
}

fn l011_walk(node ProgramNode, scope L011Scope, base int, input string, mut findings []Finding) {
	match node {
		ProgramLiteral {
			if node.kind == .cx_element && node.name() != '' && !l011_has_attributes(node) {
				why := l011_why(node.name(), scope)
				if why != '' {
					l011_flag(node, why, base, input, mut findings)
				}
			}
			l011_walk_children(node, scope, base, input, mut findings)
		}
		ProgramDirective {
			if node.name == 'quote' {
				for s in node.slots() {
					l011_walk_holes(s.value, scope, base, input, mut findings)
				}
				return
			}
			for s in node.slots() {
				l011_walk(s.value, scope, base, input, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l011_walk(a, scope, base, input, mut findings)
			}
		}
		ProgramForComp {
			// L100: THE ONE traversal (program_for_walk.v).
			for item in for_comp_children(node) {
				l011_walk(item.node, scope, base, input, mut findings)
			}
		}
		Program {
			l011_walk(node.body, scope, base, input, mut findings)
		}
		else {}
	}
}

// ── directive clause grammar — the load refusals, reported by lint ───────────
//
// RULED: CXF-4 (#1533, generalizing #1526's `[?let]` half). Every directive
// whose CLAUSE GRAMMAR the evaluator refuses is refused here too, with the
// evaluator's own code and sentence, because lint's promise ("it parses and
// the checks pass") was false for exactly this class: `cx lint` answered 0 on
// `[?if C [thn 'a']]`, `[?if C 'a' 'b']`, `[?match 1]`, `[?match 1 'a']`,
// `[?fn ($x)]` and `[?def f [returns int] 1]`, each of which `cx FILE`
// refuses before it runs a step.
//
// The rules themselves are NOT here and are not written twice: they live in
// `directive_shape.v` (Ring 0) and the evaluator calls the same functions, so
// a drift is impossible rather than merely unlikely. What is here is the walk
// and lint's diagnostic FORMAT — `L:C: sentence (code)`, the shape #1526's
// fixtures already pin.
//
// `[?for]`'s clause grammar is not in that list because the program PARSER
// refuses it (`[?for] requires a [yield …] clause`, a misspelled `[inn …]`
// head, a bare body), so lint — which parses the same program — has always
// answered 2 for it. `conformance/lint.cxd` pins that side too, so the parity
// is measured from both directions instead of assumed.
//
// ── [?let] binding shape — the load refusal, reported by lint (#1526) ─────────
//
// RULED: TRAP-1 (CXF-4, lint parity). `[?let]`'s positional form is zero or
// more `[= $x V]` binding clauses followed by the body; eval_let refuses a
// non-last positional that is not one, with `cx-err:CXER0001`. lint parsed the
// same program, saw the same shape and said nothing, so `cx lint` answered 0 on
// a program `cx FILE` could not load — the exact parity gap CXF-4 names.
//
// This is NOT a finding: a finding is style, suppressible and severity-graded,
// and this program cannot run at all. It refuses the way a parse error does —
// `cx_text_lint` returns the error, the CLI prints `cx lint: …` and exits 2
// (cli.md §3.5's "2 on error").
//
// The flagged shape is deliberately the unambiguous one: a non-last positional
// spelled `[= …]` whose child count is not 2. `[= $x]` is not a binding clause
// AND not an equality operator element under any reading, so there is no
// well-formed program this refuses — while `[?let [= $a $b]]` (equality as the
// body) and every legal binding stay untouched.
fn check_directive_shapes(input string) ! {
	prog := parse_program(input) or { return }
	walk_let_binding_shape(prog.body)!
}

// check_def_bodies parses every `[?def]` body in `input` — a top-level def, a
// def nested in another form, a def inside a def body — where it stands in
// the file (parse_program_at), and refuses the first that does not parse
// (cx-private#1777). A def whose HEAD does not parse is refused with the
// run's own `[?def] parse:` sentence, at the def's position.
fn check_def_bodies(input string) ! {
	prog := parse_program(input) or { return }
	walk_def_bodies(prog.body, false)!
}

fn walk_def_bodies(node ProgramNode, in_def bool) ! {
	match node {
		ProgramDirective {
			// quoted code is data — nothing in it is defined or evaluated
			if node.name == 'quote' {
				return
			}
			if node.name == 'def' {
				raw := l011_raw_source(node) or { return }
				def := parse_def(raw) or {
					return error('${node.pos().line}:${node.pos().col}: [?def] parse: ${err.msg()} (cx-err:CXER0100)')
				}
				if def.body_start <= 0 || def.body_start > raw.len {
					return
				}
				base := position_advanced_by(Position{
					line: node.pos().line
					col:  node.pos().col
				}, raw[..def.body_start])
				body := parse_program_at(def.body, base) or {
					return error('[?def] `${def.name}` body parse: ${err.msg()}')
				}
				if in_def {
					// the run refuses a def inside a function body when it
					// reaches it (E_NESTED_DEF); a def body is never a place
					// for one, so lint refuses it where it stands
					return error('${node.pos().line}:${node.pos().col}: E_NESTED_DEF: `[?def ${def.name}]` is not permitted inside a function body (definitions are top/module-level only) (cx-err:CXER0204)')
				}
				// cx-private#1843 §11: the body's shapes, as the def's load
				// refuses them (program_shape_fault)
				walk_let_binding_shape(body.body)!
				walk_def_bodies(body.body, true)!
				return
			}
			// cx-private#1812 gap-181: a `[?const]` body is captured verbatim
			// and parsed only when the program or its module loads, exactly
			// as a def body is — so lint parses it where it stands and
			// refuses with the run's own sentence at the FILE's line:column.
			if node.name == 'const' {
				raw := l011_raw_source(node) or { return }
				cn := parse_const(raw) or {
					return error('${node.pos().line}:${node.pos().col}: [?const] parse: ${err.msg()} (cx-err:CXER0212)')
				}
				off := raw.last_index(cn.value_source) or { return }
				base := position_advanced_by(Position{
					line: node.pos().line
					col:  node.pos().col
				}, raw[..off])
				cbody := parse_program_at(cn.value_source, base) or {
					return error('[?const] `${cn.name}` body parse: ${err.msg()}')
				}
				walk_def_bodies(cbody.body, in_def)!
				return
			}
			// a `[?fn]` body is a function body too: the run refuses a
			// `[?def]` reached inside one (E_NESTED_DEF), so lint does
			// (cx-private#1777, REFUTE-1: lint.cxd 129)
			inner := in_def || node.name == 'fn'
			for s in node.slots() {
				walk_def_bodies(s.value, inner)!
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				walk_def_bodies(ne, in_def)!
			}
			for it in node.items() {
				walk_def_bodies(it, in_def)!
			}
			for a in node.attrs() {
				walk_def_bodies(a.value, in_def)!
			}
		}
		ProgramCall {
			for a in node.args() {
				walk_def_bodies(a, in_def)!
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				walk_def_bodies(item.node, in_def)!
			}
		}
		Program {
			walk_def_bodies(node.body, in_def)!
		}
		else {}
	}
}

fn walk_let_binding_shape(node ProgramNode) ! {
	// the walk is Ring 0's (directive_shape.v), shared with a [?def]'s load
	if f := program_shape_fault(node) {
		if f.line > 0 {
			return error('${f.line}:${f.col}: ${f.message} (${f.code})')
		}
		return error('${f.message} (${f.code})')
	}
}

// ── CX-L006 — a nested [?let] (#65; cx-private#1813 §19) ──────────────────────
//
// [?let] takes ALL its bindings in ONE flat list, each seeing the ones before
// it (code.md §8.5), so a [?let] whose body is directly another [?let] is a
// `let*` written the verbose way — the primer's `ap-nested-let-wrong`, "a
// rewrite an assistant should never emit" — and `cx fmt --collapse-lets`
// already performs the rewrite. The finding is 1170-c's cascade: "a [?let]
// directive that has another [?let] directive as a DIRECT child", at TWO
// levels (GAPS-1, cx-private#1813 §19, mirrors cx-home/cx-examples#8; it fired
// only at three, and the l122 evaluation filed the two-level miss as a drift).
// A link is the exact shape `--collapse-lets` collapses: a positional [?let]
// whose children before its body are all `[= …]` binding clauses (one or
// more), and whose body is the next link. It is an advisory (info),
// DETECT-ONLY hint on the OUTERMOST link of a chain, naming the rewrite. A
// [?let] reached through anything but the body — an [?if] branch, a binding's
// value, an [?fn] body — is a different scope and is not nested; nor is the
// legacy labeled-slot form.

const let_staircase_min = 2

// is_let_binding_clause reports whether `n` is a `[= $x V]` binding clause —
// the exact shape eval_let's binding_clause accepts.
fn is_let_binding_clause(n ProgramNode) bool {
	if n is ProgramLiteral {
		if n.kind == .cx_element && n.name() == '=' && n.items().len == 2 {
			head := n.items()[0]
			if head is ProgramBinding {
				return head.path().len == 0
			}
		}
	}
	return false
}

// let_link returns the body of `d` IFF `d` is a positional [?let] whose
// children before its body are all `[= …]` binding clauses (at least one), and
// the number of those bindings — the shape `cx fmt --collapse-lets` collapses.
// No labeled (legacy bind/value/body) slots. Else none.
struct LetLink {
	body     ProgramNode
	bindings int
}

fn let_link(d ProgramDirective) ?LetLink {
	mut positionals := []ProgramNode{}
	for s in d.slots() {
		if s.kind == .labeled {
			return none
		}
		positionals << s.value
	}
	if positionals.len < 2 {
		return none
	}
	for p in positionals[..positionals.len - 1] {
		if !is_let_binding_clause(p) {
			return none
		}
	}
	return LetLink{
		body:     positionals[positionals.len - 1]
		bindings: positionals.len - 1
	}
}

// let_staircase_depth counts consecutive [?let] links from `d` and returns
// (depth, bindings, terminal_body) — terminal_body is the first body that is
// not itself a link.
fn let_staircase_depth(d ProgramDirective) (int, int, ProgramNode) {
	mut depth := 0
	mut bindings := 0
	mut cur := ProgramNode(d)
	for {
		if cur is ProgramDirective {
			if cur.name == 'let' {
				if link := let_link(cur) {
					depth++
					bindings += link.bindings
					cur = link.body
					continue
				}
			}
		}
		break
	}
	return depth, bindings, cur
}

fn check_l006_let_staircase(input string, mut findings []Finding) {
	// Parse the PROGRAM reading; a pure-data resource (no [?let] program form)
	// simply doesn't parse here and is skipped.
	prog := parse_program(input) or { return }
	walk_let_staircase(prog.body, mut findings)
}

fn walk_let_staircase(node ProgramNode, mut findings []Finding) {
	if node is ProgramDirective {
		// A [?def] body is raw source in the program reading: parse it and
		// walk it as its own program, the findings placed at their lines in
		// the file (lint.cxd 130 — the letter's own case is a def body; red on
		// the wave-2 union).
		if node.name == 'def' {
			raw := l011_raw_source(node) or { return }
			def := parse_def(raw) or { return }
			mut rel := def.body_start
			if rel < 0 || rel > raw.len || !raw[rel..].starts_with(def.body) {
				rel = raw.index(def.body) or { return }
			}
			body := parse_program(def.body) or { return }
			mut inner := []Finding{}
			walk_let_staircase(body.body, mut inner)
			pre := raw[..rel]
			nl := pre.count('\n')
			last_nl := pre.last_index('\n') or { -1 }
			for f in inner {
				line := node.pos().line + nl + f.line - 1
				col := if f.line == 1 {
					if nl == 0 { node.pos().col + rel + f.col - 1 } else { rel - last_nl + f.col - 1 }
				} else {
					f.col
				}
				findings << Finding{
					...f
					line: line
					col:  col
				}
			}
			return
		}
		if node.name == 'let' {
			depth, bindings, terminal := let_staircase_depth(node)
			if depth >= let_staircase_min {
				findings << Finding{
					check:      'CX-L006'
					severity:   .info
					message:    'nested [?let] (${depth} levels) — a [?let] whose body is another [?let]; [?let] takes every binding in one flat list, each seeing the ones before it: `cx fmt --collapse-lets` rewrites it to one flat [?let]'
					line:       node.pos().line
					col:        node.pos().col
					suggestion: 'run `cx fmt --collapse-lets FILE` (`-w` writes it), or write the ${bindings} bindings in order in one [?let] followed by the body'
				}
				// Do not descend INTO the flagged chain (avoid re-flagging the
				// inner lets); continue scanning its bindings and its terminal
				// body, where a nesting of their own is a finding of its own.
				walk_let_chain_bindings(node, depth, mut findings)
				walk_let_staircase(terminal, mut findings)
				return
			}
		}
	}
	walk_let_staircase_children(node, mut findings)
}

// walk_let_chain_bindings scans the binding clauses of the `depth` links of a
// flagged chain: a [?let] inside a binding's value is a scope of its own.
fn walk_let_chain_bindings(d ProgramDirective, depth int, mut findings []Finding) {
	mut cur := ProgramNode(d)
	for _ in 0 .. depth {
		if cur is ProgramDirective {
			n := cur.slots().len
			for i, s in cur.slots() {
				if i < n - 1 {
					walk_let_staircase(s.value, mut findings)
				}
			}
			cur = cur.slots()[n - 1].value
		}
	}
}

fn walk_let_staircase_children(node ProgramNode, mut findings []Finding) {
	match node {
		ProgramDirective {
			for s in node.slots() {
				walk_let_staircase(s.value, mut findings)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				walk_let_staircase(ne, mut findings)
			}
			for it in node.items() {
				walk_let_staircase(it, mut findings)
			}
			for a in node.attrs() {
				walk_let_staircase(a.value, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				walk_let_staircase(a, mut findings)
			}
		}
		ProgramForComp {
			// L100: THE ONE traversal (program_for_walk.v).
			for item in for_comp_children(node) {
				walk_let_staircase(item.node, mut findings)
			}
		}
		Program {
			walk_let_staircase(node.body, mut findings)
		}
		else {}
	}
}

// ── CX-L001 — comment-style consistency ──────────────────────────────────────

// Detect single-line [- block ] comments alongside # line comments
// in the same document. The v3.4 line-comment form (`# ...`) is
// canonical for one-liners; the [- block ] form is reserved for
// multi-line. A document mixing both for single lines indicates
// style drift the user can clean up by switching the single-line
// blocks to `#` form.
//
// Implementation note: the parser strips `#` line comments at parse
// time, so they are not visible in the AST. Detection scans the
// source text directly (mirroring CX-L005's source-text approach)
// for `# ...EOL` patterns and `[- ... ]` patterns, classifying each
// block comment as single-line or multi-line by whether its body
// contains a newline. If a document has at least one line comment
// AND at least one single-line block comment, every single-line
// block comment is flagged.
// ── CX-L007 — aggregation over a simple field accessor (#610) ────────────────
//
// `[$count $x/field]` (and $empty / $exists) over a PURE child chain is a
// FIELD READ: per code.md §6.2 it aggregates the field's CONTENT — for a
// field holding one element, the inner element's own arity — never "how
// many children matched". The trap was ruled by-design in #584 (the
// field-read algebra is load-bearing platform-wide); at scale the guard is
// this lint, not folklore. Warning severity: the composition is legal and
// sometimes intended (`[$count $x/list]` over a multi-item field is
// idiomatic), so the finding teaches the sanctioned match-counting idioms
// rather than forbidding the read.
fn check_l007_field_read_aggregation(input string, mut findings []Finding) {
	prog := parse_program(input) or { return } // not program source → not this rule's domain
	l007_walk(prog.body, mut findings)
}

fn l007_flag(call ProgramCall, b ProgramBinding, mut findings []Finding) {
	mut chain := '\$${b.name}'
	for st in b.path() {
		chain += '/${st.name}'
	}
	findings << Finding{
		check:    'CX-L007'
		severity: .warn
		message:  '[\$${call.name} ${chain}] aggregates the FIELD\'s content (code.md §6.2: a one-element field reports the inner element\'s arity), not how many `${b.path().last().name}` children matched'
		path:     chain
		line:     call.pos().line
		col:      call.pos().col
		suggestion: 'for match-counting use [\$${call.name} ${chain.all_before_last('/')}//${b.path().last().name}], [\$count ${chain.all_before_last('/')}/*], or a predicate step; keep the field read only if you mean the content'
	}
}

fn l007_walk(n ProgramNode, mut findings []Finding) {
	match n {
		Program {
			l007_walk(n.body, mut findings)
		}
		ProgramCall {
			if n.name in ['count', 'empty', 'exists'] && n.args().len == 1 {
				a := n.args()[0]
				if a is ProgramBinding {
					if a.path().len > 0 {
						mut pure_chain := true
						for st in a.path() {
							if st.kind != .child || st.predicates.len > 0 {
								pure_chain = false
								break
							}
						}
						if pure_chain {
							l007_flag(n, a, mut findings)
						}
					}
				}
			}
			for a in n.args() {
				l007_walk(a, mut findings)
			}
		}
		ProgramDirective {
			for s in n.slots() {
				l007_walk(s.value, mut findings)
			}
		}
		ProgramForComp {
			// L100: THE ONE traversal (program_for_walk.v).
			for item in for_comp_children(n) {
				l007_walk(item.node, mut findings)
			}
		}
		ProgramLiteral {
			for it in n.items() {
				l007_walk(it, mut findings)
			}
			for at in n.attrs() {
				l007_walk(at.value, mut findings)
			}
			for s in n.slots() {
				l007_walk(s.value, mut findings)
			}
			if ne := n.name_expr() {
				l007_walk(ne, mut findings)
			}
		}
		else {}
	}
}

fn check_l001_comment_style(input string, doc Document, mut findings []Finding) {
	mut has_line_comment := false
	mut single_line_blocks := [][3]int{} // [start_byte, line, col]

	src := input.bytes()
	mut i := 0
	mut line := 1
	mut col := 1
	for i < input.len {
		c := input[i]
		if c == `\n` {
			line++
			col = 1
			i++
			continue
		}
		// Skip quoted strings to avoid false positives — a quote opens one ONLY
		// at a token start, the reader's rule (RULED: CXF-5, #1521): a mid-word
		// apostrophe (`it's`) is prose, and reading it as an opener ran a
		// phantom string to EOF and hid every later finding (#1618).
		if (c == `'` || c == `"`) && span_token_start_at(src, i, 0) {
			end := skip_quoted_region(src, i)
			line, col = lint_scan_advance(src, i, end, line, col)
			i = end
			continue
		}
		// Skip raw-text blocks [# ... #] — content is not comment text.
		if c == `[` && i + 1 < input.len && input[i + 1] == `#` {
			i += 2; col += 2
			for i + 1 < input.len && !(input[i] == `#` && input[i + 1] == `]`) {
				if input[i] == `\n` { line++; col = 1 } else { col++ }
				i++
			}
			if i + 1 < input.len { i += 2; col += 2 }
			continue
		}
		// Line comment: # to end of line.
		if c == `#` {
			has_line_comment = true
			for i < input.len && input[i] != `\n` { i++; col++ }
			continue
		}
		// Block comment: [; ... ]. The body runs to the matching `]`, balancing
		// nested `[`…`]` (a comment may contain bracketed prose), mirroring the
		// reader's read_until_close. Multi-line if the body contains a newline.
		// (`[-` is the subtraction operator post the [; …] migration, never a
		// comment — so this rule no longer keys on it.)
		if c == `[` && i + 1 < input.len && input[i + 1] == `;` {
			start_line := line
			start_col := col
			start_byte := i
			i += 2; col += 2
			mut multiline := false
			mut depth := 0
			for i < input.len {
				ch := input[i]
				if ch == `[` {
					depth++
				} else if ch == `]` {
					if depth == 0 {
						break
					}
					depth--
				}
				if ch == `\n` { multiline = true; line++; col = 1 } else { col++ }
				i++
			}
			if i < input.len { i++; col++ }
			if !multiline {
				single_line_blocks << [start_byte, start_line, start_col]!
			}
			continue
		}
		i++
		col++
	}

	if has_line_comment && single_line_blocks.len > 0 {
		for blk in single_line_blocks {
			findings << Finding{
				check: 'CX-L001'
				severity: .info
				message: "single-line block comment '[; ... ]' alongside # line comments — pick one style"
				path: ''
				line: blk[1]
				col: blk[2]
				suggestion: 'rewrite as # line comment for consistency, or move to multi-line block form'
			}
		}
	}
	_ = doc
}

// CX-L002 (long/short type-annotation mixing) removed by short
// aliases (`:i`/`:s`/…) are gone, so there is no mixing to police and the
// check, its source-scan helper, and the long/short alias tables are deleted.

// ── CX-L003 — unused anchor ──────────────────────────────────────────────────

// Walk the document collecting anchor declarations and alias/merge
// references. Emit a Finding for each anchor never referenced.
fn check_l003_unused_anchors(doc Document, mut findings []Finding) {
	mut anchors := map[string]string{} // anchor name -> CXPath
	mut refs := map[string]bool{}
	walk_collect_anchors_refs('', doc.elements, mut anchors, mut refs)
	for name, path in anchors {
		if name !in refs {
			findings << Finding{
				check: 'CX-L003'
				severity: .warn
				message: "anchor '${name}' declared but never referenced"
				path: path
				line: 0 // unknown without parser positions
				col: 0
				suggestion: "remove the anchor declaration, or add a *${name} reference"
			}
		}
	}
}

fn walk_collect_anchors_refs(parent string, nodes []Node, mut anchors map[string]string,
 mut refs map[string]bool) {
	mut name_count := map[string]int{}
	for n in nodes {
		if n.is_element() {
			el := n.element()
			idx := name_count[el.name]
			name_count[el.name] = idx + 1
			path := if parent == '' { '/' + el.name } else { parent + '/' + el.name }
			if name := el.anchor() {
				anchors[name] = path
			}
			if name := el.merge() {
				refs[name] = true
			}
			walk_collect_anchors_refs(path, el.items, mut anchors, mut refs)
		} else if n.is_alias_node() {
			refs[n.alias_node().name] = true
		}
	}
}

// ── CX-L004 — dangling alias / merge ─────────────────────────────────────────

// Walk the document collecting all anchor names, then walk again
// looking for alias/merge references whose target wasn't declared.
fn check_l004_dangling_aliases(doc Document, mut findings []Finding) {
	mut anchors := map[string]string{}
	mut tmp_refs := map[string]bool{}
	walk_collect_anchors_refs('', doc.elements, mut anchors, mut tmp_refs)
	walk_check_dangling('', doc.elements, anchors, mut findings)
}

fn walk_check_dangling(parent string, nodes []Node, anchors map[string]string,
 mut findings []Finding) {
	mut name_count := map[string]int{}
	for n in nodes {
		if n.is_element() {
			el := n.element()
			idx := name_count[el.name]
			name_count[el.name] = idx + 1
			path := if parent == '' { '/' + el.name } else { parent + '/' + el.name }
			if name := el.merge() {
				if name !in anchors {
					findings << Finding{
						check: 'CX-L004'
						severity: .error_severity
						message: "merge reference '*${name}' has no matching '&${name}' anchor"
						path: path
						line: 0
						col: 0
						suggestion: "declare '&${name}' on a sibling element, or remove the merge reference"
					}
				}
			}
			walk_check_dangling(path, el.items, anchors, mut findings)
		} else if n.is_alias_node() {
			an := n.alias_node()
			if an.name !in anchors {
				findings << Finding{
					check: 'CX-L004'
					severity: .error_severity
					message: "alias '*${an.name}' has no matching '&${an.name}' anchor"
					path: parent
					line: 0
					col: 0
					suggestion: "declare '&${an.name}' on a sibling element, or remove the alias"
				}
			}
		}
	}
}

// ── CX-L005 — v3.4 deprecated patterns ───────────────────────────────────────

// Source-text-level checks for patterns that round-trip differently
// between v3.3 and v3.4. The leading-zero check is implemented;
// sized-type-needed and explicit-bool-attr are stubs.
fn check_l005_deprecated_patterns(input string, _ Document, mut findings []Finding) {
	check_l005_leading_zero(input, mut findings)
}

// check_l005_leading_zero scans the source text for tokens that
// look like leading-zero numerics (e.g. `02134`). In v3.3 these
// auto-typed to int (after dropping leading zeros); in v3.4 they
// stay strings. Warn if the token appears unquoted; the user may
// be expecting v3.3 semantics.
fn check_l005_leading_zero(input string, mut findings []Finding) {
	src := input.bytes()
	mut line := 1
	mut col := 1
	mut i := 0
	for i < input.len {
		c := input[i]
		if c == `\n` {
			line++
			col = 1
			i++
			continue
		}
		// A `[#…#]` raw span is OPAQUE (grammar [31]; the primer's §2): no
		// quote, comment or numeric inside it means anything, so it is skipped
		// whole with the reader's own recognizer from the `lexical.v` shelf.
		// #1615: this scan used to see `[#` as a `#` line comment and then read
		// the raw block's NEXT line as source — an odd apostrophe there opened
		// a phantom string that ran to the end of the file, and every finding
		// after it was dropped (conformance/platform/session.cxd). A raw span
		// that never closes was already refused by the reader.
		if raw_span_open_at(src, i) {
			end := raw_span_end(src, i) or { src.len }
			line, col = lint_scan_advance(src, i, end, line, col)
			i = end
			continue
		}
		// A `[; … ]` block comment is opaque prose — quotes mean nothing in it
		// and a numeric in it is not a value — so it is skipped whole with the
		// shelf's `block_comment_end` (#1618: an apostrophe in a comment opened
		// the same phantom string #1615 names).
		if block_comment_open_at(src, i) {
			end := block_comment_end(src, i) or { src.len }
			line, col = lint_scan_advance(src, i, end, line, col)
			i = end
			continue
		}
		// Skip strings/quoted tokens to avoid false positives — a quote opens one
		// ONLY at a token start, the reader's rule (RULED: CXF-5, #1521): a
		// mid-word apostrophe (`it's`) is prose, not an opener (#1618).
		if (c == `'` || c == `"`) && span_token_start_at(src, i, 0) {
			end := skip_quoted_region(src, i)
			line, col = lint_scan_advance(src, i, end, line, col)
			i = end
			continue
		}
		// Skip line comments (#...EOL); block comments were skipped above.
		if c == `#` {
			for i < input.len && input[i] != `\n` { i++; col++ }
			continue
		}
		// A leading-zero numeric is a WHOLE value run (#1619, D47a): at a token
		// start (the reader's own boundary rule), the run `value_run_end`
		// covers — cut at an array/object delimiter — must be an optional sign,
		// a `0`, and one or more digits (with `_` separators) to its end. A
		// zero-padded ordinal glued inside a bareword (`session-010-x`,
		// `010-l003-unused-anchor`) is ONE bareword the reader never types, so
		// it is never flagged; a SIGNED run (`-0123`) is flagged. `0`, `0.5`,
		// `0x…`, `0123e5` and `0123abc` are not leading-zero integers.
		if (c == `0` || ((c == `-` || c == `+`) && i + 1 < input.len && input[i + 1] == `0`))
			&& span_token_start_at(src, i, 0) {
			mut end := value_run_end(src, i)
			for end > i && (src[end - 1] == `,` || src[end - 1] == `)` || src[end - 1] == `}`) {
				end--
			}
			token := input[i..end]
			if is_leading_zero_int_run(token) {
				findings << Finding{
					check: 'CX-L005'
					severity: .warn
					message: "leading-zero numeric '${token}' is now a string in v3.4 (was int in v3.3)"
					path: '' // tracked by line:col, no AST path
					line: line
					col: col
					suggestion: "if you want it as a string keep as-is; if you wanted the numeric, drop the leading zero"
				}
			}
			line, col = lint_scan_advance(src, i, end, line, col)
			i = if end > i { end } else { i + 1 }
			continue
		}
		i++
		col++
	}
}

// is_leading_zero_int_run answers whether a whole value run is a leading-zero
// integer: `has_leading_zero_int`'s shape (an optional sign, then `0` and more)
// with every byte after the sign a digit or a `_` separator, and a digit right
// after the `0`.
fn is_leading_zero_int_run(tok string) bool {
	if !has_leading_zero_int(tok) {
		return false
	}
	d := if tok[0] == `-` || tok[0] == `+` { tok[1..] } else { tok }
	if d.len < 2 || d[0] != `0` || d[1] < `0` || d[1] > `9` {
		return false
	}
	for b in d.bytes() {
		if !((b >= `0` && b <= `9`) || b == `_`) {
			return false
		}
	}
	return true
}

// lint_scan_advance moves a source scan's 1-based line/col from byte `from`
// to byte `to` across a span the scan skips whole (a raw span, a comment, a
// quoted region), so the findings after it keep their true positions.
fn lint_scan_advance(src []u8, from int, to int, line int, col int) (int, int) {
	mut l := line
	mut c := col
	for k in from .. to {
		if src[k] == `\n` {
			l++
			c = 1
		} else {
			c++
		}
	}
	return l, c
}

// ── Suppression: [?cx lint-disable=...] / lint-enable=... ────────────────────
//
// Per D7. Directives are CXDirective nodes whose attrs
// contain `lint-disable=CHECK,CHECK,...` or `lint-enable=...`. Scope
// is "from the directive onward in document order until the
// enclosing element ends or a counter-directive". `lint-disable=all`
// suppresses every check.
//
// build_lint_suppression_map walks the document with a scope stack
// and records, for every Element, the set of check IDs disabled at
// that element's path. filter_suppressed drops any finding whose
// path falls within the disabled scope of a check.

fn build_lint_suppression_map(doc Document) map[string]map[string]bool {
	mut current := map[string]bool{}
	mut by_path := map[string]map[string]bool{}
	// Walk prolog + top-level elements as one stream — top-level
	// directives govern everything that follows in the document, not
	// just the sub-list they happen to live in. There is no
	// "enclosing element" at the document scope, so no save/restore
	// boundary applies here.
	for n in doc.prolog {
		process_lint_node(n, '', mut current, mut by_path)
	}
	for n in doc.elements {
		process_lint_node(n, '', mut current, mut by_path)
	}
	return by_path
}

fn process_lint_node(n Node, parent string, mut current map[string]bool, mut by_path map[string]map[string]bool) {
	match n.kind() {
		.cx_directive_node {
			for a in n.cx_directive_node().attrs {
				val := scalar_value_str(a.value)
				if a.name == 'lint-disable' {
					for c in split_check_list(val) {
						current[c] = true
					}
				} else if a.name == 'lint-enable' {
					for c in split_check_list(val) {
						current.delete(c)
					}
				}
			}
		}
		.element {
			e := n.element()
			path := if parent == '' { '/' + e.name } else { parent + '/' + e.name }
			by_path[path] = current.clone()
			// Recurse into element body with restore-on-exit so the
			// directive's scope ends with the enclosing element per
			// D7.
			saved := current.clone()
			for child in e.items {
				process_lint_node(child, path, mut current, mut by_path)
			}
			current.clear()
			for k, v in saved {
				current[k] = v
			}
		}
		else {}
	}
}

fn split_check_list(val string) []string {
	mut out := []string{}
	for part in val.split(',') {
		t := part.trim_space()
		if t.len > 0 { out << t }
	}
	return out
}

// finding_check_disabled returns true when the finding's path falls
// within an element scope where the finding's check is disabled, OR
// when 'all' was disabled. Findings with empty path (source-text-
// positioned, like CX-L001 / CX-L005) are matched against the
// document-root scope only — finer-grained line-based suppression
// is a future enhancement.
fn finding_check_disabled(f Finding, by_path map[string]map[string]bool) bool {
	if f.path == '' {
		// Source-text-positioned findings consult the empty-path
		// (document-root) scope. The walk records by_path['/<root>']
		// for every top-level Element; we use the first one as the
		// root-scope proxy. If no scope was recorded at all, no
		// suppression applies.
		if by_path.len == 0 { return false }
		for _, scope in by_path {
			if 'all' in scope || f.check in scope {
				return true
			}
			break
		}
		return false
	}
	// Walk path prefixes from full path up to /. Finding is suppressed
	// if any prefix has the check (or 'all') disabled.
	mut p := f.path
	for {
		if scope := by_path[p] {
			if 'all' in scope || f.check in scope {
				return true
			}
		}
		idx := p.last_index('/') or { return false }
		if idx == 0 {
			break
		}
		p = p[..idx]
	}
	return false
}

fn filter_suppressed(findings []Finding, by_path map[string]map[string]bool) []Finding {
	mut out := []Finding{cap: findings.len}
	for f in findings {
		if !finding_check_disabled(f, by_path) {
			out << f
		}
	}
	return out
}

// ── .cxlint.cx config-file support ───────────────────────────────────────────
//
// Per D7 second mechanism. A `.cxlint.cx` file (CX-formatted)
// at the working directory or any ancestor provides default
// suppressions. Recognized children of the [lint] root element:
//
// [disable check=CX-L003] # disable a check globally
// [severity check=CX-L005 level=info] # override severity
//
// `path=...` glob filters and `--config=...` explicit paths are
// future enhancements; v0 supports the no-glob "disable everywhere"
// and "severity override" cases since those cover most adoption
// patterns. Missing config file is not an error.

pub struct LintConfig {
pub mut:
	disabled []string // check IDs disabled by config
	severity_override map[string]Severity // check ID → effective severity
}

// load_lint_config_from parses a .cxlint.cx file content into a
// LintConfig. Empty content / missing top-level [lint] element
// returns the empty config.
pub fn load_lint_config_from(content string) !LintConfig {
	mut cfg := LintConfig{
		disabled: []string{}
		severity_override: map[string]Severity{}
	}
	if content.trim_space() == '' { return cfg }
	doc := parse(content)!
	for n in doc.elements {
		if n.is_element() {
			e := n.element()
			if e.name != 'lint' { continue }
			for child_node in e.items {
				if child_node.is_element() {
					child := child_node.element()
					// attr-EXACT (#203.2 discipline, via #880): an attribute no
					// clause grants is a loud config error, never silently
					// ignored — `[disable check=CX-L003 path='legacy/**']` used
					// to disable the rule REPO-WIDE while reading as scoped.
					match child.name {
						'disable' {
							for a in child.attrs {
								if a.name != 'check' {
									return error('.cxlint.cx: [disable] admits only check= — unknown attribute `${a.name}` (per-path scoping is not implemented; scope by directory-level config files instead)')
								}
							}
							if v := element_attr_string(child, 'check') {
								cfg.disabled << v
							}
						}
						'severity' {
							for a in child.attrs {
								if a.name !in ['check', 'level'] {
									return error('.cxlint.cx: [severity] admits only check= and level= — unknown attribute `${a.name}`')
								}
							}
							if check := element_attr_string(child, 'check') {
								if level := element_attr_string(child, 'level') {
									if sev := parse_severity_level(level) {
										cfg.severity_override[check] = sev
									}
								}
							}
						}
						else {
							return error('.cxlint.cx: unknown [lint] clause `${child.name}` — the config admits [disable] and [severity]')
						}
					}
				}
			}
		}
	}
	return cfg
}

fn element_attr_string(e Element, name string) ?string {
	for a in e.attrs {
		if a.name == name {
			return scalar_value_str(a.value)
		}
	}
	return none
}

fn parse_severity_level(s string) ?Severity {
	return match s {
		'info' { ?Severity(.info) }
		'warn' { ?Severity(.warn) }
		'error' { ?Severity(.error_severity) }
		else { none }
	}
}

// merge_config_into_options applies a LintConfig to a LintOptions:
// the config's disabled list extends the options' disabled list (de-
// duplicated). Severity overrides are stored in the LintOptions for
// the post-pass renderer to apply.
pub fn merge_config_into_options(cfg LintConfig, opts LintOptions) LintOptions {
	mut combined := opts.disabled.clone()
	for d in cfg.disabled {
		if d !in combined { combined << d }
	}
	return LintOptions{
		disabled: combined
		only: opts.only
		severity_override: cfg.severity_override.clone()
		schemas: opts.schemas.clone()
		modules: opts.modules.clone()
	}
}

// apply_severity_overrides rewrites Finding.severity per the config's
// severity_override map. Used after cx_text_lint when overrides are
// present.
pub fn apply_severity_overrides(findings []Finding, overrides map[string]Severity) []Finding {
	if overrides.len == 0 { return findings }
	mut out := []Finding{cap: findings.len}
	for f in findings {
		if sev := overrides[f.check] {
			out << Finding{
				check: f.check
				severity: sev
				message: f.message
				path: f.path
				line: f.line
				col: f.col
				suggestion: f.suggestion
			}
		} else {
			out << f
		}
	}
	return out
}

// ── Renderers ────────────────────────────────────────────────────────────────

// lint_render_text produces gcc-style "path:line: SEVERITY [CHECK-ID] message".
pub fn lint_render_text(findings []Finding) string {
	if findings.len == 0 { return '' }
	mut out := []string{cap: findings.len}
	for f in findings {
		loc := if f.line > 0 { '${f.line}:${f.col}: ' } else { '' }
		ctx := if f.path != '' { ' [${f.path}]' } else { '' }
		mut line := '${loc}${severity_str(f.severity)} ${f.check}: ${f.message}${ctx}'
		if f.suggestion != '' {
			line += '\n suggestion: ${f.suggestion}'
		}
		out << line
	}
	return out.join('\n')
}

// lint_render_json produces an array of finding records.
pub fn lint_render_json(findings []Finding) string {
	if findings.len == 0 { return '[]' }
	mut out := []string{cap: findings.len + 2}
	out << '['
	for i, f in findings {
		mut fields := []string{}
		fields << '"check": ${json_quote(f.check)}'
		fields << '"severity": ${json_quote(severity_str(f.severity))}'
		fields << '"message": ${json_quote(f.message)}'
		if f.path != '' {
			fields << '"path": ${json_quote(f.path)}'
		}
		if f.line > 0 {
			fields << '"line": ${f.line}'
			fields << '"col": ${f.col}'
		}
		if f.suggestion != '' {
			fields << '"suggestion": ${json_quote(f.suggestion)}'
		}
		comma := if i < findings.len - 1 { ',' } else { '' }
		out << ' { ' + fields.join(', ') + ' }' + comma
	}
	out << ']'
	return out.join('\n')
}

// lint_render_summary produces a one-line summary: counts per severity
// and per check ID.
pub fn lint_render_summary(findings []Finding) string {
	if findings.len == 0 { return 'no findings' }
	mut info_count := 0
	mut warn_count := 0
	mut err_count := 0
	for f in findings {
		match f.severity {
			.info { info_count++ }
			.warn { warn_count++ }
			.error_severity { err_count++ }
		}
	}
	return '${findings.len} finding(s): ${err_count} error, ${warn_count} warn, ${info_count} info'
}

// ── fail-on threshold ────────────────────────────────────────────────────────

// findings_at_or_above_threshold returns true if any finding has
// severity >= threshold. Used by the CLI to decide exit code.
pub fn findings_at_or_above_threshold(findings []Finding, threshold Severity) bool {
	for f in findings {
		if severity_rank(f.severity) >= severity_rank(threshold) {
			return true
		}
	}
	return false
}

fn severity_rank(s Severity) int {
	return match s {
		.info { 0 }
		.warn { 1 }
		.error_severity { 2 }
	}
}

// ── CX-L008 — declared shape flow across [?pipe] stages ──────────────────────
//
// The Layer-B advisory at the lint dial (shape_inference.md §2/§4,
// stream 16 W5): for each adjacent pair of no-hole simple-call [?pipe]
// stages whose heads are [?def]s DECLARED IN THIS FILE, compare stage
// i's declared [returns T] with the receiving parameter's ::T on stage
// i+1 (the no-hole form appends the piped value as the last positional
// argument → last declared non-rest param). Both boundaries must be
// declared to participate; compatibility is conservative (equal text,
// `any`, or int flowing into the float/number family). Warn severity —
// the runtime refusal is `--strict`'s job; this is the adoption dial.

struct L008Sig {
	returns_type string
	last_param   string
}

fn check_l008_pipe_stage_flow(input string, mut findings []Finding) {
	prog := parse_program(input) or { return }
	mut sigs := map[string]L008Sig{}
	l008_collect_defs(prog.body, mut sigs)
	l008_walk(prog.body, sigs, mut findings)
}

fn l008_collect_defs(node ProgramNode, mut sigs map[string]L008Sig) {
	if node is ProgramDirective {
		if node.name == 'def' {
			for sl in node.slots() {
				if sl.label == 'raw-source' {
					v := sl.value
					if v is ProgramLiteral && v.kind == .string_lit {
						if def := parse_def(v.str_val()) {
							mut last := ''
							for j := def.params.len - 1; j >= 0; j-- {
								if !def.params[j].is_rest {
									last = def.params[j].type_expr_source or { '' }
									break
								}
							}
							sigs[def.name] = L008Sig{
								returns_type: def.returns_type_source or { '' }
								last_param:   last
							}
						}
					}
				}
			}
		}
	}
	match node {
		ProgramDirective {
			for s in node.slots() {
				l008_collect_defs(s.value, mut sigs)
			}
		}
		ProgramLiteral {
			// A multi-statement program parses as one block literal —
			// the statements are its items.
			for it in node.items() {
				l008_collect_defs(it, mut sigs)
			}
		}
		Program {
			l008_collect_defs(node.body, mut sigs)
		}
		else {}
	}
}

fn l008_walk(node ProgramNode, sigs map[string]L008Sig, mut findings []Finding) {
	if node is ProgramDirective {
		if node.name == 'pipe' && node.slots().len >= 3 {
			mut prev_ret := ''
			mut prev_name := ''
			for i in 1 .. node.slots().len {
				stage := node.slots()[i].value
				mut cur := L008Sig{}
				mut cur_name := ''
				mut participates := false
				if stage is ProgramCall {
					mut nholes := 0
					for a in stage.args() {
						if a is ProgramCall && a.name == program_hole_name {
							nholes++
						}
					}
					if nholes == 0 {
						if sig := sigs[stage.name] {
							cur = sig
							cur_name = stage.name
							participates = true
						}
					}
				}
				if participates && prev_ret != '' && cur.last_param != '' {
					if !l008_compose(prev_ret, cur.last_param) {
						findings << Finding{
							check:      'CX-L008'
							severity:   .warn
							message:    '[?pipe] stage flow: `${prev_name}` declares [returns ${prev_ret}] but `${cur_name}` receives `::${cur.last_param}`'
							line:       node.pos().line
							col:        node.pos().col
							suggestion: 'align the declared boundary types, or run under --strict for the pre-execution refusal'
						}
					}
				}
				if participates {
					prev_ret = cur.returns_type
					prev_name = cur_name
				} else {
					prev_ret = ''
					prev_name = ''
				}
			}
		}
	}
	match node {
		ProgramDirective {
			for s in node.slots() {
				l008_walk(s.value, sigs, mut findings)
			}
		}
		ProgramLiteral {
			if ne := node.name_expr() {
				l008_walk(ne, sigs, mut findings)
			}
			for it in node.items() {
				l008_walk(it, sigs, mut findings)
			}
			for a in node.attrs() {
				l008_walk(a.value, sigs, mut findings)
			}
		}
		ProgramCall {
			for a in node.args() {
				l008_walk(a, sigs, mut findings)
			}
		}
		ProgramForComp {
			for item in for_comp_children(node) {
				l008_walk(item.node, sigs, mut findings)
			}
		}
		Program {
			l008_walk(node.body, sigs, mut findings)
		}
		else {}
	}
}

fn l008_compose(produced string, consumed string) bool {
	p := produced.trim_space()
	c := consumed.trim_space()
	if p == '' || c == '' || p == 'any' || c == 'any' || p == c {
		return true
	}
	_ = parse_type_expr(p) or { return true }
	_ = parse_type_expr(c) or { return true }
	if p == 'int' && (c == 'float' || c == 'number') {
		return true
	}
	if (p == 'int' || p == 'float' || p == 'decimal' || p == 'bigint') && c == 'number' {
		return true
	}
	return false
}

// ── CX-L009 — `[?match … [of T] …]` exhaustiveness (RULED: EN-1 P2/P3) ───────
//
// A `[?match]` that declares its scrutinee closed (`[of TypeName]`,
// code.md §8.2) can be checked against the declared member set. Two
// findings, the DUAL check of P3:
//
//   - a declared member no arm covers, reported BY NAME;
//   - an arm literal that is NOT a member, reported BY NAME as
//     unreachable — the misspelled-member class. `[case :not-fuond …]`
//     is not a type error in any reading; it simply never matches, and
//     before this check it did so in perfect silence.
//
// Ring 0 (partition §2, the lint core): a pure function of the parsed
// AST and the resolved schema bytes. No evaluator import; no I/O — P17
// hands the bytes in through LintOptions.schemas.
//
// The exhaustiveness claim is only SOUND because of P4: `[of]` validates
// its scrutinee at run time, so no out-of-set value can thread the arms
// this check just proved complete.
fn check_l009_match_exhaustiveness(input string, opts LintOptions, mut findings []Finding) {
	prog := parse_program(input) or { return }
	mut sites := []ProgramDirective{}
	collect_of_matches(prog.body, mut sites)
	if sites.len == 0 {
		return
	}
	// An INLINE schema needs no resolution lane: it is already in the
	// bytes this core was handed, so reading it here is a pure function
	// of the input and stays inside Ring 0. P17's Ring-1 hand-off exists
	// for the references that need I/O — `[?cx schema=PATH]` and cx.lock
	// pins — not for a schema the source carries itself.
	//
	// Without this, every inline-schema program degraded to the
	// info-level "unresolvable" finding on a caller that had not gone
	// through the CLI verb — the exhaustiveness check silently doing
	// nothing for the very form P1 added so single-file programs could
	// declare a closed set with no external artifact.
	mut schemas := opts.schemas.clone()
	for t in scan_program_schema_refs(input).inline {
		schemas << LintSchema{ origin: '[?cx schema-inline]', text: t }
	}
	effective := LintOptions{
		disabled:          opts.disabled
		only:              opts.only
		severity_override: opts.severity_override
		schemas:           schemas
	}
	for d in sites {
		lint_one_of_match(d, effective, mut findings)
	}
}

// collect_of_matches walks the program AST for `[?match]` directives
// carrying an `[of …]` clause.
fn collect_of_matches(n ProgramNode, mut out []ProgramDirective) {
	match n {
		Program {
			collect_of_matches(n.body, mut out)
		}
		ProgramDirective {
			if n.name == 'match' {
				for s in n.slots() {
					if s.kind == .labeled && s.label == 'of' {
						out << n
						break
					}
				}
			}
			for s in n.slots() {
				collect_of_matches(s.value, mut out)
			}
		}
		ProgramCall {
			for a in n.args() {
				collect_of_matches(a, mut out)
			}
		}
		ProgramLiteral {
			for c in n.items() {
				collect_of_matches(c, mut out)
			}
		}
		ProgramPattern {
			for c in n.body {
				collect_of_matches(c, mut out)
			}
		}
		ProgramForComp {
			// The clause nodes ride THE ONE walk (L100), so an [order-by]
			// clause's keys (RULED: ORDK-1) are reached like any clause expr.
			for item in for_comp_children(n) {
				if item.role == .clause_source || item.role == .clause_expr {
					collect_of_matches(item.node, mut out)
				}
			}
		}
		else {}
	}
}

fn lint_one_of_match(d ProgramDirective, opts LintOptions, mut findings []Finding) {
	mut type_name := ''
	for s in d.slots() {
		if s.kind == .labeled && s.label == 'of' {
			if s.value is ProgramLiteral {
				type_name = s.value.str_val()
			}
		}
	}
	if type_name == '' {
		return
	}
	// P17 — degrade LOUDLY when the type cannot be resolved. Silence
	// here would read as "checked and clean", which is the one thing an
	// unresolved schema must never look like.
	schema_text := lint_find_schema_for_type(type_name, opts.schemas) or {
		findings << Finding{
			check:      'CX-L009'
			severity:   .info
			message:    "[?match] [of ${type_name}]: schema type `${type_name}` is unresolvable here — exhaustiveness not checked"
			path:       '/'
			line:       d.pos().line
			col:        d.pos().col
			suggestion: 'make the schema reachable (a [?cx schema=…] path that resolves, an inline [?cx schema-inline …], or a cx.lock [schemas] pin whose content is available)'
		}
		return
	}
	members, member_kind, enumerable := schema_type_enum_members(schema_text, type_name) or {
		return
	}
	// P2 — walk the arms and classify coverage.
	mut covered := map[string]bool{}
	mut has_catch_all := false
	mut alien := []string{}
	mut i := 0
	for i < d.slots().len {
		s := d.slots()[i]
		if s.kind != .labeled {
			i++
			continue
		}
		match s.label {
			'else' {
				// P2 — `[else]` is a catch-all and satisfies coverage.
				has_catch_all = true
				i++
			}
			'when' {
				// P2 — a `[when …]` predicate arm NEVER contributes to
				// coverage: a predicate can fail, and coverage is
				// structural.
				i++
			}
			'case' {
				pat := s.value
				// A `[where …]` guard on this arm disqualifies it from
				// coverage for the same reason (P2).
				guarded := i + 1 < d.slots().len && d.slots()[i + 1].kind == .labeled
					&& d.slots()[i + 1].label == 'where'
				if !guarded {
					if lint_pattern_is_catch_all(pat) {
						has_catch_all = true
					} else if lit := lint_pattern_member_text(pat) {
						covered[lit] = true
						if enumerable && lit !in members {
							alien << lit
						}
					}
				}
				i++
			}
			else {
				i++
			}
		}
	}
	if !enumerable {
		// P2 — a non-enumerable type gets coverage only via a catch-all,
		// and the finding SAYS so rather than reporting phantom members.
		if !has_catch_all {
			findings << Finding{
				check:      'CX-L009'
				severity:   .warn
				message:    '[?match] [of ${type_name}]: `${type_name}` is not a finitely enumerable type, so its coverage cannot be proved structurally'
				path:       '/'
				line:       d.pos().line
				col:        d.pos().col
				suggestion: 'add an [else …] arm to make the fall-through explicit'
			}
		}
		return
	}
	// P3, half one — arm literals outside the declared set. Reported
	// even when a catch-all is present: an unreachable arm is a defect
	// regardless of whether the match is otherwise total.
	for a in alien {
		findings << Finding{
			check:      'CX-L009'
			severity:   .warn
			message:    'arm ${schema_member_spelling(a, member_kind)} is not a member of ${type_name} — unreachable'
			path:       '/'
			line:       d.pos().line
			col:        d.pos().col
			suggestion: 'correct the member spelling, or drop the arm'
		}
	}
	if has_catch_all {
		return
	}
	// P3, half two — declared members no arm covers, BY NAME.
	mut missing := []string{}
	for m in members {
		if m !in covered {
			missing << schema_member_spelling(m, member_kind)
		}
	}
	if missing.len > 0 {
		findings << Finding{
			check:      'CX-L009'
			severity:   .warn
			message:    '[?match] over [of ${type_name}] misses ${missing.join(", ")}'
			path:       '/'
			line:       d.pos().line
			col:        d.pos().col
			suggestion: 'add the missing [case …] arm(s), or an explicit [else …]'
		}
	}
}

// lint_find_schema_for_type returns the text of the first supplied
// schema declaring `type_name`. Load-time resolution (schema_scope.v)
// already refuses ambiguity, so the first hit is the resolved one.
fn lint_find_schema_for_type(type_name string, schemas []LintSchema) ?string {
	for s in schemas {
		sm := parse_schema(s.text) or { continue }
		if type_name in sm.types {
			return s.text
		}
	}
	return none
}

// lint_pattern_is_catch_all reports whether an UNGUARDED arm pattern
// covers everything: the wildcard `_` or a bind-only `$x` (P2).
fn lint_pattern_is_catch_all(p ProgramNode) bool {
	if p is ProgramCall {
		return p.name == '_' && p.args().len == 0
	}
	if p is ProgramBinding {
		return p.path().len == 0
	}
	return false
}

// lint_pattern_member_text projects a scalar-literal arm pattern to the
// NORMALIZED member text the schema stores (an atom's `:` sigil and a
// string's quotes both stripped) so the two compare directly.
fn lint_pattern_member_text(p ProgramNode) ?string {
	if p !is ProgramLiteral {
		return none
	}
	l := p as ProgramLiteral
	return match l.kind {
		.atom_lit, .string_lit { l.str_val() }
		.int_lit { l.int_val().str() }
		.bool_lit { if l.bool_val() { 'true' } else { 'false' } }
		.bigint_lit, .decimal_lit, .date_lit, .datetime_lit, .time_lit { l.str_val() }
		else { none }
	}
}

// ── Schema-reference scan for the lint lane (P17's Ring-0 half) ──────────────

// ProgramSchemaRefs carries the schema references a program module
// declares: external PATHS (to be read by the caller) and INLINE schema
// texts (already complete).
//
// RULED: EN-1 P17. This is a pure parse — no file access, no resolution.
// The CLI / loader lane reads the paths and hands the resulting bytes
// back through LintOptions.schemas, which keeps the Ring-0 lint core
// free of I/O while still letting it check exhaustiveness.
pub struct ProgramSchemaRefs {
pub:
	paths  []string
	inline []string
}

// scan_program_schema_refs extracts a program module's `[?cx schema=…]`
// paths and `[?cx schema-inline …]` bodies from its source.
pub fn scan_program_schema_refs(src string) ProgramSchemaRefs {
	mut paths := []string{}
	mut inline := []string{}
	prog := parse_program(src) or { return ProgramSchemaRefs{} }
	mut forms := [prog.body]
	if prog.body is ProgramLiteral {
		if prog.body.kind == .block {
			forms = prog.body.items().clone()
		}
	}
	for f in forms {
		if f !is ProgramLiteral {
			continue
		}
		lit := f as ProgramLiteral
		if lit.kind != .node_lit {
			continue
		}
		nd := lit.node() or { continue }
		if !nd.is_cx_directive_node() {
			continue
		}
		d := nd.cx_directive_node()
		if d.attrs.len == 0 {
			continue
		}
		match d.attrs[0].name {
			'schema' {
				p := scalar_value_str(d.attrs[0].value).trim_space()
				if p != '' {
					paths << p
				}
			}
			'schema-inline' {
				doc := Document{
					prolog:   []Node{}
					doctype:  ?DoctypeDecl(none)
					elements: d.items.clone()
				}
				t := emit_cx(doc)
				if t.trim_space() != '' {
					inline << t
				}
			}
			else {}
		}
	}
	return ProgramSchemaRefs{ paths: paths, inline: inline }
}
