module cx


// ── program lexer ────────────────────────────────────────────────────────────────
//
// Tokenises CX source per cx-core-code:spec/03-approved/core/code.md §3 (lexical structure). The
// lexer is total: every well-formed UTF-8 input produces either a
// `[]ProgramToken` ending in `eof`, or a `LexError` with `code =
// "cx-err:CXER0100"` (PARSE_ERROR) and a `Position`.
//
// The lexer DOES NOT:
//   - parse expressions, patterns, or directives — the parser does
//     (forthcoming module vcx/code/parser.v).
//   - validate that a directive name in `[?<name>` is a registered
//     directive — the lexer emits `directive_name` tokens for any
//     identifier following `[?`; the parser checks membership against
//     `directive_names` and raises CXER0100 on miss.
//   - disambiguate `?` and `!` between postfix-on-call and standalone
//     uses — both fall to the parser per cx-core-code:spec/03-approved/core/code.md §6.3.
//
// Comments (`# ... EOL` line, `[# ... #]` block) are skipped silently.
// Whitespace is skipped except inside string literals.

import strings

// Lexer holds the source and cursor. Single-pass, no lookahead beyond
// one byte (handled by direct peek).
struct Lexer {
mut:
	src    []u8
	pos    int      // current byte offset (0-based)
	// template_next — the next string literal is a `[?str` template (#1261):
	// read_string scans its `{…}` holes as balanced, quote-aware spans.
	template_next bool
	line   int = 1  // current line (1-based)
	col    int = 1  // current column (1-based)
	// comments — every comment span skip_ws_and_comments consumed, in source
	// order (#1320). Collected unconditionally; the cost is one append per
	// comment and `tokenize` throws the list away, so every existing caller
	// is unaffected. `tokenize_with_comments` is what hands it to the parser.
	comments []ProgramComment
	// prose_body_ok — RULED: 1559-d. A digit-led run that is not a number or a
	// temporal literal (`4xx`, `3rd`, `1__0`, `100xs`) is PROSE only inside a
	// plain element body, where §9 [L25b] reads a bare run as prose; in an
	// EXPRESSION slot — a binding value, a call argument, an attribute value,
	// a collection item, or top level — the program reader REFUSES it as it
	// always did. The tokenize loop knows the bracket context and the previous
	// token and sets this before each `next_token`; `read_number` reads it.
	prose_body_ok bool
	// prose_join_ok — the STRICTER half, for RULED: 1563-a. §9 [L25b] is the
	// 2+-token rule WITH a bareword present, so a glued `::` is prose only in
	// a body that already has one: `[title a map holding 5::float …]`. A
	// single-item body is [L25a] and `[e 1::int]` is the ASCRIPTION #935's
	// guard pins — prose_body_ok alone would have taken it.
	prose_join_ok bool
	// depth mirrors the tokenize loop's bracket-context stack depth, so a
	// comment can record whether it stood between top-level forms (0) or
	// inside one (>0). Kept on the lexer because skip_ws_and_comments — where
	// comments are consumed — is a method and the stack is the loop's local.
	depth int
}

// record_comment appends one skipped comment span. `start` is the introducer's
// position; the cursor must already be one past the comment's last byte.
fn (mut l Lexer) record_comment(start Position) {
	// own_line: only whitespace between the previous newline and the
	// introducer. Computed here, where the cursor and source are both in
	// hand, rather than re-derived later from a position alone.
	mut own_line := true
	mut i := start.offset - 1
	for i >= 0 {
		c := l.src[i]
		if c == `\n` {
			break
		}
		if !is_ws(c) {
			own_line = false
			break
		}
		i--
	}
	l.comments << ProgramComment{
		text:       l.src[start.offset..l.pos].bytestr()
		pos:        start
		end_offset: l.pos
		own_line:   own_line
		depth:      l.depth
	}
}

// tokenize is the entry point. Returns the full token stream
// (terminated by an `eof` token) or a `LexError` describing the first
// lexical failure.
// tokenize is the entry point every existing caller uses. It discards the
// comment inventory; `tokenize_with_comments` is the variant that keeps it.
pub fn tokenize(source string) ![]ProgramToken {
	toks, _ := tokenize_with_comments(source)!
	return toks
}

// program_token_cap_estimate answers a starting capacity for the token array
// of `source`: one token per bracket, `=` or `,` byte, plus one per run of
// other non-white-space bytes. A quoted string with spaces counts once per
// word, so the scan over-counts prose (296,004 tokens counted 360,000 on the
// 8,000-record document) and under-counts punctuation inside a run (`a.b`,
// `x@y.z`), which the array then outgrows once; it never charges more than a
// token per source byte. A source under 4 KB is scanned as well
// (cx-private#2052): it started at 64 tokens — 3,080 bytes — whatever it held,
// and a module's [?const]s are each parsed from their own few bytes when the
// module loads (a built program made a dozen such arrays at its start for a
// few dozen tokens); its estimate is the count, an eighth more and the end.
fn program_token_cap_estimate(source string) int {
	mut n := 0
	mut in_run := false
	for i in 0 .. source.len {
		match source[i] {
			` `, `\t`, `\n`, `\r` {
				in_run = false
			}
			`[`, `]`, `(`, `)`, `{`, `}`, `=`, `,` {
				n++
				in_run = false
			}
			else {
				if !in_run {
					n++
					in_run = true
				}
			}
		}
	}
	if source.len < 4096 {
		return n + n / 8 + 2
	}
	est := n + 64
	return if est > source.len { source.len } else { est }
}

// tokenize_with_comments returns the token stream AND every comment span the
// lexer skipped, in source order (#1320). `parse_program` uses this so
// `cx fmt` can put comments back; see ProgramComment for why the inventory
// rides on `Program` rather than on the AST nodes.
pub fn tokenize_with_comments(source string) !([]ProgramToken, []ProgramComment) {
	return tokenize_opts(source, false)
}

