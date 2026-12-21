@[has_globals]
// R5.13 latches a top-level err RESULT for the run surface's exit mapping;
// the module already carries globals for the error hooks and effects trace.
module code

import cx

// ── Public API for the program evaluator (Phase 3.11) ───────────────────────
//
// `eval_code` and `eval_code_streaming` are the single-call
// entry points the C ABI (`cx_code_eval*` per
// `audits/code_abi_v1.md (retired)`) routes through. They wrap the
// existing lexer / parser / matcher / evaluator into one composable
// surface so callers do not need to assemble a `MatchEnv` themselves.
//
// The streaming variant currently single-flushes the rendered output
// to the sink at completion. Functional equivalence with the one-shot
// variant is preserved per the sketch's §3.3 contract; per-yield
// incremental flushing lands with the §11.6 gate 15 throughput work.

// CXStreamSink receives output chunks during streaming evaluation. It
// MUST return on every call; raising blocks the calling thread until
// the sink resumes (sinks that swallow errors leak no state — the
// evaluator never retries a failed chunk).
pub type CXStreamSink = fn (chunk string) !

// RULED R5.13 (register; owner 2026-08-18 "1a") — a top-level err RESULT is a
// FAILING program, and the run surface exits non-zero for it (cli.md §3.x).
//
// Why this needs a channel at all: the rendered result is TEXT by the time the
// CLI sees it, and on the streaming path it is text in chunks, so the shape of
// the result is gone at the exit-code decision point. The evaluator knows it
// and nothing downstream does.
//
// THE DISCRIMINATOR IS POSITION, NOT VALUE — inherited from #853's §6.4.1 rule
// rather than invented here, and it is the whole reason this is not simply
// `is_err_value(result)`. A SOURCE-LITERAL `[err …]` written as the program's
// own top-level form is DATA and exits 0, exactly as it stays data in element
// child position; every other route to an err result — a call, a directive, a
// binding read, a computed-name construction, a propagation from any depth — is
// a failure. Keying on the value alone would make every err-shaped DATA
// document a failing program, which is the same mistake #853 declined.
//
// Single-shot in the CLI, but the flag is RESET at each eval entry rather than
// written once, because the C ABI, the python binding and the playground all
// call the eval entries repeatedly in one process — a sticky flag there would
// report the previous program's failure.
// Declared in the block form WITHOUT an initializer, matching this module's
// existing globals (error_hooks.v, effects_trace.v). A top-level
// `__global x = false` compiled clean but SEGFAULTED
// code_module_umbrella_test.v under the 12-parallel-job `test-vcx-code`
// run while passing in isolation — attributed by stashing this change and
// re-running the target green. V zero-initializes, so `false` is the
// starting value either way, and every eval entry resets it regardless.
__global (
	cx_top_level_err_failure bool
)

// g_park_wake_hold_ns holds a spawned future's thread off for this long once
// its parked mock sleep sees the clock past its wake — 0 in every program; a
// test sets it to stand in for a loaded box (mock_sleep_settles_woken_test.v,
// cx-core-code#294). Block form, no initializer, as above.
__global (
	g_park_wake_hold_ns i64
)

// g_wall_sleep_slice_hold_ns holds a native wall-clock [?sleep] and a
// [?retry] backoff off for this long after each of its slices — 0 in every
// program; a test sets it to stand in for a loaded box whose every slice
// overruns (wall_sleep_deadline_test.v, cx-core-code#428;
// retry_wait_deadline_test.v, cx-core-code#437). Block form, no initializer,
// as above.
__global (
	g_wall_sleep_slice_hold_ns i64
)

// cx_top_level_err_detail — WHICH err set the flag above, as
// `<code> at <path>`, so the CLI's exit 1 comes with a reason (#1099). Empty
// when no failure was recorded. Declared with NO initializer, exactly like the
// flag: `__global x = false` compiled clean and SEGFAULTED
// code_module_umbrella_test.v under the 12-parallel test-vcx-code run while
// passing in isolation (see the note above).
__global (
	cx_top_level_err_detail string
)

// last_result_was_failure reports whether the most recent eval in this process
// produced a top-level err RESULT that R5.13 classifies as a failure. Read it
// AFTER the eval returns successfully — a raised EvalError is already a
// non-zero exit on its own path and does not set this.
pub fn last_result_was_failure() bool {
	return cx_top_level_err_failure
}

// last_result_failure_detail names the first err in the failing result, as
// `<code> at <path>`. Empty when there was no failure, or when the walk found
// nothing to name — the caller must treat it as optional colour, never as the
// discriminator. `last_result_was_failure` is the discriminator.
pub fn last_result_failure_detail() string {
	return cx_top_level_err_detail
}

// note_top_level_result — the R5.13 classifier — lives in `eval.v`, beside
// `eval_top_level_each`, NOT here. That is its natural home (it classifies an
// eval result against its source form), and it is also REQUIRED: see the
// V-cgen hazard note on the function itself. It is called from BOTH result
// boundaries — the single-form path in eval_code below and the multi-form loop
// in eval_top_level_each — because a program is either shape and the run
// surface must not depend on which.

