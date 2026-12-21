module cx

// ── CX code token model ──────────────────────────────────────────────────────────
//
// ProgramToken kinds, positions, and the directive-name closed set, locked to
// cx-core-code:spec/03-approved/core/code.md §3 (lexical structure) and §4.1 (directive registry).
//
// Grammar reference: spec/03-approved/formal/grammar.ebnf productions [120]–[129]. The
// ProgramDirName closed set in [127e] mirrors `directive_names` below — gate 3
// of the §11.6 release gates verifies set-equality across this module,
// the §4.1 registry, the EBNF, spec/03-approved/core/ast.md, and code.md.
//
// Co-evolves with the spec. Adding a directive requires a spec
// change per cx-private:spec/03-approved/process/governance.md §10 and updates in all five sites.

// ProgramTokenKind enumerates every terminal the program lexer emits.
pub enum ProgramTokenKind {
	// Structural sigils
	lbrack            // '['
	rbrack            // ']'
	ldirective        // '[?'
	lparen            // '('
	rparen            // ')'
	lbrace            // '{'
	rbrace            // '}'
	comma             // ','
	// Pattern / binding / path sigils
	dollar            // '$'
	at                // '@'
	at_bang           // '@!'
	colon             // ':' (slot label prefix — parser confirms label)
	double_colon      // '::' — CXPath axis separator
	slash             // '/'
	double_slash      // '//' — CXPath descendant-or-self axis
	dot               // '.'
	star              // '*'
	double_star       // '**'
	pipe              // '|'
	plus              // '+'
	minus             // '-' (standalone; '-DIGIT' is a number literal)
	percent           // '%' — modulo operator head [% a b] (#598, aliases $mod)
	// Comparison operators (used in pattern @attr predicates and exprs)
	eq                // '='
	neq               // '!='
	lt                // '<'
	le                // '<='
	gt                // '>'
	ge                // '>='
	tilde             // '~' — graded-similarity operator head (similar.md §3.1)
	// Postfix call markers
	bang              // '!' postfix-or-standalone (parser disambiguates)
	qmark             // '?' postfix-or-standalone (parser disambiguates)
	// Literals
	ident             // [A-Za-z_][A-Za-z0-9_-]*
	directive_name    // 'match' | 'for' | 'modify' | ... (one of directive_names)
	string_lit        // '...' or "..."
	number_lit        // 123, -1.5, 1.5e10, etc.
	bool_lit          // 'true' | 'false'
	duration_lit      // 100ms, 5s, 1h30m, 2w (lexicon [L27] — exact span)
	period_lit        // 3mo, 1y, 1y6mo (lexicon [L28] — calendar span)
	date_lit          // 2024-01-15 (lexicon §9 [L23] — ONE token)
	datetime_lit      // 2024-01-15T10:30:00Z (lexicon §9 [L24] — ONE token)
	time_lit          // 07:32:00, 07:32:00.5 (lexicon §9 [L24a] — ONE token; cx-private#1876)
	// DATA↔PROGRAM seam: a pure-DATA construct embedded verbatim in program
	// source — raw text `[#…#]`, an entity / char reference `&…;` / `&#…;`, or a
	// declaration `[!…]` (DTD decls + `[!DOCTYPE …]`). `text` carries the WHOLE
	// span (delimiters included); the parser delegates to `cx.parse_data_node`.
	data_span
	// #923 (RULED: BC-1): a bare attribute-value RUN — the whole ws-delimited
	// token after a glued `name=` inside a `[…]` context, scanned with the
	// DATA reading's attr-token rule (read_token_for_attr_into: up to
	// whitespace / `]`). Emitted by the lexer's attr-value micro-mode so the
	// program reading of `[server host=0.0.0.0]` is the data reading (the
	// string '0.0.0.0'), never a greedy number parse that truncates to 0.0
	// and spills phantom body items. `text` carries the run verbatim; the
	// parser auto-types it through the data core. The lexer does NOT emit
	// this for runs the program reading deliberately reads as expressions
	// (leading `'` `"` `$` `(` `[` `{` `:`, runs containing `/` or `::`, or
	// runs abutting `'` `"` `(` `[` `{` mid-run — quotes, bindings, calls,
	// collections, CXPath, ascriptions keep their lanes).
	bare_value
	// End of input
	eof
}