// tokenize_opts is tokenize_with_comments; with `collapse_defs` (the program a
// run evaluates, parse_program_run) a top-level `[?def …]` keeps only its
// `[?def` and closing `]` tokens (cx-core-code#142 lever 7). Its body is
// lexed in full where it stands — every lexical refusal stays where it was —
// but its tokens are dropped once the def closes: the program reader takes a
// def's text from its source span, by the bracket depth of exactly these
// kinds (parse_module_directive), and the evaluator parses that text again.
// A 50,000-def file held ~55 tokens (~7 KB) per def through its load.
// Collapsed only when the closing `]` ends the def by the reader's count
// (`[`, `[?name`, `]`) AND by the lexer's (every bracket kind), with no
// `[?` opener of another kind inside, so the reader cuts the same text and
// unmatched_closer_error sees the same depths.
fn tokenize_opts(source string, collapse_defs bool) !([]ProgramToken, []ProgramComment) {
	mut lex := Lexer{
		src: source.bytes()
	}
	// Skip BOM at start (EF BB BF) silently per spec §3.1.
	if lex.src.len >= 3 && lex.src[0] == 0xEF && lex.src[1] == 0xBB
	   && lex.src[2] == 0xBF {
		lex.pos = 3
	}
	// cx-core-data#71 — the token array is sized from the source up front. It
	// grew from 64 by doubling, so a 1.38 MB document's 296,004 tokens (48 B
	// each, 14 MB) left another ~14 MB of outgrown arrays behind per parse and
	// copied every token about once more; `cx fmt` parses a program up to four
	// times. The estimate is a cheap byte scan, an over-count by design.
	// a collapsed run keeps a few tokens per def, not the estimate's every one
	mut toks := []ProgramToken{cap: if collapse_defs { 64 + source.len / 32 } else { program_token_cap_estimate(source) }}
	mut def_at := -1 // index of the open top-level `[?def` token (collapse_defs)
	mut def_depth := 0 // its depth by the program reader's count
	// #923 (RULED: BC-1) attr-value micro-mode state: the innermost bracket
	// KIND (`[` vs `(` vs `{`) decides whether an `ident=` pair is attribute
	// surface. Only `[…]` contexts carry attributes (elements, [?directives],
	// patterns); inside `(…)` the same bytes are a named call argument whose
	// value is an expression, so the run rule must not fire there.
	mut ctx := []u8{cap: 16}
	// RULED: 1559-d bookkeeping, parallel to `ctx`: whether each open bracket
	// is a PLAIN ELEMENT (opened by `[` whose first inner token is an ident —
	// not `[?directive`, not a `[$call`, not a `[= …]` binding clause or an
	// operator head), and how many tokens have been emitted inside it.
	mut ctx_plain := []bool{cap: 16}
	mut ctx_n := []int{cap: 16}
	for {
		lex.skip_ws_and_comments()!
		if lex.pos >= lex.src.len {
			toks << ProgramToken{
				kind: .eof
				text: ''
				pos:  lex.snapshot_position()
			}
			return toks, lex.comments
		}
		// #1261 (RULED: 1261-a): the string literal that follows `[?str` is a
		// TEMPLATE — its `{…}` holes are scanned to the matching brace, quoted
		// strings inside a hole skipped, so a hole may carry the template's own
		// quote (`[?str "x {[?str "y {$n}"]}"]`). read_string reads this flag.
		lex.template_next = toks.len > 0 && toks.last().kind == .directive_name && toks.last().text == 'str'
		// RULED: 1559-d — prose only where [L25b] reads a bare run as prose. An
		// [L25c] element comma slot is element BODY, not 1559-d's "collection
		// item": the word after a `,` starts the next slot of the same body and
		// reads as the first slot's word does (`[r 2, 1e]` is [2, '1e'] as `[r 1e, 2]`
		// is ['1e', 2] — cx-core-data#29; RULED: STREAM-1). A `(…)` or `{…}` item
		// keeps 1559-d's refusal.
		lex.prose_body_ok = ctx.len > 0 && ctx.last() == `[` && ctx_plain.last()
			&& ctx_n.last() > 0
			&& (toks.len == 0 || toks.last().kind !in [ProgramTokenKind.eq,
			.dollar, .at, .colon, .double_colon, .slash, .double_slash, .dot])
		lex.prose_join_ok = lex.prose_body_ok && ctx_n.last() >= 2
			&& toks.len > 0 && toks.last().kind == .ident
		mut t := lex.next_token()!
		match t.kind {
			// `[?name` and `[` both open a `]`-closed context; data_span /
			// comment spans are self-contained (balanced) and never touch ctx.
			.lbrack { ctx << `[`
				ctx_plain << true
				ctx_n << 0 }
			.ldirective, .directive_name { ctx << `[`
				ctx_plain << false
				ctx_n << 0 }
			.lparen { ctx << `(`
				ctx_plain << false
				ctx_n << 0 }
			.lbrace { ctx << `{`
				ctx_plain << false
				ctx_n << 0 }
			.rbrack, .rparen, .rbrace {
				if ctx.len > 0 {
					ctx.delete_last()
					ctx_plain.delete_last()
					ctx_n.delete_last()
				}
			}
			else {}
		}
		// A `[`-opened bracket is a plain ELEMENT only if its FIRST inner token
		// is an ident head: `[$f …]` is a call, `[= $x V]` a binding clause,
		// `[+ a b]` an operator form — none of them a prose body.
		opened := t.kind in [ProgramTokenKind.lbrack, .ldirective, .directive_name,
			.lparen, .lbrace]
		if !opened && ctx_n.len > 0 && ctx_n.last() == 0 && ctx_plain.last() {
			if t.kind != .ident {
				ctx_plain[ctx_plain.len - 1] = false
			}
		}
		// #1320 — keep the comment collector's view of nesting in step with
		// the bracket-context stack, so the NEXT skip_ws_and_comments can
		// tell a between-forms comment from an interior one.
		lex.depth = ctx.len
		// #935 (the #923/BC-1 class, one slot over): a scalar-shaped token
		// with GLUED RESIDUE — a number whose lexed extent ends byte-adjacent
		// to `.` or `-` (`0.0` + `.0.0`, `1.2` + `.3`, `1` + `-2`), or an
		// ident abutting `.` (`v1` + `.2.3`) — is not a token boundary any
		// valid program construct produces; it is the start of one
		// ws-delimited BARE RUN that the data reading carries whole. Re-scan
		// the run as ONE bare_value token. Clean tokens (`[par 2]`,
		// `{1: x}`, `$xs[1:2]`, `1::int`, `$m.k`) never trigger: the residue
		// byte must be glued, `.`/`-` only, and only after the scalar-shaped
		// kinds below — never after `$`-rooted bindings, closers, or inside
		// `(`/`{` contexts.
		if ctx.len > 0 && ctx.last() == `[` && lex.pos < lex.src.len {
			nb := lex.src[lex.pos]
			// A token preceded by a binding/path sigil is a binding name or
			// a step name (`$m.k`, `$doc/a.b`, `@x.y`, `:atom.name`,
			// `ns:local.z`) — its glued `.` is the NEXT STEP, never residue.
			prev_is_sigil := toks.len > 0 && toks.last().kind in [ProgramTokenKind.dollar,
				.dot, .slash, .double_slash, .at, .at_bang, .colon, .double_colon]
			// RULED: 1384-a — the glued `:` extension, and the ONE position
			// it must not reach. A NAME is what stands immediately after `[`
			// or after a directive name: `[ux:card …]`, `[?element ns:x …]`.
			// A QName there is real surface and its `:` is part of the name,
			// so the run rule stays out of head position entirely. Anywhere
			// else inside a `[…]` a glued `ident:ident` is a split neither
			// reader shares — the data reading carries `ab:c` as one text
			// run, the program tokenizer made it `ab` + the atom `:c`, and
			// `cx fmt` then re-emitted the pair with a SPACE between them,
			// changing the document's text value at exit 0 (#1384 defect 1).
			prev_is_head_opener := toks.len > 0 && toks.last().kind in [ProgramTokenKind.lbrack,
				.ldirective, .directive_name]
			// RULED: CXF-5 (#1521): a glued `'`/`"` is the same class of
			// residue — a bare-prose apostrophe, which the data reading carries
			// inside the run and this reader split into a string literal. It
			// stays out of HEAD position for the reason the `:` extension does:
			// what stands immediately after `[` is a NAME, and the data reading
			// refuses `[it's x]` there too, so folding it here would open a new
			// fork instead of closing one.
			glued_quote := (nb == `'` || nb == `"`) && !prev_is_head_opener
			// RULED: 1548-c (3) / #1550 + #1559 — PROSE IS UNICODE IN BOTH
			// RINGS, and [L70a] is the alphabet: `BareChar ::= Char - (S | '['
			// | ']' | '=' | "'" | '"')`. A character that production ADMITS and
			// this tokenizer refused ended the run, so the data reading carried
			// `an — dash`, `§4.1`, a backtick or a `;` inside one prose run and
			// `cx FILE` answered CXER0100 on the same bytes — `cx fmt
			// conformance/code.cxd` could not read its own corpus. A glued one
			// is residue exactly as a glued `'` is (#1521's reasoning, the same
			// convergence): admitting it agrees with the data reading instead
			// of minting a third one.
			glued_prose := (nb >= 0x80 || nb == u8(0x60) || nb == u8(0x3b) || nb == `#`)
				&& !prev_is_head_opener
			trigger := !prev_is_sigil && match t.kind {
				.number_lit, .date_lit, .datetime_lit, .time_lit, .duration_lit, .period_lit,
				.bool_lit {
					// RULED: 1563-a — a glued `:` after a SCALAR starts the run
					// only inside a [L25b]-prose body (`5::float` in a title is
					// prose); wherever an expression is expected the ascription
					// lane keeps it, which is 1384-a's sentence narrowed rather
					// than dropped.
					nb == `.` || nb == `-` || glued_quote || glued_prose
						|| (nb == `:` && lex.prose_join_ok)
				}
				.ident {
					// `-` is an ident character (already absorbed); a glued
					// `.` extends an ident into a run, and so does a glued
					// `:` outside head position.
					nb == `.` || (nb == `:` && !prev_is_head_opener) || glued_quote
						|| glued_prose
				}
				.bare_value {
					// RULED: 1521-a (#1579's reproduction): a bare-prose run
					// (a backtick span, an em dash) is a bareword like any
					// other, so a quote glued to its end is INSIDE it — the
					// `'s` of `` `filter`'s `` — never a string opener.
					glued_quote
				}
				else {
					false
				}
			}
			if trigger {
				rt := lex.scan_glued_residue_run(t, !prev_is_head_opener)!
				if rt.kind == .bare_value {
					// RULED: CXF-5 (#1521): a run whose only residue was a
					// bare-prose apostrophe is a BAREWORD, and it is emitted as
					// one — `.ident`, the kind the same word without the
					// apostrophe already gets. The KIND is what decides the §9
					// [L25b] body classification downstream: a `.bare_value`
					// becomes a string SCALAR, and a body holding a string
					// scalar is a self-delimiting LIST that is never
					// prose-joined — so `[prose it's broken when binding's API
					// uses Bob's name.]` came out as eight discrete items where
					// the data reading answers ONE text run (core.cxd
					// 035-apostrophe-in-bare-prose, measured 2026-09-17).
					// `.`- and `:`-bearing runs (`0.0.0.0`, a dotted release run, `ab:c`)
					// keep `.bare_value`: those are not barewords and #935 /
					// #1384 ruled their reading.
					if glued_quote && !rt.text.contains('.') && !rt.text.contains(':') {
						t = ProgramToken{
							kind: .ident
							text: rt.text
							pos:  rt.pos
						}
					} else {
						t = rt
					}
				}
			}
		}
		// cx-core-data#50: a quoted ATTRIBUTE value (`name='…'`, glued) whose
		// closing quote has a name byte glued to it held an unescaped quote
		// of its own kind — refused by name, as the data reader refuses it
		// (refuse_glued_attr_close); the value used to end there silently.
		if t.kind == .string_lit && toks.len >= 2 && toks.last().kind == .eq
			&& toks[toks.len - 2].kind == .ident
			&& toks.last().pos.offset == toks[toks.len - 2].pos.offset + toks[toks.len - 2].text.len
			&& t.pos.offset == toks.last().pos.offset + 1 && lex.pos < lex.src.len
			&& t.pos.offset < lex.src.len && lex.src[t.pos.offset] in [u8(`'`), `"`]
			&& lex.src[lex.pos - 1] == lex.src[t.pos.offset] {
			nc := lex.src[lex.pos]
			if (nc >= `a` && nc <= `z`) || (nc >= `A` && nc <= `Z`) || (nc >= `0` && nc <= `9`)
				|| nc == `_` {
				q := lex.src[t.pos.offset].ascii_str()
				return LexError{
					message: 'a quoted attribute value closes at `${q}` with `${nc.ascii_str()}` glued to the quote — a quote of the same kind inside the value is written \\${q}, or the value is quoted with the other quote (cx-err:CXER0100)'
					pos:     t.pos
				}
			}
		}
		toks << t
		if collapse_defs {
			if def_at < 0 {
				if t.kind == .directive_name && t.text == 'def' && ctx.len == 1 {
					def_at = toks.len - 1
					def_depth = 1
				}
			} else {
				match t.kind {
					.lbrack, .directive_name {
						def_depth++
					}
					.ldirective {
						def_at = -1 // another opener kind: keep this def's tokens
					}
					.rbrack {
						def_depth--
						if def_depth == 0 {
							if ctx.len == 0 && toks.len - def_at > 2 {
								toks.trim(def_at + 1)
								toks << t
							}
							def_at = -1
						}
					}
					else {}
				}
			}
		}
		// The OPENER is not a token OF the frame it just pushed — counting it
		// there made `ctx_n.last()` 1 before the first inner token, so the
		// first-token test below never ran and every `[`-opened frame stayed
		// "plain": `[= $x 1__0]` was read as a plain element body and admitted
		// the run in a BINDING VALUE, which is the slot 1559-d refuses.
		if ctx_n.len > 0 && !opened {
			ctx_n[ctx_n.len - 1] = ctx_n.last() + 1
		}
		// #923 (RULED: BC-1): after a glued `ident=` inside a `[…]` context,
		// an immediately-following bare value is ONE [L70]-style run read
		// with the data reading's attr-token rule — never a greedy number /
		// temporal / atom tokenization of the same bytes. See
		// scan_bare_attr_value for the carve-outs that keep the program
		// reading's deliberate expression lanes.
		if t.kind == .eq && toks.len >= 2 && ctx.len > 0 && ctx.last() == `[` {
			prev := toks[toks.len - 2]
			if prev.kind == .ident && t.pos.offset == prev.pos.offset + prev.text.len
				&& lex.pos < lex.src.len && !is_ws(lex.src[lex.pos]) {
				bt := lex.scan_bare_attr_value()!
				if bt.kind == .bare_value {
					toks << bt
				}
			}
		}
	}
	return toks, lex.comments
}