// program_parse_refusal is the refusal of a program text that does not parse:
// the run's (eval_code) and `cx build`'s, one sentence (cx-private#2049, box-2
// ruling (a): the build prints the run's refusal byte for byte).
// ParseError.msg() already renders 'cx-err:CXER0100: …'; wrapping it
// verbatim doubled the code in the CLI line ('error: cx-err:CXER0100:
// parse: cx-err:CXER0100: …' — #880). Strip the inner prefix once.
pub fn program_parse_refusal(err IError) EvalError {
	mut pmsg := err.msg()
	if pmsg.starts_with('cx-err:CXER0100: ') {
		pmsg = pmsg['cx-err:CXER0100: '.len..]
	}
	return EvalError{
		code:    'cx-err:CXER0100'
		message: 'parse: ${pmsg}'
	}
}

// eval_code parses `program_src` and `input` (when non-empty),
// evaluates the program against the input, and renders the result per
// `output_target`. Returns the rendered output string or an
// EvalError / cx.ParseError. The `$doc` binding is set when `input` is
// non-empty.
//
// `output_target == ''` is treated as `'text'` (the spec default at
// `audits/code_abi_v1.md (retired) §3.1`).
pub fn eval_code(input string, program_src string, output_target string) !string {
	top_eval_begin() // cx-core-code#368 S1b: one count a top-level evaluation (compiled_def.v)
	return eval_code_parsed(input, program_src, output_target, none)
}