// Position carries 1-based line / column plus the absolute byte offset.
// Lexer errors and parser errors both cite Position so diagnostics can
// be rendered uniformly.
pub struct Position {
pub:
	offset int // 0-based byte offset into source
	line   int // 1-based
	col    int // 1-based
	// foreign marks a position that locates a form in a text the program
	// being evaluated does NOT contain — a bundled `[?lib]` module's def body,
	// re-parsed at load time from its own first byte (RULED: 1545-a, #1545).
	// The line/col stay real, so everything that needs to tell two forms of
	// that module apart still can (`state_key`'s lexical fallback keys 22
	// unnamed `[?retry]` directives in `stdlib/connector.cx` this way); what
	// the flag says is that the position is not an answer to "where in MY
	// program", which is the only question `at='L:C'` is asked.
	foreign bool
	// file names the text a position is in when that text is a `[?lib]`
	// module FILE the writer can open rather than the program itself
	// (cx-private#1812 section 4): a source_file_id, 0 for the program's own
	// text. A bundled module's positions stay `foreign` (1545-a) and carry 0.
	file int
}

// ProgramComment is one comment the program lexer skipped, retained so
// `cx fmt` can put it back (#1320).
//
// WHY THIS IS NOT A ProgramNode, and not a field on one. `parse_program`
// discarding comments is what made `cx fmt` decline every comment-bearing
// file — 194 of 263 `.cx` files in this checkout — because the program lane
// would have deleted them. The obvious repair, attaching trivia to AST nodes,
// would push comments into `program_node_to_source`, and that function is not
// only the formatter's canonical form: it is the equality ORACLE for
// `fmt_source` / `let_collapse` / `predicate_migrate`, the VALUE of a
// `cx:expr` scalar (`dynamic_construction.v`, `eval.v`), and the text
// `lower_to_cx_node.v` slices into `[?match]` components. A `cx:expr` must not
// start carrying the author's comments.
//
// So the comment inventory rides on `Program` — the top-level wrapper — and
// nowhere else. `program_node_to_source` takes a `ProgramNode`, not a
// `Program`, so it CANNOT reach this table: the canonical form is trivia-free
// by construction rather than by convention, and no existing consumer changes
// behaviour. Only a caller holding the whole `Program` (i.e. `fmt_source`) can
// interleave comments back into the text.
pub struct ProgramComment {
pub:
	// text is the comment's verbatim source span, including its `#` or
	// `[;` introducer and, for a block comment, its closing `]`. A line
	// comment excludes the terminating newline.
	text string
	// pos is where the comment's introducer begins.
	pos Position
	// end_offset is one past the comment's last byte.
	end_offset int
	// own_line records that only whitespace preceded the comment on its
	// line, i.e. it is a standalone comment rather than one trailing live
	// code. The layout needs the distinction: a standalone comment occupies
	// its own line, a trailing one must stay glued to the line it annotates.
	own_line bool
	// depth is the open-bracket nesting the comment sat inside: 0 means it
	// stood BETWEEN top-level forms, >0 means it was interior to one.
	//
	// This is the discriminator the formatter needs, because the two cases
	// need different machinery. A depth-0 comment can be put back by
	// interleaving it between the canonical texts of the top-level forms —
	// no layout required. An interior comment has no line to sit on until
	// the emitter can break a form across lines, since the canonical form is
	// a single line. Measured over this checkout: 111 files carry only
	// depth-0 comments, 103 carry at least one interior comment, and 86% of
	// all 8,226 comments are depth 0.
	depth int
}

// ProgramToken is the lexer's output unit. `text` carries the source slice
// verbatim (for literals, identifiers, durations); structural tokens set
// `text` to the canonical sigil string.
pub struct ProgramToken {
pub:
	kind ProgramTokenKind
	text string
	pos  Position
}

// LexError is the structured error a lexer produces. `code` is always
// `cx-err:CXER0100` (PARSE_ERROR) per cx-core-code:spec/03-approved/core/code.md §3.1; `message` carries
// the human-readable explanation and `pos` locates the offending byte.
pub struct LexError {
	Error
pub:
	code    string   = 'cx-err:CXER0100'
	message string
	pos     Position
}

pub fn (e LexError) msg() string {
	return '${e.code}: ${e.message} at line ${e.pos.line}:${e.pos.col}'
}

