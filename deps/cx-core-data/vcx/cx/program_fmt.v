module cx

import strings
import time

// program_fmt.v — program-faithful source formatting for `cx fmt` + the LSP
//
// RULED: CR-9 (#1126) — RING 0. `fmt_source`, not `cx_text_fmt`, is what the
// `cx fmt` VERB has meant since #118: measured 2026-08-30, the two produce
// DIFFERENT bytes on 133 of 256 real CX sources in this checkout (+3 with a
// differing exit code). Leaving this pair in Ring 1 is what forced the data
// profile to refuse `fmt` (CR-7) and what let the ABI `cx_fmt` — which used
// to call `cx_text_fmt` — disagree with the CLI on that same majority. Both
// surfaces now resolve here. The cone is `cx` + `strings` only; it is an
// emitter, so cannot-execute is untouched.
// (#118). The data formatter (cx_text_fmt) re-emits through the DATA emitter,
// which is lossless for data but REWRITES program surface ([= $x …], [$call],
// [?directive]) into the data `(…)` form — silently destroying a program file on
// save. fmt_source routes each file to the correct formatter, verified, and is
// FAIL-CLOSED: it never emits text that changes the file's meaning.
//
// Everything parses as both data and program, so the discriminator is semantic,
// not syntactic. We use the program emitter's deterministic, position-free output
// (program_node_to_source) as a canonical PROGRAM form and compare:
//   - data-format the source (d);
//   - if d has the SAME canonical program form as the source, the data format
//     preserved the program reading → use d (genuine data, or a program the data
//     formatter happens to preserve);
//   - otherwise the data format changed the program's meaning → it is a real
//     program: format it FAITHFULLY via the program emitter, but only if that
//     emitter is a fixed point on it (round-trip-stable); else leave it untouched.
//
// #967 correction: an older version of this note claimed "data files always hit
// the first branch (the data formatter is lossless, so src and d share one
// program reading)". MEASURED FALSE. The data emitter's canonical quoting rule
// drops quotes the bare image re-reads identically — in the DATA reading. In the
// PROGRAM reading a bare body word is a CALL: `[name "demo"]` holds a
// string_lit, `[name demo]` holds a ProgramCall. So a plain data document with a
// quoted string reaches the second branch, and before this fix that branch — the
// program lane, whose parser drops comments — deleted every comment in the file.
// The second branch now fails closed on a comment-bearing source instead.

// fmt_source formats CX source text safely: lossless for data, faithful for
// programs, never corrupting.
//
// The returned text is UNTERMINATED. That is a total contract of this entry
// point, not a per-lane courtesy: every caller supplies the final newline
// (`cx fmt`'s println, the LSP whole-document edit), so a lane that hands back
// a terminated string adds one line to the file on every pass.
//
// #980 — the fail-closed lanes did exactly that. `faithful_program_fmt`
// returns the SOURCE when the program emitter cannot prove a faithful round
// trip, and it returned the source BYTES, trailing newline and all; the
// second pass then re-fails-closed on text carrying one more newline than the
// first, unbounded (corpus/rosetta/21-fetch-csv-validate.cx: 57 → 58 → 59
// lines) and formatting.md §7 idempotence failed by a growing blank line.
// The comment lane below had already met this obligation locally with its own
// `trim_right`; normalizing at the boundary instead makes every lane —
// including any added later — inherit it, and leaves each lane free to reason
// about meaning rather than about terminators.
// fmt_program_width is the column bound the program lane lays out to
// (#1058 T1.2, rule 4). Fixed, with NO flag: a canonical form that depends on
// a setting is not a canonical form, and a `cx fmt --width` knob would make
// the canonical-format gate undecidable.
const fmt_program_width = 80

// ── The refusal surface (RULED: 1384-a, 1391-a) ─────────────────────────────
//
// `cx fmt` had exactly ONE exit and it said nothing either way: a formatted
// candidate and a fail-closed passthrough both came back as a string at exit
// 0. #1384 is that silence over a CHANGED tree, #1391 the same silence over a
// REFUSAL to format, and each fix is the other's precondition — a guard that
// fails closed is only tolerable if a decline is loud, and a decline is only
// loud if the lane can tell a real refusal from a no-op it never noticed.
//
// The band is registered in `governance.md` §9.6 BEFORE it is used
// (allocation-precedes-emission, invariant 4); `formatting.md` §7 carries the
// two normative sentences.
const fmt_err_tree_changed = 'cx-err:CXER0300' // E_FMT_TREE_CHANGED
const fmt_err_declined = 'cx-err:CXER0301' // E_FMT_DECLINED

// ── The pass profile (#1433, RULED: 1433-a) ─────────────────────────────────
//
// `cx fmt` is several passes over the same bytes, and #1433 is the bill: on the
// 8k-record bench document the verb read 1.77 s against a 0.65 s previous-release
// baseline. A profile that has to be re-added by hand every time the question
// comes up is not a profile, so the instrumentation lives here permanently and
// costs nothing unless it is asked for:
//
//   make build-vcx CX_DFLAGS='-d cx_fmt_profile'
//   vcx/target/cx fmt records-8k.cx > /dev/null   # one `cx-fmt-profile` line
//                                                 # per pass, on stderr
//
// `@[if cx_fmt_profile ?]` removes the CALL, so a default build carries no
// eprintln and no formatting of one. What it does carry is the
// `time.new_stopwatch()` beside each pass — one monotonic clock read, against
// passes measured in tens of milliseconds — which is the price of the profile
// being re-runnable on any build by adding a define rather than by editing
// this file again.
//
// The pass names are the ones #1433 asks for, and each is written where the
// work is, not where it is called from: `data_parse` / `data_emit` (the data
// lane's parse and the lossless CX emitter), `prog_parse` /
// `prog_emit` (the program reading and its canonical, unbounded source image),
// `shape` (the structural fingerprint), `layout` (the width-bounded program
// layout), `comment_placement` (the interior-comment lane), `tree_parse_src` /
// `tree_parse_out` / `tree_image` (the §1 tree guard), `fixed_point` (the
// #1330 re-format), and `lane` (one whole lane selection).
@[if cx_fmt_profile ?]
fn fmt_prof(name string, sw time.StopWatch) {
	ms := f64(sw.elapsed().microseconds()) / 1000.0
	eprintln('cx-fmt-profile\t${name}\t${ms:.3f}')
}

// FmtRefusal is one fail-closed answer, carried OUT of the formatter instead
// of being swallowed. `message` is ONE line — the CLI writes it to stderr and
// exits 1 — and never carries a newline.
pub struct FmtRefusal {
pub:
	code    string
	message string
}

// FmtOutcome is what `fmt_source` computed PLUS, when it failed closed, the
// one line that says so. `text` is still the source in that case: fail-closed
// is unchanged; what changes is that it is fail-closed and SAID.
pub struct FmtOutcome {
pub:
	text    string
	refusal ?FmtRefusal
}

// FmtLane is one lane's answer inside `fmt_source_lane_verdict`. Every
// `return input` in this file is a REFUSAL and now has to name itself.
//
// #1433 — it also carries WHAT THE LANE ALREADY PARSED, so that the two guards
// at the public entry do not parse the same bytes a third and a fourth time:
//
//   `src_cand` is the INPUT's data reading (the `parse(input)` the data lane
//   makes anyway), which the §1 tree guard needs as its left-hand tree;
//   `fp` is the §7 certificate — see FmtFixedPoint below.
//
// Both are ADVISORY: every consumer falls back to the full computation when
// they are absent, so a lane that does not fill them in is never wrong, only
// slower.
struct FmtLane {
	text     string
	refusal  ?FmtRefusal
	src_cand DataCandidate
	fp       FmtFixedPoint
}

// FmtFixedPoint is the §7 CERTIFICATE a lane hands to `fmt_source_outcome`
// (#1433): the one fact still unknown about `fmt(fmt(x))`, reduced to a single
// comparison, because every OTHER fact the second pass would establish has
// already been established by the first.
//
// Re-running the lane on its own output re-derives values that are equal to
// ones already in hand, and the equalities are the lane's own verified
// results rather than a guess. Write `out` for the lane's answer and `d` for
// the data candidate the lane computed from the input:
//
//   THE DATA BRANCH returned `out = d`. Re-running on `out` re-parses it as a
//   program (`parse_program(d)`, which the branch already proved succeeds),
//   re-derives the same canonical text and the same fingerprint from that same
//   parse, and compares them against a data candidate `d2 = emit_cx(parse(out))`.
//   If `d2` is `d`, every arm of the acceptance test compares a value with
//   itself, the lane returns `d2` — and `d2 == out` is the fixed point.
//
//   THE FAITHFUL PROGRAM BRANCH returned `out` = the canonical text `cf_src`,
//   or the width-80 layout of it, having verified that `out` re-parses to
//   `cf_src` and to the source's fingerprint. Re-running on `out` computes the
//   same data candidate `d2 = emit_cx(parse(out))`. If `d2` is `d`, the data
//   trial fails on exactly the comparison it failed on the first time
//   (`cf(d2) == cf(d) != cf_src`), the lane reaches the faithful branch again
//   with the same canonical text and fingerprint, lays out the same program
//   node, and returns `out`.
//
// So one data emit over a parse the §1 guard pays for anyway settles what used
// to cost a whole second lane — two program parses, two canonical images, two
// fingerprints, a layout, a data parse and a data emit.
//
// `echo` is the `d` both readings above must agree on; `comment_free` is the
// faithful branch's extra premise, that the OUTPUT's data reading carries no
// comment (the branch is only reached for a comment-free source, and the
// re-run would take the comment lane instead if the output's data reading had
// gained one). `ok` is false whenever the lane cannot certify — the comment
// lane, a document with no data reading — and then the full re-run happens
// exactly as before. The certificate only ever PROVES the property; it can
// never refuse one.
struct FmtFixedPoint {
	ok           bool
	echo         string
	comment_free bool
}

// FmtReading is one parsed DATA reading, carried as a value rather than as an
// `if doc := parse(s)` capture for the reason `DataCandidate` gives below.
// `err` is the parse message the §1 guard quotes when the OUTPUT has no data
// reading and the input had one.
struct FmtReading {
	ok  bool
	doc Document
	err string
}

fn fmt_data_reading(s string) FmtReading {
	doc := parse(s) or {
		return FmtReading{
			err: err.msg()
		}
	}
	return FmtReading{
		ok:  true
		doc: doc
	}
}

// DataCandidate is the DATA reading's answer for one input: whether the
// document has a data reading at all (`ok`), the lossless CX emitter's text
// for it, and whether that reading carries a comment.
//
// It is a struct returned by a function rather than three `mut`s assigned
// inside an `if doc := parse(input)` capture, because a value written in such
// a block was measured NOT surviving to a later read in the optimized build,
// in this file (#1320).
struct DataCandidate {
	ok              bool
	doc             Document
	text            string
	carries_comment bool
}

fn data_candidate_of(input string) DataCandidate {
	sw_parse := time.new_stopwatch()
	doc := parse(input) or { return DataCandidate{} }
	fmt_prof('data_parse', sw_parse)
	sw_emit := time.new_stopwatch()
	text := emit_cx(doc)
	fmt_prof('data_emit', sw_emit)
	sw_comments := time.new_stopwatch()
	carries := doc_carries_comment(doc)
	fmt_prof('data_comment_scan', sw_comments)
	// The tree is NOT kept (cx-private#1917/#1925, the loop's fmt 8k peak): a
	// candidate rides the whole lane, and its tree held ~40 MB of the 8k-record
	// bench live through three more program parses — the cycle that met them
	// marked 184 MB and set a 389 MB goal (peak 400 MB). The §1 guard re-reads
	// `src` instead (fmt_src_reading), one data parse when the guard runs.
	return DataCandidate{
		ok:              true
		text:            text
		carries_comment: carries
	}
}

// AstDiff localizes the first node on which two data readings disagree.
struct AstDiff {
	path  string
	left  string
	right string
}

pub fn fmt_source(input string) !string {
	return fmt_source_outcome(input)!.text
}