// scan_glued_residue_run implements the #935 body-run rule: the cursor sits
// on the residue byte right after a scalar-shaped token `t`; the run is the
// bytes from t's START to the next body separator (whitespace, `]`, or `,`
// — the comma splits BODY items, unlike the attr rule). Returns an
// `.eof`-kind sentinel — consuming nothing — when the run abuts a
// structural byte (`'` `"` `(` `[` `{` `)` `}`) or carries `::`/`/`/
// `=`/`@`/`$`: those shapes keep today's tokenization whole (ascriptions,
// paths, attrs, bindings — never invent a split neither reader has).
//
// RULED: 1384-a — `allow_colon` opens the one shape that used to be on that
// refusal list for a reason that no longer covers all of it. A SINGLE `:`
// inside the run is now part of the run (`ab:c` is one text run in the data
// reading and was two tokens in the program reading); `::` still refuses,
// because an ascription is a program construct and its `::` is not residue;
// `/` still refuses, because `ns:x/y` is CXPath surface; `=` still refuses,
// because `ns:attr=1` is a namespaced ATTRIBUTE. The caller closes the last
// hole by never passing `true` in head position, where a QName really is the
// element's name.
fn (mut l Lexer) scan_glued_residue_run(t ProgramToken, allow_colon bool) !ProgramToken {
	none_tok := ProgramToken{ kind: .eof, text: '', pos: t.pos }
	mut end := l.pos
	for end < l.src.len {
		c := l.src[end]
		if is_ws(c) || c == `]` || c == `,` {
			break
		}
		// RULED: CXF-5 (#1521) — a `'`/`"` GLUED to the run is bare-prose text
		// (`it's`, `Bob's`, `a pattern's captures`), not a string opener: a
		// quote opens a quoted region only at a TOKEN START, which is the rule
		// the data reading already implements in every one of its body lanes
		// (`read_self_delim_span` reads the token whole; `span_token_start_at`
		// and `flat_comma_array_body_at` ask the question by name). It used to
		// refuse here — "never invent a THIRD split neither reader has" — and
		// that was right while the two readers really did fork; they do not:
		// the data reading carries `it's here` as ONE text run and this reader
		// answered `'it' 's here'` for the same bytes at exit 0 (measured
		// 2026-09-17, #1521). Admitting the byte CONVERGES on the data reading
		// rather than minting a third one. `(`/`[`/`{`/`)`/`}`/`/`/`=`/`@`/`$`
		// stay refusals: those are the program reading's own lanes.
		// cx-core-data#49 (cx-private#1748): a `/` inside a run already
		// started (`h:c/p`, `handle:crm/pipeline/north-client`) is a prose
		// character in a plain element body, as the data reading carries it —
		// refused, the run fell apart into `h` `:c` `/p` and `cx fmt` wrote
		// `h :c /p`. Where an expression is expected it stays a refusal: a
		// path step is the program reading's own lane there.
		if c == `/` && l.prose_body_ok {
			end++
			continue
		}
		if c == `(` || c == `[` || c == `{` || c == `)`
			|| c == `}` || c == `/` || c == `=` || c == `@` || c == `$` {
			return none_tok
		}
		if c == `:` {
			if !allow_colon {
				return none_tok
			}
			if end + 1 < l.src.len && l.src[end + 1] == `:` {
				// RULED: 1563-a (#1563) — 1384-a's sentence, narrowed to
				// EXPRESSION POSITION.
				//
				//   before: "`::` still refuses, because an ascription is a
				//            program construct and its `::` is not residue"
				//   after:  "`::` still refuses WHERE AN EXPRESSION IS EXPECTED
				//            — a collection slot, an argument, an attribute
				//            value, a binding value, the head — because an
				//            ascription is a program construct there; inside a
				//            comma-less body §9 [L25b] has classified as bare
				//            PROSE it is a prose character like every other."
				//
				// The measured cost of the old sentence: `[title a map holding
				// 5::float followed by …]` had its TEXT silently changed to
				// `5.0e0` by the program reader at exit 0, because the
				// ascription lane evaluated part of a title. Four such titles
				// in the corpus; `reader-parity` excluded them by name.
				if !l.prose_join_ok {
					return none_tok
				}
			}
		}
		end++
	}
	run := t.text + l.src[l.pos..end].bytestr()
	for l.pos < end {
		l.advance()
	}
	return ProgramToken{
		kind: .bare_value
		text: run
		pos:  t.pos
	}
}

