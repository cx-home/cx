module cx

import strings
import time

// program_layout.v — the WIDTH-BOUNDED program layout (#1058 T1.2).
//
// RULED 1058-T1.2 (`ledger/rulings_2026_09_05_fmt_module_directive_and_layout_1318_1058.md`):
// ONE emitter, two widths.
//
// The layout does NOT go into `program_node_to_source`. That function is also
// the canonical-equality ORACLE for `fmt_source` / `let_collapse` /
// `predicate_migrate`, the VALUE of a `cx:expr` scalar
// (`vcx/code/dynamic_construction.v`, `vcx/code/eval.v`) and the text
// `vcx/code/lower_to_cx_node.v` slices into `[?match]` / `[?modify]`
// components — width-aware indentation there would change shipped values. Nor
// may the layout become a SECOND emitter: two renderings of one grammar
// drift, which is the defect the #1318 family is already fixing once.
//
// So the canonical form IS this emitter at width = unbounded. Nothing
// fits-checks when nothing can overflow, so `program_node_to_source` is
// byte-identical to its pre-layout self BY CONSTRUCTION rather than by test:
// it runs the same flat pass with recording OFF and returns that buffer.
//
// ── The two passes ──────────────────────────────────────────────────────────
//
// Pass 1 is the existing emitter, writing the FLAT text and recording each
// ProgramNode's start/end offset in pre-order (`Emitter.enter` / `leave`, in
// program_emit.v). Pass 2 walks that table with a cursor: a form that fits in
// the remaining columns is a memcpy of bytes ALREADY rendered, and only an
// overflowing form recurses. Two traversals, O(n).
//
// The naive shape — render flat, measure, maybe recurse — re-renders every
// subtree once per enclosing level. #1281's `prog.body.str()` fingerprint was
// `cx fmt`'s 26 s / 3.3 GB outlier, and a quadratic re-render would put an
// equivalent one straight back. That is why the offsets are recorded rather
// than re-derived.
//
// ── The layout rules ────────────────────────────────────────────────────────
//
//  1. A form is emitted flat when it fits in the remaining columns — and
//     also when its own HEAD region does not fit, because then a break
//     cannot help. Measured: `stdlib/journal.cx` is a file of one-line
//     `[?def]`s whose VERBATIM clause region (RULED 1318-A — `DefNode`
//     models those clauses as source bytes, so a formatter must not re-spell
//     them) is already 130 columns. Breaking the body's three arguments onto
//     three more lines bought 15 columns and cost 60 lines across the stdlib;
//     one over-wide line is the honest rendering of content the ruling
//     declares unbreakable.
//  2. Otherwise head and FIRST child stay on the open line (hang style —
//     `[?if COND`, `[?for [in $x $xs]`, `[$f arg`); each remaining child goes
//     on its own line at indent + 2.
//  3. Closers are GLUED to the last child, never dangling. A depth-8 nest —
//     the measured maximum in #1058's own corpus, which also carried a
//     7-long closer run — costs ONE line, not eight. This is the
//     Lisp/Clojure convention, and it is why the bracket density #1058
//     measures is a layout problem rather than a syntax one.
//  4. The width is fixed with NO flag (`fmt_program_width`). A canonical form
//     that depends on a setting is not a canonical form, and a
//     `cx fmt --width` knob would make the canonical-format gate undecidable.
//
// ── Where a break may go, and why the boundary is exactly there ─────────────
//
// A break replaces the WHITESPACE a form's own emitter wrote between two
// children with a newline plus indentation — whitespace for whitespace. So
// the laid-out text re-parses by construction, and no byte-adjacency-gated
// construct can be split by it: a glued `::T` head annotation, `name::T=`, a
// [135a] path step glued to its closing bracket, `$xs[2:5]` and the `[table[`
// header all carry NO space between the parts that must stay adjacent, so
// there is nothing there for the layout to replace.
//
// The one separator carried ACROSS a break is a comma, written at the end of
// the line it already ended: `(A,` / `[1,`. A `(…)` sequence literal is how
// CX spells a statement sequence — `[else ([$cry …], [?for …], [$cry …])]` is
// a block, not a data aggregate — so leaving those flat left the longest
// lines in the corpus untouched (measured: one 300-column `[else (…)]`).
// A comma is a token, so ending a line on it re-parses.
//
// Anything else stays FLAT, and so does everything inside it. In practice
// that is the map literal, whose inter-value gap is `, key: `: breaking there
// would mean deciding where a map ENTRY may break, and the data lane's own
// emitter already answers that question differently and deliberately (RULED
// 1058-T1.2-b: `emit_cx`'s dangling closer stays). Declared boundary, not an
// omission — the cost is measured rather than assumed.