// eval_code_parsed is eval_code with the program's parse supplied when the
// caller already holds it: eval_code_streaming_opts parses the same source to
// choose its path, and a program it does not stream reached here and was
// parsed a second time (cx-core-code#142). Without one, the source is parsed
// here. Not by parse_program_eval (lever 2's pre-parsed def bodies): the
// program is held for the whole run, so a pre-parsed body would be held with
// it, and lever 6 keeps a def's body only from its first call (eval_def).
fn eval_code_parsed(input string, program_src string, output_target string, parsed ?cx.Program) !string {
	// cx-core-code#303: a top-level evaluation closes the io handles it still holds as it
	// answers (eval_owner.v); a nested entry keeps the outer evaluation's owner.
	eval_own := eval_owner_begin()
	defer {
		eval_owner_end(eval_own)
	}
	// R5.13 — reset per eval, not per process (see the global's note).
	cx_top_level_err_failure = false
	cx_top_level_err_detail = ''
	// cx-private#1873: the compiled caches key on AST addresses; a later
	// evaluation in one process may reuse them (the wasm engine frees between
	// evaluations), so they live for one top-level evaluation. The public entry counted the
	// evaluation (top_eval_begin): eval_code, or eval_code_streaming_body whose one-shot fallback
	// lands here (cx-core-code#368 S1b).
	compiled_caches_clear()
	if program_src.len == 0 {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'eval_code: program source must be non-empty'
		}
	}
	// RULED: DGF-1 (#912) — the diagram-target checks below match on the
	// BASE format (everything before a `:`), and the FULL target string
	// passes through to render_diagram, whose parse_diagram_format owns the
	// detail suffix. Before this, `cx diagram F --format=mermaid:full`
	// cleared run_diagram's own base-split capability check and then failed
	// these exact-match lists, falling to the value-conversion path — a
	// refusal of a rung the layer below already implements (of-source, the
	// wasm export and the gates all take the suffixed spelling today).
	diagram_base := output_target.all_before(':')
	prog := if pp := parsed { pp } else { code_parse_program_run(program_src) or {
		// Spec invariant (code.md §1.3): "a pure-data resource evaluates to
		// itself." The program reader is tokenized and cannot lex free-text
		// element-body prose — em-dash, `;`, `,`, bullets, … — that the
		// scannerless DATA reader accepts (#11; the data ⊂ program seam from the
		// cxparse unification). When the program parse fails AND there is no
		// `$doc` input AND the target is a value-render target, fall back to the
		// data reading: a resource that is valid DATA but not a valid PROGRAM
		// evaluates to itself. We route through the SAME data pipeline as
		// `cx --from=cx --to=<target>` (convert_by_name) so the output is
		// byte-identical to the documented data path — a faithful, semantic
		// conversion of the data document, not the eval-result renderer. A
		// genuine program syntax error that ALSO fails to parse as data surfaces
		// the ORIGINAL program error below.
		//
		// #11 regression fix: the fallback is for prose/markup/scalars the PROGRAM
		// reader can't read but the DATA reader accepts (em-dash, `;`, `,`,
		// bullets, `5mph`, …) — these fail either in `tokenize()` (LexError) or at
		// the parse level with a syntactic error (e.g. "unexpected token ','").
		// The ONE failure that must NOT fall back is a semantic rejection of an
		// unknown / retired `[?name]` directive: that is unambiguous PROGRAM
		// intent, so it stays fail-loud (CXER0100) rather than being silently
		// re-read as the data element `[?name]` (which it also happens to be).
		// Three failure classes are unambiguous PROGRAM intent and MUST stay
		// fail-loud (never silently re-read as data): an unknown/retired `[?name]`
		// directive; a syntax error after the parser committed to a program
		// construct — e.g. infix `=` inside a `[where …]` clause (#18), where the
		// data-fallback would echo the source as data and bury the helpful "use
		// the prefix form" diagnostic; and a resource whose DATA reading carries a
		// registered `[?directive]` — a program-SHAPED resource whose program
		// parse failed for any other reason (e.g. a lexer error the flags above
		// never see, because tokenize() fails before the parser runs). Without
		// the third guard a broken `[?let]`/`[?for]` program silently echoed
		// itself as data with exit 0 — in a make target or CI that reads as
		// success. The data-reading scan is string-aware by construction: a
		// directive mentioned inside quoted prose parses as text, not as a
		// directive node, so prose ABOUT directives still falls back.
		mut no_data_fallback := if err is cx.ParseError {
			err.unknown_directive || err.program_committed
		} else {
			false
		}
		// #1567: a source that is not valid UTF-8 never takes the data
		// reading. conversions.md §0.4 makes invalid UTF-8 in any input a
		// parse error, and the third guard above could not see a program
		// through it — `data_reading_has_program_directive` asks the
		// validating reader, which refuses the source, so a broken
		// `[?let … \xff …]` read as "no directive" and parse_cx (which does
		// not validate) echoed it back at exit 0. The program reader's own
		// refusal below names the byte by value (`unexpected byte 0xff`).
		if _ := cx.validate_utf8_str(program_src) {
			no_data_fallback = true
		}
		// cx-private#1812 gap-189: a source that writes a CALL — a `[$name …]`
		// head — or a call spread (`*$xs`, `*(…)`, `*[…]`) outside its quoted
		// strings, raw blocks and comments is unambiguous PROGRAM intent, the
		// fourth class: no data element is named `$…`, so its data reading
		// is never what the writer meant. `[$concat 'a' (1 2]` and
		// `(1, *(2, 3))` used to echo themselves as data at exit 0, no call
		// made and nothing refused; they now answer the program reader's own
		// refusal.
		if source_has_call_intent(program_src) {
			no_data_fallback = true
		}
		// RULED: D910-1 (#910) — the diagram targets take the SAME guarded
		// fallback: the ingress primitive lifts the DATA tree (see
		// diagram_program_image_prim), so a pure-data document `cx diagram`
		// used to refuse with a token-level error now renders the same
		// diagram a CX caller of `[$diagram:of-source]` gets. A source BOTH
		// readings refuse keeps the original program error below.
		if !no_data_fallback && input.len == 0
		   && diagram_base in ['mermaid', 'svg', 'png']
		   && !data_reading_has_program_directive(program_src) {
			if _ := cx.parse_cx(program_src) {
				return render_diagram(program_src, output_target)!
			}
		}
		if !no_data_fallback && input.len == 0
		   && diagram_base !in ['mermaid', 'svg', 'png']
		   && !data_reading_has_program_directive(program_src) {
			to_codec := if output_target in ['', 'text'] { 'cx' } else { output_target }
			// Split parse from emit (#416): when the resource IS valid data
			// but the TARGET rejects it (e.g. csv of a non-tabular
			// document), the emit diagnostic is the real error — before
			// this, the fallback swallowed it and surfaced the unrelated
			// program-parse error instead.
			if _ := cx.parse_cx(program_src) {
				out := cx.convert_by_name(program_src, 'cx', to_codec, false) or {
					return EvalError{
						code:    'cx-err:CXER0100'
						message: err.msg()
					}
				}
				return out
			}
		}
		return program_parse_refusal(err)
	} }
	// Phase 4 diagram targets render the PROGRAM AST (not the evaluation
	// result). This is a documented surface departure from the value-
	// rendering targets (text / cx / json / yaml / xml / csv / tsv);
	// the diagram visualizes the program structure, not what it
	// computes. Per spec/03-approved/core/code.md §10.1.2 + the gate-9 hybrid
	// embed-source round-trip contract (`render_diagram` carries the
	// source verbatim in metadata so `reverse_parse_diagram` recovers
	// it byte-for-byte).
	if diagram_base in ['mermaid', 'svg', 'png'] {
		return render_diagram(program_src, output_target)!
	}
	mut env := new_env()
	// The two top-level-return contracts, in the order their strengths
	// demand — the defer covers every exit edge (value, err).
	//
	// Futures FIRST and JOINED: §10.5.1 guarantees a fire-and-forget body
	// runs to a terminal state before top-level program return. Cancelling
	// them would break the case the spec names by name.
	// Workers second and CANCEL-and-drained: EV-WORKER-EXIT (code.md §14.4,
	// stream 22 W4) rules that weaker contract deliberately.
	defer {
		env.state.drain_futures_at_exit()
		env.state.drain_workers_at_exit()
		program_env_finish(mut env) // #1597; kept for the call-boundary pump when timers are armed (1387-b)
	}
	// MODULE LOAD — install the program's schema scope before any form is
	// evaluated (RULED: EN-1 P1 / P15). `[of TypeName]` and the §5.4
	// `[:TypeName …]` guard both resolve against this set, and both are
	// specified to refuse at LOAD time, so the set has to exist before
	// evaluation rather than being discovered as directives are reached.
	// Scope install + guard resolution run inside `code.eval` (see
	// ensure_module_loaded) so every evaluation entry shares them; this
	// door adds only the piece that needs the SOURCE TEXT.
	ensure_module_loaded(prog.body, mut env)!
	// cx-core-code#262: a [select …]/[rename …] over a record whose fields the program text fixes
	// is checked here, before any form runs (projection_check.v)
	projection_check(prog.body) or {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: err.msg()
		}
	}
	// P3 — under `--strict`, the exhaustiveness FINDING is a load-time
	// refusal. Same Ring-0 check, same message; strict changes only what
	// a finding costs.
	enforce_strict_exhaustiveness(program_src, mut env)!
	if input.len > 0 {
		doc_node := parse_input_doc(input) or {
			return EvalError{
				code:    'cx-err:CXER0100'
				message: 'parse input: ${err.msg()}'
			}
		}
		env.bind_set('doc', doc_node)
		env.bind_set('input', doc_node)
	}
	// Multi-form top-level program: render EACH top-level form's result
	// (declaration directives omitted), agreeing with the data reading's
	// multi-root emit, rather than silently dropping all but the last (#16).
	// A single-form program keeps the scalar one-shot path below.
	if prog.body is cx.ProgramLiteral {
		if prog.body.kind == .block {
			mut results, forms := eval_top_level_each(prog.body.items(), mut env)!
			// EV-PULL (stream 17 W1): the program-result boundary is
			// where laziness ends — force with the env still alive
			// (err-terminal iterators unwrap to their bare §9.2 err).
			for i in 0 .. results.len {
				results[i] = force_lazy_result(results[i], mut env)
				// R5.13 — classify each result against its OWN form, after
				// forcing. ANY failing top-level form fails the program: a
				// multi-form document that refuses halfway has refused.
				note_top_level_result(results[i], forms[i])
			}
			mut parts := []string{}
			for r in results {
				if r.is_element() && r.element_head().name == closure_sentinel_name {
					return EvalError{
						code:    'cx-err:CXER0291'
						message: fn_not_serializable_message
					}
				}
				rendered := render(r, output_target)!
				if rendered.trim_space().len > 0 {
					parts << rendered
				}
			}
			return parts.join('\n')
		}
	}
	mut result := eval(prog.body, mut env)!
	// EV-PULL (stream 17 W1): force at the result boundary (env alive).
	result = force_lazy_result(result, mut env)
	// R5.13 — classify AFTER forcing: an err-terminal iterator unwraps to its
	// bare §9.2 err here, so checking before the force would miss exactly the
	// lazy shapes stream 17 introduced.
	note_top_level_result(result, prog.body)
	// A function value is opaque and not data-serialisable; reaching a
	// data-emit boundary (program result here) raises CXER0291
	// (E_FN_NOT_SERIALIZABLE, §8.6). (CXER0260 is CANCELLED — an unrelated
	// async code; the prior use of it here was a bug.)
	if result.is_element() && result.element_head().name == closure_sentinel_name {
		return EvalError{
			code:    'cx-err:CXER0291'
			message: fn_not_serializable_message
		}
	}
	return render(result, output_target)!
}

