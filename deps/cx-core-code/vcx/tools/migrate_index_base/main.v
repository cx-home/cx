module main

import cx
import code as _
import xap as _
import os

// One-off cutover tool: migrate `cx-stdlib/strings` index arguments from
// 0-based half-open to the 1-based inclusive space (#1177, RULED
// 1177-a; ledger/rulings_2026_09_01_index_base_1177.md).
//
// TOKEN-DRIVEN, NOT REGEX — the standing rule for CX syntax migration,
// and here it is load-bearing rather than stylistic: an index argument
// may be a literal, a binding, or an arbitrary expression, so `N` → `N+1`
// is not a textual operation. The real code lexer (`cx.tokenize`) also
// means a `[$s:slice …]` mentioned inside a string or a comment is never
// mistaken for a call.
//
// ── The three rules that make this per-site ─────────────────────────
//
// 1. Only the START moves. 0-based half-open `[a, b)` covers exactly the
//    characters of 1-based inclusive `[a+1, b]`, so the END argument is
//    ALREADY CORRECT and must not be touched. `slice($s, 0, [$strings:
//    length $s])` becomes `slice($s, 1, [$strings:length $s])`.
//
// 2. A start already sourced from the FIND family needs NO edit. `find`
//    now returns a 1-based position and `slice` now takes one, so the
//    composition is invariant — both ends moved together. Shifting it
//    would DOUBLE-shift and silently corrupt exactly the compositions
//    this ruling exists to fix.
//
// 3. Everything else wraps: `EXPR` → `[+ EXPR 1]`.
//
// Rule 2 is why a blanket `+1` is not merely crude but WRONG, and why
// every decision is REPORTED: category B and C are eyeballed, never
// assumed.
//
// Usage:  v run tools/migrate_index_base/ [--apply] <file.cx> [more…]
//   (no --apply = dry run: classify and report, write nothing)

struct Splice {
mut:
	start int
	end   int
	text  string
}

// Decision carries one index argument's classification, for the report.
struct Decision {
	file     string
	line     int
	verb     string
	category string // 'A-literal' | 'B-find-sourced' | 'C-wrapped'
	before   string
	after    string
}

// The verbs whose argument at `index_arg` is a POSITION that moves.
const index_arg_of = {
	'slice':     2 // ($s, START, end)
	'at':        2
	'find-from': 3 // ($s, $needle, FROM)
}

// Verbs with an END argument, which needs its OWN rule (see below).
const end_arg_of = {
	'slice': 3 // ($s, start, END)
}

// ── Rule 1, corrected: the END is unchanged only if its VALUE is ────────
//
// The original rule said "end expressions are never touched", from the
// identity 0-based half-open [a, b) ≡ 1-based inclusive [a+1, b] — the
// end NUMBER is the same on both sides.
//
// That holds only while the end's value is unaffected by the migration.
// It is FALSE when the end is itself find-sourced, because `find` now
// returns one MORE than it used to:
//
//     [= $close [$str-find-from $rendered "%%" $start]]
//     [$str-slice $rendered $start $close]
//
//   old: close = b (0-based), half-open [start, b)   -> excludes s[b]
//   new: close = b+1 (1-based), inclusive [start, b+1] -> INCLUDES it
//
// One extra character. In `stdlib/diagram.cx` that character landed
// inside a base64 payload and produced `bytes/from-base64: malformed
// base64 input` across 11 diagram fixtures — a loud failure, but only
// because base64 is self-checking. In a plain-text slice the same
// off-by-one would have been a silently wrong substring.
//
// So a find-sourced END must be DECREMENTED: `END` -> `[- END 1]`. A
// literal or length-derived end still stands unchanged, exactly as the
// original identity says.
//
// Found by the corpus, not by reasoning — and it invalidated a diff I
// had already read and approved as correct.

// The find family, whose RESULT is already in the new space (rule 2).
const find_verbs = ['find', 'rfind', 'find-from']

// The same three in PRIMITIVE spelling, for the `[$str-find …]` head
// form the stdlib module bodies use.
const find_prims = ['str-find', 'str-rfind', 'str-find-from']

// tok_end returns the source offset just past a token.
fn tok_end(t cx.ProgramToken) int {
	return t.pos.offset + t.text.len
}