// scan_bare_attr_value implements the #923 (RULED: BC-1) attr-value run.
// The cursor sits on the first byte after a glued `name=`. Returns an
// `.eof`-kind sentinel — consuming nothing — when the value belongs to one
// of the program reading's deliberate expression lanes; otherwise consumes
// the whole run (the DATA rule: up to whitespace or `]`,
// read_token_for_attr_into's terminator set) and returns it as one
// `bare_value` token.
//
// Lanes that stay expressions (return none):
//   • leading `'` / `"`  — quoted strings
//   • leading `$`        — bindings
//   • leading `(` `[` `{` — calls-in-parens, bracketed exprs / [#…#], maps
//   • leading `:`        — atom values (`a=:ok`; the data reading carries
//     the string ':ok' — a recorded divergence, the program atom lane wins)
//   • a run containing `::` — postfix ascription (`a=1::int` types the
//     value in the program reading; the data reading carries the string)
//   • a run abutting `'` `"` `(` `[` `{` mid-run — `a=f(x)` stays a call,
//     `a=b'c'`-shaped runs keep today's reading (never invent a THIRD
//     split neither reader has)
//
// A `/`-bearing run is NOT an expression lane (RULED: ATTRU-1, #1578). An
// attribute value that carries no sigil reads as the data ring reads it, a
// string typed on read: `href=https://github.com/ardec`, the tag URI
// `xmlns=tag:cxhome.org,2026:ns/doc` and `a=1.2.3/x` are the strings the data
// reading carries, and so is `href=//x/y`, which used to be a document-rooted
// query. A query in an attribute is written with `$` (`href=$doc//x`), whose
// leading `$` keeps it in the expression lane above. The lane this replaces
// sent a run whose prefix read as a path head to CXPath and refused every
// other `/`-bearing run with a quote-the-value hint; both are retired. A
// directive modifier or a named call argument still re-reads its run as the
// expression it spells (`bare_run_expr_value`), so `[?… select=//a/b]` keeps
// its path there — only the element-construction attribute takes the string.
fn (mut l Lexer) scan_bare_attr_value() !ProgramToken {
	start := l.snapshot_position()
	none_tok := ProgramToken{ kind: .eof, text: '', pos: start }
	b0 := l.src[l.pos]
	if b0 == `'` || b0 == `"` || b0 == `$` || b0 == `(` || b0 == `[` || b0 == `{`
		|| b0 == `:` {
		return none_tok
	}
	mut end := l.pos
	mut has_dcolon := false
	for end < l.src.len {
		c := l.src[end]
		if is_ws(c) || c == `]` {
			break
		}
		if c == `'` || c == `"` || c == `(` || c == `[` || c == `{` {
			// mid-run structural byte: keep today's tokenization whole.
			return none_tok
		}
		if c == `:` && end + 1 < l.src.len && l.src[end + 1] == `:` {
			has_dcolon = true
		}
		end++
	}
	if has_dcolon {
		return none_tok
	}
	if end == l.pos {
		// Empty run — the `=` abuts a terminator (`]`), e.g. the trailing
		// `=` of a base64 BODY token (`[data::bytes SGVsbG8=]`). Not an
		// attribute value; keep today's tokenization whole (the data
		// reading carries the whole token as a body scalar).
		return none_tok
	}
	run := l.src[l.pos..end].bytestr()
	// a duration attribute value past time.md §2's i64-nanosecond range is
	// refused where it is read, as the data reader refuses `d=…` (core.cxd 080;
	// cx-core-data#37: the attribute lane read it and wrote `d::duration=…`)
	if !duration_literal_in_range(run) {
		return LexError{
			message: duration_range_refusal(run)
			pos:     start
		}
	}
	for l.pos < end {
		l.advance()
	}
	return ProgramToken{
		kind: .bare_value
		text: run
		pos:  start
	}
}

// snapshot_position captures the cursor's current line/col/offset.
fn (l Lexer) snapshot_position() Position {
	return Position{
		offset: l.pos
		line:   l.line
		col:    l.col
	}
}

// advance bumps the cursor by one byte and tracks line/col.
fn (mut l Lexer) advance() {
	if l.pos >= l.src.len {
		return
	}
	c := l.src[l.pos]
	l.pos++
	if c == `\n` {
		l.line++
		l.col = 1
	} else {
		l.col++
	}
}

// peek returns the byte at `offset` ahead, or 0 if past EOF.
fn (l Lexer) peek(offset int) u8 {
	idx := l.pos + offset
	if idx >= l.src.len {
		return 0
	}
	return l.src[idx]
}

// skip_ws_and_comments consumes runs of whitespace, line comments
// (`# ... EOL`), and block comments (`[# ... #]`). Nested block
// comments are NOT supported (per spec/03-approved/core/canonical.md §3); a `[#` inside
// a block-comment body is part of the comment body and does not start
// a new nesting level.
fn (mut l Lexer) skip_ws_and_comments() ! {
	for l.pos < l.src.len {
		c := l.src[l.pos]
		if is_ws(c) {
			// shared cxparse whitespace predicate (cx/lexical.v) — byte-identical
			// to the former `` ` ``/`\t`/`\r`/`\n` match arm.
			l.advance()
			continue
		}
		match c {
			`#` {
				// #1576 (RULED: CXF-5): a `#` glued to a word or to a
				// parenthetical that is no literal is a PROSE character, the
				// way the data reader carries it — not a comment that
				// swallows the rest of the line and the element's `]`.
				if !hash_opens_line_comment(l.src, l.pos) {
					return
				}
				// Line comment to end of line.
				cstart := l.snapshot_position()
				for l.pos < l.src.len && l.src[l.pos] != `\n` {
					l.advance()
				}
				l.record_comment(cstart)
			}
			`[` {
				next := l.peek(1)
				// `[; … ]` block comment — the single CX block-comment form.
				// `;` is unambiguous: `[- $a $b]` is the subtraction operator
				// (never a comment), so no dash-counting is needed. The body
				// runs to the MATCHING `]`, balancing nested `[`…`]` — so a
				// comment body may contain brackets (`[; A [bus] owns … ]`).
				// This mirrors the data reader's read_until_close (parser.v),
				// keeping `[; … ]` identical under both readings (data ⊂ program);
				// the prior first-`]` scan closed early on any bracketed prose.
				//
				// `[#…#]` is NOT eaten here. Per code.md §1.3 + lexicon
				// [L2]/[L3] it is RAW TEXT (not a comment); next_token captures
				// it as a `data_span` token (DATA↔PROGRAM seam). A prior version
				// wrongly skipped it as a block comment and DISCARDED the raw
				// text, so `cx file.cx` (eval) lost it vs the data reading.
				if next == `;` {
					start := l.snapshot_position()
					l.advance() // consume '['
					l.advance() // consume ';'
					mut closed := false
					mut depth := 0
					for l.pos < l.src.len {
						bc := l.src[l.pos]
						if bc == `[` {
							depth++
						} else if bc == `]` {
							if depth == 0 {
								l.advance()
								closed = true
								break
							}
							depth--
						}
						l.advance()
					}
					if !closed {
						return LexError{
							message: 'unterminated block comment'
							pos:     start
						}
					}
					l.record_comment(start)
				} else {
					return
				}
			}
			else {
				return
			}
		}
	}
}