// data_reading_has_program_directive — RULED: CR-9 (#1126). The predicate
// itself moved to Ring 0 (`vcx/cx/program_fmt.v`) with the fmt cone, which is
// its other caller; this is the thin Ring-1 alias that keeps this module's
// existing callers (the eval boundary above, stdlib_diagram.v) spelling it
// unqualified. See cx.data_reading_has_program_directive for the contract.
fn data_reading_has_program_directive(src string) bool {
	return cx.data_reading_has_program_directive(src)
}

// source_has_call_intent scans `src` — skipping `'…'` / `"…"` strings (a
// backslash escapes), `[# … #]` raw blocks and `[; … ]` comments — for a call
// head `[$` followed by a name character, or a call-spread `*` glued to `$`,
// `(` or `[` where an argument may start (after `(`, `,`, whitespace or the
// call head's name). Either is program intent no data reading answers.
fn source_has_call_intent(src string) bool {
	mut i := 0
	for i < src.len {
		ch := src[i]
		if ch == `'` || ch == `"` {
			q := ch
			i++
			for i < src.len && src[i] != q {
				if src[i] == `\\` {
					i++
				}
				i++
			}
			i++
			continue
		}
		if ch == `[` && i + 1 < src.len && src[i + 1] == `#` {
			end := src.index_after('#]', i + 2) or { return false }
			i = end + 2
			continue
		}
		if ch == `[` && i + 1 < src.len && src[i + 1] == `;` {
			end := src.index_after(']', i + 2) or { return false }
			i = end + 1
			continue
		}
		if ch == `[` && i + 2 < src.len && src[i + 1] == `$` {
			c2 := src[i + 2]
			if (c2 >= `a` && c2 <= `z`) || (c2 >= `A` && c2 <= `Z`) || c2 == `_` {
				return true
			}
		}
		// REFUTE-1 on the union: a spread that OPENS the source (`*(1, 2)`
		// alone) is program intent too — it echoed itself as data.
		if ch == `*` && i + 1 < src.len {
			nx := src[i + 1]
			pv := if i > 0 { src[i - 1] } else { `\n` }
			if (nx == `$` || nx == `(` || nx == `[`)
				&& (pv == `(` || pv == `,` || pv == ` ` || pv == `\t` || pv == `\n` || pv == `\r`) {
				return true
			}
		}
		i++
	}
	return false
}