// LayoutComments carries the source's comments through the layout, in source
// order, with a cursor.
//
// #1320 wave 2. 1320-B declined every file with an INTERIOR comment because a
// form's canonical text was a SINGLE LINE and the comment had nowhere to go.
// The width-bounded layout (#1058 T1.2) creates the lines, so the boundary can
// move — and this is the machinery that moves it.
//
// An EMPTY list makes every comment branch below inert, which is why there is
// ONE layout function rather than two: a second renderer for the
// comment-bearing case would be a second spelling of the same grammar, which
// is the defect the whole #1318 family exists to stop repeating.
//
// `failed` is set the moment a comment cannot be placed where it belongs, and
// the caller then keeps the SOURCE. That is not a fallback, it is the
// contract: `fmt_source_lane` verifies any candidate against the canonical
// text, the shape AND the comment inventory, so an unplaceable comment must
// make the whole file a no-op rather than a rewrite that moved one.
struct LayoutComments {
mut:
	list   []ProgramComment
	next   int
	failed bool
	// why names the FIRST placement failure — the comment and the form that
	// had no line for it — so a refusal can say which comment the layout could
	// not place instead of the first interior one in the file (#1436).
	why string
}

// fail records the first placement failure and marks the inventory failed.
fn (mut c LayoutComments) fail(form string, reason string) {
	if !c.failed && c.next < c.list.len {
		cm := c.list[c.next]
		c.why = 'comment `${fmt_clip(cm.text)}` at line ${cm.pos.line}, col ${cm.pos.col} could not be placed: ${reason} `${fmt_clip(form)}`'
	}
	c.failed = true
}

// pending reports whether a comment is still unplaced and starts before `off`.
fn (c &LayoutComments) pending_before(off int) bool {
	return c.next < c.list.len && off >= 0 && c.list[c.next].pos.offset < off
}

// interior_between reports whether an unplaced comment sits strictly inside
// the source span this form's children cover — the test for "this form must
// break even though it would fit", because a comment occupies a line.
fn (c &LayoutComments) interior_between(lo int, hi int) bool {
	if c.next >= c.list.len || lo < 0 || hi < 0 {
		return false
	}
	off := c.list[c.next].pos.offset
	return off > lo && off <= hi
}

// inside reports whether the next unplaced comment lies within a span's source
// extent `(lo, limit)` at a nesting this form or one of its DESCENDANTS was
// written at — "a comment somewhere below me needs a line of its own", which
// is the test `interior_between` structurally cannot make (#1436: it sees only
// the gaps between a form's own children, so a comment one level deeper left
// the enclosing form free to fit the bound and be written flat).
//
// The depth half is what keeps the last child's inherited limit honest: that
// limit runs to the end of the PARENT, so a comment standing before the
// parent's closer falls inside the range — but it was written at the parent's
// nesting, one less than the child's, and belongs to the parent's break sites.
fn (c &LayoutComments) inside(lo int, limit int, nest int) bool {
	if c.next >= c.list.len || lo < 0 || limit < 0 {
		return false
	}
	cm := c.list[c.next]
	return cm.pos.offset > lo && cm.pos.offset < limit && cm.depth >= nest
}