// next_token reads exactly one non-whitespace, non-comment token. The
// caller has already advanced past leading whitespace and comments.
fn (mut l Lexer) next_token() !ProgramToken {
	start := l.snapshot_position()
	c := l.src[l.pos]
	match c {
		`[` {
			n1 := l.peek(1)
			if n1 == `?` {
				l.advance()
				l.advance()
				return l.read_directive_name(start)
			}
			// DATA↔PROGRAM seam: `[#…#]` raw text and `[!…]` declarations are
			// pure-DATA constructs carried verbatim as one `data_span` token; the
			// parser delegates to cx.parse_data_node. `[--…--]` comments were
			// already consumed by skip_ws_and_comments; `[-` (single dash) is the
			// subtraction head and falls through to `lbrack` + `minus`.
			if n1 == `#` {
				return l.read_raw_span(start)
			}
			// `[|…|]` block content is the same kind of pure-DATA construct
			// (ast.md BlockContent): its text is carried verbatim with its
			// nested elements, so it crosses the seam whole and nothing inside
			// it is ever a program token (#1577, RULED: CXF-5).
			if n1 == `|` {
				return l.read_block_span(start)
			}
			// `[!NAME` is a data declaration span; `[!=` is the fused
			// not-equal operator form (`[!= a b]`, [125f] OperatorForm) —
			// disambiguate on the byte after `!` (declarations always open
			// with a name character, never `=`).
			if n1 == `!` && l.peek(2) != `=` {
				return l.read_decl_span(start)
			}
			l.advance()
			return ProgramToken{
				kind: .lbrack
				text: '['
				pos:  start
			}
		}
		`&` {
			// DATA↔PROGRAM seam: an entity / character reference `&…;` /
			// `&#…;` is a pure-DATA construct (the data reader preserves entity
			// refs and resolves char refs). Captured as a `data_span`.
			return l.read_entity_span(start)
		}
		`]` {
			l.advance()
			return ProgramToken{ kind: .rbrack, text: ']', pos: start }
		}
		`(` {
			l.advance()
			return ProgramToken{ kind: .lparen, text: '(', pos: start }
		}
		`)` {
			l.advance()
			return ProgramToken{ kind: .rparen, text: ')', pos: start }
		}
		`{` {
			l.advance()
			return ProgramToken{ kind: .lbrace, text: '{', pos: start }
		}
		`}` {
			l.advance()
			return ProgramToken{ kind: .rbrace, text: '}', pos: start }
		}
		`,` {
			l.advance()
			return ProgramToken{ kind: .comma, text: ',', pos: start }
		}
		`$` {
			l.advance()
			return ProgramToken{ kind: .dollar, text: '$', pos: start }
		}
		`@` {
			l.advance()
			if l.pos < l.src.len && l.src[l.pos] == `!` {
				l.advance()
				return ProgramToken{ kind: .at_bang, text: '@!', pos: start }
			}
			return ProgramToken{ kind: .at, text: '@', pos: start }
		}
		`:` {
			// `::` is the CXPath axis separator. Emit
			// it as a single double_colon token so the parser doesn't
			// have to disambiguate at every `:` site (labeled slots,
			// atom literals, map keys). Atom literals (`:NAME`) are
			// `:` then `ident` — they never source two consecutive
			// colons, so this lookahead doesn't disturb them.
			if l.peek(1) == `:` {
				l.advance()
				l.advance()
				return ProgramToken{ kind: .double_colon, text: '::', pos: start }
			}
			l.advance()
			return ProgramToken{ kind: .colon, text: ':', pos: start }
		}
		`/` {
			// `//` is the CXPath descendant-or-self axis token.
			// Emit as a single double_slash token so the parser doesn't
			// have to disambiguate at every '/' site (binding paths,
			// arithmetic-element-head `[/ a b]`, future absolute paths).
			if l.peek(1) == `/` {
				l.advance()
				l.advance()
				return ProgramToken{ kind: .double_slash, text: '//', pos: start }
			}
			l.advance()
			return ProgramToken{ kind: .slash, text: '/', pos: start }
		}
		`.` {
			// `.` may be a path step (`.foo`) or the leading char of a
			// number (`.5`). Disambiguate by next byte.
			if l.pos + 1 < l.src.len && is_digit(l.src[l.pos + 1]) {
				return l.read_number(start)
			}
			l.advance()
			return ProgramToken{ kind: .dot, text: '.', pos: start }
		}
		`*` {
			l.advance()
			if l.pos < l.src.len && l.src[l.pos] == `*` {
				l.advance()
				return ProgramToken{ kind: .double_star, text: '**', pos: start }
			}
			return ProgramToken{ kind: .star, text: '*', pos: start }
		}
		`|` {
			l.advance()
			return ProgramToken{ kind: .pipe, text: '|', pos: start }
		}
		`=` {
			l.advance()
			return ProgramToken{ kind: .eq, text: '=', pos: start }
		}
		`!` {
			l.advance()
			if l.pos < l.src.len && l.src[l.pos] == `=` {
				l.advance()
				return ProgramToken{ kind: .neq, text: '!=', pos: start }
			}
			return ProgramToken{ kind: .bang, text: '!', pos: start }
		}
		`<` {
			l.advance()
			if l.pos < l.src.len && l.src[l.pos] == `=` {
				l.advance()
				return ProgramToken{ kind: .le, text: '<=', pos: start }
			}
			return ProgramToken{ kind: .lt, text: '<', pos: start }
		}
		`>` {
			l.advance()
			if l.pos < l.src.len && l.src[l.pos] == `=` {
				l.advance()
				return ProgramToken{ kind: .ge, text: '>=', pos: start }
			}
			return ProgramToken{ kind: .gt, text: '>', pos: start }
		}
		`?` {
			l.advance()
			return ProgramToken{ kind: .qmark, text: '?', pos: start }
		}
		`~` {
			l.advance()
			return ProgramToken{ kind: .tilde, text: '~', pos: start }
		}
		`'`, `"` {
			// Triple-quote mode ('''…''' or """…"""): the opener test is
			// `triple_quote_prefix_len`'s (cx/lexical.v), the single home the
			// data parser asks too. `c` is a quote byte, so a hit is prefix 0
			// — the plain (non-raw) form (#1021).
			if triple_quote_prefix_len(l.src, l.pos) == 0 {
				return l.read_triple_string(start, c, false)
			}
			return l.read_string(start, c)
		}
		`-` {
			// '-DIGIT' parses as a negative number; bare '-' is the
			// minus token (legal as the head of an element-style
			// arithmetic form like `[- $a $b]` per cx-core-code:spec/03-approved/core/code.md §8
			// worked examples).
			if l.pos + 1 < l.src.len && is_digit(l.src[l.pos + 1]) {
				return l.read_number(start)
			}
			l.advance()
			return ProgramToken{ kind: .minus, text: '-', pos: start }
		}
		`+` {
			l.advance()
			return ProgramToken{ kind: .plus, text: '+', pos: start }
		}
		`%` {
			// modulo operator head `[% a b]` (#598) — completes the
			// `+ - * /` operator-element family, aliasing $mod. Outside
			// head position the token is a loud parse error (never the
			// pre-#598 silent data-ification / byte-0x25 lex error split).
			l.advance()
			return ProgramToken{ kind: .percent, text: '%', pos: start }
		}
		else {
			if is_digit(c) {
				// lexicon §9 [L23]/[L24]: a `YYYY-MM-DD` date or
				// `YYYY-MM-DDThh:mm:ss[.fff][Z|±hh:mm]` datetime is ONE
				// token (not `2024 -1 -15`). Check the temporal pattern
				// before falling through to plain number lexing.
				if n := l.match_temporal_len() {
					return l.emit_temporal(start, n)
				}
				// lexicon §9 [L24a] (cx-private#1876): `hh:mm:ss[.fff]` is ONE
				// time token (not `07` then the non-atom `:32`).
				if n := time_len(l.src, l.pos) {
					text := l.src[l.pos..l.pos + n].bytestr()
					for _ in 0 .. n {
						l.advance()
					}
					return ProgramToken{
						kind: .time_lit
						text: text
						pos:  start
					}
				}
				return l.read_number(start)
			}
			// `r'''…'''` / `r"""…"""` — raw (no-dedent) triple-quoted string
			// (#93). The `r` prefix is recognised ONLY immediately before a
			// triple quote; a bare `r` (or `r` before a single quote / name
			// char) stays an ordinary identifier.
			// The `r`-prefixed opener is `triple_quote_prefix_len`'s test too:
			// prefix 1 IS the raw form, so the delimiter byte is `l.src[l.pos+1]`
			// (#1021). The `c == \`r\`` guard stays: it keeps every other first
			// byte off the call on this per-token hot path.
			if c == `r` && triple_quote_prefix_len(l.src, l.pos) == 1 {
				q := l.src[l.pos + 1]
				l.advance() // consume the `r`; cursor now at the opening triple
				return l.read_triple_string(start, q, true)
			}
			if is_name_start(c) {
				return l.read_identifier_or_duration(start)
			}
			if c >= 0x80 {
				// I1 L22: full-Unicode identifiers per [L10a] — same ranges
				// as the data parser, so the two engines agree on every name.
				cp, sz := utf8_cp_at(l.src, l.pos)
				if sz > 0 && is_name_start_cp(cp) {
					return l.read_identifier_or_duration(start)
				}
				if sz > 0 {
					// #1550 (RULED: 1548-c (3)) — a complete character that is
					// not a NameStart is still a [L70a] BareChar, so it OPENS a
					// bare prose run instead of ending the document. An em dash,
					// a section sign and a middle dot each used to refuse a file
					// the data reader reads whole.
					return l.read_bare_prose_run(start)
				}
			}
			if c == u8(0x60) || c == u8(0x3b) || c == `#` {
				// #1559 — the ASCII half of the same alphabet. `[;` is the
				// comment opener and is consumed before this point, so a `;`
				// here is prose. So is a `#` that reaches here: a comment-
				// eligible one was consumed by skip_ws_and_comments (#1576).
				return l.read_bare_prose_run(start)
			}
			return LexError{
				message: offending_char_message(l.src, l.pos)
				pos:     start
			}
		}
	}
}