// CXStreamMode names which path eval_code_streaming takes for a given
// (program, target) pair — see eval_code_stream_mode (#821).
pub enum CXStreamMode {
	for_comp      // top-level [?for] comprehension — streamed per yield
	map_directive // top-level (or block-tail) [?map] — streamed per item
	buffered      // no streaming path applies: one-shot, single flush
}

// stream_map_directive extracts the [?map] that the streaming path
// would drive: the whole body, or the LAST statement of a block body
// (the "last expression is the program's value" rule).
fn stream_map_directive(body cx.ProgramNode) ?cx.ProgramDirective {
	// PS-1: a STEPPED [?map] (`[?map …]/x`) is a READ over the whole
	// result — never streamable; decline so the one-shot path applies
	// the step run.
	if body is cx.ProgramDirective && body.name == 'map' && body.path().len == 0 {
		return body
	}
	if body is cx.ProgramLiteral && body.kind == .block && body.items().len > 0 {
		last := body.items()[body.items().len - 1]
		if last is cx.ProgramDirective && last.name == 'map' && last.path().len == 0 {
			return last
		}
	}
	return none
}

// stream_mode_of is THE authority on whether streaming engages. Both
// eval_code_streaming_opts (which takes the path) and
// eval_code_streamable (which answers the question) read it, so a
// caller's answer can never drift from the path actually taken — the
// two-spellings class that bit the def-registration sites (#780).
//
// `target` must already be defaulted ('' → 'text').
fn stream_mode_of(body cx.ProgramNode, target string) CXStreamMode {
	if target != 'text' && target != 'cx' {
		return .buffered
	}
	// Array/map yield or outer forms wrap the WHOLE result (`[…]` /
	// `{…}`); the streamed renderer writes items and (since #823) a
	// sequence wrapper — nothing else. Claiming these shapes emitted
	// per-item lines where the one-shot answer is the wrapped
	// collection (profile-gate [bin]: program-for-yield-map-001-basic,
	// program-for-array-outer-001-preserves). Decline them honestly.
	// PS-1: a STEPPED for-comp (`[?for …]/x`) is a READ over the
	// materialized result — decline streaming so eval_for_comp applies
	// the step run on the one-shot path.
	if body is cx.ProgramForComp && for_comp_streamable(body.clauses)
		&& body.yield_form == .sequence && body.outer_form == .sequence
		&& body.path.len == 0 && body.projection.len == 0 {
		return .for_comp
	}
	// [?map] streams again (#823). It was excluded while its streamed path
	// emitted `[?for]`-style items (`1\n4\n9\n16`) for a program whose
	// one-shot answer is the sequence literal `(1, 4, 9, 16)` — different
	// bytes for the same program, which breaks the contract this surface
	// rests on. The StreamCtx now carries the result's SHAPE, so the
	// sequence wrapper is written by the streaming renderer itself
	// (StreamShape.sequence) and the two paths agree byte for byte. The
	// exclusion's cost went with it: incremental delivery is back,
	// `map-streamed` in par_eval.v is live again, and a 10 MB pass-through
	// no longer buffers the whole result (the #822 memory profile).
	if _ := stream_map_directive(body) {
		return .map_directive
	}
	return .buffered
}