// layout_program_source renders `node` under a column bound. `width <= 0` is
// the unbounded canonical form and returns the flat buffer untouched.
fn layout_program_source(node ProgramNode, width int) string {
	// #1433 — the width-bounded layout is one of the passes the profile names;
	// see `fmt_prof` in program_fmt.v. Elided unless `-d cx_fmt_profile`.
	sw := time.new_stopwatch()
	mut e := new_emitter(256, width > 0)
	emit_program_node(mut e, node)
	spans := e.spans
	flat := e.str()
	if width <= 0 || spans.len == 0 {
		return flat
	}
	// An unclosed span means some emitter opened a layout unit and returned
	// without closing it. Every offset downstream would then be a guess, so
	// the whole layout is abandoned for the flat form — the same fail-closed
	// answer every other unverifiable case in this cone gets. Not reachable
	// today (audited: no `enter` in this file's cone is followed by a return
	// that skips its `leave`); the check is what keeps a future emitter
	// change from silently corrupting output instead of declining to lay out.
	for sp in spans {
		if sp.end < sp.start {
			return flat
		}
	}
	// Children in EMISSION order, derived from the pre-order parent links.
	mut kids := [][]int{len: spans.len, init: []int{}}
	for i, s in spans {
		if s.parent >= 0 {
			kids[s.parent] << i
		}
	}
	mut out := strings.new_builder(flat.len + flat.len / 4 + 16)
	// An empty inventory makes every comment branch in layout_node inert, so
	// the canonical lane and the comment lane are ONE renderer.
	mut cs := LayoutComments{}
	layout_node(mut out, flat, spans, kids, 0, 0, 0, width, 0, mut cs)
	laid := out.str()
	fmt_prof('layout', sw)
	return laid
}

// layout_program_source_with_comments is the same layout with the source's
// comments interleaved at the break sites it creates. It returns none — and
// the caller then keeps the source unchanged — whenever any comment cannot be
// placed: a comment interior to a LEAF form (there is no break site inside an
// atom), a comment inside a `[?def]`'s VERBATIM clause region (RULED 1318-A
// copies those bytes and the layout must not reach into them), a form whose
// source position is unknown, or comments whose order does not follow the
// emission order (a directive whose clauses are reassembled can emit them in
// an order the source did not use).
fn layout_program_source_with_comments(node ProgramNode, width int, comments []ProgramComment) !string {
	if width <= 0 {
		return error('the canonical layout carries no comments (width 0)')
	}
	// #1433 — comment placement is one of the passes the profile names.
	sw := time.new_stopwatch()
	mut e := new_emitter(256, true)
	emit_program_node(mut e, node)
	mut spans := e.spans.clone()
	flat := e.str()
	if spans.len == 0 {
		return error('the form emitted no layout spans')
	}
	for sp in spans {
		if sp.end < sp.start {
			return error('a form span has no extent')
		}
	}
	resolve_span_src_offs(mut spans)
	mut kids := [][]int{len: spans.len, init: []int{}}
	for i, sp in spans {
		if sp.parent >= 0 {
			kids[sp.parent] << i
		}
	}
	resolve_span_src_limits(mut spans, kids)
	mut cs := LayoutComments{
		list: comments
	}
	mut out := strings.new_builder(flat.len + flat.len / 3 + 64)
	layout_node(mut out, flat, spans, kids, 0, 0, 0, width, 0, mut cs)
	if cs.failed {
		return error(cs.why) // an unplaced comment is a no-op, never a rewrite
	}
	if cs.next < cs.list.len {
		cm := cs.list[cs.next]
		return error('comment `${fmt_clip(cm.text)}` at line ${cm.pos.line}, col ${cm.pos.col} could not be placed: no break site at the nesting it was written at reached it')
	}
	placed := out.str()
	fmt_prof('comment_placement', sw)
	return placed
}

// resolve_span_src_offs gives every CLAUSE span a source offset, taken as the
// minimum over its children. A clause is a labeled-slot run rather than a
// node, so it has no position of its own — but the layout needs one to decide
// which comments precede which break site. Pre-order guarantees a parent's
// index is below its children's, so one reverse pass settles it.
fn resolve_span_src_offs(mut spans []NodeSpan) {
	for i := spans.len - 1; i > 0; i-- {
		p := spans[i].parent
		if p < 0 || spans[i].src_off < 0 {
			continue
		}
		if spans[p].src_off < 0 || spans[i].src_off < spans[p].src_off {
			spans[p].src_off = spans[i].src_off
		}
	}
}

