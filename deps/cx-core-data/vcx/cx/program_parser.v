@[has_globals]
module cx

import strconv

// ── program parser ───────────────────────────────────────────────────────────────
//
// Consumes the token stream from `tokenize()` (vcx/code/lexer.v) and
// produces a Program populated with the AST nodes declared in
// vcx/code/ast.v. Hand-written recursive descent; no lookahead beyond
// one token (peek_kind / peek_kind_at). Position-rewindable via the
// `cursor` save/restore pattern where the grammar genuinely needs it
// (only inside parse_bracket — element vs array vs pattern disambig).
//
// Spec refs:
//   - cx-core-code:spec/03-approved/core/code.md §§4–8 (grammar + directives reference)
//   - spec/03-approved/formal/grammar.ebnf [120]–[129] (productions)
// spec/03-approved/core/ast.md §"program AST" (node shapes)
//
// Every parse error returns ParseError with code = cx-err:CXER0100
// (PARSE_ERROR) per cx-core-code:spec/03-approved/core/code.md §4.1 and a Position pointing at the
// offending token.

// ParseError is the structured error a parser produces. `code` is
// always 'cx-err:CXER0100' (PARSE_ERROR); `message` is human-readable;
// `pos` locates the offending token.
pub struct ParseError {
	Error
pub:
	code    string = 'cx-err:CXER0100'
	message string
	pos     Position
	// `unknown_directive` marks the one parse failure that is a SEMANTIC
	// rejection of an unregistered / retired `[?name]` directive (vs a syntactic
	// failure on data/prose that merely fails to parse as a program). The eval
	// boundary's data-fallback (#11) consults this: an unknown directive is
	// program intent and MUST stay fail-loud, never silently re-read as data.
	unknown_directive bool
	// `program_committed` marks a syntax error the parser hit AFTER it had
	// unambiguously committed to a program construct — e.g. an infix comparison
	// inside a recognized `[where …]` clause (#18). Like `unknown_directive`,
	// this is program intent, so the eval boundary's data-fallback MUST NOT
	// silently re-read the source as data; the helpful diagnostic (pointing at
	// the prefix form) must surface instead of a data echo.
	program_committed bool
}

pub fn (e ParseError) msg() string {
	return '${e.code}: ${e.message} at line ${e.pos.line}:${e.pos.col}'
}

// ProgramParser is the cursor over the token stream.
struct ProgramParser {
mut:
	tokens []ProgramToken
	pos    int
	// source is the verbatim program text, retained so special-form
	// parsers that delegate to a sibling parser (e.g. [?lib] / [?const],
	// which re-parse via parse_lib / parse_const) can recover the
	// exact directive source span by byte offset. Empty when the parser
	// was constructed without source (legacy token-only callers).
	source string
	// predicate_depth tracks the nesting depth of CXPath predicate
	// bodies. When > 0, bare `@name` and bare `*` in expression
	// position desugar to `$_@name` and `$_/*` respectively per
	// (general-predicate context-item sugar).
	predicate_depth int
	// no_descendant_in_binding_path suppresses the `//` step
	// extension on $binding paths. Used by parse_modify_body so
	// `[?modify $doc //user ...]` parses as
	//   ProgramBinding($doc) + PathExpr(//user)
	// rather than greedily consuming the `//user` into the
	// $doc binding-path. Set/cleared by callers around the doc-
	// expression parse only.
	no_descendant_in_binding_path bool
	// in_modify_focus is set while parse_modify_body parses the FOCUS
	// PathExpr. When set, a trailing `[NAME …]` whose head is a known
	// modify-action name is NOT consumed as a CXPath predicate — it is
	// the start of an action clause (`//user [set-attr …]`).
	// Without this, the predicate loop greedily eats the action clause
	// (whitespace is insignificant to the tokenizer), leaving zero
	// actions. Set/cleared by parse_modify_body around the focus parse.
	in_modify_focus bool
	// step_fence — the source offset at which a postfix result step may no
	// longer attach, or -1 for none (RULED: PROSE-1). Set while an inline
	// element of a PROSE body is read at the extent the data reading gave it:
	// the `.` of `[code tls=true].` is the sentence's full stop, prose the
	// data reading carries in the next run, never a field step on the element.
	step_fence int = -1
	// computed_step_fence — GAPS-2 (cx-private#1819 §17): while the bracketed
	// key form of a computed member step `$m.[EXPR]` is read, the source
	// offset just past its closing bracket; a postfix step run at or past it
	// belongs to the OUTER path (`$m.[$k].b`), never to the form's result.
	// -1 for none.
	computed_step_fence int = -1
	// expr_depth tracks the live recursive-descent nesting depth of
	// parse_expr (the universal expression choke point). A pathologically
	// deep nest (e.g. ~2000 chained `[?let]`) otherwise overflows the host
	// C stack and SEGFAULTs the process; the guard below converts that into
	// a graceful parse error well before any real-world program is affected.
	expr_depth int
	// pre_defs — set by parse_program_eval only (cx-core-code#142 lever 2):
	// each top-level `[?def]` is also parsed here, once, into its DefNode and
	// its body's AST, from the tokens this parse already holds, and the pair
	// rides on the directive (ProgramDirective.pre) for the evaluator, which
	// otherwise re-reads the def's raw text with parse_def and re-tokenizes
	// its body with parse_program_at. Off for every other caller (fmt, the
	// LSP, the tools), which never evaluate a def and would pay for nothing.
	pre_defs bool
	// yield_group_key — cx-core-code#261 (cx pivots): while the yield of a
	// [?for] that has a [group-by] is read, its key expression (one item);
	// empty otherwise. A bare `$key` entry in a record literal there names
	// its column(s) by the key's canonical text (group_key_columns).
	yield_group_key []ProgramNode
}

// max_program_parse_depth caps recursive-descent expression nesting. Chosen
// far above any hand-written CX (the deepest conformance fixture nests well
// under 100; the spec floor is ≥64, validate.md / §13.7) yet comfortably
// below the host-stack overflow point (the unoptimised dev/test build
// overflows around ~600 live parse_expr frames — each level also drags
// parse_atom / parse_directive / clause frames). 256 keeps a ~2× margin under
// that ceiling and gives the SAME limit on every build, so a program that
// parses on the optimised binary also parses under the test build. Exceeding
// it raises a parse error (surfaced as cx-err:CXER0100 PARSE_ERROR, like the
// data parser's element-nesting bound, parser.v `max_recursion_depth`)
// instead of segfaulting — core-bug #2 of the stdlib audit
// remediation. Mirrors the §13.7 element-nesting `max_depth` defense for code.
const max_program_parse_depth = 256

// parse is the public entry point. Tokenises source, then parses one
// or more top-level CX code expressions. A program with multiple top-level
// expressions wraps them in an implicit sequence_lit literal per
// cx-core-code:spec/03-approved/core/code.md §1 (a program is a sequence of expressions evaluated in
// order; the final expression's value is the program's value, with
// earlier ones evaluated for effect e.g. `[?def]` bindings).
pub fn parse_program(source string) !Program {
	return parse_program_at(source, Position{ offset: 0, line: 1, col: 1 })
}

// position_advanced_by answers the position reached by reading `text` from
// `base`. Columns count BYTES, the same unit `Lexer.advance` counts, so the
// two never disagree about where a form is.
pub fn position_advanced_by(base Position, text string) Position {
	mut line := base.line
	mut col := base.col
	for i in 0 .. text.len {
		if text[i] == `\n` {
			line++
			col = 1
		} else {
			col++
		}
	}
	return Position{ offset: base.offset + text.len, line: line, col: col, file: base.file }
}

// rebased_position maps a position in a FRAGMENT to the position of the same
// byte in the larger text whose `base` the fragment starts at. Only the
// fragment's FIRST line shifts by a column; every later line starts at column
// 1 in both texts. `offset` stays fragment-relative — it indexes the fragment,
// which is what the module-directive raw-span capture reads.
fn rebased_position(p Position, base Position) Position {
	// A FOREIGN base marks the fragment as belonging to another text; the
	// line/col are kept exactly as parsed (they are real positions in that
	// text, and the lexical fallbacks that tell two forms apart read them).
	if base.foreign {
		return Position{ offset: p.offset, line: p.line, col: p.col, foreign: true }
	}
	if p.line <= 1 {
		return Position{ offset: p.offset, line: base.line, col: base.col + p.col - 1, file: base.file }
	}
	return Position{ offset: p.offset, line: base.line + p.line - 1, col: p.col, file: base.file }
}

// parse_program_foreign parses a fragment whose positions are NOT positions in
// the program being evaluated — a `[?lib]` module's def body (RULED: 1545-a,
// #1545). The ruling's call-site rule is this function: "an err a stdlib verb
// builds carries the CALL SITE's position, never a position inside the bundled
// stdlib, which a writer cannot open". A bundled def body parsed as though it
// were the caller's text gives its forms positions like `1:15`, which the
// evaluator then reports as the caller's — `tools-006` pinned exactly that.
// Marked foreign, the evaluator's position slot keeps the frame that CALLED the
// verb, which is the answer the ruling names, while every other reader of a
// position (the formatter, the shape checks, `state_key`'s lexical fallback)
// sees the same line/col it saw before.
pub fn parse_program_foreign(source string) !Program {
	return parse_program_at(source, Position{ offset: 0, line: 1, col: 1, foreign: true })
}

// parse_program_at parses a source that is a SUBSTRING of a larger program,
// whose first byte sits at `base` there, so every node's line/col names a
// position in the program the writer wrote (RULED: 1545-a, #1545).
//
// The caller that needs it is a program-level `[?def]` body: `[?def]` captures
// its raw source span and re-parses the body at eval time (`eval_def`), so
// before this the body's forms were positioned from the BODY's own first byte
// — `[?def g ($n) [/ $n 0]]` answered `at='1:1'`, a position that exists in the
// program, names a different form, and looks right. `parse_program` is this
// with the identity base, so the ordinary path is byte-for-byte unchanged.
pub fn parse_program_at(source string, base Position) !Program {
	return parse_program_opts(source, base, false, false)
}

// parse_program_eval is parse_program for a program about to be EVALUATED
// (cx-core-code#142 lever 2): the same parse, and in addition each top-level
// `[?def]` carries its DefNode and its body's AST on ProgramDirective.pre,
// read once from this parse's own tokens, so the evaluator neither re-reads
// the def's text (parse_def) nor re-tokenizes its body (parse_program_at).
// The rest of the tree is the tree parse_program answers.
pub fn parse_program_eval(source string) !Program {
	return parse_program_opts(source, Position{ offset: 0, line: 1, col: 1 }, true, false)
}

// parse_program_run is parse_program for a program a run evaluates
// (cx-core-code#142 lever 7): the same tree, read from a token stream whose
// top-level `[?def]`s keep only their `[?def` and `]` (tokenize_opts) — the
// reader takes a def's text from its source span and the evaluator parses
// it again, so the body's tokens are not held through the read.
pub fn parse_program_run(source string) !Program {
	return parse_program_opts(source, Position{ offset: 0, line: 1, col: 1 }, false, true)
}

fn parse_program_opts(source string, base Position, pre_defs bool, collapse_defs bool) !Program {
	// #1320 — the comment inventory comes back with the tokens and rides on
	// the returned Program. Nothing downstream of `prog.body` can see it.
	// A LEXICAL refusal is positioned like a token: in the larger program
	// when the fragment sits inside one (cx-private#1777 — a module or
	// program `[?def]` body that does not tokenize named a line counted from
	// the body, not the file).
	mut tokens, source_comments := tokenize_opts(source, collapse_defs) or {
		if err is LexError && !base.foreign && (base.line != 1 || base.col != 1 || base.file != 0) {
			return LexError{
				code:    err.code
				message: err.message
				pos:     rebased_position(err.pos, base)
			}
		}
		return err
	}
	if base.foreign || base.line != 1 || base.col != 1 || base.file != 0 {
		for i in 0 .. tokens.len {
			tokens[i] = ProgramToken{
				...tokens[i]
				pos: rebased_position(tokens[i].pos, base)
			}
		}
	}
	// #1058 T1.3 — AN UNMATCHED `]` IS REPORTED WHERE IT IS.
	//
	// The recursive-descent parse cannot see a stray closer as a stray closer:
	// it ends the construct it is in, re-anchors, and then fails somewhere
	// else, accusing correct code. The report's own case: a stray `]` on line
	// 7 answered "[?for] requires a [yield …] clause at line 5:3" with the
	// `[yield]` present and correct on line 9. For a bracket-uniform language
	// this is the most-hit diagnostic, and it pointed AWAY from the fault.
	//
	// Bracket balance is a property of the TOKEN STREAM, so it is decidable
	// before any parse: the first closer at depth zero is the fault, with no
	// ambiguity and no heuristic. Raw text `[#…#]`, declarations `[!…]` and
	// entity references arrive as single `data_span` tokens, so nothing inside
	// them is counted.
	if e := unmatched_closer_error(tokens) {
		return e
	}
	return program_of_tokens(tokens, source, source_comments, pre_defs)
}

// program_of_tokens parses a token stream that ends in its `.eof` token into
// a Program — parse_program_opts' tail, shared with the pre-parse of a
// `[?def]` body (pre_parse_def), which hands it a slice of the program's own
// tokens instead of tokenizing the body's text again.
fn program_of_tokens(tokens []ProgramToken, source string, comments []ProgramComment, pre_defs bool) !Program {
	mut p := ProgramParser{
		tokens:   tokens
		source:   source
		pre_defs: pre_defs
	}
	if p.peek_kind() == .eof {
		return ParseError{
			message: 'empty source — CX program requires at least one expression'
			pos:     p.peek().pos
		}
	}
	start := p.peek().pos
	mut exprs := []ProgramNode{}
	for p.peek_kind() != .eof {
		exprs << p.parse_expr()!
	}
	body := if exprs.len == 1 {
		exprs[0]
	} else {
		// Multi-expression top-level: a `block` literal. Evaluator runs
		// each expression in order, sharing the env (so [?def] registers
		// closures visible to subsequent expressions), and returns the
		// LAST value. Distinguished from `sequence_lit` so nested
		// sequences in expression position keep `(a, b, c)` semantics.
		program_literal(ProgramLiteralFields{
			kind:  .block
			items: exprs
			pos:   start
		})
	}
	return Program{
		body:     body
		pos:      start
		comments: comments
	}
}

// ── Cursor helpers ──────────────────────────────────────────────────────────

fn (p ProgramParser) peek() ProgramToken {
	return p.tokens[p.pos]
}

fn (p ProgramParser) peek_kind() ProgramTokenKind {
	return p.tokens[p.pos].kind
}

fn (p ProgramParser) peek_kind_at(offset int) ProgramTokenKind {
	idx := p.pos + offset
	if idx >= p.tokens.len {
		return .eof
	}
	return p.tokens[idx].kind
}

fn (mut p ProgramParser) advance() ProgramToken {
	t := p.tokens[p.pos]
	if p.pos < p.tokens.len - 1 {
		p.pos++
	}
	return t
}

fn (mut p ProgramParser) expect(kind ProgramTokenKind, what string) !ProgramToken {
	if p.peek_kind() != kind {
		// #1058 T1.4 — A MISSING `]` NAMES WHERE THE CONSTRUCT OPENED.
		//
		// At end of input the old message was "expected ']' (closing [?let]),
		// got  at line 10:1" — line 10:1 being EOF, which is never where the
		// author needs to look. The parser already knew WHICH construct was
		// unclosed; what it did not say was WHERE it opened, and for a
		// bracket-uniform language that is the whole diagnostic. Rust, Go and
		// Python all name the opening position for an unbalanced delimiter.
		//
		// The opener is recovered from the token stream, not threaded through
		// 52 `expect(.rbrack …)` call sites: at EOF the innermost still-open
		// bracket IS the construct that never closed, so one scan answers it
		// exactly, and a scan cannot go stale the way a hand-maintained stack
		// can.
		if kind == .rbrack && p.peek_kind() == .eof {
			if op := innermost_unclosed_opener(p.tokens) {
				// `pos` IS the opener, so the renderer's own "at line L:C"
				// suffix names the position — the message must not repeat it.
				opener := match op.kind {
					.directive_name { '`[?${op.text}`' }
					.ldirective { '`[?`' }
					else { '`[`' }
				}
				return ParseError{
					message: 'unexpected end of input: expected ${what} — this ${opener} was never closed, opened'
					pos:     op.pos
				}
			}
		}
		return ParseError{
			message: "expected ${what}, got ${p.peek().text}"
			pos:     p.peek().pos
		}
	}
	return p.advance()
}

// ── bracket balance (#1058 T1.3 / T1.4) ─────────────────────────────────────
//
// Both diagnostics read the same property of the token stream: `[`, `[?` and
// a folded `[?<name>` open, `]` closes, and every other token — including a
// whole `data_span` — is opaque. The three opener kinds are the same set the
// program lexer's own bracket context (program_lexer.v) and the directive
// body scanner already use: the program lexer folds `[?let` into ONE
// `directive_name` token, so leaving it out silently undercounts every
// directive by one. Kept as two small readers over `tokens` rather than as
// parser state, so neither can disagree with what the parser consumed.

// unmatched_closer_error answers the ParseError for the first `]` that appears
// at depth zero, or none when every closer has an opener.
fn unmatched_closer_error(tokens []ProgramToken) ?ParseError {
	mut depth := 0
	for t in tokens {
		match t.kind {
			.lbrack, .ldirective, .directive_name { depth++ }
			.rbrack {
				if depth == 0 {
					return ParseError{
						code:    'cx-err:CXER0100'
						message: "unmatched `]` — no open `[` for this closer (a stray `]`, or one `]` too many on a construct that already closed)"
						pos:     t.pos
					}
				}
				depth--
			}
			else {}
		}
	}
	return none
}

// innermost_unclosed_opener answers the LAST opener still unclosed at the end
// of the token stream — the construct the author has to close. `text` is the
// opener's own spelling (`[?let`, `[`) when the lexer carries one.
// UnclosedOpener is one still-open bracket in a token stream with the label a
// diagnostic prints for it — `[?if`, `[probe`, `[` — read from the opener
// token and the head token that follows it (#1194).
struct UnclosedOpener {
	tok   ProgramToken
	label string
}

// unclosed_opener_chain is innermost_unclosed_opener's whole stack, outermost
// first, each entry labelled the way an author reads the construct (#1194).
fn unclosed_opener_chain(tokens []ProgramToken) []UnclosedOpener {
	mut open := []UnclosedOpener{}
	for i, t in tokens {
		match t.kind {
			.directive_name {
				open << UnclosedOpener{ tok: t, label: '`[?${t.text}`' }
			}
			.ldirective {
				open << UnclosedOpener{ tok: t, label: '`[?`' }
			}
			.lbrack {
				mut label := '`[`'
				if i + 1 < tokens.len && tokens[i + 1].kind == .ident {
					label = '`[${tokens[i + 1].text}`'
				} else if i + 1 < tokens.len && tokens[i + 1].kind == .dollar && i + 2 < tokens.len && tokens[i + 2].kind == .ident {
					label = '`[\$${tokens[i + 2].text}`'
				}
				open << UnclosedOpener{ tok: t, label: label }
			}
			.rbrack {
				if open.len > 0 {
					open.delete_last()
				}
			}
			else {}
		}
	}
	return open
}

fn innermost_unclosed_opener(tokens []ProgramToken) ?ProgramToken {
	mut open := []ProgramToken{}
	for t in tokens {
		match t.kind {
			.lbrack, .ldirective, .directive_name { open << t }
			.rbrack {
				if open.len > 0 {
					open.delete_last()
				}
			}
			else {}
		}
	}
	if open.len == 0 {
		return none
	}
	return open.last()
}

fn (p ProgramParser) save() int {
	return p.pos
}

fn (mut p ProgramParser) restore(saved int) {
	p.pos = saved
}

// ── Expression entry ────────────────────────────────────────────────────────
//
// infix pipe surface `stage0 | stage1 | …` is REMOVED. Pipes are
// now written exclusively as the prefix directive `[?pipe SRC STAGE …]`
// with bare stages (§8.9): the threaded value fills a single `_` hole
// (hole-form) or is appended as the final positional arg (no-hole form).
// There is no infix `|` and no `[through]` wrapper (both retired — §8.9
// tombstones). All conformance fixtures + stdlib have been migrated.

fn (mut p ProgramParser) parse_expr() !ProgramNode {
	p.expr_depth++
	defer { p.expr_depth-- }
	if p.expr_depth > max_program_parse_depth {
		return ParseError{
			message: 'expression nesting exceeds limit (${max_program_parse_depth}) — refactor or bind sub-expressions to flatten the tree'
			pos:     p.peek().pos
		}
	}
	return p.parse_atom()!
}

// ── Atom: a single non-pipe expression ──────────────────────────────────────

// parse_atom is the expression dispatch every nesting level passes through,
// so its stack frame is paid once per level: the recursive shapes (a
// directive, a bracket, a paren sequence, a map literal) are dispatched here
// and every other arm lives in parse_atom_leaf, outlined. Under an
// unoptimized C build (the -O0 test builds) the C compiler gives a function
// one slot per local of EVERY arm, and the single-function form was a 26 KB
// frame (parse_expr + parse_atom + parse_directive + parse_let_body = 34 KB
// per [?let] level), so 256 levels — max_program_parse_depth — overflowed an
// 8 MB main-thread stack before the depth cap could answer
// (cx-core-code#107: code_units_umbrella_test's
// test_deep_nesting_does_not_segfault died on SIGSEGV, "Thread stack size
// exceeded due to excessive recursion"). The cap is the language's promise;
// the frame must be small enough for the cap to be reached.
fn (mut p ProgramParser) parse_atom() !ProgramNode {
	match p.peek_kind() {
		.directive_name {
			// Directive-result postfix steps (RULED PS-1, #886): a glued
			// [135a] step run after the directive's closing `]` applies to
			// the directive RESULT — `[?let …]/name`, `[?if …]@attr` — for
			// EVERY directive shape (special forms, the [?for] family,
			// [?element], [?cx], [?str], module directives): this arm is the
			// one expression-position dispatch, so they inherit it uniformly.
			return p.attach_postfix_result_steps(p.parse_directive()!)!
		}
		.lbrack {
			return p.parse_bracket(.expression)!
		}
		.lparen {
			// Sequence-literal postfix steps (RULED PS-1): `(1, 2)/x` — a
			// paren form always parses to a sequence_lit (a one-item paren
			// included), so the collection-literal rule covers it whole.
			return p.attach_postfix_result_steps(ProgramNode(p.parse_paren_or_sequence()!))!
		}
		.lbrace {
			// Map-literal postfix steps (RULED PS-1): `{a: 1}.a`.
			return p.attach_postfix_result_steps(ProgramNode(p.parse_map_literal()!))!
		}
		else {
			return p.parse_atom_leaf()!
		}
	}
}

// parse_atom_leaf parses every atom shape parse_atom does not dispatch
// itself (bindings, literals, steps, axes). @[noinline] keeps its frame out
// of parse_atom's under an optimizing build too.
@[noinline]
fn (mut p ProgramParser) parse_atom_leaf() !ProgramNode {
	k := p.peek_kind()
	match k {
		.dollar {
			binding := p.parse_binding_with_path()!
			// Paren-call on a binding `$f(x)` is RETIRED — there is no
			// paren-call anywhere in the language (code.md §6.3); the
			// call surface is head-dispatch `[$f x]`. The byte-adjacency
			// test keeps `[= $xs (1,2,3)]` (space-separated sequence
			// operand) parsing as before.
			if p.peek_kind() == .lparen && binding.path().len == 0
			   && p.cur_adjacent_to_prev() {
				return ParseError{
					message: 'paren-call `\$${binding.name}(…)` is retired — there is no paren-call anywhere in the language; write the head-dispatch form `[\$${binding.name} …]` (code.md §6.3)'
					pos:     p.peek().pos
				}
			}
			// BindingPostfix: `$binding[SliceAxes]`. Positional
			// disambiguation per the disambiguation table — the
			// preceding token decides. Here the preceding token is the
			// binding-with-path; if a `[` follows AND its body has slice
			// shape (leading `:`, top-level `:` between exprs, leading
			// `*`, or top-level `,`), promote to `ProgramSliceAccess`.
			// Otherwise leave the `[` alone — it isn't currently a valid
			// postfix and the outer parser will error / position-recover
			// per usual.
			if p.peek_kind() == .lbrack && p.lbrack_adjacent_to_prev()
			   && bracket_body_references_pred_ctx(p) {
				// R-A6(iv) (2026-08-25): a byte-adjacent bracket whose body
				// references the predicate context (`$_` / `$_position`) is
				// a PREDICATE directly on the binding — `$s[= $_@x 2]`
				// binds `$_` per member and keeps the survivors. Parsed
				// with the fused-bracket predicate grammar; carried as a
				// single-axis SliceAccess whose start expression the
				// evaluator statically discriminates back to predicate
				// semantics.
				pred_start := p.peek().pos
				pred := p.parse_path_predicate()!
				body := pred.body or {
					return ParseError{
						message: 'predicate on a binding requires an expression body'
						pos:     pred_start
					}
				}
				return ProgramSliceAccess{
					binding: binding
					axes:    [SliceAxis{ kind: .single, start: body, pos: pred_start }]
					pos:     pred_start
				}
			}
			if p.peek_kind() == .lbrack && p.lbrack_adjacent_to_prev()
			   && is_slice_postfix_after_binding(p) {
				return p.parse_slice_postfix(binding)!
			}
			return binding
		}
		.string_lit {
			t := p.advance()
			return program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: t.text
				pos:     t.pos
			})
		}
		.bare_value {
			// #935: a glued-residue body run (`0.0.0.0`, a vA.B.C version
			// string, `1-2`) —
			// read as the data reading reads the same bytes: one auto-typed
			// value, the STRING when nothing auto-types.
			return bare_run_literal(p.advance())
		}
		.number_lit {
			t := p.advance()
			// Postfix ascription in expression position (#776; stream 11
			// §3/§10 — RULED): a BYTE-ADJACENT `::TYPE` after a number
			// literal coerces from the ORIGINAL token text (the L50 rule —
			// the annotation overrides §9 auto-typing), sharing the data
			// reading's coercion so the #466 hex-under-exact refusal and
			// the decimal scale normalization agree across both readings.
			// Commit to the ascription reading ONLY when the full shape is
			// present (adjacent `::` + adjacent KNOWN type name) — `::` is
			// also slice syntax (`$xs[5::2]`), which must keep parsing as
			// before when this is not an ascription.
			if p.peek_kind() == .double_colon
				&& p.peek().pos.offset == t.pos.offset + t.text.len {
				tt := p.peek_at(1)
				if tt.kind == .ident && tt.pos.offset == p.peek().pos.offset + 2
					&& is_valid_type_tag(tt.text) {
					p.advance() // '::'
					p.advance() // the type name
					// #933: the CHECKED shared core (coerce_scalar_strict),
					// not the base10-verbatim helper — that helper refused hex
					// for EVERY kind (wrong for ::bytes, whose shipped carrier
					// IS 0x-hex, #457) and fell through to UNCHECKED coercion
					// for the rest (`5::bool` invented false at rc=0, the
					// MSS-3 item 1 class in expression position). The strict
					// core keeps the #466 hex-under-decimal/bigint refusal and
					// checks every arm, identically to the data reading.
					sn := coerce_scalar_strict(tt.text, t.text) or {
						return ParseError{
							message: err.msg()
							pos:     t.pos
						}
					}
					return program_literal(ProgramLiteralFields{
						kind: .node_lit
						// the spelling the node_lit seam re-emits (FMT-3, FIX-1)
						str_val: '${t.text}::${tt.text}'
						pos:  t.pos
						x: program_literal_x(ProgramLiteralX{node: mk_scalar_node(sn)})
					})
				}
			}
			return parse_number_literal(t)!
		}
		.bool_lit {
			t := p.advance()
			if tag := p.postfix_ascription_ahead(t) {
				return ascribed_scalar_literal(tag, t.text, t.pos)!
			}
			return program_literal(ProgramLiteralFields{
				kind:     .bool_lit
				bool_val: t.text == 'true'
				pos:      t.pos
			})
		}
		.duration_lit {
			t := p.advance()
			if tag := p.postfix_ascription_ahead(t) {
				return ascribed_scalar_literal(tag, t.text, t.pos)!
			}
			return program_literal(ProgramLiteralFields{
				kind:    .duration_lit
				dur_val: t.text
				pos:     t.pos
			})
		}
		.period_lit {
			t := p.advance()
			if tag := p.postfix_ascription_ahead(t) {
				return ascribed_scalar_literal(tag, t.text, t.pos)!
			}
			return program_literal(ProgramLiteralFields{
				kind:    .period_lit
				dur_val: t.text
				pos:     t.pos
			})
		}
		.date_lit {
			t := p.advance()
			if tag := p.postfix_ascription_ahead(t) {
				return ascribed_scalar_literal(tag, t.text, t.pos)!
			}
			// @CHOICE-3: the lexer recognizes the SHAPE (temporal_len) and emits
			// the whole extent as one token; a calendar-invalid date is NOT a
			// date — it reclassifies to a string here (mirrors data is_date's
			// calendar_ok gate; keeps the run one token rather than fragmenting).
			kind := if calendar_ok(t.text) { ProgramLiteralKind.date_lit } else { ProgramLiteralKind.string_lit }
			return program_literal(ProgramLiteralFields{
				kind:    kind
				str_val: t.text
				pos:     t.pos
			})
		}
		.datetime_lit {
			t := p.advance()
			if tag := p.postfix_ascription_ahead(t) {
				return ascribed_scalar_literal(tag, t.text, t.pos)!
			}
			kind := if calendar_ok(t.text) {
				ProgramLiteralKind.datetime_lit
			} else {
				ProgramLiteralKind.string_lit
			}
			return program_literal(ProgramLiteralFields{
				kind:    kind
				str_val: t.text
				pos:     t.pos
			})
		}
		.time_lit {
			// cx-private#1876 [L24a]: a shape-valid time whose clock fields are
			// out of range (`25:00:00`) reclassifies to a string, as a
			// calendar-invalid date does (data is_time's clock_ok gate).
			t := p.advance()
			if tag := p.postfix_ascription_ahead(t) {
				return ascribed_scalar_literal(tag, t.text, t.pos)!
			}
			kind := if clock_ok(t.text) { ProgramLiteralKind.time_lit } else { ProgramLiteralKind.string_lit }
			return program_literal(ProgramLiteralFields{
				kind:    kind
				str_val: t.text
				pos:     t.pos
			})
		}
		.colon {
			// Atom literal: `:NAME` in expression position
			// parses as ProgramLiteral{ kind: .atom_lit, str_val: NAME }.
			// Labeled-slot prefixes consume `:label value` pairs BEFORE
			// recursing into parse_atom (parse_directive_slot at line
			// ~750; parse_cx_element_from_inside at line ~498), so the
			// colon reaches this arm only when no contextual rule
			// claimed it — i.e. as a bare expression position or as a
			// slot value following a label. Reserved names `:true` /
			// `:false` / `:null` raise CXER0100.
			return p.parse_atom_literal()!
		}
		.data_span {
			// DATA↔PROGRAM seam: a pure-DATA construct captured verbatim by the
			// lexer (`[#…#]` raw / `&…;` entity / `[!…]` declaration). Delegate to
			// the proven data reader and carry the parsed node as a `node_lit`
			// literal so eval returns it as-is — the program reading of these
			// constructs IS the data reading.
			t := p.advance()
			node := parse_data_node(t.text) or {
				return ParseError{
					message: 'invalid embedded data construct: ${err.msg()}'
					pos:     t.pos
				}
			}
			return program_literal(ProgramLiteralFields{
				kind:    .node_lit
				str_val: t.text
				pos:     t.pos
				x: program_literal_x(ProgramLiteralX{node: node})
			})
		}
		.double_slash {
			// CXPath descendant-rooted path expression:
			// `//name`, `//name/name`, etc. Chunk-1 covers element-name
			// node tests on descendant-or-self + child axes; predicates
			// and the remaining 10 axes land in subsequent chunks.
			return p.parse_path_expr()!
		}
		.slash {
			// CXPath absolute ('/'-rooted) path expression per grammar [130]
			// `'/' StepList`: `/name`, `/name/child`, `/*` (#391). BYTE-
			// ADJACENCY gates the reading (the same discipline as the QName /
			// step-trailing-colon folds): the first step must touch the
			// slash, so a detached `/` in expression position stays an error
			// instead of silently becoming an empty path.
			nxt := p.peek_at(1)
			if p.peek_kind_at(1) in [.ident, .star]
				&& nxt.pos.offset == p.peek().pos.offset + 1 {
				return p.parse_path_expr()!
			}
			return ParseError{
				message: "unexpected token '${p.peek().text}' in expression position"
				pos:     p.peek().pos
			}
		}
		.ident {
			return p.parse_call_or_ident_value()!
		}
		.at {
			// Bare `@name` as an OPERAND is retired everywhere — one
			// spelling per construct: the context-relative attribute
			// value is `$_@name` (the `[@name]` existence-test notation
			// atom is unaffected; it is handled at the predicate level).
			if p.predicate_depth > 0 {
				return ParseError{
					message: 'bare `@name` operand in a CXPath predicate is retired — write the explicit context path `\$_@name` (code.md §5.5.2)'
					pos:     p.peek().pos
				}
			}
			return ParseError{
				message: "unexpected token '${p.peek().text}' in expression position"
				pos:     p.peek().pos
			}
		}
		else {
			return ParseError{
				message: "unexpected token '${p.peek().text}' in expression position"
				pos:     p.peek().pos
			}
		}
	}
}

// postfix_ascription_ahead — #1361 (RULED: 1361-a; L43 / grammar [27] note):
// the postfix VALUE ascription `v::T` is read in the program reading for
// EVERY scalar literal token, not only numbers. When the token just consumed
// (`t`) is followed BYTE-ADJACENTLY by `::` and a byte-adjacent KNOWN type
// name, both are consumed and the type name is returned; otherwise nothing is
// consumed and `::` stays for the slice / axis readings, exactly as the
// number arm has always decided (#776). Before this, `{c: 2026-01-01::date}`
// and `(1, true::string)` were parse errors in the program reading while the
// data reading accepted them, so a file that opened with such a map fell out
// of the program reading into the data reading — and the data reading's
// LOSSLESS emitter printed the `[; … ]` note that followed (#1361 Defect 1).
fn (mut p ProgramParser) postfix_ascription_ahead(t ProgramToken) ?string {
	if p.peek_kind() != .double_colon || p.peek().pos.offset != t.pos.offset + t.text.len {
		return none
	}
	tt := p.peek_at(1)
	if tt.kind != .ident || tt.pos.offset != p.peek().pos.offset + 2 || !is_valid_type_tag(tt.text) {
		return none
	}
	p.advance() // '::'
	p.advance() // the type name
	return tt.text
}

// ascribed_scalar_literal coerces the ORIGINAL token text under the postfix
// type tag through the CHECKED shared core (coerce_scalar_strict — the same
// arm the data reading's coerce_scalar_checked runs, so `abc::int` refuses
// CXER0290 and `true::string` is the string in both readings) and carries the
// result as a node_lit, like the number arm (#933).
fn ascribed_scalar_literal(tag string, raw string, pos Position) !ProgramLiteral {
	sn := coerce_scalar_strict(tag, raw) or {
		return ParseError{
			message: err.msg()
			pos:     pos
		}
	}
	return program_literal(ProgramLiteralFields{
		kind: .node_lit
		// The node_lit seam re-emits `str_val` verbatim: the ascribed literal
		// as written (`1.5::decimal`), or the program emitter wrote nothing
		// for it and `cx fmt` declined the file (FMT-3, FIX-1).
		str_val: '${raw}::${tag}'
		pos:  pos
		x: program_literal_x(ProgramLiteralX{node: mk_scalar_node(sn)})
	})
}

// parse_atom_literal consumes a `:NAME` atom literal at the current
// position (cursor at the colon). Validates that the next token is an
// identifier and that the name is not one of the three reserved atom
// names. Returns a ProgramLiteral with kind=.atom_lit.
fn (mut p ProgramParser) parse_atom_literal() !ProgramLiteral {
	colon_tok := p.advance() // consume ':'
	if p.peek_kind() != .ident {
		// RULED: 1575-a (#1575): a `:` GLUED to a token that is not an
		// identifier (`:1.1`) is an attempted atom whose name the atom-name
		// production cannot spell — it has no readable rendering, so it is a
		// coded refusal in EVERY program position and program intent: the run
		// surface's data fallback must not re-read it as the string ':1.1'.
		glued := p.peek().pos.offset == colon_tok.pos.offset + 1 && p.peek_kind() != .eof
		return ParseError{
			message:           if glued {
				"`:${p.peek().text}` is not an atom — an atom name is an identifier ([L40] `:name`, `:order.placed`); quote it to carry it as a string ('${p.peek().text}')"
			} else {
				"expected identifier after ':' in atom literal, got '${p.peek().text}'"
			}
			pos:               p.peek().pos
			program_committed: glued
		}
	}
	name_tok := p.advance()
	// Dotted atoms ([L40] `':' Ident ('.' Ident)*`, #397 owner ruling
	// 2026-07-13): fold BYTE-ADJACENT `.` + ident continuations into one
	// atom name (`:order.placed`) — the same adjacency discipline as the
	// QName / step-trailing-colon folds, and the same charset the DATA
	// reader's is_atom_name admits, so the two readings stay in lockstep.
	// A detached dot (whitespace either side) is NOT a continuation.
	mut name := name_tok.text
	mut end_offset := name_tok.pos.offset + name_tok.text.len
	for p.peek_kind() == .dot && p.peek().pos.offset == end_offset
		&& p.peek_kind_at(1) == .ident
		&& p.peek_at(1).pos.offset == end_offset + 1 {
		p.advance() // consume '.'
		seg := p.advance()
		name += '.' + seg.text
		end_offset = seg.pos.offset + seg.text.len
	}
	// Terminal `.*` glob segment ([L40] `('.' '*')?`): one byte-adjacent
	// star as the ENTIRE final segment (`:order.*` — the bus.md §2.2
	// prefix-glob spelling). Opaque at the atom level; consumers assign
	// the glob meaning.
	if p.peek_kind() == .dot && p.peek().pos.offset == end_offset
		&& p.peek_kind_at(1) == .star
		&& p.peek_at(1).pos.offset == end_offset + 1 {
		p.advance() // consume '.'
		p.advance() // consume '*'
		name += '.*'
	}
	// RULED: 1575-a, ATTRU-1 — a `.` still GLUED to the name once every
	// segment is folded (`:order.` — atoms.cxd's atom-027, the dot followed by
	// no identifier) leaves a name the atom-name production cannot spell, the
	// same unreadable atom `:1.1` is: a coded refusal in every program
	// position. The data reading carries the run as the string ':order.'; the
	// program reading used to take `:order` and leave the `.` behind, which a
	// prose body then read as a second item — a different tree
	// (program-attr-bare-012).
	if !name.ends_with('.*') && p.peek_kind() == .dot && p.peek().pos.offset == end_offset {
		return ParseError{
			message:           "`:${name}.` is not an atom — an atom name is an identifier ([L40] `:name`, `:order.placed`) and a trailing `.` continues none; quote it to carry it as a string ('${name}.')"
			pos:               colon_tok.pos
			program_committed: true
		}
	}
	// reserved atom names rejected at parse time (single-segment only — a
	// dotted name can never be read as the bool/null scalar).
	if name == 'true' || name == 'false' || name == 'null' {
		return ParseError{
			message: "atom literal ':${name}' is reserved; use bare '${name}' for the bool/null scalar"
			pos:     colon_tok.pos
		}
	}
	// #1361: `:ok::atom` (or any glued known tag) coerces from the atom's
	// source spelling `:name`, the raw token the data reading hands its
	// checked core — the two readings agree on every arm.
	if p.peek_kind() == .double_colon && p.peek().pos.offset == end_offset {
		tt := p.peek_at(1)
		if tt.kind == .ident && tt.pos.offset == p.peek().pos.offset + 2 && is_valid_type_tag(tt.text) {
			p.advance() // '::'
			p.advance() // the type name
			return ascribed_scalar_literal(tt.text, ':' + name, colon_tok.pos)!
		}
	}
	return program_literal(ProgramLiteralFields{
		kind:    .atom_lit
		str_val: name
		pos:     colon_tok.pos
	})
}

// parse_path_expr parses a rooted CXPath expression per grammar [130]:
// `'//' StepList` (descendant-rooted) or `'/' StepList` (absolute,
// anchored at the document root — #391). A leading `//` makes the first
// step's axis descendant-or-self, a leading `/` makes it child (the
// document node's child axis holds exactly the root element); subsequent
// steps default to the child axis (per cx-core-code:spec/03-approved/core/code.md §5.5.1 desugar
// table). The bare relative StepList form is still a later chunk.
fn (mut p ProgramParser) parse_path_expr() !ProgramPathExpr {
	start := p.peek().pos
	mut leading := ProgramPathLeading.descendant
	mut first_axis := ProgramPathAxis.descendant_or_self
	if p.peek_kind() == .slash {
		p.advance() // consume '/'
		leading = .absolute
		first_axis = ProgramPathAxis.child
	} else {
		p.expect(.double_slash, "'//'")!
	}
	first := p.parse_path_step(first_axis)!
	mut steps := [first]
	for p.peek_kind() == .slash {
		p.advance() // consume '/'
		steps << p.parse_path_step(ProgramPathAxis.child)!
	}
	// Glued `@attr` tail on a ROOTED path (#472): `//team/member@id` /
	// `//team/member[pred]@id`. Grammar [130a] separates rooted-path steps
	// with '/' (canonical.md §2.12.6: a `/` between EVERY pair of steps);
	// the attribute step is spelled `/@attr` (the `attribute::` axis sigil,
	// canonical.md §2.12.3). The glued `@attr` tail is BindingPath-only
	// surface ([135a] BindingStep / [162] BindingPostfix — `$x@attr`).
	// Without this diagnostic the unconsumed `@` token surfaced as a
	// generic syntax error and the eval boundary silently re-read the
	// whole resource as DATA — the rooted path degraded to a text run,
	// rc=0 (silent wrong answer). When a step carries a parsed predicate
	// the parser has unambiguously committed to a program construct
	// (fused [159b] predicate bodies are not prose), so the error is
	// marked program_committed and MUST NOT data-fallback; the bare
	// no-predicate shape stays fallback-eligible because `//host/share@snap`
	// -like prose is legitimate data text.
	if p.peek_kind() == .at && p.cur_adjacent_to_prev() {
		mut has_pred := false
		for s in steps {
			if s.predicates.len > 0 {
				has_pred = true
				break
			}
		}
		return ParseError{
			message:           "CXPath attribute step in a rooted path follows a '/' separator — write `…/name/@attr` (grammar [130a], canonical.md §2.12.6), not a glued `name@attr` tail; the glued form is \$-binding-path surface only ([135a])"
			pos:               p.peek().pos
			program_committed: has_pred
		}
	}
	return ProgramPathExpr{
		leading: leading
		steps:   steps
		pos:     start
	}
}

// colon_glues_qname reports whether the `:` at the cursor continues the
// just-consumed NodeTest name as a QName (`prefix:local` / `prefix:*`).
// A QName is a single lexical token (lexicon [L11]): PROGRAM mode folds
// `Ident ':' Ident` back together only when the three tokens are
// byte-adjacent, matching DATA mode's scannerless in-name scan (which
// can never span whitespace). A space-separated `:name` after a path
// step is therefore an atom literal [L40] (or a directive `:label`)
// that terminates the step — e.g. `[= $e@kind :active]` compares the
// attribute against the atom; it does not read attribute `kind:active`.
fn (p ProgramParser) colon_glues_qname() bool {
	if p.peek_kind() != .colon || !p.cur_adjacent_to_prev() {
		return false
	}
	colon := p.peek()
	after := p.peek_at(1)
	return after.pos.offset == colon.pos.offset + colon.text.len
}

// parse_path_step parses one Step of a PathExpr per grammar [131]:
//   Step ::= (AxisSpecifier '::')? NodeTest Predicate*
// Chunk-1 accepted a bare NodeTest only. Chunk-2 adds explicit axis
// prefixes (`ancestor::doc`, `following-sibling::p`, etc.) and any
// number of trailing predicates (`[INT]`, `[@attr]`, `[@attr=val]`).
// The caller supplies the implicit axis (descendant-or-self for the
// head step under '//', child for subsequent steps); an explicit
// prefix overrides it.
fn (mut p ProgramParser) parse_path_step(implicit_axis ProgramPathAxis) !ProgramPathExprStep {
	start := p.peek().pos
	// Axis prefix: `ident '::'`. Identifiers in this position carry an
	// axis name from the 12-axis vocabulary. If the next
	// token after the ident is NOT `::`, fall through to the NodeTest
	// rule (which consumes the ident as an element name).
	mut axis := implicit_axis
	mut axis_explicit := false
	if p.peek_kind() == .ident && p.peek_kind_at(1) == .double_colon {
		axis_tok := p.advance()
		p.advance() // consume '::'
		axis = axis_from_name(axis_tok.text) or {
			return ParseError{
				message: "unknown CXPath axis '${axis_tok.text}'; valid axes: child, descendant, descendant-or-self, parent, ancestor, ancestor-or-self, following, preceding, following-sibling, preceding-sibling, self, attribute"
				pos:     axis_tok.pos
			}
		}
		axis_explicit = true
	} else if p.peek_kind() == .at {
		// Attribute-axis shorthand: `@name` is sugar for
		// `attribute::name`. Used in focus paths like `//user/@name`.
		p.advance() // consume '@'
		axis = .attribute
		axis_explicit = false  // canonical emit keeps the `@name` sugar
	}
	// NodeTest per grammar [131b]:
	//   Name | '*' | '*:' LocalName | Prefix ':*'
	//   | 'node()' | 'text()' | 'element()' | 'attribute()'
	// Disambiguation note: the lexer emits '::' as a single double_colon
	// token (axis separator), so a single `colon` here unambiguously means
	// a QName / namespace-wildcard separator — not an axis.
	mut name := ''
	mut ns_kind := ProgramPathNsKind.none
	mut ns_prefix := ''
	// Kind tests are checked FIRST: `node()` and friends are whole
	// NodeTests, so the name branch below must never see their leading
	// ident. try_take_kind_test consumes nothing unless the full
	// `Name '(' ')'` spelling is present byte-adjacent.
	kind_test := p.try_take_kind_test()!
	if kind_test != .none {
		// Kind test consumed; `name`/`ns_kind`/`ns_prefix` stay empty.
		// Fall through to the shared bind-annotation + predicate tail so
		// `//user/text()[1]` filters exactly like a named step.
	} else if p.peek_kind() == .star {
		p.advance()
		if p.colon_glues_qname() {
			// '*:' LocalName — match any namespace, specific local name.
			// '*:*' is also accepted: the any-ns + any-local form; it
			// degenerates to plain '*' (every element) since the matcher's
			// any_ns branch reduces to local-name equality and `name='*'`
			// makes that universal.
			p.advance() // consume ':'
			if p.peek_kind() == .star {
				p.advance()
				name = '*'
			} else {
				local_tok := p.expect(.ident, "local name or '*' after '*:' in CXPath NodeTest (namespace-wildcard form [131b])")!
				name = local_tok.text
			}
			ns_kind = .any_ns
		} else {
			name = '*'
		}
	} else {
		name_tok := p.expect(.ident, "element name or '*' in CXPath step")!
		// Disambiguation / grammar [131b]: a ':' here either continues
		// the Name as `Prefix ':' LocalName` (a namespace step) or starts
		// an atom / directive `:label` that ends the Step. BYTE-ADJACENCY
		// alone decides (colon_glues_qname): `//t:table` is the element
		// `t:table`, `//foo :using …` ends at `foo`. No keyword set — a
		// glued local name that happens to spell a directive label
		// (`table`, `set`, `in`, …) is still a local name, as it is in
		// DATA mode's in-name scan (lexicon [L11]; cx-core-data#61).
		if p.colon_glues_qname() {
			// `Prefix:*` or `Prefix:LocalName` — namespace-prefixed
			// NodeTest. Prefix resolves against the in-scope xmlns map
			// at eval time (first-occurrence wins per namespaces.md (retired)).
			p.advance() // consume ':'
			ns_prefix = name_tok.text
			if p.peek_kind() == .star {
				p.advance()
				name = '*'
				ns_kind = .prefix_any_local
			} else {
				local_tok := p.expect(.ident, "local name or '*' after prefix ':' in CXPath NodeTest")!
				name = local_tok.text
				ns_kind = .prefix_local
			}
		} else {
			name = name_tok.text
		}
	}
	// Bind annotation `(bind $NAME)` [160a] — a parenthesised postfix on
	// the step, between the NodeTest and any predicates. Binds the step's
	// match under `$NAME`. The reserved-name rejection ($_/$_position/
	// $_last → CXER0232) is enforced at eval, not parse.
	mut step_bind := ''
	if p.peek_kind() == .lparen && p.peek_kind_at(1) == .ident
	   && p.peek_at(1).text == 'bind' {
		p.advance() // '('
		p.advance() // 'bind'
		p.expect(.dollar, "'\$' in (bind \$name)")!
		nm := p.expect(.ident, 'name after (bind \$')!
		p.expect(.rparen, "')' closing (bind …)")!
		step_bind = nm.text
	}
	// Predicates: zero or more `[…]` immediately following the NodeTest.
	// A predicate `[…]` MUST be byte-adjacent (no whitespace) to the step,
	// mirroring the binding-path rule (line ~890): a space-separated `[`
	// is a separate operand/clause (e.g. `[?if //admin [then …] [else …]]`),
	// not a predicate on the path step.
	mut preds := []ProgramPathPredicate{}
	for (p.peek_kind() == .lbrack || p.peek_kind() == .directive_name)
	   && p.lbrack_adjacent_to_prev() {
		// in a [?modify] focus path, a `[NAME …]` whose head is a
		// modify-action name begins an action clause, not a predicate.
		if p.in_modify_focus && p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident
		   && is_modify_action_name(p.peek_at(1).text) {
			break
		}
		// Directive-fused predicate ([159b]): `step[?match $_ …]` — the
		// lexer merges `[?name` into one directive_name token, so the
		// predicate's brackets ARE the directive's brackets.
		if p.peek_kind() == .directive_name {
			dstart := p.peek().pos
			p.predicate_depth++
			dnode := p.parse_atom() or {
				p.predicate_depth--
				return err
			}
			p.predicate_depth--
			preds << ProgramPathPredicate{ kind: .expr, body: dnode, pos: dstart }
			continue
		}
		preds << p.parse_path_predicate()!
	}
	return ProgramPathExprStep{
		axis:          axis
		axis_explicit: axis_explicit
		name:          name
		ns_kind:       ns_kind
		ns_prefix:     ns_prefix
		kind_test:     kind_test
		predicates:    preds
		bind:          step_bind
		pos:           start
	}
}

// try_take_kind_test consumes a grammar [131b] kind test standing in
// NodeTest position and returns which one; `.none` (consuming nothing)
// when the cursor does not hold one.
//
// The spelling is `Name '(' ')'` with all three tokens BYTE-ADJACENT.
// Adjacency is what keeps the retired paren-call surface ([132]–[134])
// from colliding with kind tests: a space-separated `//admin (1, 2)` is
// a path followed by a separate sequence-literal operand and must stay
// that way, and a glued non-empty `//admin(1, 2)` likewise falls
// through — only the empty `()` pair is a kind-test spelling.
//
// A glued empty pair whose name is NOT one of the four IS an error:
// `//bogus()` used to misparse silently as the path `//bogus` plus an
// empty sequence literal. That is the same refusal the DATA-side reader
// (path_parser.v finish_node_test) already raises, so both readers now
// admit exactly the closed set.
fn (mut p ProgramParser) try_take_kind_test() !ProgramPathKindTest {
	if p.peek_kind() != .ident || p.peek_kind_at(1) != .lparen
	   || p.peek_kind_at(2) != .rparen {
		return ProgramPathKindTest.none
	}
	name_tok := p.peek()
	lp := p.peek_at(1)
	rp := p.peek_at(2)
	if lp.pos.offset != name_tok.pos.offset + name_tok.text.len {
		return ProgramPathKindTest.none
	}
	if rp.pos.offset != lp.pos.offset + lp.text.len {
		return ProgramPathKindTest.none
	}
	kt := program_path_kind_test_from_name(name_tok.text)
	if kt == .none {
		return ParseError{
			message: "unknown kind-test `${name_tok.text}()` in CXPath NodeTest; grammar [131b] admits node(), text(), element() and attribute()"
			pos:     name_tok.pos
		}
	}
	p.advance() // Name
	p.advance() // '('
	p.advance() // ')'
	return kt
}

// axis_from_name maps the surface axis name (per grammar [131a]) to the
// ProgramPathAxis enum. Returns none on unknown name — the caller raises
// CXER0100 with the full vocabulary. Note `self` maps to `.self_axis`
// (V's `self` is reserved).
fn axis_from_name(s string) ?ProgramPathAxis {
	return match s {
		'child'              { ProgramPathAxis.child }
		'descendant'         { ProgramPathAxis.descendant }
		'descendant-or-self' { ProgramPathAxis.descendant_or_self }
		'parent'             { ProgramPathAxis.parent }
		'ancestor'           { ProgramPathAxis.ancestor }
		'ancestor-or-self'   { ProgramPathAxis.ancestor_or_self }
		'following-sibling'  { ProgramPathAxis.following_sibling }
		'preceding-sibling'  { ProgramPathAxis.preceding_sibling }
		'following'          { ProgramPathAxis.following }
		'preceding'          { ProgramPathAxis.preceding }
		'self'               { ProgramPathAxis.self_axis }
		'attribute'          { ProgramPathAxis.attribute }
		else                 { none }
	}
}

// axis_to_name is the inverse of axis_from_name; used by ast_json to
// round-trip explicit-axis steps back to their canonical surface form.
pub fn axis_to_name(a ProgramPathAxis) string {
	return match a {
		.child              { 'child' }
		.descendant         { 'descendant' }
		.descendant_or_self { 'descendant-or-self' }
		.parent             { 'parent' }
		.ancestor           { 'ancestor' }
		.ancestor_or_self   { 'ancestor-or-self' }
		.following_sibling  { 'following-sibling' }
		.preceding_sibling  { 'preceding-sibling' }
		.following          { 'following' }
		.preceding          { 'preceding' }
		.self_axis          { 'self' }
		.attribute          { 'attribute' }
	}
}

// parse_path_predicate parses one `[…]` predicate appearing after a
// NodeTest in a PathExpr step. Cursor is at '['. Chunk-2 supports two
// forms per grammar [132]–[133]:
//   - `[INT]`    — 1-indexed positional filter (.position)
//   - `[@…]`     — attribute test (.attr_test) — same shape as
//                  ProgramPatternAttr (existence / absence / equality /
//                  comparison). Reuses parse_pattern_attr.
// The general `.expr` form (XPath 3.1 truthy-EBV predicate) is parsed
// nowhere yet: the spec-side context-item binding inside predicate
// bodies needs spec clarification before we can land it cleanly. Until
// then, predicate sources that aren't `[INT]` or `[@…]` raise CXER0100
// with an explicit deferral note — matching the no-stubs/no-partial-impl
// gate from the design lock.
fn (mut p ProgramParser) parse_path_predicate() !ProgramPathPredicate {
	start := p.peek().pos
	p.expect(.lbrack, "'[' opening CXPath predicate")!
	// Atomic templates first (sugar), then general expression
	// body. The atomic-template fast paths preserve canonical-render
	// fidelity; the general expression fallback covers
	// every other shape (`[and …]`, `[last()]`, `[$_position = …]`, etc.).
	match p.peek_kind() {
		.number_lit {
			// `[N]` positional predicate — only when the bracket
			// content is *just* an integer (no trailing operator).
			// `[5 > 2]` would otherwise be mis-parsed; check the
			// post-number token to disambiguate.
			next1 := p.peek_kind_at(1)
			if next1 == .rbrack {
				tok := p.advance()
				if tok.text.contains('.') || tok.text.contains('e') || tok.text.contains('E') {
					return ParseError{
						message: 'CXPath positional predicate must be an integer; got float `${tok.text}`'
						pos:     tok.pos
					}
				}
				idx := tok.text.i64()
				if idx <= 0 {
					return ParseError{
						message: 'CXPath positional predicate must be a 1-indexed positive integer (XPath 3.1); got ${idx}'
						pos:     tok.pos
					}
				}
				p.expect(.rbrack, "']' closing CXPath positional predicate")!
				return ProgramPathPredicate{
					kind:      .position
					int_index: idx
					pos:       start
				}
			}
			// Numeric expression body — fall through to general.
			return p.parse_path_predicate_general(start)!
		}
		.at, .at_bang {
			// `[@name]` / `[@!name]` / `[@name::T]` — the operator-free
			// notation atoms ([159a]). The retired infix comparison
			// `[@a=v]` and any compound continuation raise CXER0100 with
			// the prefix rewrite (grammar [132]–[134] retirement).
			save_pos := p.pos
			pa := p.parse_pattern_attr() or {
				p.pos = save_pos
				return p.parse_path_predicate_general(start)!
			}
			if p.peek_kind() == .rbrack {
				if pa.kind == .equality || pa.kind == .comparison {
					return ParseError{
						message: 'infix attribute comparison `[@${pa.name}${pa.op}…]` in a CXPath predicate is retired — predicates are homoiconic CX code; write the prefix operator form `[${pa.op} $_@${pa.name} …]` (code.md §5.5.2)'
						pos:     start
					}
				}
				p.advance() // consume ']'
				return ProgramPathPredicate{
					kind:       .attr_test
					attr_kind:  pa.kind
					attr_name:  pa.name
					attr_op:    pa.op
					attr_value: pa.value
					type_name:  pa.type_name
					pos:        start
				}
			}
			return ParseError{
				message: 'infix CXPath predicate body is retired — predicates are homoiconic CX code; write a prefix form, e.g. `[and [= $_@a v] [= $_@b w]]` (code.md §5.5.2)'
				pos:     start
			}
		}
		else {
			return p.parse_path_predicate_general(start)!
		}
	}
}

// reserved_word_operator_heads — the reserved operator WORDS of the
// closed §6.5 set (the symbolic ones have their own token kinds). A
// predicate body whose leading ident is one of these is a fused
// OperatorForm interior, never a step-existence NodeTest.
const reserved_word_operator_heads = ['and', 'or', 'not', 'cast', 'union',
	'intersect', 'except']

// parse_path_predicate_general parses a general predicate body per
// grammar [159]/[159a]/[159b]: the body is homoiconic CX code, with
// FUSED BRACKETS — when the body is a form, the predicate's own
// brackets serve as the form's brackets. The retired XPath-parity
// infix sublanguage ([132]–[134]) raises CXER0100 with the prefix
// rewrite. The body evaluates with `$_`, `$_position`, `$_last`
// injected by the evaluator.
fn (mut p ProgramParser) parse_path_predicate_general(start Position) !ProgramPathPredicate {
	k := p.peek_kind()
	// Retired: paren-call bodies `[count(*) > 1]`, `[last()]`,
	// `[contains(...)]` — there is no paren-call anywhere (code.md §6.3).
	// GAPS-2 (cx-private#1819 §19): a `(` touching the word only — a word, a
	// space and a sequence literal are two forms here as everywhere.
	if k == .ident && p.peek_kind_at(1) == .lparen
		&& p.peek_at(1).pos.offset == p.peek().pos.offset + p.peek().text.len {
		fname := p.peek().text
		hint := if fname == 'last' && p.peek_kind_at(2) == .rparen {
			'write `[= $_position $_last]`'
		} else {
			'use the head-dispatch builtin with the context binding, e.g. `[> [\$count \$_/*] 1]`'
		}
		return ParseError{
			message: 'paren-call `${fname}(…)` in a CXPath predicate is retired — there is no paren-call anywhere in the language; ${hint} (code.md §6.3)'
			pos:     p.peek().pos
		}
	}
	// Fused element / operator body, or bare step-existence NodeTest.
	if is_element_head_token(k) {
		// `[name]` — step-existence notation atom ([159a]):
		// keeps the candidate iff `[$exists $_/name]`.
		if k == .ident && p.peek_kind_at(1) == .rbrack
		   && p.peek().text !in reserved_word_operator_heads {
			nm_tok := p.advance()
			p.advance() // ']'
			return ProgramPathPredicate{
				kind: .expr
				body: step_exists_body(nm_tok.text, start)
				pos:  start
			}
		}
		// `[axis::name]` step existence — binding paths carry no explicit
		// axis steps BY DESIGN ([135a], BP-1): the desugar target
		// `[$exists $_/axis::name]` is itself outside the binding-path
		// surface. Precise refusal, aligned with the step-arm wording.
		if k == .ident && p.peek_kind_at(1) == .double_colon {
			return ParseError{
				message: 'explicit axis step `[${p.peek().text}::…]` is not binding-path surface (grammar [135a], BP-1): binding paths carry the value-meaningful compact steps only (`/name`, `//name`, `@attr`, `..`) — lateral and ancestor axes have no referent on a detached value; root the query at the document (`//…/${p.peek().text}::name`), where all twelve axes apply'
				pos:     p.peek().pos
			}
		}
		p.predicate_depth++
		body_lit := p.parse_cx_element_from_inside(start) or {
			p.predicate_depth--
			return err
		}
		p.predicate_depth--
		// parse_cx_element_from_inside consumed the closing ']'
		return ProgramPathPredicate{
			kind: .expr
			body: ProgramNode(body_lit)
			pos:  start
		}
	}
	// `$…` bodies: EBV of a binding/path, or a fused CallBody
	// `[$fn arg …]` ([159b]).
	if k == .dollar {
		p.predicate_depth++
		binding := p.parse_binding_with_path() or {
			p.predicate_depth--
			return err
		}
		nk := p.peek_kind()
		if nk == .rbrack {
			p.predicate_depth--
			p.advance() // ']'
			return ProgramPathPredicate{
				kind: .expr
				body: ProgramNode(binding)
				pos:  start
			}
		}
		// Retired infix continuation after the primary: targeted hint.
		if nk == .eq || nk == .neq || nk == .lt || nk == .le || nk == .gt || nk == .ge {
			op := p.peek().text
			p.predicate_depth--
			return ParseError{
				message: 'infix comparison in a CXPath predicate is retired — write the prefix operator form `[${op} \$… …]` (code.md §5.5.2)'
				pos:     p.peek().pos
			}
		}
		if nk == .ident && (p.peek().text == 'and' || p.peek().text == 'or') {
			p.predicate_depth--
			return ParseError{
				message: 'infix `${p.peek().text}` in a CXPath predicate is retired — write the prefix form `[${p.peek().text} P Q]` (code.md §5.5.2)'
				pos:     p.peek().pos
			}
		}
		// CallBody: `$fn arg…` — the fused ProgramCall interior. The
		// head must be path-less (grammar [159b]).
		if binding.path().len > 0 {
			p.predicate_depth--
			return ParseError{
				message: "unexpected token after binding path in CXPath predicate (a fused call head `[\$fn …]` may not carry path steps)"
				pos:     p.peek().pos
			}
		}
		mut args := []ProgramNode{}
		mut arg_labels := []string{}
		for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
			// Partial-application hole `_`, mirroring [125] call args.
			if p.peek_kind() == .ident && p.peek().text == '_' {
				hpos := p.advance().pos
				args << ProgramNode(program_call(ProgramCallFields{ name: program_hole_name, args: [], explicit_call: false, pos: hpos }))
				arg_labels << ''
				continue
			}
			// Named argument `name=value` ([125c]).
			if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
				arg_name_tok := p.advance()
				p.advance() // '='
				// #923: a bare RUN named-arg value re-reads as the
				// expression the pre-run grammar saw (bare_run_expr_value).
				if p.peek_kind() == .bare_value {
					args << bare_run_expr_value(p.advance(), p.source)
				} else {
					args << p.parse_expr() or {
						p.predicate_depth--
						return err
					}
				}
				arg_labels << arg_name_tok.text
				continue
			}
			args << p.parse_expr() or {
				p.predicate_depth--
				return err
			}
			arg_labels << ''
		}
		p.predicate_depth--
		p.expect(.rbrack, "']' closing CXPath predicate")!
		call := program_call(ProgramCallFields{
			name:          binding.name
			args:          args
			arg_labels:    arg_labels
			explicit_call: true
			pos:           start
		})
		return ProgramPathPredicate{
			kind: .expr
			body: ProgramNode(call)
			pos:  start
		}
	}
	// Literal EBV bodies — `[:atom]` / `[true]` / `["s"]`: a constant
	// coerced via EBV (cxdm.md §6). INT is claimed by positional
	// selection; other scalar literals are admitted per [159a].
	if k == .colon || k == .bool_lit || k == .string_lit {
		p.predicate_depth++
		lit := p.parse_atom() or {
			p.predicate_depth--
			return err
		}
		p.predicate_depth--
		p.expect(.rbrack, "']' closing CXPath predicate")!
		return ProgramPathPredicate{
			kind: .expr
			body: lit
			pos:  start
		}
	}
	// Anything else (stray operators, `(`) is not an admitted predicate
	// body per [159a].
	return ParseError{
		message: "unexpected token '${p.peek().text}' opening a CXPath predicate body — admitted bodies are a positional INT, an attribute test `@name`/`@!name`, a step-existence `name`, a `\$…` binding/path or fused call, a scalar literal (EBV), or a fused prefix form (grammar [159a]/[159b])"
		pos:     p.peek().pos
	}
}

// step_exists_body builds the desugar target of the `[name]`
// step-existence notation atom: `[$exists $_/name]` ([159a]).
fn step_exists_body(name string, pos Position) ProgramNode {
	ctx := program_binding(ProgramBindingFields{
		name: '_'
		path: [ProgramPathStep{ kind: .child, name: name }]
		pos:  pos
	})
	return ProgramNode(program_call(ProgramCallFields{
		name:          'exists'
		args:          [ProgramNode(ctx)]
		explicit_call: true
		pos:           pos
	}))
}

// parse_number_literal turns a `number_lit` token into an int_lit or
// float_lit ProgramLiteral, depending on the literal's textual shape.
fn parse_number_literal(t ProgramToken) !ProgramLiteral {
	// §9 [L20] — converged with the data parser's try_autotype (cxparse Phase
	// 4.2). Hex ints (`0x…`), `_` separators, and the [L20c] leading-zero rule
	// are all handled identically on both sides. A token that fails to parse as
	// the recognised number falls through to a string literal (its bare source
	// text), matching the data side's Text fallback.
	// [L20e] [L20f] binary / octal int (GAPS-2, cx-private#1819 §16) — the data
	// reading's radix_int_value, so both readers agree; an over-i64 one falls
	// through to the string literal as an over-i64 hex does.
	if rv := radix_int_value(t.text) {
		return program_literal(ProgramLiteralFields{
			kind:    .int_lit
			int_val: rv
			src:     t.text
			pos:     t.pos
		})
	}
	// [L20a] hex int, with optional `_` separators between hex digits.
	if t.text.starts_with('0x') || t.text.starts_with('0X') {
		body := strip_underscores_hex(t.text[2..]) or { return number_literal_as_string(t) }
		if v := strconv.parse_int(body, 16, 64) {
			return program_literal(ProgramLiteralFields{
				kind:    .int_lit
				int_val: v
				src:     t.text
				pos:     t.pos
			})
		}
		return number_literal_as_string(t)
	}
	if t.text.starts_with('-0x') || t.text.starts_with('-0X') {
		body := strip_underscores_hex(t.text[3..]) or { return number_literal_as_string(t) }
		if v := strconv.parse_int(body, 16, 64) {
			return program_literal(ProgramLiteralFields{
				kind:    .int_lit
				int_val: -v
				src:     t.text
				pos:     t.pos
			})
		}
		return number_literal_as_string(t)
	}
	// Decimal int / fraction — strip `_` separators ([L20b]/[L20c]) before parsing.
	cleaned := strip_underscores(t.text) or { return number_literal_as_string(t) }
	if cleaned.contains('.') || cleaned.contains('e') || cleaned.contains('E') {
		// I1 stream 11 (owner ruling 2b): a FIXED-POINT fraction is a
		// DECIMAL — exact, scale preserved; exponent form stays float.
		// Mirrors the data reading's try_autotype arm exactly.
		if !cleaned.contains('e') && !cleaned.contains('E') {
			if norm := normalize_decimal_token(t.text) {
				return program_literal(ProgramLiteralFields{
					kind:    .decimal_lit
					str_val: norm
					src:     t.text
					pos:     t.pos
				})
			}
		}
		return program_literal(ProgramLiteralFields{
			kind:    .float_lit
			flt_val: cx_str_f64(cleaned)
			src:     t.text
			pos:     t.pos
		})
	}
	// Leading-zero rule (lexicon [L20c]): a plain integer with a leading zero
	// (`02134`) is NOT an Integer — it falls through to a string, preserving ZIP
	// codes / SKUs. Mirrors the data parser's is_v34_decimal_int. The lone `0`
	// (and `-0`) stays an int. The string keeps the ORIGINAL token text (with
	// any underscores), matching the data side's Text value.
	if has_leading_zero_int(cleaned) {
		return number_literal_as_string(t)
	}
	// In-range decimal int → int_lit. A well-formed integer that OVERFLOWS
	// i64 AUTO-PROMOTES to a bigint literal (D-H) — staying numeric, mirroring
	// the data reading's try_autotype bigint fallback — rather than silently
	// wrapping/clamping via `cleaned.i64()`. parse_i64_checked round-trips the
	// parse to catch the near-boundary clamp that .parse_int / strconv hide.
	if v := parse_i64_checked(cleaned) {
		return program_literal(ProgramLiteralFields{
			kind:    .int_lit
			int_val: v
			src:     t.text
			pos:     t.pos
		})
	}
	return program_literal(ProgramLiteralFields{
		kind:    .bigint_lit
		str_val: normalize_bigint_digits(cleaned)
		src:     t.text
		pos:     t.pos
	})
}

// normalize_bigint_digits canonicalizes a decimal integer string for storage
// as a bigint value: a redundant leading `+` is dropped (`+12…` → `12…`),
// matching the canonical render rule for numbers ([L20]). A leading `-` is
// preserved.
fn normalize_bigint_digits(s string) string {
	if s.starts_with('+') {
		return s[1..]
	}
	return s
}

// number_literal_as_string is the [L20] fallback: a numeric-shaped token that
// is not a recognised Integer / Float / HexInt (leading zero, malformed
// underscores, hex overflow) becomes a string literal carrying its original
// source text — the program-side mirror of the data parser's Text fallback.
fn number_literal_as_string(t ProgramToken) ProgramLiteral {
	return program_literal(ProgramLiteralFields{
		kind:    .string_lit
		str_val: t.text
		src:     t.text
		pos:     t.pos
	})
}

// ── Bindings + paths ────────────────────────────────────────────────────────

// lbrack_adjacent_to_prev reports whether the current token (expected to be
// `[`) is byte-adjacent to the immediately preceding token — i.e. no
// whitespace separates them in source. Used to distinguish a binding/slice
// postfix `$x[…]` (touching) from a separate operand `$x [ot]` (spaced),
// per whitespace-significant postfix rule (the same adjacency
// test `fold_qualified_name` uses for `/`).
fn (p ProgramParser) lbrack_adjacent_to_prev() bool {
	return p.cur_adjacent_to_prev()
}

// cur_adjacent_to_prev reports whether the current token is byte-adjacent to
// the immediately preceding token (no whitespace between them in source).
fn (p ProgramParser) cur_adjacent_to_prev() bool {
	if p.pos == 0 || p.pos >= p.tokens.len {
		return false
	}
	cur := p.tokens[p.pos]
	prev := p.tokens[p.pos - 1]
	return cur.pos.offset == prev.pos.offset + prev.text.len
}

// fold_binding_step_prefix takes the bare name already consumed for a
// binding-path step's NodeTest and, when a `Prefix ':' LocalName`
// namespace step follows, consumes the `:local` and returns the literal
// qualified name `prefix:local`. This mirrors parse_path_step's
// `Prefix ':' LocalName` handling (parser.v ~460) so the binding-path
// engine matches namespace-prefixed element names the same way the
// standalone PathExpr and [?modify] focus-path engines do.
//
// CX element names carry the prefix literally (first-occurrence namespace
// model per namespaces.md (retired)), so the literal qualified name is the
// match key — the walker's `el.name == step.name` equality then matches
// an element named exactly `prefix:local` (decision (a), commit 57e064f7).
//
// The fold is byte-adjacency only (grammar [131b], colon_glues_qname): a
// spaced `:label` (`$x/a :in …`) is left for the enclosing directive parser;
// a glued one is a local name whatever it spells (`$tt//t:table`,
// cx-core-data#61).
fn (mut p ProgramParser) fold_binding_step_prefix(name string) !string {
	if p.colon_glues_qname() {
		p.advance() // consume ':'
		local_tok := p.expect(.ident, "local name after prefix ':' in binding-path namespace step")!
		return '${name}:${local_tok.text}'
	}
	return name
}

fn (mut p ProgramParser) parse_binding_with_path() !ProgramBinding {
	dollar := p.expect(.dollar, "'$'")!
	name_tok := p.expect(.ident, 'binding name after $')!
	// QName fold (§12.1.1): a byte-adjacent `:local` after the prefix
	// makes `$prefix:local` a single module-qualified member reference
	// (e.g. `$math:sqrt`). Single `:` only — the glued `::` type
	// annotation is a distinct token (double_colon).
	mut bname := name_tok.text
	if p.peek_kind() == .colon {
		colon := p.peek()
		if colon.pos.offset == name_tok.pos.offset + name_tok.text.len
		   && p.peek_kind_at(1) == .ident {
			local := p.peek_at(1)
			if local.pos.offset == colon.pos.offset + 1 {
				p.advance() // ':'
				p.advance() // local
				bname = '${name_tok.text}:${local.text}'
			}
		}
	}
	steps := p.parse_postfix_path_steps()!
	return program_binding(ProgramBindingFields{
		name: bname
		path: steps
		pos:  dollar.pos
	})
}

// attach_postfix_result_steps parses an optional glued [135a] step run after
// a bracketed value form's closing bracket and attaches it to the node's
// RESULT path (RULED PS-1, 2026-08-20, #886): the postfix-step surface that
// BP-1 ruled for bindings and CRS-1 extended to the two call forms applies
// to EVERY program-position bracketed value form — directive results,
// operator forms, element / collection / slice literals. The SAME shared
// step loop does the parsing (byte-adjacency gate + BP-1 axis refusals
// inherited by construction); this helper only decides which AST carrier
// receives the run. Calls never reach here with steps (their parsers attach
// internally, CRS-1); patterns are structural-only and take no steps.
fn (mut p ProgramParser) attach_postfix_result_steps(node ProgramNode) !ProgramNode {
	if p.step_fence >= 0 && p.peek().pos.offset >= p.step_fence {
		return node // past a prose body's inline element: the run's text (PROSE-1)
	}
	steps := p.parse_postfix_path_steps()!
	if steps.len == 0 {
		return node
	}
	match node {
		ProgramLiteral {
			return program_literal(ProgramLiteralFields{ ...node.fields(), x: program_literal_x(ProgramLiteralX{...node.xv(), path: steps}) })
		}
		ProgramDirective {
			return program_directive(ProgramDirectiveFields{ ...node.fields(), path: steps })
		}
		ProgramForComp {
			return ProgramForComp{ ...node, path: steps }
		}
		ProgramSliceLiteral {
			return ProgramSliceLiteral{ ...node, path: steps }
		}
		else {
			// Defensive: no other node type is routed through this helper
			// with a non-empty step run.
			return ParseError{
				message: 'internal: postfix result steps on an unexpected node shape'
				pos:     p.peek().pos
			}
		}
	}
}

// try_take_computed_step_name (#925, RULED: PYE-1a/PYE-1b): a `$name`
// binding in step-NAME position — `$m.$k`, `$x/$k`, `$x//$k`, `$x@$k` (and
// `/@$k`). Consumes `$` + ident and returns the binding name; none when the
// cursor is not on that shape. The computed name is a BARE binding — no
// inner path, no QName fold — so `$m.$k/foo` is a computed member step then
// a child step `foo`.
fn (mut p ProgramParser) try_take_computed_step_name() ?string {
	if p.peek_kind() != .dollar || p.peek_kind_at(1) != .ident {
		return none
	}
	p.advance() // '$'
	n := p.advance()
	return n.text
}

// bracket_form_end_offset — the source offset just past the bracket that
// closes the form opening at the cursor (a `[` or a `[?NAME` token), by
// depth over the bracket, paren and brace tokens; the end of the source when
// it is unclosed (the form's own parse then reports that). GAPS-2 (#1819 §17):
// the computed member step's fence.
fn (p ProgramParser) bracket_form_end_offset() int {
	mut d := 0
	for j := p.pos; j < p.tokens.len; j++ {
		t := p.tokens[j]
		match t.kind {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace {
				d++
			}
			.rbrack, .rparen, .rbrace {
				d--
				if d == 0 {
					return t.pos.offset + t.text.len
				}
			}
			else {}
		}
	}
	return max_int
}

// parse_postfix_path_steps parses the [135a] BindingStep run — the shared
// postfix-step surface for `$binding` heads AND call results (RULED CRS-1,
// 2026-08-20, #862): the step loop lifted verbatim out of
// parse_binding_with_path so `[$first $h]@v` and `$h@v` are ONE grammar,
// including the BP-1 explicit-axis refusals. Returns the (possibly empty)
// step list; the caller decides what the steps apply to.
fn (mut p ProgramParser) parse_postfix_path_steps() ![]ProgramPathStep {
	mut steps := []ProgramPathStep{}
	for {
		if p.computed_step_fence >= 0 && p.peek().pos.offset >= p.computed_step_fence {
			break // past a computed step's key form: the outer path's steps (§17)
		}
		// PROTOTYPE (gap-α): a path-step token (`/`, `//`, `@`, `.`) binds to
		// the preceding value ONLY when byte-adjacent (no whitespace) to the
		// preceding token — mirroring the predicate-`[` and qualified-`/`
		// adjacency rules. A space-separated step token is a separate operand,
		// so `[$count //*]` parses as head `$count` + arg `//*`.
		sk0 := p.peek_kind()
		if (sk0 == .slash || sk0 == .double_slash || sk0 == .at || sk0 == .dot)
		   && !p.cur_adjacent_to_prev() {
			break
		}
		// Per-step parse: choose the step kind based on the leading
		// token. After the step kind is determined, harvest any
		// trailing `[…]` predicates.
		mut step_kind := PathStepKind.child
		mut step_name := ''
		mut step_computed := ''
		mut step_kind_test := ProgramPathKindTest.none
		mut have_step := true
		// GAPS-2 (#1819 §17): a computed member step's key form rides as the
		// step's first predicate (ProgramPathStep.computed_expr).
		mut lead_preds := []ProgramPathPredicate{}
		match p.peek_kind() {
			.double_slash {
				// `//name` or `//*` — descendant axis (G1).
				// Suppressed when no_descendant_in_binding_path is set
				// (e.g. inside [?modify] doc-expr parsing where the
				// trailing `//` belongs to the focus PathExpr, not
				// the doc binding's path).
				if p.no_descendant_in_binding_path {
					have_step = false
					// fall through to break the step loop
				} else {
					p.advance()
					kt := p.try_take_kind_test()!
					if kt != .none {
						// `$x//node()` — descendant axis, kind test.
						step_kind = .descendant
						step_kind_test = kt
					} else if p.peek_kind() == .star {
						p.advance()
						step_kind = .descendant_wildcard
						step_name = '*'
					} else if cn := p.try_take_computed_step_name() {
						// #925 (RULED: PYE-1b): `$x//$k` — computed name.
						step_kind = .descendant
						step_computed = cn
					} else {
						n := p.expect(.ident, 'name after //')!
						if p.peek_kind() == .double_colon {
							return ParseError{
								message: 'explicit axis step `${n.text}::…` is not binding-path surface (grammar [135a], BP-1): binding paths carry the value-meaningful compact steps only (`/name`, `//name`, `@attr`, `..`) — lateral and ancestor axes have no referent on a detached value; root the query at the document (`//…/${n.text}::name`), where all twelve axes apply'
								pos:     p.peek().pos
							}
						}
						step_kind = .descendant
						step_name = p.fold_binding_step_prefix(n.text)!
					}
				}
			}
			.slash {
				p.advance()
				kt := p.try_take_kind_test()!
				if kt != .none {
					// `$x/node()` — child axis, kind test.
					step_kind = .child
					step_kind_test = kt
				} else if p.peek_kind() == .star {
					p.advance()
					step_kind = .wildcard_children
					step_name = '*'
				} else if p.peek_kind() == .at {
					// `/@name` — XPath 3.1 attribute-axis short form.
					p.advance()
					if cn := p.try_take_computed_step_name() {
						// #925 (RULED: PYE-1b): `/@$k` — computed name.
						step_kind = .attr
						step_computed = cn
					} else {
						n := p.expect(.ident, 'name after /@')!
						step_kind = .attr
						step_name = p.fold_binding_step_prefix(n.text)!
					}
				} else if p.peek_kind() == .dot && p.peek_kind_at(1) == .dot {
					// `/..` — parent axis (G2). Lexer emits
					// `.dot` per byte, so two consecutive `.dot` tokens
					// after `/` is the parent shorthand.
					p.advance() // first dot
					p.advance() // second dot
					step_kind = .parent
					step_name = ''
				} else if cn := p.try_take_computed_step_name() {
					// #925 (RULED: PYE-1b): `$x/$k` — computed name.
					step_kind = .child
					step_computed = cn
				} else {
					n := p.expect(.ident, 'name after /')!
					if p.peek_kind() == .double_colon {
						return ParseError{
							message: 'explicit axis step `${n.text}::…` is not binding-path surface (grammar [135a], BP-1): binding paths carry the value-meaningful compact steps only (`/name`, `//name`, `@attr`, `..`) — lateral and ancestor axes have no referent on a detached value; root the query at the document (`//…/${n.text}::name`), where all twelve axes apply'
							pos:     p.peek().pos
						}
					}
					step_kind = .child
					step_name = p.fold_binding_step_prefix(n.text)!
				}
			}
			.at {
				// `@name` is a path step EXCEPT when followed by a
				// comparison operator: in pattern-body position
				// `[elem $bind @attr=$x]`, the `@attr=$x` is a peer
				// pattern-attr predicate, not a binding path step.
				//
				// Inside a CXPath predicate body (predicate_depth > 0),
				// the comparison belongs to the predicate's INFIX surface
				// (`$_@age >= 18` per code.md §5.5.2): the `@age` is the
				// attribute path step on `$_`, and the `>=` is the
				// predicate comparator parsed by parse_pred_infix. So the
				// peer-attr break only applies outside predicate bodies.
				if p.predicate_depth == 0 && p.peek_kind_at(1) == .ident {
					next := p.peek_kind_at(2)
					if next == .eq || next == .neq || next == .lt
					   || next == .le || next == .gt || next == .ge {
						break
					}
				}
				p.advance()
				if cn := p.try_take_computed_step_name() {
					// #925 (RULED: PYE-1b): `$x@$k` — computed name.
					step_kind = .attr
					step_computed = cn
				} else {
					n := p.expect(.ident, 'name after @')!
					step_kind = .attr
					step_name = p.fold_binding_step_prefix(n.text)!
				}
			}
			.dot {
				// `.foo` path step — distinguished from member access in
				// other contexts by the absence of a leading number;
				// the lexer guarantees `.5` lexes as a number, so `.` here
				// is unambiguously a path step.
				p.advance()
				if cn := p.try_take_computed_step_name() {
					// #925 (RULED: PYE-1a): `$m.$k` — computed member name;
					// the lookup is by the full (kind, image) key identity.
					step_kind = .member
					step_computed = cn
				} else if (p.peek_kind() == .lbrack || p.peek_kind() == .directive_name)
				   && p.cur_adjacent_to_prev() {
					// GAPS-2 (cx-private#1819 §17, grammar [135c]): `$m.[EXPR]` —
					// a computed member key FORM, evaluated at walk time; its
					// value keys the step as a `$k` binding's would. The form's
					// own glued steps stay inside it; a step after its closing
					// bracket continues this path (computed_step_fence).
					form_pos := p.peek().pos
					saved_fence := p.computed_step_fence
					p.computed_step_fence = p.bracket_form_end_offset()
					form := p.parse_atom() or {
						p.computed_step_fence = saved_fence
						return err
					}
					p.computed_step_fence = saved_fence
					fused := match form {
						ProgramLiteral { (form as ProgramLiteral).kind == .cx_element }
						ProgramCall { true }
						ProgramDirective { true }
						else { false }
					}
					if !fused {
						return ParseError{
							message: 'a computed path step `.[…]` takes one bracketed form — a call, an operator form, a directive or an element — whose value is the key (grammar [135c]); bind a comprehension or a collection first'
							pos:     form_pos
						}
					}
					step_kind = .member
					lead_preds << ProgramPathPredicate{
						kind: .expr
						body: form
						pos:  form_pos
					}
				} else {
					n := p.expect(.ident, 'name after .')!
					step_kind = .member
					step_name = n.text
				}
			}
			else {
				have_step = false
			}
		}
		if !have_step {
			break
		}
		// Trailing predicates on this step. Reuse
		// parse_path_predicate which now also handles general `expr`
		// bodies.
		//
		// a predicate `[…]` binds to the step ONLY when it is
		// byte-adjacent (no whitespace) to the preceding token, mirroring
		// the `/`-adjacency rule for qualified names (`fold_qualified_name`).
		// A space-separated `[…]` is a separate operand — e.g. in a call
		// arg list `[$f $x [g]]`, `[g]` is the second argument, not a
		// predicate on `$x`. The existing corpus writes every predicate
		// adjacent (`$x/item[1]`, `$u/user[@active]`), so this is a
		// near-zero-regression tightening.
		mut preds := lead_preds.clone()
		for (p.peek_kind() == .lbrack || p.peek_kind() == .directive_name)
		   && p.lbrack_adjacent_to_prev() {
			if p.peek_kind() == .directive_name {
				dstart := p.peek().pos
				p.predicate_depth++
				dnode := p.parse_atom() or {
					p.predicate_depth--
					return err
				}
				p.predicate_depth--
				preds << ProgramPathPredicate{ kind: .expr, body: dnode, pos: dstart }
				continue
			}
			preds << p.parse_path_predicate()!
		}
		steps << ProgramPathStep{
			kind:          step_kind
			name:          step_name
			computed_name: step_computed
			kind_test:     step_kind_test
			predicates:    preds
		}
	}
	return steps
}

// ── slice-postfix on $binding ────────────────────────────────────
//
// `is_slice_postfix_after_binding` performs the positional lookahead
// required by disambiguation table for the `$binding[…]`
// case. The cursor MUST be sitting on the opening `[`. We scan the
// bracket body at top level (not descending into nested `[]`, `()`, or
// `{}`) and look for any of:
//   - a leading `:`          — open-start range form, e.g. `[:5]`
//   - a top-level `:`        — explicit range separator, e.g. `[2:5]`
//   - a leading `*`          — full-axis marker, e.g. `[*]` / `[*, …]`
//   - a top-level `,`        — multi-axis form (parsed but evaluated
//                              in a later milestone, W6-E)
//
// When any of the above is present the `[…]` is a `SliceAxes` list
// and the outer parser routes through
// `parse_slice_postfix`. When none is present the bracket is left for
// outer handling — `$xs[2]` with a single-Expr body falls back to the
// predicate semantics on the existing parsing path (which at
// There is currently no rule for a `[Expr]` postfix on a bare binding; that
// arm is currently unreachable and will surface as a parse error
// upstream).
//
// The function is `pure` w.r.t. parser state — it inspects tokens
// starting at `p.pos` without advancing.
// bracket_body_references_pred_ctx token-scans a `[…]` body (cursor on the
// `[`) for a read of the predicate context bindings `$_` / `$_position`
// (never `$_last`, which is slice vocabulary). Depth-bounded to the
// matching `]`. Nested brackets are scanned too — a nested form reading
// `$_` still makes the OUTER bracket the predicate that must bind it.
fn bracket_body_references_pred_ctx(p ProgramParser) bool {
	if p.peek_kind() != .lbrack {
		return false
	}
	mut d := 0
	for j := p.pos + 1; j < p.tokens.len; j++ {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[j].kind
		match k {
			.lbrack, .ldirective, .lparen, .lbrace {
				d++
			}
			.rbrack, .rparen, .rbrace {
				if d == 0 {
					return false
				}
				d--
			}
			.dollar {
				if j + 1 < p.tokens.len && p.tokens[j + 1].kind == .ident
					&& p.tokens[j + 1].text in ['_', '_position'] {
					return true
				}
			}
			else {}
		}
	}
	return false
}

fn is_slice_postfix_after_binding(p ProgramParser) bool {
	// Sanity: caller asserts the lbrack peek, but we don't depend on it.
	if p.peek_kind() != .lbrack {
		return false
	}
	mut i := p.pos + 1 // one past `[`
	if i >= p.tokens.len {
		return false
	}
	head_kind := p.tokens[i].kind
	// Leading `:` or `::` — open-start range. The lexer emits `::` as a
	// single `double_colon` token (CXPath axis separator); inside a
	// slice axis we treat it as the start:stop:step "no start, no stop"
	// pair, e.g. `[::2]` → step=2.
	if head_kind == .colon || head_kind == .double_colon {
		return true
	}
	// Leading `*` followed by `]` or `,` — full-axis form. We
	// deliberately do NOT treat a leading `*` followed by an operator
	// (e.g. `* 2`) as slice: that would be an expression body and the
	// grammar reserves `*` as the full-axis marker only when
	// it stands alone in its axis slot.
	if head_kind == .star {
		next := if i + 1 < p.tokens.len { p.tokens[i + 1].kind } else { ProgramTokenKind.eof }
		if next == .rbrack || next == .comma {
			return true
		}
	}
	// Element-head guard. When `$NCName` is followed by a `[…]` whose
	// first token is an element-head token (an `ident` or one of the
	// operator heads `* + - / = != < <= > >=`), the bracket is an
	// element literal that just *happens* to follow a $binding — it's a
	// separate expression, not a postfix. The two surfaces collide in
	// whitespace-insensitive CX (`$err [fallback ...]` lexes identically
	// to `$err[fallback ...]`), and the positional disambiguation
	// rule "after $NCName → BindingPostfix" must be tightened to "after
	// $NCName, when the bracket head is NOT an element-head token". The
	// new gate keeps the surface congruent with prior behavior — every existing
	// `$x [elem ...]` shape continues to parse as two adjacent
	// expressions.
	if is_element_head_token(head_kind) {
		return false
	}
	// Scan for top-level `:` / `::` / `,` before the matching `]`. Any
	// of these makes the bracket a slice surface (range or multi-axis).
	// Otherwise — single-expression body — also route to the slice
	// surface as the single-index axis (`$xs[3]`). The
	// element-head guard above already prevents `$err [fallback ...]`
	// from being misclassified. W5c (the evaluation milestone) closed
	// the W5b "predicate-fallback" comment by tightening single-index
	// to a structured `ProgramSliceAccess` AST node.
	mut depth := 0
	for j := i; j < p.tokens.len; j++ {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[j].kind
		match k {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace { depth++ }
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					// Reached the matching `]` without seeing slice
					// markers. Body is a single expression — route as
					// a single-axis slice.
					return true
				}
				depth--
			}
			.colon {
				// `prefix:local` qualified-name colon is not a slice marker.
				if depth == 0 && !p.colon_is_qualified_name(j) {
					return true
				}
			}
			.double_colon {
				if depth == 0 {
					return true
				}
			}
			.comma {
				if depth == 0 {
					return true
				}
			}
			.eof { return false }
			else {}
		}
	}
	return false
}

// is_slice_literal_body_here detects a standalone Slice literal sitting
// inside a bracket (cursor JUST PAST `[`). Used by parse_bracket to
// recognise the `[2:5]` / `[::-1]` / `[*]` shapes. The
// detection rules mirror `is_slice_postfix_after_binding` but are
// tightened on three counts:
//
//   1. Single-expression bodies (`[3]`) do NOT route to Slice — they
//      stay array literals to preserve `[1, 2, 3]` and `[42]` shapes.
//   2. Multi-axis bodies (top-level `,`) do NOT route to Slice — they
//      stay array literals; multi-axis only appears after a binding
//      postfix.
//   3. The element-head guard rejects `[+ 1 2]` / `[name body…]`.
//
// What DOES route to Slice (returns true):
//   - leading `:` / `::` — open-start range
//   - leading lone `*` followed by `]` — full-axis literal
//   - top-level `:` / `::` between expressions — closed-form range
fn is_slice_literal_body_here(p ProgramParser) bool {
	// Cursor sits ON the first token of the body (just past `[`).
	if p.pos >= p.tokens.len {
		return false
	}
	head := p.tokens[p.pos].kind
	// Leading `:` / `::` — unambiguously a range form.
	if head == .colon || head == .double_colon {
		return true
	}
	// a `$`-headed bracket is unambiguously a call form
	// `[$fn arg…]` (or array `[$x, $y]` when a top-level `,` is present);
	// never a slice literal. Without this guard, `[$cast "42" :int]` is
	// misread as a slice because of the top-level `:` before the atom
	// literal `:int` (the `:` predates the dollar-call dispatch in
	// `parse_bracket`).
	if head == .dollar {
		return false
	}
	// Leading lone `*` followed by `]` — full-axis literal `[*]`. A
	// lone `*` followed by `,` is multi-axis (rejected here). A `*`
	// followed by an operator is the multiplication element head.
	if head == .star {
		next := if p.pos + 1 < p.tokens.len {
			p.tokens[p.pos + 1].kind
		} else {
			ProgramTokenKind.eof
		}
		if next == .rbrack {
			return true
		}
		return false
	}
	// Element-head guard — `[+ 1 2]`, `[name body]`, etc. stay as elements.
	if is_element_head_token(head) {
		return false
	}
	// Scan for top-level `:` / `::` before the matching `]`. Any of
	// these makes the bracket a range-form Slice literal. A top-level
	// `,` or no slice-marker tokens at all routes the bracket to the
	// array-literal arm (single-expression bracket bodies stay arrays
	// of one element so existing code that builds `[42]` keeps working).
	mut depth := 0
	for j := p.pos; j < p.tokens.len; j++ {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[j].kind
		match k {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace { depth++ }
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					return false
				}
				depth--
			}
			.colon {
				// A `prefix:local` qualified-name colon (ident:ident,
				// byte-adjacent) is NOT a slice separator — e.g. the `:` in
				// a CXPath nodetest `//svg:circle`. Without this skip a
				// `[$fn //svg:circle]` call body is misread as a slice
				// literal.
				if depth == 0 && !p.colon_is_qualified_name(j) {
					return true
				}
			}
			.double_colon {
				if depth == 0 {
					return true
				}
			}
			.comma {
				if depth == 0 {
					return false
				}
			}
			.eof { return false }
			else {}
		}
	}
	return false
}

// colon_is_qualified_name reports whether the `.colon` token at index `j` is
// the separator of a `prefix:local` NCName (an ident on each side, all three
// byte-adjacent) rather than a slice-range `:`. CXPath nodetests like
// `svg:circle` use this form; slice ranges (`2:5`, `$a:$b`) do not.
fn (p ProgramParser) colon_is_qualified_name(j int) bool {
	if j == 0 || j + 1 >= p.tokens.len {
		return false
	}
	prev := p.tokens[j - 1]
	col := p.tokens[j]
	nxt := p.tokens[j + 1]
	if prev.kind != .ident || nxt.kind != .ident {
		return false
	}
	return col.pos.offset == prev.pos.offset + prev.text.len
		&& nxt.pos.offset == col.pos.offset + 1
}

// parse_slice_literal_from_inside parses a single-axis Slice literal
// body. Cursor sits just past `[`; the closing `]` is consumed here.
//
// Per multi-axis literals are NOT admitted in standalone
// expression position (they collide with array literals). A surface
// `[1:3, 2:4]` outside a $binding postfix routes to array-literal
// parsing upstream; the comma never reaches here.
fn (mut p ProgramParser) parse_slice_literal_from_inside(start Position) !ProgramNode {
	axis := p.parse_slice_axis()!
	p.expect(.rbrack, "']' closing slice literal")!
	return ProgramSliceLiteral{
		axes: [axis]
		pos:  start
	}
}

// parse_slice_postfix consumes a `$binding[SliceAxes]` postfix per
// BindingPostfix. The cursor is on `[`; the caller has
// already constructed `binding` for the underlying `$NCName(/path)?`.
// Constructs and returns a `ProgramSliceAccess`. The slice axes are
// parsed (single index, range, full); evaluation is deferred to W5c.
fn (mut p ProgramParser) parse_slice_postfix(binding ProgramBinding) !ProgramNode {
	start := p.peek().pos
	p.expect(.lbrack, "'[' opening slice postfix")!
	mut axes := []SliceAxis{}
	for {
		axes << p.parse_slice_axis()!
		if p.peek_kind() == .comma {
			p.advance()
			continue
		}
		break
	}
	p.expect(.rbrack, "']' closing slice postfix")!
	return ProgramSliceAccess{
		binding: binding
		axes:    axes
		pos:     start
	}
}

// parse_slice_axis consumes one axis inside a `SliceAxes` list. The
// cursor is on the first token of the axis (one of `:`, `::`, `*`, or
// an expression token). Returns a `SliceAxis` with the appropriate
// `kind` and bound expressions.
//
// Lexer note: `::` is emitted as a single `double_colon` token (it's
// the CXPath axis separator at the data layer). Inside a
// slice axis we treat `::` as a pair of `:` — first colon ends the
// start segment, second colon enters the step segment.
fn (mut p ProgramParser) parse_slice_axis() !SliceAxis {
	start := p.peek().pos
	// `*` — full-axis marker (only when followed by `]` or `,`; the
	// upstream disambiguator already enforces this, but we re-check here
	// so the axis parser is robust to direct callers).
	if p.peek_kind() == .star {
		next := p.peek_kind_at(1)
		if next == .rbrack || next == .comma {
			p.advance() // consume `*`
			return SliceAxis{ kind: .full, pos: start }
		}
	}
	// Leading `::` — open-start range, second colon already in hand;
	// step segment may follow. Examples: `[::]`, `[::2]`, `[::-1]`.
	if p.peek_kind() == .double_colon {
		p.advance() // consume `::`
		return p.parse_slice_axis_after_second_colon(start, ?ProgramNode(none),
			?ProgramNode(none))!
	}
	// Leading `:` — open-start range with one colon consumed. `[:STOP]`
	// or `[:STOP:STEP]`.
	if p.peek_kind() == .colon {
		p.advance() // consume `:`
		return p.parse_slice_axis_after_first_colon(start, ?ProgramNode(none))!
	}
	// Otherwise parse an expression for `start` (or the lone single
	// index). After the expression, `:` or `::` puts us in range
	// territory; otherwise it's a single-index axis.
	first := p.parse_expr()!
	if p.peek_kind() == .double_colon {
		p.advance() // consume `::`
		return p.parse_slice_axis_after_second_colon(start, ?ProgramNode(first),
			?ProgramNode(none))!
	}
	if p.peek_kind() == .colon {
		p.advance() // consume `:`
		return p.parse_slice_axis_after_first_colon(start, ?ProgramNode(first))!
	}
	return SliceAxis{ kind: .single, start: ?ProgramNode(first), pos: start }
}

// zero_step_literal_pos returns the source position of a slice STEP that is
// the literal integer `0` — the D21 step-of-zero reject. Per the formal
// contract (grammar.ebnf GR-SLICE-STEP-ZERO) a literal `0` step is rejected at
// PARSE time (CXER0100). A computed step (`[::$n]` with $n==0) is not visible
// here and stays the eval-time D21 check (apply_range_slice). Returns `none`
// for any non-literal or non-zero step.
fn zero_step_literal_pos(step ?ProgramNode) ?Position {
	s := step or { return none }
	if s is ProgramLiteral {
		if s.kind == .int_lit && s.int_val() == 0 {
			return s.pos()
		}
	}
	return none
}

// parse_slice_axis_after_first_colon completes a range-form axis after
// the first `:` has already been consumed. `start_expr` carries the
// pre-`:` expression (possibly `none` for `[:STOP]`-style forms).
//
// Grammar inside this helper (with cursor just past the first `:`):
//   ε              → `START:`             — open stop
//   ]              → `START:`             — open stop (alt rep)
//   ,              → `START:`             — open stop in multi-axis
//   EXPR           → `START:STOP`         — closed stop
//   :              → `START::STEP`        — open stop, explicit step
//   ::             → `START::STEP`        — alt lexing of the same
//   EXPR ':' EXPR  → `START:STOP:STEP`
fn (mut p ProgramParser) parse_slice_axis_after_first_colon(start Position, start_expr ?ProgramNode) !SliceAxis {
	// Try to read STOP. Empty STOP is signalled by `]`, `,`, `:`, or `::`.
	mut stop_expr := ?ProgramNode(none)
	k := p.peek_kind()
	if k != .rbrack && k != .comma && k != .colon && k != .double_colon {
		stop_expr = ?ProgramNode(p.parse_expr()!)
	}
	// Optional STEP after the second `:`. Lexer may emit it as either
	// `:` (alone) or `::` (when STOP was absent and the second colon
	// glued to the first); both are normalised here.
	mut step_expr := ?ProgramNode(none)
	k2 := p.peek_kind()
	if k2 == .colon {
		p.advance() // consume second `:`
		k3 := p.peek_kind()
		if k3 != .rbrack && k3 != .comma {
			step_expr = ?ProgramNode(p.parse_expr()!)
		}
	} else if k2 == .double_colon {
		// Reached when STOP was present and the next two colons glued
		// into `::`. By the lexer's longest-match this only happens
		// when STOP is absent — i.e. when we've already consumed the
		// first colon and the lexer saw `::` then. In practice the
		// stop branch above won't have consumed anything, so the
		// double_colon survives here and means "second colon + step
		// is open" — equivalent to `:` with a follow-on step parse.
		p.advance() // consume `::`
		k3 := p.peek_kind()
		if k3 != .rbrack && k3 != .comma {
			step_expr = ?ProgramNode(p.parse_expr()!)
		}
	}
	if zpos := zero_step_literal_pos(step_expr) {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: 'slice step cannot be zero'
			pos:     zpos
		}
	}
	return SliceAxis{
		kind:  .range
		start: start_expr
		stop:  stop_expr
		step:  step_expr
		pos:   start
	}
}

// parse_slice_axis_after_second_colon completes a range-form axis
// after `::` has been consumed (start is optional, stop is implicitly
// `none`). An optional step expression may follow before the closing
// `]` / `,`.
fn (mut p ProgramParser) parse_slice_axis_after_second_colon(start Position, start_expr ?ProgramNode, stop_expr ?ProgramNode) !SliceAxis {
	mut step_expr := ?ProgramNode(none)
	k := p.peek_kind()
	if k != .rbrack && k != .comma {
		step_expr = ?ProgramNode(p.parse_expr()!)
	}
	if zpos := zero_step_literal_pos(step_expr) {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: 'slice step cannot be zero'
			pos:     zpos
		}
	}
	return SliceAxis{
		kind:  .range
		start: start_expr
		stop:  stop_expr
		step:  step_expr
		pos:   start
	}
}

// ── Calls / bare idents ─────────────────────────────────────────────────────

// fold_qualified_name folds a module-qualified call name `prefix/fn`
// (cx-core-code:spec/03-approved/core/code.md §12.1.1) into a single name string. It fires only when
// the `/` and the trailing ident are *byte-adjacent* to the preceding
// ident (no intervening whitespace) — that adjacency is what
// distinguishes the qualified-call surface `math/abs` from a path body
// item like `[cfg /a/b]` (where a space separates the head from `/a`).
// Non-ident heads and non-adjacent `/` return the bare name unchanged.
fn (mut p ProgramParser) fold_qualified_name(name_tok ProgramToken) string {
	if name_tok.kind != .ident {
		return name_tok.text
	}
	if p.peek_kind() != .slash {
		return name_tok.text
	}
	slash := p.peek()
	if slash.pos.offset != name_tok.pos.offset + name_tok.text.len {
		return name_tok.text
	}
	if p.peek_kind_at(1) != .ident {
		return name_tok.text
	}
	fn_tok := p.peek_at(1)
	if fn_tok.pos.offset != slash.pos.offset + 1 {
		return name_tok.text
	}
	p.advance() // '/'
	p.advance() // fn ident
	return '${name_tok.text}/${fn_tok.text}'
}

// fold_qualified_colon_name folds a namespace-qualified element head
// `prefix:local` (lexicon §2 [L11] QName, grammar [7a]) into a single name
// string. It fires only when the `:` and the trailing ident are *byte-
// adjacent* to the head ident (no intervening whitespace) — that adjacency
// is what distinguishes the head qualifier `svg:rect` from a space-separated
// `:rect` atom child (`[svg :rect]`). `current` is the name produced so far
// (after the slash fold); when it differs from the raw head text a slash
// fold already claimed the head, so the colon fold declines. Non-ident heads
// and non-adjacent `:` return `current` unchanged.
fn (mut p ProgramParser) fold_qualified_colon_name(name_tok ProgramToken, current string) string {
	if name_tok.kind != .ident || current != name_tok.text {
		return current
	}
	if p.peek_kind() != .colon {
		return current
	}
	colon := p.peek()
	if colon.pos.offset != name_tok.pos.offset + name_tok.text.len {
		return current
	}
	if p.peek_kind_at(1) != .ident {
		return current
	}
	local := p.peek_at(1)
	if local.pos.offset != colon.pos.offset + 1 {
		return current
	}
	p.advance() // ':'
	p.advance() // local ident
	return '${name_tok.text}:${local.text}'
}

fn (mut p ProgramParser) parse_call_or_ident_value() !ProgramNode {
	name_tok := p.advance()
	// #1361: a bare word carrying the postfix value ascription (`abc::string`,
	// `null::null`) is that typed scalar, as the data reading reads it. A
	// `::` that is NOT followed by a glued known type name is left alone —
	// the CXPath axis spelling (`child::name`) never names a type.
	if tag := p.postfix_ascription_ahead(name_tok) {
		return ascribed_scalar_literal(tag, name_tok.text, name_tok.pos)!
	}
	qname := p.fold_qualified_name(name_tok)
	// GAPS-2 (cx-private#1819 §19): only a `(` TOUCHING the word is the
	// retired paren-call; a word, whitespace, then a sequence literal are two
	// forms (`[?do foo (2, 3)]`), as whitespace separates forms everywhere.
	if p.peek_kind() != .lparen || !p.cur_adjacent_to_prev() {
		// Bare reference — a first-class function VALUE (D1), e.g. a
		// [?pipe] stage name. Never a call.
		return program_call(ProgramCallFields{
			name:         qname
			args:         []
			fallible:     false
			must_succeed: false
			pos:          name_tok.pos
		})
	}
	// `name(args)` is RETIRED everywhere — the former XPath-parity
	// FunctionCall carve-out is gone (code.md §6.3, grammar [132]–[134]
	// retirement); the call surface is head-dispatch `[$name …]`.
	return ParseError{
		message: 'paren-call `${qname}(…)` is retired — there is no paren-call anywhere in the language; write the head-dispatch form `[\$${qname} …]` (code.md §6.3)'
		pos:     p.peek().pos
	}
}

// program_hole_name marks an partial-application hole `_` in
// a call-argument position. Emitted as a sentinel ProgramCall; eval_call
// detects it and builds a partial instead of calling.
// (The paren-call arg parsers that used to live here — parse_call_arg /
// parse_call_arg_labeled / parse_call_after_callee — were removed with
// the paren-call surface itself; `[$fn …]` head-dispatch is the only
// call form, per code.md §6.3.)
pub const program_hole_name = '__cx_hole__'

// program_apply_name marks a call whose head is an EXPRESSION, `[[EXPR] ARG …]`
// (cx-core-code#199, RULED: IDIOM-1): args[0] is the head, the rest the
// arguments; the evaluator applies the head's function value to them, and the
// emitter writes the form back as it was read.
pub const program_apply_name = '__cx_apply__'

// program_spread_name marks the spread of a COMPUTED value `*EXPR` (GAPS-1,
// #1810 §11–§13): a ProgramCall carrying EXPR as its one argument, produced
// wherever a spread is admitted — a call's arguments, an array or sequence
// literal's items, a directive's positional sources. A spread of a bare
// `*$name` keeps the SPREAD-1 node (`ProgramBinding{is_rest: true}`); the
// evaluator expands both by one rule (code.md §6.3).
pub const program_spread_name = '__cx_spread__'

// program_let_destructure_name marks a `[?let]` destructuring clause
// `[= PATTERN value]` (LETD-1, GAPS-1, #1810 §6): a ProgramCall of this name
// among [?let]'s non-last positionals, args [PATTERN, value]. eval_let
// matches the value against the pattern and binds its captures; a miss is
// the single-arm [?match]'s NO_MATCH refusal.
pub const program_let_destructure_name = '__cx_let_destructure__'

// parse_dollar_call_from_inside parses the head-dispatch call
// form `[$fn arg…]`: a path-less `$name` head (the function value to
// apply) followed by zero or more positional argument expressions, closed
// by `]`. The cursor is just past the opening `[`; the leading token is
// `.dollar`. Produces a ProgramCall (explicit_call) so eval_call's
// binding→closure dispatch resolves the bound function value. A trailing
// `?` / `!` postfix carries the same fallible / must-succeed semantics as
// the paren-call form (cx-core-code:spec/03-approved/core/code.md §9.2).
fn (mut p ProgramParser) parse_dollar_call_from_inside(start Position) !ProgramNode {
	head := p.parse_binding_with_path()!
	if head.path().len > 0 {
		return ParseError{
			message: 'call head `[$fn …]` may not carry path steps; bind the value first'
			pos:     head.pos()
		}
	}
	mut args := []ProgramNode{}
	mut arg_labels := []string{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		// Call spread `*$name` ([125h], RULED: SPREAD-1, #1686): a `*` glued to a
		// `$name` contributes the items of that binding's sequence as
		// positional arguments, in place (code.md §6.3). Checked BEFORE the
		// `range` open-end arm: `[$range lo *]`'s `*` is never glued to a `$`.
		if p.at_call_spread() {
			args << p.parse_call_spread()!
			arg_labels << ''
			continue
		}
		// Open-end range bound ([125d]/[125e], C-gen-3): `*` is legal ONLY as
		// the `hi` (2nd positional) argument of `[$range lo *]` — it marks an
		// open-ended/lazy progression. The parser substitutes the `_open_end_`
		// atom sentinel that the range builtin recognizes. `*` in ANY other
		// position (or any other call) falls through to parse_expr and is a
		// parse error (cx-err:CXER0100), per the position restriction.
		if head.name == 'range' && args.len == 1 && p.peek_kind() == .star {
			star := p.advance()
			args << ProgramNode(program_literal(ProgramLiteralFields{
				kind:    .atom_lit
				str_val: '_open_end_'
				pos:     star.pos
			}))
			arg_labels << ''
			continue
		}
		// Partial-application hole: a bare `_` in call-argument position
		// (element form `[$fn … _ …]`) is the placeholder, matching the
		// paren-call form's parse_call_arg reading.
		if p.peek_kind() == .ident && p.peek().text == '_' {
			hpos := p.advance().pos
			args << ProgramNode(program_call(ProgramCallFields{ name: program_hole_name, args: [], explicit_call: false, pos: hpos }))
			arg_labels << ''
			continue
		}
		// Named argument `name=value` ([125c]): an ident immediately
		// followed by `=` binds the named (keyword) parameter [153c].
		if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
			arg_name_tok := p.advance()
			p.advance() // '='
			// #923: a bare RUN named-arg value re-reads as the expression
			// the pre-run grammar saw (bare_run_expr_value).
			if p.peek_kind() == .bare_value {
				args << bare_run_expr_value(p.advance(), p.source)
			} else {
				args << p.parse_expr()!
			}
			arg_labels << arg_name_tok.text
		} else {
			args << p.parse_expr()!
			arg_labels << ''
		}
	}
	p.expect(.rbrack, "']' (closing call)")!
	mut fallible := false
	mut must_succeed := false
	match p.peek_kind() {
		.qmark { fallible = true; p.advance() }
		.bang { must_succeed = true; p.advance() }
		else {}
	}
	// Call-result postfix steps (RULED CRS-1, grammar [125]): a
	// byte-adjacent [135a] step run after the closing `]` (or `?`/`!`)
	// applies to the call RESULT — `[$first $h]@v` — via the SAME shared
	// step loop the binding read uses (BP-1 axis refusals included). The
	// adjacency gate inside parse_postfix_path_steps keeps a whitespace-
	// separated `/…` / `@…` a separate operand, exactly as for bindings.
	path := p.parse_postfix_path_steps()!
	return program_call(ProgramCallFields{
		name:          head.name
		args:          args
		arg_labels:    arg_labels
		fallible:      fallible
		must_succeed:  must_succeed
		explicit_call: true
		path:          path
		pos:           start
	})
}

// is_qualified_call_head reports whether the cursor (just past `[`) is at a
// byte-adjacent module-qualified call head `prefix/fn …` — i.e. an ident
// immediately followed (no whitespace) by `/` and another ident. This is
// the same adjacency test `fold_qualified_name` applies; it is read-only
// (no token consumed).
fn (p ProgramParser) is_qualified_call_head() bool {
	if p.peek_kind() != .ident {
		return false
	}
	prefix := p.peek()
	if p.peek_kind_at(1) != .slash {
		return false
	}
	slash := p.peek_at(1)
	if slash.pos.offset != prefix.pos.offset + prefix.text.len {
		return false
	}
	if p.peek_kind_at(2) != .ident {
		return false
	}
	fn_tok := p.peek_at(2)
	return fn_tok.pos.offset == slash.pos.offset + 1
}

// parse_qualified_call_from_inside parses the head-dispatch
// qualified call `[prefix/fn arg…]` (cx-core-code:spec/03-approved/core/code.md §12.1.1): the folded
// `prefix/fn` name followed by zero or more positional argument
// expressions, closed by `]`, with an optional `?` / `!` postfix. Produces
// a ProgramCall (explicit_call) — the same node the `prefix/fn(args)` paren
// surface produces, so eval is unchanged. Positional-only (named call args
// stay on the paren form during dual-accept).
fn (mut p ProgramParser) parse_qualified_call_from_inside(start Position) !ProgramNode {
	name_tok := p.advance()
	head_name := p.fold_qualified_name(name_tok)
	mut args := []ProgramNode{}
	mut arg_labels := []string{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		// Call spread `*$name` ([125h], RULED: SPREAD-1, #1686): a `*` glued to a
		// `$name` contributes the items of that binding's sequence as
		// positional arguments, in place (code.md §6.3). Checked BEFORE the
		// `range` open-end arm: `[$range lo *]`'s `*` is never glued to a `$`.
		if p.at_call_spread() {
			args << p.parse_call_spread()!
			arg_labels << ''
			continue
		}
		// Partial-application hole `_` (element form), as above.
		if p.peek_kind() == .ident && p.peek().text == '_' {
			hpos := p.advance().pos
			args << ProgramNode(program_call(ProgramCallFields{ name: program_hole_name, args: [], explicit_call: false, pos: hpos }))
			arg_labels << ''
			continue
		}
		// Named argument `name=value` ([125c]): an ident immediately
		// followed by `=` binds the named (keyword) parameter [153c].
		if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
			arg_name_tok := p.advance()
			p.advance() // '='
			// #923: a bare RUN named-arg value re-reads as the expression
			// the pre-run grammar saw (bare_run_expr_value).
			if p.peek_kind() == .bare_value {
				args << bare_run_expr_value(p.advance(), p.source)
			} else {
				args << p.parse_expr()!
			}
			arg_labels << arg_name_tok.text
		} else {
			args << p.parse_expr()!
			arg_labels << ''
		}
	}
	p.expect(.rbrack, "']' (closing call)")!
	mut fallible := false
	mut must_succeed := false
	match p.peek_kind() {
		.qmark { fallible = true; p.advance() }
		.bang { must_succeed = true; p.advance() }
		else {}
	}
	// Call-result postfix steps (RULED CRS-1) — the qualified-call form
	// shares the [125] postfix; see parse_dollar_call_from_inside.
	path := p.parse_postfix_path_steps()!
	return program_call(ProgramCallFields{
		name:          head_name
		args:          args
		arg_labels:    arg_labels
		fallible:      fallible
		must_succeed:  must_succeed
		explicit_call: true
		path:          path
		pos:           start
	})
}

// ── Bracket disambiguation (element / array / pattern) ──────────────────────

enum BracketMode {
	expression  // [...] is element or array literal
	pattern     // [...] is a pattern (parses head + attrs + body)
}

// parse_bracket disambiguates `[…]` based on context + token lookahead:
//
//   pattern mode  → always parses as a ProgramPattern.
//   expression mode + first inner token is one of {dollar, star,
//                    double_star, colon_typeguard} → parses as
//                    ProgramPattern (rare-but-legal: top-level pattern
//                    outside [?match] is a value).
//   expression mode + commas before closing ] → array_lit.
//   expression mode + ident head + body items → cx_element (CX literal).
//   expression mode + empty []                  → array_lit (empty array).
fn (mut p ProgramParser) parse_bracket(mode BracketMode) !ProgramNode {
	start := p.peek().pos
	p.expect(.lbrack, "'['")!
	if mode == .pattern {
		return p.parse_pattern_body_from_inside(start)!
	}
	// Empty []
	if p.peek_kind() == .rbrack {
		p.advance()
		// PS-1: even the empty array's bracket takes a glued step run —
		// one rule, no carve-outs (kind-driven at eval: yields empty).
		return p.attach_postfix_result_steps(ProgramNode(program_literal(ProgramLiteralFields{
			kind:  .array_lit
			items: []
			pos:   start
		})))!
	}
	// #1550 / [L83]-2 + [L83]-2a — A HEADLESS BRACKET WHOSE FIRST TOKEN IS A
	// BARE PROSE RUN IS A ONE-ITEM ARRAY HOLDING THAT PROSE.
	//
	// `[— x]` is not an element named `—`: [L83]-2 says a first token that is
	// not a NAME opens an ARRAY LITERAL, and [L83]-2a says "any bareword keeps
	// the body prose", so the data reading answers the 1-item array `['— x']`
	// (measured). Admitting the character into the bareword alphabet (#1550)
	// must not make it an element HEAD — the guard is this arm, not a refusal.
	if p.peek_kind() == .bare_value && !p.contains_top_level_comma_before_rbrack() {
		if n := p.headless_prose_run_span() {
			return p.attach_postfix_result_steps(p.parse_headless_prose_run(start, n)!)!
		}
	}
	// first-class Slice literal. A bracketed body with
	// unambiguously slice-shape (leading `:` / `::`, leading lone `*`,
	// or a top-level `:` between expressions) is a standalone Slice
	// value, not an element / array / pattern. The element-head guard
	// (ident or arithmetic head) is checked inside
	// `is_slice_literal_body_here` so `[+ 1 2]` stays an element.
	//
	// Multi-axis slice literals (`[1:3, 2:4]` standalone) are NOT
	// admitted here — top-level `,` routes to the array-literal arm
	// below. Multi-axis only appears after a `$binding` postfix
	// (ProgramSliceAccess),.
	// #1564: the comment above states the rule — "top-level `,` routes to the
	// array-literal arm below" — and the guard for it was missing, so a
	// bracketed comma ARRAY whose first item is slice-shaped or atom-shaped
	// (`[:S002, :S004, :S003]`, the `expect-codes` row of
	// conformance/schema_validate.cxd) was read as a SLICE literal and refused
	// at the comma, while the data reading answers the array. [L83]-2 is
	// explicit: a first token that is NOT a Name opens an ARRAY LITERAL whose
	// items are comma-separated. One top-level comma decides it.
	if is_slice_literal_body_here(p) && !p.contains_top_level_comma_before_rbrack() {
		// PS-1: the slice literal is a bracketed value form — its closing
		// `]` takes the same glued step run as every other.
		return p.attach_postfix_result_steps(p.parse_slice_literal_from_inside(start)!)!
	}
	// Pattern-shape leading tokens (only in expression mode if the
	// leading token is unambiguously a pattern marker — $, **, or
	// :Type. Lone `*` is pattern-only in pattern context; in
	// expression context it's the multiplication-element head.)
	//
	// disambiguation refinement: `[$x, ...]` with a
	// top-level comma is an array literal whose first item is the
	// binding `$x`, not a pattern. Patterns use juxtaposition (no
	// commas); the comma disambiguates the two surfaces.
	k0 := p.peek_kind()
	// GAPS-1 (#1810 §11): `[*$xs, $y]` — a top-level comma makes a `*`-led
	// bracket an ARRAY whose first item is a spread, never the `*`
	// operator's element form (an operator form takes no commas).
	if k0 == .star && p.at_call_spread() && p.contains_top_level_comma_before_rbrack() {
		return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
	}
	// GAPS-1 (#1810 §10): `null` in the first slot is the NULL SCALAR, as
	// `true` and `false` are — `[null, null, 3]` (JSON's shape) and `[null]`
	// are arrays of null, never an element named `null` or the ambiguous
	// bare-array refusal (gap-160-null-first-in-array).
	if k0 == .ident && p.peek().text == 'null' && p.peek_kind_at(1) in [ProgramTokenKind.comma, .rbrack] {
		return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
	}
	if k0 == .dollar {
		// head-dispatch: a `$name`-headed bracket in expression
		// position is a CALL — apply the bound function value to the
		// positional arguments: `[$fn a b]`. A top-level comma still marks
		// an array literal whose first item is the binding (`[$x, $y]`),
		if p.contains_top_level_comma_before_rbrack() {
			// PS-1: an array literal regardless of its first item's shape.
			return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
		}
		return p.parse_dollar_call_from_inside(start)!
	}
	if k0 == .double_star {
		if !p.contains_top_level_comma_before_rbrack() {
			return p.parse_pattern_body_from_inside(start)!
		}
		// Comma present → array literal containing binding/expr items.
		// PS-1: array literals take the glued postfix step run.
		return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
	}
	if k0 == .colon && p.peek_kind_at(1) == .ident {
		// …and the same for the atom/`:Type` pattern arm (#1564): a pattern
		// uses juxtaposition and never commas, so a top-level comma is the
		// array literal, not a pattern.
		if p.contains_top_level_comma_before_rbrack() {
			return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
		}
		return p.parse_pattern_body_from_inside(start)!
	}
	// The legacy dynamic element-name micro-syntax `[(:atom EXPR) …]` is
	// RETIRED (cx-core-code:spec/03-approved/core/code.md §6.4.1): the sole
	// computed-name surface is now the `[?element NAME-EXPR …]` directive
	// (parse_computed_element_body, dispatched from parse_directive). A
	// leading `(:atom …)` head now falls through to the array/sequence parse
	// and errors as a structural misuse — no dual-accept.
	// Element vs array disambiguation based on the first token shape:
	//   ident or operator → cx-element with that name
	//   '[' (nested array/element)
	//   '(' / '{' (sequence / map literal)
	//   any literal token → array
	// head-dispatch (cx-core-code:spec/03-approved/core/code.md §12.1.1): a bracket whose head
	// is a *byte-adjacent* module-qualified name `[prefix/fn …]` is a CALL
	// (the element-form counterpart of the `prefix/fn(args)` paren surface),
	// not a data element. The byte-adjacency rule (no space between
	// `prefix`, `/`, and `fn`) is what distinguishes the qualified-call head
	// from a path body item like `[cfg /a/b]` — see `fold_qualified_name`.
	if p.is_qualified_call_head() {
		return p.parse_qualified_call_from_inside(start)!
	}
	// RULED: KWARR-1 (cx-core-data#25) — [L83] amended: a keyword literal
	// followed by `,` is an ARRAY literal. `true` / `false` are bool tokens and
	// already take the array lane below; `null` is an ident to this lexer, so it
	// is claimed here before the element lane refuses it as a bare bareword
	// array. `[null]` and `[null x]` stay elements.
	if k0 == .ident && p.peek().text == 'null' && p.peek_kind_at(1) == .comma {
		return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
	}
	if is_element_head_token(k0) {
		// Element-shape head; the cx-element parser reads the body —
		// ws-separated expressions, or the §9 [L25c] ONE-ARRAY body when a
		// top-level comma is present (#1541).
		//
		// PS-1 (#886): element literals AND operator forms (`[+ …]` —
		// operator heads are element-shaped) take the glued postfix
		// step run on their closing `]`.
		return p.attach_postfix_result_steps(ProgramNode(p.parse_cx_element_from_inside(start)!))!
	}
	// Heuristic: scan ahead for an unenclosed comma before the closing
	// `]`. Commas inside nested brackets/parens/braces don't count.
	// PS-1: array literals take the glued postfix step run.
	if p.contains_top_level_comma_before_rbrack() {
		return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
	}
	// cx-core-code#199 (RULED: IDIOM-1): `[[EXPR] ARG …]` — a bracket whose
	// first item is itself a bracket form (a call, an element or operator
	// form, a directive such as `[?fn …]`), followed by more items and no
	// top-level comma, is a CALL whose head is that expression's value. (A
	// one-item `[[x]]` stays the one-element array; the two-item form was a
	// parse error before.)
	if k0 == .lbrack || k0 == .ldirective || k0 == .directive_name {
		save := p.pos
		head_expr := p.parse_expr()!
		if p.peek_kind() != .rbrack && p.peek_kind() != .eof {
			return p.parse_apply_call_from_head(start, head_expr)!
		}
		p.pos = save
	}
	// Single-item bracket with non-element-head first token:
	// treat as a one-element array.
	return p.attach_postfix_result_steps(p.parse_array_or_element_with_commas(start)!)!
}

// parse_apply_call_from_head reads the arguments of `[[EXPR] ARG …]` after its
// head (cx-core-code#199) as `[$fn ARG …]` reads them — spreads, holes and
// `name=value` arguments — and answers the call with the head as args[0].
fn (mut p ProgramParser) parse_apply_call_from_head(start Position, head ProgramNode) !ProgramNode {
	mut args := [head]
	mut arg_labels := ['']
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		if p.at_call_spread() {
			args << p.parse_call_spread()!
			arg_labels << ''
			continue
		}
		if p.peek_kind() == .ident && p.peek().text == '_' {
			hpos := p.advance().pos
			args << ProgramNode(program_call(ProgramCallFields{ name: program_hole_name, args: [], explicit_call: false, pos: hpos }))
			arg_labels << ''
			continue
		}
		if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
			arg_name_tok := p.advance()
			p.advance() // '='
			if p.peek_kind() == .bare_value {
				args << bare_run_expr_value(p.advance(), p.source)
			} else {
				args << p.parse_expr()!
			}
			arg_labels << arg_name_tok.text
		} else {
			args << p.parse_expr()!
			arg_labels << ''
		}
	}
	p.expect(.rbrack, "']' (closing call)")!
	mut fallible := false
	mut must_succeed := false
	match p.peek_kind() {
		.qmark { fallible = true; p.advance() }
		.bang { must_succeed = true; p.advance() }
		else {}
	}
	path := p.parse_postfix_path_steps()!
	return program_call(ProgramCallFields{
		name:          program_apply_name
		args:          args
		arg_labels:    arg_labels
		explicit_call: true
		fallible:      fallible
		must_succeed:  must_succeed
		path:          path
		pos:           start
	})
}

// is_element_head_token reports whether a token kind is admissible as
// the head (first token) of a `[name body...]` element literal. Names
// are idents or arithmetic / comparison operators per the CX program surface
// (cx-core-code:spec/03-approved/core/code.md §8 worked examples use `[+ $a $b]`, `[* $x 2]`,
// `[> $x 2]` — operator-as-head element form).
fn is_element_head_token(k ProgramTokenKind) bool {
	return k == .ident || k == .star || k == .plus || k == .minus
	   || k == .slash || k == .percent || k == .eq || k == .neq
	   || k == .lt || k == .le || k == .gt || k == .ge
	   || k == .tilde
}

// program_lookahead_tokens is the #1648 WORK METER: the number of tokens (or
// source bytes) every FORWARD LOOKAHEAD of the program reader has read,
// process-wide — the §9 [L25c] top-level-comma scan below, and since
// cx-core-data#34 every other loop that reads ahead of the cursor (the slice,
// comma-slot, prose, attribute, dollar and table scans, the bare-run and word
// readers) and the data-reader scans the ATTRB-1 / PROSE-1 oracles ask
// (flat_comma_array_body_at, typed_list_body_at, data_prose_body's skim), so a
// per-item call of ANY of them is a count the fixture sees (RULED: STREAM-1). It is counted
// ONLY in a `v test` build (`$if test`, the C define _VTEST) — a shipped
// binary never writes it (the shipped scan counts nothing). The linearity
// fixture (program_fmt_guard_test.v, test_1648_*) zeroes it, parses 1,000 and
// 8,000 records and asserts 8x the records read at most 8x the tokens (plus a
// constant): a count, so the bound does not move with the box's load the way
// the wall-time ratio it replaces did under the post-merge `make -k -j28` run.
// Declared in the block form without an initializer (numeric_exact.v's note).
__global (
	program_lookahead_tokens u64
)

// data_run_visits is the WORK METER of a long value (https://github.com/cx-home/cx-platform-fabric/issues/33,
// DESIGN-33 slice A): the number of times a per-byte loop of the data reader reads a byte of its
// input — the UTF-8 check, the head's attribute-count hint and its speculative name read, the two
// body pre-scans and the child spans they skip, the postfix-type scan, the run's end, the cursor's
// line and column, the byte-order-mark check, auto-typing — process-wide. data_run_copies counts
// beside it the bytes of a run copied or compared whole (the run onto the text stack, the run's
// string, a quoted value's string). Both are counted ONLY in a `v test` build (`$if test`), as
// program_lookahead_tokens is: a shipped binary never writes them. parse_long_run_budget_test.v
// reads them a byte of a long run. Declared here, in a file the module's
// `@[has_globals]` covers, beside program_lookahead_tokens.
__global (
	data_run_visits u64
	data_run_copies u64
)

// contains_top_level_comma_before_rbrack scans from the current
// position (just past `[`) and looks for a top-level `,` before the
// matching `]`. Stops at EOF.
fn (p ProgramParser) contains_top_level_comma_before_rbrack() bool {
	mut depth := 0
	mut i := p.pos
	mut found := false
	for i < p.tokens.len {
		k := p.tokens[i].kind
		match k {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace { depth++ }
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					break
				}
				depth--
			}
			.comma {
				if depth == 0 {
					found = true
					break
				}
			}
			.eof { break }
			else {}
		}
		i++
	}
	$if test {
		program_lookahead_tokens += u64(i - p.pos + 1)
	}
	return found
}

// parse_array_or_element_with_commas handles a comma-bearing bracket
// body. Per spec/03-approved/formal/grammar.ebnf [56b], `[a, b, c]` is an array literal;
// every CX code value is parseable as such.
fn (mut p ProgramParser) parse_array_or_element_with_commas(start Position) !ProgramNode {
	mut items := []ProgramNode{}
	items << p.parse_array_item()!
	for p.peek_kind() == .comma {
		p.advance()
		// Trailing-comma tolerance: `[a, b,]` is permitted (the
		// trailing-comma form marks ambiguous-shape
		// arrays); parse_expr would error on `]`, so we check.
		if p.peek_kind() == .rbrack {
			break
		}
		items << p.parse_array_item()!
	}
	p.expect(.rbrack, "']'")!
	return program_literal(ProgramLiteralFields{
		kind:  .array_lit
		items: items
		pos:   start
	})
}

// parse_array_item reads one item of an array literal: a spread `*$xs` /
// `*EXPR` (GAPS-1, #1810 §11: `[$d, *$rest]` builds an array around another
// sequence's items, as a call spreads its arguments), or else the expression.
fn (mut p ProgramParser) parse_array_item() !ProgramNode {
	if p.at_call_spread() {
		return p.parse_call_spread()!
	}
	return p.parse_expr()!
}

// bare_attr_value_literal builds the value node for a BARE (unquoted,
// non-paren) attribute value `name=VALUE`. Per lexicon §10 / [L25a] a bare
// attribute value auto-types via the scalar priority: `null` → the null
// scalar (not the string "null"); every other bareword stays a string
// (homoiconicity — `name=pizza` is the string "pizza", never a zero-arg
// call). int/float/bool/date/datetime arrive as their own literal tokens and
// never reach this ident path. (true/false are bool_lit tokens.)
fn bare_attr_value_literal(ident_tok ProgramToken) ProgramNode {
	if ident_tok.text == 'null' {
		return program_call(ProgramCallFields{
			name:          'null'
			args:          []
			explicit_call: false
			pos:           ident_tok.pos
		})
	}
	return program_literal(ProgramLiteralFields{
		kind:    .string_lit
		str_val: ident_tok.text
		pos:     ident_tok.pos
	})
}

// fold_bare_attr_value reads a bare (unquoted) attribute value that begins
// at `first` (an ident the caller has already advanced). Per lexicon §10
// [L70] a BareValue admits `:` (`xmlns=urn:example`, `kind=svg:rect`), so a
// byte-adjacent `:local` QName tail (one or more segments) is FOLDED into a
// single string value rather than being re-read as a separate `:atom` body
// item — the latter was the cxparse Class-D D1 split. The leading `null`
// keyword still yields the null scalar (homoiconic bare-value rule), since a
// lone `null` has no colon tail to fold.
//
// A scheme-shaped tail (ident ':' '//', byte-adjacent) is folded too, to the
// end of the DATA BareValue run: an attribute value that carries no sigil is
// the data ring's string (RULED: ATTRU-1, #1578), so `href=https://x.com/a/b`
// is the URL. The lexer's attr-value run already hands every glued `name=`
// value over as one bare run; this arm is the same reading for a value that
// reaches here as tokens. The quote-the-value refusal it replaces is retired
// with the CXPath attr lane it guarded.
fn (mut p ProgramParser) fold_bare_attr_value(attr_name string, first ProgramToken) !ProgramNode {
	mut text := first.text
	mut end_off := first.pos.offset + first.text.len
	// Byte-adjacency (next offset == running end) proves there was no
	// whitespace between tokens, i.e. they are one BareValue run.
	for p.peek_kind() == .colon && p.peek().pos.offset == end_off
		&& p.peek_kind_at(1) == .ident
		&& p.peek_at(1).pos.offset == p.peek().pos.offset + 1 {
		p.advance() // ':'
		local := p.advance()
		text = '${text}:${local.text}'
		end_off = local.pos.offset + local.text.len
	}
	if p.peek_kind() == .colon && p.peek().pos.offset == end_off
		&& p.peek_kind_at(1) == .double_slash
		&& p.peek_at(1).pos.offset == p.peek().pos.offset + 1 {
		run := p.bare_value_run_text(first.pos.offset, text)
		run_end := first.pos.offset + run.len
		for p.peek_kind() != .eof && p.peek().pos.offset < run_end {
			p.advance()
		}
		return program_literal(ProgramLiteralFields{
			kind:    .string_lit
			str_val: run
			src:     run
			pos:     first.pos
		})
	}
	if text == first.text {
		return bare_attr_value_literal(first)
	}
	return program_literal(ProgramLiteralFields{
		kind:    .string_lit
		str_val: text
		pos:     first.pos
	})
}

// bare_value_run_text recovers the full DATA-grammar BareValue run
// ([L70]: up to whitespace / '[' / ']' / '=' / quote) starting at
// `start_off`, so a scheme-shaped attribute value folds to exactly the
// string the data reading carries. Falls back to the tokens already folded when the
// parser was constructed without source (legacy token-only callers).
fn (p &ProgramParser) bare_value_run_text(start_off int, fallback string) string {
	if start_off < 0 || start_off >= p.source.len {
		return fallback
	}
	mut end := start_off
	for end < p.source.len {
		$if test { program_lookahead_tokens++ }
		c := p.source[end]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `[` || c == `]`
			|| c == `=` || c == `'` || c == `"` {
			break
		}
		end++
	}
	return p.source[start_off..end]
}

// parse_cx_element_from_inside parses `[name body…]` as a CX literal
// element. The cursor is just past the opening `[`; the leading
// token MUST be an ident (the element name). Element bodies admit
// the labeled-slot form `:label value` per ast.v ProgramLiteral.slots —
// labeled slots and positional body items may interleave; the AST
// stores them in separate `slots` and `items` lists, preserving
// source order within each list.
fn (mut p ProgramParser) parse_cx_element_from_inside(start Position) !ProgramLiteral {
	if !is_element_head_token(p.peek_kind()) {
		return ParseError{
			message: "expected element name, got '${p.peek().text}'"
			pos:     p.peek().pos
		}
	}
	// [125f] OperatorForm vs [50] Element: an OpHead ([125g]) opens an
	// OPERATOR form, whose arguments are [125a] ProgramArgs and therefore
	// admit the [125b] Hole `_` — exactly as a [125] call's arguments do.
	// An ident head that is not a reserved operator WORD opens an ordinary
	// element literal, where a bare `_` stays the data bareword it has
	// always been (`[foo _ 1]` is untouched data). Captured BEFORE the head
	// is consumed because the discriminator is the head TOKEN KIND: every
	// non-ident element-head token is a glyph operator ([125g]'s twelve
	// symbolic heads), so the alphabet is not re-spelled here (#976).
	is_op_form := p.peek_kind() != .ident || p.peek().text in reserved_word_operator_heads
	name_tok := p.advance()
	// Fold a module-qualified call head `[prefix/fn …]` (spec §12.1.1)
	// into a single name when `/fn` is byte-adjacent (no space) — the
	// element-call counterpart of the `prefix/fn(args)` form.
	mut head_name := p.fold_qualified_name(name_tok)
	// Namespace-qualified head `prefix:local` ([L11]/[7a]) — fold a byte-
	// adjacent `:local` into the head (not an atom child).
	head_name = p.fold_qualified_colon_name(name_tok, head_name)
	// The `cx:` namespace is reserved for the serializer's canonical image
	// and may not be authored — the SAME refusal the data reader raises,
	// through the SAME authority (#820, RULED: 820-1a). Enforced HERE, at
	// construction, rather than at emit: a refusal on the way out would let
	// the bad node exist and be operated on first, and would point the
	// diagnostic at the emit site instead of at the name the author wrote.
	//
	// Without this the program reader constructed `[cx:x 1]` happily and
	// emitted a document the data reader then refused to read back — output
	// failing its own re-parse, the #704 class, reached through a door
	// beside the wall.
	if msg := reserved_prefix_refusal(head_name) {
		return ParseError{
			message: msg
			pos:     name_tok.pos
		}
	}
	// Glued head TypeAnnotation `::T` / `::T[]` / `::[]` (lexicon §7 [L50],
	// §9 [L25d]). Must be byte-adjacent to the head (no space before `::`).
	mut head_dt := ''
	if p.peek_kind() == .double_colon
	   && p.peek().pos.offset == name_tok.pos.offset + name_tok.text.len {
		head_dt = p.read_head_type_annotation()!
	}
	// `:table` block — a DATA-only construct with its own header grammar
	// (`[col::T col::T …]`) that the program-expression grammar has no
	// production for (the second `col::T` errors as `::` in expression
	// position). When this element IS a TableBlock — either the head is
	// `table` glued to its header `[` (`[table[…] …]`) or the body opens with
	// the `[table[` clause-child (`[users [table[…]] …]`) — re-parse the
	// element's full source span with the proven data reader and carry the
	// result as a `node_lit` (the same DATA↔PROGRAM seam used for `[#…#]` /
	// `&…;` / `[!…]`). Eval returns the parsed Element (with its TableData)
	// verbatim, so a pure-data table evaluates to itself.
	if p.source.len > 0 && p.at_table_block_body(head_name, name_tok) {
		return p.reparse_table_element_as_node(start)!
	}
	body := p.parse_element_body(start, is_op_form, head_dt, true)!
	if tl := body.table {
		return tl
	}
	p.expect(.rbrack, "']' (closing element)")!
	return program_literal(ProgramLiteralFields{
		kind:       .cx_element
		name:       head_name
		items:      body.items
		slots:      body.slots
		attrs:      body.attrs
		prose_body: body.prose
		pos:        start
		x: program_literal_x(ProgramLiteralX{data_type: head_dt})
	})
}

// ElementBody is what parse_element_body read: the items, labeled slots and
// attributes of an element literal's body, whether the items are the data
// reading of a PROSE body, and — when the body turned out to be the tabular
// form — the whole element re-read by the data reader.
struct ElementBody {
	items []ProgramNode
	slots []ProgramSlot
	attrs []ProgramAttr
	prose bool
	table ?ProgramLiteral
}

// parse_element_body reads an element literal's body from the cursor (past the
// head) to its closing `]`, which it leaves for the caller. One body grammar
// for the static `[NAME …]` element and the computed `[?element NAME-EXPR …]`
// (code.md §6.4.2: "the body grammar is identical"): attributes, the ATTRB-1
// data reading of a `name=value` after body content, PROSE-1's data reading of
// a prose body, §9 [L25c]'s comma body, and expression items. `tabular` admits
// the `[table[` clause (a computed element has no static span to re-read).
fn (mut p ProgramParser) parse_element_body(start Position, is_op_form bool, head_dt string, tabular bool) !ElementBody {
	mut items := []ProgramNode{}
	mut slots := []ProgramSlot{}
	mut attrs := []ProgramAttr{}
	mut prose_body := false // the body is the data reading of a prose body (PROSE-1)
	mut comma_body_ruled_out := false // §9 [L25c] answered `no comma` for this body (#1648)
	mut late_attr_asked := false // ATTRB-1 asked once per body, at its first body item
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		// #478: ElementMeta precedes the TableBlock — grammar [29]/[50] put
		// the `[table[` clause AFTER the attribute run
		// (`[users region=west [table[…]] …]`), so the head-position check
		// above cannot see it. Re-check at the first NON-attribute body
		// token: if only attributes have been consumed so far and the
		// cursor sits on the `[table[` clause-child opener, the element is
		// the tabular form — delegate the whole span to the data reader
		// (which attaches the attrs and rejects a conflicting glued `::T`).
		// A DYNAMIC attribute value (binding / call / paren expr) cannot
		// ride the data reading — reject it loudly rather than silently
		// literalizing `$x` (the tabular form is data-only; rows have no
		// expression production either).
		if p.source.len > 0 && items.len == 0 && p.at_table_clause_opener() && tabular {
			for a in attrs {
				if !program_attr_is_scalar_literal(a.value) {
					return ParseError{
						message: 'attribute `${a.name}` on a `[table[…]]` element literal must be a scalar literal — the tabular form is data-only (grammar [29]/[50], #478)'
						pos:     start
					}
				}
			}
			return ElementBody{
				table: p.reparse_table_element_as_node(start)!
			}
		}
		// [125b] Hole in operator-form argument position (#1137 / FE-1): a
		// bare `_` defers that operand, so the form yields a partial function
		// value instead of evaluating — `[+ _ 1]` is the unary partial,
		// `[+ _ _]` the binary operator value. Same reading, same sentinel,
		// and the same precedence over the `_` VALUE reference that the [125]
		// call-argument parsers already apply (see parse_dollar_call_from_inside):
		// one rule for `_` in argument position, whatever the head.
		if is_op_form && p.peek_kind() == .ident && p.peek().text == '_' {
			hpos := p.advance().pos
			items << ProgramNode(program_call(ProgramCallFields{
				name:          program_hole_name
				args:          []
				explicit_call: false
				pos:           hpos
			}))
			continue
		}
		// RULED: ATTRB-1 (cx-core-data#26 shape 1) — GRAMMAR [50] GOVERNS A BODY
		// THAT CARRIES NO `$` VALUE.
		//
		// `Element ::= '[' Name (S ElementMeta)* S? Body? ']'` puts every
		// attribute BEFORE the body, so the data reader reads a `name=value`
		// after body content as body text — in a comma body, part of its slot:
		// `[x 1 2 3 a=4, 5]` is `[x ['1 2 3 a=4', 5]]`. code.md §6.4.1's
		// interleave read the same bytes as `[x a='4,' 1 2 3 5]` (lexicon §10's
		// comma glued into the attribute value), so a document writing `k=v`
		// inside prose or a comma list gained attributes in the program reading
		// and `cx fmt` rewrote its value. The interleave is narrowed to a
		// body that carries a `$` value at its own level — a binding, a hole, a
		// late `k=$v`, or a `[$…]` call (a leading attribute's value is not the
		// body's) — so `[li $x class=$c]` keeps working; every
		// other body with a `name=value` after its first body item takes the
		// data reading, asked of the data reader (the [L25c] comma lane, or the
		// PROSE-1 oracle with its one-word exit lifted: `[x [y] a=4]` is the
		// child and the text ' a=4', never the attribute). Asked once, at the
		// first body item, after the leading attributes the data reading reads
		// first too.
		if !late_attr_asked && items.len == 0 && slots.len == 0 && !is_op_form
			&& p.source.len > 0 && !p.at_element_attr_clause() {
			late_attr_asked = true
			if p.body_has_own_level_eq() && !p.body_carries_dollar_value() {
				if arr := p.comma_body_by_data_oracle(start) {
					if head_dt.ends_with('[]') && arr is ProgramLiteral && arr.kind == .array_lit {
						items << arr.items() // [L25d], as the comma branch below
					} else {
						items << arr
					}
					break
				}
				if pr := p.prose_body_by_data_oracle(head_dt != '', true) {
					items << pr.items
					prose_body = pr.prose
					break
				}
			}
		}
		// §9 [L25c]: a top-level comma makes the WHOLE body one array, so a body
		// that OPENS with an atom asks the comma question before the atom is
		// taken as an item — `[x :b 'a', 3]` is the array [(':b ', a), 3] in
		// both readers, never the atom and the array ['a', 3]
		// (cx-core-data#32; RULED: SLOT-1, STREAM-1)
		if !comma_body_ruled_out && items.len == 0 && slots.len == 0 && !is_op_form
			&& p.peek_kind() == .colon && p.peek_kind_at(1) == .ident {
			if p.contains_top_level_comma_before_rbrack() {
				arr := p.parse_l25c_comma_body(start)!
				if head_dt.ends_with('[]') && arr is ProgramLiteral && arr.kind == .array_lit {
					items << arr.items()
				} else {
					items << arr
				}
				break
			}
			comma_body_ruled_out = true
		}
		if p.peek_kind() == .colon && p.peek_kind_at(1) == .ident {
			// A `:NAME` token in element-literal body position is ALWAYS an
			// atom literal — a positional body item (`[cast $p :int]`,
			// `[= :ok "ok"]`, `[err :code "x"]` → atoms `:code` + string).
			// The retired `:label value` element-literal slot surface (e.g.
			// `[err :code "x"]` read as a `code`-labeled slot) was RETIRED in
			// the surface cutover (D014): element construction uses
			// attributes (`code="x"`) and positional body only — no colon
			// slots. No dual-accept; the slot reshape is gone.
			atom := p.parse_atom_literal()!
			items << ProgramNode(atom)
			continue
		}
		// Typed element-construction attribute `name::T=value` (D3;
		// lexicon §7 [L50]; grammar [55]) — the attribute ascription the
		// DATA reading has always had; the program element literal shares
		// the production (#466). Claimed only when the FULL glued shape is
		// ahead (name byte-adjacent to `::`, annotation, byte-adjacent
		// `=`); a bare `name::T` with no `=` is NOT an attribute (the data
		// reader hands it to the body — e.g. schema `[attr id::string …]`
		// forms) and keeps its current program-mode reading.
		if p.attr_ascription_ahead() {
			attrs << p.parse_typed_attr()!
			continue
		}
		// Element-construction attribute: `name=value`. The value is
		// any atom (literal, binding, paren expr). Detected via the
		// ident-then-eq pair; positional body items that happen to
		// start with an ident (e.g. `[code "hello"]`) don't satisfy
		// the lookahead. Spec dual of ProgramPatternAttr (§5.2 rule 6).
		//
		// Homoiconicity rule: a bare identifier in attribute-value
		// position (`name=pizza` with no following `(`) parses as a
		// string scalar, matching the CX data-parser convention.
		// An explicit `name=pizza()` is still a zero-arg call.
		if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
			attr_name := p.advance()
			p.advance() // '='
			value := p.parse_attr_value(attr_name.text)!
			attrs << ProgramAttr{
				name:  attr_name.text
				value: value
			}
			continue
		}
		// #1745 — a NAMESPACED attribute name `prefix:local=` is ONE name, as
		// the data reader has always read it (`xmlns:dc=` in
		// examples/chapter.cx). The program lexer splits it into `prefix`,
		// `:`, `local`; without this the parser read `prefix` as a body item,
		// `:local` as an atom and refused the stray `=`.
		if n := p.qname_attr_name_ahead() {
			mut name := p.advance().text
			for _ in 0 .. (n - 1) / 2 {
				p.advance() // ':'
				name += ':' + p.advance().text
			}
			p.advance() // '='
			value := p.parse_attr_value(name)!
			attrs << ProgramAttr{
				name:  name
				value: value
			}
			continue
		}
		// RULED: PROSE-1 (#1579) — THE DATA READER IS THE ORACLE FOR A PROSE
		// BODY.
		//
		// 1559-a entered the bareword run by POSITION: once §9 [L25b] has
		// classified a body as PROSE, every [L70a] BareChar in it is prose —
		// `/`, `+`, `-`, `.`, `?`, `|`, `\\`, a glued `::` — and the
		// operator-head and path-step alphabets keep their meaning everywhere
		// an EXPRESSION is expected. It re-scanned the body's source only when
		// the tokens REFUSED to parse as items, because a bareword head might
		// have been a call decided at eval (cmd-030); a leading `-` and a
		// trailing `.` begin to parse, so they reached a different tree or a
		// later refusal instead (#1579). That reason is gone since BARE-1 — a
		// bare head constructs, `$` is the only call sigil — and the trigger
		// is replaced by the classification itself, asked of the reader that
		// owns it: `data_prose_body` answers the data reading of this body when
		// that reading is prose, and the program reader takes it, inline
		// elements included — every text run is the data reading's own text,
		// and every inline element, entity, quoted string or structure is read
		// by THIS reader where it stands, so `[b $n]` inside a sentence still
		// evaluates. [L25b] classifies the WHOLE body, so the question is asked
		// once, at its start (after the attributes, which the data reading
		// reads first too); a body carrying a sigil at its own level, an `=`,
		// or an atom keeps the expression reading (`prose_body_precheck`).
		if items.len == 0 && slots.len == 0 && !is_op_form {
			if pr := p.prose_body_by_data_oracle(head_dt != '', false) {
				items << pr.items
				prose_body = pr.prose
				break
			}
		}
		// §9 [L25c] (NORMATIVE; RULED: CXF-5, #1541) — A COMMA IN AN ELEMENT
		// BODY MAKES THE WHOLE BODY ONE ARRAY VALUE.
		//
		// [L25c] is a normative production of the lexicon and its own text says
		// the rule lives only there so "both readers implement this one spec".
		// One reader did: `[tags web, prod, us-east]` was an ArrayNode to the
		// data reading and `unexpected token ',' in expression position` to the
		// program reader, for every comma element body in the corpus. The
		// comment that used to stand here claimed this parser "handles body
		// items including commas"; it did not.
		//
		// #1648 — AND IT IS ASKED ONCE PER BODY, NOT ONCE PER ITEM. The scan runs
		// to this element's `]`, so asking it before every item re-read the rest
		// of the body each time: O(n) per child, O(n²) for one element of n
		// children — the 8,000-record bench document's program reading took 40×
		// the time of 1,000 records, and the faithful lane reads it four times.
		// A `false` answer is final for the body: the cursor only moves forward
		// and every item boundary is at the body's own depth, so a scan from any
		// later boundary covers a suffix of the tokens this one covered, with the
		// same depth origin — a top-level comma there would have been found here.
		// A `true` answer ends the loop, so only `false` needs remembering.
		if !comma_body_ruled_out {
			if p.contains_top_level_comma_before_rbrack() {
				arr := p.parse_l25c_comma_body(start)!
				// lexicon §9 [L25d]: under an ARRAY ascription (`::T[]`, `::[]`) the
				// comma body is the element's own flat body, each slot one item the
				// annotation coerces — as the whitespace spelling reads, and as the
				// data reader reads it (cx-core-data#33; RULED: STREAM-1)
				if head_dt.ends_with('[]') && arr is ProgramLiteral && arr.kind == .array_lit {
					items << arr.items()
				} else {
					items << arr
				}
				break
			}
			comma_body_ruled_out = true
		}
		items << p.parse_expr()!
	}
	return ElementBody{
		items: items
		slots: slots
		attrs: attrs
		prose: prose_body
	}
}

// comma_slot_token_span counts the tokens of the comma slot at the cursor — up
// to the next TOP-LEVEL `,` or the body's closing `]` — and reports whether the
// run opens a bracket, paren or brace.
fn (p &ProgramParser) comma_slot_token_span() (int, bool) {
	mut depth := 0
	mut n := 0
	mut nested := false
	for p.pos + n < p.tokens.len {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[p.pos + n].kind
		if depth == 0 && (k == .comma || k == .rbrack || k == .eof) {
			break
		}
		match k {
			.lbrack, .ldirective, .lparen, .lbrace {
				depth++
				nested = true
			}
			.rbrack, .rparen, .rbrace {
				depth--
			}
			else {}
		}
		n++
	}
	return n, nested
}

// collapse_prose_spaces renders a prose run the way §9 [L25b]'s join renders
// one: every run of whitespace becomes a single space, and the ends are
// trimmed. The join in `classify_body_value` concatenates token texts with one
// space, so a slot read from SOURCE has to normalize the same way or the two
// readers would differ by a newline inside a wrapped title.
fn collapse_prose_spaces(raw string) string {
	mut out := []u8{cap: raw.len}
	mut in_ws := false
	for b in raw.bytes() {
		if b == ` ` || b == `\t` || b == `\n` || b == `\r` {
			in_ws = true
			continue
		}
		if in_ws && out.len > 0 {
			out << ` `
		}
		in_ws = false
		out << b
	}
	return out.bytestr()
}

// prose_body_by_data_oracle reads the element body at the cursor as the DATA
// reading reads it, when that reading is PROSE (RULED: PROSE-1, #1579), and
// answers the body items — or none, with the cursor untouched, when the body
// is not prose to the data reader or the two readers' token boundaries do not
// meet (the caller then reads the body as items, as before).
//
// The data reading (`data_prose_body`) is the oracle for WHAT the body is and
// for the TEXT of every prose run, the join spaces beside an inline element
// included. Every other item — an inline element, a directive, an entity, a
// raw or block span, a quoted string, a sequence or map — is read by THIS
// reader at the source extent the data reading recorded for it, and must end
// exactly where that extent ends: a program read that runs past it (a glued
// postfix step, `[b]/x`) is a different tree, and the oracle declines rather
// than invent a third reading.
// ProseBodyRead is what the prose oracle read: the body items, and whether
// they are a PROSE body (the element is marked `prose_body`) rather than the
// one scalar of the [L25a] / [L25d] lane.
struct ProseBodyRead {
	items []ProgramNode
	prose bool
}

// `forced` is ATTRB-1's entry: the caller has already found a `name=value` after
// body content in a bracket carrying no `$` value, so the token precheck (which
// declines every `=`) is not asked, and a body whose leaf runs are one word each
// beside its inline elements takes the data reading too — its `a=4` is text there.
fn (mut p ProgramParser) prose_body_by_data_oracle(annotated bool, forced bool) ?ProseBodyRead {
	if p.source.len == 0 || (!forced && !p.prose_body_precheck()) {
		return none
	}
	// cx-core-data#71 — a body of ONE word token before its `]` (`[tag a]`,
	// `[n 42]`) answers none below on every path an unannotated, unforced ask
	// can take: the data reading of one white-space-free token is one item
	// with no space in it, so it is the scalar lane with one program token
	// (n < 2), or no prose run at all. The data reader is not asked: asking
	// built a data Parser (two maps, three buffers) per such body, ~12 % of a
	// record document's program parse.
	if !annotated && !forced && p.one_word_body() {
		return none
	}
	pb := data_prose_body(p.source, p.peek().pos.offset) or { return none }
	saved := p.pos
	// ONE word is [L25a]'s one scalar, not [L25b] prose: it keeps the
	// expression reading whenever its tokens read as one (`[e 1::int]` is the
	// ascription, 1563-a; `[e a.b]` the field step), and takes the data
	// reading's scalar text only when they do not (`[origins
	// https://example.com]`, `[file /var/log/app.log]` — the data idioms of
	// #910 / #416). A body under a head annotation is the same case: [L25d]
	// takes it out of §9's classification and coerces the body TEXT, so the
	// program reader keeps its items when they read and hands the coercion
	// the data reading's text when they do not (`[allowed_origins::string[]
	// https://example.com https://app.example.com]`, examples/config.cx).
	if annotated && (pb.items.len != 1 || pb.items[0].kind != .text) {
		return none
	}
	scalar_lane := annotated || (!forced && pb.items.len == 1 && !pb.items[0].text.contains(' '))
	if scalar_lane {
		mut n := 0
		for p.pos + n < p.tokens.len && p.tokens[p.pos + n].pos.offset < pb.end {
			$if test { program_lookahead_tokens++ }
			n++
		}
		if n == 0 || p.body_items_parse_ok(n) {
			return none
		}
		// The one word takes the data reading's text only as 1559-a's re-scan
		// did: a run of two or more program tokens carrying a bareword (the
		// path and URL idioms, `/var/log/app.log`, `https://example.com`). A
		// lone operator token is no word of prose — `[p /]` stays the formal
		// witness GR-BAD-PATH-1's CXER0100 (program-body-prose-011).
		if !annotated {
			mut has_word := false
			for j in 0 .. n {
				if p.tokens[p.pos + j].kind in [ProgramTokenKind.ident, .bare_value] {
					has_word = true
				}
			}
			if n < 2 || !has_word {
				return none
			}
		}
	} else if !forced && !pb.items.any(it.kind == .text && it.text.trim_space().contains(' ')) {
		// PROSE is a run that is not one scalar: a body whose every leaf run
		// is ONE word beside its inline elements (`[delegation d-1 [tenant
		// acme]]`) holds scalars and children — §9 applies [L25a] to each
		// contiguous leaf run — and keeps the expression reading.
		return none
	}
	src_b := unsafe { bytes_view(p.source) }
	mut out := []ProgramNode{cap: pb.items.len}
	for k, it in pb.items {
		match it.kind {
			.text {
				run_end := if k + 1 < pb.items.len { pb.items[k + 1].start } else { pb.end }
				first := p.peek()
				if run_end < 0 || run_end > p.source.len || first.kind == .eof
					|| first.pos.offset >= run_end {
					p.pos = saved
					return none
				}
				mut has_ref := false
				// the byte extents of the data spans the run folds in (a reference,
				// or a raw `[# … #]` span glued into it): a `#` or `[;` inside one is
				// the span's content, never a comment (RULED: ATTRB-1 — `a=[# r #]`
				// after body text is text in both readers)
				mut span_lo := []int{}
				mut span_hi := []int{}
				for p.peek_kind() != .eof && p.peek().pos.offset < run_end {
					if p.peek_kind() == .data_span {
						has_ref = true
						span_lo << p.peek().pos.offset
						span_hi << p.peek().pos.offset + p.peek().text.len
					}
					p.advance()
				}
				// A character reference the data reading folded into the run
				// (`&#169;` → `©`): the run's TEXT is the decoded data text, and
				// its SPELLING — the source, whitespace collapsed, with the
				// join spaces the data reading put at its edges — rides in
				// `src`, so `cx fmt` writes the reference back as written
				// (#1384, fmt-043). The one-scalar lane keeps the expression
				// reading for a run carrying one.
				if scalar_lane && has_ref {
					p.pos = saved
					return none
				}
				lo := first.pos.offset
				mut hi := run_end
				for hi > lo && is_ws(src_b[hi - 1]) {
					hi--
				}
				span := p.source[lo..hi]
				mut has_comment := false
				for j in lo .. hi {
					if offset_in_spans(j, span_lo, span_hi) {
						continue
					}
					if (src_b[j] == `[` && j + 1 < hi && src_b[j + 1] == `;`)
						|| (src_b[j] == `#` && hash_opens_line_comment(src_b, j)) {
						has_comment = true
						break
					}
				}
				spelled := if scalar_lane {
					// `src` is what an [L25d] ascription coerces from: the text
					it.text
				} else if has_comment {
					if has_ref {
						// a comment inside the run hides the reference's
						// spelling from a faithful rewrite: not taken
						p.pos = saved
						return none
					}
					it.text // the data reading erases the comment from the text
				} else {
					lead := if it.text.starts_with(' ') { ' ' } else { '' }
					trail := if it.text.ends_with(' ') && it.text.len > 1 { ' ' } else { '' }
					lead + collapse_prose_spaces(span) + trail
				}
				out << ProgramNode(program_literal(ProgramLiteralFields{
					kind:     .string_lit
					str_val:  it.text
					src:      spelled
					bare_run: true
					pos:      first.pos
				}))
			}
			.quoted {
				t := p.peek()
				if t.kind != .string_lit || t.pos.offset != it.start {
					p.pos = saved
					return none
				}
				p.advance()
				if p.peek().pos.offset < it.end {
					p.pos = saved
					return none
				}
				out << ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: t.text
					pos:     t.pos
				}))
			}
			.node {
				if p.peek().pos.offset != it.start {
					p.pos = saved
					return none
				}
				saved_fence := p.step_fence
				p.step_fence = it.end
				n := p.parse_expr() or {
					p.step_fence = saved_fence
					p.pos = saved
					return none
				}
				p.step_fence = saved_fence
				if p.pos == 0 || p.peek().pos.offset < it.end
					|| p.tokens[p.pos - 1].pos.offset >= it.end {
					p.pos = saved
					return none
				}
				out << n
			}
		}
	}
	if p.peek_kind() != .rbrack || p.peek().pos.offset != pb.end {
		p.pos = saved
		return none
	}
	return ProseBodyRead{
		items: out
		prose: !scalar_lane
	}
}

// body_items_parse_ok reports whether the next `n` tokens parse as ordinary
// body items. Speculative: the cursor is restored either way.
fn (mut p ProgramParser) body_items_parse_ok(n int) bool {
	saved := p.pos
	stop := p.pos + n
	defer {
		p.pos = saved
	}
	for p.pos < stop {
		before := p.pos
		p.parse_expr() or { return false }
		if p.pos <= before {
			return false
		}
	}
	return p.pos == stop
}

// one_word_body answers whether the body at the cursor is exactly one token
// that is not a bracket, a string, a data span or a comma — and carries no
// white space — followed by the body's closing `]`.
fn (p &ProgramParser) one_word_body() bool {
	if p.pos + 1 >= p.tokens.len || p.tokens[p.pos + 1].kind != .rbrack {
		return false
	}
	t := p.tokens[p.pos]
	if t.kind in [ProgramTokenKind.lbrack, .ldirective, .directive_name, .lparen, .lbrace,
		.rbrack, .rparen, .rbrace, .eof, .string_lit, .data_span, .comma] {
		return false
	}
	for c in t.text {
		if is_ws(c) {
			return false
		}
	}
	return true
}

// prose_body_precheck is the cheap token-level gate in front of the data
// oracle: it reads the body at the cursor to its closing `]` at the body's
// own level and answers whether the body can be prose at all. It declines a
// body carrying, at its own level, a `$` (a binding or a call — the sigil that
// keeps the expression reading), an `=` (an attribute, or an operator head),
// an atom `:name` (a discrete self-delimiting token), or a `?` glued to a
// closing bracket (error propagation); and one with no word at its own level,
// which can be no prose run. Inline elements are not looked into — each is
// read by this reader where it stands.
fn (p &ProgramParser) prose_body_precheck() bool {
	src := unsafe { bytes_view(p.source) }
	mut depth := 0
	mut words := 0
	for i := p.pos; i < p.tokens.len; i++ {
		$if test { program_lookahead_tokens++ }
		t := p.tokens[i]
		// A token GLUED to a closing bracket at the body's own level is program
		// surface on the item that closed (RULED: PS-1): a result step `/x`,
		// `//x`, `@v`, `.b` with its name glued after it, or a predicate `[…]`.
		// A full stop glued to an inline element (`[code tls=true].`) has no
		// name after it — that one is prose.
		if depth == 0 && i > p.pos && t.pos.offset > 0 && t.pos.offset <= src.len
			&& src[t.pos.offset - 1] in [u8(`]`), `)`, `}`] {
			if t.kind == .lbrack {
				return false
			}
			if t.kind in [ProgramTokenKind.slash, .double_slash, .at, .at_bang, .dot]
				&& i + 1 < p.tokens.len {
				nx := p.tokens[i + 1]
				if nx.pos.offset == t.pos.offset + t.text.len
					&& nx.kind in [ProgramTokenKind.ident, .star, .double_star, .at, .directive_name] {
					return false
				}
			}
		}
		match t.kind {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace {
				depth++
				continue
			}
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					return t.kind == .rbrack && words > 0
				}
				depth--
				continue
			}
			.eof {
				return false
			}
			else {}
		}
		if depth > 0 {
			continue
		}
		match t.kind {
			.dollar, .eq, .neq {
				return false
			}
			.colon {
				// an atom: a `:` that STARTS a word (`:on`, and `:1.1`, which
				// refuses as a bare term) — a discrete self-delimiting token
				starts_word := t.pos.offset == 0 || t.pos.offset > src.len
					|| is_ws(src[t.pos.offset - 1])
				if starts_word {
					return false
				}
			}
			.qmark {
				if i > p.pos && t.pos.offset > 0 && t.pos.offset <= src.len
					&& src[t.pos.offset - 1] in [u8(`]`), `)`] {
					return false
				}
			}
			.string_lit, .data_span, .comma {
				continue
			}
			else {}
		}
		words++
	}
	return false
}

// headless_prose_run_span answers the token count of a headless bracket body
// that is ENTIRELY prose-shaped, or none when it is not (a nested node, a
// sigil, an attribute — every shape that has its own lane).
fn (p &ProgramParser) headless_prose_run_span() ?int {
	mut n := 0
	for p.pos + n < p.tokens.len {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[p.pos + n].kind
		if k == .rbrack {
			break
		}
		if k == .eof {
			return none
		}
		n++
	}
	if n == 0 {
		return none
	}
	if !p.comma_slot_is_prose_run(n) {
		return none
	}
	return n
}

// parse_headless_prose_run consumes `n` prose tokens and answers the 1-item
// array the data reading answers for them — the body's own source with runs of
// whitespace collapsed, exactly as §9 [L25b]'s join renders a prose run.
fn (mut p ProgramParser) parse_headless_prose_run(start Position, n int) !ProgramNode {
	first := p.peek()
	mut last := first
	for _ in 0 .. n {
		last = p.advance()
	}
	p.expect(.rbrack, "']'")!
	lo := first.pos.offset
	hi := last.pos.offset + last.text.len
	raw := if p.source.len >= hi && lo < hi { p.source[lo..hi] } else { '' }
	return program_literal(ProgramLiteralFields{
		kind:  .array_lit
		items: [
			ProgramNode(program_literal(ProgramLiteralFields{
				kind:     .string_lit
				str_val:  collapse_prose_spaces(raw)
				src:      collapse_prose_spaces(raw)
				bare_run: true
				pos:      first.pos
			})),
		]
		pos:   start
	})
}

// comma_slot_is_prose_run reports whether the `n` tokens of the slot at the
// cursor are ALL prose-shaped — the kinds a bare-prose run is made of. Anything
// else (a `$`/`@` sigil, a `/` step, an `=`, an operator) makes the slot ONE
// expression instead of a text run.
fn (p &ProgramParser) comma_slot_is_prose_run(n int) bool {
	for i in 0 .. n {
		t := p.tokens[p.pos + i]
		if t.kind in [ProgramTokenKind.ident, .number_lit, .bool_lit, .bare_value, .string_lit,
			.date_lit, .datetime_lit, .time_lit, .duration_lit, .period_lit] {
			continue
		}
		// A `:` or `.` GLUED to the token before it is part of that word, not a
		// token of its own: `max-width 80:` and `v1.2` are prose the data
		// reading carries whole, and the residue run only folds a glued `:`
		// after an IDENT (RULED: 1384-a), never after a number. Adjacency is
		// the whole discriminator — a SPACED `:` opens an atom (`[ks :on,
		// :off]`), which is one item per slot and takes the expression lane.
		if t.kind in [ProgramTokenKind.colon, .dot] && i > 0 {
			prev := p.tokens[p.pos + i - 1]
			if t.pos.offset == prev.pos.offset + prev.text.len {
				continue
			}
		}
		return false
	}
	return true
}

// sigil_free_prose_slot answers the PROSE string of the `n`-token slot at the
// cursor of a comma-separated sequence — an [L25c] comma body or a `(…)`
// sequence literal — when RULED: SLOT-1 (#1576) reads it as prose, or none.
//
// The rule is the ruling's own: a slot whose tokens carry no `$`, `?` or `[`
// is prose, the data reading, in the program reader too; a slot with a sigil
// stays an expression. A slot is a prose RUN only when it holds two or more
// whitespace-delimited words — a one-word slot (`:a`, `1::int`, `a.b`, glued
// tokens all) keeps the scalar / expression reading every one-word slot has.
// The string is the slot's own SOURCE with each run of whitespace collapsed
// to one space, which is what the data reading answers for the same bytes.
//
// Declined (none — the slot keeps its expression reading): a `$`, a `[`/`[?`,
// a nested `(`/`{` (a structure the data reading reads as its own node), a
// spaced `?`, an `=` (an attribute or an operator head), and a slot whose
// span holds a comment (the data reading erases it from the text; the source
// span would carry it).
fn (p &ProgramParser) sigil_free_prose_slot(n int) ?string {
	if n < 2 || p.pos + n >= p.tokens.len {
		return none
	}
	src := unsafe { bytes_view(p.source) }
	mut multiword := false
	for i in 0 .. n {
		t := p.tokens[p.pos + i]
		match t.kind {
			.dollar, .lbrack, .ldirective, .directive_name, .lparen, .lbrace, .rparen,
			.rbrace, .eq, .data_span {
				return none
			}
			else {}
		}
		if i == 0 {
			continue
		}
		off := t.pos.offset
		if off <= 0 || off > src.len {
			return none
		}
		spaced := is_ws(src[off - 1])
		if t.kind == .qmark && spaced {
			return none
		}
		if spaced {
			multiword = true
		}
	}
	if !multiword {
		return none
	}
	lo := p.tokens[p.pos].pos.offset
	mut hi := p.tokens[p.pos + n].pos.offset
	if lo < 0 || hi > src.len || lo >= hi {
		return none
	}
	for hi > lo && is_ws(src[hi - 1]) {
		hi--
	}
	span := p.source[lo..hi]
	if span.contains('[;') {
		return none
	}
	for j in lo .. hi {
		if src[j] == `#` && hash_opens_line_comment(src, j) {
			return none
		}
	}
	return collapse_prose_spaces(span)
}

// data_reading_of_quoted_prose_slot answers the DATA reader's reading of the
// `n`-token comma slot at the cursor when the slot is SLOT-1 prose (sigil-free,
// multi-word) and carries a quoted token — the one reader that owns that
// reading is asked (`parse_collection_item`, the slot lane of the data reader's
// `[L25c]` comma body), never re-derived here, so the two readers cannot drift
// (RULED: SLOT-1, PROSE-1). It answers none — and the caller keeps its prose
// join — when the slot has no quoted token, when the data reading does not end
// exactly where the slot does, or when it holds anything but text and string
// items (a slot of that shape keeps its own reading).
fn (p &ProgramParser) data_reading_of_quoted_prose_slot(n int) ?ProgramNode {
	// SLOT-1's sigil test (sigil_free_prose_slot's, less its line-comment
	// exclusion: that one guards a SOURCE join, and the data reader reads a
	// comment as the trivia it is), with at least one quoted token.
	if n < 2 || p.pos + n >= p.tokens.len {
		return none
	}
	mut quoted := false
	for i in 0 .. n {
		t := p.tokens[p.pos + i]
		match t.kind {
			.dollar, .lbrack, .ldirective, .directive_name, .lparen, .lbrace, .rparen,
			.rbrace, .eq, .data_span, .qmark {
				return none
			}
			.string_lit {
				quoted = true
			}
			else {}
		}
	}
	if !quoted {
		return none
	}
	lo := p.tokens[p.pos].pos.offset
	end := p.tokens[p.pos + n].pos.offset // the slot's `,` or `]`
	mut dp := new_parser(p.source)
	dp.pos = lo
	node := dp.parse_collection_item(false) or { return none }
	dp.skip_ws_and_line_comments()
	if dp.pos != end {
		return none
	}
	first := p.tokens[p.pos]
	if !node.is_sequence_node() {
		return none
	}
	mut items := []ProgramNode{}
	for it in node.sequence_node().items {
		mut text := ''
		if it.is_text_node() {
			text = it.text_node().value
		} else if it.is_scalar_node() && it.scalar_node().data_type == .string_type {
			text = it.scalar_node().value.string_value()
		} else {
			return none
		}
		items << ProgramNode(program_literal(ProgramLiteralFields{
			kind:    .string_lit
			str_val: text
			pos:     first.pos
		}))
	}
	return ProgramNode(program_literal(ProgramLiteralFields{
		kind:  .sequence_lit
		items: items
		pos:   first.pos
	}))
}

// comma_slot_first_non_prose answers the first of the `n` slot tokens at the
// cursor that comma_slot_is_prose_run does not admit — the token that makes the
// slot an expression (#1644). The caller has already seen that one exists.
fn (p &ProgramParser) comma_slot_first_non_prose(n int) ProgramToken {
	for i in 0 .. n {
		if !p.comma_slot_is_prose_run(i + 1) {
			return p.tokens[p.pos + i]
		}
	}
	return p.tokens[p.pos]
}

// source_word_at answers the whitespace-delimited run of SOURCE that starts at
// byte `offset` — what an author reads there (`--`, which the lexer splits into
// two `-` tokens), for a refusal that names it (#1644).
fn (p &ProgramParser) source_word_at(offset int) string {
	if offset < 0 || offset >= p.source.len {
		return ''
	}
	mut end := offset
	for end < p.source.len {
		$if test { program_lookahead_tokens++ }
		b := p.source[end]
		if b == ` ` || b == `\t` || b == `\n` || b == `\r` || b == `,` || b == `]` {
			break
		}
		end++
	}
	if end == offset {
		return p.source[offset..offset + 1]
	}
	return p.source[offset..end]
}

// comma_of_slot answers the position of the top-level comma that makes the
// slot ending at token index `slot_end` part of an array: the comma that ends
// the slot, or — for the body's last slot, which ends at its `]` — the comma
// before it (#1644).
fn (p &ProgramParser) comma_of_slot(slot_end int) Position {
	if slot_end < p.tokens.len && p.tokens[slot_end].kind == .comma {
		return p.tokens[slot_end].pos
	}
	mut depth := 0
	mut i := slot_end - 1
	for i >= 0 {
		k := p.tokens[i].kind
		match k {
			.rbrack, .rparen, .rbrace {
				depth++
			}
			.lbrack, .ldirective, .lparen, .lbrace {
				if depth == 0 {
					break
				}
				depth--
			}
			.comma {
				if depth == 0 {
					return p.tokens[i].pos
				}
			}
			else {}
		}
		i--
	}
	return p.tokens[slot_end - 1].pos
}

// parse_l25c_comma_body reads an element's comma body as the ONE array value
// §9 [L25c] says it is, item for item as the data reading answers it (measured
// against `cx fmt`, 2026-09-18):
//
//     [tags web, prod, us-east]  → ['web', 'prod', 'us-east']   (bare → string)
//     [ports 80, 443]            → [80, 443]                     ([L25a] typing)
//     [row 1, two, true]         → [1, 'two', true]              (heterogeneous)
//     [xs p q, r]                → ['p q', 'r']      (a MULTI-token slot is its
//                                                     own prose run, one string)
//     [xs 1 2, 3]                → ['1 2', 3]        (the run is text, not ints)
//     [xs $h, b]                 → [$h, 'b']         (a hole stays a hole)
//     [xs a, b,]                 → ['a', 'b']        (trailing comma dropped)
//
// A single BARE token auto-types through the same [L25a] rule an attribute
// value uses (`null` is the null scalar, every other bareword the string), so
// the array slot never reads a def or a binding the way a body bareword can.
//
// THE ONE SHAPE THIS REFUSES is a slot that opens a `[`/`(`/`{`: there the data
// reading leaves the array lane entirely and the comma becomes literal PROSE
// (`[xs a, [b 1], 'c']` → `[xs 'a, ' [b 1] ',' 'c']`, measured), which is the
// data ring's prose classifier and not a tree a tokenizing reader can answer.
// That residue is a recorded exception of `reader-parity`'s accepted-by-one
// column, not a defect of either reader.
fn (mut p ProgramParser) parse_l25c_comma_body(start Position) !ProgramNode {
	mut items := []ProgramNode{}
	for {
		n, nested := p.comma_slot_token_span()
		if n == 0 {
			// [L83]'s ⚠ — a Name head immediately followed by `,` is a bare
			// bareword array, ambiguous with an element name. The data reader's
			// own sentence, so both readers say the same thing.
			return ParseError{
				message: "bareword followed by ',' is an ambiguous bare array — quote the items (['web', …]) or name the list ([list web, …])"
				pos:     p.peek().pos
			}
		}
		if nested {
			return ParseError{
				message: "a comma element body takes scalar-shaped items ([L25c]); a nested `[`/`(`/`{` in one slot leaves the array reading and makes the comma prose — quote the run, or write the items as an array literal"
				pos:     p.peek().pos
			}
		}
		if n == 1 {
			tok := p.peek()
			if tok.kind == .ident {
				p.advance()
				items << bare_attr_value_literal(tok)
			} else {
				items << p.parse_expr()!
			}
		} else if seq := p.data_reading_of_quoted_prose_slot(n) {
			// cx-core-data#26 — a sigil-free slot that carries a QUOTED token
			// (`[x 1 'a' 2, 3]`) is not one verbatim string: SLOT-1 makes the
			// slot's reading the data reading, and the data reader reads it as
			// mixed content — the text runs and the quoted string as items of
			// one sequence. Joining the source answered "1 'a' 2", quotes
			// included, which no reader of the same bytes agreed with and
			// which `cx fmt` refused (CXER0300, the §1 tree guard).
			for _ in 0 .. n {
				p.advance()
			}
			items << seq
		} else if prose := p.sigil_free_prose_slot(n) {
			// RULED: SLOT-1 (#1576) — a multi-word slot whose tokens carry no
			// `$`, `?` or `[` is PROSE, the data reading: `full cx.lock — https
			// + file resolvers` is one string, its `.` and `+` included. Since
			// BARE-1 a sigil-free run has no call reading, so prose is the
			// only reading that is not a refusal.
			first := p.peek()
			for _ in 0 .. n {
				p.advance()
			}
			items << ProgramNode(program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: prose
				pos:     first.pos
			}))
		} else if !p.comma_slot_is_prose_run(n) {
			// A slot whose tokens are not all prose-shaped is ONE expression —
			// a `$`-rooted binding or path (`$h` is `$` + `h`, two tokens), an
			// `@attr` read, a call. [L25b] calls the hole a STRUCTURAL node and
			// the data reading keeps it (`[xs $h, b]` → `[$h, 'b']`), so
			// joining its tokens as text would have answered the string
			// `'$ h'`.
			//
			// The expression has to BE the slot (#1644, RULED: SHIP-1). When it
			// stops short — `[title a V row -- a pinned one, never …]`, where the
			// `--` made the slot an expression and `a` is all of it that parses —
			// the next token is not the slot's end, and the element's own
			// `expected ']'` reported that token: the slot's SECOND word, where
			// nothing is wrong. The causes are the comma that made the body an
			// array and the token that made the slot an expression, so the
			// refusal stands on the token and names the comma.
			slot_end := p.pos + n
			bad := p.comma_slot_first_non_prose(n)
			items << p.parse_expr()!
			if p.pos < slot_end {
				comma := p.comma_of_slot(slot_end)
				return ParseError{
					message: 'this element body is an [L25c] array (the top-level comma at line ${comma.line}:${comma.col}), and one of its slots holds `${p.source_word_at(bad.pos.offset)}`, which is not prose, so that slot is read as ONE expression — the expression ends before `${p.source_word_at(p.peek().pos.offset)}`; quote the slot, or drop the comma — the token that is not prose stands'
					pos:     bad.pos
				}
			}
		} else {
			// A multi-token slot is ONE prose run — the slot's own SOURCE,
			// with runs of whitespace collapsed to one space, which is what §9
			// [L25b]'s body join answers for the same bytes. The source rather
			// than the token texts, so a GLUED `80:` or `v1.2` keeps its
			// spelling instead of gaining the space a join would invent.
			first := p.peek()
			mut last := first
			for _ in 0 .. n {
				last = p.advance()
			}
			lo := first.pos.offset
			hi := last.pos.offset + last.text.len
			raw := if p.source.len >= hi && lo < hi {
				p.source[lo..hi]
			} else {
				''
			}
			items << ProgramNode(program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: collapse_prose_spaces(raw)
				pos:     first.pos
			}))
		}
		if p.peek_kind() != .comma {
			break
		}
		p.advance() // the `,`
		if p.peek_kind() == .rbrack {
			break // trailing comma — the data reading drops it
		}
	}
	return program_literal(ProgramLiteralFields{
		kind:  .array_lit
		items: items
		pos:   start
	})
}

// at_table_block_body reports whether the cursor (positioned just past an
// element head + optional glued `::T`) is at a `:table` block — mirroring the
// data parser's `peek_table_block_open` (reserved name `table`, then a `[`
// byte-adjacent to it). Two shapes:
//   • standalone — the head itself is `table` glued to its header `[`
//     (`[table[id::int …] …]`); the header `[` is byte-adjacent to the head.
//   • named — the body's first child is the `[table[` clause-child opener
//     (`[users [table[…]] …]`).
// A regular element named `table` with a SPACE before its `[` (`[table foo]`,
// `[doc [table …]]`) is NOT a table block — the byte-adjacency check excludes
// it, matching the data reader.
fn (p &ProgramParser) at_table_block_body(head_name string, head_tok ProgramToken) bool {
	// standalone: `[table[…]…]`
	if head_name == 'table' && p.peek_kind() == .lbrack
	   && p.peek().pos.offset == head_tok.pos.offset + head_tok.text.len {
		return true
	}
	// named: body opens with `[table[…]]`
	return p.at_table_clause_opener()
}

// program_attr_is_scalar_literal reports whether an element-literal
// attribute value is a plain scalar literal — the only attribute shape
// that can ride the data reading when the element turns out to be the
// tabular form (#478). Bindings, calls, paren exprs, and collection
// literals are dynamic / non-scalar and are rejected at the seam.
fn program_attr_is_scalar_literal(n ProgramNode) bool {
	if n is ProgramLiteral {
		return n.kind in [.string_lit, .int_lit, .bigint_lit, .decimal_lit, .float_lit, .bool_lit,
			.duration_lit, .period_lit, .date_lit, .datetime_lit, .time_lit, .atom_lit]
	}
	return false
}

// at_table_clause_opener reports whether the cursor sits on the `[table[`
// clause-child opener (the "named" TableBlock shape). Split out of
// at_table_block_body so the element-literal body loop can re-check after
// an attribute run (#478: ElementMeta precedes the TableBlock, so
// `[users region=west [table[…]] …]` reaches the opener mid-body).
fn (p &ProgramParser) at_table_clause_opener() bool {
	return p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident
		&& p.pos + 2 < p.tokens.len && p.tokens[p.pos + 1].text == 'table'
		&& p.peek_kind_at(2) == .lbrack
		&& p.tokens[p.pos + 2].pos.offset == p.tokens[p.pos + 1].pos.offset + 'table'.len
}

// reparse_table_element_as_node delegates the whole element opened at `start`
// (cursor is INSIDE it, one `[` already consumed) to the proven data reader.
// Scans tokens for the matching `]`, slices the verbatim source span, and
// builds a `node_lit` carrying the parsed Element (with its TableData). The
// cursor is left just past the closing `]`.
fn (mut p ProgramParser) reparse_table_element_as_node(start Position) !ProgramLiteral {
	mut depth := 1
	mut i := p.pos
	for i < p.tokens.len {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[i].kind
		if k == .lbrack {
			depth++
		} else if k == .rbrack {
			depth--
			if depth == 0 { break }
		} else if k == .eof {
			break
		}
		i++
	}
	if i >= p.tokens.len || p.tokens[i].kind != .rbrack {
		return ParseError{
			message: 'unterminated :table block'
			pos:     start
		}
	}
	end_off := p.tokens[i].pos.offset + 1
	if start.offset < 0 || end_off > p.source.len || end_off <= start.offset {
		return ParseError{
			message: 'invalid :table block span'
			pos:     start
		}
	}
	span := p.source[start.offset..end_off]
	node := parse_data_node(span) or {
		return ParseError{
			message: 'invalid :table block: ${err.msg()}'
			pos:     start
		}
	}
	p.pos = i + 1
	return program_literal(ProgramLiteralFields{
		kind:    .node_lit
		str_val: span
		pos:     start
		x: program_literal_x(ProgramLiteralX{node: node})
	})
}

// parse_attr_value reads one element-construction attribute VALUE (the
// cursor is just past the `=`). A bare identifier not followed by `(`
// parses as a string scalar via the data-parser convention
// (fold_bare_attr_value); everything else is a full expression atom
// (literal, binding, paren expr). Shared by the untyped `name=value` and
// typed `name::T=value` attribute productions in both the static element
// literal and the [?element] body.
fn (mut p ProgramParser) parse_attr_value(attr_name string) !ProgramNode {
	// #923 (RULED: BC-1): a bare attr-value RUN reads as the data reading
	// reads it — the whole ws-delimited token, auto-typed through the data
	// core; a run that is not a literal is the STRING. The lexer emits the
	// run as ONE bare_value token (see scan_bare_attr_value for the lanes
	// that stay expressions).
	if p.peek_kind() == .bare_value {
		return bare_run_literal(p.advance())
	}
	if p.peek_kind() == .ident && p.peek_kind_at(1) != .lparen {
		ident_tok := p.advance()
		return p.fold_bare_attr_value(attr_name, ident_tok)!
	}
	return p.parse_atom()!
}

// bare_run_literal materializes a lexer bare-value run (#923, RULED: BC-1)
// through the DATA reading's own auto-typing (try_autotype — the same core
// read_attr_value_typed uses), so the two readings agree on every bare
// attribute value by construction: `host=0.0.0.0` is the string '0.0.0.0',
// `port=8080` is the int, `when=2026-01-01` is the date, `flag=null` is the
// null scalar. The result uses the NATIVE ProgramLiteral kinds (never a
// node_lit wrapper) so every downstream consumer — the program↔XML codec,
// directive-modifier validators, ascription_source_text — sees exactly the
// literal shapes the pre-run grammar produced. `src` keeps the verbatim run
// so a typed attribute's ascription (`h::bytes=0x3a7bd3e2`) coerces from
// the original spelling.
fn bare_run_literal(t ProgramToken) ProgramNode {
	if sn := try_autotype(t.text) {
		match sn.data_type {
			.int_type {
				if sn.value.is_int() {
					return program_literal(ProgramLiteralFields{ kind: .int_lit, int_val: sn.value.int_value(), src: t.text, pos: t.pos })
				}
			}
			.bigint_type {
				if sn.value.is_string() {
					return program_literal(ProgramLiteralFields{ kind: .bigint_lit, str_val: sn.value.string_value(), src: t.text, pos: t.pos })
				}
			}
			.decimal_type {
				if sn.value.is_string() {
					return program_literal(ProgramLiteralFields{ kind: .decimal_lit, str_val: sn.value.string_value(), src: t.text, pos: t.pos })
				}
			}
			.float_type {
				if sn.value.is_float() {
					return program_literal(ProgramLiteralFields{ kind: .float_lit, flt_val: sn.value.float_value(), src: t.text, pos: t.pos })
				}
			}
			.bool_type {
				if sn.value.is_bool() {
					return program_literal(ProgramLiteralFields{ kind: .bool_lit, bool_val: sn.value.bool_value(), src: t.text, pos: t.pos })
				}
			}
			.duration_type {
				return program_literal(ProgramLiteralFields{ kind: .duration_lit, dur_val: t.text, pos: t.pos })
			}
			.period_type {
				return program_literal(ProgramLiteralFields{ kind: .period_lit, dur_val: t.text, pos: t.pos })
			}
			.date_type {
				return program_literal(ProgramLiteralFields{ kind: .date_lit, str_val: t.text, src: t.text, pos: t.pos })
			}
			.datetime_type {
				return program_literal(ProgramLiteralFields{ kind: .datetime_lit, str_val: t.text, src: t.text, pos: t.pos })
			}
			.time_type {
				return program_literal(ProgramLiteralFields{ kind: .time_lit, str_val: t.text, src: t.text, pos: t.pos })
			}
			.null_type {
				// the homoiconic bare-value rule (bare_attr_value_literal):
				// `a=null` is the null scalar, spelled as the null call.
				return program_call(ProgramCallFields{ name: 'null', args: [], explicit_call: false, pos: t.pos })
			}
			else {
				// kinds try_autotype cannot produce from a bare run
				// (atom, bytes, …): carry the typed node verbatim.
				return program_literal(ProgramLiteralFields{ kind: .node_lit, src: t.text, pos: t.pos, x: program_literal_x(ProgramLiteralX{node: ?Node(mk_scalar_node(sn))}) })
			}
		}
	}
	// Nothing auto-typed, so the run is TEXT — and it is marked as having come
	// from a bare run, because §9 [L25b]'s body join turns on bareword-vs-quoted
	// and this arm produces the same `.string_lit` kind as a quoted literal
	// (#1538).
	return program_literal(ProgramLiteralFields{
		kind:     .string_lit
		str_val:  t.text
		src:      t.text
		bare_run: true
		pos:      t.pos
	})
}

// bare_run_is_lone_ident reports whether a bare-value run is exactly ONE
// ident token — the shape the pre-#923 directive-modifier grammar read as
// a string scalar (element-attr homoiconicity). `true`/`5s`/`0.0.0.0` are
// not lone idents and take the expression / string lanes.
fn bare_run_is_lone_ident(text string) bool {
	toks := tokenize(text) or { return false }
	return toks.len == 2 && toks[0].kind == .ident && toks[0].text == text
}

// bare_run_expr_value re-reads a bare-value run as the EXPRESSION the
// pre-#923 grammar saw. Named call arguments and directive modifiers are
// expression surface (not data-attr surface): `timeout=2ms` must stay the
// duration LITERAL the [?await]/[?try-send] validators sniff, `x=g` must
// stay a reference. A run the old grammar could not read as ONE whole
// expression — the shapes that used to garble or refuse (`host=0.0.0.0`)
// — becomes the STRING, the data-parity fallback.
fn bare_run_expr_value(t ProgramToken, src string) ProgramNode {
	fallback := ProgramNode(program_literal(ProgramLiteralFields{
		kind:    .string_lit
		str_val: t.text
		src:     t.text
		pos:     t.pos
	}))
	raw := tokenize(t.text) or { return fallback }
	// The sub-tokens locate themselves in the RUN's text, from offset 0.
	// Rebased onto the run's own position in the enclosing source (when the
	// run sits there verbatim), every node of the value keeps its real
	// place — relative, each claimed the file's first byte, and the comment
	// layout then ordered a call holding a `name=value` argument before a
	// comment written above it and dropped the comment (`cx fmt` refused
	// the tree: fmt-sweep, bench/repr/run.cx).
	at := t.pos.offset
	anchored := at >= 0 && at + t.text.len <= src.len && src[at..at + t.text.len] == t.text
	mut toks := []ProgramToken{cap: raw.len}
	for tk in raw {
		if !anchored {
			toks << tk
			continue
		}
		toks << ProgramToken{
			kind: tk.kind
			text: tk.text
			pos:  Position{
				...t.pos
				offset: at + tk.pos.offset
				col:    t.pos.col + tk.pos.offset
			}
		}
	}
	mut sub := ProgramParser{
		tokens: toks
		source: if anchored { src } else { t.text }
	}
	expr := sub.parse_expr() or { return fallback }
	if sub.peek_kind() != .eof {
		return fallback
	}
	return expr
}

// qname_attr_name_ahead answers the token count of a NAMESPACED attribute name
// at the cursor — `ident (':' ident)+`, every token byte-adjacent to the one
// before it, followed by a byte-adjacent `=` — or none when the cursor is not
// at one (#1745). The count excludes the `=`. Pure lookahead.
fn (p &ProgramParser) qname_attr_name_ahead() ?int {
	if p.peek_kind() != .ident {
		return none
	}
	mut j := 1
	mut end := p.peek().pos.offset + p.peek().text.len
	for p.peek_kind_at(j) == .colon && p.peek_kind_at(j + 1) == .ident {
		c := p.peek_at(j)
		l := p.peek_at(j + 1)
		if c.pos.offset != end || l.pos.offset != end + 1 {
			return none
		}
		end = l.pos.offset + l.text.len
		j += 2
	}
	if j == 1 || p.peek_kind_at(j) != .eq || p.peek_at(j).pos.offset != end {
		return none
	}
	return j
}

// attr_ascription_ahead reports whether the cursor sits at a GLUED typed
// attribute `name::T=…` (D3; lexicon §7 [L50]; grammar [55]): an ident,
// a byte-adjacent `::`, a byte-adjacent annotation token run (TypeName,
// TypeName`[]`, or `[]`), then a byte-adjacent `=`. Pure lookahead — no
// tokens are consumed and no validity judgement is made (an unknown type
// tag is still claimed here and rejected by parse_typed_attr with
// CXER0107, mirroring the head-annotation diagnostics). A `name::T`
// without the trailing glued `=` is NOT claimed, matching the DATA
// reader's rewind-to-body rule for typed body elements.
fn (p &ProgramParser) attr_ascription_ahead() bool {
	if p.peek_kind() != .ident || p.peek_kind_at(1) != .double_colon {
		return false
	}
	name_tok := p.peek()
	dc := p.peek_at(1)
	if dc.pos.offset != name_tok.pos.offset + name_tok.text.len {
		return false
	}
	mut j := 2
	mut end := dc.pos.offset + 2
	if p.peek_kind_at(2) == .ident {
		t := p.peek_at(2)
		if t.pos.offset != end {
			return false
		}
		end += t.text.len
		j = 3
		if p.peek_kind_at(3) == .lbrack && p.peek_kind_at(4) == .rbrack
		   && p.peek_at(3).pos.offset == end && p.peek_at(4).pos.offset == end + 1 {
			end += 2
			j = 5
		}
	} else if p.peek_kind_at(2) == .lbrack && p.peek_kind_at(3) == .rbrack
	   && p.peek_at(2).pos.offset == end && p.peek_at(3).pos.offset == end + 1 {
		end += 2
		j = 4
	} else {
		return false
	}
	return p.peek_kind_at(j) == .eq && p.peek_at(j).pos.offset == end
}

// parse_typed_attr parses one typed element-construction attribute
// `name::T=value` (the caller has verified attr_ascription_ahead). The
// annotation is validated exactly like a head annotation (unknown tag →
// CXER0107; malformed → CXER0100). Attributes are scalar-only (D2), so an
// array annotation is rejected with the same diagnostic as the DATA
// reader. The value expression parses exactly like an untyped attribute
// value; the ORIGINAL token spelling rides on the value literal's `src`
// (ProgramLiteral.src) so eval's ascription coerces the source token, not
// an auto-typed re-rendering (#457/#466).
fn (mut p ProgramParser) parse_typed_attr() !ProgramAttr {
	attr_name := p.advance()
	ta := p.read_head_type_annotation()!
	if ta.ends_with('[]') {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: 'attribute `${attr_name.text}` may not carry an array type `::${ta}` — attributes are scalar-only (D2) (cx-err:CXER0100)'
			pos:     attr_name.pos
		}
	}
	p.expect(.eq, "'=' (typed attribute)")!
	value := p.parse_attr_value(attr_name.text)!
	return ProgramAttr{
		name:      attr_name.text
		value:     value
		data_type: ta
	}
}

// read_head_type_annotation reads a glued head TypeAnnotation after the
// element head (lexicon §7 [L50]): `::T`, `::T[]`, or `::[]`. The cursor is
// ON the `::` (double_colon) token. Returns the type string ('u16', 'int[]',
// '[]', …). The base TypeName is validated against the CXDM type set; the
// trailing `[]` must be byte-adjacent (glued) to the base / the `::`. An
// unknown type tag is CXER0107; a malformed annotation is CXER0100.
fn (mut p ProgramParser) read_head_type_annotation() !string {
	dc := p.advance() // '::'
	after_dc := dc.pos.offset + 2
	// `::[]` — inferred-type array.
	if p.peek_kind() == .lbrack {
		lb := p.peek()
		if lb.pos.offset == after_dc && p.peek_kind_at(1) == .rbrack
		   && p.peek_at(1).pos.offset == lb.pos.offset + 1 {
			p.advance() // '['
			p.advance() // ']'
			return '[]'
		}
		return ParseError{
			code:    'cx-err:CXER0100'
			message: 'malformed type annotation after `::`'
			pos:     dc.pos
		}
	}
	if p.peek_kind() != .ident {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: 'expected a type name after `::`'
			pos:     dc.pos
		}
	}
	tname := p.peek()
	if tname.pos.offset != after_dc {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: 'type annotation `::T` must be glued to the head (no space)'
			pos:     dc.pos
		}
	}
	if !is_valid_type_tag(tname.text) {
		return ParseError{
			code:    'cx-err:CXER0107'
			message: "unknown type tag `::${tname.text}` — not a CXDM type (E_UNKNOWN_TYPE_TAG)"
			pos:     tname.pos
		}
	}
	p.advance() // type name ident
	// optional glued `[]` → array type
	if p.peek_kind() == .lbrack {
		lb := p.peek()
		if lb.pos.offset == tname.pos.offset + tname.text.len
		   && p.peek_kind_at(1) == .rbrack
		   && p.peek_at(1).pos.offset == lb.pos.offset + 1 {
			p.advance() // '['
			p.advance() // ']'
			return '${tname.text}[]'
		}
	}
	return tname.text
}

// parse_computed_element_body parses the body of a `[?element NAME-EXPR
// attr=v … body …]` directive (grammar [127s]; cx-core-code:spec/03-approved/core/code.md §6.4.2). The
// cursor is positioned just AFTER the `element` directive-name token; the
// caller (parse_directive) handles the closing `]`. The result is a
// `cx_element` ProgramLiteral with `name_expr` set — the same AST the
// retired `(:atom EXPR)` form produced — so eval_cx_element's computed-name
// path and the bijective codec handle it uniformly. The body grammar is
// identical to the static `[NAME …]` element body (attrs interleaved with
// positional items; no `:label` slots, retired D014).
fn (mut p ProgramParser) parse_computed_element_body(start Position) !ProgramNode {
	if p.peek_kind() == .rbrack {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: '[?element] requires a NAME-EXPR'
			pos:     p.peek().pos
		}
	}
	name_expr := p.parse_atom()!
	// the static element body's one grammar (parse_element_body): a `name=value`
	// after body content in a body carrying no `$` value is the data reading's
	// body text (RULED: ATTRB-1), a prose body is PROSE-1's data reading
	body := p.parse_element_body(start, false, '', false)!
	p.expect(.rbrack, "']' (closing [?element])")!
	return ProgramNode(program_literal(ProgramLiteralFields{
		kind:      .cx_element
		name:      ''
		items:     body.items
		slots:     body.slots
		attrs:     body.attrs
		prose_body: body.prose
		pos:       start
		x: program_literal_x(ProgramLiteralX{name_expr: ProgramNode(name_expr)})
	}))
}

// parse_computed_name_subform parses the `[?name NAME-EXPR]` sub-form
// (grammar [127v]; cx-core-code:spec/03-approved/core/code.md §6.4.2) used in the name slot of [set-attr]
// / [rename]. Cursor is AT the `name` directive_name token (the lexer
// consumed the `[?` opener). Returns a ProgramDirective{name:'name'} whose
// single positional slot is NAME-EXPR; eval_modify resolves it via the shared
// name-coercion rule.
fn (mut p ProgramParser) parse_computed_name_subform() !ProgramNode {
	name_tok := p.expect(.directive_name, "'name' directive")!
	if name_tok.text != 'name' {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: "expected [?name …] in modify name slot, got '[?${name_tok.text}]'"
			pos:     name_tok.pos
		}
	}
	name_expr := p.parse_atom()!
	p.expect(.rbrack, "']' (closing [?name])")!
	return ProgramNode(program_directive(ProgramDirectiveFields{
		name:  'name'
		slots: [ProgramSlot{ kind: .positional, value: name_expr }]
		pos:   name_tok.pos
	}))
}

// parse_eval_tree_body parses `[?eval TREE [context MAP]? [opts MAP]?]`
// (grammar [127z]; cx-core-code:spec/03-approved/core/code.md §6.4.4). Cursor is just AFTER the `eval`
// directive-name token. Encoding: positional slot 0 = TREE; optional labeled
// slots 'context' / 'opts' carry the clause-child MAP exprs. The `[context …]`
// and `[opts …]` clauses are bracketed (not generic exprs), distinguished by a
// `[` head whose first token is the clause keyword.
fn (mut p ProgramParser) parse_eval_tree_body(start Position) !ProgramNode {
	if p.peek_kind() == .rbrack {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: '[?eval] requires a TREE expression'
			pos:     p.peek().pos
		}
	}
	mut slots := []ProgramSlot{}
	// Positional TREE.
	slots << ProgramSlot{
		kind:  .positional
		value: p.parse_atom()!
	}
	// Optional [context MAP] / [opts MAP] clause-children, any order.
	for p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident
	    && (p.peek_at(1).text == 'context' || p.peek_at(1).text == 'opts') {
		p.advance() // '['
		kw := p.advance() // 'context' | 'opts'
		val := p.parse_atom()!
		p.expect(.rbrack, "']' (closing [${kw.text} …] clause)")!
		slots << ProgramSlot{
			kind:  .labeled
			label: kw.text
			value: val
		}
	}
	p.expect(.rbrack, "']' (closing [?eval])")!
	return ProgramNode(program_directive(ProgramDirectiveFields{
		name:  'eval'
		slots: slots
		pos:   start
	}))
}

// ── Patterns ────────────────────────────────────────────────────────────────

fn (mut p ProgramParser) parse_pattern_body_from_inside(start Position) !ProgramPattern {
	head := p.parse_pattern_head()!
	mut attrs := []ProgramPatternAttr{}
	mut direct := false
	mut body := []ProgramNode{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		if p.peek_kind() == .at || p.peek_kind() == .at_bang {
			attrs << p.parse_pattern_attr()!
			continue
		}
		// `direct=true` adjacency modifier ([126f]); the current surface
		// (replacing the retired `:direct` colon slot).
		if p.peek_kind() == .ident && p.peek().text == 'direct'
		   && p.peek_kind_at(1) == .eq {
			p.advance() // 'direct'
			p.advance() // '='
			val_tok := p.advance() // 'true' / 'false'
			direct = val_tok.text == 'true'
			continue
		}
		// Plain attribute equality test `name=VALUE` (cx-core-code:spec/03-approved/core/code.md §5.2
		// rule 9): the pattern-position dual of the `name=value`
		// element-construction surface — a structural-equality test on the
		// candidate's `name` attribute. Detected by the ident-then-`=`
		// pair; positional body items that start with a bare ident don't
		// satisfy the lookahead.
		if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
			attrs << p.parse_plain_pattern_attr()!
			continue
		}
		body << p.parse_pattern_body_item()!
	}
	p.expect(.rbrack, "']' (closing pattern)")!
	// cx-private#1809 §19 (RULED: GAPS-1): a rest-bind `*$r` ([140f]) is an
	// element pattern body's LAST item — it binds the children after the
	// fixed items. Anywhere else it has no "remaining children" to bind.
	for i, it in body {
		if it is ProgramBinding && it.is_rest() && i != body.len - 1 {
			return ParseError{
				message: 'a rest-bind `*\$' + it.name + '` must be the last item of an element pattern body — it binds the children after the fixed items (code.md §5.2 rule 7)'
				pos:     it.pos()
			}
		}
	}
	return ProgramPattern{
		head:   head
		attrs:  attrs
		direct: direct
		body:   body
		pos:    start
	}
}

fn (p ProgramParser) peek_at(offset int) ProgramToken {
	idx := p.pos + offset
	if idx >= p.tokens.len {
		return p.tokens[p.tokens.len - 1]
	}
	return p.tokens[idx]
}

fn (mut p ProgramParser) parse_pattern_head() !ProgramPatternHead {
	match p.peek_kind() {
		.double_star {
			p.advance()
			bind := p.parse_optional_bind()!
			return ProgramPatternHead{ kind: .deep, value: '**', bind: bind }
		}
		.star {
			p.advance()
			bind := p.parse_optional_bind()!
			return ProgramPatternHead{ kind: .wildcard, value: '*', bind: bind }
		}
		.colon {
			p.advance()
			name := p.expect(.ident, 'type-guard name after :')!
			bind := p.parse_optional_bind()!
			return ProgramPatternHead{ kind: .type_guard, value: name.text, bind: bind }
		}
		.ident {
			n := p.advance()
			// A Name head takes its head-bind only when the `$` is GLUED to
			// the name — `[cat$n]` — the byte after the name IS the `$`
			// (grammar [126a]; #1172, RULED: 1172-Q1a). A whitespace-separated
			// `$n` is a body item ([126g]): `[user $a $b]` binds positionally
			// and `[name $n]` auto-unwraps under §5.2 rule 5. Consuming the
			// spaced form greedily would mis-parse `[user $a $b]` as
			// head-bind=$a + body=[$b].
			mut bind := ''
			if p.peek_kind() == .dollar && p.peek().pos.offset == n.pos.offset + n.text.len {
				bind = p.parse_optional_bind()!
				if p.peek_kind() == .dot {
					return ParseError{
						message: 'pattern head binding may not include path steps'
						pos:     p.peek().pos
					}
				}
			}
			return ProgramPatternHead{ kind: .named, value: n.text, bind: bind }
		}
		.dollar {
			// Bare `$bind` head: per §5, when the head slot is purely a
			// binding (no name), it matches any element and binds it.
			// Treat as `*$bind`.
			bind_tok := p.parse_binding_with_path()!
			if bind_tok.path().len > 0 {
				return ParseError{
					message: 'pattern head binding may not include path steps'
					pos:     bind_tok.pos()
				}
			}
			return ProgramPatternHead{ kind: .wildcard, value: '*', bind: bind_tok.name }
		}
		else {
			return ParseError{
				message: "expected pattern head (Name, *, **, :Type, or \$bind), got '${p.peek().text}'"
				pos:     p.peek().pos
			}
		}
	}
}

fn (mut p ProgramParser) parse_optional_bind() !string {
	if p.peek_kind() != .dollar {
		return ''
	}
	p.advance()
	t := p.expect(.ident, 'binding name after $')!
	return t.text
}

fn (mut p ProgramParser) parse_pattern_attr() !ProgramPatternAttr {
	if p.peek_kind() == .at_bang {
		p.advance()
		n := p.expect(.ident, 'attribute name after @!')!
		return ProgramPatternAttr{
			kind: .absence
			name: n.text
			op:   ''
		}
	}
	p.expect(.at, "'@'")!
	// `@* $a` — the attribute REST (grammar [126d]; RULED: 1270-Q1). The
	// grammar has admitted this production all along and the parser refused
	// it; this is the arm that implements it. `*` is not an attribute name, so
	// there is nothing to disambiguate against.
	if p.peek_kind() == .star {
		p.advance() // '*'
		if p.peek_kind() != .dollar {
			return ParseError{
				code:    'cx-err:CXER0100'
				message: "the attribute rest `@*` requires a binding — write `@* \$name`"
				pos:     p.peek().pos
			}
		}
		p.advance() // '$'
		b := p.expect(.ident, 'binding name after `@* $`')!
		return ProgramPatternAttr{
			kind: .rest
			name: ''
			op:   ''
			bind: b.text
		}
	}
	n := p.expect(.ident, 'attribute name after @')!
	// Attribute value-kind test `@name::T` (cx-core-code:spec/03-approved/core/code.md §5.2 rule 14,
	// attribute position): tests the attribute value's CXDM kind.
	if p.peek_kind() == .double_colon {
		p.advance()
		tt := p.parse_type_kind_name()!
		return ProgramPatternAttr{
			kind:      .type_test
			name:      n.text
			op:        ''
			type_name: tt
		}
	}
	match p.peek_kind() {
		.eq, .neq, .lt, .le, .gt, .ge {
			op_tok := p.advance()
			// Bareword RHS in `@attr=VALUE` (pattern attrs + path
			// predicates) is a STRING literal, matching how attribute
			// values are written bare in CX data (`[foo v=keep]` is the
			// string "keep"). So `[@v=keep]` matches the string-valued
			// attribute, not a binding/call named `keep`. Typed and
			// referenced RHS forms ($binding, number, bool, quoted string,
			// paren-group) keep their normal expression parse.
			// #923 (RULED: BC-1): a bare RUN after `=` arrives as one
			// bare_value token and auto-types like the data attr it tests
			// against (`@host=0.0.0.0` tests the STRING '0.0.0.0').
			val := if p.peek_kind() == .bare_value {
				bare_run_literal(p.advance())
			} else if p.peek_kind() == .ident {
				tok := p.advance()
				ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: tok.text
					pos:     tok.pos
				}))
			} else {
				p.parse_atom()!
			}
			kind := if op_tok.kind == .eq {
				ProgramPatternAttrKind.equality
			} else {
				ProgramPatternAttrKind.comparison
			}
			return ProgramPatternAttr{
				kind:  kind
				name:  n.text
				op:    op_tok.text
				value: val
			}
		}
		else {
			return ProgramPatternAttr{
				kind: .existence
				name: n.text
				op:   ''
			}
		}
	}
}

// parse_plain_pattern_attr parses a plain (non-`@`) attribute-equality
// test `name=VALUE` in pattern body position (cx-core-code:spec/03-approved/core/code.md §5.2 rule 9).
// The cursor is on the attribute-name ident. A bareword RHS is a string
// literal (matching the CX data convention `[foo v=keep]` ⇒ "keep");
// typed / quoted / referenced RHS forms keep their normal expression
// parse. Emits a `.equality` `ProgramPatternAttr` — identical to the
// `@name=VALUE` form (rule 6 equality), so the matcher path is shared.
fn (mut p ProgramParser) parse_plain_pattern_attr() !ProgramPatternAttr {
	n := p.expect(.ident, 'plain attribute name')!
	p.expect(.eq, "'=' after plain attribute name")!
	// #923 (RULED: BC-1): bare runs auto-type like the data attr they test.
	val := if p.peek_kind() == .bare_value {
		bare_run_literal(p.advance())
	} else if p.peek_kind() == .ident {
		tok := p.advance()
		ProgramNode(program_literal(ProgramLiteralFields{
			kind:    .string_lit
			str_val: tok.text
			pos:     tok.pos
		}))
	} else {
		p.parse_atom()!
	}
	return ProgramPatternAttr{
		kind:  .equality
		name:  n.text
		op:    '='
		value: val
	}
}

fn (mut p ProgramParser) parse_pattern_body_item() !ProgramNode {
	match p.peek_kind() {
		.lbrack {
			return p.parse_bracket(.pattern)!
		}
		.dollar {
			return p.parse_binding_with_path()!
		}
		.star {
			// cx-private#1809 §19 (RULED: GAPS-1): `*` GLUED to `$name` — no
			// whitespace — is the rest-bind [140f] here as in a sequence pattern,
			// the same glue rule the call spread reads (at_call_spread). The
			// SPACED `* $r` stays two items: the wildcard, then a bind.
			if p.at_call_spread() {
				return p.parse_rest_bind()!
			}
			t := p.advance()
			return ProgramWildcard{ deep: false, pos: t.pos }
		}
		.double_star {
			t := p.advance()
			return ProgramWildcard{ deep: true, pos: t.pos }
		}
		else {
			return ParseError{
				message: "expected pattern body item ([..], \$bind, *, **), got '${p.peek().text}'"
				pos:     p.peek().pos
			}
		}
	}
}

// parse_match_pattern parses one MatchPattern (grammar [140a]) — the
// pattern surface of a `[?match]` `[case …]` arm. It dispatches across the
// full §5.2 pattern vocabulary: element patterns (`[head …]`), scalar
// literals (rule 8), map / sequence / array patterns (rules 11–13), typed
// binds (`$n::T`) and anonymous type-tests (`_::T`, rule 14), the `_`
// wildcard, and bare `$bind`. Collection patterns recurse through this same
// entry point for their item / value patterns.
fn (mut p ProgramParser) parse_match_pattern() !ProgramNode {
	match p.peek_kind() {
		.lbrack {
			// Array pattern `[1, $x, 3]` vs element pattern `[head …]`
			// (grammar [140e]): the array form is a comma-separated,
			// head-less item list. A top-level comma OR a non-element-head
			// first token signals the array form.
			if p.array_pattern_ahead() {
				return p.parse_array_pattern()!
			}
			return p.parse_bracket(.pattern)!
		}
		.lparen {
			return p.parse_seq_pattern()!
		}
		.lbrace {
			return p.parse_map_pattern()!
		}
		.dollar {
			return p.parse_binding_pattern()!
		}
		.ident {
			// `_::T` anonymous value-kind test (rule 14). Bare `_` and all
			// other barewords (atoms / string scalars) fall through to
			// parse_atom, preserving the existing wildcard / scalar parse.
			if p.peek().text == '_' && p.peek_kind_at(1) == .double_colon {
				return p.parse_underscore_typetest()!
			}
			return p.parse_atom()!
		}
		else {
			return p.parse_atom()!
		}
	}
}

// try_for_pattern_slot reads the [129b] `[in PATTERN SRC]` pattern slot with
// parse_match_pattern — THE [140a] MatchPattern reader, shared with the
// `[case …]` arm and the single-arm `[?match]` slot (#1141 / FE-3: one pattern
// grammar, one reader, three positions).
//
// Returns the pattern when the clause carries TWO operands; returns `none`
// with the cursor RESTORED when it carries one — the caller then reads that
// single operand as the SOURCE in expression mode, which is what every
// pre-#1141 bare-source shape must keep doing byte-for-byte.
//
// The cursor is NOT on `$` (the caller routes a `$`-led slot to its own
// branch: a binding may carry path steps or a byte-adjacent slice postfix,
// and in both of those the binding IS the source).
fn (mut p ProgramParser) try_for_pattern_slot() ?ProgramNode {
	saved := p.save()
	pat := p.parse_match_pattern() or {
		// Not readable as a pattern at all — the operand is the source.
		p.restore(saved)
		return none
	}
	if p.peek_kind() == .rbrack {
		// ONE operand: `[in SRC]`. Restore so the source is read in
		// EXPRESSION mode — a sequence / map / array literal source must not
		// be frozen into its pattern reading.
		p.restore(saved)
		return none
	}
	// A byte-ADJACENT next token is a POSTFIX on the operand just read (a
	// slice `[1:2]`, a path step `/name`, an `@attr`), never a second operand —
	// so the clause still carries ONE operand and that operand is the source.
	//
	// The `[`-led ELEMENT pattern is EXEMPT: its pre-#1141 rule was the bare
	// "next token is not `]`" test, and this slot's element reading is the
	// shipped surface, kept byte-identical. Every kind the adjacency test
	// guards is newly admitted here, so the guard can only narrow what #1141
	// adds — it cannot re-decide anything that parsed before.
	if pat !is ProgramPattern && p.cur_adjacent_to_prev() {
		p.restore(saved)
		return none
	}
	return pat
}

// array_pattern_ahead decides whether a `[`-led pattern is an array
// pattern (grammar [140e]) or an element pattern. The cursor is on the
// opening `[`.
fn (p ProgramParser) array_pattern_ahead() bool {
	if p.top_level_comma_in_bracket() {
		return true
	}
	if p.one_item_array_pattern_ahead() {
		return true
	}
	first := p.peek_kind_at(1)
	// Element-head starters: Name / * / ** / :Type / $bind, plus the
	// operator-head element forms (`[+ …]`).
	if first == .ident || first == .star || first == .double_star
	   || first == .colon || first == .dollar {
		return false
	}
	if is_element_head_token(first) {
		return false
	}
	// Anything else as the first inner token (number / string / bool /
	// nested `(` `{` `[`) — a head-less item, so an array pattern.
	return true
}

// one_item_array_pattern_ahead — the comma-less array patterns (GAPS-2,
// #1819 §5 and §14). `[$k, $j]` is a two-item array pattern, so `[$k]` — one
// binding, optionally typed `[$k::T]`, and nothing else before the `]` — is
// the one-item array pattern: it matches a one-item array and binds its item
// (gap-205-one-item-array-pattern), where it read as an element pattern that
// matched an array of any length and bound the whole of it. A rest carrying a
// type test, `[*$xs::T]` (or the anonymous `[*_::T]`), is an array pattern
// for the same reason (gap-214-typed-rest): the glued `[*$x]` stays the
// wildcard head-bind of rule 2, which takes no `::`. The cursor is on `[`.
fn (p ProgramParser) one_item_array_pattern_ahead() bool {
	mut i := 1
	if p.peek_kind_at(i) == .star {
		// `[*$xs::T]` / `[*_::T]` — a typed rest, glued.
		i++
		if p.peek_kind_at(i) == .dollar {
			i++
		}
		if p.peek_kind_at(i) != .ident {
			return false
		}
		i++
		if p.peek_kind_at(i) != .double_colon {
			return false
		}
		i++
		if p.peek_kind_at(i) != .ident {
			return false
		}
		i++
		return p.peek_kind_at(i) == .rbrack
	}
	if p.peek_kind_at(i) != .dollar {
		return false
	}
	i++
	if p.peek_kind_at(i) != .ident {
		return false
	}
	i++
	if p.peek_kind_at(i) == .double_colon {
		i++
		if p.peek_kind_at(i) != .ident {
			return false
		}
		i++
	}
	return p.peek_kind_at(i) == .rbrack
}

// top_level_comma_in_bracket scans from the opening `[` (current token)
// for a comma directly inside this bracket (depth 1).
fn (p ProgramParser) top_level_comma_in_bracket() bool {
	mut depth := 0
	mut i := p.pos
	for i < p.tokens.len {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[i].kind
		match k {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace { depth++ }
			.rbrack, .rparen, .rbrace {
				depth--
				if depth == 0 {
					return false
				}
			}
			.comma {
				if depth == 1 {
					return true
				}
			}
			.eof { return false }
			else {}
		}
		i++
	}
	return false
}

// parse_seq_pattern parses a sequence pattern `(p1, p2, …, *$rest)`
// (grammar [140d]). Closed (exact arity) unless a trailing `*$rest` is
// present.
fn (mut p ProgramParser) parse_seq_pattern() !ProgramNode {
	start := p.peek().pos
	p.expect(.lparen, "'(' (opening sequence pattern)")!
	mut items := []ProgramNode{}
	mut rest_seen := false
	for p.peek_kind() != .rparen && p.peek_kind() != .eof {
		if items.len > 0 {
			p.expect(.comma, "',' (sequence pattern separator)")!
		}
		if p.peek_kind() == .star {
			// GAPS-1 (#1810 §8): the rest may stand at ANY one position —
			// first, middle or last (`('graph {', *$body, '}')`,
			// `[*$rest, $a, $b]`); a second rest has no single reading.
			if rest_seen {
				return ParseError{
					message: 'a sequence pattern takes at most one rest `*\$name` — the items around one rest are matched from both ends (code.md §5.2)'
					pos:     p.peek().pos
				}
			}
			rest_seen = true
			items << p.parse_rest_bind()!
		} else {
			items << p.parse_match_pattern()!
		}
	}
	p.expect(.rparen, "')' (closing sequence pattern)")!
	return program_literal(ProgramLiteralFields{
		kind:  .sequence_lit
		items: items
		pos:   start
	})
}

// parse_array_pattern parses an array pattern `[p1, p2, …, *$rest]`
// (grammar [140e]). Closed unless a trailing `*$rest` is present.
fn (mut p ProgramParser) parse_array_pattern() !ProgramNode {
	start := p.peek().pos
	p.expect(.lbrack, "'[' (opening array pattern)")!
	mut items := []ProgramNode{}
	mut rest_seen := false
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		if items.len > 0 {
			p.expect(.comma, "',' (array pattern separator)")!
		}
		if p.peek_kind() == .star {
			// GAPS-1 (#1810 §8): the rest may stand at ANY one position —
			// first, middle or last (`('graph {', *$body, '}')`,
			// `[*$rest, $a, $b]`); a second rest has no single reading.
			if rest_seen {
				return ParseError{
					message: 'a array pattern takes at most one rest `*\$name` — the items around one rest are matched from both ends (code.md §5.2)'
					pos:     p.peek().pos
				}
			}
			rest_seen = true
			items << p.parse_rest_bind()!
		} else {
			items << p.parse_match_pattern()!
		}
	}
	p.expect(.rbrack, "']' (closing array pattern)")!
	return program_literal(ProgramLiteralFields{
		kind:  .array_lit
		items: items
		pos:   start
	})
}

// parse_map_pattern parses a map pattern `{k: p, …, *$rest}`
// (grammar [140c]). Open (subset) match by key; an optional trailing
// `*$rest` binds the unmatched pairs as a Map. The rest entry is stored
// with an empty-string key and a `ProgramBinding{is_rest: true}` value.
fn (mut p ProgramParser) parse_map_pattern() !ProgramNode {
	start := p.peek().pos
	p.expect(.lbrace, "'{' (opening map pattern)")!
	mut keys := []string{}
	mut key_kinds := []string{}
	mut items := []ProgramNode{}
	for p.peek_kind() != .rbrace && p.peek_kind() != .eof {
		if keys.len > 0 {
			p.expect(.comma, "',' (map pattern separator)")!
		}
		if p.peek_kind() == .star {
			keys << ''
			key_kinds << ''
			items << p.parse_rest_bind()!
			continue
		}
		key_tok := p.peek()
		// RULED: CKEY-1 — a pattern names a COMPOUND key as a literal writes
		// one (`{(3, 4): $v}`): the same read, the same canonical image.
		if key_tok.kind in [.lparen, .lbrack] && p.source != '' {
			ck_key, ck_kind, _ := p.parse_compound_map_key()!
			p.expect(.colon, "':' after map pattern key")!
			ck_val := p.parse_match_pattern()!
			keys << ck_key
			key_kinds << ck_kind
			items << ck_val
			continue
		}
		// #777 (RULED: 777-1a): a pattern names the same key kinds a literal
		// can write — the grammar admission and the kind carriage are the
		// same rule on both sides, or a bool-keyed map would be writable and
		// unmatchable.
		key := match key_tok.kind {
			.string_lit { p.advance().text }
			.ident      { p.advance().text }
			.number_lit { p.advance().text }
			.bool_lit   { p.advance().text }
			.date_lit   { p.advance().text }
			.datetime_lit { p.advance().text }
			else {
				return ParseError{
					message: "expected map pattern key (string/ident/number/bool/date/datetime), got '${key_tok.text}'"
					pos:     key_tok.pos
				}
			}
		}
		p.expect(.colon, "':' after map pattern key")!
		val := p.parse_match_pattern()!
		keys << key
		key_kinds << if key_tok.kind in [.string_lit, .ident] { 'string' } else { '' }
		items << val
	}
	p.expect(.rbrace, "'}' (closing map pattern)")!
	return program_literal(ProgramLiteralFields{
		kind:      .map_lit
		items:     items
		pos:       start
		x: program_literal_x(ProgramLiteralX{keys: keys, key_kinds: key_kinds})
	})
}

// parse_rest_bind parses a rest-capture `*$name` (grammar [140f]) into a
// `ProgramBinding{is_rest: true}`. The cursor is on the `*`.
fn (mut p ProgramParser) parse_rest_bind() !ProgramNode {
	start := p.peek().pos
	p.expect(.star, "'*' (rest-bind)")!
	// GAPS-2 (#1819 §15): `*_` is the ANONYMOUS rest — `[$a, $b, *_]` takes
	// the first two items and ignores the rest, as `_` is the anonymous item
	// (gap-215-anonymous-rest). It binds nothing.
	mut name := '_'
	if p.peek_kind() == .ident && p.peek().text == '_' {
		p.advance()
	} else {
		bind := p.parse_binding_with_path()!
		if bind.path().len > 0 {
			return ParseError{
				message: 'rest-bind `*\$name` may not include path steps'
				pos:     bind.pos()
			}
		}
		name = bind.name
	}
	// GAPS-2 (#1819 §14): a rest takes a value-kind test, `*$xs::string` —
	// every item it collects must pass it, as `$x::string` tests one item
	// (gap-214-typed-rest).
	mut tt := ''
	if p.peek_kind() == .double_colon {
		p.advance()
		tt = p.parse_type_kind_name()!
	}
	return program_binding(ProgramBindingFields{
		name:      name
		is_rest:   true
		type_test: tt
		pos:       start
	})
}

// at_call_spread reports whether the cursor is at a spread: a `*` immediately
// followed — no whitespace — by `$` ([125h], RULED: SPREAD-1, #1686), or by
// the `[` / `(` / `[?` opening a computed value (GAPS-1, #1810 §11–§13).
// Read-only. The glue is what keeps the other `*` in argument position,
// `[$range lo *]`'s open end ([125e]), and the refusal of a bare `*` anywhere
// else, exactly as they were.
fn (p ProgramParser) at_call_spread() bool {
	if p.peek_kind() != .star {
		return false
	}
	nk := p.peek_kind_at(1)
	if nk != .dollar && nk != .lbrack && nk != .lparen && nk != .directive_name {
		return false
	}
	star := p.peek()
	return p.peek_at(1).pos.offset == star.pos.offset + star.text.len
}

// parse_call_spread parses a spread. A bare `*$name` is a
// `ProgramBinding{is_rest: true}` — the same node the pattern rest-bind
// ([140f]) produces, which is what it mirrors: the pattern takes a sequence
// apart into a rest, the spread puts one back. Any other spread operand — a
// call, a literal, a binding with a path (`*[$sort $xs]`, `*(1, 2)`,
// `*$m.rows`) — is the COMPUTED spread (GAPS-1, #1810 §12): a
// program_spread_name call carrying that expression. The evaluator
// contributes the value's items there, each as its own item (code.md §6.3).
// The cursor is on the `*`.
fn (mut p ProgramParser) parse_call_spread() !ProgramNode {
	start := p.peek().pos
	p.expect(.star, "'*' (spread)")!
	value := p.parse_expr()!
	if value is ProgramBinding && value.path().len == 0 && value.type_test() == '' && !value.is_rest() {
		return program_binding(ProgramBindingFields{
			name:    value.name
			is_rest: true
			pos:     start
		})
	}
	return program_call(ProgramCallFields{
		name:          program_spread_name
		args:          [value]
		explicit_call: false
		pos:           start
	})
}

// parse_binding_pattern parses a `$name` bind pattern, optionally a typed
// bind `$name::T` (grammar [140g]). Path steps are illegal in pattern
// position.
fn (mut p ProgramParser) parse_binding_pattern() !ProgramNode {
	start := p.peek().pos
	bind := p.parse_binding_with_path()!
	if bind.path().len > 0 {
		return ParseError{
			message: 'pattern binding `\$name` may not include path steps'
			pos:     bind.pos()
		}
	}
	mut tt := ''
	if p.peek_kind() == .double_colon {
		p.advance()
		tt = p.parse_type_kind_name()!
	}
	return program_binding(ProgramBindingFields{
		name:      bind.name
		type_test: tt
		pos:       start
	})
}

// parse_underscore_typetest parses an anonymous value-kind test `_::T`
// (grammar [140g]) into `ProgramBinding{name: "_", type_test: T}`. The
// cursor is on the `_` ident; the following `::` is confirmed by the
// caller.
fn (mut p ProgramParser) parse_underscore_typetest() !ProgramNode {
	start := p.peek().pos
	p.advance() // '_'
	p.advance() // '::'
	tt := p.parse_type_kind_name()!
	return program_binding(ProgramBindingFields{
		name:      '_'
		type_test: tt
		pos:       start
	})
}

// parse_type_kind_name parses the KindName after a `::` value-kind test
// (grammar [26] / [140g]). A single identifier — the CXDM kind name.
fn (mut p ProgramParser) parse_type_kind_name() !string {
	t := p.expect(.ident, 'value-kind name after ::')!
	// cx-private#1821 §1 (gap-277, RULED: GAPS-2): a lowercase word after
	// `::` that is not a [157] KindName is refused HERE, at load, naming the
	// known kinds. It used to load, and the evaluator's
	// `parse_type_expr(t) or { return true }` then let the test admit every
	// value, so a type guard spelled `::integer` / `::numeric` / `::str`
	// became a wildcard at exit 0. A capitalized word is an element-name
	// type (code.md §12.7) and stays admitted.
	if t.text.len > 0 && t.text[0] >= `a` && t.text[0] <= `z` && !is_reserved_kind_name(t.text) {
		return ParseError{
			message:           'unknown kind name `${t.text}` after :: — a value-kind test names one of ${kind_names.join(', ')} (or a capitalized element-name)'
			pos:               t.pos
			program_committed: true
		}
	}
	return t.text
}

// ── Directives ──────────────────────────────────────────────────────────────

fn (mut p ProgramParser) parse_directive() !ProgramNode {
	// The lexer consumed `[?` and emitted a `directive_name` token
	// carrying the name verbatim; the parser does not see a separate
	// `ldirective` opener. The closing `]` is a normal rbrack.
	name_tok := p.expect(.directive_name, 'directive name')!
	// `[?cx …]` is the CXDirective / PI-config namespace (grammar [34];
	// the [59a] note: the bare name `cx` is NOT an EvalName), NOT a §4.1
	// program directive — classify it BEFORE the registry lookup (#421).
	// The program reading of a CXDirective IS the data reading (code.md
	// §13: resolution is opt-in; with no include root the directive is
	// preserved verbatim), so the verbatim span is delegated to the data
	// reader and carried as a `node_lit` literal — the same DATA↔PROGRAM
	// seam as `[#…#]` / `&…;` / `[!…]`. A byte-adjacent `:` after the
	// head (`[?cx:fn …]`) is the module EvalDirective form, NOT a
	// CXDirective (grammar [59a] disambiguation note) — it stays on the
	// registry path below and fails closed there.
	if name_tok.text == 'cx'
	   && !(p.peek_kind() == .colon
	   && p.peek().pos.offset == name_tok.pos.offset + 2 + name_tok.text.len) {
		return p.parse_cx_config_directive(name_tok)!
	}
	// Registry membership check per cx-core-code:spec/03-approved/core/code.md §4.1. The 'test-*'
	// prefix is reserved for fixture-only helpers per conformance/
	// code.txt §Format (the "Fixture-only test helpers" subsection);
	// the parser accepts them so conformance fixtures parse cleanly.
	// The evaluator then dispatches them via the conformance-mode
	// helper table; outside that mode the evaluator rejects them.
	if !is_directive_name(name_tok.text) && !name_tok.text.starts_with('test-') {
		// #1058 T1.5 — the §4.1 registry is CLOSED and enumerable, so a miss
		// can name the candidate and not only the registry: `[?foreach]` is
		// three edits from `[?for]`. `suggestion_suffix` answers '' when
		// nothing is close enough, so the message is unchanged for a name
		// that is not a typo.
		return ParseError{
			message:           "unknown directive '[?${name_tok.text}]' — not in §4.1 registry" +
				suggestion_suffix(name_tok.text, directive_names, '[?', ']')
			pos:               name_tok.pos
			unknown_directive: true
		}
	}
	// Special-form: for-comprehension has its own clause grammar.
	// three outer-container heads:
	//   `[?for]`       → outer .sequence (default)
	//   `[?for-array]` → outer .array (preserves Array outer)
	//   `[?for-map]`   → outer .map (requires `:yield-map`)
	if name_tok.text == 'for' {
		return p.parse_for_comp_body(name_tok.pos, ProgramForCompOuterForm.sequence)!
	}
	if name_tok.text == 'for-array' {
		return p.parse_for_comp_body(name_tok.pos, ProgramForCompOuterForm.array)!
	}
	if name_tok.text == 'for-map' {
		return p.parse_for_comp_body(name_tok.pos, ProgramForCompOuterForm.map)!
	}
	// Special-form: [?let $name = expr :in body] uses the
	// canonical surface from cx-core-code:spec/03-approved/core/code.md §8.5 with structural `=`.
	if name_tok.text == 'let' {
		return p.parse_let_body(name_tok.pos)!
	}
	// Special-form: [?loop [= $x INIT]… BODY] (cx-core-code:spec/03-approved/core/code.md §8.15, #550) —
	// the same positional `[= …]`-clauses-then-body shape as [?let]; eval
	// extracts the loop bindings and drives the body under the
	// [break]/[continue] tail contract.
	if name_tok.text == 'loop' {
		return p.parse_loop_body(name_tok.pos)!
	}
	// Special-form: [?do E …] (cx-core-code:spec/03-approved/core/code.md §8.14, #550) — one-or-more
	// positional effect expressions, evaluated in order.
	if name_tok.text == 'do' {
		return p.parse_do_body(name_tok.pos)!
	}
	// Special-form: [?match] accepts ONLY the clause-child form
	// `[?match X [case P R] … [else R]]` (and the 2-arg single-arm
	// `[?match X [pat] [yield E]]`). The legacy `:case/:when/:else/:where/
	// :yield` colon-slot SOURCE surface is RETIRED (D014) — no dual-accept:
	// a `:NAME` token parses as an atom positional and fails the arm
	// validators. Clause children are reshaped into the labeled-slot
	// ENCODING `eval_match_*` consumes (that internal encoding stays — only
	// user-written colon-slot source is gone). The case clause's first item
	// is a PATTERN (pattern-mode parse).
	if name_tok.text == 'match' {
		return p.parse_match_body(name_tok.pos)!
	}
	// Special-form: [?modify Expr PathExpr Action+]
	// (productions [141]-[148e]). The second positional slot MUST be a
	// PathExpr (CXPath focus); action clauses have heterogeneous arities
	// (`[delete]` carries nothing; `[set-attr …]` carries two operands)
	// so they're handled by parse_modify_action rather than the generic
	// labeled-slot path. See cx-core-code:spec/03-approved/core/code.md §8.10.
	if name_tok.text == 'modify' {
		return p.parse_modify_body(name_tok.pos)!
	}
	// Special-form: [?with-open (expr) $binding ... body+]
	// (production [127f]). Opener `(expr) $binding` pairs precede a
	// non-empty body; openers and body are distinguished by lookahead
	// (an expr immediately followed by `$` is an opener).
	if name_tok.text == 'with-open' {
		return p.parse_with_open_body(name_tok.pos)!
	}
	// Special-form: [?with-scope {fields} :do body+]
	// (production [127g]). A leading fields expr, the `:do` keyword, then
	// a non-empty body.
	if name_tok.text == 'with-scope' {
		return p.parse_with_scope_body(name_tok.pos)!
	}
	// Special-form: [?with-caps [deny CAP (resource)?]+ BODY] (production
	// [167], cx-core-code:spec/03-approved/core/security.md §3). One-or-more `[deny …]` clauses
	// (bracketed, NOT normal exprs) precede a single body expr; encoded as
	// labeled 'deny' / 'deny-resource' slots + the positional body.
	if name_tok.text == 'with-caps' {
		return p.parse_with_caps_body(name_tok.pos)!
	}
	// Special-form: [?str "…"] compile-time string interpolation
	// (production [127r] StrDirective). The single child is a string
	// literal whose content the program parser scans for `{…}` holes —
	// the literal text is opaque to the [10a] string lexer, so the
	// brace-hole scan lives here (same opaque-body pattern as
	// Interpolation [58]). See parse_str_body / cx-core-code:spec/03-approved/core/code.md §8.12.
	if name_tok.text == 'str' {
		return p.parse_str_body(name_tok.pos)!
	}
	// Special-form: [?element NAME-EXPR attr=v … body …] (grammar [127s]).
	// Produces a cx_element literal with name_expr — the body grammar is the
	// element body (attrs interleaved with items), not generic directive slots.
	if name_tok.text == 'element' {
		return p.parse_computed_element_body(name_tok.pos)!
	}
	// Special-form: [?eval TREE [context MAP]? [opts MAP]?] (grammar [127z]).
	// The optional [context …] / [opts …] clauses are bracketed clause-children
	// (like [?modify] actions), encoded as labeled 'context' / 'opts' slots so
	// eval reads them uniformly; the leading TREE is a positional slot.
	if name_tok.text == 'eval' {
		return p.parse_eval_tree_body(name_tok.pos)!
	}
	// Special-form: [?fn (params) body] / [?fn $x body]. The paren parameter
	// list `($a $b …)` is space-separated `$`-bindings (NOT a comma-sequence),
	// so it cannot go through the generic positional-slot path
	// (parse_paren_or_sequence expects commas). See parse_fn_body.
	if name_tok.text == 'fn' {
		return p.parse_fn_body(name_tok.pos)!
	}
	// Module directives [?lib] / [?const] / [?def] (cx-core-code:spec/03-approved/core/code.md §12):
	// capture the raw directive source span and defer structural parsing
	// to parse_lib / parse_const / parse_def at eval time. Per
	// the program-level [?def] uses the single §12.2 surface
	// (`[?def name (params) body]`) — the same parser the module loader
	// uses — so there is one [?def] surface, not two. ([?fn] lambdas keep
	// their own structural parse.)
	if name_tok.text == 'lib' || name_tok.text == 'const' || name_tok.text == 'def' {
		return p.parse_module_directive(name_tok)!
	}
	mut slots := []ProgramSlot{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		slots << p.parse_directive_slot(name_tok.text)!
	}
	p.expect(.rbrack, "']' (closing directive)")!
	if name_tok.text == 'if' {
		if_branch_one_form(slots)!
	}
	return program_directive(ProgramDirectiveFields{
		name:  name_tok.text
		slots: slots
		pos:   name_tok.pos
	})
}

// if_branch_one_form refuses an `[?if]` branch clause that does not hold
// more than one form (GAPS-1, cx-private#1813 §14; code.md §8.3): `[then a b]`
// answered `b` and dropped `a` silently, while `[case]`, `[?let]` and the
// clauses of `[?if]` itself already refuse an extra form. In an expression
// language a non-final pure form is dead code; `[?do]` sequences effects.
fn if_branch_one_form(slots []ProgramSlot) ! {
	for s in slots {
		if s.kind != .positional {
			continue
		}
		v := s.value
		if v is ProgramLiteral {
			if v.kind == .cx_element && (v.name() == 'then' || v.name() == 'else')
				&& v.items().len > 1 {
				return ParseError{
					message: '[${v.name()} …] takes one form, got ${v.items().len} — a branch is one expression, as a [case] arm and a [?let] body are; to sequence effects write [${v.name()} [?do A B]] (code.md §8.3)'
					pos:     v.pos()
				}
			}
		}
	}
}

// parse_directive_slot reads one slot. surface: every directive
// modifier is either a scalar attribute (`name=value`) or a clause-child
// element (`[name …]`); the legacy `:label V` surface was removed.
// `find` and `match` directives switch the first positional
// slot into pattern mode per cx-core-code:spec/03-approved/core/code.md §5.
fn (mut p ProgramParser) parse_directive_slot(directive_name string) !ProgramSlot {
	// scalar modifier as attribute: `name=value` in directive
	// position is equivalent to the legacy `:name value` labeled slot
	// (e.g. `[?retry max=3 …]` ≡ `[?retry :max 3 …]`). Mapped to a labeled
	// slot so directive eval reads it unchanged. A bare ident value
	// (not followed by `(`) is a string scalar, matching element-attr
	// homoiconicity; otherwise the value is any atom.
	if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
		name_tok := p.advance()
		p.advance() // '='
		// #923 (RULED: BC-1): a bare RUN modifier value re-reads as the
		// expression the pre-run grammar saw (`timeout=2ms` stays the
		// duration LITERAL the directive validators sniff, `max=3` the
		// int); an ident-shaped run keeps the string rule below, and a
		// run the old grammar could not read whole (`host=0.0.0.0`)
		// becomes the STRING instead of the old silent garble.
		value := if p.peek_kind() == .bare_value && bare_run_is_lone_ident(p.peek().text) {
			ident_tok := p.advance()
			ProgramNode(program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: ident_tok.text
				pos:     ident_tok.pos
			}))
		} else if p.peek_kind() == .bare_value {
			bare_run_expr_value(p.advance(), p.source)
		} else if p.peek_kind() == .ident && p.peek_kind_at(1) != .lparen {
			ident_tok := p.advance()
			ProgramNode(program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: ident_tok.text
				pos:     ident_tok.pos
			}))
		} else {
			p.parse_atom()!
		}
		return ProgramSlot{
			kind:  .labeled
			label: name_tok.text
			value: value
		}
	}
	// Positional. For find/match, the first positional slot uses
	// pattern mode if and only if the body starts with `[`.
	// GAPS-1 (#1810 §13): a spread among a combinator's positional sources
	// — `[?zip *$rows]` — contributes each item as its own source.
	value := if p.at_call_spread() && directive_name in spread_source_directives {
		p.parse_call_spread()!
	} else if (directive_name == 'find' || directive_name == 'match')
	         && p.peek_kind() == .lbrack {
		p.parse_bracket(.pattern)!
	} else {
		p.parse_atom()!
	}
	return ProgramSlot{
		kind:  .positional
		label: ''
		value: value
	}
}

// spread_source_directives are the combinators whose positional sources are a
// LIST — any number of them, read in order — so a spread among them has a
// meaning: each item of the spread value is one more source (GAPS-1, #1810
// §13; code.md §6.3). A directive whose positional slots each have a fixed
// role (a count, then a source) admits no spread.
const spread_source_directives = ['zip', 'concat']

// parse_fn_body parses `[?fn (params) body]` and `[?fn $x body]`. The
// parameter list `($a $b …)` is a paren-wrapped, space-separated list of
// `$`-bindings (NOT a comma-sequence), so it needs dedicated parsing; the
// single-arg `$x` form and the body expression go through the generic
// positional-slot loop. The slot shape produced is exactly what
// extract_params_and_body()/extract_param_names() already consume: first
// positional slot = parameter list (sequence_lit of $bindings), then the
// positional body slot.
fn (mut p ProgramParser) parse_fn_body(pos Position) !ProgramNode {
	mut slots := []ProgramSlot{}
	if p.peek_kind() == .lparen {
		slots << ProgramSlot{
			kind:  .positional
			label: ''
			value: p.parse_fn_param_list()!
		}
	}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		slots << p.parse_directive_slot('fn')!
	}
	p.expect(.rbrack, "']' (closing [?fn])")!
	return program_directive(ProgramDirectiveFields{
		name:  'fn'
		slots: slots
		pos:   pos
	})
}

// parse_fn_param_list parses a `[?fn]` parameter list into a sequence_lit
// carrying both the ProgramBinding view (`items`) and the [153] §12.2.4 model
// (`def_params`).
//
// FE-4(a) (#1140): §12.2.4's three parameter shapes govern `[?fn]` and
// `[?def]` ALIKE. Before this the two readers disagreed — `[?def]` took
// `($a::int $b=2 *$rest)` through `def_parse_param_list` while `[?fn]` looped
// `parse_atom` and so accepted a bare `$name` only, with a bare parse error
// ("unexpected token '*' in expression position") for every other spec'd
// shape and no written rationale. Needing a rest parameter forced promoting a
// lambda to a module `[?def]`, losing closure capture: the UNIFORM defect
// FE-4 was filed against.
//
// One grammar, ONE reader: the list's verbatim source span is handed to
// `def_parse_param_list` — the very function the module loader uses — so
// "`::T` binds before `=`", "at most one rest", "rest must be last", the
// [153b] whitespace-separated positional default, and every refusal message
// come from the §12.2.4 reader rather than from a second implementation that
// could drift. The ProgramBinding items are DERIVED from its result here, in
// this one place, so nothing downstream sees two truths.
//
// Pattern parameters stay REFUSED-as-deferred (FE-4(b), the packet's refusals
// register): the reader admits `$name`, `$name::T`, `$name=default`,
// `$name::T default` and `*$name` — a `(` / `{` / `[` in parameter position is
// its "expected parameter `$name` …" refusal, not a pattern.
fn (mut p ProgramParser) parse_fn_param_list() !ProgramNode {
	start := p.peek().pos
	if p.source.len == 0 {
		return ParseError{
			message: '[?fn] parameter list requires source text (token-only parse unsupported)'
			pos:     start
		}
	}
	// Span the balanced `( … )` at TOKEN level, then read the SOURCE bytes it
	// covers. Token-level balancing is what makes a bracketed / braced default
	// value (`($opts::map {}`, `($f [?fn ($x) $x]`) safe: a string literal or a
	// raw `[#…#]` span is ONE token, so no delimiter inside one can be
	// miscounted. `.ldirective` / `.directive_name` open a bracket exactly as
	// parse_module_directive's span scan treats them.
	if p.peek_kind() != .lparen {
		return ParseError{
			message: "expected '(' (parameter list)"
			pos:     start
		}
	}
	start_off := p.peek().pos.offset
	mut depth := 0
	mut end_off := -1
	// Spanned token positions, kept so each parameter's Position can be the
	// REAL position of the `$` / `*` token that opens it (DefParam.loc gives a
	// byte offset relative to the slice; the token stream turns it back into
	// line:col). Synthesizing one position for the whole list would blunt every
	// consumer that points at a parameter — the LSP's hover / goto first.
	mut span_toks := []ProgramToken{}
	for p.peek_kind() != .eof {
		t := p.advance()
		span_toks << t
		match t.kind {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace { depth++ }
			.rbrack, .rparen, .rbrace {
				depth--
				if depth == 0 && t.kind == .rparen {
					end_off = t.pos.offset + 1
					break
				}
			}
			else {}
		}
	}
	if end_off < 0 {
		return ParseError{
			message: "[?fn] parameter list unterminated (missing ')')"
			pos:     start
		}
	}
	raw := p.source[start_off..end_off]
	mut cur := DefParseCursor{ src: raw.bytes(), pos: 0 }
	params := def_parse_param_list(mut cur) or {
		return ParseError{
			message: '[?fn] parameter list: ${err.msg()} (the §12.2.4 shapes are `\$name`, `\$name::T`, `\$name=default`, `*\$rest` — grammar [153])'
			pos:     start
		}
	}
	// The derived binding view carries `name` and the `*` rest marker — the two
	// facts a ProgramBinding models with the SAME meaning it has in pattern
	// position. The `::T` annotation is deliberately NOT copied into
	// `type_test`: [140g]'s type_test is a single CXDM KindName while [153f]'s
	// TypeAnnot is a whole Type (`[or Person null]`, `map[string]int`), so
	// putting one in the other's slot would put two grammars in one field.
	// `def_params[i].type_expr_source` is the annotation's only carrier.
	mut items := []ProgramNode{cap: params.len}
	for prm in params {
		items << ProgramNode(program_binding(ProgramBindingFields{
			name:    prm.name
			is_rest: prm.is_rest
			pos:     param_position(span_toks, start_off, prm, start)
		}))
	}
	return program_literal(ProgramLiteralFields{
		kind:       .sequence_lit
		items:      items
		pos:        start
		x: program_literal_x(ProgramLiteralX{def_params: params})
	})
}

// param_position recovers the source Position of one `[?fn]` parameter: its
// DefParam.loc.start is a byte offset into the list's raw slice, so
// `span_start + loc.start` is the absolute offset of the `$` / `*` byte that
// opens it, and the spanned token whose own offset matches is where the line
// and column come from. Falls back to the list's position when the parameter
// carries no loc (nothing in the current reader omits it, but a Position is
// not optional and a wrong one is worse than a coarse one).
fn param_position(span_toks []ProgramToken, span_start int, prm DefParam, fallback Position) Position {
	loc := prm.loc or { return fallback }
	want := span_start + loc.start
	for t in span_toks {
		if t.pos.offset == want {
			return t.pos
		}
	}
	return fallback
}

// ── Let-binding ─────────────────────────────────────────────────────────────

// parse_let_body handles `[?let $name = expr :in body]` per cx-core-code:spec/03-approved/core/code.md
// §8.5. The structural `=` and `:in` keyword aren't directive slots in
// the general sense — they're part of the let surface. Stored as a
// ProgramDirective with three labeled slots ('bind', 'value', 'body') so
// the AST stays uniform under the ProgramDirective shape per ast.md.
// parse_let_destructure_clause reads `[= PATTERN value]` as a [?let]
// destructuring CLAUSE (LETD-1): none — the caller rewinds and reads the
// positional as an expression — when it does not parse as one, or when it is
// the last positional (the body: `[= (1, 2) $x]` there is an equality).
fn (mut p ProgramParser) parse_let_destructure_clause() ?ProgramNode {
	open := p.peek().pos
	p.advance() // '['
	p.advance() // '='
	pat := p.parse_match_pattern() or { return none }
	pe := p.parse_expr() or { return none }
	if p.peek_kind() != .rbrack {
		return none
	}
	p.advance() // ']' closing the clause
	if p.peek_kind() == .rbrack || p.peek_kind() == .eof {
		return none
	}
	return program_call(ProgramCallFields{
		name:          program_let_destructure_name
		args:          [pat, pe]
		explicit_call: false
		pos:           open
	})
}

fn (mut p ProgramParser) parse_let_body(start Position) !ProgramDirective {
	// form: `[?let [= $x v] … BODY]` — positional `[= …]` binding
	// clauses followed by a trailing body expression. Detected by a `[`
	// head (the legacy form leads with `$name`). Stored as positional
	// slots; eval_let extracts the bindings and the body.
	if p.peek_kind() == .lbrack {
		mut slots := []ProgramSlot{}
		for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
			// LETD-1 (GAPS-1, #1810 §6): `[= PATTERN value]` destructures —
			// any [140a] MatchPattern opening `[` / `(` / `{`, read by the
			// SAME parse_match_pattern the single-arm [?match] and the
			// [?for] clause use. Only a clause: a `[= …]` that turns out to be
			// the LAST positional is the body (an equality), re-read as one.
			if p.peek_kind() == .lbrack && p.peek_kind_at(1) == .eq
				&& p.peek_kind_at(2) in [ProgramTokenKind.lbrack, .lparen, .lbrace] {
				saved := p.pos
				if clause := p.parse_let_destructure_clause() {
					slots << ProgramSlot{
						kind:  .positional
						value: clause
					}
					continue
				}
				p.pos = saved
			}
			slots << ProgramSlot{
				kind:  .positional
				value: p.parse_expr()!
			}
		}
		p.expect(.rbrack, "']' (closing [?let])")!
		return program_directive(ProgramDirectiveFields{
			name:  'let'
			slots: slots
			pos:   start
		})
	}
	// The legacy `[?let $name = expr :in body]` colon surface was retired;
	// only the clause-child form above is accepted.
	return ParseError{
		message: "[?let] requires a `[= \$name value]` binding clause then a body (cx-core-code:spec/03-approved/core/code.md §8.5); the `\$name = expr :in body` colon form is no longer accepted"
		pos:     p.peek().pos
	}
}

// parse_loop_body parses `[?loop [= $x INIT]… BODY]` (cx-core-code:spec/03-approved/core/code.md §8.15,
// #550): zero-or-more `[= …]` binding clauses then ONE body expression —
// the [?let] positional shape verbatim (eval_loop splits bindings from the
// body by the same last-positional-is-body rule). [break]/[continue] are
// ordinary bracket elements inside the body; the TAIL CONTRACT is eval's.
fn (mut p ProgramParser) parse_loop_body(start Position) !ProgramDirective {
	mut slots := []ProgramSlot{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		slots << ProgramSlot{
			kind:  .positional
			value: p.parse_expr()!
		}
	}
	p.expect(.rbrack, "']' (closing [?loop])")!
	if slots.len == 0 {
		return ParseError{
			message: '[?loop] requires a body: `[?loop [= \$x INIT]… BODY]` — each body pass ends in [break …] or [continue …] (cx-core-code:spec/03-approved/core/code.md §8.15)'
			pos:     start
		}
	}
	return program_directive(ProgramDirectiveFields{
		name:  'loop'
		slots: slots
		pos:   start
	})
}

// parse_do_body parses `[?do E …]` (cx-core-code:spec/03-approved/core/code.md §8.14, #550): one-or-more
// positional effect expressions.
fn (mut p ProgramParser) parse_do_body(start Position) !ProgramDirective {
	mut slots := []ProgramSlot{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		slots << ProgramSlot{
			kind:  .positional
			value: p.parse_expr()!
		}
	}
	p.expect(.rbrack, "']' (closing [?do])")!
	if slots.len == 0 {
		return ParseError{
			message: '[?do] requires at least one expression to evaluate for effect (cx-core-code:spec/03-approved/core/code.md §8.14)'
			pos:     start
		}
	}
	return program_directive(ProgramDirectiveFields{
		name:  'do'
		slots: slots
		pos:   start
	})
}

// parse_match_body parses `[?match]` in the clause-child form ONLY:
//
//   [?match X [case P R] [case P [where G] R] … [when PRED R] [else R]]
//   [?match E1 P1 E2 P2 … En Pn [yield E] [else R]]   ; the step CHAIN
//
// The chain (#1175, RULED: 1175-b) is the positional form: `(expression,
// pattern)` steps in source order, one `[yield]` and at most one `[else]`.
// n = 1 IS the 2-arg single-arm form of FE-2(a) — `[?match X P [yield E]]` —
// so there is one production here, not two.
//
// The legacy `:case/:where/:when/:else/:yield` colon-slot SOURCE surface is
// RETIRED (D014): a `:NAME` token here parses as an atom positional and is
// rejected by the arm validators — no dual-accept. Clause children are
// reshaped into the internal labeled-slot ENCODING `eval_match_single_arm`
// / `eval_match_multi_arm` consume (that encoding stays — only user-written
// colon-slot source is gone). The first item of a `[case …]` clause is a
// PATTERN (parsed in pattern mode).
fn (mut p ProgramParser) parse_match_body(start Position) !ProgramDirective {
	mut slots := []ProgramSlot{}
	mut positional_count := 0
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		// clause child `[case …]` / `[when …]` / `[else …]`
		// `[yield …]` — disambiguated from a scrutinee / single-arm pattern
		// bracket by the head bareword.
		if p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident {
			head := p.peek_at(1).text
			if head in ['case', 'when', 'else', 'yield', 'of'] {
				p.parse_match_clause(mut slots)!
				continue
			}
		}
		// Positional: the FIRST positional is the scrutinee — an
		// EXPRESSION (V1a, spec §8.2: `[?match [/ 10 0] …]` evaluates the
		// inline scrutinee; an err outcome flows to the arms as a matchable
		// value). A SECOND positional is the single-arm form's pattern.
		//
		// #1136 (FE-2): the single-arm pattern slot is a full MatchPattern
		// ([140a]–[140g]), read by the SAME parse_match_pattern the `[case …]`
		// arm uses — one pattern grammar, one reader. It used to be read as
		// `parse_bracket(.pattern)` for a `[`-led slot and parse_ATOM for
		// everything else, which admitted element patterns only: `($b, $a)`
		// came back a sequence EXPRESSION, `$n::int` and `*$rest` did not
		// parse at all, and the evaluator refused the rest with
		// "second slot must be a pattern" — the engine contradicting grammar
		// [136] alt-2, which has always admitted the full MatchPattern here.
		//
		// #1175 (RULED: 1175-b): the positionals are a CHAIN of
		// `(expression, pattern)` STEPS — `[?match E1 P1 E2 P2 … En Pn
		// [yield …] [else …]]` — so the slot's role is its PARITY, not
		// "first or not first". An EVEN positional is a step's expression
		// (slot 0 is the n = 1 chain's scrutinee, unchanged); an ODD one is
		// that step's pattern. Every later expression is parsed here and
		// EVALUATED after the previous pattern bound, which is what makes
		// the flat staged-pipeline shape possible; the reader is the same
		// `parse_match_pattern` for every step, so one pattern grammar still
		// serves every position.
		value := if positional_count % 2 == 0 {
			if p.peek_kind() == .lbrack {
				p.parse_bracket(.expression)!
			} else {
				p.parse_atom()!
			}
		} else {
			p.parse_match_pattern()!
		}
		positional_count++
		slots << ProgramSlot{
			kind:  .positional
			label: ''
			value: value
		}
	}
	p.expect(.rbrack, "']' (closing [?match])")!
	// `[of …]` structural rules (RULED: EN-1 P7).
	mut of_count := 0
	mut arm_count := 0
	for s in slots {
		if s.kind != .labeled {
			continue
		}
		match s.label {
			'of' { of_count++ }
			'case', 'when', 'else' { arm_count++ }
			else {}
		}
	}
	// ast.md MatchNode: at most one `[else …]` arm, and when present it is the
	// LAST arm — an arm after it could never be reached, and a second one
	// would make the fallback ambiguous (extended.cxd 064).
	mut else_seen := false
	for s in slots {
		if s.kind == .positional && else_seen {
			// cx-core-data#22: a positional AFTER `[else …]` is content the
			// program wrote and no arm or step ever reads — the evaluator
			// stopped at the else arm and the value was silently dropped
			// (`[?match 1 [case 2 a] [else b] 7]` answered `b`). Refused by
			// name, as an arm after the else is.
			return ParseError{
				message: '[?match] carries a positional after [else …] — the [else …] arm is the last entry, and nothing after it is read (code.md §8.2, ast.md MatchNode)'
				pos:               start
				program_committed: true
			}
		}
		if s.kind != .labeled {
			continue
		}
		if s.label in ['case', 'when', 'else'] && else_seen {
			what := if s.label == 'else' { 'a second [else …] arm' } else { 'a [${s.label} …] arm after [else …]' }
			return ParseError{
				message: '[?match] carries ${what} — at most one [else …] arm, and it is the last arm (code.md §8.2, ast.md MatchNode)'
				pos:               start
				program_committed: true
			}
		}
		if s.label == 'else' {
			else_seen = true
		}
	}
	// The multi-arm form (a [case …] or [when …] arm present) reads ONE
	// positional, the scrutinee, as its FIRST entry; the evaluator refuses any
	// other positional only when the walk reaches it, so one after an arm that
	// matched was silently dropped (`[?match 3 [case 1 a] [case 3 c] 7]`
	// answered `c`) — the class of cx-core-data#22, found by its adversarial
	// reader. Refused at parse, by name, wherever it stands.
	mut multi_arm := false
	for s in slots {
		if s.kind == .labeled && s.label in ['case', 'when'] {
			multi_arm = true
			break
		}
	}
	if multi_arm {
		for si, s in slots {
			if si > 0 && s.kind == .positional {
				return ParseError{
					message: '[?match] carries a positional after its first entry — the multi-arm form reads one positional, the scrutinee, first; every other entry is a [case …] / [when …] / [else …] arm (code.md §8.2, ast.md MatchNode)'
					pos:               start
					program_committed: true
				}
			}
		}
	}
	// #1175 (RULED: 1175-b): a CHAIN's positionals are `(expression, pattern)`
	// pairs, and an ODD count is NOT refused here. It looks like it should be
	// — a step whose expression has no pattern is a typo — but this parser
	// also has to keep reading the RETIRED colon-slot surface (D014, the
	// comment on parse_match_body): `[?match $s :case 200 :yield :ok]` is
	// specified to parse its `:NAME` tokens as ATOM POSITIONALS and to fail
	// the ARM VALIDATORS at eval, which is what "no dual-accept" means here.
	// A pairing refusal at parse time turns that into a parse error instead,
	// and MEASURED on run 2 it broke four `parser_units_umbrella` round-trips
	// of that surface plus the `cx fmt` and tier-2 identity passes over it.
	// So an unpaired trailing expression is ignored by the chain evaluator
	// exactly as every positional past the second was ignored before #1175,
	// and the retired surface keeps reaching its own eval-time refusal.
	if of_count > 0 {
		if of_count > 1 {
			return ParseError{
				message: '[?match] carries ${of_count} [of …] clauses — a scrutinee ranges over ONE declared type (code.md §8.2)'
				pos:               start
				program_committed: true
			}
		}
		// P7: `[of]` with no scrutinee (the searched-CASE mode) is a
		// parse error — there is nothing to type.
		if positional_count == 0 {
			return ParseError{
				message: '[?match] [of …] needs a scrutinee to type — the predicate-only (searched-CASE) form has no value to range over (code.md §8.2)'
				pos:               start
				program_committed: true
			}
		}
		// P7: multi-arm only. The single-arm 2-arg form's pattern slot
		// stays untouched (validate-then-destructure is one composition
		// away); a bare `[of]` with no arms declares a type and
		// eliminates nothing.
		if arm_count == 0 {
			return ParseError{
				message: '[?match] [of …] is a MULTI-ARM clause — it needs [case …] / [when …] / [else …] arms (code.md §8.2)'
				pos:               start
				program_committed: true
			}
		}
		if positional_count > 1 {
			return ParseError{
				message: '[?match] [of …] does not take the single-arm (2-arg) form — write [case …] arms (code.md §8.2)'
				pos:               start
				program_committed: true
			}
		}
	}
	// GAPS-1 (#1810 §5): the single-arm `[?match SUBJECT PATTERN BODY]`
	// takes a BARE body, as the primer writes it and as every other body is
	// bare (`[case P body]`, `[?let … body]`): with no `[yield …]` clause and
	// no `[case …]` / `[when …]` arm (an `[else …]` may follow), a THIRD positional after the (expression, pattern) step is the
	// body — the `[yield …]` it stands for (gap-155-single-arm-match-bare-body).
	if of_count == 0 && !multi_arm && positional_count == 3 {
		// `[else R]` is stored as an `else` slot FOLLOWED by a `yield` slot
		// holding R — that yield is the else's result, not the chain's own
		// (match_chain_yield_slot's rule), so it does not count here.
		mut has_yield := false
		mut prev_else := false
		for sl in slots {
			if sl.kind != .labeled {
				continue
			}
			if sl.label == 'yield' && !prev_else {
				has_yield = true
				break
			}
			prev_else = sl.label == 'else'
		}
		if !has_yield {
			mut seen := 0
			for si, sl in slots {
				if sl.kind == .positional {
					seen++
					if seen == 3 {
						slots[si] = ProgramSlot{
							kind:  .labeled
							label: 'yield'
							value: sl.value
						}
						break
					}
				}
			}
		}
	}
	return program_directive(ProgramDirectiveFields{
		name:  'match'
		slots: slots
		pos:   start
	})
}

// parse_match_clause reshapes one `[?match]` clause child into the
// legacy labeled-slot pair(s) and appends them to `slots`. Cursor is at the
// opening `[` on entry; consumes through the matching `]`.
fn (mut p ProgramParser) parse_match_clause(mut slots []ProgramSlot) ! {
	p.expect(.lbrack, "'[' (opening [?match] clause)")!
	head_tok := p.expect(.ident, '[?match] clause head')!
	match head_tok.text {
		'case' {
			// `[case P R]` or `[case P [where G] R]`. P is a MatchPattern
			// (grammar [140a]) — element / scalar / map / sequence / array /
			// typed-bind / wildcard / bind.
			pat := p.parse_match_pattern()!
			slots << ProgramSlot{ kind: .labeled, label: 'case', value: pat }
			if p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident
			   && p.peek_at(1).text == 'where' {
				p.advance() // '['
				p.advance() // 'where'
				guard := p.parse_expr()!
				// #18: a bare infix comparison (`[where $x/@a=v]`) is a common
				// mis-reach — CX predicates are PREFIX. Point at the prefix form
				// instead of the low-context "expected ']'".
				if p.peek_kind() in [ProgramTokenKind.eq, .neq, .lt, .le, .gt, .ge] {
					op := p.peek().text
					return ParseError{
						message: '[where] takes a PREFIX predicate — write `[where [${op} LHS RHS]]` (e.g. `[where [= \$x/@attr value]]`), not infix `LHS ${op} RHS`'
						pos:               p.peek().pos
						program_committed: true
					}
				}
				p.expect(.rbrack, "']' (closing [where] clause)")!
				slots << ProgramSlot{ kind: .labeled, label: 'where', value: guard }
			}
			result := p.parse_expr()!
			slots << ProgramSlot{ kind: .labeled, label: 'yield', value: result }
		}
		'when' {
			// `[when PRED R]`.
			pred := p.parse_expr()!
			result := p.parse_expr()!
			slots << ProgramSlot{ kind: .labeled, label: 'when', value: pred }
			slots << ProgramSlot{ kind: .labeled, label: 'yield', value: result }
		}
		'else' {
			// `[else R]` — `:else` carries a placeholder value (ignored by eval).
			result := p.parse_expr()!
			slots << ProgramSlot{
				kind:  .labeled
				label: 'else'
				value: program_literal(ProgramLiteralFields{ kind: .bool_lit, bool_val: true, pos: head_tok.pos })
			}
			slots << ProgramSlot{ kind: .labeled, label: 'yield', value: result }
		}
		'yield' {
			// `[yield E]` — single-arm 2-arg result clause.
			result := p.parse_expr()!
			slots << ProgramSlot{ kind: .labeled, label: 'yield', value: result }
		}
		'of' {
			// `[of TypeName]` — the scrutinee's SCHEMA TYPE (grammar
			// [136] OfClause; RULED: EN-1(a), pins P1–P8).
			//
			// This is the scrutinee-position counterpart of the
			// pattern-position `[:TypeName …]` guard ([126b] / code.md
			// §5.4): it declares that the value being matched ranges over
			// a schema-closed set, and both resolve through the ONE
			// schema-scope resolution in schema_scope.v.
			//
			// It is a CLAUSE, not a new sigil or directive: the packet
			// pays for one clause keyword, reserved only INSIDE the
			// multi-arm match form, where children are already
			// arm-restricted — so there is no pattern-position collision
			// to worry about (a `[of …]` element pattern is still an
			// ordinary element pattern inside `[case …]`).
			name_t := p.expect(.ident, '[of] schema type name')!
			slots << ProgramSlot{
				kind:  .labeled
				label: 'of'
				value: program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: name_t.text
					pos:     name_t.pos
				})
			}
		}
		else {
			return ParseError{
				message: "unexpected [?match] clause '[${head_tok.text} …]'"
				pos:     head_tok.pos
			}
		}
	}
	p.expect(.rbrack, "']' (closing [?match] clause)")!
}

// parse_with_open_body parses `[?with-open (expr) $binding ... body+]`
// per production [127f]. Encoding: leading paired labeled
// slots ('open-expr' = opener expr, 'open-bind' = binding name literal)
// in source order, then the body as positional slots. Openers and body
// are distinguished by lookahead — an expr immediately followed by `$`
// is an opener; the first expr NOT followed by `$` begins the body, and
// every remaining expr is body. At least one opener and one body expr
// are required; otherwise CXER0100.
fn (mut p ProgramParser) parse_with_open_body(start Position) !ProgramDirective {
	mut openers := []ProgramSlot{}
	mut body := []ProgramSlot{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		// form: `[?with-open [= $f OPENER] … BODY]` — each opener
		// is a `[= $bind OPENER]` binding clause; the rest is positional
		// body. Encoded as the same open-expr/open-bind labeled pairs the
		// legacy `(OPENER) $bind` form produces, so eval is unchanged.
		if body.len == 0 && p.peek_kind() == .lbrack && p.peek_kind_at(1) == .eq {
			p.advance() // '['
			p.advance() // '='
			bind := p.parse_binding_with_path()!
			if bind.path().len > 0 {
				return ParseError{
					message: '[?with-open] [= …] binding may not have path steps'
					pos:     bind.pos()
				}
			}
			opener := p.parse_expr()!
			p.expect(.rbrack, "']' (closing [= …] opener)")!
			openers << ProgramSlot{ kind: .labeled, label: 'open-expr', value: opener }
			openers << ProgramSlot{
				kind:  .labeled
				label: 'open-bind'
				value: program_literal(ProgramLiteralFields{ kind: .string_lit, str_val: bind.name, pos: bind.pos() })
			}
			continue
		}
		e := p.parse_expr()!
		if body.len == 0 && p.peek_kind() == .dollar {
			bind := p.parse_binding_with_path()!
			if bind.path().len > 0 {
				return ParseError{
					message: '[?with-open] binding site may not have path steps'
					pos:     bind.pos()
				}
			}
			openers << ProgramSlot{ kind: .labeled, label: 'open-expr', value: e }
			openers << ProgramSlot{
				kind:  .labeled
				label: 'open-bind'
				value: program_literal(ProgramLiteralFields{ kind: .string_lit, str_val: bind.name, pos: bind.pos() })
			}
		} else {
			body << ProgramSlot{ kind: .positional, value: e }
		}
	}
	p.expect(.rbrack, "']' (closing [?with-open])")!
	if openers.len == 0 {
		return ParseError{
			message: '[?with-open] requires at least one `(expr) \$binding` opener'
			pos:     start
		}
	}
	if body.len == 0 {
		return ParseError{
			message: '[?with-open] requires a non-empty body'
			pos:     start
		}
	}
	mut slots := openers.clone()
	slots << body
	return program_directive(ProgramDirectiveFields{
		name:  'with-open'
		slots: slots
		pos:   start
	})
}

// parse_module_directive captures the verbatim source span of a
// `[?lib …]` / `[?const …]` program directive and wraps it in a
// ProgramDirective with a single labeled `raw-source` slot. The
// structural parse (resolver kind / :as / :only for lib; name / value /
// scope for const) is deferred to eval time via parse_lib /
// parse_const — reusing the module-loader's parsers verbatim rather
// than re-implementing them in the program grammar. The directive_name
// token's `pos.offset` points at the opening `[` (lexer
// read_directive_name), so the span runs from there to the matching
// `]`. Bracket depth starts at 1 for the directive's own opener.
// parse_cx_config_directive captures the verbatim source span of a
// `[?cx …]` CXDirective (grammar [34] — the PI/config namespace; NOT a
// §4.1 program directive, per the grammar [59a] note "the bare name
// `cx` is NOT an EvalName") and delegates it to the proven data reader,
// carrying the parsed node as a `node_lit` literal (the DATA↔PROGRAM
// seam, mirroring `[#…#]` / `&…;` / `[!…]` / `:table` blocks). Eval
// returns the node verbatim, so with no include root supplied a
// `[?cx include=…]` directive is preserved unresolved per code.md §13.2
// (resolution is opt-in) and a bare `[?cx version=…]` / unknown-key
// config PI round-trips — the program reading of the construct IS the
// data reading. The cursor is just past the `directive_name` token; the
// token's `pos.offset` points at the opening `[` (lexer
// read_directive_name). Bracket depth starts at 1 for the directive's
// own opener; string literals are single tokens, so `]` inside quoted
// attr values cannot unbalance the scan.
fn (mut p ProgramParser) parse_cx_config_directive(name_tok ProgramToken) !ProgramNode {
	if p.source.len == 0 {
		return ParseError{
			message: '[?cx] requires source text (token-only parse unsupported)'
			pos:     name_tok.pos
		}
	}
	start_off := name_tok.pos.offset
	mut depth := 1
	mut end_off := -1
	for p.peek_kind() != .eof {
		t := p.advance()
		match t.kind {
			.lbrack { depth++ }
			.directive_name { depth++ }
			.rbrack {
				depth--
				if depth == 0 {
					end_off = t.pos.offset + 1
					break
				}
			}
			else {}
		}
	}
	if end_off < 0 {
		return ParseError{
			message: "[?cx] unterminated (missing ']')"
			pos:     name_tok.pos
		}
	}
	span := p.source[start_off..end_off]
	node := parse_data_node(span) or {
		return ParseError{
			message: 'invalid [?cx] directive: ${err.msg()}'
			pos:     name_tok.pos
		}
	}
	return program_literal(ProgramLiteralFields{
		kind:    .node_lit
		str_val: span
		pos:     name_tok.pos
		x: program_literal_x(ProgramLiteralX{node: node})
	})
}

fn (mut p ProgramParser) parse_module_directive(name_tok ProgramToken) !ProgramNode {
	if p.source.len == 0 {
		return ParseError{
			message: '[?${name_tok.text}] requires source text (token-only parse unsupported)'
			pos:     name_tok.pos
		}
	}
	start_off := name_tok.pos.offset
	name_idx := p.pos - 1
	mut depth := 1
	mut end_off := -1
	for p.peek_kind() != .eof {
		t := p.advance()
		match t.kind {
			.lbrack { depth++ }
			.directive_name { depth++ }
			.rbrack {
				depth--
				if depth == 0 {
					end_off = t.pos.offset + 1
					break
				}
			}
			else {}
		}
	}
	if end_off < 0 {
		// #1194: the directive's own start is the OUTERMOST unclosed bracket,
		// which in a 40-line [?def] says only "somewhere in here". Name the
		// INNERMOST bracket still open at EOF and the chain out to the
		// directive — the parser holds exactly that — and put the position
		// on the innermost opener. The leading sentence is unchanged.
		mut idx := p.pos - 1
		for idx > 0 && p.tokens[idx].pos.offset != name_tok.pos.offset {
			idx--
		}
		chain := unclosed_opener_chain(p.tokens[idx..])
		if chain.len > 1 {
			// The renderer appends `at line L:C` from `pos`, so the sentence
			// ends on "opened" and the chain sits in parentheses before it.
			mut chain_txt := ''
			for i := chain.len - 2; i >= 0; i-- {
				if chain_txt.len > 0 {
					chain_txt += ', '
				}
				chain_txt += 'inside ${chain[i].label} opened at ${chain[i].tok.pos.line}:${chain[i].tok.pos.col}'
			}
			inner := chain[chain.len - 1]
			return ParseError{
				message: "[?${name_tok.text}] unterminated (missing ']') — the innermost unclosed bracket is ${inner.label} (${chain_txt}), opened"
				pos:     inner.tok.pos
			}
		}
		return ParseError{
			message: "[?${name_tok.text}] unterminated (missing ']')"
			pos:     name_tok.pos
		}
	}
	raw := p.source[start_off..end_off]
	mut pre := &PreDef(unsafe { nil })
	if p.pre_defs && name_tok.text == 'def' && !name_tok.pos.foreign {
		pre = p.pre_parse_def(raw, name_tok, name_idx, p.pos - 1)
	}
	return program_directive(ProgramDirectiveFields{
		name:  name_tok.text
		slots: [
			ProgramSlot{
				kind:  .labeled
				label: 'raw-source'
				value: program_literal(ProgramLiteralFields{ kind: .string_lit, str_val: raw, pos: name_tok.pos })
			},
		]
		pos:   name_tok.pos
		pre:   pre
	})
}

// pre_parse_def answers a program-level `[?def]`'s DefNode and body AST,
// parsed once here from this parse's own tokens (cx-core-code#142 lever 2),
// or nil when the evaluator has to take its ordinary path: parse_def(raw),
// then parse_program_at(def.body, the body's position). nil whenever the
// pre-parse could differ from that path or fails, so every refusal is still
// raised by the evaluator, at the time and with the text it always was.
//
// The body's tokens are the program's tokens from the body's first byte to
// its last, each re-expressed exactly as parse_program_at(def.body, base)
// positions a token of its own lexing: line and col in the program (they
// already are), offset relative to the body, file the base's, never
// foreign; then the `.eof` token that lexing ends with, at the body's end.
// The body has to open with a bracket: a lone atom would be lexed at top
// level there and inside the `[?def` bracket here, and the lexer's bracket
// context can read the same bytes two ways.
fn (p &ProgramParser) pre_parse_def(raw string, name_tok ProgramToken, name_idx int, close_idx int) &PreDef {
	def := parse_def(raw) or { return unsafe { nil } }
	if def.body.len == 0 || def.body_start <= 0 || def.body_start + def.body.len > raw.len {
		return unsafe { nil }
	}
	bs := name_tok.pos.offset + def.body_start
	be := bs + def.body.len
	mut lo := name_idx
	for lo < close_idx && p.tokens[lo].pos.offset < bs {
		lo++
	}
	if lo >= close_idx || p.tokens[lo].pos.offset != bs
		|| (p.tokens[lo].kind != .lbrack && p.tokens[lo].kind != .directive_name) {
		return unsafe { nil }
	}
	mut hi := lo
	for hi < close_idx && p.tokens[hi].pos.offset < be {
		hi++
	}
	if p.tokens[hi - 1].kind != .rbrack || p.tokens[hi - 1].pos.offset != be - 1 {
		return unsafe { nil }
	}
	base := position_advanced_by(name_tok.pos, raw[..def.body_start])
	mut toks := []ProgramToken{cap: hi - lo + 1}
	for i in lo .. hi {
		t := p.tokens[i]
		toks << ProgramToken{
			kind: t.kind
			text: t.text
			pos:  Position{
				offset: t.pos.offset - bs
				line:   t.pos.line
				col:    t.pos.col
				file:   base.file
			}
		}
	}
	end := position_advanced_by(base, def.body)
	toks << ProgramToken{
		kind: .eof
		text: ''
		pos:  Position{
			offset: def.body.len
			line:   end.line
			col:    end.col
			file:   base.file
		}
	}
	if _ := unmatched_closer_error(toks) {
		return unsafe { nil }
	}
	body := program_of_tokens(toks, def.body, []ProgramComment{}, false) or {
		return unsafe { nil }
	}
	return &PreDef{
		def:  def
		body: body
	}
}

// parse_with_scope_body parses `[?with-scope {fields} :do body+]` per
// production [127g]. Encoding: a labeled 'scope-fields' slot
// carrying the fields expression, then the body as positional slots. A
// non-empty body is required; otherwise CXER0100. The map-ness of the
// fields expr is a runtime (CXER0001) check, not a parse check.
fn (mut p ProgramParser) parse_with_scope_body(start Position) !ProgramDirective {
	fields := p.parse_expr()!
	// `:do` is optional under the body is the positional tail
	// after the fields expression (`[?with-scope {…} BODY]`). The legacy
	// `:do BODY` separator is still accepted.
	if p.peek_kind() == .colon && p.peek_kind_at(1) == .ident
	   && p.peek_at(1).text == 'do' {
		p.advance() // ':'
		p.advance() // 'do'
	}
	mut body := []ProgramSlot{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		body << ProgramSlot{ kind: .positional, value: p.parse_expr()! }
	}
	p.expect(.rbrack, "']' (closing [?with-scope])")!
	if body.len == 0 {
		return ParseError{
			message: '[?with-scope] requires a non-empty body after :do'
			pos:     start
		}
	}
	mut slots := [ProgramSlot{ kind: .labeled, label: 'scope-fields', value: fields }]
	slots << body
	return program_directive(ProgramDirectiveFields{
		name:  'with-scope'
		slots: slots
		pos:   start
	})
}

// with_caps_capabilities is the closed capability vocabulary (grammar
// [167b], cx-core-code:spec/03-approved/core/security.md). A `[deny …]` clause naming anything
// else is a malformed shape → CXER0100.
const with_caps_capabilities = ['read', 'write', 'net', 'env', 'clock', 'random',
	'subprocess', 'eval', 'secret-reveal']

// parse_with_caps_body parses `[?with-caps [deny CAP (resource)?]+ BODY]`
// (production [167], cx-core-code:spec/03-approved/core/security.md §3). Each `[deny …]` clause is a
// bracketed shape (not a normal expr), so it cannot go through the generic
// positional-slot path; we hand-parse the clauses by token, then parse one
// body expr. Encoding: a labeled 'deny' slot per clause carrying the
// capability name as a string literal (+ an optional 'deny-resource' slot),
// then the body as a single positional slot. ≥1 deny clause and exactly one
// body are required; any other shape is CXER0100.
fn (mut p ProgramParser) parse_with_caps_body(start Position) !ProgramDirective {
	mut slots := []ProgramSlot{}
	mut deny_count := 0
	for p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident
		&& p.peek_at(1).text == 'deny' {
		p.advance() // '['
		p.advance() // 'deny'
		if p.peek_kind() != .ident {
			return ParseError{
				message: '[?with-caps] [deny …] requires a capability name'
				pos:     start
			}
		}
		cap_name := p.advance().text
		if cap_name !in with_caps_capabilities {
			return ParseError{
				message: '[?with-caps] unknown capability "${cap_name}" (grammar [167b])'
				pos:     start
			}
		}
		slots << ProgramSlot{
			kind:  .labeled
			label: 'deny'
			value: program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: cap_name
				pos:     start
			})
		}
		// Optional resource scope (a single ident or string before ']').
		if p.peek_kind() != .rbrack {
			res_tok := p.advance()
			slots << ProgramSlot{
				kind:  .labeled
				label: 'deny-resource'
				value: program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: res_tok.text
					pos:     start
				})
			}
		}
		p.expect(.rbrack, "']' (closing [deny …])")!
		deny_count++
	}
	if deny_count == 0 {
		return ParseError{
			message: '[?with-caps] requires at least one [deny CAP] clause (grammar [167])'
			pos:     start
		}
	}
	body := p.parse_expr()!
	slots << ProgramSlot{
		kind:  .positional
		value: body
	}
	p.expect(.rbrack, "']' (closing [?with-caps])")!
	return program_directive(ProgramDirectiveFields{
		name:  'with-caps'
		slots: slots
		pos:   start
	})
}

// ── Str (compile-time string interpolation) ──────────────────────
//
// `[?str "…"]` (production [127r] StrDirective; cx-core-code:spec/03-approved/core/code.md §8.12).
// The single child MUST be a string literal. Its content is scanned here
// for `{…}` interpolation holes — the literal text is opaque to the
// [10a] string lexer, so the brace-hole scan belongs in the program
// parser (same opaque-body pattern as Interpolation [58]). The result is
// a ProgramDirective named 'str' whose slots are the alternating literal /
// hole stream consumed by eval_str:
//   - `[lit  V]`  — a verbatim text segment (ProgramLiteral string_lit)
//   - `[hole E]`  — a binding-path expression (ProgramBinding / ProgramPathExpr)
//
// `{{` / `}}` denote literal `{` / `}`. An unbalanced brace, an empty
// hole `{}`, or a hole body that is not a binding-path (e.g. a program
// call or `1 to 3`) raises CXER0100 (PARSE_ERROR) at parse time.
fn (mut p ProgramParser) parse_str_body(start Position) !ProgramDirective {
	if p.peek_kind() != .string_lit {
		return ParseError{
			message: '[?str] requires a single string-literal argument'
			pos:     p.peek().pos
		}
	}
	tmpl_tok := p.advance()
	p.expect(.rbrack, "']' (closing [?str])")!
	slots := scan_str_template(tmpl_tok.text, tmpl_tok.pos)!
	return program_directive(ProgramDirectiveFields{
		name:  'str'
		slots: slots
		pos:   start
	})
}

// scan_str_template scans a [?str] template's literal content for `{…}`
// interpolation holes and emits the alternating literal / hole slot
// stream consumed by eval_str. See parse_str_body / cx-core-code:spec/03-approved/core/code.md §8.12.
fn scan_str_template(tmpl string, pos Position) ![]ProgramSlot {
	mut slots := []ProgramSlot{}
	mut lit := []u8{}
	bytes := tmpl.bytes()
	mut i := 0
	for i < bytes.len {
		c := bytes[i]
		if c == `{` {
			// `{{` → literal `{`.
			if i + 1 < bytes.len && bytes[i + 1] == `{` {
				lit << `{`
				i += 2
				continue
			}
			// Interpolation hole: scan to the MATCHING `}` — braces nest and
			// quoted strings inside the hole are skipped (#1261, RULED: 1261-a),
			// the same scan the lexer used to find where the template ends.
			j := str_hole_end(bytes, i) or {
				return ParseError{
					message: '[?str] unbalanced `{` — interpolation hole has no closing `}`'
					pos:     pos
				}
			}
			hole_src := tmpl[i + 1..j]
			// Flush the literal segment accumulated before the hole.
			if lit.len > 0 {
				slots << ProgramSlot{
					kind:  .labeled
					label: 'lit'
					value: program_literal(ProgramLiteralFields{ kind: .string_lit, str_val: lit.bytestr(), pos: pos })
				}
				lit = []u8{}
			}
			slots << ProgramSlot{
				kind:  .labeled
				label: 'hole'
				value: parse_str_hole(hole_src, pos)!
			}
			i = j + 1
			continue
		}
		if c == `}` {
			// `}}` → literal `}`.
			if i + 1 < bytes.len && bytes[i + 1] == `}` {
				lit << `}`
				i += 2
				continue
			}
			// A bare `}` with no opening `{` is unbalanced.
			return ParseError{
				message: '[?str] unbalanced `}` — a literal `}` must be written `}}`'
				pos:     pos
			}
		}
		lit << c
		i++
	}
	if lit.len > 0 {
		slots << ProgramSlot{
			kind:  .labeled
			label: 'lit'
			value: program_literal(ProgramLiteralFields{ kind: .string_lit, str_val: lit.bytestr(), pos: pos })
		}
	}
	return slots
}

// parse_str_hole parses one `{…}` interpolation-hole body. Per
// cx-core-code:spec/03-approved/core/code.md §8.12 the body is a CXPath binding-path expression ONLY —
// a `$binding`, a path navigation (`$x/child`), or a filtered query
// (`$x//y[@pred]`). A program call, a non-path expression (e.g. `1 to
// 3`), or an empty hole raises CXER0100 (PARSE_ERROR).
fn parse_str_hole(src string, pos Position) !ProgramNode {
	if src.trim_space() == '' {
		return ParseError{
			message:           '[?str] empty interpolation hole `{}` — an expression is required'
			pos:               pos
			program_committed: true
		}
	}
	// #66: an interpolation hole may be ANY expression — a binding-path
	// (`$x`, `$x/child`), arithmetic (`[+ $a $b]`), a call (`[$strings:upper $s]`),
	// etc. — not just a binding-path. Re-parse the hole body through the full
	// program parser; eval_str evaluates it and renders the resulting SCALAR.
	// (A hole that evaluates to a non-scalar — element / sequence / map — raises
	// CXER0100 at eval per render_str_hole_value; holes still cannot contain a
	// literal `}` since the template scan stops at the first `}`.)
	prog := parse_program(src) or {
		return ParseError{
			message:           '[?str] malformed interpolation hole `{${src}}`: ${err.msg()}'
			pos:               pos
			program_committed: true
		}
	}
	// cx-private#1843 §8: a hole holds ONE expression. Two forms used to read
	// as a block answering the last one silently — Python's `{x:f}` format
	// spec came out `:f` at exit 0 — the [?str] sibling of a [then] holding
	// two forms (gap-024). Refused at load, by name.
	body := prog.body
	if body is ProgramLiteral {
		if body.kind == .block {
			return ParseError{
				message:           '[?str] interpolation hole `{${src}}` holds ${body.items().len} forms — a hole holds ONE expression (a format spec such as `:f` is not hole syntax: format the value with [\$format:number …] or [\$strings:format …] first) (code.md §8.12)'
				pos:               pos
				program_committed: true
			}
		}
	}
	return body
}

// ── Modify ───────────────────────────────────────────────────────
//
// `[?modify doc focus action+]` — parse_modify_body handles the full
// shape because actions have heterogeneous arities: `:delete` has no
// operand, `:rename`/`:delete-attr` take a bare Name, `:set-attr`
// takes a Name AND an Expr. Encoded as a ProgramDirective named
// 'modify' with slot conventions documented at each action below.

// modify_action_names is the closed set of action labels per
// spec/03-approved/formal/grammar.ebnf [142]. Order is documentation-only; membership
// is what parse_modify_body checks.
const modify_action_names = [
	'set', 'delete', 'using', 'rename',
	'set-attr', 'delete-attr',
	'append', 'prepend',
	'insert-before', 'insert-after', 'replace',
]

pub fn is_modify_action_name(s string) bool {
	for n in modify_action_names {
		if n == s {
			return true
		}
	}
	return false
}

// parse_modify_body parses `[?modify Expr PathExpr Action+]` per
// grammar [141]–[148e]. The two positional slots are doc + focus;
// the focus MUST be a PathExpr (raises CXER0100 otherwise per
// §8.10 'Errors'). Actions are parsed by parse_modify_action
// and appended as labeled slots in source order. Returns the
// ProgramDirective shape so eval_directive can dispatch via
// eval_modify.
fn (mut p ProgramParser) parse_modify_body(start Position) !ProgramDirective {
	// Two surface forms accepted:
	//   [?modify DOC FOCUS Action+]   — explicit doc binding
	//   [?modify FOCUS Action+]       — pipe-stage form; doc supplied
	//                                    by the upstream pipe stage at
	//                                    evaluation time. The pipe shim
	//                                    in eval_modify reads the
	//                                    threaded value from the
	//                                    `__pipe_input__` env binding.
	// Disambiguate by peeking: a leading `//` is the pipe-stage form;
	// anything else starts with the doc expression.
	mut doc_expr := ?ProgramNode(none)
	if p.peek_kind() != .double_slash {
		// Suppress `//` binding-path step consumption while parsing
		// the doc expression — the immediate trailing `//` belongs
		// to the focus PathExpr per the modify grammar [?modify DOC
		// PathExpr Actions]. Without this guard, `[?modify $doc
		// //user [delete]]` would parse as ProgramBinding($doc//user)
		// + `[delete]` (and choke on the missing focus PathExpr).
		p.no_descendant_in_binding_path = true
		doc_expr = p.parse_atom() or {
			p.no_descendant_in_binding_path = false
			return err
		}
		p.no_descendant_in_binding_path = false
		if p.peek_kind() != .double_slash {
			return ParseError{
				code:    'cx-err:CXER0100'
				message: "[?modify] focus slot must be a CXPath '//…'; got '${p.peek().text}'"
				pos:     p.peek().pos
			}
		}
	}
	p.in_modify_focus = true
	focus := p.parse_path_expr() or {
		p.in_modify_focus = false
		return err
	}
	p.in_modify_focus = false
	mut slots := []ProgramSlot{}
	if d := doc_expr {
		slots << ProgramSlot{ kind: .positional, label: '', value: d }
	}
	slots << ProgramSlot{ kind: .positional, label: '', value: ProgramNode(focus) }
	// Actions — at least one required per [141].
	mut action_count := 0
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		slots << p.parse_modify_action()!
		action_count++
	}
	if action_count == 0 {
		return ParseError{
			code:    'cx-err:CXER0100'
			message: '[?modify] requires at least one action clause ([set …], [delete], [using …], [rename …], [set-attr …], [delete-attr …], [append …], [prepend …], [insert-before …], [insert-after …], [replace …])'
			pos:     start
		}
	}
	// `[set-attr …]` / `[delete-attr …]` are element-focused.
	// If the focus PathExpr ends in an attribute step (either explicit
	// `attribute::name` or the `@name` shorthand parsed to .attribute
	// axis), those two actions raise a STATIC error per the spec
	// "ProgramParser raises a static error" wording. Catching at parse means
	// the diagnostic fires even when the [?modify] sits inside an
	// untaken branch (e.g. an [?if] false-branch), per the spec intent.
	if focus.steps.len > 0
	   && focus.steps[focus.steps.len - 1].axis == ProgramPathAxis.attribute {
		for slot in slots {
			if slot.kind == .labeled
			   && (slot.label == 'set-attr' || slot.label == 'delete-attr') {
				return ParseError{
					code:    'cx-err:CXER0100'
					message: "[?modify] action '[${slot.label} …]' requires an element-step focus path; got a path ending in attribute step"
					pos:     start
				}
			}
		}
	}
	p.expect(.rbrack, "']' (closing [?modify])")!
	return program_directive(ProgramDirectiveFields{
		name:  'modify'
		slots: slots
		pos:   start
	})
}

// parse_modify_action parses one action clause per grammar [142]–[148e].
// Cursor enters at '['; the head ident selects the action.
// Encoding (uniform shape — every action becomes one labeled slot):
//   [set EXPR]             → slot 'set'           value=EXPR
//   [delete]               → slot 'delete'        value=bool true (placeholder)
//   [using EXPR]           → slot 'using'         value=EXPR
//   [rename NAME]          → slot 'rename'        value=string_lit NAME, or the [?name …] directive
//   [set-attr NAME EXPR]   → slot 'set-attr'      value=sequence_lit (NAME, EXPR)
//   [delete-attr NAME]     → slot 'delete-attr'   value=string_lit NAME, or the [?name …] directive
//   [append EXPR]/…        → corresponding label, value=EXPR
//   [replace EXPR]         → slot 'replace'       value=EXPR
fn (mut p ProgramParser) parse_modify_action() !ProgramSlot {
	// Action clauses are disambiguated by a `[` head whose first token
	// is a known action name (the FOCUS path is already parsed before
	// the action loop, so an EXPR operand bracket cannot reach this
	// action-position parse).
	if p.peek_kind() == .lbrack && p.peek_kind_at(1) == .ident
	   && is_modify_action_name(p.peek_at(1).text) {
		p.advance() // '['
		label_tok := p.advance() // action name ident
		slot := p.parse_modify_action_operands(label_tok)!
		p.expect(.rbrack, "']' (closing [?modify] action clause)")!
		return slot
	}
	return ParseError{
		code:    'cx-err:CXER0100'
		message: "expected a [?modify] action clause ([set …], [delete], [using …], [rename …], [set-attr …], [delete-attr …], [append …], [prepend …], [insert-before …], [insert-after …], [replace …]), got '${p.peek().text}'"
		pos:     p.peek().pos
	}
}

// parse_modify_action_operands reads the operands for a single [?modify]
// action clause and produces its labeled slot. The cursor is positioned
// just AFTER the action-name token (`[NAME …`); the caller handles the
// closing `]`.
fn (mut p ProgramParser) parse_modify_action_operands(label_tok ProgramToken) !ProgramSlot {
	label := label_tok.text
	match label {
		'delete' {
			// No operand. Synthesize a placeholder value so the slot
			// has a uniform shape (mirrors how [else …] is encoded for
			// multi-arm match).
			return ProgramSlot{
				kind:  .labeled
				label: 'delete'
				value: ProgramNode(program_literal(ProgramLiteralFields{
					kind:     .bool_lit
					bool_val: true
					pos:      label_tok.pos
				}))
			}
		}
		'rename' {
			// :rename NAME — bare element name, OR the computed-name sub-form
			// [?name NAME-EXPR] (grammar [146]/[127v]; cx-core-code:spec/03-approved/core/code.md §6.4.2).
			if p.peek_kind() == .directive_name && p.peek().text == 'name' {
				return ProgramSlot{
					kind:  .labeled
					label: 'rename'
					value: p.parse_computed_name_subform()!
				}
			}
			if p.peek_kind() != .ident {
				return ParseError{
					code:    'cx-err:CXER0100'
					message: "expected element name in [rename …], got '${p.peek().text}'"
					pos:     p.peek().pos
				}
			}
			n := p.advance()
			return ProgramSlot{
				kind:  .labeled
				label: 'rename'
				value: ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: n.text
					pos:     n.pos
				}))
			}
		}
		'delete-attr' {
			// :delete-attr NAME — bare attribute name, OR the computed-name sub-form
			// [?name NAME-EXPR] (cx-core-code:spec/03-approved/core/code.md §6.4.2:
			// the [?modify] operators accept [?name …] wherever they accept a bare Name).
			if p.peek_kind() == .directive_name && p.peek().text == 'name' {
				return ProgramSlot{
					kind:  .labeled
					label: 'delete-attr'
					value: p.parse_computed_name_subform()!
				}
			}
			if p.peek_kind() != .ident {
				return ParseError{
					code:    'cx-err:CXER0100'
					message: "expected attribute name in [delete-attr …], got '${p.peek().text}'"
					pos:     p.peek().pos
				}
			}
			n := p.advance()
			return ProgramSlot{
				kind:  .labeled
				label: 'delete-attr'
				value: ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: n.text
					pos:     n.pos
				}))
			}
		}
		'set-attr' {
			// :set-attr NAME EXPR — encoded as a sequence_lit of the
			// name (string literal) followed by the value expression. NAME may
			// be a bare ident OR the computed-name sub-form [?name NAME-EXPR]
			// (grammar [147]/[127v]; cx-core-code:spec/03-approved/core/code.md §6.4.2).
			name_node := if p.peek_kind() == .directive_name && p.peek().text == 'name' {
				p.parse_computed_name_subform()!
			} else if p.peek_kind() == .ident {
				n := p.advance()
				ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: n.text
					pos:     n.pos
				}))
			} else {
				return ParseError{
					code:    'cx-err:CXER0100'
					message: "expected attribute name in [set-attr …], got '${p.peek().text}'"
					pos:     p.peek().pos
				}
			}
			value_expr := p.parse_atom()!
			seq := program_literal(ProgramLiteralFields{
				kind: .sequence_lit
				items: [
					name_node,
					value_expr,
				]
				pos: label_tok.pos
			})
			return ProgramSlot{
				kind:  .labeled
				label: 'set-attr'
				value: ProgramNode(seq)
			}
		}
		else {
			// Single-Expr actions: [set …], [using …], [append …],
			// [prepend …], [insert-before …], [insert-after …],
			// [replace …].
			value_expr := p.parse_atom()!
			return ProgramSlot{
				kind:  .labeled
				label: label
				value: value_expr
			}
		}
	}
}

// ── For-comprehension ───────────────────────────────────────────────────────

// for_clause_keywords is the closed set of head keywords that mark an
// head-dispatch for-comprehension clause child (`[in …]`,
// `[where …]`, `[yield …]`, …). A `[`-headed token whose head is one of
// these is a clause; any other bareword head (e.g. `[user $u]`) is a
// pattern-generator. The `[= …]` binding clause is detected separately
// (an `=` head, not a keyword).
const for_clause_keywords = [
	'in', 'where', 'having', 'yield', 'yield-array', 'yield-map', 'order-by',
	'group-by', 'pivot-by', 'join', 'limit', 'take', 'drop', 'take-while', 'drop-while', 'window',
	// cx-core-code#262 (cx pivots): projection on the yielded record
	'select', 'rename',
	// 'takewhile' / 'dropwhile' are RETIRED SPELLINGS (stream 13, L55:
	// the vocabulary's kebab rule — they were its only non-kebab
	// multi-word names). They stay in this list so their arms can
	// tombstone-error LOUDLY: dropping them entirely would silently
	// re-read `[takewhile P]` as a pattern-generator (a meaning change,
	// never acceptable).
	'takewhile', 'dropwhile',
	// 'stream' is a RETIRED SPELLING too (U1.1a, #763: renamed [lazy] —
	// 'stream' is the delivery concept's name). Same tombstone rule.
	'on-error', 'par', 'lazy', 'stream', 'ordered', 'fail-fast',
]

// unknown_for_clause_message is the refusal of a `[NAME …]` inside `[?for]`
// that is neither a clause nor a readable search pattern (cx-private#1812
// gap-188): it names NAME, lists the clauses `[?for]` has, and points a
// loop-language reach (`while`, `until`) at the clause that does that job.
pub fn unknown_for_clause_message(name string) string {
	mut hint := ''
	if name in ['while', 'until', 'take-until', 'stop-when', 'break'] {
		hint = ' — to stop at the first item that fails a test write [take-while TEST] (or [drop-while TEST] to skip a leading run)'
	} else if name in ['if', 'when', 'filter', 'unless'] {
		hint = ' — to keep the items that pass a test write [where TEST]'
	} else if name in ['let', 'with', 'bind'] {
		hint = ' — to bind a name per item write [= \$name EXPR]'
	} else if name in ['sort', 'sort-by', 'order'] {
		hint = ' — to sort write [order-by KEY (asc|desc)?]'
	}
	return 'unknown [?for] clause [${name} …]${hint}; a [?for] clause is one of [in …], [= \$x …], [where …], [take-while …], [drop-while …], [take N], [drop N], [limit N], [order-by …], [group-by …], [having …], [pivot-by …], [join … on … as=NAME], [par …], [lazy], [ordered], [fail-fast], and one of [yield …], [yield-array …], [yield-map …] (a bare [NAME …] pattern searches the document for NAME elements) (code.md §7.2)'
}

fn is_for_clause_keyword(s string) bool {
	for k in for_clause_keywords {
		if k == s {
			return true
		}
	}
	return false
}


// parse_order_keys reads the body of an `[order-by …]` clause up to (not
// including) its `]` — RULED: ORDK-1, `KEY (asc|desc)? (KEY (asc|desc)?)*`.
// A direction word stands only AFTER the key it orders: where a key belongs
// (`[order-by desc]`, or a second direction after one key) it is refused by
// name rather than read as a constant key, which would sort nothing and say
// nothing. A clause with no key is refused the same way.
fn (mut p ProgramParser) parse_order_keys(clause_pos Position) ![]ProgramOrderKey {
	// cx-core-code#254 (cx pivots): `[order-by (K1 desc, K2, …)]` — the keys as ONE
	// tuple, a direction after any of them inside it. A tuple with no direction in it
	// stays the one compound key it always was (`[order-by ($a, $b) desc]`).
	if tk := p.parse_order_key_tuple() {
		if p.peek_kind() != .rbrack {
			return ParseError{
				message: '[order-by]: a tuple of keys is the whole clause — write every key inside it, each with its own direction: [order-by (K1 desc, K2)] (code.md §7.2)'
				pos:     p.peek().pos
			}
		}
		return tk
	}
	mut keys := []ProgramOrderKey{}
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		if p.peek_kind() == .ident && (p.peek().text == 'asc' || p.peek().text == 'desc') {
			return ParseError{
				message: '[order-by]: `${p.peek().text}` follows no key — a direction is written after the key it orders: [order-by KEY desc] (code.md §7.2)'
				pos:     p.peek().pos
			}
		}
		key_pos := p.peek().pos
		// A BARE word in a key position (`DESC`, `descending`, `name`) is
		// not a key either: a key is written as an expression over the item
		// — `$u/@age`, `[$f $u]`, a number — and a bare word reads as a name
		// that is the same for every item, so it orders nothing.
		if p.peek_kind() == .ident {
			return ParseError{
				message: '[order-by]: `${p.peek().text}` is neither a key nor a direction — a direction is asc or desc, written after its key, and a word or string constant orders nothing (code.md §7.2)'
				pos:     key_pos
			}
		}
		e := p.parse_expr()!
		// A WORD — a bare run (`DESC`, `descending`, `desc;`), a quoted
		// string, an atom or a boolean — where a key or a direction belongs is refused
		// by name (the REFUTE-1 reading of ORDK-1): read as a key it is a
		// constant that orders nothing, so a misspelled direction would sort
		// ascending and say nothing. A direction is exactly `asc` or `desc`.
		if e is ProgramLiteral {
			if (e.kind == .string_lit || e.kind == .atom_lit || e.kind == .bool_lit)
				&& e.path().len == 0 {
				word := match e.kind {
					.atom_lit { ':' + e.str_val() }
					.bool_lit { if e.bool_val() { 'true' } else { 'false' } }
					else { e.str_val() }
				}
				return ParseError{
					message: '[order-by]: `${word}` is neither a key nor a direction — a direction is asc or desc, written after its key, and a word or string constant orders nothing (code.md §7.2)'
					pos:     key_pos
				}
			}
		}
		mut dir := ''
		if p.peek_kind() == .ident && (p.peek().text == 'asc' || p.peek().text == 'desc') {
			dir = p.advance().text
		}
		keys << ProgramOrderKey{
			expr:      e
			direction: dir
		}
	}
	if keys.len == 0 {
		return ParseError{
			message: '[order-by] takes at least one key: [order-by KEY (asc|desc)? …] (code.md §7.2)'
			pos:     clause_pos
		}
	}
	return keys
}

// parse_order_key_tuple reads `(K1 dir?, K2 dir?, …)` at the head of an [order-by]
// clause when at least one key inside carries a direction (cx-core-code#254), and
// answers its keys, each marked `tuple`; any other head — a tuple with no direction,
// a single key — answers none with the parser where it was.
fn (mut p ProgramParser) parse_order_key_tuple() ?[]ProgramOrderKey {
	if p.peek_kind() != .lparen {
		return none
	}
	saved := p.pos
	p.advance()
	mut keys := []ProgramOrderKey{}
	mut any_dir := false
	for {
		if p.peek_kind() == .ident && (p.peek().text == 'asc' || p.peek().text == 'desc') {
			p.pos = saved
			return none
		}
		e := p.parse_expr() or {
			p.pos = saved
			return none
		}
		mut dir := ''
		if p.peek_kind() == .ident && (p.peek().text == 'asc' || p.peek().text == 'desc') {
			dir = p.advance().text
			any_dir = true
		}
		keys << ProgramOrderKey{
			expr:      e
			direction: dir
			tuple:     true
		}
		if p.peek_kind() == .comma {
			p.advance()
			continue
		}
		if p.peek_kind() == .rparen {
			p.advance()
			break
		}
		p.pos = saved
		return none
	}
	if !any_dir {
		p.pos = saved
		return none
	}
	return keys
}

// parse_window_clause reads `[window $W SUB*]` after its keyword — code.md
// §7.2a (cx-private#800 member 3, #797): SUB is at most one each of
// `[partition-by EXPR]`, `[order-by KEY (asc|desc)? …]` (the comprehension's
// own key grammar, RULED: ORDK-1) and `[rows LO HI]`, LO and HI an integer
// row offset from the current row or `unbounded`. Anything else is refused
// by name — a window never silently ignores a sub-clause.
fn (mut p ProgramParser) parse_window_clause(clause_pos Position) !ProgramForClause {
	if p.peek_kind() != .dollar {
		return ParseError{
			message: '[window] names its binding first: [window \$w [partition-by …]? [order-by …]? [rows LO HI]?] (code.md §7.2a)'
			pos:     p.peek().pos
		}
	}
	b := p.parse_binding_with_path()!
	if b.path().len > 0 {
		return ParseError{
			message: '[window] binds a plain name — \$${b.name} carries a path (code.md §7.2a)'
			pos:     clause_pos
		}
	}
	mut part := ?ProgramNode(none)
	mut keys := []ProgramOrderKey{}
	mut has_part := false
	mut has_order := false
	mut rows := false
	mut lo := i64(0)
	mut hi := i64(0)
	mut lo_unb := false
	mut hi_unb := false
	for p.peek_kind() == .lbrack {
		sub_pos := p.peek().pos
		p.advance()
		if p.peek_kind() != .ident {
			return ParseError{
				message: '[window] takes [partition-by …], [order-by …] and [rows LO HI] (code.md §7.2a)'
				pos:     sub_pos
			}
		}
		head := p.advance().text
		match head {
			'partition-by' {
				if has_part {
					return ParseError{
						message: '[window] takes one [partition-by] — partition by one key expression (a compound key is one array) (code.md §7.2a)'
						pos:     sub_pos
					}
				}
				has_part = true
				part = p.parse_expr()!
				p.expect(.rbrack, "']' (closing [partition-by …])")!
			}
			'order-by' {
				if has_order {
					return ParseError{
						message: '[window] takes one [order-by] — write every key in it, in order: [order-by KEY1 desc KEY2] (code.md §7.2a)'
						pos:     sub_pos
					}
				}
				has_order = true
				keys = p.parse_order_keys(sub_pos)!
				p.expect(.rbrack, "']' (closing [order-by …])")!
			}
			'rows' {
				if rows {
					return ParseError{
						message: '[window] takes one [rows LO HI] (code.md §7.2a)'
						pos:     sub_pos
					}
				}
				rows = true
				lo, lo_unb = p.parse_window_bound()!
				hi, hi_unb = p.parse_window_bound()!
				p.expect(.rbrack, "']' (closing [rows LO HI])")!
				if !lo_unb && !hi_unb && lo > hi {
					return ParseError{
						message: '[rows ${lo} ${hi}] — the frame runs from LO to HI, and ${lo} is after ${hi} (code.md §7.2a)'
						pos:     sub_pos
					}
				}
			}
			else {
				return ParseError{
					message: '[window] has no [${head} …] — it takes [partition-by EXPR], [order-by KEY …] and [rows LO HI] (code.md §7.2a)'
					pos:     sub_pos
				}
			}
		}
	}
	p.expect(.rbrack, "']' (closing [window …])")!
	return ProgramForClause{
		kind:                .window
		bind:                b.name
		expr:                part
		order_keys:          keys
		window_rows:         rows
		window_lo:           lo
		window_hi:           hi
		window_lo_unbounded: lo_unb
		window_hi_unbounded: hi_unb
		pos:                 clause_pos
	}
}

// parse_window_bound reads one [rows] bound: `unbounded`, or an integer row
// offset (negative preceding, 0 the current row, positive following).
fn (mut p ProgramParser) parse_window_bound() !(i64, bool) {
	pos := p.peek().pos
	if p.peek_kind() == .ident && p.peek().text == 'unbounded' {
		p.advance()
		return 0, true
	}
	e := p.parse_expr()!
	if e is ProgramLiteral {
		if e.kind == .int_lit {
			return e.int_val(), false
		}
	}
	return ParseError{
		message: '[rows LO HI]: a bound is an integer row offset (-2, 0, 3) or `unbounded` (code.md §7.2a)'
		pos:     pos
	}
}

fn (mut p ProgramParser) parse_for_comp_body(start Position, outer_form ProgramForCompOuterForm) !ProgramForComp {
	mut clauses := []ProgramForClause{}
	mut yield_expr := ?ProgramNode(none)
	mut yield_value_expr := ?ProgramNode(none)
	mut projection := []ProgramProjectStep{}
	mut yield_form := ProgramForCompYieldForm.sequence
	for p.peek_kind() != .rbrack && p.peek_kind() != .eof {
		// cx-core-data#2 (code.md §7.1): the yield clause TERMINATES the
		// pipeline — generators, bindings, filters and stream operators stand
		// before it. A pipeline clause after the yield used to be read and
		// applied (`[yield [a $x]] [where …]` filtered the yield it followed);
		// it is refused by name. The execution modifiers [par], [lazy],
		// [ordered] and [fail-fast] qualify the whole comprehension and may
		// follow the yield (§7.3's own `[yield [run $t]] [par N]`). A second
		// yield keeps its own sentence (#1).
		// cx-core-data#85: a modifier read here is marked `after_yield`, so the
		// canonical text writes it back after the yield.
		post_yield := if _ := yield_expr { true } else { false }
		if _ := yield_expr {
			if p.peek_kind() == .lbrack && !(p.peek_kind_at(1) == .ident
				&& p.peek_at(1).text in ['yield', 'yield-array', 'yield-map', 'par', 'lazy', 'ordered', 'fail-fast']) {
				return ParseError{
					message: '[?for]: a clause after the yield clause — the yield terminates the pipeline; write every [in …], [= …], [where …] and stream operator before it (only [par], [lazy], [ordered] and [fail-fast] may follow it) (code.md §7.1)'
					pos:     p.peek().pos
				}
			}
		}
		match p.peek_kind() {
			.lbrack {
				// head-dispatch for-clause children: `[in …]`,
				// `[where …]`, `[= $x v]`, `[yield …]`, `[order-by …]`,
				// etc. Disambiguated from pattern-generators (`[user $u]`)
				// by the bracket head: an `=` head is a `:let`-binding
				// clause; a clause-keyword head is the matching clause.
				if p.peek_kind_at(1) == .eq {
					p.advance() // '['
					p.advance() // '='
					// GAPS-1 (#1810 §6): `[= PATTERN value]` destructures — any
					// [140a] MatchPattern opening `[` / `(` / `{` — read by the
					// SAME parse_match_pattern a `[case …]` arm and `[in PATTERN
					// SRC]` use (gap-156-destructuring-binding).
					if p.peek_kind() in [ProgramTokenKind.lbrack, .lparen, .lbrace] {
						pat := p.parse_match_pattern()!
						pe := p.parse_expr()!
						p.expect(.rbrack, "']' (closing [= PATTERN value] clause)")!
						clauses << ProgramForClause{
							kind:    .binding
							bind:    '_'
							expr:    pe
							pattern: pat
						}
						continue
					}
					b := p.parse_binding_with_path()!
					if b.path().len > 0 {
						return ParseError{
							message: '[= $x v] binding clause may not have path steps'
							pos:     b.pos()
						}
					}
					e := p.parse_expr()!
					p.expect(.rbrack, "']' (closing [= …] clause)")!
					clauses << ProgramForClause{
						kind: .binding
						bind: b.name
						expr: e
					}
					continue
				}
				if p.peek_kind_at(1) == .ident && is_for_clause_keyword(p.peek_at(1).text) {
					clause_open := p.peek().pos
					p.advance() // '['
					kw := p.advance() // clause keyword
					// cx-core-data#1 (FIX-1, found by the ORDK-1 round):
					// code.md §7.1 grants exactly one yield clause; a second
					// used to REPLACE the first silently — the class ORDK-1
					// closed for [order-by]. Refused by name.
					if kw.text in ['yield', 'yield-array', 'yield-map'] {
						if _ := yield_expr {
							return ParseError{
								message: '[?for] takes one yield clause and this [${kw.text} …] is a second — a comprehension has exactly one projection (code.md §7.1)'
								pos:     clause_open
							}
						}
					}
					match kw.text {
						'in' {
							// (4.a) — pattern-bind generator
							// `[in PATTERN SRC]`: PATTERN destructures each
							// item of SRC and its bindings flow into the
							// per-iteration env. Equivalent to the retired
							// `[PATTERN] :in SRC` form, moved INSIDE the
							// `[in …]` clause to unify with the plain
							// `[in $name SRC]` form.
							//
							// #1141 (FE-3): PATTERN is a full [140a]
							// MatchPattern, read by the SAME
							// parse_match_pattern that reads a `[case …]` arm
							// and the single-arm `[?match]` pattern slot —
							// one pattern grammar, one reader, three positions.
							// It used to be `parse_bracket(.pattern)`, which
							// admitted ELEMENT patterns only: `[in ($k, $v)
							// $pairs]` came back "expected ']' (closing
							// [in …])", and `*$rest` / `$n::int` did not even
							// lex in the slot.
							//
							// The DISCRIMINATOR is unchanged and purely
							// positional: `[in X Y]` is PATTERN + SOURCE,
							// `[in X]` is SOURCE alone. try_for_pattern_slot
							// restores the cursor and declines whenever the
							// clause carries ONE operand, so every bare-source
							// shape (`[in (1, 2, 3)]`, `[in {a: 1}]`,
							// `[in [1, 2]]`, `[in [$range 1 3]]`) still parses
							// in expression mode exactly as before.
							//
							// A `$`-led first operand keeps its own branch
							// below — a binding may carry path steps or a
							// byte-adjacent slice postfix, both of which make
							// the BINDING itself the source (F11) — extended
							// there with the [140g] typed bind `$n::T`.
							mut handled_pattern_form := false
							mut slot_pat := ?ProgramNode(none)
							if p.peek_kind() != .dollar {
								slot_pat = p.try_for_pattern_slot()
							} else if p.peek_kind_at(1) == .ident
								&& p.peek_kind_at(2) == .double_colon {
								// #1141 (FE-3): `$n::T` is the [140g] TYPED bind —
								// a per-item value-kind assertion
								// (`[in $n::int $xs]` says every item IS an int and
								// refuses the one that is not). It needs no trial
								// parse: `::` cannot open a source expression, so a
								// path-less `$name` followed by `::` identifies the
								// two-operand PATTERN SRC form outright. A
								// path-bearing binding (`$n/step`, `$n.key`) does
								// not reach here — [140f] admits no path steps in a
								// pattern binding — and keeps the source reading
								// below.
								slot_pat = p.parse_binding_pattern()!
							}
							if pat_node := slot_pat {
								src := p.parse_expr()!
								p.expect(.rbrack, "']' (closing [in PATTERN SRC])")!
								clauses << ProgramForClause{
									kind:   .generator
									bind:   '_'
									source: src
									expr:   pat_node
									pos:    clause_open
								}
								handled_pattern_form = true
							}
							// `[in $bind SRC]` (explicit var) vs `[in SRC]`
							// (anonymous, implicit $_). A leading `$name`
							// followed by a further source token is the
							// explicit form; otherwise the binding (or any
							// other expression) IS the source. The bind is
							// parsed via parse_binding_with_path (NOT
							// parse_expr) so a following `(…)`/`[…]` isn't
							// greedily consumed as a call/slice on the var.
							if handled_pattern_form {
								// already pushed
							} else if p.peek_kind() == .dollar {
								bind := p.parse_binding_with_path()!
								// A byte-adjacent `[…]` of slice shape is a postfix ON the
								// binding (`$xs[2:5]`), so the binding is the source. Anything
								// else after a path-less `$bind` (a whitespace-separated
								// `[$range …]`/`[$call]` or any value token) is the EXPLICIT
								// loop-var form `[in $bind SRC]` — the F11 fix that admits a
								// prefix `[$range …]` (or any ProgramExpr) as the source.
								adjacent_slice := p.peek_kind() == .lbrack
								   && p.lbrack_adjacent_to_prev()
								   && is_slice_postfix_after_binding(p)
								explicit := bind.path().len == 0
								   && p.peek_kind() != .rbrack
								   && !adjacent_slice
								if explicit {
									src := p.parse_expr()!
									p.expect(.rbrack, "']' (closing [in …])")!
									clauses << ProgramForClause{
										kind:   .generator
										bind:   bind.name
										source: src
										pos:    clause_open
									}
								} else {
									// `[in $xs]` / `[in $xs[slice]]` — the binding is the
									// source, optionally with a byte-adjacent slice postfix.
									src := if adjacent_slice {
										p.parse_slice_postfix(bind)!
									} else {
										ProgramNode(bind)
									}
									p.expect(.rbrack, "']' (closing [in …])")!
									clauses << ProgramForClause{
										kind:   .generator
										bind:   '_'
										source: src
									}
								}
							} else {
								src := p.parse_expr()!
								p.expect(.rbrack, "']' (closing [in …])")!
								clauses << ProgramForClause{
									kind:   .generator
									bind:   '_'
									source: src
								}
							}
						}
						'where' {
							e := p.parse_expr()!
							// #18: a bare infix comparison (`[where $x/@a=v]`) is a common
							// mis-reach — CX predicates are PREFIX. Point at the prefix form.
							if p.peek_kind() in [ProgramTokenKind.eq, .neq, .lt, .le, .gt, .ge] {
								op := p.peek().text
								return ParseError{
									message: '[where] takes a PREFIX predicate — write `[where [${op} LHS RHS]]` (e.g. `[where [= \$x/@attr value]]`), not infix `LHS ${op} RHS`'
									pos:               p.peek().pos
									program_committed: true
								}
							}
							p.expect(.rbrack, "']' (closing [where …])")!
							clauses << ProgramForClause{ kind: .filter, expr: e }
						}
						'having' {
							// cx-core-code#248 (cx pivots): `[having COND]` filters the
							// groups of the [group-by] before it — once per group, with
							// $key, $count and the $group/NAME columns in scope, the
							// clauses after it seeing only the groups it keeps. It is the
							// filter a [where] written after the [group-by] is (code.md
							// §7.2); written before any [group-by] it has no groups to
							// filter and is refused by name.
							mut grouped := false
							for prev in clauses {
								if prev.kind == .group_by {
									grouped = true
									break
								}
							}
							if !grouped {
								return ParseError{
									message: '[having] filters the groups of a [group-by] and follows it — write [group-by KEY] [having COND], or [where COND] to filter the items (code.md §7.2)'
									pos:     clause_open
								}
							}
							e := p.parse_expr()!
							if p.peek_kind() in [ProgramTokenKind.eq, .neq, .lt, .le, .gt, .ge] {
								op := p.peek().text
								return ParseError{
									message: '[having] takes a PREFIX predicate — write `[having [${op} LHS RHS]]` (e.g. `[having [> [\$sum \$group/v] 500]]`), not infix `LHS ${op} RHS`'
									pos:               p.peek().pos
									program_committed: true
								}
							}
							p.expect(.rbrack, "']' (closing [having …])")!
							clauses << ProgramForClause{ kind: .filter, expr: e, having: true }
						}
						'yield' {
							// cx-core-code#261: a grouped yield's record may write a
							// bare `$key` entry, named by the key's canonical text.
							mut gk := []ProgramNode{}
							for c in clauses {
								if c.kind == .group_by {
									if ge := c.expr {
										gk << ge
									}
								}
							}
							saved_gk := p.yield_group_key
							p.yield_group_key = gk
							yield_expr = p.parse_expr() or {
								p.yield_group_key = saved_gk
								return err
							}
							p.yield_group_key = saved_gk
							yield_form = .sequence
							p.expect(.rbrack, "']' (closing [yield …])")!
						}
						'select', 'rename' {
							// cx-core-code#262 (cx pivots): `[select a b …]` / `[rename old
							// new …]` — field names (bare words) applied to the
							// record the yield produces, in written order (code.md §7.2).
							is_rename := kw.text == 'rename'
							mut names := []string{}
							for p.peek_kind() != .rbrack {
								t := p.peek()
								if t.kind == .ident {
									names << t.text
									p.advance()
									continue
								}
								return ParseError{
									message: '[${kw.text}] takes field names (bare words) — got `${t.text}` (code.md §7.2)'
									pos:     t.pos
								}
							}
							p.expect(.rbrack, "']' (closing [${kw.text} …])")!
							if names.len == 0 || (is_rename && names.len % 2 != 0) {
								return ParseError{
									message: if is_rename {
										'[rename] takes pairs of field names — [rename old new …] (code.md §7.2)'
									} else {
										'[select] names at least one field — [select a b …] (code.md §7.2)'
									}
									pos:     clause_open
								}
							}
							projection << ProgramProjectStep{
								rename: is_rename
								names:  names
								pos:    clause_open
							}
						}
						'yield-array' {
							yield_expr = p.parse_expr()!
							yield_form = .array
							p.expect(.rbrack, "']' (closing [yield-array …])")!
						}
						'yield-map' {
							// `[yield-map K V]` — positional key then value.
							key_expr := p.parse_expr()!
							val_expr := p.parse_expr()!
							yield_expr = key_expr
							yield_value_expr = val_expr
							yield_form = .map
							p.expect(.rbrack, "']' (closing [yield-map …])")!
						}
						'order-by' {
							// RULED: ORDK-1 (#1761, the owner's Letter 173 =
							// (a)) — `[order-by KEY (asc|desc)? (KEY
							// (asc|desc)?)*]`: ONE clause, the keys in order,
							// each with its own direction. A second clause
							// is refused BY NAME: two clauses used to run as
							// sequential stable re-sorts (the LAST the
							// effective primary), which reads as the first
							// key being primary and answers otherwise — the
							// silent class the ruling closes (code.md §7.2).
							for prev in clauses {
								if prev.kind == .order_by {
									return ParseError{
										message: '[?for] takes one [order-by] clause and this is a second — write every key in the first, in order, each with its own direction: [order-by KEY1 desc KEY2] (code.md §7.2)'
										pos:     clause_open
									}
								}
							}
							keys := p.parse_order_keys(kw.pos)!
							p.expect(.rbrack, "']' (closing [order-by …])")!
							clauses << ProgramForClause{
								kind:       .order_by
								order_keys: keys
							}
						}
						'group-by' {
							// cx-core-data#2 (code.md §7.1 `([group-by EXPR])?`):
							// at most one grouping. A second used to chain a
							// second barrier over the first's groups — a
							// reading the grammar does not grant — refused by
							// name, as a second [order-by] is (ORDK-1).
							for prev in clauses {
								if prev.kind == .group_by {
									return ParseError{
										message: '[?for] takes one [group-by] clause and this is a second — group by one key expression, or nest a second [?for] over the first one\'s groups (code.md §7.1)'
										pos:     clause_open
									}
								}
							}
							e := p.parse_expr()!
							p.expect(.rbrack, "']' (closing [group-by …])")!
							clauses << ProgramForClause{ kind: .group_by, expr: e }
						}
						'join' {
							// cx-core-code#251 (cx pivots): `[join SOURCE on COND
							// as=NAME (left=true)?]` — for each row, the items of SOURCE
							// for which COND holds, bound to \$NAME for the clauses after
							// it (an inner join; with left=true a row no item matches
							// stays, \$NAME null). Parsed as the generator + filter it
							// means (ProgramForClause.join), so the passes that know a
							// nested [in] + [where] — the fused hash join among them —
							// run it as they are (code.md §7.2).
							src := p.parse_expr()!
							if !(p.peek_kind() == .ident && p.peek().text == 'on') {
								return ParseError{
									message: '[join] takes its condition after `on` — write [join SOURCE on [= \$row.KEY \$NAME.KEY] as=NAME] (code.md §7.2)'
									pos:     p.peek().pos
								}
							}
							p.advance()
							cond := p.parse_expr()!
							mut name := ''
							mut left := false
							for p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
								an := p.advance().text
								p.advance() // '='
								vt := p.advance()
								match an {
									'as' {
										name = vt.text.trim_left('\$')
									}
									'left' {
										if vt.text !in ['true', 'false'] {
											return ParseError{
												message: '[join] left= is true or false, got `${vt.text}` (code.md §7.2)'
												pos:     vt.pos
											}
										}
										left = vt.text == 'true'
									}
									else {
										return ParseError{
											message: '[join] takes as=NAME and left=true|false, not ${an}= (code.md §7.2)'
											pos:     vt.pos
										}
									}
								}
							}
							if name == '' || !is_name_start(name[0]) || !name.bytes().all(is_ident_part(it)) {
								return ParseError{
									message: '[join] names what it binds — write as=NAME, e.g. [join \$orders on [= \$l.l_orderkey \$o.o_orderkey] as=o] (code.md §7.2)'
									pos:     clause_open
								}
							}
							p.expect(.rbrack, "']' (closing [join …])")!
							clauses << ProgramForClause{
								kind:      .generator
								bind:      name
								source:    src
								join:      true
								join_left: left
								pos:       clause_open
							}
							clauses << ProgramForClause{
								kind:    .filter
								expr:    cond
								join_on: true
							}
						}
						'pivot-by' {
							// cx-core-code#250 (cx pivots): `[pivot-by EXPR]` or
							// `[pivot-by EXPR in LIST]` — the column axis of the
							// [group-by] before it (the cross-tab): each group's row
							// carries one column per distinct EXPR value (sorted, or
							// LIST's order), each holding the yield's aggregate over
							// that cell (code.md §7.2). One per [?for], after its
							// [group-by]; refused by name elsewhere.
							mut grouped := false
							for prev in clauses {
								if prev.kind == .group_by {
									grouped = true
								}
								if prev.kind == .pivot_by {
									return ParseError{
										message: '[?for] takes one [pivot-by] clause and this is a second — pivot by one key expression (code.md §7.2)'
										pos:     clause_open
									}
								}
							}
							if !grouped {
								return ParseError{
									message: '[pivot-by] is the column axis of a [group-by] and follows it — write [group-by ROWKEY] [pivot-by COLKEY] (code.md §7.2)'
									pos:     clause_open
								}
							}
							e := p.parse_expr()!
							mut cols := ?ProgramNode(none)
							if p.peek_kind() == .ident && p.peek().text == 'in' {
								p.advance()
								cols = p.parse_expr()!
							}
							p.expect(.rbrack, "']' (closing [pivot-by …])")!
							clauses << ProgramForClause{
								kind:     .pivot_by
								expr:     e
								pivot_in: cols
							}
						}
						'window' {
							wc := p.parse_window_clause(clause_open)!
							for prev in clauses {
								if prev.kind == .window && prev.bind == wc.bind {
									return ParseError{
										message: '[?for] already has a [window \$${wc.bind} …] — each window names its own binding (code.md §7.2a)'
										pos:     clause_open
									}
								}
							}
							clauses << wc
						}
						'limit' {
							e := p.parse_expr()!
							// cx-core-code#252 (cx pivots): `[limit N per-group=true]` —
							// the first N rows of each group of the [group-by] before it
							mut per_group := false
							if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
								an := p.advance()
								p.advance() // '='
								vt := p.advance()
								if an.text != 'per-group' || vt.text !in ['true', 'false'] {
									return ParseError{
										message: '[limit] takes per-group=true|false, not ${an.text}=${vt.text} (code.md §7.2)'
										pos:     an.pos
									}
								}
								per_group = vt.text == 'true'
								if per_group && !clauses.any(it.kind == .group_by) {
									return ParseError{
										message: '[limit N per-group=true] keeps the first N rows of each group of a [group-by] and follows it — write [group-by KEY] [order-by …] [limit N per-group=true] (code.md §7.2)'
										pos:     clause_open
									}
								}
							}
							p.expect(.rbrack, "']' (closing [limit …])")!
							clauses << ProgramForClause{ kind: .limit, expr: e, per_group: per_group }
						}
						'take' {
							e := p.parse_expr()!
							p.expect(.rbrack, "']' (closing [take …])")!
							clauses << ProgramForClause{ kind: .take, expr: e }
						}
						'drop' {
							e := p.parse_expr()!
							p.expect(.rbrack, "']' (closing [drop …])")!
							clauses << ProgramForClause{ kind: .drop, expr: e }
						}
						'take-while' {
							e := p.parse_expr()!
							p.expect(.rbrack, "']' (closing [take-while …])")!
							clauses << ProgramForClause{ kind: .takewhile, expr: e }
						}
						'drop-while' {
							e := p.parse_expr()!
							p.expect(.rbrack, "']' (closing [drop-while …])")!
							clauses << ProgramForClause{ kind: .dropwhile, expr: e }
						}
						'takewhile' {
							// RETIRED SPELLING (stream 13, L55). Tombstone
							// error, no dual-accept.
							return ParseError{
								message: '[takewhile] is renamed — spell it [take-while …] (stream 13 naming rule: kebab-case multi-word names)'
								pos:     p.peek().pos
							}
						}
						'dropwhile' {
							// RETIRED SPELLING (stream 13, L55). Tombstone
							// error, no dual-accept.
							return ParseError{
								message: '[dropwhile] is renamed — spell it [drop-while …] (stream 13 naming rule: kebab-case multi-word names)'
								pos:     p.peek().pos
							}
						}
						'on-error' {
							// RETIRED (SAP C3c, spec §9.3): per-iteration
							// recovery is a yield-body [?match]. Tombstone
							// error, no dual-accept.
							return ParseError{
								message: '[on-error] is retired (§9.3) — per-iteration recovery is a yield-body [?match]: [?for … [yield [?match F [case [err \$e] H] [else \$v]]]]'
								pos:     p.peek().pos
							}
						}
						'par' {
							// `[par]` / `[par N]` / `[par max]` (#94). Width = the
							// max concurrent workers (a bounded pool). N must be a
							// positive integer; `max` is the only keyword; anything
							// else is a parse error (no silent fallback).
							mut pw := 0
							mut pmax := false
							nk := p.peek_kind()
							if nk == .rbrack {
								// bare [par] → default width
							} else if nk == .number_lit {
								wtok := p.advance()
								if wtok.text.contains('.') || wtok.text.contains('e')
									|| wtok.text.contains('E') {
									return ParseError{
										message:           '[par] width must be a positive integer, got "${wtok.text}"'
										pos:               wtok.pos
										program_committed: true
									}
								}
								w := wtok.text.int()
								if w < 1 {
									return ParseError{
										message:           '[par] width must be ≥ 1, got ${w}'
										pos:               wtok.pos
										program_committed: true
									}
								}
								pw = w
							} else if nk == .ident && p.peek().text == 'max' {
								p.advance()
								pmax = true
							} else {
								t := p.peek()
								return ParseError{
									message:           '[par] expects an integer width or `max`, got "${t.text}"'
									pos:               t.pos
									program_committed: true
								}
							}
							// A second token before `]` (e.g. `[par 8 9]`) is rejected
							// fail-loud (program intent), not silently data-fallback.
							if p.peek_kind() != .rbrack {
								t := p.peek()
								return ParseError{
									message:           '[par] takes at most one width token, got extra "${t.text}"'
									pos:               t.pos
									program_committed: true
								}
							}
							p.advance() // consume ]
							clauses << ProgramForClause{
								kind:        .par
								par_width:   pw
								par_max:     pmax
								after_yield: post_yield
							}
						}
						'lazy' {
							p.expect(.rbrack, "']' (closing [lazy])")!
							clauses << ProgramForClause{ kind: .lazy, after_yield: post_yield }
						}
						'stream' {
							// RETIRED SPELLING (U1.1a, #763). Tombstone
							// error, no dual-accept.
							return ParseError{
								message: '[stream] is renamed — spell it [lazy] (U1.1a: `stream` is the delivery concept\'s name; the [?for] hint means lazy evaluation)'
								pos:     p.peek().pos
							}
						}
						'ordered' {
							p.expect(.rbrack, "']' (closing [ordered])")!
							clauses << ProgramForClause{ kind: .ordered, after_yield: post_yield }
						}
						'fail-fast' {
							// Grammar [129r] (stream-2 W1, #711 item 3): the
							// clause previously fell through to the
							// pattern-generator shortcut and silently
							// mis-parsed as a search for elements named
							// `fail-fast`.
							p.expect(.rbrack, "']' (closing [fail-fast])")!
							clauses << ProgramForClause{ kind: .fail_fast, after_yield: post_yield }
						}
						else {
							return ParseError{
								message: "unknown for-comprehension clause '[${kw.text} …]'"
								pos:     kw.pos
							}
						}
					}
					continue
				}
				// Pattern-generator shortcut (grammar [129b1]): a bare
				// `[pattern]` at a generator position is a document-wide
				// search — sugar for `[in $_ <doc>]` filtered by the pattern.
				// Bind = '_'. The destructuring `[in [PATTERN] SRC]` form is
				// handled inside the `[in …]` clause above; the retired
				// `[pattern] :in SRC` colon form is no longer accepted.
				//
				// cx-private#1812 gap-188: a bracket whose head is not a
				// clause keyword and which does not read as a pattern either
				// (`[while [< $x 3]]`) is an UNKNOWN CLAUSE, refused by its
				// name with the clauses that exist — never the pattern
				// reader's complaint about the first token of its argument.
				gen_open := p.peek().pos
				gen_head := if p.peek_kind_at(1) == .ident { p.peek_at(1).text } else { '' }
				gen_saved := p.save()
				pat := p.parse_bracket(.pattern) or {
					if gen_head != '' {
						p.restore(gen_saved)
						return ParseError{
							message: unknown_for_clause_message(gen_head)
							pos:     gen_open
						}
					}
					return err
				}
				clauses << ProgramForClause{
					kind:   .generator
					bind:   '_'
					source: pat
				}
			}
			else {
				return ParseError{
					message: "unexpected token '${p.peek().text}' in for-comprehension"
					pos:     p.peek().pos
				}
			}
		}
	}
	p.expect(.rbrack, "']' (closing [?for])")!
	yield_node := yield_expr or {
		return ParseError{
			message: "[?for] requires a [yield …] clause"
			pos:     start
		}
	}
	// outer-form / yield-form compatibility rules.
	//   * `:yield-map` REQUIRES `[?for-map]` outer.
	//   * `[?for-map]` REQUIRES `:yield-map` (other yield forms would
	//     have no key/value pair to emit).
	if yield_form == .map && outer_form != .map {
		return ParseError{
			message: '`[?for] [yield-map K V]` requires `[?for-map]` outer'
			pos:     start
		}
	}
	if outer_form == .map && yield_form != .map {
		return ParseError{
			message: '`[?for-map]` requires `[yield-map K V]` clause'
			pos:     start
		}
	}
	// Spec §7.4: `[lazy]` MUST NOT be combined with `[order-by]` or
	// `[group-by]`. Materialising clauses contradict lazy evaluation;
	// the spec mandates a parse-time `cx-err:CXER0100`.
	mut has_lazy := false
	mut has_materialiser := false
	for c in clauses {
		match c.kind {
			.lazy                  { has_lazy = true }
			.order_by, .group_by, .window, .pivot_by { has_materialiser = true }
			else                   {}
		}
	}
	if has_lazy && has_materialiser {
		return ParseError{
			message: "cx-err:CXER0100 — `[lazy]` MUST NOT be combined with `[order-by]`, `[group-by]` or `[window]` (cx-core-code:spec/03-approved/core/code.md §7.4)"
			pos:     start
		}
	}
	if projection.len > 0 && yield_form == .map {
		return ParseError{
			message: '[select] / [rename] shape the record a [yield] produces — a [yield-map K V] has no record to project (code.md §7.2)'
			pos:     projection[0].pos
		}
	}
	return ProgramForComp{
		clauses:     clauses
		projection:  projection
		yield:       yield_node
		yield_value: yield_value_expr
		yield_form:  yield_form
		outer_form:  outer_form
		pos:         start
	}
}

// ── Paren / sequence + map literals ─────────────────────────────────────────

fn (mut p ProgramParser) parse_paren_or_sequence() !ProgramLiteral {
	start := p.peek().pos
	p.expect(.lparen, "'('")!
	if p.peek_kind() == .rparen {
		p.advance()
		return program_literal(ProgramLiteralFields{
			kind:  .sequence_lit
			items: []
			pos:   start
		})
	}
	// RULED: SLOT-1 (#1576) — in a comma-separated sequence a multi-word slot
	// that carries no sigil is PROSE, the data reading (yaml.cxd line 155:
	// `(the CX→YAML emitter quotes keys, so roundtrip depends on this)`). A
	// paren with no depth-0 comma is not a comma sequence and keeps its
	// expression reading whole.
	comma_seq := p.paren_has_top_level_comma()
	mut items := []ProgramNode{}
	items << p.parse_sequence_slot(comma_seq)!.items_of_slot()
	for p.peek_kind() == .comma {
		p.advance()
		if p.peek_kind() == .rparen {
			break
		}
		items << p.parse_sequence_slot(comma_seq)!.items_of_slot()
	}
	p.expect(.rparen, "')'")!
	return program_literal(ProgramLiteralFields{
		kind:  .sequence_lit
		items: items
		// `(x,)` — the trailing comma is what makes ONE item a sequence to the
		// data reading (`(x)` is text there); the emitter keeps it (FMT-3, FIX-1)
		one_tuple: items.len == 1 && comma_seq
		pos:   start
	})
}

// parse_sequence_slot reads one slot of a `(…)` sequence: the prose string
// SLOT-1 reads a sigil-free multi-word slot as, or else the expression.
fn (mut p ProgramParser) parse_sequence_slot(comma_seq bool) !ProgramNode {
	// GAPS-1 (#1810 §11): a spread among a sequence literal's items —
	// `($opening, *$lines, $closing)`.
	if p.at_call_spread() {
		return p.parse_call_spread()!
	}
	if comma_seq {
		n := p.sequence_slot_token_span()
		// a slot carrying a QUOTED token is the data reading's mixed content, as
		// in an element's comma slot (cx-core-data#26 shape 2) — one reading per
		// slot shape in both readers (cx-core-data#32; RULED: SLOT-1, STREAM-1)
		if seq := p.data_reading_of_quoted_prose_slot(n) {
			for _ in 0 .. n {
				p.advance()
			}
			// marked so the sequence literal splices its items: the data reading
			// of a slot inside a sequence is that sequence's own items
			if seq is ProgramLiteral {
				return ProgramNode(program_literal(ProgramLiteralFields{
					...seq.fields()
					splice_slot: true
				}))
			}
			return seq
		}
		if prose := p.sigil_free_prose_slot(n) {
			first := p.peek()
			for _ in 0 .. n {
				p.advance()
			}
			return program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: prose
				pos:     first.pos
			})
		}
	}
	return p.parse_expr()!
}

// sequence_slot_token_span counts the tokens of the sequence slot at the
// cursor — up to the next depth-0 `,` or the closing `)`.
fn (p &ProgramParser) sequence_slot_token_span() int {
	mut depth := 0
	mut n := 0
	for p.pos + n < p.tokens.len {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[p.pos + n].kind
		if depth == 0 && (k == .comma || k == .rparen || k == .eof) {
			break
		}
		match k {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace { depth++ }
			.rbrack, .rparen, .rbrace { depth-- }
			else {}
		}
		n++
	}
	return n
}

// paren_has_top_level_comma reports whether the paren group whose interior
// starts at the cursor (just past its `(`) holds a comma at its own depth.
fn (p &ProgramParser) paren_has_top_level_comma() bool {
	mut depth := 0
	for i := p.pos; i < p.tokens.len; i++ {
		$if test { program_lookahead_tokens++ }
		k := p.tokens[i].kind
		match k {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace {
				depth++
			}
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					return false
				}
				depth--
			}
			.comma {
				if depth == 0 {
					return true
				}
			}
			.eof {
				return false
			}
			else {}
		}
	}
	return false
}

// computed_entry_key_marker is the sentinel `keys[i]` value flagging that
// `items[i]` is a `[?entry KEY-EXPR VAL]` directive (computed map key,
// cx-core-code:spec/03-approved/core/code.md §6.4.2) rather than a statically-keyed value. eval_map resolves
// the directive's KEY-EXPR via the shared name-coercion rule.
pub const computed_entry_key_marker = '__cx_computed_entry__'

// parse_computed_entry_subform parses `[?entry KEY-EXPR VAL]` inside a `{…}`
// map literal. Cursor is AT the `entry` directive_name token (the lexer
// consumed the `[?` opener). Returns a ProgramDirective{name:'entry'} with two
// positional slots (KEY-EXPR, VAL).
fn (mut p ProgramParser) parse_computed_entry_subform() !ProgramNode {
	name_tok := p.expect(.directive_name, "'entry' directive")!
	key_expr := p.parse_atom()!
	val_expr := p.parse_atom()!
	p.expect(.rbrack, "']' (closing [?entry])")!
	return ProgramNode(program_directive(ProgramDirectiveFields{
		name: 'entry'
		slots: [
			ProgramSlot{ kind: .positional, value: key_expr },
			ProgramSlot{ kind: .positional, value: val_expr },
		]
		pos: name_tok.pos
	}))
}

// parse_compound_map_key reads a compound map key (RULED: CKEY-1) at a `(`
// or `[` token: the balanced token span's SOURCE is handed to the data
// reader's compound-key read (read_compound_key_src), so both readings take
// one key with one identity. Answers (key text, key kind, duplicate marker)
// with the cursor on the entry's `:`. A span not followed by `:` refuses as
// the data reading does.
fn (mut p ProgramParser) parse_compound_map_key() !(string, string, string) {
	start_tok := p.peek()
	mut depth := 0
	mut j := p.pos
	for j < p.tokens.len {
		k := p.tokens[j].kind
		if k in [.lparen, .lbrack] {
			depth++
		} else if k in [.rparen, .rbrack] {
			depth--
			if depth == 0 {
				break
			}
		} else if k == .eof {
			break
		}
		j++
	}
	if j >= p.tokens.len || depth != 0 {
		return ParseError{
			message: 'unterminated compound map key'
			pos:     start_tok.pos
		}
	}
	end_tok := p.tokens[j]
	// A compound key is a LITERAL of key scalars: a call, a binding or a
	// directive inside the span is program intent the data reader would read
	// as text — refused by name; a computed key is `[?entry KEY VALUE]`.
	for t in p.tokens[p.pos..j + 1] {
		if t.kind !in [.lparen, .rparen, .lbrack, .rbrack, .comma, .number_lit, .string_lit,
			.ident, .bool_lit, .date_lit, .datetime_lit, .duration_lit, .colon] {
			return ParseError{
				message:           'a compound map key is a literal of key scalars — `${t.text}` computes; write the key as `[?entry KEY VALUE]` (cxdm §2.6.1, cx-err:CXERMAP-BADKEY)'
				pos:               t.pos
				program_committed: true
			}
		}
	}
	if j + 1 >= p.tokens.len || p.tokens[j + 1].kind != .colon {
		return ParseError{
			message:           'a collection literal cannot open a map key — a map value fills its whole collection slot: make it ONE item (`{m: (1, (2, 3))}`) or separate entries with `,` (cx-err:CXER0100)'
			pos:               start_tok.pos
			program_committed: true
		}
	}
	so := start_tok.pos.offset
	eo := end_tok.pos.offset + 1
	if so < 0 || eo > p.source.len || so >= eo {
		return ParseError{
			message: 'compound map key: source span unavailable'
			pos:     start_tok.pos
		}
	}
	kind, image := read_compound_key_src(p.source[so..eo]) or {
		return ParseError{
			message:           err.msg()
			pos:               start_tok.pos
			program_committed: true
		}
	}
	p.pos = j + 1
	if is_compound_key_kind(kind) {
		return image, kind, '${kind}:${image}'
	}
	// A sequence of one is its member: the scalar key, stamped only when its
	// image does not imply its kind (emit_map_key's rule).
	if kind == 'string' {
		return image, 'string', 'string:${cx_nfc_name(image)}'
	}
	stamp := if cx_autotype_kind_name(image) == kind { '' } else { kind }
	return image, stamp, '${kind}:${image}'
}

fn (mut p ProgramParser) parse_map_literal() !ProgramLiteral {
	start := p.peek().pos
	p.expect(.lbrace, "'{'")!
	mut keys := []string{}
	mut key_kinds := []string{}
	mut decl_kinds := []string{}
	mut items := []ProgramNode{}
	// #920 (MSS-3 item 7 parity): the program reading dup-checks literal
	// map keys exactly as the data reading does (W014, identity =
	// (kind, canonical image), NFC for string keys) — it used to admit
	// `{1: a, 1::int: c}` silently while `cx --from=cx` refused it.
	mut seen_keys := map[string]bool{}
	for p.peek_kind() != .rbrace && p.peek_kind() != .eof {
		// Computed-key map entry `[?entry KEY-EXPR VAL]` (grammar [127u];
		// cx-core-code:spec/03-approved/core/code.md §6.4.2). Stored as an item carrying the [?entry]
		// directive (two positional slots), with the sentinel key marker
		// `__cx_computed_entry__` so eval_map resolves it via name coercion.
		if p.peek_kind() == .directive_name && p.peek().text == 'entry' {
			ent := p.parse_computed_entry_subform()!
			keys << computed_entry_key_marker
			key_kinds << ''
			decl_kinds << ''
			items << ent
			if p.peek_kind() == .comma {
				p.advance()
			}
			continue
		}
		// cx-core-code#261 (cx pivots): a bare `$key` entry in the record a
		// grouped [?for] yields is the group key under the column name its
		// canonical text gives — `[$year $r.date]` is `year_date`, `$r.k` is
		// `k`; a tuple key is one column per member, in order (`$key[i]`).
		// Read as the named entries it means, so every evaluator, the
		// projection's static check and the canonical text see plain keys.
		if p.yield_group_key.len > 0 && p.peek_kind() == .dollar
			&& p.peek_kind_at(1) == .ident && p.peek_at(1).text == 'key'
			&& p.peek_kind_at(2) in [ProgramTokenKind.comma, .rbrace] {
			kt := p.advance()
			p.advance()
			cnames, cvals := group_key_columns(p.yield_group_key[0], kt.pos)!
			for ci, cn in cnames {
				cmarker := 'string:${cx_nfc_name(cn)}'
				if cmarker in seen_keys {
					return ParseError{
						message:           'W014: duplicate map key (cx-err:CXERMAP-DUPKEY) — the bare `\$key` entry names the column `${cn}` (the group key\'s canonical text), which this record already carries'
						pos:               kt.pos
						program_committed: true
					}
				}
				seen_keys[cmarker] = true
				keys << cn
				key_kinds << 'string'
				decl_kinds << ''
				items << cvals[ci]
			}
			if p.peek_kind() == .comma {
				p.advance()
			}
			continue
		}
		key_tok := p.peek()
		// the bare `null` key is the null scalar, which cxdm.md §2.6 bars from key
		// position — the data reader's W014 refusal, word for word, never the
		// string 'null' (a quoted 'null' stays the string key) (cx-core-data#19;
		// RULED: CXF-5, STREAM-1)
		if key_tok.kind == .ident && key_tok.text == 'null'
			&& p.peek_at(1).kind == .colon {
			return ParseError{
				message:           'W014: null is not a valid map key (cx-err:CXERMAP-BADKEY)'
				pos:               key_tok.pos
				program_committed: true
			}
		}
		// RULED: CKEY-1 — a sequence or array literal of key scalars is a
		// COMPOUND key (cxdm §2.6): `{(3, 4): :visited}`. Its source span is
		// read by the DATA reader's own compound-key read (one implementation,
		// two readings — reader parity), and the key is carried as its
		// canonical image with the kind `sequence` / `array`.
		if key_tok.kind in [.lparen, .lbrack] && p.source != '' {
			ck_key, ck_kind, ck_marker := p.parse_compound_map_key()!
			if ck_marker in seen_keys {
				return ParseError{
					message:           'W014: duplicate map key (cx-err:CXERMAP-DUPKEY)'
					pos:               key_tok.pos
					program_committed: true
				}
			}
			seen_keys[ck_marker] = true
			p.advance() // the entry's ':' (checked by parse_compound_map_key)
			if p.peek_kind() == .double_colon {
				return ParseError{
					message:           'a compound map key declares no field — `k: ::T` takes a scalar key (cxdm §2.6.1, cx-err:CXERMAP-BADKEY)'
					pos:               p.peek().pos
					program_committed: true
				}
			}
			keys << ck_key
			key_kinds << ck_kind
			decl_kinds << ''
			ck_val := p.parse_expr() or {
				if err is ParseError {
					return ParseError{
						...err
						program_committed: true
					}
				}
				return err
			}
			items << ck_val
			if p.peek_kind() == .comma {
				p.advance()
			}
			continue
		}
		// #777 (RULED: 777-1a): the program map grammar admits the key kinds
		// the DATA reading already accepts. Restricting it to string/ident/
		// number did not refuse a bool- or date-keyed literal — it pushed the
		// WHOLE map out of the `__cx_map__` envelope into the data reading, so
		// the lane a map landed in was decided by its key's token kind, and
		// the two lanes carry different canonical rules. Every CXDM scalar
		// kind but `atom` is admissible in key position (cxdm.md §2.3).
		mut key := match key_tok.kind {
			.string_lit { p.advance().text }
			.ident      { p.advance().text }
			.number_lit { p.advance().text }
			.bool_lit   { p.advance().text }
			.date_lit   { p.advance().text }
			.datetime_lit { p.advance().text }
			else {
				// An ATOM-key attempt (`{:name: 1}`) is a named refusal,
				// not a generic "unexpected token": atoms are barred from
				// key position by cxdm.md §2.6 (whose rationale note
				// records why), and the DATA reading already names it
				// CXERMAP-BADKEY (vcx/cx/parser.v). Naming it identically
				// here is the D3 rider of the EN packet — one prohibition
				// should not answer with two different diagnostics
				// depending on which reading a map literal landed in.
				// An atom lexes as `:` + a glued ident (program_lexer.v).
				if key_tok.kind == .colon {
					nx := p.peek_at(1)
					if nx.kind == .ident && nx.pos.offset == key_tok.pos.offset + 1 {
						return ParseError{
							message: 'atom is not a valid map key (cx-err:CXERMAP-BADKEY)'
							pos:     key_tok.pos
						}
					}
				}
				// cx-private#1821 §17 (gap-293, RULED: GAPS-2): a COMPUTED key
				// (`{[+ $k 1]: 1}`, `{$k: 1}`) names the forms that take one —
				// it used to list only the scalar key kinds, and nothing
				// pointed at [?entry] or map:entry.
				if key_tok.kind in [.lbrack, .ldirective, .directive_name, .dollar, .lparen] {
					return ParseError{
						message:           "expected map key (string/ident/number/bool/date/datetime), got '${key_tok.text}' — a map literal's keys are written values; a COMPUTED key is built with {[?entry K V]} inside the literal or [\$map:entry K V]"
						pos:               key_tok.pos
						program_committed: true
					}
				}
				return ParseError{
					message: "expected map key (string/ident/number/bool/date/datetime), got '${key_tok.text}'"
					pos:     key_tok.pos
				}
			}
		}
		// The kind is recorded only when it does NOT follow from the image:
		// a bare `7`/`true`/`2026-08-16` is self-identifying and stays
		// unstamped, while a STRING key carries `string` so a name- or
		// number-shaped image (`'true'`, `'7'`) renders QUOTED instead of
		// re-parsing as a bool/int key.
		//
		// A bare IDENT key is a STRING key too — lexicon.ebnf [L87]:
		// "Bare-Ident key == quoted-string key" — so it takes the SAME kind,
		// and `{yes: v}` / `{'yes': v}` stay ONE key (identical kind and
		// image). Stamping only the quoted spelling would have split one key
		// into two, which [L87] forbids.
		mut key_kind := if key_tok.kind in [.string_lit, .ident] { 'string' } else { '' }
		// Ascribed numeric map keys (#776; stream 11 §8 — RULED:
		// `{1:} ≠ {1::bigint:} ≠ {1.0:}`, three distinct keys): key
		// identity is canonical-form identity. #777 (RULED: 777-1a) moves
		// the ascription OUT of the key text and into the key's KIND: the
		// text form made the three distinct in the AST but not across the
		// round trip — `{1::bigint: v}` rendered `{'1::bigint': v}`, a
		// STRING key, because the name carried a `:` and quoted. The kind
		// keeps them distinct AND re-parsing as themselves. Validated with
		// the same coercion as the expression form (hex-under-exact
		// refuses).
		mut key_marker := ''
		if p.peek_kind() == .double_colon && p.map_key_glue_ok(key_tok) {
			dc := p.advance()
			tt := p.peek()
			if tt.kind != .ident || tt.pos.offset != dc.pos.offset + 2
				|| !is_valid_type_tag(tt.text) {
				return ParseError{
					message:           'malformed type ascription on map key `${key}`'
					pos:               dc.pos
					program_committed: true
				}
			}
			p.advance()
			// RULED: MSS-3 item 7 (#917): the ascription is admitted on ANY
			// key kind and coerce-CHECKED identically in both readers (the
			// shared strict core) — `{'k'::int: 5}` refuses, `{a::string: 5}`
			// normalizes, exactly as the data reading.
			sn := coerce_scalar_strict(tt.text, key) or {
				// Same teaching as the data reader: the slip is usually a
				// typed-FIELD intent (#917 UX).
				return ParseError{
					message:           '${err.msg()} — a key ascription types the KEY (`{1.10::decimal: x}`); to type this field\'s VALUE write `${key}: ::${tt.text} 30` (or `${key}: 30::${tt.text}`), to declare it valueless write `${key}: ::${tt.text}`'
					pos:               key_tok.pos
					program_committed: true
				}
			}
			if sn.data_type !in [.int_type, .float_type, .string_type, .bool_type,
				.date_type, .datetime_type, .time_type, .bytes_type, .decimal_type, .bigint_type] {
				return ParseError{
					message:           '${scalar_type_name(sn.data_type)} is not a valid map key (cx-err:CXERMAP-BADKEY)'
					pos:               key_tok.pos
					program_committed: true
				}
			}
			key_kind = tt.text
			key_marker = '${scalar_type_name(sn.data_type)}:${scalar_value_str(sn.value)}'
		} else if p.peek_kind() == .double_colon {
			// RULED: MSS-3 item 3 (#917): a SPACED `::` after a map key is
			// never the separator — same loud guidance as the data reader.
			return ParseError{
				message:           'a type annotation must be glued — write `k::T: v` to type the key, `k: ::T v` or `k: v::T` to type the value, `k: ::T` to declare the field, or `k: :name` for an atom value'
				pos:               p.peek().pos
				program_committed: true
			}
		}
		if key_marker == '' {
			// Plain key: identity is (kind, image) — an ident/quoted key IS
			// a string key regardless of its image ([L87]: {'7':} and {7:}
			// are TWO keys), and a self-identifying image takes its own
			// kind (a bare `7` is an int key). String keys compare NFC.
			kind_name := if key_kind == 'string' { 'string' } else { cx_autotype_kind_name(key) }
			if kind_name == 'string' {
				key_marker = 'string:${cx_nfc_name(key)}'
			} else {
				ksn := coerce_scalar_strict(kind_name, key) or {
					ScalarNode{ data_type: .string_type, value: sv_of(key) }
				}
				key_marker = '${scalar_type_name(ksn.data_type)}:${scalar_value_str(ksn.value)}'
			}
		}
		if key_marker in seen_keys {
			return ParseError{
				message:           'W014: duplicate map key (cx-err:CXERMAP-DUPKEY)'
				pos:               key_tok.pos
				program_committed: true
			}
		}
		seen_keys[key_marker] = true
		if p.peek_kind() != .colon {
			// Rebuilt rather than expect()-rewrapped: storing err.msg()
			// double-rendered the code and position ('cx-err:CXER0100: …
			// at line 1:29 at line 1:29' — the #880 class, playground
			// report 2026-08-22). The common intent behind a stray token
			// here is a typed field, so the refusal teaches the spelling.
			return ParseError{
				message:           "expected ':' after map key, got ${p.peek().text} — a map value is ONE expression (a typed value is `k: ::int 30` or `k: 30::int`)"
				pos:               p.peek().pos
				program_committed: true
			}
		}
		p.advance()
		// RULED: MSS-4 (#917): `k: ::T` — a prefix annotation as the sole
		// value DECLARES the field (kind T, value ABSENT). Typed values stay
		// postfix, so a value after the annotation remains a parse error.
		if p.peek_kind() == .double_colon {
			dc := p.advance()
			tt := p.peek()
			if tt.kind != .ident || tt.pos.offset != dc.pos.offset + 2 {
				return ParseError{
					message:           'expected a type name glued to `::` in a map-entry declaration'
					pos:               dc.pos
					program_committed: true
				}
			}
			p.advance()
			mut tag := tt.text
			if p.peek_kind() == .lbrack && p.peek().pos.offset == tt.pos.offset + tt.text.len {
				p.advance()
				if p.peek_kind() != .rbrack {
					return ParseError{
						message:           "expected ']' closing the array-kind suffix"
						pos:               p.peek().pos
						program_committed: true
					}
				}
				p.advance()
				tag += '[]'
			}
			if !is_valid_kind_tag(tag) {
				return ParseError{
					message:           'unknown kind `${tag}` in map-entry declaration — the vocabulary is [157] KindName (cx-err:CXER0107 E_UNKNOWN_TYPE_TAG)'
					pos:               tt.pos
					program_committed: true
				}
			}
			// RULED: MSS-7 (#917, owner "1a"): a scalar VALUE token after
			// the prefix types it — `{age: ::int 30}` — through the shared
			// strict core; the coerced scalar rides the node_lit seam (the
			// program reading of a typed scalar IS the data reading). A
			// token followed by `:` is the NEXT ENTRY's key and the entry
			// stays a declaration.
			cand := p.peek()
			cand_is_lit := cand.kind in [.number_lit, .string_lit, .bool_lit, .date_lit,
				.datetime_lit, .time_lit, .duration_lit, .ident]
			cand_is_key := p.pos + 1 < p.tokens.len && p.tokens[p.pos + 1].kind == .colon
			if cand_is_lit && !cand_is_key {
				if !is_valid_type_tag(tag) {
					return ParseError{
						message:           'kind `${tag}` declares only — it cannot coerce a value; scalar tags type values (`k: ::int 30`) (cx-err:CXER0290)'
						pos:               cand.pos
						program_committed: true
					}
				}
				p.advance()
				vsn := if tag == 'string' && cand.kind == .string_lit {
					ScalarNode{ data_type: .string_type, value: sv_of(cand.text) }
				} else {
					coerce_scalar_strict(tag, cand.text) or {
						return ParseError{
							message:           err.msg()
							pos:               cand.pos
							program_committed: true
						}
					}
				}
				keys << key
				key_kinds << key_kind
				decl_kinds << ''
				// The node_lit seam re-emits `str_val` verbatim, so the typed
				// value carries its own spelling — `::int 30` — or the program
				// emitter wrote nothing after the key (`{age: }`) and `cx fmt`
				// declined every file holding one (examples/vcore.cx, MSS-7).
				typed_src := '::${tag} ' + if cand.kind == .string_lit {
					mut qb := new_emitter(cand.text.len + 2, false)
					emit_quoted_string(mut qb, cand.text)
					qb.str()
				} else {
					cand.text
				}
				items << ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .node_lit
					str_val: typed_src
					pos:     dc.pos
					x: program_literal_x(ProgramLiteralX{node: ?Node(mk_scalar_node(vsn))})
				}))
				if p.peek_kind() == .comma {
					p.advance()
				}
				continue
			}
			keys << key
			key_kinds << key_kind
			decl_kinds << tag
			items << ProgramNode(program_literal(ProgramLiteralFields{ kind: .string_lit, pos: dc.pos })) // the `::` position: the entry's layout unit (FMT-3)
			if p.peek_kind() == .comma {
				p.advance()
			}
			continue
		}
		val := p.parse_expr() or {
			// RULED: MSS-3 item 6 (#917): a failed parse inside a map literal
			// is PROGRAM intent — it must surface, never be silently re-read
			// through the data lane.
			if err is ParseError {
				return ParseError{
					...err
					program_committed: true
				}
			}
			return err
		}
		keys << key
		key_kinds << key_kind
		decl_kinds << ''
		items << val
		if p.peek_kind() == .comma {
			p.advance()
		}
	}
	p.expect(.rbrace, "'}'")!
	return program_literal(ProgramLiteralFields{
		kind:       .map_lit
		items:      items
		pos:        start
		x: program_literal_x(ProgramLiteralX{keys: keys, key_kinds: key_kinds, decl_kinds: decl_kinds})
	})
}

// map_key_glue_ok reports whether the `::` at the cursor is GLUED to the
// map key token (RULED: MSS-3 item 3 — glue is the ascription discipline).
// For quoted keys the decoded text length cannot recover the source span
// (quotes, escapes), so glue is judged by the byte before the `::`: it must
// be the key's closing quote. Token-only legacy callers (no source) stay
// permissive.
fn (p &ProgramParser) map_key_glue_ok(key_tok ProgramToken) bool {
	dc := p.peek()
	if key_tok.kind == .string_lit {
		if p.source.len == 0 {
			return true
		}
		off := dc.pos.offset
		if off <= 0 || off >= p.source.len {
			return false
		}
		prev := p.source[off - 1]
		return prev == `'` || prev == `"`
	}
	return dc.pos.offset == key_tok.pos.offset + key_tok.text.len
}

// parse_pattern_binding parses ONE pattern-position binding from source —
// `$name`, `$name::T`, `_::T`, or `*$name` — and nothing else (the whole
// source must be that one token group). It is the re-parse half of the
// `<cx:expr>` hatch for quoted patterns (#1149): `[?quote]` lowers a binding
// that carries a rest marker or a value-kind test to `<cx:expr>` with the
// codec's own source (`*$r`, `$n::int`), and `parse_program` cannot read
// those spellings — a rest-bind or `::T` is legal only inside a pattern.
pub fn parse_pattern_binding(source string) !ProgramNode {
	tokens := tokenize(source)!
	mut p := ProgramParser{ tokens: tokens, source: source }
	node := if p.peek_kind() == .star {
		p.parse_rest_bind()!
	} else if p.peek_kind() == .ident && p.peek().text == '_' && p.peek_kind_at(1) == .double_colon {
		p.parse_underscore_typetest()!
	} else {
		p.parse_binding_pattern()!
	}
	if p.peek_kind() != .eof {
		return ParseError{
			message: 'pattern binding: trailing input after the binding'
			pos:     p.peek().pos
		}
	}
	return node
}

// ── ATTRB-1 (cx-core-data#26 shape 1): grammar [50] for a body with no `$` ──

// at_element_attr_clause reports whether the cursor stands on an
// element-construction attribute clause — `name=v`, the typed `name::T=v`, or
// the namespaced `prefix:local=v` — the three shapes the element loop takes as
// an attribute.
fn (p &ProgramParser) at_element_attr_clause() bool {
	if p.peek_kind() == .ident && p.peek_kind_at(1) == .eq {
		return true
	}
	if p.attr_ascription_ahead() {
		return true
	}
	if _ := p.qname_attr_name_ahead() {
		return true
	}
	return false
}

// body_has_own_level_eq reports whether the body from the cursor to its closing
// `]` carries an `=` at its own level. Called at the body's first item, after
// the leading attributes, so every such `=` stands after body content.
fn (p &ProgramParser) body_has_own_level_eq() bool {
	mut depth := 0
	for i := p.pos; i < p.tokens.len; i++ {
		$if test { program_lookahead_tokens++ }
		match p.tokens[i].kind {
			.lbrack, .ldirective, .directive_name, .lparen, .lbrace {
				depth++
			}
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					return false
				}
				depth--
			}
			.eq {
				if depth == 0 {
					return true
				}
			}
			.eof {
				return false
			}
			else {}
		}
	}
	return false
}

// body_carries_dollar_value reports whether the body from the cursor (its first
// item, past the leading attributes) to its closing `]` carries a `$` VALUE at
// its own level — a `$` token there (a binding, a hole, a late attribute value
// `k=$v`) or an own-level `[$…]` call — the bodies code.md §6.4.1's
// interleave still governs (RULED: ATTRB-1). A `$` in a LEADING attribute
// value is not the body's: `[x a=$v 1 2 k=3, 4]` keeps the comma body.
fn (p &ProgramParser) body_carries_dollar_value() bool {
	mut depth := 0
	for i := p.pos; i < p.tokens.len; i++ {
		$if test { program_lookahead_tokens++ }
		t := p.tokens[i]
		match t.kind {
			.lbrack {
				if depth == 0 && i + 1 < p.tokens.len && p.tokens[i + 1].kind == .dollar
					&& p.tokens[i + 1].pos.offset == t.pos.offset + 1 {
					return true
				}
				depth++
			}
			.ldirective, .directive_name, .lparen, .lbrace {
				depth++
			}
			.rbrack, .rparen, .rbrace {
				if depth == 0 {
					return false
				}
				depth--
			}
			.dollar {
				if depth == 0 {
					return true
				}
			}
			.eof {
				return false
			}
			else {}
		}
	}
	return false
}

// comma_body_by_data_oracle answers the DATA reader's §9 [L25c] reading of the
// comma body at the cursor — each slot read by the data reader's own slot lane
// (`parse_collection_item`, as `parse_comma_body` reads it) — or none when the
// body is not a flat comma body to the data reader (RULED: ATTRB-1). The
// program lexer cannot be asked: after a glued `name=` it scans the value with
// the ATTRIBUTE rule, which keeps a comma inside the value (lexicon §10), so the
// slot boundary the data reading puts there is not a token boundary here.
fn (mut p ProgramParser) comma_body_by_data_oracle(start Position) ?ProgramNode {
	lo := p.peek().pos.offset
	if lo < 0 || lo >= p.source.len {
		return none
	}
	src_b := unsafe { bytes_view(p.source) }
	if !flat_comma_array_body_at(src_b, lo) {
		return none
	}
	saved := p.pos
	mut dp := new_parser(p.source)
	dp.pos = lo
	mut items := []ProgramNode{}
	for {
		dp.skip_ws_and_line_comments()
		if dp.at_end() {
			p.pos = saved
			return none
		}
		if dp.peek() == `]` {
			break // end, or a single trailing comma — the data reading drops it
		}
		ilo := dp.pos
		node := dp.parse_collection_item(false) or {
			p.pos = saved
			return none
		}
		ihi := dp.pos
		for p.peek_kind() != .eof && p.peek().pos.offset < ilo {
			p.advance()
		}
		item := program_node_of_data_comma_item(node, p.source[ilo..ihi], p.peek().pos) or {
			p.pos = saved
			return none
		}
		items << item
		dp.skip_ws_and_line_comments()
		if dp.at_end() {
			p.pos = saved
			return none
		}
		b := dp.peek()
		if b == `,` {
			dp.advance()
			continue
		}
		if b == `]` {
			break
		}
		p.pos = saved
		return none
	}
	end := dp.pos
	for p.peek_kind() != .eof && p.peek().pos.offset < end {
		p.advance()
	}
	if p.peek_kind() != .rbrack || p.peek().pos.offset != end {
		p.pos = saved
		return none
	}
	return ProgramNode(program_literal(ProgramLiteralFields{
		kind:  .array_lit
		items: items
		pos:   start
	}))
}

// program_node_of_data_comma_item turns one slot of the data reader's comma
// body into the program literal the token path builds for the same slot: a text
// run or a quoted string is the string, a scalar its native literal (through
// `bare_run_literal`, the data core's own auto-typing of the slot's spelling),
// a mixed slot the sequence of its text and string items (cx-core-data#26 shape
// 2). Anything else is not a flat slot: none.
fn program_node_of_data_comma_item(node Node, spelled string, pos Position) ?ProgramNode {
	if node.is_text_node() {
		return ProgramNode(program_literal(ProgramLiteralFields{
			kind:    .string_lit
			str_val: node.text_node().value
			pos:     pos
		}))
	}
	if node.is_scalar_node() {
		sn := node.scalar_node()
		if sn.data_type == .string_type {
			return ProgramNode(program_literal(ProgramLiteralFields{
				kind:    .string_lit
				str_val: sn.value.string_value()
				pos:     pos
			}))
		}
		return bare_run_literal(ProgramToken{
			kind: .bare_value
			text: spelled.trim_space()
			pos:  pos
		})
	}
	if node.is_sequence_node() {
		mut items := []ProgramNode{}
		for it in node.sequence_node().items {
			if it.is_text_node() {
				items << ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: it.text_node().value
					pos:     pos
				}))
			} else if it.is_scalar_node() && it.scalar_node().data_type == .string_type {
				items << ProgramNode(program_literal(ProgramLiteralFields{
					kind:    .string_lit
					str_val: it.scalar_node().value.string_value()
					pos:     pos
				}))
			} else {
				return none
			}
		}
		return ProgramNode(program_literal(ProgramLiteralFields{
			kind:  .sequence_lit
			items: items
			pos:   pos
		}))
	}
	return none
}

// offset_in_spans reports whether byte offset `j` lies inside one of the
// half-open extents [lo[k], hi[k]).
fn offset_in_spans(j int, lo []int, hi []int) bool {
	for k in 0 .. lo.len {
		if j >= lo[k] && j < hi[k] {
			return true
		}
	}
	return false
}

// items_of_slot answers the items one `(…)` sequence slot contributes: the
// data reading's mixed-content sequence of a quoted prose slot splices into
// the enclosing sequence (the data reading flattens it: `(1 'a' 2, 3)` is
// ('1 ', 'a', ' 2', 3) — cx-core-data#32), every other slot is one item.
fn (n ProgramNode) items_of_slot() []ProgramNode {
	if n is ProgramLiteral && n.splice_slot() {
		return n.items()
	}
	return [n]
}

// parse_match_pattern_source parses ONE MatchPattern (grammar [140a]) from
// source — the whole source must be that one pattern. A destructuring
// parameter's pattern (GAPS-2, cx-private#1819 §13; DefParam.pattern) is
// read back through it once, when its closure is built.
pub fn parse_match_pattern_source(source string) !ProgramNode {
	tokens := tokenize(source)!
	mut p := ProgramParser{ tokens: tokens, source: source }
	node := p.parse_match_pattern()!
	if p.peek_kind() != .eof {
		return ParseError{
			message: 'parameter pattern: trailing input after the pattern'
			pos:     p.peek().pos
		}
	}
	return node
}

// group_key_columns — cx-core-code#261 (cx pivots): the columns a bare `$key`
// entry stands for in a grouped yield's record: one per member of a tuple key
// `(A, B, …)` (its value `$key[i]`), else one (`$key`). Each column's name is
// its key expression's canonical text (group_key_column_name); a member with
// no such text is `key` (`key<i>` in a tuple), and a name a tuple already gave
// takes `_<i>` (code.md §7.2).
fn group_key_columns(key ProgramNode, at Position) !([]string, []ProgramNode) {
	mut names := []string{}
	mut vals := []ProgramNode{}
	if key is ProgramLiteral && key.kind == .sequence_lit {
		for i, m in key.items() {
			mut nm := group_key_column_name(m)
			if nm == '' {
				nm = 'key${i + 1}'
			}
			if nm in names {
				nm = '${nm}_${i + 1}'
			}
			names << nm
			prog := parse_program_at('\$key[${i + 1}]', at)!
			vals << prog.body
		}
		return names, vals
	}
	mut nm := group_key_column_name(key)
	if nm == '' {
		nm = 'key'
	}
	prog := parse_program_at('\$key', at)!
	return [nm], [prog.body]
}

// group_key_column_name — a group key expression's canonical column text: a
// field or binding read is its last name (`$r.k`, `$r@k`, `$k` -> `k`); a call
// is its function's name followed by its arguments' texts, joined by `_`
// (`[$year $r.date]` -> `year_date`, `[$str:upper $r.name]` -> `upper_name`;
// an operator head writes none: `[% $r.id 7]` -> `id_7`);
// a scalar literal is its text; anything else has none (''). Characters other
// than letters, digits, `_` and `-` read as `_`.
fn group_key_column_name(n ProgramNode) string {
	raw := match n {
		ProgramBinding {
			mut t := ''
			for i := n.path().len - 1; i >= 0; i-- {
				if n.path()[i].name != '' {
					t = n.path()[i].name
					break
				}
			}
			if t == '' && n.path().len == 0 {
				t = n.name.all_after_last(':')
			}
			t
		}
		ProgramCall {
			mut parts := []string{}
			head := n.name.trim_left('$').all_after_last(':')
			// an operator head (`[% $r.id 7]`) writes no name of its own
			if head.bytes().any(it.is_letter() || it.is_digit()) {
				parts << head
			}
			for a in n.args() {
				at := group_key_column_name(a)
				if at != '' {
					parts << at
				}
			}
			parts.join('_')
		}
		ProgramLiteral {
			match n.kind {
				// an operator form (`[% $r.id 7]`, `[+ $a $b]`) reads as a call
				.cx_element {
					mut parts := []string{}
					if n.name().bytes().any(it.is_letter() || it.is_digit()) {
						parts << n.name()
					}
					for a in n.items() {
						at := group_key_column_name(a)
						if at != '' {
							parts << at
						}
					}
					parts.join('_')
				}
				.int_lit { if n.src() != '' { n.src() } else { n.int_val().str() } }
				.string_lit, .bigint_lit, .decimal_lit, .date_lit, .datetime_lit { if n.src() != '' { n.src() } else { n.str_val() } }
				.bool_lit { n.bool_val().str() }
				else { '' }
			}
		}
		else {
			''
		}
	}
	mut b := []u8{cap: raw.len}
	for c in raw.bytes() {
		b << if c.is_letter() || c.is_digit() || c == `_` || c == `-` { c } else { `_` }
	}
	return b.bytestr()
}