// read_bare_prose_run reads a [L70a] BareValue run starting at the cursor —
// the DATA grammar's bare-value alphabet, which is any Char except whitespace
// and `[ ] = ' "`. It is entered only for a byte this tokenizer would otherwise
// REFUSE outright (a complete non-NameStart character, a backtick, a `;`), so
// no reading that already worked changes: what was a hard CXER0100 becomes the
// prose run the data reading has always answered (#1550, #1559; RULED: 1548-c
// (3)).
//
// The run also stops at the bytes program mode tokenizes structurally —
// `( ) { }` and `,` — because those are its own lanes and [L25b]'s STRUCTURE
// TOKENS rule makes them discrete items in a body rather than prose. The
// token is `.bare_value`, the kind #1538 made a BAREWORD in a data body, so
// the run joins the body's one prose run exactly as the data reading joins it.
//
// An INVALID encoding still refuses, with #1547's message: an undecodable byte
// is not a Char, so [L70a] does not admit it.
fn (mut l Lexer) read_bare_prose_run(start Position) !ProgramToken {
	begin := l.pos
	for l.pos < l.src.len {
		c := l.src[l.pos]
		if is_ws(c) || c == `]` || c == `,` || c == `[` || c == `(` || c == `)`
			|| c == `{` || c == `}` || c == `=` || c == `'` || c == `"` {
			break
		}
		if c >= 0x80 {
			_, sz := utf8_cp_at(l.src, l.pos)
			if sz == 0 {
				break
			}
			for _ in 0 .. sz {
				l.advance()
			}
			continue
		}
		l.advance()
	}
	if l.pos == begin {
		return LexError{
			message: offending_char_message(l.src, l.pos)
			pos:     start
		}
	}
	return ProgramToken{
		kind: .bare_value
		text: l.src[begin..l.pos].bytestr()
		pos:  start
	}
}

// offending_char_message names the input the lexer could not read, at `pos`.
//
// #1547: the message used to paste the raw byte into its text
// (`c.ascii_str()`), so ONE byte of a multi-byte sequence — the lead byte of
// an em-dash, say — made the refusal LINE invalid UTF-8. A cx probe that
// captures `cx fmt FILE`'s stderr then reads CXER4008
// (E_PROC_ENCODING_INVALID) in place of the message, so the one tool CXF-1
// asks a writer to reach for cannot see what the parser said, and
// `encoding=:bytes` is no answer because it makes every OTHER refusal in the
// same walk unreadable too. The offending input is therefore named by its
// VALUE: the decoded character with its codepoint when the sequence starting
// here is complete, the byte's own value when it is not — never the byte
// pasted in as if it were a character.
fn offending_char_message(src []u8, pos int) string {
	c := src[pos]
	if c < 0x80 {
		return 'unexpected character ${c.ascii_str()} (byte 0x${c:02x})'
	}
	cp, sz := utf8_cp_at(src, pos)
	if sz > 0 {
		return "unexpected character '${cp.str()}' (U+${u32(cp):04X})"
	}
	return 'unexpected byte 0x${c:02x}'
}

// read_directive_name handles the `[?<name>` opener. The cursor is
// positioned at the byte after `[?`. The name MUST be a valid
// identifier; emptiness or invalid leading byte is an error.
fn (mut l Lexer) read_directive_name(start Position) !ProgramToken {
	name_start := l.pos
	if l.pos >= l.src.len || !is_name_start(l.src[l.pos]) {
		return LexError{
			message: "expected directive name after '[?'"
			pos:     start
		}
	}
	for l.pos < l.src.len && is_ident_part(l.src[l.pos]) {
		l.advance()
	}
	name := l.src[name_start..l.pos].bytestr()
	return ProgramToken{
		kind: .directive_name
		text: name
		pos:  start
	}
}

// read_raw_span captures a `[#…#]` raw-text span verbatim (delimiters
// included) and emits a `data_span` token. The cursor is at the opening `[`.
// Closes at the first `#]`; an unterminated span is a LexError. Mirrors the
// data parser's lex_raw_span scan so the two readings agree.
fn (mut l Lexer) read_raw_span(start Position) !ProgramToken {
	l.advance() // consume '['
	l.advance() // consume '#'
	mut closed := false
	for l.pos < l.src.len {
		if l.src[l.pos] == `#` && l.peek(1) == `]` {
			l.advance() // '#'
			l.advance() // ']'
			closed = true
			break
		}
		l.advance()
	}
	if !closed {
		return LexError{
			message: 'unterminated raw text — expected `#]`'
			pos:     start
		}
	}
	return ProgramToken{
		kind: .data_span
		text: l.src[start.offset..l.pos].bytestr()
		pos:  start
	}
}

// read_block_span captures a `[|…|]` block-content span verbatim (delimiters
// included) and emits a `data_span` token (#1577, RULED: CXF-5). The cursor is
// at the opening `[`. The span's extent is decided by the DATA reader itself —
// the block closes at the first `|]` outside its nested elements, and a nested
// element is read whole (its quotes, raw spans and inner blocks included) — so
// the two readings cannot disagree about where the block ends. The parser then
// delegates the captured text to cx.parse_data_node like every other span.
fn (mut l Lexer) read_block_span(start Position) !ProgramToken {
	mut dp := new_parser(l.src[start.offset..].bytestr())
	dp.parse_bracket_node() or {
		return LexError{
			message: 'invalid block content `[|…|]`: ${err.msg()}'
			pos:     start
		}
	}
	end := start.offset + dp.pos
	for l.pos < end {
		l.advance()
	}
	return ProgramToken{
		kind: .data_span
		text: l.src[start.offset..end].bytestr()
		pos:  start
	}
}

// read_decl_span captures a `[!…]` declaration span verbatim (DTD
// declarations + `[!DOCTYPE …]` incl. an internal subset). The cursor is at
// the opening `[`. The span ends at the matching `]` tracked by bracket
// depth; quoted literals are skipped so a `]` inside a `"…"` / `'…'` literal
// (e.g. `[!ENTITY x "a]b"]`) does not close the span early. The parser
// delegates the captured text to cx.parse_data_node for full validation.
fn (mut l Lexer) read_decl_span(start Position) !ProgramToken {
	mut depth := 0
	for l.pos < l.src.len {
		c := l.src[l.pos]
		if c == `'` || c == `"` {
			// Skip a quoted literal whole (brackets inside don't affect depth).
			l.advance() // opening quote
			for l.pos < l.src.len && l.src[l.pos] != c {
				l.advance()
			}
			if l.pos < l.src.len {
				l.advance() // closing quote
			}
			continue
		}
		if c == `[` {
			depth++
		} else if c == `]` {
			depth--
			if depth == 0 {
				l.advance() // matching ']'
				return ProgramToken{
					kind: .data_span
					text: l.src[start.offset..l.pos].bytestr()
					pos:  start
				}
			}
		}
		l.advance()
	}
	return LexError{
		message: 'unterminated declaration — expected `]`'
		pos:     start
	}
}

// read_entity_span captures an entity / character reference `&…;` / `&#…;`
// verbatim and emits a `data_span` token. The cursor is at the `&`. Scans to
// the terminating `;`; whitespace, a structural bracket, or EOF before `;`
// is a LexError (a bare `&` was a hard error before this seam closure too).
// cx.parse_data_node performs the full name / codepoint validation.
fn (mut l Lexer) read_entity_span(start Position) !ProgramToken {
	l.advance() // consume '&'
	for l.pos < l.src.len {
		c := l.src[l.pos]
		if c == `;` {
			l.advance() // ';'
			return ProgramToken{
				kind: .data_span
				text: l.src[start.offset..l.pos].bytestr()
				pos:  start
			}
		}
		if is_ws(c) || c == `[` || c == `]` {
			break
		}
		l.advance()
	}
	return LexError{
		message: 'unterminated entity reference — expected `;`'
		pos:     start
	}
}

// read_identifier_or_duration consumes a name. If the name parses as
// a CX code DURATION literal (e.g. `100ms`, `1h`), it is emitted as
// `duration_lit`; otherwise as `ident` or `bool_lit`.
fn (mut l Lexer) read_identifier_or_duration(start Position) !ProgramToken {
	name_start := l.pos
	for l.pos < l.src.len {
		b := l.src[l.pos]
		if is_ident_part(b) {
			l.advance()
		} else if b >= 0x80 {
			// I1 L22: full-Unicode identifier continuation ([L10b], minus
			// the `.`/`:` the program tokenizer emits as its own tokens).
			cp, sz := utf8_cp_at(l.src, l.pos)
			if sz == 0 {
				break
			}
			ok := if l.pos == name_start { is_name_start_cp(cp) } else { is_name_char_cp(cp) }
			if !ok {
				break
			}
			for _ in 0 .. sz {
				l.advance()
			}
		} else {
			break
		}
	}
	text := cx_nfc_name(l.src[name_start..l.pos].bytestr())
	match text {
		'true', 'false' {
			return ProgramToken{ kind: .bool_lit, text: text, pos: start }
		}
		else {
			return ProgramToken{ kind: .ident, text: text, pos: start }
		}
	}
	return ProgramToken{ kind: .ident, text: text, pos: start } // unreachable
}