// resolve_span_src_limits gives every span the source offset just past its
// SUBTREE, top-down: a child's limit is the next sibling's source offset, and
// the LAST child inherits its parent's — the parent's own tail (its closer
// run) is the only region that over-reaches, and a comment there was written
// at the PARENT's bracket nesting, which `LayoutComments.inside` then rejects.
//
// #1436. The layout had no way to ask "is there a comment somewhere below
// me?": `interior_between` sees only the gaps between a form's OWN children,
// and node spans carry no source end (only a `[?def]`'s captured raw span
// makes one exact). So a comment inside a GRANDCHILD was invisible, the
// enclosing form fitted the bound and was written flat, and the comment was
// never placed — which fails the whole file closed. 29 of the 34 files in the
// fmt-sweep DECLINED census were this.
//
// The pre-order invariant the whole table rests on (a parent's index is below
// its children's) is what makes ONE forward pass enough: every span's own
// limit is written by its parent before the walk reaches it.
fn resolve_span_src_limits(mut spans []NodeSpan, kids [][]int) {
	if spans.len == 0 {
		return
	}
	// The root's extent is the whole form. `layout_program_source_with_comments`
	// is called per TOP-LEVEL form with the comment list already filtered to
	// that form's source range, so every comment it can see is inside it.
	spans[0].src_limit = max_int
	for i in 0 .. spans.len {
		ks := kids[i]
		for j in 0 .. ks.len {
			mut lim := spans[i].src_limit
			if j + 1 < ks.len && spans[ks[j + 1]].src_off >= 0 {
				lim = spans[ks[j + 1]].src_off
			}
			spans[ks[j]].src_limit = lim
		}
	}
}