// find_arg_spans returns the (start, end) source span of each top-level
// argument of a call whose head tokens end at `head_end_idx`, by walking
// bracket depth from the head's opening `[`.
fn find_arg_spans(toks []cx.ProgramToken, open_idx int, head_end_idx int) []([2]int) {
	mut spans := [][2]int{}
	mut depth := 0
	mut i := head_end_idx + 1
	mut arg_start := -1
	for i < toks.len {
		k := toks[i].kind
		if k == .lbrack || k == .ldirective || k == .lparen || k == .lbrace {
			if depth == 0 && arg_start < 0 {
				arg_start = toks[i].pos.offset
			}
			depth++
			i++
			continue
		}
		if k == .rparen || k == .rbrace {
			depth--
			i++
			continue
		}
		if k == .rbrack {
			if depth == 0 {
				// closes the call itself
				if arg_start >= 0 {
					spans << [arg_start, tok_end(toks[i - 1])]!
				}
				return spans
			}
			depth--
			if depth == 0 && arg_start >= 0 {
				spans << [arg_start, tok_end(toks[i])]!
				arg_start = -1
			}
			i++
			continue
		}
		if depth == 0 {
			// A leaf argument: `$name`, a literal, an ident. `$` is its own
			// token, so a binding is dollar+ident (plus optional path steps,
			// which stay part of the same argument).
			if arg_start < 0 {
				arg_start = toks[i].pos.offset
			}
			// Look ahead: the argument ends when the next token starts a new
			// argument or closes the call.
			nxt := if i + 1 < toks.len { toks[i + 1].kind } else { cx.ProgramTokenKind.eof }
			continues_arg := k == .dollar || k == .at
				|| nxt == .colon || nxt == .slash || nxt == .double_slash
				|| nxt == .dot || nxt == .double_colon
			if !continues_arg {
				spans << [arg_start, tok_end(toks[i])]!
				arg_start = -1
			}
		}
		i++
	}
	return spans
}

// find_sourced_bindings scans a file for bindings whose value is already
// in the new 1-based space (rule 2), to a FIXPOINT.
//
// Direct:     [= $i [$strings:find $s "."]]
// TRANSITIVE: [= $from [+ $a 10]]  where $a is itself find-sourced
//
// The transitive case is not a refinement, it is required for
// correctness, and it was found by reading the tool's own report against
// the source rather than by inspection of the rules. In
// `scripts/gen_docs/primer_build.cx`:
//
//     [= $a    [$strings:find $rest '[scope """']]
//     [= $from [+ $a 10]]
//     [= $tail [$strings:slice $rest $from …]]
//
// `$from` is a find position plus a constant offset, so it rides in
// whatever space `$a` does. Once `find` returns 1-based, `$from` is
// ALREADY 1-based and wrapping it would double-shift — the very
// corruption rule 2 exists to prevent, one level of indirection away.
//
// Deliberately per-FILE and name-based. That is not a full dataflow
// analysis and does not pretend to be: a shadowed name in another scope
// could be misjudged, which is exactly why every hit is REPORTED as
// category B for eyeball review rather than silently trusted.
fn find_sourced_bindings(toks []cx.ProgramToken) map[string]bool {
	mut out := map[string]bool{}
	// Iterate to a fixpoint so a chain ($a -> $from -> $further) closes.
	for round := 0; round < 8; round++ {
		before := out.len
		for i := 0; i + 4 < toks.len; i++ {
			// `[` `=` `$` ident  …rhs…
			if toks[i].kind != .lbrack || toks[i + 1].kind != .eq {
				continue
			}
			if toks[i + 2].kind != .dollar || toks[i + 3].kind != .ident {
				continue
			}
			name := toks[i + 3].text
			if name in out {
				continue
			}
			// Direct: rhs is `[$alias:find…]`.
			if i + 8 < toks.len && toks[i + 4].kind == .lbrack
				&& toks[i + 5].kind == .dollar && toks[i + 6].kind == .ident
				&& toks[i + 7].kind == .colon && toks[i + 8].kind == .ident
				&& toks[i + 8].text in find_verbs {
				out[name] = true
				continue
			}
			// Direct, PRIMITIVE spelling: rhs is `[$str-find …]`.
			if i + 6 < toks.len && toks[i + 4].kind == .lbrack
				&& toks[i + 5].kind == .dollar && toks[i + 6].kind == .ident
				&& toks[i + 6].text in find_prims {
				out[name] = true
				continue
			}
			// Transitive: rhs is an arithmetic expression `[+ …]` / `[- …]`
			// mentioning an already-known find-sourced binding.
			if i + 5 < toks.len && toks[i + 4].kind == .lbrack
				&& (toks[i + 5].kind == .plus || toks[i + 5].kind == .minus) {
				mut depth := 1
				mut j := i + 5
				for j < toks.len && depth > 0 {
					k := toks[j].kind
					if k == .lbrack || k == .ldirective {
						depth++
					} else if k == .rbrack {
						depth--
						if depth == 0 {
							break
						}
					} else if k == .dollar && j + 1 < toks.len
						&& toks[j + 1].kind == .ident {
						// A reference to an already-known find-sourced name…
						if toks[j + 1].text in out {
							out[name] = true
						}
						// …or an INLINE find call in the same expression:
						//     [= $i [+ [$strings:find $s '[#'] 2]]
						// Same transitivity, one fewer name in between.
						if j + 3 < toks.len && toks[j + 2].kind == .colon
							&& toks[j + 3].kind == .ident
							&& toks[j + 3].text in find_verbs {
							out[name] = true
						}
					}
					j++
				}
			}
		}
		if out.len == before {
			break
		}
	}
	return out
}