// fmt_source_outcome is `fmt_source` with the verdict attached — the entry
// `cx fmt` calls, so that a refusal reaches a human. `fmt_source` stays the
// text-only entry every other caller (the LSP, the ABI, the conformance
// runner) already uses.
pub fn fmt_source_outcome(input string) !FmtOutcome {
	src := input.trim_right('\n')
	sw_lane := time.new_stopwatch()
	lane := fmt_source_lane_verdict(input)!
	fmt_stack_scrub()
	fmt_prof('lane', sw_lane)
	out := lane.text.trim_right('\n')
	// #1330 — IDEMPOTENCE IS NOW VERIFIED, NOT ASSUMED.
	//
	// `formatting.md` §7 requires `fmt(fmt(x)) == fmt(x)`, and every other
	// contract this file has is checked before a candidate is blessed — the
	// canonical text, the AST shape, the comment inventory. This one was
	// merely hoped for, and it does not always hold: the data emitter's
	// document-level text handling quotes a multi-line text run in one
	// position and re-emits it bare in another, so a file in that shape either
	// oscillates forever (#1319) or needs two passes to settle.
	//
	// A formatter that is not a function to a fixed point cannot back a
	// canonical-format gate, and an unstable output is worse than no output:
	// the LSP rewrites the file on every save. So the property is verified
	// here, at the single public entry, and a candidate that is not its own
	// fixed point fails closed to the SOURCE — the same answer every other
	// unverifiable case gets. Unchanged text is trivially a fixed point.
	//
	// The re-run calls `fmt_source_lane`, not `fmt_source`, so it costs exactly
	// one extra pass and cannot recurse — the lane never re-enters this entry
	// point. A lane error on the candidate is not a verdict on the candidate,
	// so it keeps the formatted output rather than discarding it.
	//
	// #1348 — THE COMPARISON HAS TO BE LIKE FOR LIKE. `out` is right-trimmed
	// on the line above; `input` is not. So a file ending in `\n` — which is
	// every file — could never satisfy `out == input`, and the verification
	// ran on every invocation including ones where `cx fmt` changed nothing.
	// "Unchanged text is trivially a fixed point", three lines up, was true
	// and the guard could not see it.
	//
	// Measured on 711 KB of identical content differing by one trailing byte:
	// 4.30 s user / 363 MB with the check skipped, 7.28 s / 464 MB with it
	// running. 41% of `cx fmt`, on every file, verifying a property already
	// known to hold.
	//
	// RULED: 1391-a — the §7 answer is no longer silent either, and the
	// verdict is computed in a plain function rather than carried out of an
	// `if x := …` capture: a `mut` assigned inside one of those blocks was
	// measured NOT surviving to a later read in the optimized build, in this
	// very file, while #1320 landed.
	//
	// #1433 — THE OUTPUT IS PARSED ONCE, FOR BOTH GUARDS. The fixed-point check
	// and the §1 tree guard below each used to parse `out` for themselves, and
	// the fixed-point check parsed it twice more inside the lane it re-ran. One
	// reading is computed here and handed to both; the ORDER of the two guards
	// is unchanged, so a candidate that fails both still reports CXER0301.
	//
	// It is computed only when the formatter actually changed something:
	// `out == src` is trivially its own fixed point AND trivially the same
	// tree, which is the condition both guards already tested for themselves
	// (#1348 for the first, `if out != src` for the second).
	if !fmt_needs_idempotence_check(out, input) {
		return FmtOutcome{
			text:    out
			refusal: lane.refusal
		}
	}
	sw_out_read := time.new_stopwatch()
	out_read := fmt_data_reading(out)
	fmt_prof('tree_parse_out', sw_out_read)
	if !fmt_is_own_fixed_point(out, lane, out_read) {
		return FmtOutcome{
			text:    src
			refusal: FmtRefusal{
				code:    fmt_err_declined
				message: 'cx fmt: declined (${fmt_err_declined}) — the canonical form is not its own fixed point (formatting.md §7); the source is unchanged'
			}
		}
	}
	// RULED: 1384-a — THE §1 TREE GUARD, beside #1330's §7 idempotence guard
	// and at the same single public entry.
	//
	// #1330 verifies that the candidate is a fixed POINT; this verifies that
	// it is the SAME TREE. The two are independent — a formatter can be
	// perfectly stable and still be wrong once — and #1384 is exactly that
	// shape: `[p ab:c &#169;]` and `[p abc. &#169;]` each formatted to a
	// stable output whose data reading had gained a space or lost a node, at
	// exit 0, with every existing guard satisfied.
	//
	// THE SUBJECT IS THE NODE TREE, NOT THE CANONICAL DATA TEXT, and the
	// distinction is the whole of the measurement #1384's proposed-ruling
	// comment reported. §1's sentence is about the tree ("same tree in, same
	// tree out"); §2 GRANTS the formatter quoting, layout and atom/number
	// rendering. A canonical-TEXT oracle makes `'s'` differ from `s` and
	// `1_000` differ from `1000` — neither a difference in the tree, both a
	// difference in the text — and swept over this checkout it silenced
	// `cx fmt` on 70 of 152 `.cx` sources. The AST-JSON projection is the
	// tree view: it renders an attribute's TYPED value (`1_000` and `1000`
	// are both the int 1000) and never the token that spelled it.
	//
	// Conditioned on the input HAVING a data reading: a document that does
	// not parse as data has no data tree to preserve and takes the program
	// lane untouched, exactly as before.
	//
	// The left-hand tree is `parse(src)` (#1433 reused the lane's own
	// `parse(input)`; it is no longer kept, cx-private#1917/#1925 — see
	// data_candidate_of).
	if changed := fmt_tree_changed_read(fmt_src_reading(src, lane), out_read) {
		return FmtOutcome{
			text:    src
			refusal: FmtRefusal{
				code:    fmt_err_tree_changed
				message: changed
			}
		}
	}
	return FmtOutcome{
		text:    out
		refusal: lane.refusal
	}
}

// fmt_data_source_outcome — `cx fmt --data FILE` (RULED: 1451-b,
// cx-core-data#43). The AUTHOR declares the grammar: the file is a data
// document, and its canonical form is the DATA emitter's, under 1451-a's two
// tests, sufficient by construction once the reading is declared — the §1
// node tree is unchanged, and every comment is carried back. A resolved
// character reference DECLINES (#1340 item 1): `&#169;` would come back as
// the character it names, a spelling the author did not write. Without the
// flag the program lane stays the default (fmt_source_outcome).
pub fn fmt_data_source_outcome(input string) !FmtOutcome {
	src := input.trim_right('\n')
	if input.contains('&#') {
		return FmtOutcome{
			text:    src
			refusal: FmtRefusal{
				code:    fmt_err_declined
				message: 'cx fmt: declined (${fmt_err_declined}) — --data: the document carries a character reference (&#…;), which the data emitter resolves to the character it names (#1340); the source is unchanged'
			}
		}
	}
	lane := data_fmt_comment_safe(input)!
	if refusal := lane.refusal {
		return FmtOutcome{
			text:    src
			refusal: refusal
		}
	}
	out := lane.text.trim_right('\n')
	if changed := fmt_tree_changed(src, out) {
		return FmtOutcome{
			text:    src
			refusal: FmtRefusal{
				code:    fmt_err_tree_changed
				message: changed
			}
		}
	}
	again := cx_text_fmt(out + '\n') or { out }
	if again.trim_right('\n') != out {
		return FmtOutcome{
			text:    src
			refusal: FmtRefusal{
				code:    fmt_err_declined
				message: 'cx fmt: declined (${fmt_err_declined}) — --data: the canonical form is not its own fixed point (formatting.md §7); the source is unchanged'
			}
		}
	}
	return FmtOutcome{
		text: out
	}
}

// fmt_src_reading is the INPUT's data reading for the §1 guard: a parse of
// `src`. The lane's own `parse(input)` is not kept for it — a tree held across
// the lane's program parses put the 8k-record bench at a 400 MB peak (see
// data_candidate_of); one more parse here costs ~60 ms of that bench.
fn fmt_src_reading(src string, lane FmtLane) FmtReading {
	sw := time.new_stopwatch()
	r := fmt_data_reading(src)
	fmt_prof('tree_parse_src', sw)
	return r
}

// fmt_is_own_fixed_point answers §7 for one candidate: does re-formatting it
// settle on itself? A lane ERROR on the candidate is not a verdict on the
// candidate, so it counts as settled — the behavior #1330 shipped.
//
// #1433 — AND IT IS SETTLED BY THE LANE'S CERTIFICATE WHEN THERE IS ONE.
//
// The full re-run is a whole second lane: three program parses, three
// canonical program images, three fingerprints, a layout, a data parse and a
// data emit, over bytes the first lane had just produced. On the 8k-record
// bench document it was 45% of `cx fmt`. Nearly all of it re-derives values
// the first lane has already verified equal to ones it holds, so the lane
// hands up a FmtFixedPoint naming the one comparison that is still open, and
// redeeming it costs one data emit over a parse the §1 guard pays for anyway.
//
// The certificate only ever PROVES the property. When there is none — the
// comment lane, a document with no data reading — or when the comparison it
// names does not hold, the full re-run happens exactly as before, so no
// verdict can change: what was declined for not settling is still declined.
// A trailing newline is not part of any of these comparisons: `out` is
// right-trimmed at the entry, `fmt_source_lane`'s answer is right-trimmed
// here, and the certificate's echo is compared right-trimmed too.
fn fmt_is_own_fixed_point(out string, lane FmtLane, out_read FmtReading) bool {
	if fmt_certificate_holds(lane, out_read) {
		return true
	}
	sw := time.new_stopwatch()
	settled := fmt_source_lane(out) or { return true }
	fmt_prof('fixed_point', sw)
	return settled.trim_right('\n') == out
}

// fmt_certificate_holds redeems the lane's §7 certificate against the OUTPUT's
// data reading — the one the §1 guard parses anyway. One data emit, and the
// comparison the certificate names.
fn fmt_certificate_holds(lane FmtLane, out_read FmtReading) bool {
	if !lane.fp.ok || !out_read.ok {
		return false
	}
	if lane.fp.comment_free && doc_carries_comment(out_read.doc) {
		return false
	}
	sw := time.new_stopwatch()
	echo := emit_cx(out_read.doc)
	fmt_prof('fixed_point_echo', sw)
	return echo.trim_right('\n') == lane.fp.echo.trim_right('\n')
}

// ── The §1 comparison (RULED: 1384-a) ───────────────────────────────────────
//
// THE SUBJECT IS THE NODE TREE, AND §2's PRESENTATION AXES ARE FACTORED OUT.
// The decision names what is compared — "node kinds, node order, text values
// after entity decoding, and each attribute's typed value" — and names what a
// formatter is GRANTED: scalar spelling and quoting. `fmt_tree_image` is that
// list made executable, and each thing it drops was MEASURED, over all 189
// readable `.cx` sources in this checkout, against the dev binary at
// 469ec08e7. The raw AST-JSON projection refuses 103 of them; the projection
// below refuses 14, and it still refuses BOTH of #1384's shapes. The three
// steps, in the order they were measured:
//
//   103 → 39  WHITESPACE inside a text value is collapsed to one space and
//             trimmed, and a text node that normalizes to nothing is dropped.
//             Whitespace is §2's first axis; without this every reflow is a
//             refusal, which is the 70-of-152 outcome the decision rejects.
//             It does NOT hide #1384 defect 1: `ab:c ©` and `ab :c ©` differ
//             under collapse, because the space was inserted INSIDE the run.
//    39 → 21  A PI's RAW PAYLOAD is not compared. The data reading carries a
//             program directive's unread body as an opaque `data` string —
//             which IS the program source — so comparing it compares fmt's
//             output bytes against its input bytes, the vacuous probe. The
//             node's kind, target and ORDER are still compared, and the
//             program lane's own three guards (canonical text, shape, comment
//             inventory) are what verify that payload.
//    21 → 14  A Text node and a string SCALAR with the same value are one
//             node. Bare-versus-quoted is the same axis as `'` versus `"`,
//             which the decision names as granted outright; what is not
//             granted is a change in the NUMBER of nodes or in their content,
//             and that is what both #1384 defects are — `[p 'abc.' &#169;]`
//             is still refused, because one text node became two.
//    14 → 12  The decision's OWN two examples of a granted spelling — `1_000`
//             versus `1000` and `"s"` versus `'s'` — are folded inside a text
//             VALUE too, not only on a scalar node. They have to be: the data
//             reading does not always see an attribute where the program
//             reading does. `[note::string b=1_000 "s"]` reads as an element
//             with dataType `string` and the TEXT children `b=1_000` and `s`,
//             so the program lane's canonical `b=1000` is a text change, and
//             `program_emit_head_ascription_test.v` — green before this work —
//             is exactly that document. The ruling says in as many words that
//             neither spelling "is a difference in the tree"; this is where it
//             has to be applied. Both #1384 shapes are untouched by the fold.
//
// Those three steps were measured over the 189 sources both readers can read,
// which EXCLUDES `fixtures/bench/`. Re-measured through `fmt-sweep-gate` on
// the shipped binary over the whole 297-file corpus, bench included, the
// projection refuses 17 — the same 14 plus all three `fixtures/bench/*.cx`,
// which carry #1384's own defect class in a third shape (`[tags :string[] …]`
// shipping as `[tags :string [] …]`, a space inserted into a text run at a
// `[` boundary the run rule cannot cross). 17 is the number the Makefile pins
// as `FMT_SWEEP_MAX_TREE_REFUSED`, with every file and class named beside it.
//
// The ones that remain are REAL §1 violations and now fail closed loudly, each
// named with its node path in `fmt-sweep-gate`'s log. They are four classes,
// none of them #1384's and none of them fixed here: an interior comment the
// formatter re-orders PAST the node it documents (7), an attribute written
// AFTER body text that the program lane hoists to the head (2), and program
// surface the data reading can only carry as TEXT — a CXPath `/@a` step
// re-spelled `@a` (2) and a quote flip inside a `(…)` sequence the data
// grammar cannot read (2). Each wants its own issue; the Makefile names the
// files beside `FMT_SWEEP_MAX_TREE_REFUSED`.
//
// #1433 — the two readings are PARAMETERS now. `fmt_tree_changed` stays as the
// text-in entry the guard tests drive; the public formatter calls
// `fmt_tree_changed_read` with the readings it already holds. Nothing about
// WHAT is compared moves: same two node trees, same image, same first
// difference, same short circuit on an input with no data reading.
fn fmt_tree_changed(src string, out string) ?string {
	sw_src := time.new_stopwatch()
	src_read := fmt_data_reading(src)
	fmt_prof('tree_parse_src', sw_src)
	if !src_read.ok {
		return none
	}
	sw_out := time.new_stopwatch()
	out_read := fmt_data_reading(out)
	fmt_prof('tree_parse_out', sw_out)
	return fmt_tree_changed_read(src_read, out_read)
}

fn fmt_tree_changed_read(src_read FmtReading, out_read FmtReading) ?string {
	if !src_read.ok {
		return none
	}
	if !out_read.ok {
		return 'cx fmt: refused (${fmt_err_tree_changed}) — the input has a data reading and the formatted output does not: ${fmt_one_line(out_read.err)}; the source is unchanged'
	}
	sw_img := time.new_stopwatch()
	same := fmt_tree_image_doc(src_read.doc) == fmt_tree_image_doc(out_read.doc)
	fmt_prof('tree_image', sw_img)
	if same {
		return none
	}
	d := ast_first_difference(src_read.doc, out_read.doc)
	return 'cx fmt: refused (${fmt_err_tree_changed}) — formatting.md §1: the node tree changed at ${d.path}: input ${d.left} → output ${d.right}; the source is unchanged'
}

// fmt_text_image is the §1 image of one TEXT VALUE: `fmt_ws` plus the two
// spellings the decision names as granted outright, folded inside the text as
// well as on a scalar node — the quote character, and the digit-group `_` of
// an underscored integer. See the 14 → 12 step in the header above for why
// they cannot be applied only where the data reading happens to have made an
// attribute.
fn fmt_text_image(s string) string {
	return fmt_attr_steps(fmt_digits(fmt_quotes(fmt_ws(s))))
}

// fmt_attr_steps folds a binding path's `/@name` to `@name` — the XPath 3.1
// attribute-axis short form and the binding attribute step are ONE step
// (grammar [135a]), and the program emitter writes `@name`. In a call body
// the DATA reading sees the path as text, so without this fold
// `[$f $u/@email]` → `[$f $u@email]` read as a changed tree and the whole
// file was refused (examples/code-tour.cx: fmt-sweep-gate). A third granted
// spelling beside the quote and the digit group (RULED: STREAM-1).
fn fmt_attr_steps(s string) string {
	if !s.contains('/@') {
		return s
	}
	mut b := strings.new_builder(s.len)
	for i := 0; i < s.len; i++ {
		if s[i] == `/` && i + 1 < s.len && s[i + 1] == `@` && i > 0
			&& (s[i - 1].is_letter() || s[i - 1].is_digit() || s[i - 1] in [u8(`_`), `-`, `]`, `)`]) {
			continue
		}
		b.write_u8(s[i])
	}
	return b.str()
}