// layout_node emits span `i` and returns the column the cursor ends on.
fn layout_node(mut out strings.Builder, flat string, spans []NodeSpan, kids [][]int, i int, indent int, col int, width int, nest_in int, mut cs LayoutComments) int {
	s := spans[i]
	if s.start < 0 || s.end < s.start || s.end > flat.len {
		return col // a span the recorder never closed — never reachable
	}
	ks := kids[i]
	// The bracket nesting INSIDE this span, which is the nesting a comment
	// between its children was written at. A span that opens a bracket adds
	// one; a clause span that does not (a bare pattern generator) adds none.
	// Neither does a HEADLESS span — one whose first child begins where it
	// does, a multi-statement `.block` body — because the bracket at its
	// start is the child's, not its own (#1058 T1.9: without this a comment
	// between two def-body statements at depth 1 was compared to nest 2).
	opens := s.start < flat.len && flat[s.start] in [u8(`[`), `(`, `{`]
		&& (ks.len == 0 || spans[ks[0]].start > s.start)
	nest := if opens { nest_in + 1 } else { nest_in }
	text := flat[s.start..s.end]
	seps := layout_separators(flat, spans, kids[i])
	// A comment INTERIOR to this form occupies a line of its own, so the form
	// must break even when it would otherwise fit — that is what the #1320
	// ruling means by "a comment forces a line break". When the form cannot
	// break (a leaf, a comma-free aggregate, an over-wide verbatim head) the
	// comment has nowhere to go and the whole file fails closed.
	//
	// #1058 T1.9 — a `[?def]` span knows where it ENDS, so any comment still
	// pending before that edge is inside it and forces the break too:
	// `interior_between` cannot see past the last child's START, and a def
	// has ONE child, so a comment anywhere in its body was invisible to it.
	//
	// #1436 — and a comment inside any DESCENDANT forces it too. The two
	// tests above are both about this form's own children: `interior_between`
	// reads the gaps between their START offsets, and `src_end` is recorded
	// for a `[?def]` only. A comment written one level deeper than either can
	// see left the enclosing form free to fit the bound, so it was written
	// flat and the comment had no line — an unplaced comment fails the file
	// closed, which is what 29 of the 34 DECLINED files were.
	forced := ks.len > 0
		&& (cs.interior_between(spans[ks[0]].src_off, spans[ks[ks.len - 1]].src_off)
		|| (s.src_end >= 0 && cs.pending_before(s.src_end))
		|| cs.inside(s.src_off, s.src_limit, nest))
	if (col + text.len <= width && !forced) || seps.len == 0 {
		if forced {
			cs.fail(text, 'it stands inside a form with no break site')
		}
		out.write_string(text)
		return layout_col_after(text, col)
	}
	// Rule 1's second half: an unbreakable head that already runs past the
	// bound makes every break below it pure line count — UNLESS a comment is
	// waiting for a line inside this form (#1436). The bound is an economy
	// rule about where lines buy anything; a comment is not an economy, it is
	// content that must land somewhere, and refusing the break here made the
	// whole file decline instead. Deep in a nested program every head runs
	// past column 80, which is why this branch — not the layout's placement
	// logic — is what most of #1436's 29 files were hitting: `stdlib/sso.cx`'s
	// `login` reaches nine brackets deep before its comment.
	head_col := layout_col_after(flat[s.start..spans[ks[0]].start], col)
	if head_col > width && !forced {
		out.write_string(text)
		return layout_col_after(text, col)
	}
	// A HEADLESS span (a multi-statement `.block` body) has no head to hang
	// its first child from, so its statements align at the indent they
	// already stand at instead of stepping in under a head that is not there
	// (#1058 T1.9). Every other span steps its children in by two.
	headless := ks.len > 0 && spans[ks[0]].start == s.start
	// RULED: FMT-2 — a map literal that breaks aligns its entries under the
	// first one, the column just past its `{`.
	is_map_break := flat[s.start] == `{` && seps.any(it.contains(map_lead_mark))
	inner := if headless { indent } else if is_map_break { col + 1 } else { indent + 2 }
	// Rule 2 — the head region (`[?if `, `[$f `) and the first child stay on
	// the open line. With no remaining children this is still a break site:
	// the head is written flat and the single child recurses, which is what
	// lets a `[?def]` body (one recorded child) break at all.
	head := flat[s.start..spans[ks[0]].start]
	mut c := 0
	if cs.pending_before(spans[ks[0]].src_off)
		&& (s.src_body >= 0 || cs.list[cs.next].depth == nest) {
		// #1058 T1.9 — a comment BEFORE the first statement of a def body.
		// One that begins before the body itself sits in the verbatim clause
		// or params region (RULED 1318-A): it cannot be placed and must not
		// be relocated, so the file stays as it is. Otherwise the head takes
		// its own line and the comments open the body at the body's indent —
		// the shape every def-bearing file in this tree was written in.
		//
		// #1436 — EVERY form has this break site, not just a def. A comment
		// written between a head (`[$f `) and the first argument reached no
		// branch at all, so it was never placed and the file declined. The
		// def keeps its verbatim-region guard below; every other form enters
		// here only when the comment was written at THIS form's nesting,
		// which is what says it stands in the head region rather than inside
		// a child that has not been laid out yet.
		// RULED: FMT-2 — a map's head region holds its FIRST KEY (`{a: `), and
		// an entry never breaks inside itself, so a comment before the first
		// entry has no line of its own there; placing it after `{a:` would
		// re-point it into the entry.
		if (s.src_body >= 0 && cs.list[cs.next].pos.offset < s.src_body)
			|| (flat[s.start] == `{` && cs.list[cs.next].pos.offset < spans[ks[0]].src_off) {
			cs.fail(text, if flat[s.start] == `{` { 'it stands before the first entry of the map literal' } else { 'it stands in the verbatim clause region (RULED 1318-A) of' })
			out.write_string(text)
			return layout_col_after(text, col)
		}
		out.write_string(head.trim_right(' '))
		flush_edge_comments(mut out, mut cs, spans[ks[0]].src_off, inner, nest)
		out.write_u8(`\n`)
		out.write_string(' '.repeat(inner))
		c = layout_node(mut out, flat, spans, kids, ks[0], inner, inner, width, nest, mut cs)
	} else {
		out.write_string(head)
		c = layout_node(mut out, flat, spans, kids, ks[0], inner, head_col, width, nest, mut cs)
	}
	mut prev := spans[ks[0]].end
	for j := 1; j < ks.len; j++ {
		sep_eol, sep_lead := if seps[j].contains(map_lead_mark) {
			seps[j].all_before(map_lead_mark), seps[j].all_after(map_lead_mark)
		} else {
			seps[j], ''
		}
		out.write_string(sep_eol)
		// A comment is placed here only if the bracket nesting it was WRITTEN
		// at equals the nesting of this break site. `ProgramComment.depth`
		// already records that, and it is the exact discriminator: a comment
		// sitting before an inner form's closer is at a DEEPER nesting than
		// this site, so it must not be flushed here — doing so moves it out
		// of the form it annotates, which is 1320-B's silent re-pointing.
		//
		// Measured: without this, `[$f 'a'  # inner\n]]  $x]` emitted
		// `[$f 'a']]  # inner` — the inventory, the canonical text and the
		// shape ALL still matched, so every existing check passed while the
		// comment had changed what it annotates. Only the depth test catches
		// it. An offset-based test cannot: the comment is after the last
		// descendant's START offset, and node spans carry no source END.
		flush_trailing_comments(mut out, mut cs, spans[ks[j]].src_off, nest)
		out.write_u8(`\n`)
		out.write_string(' '.repeat(inner))
		flush_own_line_comments(mut out, mut cs, spans[ks[j]].src_off, inner, nest)
		out.write_string(sep_lead)
		c = layout_node(mut out, flat, spans, kids, ks[j], inner, inner + sep_lead.len, width, nest, mut cs)
		prev = spans[ks[j]].end
	}
	// #1058 T1.9 — comments TRAILING the last statement of a def body, which
	// the loop above cannot reach (it flushes before each NEXT child). A
	// same-line comment stays on the statement's line, an own-line comment
	// gets its own, and the closer then stands at the def's indent.
	//
	// #1436 — every form has that edge, not just a def. `src_end` is exact but
	// recorded for a def only; `src_limit` is the reconstructed one, and it is
	// enough here BECAUSE the depth test is the real discriminator: the limit
	// of a LAST child runs to the end of its parent, and a comment out there
	// was written one bracket shallower, so it is left for the parent's own
	// edge. Without this a `[surface …]` whose closing note stands after its
	// last route — `spec/…/oriel/surface.cx` — declined the whole file.
	//
	// Only a span that OPENS a bracket has an edge of its own to flush at: a
	// HEADLESS span (a def's multi-statement `.block` body) shares its
	// parent's closer, so flushing there wrote the def's trailing comments one
	// indent step in and left the def's `]` at column 2. Measured: fmt-033 and
	// fmt-036 failed on exactly that byte.
	trail_end := if s.src_end >= 0 { s.src_end } else if opens { s.src_limit } else { -1 }
	if trail_end >= 0 && cs.pending_before(trail_end) && cs.list[cs.next].depth == nest {
		flush_edge_comments(mut out, mut cs, trail_end, inner, nest)
		out.write_u8(`\n`)
		out.write_string(' '.repeat(indent))
		c = indent
	}
	// Rule 3 — the tail region is whatever the emitter wrote after the last
	// child: the closer run, glued.
	tail := flat[prev..s.end]
	out.write_string(tail)
	return layout_col_after(tail, c)
}