// eval_code_stream_mode reports which path eval_code_streaming WILL
// take for this (program, target), without evaluating anything (#821).
//
// The streaming surface silently falls back to full materialization for
// every shape it cannot stream — correct output, but the whole result
// buffered in memory, which is exactly what a caller reaching for the
// streaming API is trying to avoid. A caller handing over a large input
// can ask FIRST and choose a different program or target instead of
// discovering the cost after paying it.
//
// A program that does not parse reports `.buffered`: the streaming call
// would surface the parse error on the one-shot path.
pub fn eval_code_stream_mode(program_src string, output_target string) CXStreamMode {
	target := if output_target == '' { 'text' } else { output_target }
	if target != 'text' && target != 'cx' {
		return .buffered
	}
	prog := code_parse_program_run(program_src) or { return .buffered }
	return stream_mode_of(prog.body, target)
}

// eval_code_streamable is the boolean form of eval_code_stream_mode:
// true when the output will actually be delivered incrementally.
pub fn eval_code_streamable(program_src string, output_target string) bool {
	return eval_code_stream_mode(program_src, output_target) != .buffered
}

// eval_code_streaming is the streaming counterpart. The render
// output is delivered to `sink` as one or more chunks; concatenating
// all chunks yields the same byte sequence `eval_code` would
// return.
//
// When the top-level program body is `[?for ...]` and the output target
// is 'text' / 'cx' / '' (default), the evaluator routes through
// `eval_for_comp_streamed`: each yielded value is rendered + buffered
// into a 32 KiB chunk and flushed to the sink incrementally. This avoids
// materialising the full result list and the full output string — a
// §11.6 gate 15 throughput requirement.
//
// All other shapes fall back to the one-shot path (`eval_code` →
// single-flush). Adding additional streaming top-levels (labeled-output
// formats) is a follow-up.
//
// A non-zero error returned by `sink` aborts the call with that
// error wrapped as an EvalError(CXER0001) — matching the
// `write_cb != 0` contract in the C ABI sketch §3.3.
pub fn eval_code_streaming(input string, program_src string,
                                output_target string, sink CXStreamSink) ! {
	eval_code_streaming_opts(input, program_src, output_target, sink, false)!
}

// eval_code_streaming_opts adds an `unbuffered` flag: when true, the
// streaming context flushes after every [?for] :yield emit instead of
// batching into 32 KiB chunks. Useful for interactive playgrounds
// where per-item visibility matters more than throughput; not what
// you want for high-volume gate-15 streaming.
//
// cx-examples#249 / cx-core-code#278: the body runs in a frame of its own
// (eval_code_streaming_body, ~8 KB at -O0) pushed onto dead stack this call
// has just zeroed. That frame holds slots only some paths write (the
// streamed-input plan's temporaries among them), and a slot the program's
// path never wrote kept a word the start-up and parse calls had left at
// that address: when a later allocation was carved at the block that word
// named, the conservative stack scan kept it live for the rest of the
// program — prof-052's dropped 2.4 MB array buffer, through every forced
// collection (-d vgc_rootdiag: root=stack frame=code__eval_code_streaming_opts
// fp_off=1000; an lldb watchpoint read the heap address already in the slot
// at entry). One scrub a program.
pub fn eval_code_streaming_opts(input string, program_src string,
                                output_target string, sink CXStreamSink,
                                unbuffered bool) ! {
	if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
		C.cx_stack_scrub(fold_scrub_bytes)
	}
	eval_code_streaming_body(input, program_src, output_target, sink, unbuffered)!
}