// fmt_quotes folds `"` to `'`: `canonical.md` [L30] makes `'…'` the canonical
// quote, and the ruling names `'s'` and `"s"` as ONE string.
fn fmt_quotes(s string) string {
	return s.replace('"', "'")
}

// fmt_digits drops a `_` that stands BETWEEN two digits — the underscored
// integer the ruling names as one number with `1000`. A `_` anywhere else is
// an ordinary character (an identifier, a file name) and is kept.
fn fmt_digits(s string) string {
	if !s.contains('_') {
		return s
	}
	mut b := strings.new_builder(s.len)
	for i, c in s {
		if c == `_` && i > 0 && i + 1 < s.len && s[i - 1].is_digit() && s[i + 1].is_digit() {
			continue
		}
		b.write_u8(c)
	}
	return b.str()
}

// fmt_ws collapses every run of whitespace in a text value to one space and
// trims the ends — §2's whitespace axis, applied to the comparison rather
// than to the document.
fn fmt_ws(s string) string {
	mut b := strings.new_builder(s.len)
	mut in_ws := false
	for c in s {
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			in_ws = true
			continue
		}
		if in_ws && b.len > 0 {
			b.write_u8(` `)
		}
		in_ws = false
		b.write_u8(c)
	}
	return b.str()
}

// fmt_text_value returns the node's text value when it is one of the two
// node kinds §1 compares as text — a Text node, or a string Scalar — and
// none otherwise.
fn fmt_text_value(n Node) ?string {
	if n.kind() == .text_node {
		return n.text_node().value
	}
	if n.kind() == .scalar_node {
		sn := n.scalar_node()
		if sn.data_type == .string_type {
			return scalar_value_str(sn.value)
		}
	}
	return none
}

// fmt_tree_items drops the nodes that carry no tree: a text node whose whole
// value is whitespace is layout, not content.
fn fmt_tree_items(items []Node) []Node {
	mut out := []Node{cap: items.len}
	for it in items {
		if v := fmt_text_value(it) {
			if fmt_ws(v) == '' {
				continue
			}
		}
		out << it
	}
	return out
}

fn fmt_tree_image_doc(doc Document) string {
	return 'DOC(${fmt_tree_images(doc.prolog)}|${fmt_tree_images(doc.elements)})'
}

fn fmt_tree_images(items []Node) string {
	kept := fmt_tree_items(items)
	mut parts := []string{cap: kept.len}
	for k in kept {
		parts << fmt_tree_image(k)
	}
	return parts.join(',')
}

fn fmt_tree_image(n Node) string {
	if v := fmt_text_value(n) {
		return 'T(${fmt_text_image(v)})'
	}
	return match n.kind() {
		.element {
			e := n.element()
			'E(${e.name}${json_attrs(e.attrs)}[${fmt_tree_images(e.items)}])'
		}
		.lazy_record {
			e := n.lazy_record().force_or_panic()
			'E(${e.name}${json_attrs(e.attrs)}[${fmt_tree_images(e.items)}])'
		}
		.native_held {
			fmt_tree_image(n.force_held())
		}
		.comment_node {
			'C(${fmt_text_image(n.comment_node().value)})'
		}
		.pi_node {
			// The payload is the PROGRAM source; see the header above.
			'P(${n.pi_node().target})'
		}
		.eval_directive_node {
			ed := n.eval_directive_node()
			'D(${ed.name}${json_attrs(ed.attrs)}[${fmt_tree_images(ed.items)}])'
		}
		.sequence_node {
			'SEQ[${fmt_tree_images(n.sequence_node().items)}]'
		}
		.array_node {
			'ARR[${fmt_tree_images(n.array_node().items)}]'
		}
		.block_content_node {
			'BLK[${fmt_tree_images(n.block_content_node().items)}]'
		}
		.map_node {
			// RULED: FMT-3, 1384-a — a map is walked like every other
			// container, so a program directive written as an entry's value
			// (`{name: [?else $m@source "none"]}`) is imaged by its target as
			// it is anywhere else in the tree, and its payload — program
			// source — is left to the program lane's guards. A map was
			// compared as raw JSON before, which held the PI's payload BYTES
			// and refused the canonical quote (stdlib_docs_check.cx,
			// primer_examples.cx; fmt-076). Each entry's key, key type and
			// declared kind are compared exactly, and a scalar or text value
			// as exactly as the JSON image compared it; only a nested
			// structure takes the tree image.
			mut ents := []string{cap: n.map_node().len()}
			for entry in n.map_node().entries() {
				key := json_str(scalar_value_str(entry.key_value))
				kt := entry.key_kind()
				val := if entry.decl_kind() != '' {
					'DECL(${entry.decl_kind()})'
				} else if entry.value.kind() in [.scalar_node, .text_node] {
					json_node(entry.value)
				} else {
					fmt_tree_image(entry.value)
				}
				ents << '${key}:${kt}=${val}'
			}
			'MAP{${ents.join(',')}}'
		}
		else {
			json_node(n)
		}
	}
}

// ast_first_difference walks two data readings in parallel and names the
// first node they disagree on, under exactly the image the comparison uses.
// It is only ever reached on the refusal path, so it may be as thorough as it
// likes.
fn ast_first_difference(a Document, b Document) AstDiff {
	if d := ast_diff_nodes(a.prolog, b.prolog, '/prolog') {
		return d
	}
	if d := ast_diff_nodes(a.elements, b.elements, '') {
		return d
	}
	return AstDiff{
		path:  '/'
		left:  fmt_clip(fmt_tree_image_doc(a))
		right: fmt_clip(fmt_tree_image_doc(b))
	}
}

fn ast_diff_nodes(a []Node, b []Node, base string) ?AstDiff {
	ka := fmt_tree_items(a)
	kb := fmt_tree_items(b)
	n_common := if ka.len < kb.len { ka.len } else { kb.len }
	for i in 0 .. n_common {
		if d := ast_diff_node(ka[i], kb[i], '${base}/${ast_step_name(ka[i])}[${i + 1}]') {
			return d
		}
	}
	if ka.len != kb.len {
		return AstDiff{
			path:  '${base}/*[${n_common + 1}]'
			left:  if ka.len > n_common { fmt_clip(fmt_tree_image(ka[n_common])) } else { '(absent)' }
			right: if kb.len > n_common { fmt_clip(fmt_tree_image(kb[n_common])) } else { '(absent)' }
		}
	}
	return none
}

fn ast_diff_node(a Node, b Node, path string) ?AstDiff {
	la := fmt_tree_image(a)
	lb := fmt_tree_image(b)
	if la == lb {
		return none
	}
	// Descend while the two nodes still agree on what they ARE, so the path
	// names the deepest node that actually moved rather than the document.
	if a.kind() == .element && b.kind() == .element {
		ea := a.element()
		eb := b.element()
		if ea.name == eb.name {
			if json_attrs(ea.attrs) != json_attrs(eb.attrs) {
				return ast_diff_attrs(ea.attrs, eb.attrs, path)
			}
			if d := ast_diff_nodes(ea.items, eb.items, path) {
				return d
			}
		}
	}
	if a.kind() == .eval_directive_node && b.kind() == .eval_directive_node {
		da := a.eval_directive_node()
		db := b.eval_directive_node()
		if da.name == db.name {
			if json_attrs(da.attrs) != json_attrs(db.attrs) {
				return ast_diff_attrs(da.attrs, db.attrs, path)
			}
			if d := ast_diff_nodes(da.items, db.items, path) {
				return d
			}
		}
	}
	return AstDiff{
		path:  path
		left:  fmt_clip(la)
		right: fmt_clip(lb)
	}
}

fn ast_diff_attrs(a []Attribute, b []Attribute, path string) AstDiff {
	n_common := if a.len < b.len { a.len } else { b.len }
	for i in 0 .. n_common {
		if json_attr(a[i]) != json_attr(b[i]) {
			return AstDiff{
				path:  '${path}/@${a[i].name}'
				left:  fmt_clip(json_attr(a[i]))
				right: fmt_clip(json_attr(b[i]))
			}
		}
	}
	return AstDiff{
		path:  '${path}/@*[${n_common + 1}]'
		left:  if a.len > n_common { fmt_clip(json_attr(a[n_common])) } else { '(absent)' }
		right: if b.len > n_common { fmt_clip(json_attr(b[n_common])) } else { '(absent)' }
	}
}

// ast_step_name spells one step of the diff path: an element by its name,
// every other node by its CXDM kind.
fn ast_step_name(n Node) string {
	if n.kind() == .element {
		return n.element_head().name
	}
	return n.kind().name()
}

// fmt_one_line flattens a diagnostic to ONE line — the refusal surface is one
// stderr line, and an embedded newline would silently make it two.
fn fmt_one_line(s string) string {
	return s.replace('\n', ' ').replace('\r', ' ').replace('\t', ' ')
}

// fmt_clip is fmt_one_line plus a length bound, so one runaway text run
// cannot turn the refusal line into a page.
fn fmt_clip(s string) string {
	flat := fmt_one_line(s)
	if flat.len <= 160 {
		return flat
	}
	// Sliced by RUNE, not by byte: a diagnostic that cuts a multi-byte
	// character in half is not a diagnostic.
	rs := flat.runes()
	if rs.len <= 160 {
		return flat
	}
	return rs[..160].string() + '…'
}

// fmt_needs_idempotence_check answers whether §7's `fmt(fmt(x)) == fmt(x)`
// still has to be VERIFIED for this candidate, given the source it came from.
//
// It does not when the formatter changed nothing: unchanged text is trivially
// its own fixed point. The comparison is against the right-TRIMMED source
// because that is the form `fmt_source` returns — comparing a trimmed
// candidate against an untrimmed source made the answer "yes" for every
// newline-terminated file, which is every file (#1348).
//
// #1433 — it gates the §1 TREE guard too, and always did: that guard's own
// condition was `out != src`, which is this predicate spelled inline. Text the
// formatter did not change re-parses to the tree it was parsed from, so both
// guards have the same trivial case, and naming it once means the output is
// not parsed at all on the no-op path.
//
// Named rather than inlined so the decision can be pinned by a unit test
// instead of by a timing measurement, which is the only other way to observe
// which path a run took.
fn fmt_needs_idempotence_check(out string, input string) bool {
	return out != input.trim_right('\n')
}

// fmt_source_lane is the TEXT-only view of the lane selection, used by the
// §7 idempotence re-run (which asks only whether the candidate settles).
fn fmt_source_lane(input string) !string {
	return fmt_source_lane_verdict(input)!.text
}