// flush_edge_comments writes every unplaced comment at this nesting that begins
// before `before`, at a def body's two edges (#1058 T1.9): a same-line comment
// continues the current line, an own-line comment starts a new one at `indent`.
// The caller writes the newline that follows the last one.
fn flush_edge_comments(mut out strings.Builder, mut cs LayoutComments, before int, indent int, nest int) {
	for cs.pending_before(before) && cs.list[cs.next].depth == nest {
		cm := cs.list[cs.next]
		if cm.own_line {
			out.write_u8(`\n`)
			out.write_string(' '.repeat(indent))
		} else {
			out.write_string('  ')
		}
		out.write_string(cm.text)
		cs.next++
	}
}

// flush_trailing_comments writes every unplaced comment that trailed live code
// and begins before `before`, keeping it on the line it annotated.
fn flush_trailing_comments(mut out strings.Builder, mut cs LayoutComments, before int, nest int) {
	for cs.pending_before(before) && cs.list[cs.next].depth == nest
		&& !cs.list[cs.next].own_line {
		out.write_string('  ')
		out.write_string(cs.list[cs.next].text)
		cs.next++
	}
}

// flush_own_line_comments writes every unplaced standalone comment that begins
// before `before`, each on its own line at `indent`.
fn flush_own_line_comments(mut out strings.Builder, mut cs LayoutComments, before int, indent int, nest int) {
	for cs.pending_before(before) && cs.list[cs.next].depth == nest
		&& cs.list[cs.next].own_line {
		out.write_string(cs.list[cs.next].text)
		out.write_u8(`\n`)
		out.write_string(' '.repeat(indent))
		cs.next++
	}
}