// directive_names is the closed set of directive names per
// cx-core-code:spec/03-approved/core/code.md §3.5 and §4.1 registry. Order is documentation-only;
// membership is what the lexer checks.
//
// This list MUST agree with spec/03-approved/formal/grammar.ebnf [127e] ProgramDirName and
// code.md row count. Gate 3 verifies the equality.
//
// Changes: 'find' removed (retired); 'modify' added;
// 'par-map' / 'par-reduce' renamed to 'map' / 'reduce';
// Iterator combinator stdlib added (W3c): filter,
// take, drop, zip, enumerate, chunks, concat, cycle, scan,
// flatten, partition, group-by; force-materialisation directives per
// to-sequence, to-array, to-map. 'chain' RETIRED (stream 13, L55):
// it was the registry's ONLY alias (of 'concat') — one name per
// directive; a '[?chain …]' head is an unknown directive → CXER0100.
pub const directive_names = [
	'match', 'for', 'for-array', 'for-map',
	// 'try' RETIRED (SAP C3c, code.md §8.8 tombstone): handling unifies on
	// match + else/fallback + with-error-hook + '!'; a '[?try …]' head is an
	// unknown directive → CXER0100.
	'let', 'fn', 'def', 'if', 'else', 'pipe', 'modify',
	'map', 'reduce',
	// Core block-scoping directives with a guaranteed exit edge:
	// [?with-open] (scoped-resource RAII) + [?with-scope]
	// (dynamic-scoped context). See cx-core-code:spec/03-approved/core/code.md §8.10.7 / §8.10.8.
	'with-open', 'with-scope',
	// Module system directives (cx-core-code:spec/03-approved/core/code.md §12): [?lib]
	// import + [?const] module-level constant. Parsed at program level by
	// capturing raw source and delegating to parse_lib / parse_const.
	'lib', 'const',
	// Iterator combinator stdlib (W3c)
	'filter', 'take', 'drop', 'zip', 'enumerate', 'chunks',
	// the predicate prefix combinators (cx-private#1818 §40, RULED: GAPS-1):
	// [?take-while SRC [using PRED]] / [?drop-while SRC [using PRED]].
	'take-while', 'drop-while',
	'concat', 'cycle', 'scan', 'flatten',
	'partition', 'group-by',
	// explicit force-materialisation
	'to-sequence', 'to-array', 'to-map',
	// view opt-in (zero-copy slice intent)
	'view', 'views',
	'retry', 'timeout', 'circuit-breaker', 'fallback', 'rate-limit',
	'bulkhead',
	'http-service', 'service-handle', 'http-client',
	'worker', 'worker-handle',
	'channel', 'send', 'receive', 'try-send', 'try-receive', 'close',
	'select',
	// the U1/U2 delivery-contract verbs (code.md §10.4.1/§10.4.6a;
	// RULED: U1.11a / U2.1a — #762).
	'subscribe', 'monitor',
	'stop', 'wait-for',
	'async', 'await', 'await-all', 'await-any', 'await-race',
	'cancel', 'check-cancel', 'sleep',
	// Error-hook / capability / secret directives (cx-core-code:spec/03-approved/core/code.md §9.6,
	// security.md §3, cxdm.md §12). Mirrors grammar.ebnf [127e].
	'with-error-hook', 'with-caps', 'secret', 'reveal',
	// Compile-time string interpolation (cx-core-code:spec/03-approved/core/code.md §8.12;
	// grammar.ebnf [127r] StrDirective).
	'str',
	// Homoiconic dynamic construction (cx-core-code:spec/03-approved/core/code.md §6.4.2-§6.4.4;
	// grammar.ebnf [127s]-[127z]): computed names + quasiquote + tree-eval.
	'element', 'attr', 'entry', 'name',
	'quote', 'unquote', 'splice', 'eval',
	// Inert value annotations (cx-core-code:spec/03-approved/core/code.md §4.1 / §4.2 — D5):
	// `[?meta {…} FORM]` attaches a side-band metadata map to FORM's value;
	// read back via the `meta-of` builtin.
	'meta',
	// Control/effect forms (cx-core-code:spec/03-approved/core/code.md §8.14/§8.15, owner ruling
	// 2026-07-21, #550): `[?do E …]` effect sequencing (first [err]
	// propagates) + `[?loop [= $x INIT]… BODY]` with the [break]/[continue]
	// clause-heads (anonymous trampolined tail recursion; all-explicit
	// exits).
	'do', 'loop',
]

// is_directive_name reports whether `name` is a registered directive
// per the locked §4.1 registry.
pub fn is_directive_name(name string) bool {
	for d in directive_names {
		if d == name {
			return true
		}
	}
	return false
}