@[noinline]
fn eval_code_streaming_body(input string, program_src string,
                            output_target string, sink CXStreamSink,
                            unbuffered bool) ! {
	// cx-core-code#303, as eval_code_parsed: the streamed evaluation's handles end with it
	eval_own := eval_owner_begin()
	defer {
		eval_owner_end(eval_own)
	}
	// #1099 — the streaming entry never reset the R5.13 latch. Harmless for
	// the CLI, which is single-shot, but an in-process caller that streamed
	// after a failing eval inherited the previous verdict. Both entries reset
	// now, so "the most recent eval" means the same thing on either path.
	cx_top_level_err_failure = false
	cx_top_level_err_detail = ''
	compiled_caches_reset() // cx-private#1873, as eval_code
	if program_src.len == 0 {
		return EvalError{
			code:    'cx-err:CXER0100'
			message: 'eval_code_streaming: program source must be non-empty'
		}
	}
	target := if output_target == '' { 'text' } else { output_target }
	// The guards below consult stream_mode_of — the same authority
	// eval_code_stream_mode answers callers with (#821), so the mode a
	// caller is told can never disagree with the path taken here.
	mut parsed := ?cx.Program(none)
	if target == 'text' || target == 'cx' {
		// A program that does not PARSE falls through to the one-shot
		// path rather than erroring here (#822). That path owns the §1.3
		// data-fallback — "a pure-data resource evaluates to itself" —
		// so prose and markup that the program reader cannot lex still
		// evaluate to their data reading.
		//
		// Erroring here broke this function's own byte-equivalence
		// contract: eval_code returned the data reading while
		// eval_code_streaming returned CXER0100 for the same input. It
		// also disagreed with eval_code_stream_mode, which already
		// reports `.buffered` for an unparseable program. Found by
		// routing the CLI through this call — the run surface depends on
		// the fallback for every prose document.
		if prog := code_parse_program_run(program_src) {
				parsed = prog
				body := prog.body
				// cx-core-code#262: the projection check runs before any form, streamed or not
				projection_check(body) or {
					return EvalError{
						code:    'cx-err:CXER0100'
						message: err.msg()
					}
				}
				mode := stream_mode_of(body, target)
				// RULED: 1545-a (#1545) — the streamed shapes below evaluate the
				// top-level form through their own walkers, never through
				// `eval`, so they take `eval`'s position discipline here: the
				// slot is per EVALUATION (snapshot, reset, restore on return)
				// and the form itself is current, so an err a walker builds —
				// the open range's materialisation refusal is one
				// (program-range-open-004) — carries the form's `at=` exactly as
				// the one-shot answer does. A shape that falls through to the
				// one-shot path below re-enters `eval`, which resets again.
				outer_line, outer_col := eval_pos_snapshot()
				eval_pos_reset()
				_, _ := eval_pos_enter(body)
				defer {
					eval_pos_leave(outer_line, outer_col)
				}
			if mode == .for_comp && body is cx.ProgramForComp {
				mut env := new_env()
				defer {
					env.state.drain_futures_at_exit()
					env.state.drain_workers_at_exit()
					program_env_finish(mut env) // #1597; kept for the call-boundary pump when timers are armed (1387-b)
				}
				// The streamed-INPUT fast path (§11.6 gate-15; stream 17 W5):
				// for the canonical `[?for [in $u $doc/user] [yield $u]]`
				// shape over a safe input, pull top-level children one at a
				// time instead of materializing the whole document. Declines
				// (pre-emission, losslessly) fall through to the materializing
				// path below — see code/streamed_input.v for the posture.
				if input.len > 0 {
					if plan := streamed_input_plan(body, program_src) {
						if streamed_input_safe(input) {
							mut sctx := new_stream_ctx(target, sink)
							if unbuffered {
								sctx.threshold = 1
							}
							finished := eval_for_comp_streamed_input(body, plan, input, mut env, mut sctx) or {
								// §9.2 / #348(a): err-valued guard → the err value
								// becomes the stream's remaining output (the same
								// unwind the materializing arm performs below).
								if err is EvalError && err.code == err_guard_passthrough_code
									&& err.cause_set {
									sctx.emit_node(err.cause)!
									sctx.finish()!
									return
								}
								return err
							}
							if finished {
								sctx.finish()!
								return
							}
						}
					}
				}
				if input.len > 0 {
					doc_node := parse_input_doc(input) or {
						return EvalError{
							code:    'cx-err:CXER0100'
							message: 'parse input: ${err.msg()}'
						}
					}
					env.bind_set('doc', doc_node)
					env.bind_set('input', doc_node)
				}
				mut ctx := new_stream_ctx(target, sink)
				if unbuffered {
					ctx.threshold = 1
				}
				eval_for_comp_streamed(body, mut env, mut ctx) or {
					// §9.2 / #348(a): an err-valued [?for] guard unwinds as the
					// internal passthrough; in the streaming mode the err value
					// becomes the stream's (remaining) output — the closest
					// streaming analog of "the err is the form's result".
					if err is EvalError && err.code == err_guard_passthrough_code
					   && err.cause_set {
						ctx.emit_node(err.cause)!
						ctx.finish()!
						return
					}
					return err
				}
				ctx.finish()!
				return
			}
			// streaming: top-level [?map] (with or without
			// :par) emits each result via the StreamCtx as workers complete.
			// Gives the playground per-item progress visibility for parallel
			// map demos. [?reduce] is excluded — it yields a single value;
			// streaming gains nothing.
			//
			// cx.Programs with sibling top-level expressions (e.g. a trailing
			// `[# comment #]` block — the playground inlines per-example
			// notes this way) parse to a `block` literal; we route through
			// the streaming path when the LAST top-level statement is a
			// map directive, evaluating earlier statements eagerly for
			// their effects (matching the standard "last expression's
			// value is the program's value" rule from parser.v).
			// Gated on the MODE, not just on the shape, so the dispatch and
			// the predicate can never disagree about which path a program
			// takes — the two-spellings drift this whole authority exists to
			// prevent.
			if mode == .map_directive {
				if md := stream_map_directive(body) {
					mut env := new_env()
					defer {
						env.state.drain_futures_at_exit()
						env.state.drain_workers_at_exit()
						program_env_finish(mut env) // #1597; kept for the call-boundary pump when timers are armed (1387-b)
					}
					// The streamed-INPUT fast path for the map shape (#845).
					// `[?map $doc/user [using …]]` is the same access shape as
					// `[?for [in $u $doc/user] …]`, so it qualifies under the
					// same preconditions and declines (pre-emission, losslessly)
					// to the materializing path below. Without this the source
					// expression materialized the whole document while the
					// results streamed — a growing live set that decayed
					// 2.0 → 0.8 MB/s within a single process and failed the
					// §11.4.4 jitter clamp for a different reason than #804's.
					// ONLY when the [?map] IS the whole program body. A BLOCK body's
					// earlier siblings are evaluated for their effects (def /
					// closure registration, mutations) BELOW this point, so a fast
					// path taken here would resolve `:using` against an
					// environment those siblings had not populated yet —
					// measured: `[?def bump …] [?map … [using [?fn ($u) [$bump
					// $u]]]]` yielded three `no callable "bump"` errs instead of
					// three `[bumped …]`. Hoisting the sibling loop above the fast
					// path is NOT the fix either: a walk that then DECLINES would
					// leave the materializing path to run those effects a second
					// time, and a mutation is not idempotent. So the lane declines
					// the shape outright — it is the conservative direction, and
					// the shape gate 15 measures is a bare [?map].
					if input.len > 0 && body is cx.ProgramDirective {
						if plan := streamed_map_plan(md, program_src, mut env) {
							if streamed_input_safe(input) {
								mut sctx := new_stream_ctx(target, sink)
								sctx.shape = .sequence
								if unbuffered {
									sctx.threshold = 1
								}
								finished := eval_map_directive_streamed_input(md, plan,
									input, mut env, mut sctx)!
								if finished {
									sctx.finish()!
									return
								}
							}
						}
					}
					if input.len > 0 {
						doc_node := parse_input_doc(input) or {
							return EvalError{
								code:    'cx-err:CXER0100'
								message: 'parse input: ${err.msg()}'
							}
						}
						env.bind_set('doc', doc_node)
						env.bind_set('input', doc_node)
					}
					// Evaluate any earlier sibling top-level expressions for
					// their effects (closure / def registration, mutations).
					// The map directive is the program's value and gets the
					// streaming treatment.
					if body is cx.ProgramLiteral && body.kind == .block {
						for i, sibling in body.items() {
							if i == body.items().len - 1 {
								break
							}
							eval_node(sibling, mut env)!
						}
					}
					mut ctx := new_stream_ctx(target, sink)
					// A [?map] result is an iterator, which renders as a
					// SEQUENCE LITERAL one-shot — so the streaming renderer
					// writes that container too (#823).
					ctx.shape = .sequence
					if unbuffered {
						ctx.threshold = 1
					}
					eval_map_directive_streamed(md, mut env, mut ctx)!
					ctx.finish()!
					return
				}
			}
		}
	}
	// Fallback: one-shot, single-flush.
	out := eval_code_parsed(input, program_src, output_target, parsed)!
	sink(out) or {
		return EvalError{
			code:    'cx-err:CXER0001'
			message: 'eval_code_streaming: sink callback failed: ${err.msg()}'
		}
	}
}