// fmt_source_lane_verdict is fmt_source's lane selection. It may return
// terminated text (the fail-closed lanes return the source verbatim);
// fmt_source owns the termination contract for all of them.
//
// RULED: 1391-a — every lane that hands the source back now says WHY. The
// refusal rides beside the text rather than replacing it, because the
// fail-closed answer is still the right TEXT to give a caller; what was
// missing was any way for a human, or a census, to tell it from a file that
// was already canonical.
fn fmt_source_lane_verdict(input string) !FmtLane {
	// #1320 — the PROGRAM reading's comment inventory. The fail-closed guard
	// below used to consult the DATA reading alone, and the two do not agree:
	// the data reader did not report a comment TRAILING the last form on its
	// line, so `carries_comment` was false, the program lane ran, and
	// `program_node_to_source` — which has no comments — silently DELETED it.
	// Measured on the prod binary at f798b7a7a, before any of this work:
	// `[?let [= $n 1] $n]  # note` formatted to `[?let [= $n 1] $n]`. That is
	// exactly the data loss #967's guard exists to prevent, reached through a
	// reading it did not check. The guard now takes the UNION of both
	// readings, so a comment either reader can see keeps the file protected.
	// cx-private#1914 — ONE PROGRAM TREE AT A TIME. Every fact this lane
	// reads off the input's program tree is taken in fmt_src_read, whose
	// frame holds the tree; it is garbage once those facts are in hand. The
	// lane used to keep it — and the data candidate's tree, and the faithful
	// lane's two — live together: `cx fmt` on a 1.38 MB, 8,000-record
	// document marked 290 MB (four program trees at ~70 MB and a data tree),
	// peaked at 605-768 MB and paid ~110 ms for each collection that landed
	// on that set. Each tree now lives in its own frame (fmt_src_read,
	// fmt_data_candidate_holds, fmt_canon_read); a refusal that has to NAME a
	// form re-parses on the refusal path (fmt_first_form_locus_of,
	// fmt_form_locus_of), which is where the cost belongs.
	src := fmt_src_read(input) or {
		// Not a program under this reading. Unambiguous PROGRAM intent stays
		// fail-loud — the #11 eval-boundary rule, mirrored here at the fmt
		// boundary (#391; before this, `cx fmt` silently reformatted a broken
		// program as a data document whenever it happened to parse as data,
		// while `cx run` on the same bytes failed loud): a failure after the
		// parser committed to a program construct, or a data reading that
		// carries a REGISTERED `[?directive]`. Unlike eval, the
		// `unknown_directive` flag does NOT gate the fmt fallback: an
		// unregistered `[?name]` is how every data-layer prolog decl reads to
		// the program parser (`[?cx version=…]`, custom PIs), and losslessly
		// formatting such a document as data is exactly fmt's job — eval
		// fails loud there because *evaluating* one as self-echoing data
		// would bury the diagnostic. Everything else is pure data.
		no_data_fallback := if err is ParseError {
			err.program_committed
		} else {
			false
		}
		if no_data_fallback || data_reading_has_program_directive(input) {
			return err
		}
		return data_fmt_comment_safe(input)!
	}
	// the source's reading is built: no word of its frames may survive into
	// the next callee's (fmt_stack_scrub)
	fmt_stack_scrub()
	cf_src := src.cf_src
	shape_src := src.shape_src
	src_comments := src.comments
	// RULED: 1391-a — DOES THIS DOCUMENT HAVE A DATA READING AT ALL?
	//
	// The data candidate below used to be seeded with the SOURCE and
	// overwritten only when the data parse succeeded, so a document with NO
	// data reading reached the acceptance test comparing the input against
	// ITSELF — canonical text equal, shape equal, comments equal, by
	// construction — and was blessed as "the data format preserved meaning".
	// The lane returned the source verbatim at exit 0 and never reached the
	// program lane that would have formatted it.
	//
	// That vacuous self-comparison IS #1391: `[x total=[* 2 3]]`,
	// `[$array:first ('a','b')]`, `[x m={a: 1}]` — a bracketed or collection
	// value in ARGUMENT or ATTRIBUTE position is program surface the DATA
	// grammar cannot read, so the data parse fails, so the bless was
	// tautological. The same construct as a CHILD (`[x [* 2 3]]`) or in a
	// `[?let]` binding parses as data and formatted all along, which is why
	// the census read as stubborn legacy files rather than as one hole:
	// position, not construct.
	//
	// The flag is computed in a plain FUNCTION (`data_candidate_of`) and not
	// as a `mut` assigned inside the `if doc := parse(input)` capture the
	// candidate used to be built in. A `mut` written in such a block was
	// measured NOT reaching a later read in the optimized build — in this
	// file, while #1320 landed, and the bug vanished when a print observed
	// it. Here that miss would read as "no data reading" on every file and
	// send the whole corpus down the program lane, so the shape is not one to
	// re-use on trust.
	dc := src.dc
	have_data := dc.ok
	d := if dc.ok { dc.text } else { input }
	carries_comment := dc.carries_comment
	holds := fmt_data_candidate_holds(d, have_data, src)
	fmt_stack_scrub()
	if holds {
		return FmtLane{
			text:     d
			src_cand: dc
			fp:       FmtFixedPoint{
				ok:   true
				echo: d
			}
		} // data format preserved meaning AND comments
	}
	// The data formatter would change the program's meaning → format faithfully.
	//
	// #967 / R-A7 — but the faithful PROGRAM lane is not lossless, and
	// `cx fmt` is specified as the LOSSLESS canonical formatter (cli.md:107 /
	// :209; canonical.md §1.2 makes comments exactly what separates lossless
	// from strict canonical). `parse_program` discards CommentNode
	// outright, so `program_node_to_source` has nothing to re-emit and the
	// lane returns a canonical program text with every comment DELETED —
	// silent user data loss in the command the LSP calls on save.
	//
	// The lossless CX emitter the data lane uses is therefore the ONLY lane
	// that ever emits a comment-bearing document; when its output has just
	// been shown to change this file's meaning, there is no lossless
	// canonical form to emit, so fmt fails closed on the SOURCE — the same
	// answer faithful_program_fmt gives when it cannot verify a round trip.
	// Unchanged text is lossless, re-parses, and is a fixed point; a
	// comment-stripped canonicalization is none of those. Comment-free
	// sources are untouched by this branch and keep the program lane.
	if carries_comment || src_comments.len > 0 {
		// #1320 — the program lane can now re-emit the comments it used to
		// have to decline over. The candidate is verified the same way the
		// comment-free lane is (canonical text + shape), PLUS a direct
		// comparison of the comment inventories: neither of the other two
		// checks is comment-sensitive — by design, since a comment change is
		// not a meaning change — so only this one can catch a dropped or
		// reordered comment. Anything short of all three fails closed to the
		// source, exactly as before.
		//
		// A comment inside a `[?def]` IS in the program comment list (the
		// lexer records every comment it skips, and the module-directive
		// span is tokenized through), at depth ≥ 1; the layout places it
		// like any other interior comment, with the body's spans rebased to
		// file offsets (#1058 T1.9, RULED 1058-T1.9-a). A def body is NOT
		// copied verbatim — it is re-parsed and re-emitted — which is why
		// the inventory comparison below is the guard that matters: a
		// comment the layout could not place makes program_source_with_
		// comments return an error naming it, and the whole file stays unchanged.
		if cand := program_source_with_comments(input) {
			if cand_prog := parse_program(cand) {
				same_canon := program_node_to_source(cand_prog.body) == cf_src
				same_shape := prog_shape_of(cand_prog) == shape_src
				// Hoisted deliberately: folded into the `&&` chain as an
				// inline `.map()` this comparison did not evaluate the same
				// way, and the lane silently took the comment-dropping exit.
				same_comments := program_comment_texts(cand) == src_comments
				if same_canon && same_shape && same_comments {
					return FmtLane{
						text:     cand
						src_cand: dc
					}
				}
			}
		}
		// RULED: 1391-a — the REASON is recomputed in a function on the
		// refusal path rather than carried out of the capture above. A `mut`
		// written inside an `if x := …` block was measured not surviving to a
		// later read in the optimized build, in this file (#1320), and a
		// refusal whose reason silently reverted to the default would be a
		// diagnostic that names the wrong thing — which is the whole of what
		// this ruling adds.
		return FmtLane{
			text:    input
			refusal: FmtRefusal{
				code:    fmt_err_declined
				message: 'cx fmt: declined (${fmt_err_declined}) — ${fmt_comment_lane_why(input, cf_src,
					shape_src, src_comments)}; ${src.comment_locus}; the source is unchanged'
			}
		}
	}
	// #1433 — the faithful lane makes no data reading of its own, but one was
	// parsed above; carrying it forward is what keeps the §1 tree guard from
	// parsing the input a second time on this lane too, and it is also the
	// `echo` of that lane's §7 certificate (see FmtFixedPoint).
	faithful := faithful_program_fmt(input, cf_src, shape_src, dc)
	return FmtLane{
		text:     faithful.text
		refusal:  faithful.refusal
		src_cand: dc
		fp:       faithful.fp
	}
}

// FmtSrcRead is every fact fmt_source_lane_verdict reads off the INPUT's
// program tree, without the tree (cx-private#1914). `shape_strict` is the
// PROSE-1 fingerprint the data-candidate rescue compares; it is taken only
// when the input has a data reading, the rescue's first premise.
struct FmtSrcRead {
	cf_src        string
	shape_src     string
	shape_strict  string
	comments      []string
	comment_locus string
	dc            DataCandidate
}

// fmt_src_read parses the input as a program and answers what the lane needs
// from that tree. Its own frame holds the tree, so the tree is garbage when it
// returns (@[noinline]: an inlined frame would keep it live through the whole
// lane). A program parse error comes back unchanged — the caller's data
// fallback reads it (ParseError.program_committed).
@[noinline]
fn fmt_src_read(input string) !FmtSrcRead {
	sw_prog_parse := time.new_stopwatch()
	prog := parse_program(input)!
	fmt_prof('prog_parse', sw_prog_parse)
	sw_prog_emit := time.new_stopwatch()
	cf_src := program_node_to_source(prog.body)
	fmt_prof('prog_emit', sw_prog_emit)
	// #1281 — one parse serves both the canonical text and the shape; the
	// lane used to re-parse the input for the fingerprint alone.
	shape_src := prog_shape_of(prog)
	// #1320 — the PROGRAM reading's comment inventory. Every point below that
	// blesses a candidate compares against it.
	//
	// #1348 — taken from the Program already in hand, not from a second parse.
	// `program_comment_texts(src)` IS `parse_program(src)` plus a map over
	// `prog.comments`, and #1320 put the comments on `Program` precisely so
	// they would be free here. The comment this replaces said the call was
	// deliberately not "carried out of the `if prog := …` capture" — the
	// hazard there is assigning a `mut` from inside a capture, which an
	// optimized build can lose. `or { … return … }` binds `prog` in the OUTER
	// scope and assigns nothing inside a capture, so the hazard does not
	// apply. The `program_comment_texts` call at the `cand` site in
	// fmt_source_lane_verdict stays: no parsed Program is in hand there.
	comments := prog.comments.map(it.text)
	// It parses as a program. The lane tries the data formatter and checks it
	// preserved the program reading (fmt_data_candidate_holds) — at the AST
	// level, not just the emitted text (#400): the program emitter proved
	// NON-INJECTIVE once (two different ASTs, one spelling), so canonical-text
	// equality alone can bless a meaning change.
	// #1281 — ONE data parse serves the data-format candidate AND the comment
	// inventory the fail-closed branch below needs (`cx_text_fmt` and
	// `data_reading_carries_comment` each used to parse the input again). In
	// this lane the program reading already succeeded, so `cx_text_fmt`'s
	// program-intent fallback (input returned verbatim) is what a failed data
	// parse means here too.
	dc := data_candidate_of(input)
	return FmtSrcRead{
		cf_src:        cf_src
		shape_src:     shape_src
		shape_strict:  if dc.ok { prog_shape_strict_of(prog) } else { '' }
		comments:      comments
		comment_locus: fmt_comment_locus(prog)
		dc:            dc
	}
}

// fmt_data_candidate_holds answers whether the data emitter's text `d`
// preserved the input's program reading — the same canonical text, the same
// shape, the same comments and the same strict (PROSE-1) shape — parsing `d`
// in its own frame (cx-private#1914; see fmt_src_read). No data reading
// (`have_data` false) holds nothing, so `d` is not parsed then.
@[noinline]
fn fmt_data_candidate_holds(d string, have_data bool, src FmtSrcRead) bool {
	if !have_data {
		return false
	}
	sw_prog_parse_d := time.new_stopwatch()
	prog_d := parse_program(d) or { return false }
	fmt_prof('prog_parse', sw_prog_parse_d)
	sw_prog_emit_d := time.new_stopwatch()
	cf_d := program_node_to_source(prog_d.body)
	fmt_prof('prog_emit', sw_prog_emit_d)
	// #1320 — this acceptance is COMMENT-BLIND unless it is told not to
	// be. Canonical text and shape both ignore comments by design (a
	// comment change is not a meaning change), so a data format that
	// dropped one satisfied both checks and was returned as correct.
	// That is where `[?let [= $n 1] $n]  # note` lost its comment: not in
	// the program lane the #967 guard protects, but here, one branch
	// earlier, before that guard is ever consulted. The inventory has to
	// be compared explicitly at every point where a candidate is blessed.
	// #1348 — from the Program in hand, not a second parse of `d`.
	d_same_comments := prog_d.comments.map(it.text) == src.comments
	return cf_d == src.cf_src && prog_shape_of(prog_d) == src.shape_src && d_same_comments
		&& prog_shape_strict_of(prog_d) == src.shape_strict
}

// fmt_first_form_locus_of / fmt_form_locus_of are the refusal path's loci over
// SOURCE TEXT: the trees they name forms from were not kept (cx-private#1914),
// so a refusal re-parses — the only path that needs them, and a rare one.
fn fmt_first_form_locus_of(input string) string {
	prog := parse_program(input) or { return 'the source does not re-parse as a program' }
	return fmt_first_form_locus(prog)
}

fn fmt_form_locus_of(input string, cand_src string) string {
	prog := parse_program(input) or { return 'the source does not re-parse as a program' }
	cand := parse_program(cand_src) or { return fmt_first_form_locus(prog) }
	return fmt_form_locus(prog, cand)
}

// fmt_comment_lane_why re-derives WHICH of the comment-bearing lane's three
// verifications refused this file. Reached only on the refusal path, so it may
// re-run the layout; what it must not do is read a value written inside an
// `if x := …` capture block.
fn fmt_comment_lane_why(input string, cf_src string, shape_src string, src_comments []string) string {
	cand := program_source_with_comments(input) or {
		return 'the comment layout could not place every comment this file carries — ${err.msg()}'
	}
	cand_prog := parse_program(cand) or {
		return 'the comment-bearing layout does not re-parse as a program'
	}
	if program_comment_texts(cand) != src_comments {
		return 'the comment-bearing layout does not carry every comment back'
	}
	if program_node_to_source(cand_prog.body) != cf_src {
		return 'the comment-bearing layout does not re-parse to the same canonical program text'
	}
	return 'the comment-bearing layout re-parses to a different program shape'
}

// fmt_comment_locus names the construct and position the comment lane is
// most likely to be refusing over: the first INTERIOR comment (depth > 0),
// which is the class the layout can fail to place — a depth-0 comment is put
// back by interleaving and needs no layout at all (#1058 T1.9).
fn fmt_comment_locus(prog Program) string {
	for c in prog.comments {
		if c.depth > 0 {
			return 'first interior comment `${fmt_clip(c.text)}` at line ${c.pos.line}, col ${c.pos.col}'
		}
	}
	if prog.comments.len > 0 {
		c := prog.comments[0]
		return 'first comment `${fmt_clip(c.text)}` at line ${c.pos.line}, col ${c.pos.col}'
	}
	return 'the comment is one only the DATA reading sees'
}

// fmt_form_locus names the first top-level FORM whose canonical program text
// the candidate does not reproduce, with its position in the SOURCE — the
// "construct and position" a refusal owes its reader (RULED: 1391-a).
fn fmt_form_locus(prog Program, cand Program) string {
	src_forms := top_level_forms(prog)
	cand_forms := top_level_forms(cand)
	n_common := if src_forms.len < cand_forms.len { src_forms.len } else { cand_forms.len }
	for i in 0 .. n_common {
		s := program_node_to_source(src_forms[i])
		if s != program_node_to_source(cand_forms[i]) {
			p := program_node_position(src_forms[i])
			return 'first form the canonical text does not reproduce: `${fmt_clip(s)}` at line ${p.line}, col ${p.col}'
		}
	}
	if src_forms.len != cand_forms.len {
		return 'the canonical text carries ${cand_forms.len} top-level forms where the source has ${src_forms.len}'
	}
	return fmt_first_form_locus(prog)
}

// fmt_first_form_locus is the fallback locus: the document's first top-level
// form, for the refusals that have no second candidate to diff against.
fn fmt_first_form_locus(prog Program) string {
	forms := top_level_forms(prog)
	if forms.len == 0 {
		return 'the document has no top-level form'
	}
	p := program_node_position(forms[0])
	return 'from `${fmt_clip(program_node_to_source(forms[0]))}` at line ${p.line}, col ${p.col}'
}

// top_level_forms returns the program's top-level forms in source order. A
// multi-expression program is a `.block` literal (parse_program); anything
// else is a single form.
fn top_level_forms(prog Program) []ProgramNode {
	if prog.body is ProgramLiteral {
		lit := prog.body as ProgramLiteral
		if lit.kind == .block {
			return lit.items()
		}
	}
	return [prog.body]
}