// SentinelGuard is a comparison of a find-sourced binding against the
// retired `-1` / `0` sentinel — `[>= $i 0]`, `[< $i 0]`, `[= $i -1]`.
//
// These are INVISIBLE to the index-argument pass and are the other half
// of the cutover: once `find` answers the absence channel instead of
// `-1`, every such guard is testing a value that no longer exists in
// that shape. They are reported as their own category, because the
// rewrite is semantic (a presence test) rather than arithmetic.
struct SentinelGuard {
	line   int
	before string
	after  string
}

// sentinel_rewrite maps a sentinel comparison onto the presence test that
// means the same thing. Polarity matters and is easy to invert by
// accident, so each mapping is spelled out rather than derived:
//
//   found:  [>= $i 0]  [> $i -1]  [!= $i -1]   ->  [$present $i]
//   absent: [< $i 0]   [= $i -1]               ->  [not [$present $i]]
fn sentinel_rewrite(op string, name string, lit string) ?string {
	present := '[\$present \$${name}]'
	absent := '[not [\$present \$${name}]]'
	if op == '<' && lit == '0' {
		return absent
	}
	if op == '=' && lit == '-1' {
		return absent
	}
	if op == '>=' && lit == '0' {
		return present
	}
	if op == '>' && lit == '-1' {
		return present
	}
	if op == '!=' && lit == '-1' {
		return present
	}
	return none
}