// match_temporal_len reports the byte length of a date or datetime token
// starting at the cursor, or `none` if the bytes there are not a complete
// temporal literal per lexicon §9 [L23]/[L24]. Pure lookahead — the cursor
// is unchanged. The matched token MUST be followed by a token boundary (not
// a name-part or digit); a trailing name char means this is some other
// bareword-ish run and we decline so plain number lexing applies (matching
// the data parser, which would read the whole run then fail date typing).
fn (l Lexer) match_temporal_len() ?int {
	// The strict [L23]/[L24] scan + the glued-name-char guard live in the one
	// shared recognizer temporal_len (cx/lexical.v). Pure lookahead — the
	// cursor is unchanged; the caller advances on a match.
	return temporal_len(l.src, l.pos)
}

// emit_temporal consumes `n` bytes from the cursor and emits a date_lit
// (10 bytes) or datetime_lit (longer, contains a 'T') token. The text is
// the verbatim source slice, classified downstream into a date/datetime
// scalar.
fn (mut l Lexer) emit_temporal(start Position, n int) ProgramToken {
	text := l.src[l.pos..l.pos + n].bytestr()
	for _ in 0 .. n {
		l.advance()
	}
	kind := if text.len > 10 { ProgramTokenKind.datetime_lit } else { ProgramTokenKind.date_lit }
	return ProgramToken{
		kind: kind
		text: text
		pos:  start
	}
}

// read_number consumes a numeric literal. Supports:
//   - integers: 0 | -?[1-9][0-9]*
//   - floats:   -?[0-9]*'.'[0-9]+([eE][+-]?[0-9]+)?
//   - durations: <integer><suffix> where suffix ∈ {us, ms, s, m, h}
// Returns `number_lit` for plain numbers, `duration_lit` when a
// duration suffix is present.
fn (mut l Lexer) read_number(start Position) !ProgramToken {
	num_start := l.pos
	if l.src[l.pos] == `-` {
		l.advance()
	}
	// [L20a] HexInt ::= '0x' HexDigit ('_'? HexDigit)* — checked before Integer.
	// Converges to the data parser's [L20] grammar (cxparse Phase 4.2): the
	// program lexer previously rejected `0xFF` (routing `xFF` into the duration
	// suffix path). `_` separators between hex digits are admitted; the
	// conversion (parse_number_literal) strips them.
	if l.pos + 1 < l.src.len && l.src[l.pos] == `0`
	   && (l.src[l.pos + 1] == `x` || l.src[l.pos + 1] == `X`) {
		l.advance() // '0'
		l.advance() // 'x'/'X'
		mut saw_hex := false
		for l.pos < l.src.len {
			c := l.src[l.pos]
			if hex_digit_val(c) >= 0 {
				l.advance()
				saw_hex = true
				continue
			}
			if c == `_` && l.pos + 1 < l.src.len && hex_digit_val(l.src[l.pos + 1]) >= 0 {
				l.advance() // separator between hex digits
				continue
			}
			break
		}
		if !saw_hex {
			return LexError{
				message: 'malformed hex integer literal'
				pos:     start
			}
		}
		return ProgramToken{
			kind: .number_lit
			text: l.src[num_start..l.pos].bytestr()
			pos:  start
		}
	}
	// GAPS-2 (cx-private#1819 §16): [L20e] BinInt `0b…` / [L20f] OctInt `0o…`, beside
	// HexInt — a program holding one parses (gap-216-binary-octal-literal),
	// where `b101` fell into the duration-suffix path and the program was
	// printed back as data. `_` separators between digits, as for hex.
	if l.pos + 1 < l.src.len && l.src[l.pos] == `0`
	   && (l.src[l.pos + 1] == `b` || l.src[l.pos + 1] == `B` || l.src[l.pos + 1] == `o`
	   || l.src[l.pos + 1] == `O`) && l.pos + 2 < l.src.len && is_digit(l.src[l.pos + 2]) {
		max_digit := if l.src[l.pos + 1] == `b` || l.src[l.pos + 1] == `B` { u8(`1`) } else { u8(`7`) }
		l.advance() // '0'
		l.advance() // 'b' / 'o'
		for l.pos < l.src.len {
			c := l.src[l.pos]
			if c >= `0` && c <= max_digit {
				l.advance()
				continue
			}
			if c == `_` && l.pos + 1 < l.src.len && l.src[l.pos + 1] >= `0`
				&& l.src[l.pos + 1] <= max_digit {
				l.advance() // separator between digits
				continue
			}
			if is_digit(c) {
				return LexError{
					message: 'malformed ${if max_digit == `1` { 'binary' } else { 'octal' }} integer literal — digit `${c.ascii_str()}` is out of range'
					pos:     start
				}
			}
			break
		}
		return ProgramToken{
			kind: .number_lit
			text: l.src[num_start..l.pos].bytestr()
			pos:  start
		}
	}
	mut saw_digit := false
	// integer part: [0-9] ('_'? [0-9])* — `_` only between digits ([L20c]; the
	// leading-zero rule is enforced at conversion, mirroring the data parser).
	for l.pos < l.src.len {
		c := l.src[l.pos]
		if is_digit(c) {
			l.advance()
			saw_digit = true
			continue
		}
		if c == `_` && l.pos + 1 < l.src.len && is_digit(l.src[l.pos + 1]) {
			l.advance() // separator between digits
			continue
		}
		break
	}
	// fractional part: '.' [0-9] ('_'? [0-9])*   ([L20b])
	if l.pos + 1 < l.src.len && l.src[l.pos] == `.` && is_digit(l.src[l.pos + 1]) {
		l.advance() // consume '.'
		for l.pos < l.src.len {
			c := l.src[l.pos]
			if is_digit(c) {
				l.advance()
				continue
			}
			if c == `_` && l.pos + 1 < l.src.len && is_digit(l.src[l.pos + 1]) {
				l.advance()
				continue
			}
			break
		}
		saw_digit = true
	}
	// exponent: [eE] [+-]? [0-9] ('_'? [0-9])*   ([L20b])
	if l.pos < l.src.len && (l.src[l.pos] == `e` || l.src[l.pos] == `E`) {
		l.advance()
		if l.pos < l.src.len && (l.src[l.pos] == `+` || l.src[l.pos] == `-`) {
			l.advance()
		}
		mut exp_digits := false
		for l.pos < l.src.len {
			c := l.src[l.pos]
			if is_digit(c) {
				l.advance()
				exp_digits = true
				continue
			}
			if c == `_` && l.pos + 1 < l.src.len && is_digit(l.src[l.pos + 1]) {
				l.advance()
				continue
			}
			break
		}
		if !exp_digits {
			if l.prose_body_ok {
				// #1776: an exponent marker with no exponent digit (`1e`, `1e+`)
				// is not an [L20b] Float, so in a prose body the whole
				// ws-delimited run is an ordinary [L70a] bare value — the text
				// the data reading carries (its is_float_token_shape refuses the
				// float), as the temporal-suffix arm below does for `4xx`. An
				// EXPRESSION slot refuses as it always did.
				for l.pos < l.src.len {
					c2 := l.src[l.pos]
					if is_ws(c2) || c2 == `]` || c2 == `,` || c2 == `[` || c2 == `(`
						|| c2 == `)` || c2 == `{` || c2 == `}` || c2 == `=` || c2 == `'`
						|| c2 == `"` {
						break
					}
					l.advance()
				}
				return ProgramToken{
					kind: .bare_value
					text: l.src[num_start..l.pos].bytestr()
					pos:  start
				}
			}
			return LexError{
				message: 'malformed exponent in number literal'
				pos:     start
			}
		}
	}
	if !saw_digit {
		return LexError{
			message: 'malformed number literal'
			pos:     start
		}
	}
	num_text := l.src[num_start..l.pos].bytestr()
	// Temporal-span suffix (duration [L25] / period [L26]). Consume the whole
	// alphanumeric run from the number start and classify with the SHARED
	// recognizer so the program and data readings agree — multi-term `1h30m`,
	// longest-unit-match (`ms`/`mo` before `m`), period units `mo`/`y`.
	if l.pos < l.src.len && is_name_start(l.src[l.pos]) {
		for l.pos < l.src.len {
			c := l.src[l.pos]
			if is_digit(c) || (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) {
				l.advance()
				continue
			}
			break
		}
		span_text := l.src[num_start..l.pos].bytestr()
		kind := temporal_span_kind(span_text) or {
			if !l.prose_body_ok {
				// RULED: 1559-d — an EXPRESSION slot refuses as it always did.
				return LexError{
					message: "invalid temporal literal '${span_text}' (duration units ns|us|ms|s|m|h|d|w; period units mo|y)"
					pos:     start
				}
			}
			// In a prose body the run is PROSE, and it is the WHOLE
			// ws-delimited run — not the alphanumeric prefix the temporal scan
			// happened to consume. `1__0` stops that scan at the `_` (an
			// underscore is a name START but not a name CONTINUATION here), so
			// emitting the prefix answered the two tokens `1` and `__0`, which
			// §9 [L25b]'s prose join then rendered with an invented SPACE
			// (`1 __0`) where the data reading carries `1__0` whole. Reading to
			// the run's end keeps the two readers on one answer.
			for l.pos < l.src.len {
				c2 := l.src[l.pos]
				if is_ws(c2) || c2 == `]` || c2 == `,` || c2 == `[` || c2 == `(`
					|| c2 == `)` || c2 == `{` || c2 == `}` || c2 == `=` || c2 == `'`
					|| c2 == `"` {
					break
				}
				l.advance()
			}
			run_text := l.src[num_start..l.pos].bytestr()
			// #1559 — the run is NOT a temporal literal, so it is an ordinary
			// [L70a] bare value: `4xx` is an HTTP status class in prose, `3rd`
			// is an ordinal. The data reading carries the whole run as text
			// (this file's own `match_temporal_len` note says so: "matching the
			// data parser, which would read the whole run then fail date
			// typing"), and refusing here made `cx FILE` reject
			// conformance/platform/connector.cxd over a status class in a
			// sentence. Converging on the data reading rather than keeping a
			// third answer.
			return ProgramToken{
				kind: .bare_value
				text: run_text
				pos:  start
			}
		}
		// a duration past time.md §2's i64-nanosecond range is refused where it is
		// read, as the data reader refuses it (cx-core-data#37)
		if !duration_literal_in_range(span_text) {
			return LexError{
				message: duration_range_refusal(span_text)
				pos:     start
			}
		}
		return ProgramToken{
			kind: if kind == .period_type { ProgramTokenKind.period_lit } else { ProgramTokenKind.duration_lit }
			text: span_text
			pos:  start
		}
	}
	return ProgramToken{
		kind: .number_lit
		text: num_text
		pos:  start
	}
}