// program_source_with_comments re-emits the program canonically with the
// source's COMMENTS put back, or none when it cannot do so losslessly.
//
// #1320. `parse_program` drops comments from the AST, so the program lane used
// to decline every comment-bearing file outright — 194 of 263 `.cx` files in
// this checkout, the single largest reason `cx fmt` did nothing. The comments
// now ride on `Program` (see ProgramComment), which makes this possible
// without putting trivia anywhere `program_node_to_source` can reach it.
//
// SCOPE, and it is a real boundary rather than an omission: only comments at
// bracket depth 0 — those standing BETWEEN top-level forms — can be placed by
// interleaving, because the canonical form of a form is a SINGLE LINE and an
// interior comment has no line to sit on. A file carrying even one interior
// comment returns none and the caller keeps failing closed on it, which is
// still lossless. Measured: 111 files carry only depth-0 comments, 103 carry
// at least one interior comment, and 86% of all 8,226 comments are depth 0.
// The remaining 103 need the width-bounded layout (#1058 T1.2) first, because
// a form broken across lines is what gives an interior comment somewhere to go.
fn program_source_with_comments(src string) !string {
	prog := parse_program(src)!
	if prog.comments.len == 0 {
		return error('the source carries no comment')
	}
	// #1320 WAVE 2 — an interior comment is no longer an automatic decline.
	// 1320-B drew that boundary because a form's canonical text was a SINGLE
	// LINE, so an interior comment had nowhere to sit; the width-bounded
	// layout (#1058 T1.2) creates the lines, which is the condition the
	// ruling itself named for moving it. Placement still fails closed per
	// form, so a comment the layout cannot place keeps the WHOLE FILE
	// unchanged — the boundary moved, the guarantee did not.
	//
	// The two interleaving loops below walk DEPTH-0 comments only. That was
	// implicit while any depth>0 comment returned none here; now that interior
	// comments reach the layout, the distinction has to be explicit or the
	// interleaver would emit an interior comment at top level and the layout
	// would emit it again.
	mut top := []ProgramComment{cap: prog.comments.len}
	for c in prog.comments {
		if c.depth == 0 {
			top << c
		}
	}
	forms := top_level_forms(prog)
	if forms.len == 0 {
		return error('the source has no top-level form')
	}
	// Every form must have a known position, or "before this form" is not
	// decidable and the interleave would reorder the file.
	mut starts := []int{cap: forms.len}
	for f in forms {
		p := program_node_position(f)
		if p.line == 0 {
			return error('a top-level form has no source position') // zero Position means unknown, not offset 0
		}
		starts << p.offset
	}
	mut b := strings.new_builder(1024)
	mut ci := 0
	for i, f in forms {
		next_start := if i + 1 < starts.len { starts[i + 1] } else { max_int }
		// Standalone comments that precede this form get their own lines.
		for ci < top.len && top[ci].pos.offset < starts[i] {
			b.write_string(top[ci].text)
			b.write_u8(`\n`)
			ci++
		}
		// #1058 T1.2 — each top-level form starts at column 0, so laying
		// them out independently is the whole of the layout here. The
		// candidate is verified by the caller against the canonical text,
		// the shape AND the comment inventory, exactly as the flat form was.
		//
		// #1320 wave 2 — the comments INTERIOR to this form go to the layout,
		// which puts them back at the break sites it creates. A form with
		// none takes the plain lane, so the common case is byte-identical to
		// what it was.
		mut interior := []ProgramComment{}
		for c in prog.comments {
			if c.depth > 0 && c.pos.offset > starts[i] && c.pos.offset < next_start {
				interior << c
			}
		}
		if interior.len == 0 {
			b.write_string(layout_program_source(f, fmt_program_width))
		} else {
			// an interior comment the layout could not place keeps the file
			// unchanged, and its reason names that comment (#1436)
			laid := layout_program_source_with_comments(f, fmt_program_width, interior)!
			b.write_string(laid)
		}
		// A comment that followed this form on the SAME line stays on it. A
		// trailing comment annotates the form it sits beside, so promoting it
		// to a standalone line above the NEXT form would silently re-point it.
		for ci < top.len && top[ci].pos.offset < next_start && !top[ci].own_line {
			b.write_string('  ')
			b.write_string(top[ci].text)
			ci++
		}
		b.write_u8(`\n`)
	}
	// Comments after the last form.
	for ci < top.len {
		b.write_string(top[ci].text)
		b.write_u8(`\n`)
		ci++
	}
	return b.str().trim_right('\n')
}

// program_comment_texts is the PROGRAM reading's comment inventory of `src`,
// in source order. `fmt_source_lane` compares this list between its input and
// any candidate it is about to return: equal lists is the
// lossless-for-comments guarantee, and it has to be checked directly, because
// neither the canonical text nor the shape fingerprint is comment-sensitive
// (by design — a comment change is not a meaning change), so neither of the
// existing verifications can see a dropped one.
fn program_comment_texts(src string) []string {
	prog := parse_program(src) or { return [] }
	mut out := []string{cap: prog.comments.len}
	for c in prog.comments {
		out << c.text
	}
	return out
}

// data_reading_has_program_directive reports whether the DATA reading of
// `src` carries a registered program directive — a node the data parser
// classified as an eval directive (`[?let]`, `[?for]`, `[?def]`, …) or a
// processing instruction whose target is in the program directive registry
// (`directive_names`). The eval boundary's data-fallback consults this: a
// resource whose data reading carries program directives is program-SHAPED,
// so a program-parse failure must surface loud (spec code.md, the data /
// program reading) instead of silently echoing the source back as data.
//
// String-aware by construction — a directive mentioned inside quoted prose
// parses as text content, not as a directive node, so documentation ABOUT
// directives keeps the prose fallback. `[?cx …]` config directives and
// foreign PIs (e.g. `[?xml-stylesheet …]` from an XML ingest) are NOT
// program directives and do not suppress the fallback.
//
// RULED: CR-9 (#1126) — moved here from `vcx/code/api.v` with the fmt cone
// (fmt_source's program-intent gate is one of its two callers). Ring 1 keeps
// a thin alias so the eval boundary and stdlib_diagram.v are unchanged.
pub fn data_reading_has_program_directive(src string) bool {
	doc := parse(src) or { return false }
	return document_carries_program_directive(doc)
}

// document_carries_program_directive is the same question asked of a data
// reading ALREADY in hand. `cx lint` parses the document once and then has to
// decide whether program intent is present (#1546); re-parsing a 1.5 MB corpus
// file to ask is the kind of second reading this cone exists to prevent.
pub fn document_carries_program_directive(doc Document) bool {
	for n in doc.prolog {
		if node_carries_program_directive(n) {
			return true
		}
	}
	for n in doc.elements {
		if node_carries_program_directive(n) {
			return true
		}
	}
	return false
}

// document_is_program_at_top_level asks the narrower question `cx lint` needs
// (#1546): is THIS DOCUMENT a program — does its own top level open with a
// registered `[?directive]` — as against a data document that merely CONTAINS
// one somewhere inside an element body?
//
// fmt asks the recursive question and must: it rewrites the whole file, so a
// directive anywhere is a reason not to reformat it as data. Lint's question
// is whose REFUSAL governs the document, and there the recursion is too much
// reach: `conformance/code.cxd` is a data corpus whose case bodies quote
// directives, its data reading is the right one, and its program reading
// refuses on an em-dash inside a bare-prose `[title …]` body (a reader
// divergence of its own, filed). Reporting that refusal as lint's answer would
// make `cx lint conformance/code.cxd` refuse a file nothing is wrong with.
pub fn document_is_program_at_top_level(doc Document) bool {
	for n in doc.prolog {
		if node_is_program_directive(n) {
			return true
		}
	}
	for n in doc.elements {
		if node_is_program_directive(n) {
			return true
		}
	}
	return false
}