// classify decides what happens to one index argument.
fn classify(arg_src string, bound_from_find map[string]bool, bare_exempt map[string]bool) (string, string) {
	t := arg_src.trim_space()
	// A — a plain non-negative integer literal: its successor.
	if t.len > 0 && t.bytes().all(it >= `0` && it <= `9`) {
		return 'A-literal', (t.int() + 1).str()
	}
	// B — already in the new space: a direct find-family call…
	if t.starts_with('[\$') {
		inner := t[2..]
		if idx := inner.index(':') {
			verb := inner[idx + 1..].all_before(' ').all_before(']').trim_space()
			if verb in find_verbs {
				return 'B-find-sourced', t
			}
		}
	}
	// …or an ARITHMETIC EXPRESSION CONTAINING one, inline.
	//
	//     [+ [$strings:rfind $p '/'] 1]
	//
	// 20 sites in the corpus take this shape, and every one is invariant
	// under the move: `rfind` and the slice start shift together, so
	// `rfind + 1` names the same character before and after. Wrapping it
	// would double-shift — the same corruption as the binding case, but
	// reached inline rather than through a name, which is why the
	// binding-only detector missed it.
	//
	// Found by grouping the tool's own C-wrapped output by SHAPE. The
	// bare-eye read of a 116-line list would not have surfaced it; the
	// shape histogram put 16 identical `[+ [$V:rfind …] N]` at the top.
	if t.starts_with('[') && expr_mentions_find_call(t) {
		return 'B-find-sourced', t
	}
	// …or an expression mentioning a find-sourced BINDING.
	//
	//     [= $i [$strings:find $line ":"]]
	//     [$strings:slice $line [+ $i 1] …]
	//
	// `[+ $i 1]` rides in whatever space `$i` does, so once `find` is
	// 1-based this is already correct. This is the SAME invariance as the
	// bare-binding case, reached through an expression — the third place
	// the one rule has to be applied, and the third one found by reading
	// the tool's own report against the source rather than by reasoning
	// about the rules. `[+ $i 1]` is the single most common shape in the
	// corpus, so missing it would have mis-shifted more sites than every
	// other category combined.
	//
	// Note what is NOT caught here, correctly: `[- [$strings:length $s] 1]`
	// mentions no find binding, so it stays category C and DOES shift —
	// the old 0-based last index `len-1` becomes the 1-based `len`.
	if t.starts_with('[') && expr_mentions_bound(t, bound_from_find) {
		return 'B-find-sourced', t
	}
	// …or a binding bound from one.
	if t.starts_with('\$') {
		nm := t[1..].all_before(' ').all_before('/').all_before('.').trim_space()
		// A find-sourced name is exempt on solid grounds (rule 2). A bare
		// PARAMETER is exempt on weaker grounds — the caller supplies an
		// already-migrated value — and that reasoning FAILS when the
		// parameter holds a VALUE rather than a position:
		//
		//     [?def hexdigit ($n::int)
		//       [$str-slice "0123456789abcdef" $n [+ $n 1]]]
		//
		// `$n` is a digit 0-15 indexing a lookup table, so it must shift
		// like any other index. Left unshifted it returned TWO characters
		// under the new inclusive range, doubling every hex field and
		// corrupting the PNG the module writes.
		//
		// The two are reported as DIFFERENT categories so the weak ones
		// can be audited as a set instead of hiding among the strong ones.
		if nm in bound_from_find {
			return 'B-find-sourced', t
		}
		if nm in bare_exempt {
			return 'B2-param-exempt', t
		}
		if false {
			return 'B-find-sourced', t
		}
	}
	// C — anything else wraps.
	return 'C-wrapped', '[+ ${t} 1]'
}

fn line_of(src string, offset int) int {
	mut n := 1
	for i := 0; i < offset && i < src.len; i++ {
		if src[i] == `\n` {
			n++
		}
	}
	return n
}