// str_hole_end answers the byte index of the `}` that closes the `[?str`
// interpolation hole opening at `open` (src[open] == `{`), or none when the
// hole is never closed. Braces nest, and a quoted string inside the hole —
// `'…'` or `"…"`, backslash escapes honoured — is skipped whole, so a brace or
// a quote inside such a string does not end the hole (#1261, RULED: 1261-a).
// One scanner for the lexer (which must find where the template literal
// ends) and for scan_str_template (which splits the template into slots).
pub fn str_hole_end(src []u8, open int) ?int {
	mut depth := 0
	mut i := open
	for i < src.len {
		c := src[i]
		if c == `'` || c == `"` {
			// skip the quoted string
			q := c
			i++
			for i < src.len && src[i] != q {
				if src[i] == `\\` && i + 1 < src.len {
					i++
				}
				i++
			}
			if i >= src.len {
				return none
			}
			i++
			continue
		}
		if c == `{` {
			depth++
		} else if c == `}` {
			depth--
			if depth == 0 {
				return i
			}
		}
		i++
	}
	return none
}

// read_string consumes a quoted string literal. Quote char is `'` or
// `"` (passed as `quote`). The decoded escapes are `\\`, `\'`, `\"`,
// `\n`, `\r`, `\t`, `\uXXXX`, `\UXXXXXXXX` — the unified set shared with
// the data parser (lexicon.ebnf §5 [L32]). An unknown backslash-sequence
// is kept LITERALLY (lenient pass-through): the backslash is preserved and
// the following byte falls through to normal processing, so regex shorthands
// like `\d` / `\w` / `\s` survive verbatim. Unterminated strings produce a
// LexError pointing at the opening quote.
fn (mut l Lexer) read_string(start Position, quote u8) !ProgramToken {
	template := l.template_next
	l.template_next = false
	l.advance() // consume opening quote
	mut buf := strings.new_builder(16)
	for l.pos < l.src.len {
		c := l.src[l.pos]
		if template && c == `{` {
			// #1261 (RULED: 1261-a): a `[?str` template's hole is copied
			// VERBATIM up to its matching `}` — braces nest, quoted strings
			// inside the hole are skipped (so the template's own quote may
			// appear there), no escape decoding (the hole is re-parsed by the
			// program parser, which decodes its own literals). `{{` stays a
			// literal-brace pair for scan_str_template to fold.
			if l.pos + 1 < l.src.len && l.src[l.pos + 1] == `{` {
				buf.write_u8(`{`)
				buf.write_u8(`{`)
				l.advance()
				l.advance()
				continue
			}
			end := str_hole_end(l.src, l.pos) or {
				return LexError{
					message: '[?str] unbalanced `{` — interpolation hole has no closing `}`'
					pos:     start
				}
			}
			for l.pos <= end {
				buf.write_u8(l.src[l.pos])
				l.advance()
			}
			continue
		}
		if c == quote {
			l.advance()
			return ProgramToken{
				kind: .string_lit
				text: buf.str()
				pos:  start
			}
		}
		if c == `\\` {
			// l.pos sits on the backslash. The escape rule + lenient
			// pass-through live in the one shared decoder decode_escape
			// (cx/lexical.v); here we only emit into the builder and advance.
			// A trailing `\` at EOF emits `\` and leaves l.pos == src.len, so
			// the loop exits to the unterminated-string error below — same as
			// the prior explicit break.
			d := decode_escape(l.src, l.pos)
			if d.invalid {
				// @CHOICE-4 (converged with the data engine): a `\u`/`\U` escape
				// that is not a Unicode scalar value (surrogate / > 10FFFF) is a
				// lexical error, not a lenient pass-through.
				return LexError{
					message: 'invalid Unicode escape — surrogate or above U+10FFFF (cx-err:CXERLEX-CODEPOINT)'
					pos:     start
				}
			}
			if d.is_rune {
				buf.write_string(rune_to_utf8(d.cp))
			} else {
				buf.write_u8(u8(d.cp))
			}
			for _ in 0 .. d.consumed {
				l.advance()
			}
			continue
		}
		buf.write_u8(c)
		l.advance()
	}
	// #1546 (RULED: 1521-a, CXF-3): the position is the OPENING quote of the
	// literal that ran out of source — the quote a writer has to go back to —
	// and the sentence now says what to write instead. The shape that brings a
	// writer here is a same-quote region nested one level deep
	// (`'… [want 'to unlock'] …'`): under 1521-a a `'` at a token start opens a
	// region, so the INNER `'` closes the outer one, the pieces after it read
	// as barewords, and the FINAL `'` opens a region nothing closes. Naming
	// that last quote alone told the writer where the source ran out and
	// nothing about the two spellings that say what was meant.
	q := quote.ascii_str()
	other := if quote == `'` { '"' } else { "'" }
	return LexError{
		message: 'unterminated string literal — write an inner ${q} as \\${q}, or quote the string with ${other}; the unclosed ${q} is'
		pos:     start
	}
}

// read_triple_string consumes a triple-quoted string literal ('''…''' or
// """…"""). The cursor is positioned at the first quote of the opening
// triple. Implements the same lookahead-on-close rule as the data parser:
// when a triple-delimiter is seen, peek one byte further — if that byte
// is also the delimiter, treat the first delimiter as content and advance
// one byte; otherwise close. This makes content containing trailing
// delimiters expressible without escapes: `'''hello''''` → `hello'`.
//
// Triple-quoted strings are verbatim w.r.t. ESCAPES (no escape processing),
// but the common-indent rule (ast.md §Text / grammar [10b]) DOES apply: on
// close, the raw content is passed through strip_common_indent — strip one
// leading + one trailing blank line, then the common leading whitespace of
// the remaining lines. This is the SAME single implementation the data parser
// uses, so both parsers dedent identically (cxparse D4).
fn (mut l Lexer) read_triple_string(start Position, quote u8, raw bool) !ProgramToken {
	// l.pos is at the first opening quote. The scan + lookahead-on-close +
	// dedent live in the one shared scan_triple_quoted (cx/lexical.v); here
	// we only replay the cursor (advancing per byte keeps line/col stable).
	// `raw` (the `r'''…'''` prefix, #93) skips the common-indent dedent.
	value, n := scan_triple_quoted_opt(l.src, l.pos, quote, raw) or {
		return LexError{
			message: 'unterminated triple-quoted string literal'
			pos:     start
		}
	}
	for _ in 0 .. n {
		l.advance()
	}
	return ProgramToken{
		kind: .string_lit
		text: value
		pos:  start
	}
}

// is_digit / is_name_start / is_name_part now live in cx/lexical.v (the shared
// cxparse lexical primitives). The program lexer's identifier continuation is
// is_ident_part (ASCII `[A-Za-z0-9_-]`, excluding `.`/`:` which it tokenizes
// separately) — see the name-char fork note in cx/lexical.v.