fn node_is_program_directive(n Node) bool {
	match n.kind() {
		.eval_directive_node {
			return n.eval_directive_node().name in directive_names
		}
		.pi_node {
			return n.pi_node().target in directive_names
		}
		.document_node {
			for c in n.document_node().elements {
				if node_is_program_directive(c) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

fn node_carries_program_directive(n Node) bool {
	match n.kind() {
		.eval_directive_node {
			ed := n.eval_directive_node()
			if ed.name in directive_names {
				return true
			}
			for c in ed.items {
				if node_carries_program_directive(c) {
					return true
				}
			}
		}
		.pi_node {
			return n.pi_node().target in directive_names
		}
		.element {
			for c in n.element().items {
				if node_carries_program_directive(c) {
					return true
				}
			}
		}
		.cx_directive_node {
			for c in n.cx_directive_node().items {
				if node_carries_program_directive(c) {
					return true
				}
			}
		}
		.document_node {
			for c in n.document_node().elements {
				if node_carries_program_directive(c) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

// data_reading_carries_comment reports whether the DATA reading of `input`
// retains at least one comment node. The data reader is the authority here:
// it is the only reader in the tree that keeps comments (the program reader
// drops them at parse), and a lexical `#` scan would count hashes inside
// strings, raw blocks and table cells. A source with no data reading has no
// comment inventory to protect — the program lane is then the only lane.
fn data_reading_carries_comment(input string) bool {
	doc := parse(input) or { return false }
	return doc_carries_comment(doc)
}

fn doc_carries_comment(doc Document) bool {
	for c in doc.prolog {
		if node_carries_comment(c) {
			return true
		}
	}
	for e in doc.elements {
		if node_carries_comment(e) {
			return true
		}
	}
	return false
}

// data_fmt_comment_safe is the DATA fallback lane with the comment guard every
// other lane in this file already had.
//
// #1335 — the data reader DISCARDS a comment inside a map literal:
// `parse_map_literal` calls `skip_ws_and_line_comments` and `MapNode` has
// nowhere to hold one, so the comment is gone before the emitter ever runs and
// the canonical form silently DELETED it. `examples/vcore.cx` lost two comments
// this way, in the command the LSP runs on save.
//
// What made it invisible is that the loss erases its own evidence:
// `doc_carries_comment` reads the DATA reading, which no longer has the
// comment, so the fail-closed guard keyed on it cannot fire. And the program
// lane's interior-comment check is never reached, because this fallback runs
// precisely when `parse_program` FAILED — which is also why the inventory
// compared here is the LEXER's rather than either parser's: on this path
// `program_comment_texts` answers the empty list and can protect nothing.
//
// Lossless or decline, the #1320 rule: a candidate whose comment content
// differs from the source's fails closed to the source. The width-bounded
// layout (#1058 T1.2) is what will eventually give an interior comment a line
// to sit on; until then the whole file is a no-op, which is still lossless.
//
// THE GUARD IS INERT WHEN THERE IS NOTHING TO PROTECT, and that is load-bearing
// rather than an optimization. This lane is reached TWICE for some files: once
// on the source, and again from `fmt_source`'s §7 re-run, whose input is the
// first pass's canonical text — a PROGRAM file's canonical form can fail
// `parse_program` and land here. Declining on that second pass would hand
// `fmt_source` back its own candidate, making an unstable output look like a
// fixed point and silently weakening the #1330 idempotence check for files that
// have no comments at all. Measured while landing this: an earlier version
// declined whenever it could not lex the candidate, and four comment-free files
// (`stdlib/csv.cx`, `scripts/serve_static.cx`, two soundness fixtures) went from
// failing closed to formatting — a real behavior change with no comment
// anywhere in sight. So: no comments in the source ⇒ this lane behaves exactly
// as `cx_text_fmt` always did, and only a POSITIVELY MEASURED loss declines.
//
// RESIDUE, deliberate: when the program lexer cannot read the source at all
// there is no inventory to compare, and this keeps today's behavior. That is a
// measurement gap, not a blessing — but it is narrower than the hole it
// replaces, since a source the lexer cannot read has no inventory either way.
fn data_fmt_comment_safe(input string) !FmtLane {
	out := cx_text_fmt(input)!
	src_comments := lexical_comment_contents(input) or {
		return FmtLane{
			text: out
		}
	}
	if src_comments.len == 0 {
		return FmtLane{
			text: out
		} // nothing to lose — leave the lane exactly as it was
	}
	out_comments := lexical_comment_contents(out) or {
		return fmt_declined(input, 'the data-formatted candidate does not lex, so its comments cannot be compared',
			'the document has ${src_comments.len} comment(s)')
	}
	if src_comments != out_comments {
		return fmt_declined(input, 'the data formatter does not carry every comment back',
			fmt_comment_content_locus(src_comments, out_comments))
	}
	return FmtLane{
		text: out
	}
}

// fmt_comment_content_locus names the first comment the data lane did not
// reproduce. The data reading has no program token positions to cite, so the
// locus is the comment's ORDINAL and its content.
fn fmt_comment_content_locus(src []string, out []string) string {
	n_common := if src.len < out.len { src.len } else { out.len }
	for i in 0 .. n_common {
		if src[i] != out[i] {
			return 'comment #${i + 1} `${fmt_clip(src[i])}` became `${fmt_clip(out[i])}`'
		}
	}
	if src.len > out.len {
		return 'comment #${n_common + 1} `${fmt_clip(src[n_common])}` is missing from the candidate'
	}
	return 'the candidate carries ${out.len} comments where the source has ${src.len}'
}

// lexical_comment_contents returns the CONTENT of every comment the program
// LEXER sees, in source order, independent of whether the source parses as a
// program.
//
// Content, not spelling. The data emitter legitimately RE-SPELLS a retained
// line comment as a block comment (#825 — a line comment has no inline
// spelling, so `# text` normalizes to `[; text ]` where it must sit inline),
// and that preserves everything the author wrote. Comparing verbatim spans
// would fail closed on files that lost nothing.
fn lexical_comment_contents(src string) ?[]string {
	_, comments := tokenize_with_comments(src) or { return none }
	mut out := []string{cap: comments.len}
	for c in comments {
		out << comment_content(c.text)
	}
	return out
}

// comment_content strips a comment's introducer and, for a block comment, its
// terminator, leaving the text the author wrote.
fn comment_content(text string) string {
	t := text.trim_space()
	if t.starts_with('[;') {
		mut inner := t[2..]
		if inner.ends_with(']') {
			inner = inner[..inner.len - 1]
		}
		return inner.trim_space()
	}
	if t.starts_with('#') {
		return t[1..].trim_space()
	}
	return t
}

fn node_carries_comment(n Node) bool {
	if n.is_comment_node() {
		return true
	}
	if n.is_element() {
		for it in n.element().items {
			if node_carries_comment(it) {
				return true
			}
		}
		return false
	}
	if n.is_document_node() {
		dn := n.document_node()
		for c in dn.prolog {
			if node_carries_comment(c) {
				return true
			}
		}
		for c in dn.elements {
			if node_carries_comment(c) {
				return true
			}
		}
		return false
	}
	if n.is_eval_directive_node() {
		for it in n.eval_directive_node().items {
			if node_carries_comment(it) {
				return true
			}
		}
		return false
	}
	return false
}

// prog_shape is a position-insensitive structural fingerprint of `input`'s
// program AST. Two texts with equal shapes parse to structurally identical
// programs; unequal shapes mean a formatter output changed the meaning even
// if it re-emits the same canonical text (#400's failure mode: the retired
// `:label` colon-slot spelling was a TEXT fixed point whose reparse held
// bare atoms where the source held match clauses).
//
// #1281 — this used to be V's generated `prog.body.str()` with every
// `Position{…}` blanked by a byte scan. That debug rendering is a
// field-NAMED dump of every node (a 1.37 MB document became ~1.5 GB of
// text, twice per format), and it was the whole of `cx fmt`'s 26 s / 3.3 GB
// outlier. The writer below renders the same information — every field of
// every node kind, positions excluded — as a compact tagged stream into one
// builder. Same discriminating power, linear memory.
fn prog_shape(input string) ?string {
	prog := parse_program(input) or { return none }
	return prog_shape_of(prog)
}

// prog_shape_of is prog_shape over an already-parsed program (#1281: every
// lane that has the AST in hand fingerprints it without a second parse).
fn prog_shape_of(prog Program) string {
	sw := time.new_stopwatch()
	mut w := ShapeW{
		b: strings.new_builder(4096)
	}
	shape_node(mut w, prog.body)
	s := w.str()
	fmt_prof('shape', sw)
	return s
}

// prog_shape_strict_of is prog_shape_of that also keeps an element body's
// bare prose run apart from a quoted string (RULED: PROSE-1) — the
// data-candidate rescue's fingerprint, and no other lane's.
fn prog_shape_strict_of(prog Program) string {
	mut w := ShapeW{
		b:      strings.new_builder(4096)
		strict: true
	}
	shape_node(mut w, prog.body)
	return w.str()
}

// ShapeW is the fingerprint writer: the builder, and whether the fingerprint
// is the STRICT one.
struct ShapeW {
mut:
	b      strings.Builder
	strict bool
}

@[inline]
fn (mut w ShapeW) write_string(s string) {
	w.b.write_string(s)
}

@[inline]
fn (mut w ShapeW) write_u8(c u8) {
	w.b.write_u8(c)
}

fn (mut w ShapeW) str() string {
	return w.b.str()
}

// ── the ascription in scope for a literal (RULED 1347-a) ──────────────────
//
// `ascription_normalizes_number_spelling` reports whether a `::T` ascription
// governing a numeric literal DISCARDS that literal's source spelling, so the
// fingerprint below may hash the canonical §2.5 image instead of the raw
// token.
//
// The list is read off the PROGRAM reading's coercion table,
// `coerce_typed_scalar_text` (vcx/code/eval.v:1652) — the one place a `::T`
// body ascription turns a token into a value. Its arms split cleanly in two:
//
//   normalizing (listed here)
//     int i8 i16 i32 i64 u8 u16 u32 u64   try_coerce_int_token   — underscores stripped
//     float f16 f32 f64                   try_coerce_float_token — underscores stripped
//     decimal bigint                      try_coerce_base10_verbatim_token (#466 item 4,
//                                         "underscores stripped, type-tagged")
//     bool                                `txt == 'true'` — the token is compared, not kept
//     null                                a NullValue constant — the token is discarded
//
//   TEXT-COERCING (everything else, and that is the point of the polarity)
//     bytes date datetime duration period atom  store `txt` VERBATIM
//     string, AND EVERY UNRECOGNISED NAME       the table's `else` arm is the string arm
//
// Measured on the shipped binary at `f056246c1`, which is why the default is
// "text-coercing" rather than a closed list of the dangerous ones:
//
//   [note::string 1_000]     -> '1_000'   (five characters)
//   [note::string 1000]      -> '1000'    (four)
//   [rec n::string=1_000]    -> n='1_000' — the ATTRIBUTE ascription too (D3, [L50])
//   [n::decimal 1_000]       -> 1000, identical to [n::decimal 1000]
//
// An EMPTY name means no ascription is in scope at all — a bare literal, an
// untyped attribute, or the inferred-array `::[]`, whose items keep their own
// auto-type (@CHOICE-1 §9 slice C; measured: `[xs::[] (1_000, 2)]` answers
// `(1000, 2)`). Auto-typing strips underscores, so those normalize.
fn ascription_normalizes_number_spelling(t string) bool {
	return match t {
		'', 'int', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64', 'float', 'f16',
		'f32', 'f64', 'decimal', 'bigint', 'bool', 'null' {
			true
		}
		else {
			false
		}
	}
}

// ascription_scalar_type is the SCALAR type name a `::T` / `::T[]` / `::[]`
// annotation coerces each governed literal to: `T` for both the scalar and the
// array spelling, and '' for the inferred-element `::[]` (no declared element
// type). Attributes are scalar-only (D2) so their `data_type` never carries
// `[]`, and passing it through here is harmless.
fn ascription_scalar_type(dt string) string {
	if dt.ends_with('[]') {
		return dt#[..-2]
	}
	return dt
}

// shape_src_image is the source spelling AS THE FINGERPRINT SHOULD SEE IT.
//
// RULED: 1347-a. canonical.md §2.5: "no underscores in canonical output
// (underscores in source are stripped)". For an integer the emitter ALREADY
// obeys that — `cx_int_image` renders from `int_val`, and `.bigint_lit`
// carries an already-normalized `str_val` — so `1_000` emits `1000` and
// `0x1_f` emits `0x1f`, both correct §2.5 images. The only thing that then
// differed was THIS fingerprint, which hashed the raw token: re-parsing the
// emitter's own correct output gave `src = "1000"` against the original
// `"1_000"`, the shape reported a meaning change that had not happened, and
// `cx fmt` declined the whole file.
//
// Underscores are the one part of an integer's spelling §2.5 says the source
// does NOT get to decide — unlike the hex form, which it does, and which
// `cx_int_image` preserves so that token round-trips unchanged and keeps
// `[hash::bytes 0x3a7bd3e2]` honest. Stripping them here is therefore not a
// loosening of the guard: it makes the fingerprint agree with the rule the
// emitter is already implementing, which is the only reason the guard was
// firing.
//
// EXCEPT under a text-coercing ascription, and that exception is the ruling.
// `[note::string 1_000]` really is the five characters `1_000`, so there the
// raw token IS the value and the fingerprint keeps hashing it. Stripping
// unconditionally corrupts, and it is REACHABLE, not theoretical — measured at
// `f056246c1`, a file carrying a comment does not take the data lane (which
// copies number tokens verbatim) but `program_source_with_comments`, whose
// candidate comes from the PROGRAM emitter:
//
//   [?let [= $x  [note::string  1_000]]  $x]  # note   declines today
//   [?let [= $x  [note::string  1000]]   $x]  # note   formats today
//
// so the underscore is the whole reason for the first decline. Strip it in the
// fingerprint and that file formats to `[note::string 1000]` — value `'1000'`
// where the author wrote `'1_000'`. `conformance/fmt.cxd` fmt-031 pins it.
//
// `strip_underscores` is the Ring-0 rule (parser.v) and returns none for a
// malformed grouping (`_1`, `1_`, `1__0`); those keep failing closed on the
// raw token. Same #1338-A shape as the rest of this file — reuse the Ring-0
// rule rather than grow a second local one.
//
// Extended to `.float_lit` and `.decimal_lit` under the SAME exception
// (RULED: 1347-b). A float hashes its §2.5 image — `cx_format_float` of the
// value, the bytes the emitter now writes — so `1.10e0` and the emitted
// `1.1e0` agree, as do `1_000.5e0` and `1.0005e3`. A decimal hashes its
// normalized `str_val` (`normalize_decimal_token`: underscores gone, scale
// kept — `1.50` stays `1.50`, RULED 1353-b), so `1_000.5` and the emitted
// `1000.5` agree. Under a text-coercing ascription every kind keeps hashing
// the raw token, as before: `[note::string 1.10e0]` really is six characters.
//
// Measured before this: all three shapes declined (`f1`/`f2`/`f3` probes at
// `3ae64d274`), and `[a n=1_000d]` is a STRING in the data reading (the Text
// fallback) and an invalid temporal literal in the program one — so keeping
// its bytes was never a §2.5 defect (recorded on #1347).
fn shape_src_image(n ProgramLiteral, asc string) string {
	if n.kind !in [.int_lit, .bigint_lit, .float_lit, .decimal_lit] {
		return n.src()
	}
	if !ascription_normalizes_number_spelling(asc) {
		return n.src()
	}
	match n.kind {
		.float_lit { return cx_format_float(n.flt_val()) }
		.decimal_lit { return n.str_val() }
		.int_lit {
			// A hex int hashes its §2.5 image too — the lowercase digits the
			// emitter writes (cx_int_image) — so `0xCAFE` and the emitted
			// `0xcafe` agree (examples/vcore.cx declined on `[hex 0xCAFE]`).
			if cx_int_src_is_hex(n.src()) {
				return cx_int_image(n.int_val(), n.src())
			}
		}
		else {}
	}
	return strip_underscores(n.src()) or { n.src() }
}

fn shape_str(mut w ShapeW, s string) {
	w.write_string(s.len.str())
	w.write_u8(`:`)
	w.write_string(s)
}

fn shape_bool(mut w ShapeW, b bool) {
	w.write_u8(if b { `1` } else { `0` })
}

fn shape_opt_node(mut w ShapeW, n ?ProgramNode) {
	if x := n {
		w.write_u8(`+`)
		shape_node(mut w, x)
	} else {
		w.write_u8(`-`)
	}
}

fn shape_nodes(mut w ShapeW, ns []ProgramNode) {
	shape_nodes_asc(mut w, ns, '', false)
}

// shape_nodes_asc is shape_nodes with the `::T` ascription that governs each
// member in scope (RULED 1347-a). Byte-identical output for the '' case, so
// every existing fingerprint is unchanged.
fn shape_nodes_asc(mut w ShapeW, ns []ProgramNode, asc string, in_element_body bool) {
	w.write_u8(`[`)
	w.write_string(ns.len.str())
	for n in ns {
		shape_node_asc(mut w, n, asc, in_element_body)
	}
	w.write_u8(`]`)
}

fn shape_strs(mut w ShapeW, ss []string) {
	w.write_u8(`<`)
	w.write_string(ss.len.str())
	for s in ss {
		w.write_u8(`,`)
		shape_str(mut w, s)
	}
	w.write_u8(`>`)
}

fn shape_path_steps(mut w ShapeW, steps []ProgramPathStep) {
	w.write_u8(`/`)
	w.write_string(steps.len.str())
	for st in steps {
		w.write_u8(`{`)
		w.write_string(int(st.kind).str())
		w.write_u8(`;`)
		shape_str(mut w, st.name)
		shape_str(mut w, st.computed_name)
		shape_str(mut w, st.name_kind)
		w.write_string(int(st.kind_test).str())
		shape_predicates(mut w, st.predicates)
		w.write_u8(`}`)
	}
}

fn shape_predicates(mut w ShapeW, preds []ProgramPathPredicate) {
	w.write_u8(`?`)
	w.write_string(preds.len.str())
	for p in preds {
		w.write_u8(`(`)
		w.write_string(int(p.kind).str())
		w.write_u8(`;`)
		w.write_string(p.int_index.str())
		w.write_u8(`;`)
		w.write_string(int(p.attr_kind).str())
		shape_str(mut w, p.attr_name)
		shape_str(mut w, p.attr_op)
		shape_opt_node(mut w, p.attr_value)
		shape_str(mut w, p.type_name)
		shape_opt_node(mut w, p.body)
		w.write_u8(`)`)
	}
}

fn shape_slots(mut w ShapeW, slots []ProgramSlot) {
	w.write_u8(`|`)
	w.write_string(slots.len.str())
	for s in slots {
		w.write_string(int(s.kind).str())
		shape_str(mut w, s.label)
		shape_node(mut w, s.value)
	}
}

fn shape_slice_axes(mut w ShapeW, axes []SliceAxis) {
	w.write_u8(`~`)
	w.write_string(axes.len.str())
	for a in axes {
		w.write_string(int(a.kind).str())
		shape_opt_node(mut w, a.start)
		shape_opt_node(mut w, a.stop)
		shape_opt_node(mut w, a.step)
	}
}

fn shape_node(mut w ShapeW, n ProgramNode) {
	shape_node_asc(mut w, n, '', false)
}

// shape_node_asc is shape_node carrying the `::T` ascription in scope for a
// LITERAL member (RULED 1347-a). Only the ProgramLiteral arm reads `asc`;
// every other arm drops it, which is the correct reading — an ascription on a
// call or directive coerces that form's RESULT, and the argument literals
// inside it keep their own spelling rules (`coercion_source_text`,
// vcx/code/eval.v:1623, takes a literal's `src` and a computed value's
// rendered text).
fn shape_node_asc(mut w ShapeW, n ProgramNode, asc string, in_element_body bool) {
	match n {
		Program {
			w.write_string('P')
			shape_node(mut w, n.body)
		}
		ProgramBinding {
			w.write_string('B')
			shape_str(mut w, n.name)
			shape_path_steps(mut w, n.path())
			shape_str(mut w, n.type_test())
			shape_bool(mut w, n.is_rest())
		}
		ProgramCall {
			w.write_string('C')
			shape_str(mut w, n.name)
			shape_nodes(mut w, n.args())
			shape_bool(mut w, n.fallible())
			shape_bool(mut w, n.must_succeed())
			shape_bool(mut w, n.explicit_call())
			shape_strs(mut w, n.arg_labels())
			shape_path_steps(mut w, n.path())
		}
		ProgramPattern {
			w.write_string('T')
			w.write_string(int(n.head.kind).str())
			shape_str(mut w, n.head.value)
			shape_str(mut w, n.head.bind)
			w.write_u8(`@`)
			w.write_string(n.attrs.len.str())
			for a in n.attrs {
				w.write_string(int(a.kind).str())
				shape_str(mut w, a.name)
				shape_str(mut w, a.op)
				shape_opt_node(mut w, a.value)
				shape_str(mut w, a.type_name)
			}
			shape_bool(mut w, n.direct)
			shape_nodes(mut w, n.body)
		}
		ProgramDirective {
			w.write_string('D')
			shape_str(mut w, n.name)
			// #1318 — a MODULE directive is fingerprinted by its CANONICAL
			// spelling, not by the verbatim span the parser captured.
			// `[?def]` / `[?lib]` / `[?const]` carry their whole content as a
			// raw-source string slot, so the generic slot walk below
			// fingerprints the author's whitespace. That made the shape a
			// strictly finer equivalence than "same program": the emitter's own
			// canonicalization of a def body registered as a meaning change,
			// and `faithful_program_fmt` fell back to the source — the second
			// half of why `cx fmt` was a no-op on every def-bearing file.
			// Sharing `canonical_module_source` with the emitter is what makes
			// the two agree by construction rather than by coincidence.
			if raw := module_directive_raw(n) {
				shape_str(mut w, canonical_module_source(n.name, raw))
			} else {
				shape_slots(mut w, n.slots())
			}
			shape_path_steps(mut w, n.path())
		}
		ProgramForComp {
			w.write_string('F')
			w.write_string(n.clauses.len.str())
			for c in n.clauses {
				w.write_u8(`{`)
				w.write_string(int(c.kind).str())
				shape_str(mut w, c.bind)
				shape_opt_node(mut w, c.source)
				shape_opt_node(mut w, c.expr)
				// GAPS-1 (#1810 §6): a destructuring clause's pattern —
				// presence-marked, so every other clause keeps its shape bytes.
				if pat := c.pattern {
					w.write_u8(`P`)
					shape_node(mut w, pat)
				}
				// RULED: ORDK-1 — an order-by clause's keys, each with the
				// direction written for it, in key order.
				w.write_string(c.order_keys.len.str())
				for k in c.order_keys {
					shape_node(mut w, k.expr)
					shape_str(mut w, k.direction)
					// cx-core-code#254: the tuple spelling — presence-marked
					if k.tuple {
						w.write_u8(`T`)
					}
				}
				w.write_string(c.par_width.str())
				shape_bool(mut w, c.par_max)
				// cx-core-data#85: the clause's place — before or after the yield.
				shape_bool(mut w, c.after_yield)
				// cx-core-code#248: a [having] filter — presence-marked, so every
				// other clause keeps its shape bytes.
				if c.having {
					w.write_u8(`H`)
				}
				// cx-core-code#252: a [limit … per-group=true] — presence-marked
				if c.per_group {
					w.write_u8(`G`)
				}
				// cx-core-code#251: a [join]'s generator / on-filter — presence-marked
				if c.join {
					w.write_u8(if c.join_left { `L` } else { `J` })
				}
				if c.join_on {
					w.write_u8(`O`)
				}
				// cx-core-code#250: a [pivot-by] clause's column list — presence-marked
				if cols := c.pivot_in {
					w.write_u8(`I`)
					shape_node(mut w, cols)
				}
				w.write_u8(`}`)
			}
			// cx-core-code#262: the projection steps — presence-marked, so a
			// comprehension with none keeps its shape bytes.
			for st in n.projection {
				w.write_u8(if st.rename { `R` } else { `S` })
				shape_strs(mut w, st.names)
			}
			shape_node(mut w, n.yield)
			shape_opt_node(mut w, n.yield_value)
			w.write_string(int(n.yield_form).str())
			w.write_u8(`;`)
			w.write_string(int(n.outer_form).str())
			shape_path_steps(mut w, n.path)
		}
		ProgramLiteral {
			w.write_string('L')
			w.write_string(int(n.kind).str())
			shape_str(mut w, n.str_val())
			// #1328 — `src` is fingerprinted only when it says something
			// `str_val` does not.
			//
			// `src` is the ORIGINAL source token of a number-shaped literal,
			// and it IS meaning-bearing there: a `::T` ascription coerces from
			// this text rather than from the auto-typed value, so
			// `[hash::bytes 0x3a7bd3e2]` must not silently become
			// `[hash::bytes 978374626]`. That case has to keep failing closed,
			// and it does — the emitter re-renders an int from `int_val`, so
			// `src` genuinely differs and the shape catches it.
			//
			// But `src` is ALSO set by the [L20] string fallback, where a bare
			// body/attribute run that is not number-shaped becomes a
			// `string_lit` carrying its raw token. There `src == str_val`, the
			// value is fully described by `str_val`, and the only thing `src`
			// records is whether the author wrote `name=bar` or `name="bar"`.
			// That is SPELLING, not meaning — and fingerprinting it made the
			// shape a strictly finer equivalence than "same program", so
			// `faithful_program_fmt` rejected the emitter's own correct
			// canonicalization and `cx fmt` declined the file. A bare
			// attribute value is ubiquitous, which is why this one field
			// accounted for the largest bucket of remaining no-ops.
			//
			// Same class as #1318's module-directive raw span: a fingerprint
			// that hashes source text rather than structure reports a meaning
			// change every time the formatter does its job.
			// The exclusion needs BOTH conditions. `src == str_val` alone is
			// too broad, and `conformance/fmt.cxd` fmt-008-scalars-as-written
			// is what caught it: `[a m=007]` has `src == str_val == '007'`,
			// but `007` is number-SHAPED, so the emitter must quote it
			// (`m='007'`) to keep it a string — and that changes the DATA
			// reading, where the bare image auto-types, even though the
			// PROGRAM reading is identical either way. A bare number-shaped
			// run must therefore stay in the fingerprint and keep failing
			// closed, which is exactly what "scalars as written" means.
			//
			// So: drop `src` only when it adds nothing AND re-emitting it
			// cannot change how it reads.
			// RULED 1347-a — `asc` is the `::T` in scope for THIS literal, and
			// `shape_src_image` is what it governs: the raw token under a
			// text-coercing ascription, the §2.5 canonical image otherwise.
			if n.src() == n.str_val() && !cx_would_autotype(n.src()) {
				shape_str(mut w, '')
			} else if in_element_body && asc == '' && n.src() == n.str_val()
				&& cx_bare_decimal_stays_text(n.src()) {
				// RULED: 1559-a — THE ONE CLASS `cx_would_autotype` OVER-REPORTS.
				//
				// A v3.4 leading-zero token stays TEXT in both readings (`03`
				// and `'03'` are one value; `--to=json` answers `"03"`), but
				// `cx_would_autotype` says true for it on purpose — quoting a
				// token that would stay text is the emitter's safe direction.
				// Read as a FINGERPRINT the safe direction is a wrong answer:
				// the source's bare `03` kept `src` while the data reading's
				// `'03'` dropped it, so the data-candidate rescue below saw two
				// different programs and `cx fmt` declined the file.
				//
				// MEASURED, and the reason this is scoped to an element BODY
				// with no `::T` in scope rather than fixed in `cx_would_autotype`:
				// for `[a m=007]` the data candidate's own text is `m='007'`,
				// which `fmt-008-scalars-as-written` forbids — so the ATTRIBUTE
				// position must keep failing closed, and it does. 1347-a's
				// ascription rule is untouched for the same reason: under a
				// `::T` the raw token is what the coercion reads.
				//
				// `examples/config.cx` is the file: `[rotate_at_hour 03]` beside
				// a bare path body, which a4's 1559-a made the program reader
				// accept, which took the file off the pure-data lane and onto
				// this comparison for the first time.
				shape_str(mut w, '')
			} else {
				shape_str(mut w, shape_src_image(n, asc))
			}
			// RULED: PROSE-1 (#1579) — the STRICT fingerprint (`prog_shape_strict_of`,
			// the data-candidate rescue's alone) keeps an element body's bare
			// prose run apart from a quoted string. Since the program reader
			// takes the data reading of a prose body, `[then the first branch]`
			// is one bare run with the quoted string's `str_val`, so without
			// the mark the rescue would bless the data formatter's re-spelling
			// of `[then 'the first branch']` as bare prose and hand back its
			// unbounded layout in place of the program lane's (fmt-026). The
			// program lanes keep the lenient fingerprint: quoting a prose run
			// is the spelling §2 grants them (1384-a).
			if w.strict && in_element_body && n.kind == .string_lit && n.bare_run() {
				w.write_u8(`~`)
			}
			w.write_string(n.int_val().str())
			w.write_u8(`;`)
			w.write_string(n.flt_val().strlong())
			w.write_u8(`;`)
			shape_bool(mut w, n.bool_val())
			shape_str(mut w, n.dur_val())
			// RULED 1347-a — a glued head `::T` / `::T[]` governs the BODY
			// ([L25d]: "the entire body text is coerced to T"), so it reaches
			// every body literal. With no annotation of its own the literal
			// passes the governing one through: a sequence or array literal
			// under `[xs::i64[] (1_000, 2)]` is not itself annotated, and its
			// members are what `i64` coerces.
			body_asc := if n.data_type() != '' {
				ascription_scalar_type(n.data_type())
			} else {
				asc
			}
			shape_nodes_asc(mut w, n.items(), body_asc, n.kind == .cx_element)
			shape_strs(mut w, n.keys())
			shape_strs(mut w, n.key_kinds())
			shape_strs(mut w, n.decl_kinds())
			w.write_u8(`$`)
			w.write_string(n.def_params().len.str())
			for p in n.def_params() {
				shape_str(mut w, p.name)
				shape_str(mut w, p.type_expr_source or { '' })
				shape_bool(mut w, p.is_named)
				shape_bool(mut w, p.is_rest)
				shape_str(mut w, p.default or { '' })
			}
			shape_str(mut w, n.name())
			shape_opt_node(mut w, n.name_expr())
			if nd := n.node() {
				w.write_u8(`+`)
				shape_str(mut w, nd.str())
			} else {
				w.write_u8(`-`)
			}
			shape_slots(mut w, n.slots())
			w.write_u8(`=`)
			w.write_string(n.attrs().len.str())
			for a in n.attrs() {
				shape_str(mut w, a.name)
				// RULED 1347-a — an attribute is governed by its OWN D3
				// ascription and never by the element's head annotation, which
				// coerces the body. `[a::string b=1_000]` leaves `b` untyped,
				// so it auto-types and normalizes; `[rec n::string=1_000]`
				// measurably answers `n='1_000'` and keeps the raw token.
				shape_node_asc(mut w, a.value, ascription_scalar_type(a.data_type), false)
				shape_str(mut w, a.data_type)
			}
			shape_str(mut w, n.data_type())
			shape_path_steps(mut w, n.path())
		}
		ProgramPathExpr {
			w.write_string('X')
			w.write_string(int(n.leading).str())
			w.write_u8(`;`)
			w.write_string(n.steps.len.str())
			for st in n.steps {
				w.write_u8(`{`)
				w.write_string(int(st.axis).str())
				shape_bool(mut w, st.axis_explicit)
				shape_str(mut w, st.name)
				w.write_string(int(st.ns_kind).str())
				shape_str(mut w, st.ns_prefix)
				w.write_string(int(st.kind_test).str())
				shape_predicates(mut w, st.predicates)
				shape_str(mut w, st.bind)
				w.write_u8(`}`)
			}
		}
		ProgramSliceAccess {
			w.write_string('S')
			shape_node(mut w, ProgramNode(n.binding))
			shape_slice_axes(mut w, n.axes)
		}
		ProgramSliceLiteral {
			w.write_string('Z')
			shape_slice_axes(mut w, n.axes)
			shape_path_steps(mut w, n.path)
		}
		ProgramWildcard {
			w.write_string('W')
			shape_bool(mut w, n.deep)
		}
	}
}

// prog_canon returns the canonical program-source form of `input` (the program
// emitter's deterministic, position-free rendering of its program AST), or none
// when `input` does not parse as a program.
// pub since CR-9 (#1126): the two Ring-1 migration sweeps (let_collapse.v,
// predicate_migrate.v) use this as their fail-closed program-parse oracle.
// They stay in Ring 1 — the sweeps are `code`-layer surface and both refuse
// in the data profile — so the oracle is exported and aliased back.
pub fn prog_canon(input string) ?string {
	prog := parse_program(input) or { return none }
	return program_node_to_source(prog.body)
}

// faithful_program_fmt returns the canonical program form `cf_src` only if the
// program emitter is round-trip-stable on it (re-parsing + re-emitting yields the
// same text — the emitter's fixed-point / faithfulness guarantee). If the emitter
// cannot faithfully round-trip this program, the original source is returned
// UNCHANGED — fmt must never emit a surface that changes meaning (#118).
//
// #1433 — `dc` is the data candidate the caller already computed, and it is
// the `echo` of this lane's §7 certificate (FmtFixedPoint): re-running the
// formatter on this lane's answer recomputes exactly that candidate, and every
// other value the re-run would derive has been verified equal here.
fn faithful_program_fmt(input string, cf_src string, shape_src string, dc DataCandidate) FmtLane {
	c2 := fmt_canon_read(cf_src, true)
	if !c2.ok {
		return fmt_declined(input,
			'the canonical program text does not re-parse as a program (${fmt_one_line(c2.err)})',
			fmt_first_form_locus_of(input))
	}
	if c2.canon != cf_src {
		return fmt_declined(input, 'the program emitter is not a fixed point on this file', fmt_form_locus_of(input,
			cf_src))
	}
	// Text fixed point alone is NOT meaning preservation (#400): require the
	// canonical text to REPARSE to the same position-insensitive AST shape as
	// the source. A non-injective emitter output (same spelling, different
	// AST) now fails closed to the original text instead of shipping a
	// program that evaluates differently — or not at all.
	if shape_src != '' && c2.shape != shape_src {
		return fmt_declined(input,
			'the canonical program text re-parses to a different program shape', fmt_form_locus_of(input,
			cf_src))
	}
	// #1058 T1.2 — the SAME emitter at width 80 (RULED: one emitter, two
	// widths). `cf_src` above is the unbounded canonical form and stays the
	// equality ORACLE; the laid-out candidate (`c2.laid`, laid out from the
	// tree that re-parsed `cf_src`) is accepted only when it re-parses to that
	// identical canonical text AND the identical shape, so a layout that moved
	// anything at all fails closed to the flat form — which has just been
	// verified — rather than to the source. Nothing here trusts the layout; it
	// is verified exactly like every other candidate in this file.
	if c2.laid != cf_src {
		lp := fmt_canon_read(c2.laid, false)
		if lp.ok && lp.canon == cf_src && lp.shape == c2.shape {
			return FmtLane{
				text: c2.laid
				fp:   fmt_faithful_certificate(dc, lp.comment_free)
			}
		}
	}
	return FmtLane{
		text: cf_src
		fp:   fmt_faithful_certificate(dc, c2.comment_free)
	}
}

// FmtCanonRead is what one program parse of a candidate text answers, with the
// tree left behind (cx-private#1914): its canonical text, its shape, its
// width-80 layout when asked, and whether it carries no comment. `err` is the
// parse message when it does not parse (`ok` false).
struct FmtCanonRead {
	ok           bool
	err          string
	canon        string
	shape        string
	laid         string
	comment_free bool
}

// fmt_canon_read parses `text` in its own frame (@[noinline], as fmt_src_read)
// so the faithful lane holds one program tree at a time.
@[noinline]
fn fmt_canon_read(text string, want_layout bool) FmtCanonRead {
	sw_parse := time.new_stopwatch()
	p := parse_program(text) or { return FmtCanonRead{
		err: err.msg()
	} }
	fmt_prof('prog_parse', sw_parse)
	sw_emit := time.new_stopwatch()
	canon := program_node_to_source(p.body)
	fmt_prof('prog_emit', sw_emit)
	return FmtCanonRead{
		ok:           true
		canon:        canon
		shape:        prog_shape_of(p)
		laid:         if want_layout { layout_program_source(p.body, fmt_program_width) } else { '' }
		comment_free: p.comments.len == 0
	}
}

// fmt_faithful_certificate is the faithful lane's §7 certificate (#1433). It
// is issued only when the re-run's premises are the ones this lane verified:
// the input HAS a data reading (or the re-run's data trial could take a branch
// this one did not), and the ANSWER's program reading — `prog_out`, the very
// parse whose canonical text and fingerprint were checked against the
// source's — carries no comment, so the re-run reaches the comment-free
// faithful branch rather than the comment lane. The remaining premise, that
// the output's DATA reading carries no comment either, is checked where the
// certificate is redeemed, on the reading the §1 guard parses anyway.
// `comment_free` is that parse's answer (cx-private#1914: the tree is not kept).
fn fmt_faithful_certificate(dc DataCandidate, comment_free bool) FmtFixedPoint {
	if !dc.ok || !comment_free {
		return FmtFixedPoint{}
	}
	return FmtFixedPoint{
		ok:           true
		echo:         dc.text
		comment_free: true
	}
}

// fmt_declined builds one fail-closed answer: the SOURCE plus the single
// stderr line that names why and where (RULED: 1391-a).
fn fmt_declined(input string, why string, locus string) FmtLane {
	return FmtLane{
		text:    input
		refusal: FmtRefusal{
			code:    fmt_err_declined
			message: 'cx fmt: declined (${fmt_err_declined}) — ${why}; ${locus}; the source is unchanged'
		}
	}
}

// ── `cx fmt --code` — the layout-preserving code mode (cx-private#1813 §26) ──
//
// GAPS-1, mirrors cx-home/cx-examples#20. `cx fmt`'s default is the canonical
// profile, `indent=spaces=2 children=wrap=80 max-width=80` (formatting.md §2/§3,
// RULED: 1058-T1.2 and 1058-Q1): a form that fits in 80 columns goes on one
// line whatever its structure, blank lines between definitions collapse away,
// and breaks fall where the width runs out. That is the right deterministic
// form for diffs and review, and it stays the default. It is not a code
// formatter: `[?def f …]` with its `[?if]` laid out by branch comes back as one
// line. The code mode keeps the AUTHOR's layout and normalizes only what a
// code formatter owns:
//
//   1. line breaks are the author's — a newline is never removed, so a form
//      laid out by its structure keeps that structure;
//   2. indentation is by form: every line is indented two spaces per bracket
//      still open at its first token (a line that opens with closers counts
//      them closed), so a continuation sits two columns inside the form that
//      holds it — the canonical layout's indent + 2 rule;
//   3. closers are glued to what they close (`[then 1 ]` → `[then 1]`) — the
//      canonical rule 3 — and trailing whitespace is removed;
//   4. blank lines are kept where the author put them, between top-level
//      definitions and anywhere else, a run of them collapsed to one, none at
//      the edges of the file;
//   5. a line wider than fmt_code_width is broken before a token preceded by
//      whitespace — the rightmost opening bracket that starts within the
//      width, else the rightmost such token — and the new line indented by
//      rule 2, until every line fits or has no break site left (a single
//      unbreakable token, a long string, is the canonical layout's own
//      exception).
//
// Nothing inside a string, a raw `[#…#]` span or a comment is touched, and the
// edits are whitespace between tokens only — so comments survive by
// construction (the canonical lane needs a comment-placement pass for that).
// FAIL-CLOSED like every fmt lane: the result must parse to the SAME program
// (prog_shape) carrying the SAME comments, or the file is refused unchanged; a
// width break that would change the program is not taken. Idempotent: the
// output is its own fixed point.

// fmt_code_width is the code mode's width limit (the canonical profile's).
pub const fmt_code_width = 80

// fmt_program_code formats a CX program in the code mode. The text it answers
// carries no final newline (the caller supplies it, as for fmt_source).
pub fn fmt_program_code(input string) !string {
	prog0 := parse_program(input) or {
		return error('cx fmt --code formats a CX program, and the program reader refuses this input: ${err.msg()}')
	}
	shape0 := prog_shape_of(prog0)
	comments0 := program_comment_texts(input)
	// rule 3's gluing is dropped for a file where a space before a closer is
	// meaning-bearing (a prose run's edge); rules 2 and 4 alone must hold
	mut glue := true
	mut cur := fmt_code_normalize(input, glue)!
	if !fmt_code_same_program(cur, shape0, comments0) {
		glue = false
		cur = fmt_code_normalize(input, glue)!
		if !fmt_code_same_program(cur, shape0, comments0) {
			return error('cx fmt --code: the re-indented text would not read as the same program; the file is left unchanged (fail-closed)')
		}
	}
	// rule 5, one pass of breaks at a time, each pass verified
	for _ in 0 .. 10000 {
		broken := fmt_code_break_pass(cur)!
		if broken == cur {
			break
		}
		next := fmt_code_normalize(broken, glue)!
		if next == cur || !fmt_code_same_program(next, shape0, comments0) {
			break
		}
		cur = next
	}
	return cur
}

fn fmt_code_same_program(text string, shape0 string, comments0 []string) bool {
	prog := parse_program(text) or { return false }
	if prog_shape_of(prog) != shape0 {
		return false
	}
	return program_comment_texts(text) == comments0
}

// FmtCodeScan is one source's token facts for the code mode: the tokens, the
// depth before each, and the bytes no edit may touch.
struct FmtCodeScan {
	toks      []ProgramToken
	depth     []int  // brackets open before toks[i]
	protected []bool // per byte: inside a string, a raw span or a comment
	// tok_at maps a byte offset to the index of the token starting there.
	tok_at map[int]int
}

fn fmt_code_is_opener(k ProgramTokenKind) bool {
	return k in [ProgramTokenKind.lbrack, .ldirective, .directive_name, .lparen, .lbrace]
}

fn fmt_code_is_closer(k ProgramTokenKind) bool {
	return k in [ProgramTokenKind.rbrack, .rparen, .rbrace]
}

fn fmt_code_scan(src string) !FmtCodeScan {
	toks, comments := tokenize_with_comments(src)!
	mut protected := []bool{len: src.len}
	mut starts := []int{cap: toks.len + comments.len}
	for t in toks {
		starts << t.pos.offset
	}
	for c in comments {
		starts << c.pos.offset
		for b in c.pos.offset .. c.end_offset {
			if b >= 0 && b < src.len {
				protected[b] = true
			}
		}
	}
	starts.sort()
	mut depth := []int{len: toks.len}
	mut tok_at := map[int]int{}
	mut d := 0
	mut si := 0
	for i, t in toks {
		depth[i] = d
		tok_at[t.pos.offset] = i
		if fmt_code_is_opener(t.kind) {
			d++
		} else if fmt_code_is_closer(t.kind) {
			d--
		}
		if t.kind == .string_lit || t.kind == .data_span {
			// the token's bytes run to the next token or comment, less the
			// whitespace before it (no token ends in whitespace)
			for si < starts.len && starts[si] <= t.pos.offset {
				si++
			}
			next := if si < starts.len { starts[si] } else { src.len }
			mut end := next
			for end > t.pos.offset && (src[end - 1] == ` ` || src[end - 1] == `\t`
				|| src[end - 1] == `\n` || src[end - 1] == `\r`) {
				end--
			}
			for b in t.pos.offset .. end {
				protected[b] = true
			}
		}
	}
	return FmtCodeScan{
		toks:      toks
		depth:     depth
		protected: protected
		tok_at:    tok_at
	}
}

// fmt_code_line_indent is rule 2's indentation for the line whose first
// non-blank byte is `k`: the depth before its first token, less the closers
// the line opens with.
fn fmt_code_line_indent(sc FmtCodeScan, src string, k int, line_end int) int {
	// the first token at or after k
	mut ti := -1
	if i := sc.tok_at[k] {
		ti = i
	} else {
		// binary search: the first token starting at or after k
		mut lo := 0
		mut hi := sc.toks.len
		for lo < hi {
			mid := (lo + hi) / 2
			if sc.toks[mid].pos.offset < k {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		ti = if lo < sc.toks.len { lo } else { -1 }
	}
	if ti < 0 {
		return 0
	}
	mut d := sc.depth[ti]
	if sc.toks[ti].pos.offset == k {
		mut j := ti
		for j < sc.toks.len && sc.toks[j].pos.offset < line_end && fmt_code_is_closer(sc.toks[j].kind) {
			d--
			j++
		}
	}
	return if d < 0 { 0 } else { d }
}

// fmt_code_normalize applies rules 2–4.
fn fmt_code_normalize(src string, glue bool) !string {
	sc := fmt_code_scan(src)!
	mut lines := []string{}
	mut blank_run := 0
	mut ls := 0
	for ls <= src.len {
		mut le := ls
		for le < src.len && src[le] != `\n` {
			le++
		}
		if ls > 0 && sc.protected[ls - 1] {
			// a line that starts inside a multi-line string, raw span or
			// comment is that token's content: verbatim
			lines << src[ls..le]
			blank_run = 0
		} else {
			mut k := ls
			for k < le && (src[k] == ` ` || src[k] == `\t`) {
				k++
			}
			if k == le {
				// a blank line: kept once per run, never at the top
				if lines.len > 0 {
					blank_run++
				}
			} else {
				if blank_run > 0 {
					lines << ''
				}
				blank_run = 0
				indent := fmt_code_line_indent(sc, src, k, le)
				mut body := []u8{cap: le - k}
				mut b := k
				for b < le {
					c := src[b]
					if (c == ` ` || c == `\t`) && !sc.protected[b] {
						// a whitespace run: dropped before a closer token on
						// this line, and at the line's end; else kept as is
						mut e := b
						for e < le && (src[e] == ` ` || src[e] == `\t`) && !sc.protected[e] {
							e++
						}
						mut drop := e == le
						if !drop && glue {
							if ti := sc.tok_at[e] {
								drop = fmt_code_is_closer(sc.toks[ti].kind)
							}
						}
						if !drop {
							for x in b .. e {
								body << src[x]
							}
						}
						b = e
						continue
					}
					body << c
					b++
				}
				lines << ' '.repeat(indent * 2) + body.bytestr()
			}
		}
		if le >= src.len {
			break
		}
		ls = le + 1
	}
	return lines.join('\n')
}

// fmt_code_break_pass applies rule 5 once to every line wider than the limit
// that has a break site, and answers the text (unchanged when none does).
fn fmt_code_break_pass(src string) !string {
	sc := fmt_code_scan(src)!
	mut cuts := [][]int{} // [from, to) whitespace runs to replace by a newline
	mut ls := 0
	for ls < src.len {
		mut le := ls
		for le < src.len && src[le] != `\n` {
			le++
		}
		line := src[ls..le]
		if !(ls > 0 && sc.protected[ls - 1]) && utf8_str_visible_length(line) > fmt_code_width {
			mut k := ls
			for k < le && (src[k] == ` ` || src[k] == `\t`) {
				k++
			}
			mut best_open := -1
			mut best_any := -1
			mut lo := 0
			mut hi := sc.toks.len
			for lo < hi {
				mid := (lo + hi) / 2
				if sc.toks[mid].pos.offset <= k {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			for i in lo .. sc.toks.len {
				t := sc.toks[i]
				o := t.pos.offset
				if o >= le {
					break
				}
				if fmt_code_is_closer(t.kind) || src[o - 1] != ` ` || sc.protected[o - 1] {
					continue
				}
				col := utf8_str_visible_length(src[ls..o]) + 1
				if col > fmt_code_width + 1 {
					continue
				}
				// progress: the new line's indentation must start left of here
				if sc.depth[i] * 2 >= col - 1 {
					continue
				}
				if fmt_code_is_opener(t.kind) {
					best_open = o
				}
				best_any = o
			}
			at := if best_open >= 0 { best_open } else { best_any }
			if at >= 0 {
				mut from := at
				for from > ls && (src[from - 1] == ` ` || src[from - 1] == `\t`) {
					from--
				}
				cuts << [from, at]
			}
		}
		ls = le + 1
	}
	if cuts.len == 0 {
		return src
	}
	mut out := []u8{cap: src.len + cuts.len}
	mut pos := 0
	for c in cuts {
		out << src[pos..c[0]].bytes()
		out << `\n`
		pos = c[1]
	}
	out << src[pos..].bytes()
	return out.bytestr()
}

// fmt_stack_scrub zeroes the 8 KB of dead stack just below its caller's frame.
// The collector scans every thread stack word by word (conservatively), and a
// callee's frame can cover slots a previous callee wrote without writing them
// itself before its own calls run. The fmt lane builds whole trees in one
// callee (the source's reading, the data candidate), and the next callee's
// frame lands on the same addresses: on `cx fmt` of the 8k-record bench
// document one such slot still held the root of a dead 96k-node tree while the
// next pass ran, so two collections marked it (160 and 190 MB against 123 and
// 130), the pacer's goal went to 380 MB and a sixth arena was carved — peak RSS
// 402.6 MB against 265.7 MB with the scrub (VGC_ROOTDIAG named the slot; the
// loop's perf-pair red on cx-private 020a4a1e0, tooling.fmt_8k_peak_rss_mb
// 269.3 -> 338.0). Which slot survives depends on the compiler's frame layout
// (the fork's #1924 cut 3e moved it), so the lane clears the dead stack at its
// step boundaries instead of relying on one layout. Cost: one 8 KB memset per
// step, three per `cx fmt` call; convert_by_name clears it once, between its
// parse and its emit.
@[noinline]
fn fmt_stack_scrub() {
	mut buf := [1024]u64{}
	unsafe { C.memset(voidptr(&buf[0]), 0, sizeof(buf)) }
	fmt_stack_scrub_keep(&buf[0])
}

// fmt_stack_scrub_keep reads the cleared buffer from a frame the compiler cannot
// see through, so the memset above is not dropped as a dead store.
@[noinline]
fn fmt_stack_scrub_keep(p &u64) {
	unsafe {
		if *p != 0 {
			eprintln('fmt_stack_scrub: the cleared stack read non-zero')
		}
	}
}