// migrate_source rewrites one file's text. Returns (new_text, decisions,
// warnings).
fn migrate_source(src string, fname string, aliases []string) (string, []Decision, []string) {
	mut warns := []string{}
	mut decisions := []Decision{}
	toks := cx.tokenize(src) or {
		return src, decisions, ['LEX-FAIL ${fname}: ${err.msg()}']
	}
	bound := find_sourced_bindings(toks)
	params := def_param_names(toks)
	// Rule 4 — a [?def] parameter is already in the caller-migrated space,
	// but ONLY as a BARE argument. Params deliberately do NOT join the set
	// that suppresses whole EXPRESSIONS.
	//
	// Merging them was a real false-exemption bug. The param set is
	// file-wide and name-based, so a common name used as a parameter in
	// ONE def silently exempted every same-named value in the file. In
	// `x/ux.cx`:
	//
	//     [= $n [$strings:length $d]]              <- $n is a LENGTH
	//     [$strings:slice $d [- $n 3] $n]          <- start MUST shift
	//
	// `$n` is also a parameter name elsewhere in that file, so `[- $n 3]`
	// was exempted and the site would have been left un-shifted — a
	// silent wrong answer, the exact failure mode this migration exists
	// to remove. Same shape in `serve.cx`, where the expression mentions
	// `$s` (the SUBJECT STRING, not a position) via
	// `[- [$strings:length $s] 1]`.
	//
	// A bare `$pos` argument is still safe to exempt: there the name IS
	// the whole index. An expression merely MENTIONING a name proves
	// nothing about that name's role, so only genuinely find-sourced
	// names suppress expressions.
	mut bare_exempt := bound.clone()
	for p, _ in params {
		bare_exempt[p] = true
	}
	mut splices := []Splice{}
	for i := 0; i + 4 < toks.len; i++ {
		// TWO head shapes, and missing the second is how the first cut
		// silently skipped `stdlib/diagram.cx` entirely:
		//
		//   module verb: `[` `$` alias `:` verb      →  [$strings:slice …]
		//   PRIMITIVE:   `[` `$` str-verb            →  [$str-slice …]
		//
		// The stdlib module BODIES call the `str-` primitives directly
		// (that is the documented convention — the prefix keeps them from
		// clashing with core builtins), so a colon-only matcher sees none
		// of them. 123 sites live in that form, and they broke 20
		// diagram fixtures before the shape was noticed.
		if toks[i].kind != .lbrack || toks[i + 1].kind != .dollar {
			continue
		}
		mut alias := ''
		mut verb := ''
		mut head_end := 0
		if toks[i + 2].kind == .ident && toks[i + 3].kind == .colon
			&& toks[i + 4].kind == .ident {
			alias = toks[i + 2].text
			verb = toks[i + 4].text
			head_end = i + 4
			if alias !in aliases {
				continue
			}
		} else if toks[i + 2].kind == .ident && toks[i + 2].text.starts_with('str-') {
			alias = 'str'
			verb = toks[i + 2].text['str-'.len..]
			head_end = i + 2
		} else {
			continue
		}
		argi := index_arg_of[verb] or { continue }
		spans := find_arg_spans(toks, i, head_end)
		if spans.len < argi {
			warns << '${fname}:${line_of(src, toks[i].pos.offset)}: [\$${alias}:${verb}] has ${spans.len} args, expected >= ${argi} — SKIPPED (manual review)'
			continue
		}
		sp := spans[argi - 1]
		before := src[sp[0]..sp[1]]
		cat, after := classify(before, bound, bare_exempt)
		decisions << Decision{
			file:     fname
			line:     line_of(src, sp[0])
			verb:     '${alias}:${verb}'
			category: cat
			before:   before
			after:    after
		}
		if cat != 'B-find-sourced' && cat != 'B2-param-exempt' {
			splices << Splice{ start: sp[0], end: sp[1], text: after }
		}
		// Rule 1 corrected: a find-sourced END must be DECREMENTED,
		// because `find`'s value moved even though the end expression's
		// TEXT did not. See the note beside end_arg_of.
		if endi := end_arg_of[verb] {
			if spans.len >= endi {
				esp := spans[endi - 1]
				ebefore := src[esp[0]..esp[1]]
				// Only a genuinely FIND-SOURCED end is decremented. The
				// param-exempt set must NOT be consulted here: a bare
				// parameter is exempt from SHIFTING because its caller
				// already supplied a migrated value, which is a different
				// claim from "its value moved by one".
				//
				// Conflating them decremented the `$end` parameter of
				// `stdlib/strings.cx`'s own `slice` forwarder, so EVERY
				// slice call in the corpus silently lost its last
				// character — `slice("0123456789", 4, 4)` answered `''`.
				// The two sets look interchangeable and are not.
				ecat, _ := classify(ebefore, bound, bound)
				if ecat == 'B-find-sourced' {
					decisions << Decision{
						file:     fname
						line:     line_of(src, esp[0])
						verb:     '${alias}:${verb}'
						category: 'E-end-decrement'
						before:   ebefore
						after:    '[- ${ebefore.trim_space()} 1]'
					}
					splices << Splice{
						start: esp[0]
						end:   esp[1]
						text:  '[- ${ebefore.trim_space()} 1]'
					}
				}
			}
		}
	}
	// The OTHER half of the cutover: sentinel guards on find results.
	// `[OP $b LIT]` where `$b` is find-sourced and LIT is `-1` / `0`.
	for i := 0; i + 4 < toks.len; i++ {
		if toks[i].kind != .lbrack {
			continue
		}
		op := match toks[i + 1].kind {
			.ge { '>=' }
			.gt { '>' }
			.lt { '<' }
			.eq { '=' }
			.neq { '!=' }
			else { '' }
		}
		if op == '' {
			continue
		}
		if toks[i + 2].kind != .dollar || toks[i + 3].kind != .ident {
			continue
		}
		name := toks[i + 3].text
		if name !in bound {
			continue // not a find result — an ordinary count/index compare
		}
		if toks[i + 4].kind != .number_lit {
			continue
		}
		lit := toks[i + 4].text
		if lit != '0' && lit != '-1' {
			continue
		}
		if i + 5 >= toks.len || toks[i + 5].kind != .rbrack {
			continue
		}
		rewritten := sentinel_rewrite(op, name, lit) or { continue }
		sp_start := toks[i].pos.offset
		sp_end := tok_end(toks[i + 5])
		decisions << Decision{
			file:     fname
			line:     line_of(src, sp_start)
			verb:     'SENTINEL'
			category: 'D-sentinel'
			before:   src[sp_start..sp_end]
			after:    rewritten
		}
		splices << Splice{ start: sp_start, end: sp_end, text: rewritten }
	}
	if splices.len == 0 {
		return src, decisions, warns
	}
	// Apply right-to-left so earlier offsets stay valid. The two passes
	// above can emit splices out of order, so sort first — an unsorted
	// right-to-left walk would corrupt overlapping-adjacent edits.
	splices.sort(a.start < b.start)
	mut out := src
	for j := splices.len - 1; j >= 0; j-- {
		s := splices[j]
		out = out[..s.start] + s.text + out[s.end..]
	}
	return out, decisions, warns
}