// fixture_doc_node is the `[in-cx]` binding every grader shares (the corpus
// verb, the V fixture graders, the profile gate): the FIRST element of the
// input's SEMANTIC reading — anchors and merges resolved, as the CLI's `$doc`
// is (ANC-1) — so a case over `&anchor` / `*merge` answers what
// `cx --data=FILE` answers (cx-private#1718 item 2). none when the input does
// not parse or holds no element.
pub fn fixture_doc_node(in_cx string) ?cx.Node {
	parsed := cx.parse(in_cx) or { return none }
	doc := cx.resolve_document(parsed) or { parsed }
	for n in doc.elements {
		if n.is_element() {
			return n
		}
	}
	return none
}

// parse_input_doc parses the `$doc` input. The implicit doc-binding
// is the first top-level element from `input` — matching the
// `code_eval_fixtures_test.v` convention. If the input parses
// but contains no element (only text / comments / processing
// instructions), the doc-binding is left unset.
fn parse_input_doc(input string) !cx.Node {
	// ANC-1: `$doc` is the SEMANTIC reading — resolve aliases/merges before
	// binding, so CXPath over the input agrees with strict canonical (an
	// alias child counts as its referent, a merge host carries its
	// inherited attrs/items).
	parsed := cx.parse(input) or { return error(err.msg()) }
	doc := cx.resolve_document(parsed) or { return error(err.msg()) }
	// R-A2 binding contract (2026-08-25): exactly ONE top-level element →
	// bind the root element (the platform's `$doc/field` idiom; leading
	// comments neither count against uniqueness nor join the bound value).
	// Several roots → bind the DOCUMENT node, navigated per the document
	// row — the previous behavior silently dropped every root but the
	// first, which was a defect, not a contract.
	mut root := ?cx.Node(none)
	mut n_elements := 0
	for n in doc.elements {
		if n.is_element() {
			n_elements++
			if n_elements == 1 {
				root = n
			}
		}
	}
	if n_elements == 1 {
		return root or { return error('input document contains no element') }
	}
	if n_elements > 1 {
		return cx.doc_to_node(doc)
	}
	return error('input document contains no element')
}