// layout_separators reports what each inter-child gap contributes to a break,
// or an EMPTY list when the node may not be broken at all.
//
// A gap of pure whitespace contributes nothing — the newline replaces it, and
// whitespace for whitespace cannot change how the text re-parses. A gap whose
// only non-whitespace is a comma contributes that comma, written at the end of
// the line: `(A,`. Any other gap (the map literal's `, key: `) makes the node
// unbreakable, and so is a node with no children — an atom.
//
// `seps[j]` is the gap BEFORE child `j`, so index 0 is a sentinel that is
// never read (child 0 hangs on the open line and has no break before it). It
// exists so a one-child node still returns a non-empty list: `ks.len == 1` IS
// a break site — the head hangs, the child recurses — and that is what lets a
// `[?def]` body, which is one recorded child, break at all. An empty list is
// therefore the single "do not break this node" answer.
fn layout_separators(flat string, spans []NodeSpan, ks []int) []string {
	if ks.len == 0 {
		return []
	}
	mut seps := []string{cap: ks.len}
	// The index-0 sentinel described above; `seps[j]` is read only for j >= 1.
	seps << ''
	mut prev := spans[ks[0]].end
	for j := 1; j < ks.len; j++ {
		st := spans[ks[j]].start
		if prev < 0 || st < prev || st > flat.len {
			return []
		}
		gap := flat[prev..st].trim_space()
		if gap == '' {
			seps << ''
		} else if gap == ',' {
			seps << ','
		} else if lead := map_entry_lead(gap) {
			// RULED: FMT-2 — a map literal's `, key: ` gap breaks AFTER the
			// comma; the next line opens with the entry's own `key: `, so an
			// entry never breaks inside itself.
			seps << ',' + map_lead_mark + lead
		} else {
			return []
		}
		prev = spans[ks[j]].end
	}
	return seps
}

// map_lead_mark separates a map separator's END-OF-LINE part (the `,`) from
// the LEAD the next line opens with (the next entry's `key: `). A byte the
// emitter never writes, so it cannot collide with source text.
const map_lead_mark = '\x01'

// map_entry_lead answers the `key: ` lead of a map literal's inter-entry gap
// (`, key: ` trimmed: a comma, one key, a colon), or none for any other gap
// (RULED: FMT-2). The key is whatever the emitter wrote for it — a name, a
// quoted string — and a gap carrying more than one entry (a declaration-only
// entry, which has no value span of its own) is not a break site.
fn map_entry_lead(gap string) ?string {
	if gap.len < 3 || gap[0] != `,` || gap[gap.len - 1] != `:` {
		return none
	}
	key := gap[1..gap.len - 1].trim_space()
	if key == '' || key.contains(',') || key.contains(': ') || key.contains('{')
		|| key.contains('[') || key.contains('(') {
		return none
	}
	return key + ': '
}

// layout_col_after is the column the cursor sits on after `text` is appended
// at column `col` — the emitter's own output can already carry a newline (the
// `.block` literal separates top-level forms with one), so the cursor is
// measured from the last one rather than accumulated blindly.
fn layout_col_after(text string, col int) int {
	nl := text.last_index_u8(`\n`)
	if nl >= 0 {
		return text.len - nl - 1
	}
	return col + text.len
}