// aliases_for returns the local aliases bound to cx-stdlib/strings in a
// file — `[?lib 'cx-stdlib/strings']` binds `strings`, and
// `… :as s` binds `s`. Only these are rewritten, so a same-named verb on
// an unrelated module is never touched.
fn aliases_for(src string) []string {
	mut out := []string{}
	mut search := 0
	for {
		m := src.index_after("cx-stdlib/strings", search) or { break }
		out << 'strings'
		rest := src[m..]
		line := rest.all_before('\n')
		if ai := line.index(':as ') {
			nm := line[ai + 4..].trim_space().all_before(' ').all_before(']').trim_space()
			if nm != '' {
				out << nm
			}
		}
		search = m + 17
	}
	return out
}

fn main() {
	args := os.args[1..]
	apply := '--apply' in args
	files := args.filter(it != '--apply')
	if files.len == 0 {
		eprintln('usage: v run tools/migrate_index_base/ [--apply] <file.cx> …')
		exit(2)
	}
	mut all := []Decision{}
	mut all_warns := []string{}
	mut changed := 0
	for f in files {
		src := os.read_file(f) or {
			all_warns << 'READ-FAIL ${f}: ${err}'
			continue
		}
		aliases := aliases_for(src)
		// A file may use the PRIMITIVE form without importing the module
		// (the stdlib bodies do exactly that), so an empty alias list is
		// not a reason to skip — only the absence of BOTH forms is.
		if aliases.len == 0 && !src.contains('$str-') {
			continue
		}
		out, decisions, warns := migrate_source(src, f, aliases)
		all << decisions
		all_warns << warns
		if out != src {
			changed++
			if apply {
				os.write_file(f, out) or { all_warns << 'WRITE-FAIL ${f}: ${err}' }
			}
		}
	}
	// Report EVERY decision — category B and C are for eyeballs.
	mut a, mut b, mut c, mut dd, mut ee, mut b2 := 0, 0, 0, 0, 0, 0
	for d in all {
		match d.category {
			'A-literal' { a++ }
			'B-find-sourced' { b++ }
			'D-sentinel' { dd++ }
			'E-end-decrement' { ee++ }
			'B2-param-exempt' { b2++ }
			else { c++ }
		}
	}
	for d in all {
		if d.category == 'A-literal' {
			continue // mechanical; listed only in the counts
		}
		println('${d.category}  ${d.file}:${d.line}  [\$${d.verb}]')
		println('    before: ${d.before}')
		println('    after : ${d.after}')
	}
	for w in all_warns {
		println('WARN ${w}')
	}
	println('')
	println('migrate_index_base: ${all.len} index argument(s) across ${files.len} file(s)')
	println('  A-literal      ${a}  (N -> N+1, mechanical)')
	println('  B-find-sourced ${b}  (LEFT UNCHANGED — rule 2, both origins moved together)')
	println('  B2-param-exempt ${b2}  (bare [?def] param — WEAKER ground, AUDIT THESE)')
	println('  C-wrapped      ${c}  (EXPR -> [+ EXPR 1] — REVIEW EACH)')
	println('  D-sentinel     ${dd}  (-1/0 guard on a find result -> presence test)')
	println('  E-end-decrement ${ee}  (find-sourced END -> [- END 1]; its VALUE moved)')
	println('  files changed  ${changed}${if apply { '' } else { ' (dry run — nothing written)' }}')
}

// expr_mentions_find_call reports whether an expression's source text
// contains a direct `[$alias:<find-verb> …]` call.
//
// Textual on PURPOSE and safely so: it runs on a source span the token
// walk already delimited as exactly one argument, and it only ever
// makes the tool MORE conservative — a hit moves the site from
// "rewrite" to "leave alone and report". A false positive is a site a
// human then reviews; a false negative is the pre-existing behaviour.
fn expr_mentions_find_call(expr string) bool {
	mut needles := []string{}
	for v in find_verbs {
		needles << ':' + v
	}
	for p in find_prims {
		needles << '\$' + p
	}
	for needle in needles {
		mut from := 0
		for {
			idx := expr.index_after(needle, from) or { break }
			after := idx + needle.len
			// The verb must END there — `:find` must not match `:find-all`
			// (whose result is a SEQUENCE of positions, not a position, so
			// it never appears in an index argument anyway) or a longer name.
			if after >= expr.len || expr[after] == ` ` || expr[after] == `]` {
				return true
			}
			from = idx + 1
		}
	}
	return false
}

// expr_mentions_bound reports whether an expression's source text
// references any binding known to hold a find-family position.
//
// The name match is whole-token: `$i` must not match `$idx`. Scanning
// text rather than tokens is safe for the same reason as
// expr_mentions_find_call — the span is one already-delimited argument,
// and a hit only ever makes the tool MORE conservative.
fn expr_mentions_bound(expr string, bound map[string]bool) bool {
	for name, _ in bound {
		needle := '\$${name}'
		mut from := 0
		for {
			idx := expr.index_after(needle, from) or { break }
			after := idx + needle.len
			ends := after >= expr.len || !is_name_byte(expr[after])
			if ends {
				return true
			}
			from = idx + 1
		}
	}
	return false
}

fn is_name_byte(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`)
		|| (b >= `0` && b <= `9`) || b == `_` || b == `-`
}

// def_param_names collects every `[?def NAME … ($a $b …)]` parameter in
// a file.
//
// A parameter used as an index must NOT be shifted (rule 4). The space a
// parameter carries is decided by its CALLERS, and the call sites are
// migrated by this same pass — a literal becomes its successor, a
// find-sourced expression is left alone. So by the time a value reaches
// the parameter it is already in the new space, and shifting it again
// inside the callee would double-shift every call.
//
//     [?def starts-at ($src $pos $tok)
//       [$strings:starts-with [$strings:slice $src $pos …] $tok]]
//
// Found the same way as the other three refinements: by tracing the
// tool's remaining C-wrapped output back to where each binding actually
// comes from, rather than assuming a bare `$name` is a local.
fn def_param_names(toks []cx.ProgramToken) map[string]bool {
	mut out := map[string]bool{}
	for i := 0; i + 2 < toks.len; i++ {
		// `[?def` lexes as a directive_name token carrying 'def'.
		if toks[i].kind != .directive_name || toks[i].text != 'def' {
			continue
		}
		// Scan forward to the parameter list `( … )`, stopping if the def
		// body starts first.
		mut j := i + 1
		for j < toks.len && j < i + 80 {
			if toks[j].kind == .lparen {
				mut k := j + 1
				for k < toks.len && toks[k].kind != .rparen {
					if toks[k].kind == .dollar && k + 1 < toks.len
						&& toks[k + 1].kind == .ident {
						out[toks[k + 1].text] = true
					}
					k++
				}
				break
			}
			if toks[j].kind == .lbrack || toks[j].kind == .ldirective {
				// A bracketed group BEFORE the parameter list — `[returns
				// string]`, `[effects [write]]`. Skip it rather than treat
				// it as the body.
				//
				// Bailing here was a real bug with a large blast radius:
				// every `[?def]` in `stdlib/strings.cx` is written
				// `[?def slice scope=public pure [returns string] ($s $start
				// $end) …]`, so the scan stopped at `[returns` and saw NO
				// parameters. The forwarders' own `$start` / `$i` / `$from`
				// then looked like ordinary locals and were queued for a
				// shift — which would have double-shifted EVERY module-verb
				// call in the corpus, since those bodies just pass the
				// caller's already-migrated argument straight through.
				mut d := 1
				j++
				for j < toks.len && d > 0 {
					if toks[j].kind == .lbrack || toks[j].kind == .ldirective {
						d++
					} else if toks[j].kind == .rbrack {
						d--
					}
					j++
				}
				continue
			}
			j++
		}
	}
	return out
}
