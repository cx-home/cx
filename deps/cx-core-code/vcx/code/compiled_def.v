@[has_globals]
module code

import cx
import os
import sync

// ── compiled defs (cx-private#1836 step 2, cx-core-code#64 route (a)) ───────
//
// A pure [?def] whose body stays inside a small numeric subset — literals, its
// parameters and the names its own [?let] / [?loop] bind (resolved to SLOTS
// once), the arithmetic and comparison heads, [?if], [?let], [?loop] with
// [break] / [continue], calls to pure builtins and to the defining scope's
// defs — is compiled ONCE, when the def is registered, into a tree the
// evaluator runs with its locals in an array: no MatchEnv, no frame, no name
// lookup, no per-node prologue. Everything else keeps the tree walker.
//
// THE BAIL RULE. The compiled tree answers only the success path it was built
// for. Anything else — an operand that is not a number of the fast kinds, an
// overflow, a callee's err value, a [continue] with the wrong arity, an
// unbound free name — makes the run answer none, and the caller evaluates the
// call again with the walker from the start. That is sound because only pure
// defs compile (declared_impure false, no effects, not idempotent, not memo):
// re-running them observes nothing, and the walker then produces the exact
// answer, err value, position and message it always did. The F4 evaluation
// budget counts walker steps, so a budgeted evaluation never takes this path.

// compiled_defs_off — CX_COMPILED_DEFS=0 keeps every def on the walker: the
// differ the compiled path is checked against (the same corpus both ways).
const compiled_defs_off = os.getenv('CX_COMPILED_DEFS') == '0'

// compiled_off_skip — a test that asserts the compiled path itself (its
// allocations, its frames, which defs compile) cannot pass with that path
// switched off; it calls this first and returns when it answers true, and the
// skip names the test in the output so an off-arm run shows what it did not read.
fn compiled_off_skip(test_name string) bool {
	if compiled_defs_off {
		println('SKIP ${test_name}: asserts the compiled path, which CX_COMPILED_DEFS=0 switches off')
		return true
	}
	return false
}

// compiled_runs_cap — a CompiledDef's run count is written while it still
// decides anything (the native backend's hotness at 64, the bail ratio
// bails*16 > runs); past it the count stands. The write on EVERY call was a
// store to one CompiledDef — shared by every [par] worker running that def —
// and to the global witness: six workers bounced those cache lines on each of
// binary-trees' 14M node constructions (cx-private#1836: [par] burned 1.94x
// the serial CPU for a 1.6x wall gain; two serial processes side by side
// showed no such inflation).
const compiled_runs_cap = u64(1) << 16

// g_top_evals counts the top-level evaluations this process has begun (compiled_caches_reset), up
// to 2. cx-core-code#368 P7's load-quiet epoch promotes what is live at its mark termination for
// good, which is sound for one evaluation a process (the CLI: the forced defs are its code until
// exit) but not across evaluations: a corpus case's by-path modules and their forced defs die
// with the case, and an epoch taken inside one kept them (corpus_case_compiled_retention_test:
// 1.8 MB a case past the #387 reset). So a def forced in a second evaluation is not noted.
__global g_top_evals = u32(0)

// g_quiet_note: whether force() notes a forced def to the collector's load-quiet epoch at all
// (module_lazy.v). true: cx-core-code#407 turned it off (0bd7a41f7) and DESIGN-407 rev 3 turned it
// back on — guide_build's loss was a stale pre-K1 V compiler binary over the K1 runtime (cx-home/v#120
// arm U), not the epoch. A test may switch it off.
__global g_quiet_note = true

__global (
	// g_bok_probe: count name_shadowed's checks (g_bok_checks) and the runs of
	// a compiled def body that is neither effectful nor a lambda's (g_bok_runs) —
	// the witness of compiled_bok_memo_test.v (cx-private#1923)
	g_bok_probe  bool
	g_bok_checks u64
	g_bok_runs   u64
)

__global (
	// g_jsl_probe: count the joins of slices made at their final size
	// (exec_call_d_jsl; g_jsl_runs) — the witness of
	// compiled_join_slices_test.v (https://github.com/cx-home/cx-core-code/issues/297);
	// g_jsl_enters counts the compiled tree's runs of such a join, fused or not
	g_jsl_probe  bool
	// g_impure_compiles counts the impure defs (a command, or a def with
	// [effects]) given a compiled tree for native code (a tree_eff def under
	// `cx run` is not counted, DESIGN-413) — the witness of
	// jit_impure_compile_test.v (https://github.com/cx-home/cx-core-code/issues/371)
	g_impure_compiles u64
	g_jsl_runs   u64
	g_jsl_enters u64
	// g_jsl_tries counts run_jsl_light's entries: the calls that asked for the
	// light run, answered or refused (compiled_call_light_try_test.v,
	// https://github.com/cx-home/cx-examples/issues/249)
	g_jsl_tries u64
	// g_jsl_checks counts the times a join of slices resolved its names in full
	g_jsl_checks u64
	// g_cnt_lane counts the compiled `[$count X]` calls of an array X answered
	// without the builtin's argument array (exec_call_b; cx-core-code#297 fix 3)
	g_cnt_lane u64
	// g_jsg_enters counts the compiled tree's runs of a get written as
	// `[$array:get A I]`, g_jsg_lane those answered on the call from a memo of
	// the site's resolution (exec_call_d_jsg; cx-core-code#297 fix 4)
	g_jsg_enters u64
	g_jsg_lane   u64
	// g_jsl_one_block counts the fused joins whose answer is ONE heap block, the
	// ArrayNode with its items laid out inside it (cx-core-code#297 fix 5)
	g_jsl_one_block u64
	// g_jsl_reused counts the fused joins that wrote their answer in the block of
	// a loop's own dead array (exec_cont_ru; cx-core-code#297, compiled_loop_reuse_test)
	g_jsl_reused u64
	// g_jsl_light counts the calls of a def whose body is a pure fused join run
	// without the run's entry (run_jsl_light; cx-core-code#297)
	g_jsl_light u64
	// g_native_try_off: a test's run reads native as off, as CX_NATIVE=0 does
	// (native_is_off; the cell of cx-core-code#297 runs CX_NATIVE=0)
	g_native_try_off bool
	// g_ru_spare_used counts the first flips of a loop run written in the
	// thread's spare block (ru_spare_take; cx-core-code#297 lever 3a; test probe)
	g_ru_spare_used u64
	// g_jsl_span_flat counts the join pieces read off a plain array's node
	// (jsl_span; cx-core-code#297 lever 4c; test probe)
	g_jsl_span_flat u64
)

// the loop-carried reuse token (https://github.com/cx-home/cx-core-code/issues/297,
// exec_cont_ru -> exec_call_d_jsl): set for one call of the def g_ru_cd, whose root
// join may write its answer in g_ru_node's block when g_ru_offer; the join answers
// the block it made or wrote (g_ru_out) and whether it wrote (g_ru_wrote). The node
// is the loop slot's own value, which keeps the block; no collector root is needed.
@[thread_local]
__global (
	g_ru_cd    voidptr
	g_ru_node  cx.Node
	g_ru_offer bool
	g_ru_out   voidptr
	g_ru_wrote bool
)

// the spare block of a loop-carried join (https://github.com/cx-home/cx-core-code/issues/297,
// lever 3a): the block a [?loop]'s last flip made or wrote is dead once the loop
// — its def's whole body — breaks with a number; the next run of a reuse loop on
// the same thread writes its first flip there (ru_spare_take) instead of making a
// new array (fannkuch-redux: one array per flips call). One entry per thread in a
// process-wide table, as the collector scans globals and not thread-local
// storage; the thread's index is thread-local (0 none yet, -1 the table full).
__global (
	g_ru_spares     [2048]cx.Node
	g_ru_spare_next u64
	// the indexes given back (ru_spare_release): a stack under a spin flag,
	// written at a thread's first take and at a [par] worker's end only
	g_ru_free_lock u32
	g_ru_free_n    int
	g_ru_free      [ru_spare_threads]u16
)

@[thread_local]
__global (
	g_ru_spare_ix int
)

// lever 4b (https://github.com/cx-home/cx-core-code/issues/297): a second spare
// entry per thread (the dead argument block of a flips call beside its last
// flip's block), and the hand-over of an owned argument: g_jsl_fresh — the block
// a pure join answered fresh (made, or a spare it wrote) on this thread;
// g_ru_arg / g_ru_arg_cd — the owned argument block of the call of def
// g_ru_arg_cd now starting; g_ru_arg_dead — that block once its loop broke with
// a number (the caller puts it in the table when the call answered)
__global (
	g_ru_spares2 [2048]cx.Node
	// lever 7 (https://github.com/cx-home/cx-core-code/issues/297): per thread
	// (ru_spare_slot's index), a stack of compiled runs' comprehension buffer
	// tables (CRun.fbufs) and a stack of fold_for yield buffers (lever 5 kept
	// one) — a run takes one at its first comprehension and gives it back when
	// it ends, a fold when it has folded; a recursion d deep holds d of them,
	// made once. Globals, as the collector scans globals and not thread-local
	// storage
	g_ftab_pool [ru_spare_threads]FtabStack
	g_nbuf_pool [ru_spare_threads]NbufStack
	// lever 8 (https://github.com/cx-home/cx-core-code/issues/297): per thread,
	// the packed block (Element + items, cx.mk_element_packed_at) of a
	// comprehension's answer that died as the owned argument of a pure call
	// answering a number or a record of numbers, and its item capacity — the
	// next comprehension's answer is laid out there (exec_for_xb)
	g_seq_spares [2048]SeqSpare
	// the record slice (https://github.com/cx-home/cx-core-code/issues/297): per
	// thread, a stack of dead record blocks (cx.mk_shaped_map_block) — the items
	// of a comprehension answer that died with it at lever 8's give-back, each
	// the fresh record of its yield and a record of numbers; exec_map_lit and
	// the compact tier's record build take one of the literal's shape before
	// they allocate (rec_block)
	g_rec_spares [256]RecSpares
)

// FtabStack / NbufStack — a thread's stack of spare comprehension buffer tables
// and of fold yield buffers (lever 7): a count and fixed slots, one struct per
// thread (over 520 B: no two threads' stacks share a line); a stack never
// grows — past ftab_pool_max a table or buffer is left to the collector
struct FtabStack {
mut:
	n int
	t [ftab_pool_max][][]cx.Node
}

struct NbufStack {
mut:
	n int
	b [ftab_pool_max][]cx.Node
}

// RecSpares — one thread's dead record blocks: 512 B, four cache lines of its
// own. A recursion that hands a comprehension of its own calls to a fold holds
// the records of every level at once — tally at k holds k·(k-1)/2 of them, 36
// at fannkuch-redux 12's nine levels — and the stack holds them all between two
// calls: a stack of 15 dropped six a tally at 7 and made six again (384 B a
// call, 36 KB a [par] task at 12 — interp-tier-i probe 11-27)
struct RecSpares {
mut:
	n   int
	blk [63]voidptr
}

const rec_spare_max = 63

// SeqSpare — a thread's spare packed answer block (lever 8): 16 B, eight
// entries apart (ru_spare_stride), so no two threads' entries share a line
struct SeqSpare {
mut:
	blk voidptr
	cap int
}

@[thread_local]
__global (
	g_jsl_fresh   voidptr
	// lever 8: the packed block of the comprehension answer exec_for_xb made last
	// on this thread (exec_call_d_small reads it after an argument that is a
	// comprehension)
	g_for_fresh voidptr
	// the record slice: the block of the record exec_map_lit / the compact tier
	// built last on this thread (for_step reads it after a yield), and whether
	// every item of g_for_fresh's answer was its yield's fresh record
	g_rec_fresh     voidptr
	g_for_fresh_rec bool
	g_ru_arg      voidptr
	g_ru_arg_cd   voidptr
	g_ru_arg_dead voidptr
)

__global (
	// the live witness that the compiled path ANSWERED (not silently bailed
	// every time), asserted by test_compiled_defs_engage_and_agree
	g_compiled_def_runs u64
	// the walker-hosted bodies (a [?loop], [?reduce] or [?for] the walker
	// meets) that answered compiled or native, not bailed back to the walker
	g_compiled_hosted_runs u64
)

fn C.atomic_fetch_add_u64(voidptr, u64) u64

fn C.atomic_load_u64(voidptr) u64

// cd_count counts a compiled run of `m` (cx-core-code#145): every [par] worker
// running the def counts into the same fields, so each count is an atomic add
// (a plain ++ on two workers at once lost one of the two). A bail always
// counts — a def leaves the compiled path after a few, so its bails stop by
// themselves; an answered run counts while the def's runs are under
// compiled_runs_cap, and g_compiled_def_runs with it, so the global counts
// each def's first compiled_runs_cap answers exactly.
fn cd_count(m &CompiledDef, ok bool) {
	if !ok {
		C.atomic_fetch_add_u64(voidptr(&m.bails), 1)
	} else if C.atomic_load_u64(voidptr(&m.runs)) < compiled_runs_cap
		&& C.atomic_fetch_add_u64(voidptr(&m.runs), 1) < compiled_runs_cap {
		C.atomic_fetch_add_u64(voidptr(&g_compiled_def_runs), 1)
	}
}

// compiled_def_runs reports how many compiled runs answered in this process.
// Test/diagnostic surface.
pub fn compiled_def_runs() u64 {
	return g_compiled_def_runs
}

// compiled_hosted_runs reports how many walker-hosted bodies answered on the
// compiled tree or the native backend in this process (run_compiled_hosted).
// Test/diagnostic surface.
pub fn compiled_hosted_runs() u64 {
	return g_compiled_hosted_runs
}

// binding_shadows_def reports whether the evaluating frame binds `name` to
// something other than the def `ds` holds under that name. A program's
// top-level [?def] binds its own value in the frame (eval_def's
// mk_def_value) beside the scope's closure; that binding IS the def, so a
// compiled or native call of the def through the scope answers what the
// walker's call through the binding answers (cx-private#1836: a top-level
// [?loop] calling a program def bailed on its first call and the whole loop
// re-ran on the walker, ~4x slower than the same loop in a def body). Any
// other binding of the name (a [?let] of a lambda, a module def's value, a
// redefinition the scope has not seen) shadows the def: the caller bails.
fn binding_shadows_def(env &MatchEnv, name string, ds &Scope) bool {
	v := env.bind_peek(name) or { return false }
	return value_shadows_def(v, name, ds)
}

// value_shadows_def is binding_shadows_def over the bound value V itself: false
// when V is the def's own value (the closure the scope holds under the name).
// A compiled lambda captures the top-level def it calls under the def's name
// (compiled_lambda_capture reads the frame), so its call reads the capture the
// same way (call_d_closure).
fn value_shadows_def(v cx.Node, name string, ds &Scope) bool {
	if isnil(ds) || !v.is_element() {
		return true
	}
	el := v.element()
	if el.name != closure_sentinel_name {
		return true
	}
	ov := el.opaque() or { return true }
	if ov is ClosureBox {
		tp := scope_closure_ptr(ds, name)
		if isnil(tp) {
			return true
		}
		cl := ov.cl
		if cl.defining_scope != tp.defining_scope || cl.lazy != tp.lazy
			|| cl.compiled_ != tp.compiled_ || cl.body_.len != tp.body_.len
			|| (cl.body_.len > 0 && cl.body_.data != tp.body_.data) {
			return true
		}
		return false
	}
	return true
}

enum CK {
	lit
	local
	free
	path
	map_
	for_
	cast
	reduce
	arr
	seq
	logic
	op
	if_
	let_
	loop_
	brk
	cont
	call_b
	call_d
	// call_e: a call of an impure native the stdlib chain answers (`sql-query`),
	// compiled only in a [?fn] body (compiled_lambda_for): the run makes the call
	// and logs it (exec_call_e); a bail after it replays the log (eff_replay)
	call_e
	match_
	// scan_seq: [?to-sequence [?scan SRC [using [?fn ($a $x) …]] [init I]]]
	// (reduce's layout; the answer is init then every step's value)
	scan_seq
	// to_seq: [?to-sequence E] over a plain sequence
	to_seq
	// iter_: [?take N S] / [?drop N S] / [?chunks N S] as a value (CN.name
	// is the directive; kids are the count and the source): the walker's
	// own lazy combinator over a materialized source, forced at once
	// (cx-private#1934 s2b: fasta's letters and main, pi-digits' main);
	// [?zip S1 S2 …] alike (name 'zip', kids the two or more sources: the
	// walker's n-ary stepper, stopping at the shortest — fasta's rows,
	// k-nucleotide's, regex-redux's and reverse-complement's pairs)
	iter_
	// wlit: a constant literal the tree does not build itself — an element
	// literal with attributes, slots or a typed head, an empty map, a map or
	// element whose shape the tree's own kinds leave out (CN.asts[0] the
	// literal): eval_literal answers it per evaluation, the walker's own
	// reading of it (cx-private#1974)
	wlit
	// fcomp: a comprehension over columnar data (CCtx.col_comp; CN.asts[0]
	// the comprehension, or the [?to-array] / [?to-sequence] / [?to-map] of
	// it) handed to the columnar engine — the interpreter's own evaluation
	// of the node (its fused passes and kernels), the names it reads bound
	// from their slots as for .wlit (CN.keys / CN.slots / kids); a
	// comprehension there the columnar pass declines is counted
	// (g_for_declined) and named a fall by the native site
	// (cx-private#2047; the native census's items K and O)
	fcomp
	// else_: [?else E D] (cx-private#1981) — E's value unless it is absent
	// (then D's); an err or a throw in E bails, so the walker applies
	// eval_else's whole rule (the E_NO_CALLABLE and resource pass-throughs)
	else_
	// elem_: [?element NAME …] built by the tree on an impure def's tree
	// (https://github.com/cx-home/cx-core-code/issues/413 P5): kids[0] the
	// name, then per item (CN.kinds) an [?attr]'s name and value ('attr'), a
	// [?splice]'s operand ('splice'), a child's value ('val') or none (a
	// bare text run, 'text': CN.keys[i]); CN.asts the items. Every effect call
	// in it is a node of the tree, made and logged in the walker's order
	// (exec_elem); any answer the walker refuses or propagates bails
	elem_
	// str_: [?str "… {hole} …"] — CN.kinds is 'lit' / 'hole' per slot,
	// CN.keys the literal pieces, kids the holes in order; each hole
	// rendered as the walker renders it (render_str_hole_value), a
	// non-scalar or secret hole bails (cx-private#1934 s2b: pi-digits',
	// binary-trees', k-nucleotide's and regex-redux's report lines)
	str_
	// region: [?rate-limit] / [?circuit-breaker] / [?timeout] / [?retry] in a
	// plain impure def's tree (DESIGN-413 R): one logged region of the run's
	// effect log (exec_region, compiled_effects.v). CN.name the form; kids its
	// config slots in the form's order (region_slots), CN.keys one per kid ('':
	// the kid's value, 'D<text>': a duration literal, 'A': absent) then the
	// directive's line:col and, for [?retry], backoff and jitter; fbody the body
	region
}

// CArm is one [case PATTERN …] arm of a compiled multi-arm [?match]: the
// pattern decided by structural_match (#1139), the names it binds and the
// slots they take in the arm's body.
// cn_no_* — the shared empty arrays an empty array field of a tree node (CN),
// a match arm (CArm), a comprehension (CFor) or its step (CForStep) starts
// from. Under vgc an empty array literal takes a 16 B block of its own, and a
// CN has nine array fields that are nearly always empty: flow saga 300 kept
// ~2 MB more live once DESIGN-413 compiled ~128 more defs
// (https://github.com/cx-home/cx-core-code/issues/425, lever 2 step A,
// design-core422b 14:08 ET 12-12). A cap-0 array is never written in place:
// its first push makes a buffer of its own (compiled_cn_empty_fields_test.v).
const cn_no_kids = []&CN{}
const cn_no_ints = []int{}
const cn_no_strs = []string{}
const cn_no_steps = []cx.ProgramPathStep{}
const cn_no_asts = []cx.ProgramNode{}
const cn_no_arms = []CArm{}
const cn_no_fsteps = []CForStep{}

// cn_no_cold: the one cold record every tree node starts on (CN.c; step B of
// https://github.com/cx-home/cx-core-code/issues/425). Nothing writes it: a
// write goes through CN.cold() (compiled_cn_split_test.v guards it).
const cn_no_cold = &CNCold{}

struct CArm {
	pat   cx.ProgramNode
	names []string = unsafe { cn_no_strs }
	slots []int    = unsafe { cn_no_ints }
	// arr_n: the pattern is an array literal of N plain binders ([$a, $b]:
	// no path, rest, type test or nested pattern) — structural_match_seq's
	// closed-arity answer read directly: an element named the array marker
	// with exactly N items, item j bound to arr_slots[j] (-1: `$_`). -1 when
	// the pattern is any other shape (structural_match decides it).
	arr_n     int   = -1
	arr_slots []int = unsafe { cn_no_ints }
}

// CNCold: a tree node's cold record (https://github.com/cx-home/cx-core-code/issues/425
// step B, DESIGN-425 layout A): on flow saga 300 one node in nine makes one
// (wlit, for_, nested call_d, seq, match_). A node without one points at
// cn_no_cold, whose fields keep their defaults: CN.cold() makes the record a
// write needs. Compile-time fields are written before the def is published.
// ks and jsl_memo are run-time caches: a node without a record takes one at
// its first store (site_kernel_x, jsl_memo_store_m), published by one pointer
// store as chit / phit are — a [par] worker that races it builds a record of
// its own and one cache entry is dropped; such a node never held compile-time
// cold fields (it would have a record already), so nothing else is lost.
@[heap]
struct CNCold {
mut:
	// map_: the literal's keys, their effective kinds and value ASTs (the
	// bare-word reading of a value, bare_collection_item_string)
	keys  []string         = unsafe { cn_no_strs }
	kinds []string         = unsafe { cn_no_strs }
	asts  []cx.ProgramNode = unsafe { cn_no_asts }
	// iter_ fn_val: the [?fn]'s body compiled in its holder's context, its
	// parameters slots of the holder (pslots) — native code inlines a call
	// of the value (cx-private#2051: n-body's offset calls its [?fn] by
	// key); nil when the body is outside the subset. The compiled tree
	// runs the value as a closure (exec_fn_val) and never reads these.
	fbody  &CN = unsafe { nil }
	pslots []int = unsafe { cn_no_ints }
	// fcomp alt: a stream reader call's own compile as plain calls
	// (stream_reader_call — [$NS:join CHAIN SEP], a case verb over one), its
	// lambdas' bodies in place (while_lazy's fbody): native code reads the
	// chain as one loop (gen_ljoin, https://github.com/cx-home/cx-private/issues/2121);
	// nil when it does not compile. The compiled tree runs the .fcomp node
	// (the walker's reader) and never reads it.
	alt &CN = unsafe { nil }
	// wlit: an element literal's plan (pel_plan; cx-core-code#455) — the
	// hole builds it with pel_build instead of eval_literal; nil for none
	pel &PElPlan = unsafe { nil }
	// pkids: the plan's expression items as nodes of the tree (pel_kids), in
	// written order; empty: the hole builds by pel_build over its bound names
	pkids []&CN = unsafe { cn_no_kids }
	// match_: the [case] arms (kids[1 + i] is arm i's body; kids[0] the
	// scrutinee; with slot 1 the last kid is the [else] body)
	arms []CArm = unsafe { cn_no_arms }
	// cont: that [continue] and the slot it carries (cn_loop_reuse)
	ru &CRu = unsafe { nil }
	// loop_: the first slot cn_loop_reuse marked (its every read in the body a
	// get, a break or a marked [continue]'s operand), -1 none
	ru_s int = -1
	// klet: an .fcomp node a [?let] binds — the name and the let's later clauses and body
	// (cx-core-code#309: the join's keep hint is set from them around its evaluation,
	// fcomp_eval_keep, as let_value_eval sets it for the walker); one pointer, so a CN and a
	// native host site (NHost.klet) grow by 8 bytes, not 48 (native_try_frame_test's bar)
	klet &FjLet = unsafe { nil }
	// jsl: the scope its names were last found to be the natives' forwarders in
	// (JslMemo, exec_call_d_jsl)
	jsl_memo &JslMemo = unsafe { nil }
	// nest_cd / nest_slots (cx-private#1934, lever 6): a call_d with a def
	// call among its arguments runs as one native unit of its own when the
	// def's body is refused as a whole — nest_cd's root is this subtree with
	// every local slot renumbered to its index in nest_slots (nest_mark), so
	// the unit's parameters are the slots the subtree reads. CRun tries it
	// before evaluating the call (exec_call_d_nested): a tree the inner call
	// builds for the outer one never leaves the arena (binary-trees' stretch
	// `[$check [$tree $stretch]]` ran as two native calls with the 2^18-node
	// tree converted to walker nodes and back between them). Set once when
	// the def compiles, before the def is published.
	nest_cd    &CompiledDef = unsafe { nil }
	nest_slots []int        = unsafe { cn_no_ints }
	// ks: the kernels of this node as a site — a [?reduce]'s step, a
	// comprehension's [yield] — its inputs the run's slots (compiled_kernel.v,
	// CRun.site_kernel; https://github.com/cx-home/cx-core-code/issues/308)
	ks KSlot
}

@[heap]
struct CN {
mut:
	// the fields are grouped by alignment — the pointers and arrays first, then
	// the 4-byte and 1-byte fields packed at the end — so that no padding takes the
	// node past its 256 B size class (https://github.com/cx-home/cx-core-code/issues/425
	// step B: in declaration order the fields after the split padded it to 272 B)
	// every field is written after the node is made: node_inner makes a node with cn_new() and assigns its
	// fields, where a `&CN{…}` literal a shape kept one CN (424 bytes) of its frame for each of its 42 literals —
	// a 24,576-byte frame a level of a recursion (https://github.com/cx-home/cx-private/issues/2052)
	// c: the fields only rare kinds use (map literals, matches, nested units,
	// native bodies, kernel sites; https://github.com/cx-home/cx-core-code/issues/425
	// step B) — every node starts on the one shared empty record cn_no_cold, a
	// read answers its empty value with no test, and a write goes through
	// cold(), which gives the node a record of its own first. Never write n.c.x
	// in place: write n.cold().x.
	c    &CNCold = unsafe { cn_no_cold }
	k    CK
	slot int
	v    cx.Node
	name string
	kids []&CN = unsafe { cn_no_kids }
	// let_: the binding slots, one per kids[i] (i < slots.len); the body is
	// the last kid. loop_: the same for the loop names' initial values.
	slots []int = unsafe { cn_no_ints }
	// path: the member steps read off kids[0] (apply_value_path's)
	steps []cx.ProgramPathStep = unsafe { cn_no_steps }
	// for_: the comprehension's clauses and yield
	fr &CFor = unsafe { nil }
	ok_state voidptr
	ok_gen   u64
	// chit (cx-examples#249): a call_d site's resolved closure (CCallHit),
	// published by one pointer store; cmiss counts the records it built (a
	// site that meets many scopes stops building them, crun_chit_cap)
	chit  &CCallHit = unsafe { nil }
	// mshape / mshape_no (cx-examples#249): a map literal's MapShape
	// (cx-private#1925), built at its first evaluation when every key is a plain
	// string key and the keys make one; mshape_no once they do not. Written
	// racily by [par] workers: every writer builds an equal shape, a reader
	// takes whichever pointer it sees, and a shaped map carries its own.
	mshape    &cx.MapShape = unsafe { nil }
	// phit (cx-examples#249): a one-name path read's inline cache — the last
	// MapShape it read a shaped map of and the name's position in it, as ONE
	// immutable record published by one pointer store, so a [par] reader never
	// pairs one shape with another's position. A hit is that same shape, so
	// the position is the scan's own answer. pmiss counts the records built; a
	// site that sees many shapes stops building them (crun_phit_cap).
	phit  &CPathHit = unsafe { nil }
	// rhit: a call_e site's route and argument-slot answer (CallRoute, builtin_route.v)
	rhit  &CallRoute = unsafe { nil }
	// call_b: 1 + the builtin call's index in its def (1..64), 0 past 64 —
	// its bit in CRun.bok once a run found the name unshadowed
	bidx int
	// span_id: the node's source position in CompiledDef.spans (0: none)
	span_id int
	// cw: the walker's eval_node entries for this node's straight-line block —
	// itself (sw, or swt in a tail position) and every kid it always evaluates;
	// a branch's kid (if_'s clauses, and/or past the first operand, a match
	// arm) keeps its own cw, added when taken. A count-only budget takes the
	// tree with these steps (https://github.com/cx-home/cx-core-code/issues/438 S2;
	// cn_count_weights)
	cw i32
	// eff: what evaluating the node may do beyond computing its value
	// (none = pure); the node's own effects and its children's
	eff CEff
	// path: the step over a call_e is one plain `@name` the native may answer
	// alone (call_attr_answers, the walker's own test: a claimed prefix, every
	// argument a name read, a bare name or a literal) — exec_path_attr asks
	// for the attribute (https://github.com/cx-home/cx-platform-reference/issues/15)
	attr_ask bool
	// reduce: the step never reads its accumulator (cx-private#1869:
	// exec_reduce_range_dead holds one answer at a time)
	acc_dead bool
	// call_d: a call of two arguments whose first is a call_d of two written in
	// place, every leaf a literal or a name read (cx-examples#249) — the fused
	// join over find-all-text is tried first (exec_join_find_all_text)
	jfat bool
	// call_d: a join of one argument, a sequence literal of up to jsl_max_pieces
	// calls of three written in place, or of one over such a call
	// (https://github.com/cx-home/cx-core-code/issues/297) — made at its final
	// size when the defs are cx-stdlib/array's join, subarray and reverse
	// (exec_call_d_jsl)
	jsl bool
	// call_d: a get of two arguments written as `[$M:get A I]`
	// (https://github.com/cx-home/cx-core-code/issues/297 fix 4) — a plain
	// array's item answered on the call when the def is cx-stdlib/array's get
	// (exec_call_d_jsg)
	jsg bool
	// call_d jsl: every piece's operands read only slots, literals, operators
	// and $count (cn_ru_pure) — none calls a def or keeps a value, so the join
	// may write its answer in a loop's dead array (exec_cont_ru)
	jpure bool
	// call_d: reverse written in place over a replace call of three (1), or
	// translate of three over such a reverse (2) — the new text replace makes is
	// reversed and translated in its own buffer when it can be (exec_fstr;
	// strings.md §3.6, cx-examples#249)
	fstr u8
	// call_d: a frame-free cx-stdlib/cx member by its implicit `cx:` prefix
	// (cx_free_call_name: cx:parse, cx:canonical, cx:serialize, cx:hash) —
	// answered by the walker's own dispatch when no def answers the name
	// (exec_call_cx_free, cx-private#2048)
	cxf bool
	// sbf (cx-private#2047, census item D): a call of a name the scope held no
	// def for when it compiled, not an impure native's — when the run finds no
	// def under it either, the stdlib chain answers it by name (exec_call_bfn),
	// so a bundled def whose body calls `str-to-int` or `re-find-all` completes
	// its compiled run and the training run signs its native unit
	sbf bool
	// call_d of a `prefix:name` member (slot 1): the program state and its
	// module_alias_gen at the last compiled_member_ok that answered true —
	// the alias read once per state and generation, not per call (it takes
	// the module table's lock: 7% of k-nucleotide's serial run)
	// loop_: a [continue] of this loop writes a def's join in the loop's own
	// array (cn_loop_reuse); the run forgets the array it owns at entry
	ru_loop bool
	// let_: one binding, a translate marked fstr 2, read once in the body, a
	// $concat whose join over find-all-text in place reads it (cn_let_own_shape)
	// — the concat's answer is written in the binding's buffer (exec_let_own;
	// strings.md §3.6, cx-examples#249); set once when the let compiles
	own bool
	// a [?let]'s binding (a kid of the let_) that is not cn_ru_pure — it may
	// call a def: the let scrubs the dead stack under its frame after it when
	// it allocated a megabyte (let_base_push / let_scrub, cx-examples#249); set
	// once when the let compiles
	lheavy bool
	// hold: a def call bound by a [?let] (lever 8b of cx-private#1934), or
	// an argument of a def call (cx-examples#249 change 14): a native tree
	// answer is held in its arena, forced on a general read
	hold bool
	// hkids: a call_d among whose arguments a def call is held (change 14):
	// the call takes those answers by their handles and releases them
	hkids bool
	// cmiss: see chit above
	cmiss u8
	// call_d: a call of the def itself in a tail position, under an [and] /
	// [or]'s last operand (tail_bool); a call of another def in one
	// (tail_other) — mark_self_tail
	tail_self  bool
	tail_bool  bool
	tail_other bool
	// ── IR-1934 slice 1 (cx-private#1934): the resolution IR's facts ──
	// op: an `op` node's operator, or a `call_b` node's bound builtin lane,
	// resolved when the def compiles (the run dispatches on it, never on the
	// head's spelling)
	op COp
	// shape: what the node's value is known to be when it answers (.any:
	// nothing is known) — ir_annotate's one forward pass
	shape CShape
	// mshape_no: see mshape above
	mshape_no bool
	// pmiss: see phit above
	pmiss u8
	// fx (cx-examples#249): an `op` node's float-operand form, classified at
	// its first run (cn_fx_ok): 0 not yet, 1 every operand a float literal, a
	// slot, a one-name field of a slot or such an op (CRun.fexpr reads them
	// inline), 2 not. Written racily by [par] workers: each writes the same
	// answer, and 0 only asks again.
	fx u8
	// sw / swt: the walker's own eval_node entries for the AST this node
	// stands for, not in a tail position / in one (cn_self_weight); wset 1
	// once set by CCtx.node, 2 when two ASTs answered the same node
	sw   i8
	swt  i8
	wset u8
}

// ── IR-1934 slice 1: the resolution IR (cx-private#1934) ──────────────────
//
// The compiled tree (CN) is the resolution IR the native backend translates
// (ahead of time under `cx build`, or at run time) and the tree walker falls back
// from. Names are slots (CN.slot; the frees too), operators and the compiled
// builtin lanes are bound when the def compiles (CN.op), and each node carries
// its source span (CN.span_id into CompiledDef.spans), its effects (CN.eff)
// and the shape its value is known to have (CN.shape); each slot carries a
// kind (CompiledDef.slot_kinds: imm, ref or unknown) and a shape
// (CompiledDef.slot_shapes). The linkage rules the native code keeps
// (fable-1910, 2026-10-14): native frame slots live in V locals or V-allocated
// structs, never in malloc_noscan, __DATA_CONST or raw C arrays; heap stores
// are V assignments (the fork's write barrier, vgc_wb_gate); a constant pool
// holding heap references lives in scanned memory. An imm slot holds no heap
// reference: it needs no barrier and no scan.

// COp is a bound operator (`op` nodes) or compiled builtin lane (`call_b`).
enum COp as u8 {
	none_
	add
	sub
	mul
	div
	lt
	le
	gt
	ge
	eq
	ne
	// call_b lanes: the builtins the compiled run answers itself
	b_first
	b_mod
	b_idiv
	b_concat
	b_range
	b_string
	b_count
	b_sum
	b_generic
}

// cop_of binds an operator head or a compiled builtin's name
fn cop_of(name string) COp {
	return match name {
		'+' { .add }
		'-' { .sub }
		'*' { .mul }
		'/' { .div }
		'<' { .lt }
		'<=' { .le }
		'>' { .gt }
		'>=' { .ge }
		'=' { .eq }
		'!=' { .ne }
		else { .none_ }
	}
}

fn cop_builtin(name string) COp {
	return match name {
		'first' { .b_first }
		'mod' { .b_mod }
		'idiv' { .b_idiv }
		'concat' { .b_concat }
		'range' { .b_range }
		'string' { .b_string }
		'count' { .b_count }
		'sum' { .b_sum }
		else { .b_generic }
	}
}

// CEff: a node's effects. The compiled subset is pure (only pure defs
// compile), so clock, io and capability are never set today; they are the
// kinds an impure form will carry when a later slice widens the subset.
// alloc: the node may allocate a heap value; calls: it calls a def, whose
// effects are the callee's (a pure def's callees are pure).
@[flag]
enum CEff {
	alloc
	calls
	clock
	io
	capability
}

// CSlotKind: what a slot holds — imm (an immediate number or bool: no heap
// reference, so no write barrier and no scan), ref (a heap value), unknown
// (treated as ref).
enum CSlotKind as u8 {
	unknown
	imm
	ref
}

// CShape: what a value is known to be.
enum CShape as u8 {
	any
	int
	float
	bool
	string
	record
	collection
}

// CSpan is one source position (cx.program_node_position's).
struct CSpan {
	line    int
	col     int
	file    int
	foreign bool
}

fn shape_kind(s CShape) CSlotKind {
	return match s {
		.int, .float, .bool { .imm }
		.string, .record, .collection { .ref }
		.any { .unknown }
	}
}

fn shape_join(a CShape, b CShape) CShape {
	return if a == b { a } else { .any }
}

fn shape_of_value(v cx.Node) CShape {
	if v.is_scalar_node() {
		return match v.scalar_kind() {
			.int_type { .int }
			.float_type { .float }
			.bool_type { .bool }
			.string_type { .string }
			else { .any }
		}
	}
	return .any
}

// compiled_builtins_noalloc: the compiled builtins whose answer is an
// immediate for immediate operands (an err / bigint answer bails)
const compiled_builtins_noalloc = ['abs', 'floor', 'ceiling', 'round', 'mod', 'idiv', 'div', 'pow',
	'sqrt', 'min', 'max', 'not', 'count', 'length']

// ir_annotate is the IR's one forward pass: each node's shape and effects,
// each slot's shape and kind. A slot a [?let] binds takes its value's shape;
// every other slot (a parameter, a free name, a [?loop] / [?for] / [?match]
// / [?reduce] binder) is .any — a [continue] rebinds a loop's slots, and the
// rest arrive from outside.
fn ir_annotate(mut cd CompiledDef) {
	mut shapes := []CShape{len: cd.nslots, init: CShape.any}
	ir_visit(cd.root, mut shapes)
	cd.slot_shapes = shapes
	cd.slot_kinds = shapes.map(shape_kind(it))
}

fn ir_visit(n &CN, mut shapes []CShape) CEff {
	if isnil(n) {
		return CEff.zero()
	}
	mut m := unsafe { &CN(n) }
	mut eff := CEff.zero()
	if n.k == .let_ {
		for i, kid in n.kids {
			eff.set(ir_visit(kid, mut shapes))
			if i < n.slots.len && n.slots[i] >= 0 && n.slots[i] < shapes.len {
				shapes[n.slots[i]] = kid.shape
			}
		}
	} else {
		for kid in n.kids {
			eff.set(ir_visit(kid, mut shapes))
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			eff.set(ir_visit(st.expr, mut shapes))
			eff.set(ir_visit(st.skip, mut shapes))
			eff.set(ir_visit(st.chunk, mut shapes))
		}
		eff.set(ir_visit(n.fr.yield, mut shapes))
	}
	mut shape := CShape.any
	match n.k {
		.lit {
			shape = shape_of_value(n.v)
		}
		.local {
			if n.slot >= 0 && n.slot < shapes.len {
				shape = shapes[n.slot]
			}
		}
		.op {
			match n.op {
				.lt, .le, .gt, .ge, .eq, .ne {
					shape = .bool
				}
				.add, .sub, .mul {
					mut all_int := true
					mut all_num := true
					for kid in n.kids {
						all_int = all_int && kid.shape == .int
						all_num = all_num && (kid.shape == .int || kid.shape == .float)
					}
					// int lanes bail on overflow; a float operand makes a float
					shape = if all_int { .int } else if all_num { .float } else { .any }
				}
				.div {
					if n.kids.len == 2 && n.kids[0].shape == .float && n.kids[1].shape == .float {
						shape = .float
					}
				}
				else {}
			}
		}
		.if_ {
			if n.kids.len == 3 {
				shape = shape_join(n.kids[1].shape, n.kids[2].shape)
			}
		}
		.let_ {
			shape = n.kids[n.kids.len - 1].shape
		}
		.map_ {
			shape = .record
			eff.set(.alloc)
		}
		.arr, .seq, .for_, .scan_seq, .to_seq, .iter_ {
			if n.k == .iter_ && n.name in ['async', 'await'] && n.kids.len == 1 {
				// a future run in place answers its body's value (async_admits)
				shape = n.kids[0].shape
			} else {
				shape = .collection
				eff.set(.alloc)
			}
		}
		.str_ {
			shape = .string
			eff.set(.alloc)
		}
		.reduce {
			eff.set(.alloc)
		}
		.call_b {
			if n.name !in compiled_builtins_noalloc {
				eff.set(.alloc)
			}
		}
		.call_d {
			eff.set(.calls)
		}
		else {}
	}
	m.shape = shape
	m.eff = eff
	return eff
}

// CFor is a compiled [?for] / [?for-array]: generator, [where] and [= …]
// clauses in source order, then the yield (run_for_clauses' reading).
struct CFor {
	steps []CForStep = unsafe { cn_no_fsteps }
	// take: the comprehension's [take N] (a literal N; the least of several),
	// -1 when it has none — a bound on the yields wherever it is written
	take  i64 = -1
	// ptake: a prefix consumer's bound (for_prefix_bind, cx-private#1859):
	// it counts the yields that are not the empty yield; -1 when none
	ptake i64 = -1
	yield &CN = unsafe { nil }
	yform cx.ProgramForCompYieldForm
	oform cx.ProgramForCompOuterForm
	// nbar: the barrier steps ([order-by] / [group-by]) among the steps
	nbar int
	// ast, src_bind: the comprehension, and whether its first generator walks a plain binding —
	// the shape that leaves a plan record when that binding holds a shaped record list
	// (plan_report.v, cx-private#1957 §5.8)
	ast      &cx.ProgramForComp = unsafe { nil }
	src_bind bool
	// olist: the first generator walks a name bound to an .fcomp node's
	// answer (CCtx.ocols) — a list the interpreter made, never a reader's
	// iterator: native code walks it opaque through the 'oseq' site
	// (cx-private#2047)
	olist bool
	// oflat: the first generator walks an inline comprehension over columnar
	// data (an .fcomp answer) and the second a member of its item — H2O
	// g1q8's [in $v $g.top] over a grouping's answer: native code walks that
	// member opaque through the 'oseq' site too (cx-private#2047)
	oflat bool
}

enum CForKind {
	gen
	gen_pair
	gen_enum
	filter
	bind
	// take_while / drop_while (cx-private#1965): [take-while P] ends the
	// comprehension at the first candidate P refuses (the walker's
	// ForLimitState.remaining = 0); [drop-while P] skips candidates while P
	// holds and, once it fails, admits every later one (the walker's
	// early_dropped) — the flag lives in the step's slot, true at entry
	take_while
	drop_while
	// barrier: an [order-by …] or [group-by …] clause (cx-private#1965,
	// DIVERGE-1: k-nucleotide's frequency-table was refused whole): the
	// frames that reach it are collected (slot snapshots), sorted or
	// partitioned set-wide as eval_for_buffered_frames does, and the clauses
	// after it run per resulting frame
	barrier
}

// CBar is a barrier step's clause: order-by's keys (each with its direction),
// or group-by's key with the slots its groups bind ($count, $key, $group) and
// the prefix binders a $group item carries (for_group_binder_names' order).
@[heap]
struct CBar {
	group      bool
	keys       []&CN
	descs      []bool
	gkey       &CN = unsafe { nil }
	// stream: the key is inert (group_key_is_inert) — read as each frame
	// arrives, so a group keeps its first frame and its count, not every frame
	stream     bool
	count_slot int
	key_slot   int
	group_slot int
	bnames     []string
	bslots     []int
	// ci: the [group-by] clause's index in its comprehension (the rest is
	// clauses ci + 1 .., read by for_rest_group_columns)
	ci int
mut:
	need_group bool
	// columnar: the rest reads $group only as columns (for_rest_group_columns,
	// cx-core-code#313) — each group keeps those columns' values, col_bi the
	// binders (bslots indices) they read, col_names their names, col_sum the
	// columns every read of which is [$sum $group/NAME] (folded at
	// group_sum_chunk values, as the walker's ForGroupSink folds them)
	columnar  bool
	col_bi    []int
	col_names []string
	col_sum   []bool
}

// cbar_gcols_name heads a group bound as its columns (CBar.columnar): one
// child per column read, named as its binder, whose items are the binder's
// values over the group's frames (a summed-only column's first item may be
// the partial sum of a folded run) — exec_group_column's other shape
const cbar_gcols_name = '__cx_gcols__'

// CBarCol collects one barrier's frames while the clauses before it run.
struct CBarCol {
mut:
	bar    &CBar = unsafe { nil }
	frames [][]cx.Node
	// a group-by's partition (first appearance order): its keys, each group's
	// first frame, size and [item …] members (when $group is read)
	keys   []cx.Node
	reps   [][]cx.Node
	counts []i64
	items  [][]cx.Node
	// cols: each group's columns when the bar is columnar (CBar.col_bi order);
	// fold: the columns this run folds (CBar.col_sum, off once a run will
	// not fold or the program binds `sum`)
	cols   [][][]cx.Node
	fold   []bool
	index  map[string]int
	exotic bool
	cls    GroupKeyCls
	// bail: a key or a grouped binder was an err (the walker's answer is the
	// comprehension's err), or a key would not evaluate
	bail   bool
}

struct CForStep {
	kind  CForKind
	expr  &CN = unsafe { nil }
	slots []int = unsafe { cn_no_ints }
	// skip: a generator over [?drop N SOURCE] — N, evaluated before the
	// source as the directive's slots are (nil: none)
	skip &CN = unsafe { nil }
	// chunk: a generator over [?chunks N SOURCE] — N (nil: none); each
	// item is a sequence of N items of a plain SOURCE, the last shorter
	chunk &CN = unsafe { nil }
	// bar: a barrier step's clause
	bar &CBar = unsafe { nil }
}

@[heap]
pub struct CompiledDef {
	root   &CN = unsafe { nil }
	nslots int
	nparam int
	// nfree: the free names given a slot (a walker-hosted run reads each
	// once: CRun.fset)
	nfree int
	// refs: every name the body reads or calls (binding names, call heads),
	// as written — the candidate free names FreeNameWalk would collect, so a
	// compiled lambda captures them without re-walking its body
	refs []string
	// flat: the body holds no iteration and no call — no loop, fold, scan,
	// comprehension, combinator, match, builtin or def call (cn_flat). Its
	// work is the size of its expression, so the native backend's entry (the
	// argument conversion, the arena, the result node) costs more than the
	// compiled tree's run of it: run_compiled_x does not ask the native backend
	// (cx-private#1836: a one-line def called per iteration of a compiled
	// loop ran ~2x slower native than compiled).
	flat bool
	// bind: a parameter is named, rest or defaulted — the slots take the
	// walker's binding (build_param_call_env) through run_compiled_bound;
	// a positional entry (run_compiled / run_compiled_x) answers none.
	// typed: a parameter carries `::T` — under --strict the walker checks it
	// (CXER0206), so a strict run answers none (cx-private#1979)
	bind  bool
	typed bool
	// bnames: the slot names run_compiled_bound reads from the binding when a
	// destructuring parameter adds its pattern's names (empty: the specs')
	bnames []string
mut:
	// effectful: the body holds a call_e — it runs only where its caller re-runs
	// a bail on the walker with the run's effect log (invoke_closure_l); a
	// [?fn]'s body that reached an effect through a closure value or an io
	// forwarder is marked at run time (CRun.eff_want)
	effectful bool
	// elog_spare: an effectful run's call log (an &EffLog), emptied, that the
	// def's last outermost run gave back (eff_log_take / eff_log_give): the
	// next run logs into it, so a run of a dozen impure calls allocates no
	// log (https://github.com/cx-home/cx-core-code/issues/443, lever (b))
	elog_spare &EffLog = unsafe { nil }
	// cexact: every node's walker step count is known (cn_count_weights), so a
	// count-only budget may run the tree (https://github.com/cx-home/cx-core-code/issues/438 S2)
	cexact bool
	// impure: a def declared impure or with effects (cx-private#2047, the design
	// §1): compiled so the native backend generates it, its effect calls host
	// sites of the kind 'eff'; it runs native in OUT only, and under `cx run`
	// and in the training run as before, on the walker (Q3 (a))
	impure bool
	// tree_eff: an impure def that runs on the compiled tree under `cx run`
	// as an effectful body does, its effects logged (DESIGN-413 step A,
	// impure_tree_mark in compiled_effects.v)
	tree_eff bool
	// top: a program's top-level form compiled as its own no-parameter body
	// (compiled_top_of, cx-private#1934 family D): no def's closure has this
	// tree, so it has no [effects] narrowing (native_par_narrow_of)
	top bool
	// cmd / ecaps: an impure def that is a command (`[effects …]`, code.md
	// §12.2.7) and its declared capabilities — its native run is narrowed to
	// them as the walker narrows the body (run_compiled_impure)
	cmd   bool
	ecaps []string
	// runs / bails count the compiled runs that answered and that bailed. A
	// def that has bailed three times, more than once per 16 answered runs,
	// leaves the compiled path for good: a recursive def that bails at its
	// base case would otherwise re-run every level twice (compiled, then
	// walked) — 2^depth.
	runs  u64
	bails u64
	// sname: a named def's name — its seed key is `<name>/<arity>` (nparam)
	// as rhint_of keys a callee's noted answer: the native backend reads the
	// image's seed for the def's own answer by it, and the training run
	// records the answer it signs with (compile_def_if_pure_specs; a lambda
	// has none). The name as the def's own string, the key made on the sign
	// path only: a key string made at every def's compile was 5 bytes a
	// compile that re_scan_test's allocation bound did not have room for
	sname string
	// shash: a named def's text — its name, parameter names and body source —
	// hashed (cx-examples#249 change 15): the key of the answer shape the
	// native backend keeps in its on-disk cache for the def (0: none)
	shash u64
	// the native backend's slot (native_backend_notd_wasm32_emcc.v)
	native NativeSlot
	// IR-1934 slice 1: the source spans the nodes name (CN.span_id; [0] is
	// no position), and each slot's shape and kind (ir_annotate)
	spans       []CSpan
	slot_shapes []CShape
	slot_kinds  []CSlotKind
	// bmemo: the call_b sites (CRun.bok) a run of this body found unshadowed in
	// its defining scope, for the next run over the same scope (BokMemo)
	bmemo &BokMemo = unsafe { nil }
	// ks: the def's kernels (compiled_kernel.v,
	// https://github.com/cx-home/cx-core-code/issues/308) — its straight-line
	// body lowered to flat operations over registers, one per defining scope it
	// ran over
	ks KSlot
}

// CCallHit is a call_d site's resolved closure (CN.chit, cx-examples#249): the
// pointer scope_closure_ptr answered for the site's name over defining scope
// `ds`, and the table it read it from — ds's own, or for a `prefix:member` name
// the import alias's module scope `ms`. The pointer is into a V map's value
// storage, which moves when the table grows (DenseArray.expand reallocs it) or
// a delete compacts it, so the record holds while each table it read stands as
// BokMemo's rule has it: the same Scope at the same write count (Scope.gen —
// every binding write and every [?lib] load moves it, scope_scrub too) and the
// same closure-table size (a def or a [?lib] name only ever adds to a table:
// closures_put_all, eval_def; nothing deletes from one but scope_scrub, which
// moves gen). A record is never changed once made; a [par] reader takes one
// whole record or another. It also keeps whether ds's bindings held the site's
// name when it was made (nobind, at bindings size blen): call_d_closure asks it
// at a site's first call in each run, and a run opens per def call, so a def
// reached once a step asked the bindings table at every call (cx-examples#249,
// prof-053: n-body's pull).
@[heap]
struct CCallHit {
	ds     &Scope   = unsafe { nil }
	gen    u64
	clen   int
	blen   int
	nobind bool
	ms    &Scope   = unsafe { nil }
	mgen  u64
	mclen int
	clp   &Closure = unsafe { nil }
	// fk: the array native clp forwards to, read when the record was made
	// (fwd_kind_of; https://github.com/cx-home/cx-core-code/issues/308 piece 1)
	fk u8
}

// g_cdr_probe (a test's switch; cx-core-code#384): count the scope-table
// lookups a compiled call site makes by name — call_d_unbound's and
// exec_call_bfn's bindings test and call_d_resolve's resolution, each counted
// when the site's CCallHit did not answer it — and the calls exec_call_bfn
// answered
__global (
	g_cdr_probe   bool
	g_cdr_by_name u64
	g_cdr_bfn     u64
	// g_cdr_map: the exec_call_bfn answers the map family's own stage
	// (eval_map_builtin) gave
	g_cdr_map u64
	// g_cdr_closure: the call_d_closure runs a compiled call site made
	g_cdr_closure u64
)

// crun_chit_cap — the CCallHit records one call site builds before it stops
// caching: a site whose body runs over many scopes resolves by name each call,
// as before.
const crun_chit_cap = u8(8)

// call_d_unbound reports whether no binding of defining scope `ds` holds the
// call_d site's name (a binding under a def's name shadows the def: the call
// bails to the walker). The site's CCallHit answers while it stands for ds with
// the same write count and table sizes (cx-examples#249, prof-053); otherwise
// the bindings table is asked, as before.
@[inline]
fn call_d_unbound(n &CN, ds &Scope) bool {
	h := unsafe { &CCallHit(C.atomic_load_ptr(voidptr(&n.chit))) }
	if !isnil(h) && voidptr(h.ds) == voidptr(ds) && h.gen == ds.gen && h.clen == ds.closures.len
		&& h.blen == ds.bindings.len {
		return h.nobind
	}
	if g_cdr_probe {
		g_cdr_by_name++
	}
	return n.name !in ds.bindings
}

// call_d_nodef reports whether the site's CCallHit, standing for defining
// scope `ds` as it is, says the site's name is no def of it (clp nil) and no
// binding (nobind) — call_d_resolve's record of a plain builtin name
// (cx-core-code#384). No record, or a stale one, answers false.
@[inline]
fn call_d_nodef(n &CN, ds &Scope) bool {
	if isnil(ds) {
		return false
	}
	h := unsafe { &CCallHit(C.atomic_load_ptr(voidptr(&n.chit))) }
	return !isnil(h) && isnil(h.clp) && isnil(h.ms) && h.nobind && voidptr(h.ds) == voidptr(ds)
		&& h.gen == ds.gen && h.clen == ds.closures.len && h.blen == ds.bindings.len
}

// call_d_resolve is scope_closure_ptr(ds, n.name) for a call_d site, kept on
// the site (cx-examples#249). Before, every compiled call of a def resolved its
// name: a hash lookup in the defining scope's table and, for a module member
// (`$array:get`), a miss there, `name.index(':')`, two substring copies, the
// alias table, the module's def head and the module scope's table — 20.5 % of
// fannkuch-redux's interpreted samples, 10.4 % of n-body's.
fn call_d_resolve(n &CN, ds &Scope) &Closure {
	if isnil(ds) {
		return unsafe { nil }
	}
	h := unsafe { &CCallHit(C.atomic_load_ptr(voidptr(&n.chit))) }
	if !isnil(h) && voidptr(h.ds) == voidptr(ds) && h.gen == ds.gen && h.clen == ds.closures.len
		&& (isnil(h.ms) || (h.mgen == h.ms.gen && h.mclen == h.ms.closures.len)) {
		return h.clp
	}
	if g_cdr_probe {
		g_cdr_by_name++
	}
	if n.cmiss >= crun_chit_cap {
		return scope_closure_ptr(ds, n.name)
	}
	// each table's write count and size read BEFORE the resolution: a write
	// landing after them makes the record stale, never a stale record valid
	gen := ds.gen
	clen := ds.closures.len
	blen := ds.bindings.len
	nobind := n.name !in ds.bindings
	mut ms := unsafe { &Scope(nil) }
	// nodef: a plain name (no `prefix:`) the defining scope's closures do not
	// hold resolves to no def — scope_closure_ptr reads nothing else for it —
	// and the record keeps that answer too (clp nil) under the same stamp
	// (cx-core-code#384): a builtin call site (exec_call_bfn, [$map-get …])
	// resolved its name again at every call
	mut nodef := false
	if n.name !in ds.closures {
		// a module member: the alias's module scope holds it
		idx := n.name.index(':') or {
			nodef = true
			-1
		}
		if !nodef {
			a := scope_alias_of(ds, n.name[..idx]) or { return scope_closure_ptr(ds, n.name) }
			ms = a.scope
			if isnil(ms) {
				return scope_closure_ptr(ds, n.name)
			}
		}
	}
	mgen := if isnil(ms) { u64(0) } else { ms.gen }
	mclen := if isnil(ms) { 0 } else { ms.closures.len }
	clp := if nodef { unsafe { &Closure(nil) } } else { scope_closure_ptr(ds, n.name) }
	if isnil(clp) && !nodef {
		return clp
	}
	rec := &CCallHit{
		ds:     ds
		gen:    gen
		clen:   clen
		blen:   blen
		nobind: nobind
		ms:     ms
		mgen:   mgen
		mclen:  mclen
		clp:    clp
		fk:     if isnil(clp) { u8(0) } else { fwd_kind_of(clp) }
	}
	unsafe {
		mut m := &CN(n)
		m.cmiss++
		$if vgc_concurrent ? {
			vgc_wb_store(voidptr(&m.chit))
		}
		C.atomic_store_ptr(voidptr(&m.chit), voidptr(rec))
		$if vgc_concurrent ? {
			vgc_wb_store(voidptr(&m.chit))
		}
	}
	return clp
}

// fwd_kind_of names the array native a cx-stdlib forwarder calls, for a call
// site to answer it directly (exec_call_d_args; https://github.com/cx-home/cx-core-code/issues/308
// piece 1): 1 arr-size, 2 arr-get, 3 arr-put; 5 arr-bisect-left, 6
// arr-bisect-right (piece 8: the call omitting their options); 0 for any other closure. A
// forwarded call went closure -> compiled() -> fwd_args_in_place's string match
// -> forward_native_fast -> forward_native_call's family tests ->
// eval_arr_builtin's name match (arr-put its tenth arm), each step reading the
// lazy def's fwd_native again: ~50 ns over a builtin's call on box-2 (prof-053).
//
// 4: a builtin closure (a cx-stdlib def that is its builtin of the same name,
// cx-stdlib/math's sqrt and abs) over a builtin of compiled_builtins_noalloc —
// answered by invoke_builtin_secret_aware over the arguments in place, as
// invoke_builtin_closure_l answers it first; before, the call cloned its
// arguments to the heap (call_d_run), scrubbed the stack twice and copied the
// ~400-byte Closure three times on its way there (n-body's [$math:sqrt]).
fn fwd_kind_of(c &Closure) u8 {
	if isnil(c) || c.partial_target().len > 0 || c.operator_head() != '' {
		return 0
	}
	if c.builtin_name != '' {
		return if c.builtin_name in compiled_builtins_noalloc { u8(4) } else { u8(0) }
	}
	return match c.fwd_native() {
		'arr-size' { u8(1) }
		'arr-get' { u8(2) }
		'arr-put' { u8(3) }
		// https://github.com/cx-home/cx-core-code/issues/308 piece 8: the
		// call that omits the bisects' options (fwd_fast_ok forwards only it)
		'arr-bisect-left' { u8(5) }
		'arr-bisect-right' { u8(6) }
		else { u8(0) }
	}
}

// call_d_fk is the forwarder kind (fwd_kind_of) of the site's resolution clp,
// read off the site's CCallHit while that record stands and resolves to clp
// (call_d_resolve's rule); 0 otherwise.
@[inline]
fn call_d_fk(n &CN, ds &Scope, clp &Closure) u8 {
	h := unsafe { &CCallHit(C.atomic_load_ptr(voidptr(&n.chit))) }
	if !isnil(h) && voidptr(h.clp) == voidptr(clp) && voidptr(h.ds) == voidptr(ds) && h.gen == ds.gen
		&& h.clen == ds.closures.len
		&& (isnil(h.ms) || (h.mgen == h.ms.gen && h.mclen == h.ms.closures.len)) {
		return h.fk
	}
	return 0
}

// BokMemo is what the runs of one compiled body found of its builtin call
// sites (CRun.bok: the sites whose name no def, and no binding a call would
// apply, shadows in the defining scope — CRun.name_shadowed), kept for the
// next run over the same scope (cx-private#1923: sql-roundtrips' key-of asked
// again for `string` on each of its 2,000,000 calls). The answer holds while the
// scope takes no write: ds is the scope, gen its write count (Scope.gen — every
// binding write moves it) and clen its closure table's size (a def or [?lib]
// name only ever adds to the table: closures_put_all, eval_def). ds is held,
// so its address names no other scope while the memo lives. A memo is never
// changed once made: a [par] worker reading CompiledDef.bmemo while another
// replaces it reads one whole memo or the other. One scope keeps the memo —
// the first to store it; a run over another scope (a worker's copy) checks its
// names as before and does not take the memo over, so runs over two scopes
// never trade it back and forth.
@[heap]
struct BokMemo {
	ds   &Scope = unsafe { nil }
	gen  u64
	clen int
	bok  u64
}

// bok_memo_load: the sites a run of cd over ds may take as unshadowed (0 when
// no memo holds for the scope as it stands)
fn bok_memo_load(cd &CompiledDef, ds &Scope) u64 {
	m := cd.bmemo
	if isnil(m) || isnil(ds) || voidptr(m.ds) != voidptr(ds) || m.gen != ds.gen
		|| m.clen != ds.closures.len {
		return 0
	}
	return m.bok
}

// bok_memo_store keeps bok for cd over ds as it stood at (gen, clen) — only
// while the scope still stands there, so a write made during the run is never
// covered, and only for the scope the memo is for (or the first)
fn bok_memo_store(cd &CompiledDef, ds &Scope, gen u64, clen int, bok u64) {
	if isnil(ds) || ds.gen != gen || ds.closures.len != clen {
		return
	}
	m := cd.bmemo
	if !isnil(m) && voidptr(m.ds) != voidptr(ds) {
		return
	}
	unsafe {
		mut c := cd
		c.bmemo = &BokMemo{
			ds:   ds
			gen:  gen
			clen: clen
			bok:  bok
		}
	}
}

struct CCtx {
mut:
	// no_stream: a stream reader call is compiled as plain calls (CN.alt)
	no_stream bool
	refs   map[string]bool
	names  map[string]int
	// frees: each free name's slot — a walker-hosted run (compiled_for_of)
	// reads the evaluating frame once per name and keeps the value there
	frees  map[string]int
	nslots int
	ds     &Scope = unsafe { nil }
	// do_tail: an impure def's tail [?do] (do_tail_key), the one [?do] that
	// compiles (cx-private#2047)
	do_tail voidptr
	// async_ok: the [?let] binding being compiled is a future run in place
	// (async_admits, cx-private#2046 family C): its [?async] compiles;
	// fut_slots: those futures' slots, the only operands a [?await] takes
	async_ok  bool
	fut_slots map[int]bool
	ok     bool = true
	in_loop bool
	// loop_slots: the innermost [?loop]'s binding slots — a [continue] with
	// one value per binding writes them in place (cx-examples#23)
	loop_slots []int
	// why: the first node outside the subset (CX_NATIVE_TRACE)
	why string
	// hole_dir: the first effect-point directive a walker hole held on an
	// impure def's tree (wnode_holes refused the hole; CX_EFF_STATS effhole)
	hole_dir string
	// nbuiltin: the call_b nodes numbered so far (CN.bidx)
	nbuiltin int
	// effects: an impure native's call compiles (call_e) — a [?fn] body;
	// saw_effect: one did
	effects    bool
	saw_effect bool
	// spans: the source positions the nodes name (CN.span_id)
	spans []CSpan = [CSpan{}]
	// gbars: the [group-by] barriers of the comprehensions being compiled,
	// innermost last — a `$group/NAME` read after one compiles as the group's
	// column (cx-private#1934, the 11-15 census's item C)
	gbars []&CBar
	// cols: the [?let]-bound names whose value is columnar data — a
	// reader's rows ([$csv:rows …]) or an .fcomp node's answer (col_source,
	// cx-private#2047)
	cols map[string]bool
	// ocols: those of cols bound to an .fcomp node's answer — a list the
	// interpreter made (CFor.olist, cx-private#2047)
	ocols map[string]bool
	// fsums: the [$sum] calls compiled as .fcomp nodes (the interpreter's call
	// whole), by their comprehension's clauses — a [?let]'s join may be answered
	// from its matches only when each of its [$sum] readers is one (FjLet.sites,
	// fused_join_sum.v; cx-core-code#270)
	fsums &FjSumSites = unsafe { nil }
	// impure: the body is a top-level form's or an impure def's
	// (compile_def_x) — its names live in the run's env, so a comprehension
	// over columnar data is handed over (col_comp) though effects is set;
	// a [?fn] body (effects, not impure) keeps its comprehensions
	// (cx-private#2047)
	impure bool
}

// next_bidx numbers a call_b node (CN.bidx): 1..64, then 0 (unnumbered)
fn (mut c CCtx) next_bidx() int {
	c.nbuiltin++
	return if c.nbuiltin <= 64 { c.nbuiltin } else { 0 }
}

const compiled_def_ops = ['+', '-', '*', '/', '<', '<=', '>', '>=', '=', '!=']

// compile_def_if_pure compiles a def that may take the compiled path: pure
// (not declared impure, no effects), not idempotent, not memo.
fn compile_def_if_pure(def cx.DefNode, body cx.ProgramNode, ds &Scope) &CompiledDef {
	return compile_def_if_pure_specs(def, def_param_names(def), def_param_specs(def), body, ds)
}

// compile_def_if_pure_specs is compile_def_if_pure over the parameter names and
// specs the caller already built for the def's closure — a module load builds
// them once per def, not once for the closure and again for the compile.
//
// cx-private#2047 (the design §1): an impure def, or one with effects,
// compiles too — its impure natives' calls as call_e, the def marked impure
// — so the native backend generates it (its effect calls host sites of the
// kind 'eff'). A memo or idempotent def stays off: they have their own answer
// rules.
// Only where native code may run it (native_impure_compiles: a built
// executable or the training run, https://github.com/cx-home/cx-core-code/issues/371).
fn compile_def_if_pure_specs(def cx.DefNode, names []string, specs []ParamSpec, body cx.ProgramNode, ds &Scope) &CompiledDef {
	if def.is_idempotent || def.is_memo {
		return unsafe { nil }
	}
	if compiled_defs_off {
		return unsafe { nil }
	}
	impure := def.purity == .impure_ || def.has_effects
	// under `cx run` a plain impure def compiles for the tree (DESIGN-413
	// step A, impure_tree_mark); a command keeps the walker
	if impure && !native_impure_compiles && (def.has_effects || impure_tree_off) {
		return unsafe { nil }
	}
	cd := compile_def_x(names, specs, body, ds, impure, impure)
	if isnil(cd) && impure {
		cdx_why_note(def.name)
	}
	if !isnil(cd) {
		mark_self_tail(cd.root, def.name, false)
		mut cdm := unsafe { &CompiledDef(cd) }
		cdm.impure = impure
		if impure {
			if native_impure_compiles {
				g_impure_compiles++
			}
		}
		if def.has_effects {
			cdm.cmd = true
			cdm.ecaps = def_effect_caps(&def)
		}
		if def.name != '' {
			cdm.sname = def.name
			cdm.shash = def_text_hash(def)
		}
		if impure && !native_impure_compiles {
			// a def the tree does not take keeps no compiled tree, as before
			impure_tree_mark(mut cdm, body)
			if !cdm.tree_eff {
				cdx_why_note(def.name)
				return unsafe { nil }
			}
		}
	}
	return cd
}

// def_text_hash hashes a named def's text — its name, parameter names and
// body source — with FNV-1a over the bytes in place (cx-examples#249 change
// 15: the key of the learned answer shape the native backend keeps in its
// on-disk cache; 0 for a def with no name or no body). No string is made: a
// compile's allocations are bounded (re_scan_test), and a program def's key
// is taken where it loads (LazyDef.shash), before its compile.
fn def_text_hash(def cx.DefNode) u64 {
	if def.name == '' || def.body == '' {
		return 0
	}
	mut h := def_text_hash_add(u64(14695981039346656037), def.name)
	h = (h ^ u64(def.params.len + 1)) * u64(1099511628211)
	for p in def.params {
		h = def_text_hash_add(h, p.name)
		h = (h ^ u64(0x1f)) * u64(1099511628211)
	}
	h = def_text_hash_add(h, def.body)
	return if h == 0 { u64(1) } else { h }
}

fn def_text_hash_add(h0 u64, s string) u64 {
	mut h := h0
	for i in 0 .. s.len {
		h = (h ^ u64(unsafe { s.str[i] })) * u64(1099511628211)
	}
	return h
}

// mark_self_tail marks every call of the def itself in a tail position of its
// compiled body (code.md §7.7: the body, [?if]'s branches, [?let]'s body,
// every [?match] arm's result) — such a call re-runs the body over the new
// arguments in the same run (CCtl.tail), as the walker's trampoline does.
// The last operand of [and] / [or] is a tail position too: a self call there
// carries tail_bool, and the run's answer is then that operand's EBV as a bool
// (CRun.tbool). A call of another def in a tail position is tail_other: past
// compiled_tail_depth nested calls it bails, so the walker's trampoline takes
// the chain over (a mutual tail recursion nested a native frame per hop until
// the stack guard, then ran on the walker anyway).
fn mark_self_tail(n &CN, name string, under_logic bool) {
	if isnil(n) || name == '' {
		return
	}
	mut m := unsafe { &CN(n) }
	match n.k {
		.call_d {
			if n.name == name && n.slot == 0 {
				m.tail_self = true
				m.tail_bool = under_logic
			} else {
				m.tail_other = true
			}
		}
		.if_ {
			mark_self_tail(n.kids[1], name, under_logic)
			mark_self_tail(n.kids[2], name, under_logic)
		}
		.let_ {
			mark_self_tail(n.kids[n.kids.len - 1], name, under_logic)
		}
		.match_ {
			for i in 1 .. n.kids.len {
				mark_self_tail(n.kids[i], name, under_logic)
			}
		}
		.logic {
			if n.kids.len > 0 && n.name != 'not' {
				mark_self_tail(n.kids[n.kids.len - 1], name, true)
			}
		}
		else {}
	}
}

// arrays_concat_str: A then B, a new array
fn arrays_concat_str(a []string, b []string) []string {
	mut out := a.clone()
	out << b
	return out
}

// compiled_tail_depth: a compiled call of another def in a tail position
// bails past this many nested calls (mark_self_tail)
const compiled_tail_depth = i64(200)

// compile_def answers the compiled form of a def, or nil when its shape or
// body is outside the subset (the walker then runs it, as always).
fn compile_def(params []string, specs []ParamSpec, body cx.ProgramNode, ds &Scope) &CompiledDef {
	return compile_def_e(params, specs, body, ds, false)
}

// scan_src_shape: N is a [?scan …], bare or under [?drop|take|chunks K]
fn scan_src_shape(n cx.ProgramNode) bool {
	if n is cx.ProgramDirective {
		if n.name == 'scan' {
			return true
		}
		if n.name in ['take', 'drop', 'chunks'] && n.path().len == 0 && n.slots().len == 2 {
			sv := n.slots()[1].value
			if sv is cx.ProgramDirective {
				return sv.name == 'scan'
			}
		}
	}
	return false
}

// scan_src compiles a zip source of scan_src_shape as a materialized scan
// (scan_seq), under its take / drop / chunks when it has one; none for any
// other source (cx-private#2047, census item L)
fn (mut c CCtx) scan_src(n cx.ProgramNode) ?&CN {
	if !scan_src_shape(n) || !(n is cx.ProgramDirective) {
		return none
	}
	d := n as cx.ProgramDirective
	if d.name == 'scan' {
		r := c.reduce(d)
		if !c.ok || isnil(r) {
			return none
		}
		return &CN{
			k:     .scan_seq
			name:  ''
			kids:  r.kids
			slots: r.slots
		}
	}
	if d.path().len > 0 || directive_has_spread(d) || d.slots()[0].kind != .positional
		|| d.slots()[1].kind != .positional {
		return none
	}
	sv := d.slots()[1].value as cx.ProgramDirective
	cnt := c.node(d.slots()[0].value)
	r := c.reduce(sv)
	if !c.ok || isnil(cnt) || isnil(r) {
		return none
	}
	return &CN{
		k:    .iter_
		name: d.name
		kids: [cnt, &CN{
			k:     .scan_seq
			name:  ''
			kids:  r.kids
			slots: r.slots
		}]
	}
}

// compile_def_e is compile_def; effects lets an impure native's call compile
// (call_e), for a [?fn] body (compiled_lambda_for).
fn compile_def_e(params []string, specs []ParamSpec, body cx.ProgramNode, ds &Scope, effects bool) &CompiledDef {
	return compile_def_x(params, specs, body, ds, effects, false)
}

// do_tail_key: the [?do] an impure def's body ends in (the body itself, or the
// last form of a [?let] chain it ends in) — its slot storage, the key the
// compile reads it by (cx-private#2047); nil for none
fn do_tail_key(body cx.ProgramNode) voidptr {
	mut n := body
	for _ in 0 .. 64 {
		if n is cx.ProgramDirective {
			if n.name == 'do' {
				return n.slots().data
			}
			if n.name == 'let' && n.slots().len > 0 {
				n = n.slots()[n.slots().len - 1].value
				continue
			}
		}
		break
	}
	return unsafe { nil }
}

// compile_def_x is compile_def_e; impure: the def is impure (cx-private#2047) —
// the [?do] its body ends in compiles (do_tail_key), for the native backend
// only: the compiled tree never runs an impure def, and in native code an err
// an effect answers ends the run with it, which is that [?do]'s answer
fn compile_def_x(params []string, specs []ParamSpec, body cx.ProgramNode, ds &Scope, effects bool, impure bool) &CompiledDef {
	// cx-private#1979: a typed, named, rest or defaulted parameter compiles —
	// its slot takes the value the walker's binding answers (bind: entered
	// through run_compiled_bound, never positionally); a destructuring
	// parameter (its pattern binds other names) stays the walker's
	mut bind := false
	mut typed := false
	// a destructuring parameter (cx-private#1980): the names its pattern binds
	// take slots after the parameters', each read back from the walker's
	// binding (build_param_call_env destructures) — bind
	mut pnames := []string{}
	for sp in specs {
		if sp.pattern_err != '' {
			if native_trace {
				eprintln('cx-compiled: refused (${params.join(' ')}) at a destructuring parameter ${sp.name}: ${sp.pattern_err}')
			}
			return unsafe { nil }
		}
		if pat := sp.pattern {
			match_pattern_binders(pat, mut pnames)
			bind = true
		}
		if sp.is_named || sp.is_rest || sp.default_src != '' {
			bind = true
		}
		if sp.type_src != '' {
			typed = true
		}
	}
	mut cx_ := CCtx{
		ds:      unsafe { ds }
		effects: effects
	}
	if impure {
		cx_.do_tail = do_tail_key(body)
		cx_.impure = true
	}
	for p in params {
		if p in cx_.names {
			return unsafe { nil }
		}
		cx_.names[p] = cx_.nslots
		cx_.nslots++
	}
	pnames = pnames.filter(it != '_' && it != '')
	for p in pnames {
		if p in cx_.names {
			if native_trace {
				eprintln('cx-compiled: refused (${params.join(' ')}) at a destructuring parameter binding ${p} twice')
			}
			return unsafe { nil }
		}
		cx_.names[p] = cx_.nslots
		cx_.nslots++
	}
	root := cx_.node(body)
	if !cx_.ok || isnil(root) {
		g_cdx_why = if cx_.hole_dir != '' { 'hole [${cx_.hole_dir}]' } else { cx_.why }
		if native_trace {
			eprintln('cx-compiled: refused (${params.join(' ')}) at ${cx_.why}')
		}
		return unsafe { nil }
	}
	mut cd := &CompiledDef{
		root:   root
		nslots: cx_.nslots
		nparam: params.len + pnames.len
		bnames: if pnames.len > 0 { arrays_concat_str(params, pnames) } else { []string{} }
		nfree:  cx_.frees.len
		refs:   cx_.refs.keys()
		spans:  cx_.spans
		flat:   cn_flat(root)
		bind:   bind
		typed:  typed
		effectful: cx_.saw_effect
	}
	cd.cexact = !bind && !cx_.saw_effect && cn_count_weights(root, true)
	ir_annotate(mut cd)
	nest_mark(cd.root, cd)
	if g_ir_capture {
		compiled_ir_record(params, cd)
	}
	return cd
}

// ── lever 6 (cx-private#1934): a nested def call as one native unit ──────
//
// nest_mark marks, in a compiled body, every outermost `.call_d` node that
// has a `.call_d` among its arguments and whose whole subtree is a plain
// expression of the native subset — literals, slot and free reads, operators,
// logic, [?if], builtin and def calls; no binder, pattern, path or literal
// shape. Each gets a CompiledDef of its own (CN.nest_cd) over the slots the
// subtree reads (CN.nest_slots: its parameters, in reading order); a marked
// node's children are not marked. Only the compiled tree's run of a body the
// native backend refused reads the mark (exec_call_d_nested): a body that
// runs natively as a whole makes the call inside its own unit.
fn nest_mark(n &CN, cd &CompiledDef) {
	if isnil(n) {
		return
	}
	if n.k == .call_d && n.c.keys.len == 0 && n.slot == 0 && n.kids.any(it.k == .call_d) {
		mut slots := []int{}
		if nest_ok(n, mut slots) && slots.len <= 32 {
			mut ncd := &CompiledDef{
				root:   nest_clone(n, slots)
				nslots: slots.len
				nparam: slots.len
				spans:  cd.spans
			}
			ir_annotate(mut ncd)
			mut m := unsafe { &CN(n) }
			m.cold().nest_cd = ncd
			m.cold().nest_slots = slots
			return
		}
	}
	for k in n.kids {
		nest_mark(k, cd)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			nest_mark(st.expr, cd)
			nest_mark(st.skip, cd)
			nest_mark(st.chunk, cd)
		}
		nest_mark(n.fr.yield, cd)
	}
}

// nest_ok reports whether n's subtree is a plain expression a nested unit
// may hold, collecting the local slots it reads (each once, in reading order)
fn nest_ok(n &CN, mut slots []int) bool {
	if isnil(n) || n.k !in [CK.lit, .local, .free, .op, .logic, .if_, .call_b, .call_d]
		|| !isnil(n.fr) || n.c.arms.len > 0 || n.c.asts.len > 0 || n.slots.len > 0
		|| n.steps.len > 0 || n.c.keys.len > 0 {
		return false
	}
	if n.k == .call_d && n.slot != 0 {
		return false
	}
	if n.k == .local {
		if n.slot < 0 {
			return false
		}
		if n.slot !in slots {
			slots << n.slot
		}
		return true
	}
	for k in n.kids {
		if !nest_ok(k, mut slots) {
			return false
		}
	}
	return true
}

// nest_clone copies a subtree nest_ok admitted, every local slot renumbered
// to its index in slots (the nested unit's parameter order)
fn nest_clone(n &CN, slots []int) &CN {
	mut kids := []&CN{cap: n.kids.len}
	for k in n.kids {
		kids << nest_clone(k, slots)
	}
	return &CN{
		k:       n.k
		v:       n.v
		slot:    if n.k == .local { slots.index(n.slot) } else { n.slot }
		name:    n.name
		kids:    kids
		bidx:    n.bidx
		op:      n.op
		span_id: n.span_id
		eff:     n.eff
		shape:   n.shape
	}
}

// src_is_inplace_range reports whether a combinator's source slot is a
// bounded `[$range …]` call written in place, which the walker reads in place
// and never materializes (code.md §8, eval_owned_source); the compiled
// [?take]/[?drop]/[?chunks] force their source, so they leave it to the walker
// (cx-core-code#232).
fn src_is_inplace_range(v cx.ProgramNode) bool {
	if v is cx.ProgramCall {
		return v.name == 'range' && v.explicit_call() && v.path().len == 0
	}
	return false
}

// prefix_source_call reports whether `x`, the source a prefix consumer reads
// (`[$first X]`, `[$head X]`, `[$exists X]`, `[$empty X]`, `[?take N X]`), is a
// call the walker reads only as far as the consumer needs (prefix_eval,
// RULED STREAM-1, cx-private#1860): a def of this scope whose body answers a
// [?for] in tail position (prefix_def_shape), or a name whose closure is known
// only when it runs (a local, a binding, a capture), which may be such a
// [?fn]. The compiled tree calls it whole, so a consumer over it stays the
// walker's (cx-private#2049: conformance program-gap-326 read a 3,000,000-item
// source whole under cx build --native). A builtin, a native primitive or a
// module member is no such call.
fn (c &CCtx) prefix_source_call(x cx.ProgramNode) bool {
	if x !is cx.ProgramCall {
		return false
	}
	a := x as cx.ProgramCall
	if a.path().len > 0 || a.must_succeed() || (!a.explicit_call() && a.args().len == 0) {
		return false
	}
	if a.name in c.names {
		return true
	}
	if !isnil(c.ds) {
		cl := closure_at(unsafe { &c.ds.closures }, a.name)
		if !isnil(cl) {
			return prefix_def_shape_unlocked(cl)
		}
		if a.name in c.ds.bindings {
			return true
		}
	}
	if a.name.contains(':') || a.name.contains('-') || builtin_fn_name(a.name)
		|| builtin_purity_has(a.name) {
		return false
	}
	return true
}

fn (mut c CCtx) fail() &CN {
	c.ok = false
	return unsafe { nil }
}

// compiled_body_is_flat compiles `body` over `params` (no scope) and reports
// CompiledDef.flat; false when the body does not compile. Test/diagnostic
// surface.
pub fn compiled_body_is_flat(params []string, body cx.ProgramNode) bool {
	cd := compile_def(params, []ParamSpec{}, body, unsafe { nil })
	return !isnil(cd) && cd.flat
}

// cn_flat reports whether a compiled body is straight-line work over its
// operands (CompiledDef.flat): literals, slot and free reads, member paths,
// operators, if / let / logic and array, sequence, map and cast forms over
// those. Anything that iterates or calls is not flat.
fn cn_flat(n &CN) bool {
	if isnil(n) {
		return true
	}
	if n.k in [.for_, .reduce, .loop_, .brk, .cont, .call_b, .call_d, .call_e, .match_, .scan_seq, .to_seq, .iter_, .str_, .region]
		|| !isnil(n.fr) || n.c.arms.len > 0 || n.c.asts.len > 0 {
		return false
	}
	for k in n.kids {
		if !cn_flat(k) {
			return false
		}
	}
	return true
}

fn (mut c CCtx) node(n cx.ProgramNode) &CN {
	r := c.node_inner(n)
	if c.ok && !isnil(r) {
		mut wm := unsafe { &CN(r) }
		if wm.wset == 0 {
			wm.sw, wm.swt = cn_self_weight(n, r)
			wm.wset = 1
		} else {
			wm.wset = 2
		}
	}
	if c.ok && !isnil(r) && r.span_id == 0 {
		p := cx.program_node_position(n)
		if p.line > 0 {
			c.spans << CSpan{
				line:    p.line
				col:     p.col
				file:    p.file
				foreign: p.foreign
			}
			mut m := unsafe { &CN(r) }
			m.span_id = c.spans.len - 1
		}
		if r.k == .op && r.op == .none_ {
			mut m := unsafe { &CN(r) }
			m.op = cop_of(r.name)
		} else if r.k == .call_b && r.op == .none_ {
			mut m := unsafe { &CN(r) }
			m.op = cop_builtin(r.name)
		}
	}
	if !c.ok && c.why == '' {
		c.why = '${n.type_name()}'
		if n is cx.ProgramCall {
			c.why += ' ${n.name}'
		} else if n is cx.ProgramDirective {
			c.why += ' ${n.name}'
		} else if n is cx.ProgramLiteral {
			c.why += ' ${n.kind} ${n.name()}'
		} else if n is cx.ProgramBinding {
			c.why += ' ${n.name}'
		}
	}
	return r
}

// const_lit answers a constant literal the tree does not build itself as a
// wlit node — its value is eval_literal's, read once here (a literal that does
// not evaluate without a frame fails) and again per evaluation — or fails
// when the literal reads anything but literals (cx-private#1974).
fn (mut c CCtx) const_lit(n cx.ProgramLiteral) &CN {
	if !literal_constant(cx.ProgramNode(n)) || n.path().len > 0 || n.name_expr() != none
		|| n.name() in ['break', 'continue'] {
		return c.fail()
	}
	mut tmp := MatchEnv{}
	v := eval_literal(&n, mut tmp) or { return c.fail() }
	if v.is_element() && is_err_value(v) {
		return c.fail()
	}
	return &CN{
		k:    .wlit
		c: &CNCold{
			asts: [cx.ProgramNode(n)]
			pel:  pel_const_plan(&n)
		}
	}
}

// literal_constant: N reads nothing but literals — scalar literals, bare
// `null`, and sequence, array, map and element literals over them (attribute
// values and slots included); no binding, call, directive or computed name.
fn literal_constant(n cx.ProgramNode) bool {
	match n {
		cx.ProgramLiteral {
			if n.path().len > 0 {
				return false
			}
			match n.kind {
				.int_lit, .float_lit, .bool_lit, .string_lit, .bigint_lit, .decimal_lit, .atom_lit {
					return true
				}
				.sequence_lit, .array_lit, .map_lit, .cx_element {
					if n.kind == .cx_element && n.name_expr() != none {
						return false
					}
					if n.kind == .map_lit {
						for i, k in n.keys() {
							if k == cx.computed_entry_key_marker
								|| (i < n.decl_kinds().len && n.decl_kinds()[i] != '') {
								return false
							}
						}
					}
					for it in n.items() {
						if !literal_constant(it) {
							return false
						}
					}
					for a in n.attrs() {
						if !literal_constant(a.value) {
							return false
						}
					}
					for sl in n.slots() {
						if !literal_constant(sl.value) {
							return false
						}
					}
					return true
				}
				else {
					return false
				}
			}
		}
		cx.ProgramCall {
			return n.name == 'null' && !n.explicit_call() && n.args().len == 0 && n.path().len == 0
		}
		else {
			return false
		}
	}
}

// cn_new answers a new node, every field its default. Kept out of its callers
// (noinline): node_inner made each shape's node as a `&CN{…}` literal, the C
// compiler kept a CN of stack for every literal (no two shared a slot), and
// the frame of the one function that recurses a level of a program's nesting
// was 24,576 bytes — fasta's module compiled 140 KB deep on the main thread,
// six 16 KB pages of stack a built program touched once and kept
// (https://github.com/cx-home/cx-private/issues/2052).
@[noinline]
fn cn_new() &CN {
	return &CN{}
}

// cold answers the node's own cold record, made on the first call (a node
// starts on the shared cn_no_cold): every write of a CNCold field goes
// through it. Reads take n.c directly.
@[inline]
fn (mut n CN) cold() &CNCold {
	if voidptr(n.c) == voidptr(cn_no_cold) {
		n.c = &CNCold{}
	}
	return n.c
}

fn (mut c CCtx) node_inner(n cx.ProgramNode) &CN {
	if !c.ok {
		return unsafe { nil }
	}
	match n {
		cx.ProgramLiteral {
			if n.path().len > 0 {
				return c.fail()
			}
			match n.kind {
				.int_lit, .float_lit, .bool_lit, .string_lit, .bigint_lit, .decimal_lit, .atom_lit {
					mut tmp := MatchEnv{}
					v := eval_literal(&n, mut tmp) or { return c.fail() }
					mut cn_ := cn_new()
					cn_.k = .lit
					cn_.v = v
					return cn_
				}
				.sequence_lit {
					// eval_sequence's plain items (no [?splice], no literal
					// [?for], no spread, no bare word): each item's value in
					// order, a computed absent one contributing nothing
					// a [?splice E] item adopts E's members (splice_value_into,
					// the walker's own rule; cx-private#1966: binary-trees' main
					// spliced its depth lines and was refused at the literal)
					mut kids := []&CN{cap: n.items().len}
					mut kinds := []string{cap: n.items().len}
					mut spliced := false
					for it in n.items() {
						if it is cx.ProgramDirective {
							if it.name == 'splice' {
								if it.slots().len != 1 || it.slots()[0].kind != .positional {
									return c.fail()
								}
								kids << splice_par_map_as_array(c.node(it.slots()[0].value))
								kinds << 'splice'
								spliced = true
								continue
							}
						}
						if literal_for_contributes(it) {
							return c.fail()
						}
						if it is cx.ProgramBinding {
							if it.is_rest() {
								return c.fail()
							}
						}
						if it is cx.ProgramCall {
							if it.name == cx.program_spread_name || !it.explicit_call() {
								return c.fail()
							}
						}
						kids << c.node(it)
						kinds << ''
					}
					mut cn_ := cn_new()
					cn_.k = .seq
					cn_.kids = kids
					if n.items().len > 0 {
						cn_.cold().asts = n.items()
					}
					if spliced {
						if kinds.len > 0 {
							cn_.cold().kinds = kinds
						}
					}
					return cn_
				}
				.array_lit {
					if n.items().len == 0 {
						// cx-private#1836: the empty array literal is one value
						// (eval_array's shape) shared by every evaluation — an
						// array is immutable to the program, and a fresh one per
						// evaluation was half of binary-trees' allocations (its
						// leaves)
						mut cn_ := cn_new()
						cn_.k = .lit
						cn_.v = empty_arr_value
						return cn_
					}
					// eval_array's plain items (no [?splice], no literal
					// [?for], no spread): each item's value, in order
					mut kids := []&CN{cap: n.items().len}
					mut kinds := []string{cap: n.items().len}
					mut spliced := false
					for it in n.items() {
						if it is cx.ProgramDirective {
							if it.name == 'splice' {
								// as the sequence literal's (cx-private#1966)
								if it.slots().len != 1 || it.slots()[0].kind != .positional {
									return c.fail()
								}
								kids << splice_par_map_as_array(c.node(it.slots()[0].value))
								kinds << 'splice'
								spliced = true
								continue
							}
						}
						if literal_for_contributes(it) {
							return c.fail()
						}
						if it is cx.ProgramBinding {
							if it.is_rest() {
								return c.fail()
							}
						}
						if it is cx.ProgramCall {
							if it.name == cx.program_spread_name {
								return c.fail()
							}
						}
						kids << c.node(it)
						kinds << ''
					}
					mut cn_ := cn_new()
					cn_.k = .arr
					cn_.kids = kids
					if spliced {
						if kinds.len > 0 {
							cn_.cold().kinds = kinds
						}
					}
					return cn_
				}
				.map_lit {
					// eval_map's plain-entry reading: literal keys only (no
					// [?entry], no declaration-only entry), kinds fixed here
					if n.keys().len != n.items().len || n.keys().len == 0 {
						return c.const_lit(n)
					}
					mut kinds := []string{cap: n.keys().len}
					mut seen := map[string]bool{}
					mut kids := []&CN{cap: n.keys().len}
					for i, k in n.keys() {
						if k == cx.computed_entry_key_marker
							|| (i < n.decl_kinds().len && n.decl_kinds()[i] != '') {
							return c.fail()
						}
						kind := if i < n.key_kinds().len { n.key_kinds()[i] } else { '' }
						kind_eff := if kind != '' { kind } else { cx.cx_autotype_kind_name(k) }
						marker := if kind_eff == 'string' {
							'string:' + cx.cx_nfc_name(k)
						} else {
							'${kind_eff}:${k}'
						}
						if marker in seen {
							return c.fail()
						}
						seen[marker] = true
						kinds << kind_eff
						kids << c.node(n.items()[i])
					}
					if kinds.any(it != 'string') && literal_constant(cx.ProgramNode(n)) {
						// a constant map of a key that is no string (TPC-H q16's
						// sizes {49: true, 14: true, …}, cx-private#2047): the
						// walker's own reading once per evaluation (const_lit's
						// .wlit), which native code hosts — its records hold
						// string keys only, so a .map_ of int keys was refused
						return c.const_lit(n)
					}
					mut cn_ := cn_new()
					cn_.k = .map_
					cn_.kids = kids
					mkeys := n.keys()
					if mkeys.len > 0 {
						cn_.cold().keys = mkeys
					}
					if kinds.len > 0 {
						cn_.cold().kinds = kinds
					}
					if n.items().len > 0 {
						cn_.cold().asts = n.items()
					}
					return cn_
				}
				.cx_element {
					if c.impure && !native_impure_compiles && n.name_expr() != none {
						// P5: the tree's own constructor arm; a shape it does
						// not take keeps the walker hole below
						if el := c.elem_arm(n) {
							return el
						}
					}
					if n.name_expr() != none {
						// `[?element 'audit' [?attr 'module' 'connector'] …]` of
						// constant names: made by its plan (pel_plan_comp;
						// https://github.com/cx-home/cx-core-code/issues/471)
						if _ := pel_plan(&n, 0) {
							if wl := c.wlit_planned(n) {
								return wl
							}
						}
					}
					if n.slots().len > 0 || n.attrs().len > 0 || n.data_type() != '' {
						// a [?element] name expression: the walker builds it
						// as below (https://github.com/cx-home/cx-core-code/issues/413 P3)
						if n.name_expr() != none || !literal_constant(n) {
							// cx-private#2047 (w26.cx's `[w26 side='cx' rows=$n …]`
							// answer): an element literal with attributes or slots
							// whose values read the def's names — the walker builds
							// it over those names bound from their slots (wlit_holes)
							if wl := c.wlit_holes(n) {
								return wl
							}
						}
						return c.const_lit(n)
					}
					if n.name_expr() != none {
						// `[?element "gateway"]`, an item-only [?element]:
						// the walker's own reading of it (wlit_holes; P3)
						if n.path().len == 0 {
							if wl := c.wlit_holes(n) {
								return wl
							}
						}
						return c.fail()
					}
					if n.name() in ['break', 'continue'] {
						if !c.in_loop {
							return c.fail()
						}
						mut kids := []&CN{}
						for it in n.items() {
							if it is cx.ProgramForComp {
								return c.fail()
							}
							kids << c.node(it)
						}
						// cx-examples#23: a [continue] with one value per binding of
						// its loop (at most 8) carries the loop's slots and writes
						// them itself — no array per step
						cslots := if n.name() == 'continue' && kids.len > 0
							&& kids.len == c.loop_slots.len && kids.len <= 8 {
							c.loop_slots.clone()
						} else {
							[]int{}
						}
						mut cn_ := cn_new()
						cn_.k = if n.name() == 'break' { CK.brk } else { CK.cont }
						cn_.kids = kids
						cn_.slots = cslots
						return cn_
					}
					if n.name() == 'cast' && n.items().len == 2 {
						// `[cast VALUE :tag]` (eval_cx_element_inner's cast arm)
						second := n.items()[1]
						if second is cx.ProgramLiteral {
							if second.kind == .atom_lit {
								mut tmp := MatchEnv{}
								tag := eval_literal(&second, mut tmp) or { return c.fail() }
								mut cn_ := cn_new()
								cn_.k = .cast
								cn_.v = tag
								cn_.kids = [c.node(n.items()[0])]
								return cn_
							}
						}
						return c.fail()
					}
					if n.name() == 'not' && n.items().len == 1 {
						// `[not X]` (eval's 'not': the operand's EBV negated;
						// cx-private#1965 — k-nucleotide's dna predicates
						// [not [$str:starts-with …]]); an err or lazy operand
						// bails to the walker
						mut cn_ := cn_new()
						cn_.k = .logic
						cn_.name = 'not'
						cn_.kids = [c.node(n.items()[0])]
						return cn_
					}
					if (n.name() == 'and' || n.name() == 'or') && n.items().len > 0 {
						// eval_logic_short_circuit: left to right, the first
						// operand whose truth is the deciding one answers
						mut kids := []&CN{cap: n.items().len}
						for it in n.items() {
							kids << c.node(it)
						}
						mut cn_ := cn_new()
						cn_.k = .logic
						cn_.name = n.name()
						cn_.kids = kids
						return cn_
					}
					if n.name() == '%' && n.items().len == 2 {
						// `[% a b]` is the `mod` builtin (#598), whatever a def of
						// that name says — a def named mod bails at run time
						mut cn_ := cn_new()
						cn_.k = .call_b
						cn_.name = 'mod'
						cn_.kids = [c.node(n.items()[0]), c.node(n.items()[1])]
						cn_.bidx = c.next_bidx()
						return cn_
					}
					if n.name() in compiled_def_ops && (n.items().len == 2
						|| (n.items().len > 2 && n.name() in ['+', '-', '*'])) {
						mut kids := []&CN{}
						for it in n.items() {
							kids << c.node(it)
						}
						mut cn_ := cn_new()
						cn_.k = .op
						cn_.name = n.name()
						cn_.kids = kids
						return cn_
					}
					if !literal_constant(cx.ProgramNode(n)) {
						// a plain element literal whose items read the def's
						// names — the record a page yields, `[row [id [$concat
						// "o-" [$string $i]]] [at '…']]` — is a hole built by its
						// plan (pel_plan / pel_build;
						// https://github.com/cx-home/cx-core-code/issues/455);
						// before, the literal refused the whole tree
						if _ := pel_plan(&n, 0) {
							// (cut 2: its expression items nodes of the tree)
							if wl := c.wlit_planned(n) {
								return wl
							}
						}
					}
					return c.const_lit(n)
				}
				else {
					return c.fail()
				}
			}
		}
		cx.ProgramBinding {
			if n.type_test() != '' || n.is_rest() {
				return c.fail()
			}
			c.refs[n.name] = true
			mut base := &CN(unsafe { nil })
			if slot := c.names[n.name] {
				base = cn_new()
				base.k = .local
				base.slot = slot
			} else {
				fs := c.frees[n.name] or {
					c.nslots++
					c.frees[n.name] = c.nslots - 1
					c.nslots - 1
				}
				base = cn_new()
				base.k = .free
				base.name = n.name
				base.slot = fs
			}
			if n.path().len == 0 {
				return base
			}
			// a path of plain `.name` member steps on a value (a map's key
			// read); every other step kind, a computed key, a predicate, and
			// the binders whose reads are columns ($group, $_, a window's)
			// keep the walker
			if n.name == 'group' && n.path().len == 1 && c.gbars.len > 0 {
				// `$group/NAME`, NAME a binder of the innermost [group-by]
				// comprehension (code.md's group column read, gap-127): the
				// column of the binder's values over the group's frames
				// (exec_group_column; cx-private#1934, census item C). A
				// computed, tested or predicated step, a longer path, a
				// `$group` rebound to something else keep the walker
				gb := c.gbars[c.gbars.len - 1]
				st0 := n.path()[0]
				if base.k == .local && base.slot == gb.group_slot && st0.kind == .child
					&& st0.name != '' && st0.computed_name == '' && st0.kind_test == .none
					&& st0.predicates.len == 0 && st0.name in gb.bnames {
					mut cn_ := cn_new()
					cn_.k = .path
					cn_.name = n.name
					cn_.cold().kinds = ['gcol']
					cn_.kids = [base]
					cn_.steps = n.path()
					return cn_
				}
			}
			if n.name in ['group', '_'] {
				return c.fail()
			}
			// cx-private#1974: an attribute step (`$e@a`) and a child step
			// (`$e/y`) are apply_value_path's as the member step is
			for st in n.path() {
				if (st.kind != .member && st.kind != .attr && st.kind != .child) || st.name == ''
					|| st.computed_name != '' || st.kind_test != .none || st.predicates.len > 0 {
					// a step the path node does not take with no computed
					// name and no predicate (`$intent/*`): the walker's read
					// of the path, the name bound (wnode_holes; P3). The wildcard
					// child step and the descendant steps (`$intent//call`, `$e//*`:
					// the focus's own subtree, apply_binding_step; the connector's
					// c--bus-lane kept the walker at it,
					// https://github.com/cx-home/cx-core-code/issues/413), no parent
					// step: it answers nodes the bound value's copy has no document
					// link for (`$u/..`)
					if n.path().all(it.computed_name == '' && it.predicates.len == 0
						&& it.kind in [.member, .attr, .child, .wildcard_children, .descendant, .descendant_wildcard]) {
						if wl := c.wnode_holes(cx.ProgramNode(n)) {
							return wl
						}
					}
					return c.fail()
				}
			}
			mut cn_ := cn_new()
			cn_.k = .path
			cn_.name = n.name
			cn_.kids = [base]
			cn_.steps = n.path()
			return cn_
		}
		cx.ProgramCall {
			// a prefix consumer over a call the walker reads only as far as
			// it needs (cx-private#1860, prefix_eval) stays the walker's:
			// compiled, the call ran whole (cx-private#2049, gap-326)
			if n.name in prefix_consumer_heads && n.args().len == 1 && n.path().len == 0
				&& !n.must_succeed() && n.name !in c.names
				&& (isnil(c.ds) || (n.name !in c.ds.closures && n.name !in c.ds.bindings))
				&& c.prefix_source_call(n.args()[0]) {
				return c.fail()
			}
			// cx-examples#249 (k-nucleotide's dna def): a reader that reads a
			// combinator chain written in place as its one reader — [$count CHAIN],
			// [$NS:join CHAIN sep], and a case verb over such a join — is the
			// walker's call (eval_call's cx-private#1866 (a) arms: each item pulled
			// and let go; eval_join_cased: the case mapped in the join's own
			// buffer). Compiled, the chain was the call's argument and was forced
			// whole first: the dna def held every line of the third sequence
			// (2,083,334) while it joined them, 536-660 MiB at fasta 25,000,000
			// against the walker's 166 MiB. The call is an .fcomp node — the
			// walker evaluates it with this body's names bound; an effect call in
			// it keeps it compiled (fcomp_holes)
			if !c.no_stream && c.stream_reader_call(n) {
				if mut fc := c.fcomp_holes(cx.ProgramNode(n)) {
					fc.cold().alt = c.stream_alt(n)
					return fc
				}
			}
			// [$sum] of a comprehension over columnar data: the interpreter's
			// call over it, whose fused fold reads the columns (fused_sum_filter.v;
			// the comprehension alone is no fused pass's — TPC-H q6 / q19,
			// cx-private#2047). The [?to-array] of one too (sum_column_comp): the
			// interpreter's [$sum] over it is the fused column fold
			// (fused_project.v), where native code handed the [?to-array] alone
			// over and summed an array of an item per row at a 'sum' host site —
			// the H2O join queries' sums of the join's field, 2-4.5x the
			// interpreter's ms on the box-p row of core 0d14421f
			if n.name == 'sum' && n.args().len == 1 && n.path().len == 0 && !n.must_succeed()
				&& !n.fallible() && n.arg_labels().all(it == '') && n.name !in c.names
				&& (isnil(c.ds) || (n.name !in c.ds.closures && n.name !in c.ds.bindings)) {
				if f0 := sum_column_comp(n.args()[0]) {
					if c.col_comp(f0) {
						if fc := c.fcomp_holes(cx.ProgramNode(n)) {
							if !isnil(c.fsums) {
								c.fsums.comps[voidptr(f0.clauses.data)] = true
							}
							return fc
						}
					}
				}
			}
			if n.name == 'null' && !n.explicit_call() && n.args().len == 0 && n.path().len == 0
				&& !n.fallible() && !n.must_succeed() && n.name !in c.names
				&& (isnil(c.ds) || (n.name !in c.ds.closures && n.name !in c.ds.bindings)) {
				// bare `null` is the null scalar (eval_call's bareword arm;
				// cx-private#1974: refused at cx.ProgramCall null)
				mut cn_ := cn_new()
				cn_.k = .lit
				cn_.v = cx.mk_null()
				return cn_
			}
			labelled := n.arg_labels().any(it != '')
			if n.explicit_call() && n.path().len == 0 && !n.fallible() && !n.must_succeed() && !labelled
				&& n.name in c.names {
				// a call of a local name — a [?fn] bound in this body
				// (cx-private#1998: n-body's offset, [\$p 'vx']): the slot's
				// value called when it is a closure (exec_call_l)
				c.refs[n.name] = true
				mut kids := []&CN{cap: n.args().len + 1}
				mut callee := cn_new()
				callee.k = .local
				callee.slot = c.names[n.name]
				kids << callee
				for a in n.args() {
					if a is cx.ProgramLiteral && a.kind == .cx_element && a.name() == cx.program_spread_name {
						return c.fail()
					}
					kids << c.node(a)
				}
				if !c.ok {
					return unsafe { nil }
				}
				mut cn_ := cn_new()
				cn_.k = .iter_
				cn_.name = 'call_l'
				cn_.kids = kids
				return cn_
			}
			if c.effects && n.path().len > 0 && !n.fallible() && !n.must_succeed() && n.explicit_call()
				&& n.name !in c.names {
				// a call's result path (`[$sql-query …]/row/score`, CRS-1): the
				// call, then the path over its value — eval_call's
				// apply_value_path, as the compiled path node reads it
				for st in n.path() {
					if (st.kind != .member && st.kind != .attr && st.kind != .child) || st.name == ''
						|| st.computed_name != '' || st.kind_test != .none || st.predicates.len > 0 {
						return c.fail()
					}
				}
				inner := c.node(cx.program_call(cx.ProgramCallFields{
					...n.fields()
					path: []cx.ProgramPathStep{}
				}))
				if !c.ok || isnil(inner) {
					return c.fail()
				}
				mut cn_ := cn_new()
				cn_.k = .path
				cn_.name = n.name
				cn_.kids = [inner]
				cn_.steps = n.path()
				cn_.attr_ask = inner.k == .call_e && n.path().len == 1 && g_ring2_attr.len > 0
					&& call_attr_answers(&n)
				return cn_
			}
			if n.path().len > 0 || n.fallible() || n.must_succeed() || !n.explicit_call()
				|| n.name in c.names {
				return c.fail()
			}
			if labelled && (isnil(c.ds) || n.arg_labels().len != n.args().len || n.name in c.ds.bindings
				|| (n.name !in c.ds.closures && (builtin_fn_name(n.name)
				|| builtin_purity_row(n.name) != `-`))) {
				// a labelled call of a builtin or a bound value stays the
				// walker's; a def's — a sibling, a module member, a program
				// def the scope does not hold yet — is resolved when the call
				// runs and bound by invoke_closure_l (exec_call_d_labelled;
				// https://github.com/cx-home/cx-core-code/issues/413 P3)
				return c.fail()
			}
			if !labelled && builtin_fn_name(n.name) && n.name !in compiled_def_builtins
				&& builtin_purity_row(n.name) == `p`
				&& (isnil(c.ds) || (n.name !in c.ds.closures && n.name !in c.ds.bindings)) {
				// a core builtin the tree has no arm for (`[$name $e]`,
				// `[$exists $e@k]`, `[$map-get $m k]`): the walker's call, its
				// arguments' names bound (wnode_holes;
				// https://github.com/cx-home/cx-core-code/issues/413 P3)
				if c.impure && !native_impure_compiles && n.name in impure_tree_builtins
					&& n.args().len == 1 {
					// P5: on an impure def's tree `[$name X]` is the tree's
					// own builtin call (exec_call_b: invoke_builtin's arm over
					// X's value, an element answer bails), X a node of the
					// tree — no hole
					c.refs[n.name] = true
					mut cn_ := cn_new()
					cn_.k = .call_b
					cn_.name = n.name
					cn_.kids = [c.node(n.args()[0])]
					cn_.bidx = c.next_bidx()
					return cn_
				}
				if wl := c.wnode_holes(cx.ProgramNode(n)) {
					return wl
				}
				return c.wcall_args(n)
			}
			c.refs[n.name] = true
			// the walker's prefix consumer (cx-private#1843 §26): the builtin
			// $first of a [?for] reads it bounded by one yield
			prefix_bound := n.name == 'first' && n.args().len == 1 && n.args()[0] is cx.ProgramForComp
				&& (isnil(c.ds) || (n.name !in c.ds.closures && n.name !in c.ds.bindings))
			mut kids := []&CN{}
			for a in n.args() {
				if a is cx.ProgramLiteral && a.kind == .cx_element && a.name() == cx.program_spread_name {
					return c.fail()
				}
				if prefix_bound {
					kids << c.node(for_comp_prefix_bounded(a, 1))
					continue
				}
				kids << c.node(a)
			}
			// cx-examples#249: a join over find-all-text written in place
			// (eval_join_find_all_text's shape) is tried fused when it runs
			jfat := !labelled && cn_join_fat_shape(n, kids)
			// https://github.com/cx-home/cx-core-code/issues/297: a join of slices
			// written in place is made at its final size when it runs
			jsl := !labelled && !jfat && cn_join_slices_shape(n, kids)
			// https://github.com/cx-home/cx-core-code/issues/297 fix 4: a get of a
			// plain array answers on the call (exec_call_d_jsg)
			jsg := !labelled && !jfat && !jsl && n.args().len == 2 && kids.len == 2 && n.name.ends_with(':get')
				&& !isnil(kids[0]) && !isnil(kids[1])
			// cx-examples#249: reverse over a replace, and translate over that reverse,
			// written in place read the new text in its own buffer when they run
			fstr := if labelled { u8(0) } else { cn_fresh_str_shape(n, kids) }
			// cx-examples#249 change 14: a def call's tree answer passed straight
			// to a def call is held in its arena (exec_call_d_holding)
			hkids := !labelled && !jfat && !jsl && fstr == 0 && cn_holds_kids(kids)
			if !isnil(c.ds) && n.name in c.ds.closures {
				mut cn_ := cn_new()
				cn_.k = .call_d
				cn_.name = n.name
				cn_.kids = kids
				cn_.slot = if n.name.contains(':') { 1 } else { 0 }
				// a labelled call (cx-private#1979: `[$gr $i g="yo"]`): the
				// labels, run through invoke_closure_l's binding
				if labelled {
					cn_.cold().keys = n.arg_labels().clone()
				}
				cn_.jfat = jfat
				cn_.jsl = jsl
				cn_.jpure = jsl && cn_jsl_pure(kids)
				cn_.jsg = jsg
				cn_.fstr = fstr
				cn_.cxf = cx_free_call_name(n.name)
				cn_.hkids = hkids && cn_mark_hold(kids)
				return cn_
			}
			if !isnil(c.ds) && n.name in c.ds.bindings {
				return c.fail()
			}
			if c.effects && !labelled && !n.name.contains(':') && !builtin_fn_name(n.name)
				&& builtin_is_impure(n.name) {
				c.saw_effect = true
				mut cn_ := cn_new()
				cn_.k = .call_e
				cn_.name = n.name
				cn_.kids = kids
				return cn_
			}
			if n.name.contains(':') {
				// a module member not registered yet: resolved when the call
				// runs, as a sibling def is (a cx-stdlib/cx member, which
				// reads its caller's frame, bails there)
				if isnil(c.ds) {
					return c.fail()
				}
				mut cn_ := cn_new()
				cn_.k = .call_d
				cn_.name = n.name
				cn_.kids = kids
				cn_.slot = if n.name.contains(':') { 1 } else { 0 }
				if labelled {
					cn_.cold().keys = n.arg_labels().clone()
				}
				cn_.jfat = jfat
				cn_.jsl = jsl
				cn_.jpure = jsl && cn_jsl_pure(kids)
				cn_.jsg = jsg
				cn_.fstr = fstr
				cn_.cxf = !labelled && cx_free_call_name(n.name)
				cn_.hkids = hkids && cn_mark_hold(kids)
				return cn_
			}
			if builtin_fn_name(n.name) && !builtin_is_impure(n.name)
				&& n.name in compiled_def_builtins {
				mut cn_ := cn_new()
				cn_.k = .call_b
				cn_.name = n.name
				cn_.kids = kids
				cn_.bidx = c.next_bidx()
				return cn_
			}
			if !isnil(c.ds) && !builtin_fn_name(n.name) {
				// a def not registered yet — the def being compiled calling
				// itself, or a later sibling: resolved when the call runs
				// (a name the scope does not hold as a def then bails)
				mut cn_ := cn_new()
				cn_.k = .call_d
				cn_.name = n.name
				cn_.kids = kids
				cn_.slot = if n.name.contains(':') { 1 } else { 0 }
				if labelled {
					cn_.cold().keys = n.arg_labels().clone()
				}
				cn_.jfat = jfat
				cn_.jsl = jsl
				cn_.jpure = jsl && cn_jsl_pure(kids)
				cn_.jsg = jsg
				cn_.fstr = fstr
				cn_.cxf = !labelled && cx_free_call_name(n.name)
				cn_.hkids = hkids && cn_mark_hold(kids)
				cn_.sbf = !builtin_is_impure(n.name) && !labelled
				return cn_
			}
			return c.fail()
		}
		cx.ProgramForComp {
			if c.col_comp(n) {
				if fc := c.fcomp_holes(cx.ProgramNode(n)) {
					return fc
				}
			}
			return c.for_comp(n)
		}
		cx.ProgramDirective {
			// [?to-array] / [?to-sequence] / [?to-map] of a comprehension over
			// columnar data: the interpreter's directive over it, whose
			// consumer the fused passes read (a [?to-map] of a grouping is
			// built from its groups, g_fa_map_comp) — cx-private#2047
			if n.name in ['to-array', 'to-sequence', 'to-map'] && n.path().len == 0
				&& n.slots().len == 1 && n.slots()[0].kind == .positional {
				sv := n.slots()[0].value
				if sv is cx.ProgramForComp {
					if c.col_comp(sv) {
						if fc := c.fcomp_holes(cx.ProgramNode(n)) {
							return fc
						}
					}
				}
				// [?to-array [$join A B OPTS]] over two sources of columnar data
				// (H2O j1q3, cx-private#2047): the interpreter's call and
				// directive, as for a comprehension over them — a compiled-tree
				// node there beside the loads' effects refused the unit
				// (cx-private#2055)
				if c.col_join_call(sv) {
					if fc := c.fcomp_holes(cx.ProgramNode(n)) {
						return fc
					}
				}
			}
			// a directive that carries a trailing path — [?else A B]/step, [?if …]/step,
			// [?match …]/step, [?let …]/step: no case below takes the step (each
			// built its node from the slots alone and the def answered the form's own
			// value, the path dropped) — the def keeps the walker, which takes it
			// (https://github.com/cx-home/cx-core-code/issues/430)
			if n.path().len > 0 {
				return c.fail()
			}
			if n.name in region_slots {
				return c.region(n)
			}
			match n.name {
				'else' {
					if n.slots().len != 2 || n.slots().any(it.kind != .positional) {
						return c.fail()
					}
					e := c.node(n.slots()[0].value)
					d := c.node(n.slots()[1].value)
					mut cn_ := cn_new()
					cn_.k = .else_
					cn_.kids = [e, d]
					return cn_
				}
				'if' {
					if n.slots().len == 0 {
						return c.fail()
					}
					then_e := directive_clause(n, 'then') or { return c.fail() }
					else_e := directive_clause(n, 'else') or { return c.fail() }
					// the condition, then the [then …] / [else …] clause children
					for i, s in n.slots() {
						if s.kind != .positional {
							return c.fail()
						}
						if i == 0 {
							continue
						}
						v := s.value
						if v is cx.ProgramLiteral {
							if v.kind == .cx_element && v.name() in ['then', 'else'] {
								continue
							}
						}
						return c.fail()
					}
					if n.slots().len != 3 {
						return c.fail()
					}
					cond := c.node(n.slots()[0].value)
					t := c.node(then_e)
					e := c.node(else_e)
					mut cn_ := cn_new()
					cn_.k = .if_
					cn_.kids = [cond, t, e]
					return cn_
				}
				'reduce' {
					return c.reduce(n)
				}
				// [?to-array E] is [?to-sequence E] answering the array marker
				// (CN.name 'array'): fasta's generator ran on the walker for it
				'to-sequence', 'to-array' {
					mode := if n.name == 'to-array' { 'array' } else { '' }
					if n.path().len > 0 || n.slots().len != 1 || n.slots()[0].kind != .positional {
						return c.fail()
					}
					v := n.slots()[0].value
					if v is cx.ProgramDirective {
						if v.name == 'scan' {
							r := c.reduce(v)
							if !c.ok || isnil(r) {
								return c.fail()
							}
							mut cn_ := cn_new()
							cn_.k = .scan_seq
							cn_.name = mode
							cn_.kids = r.kids
							cn_.slots = r.slots
							return cn_
						}
						// [?to-sequence [?drop N [?scan …]]] (take, chunks alike):
						// fasta's letters — the scan materialized here only, where
						// the walker's to-sequence forces it too; a scan anywhere
						// else stays the walker's (its single reader reads it in
						// place: [?reduce [?scan …]] at O(1) memory, cx-private#1866)
						if v.name in ['take', 'drop', 'chunks'] && v.path().len == 0 && v.slots().len == 2
							&& v.slots()[0].kind == .positional && v.slots()[1].kind == .positional
							&& !directive_has_spread(v) {
							sv := v.slots()[1].value
							if sv is cx.ProgramDirective {
								if sv.name == 'scan' {
									cnt := c.node(v.slots()[0].value)
									r := c.reduce(sv)
									if !c.ok || isnil(cnt) || isnil(r) {
										return c.fail()
									}
									mut sc := cn_new()
									sc.k = .scan_seq
									sc.name = ''
									sc.kids = r.kids
									sc.slots = r.slots
									mut it_ := cn_new()
									it_.k = .iter_
									it_.name = v.name
									it_.kids = [cnt, sc]
									mut cn_ := cn_new()
									cn_.k = .to_seq
									cn_.name = mode
									cn_.kids = [it_]
									return cn_
								}
							}
						}
					}
					// [?to-sequence [?zip S1 S2 …]] whose sources hold a [?scan] —
					// bare or under [?drop|take|chunks N] (fasta's cumulative,
					// census item L): the to-sequence forces the zip, so each such
					// scan is materialized as above (a scan over a lazy source
					// bails: exec_scan_seq reads plain items only)
					if v is cx.ProgramDirective && v.name == 'zip' && v.path().len == 0 && v.slots().len >= 2
						&& !directive_has_spread(v) && v.slots().all(it.kind == .positional)
						&& v.slots().any(scan_src_shape(it.value)) {
						mut srcs := []&CN{cap: v.slots().len}
						for sl in v.slots() {
							src := c.scan_src(sl.value) or { c.node(sl.value) }
							if !c.ok || isnil(src) {
								return c.fail()
							}
							srcs << src
						}
						mut it_ := cn_new()
						it_.k = .iter_
						it_.name = 'zip'
						it_.kids = srcs
						mut cn_ := cn_new()
						cn_.k = .to_seq
						cn_.name = mode
						cn_.kids = [it_]
						return cn_
					}
					mut cn_ := cn_new()
					cn_.k = .to_seq
					cn_.name = mode
					cn_.kids = [c.node(v)]
					return cn_
				}
				'match' {
					return c.match_multi(n)
				}
				// [?str "… {hole} …"] as a value: the literal pieces kept, the
				// holes compiled in order (eval_str's slot labels 'lit' / 'hole');
				// pi-digits' main, binary-trees' report defs, k-nucleotide's and
				// regex-redux's lines were refused whole at the directive
				// (cx-private#1934 s2b; the arm 5fe3c941 dropped beside 'scan')
				'str' {
					if n.path().len > 0 || n.slots().len == 0 {
						return c.fail()
					}
					mut kinds := []string{cap: n.slots().len}
					mut keys := []string{cap: n.slots().len}
					mut kids := []&CN{}
					for s in n.slots() {
						match s.label {
							'lit' {
								lit := s.value
								if lit is cx.ProgramLiteral {
									kinds << 'lit'
									keys << lit.str_val()
									continue
								}
								return c.fail()
							}
							'hole' {
								h := c.node(s.value)
								if !c.ok || isnil(h) {
									return c.fail()
								}
								kinds << 'hole'
								keys << ''
								kids << h
							}
							else {
								return c.fail()
							}
						}
					}
					mut cn_ := cn_new()
					cn_.k = .str_
					if kinds.len > 0 {
						cn_.cold().kinds = kinds
					}
					if keys.len > 0 {
						cn_.cold().keys = keys
					}
					cn_.kids = kids
					return cn_
				}
				// [?take N S], [?drop N S], [?chunks N S] as a value: two
				// positional slots, no path, no spread (cx-private#1934 s2b —
				// fasta's `[?to-sequence [?drop 1 [?scan …]]]` and
				// `[?to-sequence [?take [* 2 $n] …]]`, pi-digits'
				// `[?enumerate [?chunks 10 …]]` were refused whole; the
				// for-generator form `[in $x [?drop N S]]` is CForStep.skip)
				'take', 'drop', 'chunks' {
					if n.path().len > 0 || n.slots().len != 2 || n.slots()[0].kind != .positional
						|| n.slots()[1].kind != .positional || directive_has_spread(n) {
						return c.fail()
					}
					// an in-place [$range] source is the walker's: it reads the
					// range in place, where this form forces its source to a
					// collection first (cx-core-code#232; code.md §8)
					if src_is_inplace_range(n.slots()[1].value) {
						return c.fail()
					}
					// [?take N [$f …]] with f a def (or a bound lambda) whose
					// [?for] the walker bounds to N (cx-private#2049, gap-326)
					if n.name == 'take' && c.prefix_source_call(n.slots()[1].value) {
						return c.fail()
					}
					cnt := c.node(n.slots()[0].value)
					src := c.node(n.slots()[1].value)
					if !c.ok || isnil(cnt) || isnil(src) {
						return c.fail()
					}
					mut cn_ := cn_new()
					cn_.k = .iter_
					cn_.name = n.name
					cn_.kids = [cnt, src]
					return cn_
				}
				// [?zip S1 S2 …] as a value: two or more positional slots, no
				// path, no spread (the spread form makes the source count data,
				// eval_zip_directive; cx-private#1934 s2c — fasta's `rows`,
				// k-nucleotide's, regex-redux's and reverse-complement's pairs
				// were refused whole at the directive)
				// [?map SOURCE [using [?fn ($x) BODY]] [par]] as a value
				// (cx-private#1965, DIVERGE-1: k-nucleotide's, regex-redux's and
				// binary-trees' mains fanned their jobs out this way and were
				// refused whole at the directive): the source compiled; the
				// lambda built as eval_fn builds it, its captures read from this
				// body's slots; then the walker's own par_map over it, so the
				// answer is the walker's eager iterator. Without [par], the
				// walker's lazy iterator over the same parked transform
				// (cx-private#1999); a [par N] width and every other shape stay
				// the walker's.
				'map' {
					return c.map_par(n)
				}
				'take-while', 'drop-while' {
					return c.while_lazy(n)
				}
				// [?fn (\$x …) BODY] as a value (cx-private#1998, DIVERGE-1:
				// n-body's offset was refused whole at the directive): the
				// closure eval_fn builds, its captures read from this body's
				// slots (exec_fn_val); a parameter list of typed, named, rest or
				// defaulted parameters stays the walker's
				'fn' {
					if n.path().len > 0 || directive_has_spread(n) || fn_param_specs(n).len > 0 {
						return c.fail()
					}
					params, body := extract_params_and_body(n) or { return c.fail() }
					if !c.lambda_refs(n) {
						return c.fail()
					}
					mut keys := []string{cap: c.names.len}
					mut slots := []int{cap: c.names.len}
					for nm, sl in c.names {
						keys << nm
						slots << sl
					}
					// cx-private#2051: the body compiled in this context as
					// well, its parameters slots of this body (CN.fbody,
					// CN.pslots), for native code to inline a call of the
					// value where the value is only ever called ([$p 'vx'] in
					// n-body's offset); a body outside the subset leaves the
					// value as it was (fbody nil), this context as it was
					mut fbody := &CN(unsafe { nil })
					mut pslots := []int{}
					if params.len > 0 && c.ok {
						mut dup := false
						for i, p in params {
							if params.index(p) != i {
								dup = true
							}
						}
						if !dup {
							saved := c.names.clone()
							refs0 := c.refs.clone()
							frees0 := c.frees.clone()
							lslots0 := c.loop_slots.clone()
							nslots0 := c.nslots
							was := c.in_loop
							c.in_loop = false
							for p in params {
								c.refs[p] = true
								c.names[p] = c.nslots
								pslots << c.nslots
								c.nslots++
							}
							fb := c.node(body)
							c.in_loop = was
							c.names = saved.clone()
							c.loop_slots = lslots0
							if c.ok && !isnil(fb) {
								fbody = fb
							} else {
								c.ok = true
								c.refs = refs0.clone()
								c.frees = frees0.clone()
								c.nslots = nslots0
								pslots = []int{}
							}
						}
					}
					mut cn_ := cn_new()
					cn_.k = .iter_
					cn_.name = 'fn_val'
					cn_.cold().asts = [cx.ProgramNode(n)]
					if keys.len > 0 {
						cn_.cold().keys = keys
					}
					cn_.slots = slots
					if !isnil(fbody) {
						cn_.cold().fbody = fbody
					}
					if pslots.len > 0 {
						cn_.cold().pslots = pslots
					}
					return cn_
				}
				'zip' {
					if n.path().len > 0 || n.slots().len < 2 || directive_has_spread(n) {
						return c.fail()
					}
					mut srcs := []&CN{cap: n.slots().len}
					for s in n.slots() {
						if s.kind != .positional {
							return c.fail()
						}
						src := c.node(s.value)
						if !c.ok || isnil(src) {
							return c.fail()
						}
						srcs << src
					}
					mut cn_ := cn_new()
					cn_.k = .iter_
					cn_.name = 'zip'
					cn_.kids = srcs
					return cn_
				}
				// [?async BODY] bound by a [?let] whose every later use of the
				// name is a plain [?await] (async_admits, cx-private#2046 family
				// C, futures): BODY's value where the [?async] stands; the
				// [?await] reads it back. Any other [?async] / [?await] keeps
				// the walker's future (async.v)
				'async' {
					if !c.async_ok || n.path().len > 0 || n.slots().len != 1
						|| n.slots()[0].kind != .positional {
						return c.fail()
					}
					c.async_ok = false
					body := c.node(n.slots()[0].value)
					if !c.ok || isnil(body) {
						return c.fail()
					}
					mut cn_ := cn_new()
					cn_.k = .iter_
					cn_.name = 'async'
					cn_.kids = [body]
					return cn_
				}
				'await' {
					if n.path().len > 0 || n.slots().len != 1 || n.slots()[0].kind != .positional {
						return c.fail()
					}
					av := n.slots()[0].value
					if av !is cx.ProgramBinding {
						return c.fail()
					}
					ab := av as cx.ProgramBinding
					if ab.path().len > 0 || ab.type_test() != '' || ab.is_rest() {
						return c.fail()
					}
					fslot := c.names[ab.name] or { return c.fail() }
					if !c.fut_slots[fslot] {
						return c.fail()
					}
					kid := c.node(av)
					if !c.ok || isnil(kid) {
						return c.fail()
					}
					mut cn_ := cn_new()
					cn_.k = .iter_
					cn_.name = 'await'
					cn_.kids = [kid]
					return cn_
				}
				'receive' {
					// [?receive from=… max=… deadline=…] in an impure body
					// (cx-private#2048, the fabric client's drain): the effect
					// call receive_call_name over its operands in slot order —
					// from, then max= and deadline= where written — made and
					// logged as an impure native's call (exec_call_e; the
					// native code's 'eff' site). The walker's [?receive] reads
					// the same operands back from a bailed run's log.
					if !c.effects || n.path().len > 0 || n.slots().any(it.kind != .labeled
						|| it.label !in ['from', 'max', 'deadline']) {
						return c.fail()
					}
					from_n := labeled_slot(n, 'from') or { return c.fail() }
					mut ops := [from_n]
					if mn := labeled_slot(n, 'max') {
						ops << mn
					}
					if dn := labeled_slot(n, 'deadline') {
						if ops.len == 1 {
							return c.fail()
						}
						ops << dn
					}
					if n.slots().len != ops.len {
						return c.fail()
					}
					mut kids := []&CN{}
					for o in ops {
						kids << c.node(o)
					}
					if !c.ok {
						return c.fail()
					}
					c.saw_effect = true
					mut cn_ := cn_new()
					cn_.k = .call_e
					cn_.name = receive_call_name
					cn_.kids = kids
					return cn_
				}
				'do' {
					// an impure def's tail [?do] (cx-private#2047, compile_def_x):
					// its forms in order, bound to slots of their own, answering
					// null — a let with no names
					if isnil(c.do_tail) || n.slots().data != c.do_tail || n.slots().len == 0
						|| n.slots().any(it.kind != .positional) {
						return c.fail()
					}
					mut kids := []&CN{}
					mut slots := []int{}
					for s in n.slots() {
						kids << c.node(s.value)
						slots << c.nslots
						c.nslots++
					}
					if !c.ok {
						return c.fail()
					}
					mut nul_ := cn_new()
					nul_.k = .lit
					nul_.v = cx.mk_null()
					kids << nul_
					mut cn_ := cn_new()
					cn_.k = .let_
					cn_.kids = kids
					cn_.slots = slots
					return cn_
				}
				'let', 'loop' {
					mut positionals := []cx.ProgramNode{}
					for s in n.slots() {
						if s.kind != .positional {
							return c.fail()
						}
						positionals << s.value
					}
					if positionals.len < 2 {
						return c.fail()
					}
					mut kids := []&CN{}
					mut slots := []int{}
					saved := c.names.clone()
					saved_cols := c.cols.clone()
					saved_ocols := c.ocols.clone()
					for i := 0; i < positionals.len - 1; i++ {
						name, vexpr := binding_clause(positionals[i]) or { return c.fail() }
						c.refs[name] = true
						mut is_fut := false
						if n.name == 'let' && vexpr is cx.ProgramDirective {
							if vexpr.name == 'async' {
								if !c.async_admits(name, vexpr, positionals[i + 1..]) {
									return c.fail()
								}
								is_fut = true
							}
						}
						c.async_ok = is_fut
						mut vk := c.node(vexpr)
						c.async_ok = false
						// a def call a [?let] binds holds a native tree answer in its
						// arena (cx-private#1934 lever 8b, performance_budget.md §6)
						if n.name == 'let' && c.ok && !isnil(vk) && vk.k == .call_d {
							vk.hold = true
						}
						// a name bound to columnar data (cx-private#2047): a
						// comprehension over it is handed to the columnar
						// engine (col_comp)
						if n.name == 'let' && c.ok && !isnil(vk) && (vk.k == .fcomp || col_reader_call(vexpr)) {
							c.cols[name] = true
						} else {
							c.cols.delete(name)
						}
						if n.name == 'let' && c.ok && !isnil(vk) && vk.k == .fcomp {
							c.ocols[name] = true
							if isnil(c.fsums) {
								c.fsums = &FjSumSites{}
							}
							vk.cold().klet = &FjLet{
								name:  name
								rest:  positionals[i + 1..].clone()
								sites: c.fsums
							}
						} else {
							c.ocols.delete(name)
						}
						kids << vk
						// a fresh slot per binding: the value an inner form
						// shadows is never overwritten
						c.names[name] = c.nslots
						if is_fut {
							c.fut_slots[c.nslots] = true
						}
						slots << c.nslots
						c.nslots++
					}
					was := c.in_loop
					was_slots := c.loop_slots
					if n.name == 'loop' {
						c.in_loop = true
						c.loop_slots = slots.clone()
					}
					kids << c.node(positionals[positionals.len - 1])
					c.in_loop = was
					c.loop_slots = was_slots
					c.names = saved.clone()
					c.cols = saved_cols.clone()
					c.ocols = saved_ocols.clone()
					mut ln := cn_new()
					ln.k = if n.name == 'loop' { CK.loop_ } else { CK.let_ }
					ln.kids = kids
					ln.slots = slots
					if n.name == 'loop' && c.ok {
						cn_loop_reuse(ln)
					}
					if n.name == 'let' {
						// a [?let]-bound [?map … [par]] read only as a join's parts
						// binds [?to-array] of it (let_par_map_joined, kept out of
						// node_inner: cli.order places node_inner, and its size is
						// the OUT floor's)
						if c.ok {
							ln = c.let_par_map_joined(ln, slots)
						}
						ln.own = cn_let_own_shape(ln)
						// the bindings that may call a def (let_scrub, cx-examples#249)
						for bi in 0 .. ln.slots.len {
							if bi < ln.kids.len - 1 && !isnil(ln.kids[bi]) && !cn_ru_pure(ln.kids[bi]) {
								mut hk := unsafe { &CN(ln.kids[bi]) }
								hk.lheavy = true
							}
						}
					}
					return ln
				}
				else {
					return c.fail()
				}
			}
		}
		else {
			return c.fail()
		}
	}
}

// let_par_map_joined: a [?let]-bound [?map … [using [?fn …]] [par]] with a
// loop (CN.fr) whose name is read only as the parts of a join
// (par_map_joined_only) binds the map's items as an array, [?to-array] of it:
// the native backend lowers that as its loop (cx-private#2046: regex-redux's
// main joins its [par] counts). LN as it was when nothing changes.
@[noinline]
fn (c &CCtx) let_par_map_joined(ln &CN, slots []int) &CN {
	mut nk := ln.kids.clone()
	mut changed := false
	for bi, bs in slots {
		vk := nk[bi]
		if !isnil(vk) && vk.k == .iter_ && vk.name == 'map_par' && !isnil(vk.fr)
			&& c.par_map_joined_only(nk[bi + 1..], bs) {
			nk[bi] = &CN{
				k:    .to_seq
				name: 'array'
				kids: [vk]
			}
			changed = true
		}
	}
	if !changed {
		return ln
	}
	return &CN{
		k:     ln.k
		kids:  nk
		slots: ln.slots
	}
}

// par_map_joined_only: every read of slot S in NS (a [?let]'s later bindings
// and body) is the first argument of a join — a call of a def whose body is
// [$str-join …] over its parameters (cx-stdlib/strings' join), or of the
// str-join builtin itself — and no lambda written there captures S. A join
// reads its parts in order as the walker's eager iterator gives them, so an
// array of the same items joins to the same text; any other read could tell
// an iterator from an array ([$kind-of], a return), and keeps the map's value.
fn (c &CCtx) par_map_joined_only(ns []&CN, s int) bool {
	mut total := 0
	mut ok := 0
	for k in ns {
		if !c.joined_reads(k, s, mut total, mut ok) {
			return false
		}
	}
	return total > 0 && total == ok
}

fn (c &CCtx) joined_reads(n &CN, s int, mut total &int, mut ok &int) bool {
	if isnil(n) {
		return true
	}
	if n.k == .local && n.slot == s {
		total++
		return true
	}
	if n.k == .iter_ && n.name in ['fn_val', 'map_par', 'map_lazy'] && s in n.slots {
		return false
	}
	if n.kids.len >= 1 && n.kids[0].k == .local && n.kids[0].slot == s && c.is_join_call(n) {
		ok++
	}
	for k in n.kids {
		if !c.joined_reads(k, s, mut total, mut ok) {
			return false
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if cfor_step_reads_slot(st, s) {
				return false
			}
		}
		if !c.joined_reads(n.fr.yield, s, mut total, mut ok) {
			return false
		}
	}
	return true
}

// is_join_call: N calls the str-join builtin — by name, with no def or
// binding of that name in scope (a def registered after this body compiled
// calls itself instead, and the compiled tree bails on it as before) —
// cx-stdlib/strings' join through its [?lib] alias (a forward of str-join), or a
// built def whose body forwards its two parameters to str-join in order. Read
// at compile time without building a lazy def (its build may wait on the very
// lock this compile runs under): a lazy def not built yet is no join here.
fn (c &CCtx) is_join_call(n &CN) bool {
	if n.kids.len != 2 || n.c.keys.len > 0 || isnil(c.ds) {
		return false
	}
	if n.k == .call_b {
		return n.name == 'str-join'
	}
	if n.k != .call_d {
		return false
	}
	if n.name == 'str-join' {
		if _ := scope_closure_of(c.ds, n.name) {
			return false
		}
		return !scope_binds(c.ds, n.name)
	}
	if n.name.contains(':') {
		if m := scope_alias_module(c.ds, n.name.all_before(':')) {
			if m.name == 'cx-stdlib/strings' && n.name.all_after(':') == 'join' {
				return true
			}
		}
	}
	cl0 := scope_closure_of(c.ds, n.name) or { return false }
	if cl0.builtin_name != '' {
		return cl0.builtin_name == 'str-join'
	}
	mut cl := &Closure{
		...cl0
	}
	if !isnil(cl0.lazy) {
		if isnil(cl0.lazy.forced) {
			return false
		}
		cl = cl0.lazy.forced
	}
	if cl.fwd_native_ == 'str-join' {
		return true
	}
	if cl.params.len != 2 || cl.param_specs.any(it.is_rest || it.is_named) || cl.body_.len != 1 {
		return false
	}
	bc := cl.body_[0]
	if bc is cx.ProgramCall {
		if bc.name != 'str-join' || !bc.explicit_call() || bc.args().len != 2 || bc.path().len > 0 {
			return false
		}
		for i, a in bc.args() {
			if a is cx.ProgramBinding {
				if a.name != cl.params[i] || a.path().len > 0 {
					return false
				}
			} else {
				return false
			}
		}
		return true
	}
	return false
}

// scope_alias_module: the module a [?lib] alias names in scope DS or a parent
fn scope_alias_module(ds &Scope, alias string) ?&Module {
	mut sc := unsafe { ds }
	for !isnil(sc) {
		if sa := sc.aliases[alias] {
			m, _ := sa.resolved()
			if isnil(m) {
				return none
			}
			return m
		}
		sc = sc.parent
	}
	return none
}

// scope_closure_of: the closure NAME names from scope DS — its own table, then
// its parents'; `alias:member` through the [?lib] alias's module scope — or none
fn scope_closure_of(ds &Scope, name string) ?Closure {
	mut sc := unsafe { ds }
	if name.contains(':') {
		alias := name.all_before(':')
		member := name.all_after(':')
		for !isnil(sc) {
			if sa := sc.aliases[alias] {
				_, ss := sa.resolved()
				if isnil(ss) {
					return none
				}
				mc := closure_at(unsafe { &ss.closures }, member)
				if isnil(mc) {
					return none
				}
				return *mc
			}
			sc = sc.parent
		}
		return none
	}
	for !isnil(sc) {
		cl := closure_at(unsafe { &sc.closures }, name)
		if !isnil(cl) {
			return *cl
		}
		sc = sc.parent
	}
	return none
}

// scope_binds: a binding of NAME in scope DS or a parent
fn scope_binds(ds &Scope, name string) bool {
	mut sc := unsafe { ds }
	for !isnil(sc) {
		if name in sc.bindings {
			return true
		}
		sc = sc.parent
	}
	return false
}

// match_multi compiles the multi-arm [?match VALUE [case PATTERN BODY] …
// [else BODY]] whose patterns structural_match decides: one scrutinee, [case]
// arms without [where], an optional [else] last. A pattern's binder names
// take fresh slots in its arm's body. At run time a .not_applicable verdict,
// an err scrutinee (the arms' err capture), a bind of a name the pattern was
// not read to bind, or no arm and no [else] (the walker's refusals) bails.
fn (mut c CCtx) match_multi(d cx.ProgramDirective) &CN {
	if d.slots().len < 3 || d.slots()[0].kind != .positional {
		return c.fail()
	}
	mut kids := [c.node(d.slots()[0].value)]
	mut arms := []CArm{}
	mut has_else := false
	mut i := 1
	for i < d.slots().len {
		s := d.slots()[i]
		if has_else || s.kind != .labeled || s.label !in ['case', 'else'] || i + 1 >= d.slots().len
			|| d.slots()[i + 1].kind != .labeled || d.slots()[i + 1].label != 'yield' {
			return c.fail()
		}
		body := d.slots()[i + 1].value
		i += 2
		if s.label == 'else' {
			has_else = true
			kids << c.node(body)
			continue
		}
		pat := s.value
		if pat is cx.ProgramPathExpr {
			return c.fail()
		}
		// a call-shaped pattern other than `_` and the null pattern ([err …],
		// an element head) is never structural_match's to decide: the arm
		// would bail every run after the scrutinee ran (cx-core-code#171)
		if pat is cx.ProgramCall && !(pat.name == '_' && pat.args().len == 0) {
			_ := null_pattern_matches(pat, cx.mk_null()) or { return c.fail() }
		}
		mut names := []string{}
		match_pattern_binders(pat, mut names)
		saved := c.names.clone()
		mut slots := []int{}
		for nm in names {
			if names.filter(it == nm).len > 1 {
				return c.fail()
			}
			c.refs[nm] = true
			c.names[nm] = c.nslots
			slots << c.nslots
			c.nslots++
		}
		kids << c.node(body)
		c.names = saved.clone()
		mut arr_n := -1
		mut arr_slots := []int{}
		if pat is cx.ProgramLiteral && pat.kind == .array_lit {
			arr_n = pat.items().len
			for it in pat.items() {
				if it is cx.ProgramBinding && it.path().len == 0 && !it.is_rest() && it.type_test() == '' {
					arr_slots << if it.name == '_' { -1 } else { slots[names.index(it.name)] }
				} else {
					arr_n = -1
					break
				}
			}
		}
		arms << CArm{
			pat:       pat
			names:     names
			slots:     slots
			arr_n:     arr_n
			arr_slots: arr_slots
		}
	}
	if arms.len == 0 {
		return c.fail()
	}
	return &CN{
		k:    .match_
		kids: kids
		slot: if has_else { 1 } else { 0 }
		c:    &CNCold{
			arms: arms
		}
	}
}

// match_pattern_binders collects the names a pattern can bind (every
// binding inside its collection and map literals).
fn match_pattern_binders(p cx.ProgramNode, mut out []string) {
	match p {
		cx.ProgramBinding {
			out << p.name
		}
		cx.ProgramLiteral {
			for it in p.items() {
				match_pattern_binders(it, mut out)
			}
		}
		else {}
	}
}

// compiled_def_builtins are the pure builtins a compiled body calls directly
// (invoke_builtin's numeric family); any other head keeps the walker.
// string-length (cx-private#2047: the cx pivots queries' cb-isdate had no
// compiled tree, refused at it) is invoke_builtin's own arm: a collection or
// an err argument bails to the walker's diagnostic (exec_call_b).
// kind-of and is-kind (cx-private#2047: the pivots queries' cb-cell had no
// compiled tree, refused at kind-of) are invoke_builtin's own arms over the
// evaluated operand — an err operand is :err there as in the walker; an
// operand whose evaluation bails leaves the call to the walker, whose direct
// call reads a refusal as an err (eval_call, gap-258); an unknown kind name's
// err answer bails as every builtin's does
// impure_tree_builtins: the builtins an impure def's tree calls directly
// beside compiled_def_builtins (https://github.com/cx-home/cx-core-code/issues/413
// P5: `[$name X]` was a walker hole on the lane); a pure def's tree keeps the
// hole, which the native backend hosts
const impure_tree_builtins = ['name']

const compiled_def_builtins = ['abs', 'floor', 'ceiling', 'round', 'mod', 'idiv', 'div', 'pow',
	'sqrt', 'min', 'max', 'not', 'sum', 'count', 'range', 'string', 'concat', 'first', 'last', 'nth',
	'string-length', 'kind-of', 'is-kind']

// CRun carries a compiled run's control: a value, a [break] / [continue] out
// of the innermost loop, or a bail to the walker.
enum CCtl {
	val
	brk
	cont
	bail
	// tail: a self call in tail position (CN.tail_self) — run_compiled
	// re-runs the body over CRun.targs
	tail
}

// The empty arrays a CRun's fields start as: an empty array literal allocates
// a block under vgc (#657's managed-buffer contract), and a CRun is built per
// compiled call — six of them were most of a call's allocations (binary-trees:
// a third of its GC cycles). A field grows off the shared one on its first
// push (cap 0), which is never written.
const crun_no_nodes = []cx.Node{}
const crun_no_binds = []StructuralBind{}
const crun_no_bools = []bool{}
const crun_no_bufs = [][]cx.Node{}
const crun_no_scalars = []cx.ScalarNode{}

const crun_no_f64s = []f64{}

const crun_no_fpends = []FPend{}

// crun_scalars_at, crun_f64s_at and crun_fpends_at hand the first `n` entries
// of a fixed array on the caller's stack over in place, as an array that never
// grows or frees (exec_nary's operands, cx-private#1836): slicing the fixed
// array (`a[..n]`) copied it into a fresh heap array. The view lives no longer
// than the caller's frame.
@[inline]
fn crun_scalars_at(p &cx.ScalarNode, n int) []cx.ScalarNode {
	mut vs := unsafe { crun_no_scalars }
	unsafe {
		vs.data = p
		vs.len = n
		vs.cap = n
		vs.flags = .nogrow | .nofree
	}
	return vs
}

@[inline]
fn crun_f64s_at(p &f64, n int) []f64 {
	mut vs := unsafe { crun_no_f64s }
	unsafe {
		vs.data = p
		vs.len = n
		vs.cap = n
		vs.flags = .nogrow | .nofree
	}
	return vs
}

@[inline]
fn crun_fpends_at(p &FPend, n int) []FPend {
	mut vs := unsafe { crun_no_fpends }
	unsafe {
		vs.data = p
		vs.len = n
		vs.cap = n
		vs.flags = .nogrow | .nofree
	}
	return vs
}
// crun_no_labels: the labels of a positional compiled call (an empty array
// literal allocates a block per call under vgc)
const crun_no_labels = []string{}
// crun_no_attrs: the attributes of an element the run builds — an Element
// literal that names no attrs allocates an empty block for them under vgc,
// one more allocation per array, sequence and window value
const crun_no_attrs = []cx.Attribute{}

struct CRun {
mut:
	slots []cx.Node = crun_no_nodes
	// cnt: the count-only budget this run adds its steps to (nil: no count
	// open; compiled_count.v, https://github.com/cx-home/cx-core-code/issues/438 S2)
	cnt &EvalBudget = unsafe { nil }
	// ru_key / ru_blk: the [continue] (cont CN) whose last call answered the
	// array block ru_blk, made or written by a join for this loop alone
	// (exec_cont_ru; cx-core-code#297)
	ru_key voidptr
	ru_blk voidptr
	// kf_key / kf_node: the reuse [continue] whose last call answered kf_node, an
	// array nothing else holds (exec_ru_fresh, compiled_kernel.v;
	// https://github.com/cx-home/cx-core-code/issues/308)
	kf_key  voidptr
	kf_node cx.Node
	kf_cell KFresh
	// lever 4b (cx-core-code#297): fresh_n / fresh — the call (CN) whose light
	// run just answered the fresh block `fresh` (exec_call_d_args); own_arg — the
	// argument block of the next exec_call_d_args that is such an answer, held by
	// nothing but the argument (exec_call_d_small); ru_own — the root reuse loop
	// carries an owned argument block, dead when the loop breaks with a number
	fresh_n voidptr
	fresh   voidptr
	own_arg voidptr
	ru_own  voidptr
	// lever 8: the packed answer block of the next exec_call_d_args's argument
	// that is a comprehension answered fresh (exec_call_d_small), held by nothing
	// but the argument
	own_seq voidptr
	// the record slice: own_seq's items are each a fresh record of its yield;
	// frec counts the fresh records the comprehension being run has yielded
	own_seq_rec bool
	frec        int
	conts []cx.Node = crun_no_nodes
	ds    &Scope = unsafe { nil }
	// cap: a lambda's captured_bindings (its free names' values at
	// creation), read before the defining scope as the walker's frame is
	cap &map[string]cx.Node = unsafe { nil }
	// for_done: the innermost comprehension met its [take N]
	for_done bool
	// rerr: a callee answered a RESOURCE refusal (stack exhaustion, the
	// evaluation budget, cancellation — resource_refusal_codes): it passes
	// through every form of the subset as the walker's railway carries it,
	// so the run answers it instead of bailing. A bail would re-run the body
	// on the walker, which calls the callee again: a deep recursion that
	// meets the stack guard re-ran every level below each compiled level —
	// quadratic, a hang at the guard's depth.
	rerr     cx.Node
	has_rerr bool
	// binds: a compiled [?match] arm's pending binds, one buffer per run
	binds []StructuralBind = crun_no_binds
	// hosted: a walker-hosted comprehension (compiled_for_of) — its free
	// names read the evaluating frame, as a capture of them would
	hosted bool
	// kcd: a hosted run's compiled body (cd is a def call's alone) — what a
	// site's kernel is built over (site_kernel_x)
	kcd &CompiledDef = unsafe { nil }
	// eff_ok: this run may make its call_e calls (run_compiled_y: an effectful
	// body its caller re-runs with the log, no other run open); elog: the
	// calls it made, in order
	eff_ok bool
	// eab0: the abort count the run began with (Rule N, eff_noted: read on the
	// outermost effectful run, eff_root)
	eab0 u64
	// e0 / ne: the first call held in the run (no allocation when the run
	// answers); elog: the calls after it
	e0   EffEntry
	ne   int
	// nap: the entries ever appended (CX_EFF_BAIL_AT counts these: a closed
	// region shortens ne, DESIGN-413 R)
	nap int
	// eup: the effectful run that called this one through a closure value
	// (exec_call_l_eff) — this run's calls are logged in the outermost such
	// run's log, the one a bail arms; effc: the impure io forwarder
	// call_d_closure refused (exec_call_d_args reads it at once)
	eup  &CRun    = unsafe { nil }
	effc &Closure = unsafe { nil }
	// effd: the impure def call_d_closure refused in an effectful run (step B
	// of https://github.com/cx-home/cx-core-code/issues/413 DESIGN-413:
	// exec_call_d_eff makes it inside the run, or through the walker's entry
	// logged as one call)
	effd &Closure = unsafe { nil }
	// capv / has_capv: the captured value call_d_closure found under a call's
	// name that is not the def of that name (a [?fn] calling the step it
	// captured) — exec_call_d_args calls it as exec_call_l calls a local's
	capv     cx.Node
	has_capv bool
	// fresh_room / fresh_cap: the bytes past its text a let that owns its
	// binding asks exec_fstr_reverse to make the new text's buffer with, and
	// the buffer's size it made (exec_let_own: LetOwn.cap, the size the join
	// reads it as)
	fresh_room int
	fresh_cap  int
	// fstr_pending: exec_fstr_reverse, asked by exec_fstr_translate, left the
	// new ASCII text in its own buffer unreversed (the translate reverses it)
	fstr_pending bool
	elog &EffLog = unsafe { nil }
	// plan_hit, plan_src: the comprehension running walks a shaped record list through its first
	// generator's binding (CFor.src_bind): its plan record is made when it finishes
	plan_hit bool
	plan_src cx.Node
	// fset: a hosted run's free-name slots already read (the frame does not
	// change under a run: a callee's frame is its own, pushed and popped
	// within the call) — the name walk once per run, not per item
	fset []bool = crun_no_bools
	// fmask: the free-name slots below 64 already read this run (any run,
	// hosted or not; fset keeps the hosted slots past 64)
	fmask u64
	// fbufs: one yield buffer per comprehension nesting depth, reused by
	// every comprehension the run evaluates there (exec_for copies the
	// shaped answer out): a [?for] inside a per-item [yield] grew a fresh
	// array per item
	fbufs  [][]cx.Node = crun_no_bufs
	fdepth int
	// bcol: the barrier collection the running comprehension's frames reach
	// (cx-private#1965); each comprehension with barriers keeps its own
	bcol &CBarCol = unsafe { nil }
	// cd: the def this run runs; targs: a tail self call's arguments; tbool:
	// one was the last operand of an [and] / [or] (the answer is its EBV)
	cd    &CompiledDef = unsafe { nil }
	targs []cx.Node = crun_no_nodes
	tbool bool
	// bok: the builtin calls (CN.bidx) this run found unshadowed — the name
	// a capture, frame or scope binds cannot change under a run (a callee's
	// frame is its own), so each is checked once per run, not per call
	bok u64
	// dok / ndok: the def calls (CN pointers) a hosted run found its frame does
	// not shadow (binding_shadows_def), checked once per run like bok
	dok  [4]voidptr
	ndok int
	// sok / nsok: the set:contains calls (CN pointers) this run resolved to the
	// set-contains forward with every forward_native_fast condition holding —
	// those hold for the run (no binding of the name can change under it), so
	// a later call goes to the native directly (gap-269: the membership filter
	// beside a compiled [=])
	sok  [4]voidptr
	nsok int
	// abuf / aused: an effectful run's argument slots (cx-examples#302), in the
	// run's C frame as its slots are: exec_call_e takes a call's arguments
	// from them for a native that keeps no argument array (crun_args_unkept),
	// so a round trip's call allocates none; eff_log copies them out on a bail
	abuf  []cx.Node = crun_no_nodes
	aused int
	// eok / neok: the call_e calls (CN pointers) this run found unshadowed,
	// checked once per run like dok
	eok  [4]voidptr
	neok int
	// yc: the bounded range walk's shared checks this hosted yield run reads
	// and writes back (YieldLoopCache); fs / fv / nf: the free names below 64
	// it read from the walk's own frames, by slot — the same for every item
	yc &YieldLoopCache = unsafe { nil }
	// cok / ncok: the def call sites whose capture and scope checks passed
	// this run (call_d_closure)
	cok  [4]voidptr
	ncok int
	fs [4]int
	fv [4]cx.Node
	nf int
	// discard: the run's own comprehension (the root, depth 1) is a [?do]
	// form whose value is discarded (cx-core-code#123,
	// run_compiled_for_discarded): its yields are counted against its
	// bounds and dropped — nested comprehensions are built as always
	discard    bool
	discard_n  i64
	discard_np i64
	// the first err item a discarded root yielded — what [?do] reads of the
	// form's value (code.md §8.14; program-1838-rule-source-…: a yielded err)
	discard_has_err bool
	discard_err     cx.Node
	// cfd: the comprehension depth (fdepth inside it) of a [?for] that is
	// `$count`'s one argument (cx-examples#249): its yields are counted into
	// count_n and dropped, never held; 0 = none
	cfd     int
	count_n i64
	// sfd: the comprehension depth of a [$sum F] whose yields are added as they
	// are made (fold_for), never held; 0 = none. sum_lane: 0 no yield yet, 1 ints
	// (sum_i), 2 floats (sum_f); sum_bad: a yield of the other lane or of another
	// kind after the first, or an int sum past i64 — fold_for answers false and
	// the caller's lane runs F again (it is pure)
	sfd      int
	sum_lane u8
	sum_bad  bool
	sum_i    i64
	sum_f    FBlockSum // RULING SUM-270 (a): the float yields in fixed blocks (sum_blocks.v)
	sum_n    int       // the float yields added so far (the next one's index)
}

// run_compiled_for_discarded runs a walker-hosted comprehension
// (compiled_for_of) whose value is discarded — a [?do] form
// (cx-core-code#123): the same compiled walk, every yield evaluated in order
// and none held. null when it ran; none = bail (the walker evaluates it, as
// for run_compiled_hosted — only the effect-free subset compiles, and a
// yielded err bails, so the walker re-running it observes nothing new). The
// native backend is not asked: it builds the answer.
fn run_compiled_for_discarded(cd &CompiledDef, ds &Scope, mut env MatchEnv) ?cx.Node {
	if cd.nparam != 0 || isnil(cd.root) || cd.root.k != .for_ || isnil(cd.root.fr)
		|| (cd.bails > 2 && cd.bails * 16 > cd.runs) || eval_stack_low() {
		return none
	}
	mut r := CRun{
		slots:   []cx.Node{len: cd.nslots}
		ds:      unsafe { ds }
		hosted:  true
		kcd:     unsafe { cd }
		fset:    if cd.nfree > 0 { []bool{len: cd.nslots} } else { crun_no_bools }
		discard: true
	}
	aborts0 := C.cx_crun_aborts()
	crun_outer_enter()
	_, ctl0 := r.exec(cd.root, mut env)
	C.cx_crun_leave()
	mut ctl := ctl0
	if C.cx_crun_aborts() != aborts0 {
		ctl = .bail
		r.has_rerr = false
	}
	cd_count(cd, ctl == .val)
	if ctl != .val {
		if r.has_rerr {
			return r.rerr
		}
		return none
	}
	if r.discard_has_err {
		return r.discard_err
	}
	return cx.mk_null()
}

// run_compiled_hosted runs a walker-hosted comprehension (compiled_for_of):
// no arguments, its free names read from `env`; none = bail (the walker
// evaluates it).
fn run_compiled_hosted(cd &CompiledDef, ds &Scope, mut env MatchEnv) ?cx.Node {
	if cd.nparam != 0 || (cd.bails > 2 && cd.bails * 16 > cd.runs) || eval_stack_low() {
		return none
	}
	aborts0 := C.cx_crun_aborts()
	g0 := C.cx_crun_guard()
	crun_outer_enter()
	if !native_is_off() {
		// a hot hosted body runs natively (cx-private#1836)
		pg0 := native_g0_enter(g0)
		nv := native_try_hosted(cd, ds, mut env)
		native_g0_leave(pg0)
		if v := nv {
			acted := C.cx_native_acted()
			C.cx_crun_leave()
			if !native_answer_stands(aborts0, acted) {
				return none
			}
			C.atomic_fetch_add_u64(voidptr(&g_compiled_hosted_runs), 1)
			return v
		}
	}
	mut r := CRun{
		slots:  []cx.Node{len: cd.nslots}
		ds:     unsafe { ds }
		hosted: true
		kcd:    unsafe { cd }
		fset:   if cd.nfree > 0 { []bool{len: cd.nslots} } else { crun_no_bools }
	}
	v0, ctl0 := r.exec(cd.root, mut env)
	C.cx_crun_leave()
	v := v0
	mut ctl := ctl0
	if C.cx_crun_aborts() != aborts0 {
		ctl = .bail
		r.has_rerr = false
	}
	if ctl == .val {
		C.atomic_fetch_add_u64(voidptr(&g_compiled_hosted_runs), 1)
	}
	cd_count(cd, ctl == .val)
	if ctl != .val {
		if r.has_rerr {
			return r.rerr
		}
		return none
	}
	// the training run signs a hosted body at its first run's answer, as an
	// executable generates it at its first run, so the image holds it
	// (cx-private#1934 lever 10: n-body's [?const pairs …], run once)
	if native_train && !native_off {
		native_train_sign_hosted(cd, ds, mut env)
	}
	return v
}

// run_compiled runs a compiled def over its arguments; none = bail (the caller
// evaluates the call with the walker).
#include <alloca.h>

fn C.alloca(n usize) voidptr

// g_stack_args_tpl: the empty argument array stack_args (eval.v) copies its
// header from — `[]cx.Node{}` allocates a block even at no capacity
__global g_stack_args_tpl = []cx.Node{}

// compiled_stack_slots_max: a run with at most this many slots keeps them in
// its C frame (run_compiled)
const compiled_stack_slots_max = 64

// crun_eff_args_max: the argument slots an effectful run keeps in its C frame
// (abuf); a call past them allocates its arguments as before
const crun_eff_args_max = 8

// crun_abuf_set gives an effectful run its argument slots: `p` is
// crun_eff_args_max Nodes of the caller's C frame (alloca), zeroed here,
// scanned as the stack is; nothing keeps them past the run (eff_log copies a
// logged call's arguments out)
@[inline]
fn crun_abuf_set(mut r CRun, p voidptr) {
	unsafe {
		vmemset(p, 0, crun_eff_args_max * int(sizeof(cx.Node)))
	}
	r.abuf = frame_nodes(p, crun_eff_args_max)
}

// frame_nodes is the n Nodes at p, slots in a C frame (an alloca or a fixed
// array), as an array that never grows or frees and carries no .managed flag:
// the slots have no array data header, so a slice of them (a builtin's
// `args[2..]`, mark_buffer_has_slices) must not write one before them
// (cx-core-code#234; the walker's stack_args the same)
@[inline]
fn frame_nodes(p voidptr, n int) []cx.Node {
	mut a := unsafe { crun_no_nodes }
	unsafe {
		a.data = p
		a.len = n
		a.cap = n
		a.flags = .nogrow | .nofree
	}
	return a
}

fn run_compiled(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, mut env MatchEnv) ?cx.Node {
	return run_compiled_x(cd, ds, cap, args, false, mut env)
}

// run_compiled_x is run_compiled; stack_ok says the caller has just found
// the stack clear of twice the guard margin (call_d_closure's
// compiled_stack_near), so the probe here would answer the same.
fn run_compiled_x(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, stack_ok bool, mut env MatchEnv) ?cx.Node {
	if cd.bind {
		return none
	}
	return run_compiled_y(cd, ds, cap, args, stack_ok, mut env)
}

// run_compiled_bound runs a compiled def whose parameters need the walker's
// binding (cx-private#1979: a named, rest or defaulted parameter): the
// arguments and labels bound exactly as bind_specs_and_eval binds them
// (build_param_call_env), each parameter's value read back into its slot.
// none — a binding refusal, or the run bailed — leaves the call to the
// walker's path, which binds again and answers as it always did.
fn run_compiled_bound(c &Closure, args []cx.Node, labels []string, mut env MatchEnv) ?cx.Node {
	cd := c.compiled()
	if isnil(cd) || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict && (c.returns_type != '' || cd.typed)) {
		return none
	}
	mut call_env := build_param_call_env(*c, args, labels, mut env) or { return none }
	names := if cd.bnames.len > 0 { cd.bnames } else { c.param_specs.map(it.name) }
	mut vals := []cx.Node{cap: names.len}
	mut ok := names.len == cd.nparam
	if ok {
		for nm in names {
			v := call_env.bind_get(nm) or {
				ok = false
				break
			}
			vals << v
		}
	}
	return_frame(env.frame_pool, call_env.frame)
	if !ok {
		return none
	}
	return run_compiled_y(cd, c.defining_scope, c.captured_ptr(), vals, false, mut env)
}

// crun_args_in writes a run's arguments into its first slots (args.len ==
// cd.nparam <= cd.nslots: run_compiled_y's entry check, call_d_closure's for a
// tail self call). Slots in the run's C frame (nslots <= compiled_stack_slots_max,
// scanned as the stack is) take a plain store: the checked index write was V's
// array_set, a memmove and the write-barrier gates per argument per run
// (cx-core-code#297, box-p's profile of a call loop); heap slots keep it.
@[inline]
fn crun_args_in(mut r CRun, cd &CompiledDef, args []cx.Node) {
	if cd.nslots <= compiled_stack_slots_max && args.len <= r.slots.len {
		unsafe {
			mut sp := &cx.Node(r.slots.data)
			for i, a in args {
				sp[i] = held_read(a)
			}
		}
		return
	}
	for i, a in args {
		r.slots[i] = held_read(a)
	}
}

// cd_tree_refuses holds the refusals a compiled tree makes before its run
// starts: a typed def under --strict, a call of another arity than its
// parameters, and the bail rule (a def whose runs bail too often). run_compiled_y
// exits on it and tco_tree_takes asks it, so a tail call the tree would refuse
// is the walker's loop, not an ordinary call nested one level per iteration
// (https://github.com/cx-home/cx-core-code/issues/426 D2).
@[inline]
fn cd_tree_refuses(cd &CompiledDef, nargs int, env &MatchEnv) bool {
	return (cd.typed && !isnil(env.state) && env.state.strict) || nargs != cd.nparam
		|| (cd.bails > 2 && cd.bails * 16 > cd.runs)
}

fn run_compiled_y(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, stack_ok bool, mut env MatchEnv) ?cx.Node {
	// the hop slot of the caller that started this run (run_compiled_hops),
	// taken first, on every path: the first run entered consumes it, so no
	// run nested below an early exit (run_compiled_impure's native run) sees
	// the caller's slot (EffHop)
	hop0 := C.cx_eff_hop_take()
	if cd_tree_refuses(cd, args.len, &env) || (!isnil(env.eval_budget) && !cd_budget_ok(cd, &env)) {
		return none
	}
	// a compiled body never probes the #319 stack guard per node: a call
	// made inside the guard margin runs on the walker, whose eval_node
	// raises CXER0272 (a compiled call_d recursion would otherwise run the
	// native stack out)
	if !stack_ok && eval_stack_low() {
		return none
	}
	// cx-core-code#176: no effect runs while this run is open — an impure
	// call the walker meets under it refuses before acting and the run bails
	// an effectful body (call_e) runs only for a caller that re-runs a bail
	// with the run's log (eff_allow_take) and with no other run open, so no
	// enclosing run's bail can repeat what this one does
	// a tree_eff impure def under `cx run` (DESIGN-413 step A) runs as an
	// effectful body: only for a caller that re-runs a bail with the log
	if cd.impure && !cd.tree_eff {
		return run_compiled_impure(cd, ds, cap, args, mut env)
	}
	eff := cd.effectful || cd.tree_eff
	// the hop slot taken above, kept only by an effectful run
	hopp := unsafe { if eff { &EffHop(hop0) } else { &EffHop(nil) } }
	// a flat def stays on the compiled tree under `cx run` (cx-private#1836:
	// the native entry costs more than its work); in OUT (native_aot) this
	// entry is a call from outside the native code — a host builtin calling a
	// [?fn] value, as fabric's request calls respond's handler — and the
	// build's own code answers it (cx-private#2048, family J)
	ntry := !eff && !native_is_off() && (!cd.flat || native_aot)
		&& (isnil(env.state) || !env.state.strict) && isnil(env.eval_budget)
	// the compact tier (compiled_kernel.v): a straight-line body's flat
	// operations answer the call when native code answers none; any guard in
	// them answers none before anything is returned, and the tree runs. With
	// the native tier on (https://github.com/cx-home/cx-core-code/issues/342)
	// the native try comes first wherever it is made — a unit answers first,
	// and the try starts the build when the def is hot — and the kernel runs
	// after its none (below); where no try is made (the tier off, a flat def)
	// the kernel runs here, first
	ktry := !cd.ks.no && !eff && (isnil(cap) || cap.len == 0) && isnil(env.eval_budget)
	if ktry && !ntry {
		if kv := run_kernel(cd, ds, args, mut env) {
			if !native_is_off() {
				// the answer's types for the native compiler, as the tree's
				// run notes them (its unit is still learned)
				native_note(cd, kv)
			}
			return kv
		}
	}
	if eff && (!eff_allow_take() || C.cx_crun_guard() != 0 || !isnil(eff_replay_held())) {
		return none
	}
	if eff {
		if cd.tree_eff {
			g_eff_tree_runs++
		}
		if eff_stats_on {
			g_eff_st_runs++
		}
		if eff_bail_at == 0 {
			// CX_EFF_BAIL_AT=0 (a test): the run bails before its first node
			if eff_stats_on {
				g_eff_st_bails++
			}
			return none
		}
	}
	aborts0 := C.cx_crun_aborts()
	g0 := C.cx_crun_guard()
	crun_outer_enter()
	if ntry {
		pg0 := native_g0_enter(g0)
		nv := native_try(cd, ds, cap, args, env.state, &env)
		native_g0_leave(pg0)
		if v := nv {
			acted := C.cx_native_acted()
			C.cx_crun_leave()
			if !native_answer_stands(aborts0, acted) {
				return none
			}
			return v
		}
		// native code answered none: the kernel's turn (above)
		if ktry {
			if kv := run_kernel(cd, ds, args, mut env) {
				C.cx_crun_leave()
				if C.cx_crun_aborts() != aborts0 {
					return none
				}
				native_note(cd, kv)
				return kv
			}
		}
	}
	// CX_NATIVE_STRICT (cx-private#2045): this run is the compiled tree's
	if native_strict_on && !native_off {
		native_fall_cd(cd, if eff {
			'an effectful def ran on the compiled tree'
		} else if cd.flat {
			'a flat def ran on the compiled tree'
		} else {
			'ran on the compiled tree'
		}, &env)
	}
	// a hold the caller asked for reaches the native call above or no one
	// (lever 8b): the compiled tree's own calls never hold
	env.native_hold = false
	mut r := CRun{
		ds:  unsafe { ds }
		cap: if isnil(cap) || cap.len == 0 { unsafe { nil } } else { unsafe { cap } }
		cd:  unsafe { cd }
		eff_ok: eff
		eab0: aborts0
	}
	// an effectful run's call log goes back to the def when the run is over
	// (after a bail's eff_log copy): the next run logs into it (cx-core-code#443)
	defer {
		r.eff_log_give()
	}
	if cd.nslots <= compiled_stack_slots_max {
		// the run's slots live in this C frame (scanned as the stack is):
		// a heap array per call was a third of binary-trees' allocations.
		// Nothing keeps r.slots past the run — a value read from a slot is
		// copied out, a compiled lambda's capture copies its values.
		nb := usize(cd.nslots) * sizeof(cx.Node)
		p := unsafe { C.alloca(if nb == 0 { usize(sizeof(cx.Node)) } else { nb }) }
		unsafe {
			vmemset(p, 0, int(nb))
		}
		r.slots = frame_nodes(p, cd.nslots)
	} else {
		r.slots = []cx.Node{len: cd.nslots}
	}
	crun_args_in(mut r, cd, args)
	if g_bok_probe && !eff && isnil(r.cap) {
		g_bok_runs++
	}
	// cx-private#1923: the builtin call sites a run of this body over this scope
	// found unshadowed (BokMemo) — an effectful body keeps its own per fold
	// (env.lcache below), a lambda's capture is its own
	bmemo_ok := !eff && isnil(r.cap) && !isnil(ds)
	mut bgen := u64(0)
	mut bclen := 0
	if bmemo_ok {
		bgen = ds.gen
		bclen = ds.closures.len
		r.bok = bok_memo_load(cd, ds)
	}
	bok0 := r.bok
	mut lc := unsafe { &YieldLoopCache(nil) }
	if eff {
		ab := unsafe { C.alloca(usize(crun_eff_args_max) * sizeof(cx.Node)) }
		crun_abuf_set(mut r, ab)
		// a fold's step (eval_reduce_directive set env.lcache for this
		// closure): what its previous call found holds for this one
		if !isnil(env.lcache) && env.lcache.cd == voidptr(cd) && env.lcache.cap == voidptr(cap) {
			lc = env.lcache
			r.yc = lc
			if lc.filled {
				r.cache_load(lc)
			}
		}
	}
	C.cx_call_depth_enter()
	if eff {
		// an effectful run is open (Rule G,
		// https://github.com/cx-home/cx-core-code/issues/433)
		C.cx_eff_open_enter()
	}
	// a count-only budget: the root block's steps now, the rest as the run
	// takes its branches; a bail puts the count back (compiled_count.v)
	mut cnt0 := u64(0)
	if !isnil(env.eval_budget) {
		r.cnt = env.eval_budget
		cnt0 = r.cnt.steps
		r.count_add(cd.root.cw)
	}
	mut v, mut ctl := r.exec(cd.root, mut env)
	for ctl == .tail {
		// a tail self call (cx-private#1839): the body again over the new
		// arguments, in this frame — a million hops in constant stack
		if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
			&& timeout_cancel_pending(env))
			|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
			ctl = .bail
			break
		}
		if !isnil(hopp) && r.ne > 0 && !r.tbool {
			// an effectful run's hop after a logged call: the caller makes
			// it as a fresh run (EffHop), this run's log done with
			unsafe {
				mut h := &EffHop(hopp)
				h.args = r.targs.clone()
				h.on = true
			}
			break
		}
		unsafe { vmemset(r.slots.data, 0, r.slots.len * int(sizeof(cx.Node))) }
		r.fmask = 0
		crun_args_in(mut r, cd, r.targs)
		r.count_add(cd.root.cw)
		v, ctl = r.exec(cd.root, mut env)
	}
	C.cx_call_depth_leave()
	if eff {
		C.cx_eff_open_leave()
	}
	C.cx_crun_leave()
	// lever 7: the run's comprehension buffer table back to the thread's stack
	if r.fbufs.cap != 0 {
		// (a run with no comprehension took no table: nothing to give back)
		ftab_give(r.fbufs)
		r.fbufs = crun_no_bufs
	}
	if C.cx_crun_aborts() != aborts0 {
		ctl = .bail
		r.has_rerr = false
	}
	hopped := ctl == .tail && !isnil(hopp) && hopp.on
	if hopped && r.has_rerr {
		unsafe {
			mut h := &EffHop(hopp)
			h.on = false
		}
	}
	if ctl == .val && r.tbool {
		// a tail self call was an [and] / [or]'s last operand: the answer is
		// the final value's EBV as a bool (logic_tail_coerce; an err or a
		// lazy record bails, as the compiled [and] / [or] does)
		if v.is_lazy_record() || (v.is_element() && is_err_value(v)) {
			ctl = .bail
		} else if b := node_ebv(v) {
			v = cx.mk_bool(b)
		} else {
			ctl = .bail
		}
	}
	cd_count(cd, ctl == .val || (hopped && !r.has_rerr))
	if !isnil(r.cnt) && ctl != .val && !r.has_rerr {
		unsafe {
			r.cnt.steps = cnt0
		}
	}
	if hopped && !r.has_rerr {
		// every logged call acted; the caller makes the hop (EffHop)
		return none
	}
	if ctl != .val {
		if native_trace {
			native_tr('cx-native: crun bail ctl ${ctl} nparam ${cd.nparam} aborts ${C.cx_crun_aborts() != aborts0}')
		}
		if r.has_rerr {
			return r.rerr
		}
		if eff {
			if eff_stats_on {
				g_eff_st_bails++
			}
		}
		if eff && r.ne > 0 {
			// the calls this run made acted: the caller's walker re-run
			// answers them from the log (eff_replay_answer)
			eff_replay_arm(r.eff_log())
		}
		return none
	}
	if !isnil(lc) {
		r.cache_store(mut lc)
	}
	if bmemo_ok && r.bok != bok0 {
		bok_memo_store(cd, ds, bgen, bclen, r.bok)
	}
	if !native_is_off() && !eff && isnil(env.eval_budget) {
		// a test's g_native_try_off reads native as off here too, as
		// CX_NATIVE=0 does: native_note records the answer's types for the
		// native compiler and allocates, which an
		// interpreted allocation bound must not count. Nor a count: under an
		// armed budget the tree stands in for the reference evaluator, and
		// the tier neither runs nor learns there (the note walked a counted
		// body's 1,000-item answer: 207,936 bytes against 29,580,
		// https://github.com/cx-home/cx-core-code/issues/442); the def's
		// first run outside the budget takes the note
		native_note(cd, v)
		if native_train {
			native_train_sign(cd, ds, cap, args, env.state, &env)
		}
	}
	return v
}

// run_compiled_impure runs an impure def's call (cx-private#2047, the design
// §1, Q3 (a)): native in OUT (native_aot), its effect calls the walker's own
// at 'eff' host sites; none — the walker's call, as before — under `cx run`,
// in the training run (which signs the def after the walker's call,
// native_train_sign_eff), while a bailed compiled run's log is replayed, and
// when the native run declines before any effect acted. A native run that
// bails after an effect acted answers an err (native_try_x): the def is never
// run again from its start (Q1 (a)).
fn run_compiled_impure(cd &CompiledDef, ds &Scope, cap &map[string]cx.Node, args []cx.Node, mut env MatchEnv) ?cx.Node {
	// the permission invoke_closure_l gives an effectful compiled body is
	// never this run's: the compiled tree does not run an impure def
	if cd.effectful {
		eff_allow_take()
	}
	if !native_aot || native_off || cd.flat || !isnil(eff_replay_held())
		|| (!isnil(env.state) && env.state.strict) {
		return none
	}
	// a command's run is narrowed to (the caller's grant ∩ its declared
	// [effects]) for its native extent, as the walker narrows the body
	// (invoke_closure_l, code.md §12.2.7): every entry that reaches its
	// compiled tree — a host site's compiled_call_closure, a walker-held
	// argument's run — acts under the command's own set, never the caller's
	mut csaved := unsafe { voidptr(nil) }
	if cd.cmd {
		csaved = caps_push_effects_narrowed(cd.ecaps, voidptr(ds))
	}
	defer {
		if cd.cmd {
			caps_restore(csaved)
		}
	}
	aborts0 := C.cx_crun_aborts()
	pg0 := native_g0_enter(C.cx_crun_guard())
	crun_outer_enter()
	v := native_try(cd, ds, cap, args, env.state, &env) or {
		native_g0_leave(pg0)
		C.cx_crun_leave()
		if native_strict_on && isnil(env.native_raise) {
			native_fall_cd(cd, 'an impure def ran on the walker', &env)
		}
		return none
	}
	native_g0_leave(pg0)
	acted := C.cx_native_acted()
	C.cx_crun_leave()
	if !native_answer_stands(aborts0, acted) && !(v.is_element() && is_err_value(v)) {
		return none
	}
	return v
}

// ── family D (cx-private#1934 / cx-private#2046): a program's top-level form ──
// A non-declaration top-level form compiles as its own no-parameter impure body
// (ruling TOP-R1: per form, so $doc, the per-form stack scrub and the gc epoch
// stay as they are), only in a built executable (native_aot), which runs it
// natively (run_compiled_top), and in the training run of `cx build --native`
// (native_train), which signs it after the walker ran it (native_top_park /
// native_top_sign_pending): the image then holds the form's unit.

__global (
	g_top_pend_cd  voidptr
	g_top_pend_ds  voidptr
	g_top_pend_env voidptr
)

// compiled_top_of compiles top-level FORM in defining scope DS; nil for none
fn compiled_top_of(form cx.ProgramNode, ds &Scope) &CompiledDef {
	if compiled_defs_off || native_off || isnil(ds) || !(native_aot || native_train) {
		return unsafe { nil }
	}
	cd := compile_def_x([]string{}, []ParamSpec{}, form, ds, true, true)
	if isnil(cd) {
		return unsafe { nil }
	}
	mut cdm := unsafe { &CompiledDef(cd) }
	cdm.impure = true
	cdm.top = true
	return cd
}

// run_compiled_top runs top-level form CD natively in a built executable, as
// run_compiled_impure runs an impure def: its unit is the one the training run
// signed into the image; none — the walker runs the form (its reason kept for
// CX_NATIVE_STRICT=top, native_top_why)
fn run_compiled_top(cd &CompiledDef, ds &Scope, mut env MatchEnv) ?cx.Node {
	if !native_aot || native_off || !isnil(eff_replay_held()) {
		return none
	}
	aborts0 := C.cx_crun_aborts()
	pg0 := native_g0_enter(C.cx_crun_guard())
	crun_outer_enter()
	v := native_try(cd, ds, unsafe { &map[string]cx.Node(nil) }, []cx.Node{}, env.state,
		&env) or {
		native_g0_leave(pg0)
		C.cx_crun_leave()
		return none
	}
	native_g0_leave(pg0)
	acted := C.cx_native_acted()
	C.cx_crun_leave()
	if !native_answer_stands(aborts0, acted) && !(v.is_element() && is_err_value(v)) {
		return none
	}
	return v
}

// native_top_park keeps top-level form CD as the training run's pending sign
// while the walker runs it (ruling TOP-R2)
fn native_top_park(cd &CompiledDef, ds &Scope, mut env MatchEnv) {
	g_top_pend_ds = voidptr(ds)
	g_top_pend_env = unsafe { voidptr(&env) }
	g_top_pend_cd = voidptr(cd)
}

fn native_top_unpark() {
	g_top_pend_cd = unsafe { nil }
}

// native_top_sign_pending signs the pending top-level form (native_train_sign_eff,
// no arguments) once the walker has run it: at the form's end, or from env_exit
// before the process exits — every benchmark run.cx ends in [$env:exit 0], so a
// sign after the walk would never happen there. Signing generates and emits the
// unit; it never runs the form again.
fn native_top_sign_pending() {
	if isnil(g_top_pend_cd) {
		return
	}
	cd := unsafe { &CompiledDef(g_top_pend_cd) }
	ds := unsafe { &Scope(g_top_pend_ds) }
	mut env := unsafe { &MatchEnv(g_top_pend_env) }
	g_top_pend_cd = unsafe { nil }
	native_train_sign_eff(cd, ds, unsafe { &map[string]cx.Node(nil) }, []cx.Node{}, mut env)
}

// NRaise holds the error an impure def's native run met at an effect call
// (MatchEnv.native_raise, cx-private#2047)
@[heap]
struct NRaise {
	err IError
}

fn native_raise_set(mut env MatchEnv, e IError) {
	env.native_raise = voidptr(&NRaise{
		err: e
	})
}

// native_raise_take answers and clears the error an impure def's native run met
// (the design §1 errors case (iii)): the call that ran it raises it unchanged
fn native_raise_take(mut env MatchEnv) ! {
	if isnil(env.native_raise) {
		return
	}
	r := unsafe { &NRaise(env.native_raise) }
	env.native_raise = unsafe { nil }
	return r.err
}

// crun_carrier_is_array: a [break] / [continue] value that is an array
// rides as the one value it is (code.md §8.15: every expression carries
// exactly one value) — the walker's carrier adopts an element item
// unchanged (classify_body_value), so the compiled run carries it too
// instead of bailing the whole run to the walker (cx-private#1934: n-body's
// main carries the bodies array round its loop).
fn crun_carrier_is_array(v cx.Node) bool {
	if _ := arr_pvec_of(v) {
		return true
	}
	return is_arr_value(v)
}

// free_read reads a free name: a hosted run's evaluating frame, then the
// lambda's capture, then the defining scope; none of them = bail.
fn (mut r CRun) free_read(name string, mut env MatchEnv) (cx.Node, CCtl) {
	if r.hosted {
		if v := env.bind_get(name) {
			return v, CCtl.val
		}
	}
	if !isnil(r.cap) {
		pv := unsafe { r.cap.value_ptr(name) }
		if !isnil(pv) {
			return unsafe { *pv }, CCtl.val
		}
	}
	if !isnil(r.ds) {
		// read in place, as r.cap above (cx-core-code#225)
		dv := unsafe { &cx.Node(r.ds.bindings.value_ptr(name)) }
		if !isnil(dv) {
			return *dv, CCtl.val
		}
	}
	return cx.Node{}, CCtl.bail
}

// exec answers one compiled node. The leaves — a literal, a local slot — are
// answered here; every other kind goes to exec_node, whose frame (the locals
// of all its arms, some 2.6 KB) a leaf never pays for (cx-private#1836: the
// prologue and the stack it touches were a fifth of binary-trees' compiled
// time, most evaluations being leaves).
@[inline]
fn (mut r CRun) exec(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.k == .lit {
		return n.v, CCtl.val
	}
	if n.k == .local {
		return held_read(r.slots[n.slot]), CCtl.val
	}
	return r.exec_node(n, mut env)
}

@[noinline]
fn (mut r CRun) exec_node(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	// exec_node is a frame of every level of a compiled run's recursion, and
	// the wasm build compiles the evaluator at -O0 (every local of every arm
	// takes stack) against a fixed linear-stack budget (cx_stack_guard.c;
	// code.md §7.7): the arms with locals of their own run in frames of their
	// own, reached by a bare return, so a level costs this frame plus the one
	// arm it takes (cx-private#1934; scripts/wasm/check_diagram_depth.mjs)
	match n.k {
		.lit {
			return n.v, CCtl.val
		}
		.local {
			return held_read(r.slots[n.slot]), CCtl.val
		}
		.free {
			if n.slot < 64 && n.slot < r.slots.len {
				// a free name read once per run (cx-private#1836): what it
				// names cannot change under a run — a callee's frame is its
				// own, a capture and the defining scope hold still — so a
				// constant read per draw in fasta's step is one map lookup
				// per run, not per item
				bit := u64(1) << u64(n.slot)
				if r.fmask & bit != 0 {
					return r.slots[n.slot], CCtl.val
				}
				v, c := r.free_read(n.name, mut env)
				if c == .val {
					r.slots[n.slot] = v
					r.fmask |= bit
					if !isnil(r.yc) && r.nf < r.fs.len && (r.yc.lambda || (!isnil(env.frame)
						&& voidptr(env.frame.parent) == r.yc.outer
						&& isnil(env.frame.local_ptr(n.name)))) {
						// a fold step's capture or scope, or not a walk item's
						// own binding (the walk's frames or the scope): the
						// same for every call the cache serves
						r.fs[r.nf] = n.slot
						r.fv[r.nf] = v
						r.nf++
					} else if !isnil(r.yc) && r.yc.islot == 0 && voidptr(r.cd) == r.yc.rec_cd
						&& !isnil(env.frame) && voidptr(env.frame.parent) == r.yc.outer
						&& !env.frame.has_map() && env.frame.n > 0
						&& slot_name_eq(env.frame.k[0], n.name) {
						// the item itself: a steady walk puts the next one in
						// this slot (for_items_steady)
						r.yc.islot = n.slot + 1
					}
				}
				return v, c
			}
			if r.hosted {
				if r.fset.len > n.slot && r.fset[n.slot] {
					return r.slots[n.slot], CCtl.val
				}
				v, c := r.free_read(n.name, mut env)
				if c == .val && r.fset.len > n.slot {
					r.slots[n.slot] = v
					r.fset[n.slot] = true
				}
				return v, c
			}
			return r.free_read(n.name, mut env)
		}
		.path {
			return r.exec_path(n, mut env)
		}
		.for_ {
			return r.exec_for(n.fr, mut env)
		}
		.seq {
			return r.exec_seq(n, mut env)
		}
		.arr {
			return r.exec_arr(n, mut env)
		}
		.logic {
			return r.exec_logic(n, mut env)
		}
		.cast {
			v, cv := r.exec(n.kids[0], mut env)
			if cv != .val {
				return v, cv
			}
			res := cast_value(v, n.v)
			if res.is_element() && is_err_value(res) {
				return cx.Node{}, CCtl.bail
			}
			return res, CCtl.val
		}
		.reduce {
			return r.exec_reduce(n, mut env)
		}
		.scan_seq {
			return r.exec_scan_seq(n, mut env)
		}
		.to_seq {
			return r.exec_to_seq(n, mut env)
		}
		.else_ {
			v, cv := r.exec(n.kids[0], mut env)
			if cv != .val {
				return v, if cv == .tail { CCtl.bail } else { cv }
			}
			if v.is_element() && is_err_value(v) {
				return cx.Node{}, CCtl.bail
			}
			if is_empty_absence(v) {
				return r.exec(n.kids[1], mut env)
			}
			return v, CCtl.val
		}
		.wlit {
			return r.exec_wlit(n, mut env)
		}
		.region {
			return r.exec_region(n, mut env)
		}
		.elem_ {
			return r.exec_elem(n, mut env)
		}
		.fcomp {
			return r.exec_fcomp(n, mut env)
		}
		.str_ {
			return r.exec_str(n, mut env)
		}
		.iter_ {
			if n.name == 'map_par' || n.name == 'map_lazy' {
				return r.exec_map_par(n, mut env)
			}
			if n.name == 'async' {
				return r.exec_async(n, mut env)
			}
			if n.name == 'await' {
				return r.exec(n.kids[0], mut env)
			}
			if n.name == 'fn_val' {
				return r.exec_fn_val(n, mut env)
			}
			if n.name == 'call_l' {
				return r.exec_call_l(n, mut env)
			}
			return r.exec_iter(n, mut env)
		}
		.map_ {
			return r.exec_map_lit(n, mut env)
		}
		.op {
			if n.fx != 2 {
				// cx-examples#249: an operation over float literals, slots and
				// one-name fields of slots (n-body's step, `[- $a.vx [* [* $dx
				// $b.mass] $mag]]`) read inline (CRun.fexpr); any operand it
				// does not answer — another shape at a field site, a missing
				// field, a value that is not a float — takes the path below
				// over the same pure operands (prof-049)
				if n.fx == 0 {
					unsafe {
						mut m := &CN(n)
						m.fx = if cn_fx_ok(n) { u8(1) } else { u8(2) }
					}
				}
				if n.fx == 1 {
					f, st := r.fexpr(n)
					if st == FxSt.ok {
						return cx.mk_float(f), CCtl.val
					}
					if st == FxSt.decline {
						unsafe {
							mut m := &CN(n)
							m.fx = 2
						}
					}
				}
			}
			if (n.op == .add || n.op == .sub) && cn_has_product(n) {
				// a product written as an operand: fused (fused_arith.v); an
				// operand of another kind (a bigint, a decimal, a string)
				// declines to the paths below, which answer it as before
				fv, fc, took := r.exec_nary_fused(n, mut env)
				if took {
					return fv, fc
				}
			}
			if n.kids.len > 2 {
				return r.exec_nary(n, mut env)
			}
			a, ca := r.exec(n.kids[0], mut env)
			if ca != .val {
				return a, ca
			}
			b, cb := r.exec(n.kids[1], mut env)
			if cb != .val {
				return b, cb
			}
			if !a.is_scalar_node() || !b.is_scalar_node() {
				return compiled_operator(n.name, [a, b])
			}
			if a.skind == .int_type && b.skind == .int_type {
				// two ints: int_pair_fast_op's answers, read straight off the
				// payloads (cx-private#1836: a ScalarNode built per operand was
				// an eighth of fasta's draws); an overflow bails to the walker
				// (cx-examples#23: the payload itself — skind int_type rides u.i,
				// scalar_type_payload_kind — not int_value()'s checked call; the
				// union's fields are cx's own, so the i64 at its offset 0 is read)
				x := unsafe { *(&i64(voidptr(&a.u))) }
				y := unsafe { *(&i64(voidptr(&b.u))) }
				match n.op {
					.add {
						v := checked_add_i64(x, y) or { return cx.Node{}, CCtl.bail }
						return int_scalar_node(v), CCtl.val
					}
					.sub {
						v := checked_sub_i64(x, y) or { return cx.Node{}, CCtl.bail }
						return int_scalar_node(v), CCtl.val
					}
					.mul {
						v := checked_mul_i64(x, y) or { return cx.Node{}, CCtl.bail }
						return int_scalar_node(v), CCtl.val
					}
					.lt { return cx.mk_bool(x < y), CCtl.val }
					.eq { return cx.mk_bool(x == y), CCtl.val }
					.ne { return cx.mk_bool(x != y), CCtl.val }
					.gt { return cx.mk_bool(x > y), CCtl.val }
					.le { return cx.mk_bool(x <= y), CCtl.val }
					.ge { return cx.mk_bool(x >= y), CCtl.val }
					else {}
				}
			}
			if a.skind == .float_type && b.skind == .float_type {
				// two floats: float_pair_fast_op's answers, inline, each read
				// off its payload (crun_float_payload)
				x := crun_float_payload(a)
				y := crun_float_payload(b)
				match n.op {
					.add { return cx.mk_float(x + y), CCtl.val }
					.sub { return cx.mk_float(x - y), CCtl.val }
					.mul { return cx.mk_float(x * y), CCtl.val }
					.div {
						if y != 0 {
							return cx.mk_float(x / y), CCtl.val
						}
					}
					.lt { return cx.mk_bool(x < y), CCtl.val }
					.eq { return cx.mk_bool(x == y), CCtl.val }
					.ne { return cx.mk_bool(x != y), CCtl.val }
					.gt { return cx.mk_bool(x > y), CCtl.val }
					.le { return cx.mk_bool(x <= y), CCtl.val }
					.ge { return cx.mk_bool(x >= y), CCtl.val }
					else {}
				}
			}
			if (n.op == .eq || n.op == .ne) && a.skind == b.skind
				&& (a.skind == .string_type || a.skind == .atom_type)
				&& (a.flags | b.flags) & crun_str_held_flags == 0 {
				// two strings, or two atoms: scalar_nodes_equal's string arm,
				// read off the two payloads (https://github.com/cx-home/cx-core-code/issues/449:
				// exec_op_rest -> nodes_equal copied both operands into a
				// ScalarValue and tried the float-bits, exact-number, duration
				// and time arms first — 579 instructions a test, none of which
				// a string_type or atom_type pair can take). Two kinds the same,
				// so the atom rule (an atom never equals a string) is not in
				// play; a payload held as anything but its text (the flags)
				// goes on to exec_op_rest.
				eq := crun_str_payload(a) == crun_str_payload(b)
				return cx.mk_bool(if n.op == .eq { eq } else { !eq }), CCtl.val
			}
			return r.exec_op_rest(n, a, b)
		}
		.if_ {
			c, cc := r.exec(n.kids[0], mut env)
			if cc != .val {
				return c, cc
			}
			// a bool scalar carries its payload in u.b (scalar_type_payload_kind)
			if c.nkind != .scalar_node || c.skind != cx.ScalarType.bool_type {
				return cx.Node{}, CCtl.bail
			}
			if unsafe { *(&bool(voidptr(&c.u))) } {
				r.count_add(n.kids[1].cw)
				return r.exec(n.kids[1], mut env)
			}
			r.count_add(n.kids[2].cw)
			return r.exec(n.kids[2], mut env)
		}
		.let_ {
			if n.own {
				return r.exec_let_own(n, mut env)
			}
			// the bindings, then the body (the last kid): the arenas of the held
			// answers among the bindings (lever 8b of cx-private#1934) go back at
			// the exit on every path — a memo a general reader forced outlives the
			// release (cxdm.md §2.10). One answer pair for the bindings and the
			// body, and the release by scalars only: exec_node is a frame of every
			// level of a compiled run's recursion, and the wasm build compiles the
			// evaluator at -O0 (every local of every arm takes stack) against a
			// fixed linear-stack budget (cx_stack_guard.c; code.md §7.7) — a second
			// answer pair and the release's by-value arguments here cost the
			// playground's diagram emitter one level of nested [?let]
			// (scripts/wasm/check_diagram_depth.mjs)
			for i, k in n.kids {
				// a binding that may call a def: the dead stack under this frame is
				// zeroed once it has its value, when it allocated a megabyte
				// (let_scrub, cx-examples#249)
				if k.lheavy {
					let_base_push()
				}
				v, cv := r.exec(k, mut env)
				if k.lheavy {
					let_scrub(v.nkind == .scalar_node)
				}
				if cv != .val || i == n.slots.len {
					r.held_release(n, i)
					return v, cv
				}
				if is_err_value(v) {
					r.held_release(n, i)
					return cx.Node{}, CCtl.bail
				}
				r.slot_set(n.slots[i], v)
			}
			return cx.Node{}, CCtl.bail
		}
		.loop_ {
			return r.exec_loop(n, mut env)
		}
		.brk {
			if n.kids.len == 0 {
				return cx.mk_null(), CCtl.brk
			}
			if n.kids.len != 1 {
				return cx.Node{}, CCtl.bail
			}
			v, cv := r.exec(n.kids[0], mut env)
			if cv != .val {
				return v, cv
			}
			if v.is_element() && !crun_carrier_is_array(v) {
				// a sequence or an element as the loop's answer: the walker's
				// construction rules decide its shape
				return cx.Node{}, CCtl.bail
			}
			return v, CCtl.brk
		}
		.cont {
			return r.exec_cont(n, mut env)
		}
		.call_b {
			return r.exec_call_b(n, mut env)
		}
		.call_e {
			return r.exec_call_e(n, mut env)
		}
		.call_d {
			if n.jfat {
				return r.exec_call_d_jfat(n, mut env)
			}
			if n.jsl {
				return r.exec_call_d_jsl(n, mut env)
			}
			if n.jsg {
				return r.exec_call_d_jsg(n, mut env)
			}
			if n.fstr != 0 {
				return r.exec_call_d_fstr(n, mut env)
			}
			if !isnil(n.c.nest_cd) && native_nest_live(n.c.nest_cd) && !r.hosted && !r.eff_ok
				&& (isnil(env.state) || !env.state.strict) && isnil(env.eval_budget) {
				return r.exec_call_d_nested(n, mut env)
			}
			return r.exec_call_d_any(n, mut env)
		}
		.match_ {
			return r.exec_match(n, mut env)
		}
	}
}

// exec_group_column answers a `$group/NAME` read (CN.kinds 'gcol'): NAME's
// value in each of the group's [item …] members, in frame order — the value
// itself when the binder held one, a sequence of its items otherwise, an
// absent binder (no child) contributing none — as a sequence, as the walker's
// group_column_read answers it (cx-private#1934, census item C)
@[noinline]
fn (mut r CRun) exec_group_column(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	b, cb := r.exec(n.kids[0], mut env)
	if cb != .val {
		return b, cb
	}
	gu := meta_unwrap(b)
	want := n.steps[0].name
	if gu.is_element() && gu.element_head().name == cbar_gcols_name {
		// a group bound as its columns (CBar.columnar, cx-core-code#313)
		for ch in gu.element().items {
			if ch.is_element() && ch.element_head().name == want {
				return fp_mk_seq(ch.element().items), CCtl.val
			}
		}
		return cx.Node{}, CCtl.bail
	}
	if !gu.is_element() || gu.element_head().name != seq_marker_name {
		return cx.Node{}, CCtl.bail
	}
	mut col := []cx.Node{}
	for member in gu.element().items {
		if !member.is_element() || member.element_head().name != 'item' {
			return cx.Node{}, CCtl.bail
		}
		for ch in member.element().items {
			if ch.is_element() && ch.element_head().name == want {
				its := ch.element().items
				col << if its.len == 1 { its[0] } else { fp_mk_seq(its) }
				break
			}
		}
	}
	return fp_mk_seq(col), CCtl.val
}

// the arms of exec_node with locals of their own, each in its own frame (above)
@[noinline]
fn (mut r CRun) exec_path(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.attr_ask {
		return r.exec_path_attr(n, mut env)
	}
	if n.c.kinds.len == 1 && n.c.kinds[0] == 'gcol' {
		return r.exec_group_column(n, mut env)
	}
	if n.kids[0].k == .free && window_binds_seen && window_has(env, window_binders_prefix + n.name) {
		return cx.Node{}, CCtl.bail
	}
	b, cb := r.exec(n.kids[0], mut env)
	if cb != .val {
		return b, cb
	}
	if b.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	if n.steps.len == 1 && b.is_map_node() && n.steps[0].name_kind == '' && b.map_is_shaped() {
		// cx-examples#249: a shaped map (cx-private#1925) read through its
		// shape — map_node() would build its whole entry view per read. The
		// same rule as the scan below over the shape's keys (plain keys: no
		// declaration, no compound key), then the value at that position;
		// the position is kept on the site (CN.phit) for the next read of a
		// map of the same shape
		mp_shape := b.map_shape_or_nil()
		// cx-core-code#341: the values by pointer (block_vals), not through
		// map_shaped_vals' array view — the view's 32-byte header came back
		// through the stack on every read and was reloaded for the bounds
		// check and the index (on Linux arm64 that reload stalled in some
		// builds: prof-049's float step 2x). The position is the shape's
		// own (a hit is that shape; the scan below runs over its keys).
		mp_vals := b.shaped_map().block_vals()
		h := unsafe { &CPathHit(C.atomic_load_ptr(voidptr(&n.phit))) }
		if !isnil(h) && voidptr(h.shape) == voidptr(mp_shape) {
			return unsafe { mp_vals[h.idx] }, CCtl.val
		}
		want := n.steps[0].name
		for i in 0 .. mp_shape.keys.len {
			e := unsafe { &mp_shape.keys[i] }
			hit := if e.key_value.vkind == .string_kind {
				e.key_type != .invalid_type && e.key_value.string_value() == want
			} else {
				e.key_image_is(want)
			}
			if hit {
				if n.pmiss < crun_phit_cap {
					rec := &CPathHit{
						shape: mp_shape
						idx:   i
					}
					unsafe {
						mut m := &CN(n)
						m.pmiss++
						$if vgc_concurrent ? {
							vgc_wb_store(voidptr(&m.phit))
						}
						C.atomic_store_ptr(voidptr(&m.phit), voidptr(rec))
						$if vgc_concurrent ? {
							vgc_wb_store(voidptr(&m.phit))
						}
					}
				}
				return unsafe { mp_vals[i] }, CCtl.val
			}
		}
		return cx.Node{}, CCtl.bail
	}
	if n.steps.len == 1 && b.is_map_node() && n.steps[0].name_kind == '' {
		// map_member_step's literal `.name` read, by reference: the
		// first entry whose image is the name; a compound key never
		// matches; a declaration-only or missing member bails (the
		// walker words the refusal)
		m := b.map_node()
		want := n.steps[0].name
		for i in 0 .. m.len() {
			e := unsafe { &m.entries()[i] }
			hit := if e.key_value.vkind == .string_kind {
				e.key_type != .invalid_type && e.key_value.string_value() == want
			} else {
				e.key_image_is(want)
			}
			if hit {
				if e.decl_kind() != '' {
					return cx.Node{}, CCtl.bail
				}
				return e.value, CCtl.val
			}
		}
		return cx.Node{}, CCtl.bail
	}
	v := apply_value_path(b, n.steps, mut env, true) or { return cx.Node{}, CCtl.bail }
	if v.is_element() && is_err_value(v) {
		return cx.Node{}, CCtl.bail
	}
	return v, CCtl.val
}

// exec_path_attr is exec_path for `[$verb ARGS]@name` over an impure native's
// call (CN.attr_ask): the call is made asking its native for the attribute
// alone, as the walker's eval_call_attr_answer asks — the CSV -> sqlite load's
// per-row [$sql-exec …]@changes, whose fold runs compiled over each batch
// array, built the [result] element only to read one attribute of it
// (https://github.com/cx-home/cx-platform-reference/issues/15). An attribute
// answered is the step's answer; any other answer the path reads as always.
@[noinline]
fn (mut r CRun) exec_path_attr(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	b, cb := r.exec_call_e_a(n.kids[0], n.steps[0].name, mut env)
	if cb != .val {
		return b, cb
	}
	if env.attr_answered {
		env.attr_answered = false
		return b, CCtl.val
	}
	if b.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	v := apply_value_path(b, n.steps, mut env, true) or { return cx.Node{}, CCtl.bail }
	if v.is_element() && is_err_value(v) {
		return cx.Node{}, CCtl.bail
	}
	return v, CCtl.val
}

@[noinline]
fn (mut r CRun) exec_seq(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut items := []cx.Node{cap: n.kids.len}
	mut grows := false
	mut kb := scrub_alloc_now()
	for i, k in n.kids {
		if i > 0 {
			// the elements before are answers held here (cx-private#2017)
			kb = kid_scrub_after(kb)
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if n.c.kinds.len > 0 && n.c.kinds[i] == 'splice' {
			if i == 0 && seq_grow_base(v) {
				// cx-private#2167: grow the spliced sequence's buffer when it
				// can, as eval_sequence does (seq_grow.v). The base waits in
				// items' slot 0 (read back at the growth, dropped from its
				// members) while the later members run, where every answer
				// before them waits (the scrub above): a base kept in a local
				// of its own came back as another sequence on a -prod cx once a
				// later member ran native code (the p470 red: $chunks'
				// ([?splice A], [?splice B], [?splice C]) answered B and C
				// alone, or another sequence's members for A's)
				grows = true
				items << v
				continue
			}
			splice_value_into(v, mut items)
			continue
		}
		ast := n.c.asts[i]
		if is_absence_node(v) && !(ast is cx.ProgramLiteral && ast.kind == .sequence_lit) {
			continue
		}
		items << bare_collection_item_string(ast, v)
	}
	if grows {
		return seq_grow_splice(items[0], items[1..]), CCtl.val
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		attrs: unsafe { crun_no_attrs }
		items: items
	}), CCtl.val
}

@[noinline]
fn (mut r CRun) exec_arr(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.kids.len == 0 {
		// `[]`: the shared empty buffer (an empty array literal
		// allocates a block under vgc; binary-trees' leaves are
		// half its nodes) — a push onto it grows a fresh one
		return empty_arr_value, CCtl.val
	}
	if n.c.kinds.len > 0 {
		mut sitems := []cx.Node{cap: n.kids.len}
		mut kb := scrub_alloc_now()
		for i, k in n.kids {
			if i > 0 {
				// the elements before are answers held here; every frame
				// below is dead (cx-private#2017)
				kb = kid_scrub_after(kb)
			}
			v, cv := r.exec(k, mut env)
			if cv != .val {
				return v, cv
			}
			if n.c.kinds[i] == 'splice' {
				splice_value_into(v, mut sitems)
			} else {
				sitems << v
			}
		}
		return mk_arr_value(sitems), CCtl.val
	}
	if n.kids.len <= cx.array_inline_max {
		// a small literal: its items gathered in this frame, then ONE block of
		// the items alone (cx.mk_array_inline) — a pair is 48 B and nothing
		// else is allocated for it, where the items buffer and the ArrayNode
		// were two blocks (https://github.com/cx-home/cx-core-data/issues/99;
		// binary-trees' peak row of https://github.com/cx-home/cx-examples/issues/249)
		mut buf := [cx.array_inline_max]cx.Node{}
		mut kb := scrub_alloc_now()
		for i, k in n.kids {
			if i > 0 {
				kb = kid_scrub_after(kb)
			}
			v, cv := r.exec(k, mut env)
			if cv != .val {
				return v, cv
			}
			buf[i] = v
		}
		return cx.mk_array_inline(frame_nodes(unsafe { &buf[0] }, n.kids.len)), CCtl.val
	}
	mut items := []cx.Node{len: n.kids.len}
	mut kb := scrub_alloc_now()
	for i, k in n.kids {
		if i > 0 {
			kb = kid_scrub_after(kb)
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		items[i] = v
	}
	return mk_arr_value(items), CCtl.val
}

@[noinline]
fn (mut r CRun) exec_logic(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.name == 'not' {
		v, cv := r.exec(n.kids[0], mut env)
		if cv != .val {
			return v, cv
		}
		if v.is_lazy_record() || (v.is_element() && is_err_value(v)) {
			return cx.Node{}, CCtl.bail
		}
		ebv := node_ebv(v) or { return cx.Node{}, CCtl.bail }
		return cx.mk_bool(!ebv), CCtl.val
	}
	decide := n.name == 'or'
	for ki, k in n.kids {
		if ki > 0 {
			r.count_add(k.cw)
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if v.is_lazy_record() || (v.is_element() && is_err_value(v)) {
			return cx.Node{}, CCtl.bail
		}
		ebv := node_ebv(v) or { return cx.Node{}, CCtl.bail }
		if ebv == decide {
			return cx.mk_bool(decide), CCtl.val
		}
	}
	return cx.mk_bool(!decide), CCtl.val
}

@[noinline]
fn (mut r CRun) exec_reduce(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	v, c, _ := r.exec_reduce_own(n, mut env)
	return v, c
}

// exec_reduce_own is exec_reduce; it also answers what the fold's kernel steps
// left it owning (KOwn: the answer's array and its positions holding a record
// a step built, held by nothing else) — empty unless the last step ran its
// kernel over the fold's own array
@[noinline]
fn (mut r CRun) exec_reduce_own(n &CN, mut env MatchEnv) (cx.Node, CCtl, KOwn) {
	// kids: source, init, step body; slots: the step's two parameters.
	// The transient fold (cx-core-data#44 slice 3) is the walker's:
	// a step that hands its accumulator, once, to array:put / append
	// writes that payload in place — set for this fold's run, the
	// enclosing one restored after (a nested fold sets its own).
	saved_fold := env.pvec_fold
	mut fold := reduce_fold_of(n, env)
	env.pvec_fold = fold
	defer {
		env.pvec_fold = saved_fold
	}
	sk := n.kids[0]
	if sk.k == .call_b && sk.name == 'range' && sk.kids.len in [2, 3] {
		// an int [$range lo hi step?] is walked in place, never built
		// (the walker's streaming range fold: a hosted fold over
		// 10,000,000 keeps O(1) live, as the walker's does)
		if lo, hi, step := r.int_range_args(sk, mut env) {
			rv, rc := r.exec_reduce_range(n, lo, hi, step, mut fold, mut env)
			return rv, rc, KOwn{}
		}
	}
	if sk.k == .to_seq && sk.name != 'array' && sk.kids.len == 1 && sk.kids[0].k == .call_b
		&& sk.kids[0].name == 'range' && sk.kids[0].kids.len in [2, 3] {
		// https://github.com/cx-home/cx-core-code/issues/461: a
		// [?to-sequence [$range lo hi step?]] holds the same ints in the same
		// order, so it is walked in place as the bare range is — the issue's
		// fold of 12,000 built and dropped a 12,000-item sequence (48 B a step)
		if lo, hi, step := r.int_range_args(sk.kids[0], mut env) {
			rv, rc := r.exec_reduce_range(n, lo, hi, step, mut fold, mut env)
			return rv, rc, KOwn{}
		}
	}
	if sk.k == .call_d && sk.kids.len <= 4 {
		// a call of a def that answers an int range (fasta's
		// [$line-starts $n]) is walked in place too
		if lo, hi, step := r.call_range_bounds(sk, mut env) {
			rv, rc := r.exec_reduce_range(n, lo, hi, step, mut fold, mut env)
			return rv, rc, KOwn{}
		}
	}
	src, cs := r.exec(n.kids[0], mut env)
	if cs != .val {
		return src, cs, KOwn{}
	}
	items := for_plain_items(src) or { return cx.Node{}, CCtl.bail, KOwn{} }
	mut acc, ci := r.exec(n.kids[1], mut env)
	if ci != .val {
		return acc, ci, KOwn{}
	}
	if acc.is_element() && is_err_value(acc) {
		return cx.Node{}, CCtl.bail, KOwn{}
	}
	// the compact tier (compiled_kernel.v): the step's flat operations over the
	// run's slots, a put chain over the accumulator written in place once the
	// fold owns its array (KOwn); a guard in them runs that step on the tree
	mut stk := unsafe { &CKernel(nil) }
	mut own := KOwn{}
	mut kfr := unsafe { &f64(nil) }
	mut kir := unsafe { &i64(nil) }
	mut knr := unsafe { &cx.Node(nil) }
	mut ktry := !cn_ks_no(n.kids[2]) && items.len > 0 && kernel_env_ok(env)
	if ktry {
		stk = r.site_kernel(n.kids[2], mut env)
	}
	for item in items {
		if g_signal_pending != 0 || (item.is_element() && is_err_value(item)) {
			return cx.Node{}, CCtl.bail, KOwn{}
		}
		r.slot_set(n.slots[0], acc)
		r.slot_set(n.slots[1], item)
		if !isnil(fold) {
			fold_step_enter(mut fold, acc)
		}
		if !isnil(stk) {
			if isnil(kfr) {
				// the step kernel's registers, once for the fold
				kfr = unsafe { &f64(C.alloca(usize(kernel_max_f + 1) * sizeof(f64))) }
				kir = unsafe { &i64(C.alloca(usize(kernel_max_i + 1) * sizeof(i64))) }
				knr = unsafe { &cx.Node(C.alloca(usize(kernel_max_n + 1) * sizeof(cx.Node))) }
			}
			kv, kok := kernel_run(stk, unsafe { &cx.Node(r.slots.data) }, if stk.ip_arg == n.slots[0] {
				unsafe { &own }
			} else {
				unsafe { &KOwn(nil) }
			}, kfr, kir, knr)
			kernel_done(stk, kok)
			if kok {
				acc = kv
				continue
			}
			own = KOwn{}
			if kernel_tired(stk) {
				stk = unsafe { nil }
			}
		} else if ktry {
			// the step's first evaluations run on the tree (they fill the
			// field sites the kernel reads); then its kernel is built
			stk = r.site_kernel(n.kids[2], mut env)
			if isnil(stk) && (cn_ks_no(n.kids[2]) || n.kids[2].c.ks.seen >= u8(kernel_min_runs)) {
				ktry = false
			}
		}
		nv, cn := r.exec(n.kids[2], mut env)
		if cn != .val {
			return nv, cn, KOwn{}
		}
		if nv.is_element() && is_err_value(nv) {
			return cx.Node{}, CCtl.bail, KOwn{}
		}
		acc = nv
	}
	if !isnil(own.k) && acc.is_array_node() && acc.array_id() == own.arr {
		return acc, CCtl.val, own
	}
	return acc, CCtl.val, KOwn{}
}

@[noinline]
fn (mut r CRun) exec_scan_seq(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	// the lazy [?scan]'s items, forced: the seed, then one step per
	// source item (iter_pull's .iter_scan); an err or empty step bails
	src, cs := r.exec(n.kids[0], mut env)
	if cs != .val {
		return src, cs
	}
	items := for_plain_items(src) or { return cx.Node{}, CCtl.bail }
	mut acc, ci := r.exec(n.kids[1], mut env)
	if ci != .val {
		return acc, ci
	}
	if is_absence_node(acc) || (acc.is_element() && is_err_value(acc)) {
		return cx.Node{}, CCtl.bail
	}
	mut out := []cx.Node{cap: items.len + 1}
	out << acc
	for item in items {
		if g_signal_pending != 0 || (item.is_element() && is_err_value(item)) {
			return cx.Node{}, CCtl.bail
		}
		r.slots[n.slots[0]] = acc
		r.slots[n.slots[1]] = item
		nv, cn := r.exec(n.kids[2], mut env)
		if cn != .val {
			return nv, cn
		}
		if is_absence_node(nv) || (nv.is_element() && is_err_value(nv)) {
			return cx.Node{}, CCtl.bail
		}
		acc = nv
		out << nv
	}
	if n.name == 'array' {
		return mk_arr_value(out), CCtl.val
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		attrs: unsafe { crun_no_attrs }
		items: out
	}), CCtl.val
}

@[noinline]
fn (mut r CRun) exec_to_seq(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	v, cv := r.exec(n.kids[0], mut env)
	if cv != .val {
		return v, cv
	}
	arr := n.name == 'array'
	if v.is_iterator_node() {
		// an eager iterator ([?map … [par]]'s, exec_map_par: its items
		// computed, its memo whole) is read as the walker's
		// to-sequence reads it; any other stays the walker's, whose
		// forcing may run a transform (cx-private#2007: spectral-norm's
		// times bailed here after its [par] map ran, and re-ran it)
		it0 := v.iterator_node()
		if !it0.exhausted || it0.single_use || it0.err_terminal {
			return cx.Node{}, CCtl.bail
		}
		if arr {
			return mk_arr_value(it0.memo.clone()), CCtl.val
		}
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			attrs: unsafe { crun_no_attrs }
			items: it0.memo.clone()
		}), CCtl.val
	}
	if v.is_array_node() {
		// cx-examples#249: the compact array value — [?to-array] answers it as it is,
		// [?to-sequence] its items
		if arr {
			return v, CCtl.val
		}
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			attrs: unsafe { crun_no_attrs }
			items: v.array_items().clone()
		}), CCtl.val
	}
	if !v.is_element() || is_err_value(v) {
		return cx.Node{}, CCtl.bail
	}
	el := v.element()
	if el.name != seq_marker_name && el.name != '' && el.name != arr_marker_name && isnil(el.table)
		&& v.shaped_record_list() == none {
		// one element that is no sequence, array or table (`[?to-sequence
		// $conn/bindings/fabric]` over one binding): the walker's one-item
		// answer (materialize_to_items); the tree bailed on it every call
		// (https://github.com/cx-home/cx-core-code/issues/413 P3)
		if arr {
			return mk_arr_value([v]), CCtl.val
		}
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			attrs: unsafe { crun_no_attrs }
			items: [v]
		}), CCtl.val
	}
	if (el.name != seq_marker_name && el.name != '' && !(arr && el.name == arr_marker_name))
		|| el.attrs.len > 0 {
		return cx.Node{}, CCtl.bail
	}
	items := for_plain_items(v) or { return cx.Node{}, CCtl.bail }
	if arr {
		return mk_arr_value(items.clone()), CCtl.val
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		attrs: unsafe { crun_no_attrs }
		items: items.clone()
	}), CCtl.val
}

@[noinline]
// elem_item_kind: how the tree's constructor arm (elem_arm) takes item IT of
// a [?element] body — 'attr', 'splice', 'text' (a bare text run), 'val' (a
// child's value), or '' for an item it leaves to the walker hole: [?for],
// [?unquote], a contributing comprehension, a bare word (RULED 1311: a word
// a [?let] binds reads as its text), a spread or rest, a written sequence or
// [err …] child (data by position, eval_dc_body_items)
fn elem_item_kind(it cx.ProgramNode) string {
	match it {
		cx.ProgramDirective {
			if it.path().len > 0 {
				return ''
			}
			match it.name {
				'attr' {
					return if it.slots().len == 2 { 'attr' } else { '' }
				}
				'splice' {
					return if it.slots().len == 1 { 'splice' } else { '' }
				}
				'for', 'unquote' {
					return ''
				}
				else {
					return if literal_for_contributes(it) { '' } else { 'val' }
				}
			}
		}
		cx.ProgramForComp {
			return ''
		}
		cx.ProgramCall {
			if !it.explicit_call() || it.name == cx.program_spread_name {
				return ''
			}
			return 'val'
		}
		cx.ProgramBinding {
			return if it.is_rest() { '' } else { 'val' }
		}
		cx.ProgramLiteral {
			if it.kind == .string_lit && it.bare_run() && it.path().len == 0 {
				return 'text'
			}
			if it.kind == .sequence_lit || is_literal_err_head(it) || literal_for_contributes(it) {
				return ''
			}
			if it.kind == .cx_element && it.name() == cx.program_spread_name {
				return ''
			}
			return 'val'
		}
		else {
			return ''
		}
	}
}

// elem_arm: a [?element NAME …] literal on an impure def's tree built by the
// tree (https://github.com/cx-home/cx-core-code/issues/413 P5): its name, its
// [?attr] names and values, its [?splice] operands and its children are
// nodes of the tree in the walker's order (eval_computed_name_element), so
// an effect call among them is made and logged as any call, and the element
// is made from their values as the walker makes it (exec_elem). none for a
// shape it does not take (labelled slots, written attributes, a typed head,
// an item elem_item_kind leaves out, a part the tree does not compile): the
// compile is put back as it was and the walker hole takes the literal.
fn (mut c CCtx) elem_arm(n cx.ProgramLiteral) ?&CN {
	ne := n.name_expr() or { return none }
	if n.path().len > 0 || n.slots().len > 0 || n.attrs().len > 0 || n.data_type() != ''
		|| n.items().len > 64 {
		return none
	}
	// an effect directive or a computed / predicated step anywhere in it (its
	// name expression too) leaves the literal to the hole rule, which refuses
	// such a hole (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7630909501;
	// design-core413e 15:02 G1 / G2)
	if prog_has_ext_directive(cx.ProgramNode(n), 0) {
		return none
	}
	mut kinds := []string{cap: n.items().len}
	mut keys := []string{len: n.items().len}
	for i, it in n.items() {
		k := elem_item_kind(it)
		if k == '' {
			return none
		}
		if k == 'text' {
			keys[i] = (it as cx.ProgramLiteral).str_val()
		}
		kinds << k
	}
	refs0 := c.refs.clone()
	frees0 := c.frees.clone()
	nslots0 := c.nslots
	why0 := c.why
	mut kids := []&CN{cap: n.items().len + 1}
	kids << c.node(ne)
	for i, it in n.items() {
		if !c.ok {
			break
		}
		match kinds[i] {
			'attr', 'splice' {
				d := it as cx.ProgramDirective
				for sl in d.slots() {
					kids << c.node(sl.value)
				}
			}
			'text' {}
			else {
				kids << c.node(it)
			}
		}
	}
	// a part the impure tree does not run (a comprehension, a loop) keeps the
	// walker hole for the whole literal, as before — never the def's walker
	why_x := g_cdx_why
	if c.ok && !kids.any(isnil(it)) && !kids.all(cn_tree_eff(it, '', 1)) {
		c.ok = false
	}
	g_cdx_why = why_x
	if !c.ok || kids.any(isnil(it)) {
		c.ok = true
		c.why = why0
		c.refs = refs0.clone()
		c.frees = frees0.clone()
		c.nslots = nslots0
		return none
	}
	mut cn_ := cn_new()
	cn_.k = .elem_
	cn_.kids = kids
	if kinds.len > 0 {
		cn_.cold().kinds = kinds
	}
	if keys.len > 0 {
		cn_.cold().keys = keys
	}
	if n.items().len > 0 {
		cn_.cold().asts = n.items()
	}
	// of constant names: made by its plan over these same nodes (pel_adopt;
	// https://github.com/cx-home/cx-core-code/issues/471), the nodes themselves
	// kept for every reader of the tree
	if mut p := pel_plan(&n, 0) {
		mut pk := []&CN{}
		if p.comp && pel_adopt(mut p, cn_, mut pk) {
			p.flat = pel_flat_make(p, pk.len)
			mut cc := cn_.cold()
			cc.pel = p
			if pk.len > 0 {
				cc.pkids = pk
			}
		}
	}
	return cn_
}

// exec_elem makes an elem_ node's element (elem_arm) as
// eval_computed_name_element makes it: the name coerced (absence: the
// element is absent), then each item in order — an [?attr]'s name (absence:
// its value is not evaluated), its value typed as the walker types it; a
// [?splice]'s members grafted; a child adopted. Every answer the walker would
// return or refuse instead of building — an err name, value or child, a
// computed sequence child (R-A1), an err inside an adopted collection, a
// duplicate attribute, a loop carrier's name — bails, and the walker
// re-runs the def with the log armed.
fn (mut r CRun) exec_elem(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if !isnil(n.c.pel) {
		// the same parts in the same order, its answers that are no element a
		// bail (exec_pel_comp)
		if !isnil(n.c.pel.flat) {
			return r.exec_pel_flat(n.c.pel, n.c.pkids, mut env)
		}
		return r.exec_pel_comp(n.c.pel, n.c.pkids, unsafe { crun_no_nodes }, mut env)
	}
	nv, nc := r.exec(n.kids[0], mut env)
	if nc != .val {
		return nv, nc
	}
	if is_err_node(nv) {
		return cx.Node{}, CCtl.bail
	}
	mut name := computed_name_plain(nv) or { '' }
	if name.len == 0 {
		coerced := coerce_computed_name(nv, 'element')
		if is_err_node(coerced) {
			return cx.Node{}, CCtl.bail
		}
		if coerced.is_element() {
			if is_empty_seq_node(coerced) {
				return empty_seq_node(), CCtl.val
			}
			return cx.Node{}, CCtl.bail
		}
		if !coerced.is_scalar_node() {
			return cx.Node{}, CCtl.bail
		}
		name = coerced.scalar_value().string_value()
	}
	if name == 'break' || name == 'continue' {
		return cx.Node{}, CCtl.bail
	}
	mut items := []cx.Node{cap: n.c.kinds.len}
	mut attrs := []cx.Attribute{}
	mut k := 1
	for i, kind in n.c.kinds {
		match kind {
			'attr' {
				kv := n.kids[k + 1]
				ar, ac := r.exec(n.kids[k], mut env)
				k += 2
				if ac != .val {
					return ar, ac
				}
				if is_err_node(ar) {
					return cx.Node{}, CCtl.bail
				}
				mut aname := computed_name_plain(ar) or { '' }
				if aname.len == 0 {
					an := coerce_computed_name(ar, 'attr')
					if is_err_node(an) {
						return cx.Node{}, CCtl.bail
					}
					if is_empty_seq_node(an) {
						continue
					}
					if !an.is_scalar_node() {
						return cx.Node{}, CCtl.bail
					}
					aname = an.scalar_value().string_value()
				}
				v, vc := r.exec(kv, mut env)
				if vc != .val {
					return v, vc
				}
				if is_err_node(v) {
					return cx.Node{}, CCtl.bail
				}
				d := n.c.asts[i] as cx.ProgramDirective
				sv, dt := construction_attr_value(aname, d.slots()[1].value, v) or {
					return cx.Node{}, CCtl.bail
				}
				attrs << cx.new_attribute(aname, sv, cx.AttributeMeta{ data_type: dt })
			}
			'splice' {
				g, gc := r.exec(n.kids[k], mut env)
				k++
				if gc != .val {
					return g, gc
				}
				if is_err_node(g) {
					return cx.Node{}, CCtl.bail
				}
				gitems, is_seq := splice_members(g)
				if is_seq {
					for m in gitems {
						graft_body_member(m, mut items, mut attrs)
					}
				} else if !is_empty_seq_node(g) {
					graft_body_member(g, mut items, mut attrs)
				}
			}
			'text' {
				items << cx.mk_text_node(cx.TextNode{ value: n.c.keys[i] })
			}
			else {
				v, vc := r.exec(n.kids[k], mut env)
				k++
				if vc != .val {
					return v, vc
				}
				if is_content_sequence_value(v) {
					if content_sequence_len(v) == 0 {
						continue
					}
					return cx.Node{}, CCtl.bail
				}
				if is_err_node(v) {
					return cx.Node{}, CCtl.bail
				}
				if _ := content_adopted_err(n.c.asts[i], v) {
					return cx.Node{}, CCtl.bail
				}
				items << v
			}
		}
	}
	if _ := duplicate_attr_refusal(attrs) {
		return cx.Node{}, CCtl.bail
	}
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	}), CCtl.val
}

// exec_wlit: a walker hole of the tree. In an effectful run (an impure
// def's tree, eff_ok, or a closure run logging into one, eup) the hole is
// open on this thread (cx_eff_hole) while the walker evaluates it: an
// effect-point directive the walker meets there outside a def entry raises
// before it acts (eval_directive, eff_hole_refuse) and the run bails, so the
// walker's re-run is the one that acts
// (https://github.com/cx-home/cx-core-code/issues/418 layer 1: a closure value
// the hole runs, [?map … [using $f]], holds what no read of the hole's text
// sees). CX_EFF_HOLE_GUARD=0 turns the guard off (a test's mutant arm).
fn (mut r CRun) exec_wlit(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if cn_pel_flat(n) {
		// no walker runs in it: its items are nodes of the tree (cx-core-code#455)
		return r.exec_pel_flat(n.c.pel, n.c.pkids, mut env)
	}
	if eff_hole_guard_off || (!r.eff_ok && isnil(r.eup)) {
		return r.exec_wlit_x(n, mut env)
	}
	h0 := C.cx_eff_hole()
	a0 := C.cx_eff_hole_aborts()
	C.cx_eff_hole_set(h0 + 1)
	v, c := r.exec_wlit_x(n, mut env)
	C.cx_eff_hole_set(h0)
	if C.cx_eff_hole_aborts() != a0 {
		if eff_stats_on || eff_hole_log != '' {
			nm := if isnil(r.cd) || r.cd.sname == '' { '?' } else { r.cd.sname }
			if eff_stats_on {
				g_eff_holebail_by[nm] = g_eff_holebail_by[nm] + 1
			}
			eff_hole_log_line('effholebail ${nm}')
		}
		return cx.Node{}, CCtl.bail
	}
	return v, c
}

@[noinline]
fn (mut r CRun) exec_wlit_x(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if eff_stats_on && r.eff_ok {
		// CX_EFF_STATS=1: a walker hole on an effectful run (P5's rows)
		g_eff_wlit_runs++
	}
	if n.c.pkids.len > 0 || (!isnil(n.c.pel) && n.c.pel.konst) {
		// a plain element literal made on the tree, a level at a time
		// (exec_pel; cx-core-code#455)
		v, vc := r.exec_pel(n.c.pel, n.c.pkids, unsafe { crun_no_nodes }, mut env, unsafe { nil }, 0)
		if vc != .val {
			return v, vc
		}
		if v.has_err() || (v.is_element() && is_err_value(v)) {
			return cx.Node{}, CCtl.bail
		}
		return v, CCtl.val
	}
	lit := n.c.asts[0]
	if lit is cx.ProgramLiteral {
		if n.c.keys.len > 0 {
			// the literal's holes read the def's names (wlit_holes): bound
			// from their slots around the walker's eval_literal, then put
			// back as they were (cx-private#2047)
			// each hole's value first (a .local slot, or a .free name read
			// through free_read — a capture or the defining scope; none =
			// bail), then the names bound
			mut vals := []cx.Node{cap: n.c.keys.len}
			mut have := []bool{cap: n.c.keys.len}
			for i, kd in n.kids {
				if n.c.kinds.len > i && n.c.kinds[i] == 'bare' {
					// a bare const name (wlit_holes): bound when the defining
					// scope or a capture holds it; a word no scope binds is
					// left to eval_literal, which reads it as its text
					kv, kc := r.free_read(kd.name, mut env)
					vals << kv
					have << kc == .val
					continue
				}
				kv, kc := r.exec(kd, mut env)
				if kc != .val {
					return kv, kc
				}
				vals << kv
				have << true
			}
			// a def of another scope than the run's env (a library def called
			// from the program's compiled tree): the literal in the def's own
			// scope, as the walker's call evaluates it (wlit_eval_scoped)
			if fds := wlit_foreign_scope(r.ds, env) {
				v := wlit_eval_scoped(&lit, fds, n.c.keys, vals, have, mut env) or {
					return cx.Node{}, CCtl.bail
				}
				if v.has_err() || (v.is_element() && is_err_value(v)) {
					return cx.Node{}, CCtl.bail
				}
				return v, CCtl.val
			}
			mut saves := []BindSave{cap: n.c.keys.len}
			for i, k in n.c.keys {
				if !have[i] {
					saves << BindSave{}
					continue
				}
				saves << env.bind_save(k)
				env.bind_set(k, vals[i])
			}
			v := wlit_literal_eval(n, &lit, mut env) or {
				for i, k in n.c.keys {
					if have[i] {
						env.bind_restore(k, saves[i])
					}
				}
				return cx.Node{}, CCtl.bail
			}
			for i, k in n.c.keys {
				if have[i] {
					env.bind_restore(k, saves[i])
				}
			}
			// an err ANYWHERE in the answer is the walker's turn: a call in
			// a hole that this run's env cannot make (a module sibling def,
			// `[$seconds-up …]` read by the connector kit's refused) answers
			// an err the literal keeps inside a member — a `(…)` written in a
			// [?splice] is data and does not propagate it — so only the top
			// was checked and the err came back as the value
			// (cx-platform-connector inbound-webhook-005's Retry-After '')
			if v.has_err() || (v.is_element() && is_err_value(v)) {
				return cx.Node{}, CCtl.bail
			}
			return v, CCtl.val
		}
		// no names read, but not a constant either — a call in it
		// (`[ec-private-key crv='P-256' [d [$bytes:from-hex …]]]`, the SSO
		// interop IdP's key) resolves through the env, and an empty
		// MatchEnv{} has no state: resolve_closure faulted (signal 11,
		// merge 185's test-sso-interop red). The run's env, as above.
		if fds := wlit_foreign_scope(r.ds, env) {
			v := wlit_eval_scoped(&lit, fds, []string{}, []cx.Node{}, []bool{}, mut env) or {
				return cx.Node{}, CCtl.bail
			}
			if v.has_err() || (v.is_element() && is_err_value(v)) {
				return cx.Node{}, CCtl.bail
			}
			return v, CCtl.val
		}
		v := wlit_literal_eval(n, &lit, mut env) or { return cx.Node{}, CCtl.bail }
		if v.has_err() || (v.is_element() && is_err_value(v)) {
			return cx.Node{}, CCtl.bail
		}
		return v, CCtl.val
	}
	return r.exec_wnode(n, lit, mut env)
}

// wlit_literal_eval: a .wlit hole's literal as the walker builds it — by its
// plan when it has one (pel_build; cx-core-code#455), else eval_literal
@[inline]
fn wlit_literal_eval(n &CN, lit &cx.ProgramLiteral, mut env MatchEnv) !cx.Node {
	if !isnil(n.c.pel) {
		return pel_build(n.c.pel, mut env, unsafe { nil }, 0)
	}
	return eval_literal(lit, mut env)
}

// wnode_pel: the plan of a hole's node when it is an element literal
fn wnode_pel(n cx.ProgramNode) &PElPlan {
	if pel_trace {
		eprintln('wnode_pel ${n.type_name()}')
	}
	if n is cx.ProgramLiteral {
		return pel_plan(&n, 0) or { unsafe { nil } }
	}
	return unsafe { nil }
}

// exec_wnode answers a walker hole over a node that is no literal
// (wnode_holes: a core builtin's call, a path the path node does not take;
// https://github.com/cx-home/cx-core-code/issues/413 P3) as exec_wlit
// answers a literal's: the holes' values first, bound around the walker's
// eval_node (in the def's own scope for a def of another scope), put back
// after; an err anywhere in the answer, or a raised one, is the walker's turn
@[noinline]
fn (mut r CRun) exec_wnode(n &CN, ast cx.ProgramNode, mut env MatchEnv) (cx.Node, CCtl) {
	mut vals := []cx.Node{cap: n.c.keys.len}
	mut have := []bool{cap: n.c.keys.len}
	for i, kd in n.kids {
		if n.c.kinds.len > i && n.c.kinds[i] == 'bare' {
			kv, kc := r.free_read(kd.name, mut env)
			vals << kv
			have << kc == .val
			continue
		}
		kv, kc := r.exec(kd, mut env)
		if kc != .val {
			return kv, kc
		}
		vals << kv
		have << true
	}
	v := wnode_eval_in(r.ds, ast, n.c.keys, vals, have, mut env) or { return cx.Node{}, CCtl.bail }
	if v.has_err() || (v.is_element() && is_err_value(v)) {
		return cx.Node{}, CCtl.bail
	}
	return v, CCtl.val
}

// wnode_eval_in evaluates the walker hole AST (no literal) of a def defined
// in DS with KEYS bound to VALS (HAVE[i] false: left unbound): in the def's
// own scope when the env is not a call of it (wlit_foreign_scope), else in
// ENV, each name put back after (exec_wnode and the native 'wlit' site)
fn wnode_eval_in(ds &Scope, ast cx.ProgramNode, keys []string, vals []cx.Node, have []bool, mut env MatchEnv) !cx.Node {
	if fds := wlit_foreign_scope(ds, env) {
		mut fr := borrow_frame(env.frame_pool)
		fr.scope = unsafe { fds }
		defer {
			return_frame(env.frame_pool, fr)
		}
		mut call_env := MatchEnv{
			frame:               fr
			closures:            fds.closures
			closures_shared:     true
			closures_persistent: true
			scope:               env.scope
			state:               env.state
			anon_counter:        env.anon_counter
			dyn_context:         env.dyn_context
			in_function_body:    true
			cur_defining_scope:  unsafe { fds }
			frame_pool:          env.frame_pool
			current_worker:      env.current_worker
			timeout_scope:       env.timeout_scope
			eval_budget:         env.eval_budget
			pvec_fold:           env.pvec_fold
		}
		for i, k in keys {
			if i < vals.len && (have.len == 0 || have[i]) {
				call_env.bind_set(k, vals[i])
			}
		}
		return eval_node(ast, mut call_env)
	}
	mut saves := []BindSave{cap: keys.len}
	for i, k in keys {
		if i < vals.len && (have.len == 0 || have[i]) {
			saves << env.bind_save(k)
			env.bind_set(k, vals[i])
		} else {
			saves << BindSave{}
		}
	}
	v := eval_node(ast, mut env) or {
		for i, k in keys {
			if i < vals.len && (have.len == 0 || have[i]) {
				env.bind_restore(k, saves[i])
			}
		}
		return err
	}
	for i, k in keys {
		if i < vals.len && (have.len == 0 || have[i]) {
			env.bind_restore(k, saves[i])
		}
	}
	return v
}

// wlit_foreign_scope: the scope a .wlit literal of a def defined in DS is
// evaluated in when the run's env is not a call of that scope — a library def
// run from the program's compiled tree or inlined into a native unit of the
// program (https://github.com/cx-home/cx-private/issues/2101): this thread's
// copy of DS (call_scope_of). none when the env's frames are rooted in DS
// already (a def of the program run from the program, a library def run from
// the walker's call of a def of that library): the literal is evaluated in
// the env as it is.
fn wlit_foreign_scope(ds &Scope, env &MatchEnv) ?&Scope {
	if isnil(ds) {
		return none
	}
	cs := env.call_scope_of(ds)
	if isnil(cs) || voidptr(root_scope_of_p(env)) == voidptr(cs) {
		return none
	}
	return cs
}

// wlit_eval_scoped evaluates the .wlit literal LIT of a def defined in DS
// (wlit_foreign_scope's answer) with its holes KEYS bound to VALS (HAVE[i]
// false: hole i is a bare word no scope binds, left to eval_literal; an empty
// HAVE binds every hole), in the env the walker's call of that def makes
// (invoke_positional_l): a root frame whose scope is DS, DS's closure table —
// so a call in a hole resolves the def's own siblings and its module's imports
// as it does on the walker. In the caller's env a sibling def had no closure:
// the compiled tree bailed to the walker on every call, and a native unit the
// def was inlined into, past an effect call, refused its run
// (https://github.com/cx-home/cx-private/issues/2101: burst-cx.cx's writer,
// `[$b:row $i]` between two [$time:monotonic-now] calls, row's literal reading
// [$status-of $i]).
fn wlit_eval_scoped(lit &cx.ProgramLiteral, ds &Scope, keys []string, vals []cx.Node, have []bool, mut enclosing MatchEnv) !cx.Node {
	mut fr := borrow_frame(enclosing.frame_pool)
	fr.scope = unsafe { ds }
	defer {
		return_frame(enclosing.frame_pool, fr)
	}
	mut call_env := MatchEnv{
		frame:               fr
		closures:            ds.closures
		closures_shared:     true
		closures_persistent: true
		scope:               enclosing.scope
		state:               enclosing.state
		anon_counter:        enclosing.anon_counter
		dyn_context:         enclosing.dyn_context
		in_function_body:    true
		cur_defining_scope:  unsafe { ds }
		frame_pool:          enclosing.frame_pool
		current_worker:      enclosing.current_worker
		timeout_scope:       enclosing.timeout_scope
		eval_budget:         enclosing.eval_budget
		pvec_fold:           enclosing.pvec_fold
	}
	for i, k in keys {
		if i < vals.len && (have.len == 0 || have[i]) {
			call_env.bind_set(k, vals[i])
		}
	}
	return eval_literal(lit, mut call_env)
}

// prog_names_read collects the binding names N reads: a binding's, a
// literal's items, attribute values and slots, a call's arguments, a
// directive's slots; HEADS collects the names its calls call. false for a
// node it does not walk (a comprehension, a path expression, a pattern, a
// computed element name) and for a `$group` / `$_` read with a path.
fn prog_names_read(n cx.ProgramNode, mut names []string, mut heads []string, mut bares []string) bool {
	match n {
		cx.ProgramBinding {
			if n.path().len > 0 && n.name in ['group', '_'] {
				// a column read (`$group/NAME`, group_column_read) or a
				// predicate's node set: the walker reads these from the
				// frames its own comprehension keeps, not from a bound value
				// — refused here as node_inner refuses the same read
				return false
			}
			if n.name !in names {
				names << n.name
			}
			return true
		}
		cx.ProgramLiteral {
			// a [?element] name expression is read as the literal's other
			// values are (https://github.com/cx-home/cx-core-code/issues/413 P3)
			if ne := n.name_expr() {
				if !prog_names_read(ne, mut names, mut heads, mut bares) {
					return false
				}
			}
			for it in n.items() {
				if !prog_names_read(it, mut names, mut heads, mut bares) {
					return false
				}
			}
			for a in n.attrs() {
				if !prog_names_read(a.value, mut names, mut heads, mut bares) {
					return false
				}
			}
			for sl in n.slots() {
				if !prog_names_read(sl.value, mut names, mut heads, mut bares) {
					return false
				}
			}
			return true
		}
		cx.ProgramCall {
			if n.path().len > 0 {
				return false
			}
			if n.name !in heads {
				heads << n.name
			}
			if !n.explicit_call() && n.args().len == 0 && n.name !in [cx.program_hole_name, cx.program_spread_name, 'null']
				&& n.name !in bares {
				// a bare `$`-less name in value position: a [?const] read by its
				// bare name (code.md §12.5), a bare param read, or a word no
				// scope binds (its own text) — wlit_holes binds the const
				bares << n.name
			}
			for a in n.args() {
				if !prog_names_read(a, mut names, mut heads, mut bares) {
					return false
				}
			}
			return true
		}
		cx.ProgramDirective {
			for sl in n.slots() {
				if !prog_names_read(sl.value, mut names, mut heads, mut bares) {
					return false
				}
			}
			return true
		}
		cx.ProgramForComp {
			return prog_for_names_read(n, mut names, mut heads, mut bares)
		}
		else {
			return false
		}
	}
}

// eff_hole_dir: NAME (a directive's, no '?') is an effect point a walker hole
// may not run on an impure def's tree — the purity checker's list
// (impure_dirs_ro) and the evaluator's extension directives (dir_ext_names:
// [?test-concurrent] writes the scheduler's task table and is in no other list)
fn eff_hole_dir(name string, impure_dirs map[string]bool) bool {
	return ('?' + name) in impure_dirs || name in dir_ext_names
}

// prog_effect_dir: the first effect-point directive of N's subtree
// (eff_hole_dir — directives only: a hole's calls are eff_free_heads' read),
// read everywhere prog_names_read lets a node into a hole: slots, arguments,
// items, attributes, an element's name expression, and every path step's
// predicates on a binding, call, directive or literal
// (https://github.com/cx-home/cx-core-code/issues/418); none when N holds
// none. A subtree past 256 levels answers '?deep' (refused, as an unread node is)
fn prog_effect_dir(n cx.ProgramNode, impure_dirs map[string]bool, depth int) ?string {
	if depth > 256 {
		return '?deep'
	}
	match n {
		cx.ProgramDirective {
			if eff_hole_dir(n.name, impure_dirs) {
				return '?' + n.name
			}
			for sl in n.slots() {
				if d := prog_effect_dir(sl.value, impure_dirs, depth + 1) {
					return d
				}
			}
			if d := prog_effect_dir_steps(n.path(), impure_dirs, depth + 1) {
				return d
			}
		}
		cx.ProgramCall {
			for a in n.args() {
				if d := prog_effect_dir(a, impure_dirs, depth + 1) {
					return d
				}
			}
			if d := prog_effect_dir_steps(n.path(), impure_dirs, depth + 1) {
				return d
			}
		}
		cx.ProgramBinding {
			if d := prog_effect_dir_steps(n.path(), impure_dirs, depth + 1) {
				return d
			}
		}
		cx.ProgramLiteral {
			if ne := n.name_expr() {
				if d := prog_effect_dir(ne, impure_dirs, depth + 1) {
					return d
				}
			}
			for it in n.items() {
				if d := prog_effect_dir(it, impure_dirs, depth + 1) {
					return d
				}
			}
			for sl in n.slots() {
				if d := prog_effect_dir(sl.value, impure_dirs, depth + 1) {
					return d
				}
			}
			for a in n.attrs() {
				if d := prog_effect_dir(a.value, impure_dirs, depth + 1) {
					return d
				}
			}
			if d := prog_effect_dir_steps(n.path(), impure_dirs, depth + 1) {
				return d
			}
		}
		cx.ProgramForComp {
			for item in cx.for_comp_children(n) {
				if d := prog_effect_dir(item.node, impure_dirs, depth + 1) {
					return d
				}
			}
		}
		cx.ProgramPattern {
			for ch in n.body {
				if d := prog_effect_dir(ch, impure_dirs, depth + 1) {
					return d
				}
			}
		}
		cx.Program {
			if d := prog_effect_dir(n.body, impure_dirs, depth + 1) {
				return d
			}
		}
		else {}
	}
	return none
}

// prog_effect_dir_steps: prog_effect_dir over each step's predicates (a
// predicate's body and its attribute test's value)
fn prog_effect_dir_steps(steps []cx.ProgramPathStep, impure_dirs map[string]bool, depth int) ?string {
	for st in steps {
		for pr in st.predicates {
			if b := pr.body {
				if d := prog_effect_dir(b, impure_dirs, depth + 1) {
					return d
				}
			}
			if av := pr.attr_value {
				if d := prog_effect_dir(av, impure_dirs, depth + 1) {
					return d
				}
			}
		}
	}
	return none
}

// prog_for_names_read: prog_names_read of a plain [?for] — generator, where
// and `[= $name value]` clauses, a sequence yield, no projection, no step on
// its result (https://github.com/cx-home/cx-core-code/issues/413 P5: the
// lane's [do …] event splices one; the hole is the walker's own evaluation of
// the comprehension, its binders its own). Each clause's names are read with
// the binders before it left out, so a source that reads an outer name of a
// later binder's spelling still binds the outer one; any other clause kind
// refuses, as before.
fn prog_for_names_read(f cx.ProgramForComp, mut names []string, mut heads []string, mut bares []string) bool {
	if f.path.len > 0 || f.projection.len > 0 || f.yield_form != .sequence || f.yield_value != none
		|| f.clauses.len == 0 || f.clauses.len > 16 {
		return false
	}
	// an effect directive inside (the extension directives: [?rate-limit],
	// [?send], [?sleep], [?test-counter] …) refuses: a hole is the walker's
	// evaluation, unlogged, and a bail after it would act such a directive
	// twice (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7630909501)
	if prog_has_ext_directive(cx.ProgramNode(f), 0) {
		return false
	}
	mut bound := []string{}
	for cl in f.clauses {
		if cl.pattern != none || cl.order_keys.len > 0 || cl.after_yield {
			return false
		}
		mut sub := ?cx.ProgramNode(none)
		match cl.kind {
			.generator {
				sub = cl.source
			}
			.filter, .binding {
				sub = cl.expr
			}
			else {
				return false
			}
		}
		e := sub or { return false }
		if !prog_names_read_except(e, bound, mut names, mut heads, mut bares) {
			return false
		}
		if cl.kind != .filter {
			if cl.bind == '' || cl.bind in ['group', '_'] {
				return false
			}
			bound << cl.bind
		}
	}
	return prog_names_read_except(f.yield, bound, mut names, mut heads, mut bares)
}

// prog_has_ext_directive: N holds an extension directive (dir_ext_names) at
// any depth — in a directive's slots, a call's arguments, a literal's name
// expression, items, attribute values and slots, or a comprehension's clauses
// and yield — or a computed or predicated path step anywhere (an unknown node
// counts as one: refused)
fn prog_has_ext_directive(n cx.ProgramNode, depth int) bool {
	if depth > 256 {
		return true
	}
	match n {
		cx.ProgramDirective {
			if n.name in dir_ext_names || !path_steps_plain(n.path()) {
				return true
			}
			for sl in n.slots() {
				if prog_has_ext_directive(sl.value, depth + 1) {
					return true
				}
			}
		}
		cx.ProgramCall {
			if !path_steps_plain(n.path()) {
				return true
			}
			for a in n.args() {
				if prog_has_ext_directive(a, depth + 1) {
					return true
				}
			}
		}
		cx.ProgramLiteral {
			if !path_steps_plain(n.path()) {
				return true
			}
			if ne := n.name_expr() {
				if prog_has_ext_directive(ne, depth + 1) {
					return true
				}
			}
			for it in n.items() {
				if prog_has_ext_directive(it, depth + 1) {
					return true
				}
			}
			for a in n.attrs() {
				if prog_has_ext_directive(a.value, depth + 1) {
					return true
				}
			}
			for sl in n.slots() {
				if prog_has_ext_directive(sl.value, depth + 1) {
					return true
				}
			}
		}
		cx.ProgramForComp {
			for cl in n.clauses {
				if src := cl.source {
					if prog_has_ext_directive(src, depth + 1) {
						return true
					}
				}
				if e := cl.expr {
					if prog_has_ext_directive(e, depth + 1) {
						return true
					}
				}
			}
			return prog_has_ext_directive(n.yield, depth + 1)
		}
		cx.ProgramBinding {
			if !path_steps_plain(n.path()) {
				return true
			}
		}
		else {
			return true
		}
	}
	return false
}

// path_steps_plain: no step of STEPS is computed (`$m.[EXPR]`) or carries a
// predicate — the walker evaluates either's expression inside a hole, where a
// directive in it would act unlogged (design-core413e 15:02, G2)
fn path_steps_plain(steps []cx.ProgramPathStep) bool {
	for st in steps {
		if st.computed_name != '' || st.predicates.len > 0 {
			return false
		}
	}
	return true
}

// prog_names_read_except is prog_names_read of N with the names in BOUND (a
// comprehension's binders) left out of NAMES and BARES
fn prog_names_read_except(n cx.ProgramNode, bound []string, mut names []string, mut heads []string, mut bares []string) bool {
	mut ns := []string{}
	mut bs := []string{}
	if !prog_names_read(n, mut ns, mut heads, mut bs) {
		return false
	}
	for nm in ns {
		if nm !in bound && nm !in names {
			names << nm
		}
	}
	for nm in bs {
		if nm !in bound && nm !in bares {
			bares << nm
		}
	}
	return true
}

// wlit_holes: an element literal with attributes or slots whose values read
// the def's names (cx-private#2047: w26.cx's `[w26 side='cx' rows=$n
// write-ms=$ms …]` answer left its impure run def with no compiled tree, so
// the def ran on the walker and never native) — a .wlit node carrying the
// local names it reads (keys) and their slots; exec_wlit and the native
// 'wlit' host bind them around the walker's own eval_literal, so the element
// is built exactly as the walker builds it. A free name (a module const)
// resolves in the run's env as it does for the walker. none when a hole
// holds a node prog_names_read does not walk; the literal is then refused
// as before.
fn (mut c CCtx) wlit_holes(n cx.ProgramLiteral) ?&CN {
	if n.path().len > 0 || n.name() in ['break', 'continue'] {
		return none // const_lit's own refusals
	}
	return c.wnode_holes(cx.ProgramNode(n))
}

// wnode_holes is wlit_holes over any node the walker reads with the def's
// names bound (https://github.com/cx-home/cx-core-code/issues/413 P3): an
// element literal (a [?element] name expression too), a call of a core
// builtin the tree has no arm for (`[$name $e]`, `[$exists $e@k]`), a path
// with steps the tree's path node does not take (`$e/*`). On an impure
// def's tree (DESIGN-413) the hole is the walker's evaluation, unlogged:
// only a hole whose every call is effect-free is taken (eff_free_heads);
// any other keeps the walker for the def, as before.
fn (mut c CCtx) wnode_holes(n cx.ProgramNode) ?&CN {
	mut names := []string{}
	mut heads := []string{}
	mut bares := []string{}
	if !prog_names_read(n, mut names, mut heads, mut bares) {
		return none
	}
	if c.impure && !native_impure_compiles && !c.eff_free_heads(heads, bares) {
		if native_trace {
			eprintln('cx-compiled: a walker hole calls ${heads} — not effect-free on an impure def\'s tree')
		}
		return none
	}
	// a directive is a head too: an effect-point directive in the hole (the
	// purity checker's list, impure_dirs_ro — [?send], [?sleep], [?await],
	// [?rate-limit], [?test-counter] …) would run on the walker unlogged
	// inside the run, and a later bail's walker re-run would run it again
	// (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7630909501);
	// the hole is refused and the def keeps the walker
	if c.impure && !native_impure_compiles {
		if d := prog_effect_dir(n, impure_dirs_ro(), 0) {
			if c.hole_dir == '' {
				c.hole_dir = d
			}
			if native_trace {
				eprintln('cx-compiled: a walker hole holds [${d}] — an effect point, not on an impure def\'s tree')
			}
			return none
		}
	}
	for h in heads {
		if h in c.names {
			// a call of a name the def binds (a local [?fn], exec_call_l):
			// the compiled tree's own call, not the walker's by a bound name
			return none
		}
	}
	mut keys := []string{}
	mut slots := []int{}
	mut kids := []&CN{}
	for nm in names {
		// every name read is a ref, as a binding read is (CompiledDef.refs:
		// a compiled lambda captures its free names from them)
		c.refs[nm] = true
		if sl := c.names[nm] {
			keys << nm
			slots << sl
			// each hole's slot is a .local kid, so every reader of the tree
			// sees the read (cn_reads_slot: [group-by] builds $group only
			// when a later clause or the yield reads it; cn_slots_read; a
			// let's read count) — exec_wlit and the native host run the
			// kids for the values they bind
			kids << &CN{
				k:    .local
				slot: sl
			}
			continue
		}
		// a name this body does not bind — a [?let]-bound name of the
		// enclosing body read inside a [?fn] (the lambda's capture), a
		// module [?const], the defining scope's binding — is a .free kid,
		// read as a free name is read (free_read: the hosted frame, the
		// capture, the defining scope; none = bail, the walker's turn) and
		// bound for eval_literal: the run's env holds no capture, so left
		// to eval_literal the name was unbound (merge 180's prep under
		// dispatch-flow-gate: 'unbound variable $BOARD' in
		// flows/dispatch-acts.cx's box tick, '$root' in F-lock70)
		fs := c.frees[nm] or {
			c.nslots++
			c.frees[nm] = c.nslots - 1
			c.nslots - 1
		}
		keys << nm
		slots << fs
		kids << &CN{
			k:    .free
			name: nm
			slot: fs
		}
	}
	// a bare `$`-less name the literal reads in value position and this body
	// does not bind (the heads check above refused a bound one) — a module
	// [?const] read by its bare name (code.md §12.5: `[$count TB]`,
	// `[$c:member $bx TOWER-BOXES]`) — is a .free kid too, marked 'bare' in
	// kinds: exec_wlit and the native host bind it when the defining scope
	// (or a capture) holds the name and leave an unbound word to
	// eval_literal, which reads it as its text, as the walker does. Left to
	// eval_literal in the run's env, whose root scope is the caller's, a
	// const's bare name read as its text ('TOWER-BOXES', one item): merge
	// 181's pin read dispatch-flow-gate RED on F-slots (box-overload-of's
	// `[flags] box-overload: post on …` line missing, [$c:member …] false)
	mut kinds := []string{}
	for nm in bares {
		if nm in c.names || nm in keys {
			continue
		}
		if kinds.len == 0 {
			kinds = []string{len: keys.len}
		}
		c.refs[nm] = true
		fs := c.frees[nm] or {
			c.nslots++
			c.frees[nm] = c.nslots - 1
			c.nslots - 1
		}
		keys << nm
		slots << fs
		kinds << 'bare'
		kids << &CN{
			k:    .free
			name: nm
			slot: fs
		}
	}
	// a call HEAD this body does not bind (the heads check above refused a
	// bound one) — a [?fn] bound in an enclosing [?let] and called in the
	// literal, `[scan a=$n [$g $n]]` — is a ref, as an ordinary compiled
	// call's head is (CCtx.refs: a compiled lambda captures it), and a 'bare'
	// .free kid: exec_wlit and the native host bind it when a capture or the
	// defining scope holds the name, and leave a module def, an import or a
	// builtin to eval_literal, which resolves it as today. Without it a
	// lambda never captured a callable its literal only calls, and the
	// literal's call answered CXER0136 no callable on the compiled tree and
	// the JIT wherever the run's env did not happen to hold the name
	// (https://github.com/cx-home/cx-platform-flow/issues/45: flow-185's
	// `[scan skeleton=$n [$count-in …]]`)
	for h in heads {
		if h in c.names || h in keys {
			continue
		}
		if kinds.len == 0 {
			kinds = []string{len: keys.len}
		}
		c.refs[h] = true
		fs := c.frees[h] or {
			c.nslots++
			c.frees[h] = c.nslots - 1
			c.nslots - 1
		}
		keys << h
		slots << fs
		kinds << 'bare'
		kids << &CN{
			k:    .free
			name: h
			slot: fs
		}
	}
	return &CN{
		k:     .wlit
		slots: slots
		kids:  kids
		c:     &CNCold{
			asts:  [n]
			keys:  keys
			kinds: kinds
			pel:   wnode_pel(n)
		}
	}
}

// wcall_args: a core builtin's call whose arguments the walker may not make
// unlogged (`[$name [$session-token-get …]]`, an impure call in an argument):
// each argument a node of the tree, in order (an effect call made and logged
// by the run), then the builtin's call the walker's own over their values,
// each bound to a hole name (exec_wnode) — eval_call's dispatch, not an arm
// of the tree's (https://github.com/cx-home/cx-core-code/issues/413 P3)
fn (mut c CCtx) wcall_args(n cx.ProgramCall) &CN {
	if n.args().len > 16 || n.path().len > 0 || n.fallible() || n.must_succeed() || !n.explicit_call() {
		return c.fail()
	}
	mut kids := []&CN{cap: n.args().len}
	mut keys := []string{cap: n.args().len}
	mut args := []cx.ProgramNode{cap: n.args().len}
	for i, a in n.args() {
		if a is cx.ProgramLiteral && a.kind == .cx_element && a.name() == cx.program_spread_name {
			return c.fail()
		}
		k := c.node(a)
		if !c.ok || isnil(k) {
			return c.fail()
		}
		nm := '__cx413_a${i}'
		kids << k
		keys << nm
		args << cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
			name: nm
		}))
	}
	return &CN{
		k:    .wlit
		kids: kids
		c:    &CNCold{
			asts: [cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
				...n.fields()
				args: args
			}))]
			keys: keys
		}
	}
}

// eff_free_heads: every call head HEADS of a walker hole on an impure def's
// tree (wnode_holes) is effect-free — a def the defining scope holds that is
// declared pure with no [effects], a builtin whose purity row is not impure,
// or a bare word (BARES) no scope holds as an impure def (data, read as its
// text). A local [?fn], a bound value, an impure def or native, a name not
// resolved here: not effect-free (the walker would make the call unlogged).
fn (c &CCtx) eff_free_heads(heads []string, bares []string) bool {
	for h in heads {
		if h in c.names {
			return false
		}
		if !isnil(c.ds) {
			cl := closure_at(unsafe { &c.ds.closures }, h)
			if !isnil(cl) {
				if cl.declared_impure || cl.has_effects {
					return false
				}
				continue
			}
			if h in c.ds.bindings {
				return false
			}
		}
		if h in bares && builtin_purity_row(h) != `i` {
			continue
		}
		if builtin_purity_row(h) != `p` {
			return false
		}
	}
	return true
}

// col_reader_call: N is a reader's rows written in place — `[$csv:rows …]`
// (any alias), `[$xlsx:rows …]`, `…:rows-with-schema` — the sources the
// columnar engine loads (for_inline_reader_call reads the same names)
fn col_reader_call(n cx.ProgramNode) bool {
	if n is cx.ProgramCall {
		return n.path().len == 0 && (n.name.ends_with(':rows') || n.name.ends_with(':rows-with-schema'))
	}
	return false
}

// col_source: N is columnar data where the compiled tree meets it — a
// reader's rows, a [?let]-bound name holding columnar data (CCtx.cols), or a
// comprehension over columnar data (as is, or its [?to-array] / [?to-sequence])
fn (c &CCtx) col_source(n cx.ProgramNode) bool {
	if col_reader_call(n) {
		return true
	}
	match n {
		cx.ProgramBinding {
			return n.path().len == 0 && n.name in c.cols
		}
		cx.ProgramForComp {
			return c.col_comp(n)
		}
		cx.ProgramDirective {
			if n.name in ['to-array', 'to-sequence'] && n.path().len == 0 && n.slots().len == 1
				&& n.slots()[0].kind == .positional {
				return c.col_source(n.slots()[0].value)
			}
		}
		else {}
	}
	return false
}

// col_flat: F flattens an inline comprehension over columnar data — its first
// generator walks the comprehension (or its [?to-array] / [?to-sequence])
// written in place, and its second walks a member of the first's item (H2O
// g1q8: [?for [in $g [?to-array [?for … [group-by …] [yield {…, top: …}]]]]
// [in $v $g.top] [yield …]]). No fused pass takes the outer loop (its source
// is no binding: the walker ran it, a fall), so it is native code's: the inner
// comprehension is the .fcomp node, its answer and the member walked opaque
// (CFor.olist / CFor.oflat, the 'oseq' site)
fn (c &CCtx) col_flat(f cx.ProgramForComp) bool {
	if (c.effects && !c.impure) || f.clauses.len < 2 || f.path.len > 0 || f.projection.len > 0 {
		return false
	}
	// cx-core-code#339 P7 (LEVERS U1): the unnest's shape (fu_shape: two generators, a yield of
	// the record's fields and the item) is no flat loop — the comprehension is the .fcomp node,
	// answered from the inner comprehension's columns (fused_unnest.v). By shape alone, never by
	// the run-time switch: the tree, and so the native unit's key, is the same whatever
	// CX_FA_UNNEST says (off, the walker answers the interpreter's evaluation of it)
	if _ := fu_shape(&f) {
		return false
	}
	c0 := f.clauses[0]
	c1 := f.clauses[1]
	if c0.kind != .generator || c1.kind != .generator || c0.bind == '' || c0.bind == '_' {
		return false
	}
	if _ := c0.pattern {
		return false
	}
	if _ := c1.pattern {
		return false
	}
	src := c0.source or { return false }
	inner := if src is cx.ProgramForComp {
		src
	} else if src is cx.ProgramDirective && src.name in ['to-array', 'to-sequence'] && src.path().len == 0
		&& src.slots().len == 1 && src.slots()[0].kind == .positional
		&& src.slots()[0].value is cx.ProgramForComp {
		src.slots()[0].value as cx.ProgramForComp
	} else {
		return false
	}
	if !c.col_comp(inner) {
		return false
	}
	s1 := c1.source or { return false }
	if s1 is cx.ProgramBinding {
		return s1.name == c0.bind && s1.path().len == 1 && s1.type_test() == ''
	}
	return false
}

// col_join_call: N is `[$join A B …]` (the builtin, not shadowed) over two
// sources of columnar data (col_source) in a body the columnar engine may
// take (col_comp's rule: not a [?fn] body's)
fn (c &CCtx) col_join_call(n cx.ProgramNode) bool {
	if (c.effects && !c.impure) || n !is cx.ProgramCall {
		return false
	}
	call := n as cx.ProgramCall
	if call.name != 'join' || call.path().len > 0 || call.args().len < 2 || call.must_succeed()
		|| call.fallible() || call.name in c.names
		|| (!isnil(c.ds) && (call.name in c.ds.closures || call.name in c.ds.bindings)) {
		return false
	}
	return c.col_source(call.args()[0]) && c.col_source(call.args()[1])
}

// col_comp: F's first generator reads columnar data (col_source) — the
// comprehensions the columnar engine answers (a load of a reader's rows into
// columns, a grouping, a join, a filter or a fold over the columns), handed
// to it whole (.fcomp, cx-private#2047). A [?fn] body's comprehension stays
// the compiled tree's: its captured names are read through the capture,
// which the interpreter's evaluation in the run's env does not see.
// A top-level form or an impure def body (CCtx.impure) compiles with effects
// set too, and is handed over: its names are its slots and the run's env.
fn (c &CCtx) col_comp(f cx.ProgramForComp) bool {
	if (c.effects && !c.impure) || f.clauses.len == 0 {
		return false
	}
	if c.col_flat(f) {
		return false
	}
	c0 := f.clauses[0]
	if c0.kind != .generator {
		return false
	}
	if _ := c0.pattern {
		return false
	}
	src := c0.source or { return false }
	return c.col_source(src)
}

// col_heads_act: one of HEADS (the calls a comprehension makes) is an effect
// call — an impure builtin, or an impure def that is not idempotent or
// memoized (the native backend's eff_cl) — other than a reader's rows,
// which the columnar engine loads (cx-private#2047)
fn (c &CCtx) col_heads_act(heads map[string]bool) bool {
	for h, _ in heads {
		if h.ends_with(':rows') || h.ends_with(':rows-with-schema') {
			continue
		}
		if builtin_is_impure(h) {
			return true
		}
		clp := scope_closure_ptr(c.ds, h)
		if isnil(clp) {
			continue
		}
		if (clp.declared_impure || clp.has_effects) && !clp.is_idempotent && !clp.is_memo {
			return true
		}
	}
	return false
}

// fcomp_reader_bound: N (fcomp_holes' node: a comprehension, the [?to-array] /
// [?to-sequence] / [?to-map] of one, or the [$sum] of either) with its
// comprehension's reader written in place (col_reader_call) read through a
// binding instead, as eval_for_comp_inline_reader reads it — the calls left
// are the loop's own; N as it is otherwise
fn fcomp_reader_bound(n cx.ProgramNode) cx.ProgramNode {
	match n {
		cx.ProgramForComp {
			if n.clauses.len == 0 || n.clauses[0].kind != .generator {
				return n
			}
			src := n.clauses[0].source or { return n }
			if !col_reader_call(src) {
				return n
			}
			call := src as cx.ProgramCall
			mut clauses := n.clauses.clone()
			clauses[0] = cx.ProgramForClause{
				...n.clauses[0]
				source: cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
					name: for_inline_src_name
					pos:  call.pos()
				}))
			}
			return cx.ProgramNode(cx.ProgramForComp{
				...n
				clauses: clauses
			})
		}
		cx.ProgramDirective {
			if n.slots().len == 1 && n.slots()[0].value is cx.ProgramForComp {
				mut slots := n.slots().clone()
				slots[0] = cx.ProgramSlot{
					...n.slots()[0]
					value: fcomp_reader_bound(n.slots()[0].value)
				}
				return cx.ProgramNode(cx.program_directive(cx.ProgramDirectiveFields{
					...n.fields()
					slots: slots
				}))
			}
		}
		cx.ProgramCall {
			if n.args().len == 1 {
				mut args := n.args().clone()
				args[0] = fcomp_reader_bound(n.args()[0])
				return cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
					...n.fields()
					args: args
				}))
			}
		}
		else {}
	}
	return n
}

// stream_reader_call: N reads a combinator chain written in place as its one
// reader on the walker (eval_call: [$count CHAIN], a [$NS:join CHAIN sep] that
// forwards to the streamed join, an [$NS:upper] / [$NS:lower] over such a join).
// The shape only: a callee that turns out not to stream is the walker's
// ordinary call of the same arguments.
// stream_alt compiles the stream reader call N as plain calls (CN.alt, for
// native code's gen_ljoin: https://github.com/cx-home/cx-private/issues/2121):
// the names and slots it adds are kept when it compiles (its lambdas' bodies
// read them), this context is as it was when it does not (nil)
fn (mut c CCtx) stream_alt(n cx.ProgramCall) &CN {
	if !c.ok {
		return unsafe { nil }
	}
	saved := c.names.clone()
	refs0 := c.refs.clone()
	frees0 := c.frees.clone()
	lslots0 := c.loop_slots.clone()
	nslots0 := c.nslots
	was := c.in_loop
	c.no_stream = true
	a := c.node(cx.ProgramNode(n))
	c.no_stream = false
	c.in_loop = was
	c.names = saved.clone()
	c.loop_slots = lslots0
	if c.ok && !isnil(a) {
		return a
	}
	c.ok = true
	c.refs = refs0.clone()
	c.frees = frees0.clone()
	c.nslots = nslots0
	return unsafe { nil }
}

fn (c &CCtx) stream_reader_call(n cx.ProgramCall) bool {
	if n.path().len > 0 || n.fallible() || n.must_succeed() || !n.explicit_call() || n.name in c.names
		|| !n.arg_labels().all(it == '') {
		return false
	}
	if !isnil(c.ds) && n.name in c.ds.bindings {
		return false
	}
	if n.name == 'count' {
		return n.args().len == 1 && iter_src_owned(n.args()[0])
			&& (isnil(c.ds) || n.name !in c.ds.closures) && c.stream_chain_walkable(n)
	}
	if n.name.contains(':') && n.name.ends_with(':join') {
		return n.args().len == 2 && iter_src_owned(n.args()[0]) && c.stream_chain_walkable(n)
	}
	if n.name.contains(':') && (n.name.ends_with(':upper') || n.name.ends_with(':lower'))
		&& n.args().len == 1 {
		a := n.args()[0]
		if a is cx.ProgramCall {
			return c.stream_reader_call(a) && a.name.ends_with(':join')
		}
	}
	return false
}

// stream_chain_walkable: the reader N, handed to the walker from this compiled
// body (stream_reader_call), calls no def of this module by its bare name and
// runs no [par] — the walker's evaluation inside the compiled run resolves
// neither (a [par] map's sibling def: E_NO_CALLABLE), and a failed evaluation
// is a bail whose rerun walks a single-use source the reader already trimmed
// (CXER0105; k-nucleotide's main-lines join over its [par] reports)
fn (c &CCtx) stream_chain_walkable(n cx.ProgramCall) bool {
	mut w := FreeNameWalk{
		names:       map[string]bool{}
		track_heads: true
	}
	w.node(cx.ProgramNode(n))
	if w.capture_all {
		return false
	}
	for h, _ in w.heads {
		if !h.contains(':') && !isnil(c.ds) && (h in c.ds.closures || h in c.ds.bindings) {
			return false
		}
	}
	return !program_tree_has_par(cx.ProgramNode(n))
}

// program_tree_has_par: a [par] clause anywhere in N's directives
fn program_tree_has_par(n cx.ProgramNode) bool {
	match n {
		cx.ProgramDirective {
			for slot in n.slots() {
				v := slot.value
				if v is cx.ProgramLiteral && v.kind == .cx_element && v.name() == 'par' {
					return true
				}
				if program_tree_has_par(v) {
					return true
				}
			}
		}
		cx.ProgramCall {
			for a in n.args() {
				if program_tree_has_par(a) {
					return true
				}
			}
		}
		cx.ProgramLiteral {
			for it in n.items() {
				if program_tree_has_par(it) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

// fcomp_holes: N (a comprehension over columnar data, or the [?to-array] /
// [?to-sequence] / [?to-map] of one) as an .fcomp node — the names it reads
// that this body binds (FreeNameWalk's candidates found in CCtx.names) are
// its holes, each a .local kid bound around the interpreter's evaluation of
// N as exec_wlit binds a literal's; every other name (a module const, a def,
// the comprehension's own binders) resolves in the run's env as the
// walker's does. none when the walk cannot bound N's reads (a cx-stdlib/cx
// data-as-code member: capture_all).
fn (mut c CCtx) fcomp_holes(n cx.ProgramNode) ?&CN {
	mut w := FreeNameWalk{
		names:       map[string]bool{}
		track_heads: true
	}
	w.node(n)
	if w.capture_all {
		return none
	}
	// a comprehension that makes an effect call (a row printer's
	// [$env:write-line …]) is no columnar pass's: handed over, the walker
	// would run it and native code name it a fall; it stays the compiled
	// tree's, which native code walks (gen_for: an opaque answer's items
	// through the 'oseq' site). The calls of a reader written in place
	// ([in $r [$csv:rows [$io:open [$nth [$env:argv] 2] "r"]]]) are its
	// source's, evaluated once before the walk as the walker evaluates a
	// generator's source (eval_for_comp_inline_reader), not the loop's: they
	// do not keep the load from the columnar engine (cx-core-code#307: the
	// pivots programs' loads were walked a row at a time natively, a boxed
	// record per row, and the column verbs read them on their boxed path —
	// 100x the interpreter's time, 1000x its memory)
	mut hw := FreeNameWalk{
		names:       map[string]bool{}
		track_heads: true
	}
	hw.node(fcomp_reader_bound(n))
	if c.col_heads_act(hw.heads) {
		return none
	}
	mut cand := w.names.keys()
	cand.sort()
	mut keys := []string{}
	mut slots := []int{}
	mut kids := []&CN{}
	for nm in cand {
		if nm in keys {
			continue
		}
		sl := c.names[nm] or { continue }
		c.refs[nm] = true
		keys << nm
		slots << sl
		kids << &CN{
			k:    .local
			slot: sl
		}
	}
	return &CN{
		k:     .fcomp
		slots: slots
		kids:  kids
		c:     &CNCold{
			asts: [n]
			keys: keys
		}
	}
}

// exec_fcomp runs an .fcomp node: its holes' values bound, the interpreter's
// own evaluation of the comprehension (eval_node: the fused passes and their
// kernels, or the walker's loop when they decline), the names put back. The
// reader's pulls are the comprehension's effects: the compiled run's guard is
// lifted for it, as an effect site lifts it. An error the evaluation raises
// leaves the call to the walker (a bail).
@[noinline]
fn (mut r CRun) exec_fcomp(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut vals := []cx.Node{cap: n.c.keys.len}
	for kd in n.kids {
		kv, kc := r.exec(kd, mut env)
		if kc != .val {
			return kv, kc
		}
		vals << kv
	}
	v := fcomp_eval_keep(n.c.asts[0], n.c.keys, vals, n.c.klet, mut env) or {
		return cx.Node{}, CCtl.bail
	}
	return v, CCtl.val
}

// fcomp_eval binds KEYS to VALS in ENV around the interpreter's evaluation of
// AST, the compiled run's guard lifted (exec_fcomp, the native 'fcomp' site)
fn fcomp_eval(ast cx.ProgramNode, keys []string, vals []cx.Node, mut env MatchEnv) !cx.Node {
	mut saves := []BindSave{cap: keys.len}
	for i, k in keys {
		saves << env.bind_save(k)
		env.bind_set(k, vals[i])
	}
	g := C.cx_crun_guard()
	// Rule G (https://github.com/cx-home/cx-core-code/issues/433): no lift
	// while an effectful run is open — a step value the comprehension calls
	// would act in that run unlogged
	crun_lift_unlogged()
	v := eval_node(ast, mut env) or {
		C.cx_crun_set_guard(g)
		for i, k in keys {
			env.bind_restore(k, saves[i])
		}
		return err
	}
	C.cx_crun_set_guard(g)
	for i, k in keys {
		env.bind_restore(k, saves[i])
	}
	return v
}

@[noinline]
fn (mut r CRun) exec_str(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	// the pieces into one buffer, each hole rendered as eval_str
	// renders it; a secret hole (the taint is the walker's), an
	// absence, an err or a non-scalar hole (the walker's refusal) bails
	mut buf := []u8{cap: 64}
	mut hi := 0
	mut kb := scrub_alloc_now()
	for i, kd in n.c.kinds {
		if kd == 'lit' {
			piece := n.c.keys[i]
			unsafe { buf.push_many(piece.str, piece.len) }
			continue
		}
		if hi > 0 {
			// the holes before are text in the buffer (cx-private#2017)
			kb = kid_scrub_after(kb)
		}
		v, cv := r.exec(n.kids[hi], mut env)
		hi++
		if cv != .val {
			return v, cv
		}
		if is_absence_node(v) || (v.is_element() && is_err_value(v)) {
			return cx.Node{}, CCtl.bail
		}
		if _ := secret_consume(v) {
			return cx.Node{}, CCtl.bail
		}
		// an int hole writes its decimal text straight into the
		// buffer, as eval_str does (cx-examples#302: sql-roundtrips'
		// `[?str "visit {$i}"]` built and copied a piece per item)
		if v.is_scalar_node() {
			sv := v.scalar_node()
			if sv.data_type == cx.ScalarType.int_type && sv.value.is_int() {
				str_push_i64(mut buf, sv.value.int_value())
				continue
			}
		}
		piece := render_str_hole_value(v) or { return cx.Node{}, CCtl.bail }
		unsafe { buf.push_many(piece.str, piece.len) }
	}
	// the buffer handed over as the string, as eval_str hands it
	return cx.mk_string(str_of_buf(mut buf)), CCtl.val
}

// the zip and the counted combinators (take, drop, chunks); map_par, fn_val and
// call_l dispatch from exec_node itself
@[noinline]
fn (mut r CRun) exec_iter(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.name == 'zip' {
		// every source a materialized plain collection (a lazy
		// IteratorNode, an absence or an err bails: the walker's
		// demand-driven zip and its own refusals stay the walker's);
		// then the walker's n-ary stepper over the walker's wraps,
		// forced here — the tuples are the walker's byte for byte
		mut wrapped := []cx.Node{cap: n.kids.len}
		for k in n.kids {
			sv, sc := r.exec(k, mut env)
			if sc != .val {
				return sv, sc
			}
			if sv.is_iterator_node() || is_absence_node(sv) || is_err_value(sv) {
				return cx.Node{}, CCtl.bail
			}
			for_plain_items(sv) or { return cx.Node{}, CCtl.bail }
			wrapped << iter_wrap_source(sv, mut env)
		}
		it := mk_lazy_iterator(.iter_zip, wrapped)
		res := force_lazy_result(it, mut env)
		if !res.is_element() || is_err_value(res) || res.element_head().name != seq_marker_name {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	// the count: a plain int, non-negative (chunks: positive);
	// anything else — an err, a bigint, a float, a negative — bails,
	// and the walker answers its own refusal or the err itself
	cv, cc := r.exec(n.kids[0], mut env)
	if cc != .val {
		return cv, cc
	}
	if !cv.is_scalar_node() || cv.scalar_kind() != .int_type {
		return cx.Node{}, CCtl.bail
	}
	cnt := scalar_int(cv) or { return cx.Node{}, CCtl.bail }
	if cnt < 0 || (n.name == 'chunks' && cnt == 0) {
		return cx.Node{}, CCtl.bail
	}
	// the source: a materialized plain collection only — a lazy
	// IteratorNode (an open range, a combinator chain) bails, so
	// the walker's bounded pull over it stays the walker's
	sv, sc := r.exec(n.kids[1], mut env)
	if sc != .val {
		return sv, sc
	}
	if n.name == 'drop' && sv.is_iterator_node() {
		return r.drop_lazy_value(n, sv, cnt, mut env)
	}
	if sv.is_iterator_node() || is_absence_node(sv) {
		return cx.Node{}, CCtl.bail
	}
	for_plain_items(sv) or { return cx.Node{}, CCtl.bail }
	// the walker's own combinator over the walker's own wrap, forced
	// here (a materialized source is finite): the items are the
	// walker's byte for byte, the answer a plain sequence
	kind := match n.name {
		'take' { cx.IteratorSourceKind.iter_take }
		'drop' { cx.IteratorSourceKind.iter_drop }
		else { cx.IteratorSourceKind.iter_chunks }
	}
	it := mk_lazy_iterator(kind, [iter_wrap_source(sv, mut env), cx.mk_int(cnt)])
	res := force_lazy_result(it, mut env)
	if !res.is_element() || is_err_value(res) || res.element_head().name != seq_marker_name {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// drop_lazy_value is a compiled [?drop N S] over a lazy iterator (cx-private#2046,
// k-nucleotide's dna: `[?drop 1 [?drop-while $lines …]]` over the input's
// lines, a single-use iterator the forced form above cannot read): what
// eval_drop_directive answers — the walker's lazy drop over the wrapped
// source, the skip made at pull time, never forced. A source written in place
// as a combinator (a lazy [?map] / [?take-while] / [?drop-while] or another
// [?drop]: a fresh iterator this drop is the one reader of) is owned, as
// collect_positional_sources owns it, so it trims as it is read.
@[noinline]
fn (mut r CRun) drop_lazy_value(n &CN, sv cx.Node, cnt i64, mut env MatchEnv) (cx.Node, CCtl) {
	if isnil(env.state) {
		return cx.Node{}, CCtl.bail
	}
	sk := n.kids[1]
	if !isnil(sk) && sk.k == .iter_ && sk.name in ['map_lazy', 'drop'] {
		iter_own(sv)
	}
	return mk_lazy_iterator(.iter_drop, [iter_wrap_source(sv, mut env), cx.mk_int(cnt)]), CCtl.val
}

@[noinline]
// CPathHit is a one-name path read's inline cache entry (CN.phit): a MapShape
// and the name's position among its keys. Immutable once built.
@[heap]
struct CPathHit {
	shape &cx.MapShape = unsafe { nil }
	idx   int
}

// crun_phit_cap — the CPathHit records one path site builds before it stops
// caching: a site that reads maps of many shapes scans every time, as before.
const crun_phit_cap = u8(8)

__global (
	// crun_shapes (cx-examples#249): the MapShape of every map literal's key
	// list, by the list — every literal site with the same plain string keys
	// shares ONE shape, so a path read that meets records from several sites
	// (n-body's `$a.x` after a pull wrote the array with two literals and a
	// step with a third) stays on one cache entry. Built once per key list
	// under crun_shapes_mu; a shape is immutable.
	crun_shapes = map[string]&cx.MapShape{}
)

// crun_shapes_mu serializes crun_shapes (built at module init, as lazy_def_mu).
const crun_shapes_mu = sync.new_mutex()

// crun_literal_shape answers the shared MapShape of map literal `n`'s keys, or
// nil when they make none: fewer than two keys, a key of another kind than a
// plain string (a typed or compound key), or one key twice (mk_map_shape).
fn crun_literal_shape(n &CN) &cx.MapShape {
	if n.kids.len < 2 || n.c.keys.len != n.kids.len || n.c.kinds.len != n.kids.len {
		return unsafe { nil }
	}
	for k in n.c.kinds {
		if k != '' && k != 'string' {
			return unsafe { nil }
		}
	}
	return crun_keys_shape(n.c.keys)
}

// crun_keys_shape answers the shared MapShape of a plain string key list (the
// one crun_literal_shape gives a map literal of those keys), or nil when the
// list makes none (fewer than two keys, one key twice). The native tier's
// record answer is built over it too (from_native, cx-core-code#341), so a
// record a native unit built and one the compiled tree built meet a field
// site's cache (CN.phit, CRun.fexpr) as the same shape.
fn crun_keys_shape(keys []string) &cx.MapShape {
	if keys.len < 2 {
		return unsafe { nil }
	}
	id := keys.join('\x00')
	mut mu := crun_shapes_mu
	mu.lock()
	defer {
		mu.unlock()
	}
	if sh := crun_shapes[id] {
		return sh
	}
	sh := cx.mk_map_shape_strings(keys) or { return unsafe { nil } }
	crun_shapes[id] = sh
	return sh
}

// exec_map_lit builds a map literal's value. cx-examples#249: a literal of
// plain string keys builds a shape-shared map (cx-private#1925) over the
// literal's shared MapShape — its values in one array, the keys held once per
// key list — where it built a MapEntry (key kind, key image, value) per key per
// evaluation: n-body builds 25 seven-key records a step, and its record reads
// and builds were a third of its interpreted samples. A value carrying a
// function value or a compound key (whose bits mk_shaped_map does not carry)
// makes the plain map from the values already evaluated.
fn (mut r CRun) exec_map_lit(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if !n.mshape_no {
		mut sh := n.mshape
		if isnil(sh) {
			sh = crun_literal_shape(n)
			unsafe {
				mut m := &CN(n)
				if isnil(sh) {
					m.mshape_no = true
				} else {
					$if vgc_concurrent ? {
						vgc_wb_store(voidptr(&m.mshape))
					}
					C.atomic_store_ptr(voidptr(&m.mshape), voidptr(sh))
					$if vgc_concurrent ? {
						vgc_wb_store(voidptr(&m.mshape))
					}
				}
			}
		}
		if !isnil(sh) && sh.keys.len == n.kids.len {
			// cx-examples#249: the record and its values are ONE block
			// (mk_shaped_map_block, csv:rows' form), each value written in
			// place behind the collector's barrier — the values array and the
			// ShapedMap were two allocations, and each value went through
			// V's checked array.set and its memmove (n-body: about a ninth of
			// its record builds' samples, prof-048)
			mut m := rec_block(sh)
			vp := m.block_vals()
			mut plain := false
			mut kb := scrub_alloc_now()
			for i, k in n.kids {
				if i > 0 {
					kb = kid_scrub_after(kb)
				}
				v, cv := r.exec(k, mut env)
				if cv != .val {
					return v, cv
				}
				w := bare_collection_item_string(n.c.asts[i], v)
				if w.flags & (cx.node_flag_has_fn | cx.node_flag_compound) != 0 {
					plain = true
				}
				$if vgc_concurrent ? {
					vgc_wb_store_into(voidptr(vp))
				}
				unsafe {
					vp[i] = w
				}
			}
			if !plain {
				// the record slice: this thread's newest record
				g_rec_fresh = voidptr(m)
				return cx.mk_shaped_map_node(m), CCtl.val
			}
			mut pentries := []cx.MapEntry{cap: n.kids.len}
			for i in 0 .. n.kids.len {
				pentries << cx.mk_entry_kind(n.c.kinds[i], n.c.keys[i], unsafe { vp[i] })
			}
			return cx.mk_map(pentries), CCtl.val
		}
	}
	mut entries := []cx.MapEntry{cap: n.kids.len}
	mut kb := scrub_alloc_now()
	for i, k in n.kids {
		if i > 0 {
			kb = kid_scrub_after(kb)
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		entries << cx.mk_entry_kind(n.c.kinds[i], n.c.keys[i],
			bare_collection_item_string(n.c.asts[i], v))
	}
	return cx.mk_map(entries), CCtl.val
}

// a binary operator over two scalars past the int and float lanes exec_node
// answers inline: eq/ne of other kinds, int division, bigints, mixed lanes
@[noinline]
fn (mut r CRun) exec_op_rest(n &CN, a cx.Node, b cx.Node) (cx.Node, CCtl) {
	if n.op == .eq || n.op == .ne {
		if eq := compiled_scalar_eq(a.scalar_node(), b.scalar_node()) {
			return cx.mk_bool(if n.op == .eq { eq } else { !eq }), CCtl.val
		}
		if a.scalar_kind() == .string_type && b.scalar_kind() == .string_type {
			// two strings: eval_operator_element's answer (no meta,
			// secret or err operand reaches it as a scalar) — nodes_equal
			eq := nodes_equal(a, b)
			return cx.mk_bool(if n.op == .eq { eq } else { !eq }), CCtl.val
		}
		return compiled_operator(n.name, [a, b])
	}
	if n.op == .div {
		// two ints: the quotient when exact, else the f64 true
		// division ('/' in eval_operator_element's int lane)
		sa := a.scalar_node()
		sb := b.scalar_node()
		if sa.data_type == cx.ScalarType.int_type && sb.data_type == cx.ScalarType.int_type
			&& sa.value.is_int() && sb.value.is_int() {
			x := sa.value.int_value()
			y := sb.value.int_value()
			if y == 0 || (x == eval_i64_min && y == -1) {
				return cx.Node{}, CCtl.bail
			}
			if x % y == 0 {
				return cx.mk_int(x / y), CCtl.val
			}
			return cx.mk_float(f64(x) / f64(y)), CCtl.val
		}
	}
	if a.skind == .bigint_type || b.skind == .bigint_type {
		if res := compiled_big_op(n, a, b) {
			return res, CCtl.val
		}
	}
	if res := int_pair_fast_op(n.name, a.scalar_node(), b.scalar_node()) {
		if res.is_element() {
			// an overflow / zero-divisor refusal: the walker words it
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	// every other pair (bigint, decimal, mixed lanes, strings):
	// the walker's own operator over the two values
	return compiled_operator(n.name, [a, b])
}

// slot_set stores V in the run's slot S — a [?let] binding, a [?loop]'s
// binding at its start and at each [continue] (cx-examples#249). The indexed
// store `r.slots[s] = v` compiled to the generic `array.set` call: its bounds
// check, its barrier and a `vmemcpy` of the element's size through libc —
// array_set and memmove were 9.5 % of mandelbrot's interpreted samples, every
// step of its inner loop storing five slots. This is the same three steps in
// place: the bounds check, the collector's store barrier into the slots'
// heap buffer exactly as array.set calls it (the store is a pointer-bearing
// element into a buffer the concurrent mark may already have traced), then
// the element written as one struct assignment.
@[inline]
fn (mut r CRun) slot_set(s int, v cx.Node) {
	if s < 0 || s >= r.slots.len {
		panic('compiled run: slot ${s} out of range (${r.slots.len} slots)')
	}
	$if vgc_concurrent ? {
		vgc_wb_store_into(r.slots.data)
	}
	unsafe {
		mut p := &cx.Node(r.slots.data)
		p[s] = v
	}
}

// crun_float_payload reads a float scalar's f64 off its payload, for a node
// whose skind the caller has read as float_type: a float_type scalar rides
// u.f (scalar_type_payload_kind), as an int_type one rides u.i — the int lane
// reads it the same way. float_value()'s checked call (its kind test, then
// the read) was a ninth of mandelbrot's interpreted samples (cx-examples#249).
@[inline]
fn crun_float_payload(a cx.Node) f64 {
	return unsafe { *(&f64(voidptr(&a.u))) }
}

// crun_str_held_flags: a string-carried scalar whose payload is not its text
// in `s` — a bigint's limbs, a decimal's DecFix, a bytes value's octets or
// parts (cx-core-data ast.v). A string_type or atom_type scalar carries none
// of them; the string arm of exec_node refuses a pair that does.
const crun_str_held_flags = cx.node_flag_big | cx.node_flag_dec | cx.node_flag_oct | cx.node_flag_parts

// crun_str_payload reads a string-carried scalar's text off its payload, for
// a node whose skind the caller has read as string_type or atom_type and
// whose flags hold none of crun_str_held_flags: such a scalar rides u.s
// (scalar_type_payload_kind), the string at the union's offset 0.
@[inline]
fn crun_str_payload(a cx.Node) string {
	return unsafe { *(&string(voidptr(&a.u))) }
}

// cn_fx_ok reports whether an `op` node is a float-operand form CRun.fexpr
// reads (cx-examples#249): + - * over two to eight operands or a binary /,
// each operand a literal, a slot, a one-name plain field of a slot
// (`$v.f`, its site's CPathHit) or such an op. Nothing else is.
fn cn_fx_ok(n &CN) bool {
	if n.k != .op || n.kids.len < 2 || n.kids.len > 8 {
		return false
	}
	if !(n.op in [.add, .sub, .mul] || (n.op == .div && n.kids.len == 2)) {
		return false
	}
	for k in n.kids {
		ok := match k.k {
			.lit, .local { true }
			.path { k.kids.len == 1 && k.kids[0].k == .local && k.steps.len == 1
				&& k.steps[0].name_kind == '' }
			.op { cn_fx_ok(k) }
			else { false }
		}
		if !ok {
			return false
		}
	}
	return true
}

// fexpr is a float-operand op's answer (cn_fx_ok) when every operand is a
// float: each read inline — a literal's or slot's payload, a field of a slot
// holding a shaped map of the shape its site cached (exec_path's own hit: the
// value at that position), a nested such op — and folded as exec_node's
// binary float lane and exec_nary's all-float lane fold them (the same
// identities, the same order), so the answer is the bits those give. Anything
// else answers FxSt.miss or FxSt.decline (below): the caller evaluates the op as
// before, its operands pure reads, and exec_path caches the shape it meets.
fn (r &CRun) fexpr(n &CN) (f64, FxSt) {
	mut acc := 0.0
	// a product written as an operand of + / - is fused into that step
	// (fused_arith.v): pa * pb the first operand's own factors while it is
	// pending (on), fused with the next operand
	fusing := n.op == .add || n.op == .sub
	mut on := false
	mut pa := 0.0
	mut pb := 0.0
	for i, k in n.kids {
		if fusing && cn_product(k) {
			a, b, st := r.fexpr_product(k)
			if st != FxSt.ok {
				return 0.0, st
			}
			if i == 0 {
				acc = a * b
				pa = a
				pb = b
				on = true
				continue
			}
			acc = if n.op == .sub { fused_mul_add(-a, b, acc) } else { fused_mul_add(a, b, acc) }
			on = false
			continue
		}
		x, st := r.fexpr_kid(k)
		if st != FxSt.ok {
			return 0.0, st
		}
		if i == 0 {
			// from the first operand: no identity add
			acc = x
			continue
		}
		if on {
			acc = if n.op == .sub { fused_mul_add(pa, pb, -x) } else { fused_mul_add(pa, pb, x) }
			on = false
			continue
		}
		match n.op {
			.add { acc += x }
			.sub { acc -= x }
			.mul { acc *= x }
			.div {
				if x == 0 {
					return 0.0, FxSt.miss
				}
				acc /= x
			}
			else { return 0.0, FxSt.decline }
		}
	}
	return acc, FxSt.ok
}

// fexpr_kid reads one operand of fexpr's op: a float literal's or slot's
// payload, a field of a slot's shaped map, a nested op's own answer.
fn (r &CRun) fexpr_kid(k &CN) (f64, FxSt) {
	match k.k {
		.lit {
			if k.v.nkind != .scalar_node || k.v.skind != .float_type {
				return 0.0, FxSt.decline
			}
			return crun_float_payload(k.v), FxSt.ok
		}
		.local {
			v := r.slots[k.slot]
			if v.nkind != .scalar_node || v.skind != .float_type {
				return 0.0, FxSt.decline
			}
			return crun_float_payload(v), FxSt.ok
		}
		.path {
			b := r.slots[k.kids[0].slot]
			if !b.map_is_shaped() {
				return 0.0, FxSt.miss
			}
			h := unsafe { &CPathHit(C.atomic_load_ptr(voidptr(&k.phit))) }
			if isnil(h) || voidptr(h.shape) != voidptr(b.map_shape_or_nil()) {
				return 0.0, FxSt.miss
			}
			// by pointer, as the hit in exec_path reads it (cx-core-code#341)
			v := unsafe { b.shaped_map().block_vals()[h.idx] }
			if v.nkind != .scalar_node || v.skind != .float_type {
				return 0.0, FxSt.decline
			}
			return crun_float_payload(v), FxSt.ok
		}
		.op {
			return r.fexpr(k)
		}
		else {
			return 0.0, FxSt.decline
		}
	}
}

// fexpr_product reads a product operand's fused factors: the prefix folded
// from its first factor, the last factor as it is (fused_arith.v).
fn (r &CRun) fexpr_product(k &CN) (f64, f64, FxSt) {
	mut a := 0.0
	for i := 0; i < k.kids.len - 1; i++ {
		x, st := r.fexpr_kid(k.kids[i])
		if st != FxSt.ok {
			return 0.0, 0.0, st
		}
		a = if i == 0 { x } else { a * x }
	}
	b, st := r.fexpr_kid(k.kids[k.kids.len - 1])
	if st != FxSt.ok {
		return 0.0, 0.0, st
	}
	return a, b, FxSt.ok
}

// fexpr's answers: FxSt.ok, the fold's value; FxSt.miss, this run only (a field
// site that has not cached the record's shape — exec_path caches it —, a base
// that is not a shaped map, or a / by zero); FxSt.decline, an operand that is
// not a float (an int counter, an int field): the op stops asking (CN.fx 2), so an int
// operation pays one failed read, not one a run (spectral-norm's [+ $i $j])
enum FxSt as u8 {
	ok
	miss
	decline
}

@[noinline]
fn (mut r CRun) exec_loop(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.ru_loop {
		// a run of the loop starts from values others may hold
		r.ru_blk = unsafe { nil }
		r.kf_key = unsafe { nil }
		r.kf_node = cx.Node{}
		r.ru_own = unsafe { nil }
		if !isnil(g_ru_arg) && n.c.ru_s >= 0 && !isnil(r.cd) && g_ru_arg_cd == voidptr(r.cd)
			&& voidptr(r.cd.root) == voidptr(n) {
			r.ru_own = r.ru_arg_own(n)
		}
	}
	for i, s in n.slots {
		v, cv := r.exec(n.kids[i], mut env)
		if cv != .val {
			return v, cv
		}
		r.slot_set(s, v)
	}
	body := n.kids[n.kids.len - 1]
	for {
		if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
			&& timeout_cancel_pending(env))
			|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
			return cx.Node{}, CCtl.bail
		}
		v, cv := r.exec(body, mut env)
		match cv {
			.tail {
				return cx.Node{}, CCtl.bail
			}
			.brk {
				if n.ru_loop && !isnil(r.ru_blk) {
					r.ru_spare_put(n, v)
				}
				if !isnil(r.ru_own) {
					if (v.is_int() || v.is_float() || v.is_bool()) && isnil(r.cap) && !r.hosted
						&& voidptr(r.cd.root) == voidptr(n) {
						g_ru_arg_dead = r.ru_own
					}
					r.ru_own = unsafe { nil }
				}
				return v, CCtl.val
			}
			.cont {
				if r.conts.len == 0 {
					continue
				}
				if r.conts.len != n.slots.len {
					return cx.Node{}, CCtl.bail
				}
				for i, s in n.slots {
					r.slot_set(s, r.conts[i])
				}
				r.conts.clear()
			}
			.val {
				// a loop body must end in [break] / [continue] — the
				// walker refuses it by name
				return cx.Node{}, CCtl.bail
			}
			.bail {
				return v, cv
			}
		}
	}
	return cx.Node{}, CCtl.bail
}

@[noinline]
fn (mut r CRun) exec_cont(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if !isnil(n.c.ru) {
		return r.exec_cont_ru(n, mut env)
	}
	if n.slots.len > 0 {
		// cx-examples#23: every value first (they read the old
		// bindings), then the loop's slots in place; the loop sees no
		// r.conts and runs its body again
		mut tmp := [8]cx.Node{}
		for i, k in n.kids {
			v, cv := r.exec(k, mut env)
			if cv != .val {
				return v, cv
			}
			if v.is_element() && !crun_carrier_is_array(v) {
				return cx.Node{}, CCtl.bail
			}
			tmp[i] = v
		}
		for i, s in n.slots {
			r.slot_set(s, tmp[i])
		}
		return cx.Node{}, CCtl.cont
	}
	mut vals := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if v.is_element() && !crun_carrier_is_array(v) {
			return cx.Node{}, CCtl.bail
		}
		vals << v
	}
	r.conts = vals
	return cx.Node{}, CCtl.cont
}

// name_shadowed reports whether a call of `name` in this run must leave the builtin
// or native for something else of the name (the run bails): a def of the name in
// the scope, or a binding of it — in the capture, the hosted frame or the scope —
// that a call would apply (a closure, a partial, a def's value) or that is an
// err. A binding that holds a plain value (an int, a string, a record) does not
// capture the call: the walker calls past it, to the def or builtin of the name
// (eval_call_dispatch; code.md §6.1, program-shadow-007), so the run calls
// the builtin as the walker does (cx-private#1923: a worker def's parameter
// `$first` sent every `[$first …]` of its [?reduce] step to the walker).
fn (r &CRun) name_shadowed(name string, env MatchEnv) bool {
	if g_bok_probe {
		g_bok_checks++
	}
	if !isnil(r.ds) && name in r.ds.closures {
		return true
	}
	// `name in m` before the read: `if v := m[name]` builds an error value at
	// every miss (the usual answer here), an allocation a call of the check
	if !isnil(r.cap) && name in *r.cap {
		if crun_binding_calls(unsafe { (*r.cap)[name] }, env) {
			return true
		}
	}
	if r.hosted {
		pbv := env.bind_ptr(name)
		if pbv != unsafe { nil } && crun_binding_calls(unsafe { *pbv }, env) {
			return true
		}
	}
	if !isnil(r.ds) && name in r.ds.bindings {
		if crun_binding_calls(unsafe { r.ds.bindings[name] }, env) {
			return true
		}
	}
	return false
}

// crun_binding_calls: a binding a call of its name would apply, or an err (the
// walker answers an err binding's err for an empty explicit call; the run
// leaves every err binding to it).
fn crun_binding_calls(v cx.Node, env MatchEnv) bool {
	if v.is_element() && is_err_value(v) {
		return true
	}
	if _ := resolve_closure(v, env) {
		return true
	}
	return false
}

@[noinline]
fn (mut r CRun) exec_call_b(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	// a def or binding of the builtin's name registered after this
	// body compiled (a module def shadowing a builtin calls itself)
	bit := if n.bidx > 0 { u64(1) << u64(n.bidx - 1) } else { u64(0) }
	if bit == 0 || r.bok & bit == 0 {
		if r.name_shadowed(n.name, env) {
			return cx.Node{}, CCtl.bail
		}
		r.bok |= bit
	}
	if n.op == .b_count && n.kids.len == 1 && n.kids[0].k == .for_
		&& for_countable(n.kids[0].fr) {
		// cx-examples#249: $count of a comprehension counts its yields as
		// they are made, holding none — what $count reads of the shaped
		// answer (its items, an empty yield dropped) without building it
		// (k-nucleotide's five counts kept 1.97M matching windows, 86 MB,
		// until each count ended). A yield whose count is not its own
		// one item (a sequence, an err) bails, as the builtin would.
		prev_cfd := r.cfd
		prev_n := r.count_n
		r.cfd = r.fdepth + 1
		r.count_n = 0
		_, fc, _ := r.exec_for_x(n.kids[0].fr, false, mut env)
		cn := r.count_n
		r.cfd = prev_cfd
		r.count_n = prev_n
		if fc != .val {
			return cx.Node{}, fc
		}
		return cx.mk_int(cn), CCtl.val
	}
	if n.op == .b_first && n.kids.len == 1 && n.kids[0].k == .for_ {
		// $first of a comprehension: its first item, read off the run
		// (exec_for_x), or $first of the shaped answer
		fv, fc, got := r.exec_for_x(n.kids[0].fr, true, mut env)
		if fc != .val {
			return fv, fc
		}
		res := if got { fv } else { invoke_builtin('first', [fv]) or {
				return cx.Node{}, CCtl.bail
			} }
		if res.is_element() {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	if n.op == .b_count && n.kids.len == 1 {
		// cx-core-code#297 fix 3: `[$count X]` of an array node is its item
		// count — count_items' own answer for one (not a shaped list, an
		// iterator, a document or an element) — read on the call, without
		// the builtin's heap argument array and invoke_builtin's walk of the
		// names (a fannkuch-redux worker counted at every flip and rotation);
		// every other value takes the builtin below
		a, ca := r.exec(n.kids[0], mut env)
		if ca != .val {
			return a, ca
		}
		if a.is_array_node() {
			if g_jsl_probe {
				g_cnt_lane++
			}
			return cx.mk_int(i64(a.array_items().len)), CCtl.val
		}
		res := invoke_builtin('count', [a]) or { return cx.Node{}, CCtl.bail }
		if res.is_element() {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	if n.op == .b_mod && n.kids.len == 2 {
		// cx-private#1836: `[% a b]` of two ints answers here (the mod
		// builtin's int lane: the dividend's sign, MIN % -1 = 0); a
		// zero divisor and every other pair take the builtin
		a, ca := r.exec(n.kids[0], mut env)
		if ca != .val {
			return a, ca
		}
		b, cb := r.exec(n.kids[1], mut env)
		if cb != .val {
			return b, cb
		}
		if a.is_scalar_node() && b.is_scalar_node() {
			sa := a.scalar_node()
			sb := b.scalar_node()
			if sa.data_type == cx.ScalarType.int_type && sb.data_type == cx.ScalarType.int_type
				&& sa.value.is_int() && sb.value.is_int() {
				y := sb.value.int_value()
				if y == -1 {
					return cx.mk_int(0), CCtl.val
				}
				if y != 0 {
					return cx.mk_int(sa.value.int_value() % y), CCtl.val
				}
			}
		}
		res := invoke_builtin('mod', [a, b]) or { return cx.Node{}, CCtl.bail }
		if res.is_element() {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	if n.op == .b_idiv || n.op == .b_sum {
		// idiv; and cx-core-data#83: $sum of one field of a shaped record list's records
		// folds the field's column (fused_project.v), the comprehension never built —
		// each in its own frame, through this one return (exec_node's frame is a
		// level of every compiled recursion; its conditions are exec_idiv_or_sum's)
		return r.exec_idiv_or_sum(n, mut env)
	}
	if n.op == .b_concat && n.kids.len <= 4 {
		return r.exec_concat_small(n, mut env)
	}
	if n.op == .b_string && n.kids.len == 1 {
		// cx-private#1836: `[$string X]` of an int or a string scalar
		// answers here — the string builtin's own answer for them
		// (xpath_string_value: the string itself, an int's decimal
		// text) without the argument array and the builtin match's
		// name compares; every other operand takes the builtin
		a, ca := r.exec(n.kids[0], mut env)
		if ca != .val {
			return a, ca
		}
		if a.is_scalar_node() {
			sa := a.scalar_node()
			if sa.data_type == cx.ScalarType.int_type && sa.value.is_int() {
				return cx.mk_string(sa.value.int_value().str()), CCtl.val
			}
			if sa.data_type == cx.ScalarType.string_type && sa.value.is_string() {
				return cx.mk_string(sa.value.string_value()), CCtl.val
			}
			// https://github.com/cx-home/cx-core-code/issues/412 P2: a float's
			// text too — the builtin's own answer (xpath_string_value: the
			// canonical renderer, one block) without the argument array and
			// the builtin match (the connector row's amount column)
			if sa.data_type == cx.ScalarType.float_type && sa.value.is_float() {
				return cx.mk_string(cx.scalar_value_str_public(sa.value)), CCtl.val
			}
		}
		res := invoke_builtin('string', [a]) or { return cx.Node{}, CCtl.bail }
		if res.is_element() {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	if n.kids.len == 2 && n.name == 'pow' {
		// cx-examples#249: `[$pow a k]` of an int base and a non-negative int
		// exponent answers the exact power here while it fits int64 — the pow
		// builtin's own int lane (math_exact_int_pow: math_checked_ipow) —
		// without the builtin's heap argument array (mandelbrot's
		// [$pow 2 [- 7 $k]], one a set pixel, ~56 B a call); every other pair
		// (a float, a negative exponent, a power past int64) takes the builtin
		a, ca := r.exec(n.kids[0], mut env)
		if ca != .val {
			return a, ca
		}
		b, cb := r.exec(n.kids[1], mut env)
		if cb != .val {
			return b, cb
		}
		if a.is_scalar_node() && b.is_scalar_node() {
			sa := a.scalar_node()
			sb := b.scalar_node()
			if sa.data_type == cx.ScalarType.int_type && sa.value.is_int()
				&& sb.data_type == cx.ScalarType.int_type && sb.value.is_int()
				&& sb.value.int_value() >= 0 {
				if p := math_checked_ipow(sa.value.int_value(), sb.value.int_value()) {
					return cx.mk_int(p), CCtl.val
				}
			}
		}
		res := invoke_builtin('pow', [a, b]) or { return cx.Node{}, CCtl.bail }
		if res.is_element() {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	if n.kids.len == 1 && n.kids[0].k == .for_ && (n.name == 'max' || n.name == 'min') && !r.discard
		&& !isnil(n.kids[0].fr) && n.kids[0].fr.yform == .sequence && n.kids[0].fr.oform == .sequence {
		// lever 5: the extreme of a comprehension, folded as it ran (fold_for)
		res, rc, done := r.fold_for(n, n.kids[0].fr, false, mut env)
		if done {
			return res, rc
		}
	}
	if n.kids.len == 1 && n.kids[0].k == .seq && n.kids[0].kids.len <= 8
		&& n.kids[0].c.kinds.len == 0 && (n.name == 'max' || n.name == 'min') {
		return r.exec_minmax_seq(n, mut env)
	}
	if n.kids.len == 2 && n.name == 'nth' {
		return r.exec_nth_frame(n, mut env)
	}
	mut args := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		args << v
	}
	if n.name == 'string-length' && args.any(is_err_value(it)) {
		// an err argument: the walker answers it (invoke_builtin would read the
		// err element's string value; cx-private#2047)
		return cx.Node{}, CCtl.bail
	}
	res := invoke_builtin(n.name, args) or { return cx.Node{}, CCtl.bail }
	// an item [$first] / [$last] / [$nth] reads out of a sequence is the
	// walker's answer when it is an element too (the first fabric link of a
	// connector binding, https://github.com/cx-home/cx-core-code/issues/413
	// P3); an err answer bails as every builtin's does
	if res.is_element() && (n.op != .b_range || is_err_value(res))
		&& (is_err_value(res) || !crun_seq_item_read(n.name, args)) {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// exec_nth_frame answers a compiled `[$nth s i]` as exec_call_b's general
// path does, with its two arguments in this frame instead of a heap array
// (https://github.com/cx-home/cx-core-code/issues/461: ~56 B a call, and the
// issue's fold reads two a put). The nth arm keeps nothing of `args`: it
// answers an item of args[0] (a Node copy) or an err.
@[noinline]
fn (mut r CRun) exec_nth_frame(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut buf := [2]cx.Node{}
	for i, k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
	}
	args := frame_nodes(unsafe { &buf[0] }, 2)
	res := invoke_builtin_arm_nth('nth', args) or { return cx.Node{}, CCtl.bail }
	if res.is_element() && (n.op != .b_range || is_err_value(res))
		&& (is_err_value(res) || !crun_seq_item_read('nth', args)) {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// crun_seq_item_read:[$first] / [$last] / [$nth] over a sequence or an array
// value — the item it answers is the walker's, an element too (exec_call_b)
fn crun_seq_item_read(name string, args []cx.Node) bool {
	if name !in ['first', 'last', 'nth'] || args.len == 0 {
		return false
	}
	a := args[0]
	return a.is_array_node() || (a.is_element() && a.element().name == seq_marker_name)
}

// exec_minmax_seq answers a compiled `[$max (a, b, …)]` / `[$min (…)]` over a
// sequence literal of at most eight items (no splice)
// (https://github.com/cx-home/cx-core-code/issues/297: every fannkuch-redux k=2
// tally's [$max ($even, $odd)] built the sequence — its items buffer and its
// element — and the builtin's argument array, three heap blocks per two
// permutations). Items that are all plain ints answer the extreme as the
// builtin does (the int winner, in its own kind) with nothing built; any
// other item answers what the builtin answers over the sequence exec_seq
// builds, made from the items already evaluated (none twice).
@[noinline]
fn (mut r CRun) exec_minmax_seq(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	sq := n.kids[0]
	is_max := n.name == 'max'
	mut vals := [8]cx.Node{}
	mut ints := sq.kids.len > 0
	mut best := i64(0)
	mut kb := scrub_alloc_now()
	for i, k in sq.kids {
		if i > 0 {
			// the items before are answers held here (exec_seq's reading)
			kb = kid_scrub_after(kb)
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		vals[i] = v
		if ints {
			if v.is_scalar_node() {
				sv := v.scalar_node()
				if sv.data_type == cx.ScalarType.int_type && sv.value.is_int() {
					x := sv.value.int_value()
					if i == 0 || (is_max && x > best) || (!is_max && x < best) {
						best = x
					}
					continue
				}
			}
			ints = false
		}
	}
	if ints {
		return cx.mk_int(best), CCtl.val
	}
	mut items := []cx.Node{cap: sq.kids.len}
	for i in 0 .. sq.kids.len {
		v := vals[i]
		ast := sq.c.asts[i]
		if is_absence_node(v) && !(ast is cx.ProgramLiteral && ast.kind == .sequence_lit) {
			continue
		}
		items << bare_collection_item_string(ast, v)
	}
	seq := cx.mk_element(cx.Element{
		name:  seq_marker_name
		attrs: unsafe { crun_no_attrs }
		items: items
	})
	res := invoke_builtin(n.name, [seq]) or { return cx.Node{}, CCtl.bail }
	if res.is_element() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

@[noinline]
fn (mut r CRun) exec_match(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	v, cv := r.exec(n.kids[0], mut env)
	if cv != .val {
		return v, cv
	}
	if is_err_value(v) || match_fastpath_off(env) {
		return cx.Node{}, CCtl.bail
	}
	for ai, arm in n.c.arms {
		if arm.arr_n >= 0 {
			// cx-examples#249: an array value in either shape (binary-trees' [$l, $r])
			v_items := arr_value_items(v) or { continue }
			if v_items.len != arm.arr_n {
				continue
			}
			for j, s in arm.arr_slots {
				if s >= 0 {
					r.slots[s] = v_items[j]
				}
			}
			r.count_add(n.kids[1 + ai].cw)
			return r.exec(n.kids[1 + ai], mut env)
		}
		r.binds.clear()
		o := structural_match(arm.pat, v, mut r.binds)
		if o == .miss {
			continue
		}
		if o != .hit {
			return cx.Node{}, CCtl.bail
		}
		for b in r.binds {
			bi := arm.names.index(b.name)
			if bi < 0 {
				return cx.Node{}, CCtl.bail
			}
			r.slots[arm.slots[bi]] = b.val
		}
		r.count_add(n.kids[1 + ai].cw)
		return r.exec(n.kids[1 + ai], mut env)
	}
	if n.slot == 1 {
		r.count_add(n.kids[n.kids.len - 1].cw)
		return r.exec(n.kids[n.kids.len - 1], mut env)
	}
	return cx.Node{}, CCtl.bail
}

// exec_call_d_small is a compiled call of a def with at most four arguments
// (cx-private#1836): the arguments sit in a fixed array in this frame — the
// heap array built per call was binary-trees' other allocation per node. A
// callee that runs compiled copies them into its slots and keeps nothing; a
// tail self call, and every other path (a bail to the walker, a native
// forward, a capture), takes a heap copy, since those may hold the array.
// exec_concat_small answers a compiled `[$concat a b …]` of at most four
// operands (cx-private#1836): the builtin reads its arguments and keeps none
// of the array, so they sit in a fixed array in this frame — the heap array
// built per call was an allocation per letter in fasta's draw.
@[noinline]
fn (mut r CRun) exec_concat_small(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	j := concat_jfat_at(n)
	if j >= 0 {
		return r.exec_concat_jfat(n, j, mut env)
	}
	mut buf := [4]cx.Node{}
	// the texts written straight into the answer's own buffer
	// (https://github.com/cx-home/cx-core-code/issues/455: `[$concat "o-"
	// [$string $i]]`, a page's key, made the int's text, then the joined one):
	// each operand a string, an int, or a `[$string X]` of one, whose X is read
	// here under that call's own name test
	mut plain := !concat_fuse_off && n.kids.len > 0
	mut total := 0
	for i, k in n.kids {
		strk := plain && k.k == .call_b && k.op == .b_string && k.kids.len == 1
			&& r.call_b_open(k, mut env)
		v, cv := r.exec(if strk { k.kids[0] } else { k }, mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
		ln := concat_text_len(v)
		if ln >= 0 {
			total += ln
			continue
		}
		plain = false
		if strk {
			// what exec_call_b answers for it
			sv := string_of_value(v) or { return cx.Node{}, CCtl.bail }
			buf[i] = sv
		}
	}
	if plain {
		return concat_texts(unsafe { &buf[0] }, n.kids.len, total), CCtl.val
	}
	args := frame_nodes(unsafe { &buf[0] }, n.kids.len)
	res := builtin_concat(args) or { return cx.Node{}, CCtl.bail }
	if res.is_element() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// CX_CONCAT_FUSE=0: the operands' texts made one by one — the A/B arm
const concat_fuse_off = os.getenv('CX_CONCAT_FUSE') == '0'

// call_b_open: no def or binding shadows the builtin N calls (exec_call_b's
// test, kept for the run)
@[inline]
fn (mut r CRun) call_b_open(n &CN, mut env MatchEnv) bool {
	if n.bidx > 0 && r.bok & (u64(1) << u64(n.bidx - 1)) != 0 {
		return true
	}
	return r.call_b_open_first(n, mut env)
}

@[noinline]
fn (mut r CRun) call_b_open_first(n &CN, mut env MatchEnv) bool {
	bit := if n.bidx > 0 { u64(1) << u64(n.bidx - 1) } else { u64(0) }
	if r.name_shadowed(n.name, env) {
		return false
	}
	r.bok |= bit
	return true
}

// concat_text_len: the length of V's text as $string and $concat read it when
// V is a string or an int scalar, else -1
@[inline]
fn concat_text_len(v cx.Node) int {
	if v.nkind != .scalar_node {
		return -1
	}
	// flags 0: the payload is the string or the i64 itself (no bigint, decimal,
	// parts or octets)
	if v.flags != 0 {
		return -1
	}
	if v.skind == .string_type {
		return unsafe { (&string(voidptr(&v.u))).len }
	}
	if v.skind == .int_type {
		return i64_text_len(unsafe { *(&i64(voidptr(&v.u))) })
	}
	return -1
}

// i64_text_len: the bytes of X's decimal text
fn i64_text_len(x i64) int {
	mut n := if x < 0 { 2 } else { 1 }
	mut u := if x < 0 { u64(0) - u64(x) } else { u64(x) }
	for u >= 10 {
		u /= 10
		n++
	}
	return n
}

// concat_texts joins the texts of N values concat_text_len measured, TOTAL
// bytes in all, in one string
fn concat_texts(vals &cx.Node, n int, total int) cx.Node {
	if total == 0 {
		return cx.mk_string('')
	}
	mut p := unsafe { malloc_noscan(total + 1) }
	mut at := 0
	for i in 0 .. n {
		v := unsafe { &vals[i] }
		if v.skind == .int_type {
			x := unsafe { *(&i64(voidptr(&v.u))) }
			ln := i64_text_len(x)
			mut u := if x < 0 { u64(0) - u64(x) } else { u64(x) }
			mut j := at + ln
			for {
				j--
				unsafe {
					p[j] = u8(u64(`0`) + u % 10)
				}
				u /= 10
				if u == 0 {
					break
				}
			}
			if x < 0 {
				unsafe {
					p[at] = `-`
				}
			}
			at += ln
		} else {
			s := unsafe { &string(voidptr(&v.u)) }
			unsafe { vmemcpy(p + at, s.str, s.len) }
			at += s.len
		}
	}
	unsafe {
		p[total] = 0
		return cx.mk_string(tos(p, total))
	}
}

// string_of_value: what exec_call_b answers for `[$string V]` (none: the walker's)
fn string_of_value(v cx.Node) ?cx.Node {
	if v.is_scalar_node() {
		sa := v.scalar_node()
		if sa.data_type == cx.ScalarType.float_type && sa.value.is_float() {
			return cx.mk_string(cx.scalar_value_str_public(sa.value))
		}
	}
	res := invoke_builtin('string', [v]) or { return none }
	if res.is_element() {
		return none
	}
	return res
}

// concat_jfat_at answers the position of a call marked jfat (a join over
// find-all-text written in place) among a $concat's arguments when every
// argument after it is a literal, else -1 (exec_concat_jfat).
fn concat_jfat_at(n &CN) int {
	for i := n.kids.len - 1; i >= 0; i-- {
		k := n.kids[i]
		if k.k == .lit {
			continue
		}
		return if k.k == .call_d && k.jfat { i } else { -1 }
	}
	return -1
}

// exec_concat_jfat runs `[$concat A… [$strings:join [$re:find-all-text RX S]
// SEP] L…]` — a join over find-all-text written in place, only literals after
// it (reverse-complement's `reversed`; strings.md §3.5): the concat is the
// join's one reader, so when every other argument is a string the texts before
// it, the matches' texts and the literals after it are written into one buffer
// of the answer's length (exec_join_find_all_text), not the join's buffer and
// then the concat's. Every argument is evaluated once, in order; anything else
// runs the remaining arguments and the concat as exec_concat_small does. Its
// own frame (exec_call_d_jfat's note).
@[noinline]
fn (mut r CRun) exec_concat_jfat(n &CN, j int, mut env MatchEnv) (cx.Node, CCtl) {
	mut buf := [4]cx.Node{}
	for i in 0 .. j {
		v, cv := r.exec(n.kids[i], mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
	}
	mut fused := true
	mut pre := ''
	for i in 0 .. j {
		t := fstr_text(buf[i]) or {
			fused = false
			break
		}
		pre += t
	}
	mut suf := ''
	if fused {
		for i in j + 1 .. n.kids.len {
			t := fstr_text(n.kids[i].v) or {
				fused = false
				break
			}
			suf += t
		}
	}
	if fused {
		jv, joined := r.exec_join_find_all_text(n.kids[j], pre, suf, mut env)
		if joined {
			return jv, CCtl.val
		}
	}
	for i in j .. n.kids.len {
		v, cv := r.exec(n.kids[i], mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
	}
	args := frame_nodes(unsafe { &buf[0] }, n.kids.len)
	res := builtin_concat(args) or { return cx.Node{}, CCtl.bail }
	if res.is_element() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// exec_call_d_any evaluates a def call as the tree walks it: labelled, up
// to four arguments in this frame, or more on the heap
@[inline]
fn (mut r CRun) exec_call_d_any(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.cxf {
		return r.exec_call_cx_free(n, mut env)
	}
	if n.c.keys.len > 0 {
		return r.exec_call_d_labelled(n, mut env)
	}
	if n.kids.len <= 4 {
		return r.exec_call_d_small(n, mut env)
	}
	return r.exec_call_d_many(n, mut env)
}

// exec_call_cx_free runs a call marked cxf (cx:parse, cx:canonical,
// cx:serialize, cx:hash by the implicit `cx:` prefix; cx-private#2048): no
// def answers the name (the cx module's members are the walker's dispatch,
// not closures), so the walker's own entry answers it, dispatch_call_fallback
// as exec_call_e calls it — but these members read their arguments only, so
// the run guard stays on and nothing is logged. An err answer, or a lazy one,
// bails; a document is a value. A def the name resolves to, a `cx` alias of
// another module or a name the hosted frame shadows takes the call_d path.
@[noinline]
fn (mut r CRun) exec_call_cx_free(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if isnil(r.ds) || isnil(env.state) || !isnil(call_d_resolve(n, r.ds))
		|| !cx_prefix_is_stdlib(env.state) || (r.hosted && !r.hosted_def_ok(n, &env)) {
		if n.kids.len <= 4 {
			return r.exec_call_d_small(n, mut env)
		}
		return r.exec_call_d_many(n, mut env)
	}
	mut args := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if v.is_element() && is_err_value(v) {
			return cx.Node{}, CCtl.bail
		}
		args << v
	}
	res := dispatch_call_fallback(n.name, held_forced_args(args), mut env) or {
		return cx.Node{}, CCtl.bail
	}
	if (res.is_element() && is_err_value(res)) || res.is_iterator_node() || res.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

@[noinline]
fn (mut r CRun) exec_call_d_many(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut args := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		args << v
	}
	r.effc = unsafe { nil }
	r.effd = unsafe { nil }
	r.has_capv = false
	clp, cc := r.call_d_closure(n, args, mut env)
	if cc == .bail && !isnil(r.effc) {
		ec := r.effc
		r.effc = unsafe { nil }
		return r.exec_call_fwd_e(n, ec, args, mut env)
	}
	if cc == .bail && !isnil(r.effd) {
		ed := r.effd
		r.effd = unsafe { nil }
		return r.exec_call_d_eff(n, ed, args, crun_no_labels, mut env)
	}
	if cc == .bail && r.has_capv {
		r.has_capv = false
		fv := r.capv
		r.capv = cx.Node{}
		return r.call_l_value(fv, args, mut env)
	}
	if cc == .bail && n.sbf {
		return r.exec_call_bfn(n, args, mut env)
	}
	if cc != .val {
		return cx.Node{}, cc
	}
	return r.call_d_run(clp, held_forced_args(args), mut env)
}

// exec_call_bfn answers a call marked sbf whose name the run found no def for
// (cx-private#2047, census item D): the stdlib chain's own entry by name
// (dispatch_call_fallback), as exec_call_cx_free answers the cx module's
// members — the run guard stays on and nothing is logged (no impure native is
// marked sbf). A name the scope, the capture or a hosted frame binds, an err
// argument, no answer, an err answer and a lazy one bail, as before.
@[noinline]
fn (mut r CRun) exec_call_bfn(n &CN, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	// the resolution first: its record (CCallHit) answers the bindings test
	// too while it stands (call_d_unbound), so a site asks no table by name
	// after its first call (cx-core-code#384)
	if isnil(r.ds) || n.c.keys.len > 0 || !isnil(call_d_resolve(n, r.ds))
		|| !call_d_unbound(n, r.ds) || (!isnil(r.cap) && n.name in *r.cap)
		|| (r.hosted && !r.hosted_def_ok(n, &env)) {
		return cx.Node{}, CCtl.bail
	}
	for a in args {
		if a.is_element() && is_err_value(a) {
			return cx.Node{}, CCtl.bail
		}
	}
	// a `map-` verb (but for-each, which applies a callable) is answered by
	// the map family's own stage, the one the walker asks first for that name
	// (eval_call_special_head, as forward_native_call): dispatch_call_fallback's
	// chain asked every module before stdlib_re's generic map-get answered it
	// (13,600 instructions a call) and answered map-contains nowhere, so that
	// call bailed to the walker (cx-core-code#373 / #384). A name the stage
	// does not answer takes the chain as before.
	if n.name.starts_with('map-') && n.name != 'map-for-each' {
		if mres := eval_map_builtin(n.name, held_forced_args(args), mut env) {
			if (mres.is_element() && is_err_value(mres)) || mres.is_iterator_node()
				|| mres.is_lazy_record() {
				return cx.Node{}, CCtl.bail
			}
			if g_cdr_probe {
				g_cdr_bfn++
				g_cdr_map++
			}
			return mres, CCtl.val
		}
	}
	// an `arr-` name likewise (but the five that apply a callable): the walker
	// answers it at its special head (eval_arr_builtin) before any chain, and
	// no slot declares the `arr` family, so dispatch_call_fallback's chain
	// asked every dispatcher before the array family answered — the first
	// call made each one's entry page resident, about 0.9 MB of code
	// (cx-core-code#410). A name the stage does not answer takes the chain.
	if arr_stage_name(n.name) {
		if ares := eval_arr_builtin(n.name, held_forced_args(args), mut env) {
			if (ares.is_element() && is_err_value(ares)) || ares.is_iterator_node()
				|| ares.is_lazy_record() {
				return cx.Node{}, CCtl.bail
			}
			if g_cdr_probe {
				g_cdr_bfn++
			}
			return ares, CCtl.val
		}
	}
	res := dispatch_call_fallback(n.name, held_forced_args(args), mut env) or {
		return cx.Node{}, CCtl.bail
	}
	if (res.is_element() && is_err_value(res)) || res.is_iterator_node() || res.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	if g_cdr_probe {
		g_cdr_bfn++
	}
	return res, CCtl.val
}

// exec_call_d_nested runs a marked call (CN.nest_cd, lever 6 of
// cx-private#1934) as one native unit over the slots its subtree reads —
// tried before the call is evaluated, as run_compiled_y tries a def's unit
// before its compiled tree; none (not hot yet, refused, an argument declined,
// a bail inside) evaluates the call as every call_d is. The unit computes the
// same expression over the same values, so nothing runs twice: the native
// call answers, or did nothing. An evaluated answer counts as a run of the
// unit (its hot count), and the training run signs the unit at its first
// answer — after the call, when the callees' answers are noted (a sign before
// the first evaluation refused at "self call: no noted answer").
@[noinline]
fn (mut r CRun) exec_call_d_nested(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	cd := n.c.nest_cd
	mut args := []cx.Node{len: n.c.nest_slots.len}
	for i, s in n.c.nest_slots {
		args[i] = r.slots[s]
	}
	aborts0 := C.cx_crun_aborts()
	if n.hold {
		env.native_hold = true
	}
	// the def the call names signs first while it may (native_nest_defers,
	// https://github.com/cx-home/cx-core-code/issues/317): the call is
	// evaluated and the def's own unit takes the subtree
	if !native_nest_defers(cd, n, r.ds) {
		// the run this call is made in is open: its guard is not the callee's
		pg0 := native_g0_enter(C.cx_crun_guard())
		nv := native_try(cd, r.ds, r.cap, args, env.state, &env)
		native_g0_leave(pg0)
		if v := nv {
			acted := C.cx_native_acted()
			env.native_hold = false
			if !native_answer_stands(aborts0, acted) {
				return cx.Node{}, CCtl.bail
			}
			if native_trace {
				native_tr('cx-native: nested call ${n.name} answered natively')
			}
			return v, CCtl.val
		}
	}
	env.native_hold = false
	v, cv := r.exec_call_d_any(n, mut env)
	if cv != .val {
		return v, cv
	}
	// an atomic add, as cd_count's: [par] workers count the same unit, and a
	// plain ++ on two of them lost one (cx-core-code#145)
	if C.atomic_load_u64(voidptr(&cd.runs)) < compiled_runs_cap {
		C.atomic_fetch_add_u64(voidptr(&cd.runs), 1)
	}
	if native_train {
		native_train_sign(cd, r.ds, r.cap, args, env.state, &env)
	}
	return v, cv
}

@[noinline]
// fwd_args_in_place reports whether a forwarder's native (forward_native_fast)
// reads its argument array and keeps none of it — its answer may hold the
// arguments' values, never the array that carries them — so a compiled call
// hands the arguments in its own frame over in place (exec_call_d_small): the
// strings verbs, set:contains, and these cx-stdlib/array verbs, each of which
// reads args[i] by index only (stdlib_array.v; cx-examples#249). A verb not
// named here keeps the def's path, which copies the arguments to the heap.
@[inline]
fn fwd_args_in_place(name string) bool {
	if name.starts_with('str-') {
		return true
	}
	return match name {
		'set-contains', 'arr-get', 'arr-put', 'arr-size', 'arr-subarray', 'arr-reverse', 'arr-join' { true }
		// https://github.com/cx-home/cx-core-code/issues/308 piece 8: the
		// bisects read the array and X and answer an int (fasta's draw)
		'arr-bisect-left', 'arr-bisect-right' { true }
		else { false }
	}
}

fn (mut r CRun) exec_call_d_small(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if r.nsok > 0 && n.kids.len == 2 && r.sok_has(n) {
		return r.exec_sok(n, mut env)
	}
	mut buf := [4]cx.Node{}
	mut own := unsafe { voidptr(nil) }
	mut own_seq := unsafe { voidptr(nil) }
	mut own_seq_rec := false
	for i, k in n.kids {
		if k.k == .local {
			// a slot read as it is: a held answer (lever 8b) goes to a native
			// callee by its handle; the compiled tree and the walker force it
			buf[i] = r.slots[k.slot]
			continue
		}
		r.fresh_n = unsafe { nil }
		if k.k == .for_ {
			g_for_fresh = unsafe { nil }
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
		if k.k == .for_ && !isnil(g_for_fresh) {
			// lever 8: this argument is the comprehension's fresh answer
			if v.is_element() && voidptr(v.element()) == g_for_fresh {
				own_seq = g_for_fresh
				own_seq_rec = g_for_fresh_rec
			}
			g_for_fresh = unsafe { nil }
		}
		if !isnil(r.fresh_n) {
			// lever 4b: this argument is the fresh answer of the call that is
			// the argument itself — held by nothing but this frame
			if r.fresh_n == voidptr(k) && v.is_array_node() && v.array_id() == r.fresh {
				own = r.fresh
			}
			r.fresh_n = unsafe { nil }
		}
	}
	args := frame_nodes(unsafe { &buf[0] }, n.kids.len)
	if n.hkids && held_any(args) {
		return r.exec_call_d_holding(n, args, mut env)
	}
	r.own_arg = own
	r.own_seq = own_seq
	r.own_seq_rec = own_seq_rec
	return r.exec_call_d_args(n, args, mut env)
}

// sok_has reports whether n is a set:contains call this run resolved to the
// native (CRun.sok)
@[inline]
fn (r &CRun) sok_has(n &CN) bool {
	for k in 0 .. r.nsok {
		if r.sok[k] == voidptr(n) {
			return true
		}
	}
	return false
}

// exec_sok runs a set:contains call this run resolved to the native (gap-269):
// its two operands evaluated as exec_call_d_small evaluates them, then a plain
// int member's answer read off the set's store (set_contains_int) before any
// argument frame is built — cx-core-code#276: the frame, the held scan and
// the resolution scan ahead of the read left the 1.5x bound beside a compiled
// [=] no margin under the check's parallel load. Every other shape goes on
// exactly as before, with the operands already evaluated (none twice).
@[direct_array_access; noinline]
fn (mut r CRun) exec_sok(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut buf := [2]cx.Node{}
	for i in 0 .. 2 {
		k := n.kids[i]
		if k.k == .local {
			buf[i] = r.slots[k.slot]
			continue
		}
		if k.k == .free && k.slot < 64 && k.slot < r.slots.len
			&& r.fmask & (u64(1) << u64(k.slot)) != 0 {
			// a free name this run already read (exec_node's .free arm: the
			// set a filter's call names is read once per run, not per item)
			buf[i] = r.slots[k.slot]
			continue
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
	}
	if !n.hkids || !(buf[0].is_native_held() || buf[1].is_native_held()) {
		hi := set_contains_int(buf[0], buf[1])
		if hi >= 0 {
			return cx.mk_bool(hi == 1), CCtl.val
		}
	}
	args := frame_nodes(unsafe { &buf[0] }, 2)
	if n.hkids && held_any(args) {
		return r.exec_call_d_holding(n, args, mut env)
	}
	return r.exec_call_d_args(n, args, mut env)
}

// exec_call_d_args is exec_call_d_small after its arguments are evaluated
// (into the caller's frame) and none is held
fn (mut r CRun) exec_call_d_args(n &CN, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	own := r.own_arg
	r.own_arg = unsafe { nil }
	own_seq := r.own_seq
	r.own_seq = unsafe { nil }
	own_seq_rec := r.own_seq_rec
	r.own_seq_rec = false
	if r.nsok > 0 && n.kids.len == 2 && r.sok_has(n) {
		// gap-269: a plain int member's answer read off the set's store
		// (set_contains_int) — the operand checks below only refuse
		// shapes it answers -1 for
		hi := set_contains_int(args[0], args[1])
		if hi >= 0 {
			return cx.mk_bool(hi == 1), CCtl.val
		}
		if !(args[0].is_lazy_record() || args[1].is_lazy_record()
			|| (args[0].is_element() && is_err_value(args[0]))
			|| (args[1].is_element() && is_err_value(args[1]))) {
			clear_operand_fault()
			res := set_native_contains(args)
			if res.is_element() && is_err_value(res) {
				return cx.Node{}, CCtl.bail
			}
			return res, CCtl.val
		}
	}
	// a builtin call site (sbf) whose record says its name is no def and no
	// binding of the defining scope, and no capture to read: every path of
	// call_d_closure ends in a bail into exec_call_bfn for it (no closure to
	// run, forward or tail-call), and exec_call_bfn makes its own checks
	// (cx-core-code#384)
	if n.sbf && isnil(r.cap) && call_d_nodef(n, r.ds) {
		return r.exec_call_bfn(n, args, mut env)
	}
	r.effc = unsafe { nil }
	r.effd = unsafe { nil }
	r.has_capv = false
	clp, cc := r.call_d_closure(n, args, mut env)
	if cc == .bail && !isnil(r.effc) {
		ec := r.effc
		r.effc = unsafe { nil }
		return r.exec_call_fwd_e(n, ec, args, mut env)
	}
	if cc == .bail && !isnil(r.effd) {
		ed := r.effd
		r.effd = unsafe { nil }
		return r.exec_call_d_eff(n, ed, args, crun_no_labels, mut env)
	}
	if cc == .bail && r.has_capv {
		r.has_capv = false
		fv := r.capv
		r.capv = cx.Node{}
		return r.call_l_value(fv, args, mut env)
	}
	if cc == .bail && n.sbf {
		return r.exec_call_bfn(n, args, mut env)
	}
	if cc == .tail {
		r.targs = held_forced_args(args.clone())
		return cx.Node{}, cc
	}
	if cc != .val {
		return cx.Node{}, cc
	}
	fk := call_d_fk(n, r.ds, clp)
	if fk == 4 {
		// a builtin closure over a scalar builtin (fwd_kind_of): its
		// builtin's own answer, as invoke_builtin_closure_l reads it first;
		// a miss takes the closure's whole path below
		if r0 := invoke_builtin_secret_aware(clp.builtin_name, args) {
			res := iter_iterate_parked(r0, mut env)
			if res.is_element() && is_err_value(res) {
				if is_resource_refusal_text(err_value_summary(res)) {
					r.rerr = res
					r.has_rerr = true
				}
				return cx.Node{}, CCtl.bail
			}
			return res, CCtl.val
		}
	} else if fk != 0 {
		// a cx-stdlib array verb forwarding to its native, answered here
		// (https://github.com/cx-home/cx-core-code/issues/308 piece 1): the
		// forwarder's conditions (fwd_fast_ok), then the native by its kind
		if res := forward_native_fast_k(clp, args, fk, mut env) {
			if res.is_element() && is_err_value(res) {
				if is_resource_refusal_text(err_value_summary(res)) {
					r.rerr = res
					r.has_rerr = true
				}
				return cx.Node{}, CCtl.bail
			}
			return res, CCtl.val
		}
	}
	// the callee's compiled body is read once a call (a program def's is an
	// atomic load behind LazyDef.force_compiled: seven reads a call were 3.5 %
	// of binary-trees' samples, https://github.com/cx-home/cx-examples/issues/249)
	cdp := clp.compiled()
	if !isnil(cdp) && clp.fwd_native() == '' && clp.partial_target().len == 0
		&& clp.operator_head() == '' && clp.builtin_name == '' && clp.captured_len() == 0
		&& (isnil(env.eval_budget) || cd_budget_ok(clp.compiled(), &env)) && !(env.state.strict && clp.returns_type != '') {
		mut res := cx.Node{}
		mut light := false
		// the light run is a join of slices' alone (run_jsl_light's first
		// refusals, read here: a def whose body is no such join pays neither
		// the call nor the thread-local write — every [$tree] and [$check] of
		// binary-trees tried it)
		if !isnil(cdp.root) && cdp.root.jsl && cdp.root.jpure && (!n.hold || native_is_off()) {
			// a pure fused join's body runs over the call's own slots
			// (run_jsl_light; cx-core-code#297: rotate and the flip's def);
			// a held call (an argument whose answer a native callee would take
			// by its handle) runs light too when no native code runs — every
			// fannkuch-redux rotation is an argument ([$tally [$rotate …] …])
			g_jsl_fresh = unsafe { nil }
			if v := run_jsl_light(cdp, clp.defining_scope, args, mut env) {
				res = v
				light = true
				if !isnil(g_jsl_fresh) {
					// lever 4b: the light run answered a fresh block
					if v.is_array_node() && v.array_id() == g_jsl_fresh {
						r.fresh_n = voidptr(n)
						r.fresh = g_jsl_fresh
					}
					g_jsl_fresh = unsafe { nil }
				}
			}
		}
		if n.hold {
			env.native_hold = true
		}
		if !light && !isnil(own) {
			// lever 4b: an owned argument, for the callee's root reuse loop
			g_ru_arg = own
			g_ru_arg_cd = voidptr(cdp)
			g_ru_arg_dead = unsafe { nil }
		}
		if light {
		} else if v := run_compiled_x(cdp, clp.defining_scope, unsafe { &map[string]cx.Node(nil) },
			args, true, mut env)
		{
			res = v
			if !isnil(own_seq) {
				cd3 := cdp
				if !cd3.impure && !cd3.effectful && (kernel_imm(v) || kernel_rec_imm(v)) {
					// lever 8: the comprehension's answer passed straight is dead —
					// a pure run wrote nothing but its answer, which holds no heap
					// reference (4c's rule for a rotation)
					if own_seq_rec {
						// the record slice: its items died with it
						rec_spares_give(own_seq, v)
					}
					seq_spare_give(own_seq)
				}
			}
			if !isnil(own) {
				dead := g_ru_arg_dead
				g_ru_arg = unsafe { nil }
				g_ru_arg_cd = unsafe { nil }
				g_ru_arg_dead = unsafe { nil }
				cd2 := cdp
				if (dead == own && (v.is_int() || v.is_float() || v.is_bool() || kernel_rec_imm(v)))
					|| (!cd2.impure && !cd2.effectful && (kernel_imm(v) || kernel_rec_imm(v))) {
					// the loop broke with a number (or a kernel answered a record
					// of numbers): the argument's block is dead; so is it when a
					// pure def answered a number, a bool, null or a shaped record
					// of them (https://github.com/cx-home/cx-core-code/issues/297:
					// fannkuch-redux's [$tally [$rotate $p $k $d] …] answers its
					// {checksum, most}) — a pure run writes nothing anywhere but its
					// answer, and that answer holds no heap reference, so nothing
					// reaches the block the caller alone held
					for a in args {
						if a.is_array_node() && a.array_id() == own {
							ru_spare_give(a)
							break
						}
					}
				}
			}
		} else {
			if !isnil(own) {
				g_ru_arg = unsafe { nil }
				g_ru_arg_cd = unsafe { nil }
				g_ru_arg_dead = unsafe { nil }
			}
			// the body bailed: compiled_call_closure's walker fallback, over
			// a heap copy (the walker may keep the array)
			heap := held_forced_args(args.clone())
			res = if clp.param_specs.len > 0 {
				if cdp.bind {
					run_compiled_bound(clp, heap, crun_no_labels, mut env) or {
						bind_specs_and_eval(*clp, heap, crun_no_labels, mut env) or {
							return cx.Node{}, CCtl.bail
						}
					}
				} else {
					bind_specs_and_eval(*clp, heap, crun_no_labels, mut env) or { return cx.Node{}, CCtl.bail }
				}
			} else {
				invoke_positional_l(*clp, heap, mut env) or { return cx.Node{}, CCtl.bail }
			}
		}
		if res.is_element() && is_err_value(res) {
			if is_resource_refusal_text(err_value_summary(res)) {
				r.rerr = res
				r.has_rerr = true
			}
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	if fwd_args_in_place(clp.fwd_native())
		&& clp.partial_target().len == 0 && clp.operator_head() == '' && clp.builtin_name == '' {
		// set:contains alike (gap-269 / cx-private#1820: with a [where [not …]]
		// now compiled, the membership filter paid the def's whole call path
		// beside an inlined [=] — 3.2x, the fixture's bound 1.5x)
		// a strings verb forwarding to its native (k-nucleotide's
		// [$str:join $w ''] per window): the strings natives read their
		// arguments and keep none of the array, so the arguments are
		// handed over in place — none takes the def's path below.
		// cx-examples#249: the array verbs fwd_args_in_place names too —
		// n-body's [$array:get]/[$array:put] and fannkuch-redux's subarray,
		// reverse and join copied their arguments to the heap for call_d_run
		// (56 B a get) and paid compiled_call_closure's scrub, prof-047
		if res := forward_native_fast(clp, args, crun_no_labels, mut env) {
			if res.is_element() && is_err_value(res) {
				if is_resource_refusal_text(err_value_summary(res)) {
					r.rerr = res
					r.has_rerr = true
				}
				return cx.Node{}, CCtl.bail
			}
			if clp.fwd_native() == 'set-contains' && r.nsok < 4 && n.kids.len == 2 && !r.sok_has(n) {
				r.sok[r.nsok] = voidptr(n)
				r.nsok++
			}
			return res, CCtl.val
		}
	}
	return r.call_d_run(clp, args.clone(), mut env)
}

// node_push appends v, writing it in place while the array has room — V's
// array push copies an element through a memmove call (cx-private#1836: a
// comprehension's yield, one per item).
@[inline]
fn node_push(mut a []cx.Node, v cx.Node) {
	if a.len < a.cap {
		unsafe {
			mut p := &cx.Node(a.data)
			p[a.len] = v
			a.len++
		}
		return
	}
	a << v
}

// call_d_closure resolves a compiled call of a def over its evaluated
// arguments: the checks every compiled call makes (a name the run's capture,
// frame or scope binds bails; a module member's alias; a tail self call,
// CCtl.tail; the stack), then the closure, read in place — pure, or a bail.
// exec_call_d_labelled runs a labelled call of a sibling def (cx-private#1979):
// the arguments in order, the closure resolved as every compiled call resolves
// it, then invoke_closure_l with the labels — the walker's binding, then the
// callee's compiled body (run_compiled_bound) or its walker path.
fn (mut r CRun) exec_call_d_labelled(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut args := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		args << v
	}
	r.effd = unsafe { nil }
	clp, cc := r.call_d_closure(n, args, mut env)
	if cc == .bail && !isnil(r.effd) {
		ed := r.effd
		r.effd = unsafe { nil }
		return r.exec_call_d_eff(n, ed, args, n.c.keys, mut env)
	}
	if cc != .val {
		return cx.Node{}, CCtl.bail
	}
	res := invoke_closure_l(*clp, args, n.c.keys, mut env) or { return cx.Node{}, CCtl.bail }
	if res.is_element() && is_err_value(res) {
		if is_resource_refusal_text(err_value_summary(res)) {
			r.rerr = res
			r.has_rerr = true
		}
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

fn (mut r CRun) call_d_closure(n &CN, args []cx.Node, mut env MatchEnv) (&Closure, CCtl) {
	if g_cdr_probe {
		g_cdr_closure++
	}
	// an err-value argument is the call's own answer unless the parameter it
	// binds is typed err (eval_call / err_param_receives, the error-as-value
	// model): the walker owns that rule, so a compiled call over an err
	// argument bails to it (cx-private#1971: the compiled body answered 2 where
	// the walker answers the err)
	for a in args {
		if a.is_element() && is_err_value(a) {
			return unsafe { nil }, CCtl.bail
		}
	}
	if isnil(r.ds) || (r.hosted && !r.hosted_def_ok(n, &env)) {
		return unsafe { nil }, CCtl.bail
	}
	mut cseen := false
	for i in 0 .. r.ncok {
		if r.cok[i] == voidptr(n) {
			cseen = true
			break
		}
	}
	if !cseen {
		if !isnil(r.cap) {
			if cv := (*r.cap)[n.name] {
				// a capture under the def's name is the def itself only in an
				// effectful run (the SELECT step's [$key-of $i]); a pure lambda's
				// call bails as before, so the walker's prefix consumers read a
				// def's [?for] only as far as they need (gap-326: [$first [$over
				// $big]] in a [?fn] built all 3,000,000 items, 0.07 -> 60 ms)
				if !r.eff_ok || value_shadows_def(cv, n.name, r.ds) {
					if n.slot == 0 && n.c.keys.len == 0 && native_is_off()
						&& value_shadows_def(cv, n.name, r.ds) {
						r.capv = cv
						r.has_capv = true
					}
					return unsafe { nil }, CCtl.bail
				}
			}
		}
		if !call_d_unbound(n, r.ds) {
			return unsafe { nil }, CCtl.bail
		}
		// the capture and the scope hold still under a run: the call site
		// is checked once per run (cok)
		if r.ncok < r.cok.len {
			r.cok[r.ncok] = voidptr(n)
			r.ncok++
		}
	}
	if n.slot == 1 && (isnil(env.state) || n.ok_state != voidptr(env.state)
		|| n.ok_gen != env.state.module_alias_gen) {
		g := if isnil(env.state) { u64(0) } else { env.state.module_alias_gen }
		if !compiled_member_ok(n.name, env) {
			return unsafe { nil }, CCtl.bail
		}
		unsafe {
			mut m := &CN(n)
			m.ok_gen = g
			m.ok_state = voidptr(env.state)
		}
	}
	if n.tail_self && !r.hosted && isnil(r.cap) && !isnil(r.cd) && !r.cd.bind && n.c.keys.len == 0
		&& args.len == r.cd.nparam {
		tp := scope_closure_ptr(r.ds, n.name)
		if !isnil(tp) && tp.compiled() == r.cd && tp.defining_scope == r.ds
			&& (!tp.declared_impure || (r.eff_ok && r.cd.tree_eff && isnil(r.eup)))
			&& !tp.has_effects && tp.captured_len() == 0
			&& tp.partial_target().len == 0 && tp.operator_head() == '' && tp.builtin_name == ''
			&& tp.fwd_native() == '' && (isnil(env.eval_budget) || cd_budget_ok(tp.compiled(), &env))
			&& !(env.state.strict && tp.returns_type != '') {
			r.targs = args
			if n.tail_bool {
				r.tbool = true
			}
			return unsafe { nil }, CCtl.tail
		}
	}
	if n.tail_other && C.cx_call_depth() > compiled_tail_depth {
		return unsafe { nil }, CCtl.bail
	}
	if compiled_stack_near() {
		// a compiled call nests a native frame per level, where the
		// walker trampolines a tail call: within reach of the guard
		// the walker takes this level over, so a tail recursion runs
		// to any depth and a non-tail one meets CXER0272 there
		return unsafe { nil }, CCtl.bail
	}
	// the closure read in place (a Closure is some 400 bytes: the
	// map read and the by-value call copied it twice per call)
	clp := call_d_resolve(n, r.ds)
	if isnil(clp) {
		return unsafe { nil }, CCtl.bail
	}
	// only a def the runtime holds pure: a bail re-runs this call on
	// the walker, so the callee must observe nothing
	if clp.declared_impure || clp.has_effects {
		if clp.declared_impure && !clp.has_effects && n.c.keys.len == 0
			&& (native_is_off() || (r.eff_ok && clp.fwd_native() in time_clock_prims)) {
			// an io handle verb's forwarder, or a clock read's: exec_call_d_args
			// makes the call in an effectful run (exec_call_fwd_e)
			r.effc = unsafe { clp }
		} else if r.eff_ok {
			r.effd = unsafe { clp }
		}
		return unsafe { nil }, CCtl.bail
	}
	return clp, CCtl.val
}

// cn_join_fat_shape reports whether the call `n`, its arguments compiled to
// `kids`, has the fused join's shape (eval_join_find_all_text; cx-examples#249):
// two arguments, the first a call of two written in place compiled as a call
// of a def, every leaf a literal or a name read — nodes the call's own path
// reads again, doing nothing else, when the fused join does not answer.
fn cn_join_fat_shape(n cx.ProgramCall, kids []&CN) bool {
	if n.args().len != 2 || kids.len != 2 || n.args()[0] !is cx.ProgramCall || !prog_plain_read(n.args()[1]) {
		return false
	}
	ic := n.args()[0] as cx.ProgramCall
	return ic.args().len == 2 && ic.path().len == 0 && !ic.fallible() && !ic.must_succeed()
		&& ic.arg_labels().all(it == '') && prog_plain_read(ic.args()[0]) && prog_plain_read(ic.args()[1])
		&& !isnil(kids[0]) && kids[0].k == .call_d && kids[0].kids.len == 2
		&& kids[0].c.keys.len == 0
}

// jsl_max_pieces is the most pieces a join of slices fused in place takes
// (fannkuch-redux's rotation has three, its flip two).
const jsl_max_pieces = 4

// jsl_pack_max is the longest fused join answered as one heap block from a stack
// buffer (exec_call_d_jsl; within cx.array_packed_max): fannkuch-redux's arrays
// are n = 10..12 items long. A longer join takes a heap buffer, as before.
const jsl_pack_max = 16

// cn_join_slices_shape reports whether the call `n`, its arguments compiled to
// `kids`, is a join of slices written in place (exec_call_d_jsl): one
// argument, a sequence literal (no splice) of one to jsl_max_pieces pieces,
// each a call of three arguments compiled as a call of a def, or a call of one
// whose argument is such a call. The names are read when the call runs.
fn cn_join_slices_shape(n cx.ProgramCall, kids []&CN) bool {
	if n.args().len != 1 || kids.len != 1 || isnil(kids[0]) {
		return false
	}
	sq := kids[0]
	if sq.k != .seq || sq.c.kinds.len > 0 || sq.kids.len == 0 || sq.kids.len > jsl_max_pieces
		|| sq.c.asts.len != sq.kids.len {
		return false
	}
	for p in sq.kids {
		if isnil(p) || p.k != .call_d || p.c.keys.len > 0 || p.cxf {
			return false
		}
		if p.kids.len == 1 {
			c := p.kids[0]
			if isnil(c) || c.k != .call_d || c.c.keys.len > 0 || c.cxf || c.kids.len != 3 {
				return false
			}
		} else if p.kids.len != 3 {
			return false
		}
	}
	return true
}

// jsl_fwd reports whether `c` (a call site's resolution) is the cx-stdlib
// forwarder of `nparams` to the native `target` that forward_native_fast would
// call — its conditions that read no argument value.
fn jsl_fwd(c &Closure, cc CCtl, target string, nparams int, mut env MatchEnv) bool {
	return cc == .val && !isnil(c) && !g_fwd_native_off && c.fwd_native() == target
		&& c.partial_target().len == 0 && c.operator_head() == '' && c.builtin_name == ''
		&& fwd_target_answers(c, target, nparams, crun_no_labels, mut env)
}

// jsl_int reads an int argument as arr_native_int_arg reads a plain one; any
// other value (a big int, a non-int) is none and the call goes the ordinary way.
@[inline]
fn jsl_int(v cx.Node) ?i64 {
	// an int scalar's header holds its kind and payload (cx-core-code#297
	// fix 3: the ScalarValue copy and its option were 4 % of a worker)
	if v.is_int() && v.skind == .int_type {
		return v.int_value()
	}
	u := meta_unwrap(v)
	if u.is_scalar_node() && u.scalar_kind() == .int_type && u.scalar_value().is_int() {
		return u.scalar_value().int_value()
	}
	return none
}

// jsl_span answers the items and the half-open span [from, upto) that
// arr_native_subarray's plain-array path answers for these arguments, or none
// for every other value (a persistent vector, a non-array, a refused position
// or length) — those go the ordinary way, which answers or refuses them.
fn jsl_span(a cx.Node, st cx.Node, ln cx.Node) ?([]cx.Node, int, int) {
	// a plain ArrayNode is neither a [?meta] wrapper nor a persistent vector:
	// its items as arr_value_items answers them, read on the node
	// (cx-core-code#297 lever 4c: the two unwraps ran at every flip)
	flat := a.is_array_node()
	if !flat {
		if _ := arr_pvec_of(a) {
			return none
		}
	} else if g_jsl_probe {
		g_jsl_span_flat++
	}
	items := if flat { a.array_items() } else { arr_value_items(a) or { return none } }
	s := jsl_int(st) or { return none }
	l := jsl_int(ln) or { return none }
	if s < 1 || s > items.len + 1 || l < 0 {
		return none
	}
	mut e := s - 1 + l
	if e > items.len {
		e = items.len
	}
	return items, int(s - 1), int(e)
}

// JslMemo: a join of slices found its join, subarray and reverse names to be
// cx-stdlib/array's forwarders the natives answer (jsl_fwd) in this defining
// scope as it stood at (gen, clen), under this program state at its module
// alias generation. What one run found holds for the next run of the same
// site while none of them moves (https://github.com/cx-home/cx-core-code/issues/297:
// the resolution was a fifth of a fannkuch-redux worker's samples, made again
// at every flip). Published whole by one pointer store, as BokMemo is.
struct JslMemo {
	ds    &Scope = unsafe { nil }
	gen   u64
	clen  int
	state voidptr
	agen  u64
	// miss: the site's name was found NOT to be the forwarder (a get site,
	// exec_call_d_jsg) — the call runs the ordinary way without asking again
	miss bool
}

// jsl_memo_holds: the site's names may be taken as found — a plain run (no
// capture, not walker-hosted), the same scope and state, neither moved, no
// strict mode, the forwarders not switched off
@[inline]
fn jsl_memo_holds(n &CN, r &CRun, env &MatchEnv) bool {
	m := n.c.jsl_memo
	if isnil(m) || isnil(r.ds) || !isnil(r.cap) || r.hosted || g_fwd_native_off || isnil(env.state)
		|| env.state.strict {
		return false
	}
	return voidptr(m.ds) == voidptr(r.ds) && m.gen == r.ds.gen && m.clen == r.ds.closures.len
		&& m.state == voidptr(env.state) && m.agen == env.state.module_alias_gen
}

// jsl_memo_store keeps what this run found — only for a plain run, and only
// while the scope still stands where it stood before the names were read
fn jsl_memo_store(n &CN, r &CRun, env &MatchEnv, gen u64, clen int) {
	jsl_memo_store_m(n, r, env, gen, clen, false)
}

fn jsl_memo_store_m(n &CN, r &CRun, env &MatchEnv, gen u64, clen int, miss bool) {
	if isnil(r.ds) || !isnil(r.cap) || r.hosted || isnil(env.state) || env.state.strict
		|| r.ds.gen != gen || r.ds.closures.len != clen {
		return
	}
	unsafe {
		mut c := &CN(n)
		c.cold().jsl_memo = &JslMemo{
			ds:    r.ds
			gen:   gen
			clen:  clen
			state: voidptr(env.state)
			agen:  env.state.module_alias_gen
			miss:  miss
		}
	}
}

// jsl_probe_one_block counts (g_jsl_one_block) a fused join's answer whose
// items buffer lies inside its ArrayNode's own heap block, right after it
fn jsl_probe_one_block(res cx.Node) {
	if !res.is_array_node() {
		return
	}
	an := res.array_node()
	if u64(an.items.data) == u64(voidptr(an)) + ((u64(sizeof(cx.ArrayNode)) + 7) & ~u64(7)) {
		g_jsl_one_block++
	}
}

// exec_call_d_jsg runs a call_d marked jsg
// (https://github.com/cx-home/cx-core-code/issues/297 fix 4): when the site's
// get resolves to cx-stdlib/array's forwarder the natives answer (jsl_fwd; found
// once while the site's scope holds still, JslMemo), a plain array and an int
// position inside it answer that item on the call — what arr_native_get answers
// for them, without forward_native_fast's per-call checks and the native
// family's dispatch. Every other value (a persistent vector, a non-array, a
// position that is not an int or is out of range) runs the call as
// exec_call_d_small runs it, over the operands already evaluated; a name that
// does not resolve so runs the whole call the ordinary way, and is remembered
// as such while the scope holds still.
@[noinline]
fn (mut r CRun) exec_call_d_jsg(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if isnil(env.state) {
		return r.exec_call_d_any(n, mut env)
	}
	if g_jsl_probe {
		g_jsg_enters++
	}
	if jsl_memo_holds(n, r, env) {
		if n.c.jsl_memo.miss {
			return r.exec_call_d_any(n, mut env)
		}
	} else {
		mgen := if isnil(r.ds) { u64(0) } else { r.ds.gen }
		mclen := if isnil(r.ds) { 0 } else { r.ds.closures.len }
		pg, cg := r.call_d_closure(n, crun_no_nodes, mut env)
		if !jsl_fwd(pg, cg, 'arr-get', 2, mut env) {
			jsl_memo_store_m(n, r, env, mgen, mclen, true)
			return r.exec_call_d_any(n, mut env)
		}
		jsl_memo_store(n, r, env, mgen, mclen)
	}
	mut av := [2]cx.Node{}
	for j in 0 .. 2 {
		k := n.kids[j]
		if k.k == .local {
			av[j] = r.slots[k.slot]
			continue
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		av[j] = v
	}
	if _ := arr_pvec_of(av[0]) {
		return r.exec_call_d_args(n, frame_nodes(unsafe { &av[0] }, 2), mut env)
	}
	if items := arr_value_items(av[0]) {
		if i := jsl_int(av[1]) {
			if i >= 1 && i <= items.len {
				if g_jsl_probe {
					g_jsg_lane++
				}
				return items[i - 1], CCtl.val
			}
		}
	}
	return r.exec_call_d_args(n, frame_nodes(unsafe { &av[0] }, 2), mut env)
}

// CRu: a [continue] that writes a def's join in its loop's own array
// (cn_loop_reuse, https://github.com/cx-home/cx-core-code/issues/297): its value
// `kid` is a call whose answer becomes the loop slot `slot`; `gets` are the
// loop body's gets of that slot, each of which must read it natively.
@[heap]
struct CRu {
	kid  int
	slot int
	gets []&CN
}

// cn_ru_pure reports whether a join operand reads only slots, literals,
// operators and $count over them: none calls a def, and none keeps a value
fn cn_ru_pure(k &CN) bool {
	if isnil(k) {
		return false
	}
	match k.k {
		.lit, .local {
			return true
		}
		.op {
			return isnil(k.fr) && isnil(k.c.nest_cd) && k.kids.all(cn_ru_pure(it))
		}
		.call_b {
			return k.op == .b_count && k.kids.len == 1 && isnil(k.fr) && isnil(k.c.nest_cd)
				&& cn_ru_pure(k.kids[0])
		}
		else {
			return false
		}
	}
}

// cn_jsl_pure reports whether every piece's operands of a join of slices
// (cn_join_slices_shape's kids) are cn_ru_pure
fn cn_jsl_pure(kids []&CN) bool {
	if kids.len != 1 || isnil(kids[0]) {
		return false
	}
	for p in kids[0].kids {
		s := if p.kids.len == 1 { p.kids[0] } else { p }
		if !s.kids.all(cn_ru_pure(it)) {
			return false
		}
	}
	return true
}

// cn_ru_call reports whether a [continue]'s value is a plain call of a def
// whose operands are cn_ru_pure: nothing runs between the loop and the def's
// body but those operands (exec_cont_ru)
fn cn_ru_call(k &CN) bool {
	return !isnil(k) && k.k == .call_d && !k.jsl && !k.jsg && !k.jfat && k.fstr == 0
		&& isnil(k.c.nest_cd) && isnil(k.fr) && !k.cxf && k.c.keys.len == 0 && k.kids.len <= 4
		&& !k.hold && !k.hkids && !k.tail_self && k.kids.all(cn_ru_pure(it))
}

// cn_ru_walk reports whether every read of loop slot `s` in `n` is a get of it
// (collected in gets), in a break's value, or a reusing [continue]'s call operand
// (conts), in a tree of the forms whose children are all in kids; any other
// read or form is false. strict: no read at all (a [continue]'s other values).
fn cn_ru_walk(n &CN, s int, strict bool, mut gets []&CN, mut conts []&CN) bool {
	if isnil(n) {
		return true
	}
	match n.k {
		.lit {
			return true
		}
		.local {
			return n.slot != s
		}
		.op, .call_b, .if_, .let_, .logic {
			if !isnil(n.fr) || !isnil(n.c.nest_cd) {
				return false
			}
		}
		.call_d {
			if !isnil(n.fr) || !isnil(n.c.nest_cd) {
				return false
			}
			if !strict && n.jsg && n.kids.len == 2 && !isnil(n.kids[0]) && n.kids[0].k == .local
				&& n.kids[0].slot == s {
				gets << n
				return cn_ru_walk(n.kids[1], s, strict, mut gets, mut conts)
			}
		}
		.brk {
			// the loop ends with the break's value: nothing writes the array
			// after it, and the next run of the loop forgets it (exec_loop)
			if !strict {
				return true
			}
		}
		.cont {
			i := n.slots.index(s)
			if !strict && i >= 0 && n.slots.len == n.kids.len && isnil(n.c.ru)
				&& cn_ru_call(n.kids[i]) {
				for j, k in n.kids {
					if j != i && !cn_ru_walk(k, s, true, mut gets, mut conts) {
						return false
					}
				}
				conts << n
				return true
			}
		}
		else {
			return false
		}
	}
	for k in n.kids {
		if !cn_ru_walk(k, s, strict, mut gets, mut conts) {
			return false
		}
	}
	return true
}

// cn_loop_reuse marks a loop's [continue]s that may write a def's join in the
// loop's own array (exec_cont_ru): a slot whose every read in the body is a get,
// a break or such a [continue]'s call operand
fn cn_loop_reuse(ln &CN) {
	if ln.kids.len == 0 {
		return
	}
	body := ln.kids[ln.kids.len - 1]
	for s in ln.slots {
		mut gets := []&CN{}
		mut conts := []&CN{}
		if !cn_ru_walk(body, s, false, mut gets, mut conts) || conts.len == 0 {
			continue
		}
		for c in conts {
			unsafe {
				mut m := &CN(c)
				m.cold().ru = &CRu{
					kid:  c.slots.index(s)
					slot: s
					gets: gets
				}
			}
		}
		unsafe {
			mut m := &CN(ln)
			m.ru_loop = true
			if m.c.ru_s < 0 {
				m.cold().ru_s = s
			}
		}
	}
}

// jsl_ru_fits reports whether `node` is a one-block array (cx.mk_array_packed's
// layout) of `total` items whose flags the new items keep
fn jsl_ru_fits(node cx.Node, items &cx.Node, total int) bool {
	if !node.is_array_node() {
		return false
	}
	an := node.array_node()
	if isnil(an) || an.items.len != total || an.items.cap != total
		|| u64(an.items.data) != u64(voidptr(an)) + ((u64(sizeof(cx.ArrayNode)) + 7) & ~u64(7)) {
		return false
	}
	mut f := u16(0)
	for i in 0 .. total {
		it := unsafe { items[i] }
		f |= it.flags & cx.node_flag_propagated
	}
	return node.flags == f
}

// native_is_off: native code answers no call of this run — CX_NATIVE=0, or a
// test's g_native_try_off (run_compiled_y's native try and run_jsl_light read
// it alike, so the light run stands where the ordinary run stays on the tree)
@[inline]
fn native_is_off() bool {
	return native_off || g_native_try_off
}

// native_nest_live: a marked call (CN.nest_cd, exec_call_d_nested) may still be
// answered by its unit — the tier is on and the unit is not declined for good.
// A declined unit (state 3: refused host-bound, by the cache's mark or in this
// process) answers no call, and the nested path still copied the call's slots
// into a heap array and asked native_try at every call: on the connector's
// sync row, whose nested units are all refused host-bound, the tier cost
// ~1 MB of peak over CX_NATIVE=0 that way
// (https://github.com/cx-home/cx-core-code/issues/475,
// native_declined_call_peak_test.v). Such a call is evaluated as under
// CX_NATIVE=0.
@[inline]
fn native_nest_live(cd &CompiledDef) bool {
	return !native_is_off() && !native_declined(cd)
}

// native_try_off_set reads the native tier as off for this process's runs from
// now (as CX_NATIVE=0 does: no native call answers, no answer is noted for
// the compiler, the compact kernel may run), or as on again; it answers the
// setting it replaced. The conformance run reads a case tagged `interpreter`
// so (cx-core-code#341 S6): such a case states a property of this
// interpreter, and a unit the tier built for an earlier case, or one an
// async build lands during the case, must not answer its calls.
pub fn native_try_off_set(off bool) bool {
	was := g_native_try_off
	g_native_try_off = off
	return was
}

// native_try_off answers native_try_off_set's setting
pub fn native_try_off() bool {
	return g_native_try_off
}

// run_jsl_light runs a call of a compiled def whose body is a fused join with
// pure operands (cd.root jsl and jpure: slots, literals, operators, $count) over
// the call's own slots, without run_compiled_y's entry and exit — the native
// try, the run and depth guards, the effect gates, the CRun of a full run
// (https://github.com/cx-home/cx-core-code/issues/297: one such call per
// fannkuch-redux flip and rotation; the entry and exit were about a sixth of a
// worker under [par 28]). Such a body calls no def and performs no effect, and
// recurses into nothing, so none of those guards can fire inside it. none —
// and the caller runs the call the ordinary way — when a condition of the
// ordinary path would differ: native code may answer the def (native on and the
// def not declined by the native backend), a strict or typed
// run, the def bails often, its slots are not a stack frame's, or the join's
// names are not yet known to be the natives' (the site's memo, filled by an
// ordinary run). A refusal in the join answers none too (ctl bail), before any
// answer is written.
fn run_jsl_light(cd &CompiledDef, ds &Scope, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if g_jsl_probe {
		g_jsl_tries++
	}
	if isnil(cd) || isnil(ds) || isnil(cd.root) || !cd.root.jsl || !cd.root.jpure || cd.bind
		|| cd.typed || cd.impure || cd.effectful || args.len != cd.nparam
		|| cd.nslots > compiled_stack_slots_max || (cd.bails > 2 && cd.bails * 16 > cd.runs)
		|| isnil(env.state) || env.state.strict || native_strict_on
		|| (!native_is_off() && (!cd.flat || native_aot) && !native_declined(cd)) {
		return none
	}
	root := cd.root
	mut r := CRun{
		ds: unsafe { ds }
		cd: unsafe { cd }
	}
	if !jsl_memo_holds(root, &r, env) || root.c.jsl_memo.miss {
		return none
	}
	nb := usize(cd.nslots) * sizeof(cx.Node)
	p := unsafe { C.alloca(if nb == 0 { usize(sizeof(cx.Node)) } else { nb }) }
	unsafe {
		vmemset(p, 0, int(nb))
	}
	r.slots = frame_nodes(p, cd.nslots)
	crun_args_in(mut r, cd, args)
	bgen := ds.gen
	bclen := ds.closures.len
	r.bok = bok_memo_load(cd, ds)
	bok0 := r.bok
	ab := C.cx_crun_aborts()
	v, ctl := r.exec_call_d_jsl(root, mut env)
	if ctl != .val || C.cx_crun_aborts() != ab || r.has_rerr {
		return none
	}
	if r.bok != bok0 {
		bok_memo_store(cd, ds, bgen, bclen, r.bok)
	}
	cd_count(cd, true)
	if g_jsl_probe {
		g_jsl_light++
	}
	return v
}

// exec_cont_ru runs a [continue] marked ru (cn_loop_reuse;
// https://github.com/cx-home/cx-core-code/issues/297): exec_cont's values, the
// marked one a call of a def whose body is a join of slices with pure operands.
// When the slot's array is the block this [continue]'s last call answered for
// this run of the loop, and every get of the slot read it natively, the join
// may write its answer in that block — the old array is dead once the def
// answers, read by nothing but the def. Any other value, name or bail runs the
// call as exec_call_d_args runs it.
@[noinline]
// ru_spare_threads / ru_spare_stride: the per-thread tables (g_ru_spares,
// g_ru_spares2, g_ftab_pool, g_nbuf_pool, g_kf_spares) hold one entry for each of the first
// 256 threads, eight entries apart — a thread's entry on a cache line (128 B on
// arm64) no other thread's entry shares. Every spare take and put writes the
// entry: with entries side by side (a Node is 16 B) eight threads wrote one line
// and under fannkuch-redux's [par 28] the same instructions cost several times
// the cycles (https://github.com/cx-home/cx-core-code/issues/297, perf-297g
// 11-26: N=11 [par 28] user time 3.7-4.2x eleven one-thread N=10 runs, the
// samples spread over every function, none hot)
const ru_spare_threads = 256
const ru_spare_stride = 8

// ftab_pool_max / fbuf_keep_max: a thread keeps at most 16 tables and 16 yield
// buffers, and a buffer that held more than 256 items goes to the collector
// with its run (a 3,000,000-item comprehension's buffer is not kept per thread)
const ftab_pool_max = 16
const fbuf_keep_max = 256

// ftab_take answers a comprehension buffer table for a compiled run (lever 7):
// the thread's last one given back, its depth buffers empty, else none (the
// run grows its own as before)
fn ftab_take() [][]cx.Node {
	ix := ru_spare_slot()
	if ix >= 0 {
		mut st := unsafe { &g_ftab_pool[ix / ru_spare_stride] }
		if st.n > 0 {
			st.n--
			t := st.t[st.n]
			// the slot zeroed where it is: an empty array literal is an
			// allocation (16 B a take — interp-tier-i sample 11-27)
			unsafe { vmemset(&st.t[st.n], 0, int(sizeof([][]cx.Node))) }
			return t
		}
	}
	return [][]cx.Node{}
}

// ftab_give keeps a finished run's buffer table for the thread's next run: its
// buffers' items were dropped at each comprehension's end (exec_for_xb's
// epilogue), a buffer handed out as an answer was replaced by an empty one, and
// nothing reads the table past the run
fn ftab_give(t [][]cx.Node) {
	if t.cap == 0 {
		return
	}
	ix := ru_spare_slot()
	if ix < 0 {
		return
	}
	mut st := unsafe { &g_ftab_pool[ix / ru_spare_stride] }
	if st.n >= ftab_pool_max {
		return
	}
	mut tt := unsafe { t }
	for i in 0 .. tt.len {
		if tt[i].cap > fbuf_keep_max {
			tt[i] = []cx.Node{}
		} else if tt[i].len > 0 {
			unsafe { vmemset(tt[i].data, 0, tt[i].len * int(sizeof(cx.Node))) }
			tt[i].trim(0)
		}
	}
	st.t[st.n] = tt
	st.n++
}

// nbuf_take / nbuf_give: fold_for's yield buffer from the thread's stack and
// back (lever 7: a fold nested in a fold — a recursive def's [$sum [?for …]]
// over its own calls — took the one spare and the inner one made a buffer)
fn nbuf_take() []cx.Node {
	ix := ru_spare_slot()
	if ix >= 0 {
		mut st := unsafe { &g_nbuf_pool[ix / ru_spare_stride] }
		if st.n > 0 {
			st.n--
			b := st.b[st.n]
			unsafe { vmemset(&st.b[st.n], 0, int(sizeof([]cx.Node))) }
			return b
		}
	}
	return []cx.Node{}
}

fn nbuf_give(b []cx.Node) {
	if b.cap == 0 || b.cap > fbuf_keep_max {
		return
	}
	ix := ru_spare_slot()
	if ix < 0 {
		return
	}
	mut st := unsafe { &g_nbuf_pool[ix / ru_spare_stride] }
	if st.n >= ftab_pool_max {
		return
	}
	mut bb := unsafe { b }
	unsafe { vmemset(bb.data, 0, bb.len * int(sizeof(cx.Node))) }
	bb.trim(0)
	st.b[st.n] = bb
	st.n++
}

// seq_cap answers the items a packed answer block of n items holds: n rounded up
// to a power of two, at least 2 (a block given back is known by its answer's
// item count, so its capacity is this of that count — never more than it has)
fn seq_cap(n int) int {
	mut c := 2
	for c < n {
		c *= 2
	}
	return c
}

// seq_spare_take answers a zeroed block for a packed answer of n items (lever 8):
// the thread's spare when it holds n, else a new block of seq_cap(n) items
fn seq_spare_take(n int) voidptr {
	ix := ru_spare_slot()
	if ix >= 0 && n <= fbuf_keep_max {
		// the entry of n's capacity (seq_class): a block is taken for the
		// capacity it was made with and given back to that entry, so the item
		// count of the answer it last held says what it holds
		e := ix + seq_class(seq_cap(n))
		if !isnil(g_seq_spares[e].blk) {
			b := g_seq_spares[e].blk
			g_seq_spares[e].blk = unsafe { nil }
			return b
		}
	}
	return unsafe { vcalloc(cx.element_packed_bytes(seq_cap(n))) }
}

// seq_spare_give keeps a dead packed answer block as the thread's spare, zeroed
// (nothing it held stays reachable through it); the larger of it and the spare
// it replaces is kept
fn seq_spare_give(blk voidptr) {
	ix := ru_spare_slot()
	if ix < 0 || isnil(blk) {
		return
	}
	el := unsafe { &cx.Element(blk) }
	c := el.items.len
	if c <= 0 || c > fbuf_keep_max {
		return
	}
	// the block holds at least seq_cap(len) items (seq_spare_take)
	bc := seq_cap(c)
	e := ix + seq_class(bc)
	if !isnil(g_seq_spares[e].blk) {
		return
	}
	unsafe { vmemset(blk, 0, cx.element_packed_bytes(bc)) }
	g_seq_spares[e].blk = blk
	g_seq_spares[e].cap = bc
}

// seq_class answers the thread's entry (0..7, its own line of g_seq_spares:
// ru_spare_stride) for a packed block of capacity c = 2, 4, … 256. One entry
// for every capacity lost the larger block: tally's answer of five items took
// the block of eight, the next answer of three took it too and gave it back as
// a block of four (its capacity is read off the answer's item count), and the
// next five items made a new one — 288 B a tally five levels up (interp-tier-i
// probe 11-27, https://github.com/cx-home/cx-core-code/issues/297)
@[inline]
fn seq_class(c int) int {
	mut k := 0
	mut x := 2
	for x < c && k < ru_spare_stride - 1 {
		x *= 2
		k++
	}
	return k
}

// rec_block answers a record block of shape sh, its values null: one of the
// thread's dead blocks of that shape (the record slice), else a new one
@[inline]
fn rec_block(sh &cx.MapShape) &cx.ShapedMap {
	ix := ru_spare_slot()
	if ix >= 0 {
		mut sp := unsafe { &g_rec_spares[ix / ru_spare_stride] }
		for i := sp.n - 1; i >= 0; i-- {
			m := unsafe { &cx.ShapedMap(sp.blk[i]) }
			if voidptr(m.shape) == voidptr(sh) {
				sp.n--
				sp.blk[i] = sp.blk[sp.n]
				sp.blk[sp.n] = unsafe { nil }
				mut vp := unsafe { &cx.Node(voidptr(m.vals)) }
				for j in 0 .. sh.keys.len {
					unsafe {
						vp[j] = cx.mk_null()
					}
				}
				return m
			}
		}
	}
	return cx.mk_shaped_map_block(sh)
}

// rec_spares_give keeps the dead records among a dead comprehension answer's
// items (blk: its packed block, before seq_spare_give zeroes it) for the
// thread's next record builds. The caller knows every item was the fresh record
// of its own yield — built by exec_map_lit or the compact tier during that
// yield and answered as it — and that the answer died as the owned argument of
// a pure call (lever 8): nothing else holds an item, except the call's answer
// when that IS an item (ans), which stays. A record that holds anything but
// numbers is left to the collector, as is one the stack has no room for.
fn rec_spares_give(blk voidptr, ans cx.Node) {
	ix := ru_spare_slot()
	if ix < 0 || isnil(blk) {
		return
	}
	mut sp := unsafe { &g_rec_spares[ix / ru_spare_stride] }
	mut keep := unsafe { voidptr(nil) }
	if ans.map_is_shaped() {
		keep = voidptr(ans.shaped_map())
	}
	el := unsafe { &cx.Element(blk) }
	outer: for it in el.items {
		if sp.n >= rec_spare_max {
			return
		}
		if !it.map_is_shaped() || !kernel_rec_imm(it) {
			continue
		}
		b := voidptr(it.shaped_map())
		if b == keep {
			continue
		}
		for i in 0 .. sp.n {
			if sp.blk[i] == b {
				continue outer
			}
		}
		sp.blk[sp.n] = b
		sp.n++
	}
}

// ru_spare_slot answers this thread's index in g_ru_spares, -1 when the table
// is full (the thread runs as before lever 3a)
fn ru_spare_slot() int {
	if g_ru_spare_ix == 0 {
		// an index a [par] worker gave back at its end first (ru_spare_release)
		mut got := -1
		if g_ru_free_n > 0 {
			for C.atomic_exchange_u32(voidptr(&g_ru_free_lock), 1) != 0 {
			}
			if g_ru_free_n > 0 {
				g_ru_free_n--
				got = int(g_ru_free[g_ru_free_n])
			}
			C.atomic_store_u32(voidptr(&g_ru_free_lock), 0)
		}
		if got >= 0 {
			g_ru_spare_ix = got * ru_spare_stride + 1
		} else {
			i := C.atomic_fetch_add_u64(voidptr(&g_ru_spare_next), 1)
			g_ru_spare_ix = if i < ru_spare_threads { int(i) * ru_spare_stride + 1 } else { -1 }
		}
	}
	return g_ru_spare_ix - 1
}

// ru_spare_release gives this thread's index in the per-thread tables back at
// the thread's end (par_worker_end), its entries emptied
// (https://github.com/cx-home/cx-examples/issues/249): an index was taken for
// good, so every [par] map's new workers took new ones — after 256 threads a
// worker had none (no spare block, no kept buffer table: it ran as before the
// levers), the first 256 workers' kept tables and buffers stayed reachable
// from the tables for the life of the process, and the tables themselves
// (g_ftab_pool and g_nbuf_pool are 133 KB each) were written end to end where
// 28 live workers need 28 entries (mandelbrot 16000 interpreted on box-2: 19
// more 16 KB pages of the cli's __DATA dirty after ten maps than after none).
// The next thread that asks takes the index (ru_spare_slot). A thread with no
// index, or the full table's -1, gives nothing back.
fn ru_spare_release() {
	if g_ru_spare_ix <= 0 {
		return
	}
	ix := g_ru_spare_ix - 1
	e := ix / ru_spare_stride
	g_ru_spare_ix = 0
	unsafe {
		vmemset(&g_ru_spares[ix], 0, int(sizeof(cx.Node)) * ru_spare_stride)
		vmemset(&g_ru_spares2[ix], 0, int(sizeof(cx.Node)) * ru_spare_stride)
		vmemset(&g_kf_spares[ix], 0, int(sizeof(cx.Node)) * ru_spare_stride)
		vmemset(&g_seq_spares[ix], 0, int(sizeof(SeqSpare)) * ru_spare_stride)
		vmemset(&g_ftab_pool[e], 0, int(sizeof(FtabStack)))
		vmemset(&g_nbuf_pool[e], 0, int(sizeof(NbufStack)))
		vmemset(&g_rec_spares[e], 0, int(sizeof(RecSpares)))
	}
	for C.atomic_exchange_u32(voidptr(&g_ru_free_lock), 1) != 0 {
	}
	if g_ru_free_n < ru_spare_threads {
		g_ru_free[g_ru_free_n] = u16(e)
		g_ru_free_n++
	}
	C.atomic_store_u32(voidptr(&g_ru_free_lock), 0)
}

// ru_spare_put keeps the block of a reuse loop's slot as the thread's spare when
// the loop broke with v and nothing can read the block after: the loop is its
// def's whole body (the run answers v next and its slots die with it), v is a
// number or a bool (it holds no block), and the slot holds the block the
// loop's own join made or wrote (r.ru_blk; read only natively, by the join's
// operands or by the break: cn_loop_reuse). The block a spare replaces is left to
// the collector.
fn (mut r CRun) ru_spare_put(n &CN, v cx.Node) {
	blk := r.ru_blk
	r.ru_blk = unsafe { nil }
	if isnil(r.cd) || voidptr(r.cd.root) != voidptr(n) || !isnil(r.cap) || r.hosted
		|| !(v.is_int() || v.is_float() || v.is_bool()) {
		return
	}
	for s in n.slots {
		b := r.slots[s]
		if b.is_array_node() && b.array_id() == blk {
			ix := ru_spare_slot()
			if ix >= 0 {
				// the first empty entry, else the first (the block it held is
				// left to the collector)
				for j in 0 .. ru_spare_depth {
					mut e := ru_spare_at(ix, j)
					if !e.is_array_node() {
						unsafe {
							*e = b
						}
						return
					}
				}
				g_ru_spares[ix] = b
			}
			return
		}
	}
}

// ru_spare_take hands the thread's spare to a reuse [continue]'s first flip when
// its gets read the slot natively (as an offer of the loop's own block needs);
// the spare leaves the table, so no other run can write it
fn ru_spare_take(ru &CRu, r &CRun, env &MatchEnv) (cx.Node, bool) {
	ix := ru_spare_slot()
	if ix < 0 {
		return cx.Node{}, false
	}
	mut at := -1
	for j in 0 .. ru_spare_depth {
		if ru_spare_at(ix, j).is_array_node() {
			at = j
			break
		}
	}
	if at < 0 {
		return cx.Node{}, false
	}
	for g in ru.gets {
		if !jsl_memo_holds(g, r, env) || g.c.jsl_memo.miss {
			return cx.Node{}, false
		}
	}
	mut e := ru_spare_at(ix, at)
	b := *e
	unsafe {
		*e = cx.Node{}
	}
	return b, true
}

// ru_spare_back returns a spare the join did not write (ru_spare_give: a dead
// block goes to an empty entry of the thread's, or to the collector)
fn ru_spare_back(b cx.Node) {
	ru_spare_give(b)
}

fn ru_spare_give(b cx.Node) {
	ix := ru_spare_slot()
	// an array held as its items alone (cx.mk_array_inline) is never a spare
	if ix < 0 || b.array_is_inline() {
		return
	}
	// a block is in the table once: a join writes a spare it takes, and a
	// block held twice would be taken by two answers
	blk := b.array_id()
	if g_kf_spares[ix].is_array_node() && g_kf_spares[ix].array_id() == blk {
		return
	}
	mut free := -1
	for j in 0 .. ru_spare_depth {
		e := ru_spare_at(ix, j)
		if !e.is_array_node() {
			if free < 0 {
				free = j
			}
		} else if e.array_id() == blk {
			return
		}
	}
	if free >= 0 {
		mut e := ru_spare_at(ix, free)
		unsafe {
			*e = b
		}
	}
}

// ru_spare_depth / ru_spare_at: a thread's spare blocks are the sixteen entries
// of its own in g_ru_spares and g_ru_spares2 (eight in each: ru_spare_stride's
// line, which no other thread's entries share). Two entries served a recursion
// two levels above its leaf: fannkuch-redux's tally holds one rotation a level,
// so the rotations made five levels up and above found the table full when they
// died and empty when the next was made (~270 B each, 15 B a permutation —
// interp-tier-i probe 11-27, https://github.com/cx-home/cx-core-code/issues/297)
const ru_spare_depth = 16

@[inline]
fn ru_spare_at(ix int, j int) &cx.Node {
	if j < ru_spare_stride {
		return unsafe { &g_ru_spares[ix + j] }
	}
	return unsafe { &g_ru_spares2[ix + j - ru_spare_stride] }
}

// ru_arg_own (lever 4b, https://github.com/cx-home/cx-core-code/issues/297)
// answers the owned argument block g_ru_arg (taken) when the root reuse loop n
// starts its marked slot from it and nothing else can read it: the slot's
// starting value reads a slot holding that block, read by no other starting
// value, and in the body only as the marked slot itself (cn_loop_reuse: gets, a
// break, the marked [continue]s' operands) or not at all. nil otherwise.
fn (mut r CRun) ru_arg_own(n &CN) voidptr {
	own := g_ru_arg
	g_ru_arg = unsafe { nil }
	i := n.slots.index(n.c.ru_s)
	body_ix := n.kids.len - 1
	if i < 0 || i >= body_ix {
		return unsafe { nil }
	}
	k := n.kids[i]
	if k.k != .local || k.slot < 0 || k.slot >= r.slots.len {
		return unsafe { nil }
	}
	b := r.slots[k.slot]
	if !b.is_array_node() || b.array_id() != own {
		return unsafe { nil }
	}
	for j, kk in n.kids {
		if j == i || (j == body_ix && k.slot == n.c.ru_s) {
			continue
		}
		if cn_reads_slot(kk, k.slot) {
			return unsafe { nil }
		}
	}
	return own
}

// ru_spare_fit takes the thread's spare block that `total` items with these
// flags fit (jsl_ru_fits), for a pure join's fresh answer (lever 4b): a spare
// is held by no one, and it leaves the table as it is taken
fn ru_spare_fit(items &cx.Node, total int) (cx.Node, bool) {
	ix := ru_spare_slot()
	if ix < 0 {
		return cx.Node{}, false
	}
	for j in 0 .. ru_spare_depth {
		mut e := ru_spare_at(ix, j)
		if jsl_ru_fits(*e, items, total) {
			b := *e
			unsafe {
				*e = cx.Node{}
			}
			return b, true
		}
	}
	return cx.Node{}, false
}

fn (mut r CRun) exec_cont_ru(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	ru := n.c.ru
	mut tmp := [8]cx.Node{}
	for i, k in n.kids {
		mut v := cx.Node{}
		mut cv := CCtl.val
		if i == ru.kid {
			v, cv = r.exec_ru_call(n, k, ru, mut env)
		} else {
			v, cv = r.exec(k, mut env)
		}
		if cv != .val {
			return v, cv
		}
		if v.is_element() && !crun_carrier_is_array(v) {
			return cx.Node{}, CCtl.bail
		}
		tmp[i] = v
	}
	for i, s in n.slots {
		r.slot_set(s, tmp[i])
	}
	return cx.Node{}, CCtl.cont
}

fn (mut r CRun) exec_ru_call(n &CN, k &CN, ru &CRu, mut env MatchEnv) (cx.Node, CCtl) {
	b := r.slots[ru.slot]
	mut offer := r.ru_key == voidptr(n) && !isnil(r.ru_blk) && b.is_array_node()
		&& b.array_id() == r.ru_blk
	if offer {
		for g in ru.gets {
			if !jsl_memo_holds(g, r, env) || g.c.jsl_memo.miss {
				offer = false
				break
			}
		}
	}
	first := r.ru_key != voidptr(n) || isnil(r.ru_blk)
	r.ru_blk = unsafe { nil }
	mut buf := [4]cx.Node{}
	for i, a in k.kids {
		if a.k == .local {
			buf[i] = r.slots[a.slot]
			continue
		}
		v, cv := r.exec(a, mut env)
		if cv != .val {
			return v, cv
		}
		buf[i] = v
	}
	args := frame_nodes(unsafe { &buf[0] }, k.kids.len)
	clp, cc := r.call_d_closure(k, args, mut env)
	if cc != .val || isnil(clp) {
		return r.exec_call_d_args(k, args, mut env)
	}
	cd := clp.compiled()
	if isnil(cd) || cd.bind || isnil(cd.root) || !cd.root.jsl || !cd.root.jpure
		|| clp.fwd_native() != '' || clp.partial_target().len != 0 || clp.operator_head() != ''
		|| clp.builtin_name != '' || clp.captured_len() != 0 || !isnil(env.eval_budget)
		|| (env.state.strict && clp.returns_type != '') {
		if ru.gets.len == 0 && kf_callee_ok(clp, cd, env) {
			return r.exec_ru_fresh(n, k, b, cd, args, mut env)
		}
		return r.exec_call_d_args(k, args, mut env)
	}
	// a loop run's first flip: the caller's array is never written, the
	// thread's spare block may be (ru_spare_take; lever 3a)
	mut spare := cx.Node{}
	mut spared := false
	if !offer && first {
		spare, spared = ru_spare_take(ru, r, env)
	}
	g_ru_cd = voidptr(cd)
	g_ru_node = if offer { b } else if spared { spare } else { cx.Node{} }
	g_ru_offer = offer || spared
	g_ru_out = unsafe { nil }
	g_ru_wrote = false
	mut res := ?cx.Node(none)
	if lv := run_jsl_light(cd, clp.defining_scope, args, mut env) {
		res = lv
	} else if !g_ru_wrote {
		res = run_compiled_x(cd, clp.defining_scope, unsafe { &map[string]cx.Node(nil) }, args,
			true, mut env)
	}
	out := g_ru_out
	wrote := g_ru_wrote
	g_ru_cd = unsafe { nil }
	g_ru_node = cx.Node{}
	g_ru_out = unsafe { nil }
	g_ru_wrote = false
	if spared {
		if wrote {
			if g_jsl_probe {
				g_ru_spare_used++
			}
		} else {
			// not written: still no one's
			ru_spare_back(spare)
		}
	}
	v := res or {
		if wrote {
			// never: the join writes as its run's last step
			return cx.Node{}, CCtl.bail
		}
		return r.exec_call_d_args(k, args, mut env)
	}
	if v.is_element() && is_err_value(v) {
		if is_resource_refusal_text(err_value_summary(v)) {
			r.rerr = v
			r.has_rerr = true
		}
		return cx.Node{}, CCtl.bail
	}
	if !isnil(out) && v.is_array_node() && v.array_id() == out {
		r.ru_key = voidptr(n)
		r.ru_blk = out
	}
	return v, CCtl.val
}

// exec_call_d_jsl runs a call_d marked jsl
// (https://github.com/cx-home/cx-core-code/issues/297): when the join, every
// subarray and every reverse resolve to cx-stdlib/array's forwarders the natives
// answer (jsl_fwd) and every piece's operands are a plain array and a position
// and a length subarray answers, the joined array is made at its final size,
// each piece copied once from its source (reversed in the copy for a reverse) —
// what arr_native_join answers over the pieces arr_native_subarray and
// arr_native_reverse answer, without them or the sequence holding them. A
// fannkuch-redux worker made four arrays per flip and four per rotation: the
// array verbs were 38 % of its samples, allocation 27 %, collection 14 %.
// Otherwise every call runs as exec_call_d_small runs it, over the operands
// already evaluated (none twice); a name that does not resolve so runs the
// whole call the ordinary way before any operand is read.
@[noinline]
fn (mut r CRun) exec_call_d_jsl(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if g_jsl_probe {
		g_jsl_enters++
	}
	if isnil(env.state) {
		return r.exec_call_d_any(n, mut env)
	}
	sq := n.kids[0]
	// the reuse token is this run's root join's (exec_cont_ru): taken before any
	// operand runs, so no other join sees it
	mut ru_take := false
	mut ru_offer := false
	mut ru_node := cx.Node{}
	mut ru_ab := u64(0)
	if !isnil(g_ru_cd) && g_ru_cd == voidptr(r.cd) && voidptr(r.cd.root) == voidptr(n) && n.jpure {
		ru_take = true
		ru_offer = g_ru_offer
		ru_node = g_ru_node
		g_ru_cd = unsafe { nil }
		g_ru_node = cx.Node{}
		ru_ab = C.cx_crun_aborts()
	}
	if !jsl_memo_holds(n, r, env) {
		if g_jsl_probe {
			g_jsl_checks++
		}
		mgen := if isnil(r.ds) { u64(0) } else { r.ds.gen }
		mclen := if isnil(r.ds) { 0 } else { r.ds.closures.len }
		pj, cj := r.call_d_closure(n, crun_no_nodes, mut env)
		if !jsl_fwd(pj, cj, 'arr-join', 1, mut env) {
			return r.exec_call_d_any(n, mut env)
		}
		for p in sq.kids {
			mut s := p
			if p.kids.len == 1 {
				pr, cr := r.call_d_closure(p, crun_no_nodes, mut env)
				if !jsl_fwd(pr, cr, 'arr-reverse', 1, mut env) {
					return r.exec_call_d_any(n, mut env)
				}
				s = p.kids[0]
			}
			ps, cs := r.call_d_closure(s, crun_no_nodes, mut env)
			if !jsl_fwd(ps, cs, 'arr-subarray', 3, mut env) {
				return r.exec_call_d_any(n, mut env)
			}
		}
		jsl_memo_store(n, r, env, mgen, mclen)
	}
	np := sq.kids.len
	mut av := [12]cx.Node{}
	mut from := [4]int{}
	mut upto := [4]int{}
	// each piece's items as jsl_span found them (their first item's address):
	// the copy below reads them in place — a second arr_value_items per piece
	// ran meta_unwrap and arr_pvec_of again at every flip (cx-core-code#297).
	// Addresses, not arrays: V builds a fixed array of arrays with an empty
	// array literal per element, a heap block each.
	mut its := unsafe { [jsl_max_pieces]voidptr{} }
	mut fast := true
	mut total := 0
	for i in 0 .. np {
		p := sq.kids[i]
		s := if p.kids.len == 1 { p.kids[0] } else { p }
		for j in 0 .. 3 {
			k := s.kids[j]
			if k.k == .local {
				// a slot read as it is (exec_call_d_small's reading)
				av[i * 3 + j] = r.slots[k.slot]
				continue
			}
			v, cv := r.exec(k, mut env)
			if cv != .val {
				return v, cv
			}
			av[i * 3 + j] = v
		}
		if fast {
			if pits, f, u := jsl_span(av[i * 3], av[i * 3 + 1], av[i * 3 + 2]) {
				its[i] = pits.data
				from[i] = f
				upto[i] = u
				total += u - f
			} else {
				fast = false
			}
		}
	}
	if fast && total > 0 && total <= jsl_pack_max {
		// the pieces gathered on the stack, then ONE heap block for the answer:
		// the ArrayNode with its items inside (cx.mk_array_packed; fix 5 — the
		// items buffer and the box were two blocks a flip)
		mut buf := [jsl_pack_max]cx.Node{}
		mut w := 0
		for i in 0 .. np {
			items := unsafe { &cx.Node(its[i]) }
			if sq.kids[i].kids.len == 1 {
				for x := upto[i] - 1; x >= from[i]; x-- {
					buf[w] = unsafe { items[x] }
					w++
				}
			} else {
				for x in from[i] .. upto[i] {
					buf[w] = unsafe { items[x] }
					w++
				}
			}
		}
		if ru_take {
			if ru_offer && C.cx_crun_aborts() == ru_ab && jsl_ru_fits(ru_node, unsafe { &buf[0] }, total) {
				// the loop's own dead array of this length: the answer in its block
				an := ru_node.array_node()
				$if vgc_concurrent ? {
					vgc_wb_store_into(voidptr(an))
				}
				unsafe { vmemcpy(an.items.data, &buf[0], total * int(sizeof(cx.Node))) }
				g_ru_out = voidptr(an)
				g_ru_wrote = true
				if g_jsl_probe {
					g_jsl_runs++
					g_jsl_reused++
				}
				return ru_node, CCtl.val
			}
		}
		if !ru_take {
			// lever 4b: a dead block of the thread's spare table this answer
			// fits (no one holds a spare; it leaves the table as it is taken)
			sp, spared := ru_spare_fit(unsafe { &buf[0] }, total)
			if spared {
				an := sp.array_node()
				$if vgc_concurrent ? {
					vgc_wb_store_into(voidptr(an))
				}
				unsafe { vmemcpy(an.items.data, &buf[0], total * int(sizeof(cx.Node))) }
				g_jsl_fresh = voidptr(an)
				if g_jsl_probe {
					g_jsl_runs++
					jsl_probe_one_block(sp)
				}
				return sp, CCtl.val
			}
		}
		res := cx.mk_array_packed(frame_nodes(unsafe { &buf[0] }, total))
		if ru_take {
			g_ru_out = res.array_id()
		} else {
			g_jsl_fresh = res.array_id()
		}
		if g_jsl_probe {
			g_jsl_runs++
			jsl_probe_one_block(res)
		}
		return res, CCtl.val
	}
	if fast {
		mut out := []cx.Node{cap: total}
		for i in 0 .. np {
			items := unsafe { &cx.Node(its[i]) }
			if sq.kids[i].kids.len == 1 {
				for x := upto[i] - 1; x >= from[i]; x-- {
					out << unsafe { items[x] }
				}
			} else {
				for x in from[i] .. upto[i] {
					out << unsafe { items[x] }
				}
			}
		}
		res := arr_native_rebuild(out)
		if g_jsl_probe {
			g_jsl_runs++
			jsl_probe_one_block(res)
		}
		return res, CCtl.val
	}
	mut items := []cx.Node{cap: np}
	for i in 0 .. np {
		p := sq.kids[i]
		s := if p.kids.len == 1 { p.kids[0] } else { p }
		mut v, mut c := r.exec_call_d_args(s, frame_nodes(unsafe { &av[i * 3] }, 3), mut env)
		if c != .val {
			return v, c
		}
		if p.kids.len == 1 {
			mut one := [1]cx.Node{}
			one[0] = v
			v, c = r.exec_call_d_args(p, frame_nodes(unsafe { &one[0] }, 1), mut env)
			if c != .val {
				return v, c
			}
		}
		ast := sq.c.asts[i]
		if is_absence_node(v) && !(ast is cx.ProgramLiteral && ast.kind == .sequence_lit) {
			continue
		}
		items << bare_collection_item_string(ast, v)
	}
	mut one := [1]cx.Node{}
	one[0] = cx.mk_element(cx.Element{
		name:  seq_marker_name
		attrs: unsafe { crun_no_attrs }
		items: items
	})
	return r.exec_call_d_args(n, frame_nodes(unsafe { &one[0] }, 1), mut env)
}

// exec_call_d_jfat runs a call_d marked jfat: the fused join first
// (exec_join_find_all_text), else the call as exec_node runs every call_d. Its
// own frame, reached by a bare return: exec_node is a frame of every level of a
// compiled recursion, and the wasm build compiles it at -O0 (eval_join_find_all_text's note).
@[noinline]
fn (mut r CRun) exec_call_d_jfat(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	jv, joined := r.exec_join_find_all_text(n, '', '', mut env)
	if joined {
		return jv, CCtl.val
	}
	if !isnil(n.c.nest_cd) && native_nest_live(n.c.nest_cd) && !r.hosted && !r.eff_ok
		&& (isnil(env.state) || !env.state.strict) {
		return r.exec_call_d_nested(n, mut env)
	}
	return r.exec_call_d_any(n, mut env)
}

// exec_join_find_all_text is the walker's fused join (eval_join_find_all_text;
// strings.md §3.5, re.md §4.2) for a compiled call marked jfat: each match's
// text written into the join's buffer as the match is found, no member and no
// sequence of them made — a def's body ran compiled (reverse-complement's
// `reversed`) and made every one of 2,080,000 lines a member, then the join.
// Both calls resolve as the compiled call resolves them (call_d_closure) and
// must be the ones the fused join answers for (join_find_all_text_answers);
// (value, true) when it answers, else (_, false): only literals and names were
// read, and the call runs as every call_d does. `pre` and `suf` are written
// before and after the joined text in its buffer (exec_concat_jfat).
@[noinline]
fn (mut r CRun) exec_join_find_all_text(n &CN, pre string, suf string, mut env MatchEnv) (cx.Node, bool) {
	ic := n.kids[0]
	rx, c1 := r.exec(ic.kids[0], mut env)
	if c1 != .val {
		return cx.Node{}, false
	}
	sv, c2 := r.exec(ic.kids[1], mut env)
	if c2 != .val {
		return cx.Node{}, false
	}
	sepv, c3 := r.exec(n.kids[1], mut env)
	if c3 != .val {
		return cx.Node{}, false
	}
	pf, cf := r.call_d_closure(ic, [rx, sv], mut env)
	if cf != .val || isnil(pf) {
		return cx.Node{}, false
	}
	pj, cj := r.call_d_closure(n, [sepv], mut env)
	if cj != .val || isnil(pj) {
		return cx.Node{}, false
	}
	if !join_find_all_text_answers(pj, pf, []string{}, []string{}, mut env) {
		return cx.Node{}, false
	}
	// no case verb reads this join's buffer (join_want is the walker's
	// eval_join_cased's, around a call it evaluates itself)
	jw := env.join_want
	env.join_want = false
	res := re_join_find_all_text_call(rx, sv, sepv, pre, suf, mut env) or {
		env.join_want = jw
		env.join_fresh = unsafe { nil }
		return cx.Node{}, false
	}
	env.join_want = jw
	return res, true
}

// call_d_run runs a resolved compiled call (call_d_closure); a resource
// refusal it answers rides out of the run (r.rerr), any other err bails.
fn (mut r CRun) call_d_run(clp &Closure, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	res := compiled_call_closure(clp, args, mut env) or { return cx.Node{}, CCtl.bail }
	if res.is_element() && is_err_value(res) {
		if is_resource_refusal_text(err_value_summary(res)) {
			r.rerr = res
			r.has_rerr = true
		}
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// fwd_windows_lazy: the call resolves to cx-stdlib/array's windows, which
// forward_native_fast would answer by arr_native_windows over these
// arguments (its conditions, without the call), and the arguments are an
// array and an int K with 1 <= K <= its size — the items and K a generator
// walks window by window (exec_for), none otherwise.
fn fwd_windows_lazy(c &Closure, args []cx.Node, mut env MatchEnv) ?([]cx.Node, int) {
	if c.fwd_native() != 'arr-windows' || c.partial_target().len > 0 || c.operator_head() != ''
		|| c.builtin_name != '' || isnil(env.state) || env.state.strict
		|| args.len != 2 || c.param_specs.len != 2 {
		return none
	}
	for a in args {
		if a.is_lazy_record() || (a.is_element() && is_err_value(a)) {
			return none
		}
	}
	ds := env.call_scope_of(c.defining_scope)
	if ds != unsafe { nil } && (c.fwd_native() in ds.closures || c.fwd_native() in ds.bindings) {
		return none
	}
	if c.captured_len() > 0 && c.fwd_native() in c.captures() {
		return none
	}
	items := arr_native_items(args[0]) or { return none }
	u := meta_unwrap(args[1])
	if !u.is_scalar_node() || u.scalar_kind() != .int_type || !u.scalar_value().is_int() {
		return none
	}
	k := u.scalar_value().int_value()
	if k < 1 || k > i64(items.len) {
		return none
	}
	return items, int(k)
}

// exec_nary is an n-ary + - * over int / float scalars, folded as
// classify_arith's lanes do: every operand an int → the checked i64 fold, any
// float → the f64 fold from the operation's identity over every operand in
// order. Anything else — or an int overflow — bails.
fn (mut r CRun) exec_nary(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.kids.len > 8 {
		return r.exec_nary_heap(n, mut env)
	}
	// cx-private#1836: the operands of a short operation sit in a fixed
	// array on the stack — the [cap] array this built per operation was an
	// allocation per `[+ 1 a b]` (binary-trees' check: one per node)
	//
	// cx-examples#249: the operands first, as nodes; when every one is a
	// float-typed scalar the f64 fold runs here over their payloads — the
	// ScalarNode built per operand and the fixed array of them zeroed per
	// operation were most of exec_nary's tenth of mandelbrot's interpreted
	// samples (`[* 2.0e0 $zr $zi]` once a step). The fold is nary_fold's
	// float lane, the same order and identity. A compiled operand is pure,
	// so evaluating every operand before a bail observes nothing.
	mut nodes := [8]cx.Node{}
	mut all_float := true
	for i, k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if v.nkind != .scalar_node || v.skind != .float_type {
			all_float = false
		}
		nodes[i] = v
	}
	if all_float {
		// from the first operand (fused_arith.v: no identity add)
		mut acc := crun_float_payload(nodes[0])
		for i in 1 .. n.kids.len {
			f := crun_float_payload(nodes[i])
			if n.op == .sub {
				acc -= f
			} else if n.op == .mul {
				acc *= f
			} else {
				acc += f
			}
		}
		return cx.mk_float(acc), CCtl.val
	}
	mut vals := [8]cx.ScalarNode{}
	mut any_float := false
	for i in 0 .. n.kids.len {
		v := nodes[i]
		if !v.is_scalar_node() {
			return cx.Node{}, CCtl.bail
		}
		sn := v.scalar_node()
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			any_float = true
		} else if !(sn.data_type == cx.ScalarType.int_type && sn.value.is_int()) {
			return cx.Node{}, CCtl.bail
		}
		vals[i] = sn
	}
	// the operands handed over in place: slicing the fixed array
	// (`vals[..len]`) copied it into a fresh heap array per operation
	mut vs := unsafe { crun_no_scalars }
	unsafe {
		vs.data = &vals[0]
		vs.len = n.kids.len
		vs.cap = n.kids.len
		// no .managed: the operands have no array data header (frame_nodes)
		vs.flags = .nogrow | .nofree
	}
	return nary_fold(n.op, vs, any_float)
}

fn (mut r CRun) exec_nary_heap(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut vals := []cx.ScalarNode{cap: n.kids.len}
	mut any_float := false
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if !v.is_scalar_node() {
			return cx.Node{}, CCtl.bail
		}
		sn := v.scalar_node()
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			any_float = true
		} else if !(sn.data_type == cx.ScalarType.int_type && sn.value.is_int()) {
			return cx.Node{}, CCtl.bail
		}
		vals << sn
	}
	return nary_fold(n.op, vals, any_float)
}

// cn_product: a written product of two or more operands (fused_arith.v)
@[inline]
fn cn_product(k &CN) bool {
	return k.k == .op && k.op == .mul && k.kids.len >= 2
}

fn cn_has_product(n &CN) bool {
	for k in n.kids {
		if cn_product(k) {
			return true
		}
	}
	return false
}

// exec_product is a product operand of a + / -: its own value (nary_fold's)
// and, for a float product, its fused factors (fused_arith.v). took false:
// an operand that is not an int or a float scalar (a bigint, a decimal, a
// string) — the caller answers the op on its own paths, as before; the
// operands are pure, so their second evaluation observes nothing.
fn (mut r CRun) exec_product(k &CN, mut env MatchEnv) (cx.Node, FPend, CCtl, bool) {
	if k.kids.len > 8 {
		return r.exec_product_heap(k, mut env)
	}
	// cx-examples#249: the operands and their f64 lanes in fixed arrays on
	// the stack, handed over in place (crun_scalars_at), as exec_nary's — the
	// two heap arrays built here per product were most of mandelbrot's
	// ~200 B a pixel (`[+ [* 8 \$j] \$k]`)
	mut sv := [8]cx.ScalarNode{}
	mut any_float := false
	for i, kk in k.kids {
		v, cv := r.exec(kk, mut env)
		if cv != .val {
			return v, FPend{}, cv, true
		}
		if !v.is_scalar_node() {
			return cx.Node{}, FPend{}, CCtl.val, false
		}
		sn := v.scalar_node()
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			any_float = true
		} else if !(sn.data_type == cx.ScalarType.int_type && sn.value.is_int()) {
			return cx.Node{}, FPend{}, CCtl.val, false
		}
		sv[i] = sn
	}
	n := k.kids.len
	if !any_float {
		v, cv := nary_fold(.mul, crun_scalars_at(&sv[0], n), false)
		return v, FPend{}, cv, true
	}
	mut fa := [8]f64{}
	for i in 0 .. n {
		fa[i] = scalar_f64_lane(sv[i]) or { return cx.Node{}, FPend{}, CCtl.val, false }
	}
	p := product_prefix_last(crun_f64s_at(&fa[0], n))
	return cx.mk_float(p.a * p.b), p, CCtl.val, true
}

// exec_product_heap is exec_product for a product of more than eight operands.
fn (mut r CRun) exec_product_heap(k &CN, mut env MatchEnv) (cx.Node, FPend, CCtl, bool) {
	mut vals := []cx.ScalarNode{cap: k.kids.len}
	mut any_float := false
	for kk in k.kids {
		v, cv := r.exec(kk, mut env)
		if cv != .val {
			return v, FPend{}, cv, true
		}
		if !v.is_scalar_node() {
			return cx.Node{}, FPend{}, CCtl.val, false
		}
		sn := v.scalar_node()
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			any_float = true
		} else if !(sn.data_type == cx.ScalarType.int_type && sn.value.is_int()) {
			return cx.Node{}, FPend{}, CCtl.val, false
		}
		vals << sn
	}
	if !any_float {
		v, cv := nary_fold(.mul, vals, false)
		return v, FPend{}, cv, true
	}
	mut fs := []f64{cap: vals.len}
	for sn in vals {
		fs << scalar_f64_lane(sn) or { return cx.Node{}, FPend{}, CCtl.val, false }
	}
	p := product_prefix_last(fs)
	return cx.mk_float(p.a * p.b), p, CCtl.val, true
}

// exec_nary_fused is exec_nary for a + / - with a written product operand
// (cn_has_product): the operands as before, a product's fused factors kept,
// the float lane fused_fold's (fused_arith.v), the int lane nary_fold's.
// took false: an operand of another kind — the caller's own paths answer
// the op as before (exec_product).
fn (mut r CRun) exec_nary_fused(n &CN, mut env MatchEnv) (cx.Node, CCtl, bool) {
	if n.kids.len > 8 {
		return r.exec_nary_fused_heap(n, mut env)
	}
	// cx-examples#249: operands, pending factors and f64 lanes in fixed
	// arrays on the stack (exec_product's note) — no heap array an operation
	mut sv := [8]cx.ScalarNode{}
	mut pa := [8]FPend{}
	mut any_float := false
	for i, k in n.kids {
		mut v := cx.Node{}
		if cn_product(k) {
			pv, p, cv, took := r.exec_product(k, mut env)
			if !took {
				return cx.Node{}, CCtl.val, false
			}
			if cv != .val {
				return pv, cv, true
			}
			v = pv
			pa[i] = p
		} else {
			ev, cv := r.exec(k, mut env)
			if cv != .val {
				return ev, cv, true
			}
			v = ev
		}
		if !v.is_scalar_node() {
			return cx.Node{}, CCtl.val, false
		}
		sn := v.scalar_node()
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			any_float = true
		} else if !(sn.data_type == cx.ScalarType.int_type && sn.value.is_int()) {
			return cx.Node{}, CCtl.val, false
		}
		sv[i] = sn
	}
	cnt := n.kids.len
	if !any_float {
		v, cv := nary_fold(n.op, crun_scalars_at(&sv[0], cnt), false)
		return v, cv, true
	}
	mut xa := [8]f64{}
	for i in 0 .. cnt {
		xa[i] = scalar_f64_lane(sv[i]) or { return cx.Node{}, CCtl.val, false }
	}
	return cx.mk_float(fused_fold(n.op == .sub, crun_f64s_at(&xa[0], cnt), crun_fpends_at(&pa[0],
		cnt))), CCtl.val, true
}

// exec_nary_fused_heap is exec_nary_fused for more than eight operands.
fn (mut r CRun) exec_nary_fused_heap(n &CN, mut env MatchEnv) (cx.Node, CCtl, bool) {
	mut vals := []cx.ScalarNode{cap: n.kids.len}
	mut pend := []FPend{len: n.kids.len}
	mut any_float := false
	for i, k in n.kids {
		mut v := cx.Node{}
		if cn_product(k) {
			pv, p, cv, took := r.exec_product(k, mut env)
			if !took {
				return cx.Node{}, CCtl.val, false
			}
			if cv != .val {
				return pv, cv, true
			}
			v = pv
			pend[i] = p
		} else {
			ev, cv := r.exec(k, mut env)
			if cv != .val {
				return ev, cv, true
			}
			v = ev
		}
		if !v.is_scalar_node() {
			return cx.Node{}, CCtl.val, false
		}
		sn := v.scalar_node()
		if sn.data_type == cx.ScalarType.float_type && sn.value.is_float() {
			any_float = true
		} else if !(sn.data_type == cx.ScalarType.int_type && sn.value.is_int()) {
			return cx.Node{}, CCtl.val, false
		}
		vals << sn
	}
	if !any_float {
		v, cv := nary_fold(n.op, vals, false)
		return v, cv, true
	}
	mut xs := []f64{cap: vals.len}
	for sn in vals {
		xs << scalar_f64_lane(sn) or { return cx.Node{}, CCtl.val, false }
	}
	return cx.mk_float(fused_fold(n.op == .sub, xs, pend)), CCtl.val, true
}

// nary_fold folds exec_nary's operands: every one an int → the checked i64
// fold, any float → the f64 fold from the first operand in order
// (fused_arith.v: no identity add).
fn nary_fold(op COp, vals []cx.ScalarNode, any_float bool) (cx.Node, CCtl) {
	if any_float {
		mut acc := 0.0
		for i, sn in vals {
			f := scalar_f64_lane(sn) or { return cx.Node{}, CCtl.bail }
			if i == 0 {
				acc = f
			} else if op == .sub {
				acc -= f
			} else if op == .mul {
				acc *= f
			} else {
				acc += f
			}
		}
		return cx.mk_float(acc), CCtl.val
	}
	mut acc := vals[0].value.int_value()
	for i := 1; i < vals.len; i++ {
		x := vals[i].value.int_value()
		acc = match op {
			.add { checked_add_i64(acc, x) or { return cx.Node{}, CCtl.bail } }
			.sub { checked_sub_i64(acc, x) or { return cx.Node{}, CCtl.bail } }
			else { checked_mul_i64(acc, x) or { return cx.Node{}, CCtl.bail } }
		}
	}
	return int_scalar_node(acc), CCtl.val
}

// compiled_scalar_eq is `=` for the pairs whose answer is plain: two int-typed
// ints, two float-typed floats (IEEE: a NaN is unequal), two bools; none for
// every other pair (the walker's nodes_equal decides those).
fn compiled_scalar_eq(a cx.ScalarNode, b cx.ScalarNode) ?bool {
	if a.data_type == cx.ScalarType.int_type && b.data_type == cx.ScalarType.int_type
		&& a.value.is_int() && b.value.is_int() {
		return a.value.int_value() == b.value.int_value()
	}
	if a.data_type == cx.ScalarType.float_type && b.data_type == cx.ScalarType.float_type
		&& a.value.is_float() && b.value.is_float() {
		return a.value.float_value() == b.value.float_value()
	}
	if a.data_type == cx.ScalarType.bool_type && b.data_type == cx.ScalarType.bool_type
		&& a.value.is_bool() && b.value.is_bool() {
		return a.value.bool_value() == b.value.bool_value()
	}
	return none
}

// ── compiled lambdas ─────────────────────────────────────────────────────
//
// A plain-positional [?fn] whose body is in the subset runs compiled too, its
// free names read from the closure's captured_bindings, then its defining
// scope. The compiled form is built once per [?fn] AST node and defining
// scope: the cache key is the directive's slot array (shared by every copy of
// the node; the entry holds it, so it can never be freed and reused by another
// node while the entry lives). A [?fn] with no defining scope (a [?fn] in a
// [?fn] with no enclosing def) resolves its calls through the caller and stays
// on the walker.

struct CompiledLambda {
	slots []cx.ProgramSlot
	ds    &Scope = unsafe { nil }
	cd    &CompiledDef = unsafe { nil }
}

const compiled_lambda_mu = sync.new_mutex()

__global (
	g_compiled_lambdas map[voidptr]CompiledLambda
)

// ── walker-hosted compiled comprehensions (cx-private#1836 step 2i) ────────
//
// A [?for] the walker evaluates (at top level, or in a def or lambda that is
// itself outside the compiled subset) runs compiled: the comprehension is compiled as a body of no parameters
// whose free names are read from the evaluating frame
// (compiled_lambda_capture's reading of its refs), cached per clause array
// and defining scope. A bail answers as always — the walker evaluates it —
// and only the effect-free subset compiles, so a re-run observes nothing.
// fasta's per-draw [?for [in ($p, $letter) $rows] [where …] [take 1] …] built
// a frame (a Frame, a map) per row per draw on the walker.

struct CompiledFor {
	clauses []cx.ProgramForClause
	ds      &Scope = unsafe { nil }
	cd      &CompiledDef = unsafe { nil }
}

const compiled_for_mu = sync.new_mutex()

__global (
	g_compiled_fors map[voidptr]CompiledFor
)

fn compiled_for_of(f cx.ProgramForComp, ds &Scope) &CompiledDef {
	if compiled_defs_off || isnil(ds) || f.clauses.len == 0 || f.path.len > 0 || f.projection.len > 0 {
		return unsafe { nil }
	}
	key := f.clauses.data
	compiled_for_mu.@lock()
	if e := g_compiled_fors[key] {
		if e.ds == ds && e.clauses.data == key {
			compiled_for_mu.unlock()
			return e.cd
		}
	}
	compiled_for_mu.unlock()
	mut cd := compile_def([]string{}, []ParamSpec{}, cx.ProgramNode(f), ds)
	// a comprehension over columnar data compiles to an .fcomp of itself
	// (col_comp, cx-private#2047), whose run is the walker's eval_node of it,
	// which asks here again: the walker runs it (its fused passes) itself
	if !isnil(cd) && !isnil(cd.root) && cd.root.k == .fcomp {
		cd = unsafe { nil }
	}
	// a prefix consumer's bounded [?for] reads k items on the compiled tree,
	// never natively (native_refuse_prefix, cx-private#2049)
	if !isnil(cd) && f.clauses.any(it.kind == .take && it.bind == for_prefix_bind) {
		native_refuse_prefix(cd)
	}
	compiled_for_mu.@lock()
	if g_compiled_fors.len > 4096 {
		g_compiled_fors.clear()
	}
	g_compiled_fors[key] = CompiledFor{
		clauses: f.clauses
		ds:      unsafe { ds }
		cd:      cd
	}
	compiled_for_mu.unlock()
	return cd
}

// A [?loop] the walker evaluates (at top level, or in a body outside the
// compiled subset) runs compiled the same way (cx-core-code#64): the loop is
// a body of no parameters whose free names read the evaluating frame, cached
// per slot array and defining scope; a bail evaluates it on the walker, and
// only the effect-free subset compiles, so a re-run observes nothing. The
// letter's top-level loop step was ~300 ns on the walker, ~67 ns compiled.

// FoldAccDead — reduce_acc_dead's answer per [?fn] node (cx-private#1869)
struct FoldAccDead {
	slots []cx.ProgramSlot
	dead  bool
}

const fold_acc_dead_mu = sync.new_mutex()

__global (
	g_fold_acc_dead map[voidptr]FoldAccDead
)

struct CompiledLoop {
	slots []cx.ProgramSlot
	ds    &Scope = unsafe { nil }
	cd    &CompiledDef = unsafe { nil }
}

const compiled_loop_mu = sync.new_mutex()

__global (
	g_compiled_loops map[voidptr]CompiledLoop
)

fn compiled_loop_of(d cx.ProgramDirective, ds &Scope) &CompiledDef {
	if compiled_defs_off || isnil(ds) || d.slots().len == 0 || d.path().len > 0 {
		return unsafe { nil }
	}
	key := d.slots().data
	compiled_loop_mu.@lock()
	if e := g_compiled_loops[key] {
		if e.ds == ds && e.slots.data == key {
			compiled_loop_mu.unlock()
			return e.cd
		}
	}
	compiled_loop_mu.unlock()
	cd := compile_def([]string{}, []ParamSpec{}, cx.ProgramNode(d), ds)
	compiled_loop_mu.@lock()
	if g_compiled_loops.len > 4096 {
		g_compiled_loops.clear()
	}
	g_compiled_loops[key] = CompiledLoop{
		slots: d.slots()
		ds:    unsafe { ds }
		cd:    cd
	}
	compiled_loop_mu.unlock()
	return cd
}

// compiled_caches_reset empties every address-keyed compiled cache (the
// compiled lambdas and comprehensions, the σ-placed and the prefix-bounded clause arrays). An
// entry holds its key's array, which keeps the address from being reused
// under a collector — but the wasm engine is built `-gc none` and frees
// between evaluations, so a later program's slot array (and scope) could land
// at a cached address and run another program's CompiledDef: the playground
// trapped on the eleventh evaluation of one [?fn] program in one instance
// (`table index is out of bounds`, cx-private#1873). The top-level library
// entries (eval_code, eval_code_streaming_opts) call this, so a cache lives
// for one top-level evaluation; the CLI runs one per process.
pub fn compiled_caches_reset() {
	top_eval_begin()
	compiled_caches_clear()
}

// top_eval_begin counts one top-level evaluation (g_top_evals). cx-core-code#368 x #387: a second
// top-level evaluation marks the process a host of many (the corpus runner, a server, the
// playground); from then on force() notes no def to the collector's load-quiet epoch
// (module_lazy.v). One count an evaluation: an entry that hands its program on to another
// (eval_code_streaming_body's one-shot fallback to eval_code_parsed) counts it once, at the
// public entry — the CLI's one evaluation counted twice left P7 off in every CLI run (#368 S1b,
// top_eval_quiet_note_test).
fn top_eval_begin() {
	if g_top_evals < 2 {
		g_top_evals++
	}
}

// compiled_caches_clear empties the compiled caches (compiled_caches_reset) without counting an
// evaluation.
fn compiled_caches_clear() {
	compiled_lambda_mu.@lock()
	g_compiled_lambdas.clear()
	compiled_lambda_mu.unlock()
	planar_placed_mu.@lock()
	g_planar_placed.clear()
	g_prefix_bounded.clear()
	planar_placed_mu.unlock()
	compiled_for_mu.@lock()
	g_compiled_fors.clear()
	compiled_for_mu.unlock()
	compiled_yield_mu.lock()
	C.cx_cy_gen_bump()
	g_compiled_yields.clear()
	compiled_yield_mu.unlock()
	compiled_loop_mu.@lock()
	g_compiled_loops.clear()
	compiled_loop_mu.unlock()
	fold_acc_dead_mu.@lock()
	g_fold_acc_dead.clear()
	fold_acc_dead_mu.unlock()
}

fn compiled_lambda_for(d cx.ProgramDirective, params []string, body cx.ProgramNode, ds &Scope) &CompiledDef {
	if compiled_defs_off || isnil(ds) || d.slots().len == 0 {
		return unsafe { nil }
	}
	key := d.slots().data
	compiled_lambda_mu.@lock()
	if e := g_compiled_lambdas[key] {
		if e.ds == ds && e.slots.data == key {
			compiled_lambda_mu.unlock()
			return e.cd
		}
	}
	compiled_lambda_mu.unlock()
	cd := compile_def_e(params, []ParamSpec{}, body, ds, true)
	compiled_lambda_mu.@lock()
	if g_compiled_lambdas.len > 4096 {
		g_compiled_lambdas.clear()
	}
	g_compiled_lambdas[key] = CompiledLambda{
		slots: d.slots()
		ds:    unsafe { ds }
		cd:    cd
	}
	compiled_lambda_mu.unlock()
	return cd
}

// ── compiled comprehensions ──────────────────────────────────────────────

// for_comp compiles a [?for] / [?for-array] of generator, [where] and [= …]
// clauses over plain collections; any other clause (order-by, group-by,
// window, take, drop, par, lazy, …), a pattern source, a [yield-map] or a
// [?for-map], or a destructuring other than [?enumerate]'s ($i, $x) keeps the
// walker.
// bar_columns marks a [group-by] barrier columnar when the rest of its
// comprehension reads $group only as columns (for_rest_group_columns, the
// walker's own test: cx-core-code#313 — the compiled tree built every group's
// [item …] members where the walker keeps the columns read, and folds the
// summed-only ones: 1,087 MB marked vs the walker's 23 MB in
// group_by_memory_test). A data-as-code call in the rest (a `prefix:name`
// head) keeps the members: the walk here has no program state to ask
// whether its prefix is a stdlib alias. A column [$avg] reads, or a rest in a
// scope that binds a `sum` / `avg` slot, is kept unfolded.
fn (mut c CCtx) bar_columns(f cx.ProgramForComp, mut bar CBar) {
	spec := YieldSpec{
		expr:       f.yield
		value_expr: f.yield_value
		form:       f.yield_form
	}
	mut w := FreeNameWalk{
		names:       map[string]bool{}
		track_heads: true
	}
	for i := bar.ci + 1; i < f.clauses.len; i++ {
		cl := f.clauses[i]
		if src := cl.source {
			w.node(src)
		}
		if pat := cl.pattern {
			w.node(pat)
		}
		if e := cl.expr {
			w.node(e)
		}
		for k in cl.order_keys {
			w.node(k.expr)
		}
	}
	w.node(spec.expr)
	if ve := spec.value_expr {
		w.node(ve)
	}
	if w.capture_all {
		return
	}
	for h, _ in w.heads {
		if h.contains(':') {
			return
		}
	}
	idxs, sums, avgs, ok := for_rest_group_columns(f.clauses, bar.ci + 1, spec, unsafe { nil },
		bar.bnames)
	if !ok || idxs.len == 0 {
		return
	}
	shadow := 'sum' in c.names || 'avg' in c.names
	bar.columnar = true
	bar.col_bi = idxs
	bar.col_names = idxs.map(bar.bnames[it])
	bar.col_sum = []bool{len: idxs.len, init: sums[index] && !avgs[index] && !shadow}
}

fn (mut c CCtx) for_comp(f cx.ProgramForComp) &CN {
	// cx-core-code#262: a projected comprehension runs on the walker's eval_for_comp
	if f.path.len > 0 || f.projection.len > 0 || f.yield_form == .map || f.outer_form == .map
		|| f.clauses.len == 0 {
		return c.fail()
	}
	if _ := for_bare_pattern_refusal(f.clauses) {
		return c.fail()
	}
	saved := c.names.clone()
	was := c.in_loop
	c.in_loop = false
	gb0 := c.gbars.len
	mut steps := []CForStep{cap: f.clauses.len}
	mut take := i64(-1)
	mut ptake := i64(-1)
	mut nbar := 0
	for ci, cl in f.clauses {
		// cx pivots (cx-core-code#251): a [join] runs on the walker, which hashes its source
		// and keeps a left join's unmatched rows — the compiled tree would walk the pair as a
		// nested loop and drop them
		if cl.join || cl.join_on || cl.per_group {
			// cx-core-code#252: and a per-group [limit], which cuts each group (for_per_group_rows)
			return c.fail()
		}
		match cl.kind {
			.order_by {
				// RULED: ORDK-1: one clause, its keys in order, each with its
				// own direction (eval_for_buffered_frames' .order_by)
				if cl.order_keys.len == 0 {
					return c.fail()
				}
				mut keys := []&CN{cap: cl.order_keys.len}
				mut descs := []bool{cap: cl.order_keys.len}
				for k in cl.order_keys {
					keys << c.node(k.expr)
					descs << k.direction == 'desc'
				}
				b := &CBar{
					keys:  keys
					descs: descs
				}
				steps << CForStep{
					kind: .barrier
					bar:  b
				}
				nbar++
			}
			.group_by {
				e := cl.expr or { return c.fail() }
				gk := c.node(e)
				bnames := for_group_binder_names(f.clauses, ci)
				mut bslots := []int{cap: bnames.len}
				for nm in bnames {
					bs := c.names[nm] or { return c.fail() }
					bslots << bs
				}
				// the group's bindings shadow any name they meet
				mut gslots := []int{cap: 3}
				for nm in ['count', 'key', 'group'] {
					c.refs[nm] = true
					c.names[nm] = c.nslots
					gslots << c.nslots
					c.nslots++
				}
				b := &CBar{
					group:      true
					gkey:       gk
					stream:     group_key_is_inert(e)
					count_slot: gslots[0]
					key_slot:   gslots[1]
					group_slot: gslots[2]
					bnames:     bnames
					bslots:     bslots
					ci:         ci
				}
				c.gbars << b
				steps << CForStep{
					kind: .barrier
					bar:  b
				}
				nbar++
			}
			.generator {
				src0 := cl.source or { return c.fail() }
				if src0 is cx.ProgramPattern {
					return c.fail()
				}
				// [in $x [?drop N SOURCE]]: the generator skips N items of a
				// plain SOURCE (the walker's lazy drop over it pulls the same
				// items in the same order)
				mut skip := &CN(unsafe { nil })
				mut chunk := &CN(unsafe { nil })
				mut src := src0
				if src0 is cx.ProgramDirective {
					if src0.name in ['drop', 'chunks'] && src0.path().len == 0
						&& src0.slots().len == 2 && src0.slots()[0].kind == .positional
						&& src0.slots()[1].kind == .positional && !directive_has_spread(src0) {
						if src_is_inplace_range(src0.slots()[1].value) {
							// the walker reads an in-place [$range] in place (#232)
							return c.fail()
						}
						if src0.name == 'drop' {
							skip = c.node(src0.slots()[0].value)
						} else {
							chunk = c.node(src0.slots()[0].value)
						}
						src = src0.slots()[1].value
					}
				}
				if pat := cl.expr {
					// ($i, $x) over [?enumerate E]: index from 1, the item;
					// ($a, $b) over plain items: each a two-item sequence
					names := for_pair_pattern(pat) or { return c.fail() }
					mut is_enum := false
					if src is cx.ProgramDirective {
						is_enum = src.name == 'enumerate'
					}
					if !is_enum {
						e := c.node(src)
						mut pslots := []int{}
						for nm in names {
							c.refs[nm] = true
							c.names[nm] = c.nslots
							pslots << c.nslots
							c.nslots++
						}
						steps << CForStep{
							kind:  .gen_pair
							expr:  e
							slots: pslots
							skip:  skip
							chunk: chunk
						}
						continue
					}
					if !isnil(skip) || !isnil(chunk) {
						return c.fail()
					}
					d := src as cx.ProgramDirective
					if d.slots().len != 1 || d.slots()[0].kind != .positional || d.path().len > 0 {
						return c.fail()
					}
					echunk, esrc, eok := c.for_enum_chunks(d.slots()[0].value)
					if !eok {
						return c.fail()
					}
					e := c.node(esrc)
					mut slots := []int{}
					for nm in names {
						c.refs[nm] = true
						c.names[nm] = c.nslots
						slots << c.nslots
						c.nslots++
					}
					steps << CForStep{
						kind:  .gen_enum
						expr:  e
						slots: slots
						chunk: echunk
					}
					continue
				}
				if cl.bind == '' {
					return c.fail()
				}
				if _ := cl.pattern {
					return c.fail()
				}
				e := c.node(src)
				c.names[cl.bind] = c.nslots
				steps << CForStep{
					kind:  .gen
					expr:  e
					slots: [c.nslots]
					skip:  skip
					chunk: chunk
				}
				c.nslots++
			}
			.filter {
				e := cl.expr or { return c.fail() }
				steps << CForStep{
					kind: .filter
					expr: c.node(e)
				}
			}
			.take {
				if cl.bind != '' && cl.bind != for_prefix_bind {
					return c.fail()
				}
				e := cl.expr or { return c.fail() }
				if cl.bind == for_prefix_bind {
					// a prefix consumer's bound counts non-empty yields only
					if e is cx.ProgramLiteral && e.kind == .int_lit && e.int_val() >= 0 {
						if ptake < 0 || e.int_val() < ptake {
							ptake = e.int_val()
						}
						continue
					}
					return c.fail()
				}
				if e is cx.ProgramLiteral {
					if e.kind == .int_lit && e.int_val() >= 0 {
						if take < 0 || e.int_val() < take {
							take = e.int_val()
						}
						continue
					}
				}
				return c.fail()
			}
			.binding {
				if cl.bind == '' {
					return c.fail()
				}
				if _ := cl.pattern {
					return c.fail()
				}
				e := cl.expr or { return c.fail() }
				ce := c.node(e)
				c.names[cl.bind] = c.nslots
				steps << CForStep{
					kind:  .bind
					expr:  ce
					slots: [c.nslots]
				}
				c.nslots++
			}
			.takewhile {
				// k-nucleotide's dna: [take-while [not [$str:starts-with $line '>']]]
				if cl.bind != '' {
					return c.fail()
				}
				e := cl.expr or { return c.fail() }
				steps << CForStep{
					kind: .take_while
					expr: c.node(e)
				}
			}
			.dropwhile {
				if cl.bind != '' {
					return c.fail()
				}
				e := cl.expr or { return c.fail() }
				steps << CForStep{
					kind:  .drop_while
					expr:  c.node(e)
					slots: [c.nslots]
				}
				c.nslots++
			}
			else {
				return c.fail()
			}
		}
	}
	y := c.node(f.yield)
	c.in_loop = was
	c.names = saved.clone()
	c.gbars.trim(gb0)
	if !c.ok {
		return unsafe { nil }
	}
	if nbar > 0 {
		// the buffered path applies [take N] after the barriers and a
		// [take-while] / [drop-while] window spans the whole prefix walk
		// (eval_for_buffered_frames): those stay the walker's here
		if take >= 0 || ptake >= 0 {
			return c.fail()
		}
		for st in steps {
			if st.kind == .take_while || st.kind == .drop_while {
				return c.fail()
			}
		}
		// $group is built only when a later clause or the yield reads it
		for bi, st in steps {
			if st.kind != .barrier || !st.bar.group {
				continue
			}
			mut reads := cn_reads_slot(y, st.bar.group_slot)
			for st2 in steps[bi + 1..] {
				if cfor_step_reads_slot(st2, st.bar.group_slot) {
					reads = true
				}
			}
			mut bm := unsafe { st.bar }
			bm.need_group = reads
			if reads {
				c.bar_columns(f, mut bm)
			}
		}
	}
	return &CN{
		k:  .for_
		fr: &CFor{
			steps: steps
			take:  take
			ptake: ptake
			yield: y
			yform: f.yield_form
			oform: f.outer_form
			nbar:  nbar
			ast:      &cx.ProgramForComp{
				...f
			}
			src_bind: plan_source_is_binding(f)
			olist:    c.for_olist(f) || c.col_flat(f)
			oflat:    c.col_flat(f)
		}
	}
}

// for_olist: F's first generator walks a plain name bound to an .fcomp
// node's answer in this body (CFor.olist, cx-private#2047)
fn (c &CCtx) for_olist(f cx.ProgramForComp) bool {
	if f.clauses.len == 0 || f.clauses[0].kind != .generator {
		return false
	}
	src := f.clauses[0].source or { return false }
	if src is cx.ProgramBinding {
		return src.path().len == 0 && src.type_test() == '' && src.name in c.ocols
	}
	// a record's values ([$map:values $a], any alias): the row printer's
	// inner loop over a row of such a list — the values the map answers are
	// a list it made, never an iterator
	// (the call's shape only: a module's values member of one argument; the
	// 'oseq' site still takes only a list's items at run time)
	if src is cx.ProgramCall {
		return src.path().len == 0 && src.args().len == 1 && src.name.ends_with(':values')
	}
	return false
}

// lambda_refs joins the free-name candidates of a [?fn] written in this body
// (FreeNameWalk, eval_fn's own walk) to the body's refs: when the body is
// itself a lambda, compiled_lambda_capture captures by those refs, so a name
// only the inner lambda reads must be among them, or the inner lambda's
// capture misses it (cx-private#1998's fn_val: flow_vocabulary_gate's nested
// [$flat … [?fn …]] lost its outer let's names — the findings read blank).
// False when the walk cannot bound the reads. (A cx-stdlib/cx member among
// them makes compiled_lambda_capture take the whole frame, as eval_fn does.)
fn (mut c CCtx) lambda_refs(fd cx.ProgramDirective) bool {
	mut w := FreeNameWalk{
		names: map[string]bool{}
	}
	w.node(cx.ProgramNode(fd))
	if w.capture_all {
		return false
	}
	for nm, _ in w.names {
		c.refs[nm] = true
	}
	return true
}

// splice_par_map_as_array: a [?splice [?map … [using …] [par]]] item whose
// map compiled with its loop (CN.fr: a [?fn] or a partial of a def) splices
// [?to-array] of the map — the same items in the same order as the walker's
// eager iterator splices, which the native backend lowers as its loop
// (cx-private#2046: binary-trees' main splices its [par] depth lines,
// mandelbrot's rows its [par] rows; each was "a node the native subset has no
// arm for", host site 0). The compiled tree reads the eager iterator's memo as
// it did. Any other item is as compiled.
fn splice_par_map_as_array(k &CN) &CN {
	if isnil(k) || k.k != .iter_ || k.name != 'map_par' || isnil(k.fr) {
		return k
	}
	return &CN{
		k:    .to_seq
		name: 'array'
		kids: [k]
	}
}

// map_par compiles [?map SOURCE [using [?fn (\$x) BODY]] [par]] (eval_map_directive's
// slot reading: the [using …] / [par] / [ordered] clause children or their labeled
// forms, one positional source).
fn (mut c CCtx) map_par(d cx.ProgramDirective) &CN {
	if d.path().len > 0 || directive_has_spread(d) {
		return c.fail()
	}
	mut src := ?cx.ProgramNode(none)
	mut using := ?cx.ProgramNode(none)
	mut par := false
	mut ordered := false
	for slot in d.slots() {
		if slot.kind == .labeled {
			match slot.label {
				'using' { using = slot.value }
				'par' { par = true }
				'ordered' { ordered = true }
				else { return c.fail() }
			}
			continue
		}
		v := slot.value
		if v is cx.ProgramLiteral && v.kind == .cx_element {
			match v.name() {
				'using' {
					if v.items().len != 1 {
						return c.fail()
					}
					using = v.items()[0]
					continue
				}
				'par' {
					// a [par N] / [par max] width is read at run time by the
					// walker (par_width_from_items): the default pool only
					if v.items().len != 0 {
						return c.fail()
					}
					par = true
					continue
				}
				'ordered' {
					ordered = true
					continue
				}
				else {}
			}
		}
		if _ := src {
			return c.fail()
		}
		src = slot.value
	}
	s := src or { return c.fail() }
	u := using or { return c.fail() }
	// without [par] the walker's lazy [?map] (cx-private#1999): the same
	// lambda or partial, parked on a lazy iterator over the source; an
	// [ordered] without [par] stays the walker's refusal
	mode := if par { 'map_par' } else { 'map_lazy' }
	if !par && ordered {
		return c.fail()
	}
	if u is cx.ProgramCall {
		// [using [\$f A _ …]]: a partial of a def (build_partial_value) — its
		// fixed arguments compiled, its holes kept; a local or captured name, a
		// builtin or an operator stays the walker's
		if !u.explicit_call() || u.path().len > 0 || u.name in c.names || u.name.contains(':')
			|| u.args().len == 0 {
			return c.fail()
		}
		mut kids := []&CN{cap: u.args().len + 1}
		mut kinds := []string{cap: u.args().len}
		mut holes := 0
		kids << c.node(s)
		for a in u.args() {
			if a is cx.ProgramCall && a.name == cx.program_hole_name {
				kinds << 'hole'
				holes++
				continue
			}
			kids << c.node(a)
			kinds << ''
		}
		if holes == 0 || !c.ok {
			return c.fail()
		}
		return &CN{
			k:    .iter_
			name: mode
			slot: 1
			kids: kids
			fr:   c.map_partial_as_for(u, s)
			c:    &CNCold{
				kinds: kinds
				asts:  [cx.ProgramNode(u), s]
			}
		}
	}
	if u !is cx.ProgramDirective {
		return c.fail()
	}
	fd := u as cx.ProgramDirective
	if fd.name != 'fn' || fd.path().len > 0 || fn_param_specs(fd).len > 0 {
		return c.fail()
	}
	extract_params_and_body(fd) or { return c.fail() }
	if !c.lambda_refs(fd) {
		return c.fail()
	}
	sk := c.node(s)
	if !c.ok {
		return unsafe { nil }
	}
	// the names this body binds where the lambda is written: its captures
	mut keys := []string{cap: c.names.len}
	mut slots := []int{cap: c.names.len}
	for nm, sl in c.names {
		keys << nm
		slots << sl
	}
	return &CN{
		k:     .iter_
		name:  mode
		kids:  [sk]
		slots: slots
		fr:    c.map_as_for(fd, s)
		c:     &CNCold{
			asts: [cx.ProgramNode(fd), s]
			keys: keys
		}
	}
}

// while_lazy compiles [?take-while SOURCE [using [?fn ($x) PRED]]] and
// [?drop-while …] as values (cx-private#2046, k-nucleotide's dna: the def had no
// compiled tree — 'refused (lines) at cx.ProgramDirective take-while'): the
// source compiled, the lambda built as eval_fn builds it (map_par's lambda
// form: captures read from this body's slots), then the walker's own lazy
// filter iterator in the named mode (eval_while_directive) — never collected,
// so a chain over a single-use source (the input's lines) holds no item its
// one reader has passed (cx-examples#249). The node is a lazy [?map]'s
// (iter_ 'map_lazy', so every capture walk reads its slots) with the mode in
// kinds and no loop beside it (fr nil: no native map loop reads it); a
// partial, a [par], an in-place [$range] source (read in place, #232) and
// every other shape stay the walker's.
@[noinline]
fn (mut c CCtx) while_lazy(d cx.ProgramDirective) &CN {
	if d.path().len > 0 || directive_has_spread(d) {
		return c.fail()
	}
	mut src := ?cx.ProgramNode(none)
	mut using := ?cx.ProgramNode(none)
	for slot in d.slots() {
		if slot.kind == .labeled {
			if slot.label != 'using' {
				return c.fail()
			}
			if _ := using {
				return c.fail()
			}
			using = slot.value
			continue
		}
		v := slot.value
		if v is cx.ProgramLiteral && v.kind == .cx_element && v.name() == 'using' {
			if v.items().len != 1 {
				return c.fail()
			}
			if _ := using {
				return c.fail()
			}
			using = v.items()[0]
			continue
		}
		if _ := src {
			return c.fail()
		}
		src = slot.value
	}
	s := src or { return c.fail() }
	u := using or { return c.fail() }
	if src_is_inplace_range(s) || u !is cx.ProgramDirective {
		return c.fail()
	}
	fd := u as cx.ProgramDirective
	if fd.name != 'fn' || fd.path().len > 0 || fn_param_specs(fd).len > 0 {
		return c.fail()
	}
	params, body := extract_params_and_body(fd) or { return c.fail() }
	if params.len != 1 || !c.lambda_refs(fd) {
		return c.fail()
	}
	sk := c.node(s)
	if !c.ok || isnil(sk) {
		return c.fail()
	}
	mut keys := []string{cap: c.names.len}
	mut slots := []int{cap: c.names.len}
	for nm, sl in c.names {
		keys << nm
		slots << sl
	}
	// https://github.com/cx-home/cx-private/issues/2121 (S2): the predicate's
	// body compiled in this context as well, its parameter a slot of this body
	// (CN.fbody / CN.pslots, as a [?fn] value's: fn_val), for native code to
	// read the chain under a join as one loop (gen_ljoin); a body outside the
	// subset leaves the node as it was (fbody nil), this context as it was. The
	// compiled tree runs the lambda as the walker does and never reads these.
	mut fbody := &CN(unsafe { nil })
	mut pslots := []int{}
	if params[0] != '_' {
		saved := c.names.clone()
		refs0 := c.refs.clone()
		frees0 := c.frees.clone()
		lslots0 := c.loop_slots.clone()
		nslots0 := c.nslots
		was := c.in_loop
		c.in_loop = false
		c.refs[params[0]] = true
		c.names[params[0]] = c.nslots
		pslots << c.nslots
		c.nslots++
		fb := c.node(body)
		c.in_loop = was
		c.names = saved.clone()
		c.loop_slots = lslots0
		if c.ok && !isnil(fb) {
			fbody = fb
		} else {
			c.ok = true
			c.refs = refs0.clone()
			c.frees = frees0.clone()
			c.nslots = nslots0
			pslots = []int{}
		}
	}
	return &CN{
		k:     .iter_
		name:  'map_lazy'
		kids:  [sk]
		slots: slots
		c:     &CNCold{
			kinds:  [d.name]
			asts:   [cx.ProgramNode(fd), s]
			keys:   keys
			fbody:  fbody
			pslots: pslots
		}
	}
}

// while_lazy_value answers a compiled [?take-while] / [?drop-while]
// (while_lazy): what eval_while_directive answers over the same source and
// predicate — the source owned when written in place as a combinator
// (collect_positional_sources), the predicate parked (iter_park_closure), the
// filter iterator over the wrapped source with the mode as its third source
// argument (iter_pull's .iter_filter arm reads it).
@[noinline]
fn (mut r CRun) while_lazy_value(n &CN, sv cx.Node, using_val cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	if isnil(env.state) || n.c.kinds.len != 1 || n.c.kinds[0] !in ['take-while', 'drop-while'] {
		return cx.Node{}, CCtl.bail
	}
	if is_absence_node(sv) || (sv.is_element() && is_err_value(sv)) {
		// the walker's own refusal or err
		return cx.Node{}, CCtl.bail
	}
	if n.c.asts.len > 1 && iter_src_owned(n.c.asts[1]) {
		iter_own(sv)
	}
	cl_entry := iter_park_closure(using_val, mut env) or { return cx.Node{}, CCtl.bail }
	src := iter_wrap_source(sv, mut env)
	return mk_lazy_iterator_parked(.iter_filter, [src, mk_scalar_string(iter_parked_sentinel),
		mk_scalar_string(n.c.kinds[0])], cl_entry), CCtl.val
}

// map_as_for is [?for-array [in $x SOURCE] [yield BODY]] for the lambda
// [?fn ($x) BODY] of a [?map SOURCE …] (cx-core-code#169): the same items in
// source order, BODY read over this body's slots where the lambda captures
// them. The compiled tree runs the map as the walker does (map_par / its lazy
// iterator); the native backend generates a [?to-array] of it as this loop
// (spectral-norm's rows: each one a native call through par_map, its vector
// converted per call and worker, the rows nodes). nil when the lambda has
// other than one plain parameter or the loop does not compile; the body's
// own compile state is as it was.
fn (mut c CCtx) map_as_for(fd cx.ProgramDirective, src cx.ProgramNode) &CFor {
	params, body := extract_params_and_body(fd) or { return unsafe { nil } }
	if params.len != 1 || params[0] == '_' {
		return unsafe { nil }
	}
	was_ok := c.ok
	names := c.names.clone()
	was_loop := c.in_loop
	f := c.for_comp(cx.ProgramForComp{
		clauses:    [cx.ProgramForClause{
			kind:   .generator
			bind:   params[0]
			source: src
		}]
		yield:      body
		outer_form: .array
	})
	ok := c.ok && !isnil(f)
	c.ok = was_ok
	c.names = names.clone()
	c.in_loop = was_loop
	if !ok {
		return unsafe { nil }
	}
	return f.fr
}

// map_partial_as_for is map_as_for for a partial [using [\$f A _]] (cx-private#2046:
// binary-trees' main maps [using [\$depth-line \$deepest _]], mandelbrot's rows
// [using [\$row \$size _]]): the loop of [?fn (\$h) [\$f A \$h]] over SRC, the one
// hole read as the item. Only when every fixed argument is a bare name or a
// literal, so reading it once per item is reading it once, as
// build_partial_value does; nil otherwise (the partial keeps the compiled
// tree's map, the native backend its host site). The compiled tree still runs
// the map as the walker's partial (exec_map_par_partial); only the native
// backend reads this loop.
fn (mut c CCtx) map_partial_as_for(u cx.ProgramCall, src cx.ProgramNode) &CFor {
	hb := '__cx_partial_item__'
	mut holes := 0
	mut args := []cx.ProgramNode{cap: u.args().len}
	for a in u.args() {
		if a is cx.ProgramCall && a.name == cx.program_hole_name {
			holes++
			args << cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
				name: hb
			}))
			continue
		}
		match a {
			cx.ProgramBinding {
				if a.path().len > 0 || a.is_rest() || a.type_test() != '' || a.name == '_' {
					return unsafe { nil }
				}
			}
			cx.ProgramLiteral {}
			else {
				return unsafe { nil }
			}
		}
		args << a
	}
	if holes != 1 || hb in c.names || u.arg_labels().any(it != '') {
		return unsafe { nil }
	}
	call := cx.program_call(cx.ProgramCallFields{
		...u.fields()
		args: args
	})
	was_ok := c.ok
	names := c.names.clone()
	was_loop := c.in_loop
	f := c.for_comp(cx.ProgramForComp{
		clauses:    [cx.ProgramForClause{
			kind:   .generator
			bind:   hb
			source: src
		}]
		yield:      cx.ProgramNode(call)
		outer_form: .array
	})
	ok := c.ok && !isnil(f)
	c.ok = was_ok
	c.names = names.clone()
	c.in_loop = was_loop
	if !ok {
		return unsafe { nil }
	}
	return f.fr
}

// async_admits: the [?let] binding NAME = D, D an [?async BODY], is a future
// the compiled tree and the native subset run in place (cx-private#2046
// family C, futures). BODY makes no effect — no impure builtin or directive
// (walk_impure), no call of an impure def, no call of a local value — and
// every occurrence of NAME in the forms after the binding (REST) is a plain
// [?await $NAME] outside any [?fn]: the handle never escapes and is never
// cancelled, raced, timed or closed. Then BODY's value computed where the
// [?async] stands is what each [?await] answers: async.v's eager spawn in the
// schedule where the body finishes before its spawner goes on, one of the
// schedules a pure body allows. Anything else keeps the walker's future.
fn (mut c CCtx) async_admits(name string, d cx.ProgramDirective, rest []cx.ProgramNode) bool {
	if d.path().len > 0 || d.slots().len != 1 || d.slots()[0].kind != .positional
		|| directive_has_spread(d) {
		return false
	}
	body := d.slots()[0].value
	if walk_impure(body, impure_dirs_ro()) {
		return false
	}
	mut hw := FreeNameWalk{
		names:       map[string]bool{}
		track_heads: true
	}
	hw.node(body)
	if hw.capture_all {
		return false
	}
	for h, _ in hw.heads {
		if h in c.names || '$' + h in c.names {
			return false
		}
		if !isnil(c.ds) {
			clp := scope_closure_ptr(c.ds, h)
			if !isnil(clp) && (clp.declared_impure || clp.has_effects) {
				return false
			}
		}
	}
	bare := if name.starts_with('$') { name[1..] } else { name }
	mut w := FreeNameWalk{
		names:    map[string]bool{}
		await_of: bare
	}
	for r in rest {
		w.node(r)
	}
	return !w.capture_all && bare !in w.names && '$' + bare !in w.names && w.await_n > 0
}

// exec_async is a future run in place (async_admits): its body's value; an err,
// a multi-value answer (the spawned body's own normalisation) or a body that
// did not answer bails, so the walker runs the def with its own futures
fn (mut r CRun) exec_async(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	v, cv := r.exec(n.kids[0], mut env)
	if cv != .val {
		// a loop exit or a tail call leaving a future's body is the walker's
		return cx.Node{}, CCtl.bail
	}
	if v.is_element() && (is_err_value(v)
		|| (v.element_head().name == '' && v.element().items.len > 1)) {
		return cx.Node{}, CCtl.bail
	}
	return v, CCtl.val
}

// exec_map_par runs a compiled [?map … [par]]: the lambda eval_fn would build
// (compiled_lambda_for's body, compiled_lambda_capture's candidate names read
// from this run's slots, then its captures), then eval_map_directive's [par]
// branch — par_map's bounded pool, source order, the eager iterator.
fn (mut r CRun) exec_map_par(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if r.hosted || isnil(r.ds) || (env.state != unsafe { nil } && env.state.fn_capture_all) {
		return cx.Node{}, CCtl.bail
	}
	sv, sc := r.exec(n.kids[0], mut env)
	if sc != .val {
		return sv, sc
	}
	if n.slot == 1 {
		return r.exec_map_par_partial(n, sv, mut env)
	}
	anon, ok := r.lambda_closure(n, mut env)
	if !ok {
		return cx.Node{}, CCtl.bail
	}
	using_val := mk_closure_value(anon)
	if n.c.kinds.len > 0 {
		return r.while_lazy_value(n, sv, using_val, mut env)
	}
	if n.name == 'map_lazy' {
		return r.map_lazy_value(n, sv, using_val, mut env)
	}
	items := iterate_env(sv, mut env)
	width := resolve_par_width(0, false) or { return cx.Node{}, CCtl.bail }
	results := par_map(anon, items, width, mut env) or { return cx.Node{}, CCtl.bail }
	return mk_eager_iterator(.iter_map, [sv, using_val], results), CCtl.val
}

// lambda_closure builds the closure eval_fn builds for the [?fn] N.asts[0]
// (compiled_lambda_for's body, compiled_lambda_capture's candidate names read
// from this run's slots N.keys / N.slots, then the run's captures); false
// when it cannot (a body that does not compile, a cx-stdlib/cx member read).
fn (mut r CRun) lambda_closure(n &CN, mut env MatchEnv) (Closure, bool) {
	fd := n.c.asts[0] as cx.ProgramDirective
	params, body := extract_params_and_body(fd) or { return Closure{}, false }
	// eval_fn's lam_scope for an in-body [?fn]: the call's scope of the def's
	// defining scope (this thread's copy when it is a spawn ancestor)
	ls := env.call_scope_of(r.ds)
	cd := compiled_lambda_for(fd, params, body, ls)
	if isnil(cd) {
		return Closure{}, false
	}
	mut capm := map[string]cx.Node{}
	for raw in cd.refs {
		for name in [raw, if raw.starts_with('\$') && raw.len > 1 { raw[1..] } else { '' }] {
			if name == '' || name in params || name in capm {
				continue
			}
			if idx := name.index(':') {
				// a cx-stdlib/cx member reads the whole frame (data as code)
				if env.state != unsafe { nil } {
					mut st := unsafe { env.state }
					if cx_stdlib_alias(mut st, name[..idx]) {
						return Closure{}, false
					}
				}
				continue
			}
			ki := n.c.keys.index(name)
			if ki >= 0 {
				capm[name] = held_read(r.slots[n.slots[ki]])
				continue
			}
			if !isnil(r.cap) {
				if v := (*r.cap)[name] {
					capm[name] = v
				}
			}
		}
	}
	return Closure{
		params:         params
		body_:          [body]
		captured:       closure_captures(capm)
		defining_scope: ls
		compiled_:      cd
	}, true
}

// exec_fn_val answers a [?fn] as a value (cx-private#1998: n-body's offset
// binds one and calls it): the closure lambda_closure builds, as eval_fn's
// mk_closure_value carries it.
fn (mut r CRun) exec_fn_val(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if r.hosted || isnil(r.ds) || (env.state != unsafe { nil } && env.state.fn_capture_all) {
		return cx.Node{}, CCtl.bail
	}
	anon, ok := r.lambda_closure(n, mut env)
	if !ok {
		return cx.Node{}, CCtl.bail
	}
	return mk_closure_value(anon), CCtl.val
}

// exec_call_l is a call of a local name ([\$p X], \$p a slot of this body)
// whose value is a closure (cx-private#1998): eval_call_dispatch's bound-value
// arm (resolve_closure, then the call), run as a compiled call runs a def
// (compiled_call_closure). An err argument, a value that is not a closure (the
// walker's fall-through to a def or builtin of the name), an impure closure
// or an err answer bails, so the walker applies its own rule.
fn (mut r CRun) exec_call_l(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if r.hosted {
		return cx.Node{}, CCtl.bail
	}
	fv, fc := r.exec(n.kids[0], mut env)
	if fc != .val {
		return fv, fc
	}
	mut args := []cx.Node{cap: n.kids.len - 1}
	for k in n.kids[1..] {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if v.is_element() && is_err_value(v) {
			return cx.Node{}, CCtl.bail
		}
		args << v
	}
	return r.call_l_value(fv, args, mut env)
}

// call_l_value calls the closure value FV over ARGS (exec_call_l's local, or
// the value a [?fn] captured under the call's name: exec_call_d_args)
fn (mut r CRun) call_l_value(fv cx.Node, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	cl := resolve_closure(fv, env) or { return cx.Node{}, CCtl.bail }
	if cl.declared_impure || cl.has_effects || compiled_stack_near() {
		return cx.Node{}, CCtl.bail
	}
	// the value runs on its compiled body only (cx-core-code#171): a lambda
	// is not purity-checked, so its walker run may have effects (a call of an
	// impure def), and a bail of this body after it re-runs the whole body on
	// the walker -- the closure ran twice ([?match [$g] [case [err …] …]]).
	// A compiled run observes nothing (an impure call bails before it runs),
	// so a bail there bails this body before any effect.
	if isnil(cl.compiled()) || cl.compiled().bind || cl.partial_target().len > 0
		|| cl.operator_head() != '' || cl.builtin_name != '' || cl.fwd_native() != ''
		|| !isnil(env.eval_budget) || (!isnil(env.state) && env.state.strict && cl.returns_type != '') {
		return cx.Node{}, CCtl.bail
	}
	if cl.compiled().effectful && native_is_off() {
		// a closure whose body makes an effect call (a step that writes its
		// line): run inside this run when this is an effectful run itself,
		// its calls in this run's log; a plain run is marked and bails before
		// anything is done — its next call is an effectful run
		if !r.eff_ok {
			r.eff_want()
			return cx.Node{}, CCtl.bail
		}
		return r.exec_call_l_eff(&cl, args, mut env)
	}
	res := run_compiled(cl.compiled(), cl.defining_scope, cl.captured_ptr(), args, mut env) or {
		return cx.Node{}, CCtl.bail
	}
	if res.is_element() && is_err_value(res) {
		if is_resource_refusal_text(err_value_summary(res)) {
			r.rerr = res
			r.has_rerr = true
		}
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// map_lazy_value answers eval_map_directive's serial [?map] (cx-private#1999):
// the source owned as eval_owned_source owns a fresh combinator, the transform
// parked (iter_park_closure), the lazy iterator over the wrapped source — the
// transform runs once per pulled item, as on the walker.
fn (mut r CRun) map_lazy_value(n &CN, sv cx.Node, using_val cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	if isnil(env.state) {
		return cx.Node{}, CCtl.bail
	}
	if n.c.asts.len > 1 && iter_src_owned(n.c.asts[1]) {
		iter_own(sv)
	}
	cl_entry := iter_park_closure(using_val, mut env) or { return cx.Node{}, CCtl.bail }
	src := iter_wrap_source(sv, mut env)
	return mk_lazy_iterator_parked(.iter_map, [src, mk_scalar_string(iter_parked_sentinel)], cl_entry), CCtl.val
}

// exec_map_par_partial is exec_map_par for a partial [using [\$f A _ …]]: the
// partial build_partial_value builds (the def's value from the call's scope, the
// fixed arguments evaluated after the source, the holes as markers), then the
// walker's [par] branch over it.
fn (mut r CRun) exec_map_par_partial(n &CN, sv cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	u := n.c.asts[0] as cx.ProgramCall
	if !isnil(r.cap) {
		if u.name in *r.cap {
			return cx.Node{}, CCtl.bail
		}
	}
	ls := env.call_scope_of(r.ds)
	if isnil(ls) {
		return cx.Node{}, CCtl.bail
	}
	cl := closure_at(unsafe { &ls.closures }, u.name)
	if isnil(cl) {
		return cx.Node{}, CCtl.bail
	}
	if cl.builtin_name != '' || cl.operator_head() != '' {
		return cx.Node{}, CCtl.bail
	}
	if cl.param_specs.len > 0 {
		mut fixed_pos := 0
		for sp in cl.param_specs {
			if !sp.is_named && !sp.is_rest {
				fixed_pos++
			}
		}
		for i, kd in n.c.kinds {
			if kd == 'hole' && i >= fixed_pos {
				// the walker's CXER0102 refusal
				return cx.Node{}, CCtl.bail
			}
		}
	}
	target := mk_def_value(u.name, cl, mut env)
	mut template := []cx.Node{cap: n.c.kinds.len}
	mut ki := 1
	for kd in n.c.kinds {
		if kd == 'hole' {
			template << mk_hole_marker()
			continue
		}
		v, cv := r.exec(n.kids[ki], mut env)
		ki++
		if cv != .val {
			return v, cv
		}
		template << v
	}
	anon := Closure{
		ext: &ClosureExt{
			partial_target:   [target]
			partial_template: template
		}
	}
	using_val := mk_closure_value(anon)
	if n.name == 'map_lazy' {
		return r.map_lazy_value(n, sv, using_val, mut env)
	}
	items := iterate_env(sv, mut env)
	width := resolve_par_width(0, false) or { return cx.Node{}, CCtl.bail }
	results := par_map(anon, items, width, mut env) or { return cx.Node{}, CCtl.bail }
	return mk_eager_iterator(.iter_map, [sv, using_val], results), CCtl.val
}

// cn_reads_slot: the compiled tree N reads slot S (a .local of it), anywhere
// below it — a comprehension's steps and yield, a match's arms, every kid.
fn cn_reads_slot(n &CN, s int) bool {
	if isnil(n) {
		return false
	}
	if n.k == .local && n.slot == s {
		return true
	}
	for k in n.kids {
		if cn_reads_slot(k, s) {
			return true
		}
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			if cfor_step_reads_slot(st, s) {
				return true
			}
		}
		if cn_reads_slot(n.fr.yield, s) {
			return true
		}
	}
	return false
}

fn cfor_step_reads_slot(st CForStep, s int) bool {
	if cn_reads_slot(st.expr, s) || cn_reads_slot(st.skip, s) || cn_reads_slot(st.chunk, s) {
		return true
	}
	if !isnil(st.bar) {
		if cn_reads_slot(st.bar.gkey, s) {
			return true
		}
		for k in st.bar.keys {
			if cn_reads_slot(k, s) {
				return true
			}
		}
	}
	return false
}

// for_enum_chunks reads the source of a ($i, $x) generator over [?enumerate E]
// (cx-private#2046, pi-digits main: `[?enumerate [?chunks 10 [$str:split …]]]`):
// when E is [?chunks N S] over a plain S, the step walks S in slices of N with
// its chunk count N (CForStep.chunk, as a plain generator over [?chunks N S]
// does) and indexes the slices from 1 — CRun.for_step's gen_enum arm and the
// native gen_for's already take a chunked gen_enum, so the slices stay native
// instead of an opaque [?chunks …] value. Anything else is E itself, no
// chunk; ok false over an in-place [$range] (cx-core-code#232: the walker
// reads it in place).
@[noinline]
fn (mut c CCtx) for_enum_chunks(v cx.ProgramNode) (&CN, cx.ProgramNode, bool) {
	if v is cx.ProgramDirective {
		if v.name == 'chunks' && v.path().len == 0 && v.slots().len == 2
			&& v.slots()[0].kind == .positional && v.slots()[1].kind == .positional
			&& !directive_has_spread(v) {
			if src_is_inplace_range(v.slots()[1].value) {
				return unsafe { nil }, v, false
			}
			return c.node(v.slots()[0].value), v.slots()[1].value, true
		}
	}
	return unsafe { nil }, v, true
}

// for_pair_pattern answers the two names of a `($a, $b)` pattern of plain
// bindings, or none.
fn for_pair_pattern(p cx.ProgramNode) ?[]string {
	if p is cx.ProgramLiteral {
		if p.kind != .sequence_lit || p.items().len != 2 || p.path().len > 0 {
			return none
		}
		mut out := []string{}
		for it in p.items() {
			if it is cx.ProgramBinding {
				if it.path().len > 0 || it.is_rest() || it.type_test() != '' || it.name == '_' {
					return none
				}
				out << it.name
				continue
			}
			return none
		}
		if out[0] == out[1] {
			return none
		}
		return out
	}
	return none
}

// for_plain_items answers a generator source's items when it is a plain
// sequence or array (the walker's for_generator_items over it is iterate);
// none for anything a [?for] walks another way (an iterator, a table, a map's
// keys, an err, a scalar).
fn for_plain_items(v cx.Node) ?[]cx.Node {
	if v.is_element() {
		el := v.element()
		if (el.name == seq_marker_name || el.name == arr_marker_name || el.name == '')
			&& el.attrs.len == 0 && !is_err_value(v) {
			// the field, not table_opt(): that copies the Element by value
			// (8% of fasta, one call per inner comprehension)
			if !isnil(el.table) {
				return none
			}
			return iterate(v)
		}
		return none
	}
	if v.is_sequence_node() || v.is_array_node() {
		return iterate(v)
	}
	return none
}

// int_range_args reads a compiled [$range lo hi step?] call's arguments when
// the builtin is the one called (not a def or binding of its name) and every
// argument is a plain int scalar — the walker's int lane (invoke_builtin's
// 'range'); none = anything else (a bigint, float, datetime or open end, an
// arg that bails), which the eager call answers.
fn (mut r CRun) int_range_args(n &CN, mut env MatchEnv) ?(i64, i64, i64) {
	if r.name_shadowed(n.name, env) {
		return none
	}
	if n.kids.len > 3 {
		return none
	}
	// on the stack: an array here was an allocation a comprehension over a range
	mut vals := [i64(0), 0, 1]!
	for idx, k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val || !v.is_scalar_node() || v.scalar_kind() != .int_type {
			return none
		}
		vals[idx] = scalar_int(v) or { return none }
	}
	return vals[0], vals[1], vals[2]
}

// call_range_bounds: a compiled call of a def that answers an int range — its
// bounds, read without building it (none: the call runs as any call does)
@[noinline]
fn (mut r CRun) call_range_bounds(n &CN, mut env MatchEnv) ?(i64, i64, i64) {
	// the arguments are slots, free names and literals only: read again when
	// the call falls back, so they must cost and do nothing. A free name is a
	// lookup the run caches (exec's .free arm) — a walker-hosted fold reads
	// its def's parameters as free names, so without it fasta's
	// [$line-starts $n] under a step that calls a closure parameter built the
	// whole range (cx-private#1886: the live set grew 3/6/11 MB at N =
	// 1M/2.5M/5M)
	for k in n.kids {
		if k.k !in [.lit, .local, .free] {
			return none
		}
	}
	mut args := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return none
		}
		args << v
	}
	clp, cc := r.call_d_closure(n, args, mut env)
	if cc != .val || isnil(clp) {
		return none
	}
	return range_def_bounds(clp, args, mut env)
}

// range_def_bounds (cx-private#1886): a call of a pure compiled def whose whole
// body is an int [$range lo hi step?] — the bounds that call's range would
// have, its operands read over the call's arguments in a run of the def's
// own, without building the range. A def's answer is the built range, so a
// fold over [$line-starts $n] held fasta's 2,083,334 line starts (~50 MB at
// the official size) live for the whole fold, and the pacer's goal doubled
// over them. none: the call runs as any call does.
fn range_def_bounds(cl &Closure, args []cx.Node, mut env MatchEnv) ?(i64, i64, i64) {
	if isnil(cl) || isnil(cl.compiled()) || isnil(cl.compiled().root) || cl.declared_impure
		|| cl.has_effects || cl.is_idempotent || cl.is_memo || cl.returns_type != ''
		|| cl.captured_len() > 0 || cl.partial_target().len > 0 || cl.operator_head() != ''
		|| cl.builtin_name != '' || cl.fwd_native() != '' || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return none
	}
	cd := cl.compiled()
	root := cd.root
	if root.k != .call_b || root.name != 'range' || root.kids.len !in [2, 3]
		|| args.len != cd.nparam || cd.nslots > compiled_stack_slots_max {
		return none
	}
	mut r := CRun{
		slots: []cx.Node{len: cd.nslots}
		ds:    unsafe { cl.defining_scope }
		cd:    unsafe { cd }
	}
	for i, a in args {
		r.slots[i] = held_read(a)
	}
	return r.int_range_args(root, mut env)
}

// exec_reduce_range is the compiled [?reduce] over an int range walked in
// place: the init, then one step per integer, as the eager range's items
// reduce_fold_of answers the transient fold for a compiled [?reduce]'s step
// (the accumulator parameter and body CCtx.reduce kept), or nil — the walker's
// reduce_pvec_fold decision over the same step text (cx-private#1836: the
// fold the walker meets runs compiled; without it array:put copied the path
// to the leaf on every step, 2.5x the allocation of the walker's in-place
// write — the put/fold ratio case at 7x against its 10x bound under load).
fn reduce_fold_of(n &CN, env MatchEnv) &PVecFold {
	if n.c.keys.len != 1 || n.c.asts.len != 1 {
		return unsafe { nil }
	}
	return reduce_pvec_fold_step(n.c.keys[0], n.c.asts[0], env)
}

@[noinline]
fn (mut r CRun) exec_reduce_range(n &CN, lo i64, hi i64, step i64, mut fold &PVecFold, mut env MatchEnv) (cx.Node, CCtl) {
	if step == 0 {
		return cx.Node{}, CCtl.bail
	}
	if n.acc_dead && isnil(fold) {
		return r.exec_reduce_range_dead(n, lo, hi, step, mut env)
	}
	mut acc, ci := r.exec(n.kids[1], mut env)
	if ci != .val {
		return acc, ci
	}
	if acc.is_element() && is_err_value(acc) {
		return cx.Node{}, CCtl.bail
	}
	// the compact tier (compiled_kernel.v): the step's flat operations over the
	// run's slots (fasta's draw); a guard in them runs that step on the tree
	mut stk := unsafe { &CKernel(nil) }
	mut kfr := unsafe { &f64(nil) }
	mut kir := unsafe { &i64(nil) }
	mut knr := unsafe { &cx.Node(nil) }
	mut ktry := !cn_ks_no(n.kids[2]) && kernel_env_ok(env)
	if ktry {
		stk = r.site_kernel_x(n.kids[2], true, mut env)
	}
	// a step that answers its accumulator's record with one text grown writes
	// the record and the text where they are once a step of this fold made
	// them (kernel_append_ok)
	mut kscan := KScan{}
	mut kown := KOwn{
		app: true
		sc:  unsafe { voidptr(&kscan) }
	}
	mut v := lo
	for (step > 0 && v <= hi) || (step < 0 && v >= hi) {
		if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
			&& timeout_cancel_pending(env))
			|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
			return cx.Node{}, CCtl.bail
		}
		r.slot_set(n.slots[0], acc)
		r.slot_set(n.slots[1], cx.mk_int(v))
		if !isnil(fold) {
			fold_step_enter(mut fold, acc)
		}
		mut kdone := false
		if !isnil(stk) {
			if isnil(kfr) {
				// the step kernel's registers, once for the fold
				kfr = unsafe { &f64(C.alloca(usize(kernel_max_f + 1) * sizeof(f64))) }
				kir = unsafe { &i64(C.alloca(usize(kernel_max_i + 1) * sizeof(i64))) }
				knr = unsafe { &cx.Node(C.alloca(usize(kernel_max_n + 1) * sizeof(cx.Node))) }
			}
			kv, kok := kernel_run(stk, unsafe { &cx.Node(r.slots.data) }, if stk.ap_scat >= 0 {
				unsafe { &kown }
			} else {
				unsafe { &KOwn(nil) }
			}, kfr, kir, knr)
			kernel_done(stk, kok)
			if kok {
				acc = kv
				kdone = true
			} else {
				// the tree answers this step: what it answers is not the fold's own
				kown.rec = unsafe { nil }
				kown.buf = unsafe { nil }
				if kernel_tired(stk) {
					stk = unsafe { nil }
				}
			}
		} else if ktry {
			// the step's first evaluations run on the tree (they fill the
			// field sites the kernel reads); then its kernel is built
			stk = r.site_kernel_x(n.kids[2], true, mut env)
			if isnil(stk) && (cn_ks_no(n.kids[2]) || n.kids[2].c.ks.seen >= u8(kernel_min_runs)) {
				ktry = false
			}
		}
		if !kdone {
			nv, cn := r.exec(n.kids[2], mut env)
			if cn != .val {
				return nv, cn
			}
			if nv.is_element() && is_err_value(nv) {
				return cx.Node{}, CCtl.bail
			}
			acc = nv
		}
		if (step > 0 && v > max_i64 - step) || (step < 0 && v < min_i64 - step) {
			break
		}
		v += step
	}
	return acc, CCtl.val
}

// exec_reduce_range_dead is exec_reduce_range for a step that never reads
// its accumulator (cx-private#1869; the walker's reduce_range_dead_acc): the
// latest answer is held in one heap cell, emptied before each step, the steps
// run in exec_into's frame, and the dead stack below this frame is zeroed
// after a step that allocated a quarter megabyte or more — one answer is live
// while the next is built, not two. The accumulator's slot holds null.
@[noinline]
fn (mut r CRun) exec_reduce_range_dead(n &CN, lo i64, hi i64, step i64, mut env MatchEnv) (cx.Node, CCtl) {
	mut cell := [cx.Node{}]
	ci := r.exec_into(n.kids[1], mut cell, mut env)
	if ci != .val {
		return cell[0], ci
	}
	mut base := fold_alloc_now()
	mut v := lo
	for (step > 0 && v <= hi) || (step < 0 && v >= hi) {
		if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
			&& timeout_cancel_pending(env))
			|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
			return cx.Node{}, CCtl.bail
		}
		r.slots[n.slots[0]] = cx.mk_null()
		r.slots[n.slots[1]] = cx.mk_int(v)
		cell[0] = cx.Node{}
		base = fold_scrub_after_step(base)
		cn := r.exec_into(n.kids[2], mut cell, mut env)
		if cn != .val {
			return cell[0], cn
		}
		if (step > 0 && v > max_i64 - step) || (step < 0 && v < min_i64 - step) {
			break
		}
		v += step
	}
	return cell[0], CCtl.val
}

// exec_into runs `n` into cell[0] and answers its control: the answer passes
// through this frame, not the caller's, so the caller's frame names no
// answer (exec_reduce_range_dead). An err answer is .bail with cell[0]
// emptied — the check reads the answer here, not in the fold's frame: every
// copy of cell[0] the fold's frame made to test it (an unoptimized build
// gives each its own slot) kept the previous answer reachable from that live
// frame through the whole next step, above the scrubbed stack
// (cx-private#2104: 3.0x one answer on the cb3920dc8 dev build).
@[noinline]
fn (mut r CRun) exec_into(n &CN, mut cell []cx.Node, mut env MatchEnv) CCtl {
	v, c := r.exec(n, mut env)
	if c == .val && v.is_element() && is_err_value(v) {
		cell[0] = cx.Node{}
		return CCtl.bail
	}
	cell[0] = v
	return c
}

fn (mut r CRun) exec_for(f &CFor, mut env MatchEnv) (cx.Node, CCtl) {
	v, c, _ := r.exec_for_x(f, false, mut env)
	return v, c
}

// exec_for_x is exec_for; with `first` (the builtin $first of a [?for]
// yielding a sequence) it answers the comprehension's first item itself when
// it has one — what $first reads off the shaped answer (its items[0]) —
// without building that answer (fasta: three blocks per draw), true then.
fn (mut r CRun) exec_for_x(f &CFor, first bool, mut env MatchEnv) (cx.Node, CCtl, bool) {
	// a hosted run's own comprehension is reported by eval_for_comp, which hosts it
	if !f.src_bind || (r.hosted && r.fdepth == 0) {
		return r.exec_for_xb(f, first, mut env)
	}
	prev_hit := r.plan_hit
	prev_src := r.plan_src
	r.plan_hit = false
	v, c, b := r.exec_for_xb(f, first, mut env)
	if r.plan_hit && c == .val {
		mut pr := plan_run_begin(f.ast, 'list', r.plan_src)
		plan_record(mut pr, v)
	}
	r.plan_hit = prev_hit
	r.plan_src = prev_src
	return v, c, b
}

// exec_idiv_or_sum is exec_node's one return for the builtins idiv and sum: `[idiv A B]`
// (exec_idiv), `[$sum F]` of a comprehension (exec_sum), and any other call of either as the
// generic builtin call answers it (exec_call_b_generic).
fn (mut r CRun) exec_idiv_or_sum(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.op == .b_idiv && n.kids.len == 2 {
		return r.exec_idiv(n, mut env)
	}
	if n.op == .b_sum && n.kids.len == 1 && n.kids[0].k == .for_ {
		return r.exec_sum(n, mut env)
	}
	return r.exec_call_b_generic(n, mut env)
}

// exec_call_b_generic is exec_node's generic builtin call: every argument evaluated in order,
// then the builtin over them; an element answer bails (the walker answers it).
@[noinline]
fn (mut r CRun) exec_call_b_generic(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	mut args := []cx.Node{cap: n.kids.len}
	for k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		args << v
	}
	res := invoke_builtin(n.name, args) or { return cx.Node{}, CCtl.bail }
	// an item [$first] / [$last] / [$nth] reads out of a sequence is the
	// walker's answer when it is an element too (the first fabric link of a
	// connector binding, https://github.com/cx-home/cx-core-code/issues/413
	// P3); an err answer bails as every builtin's does
	if res.is_element() && (n.op != .b_range || is_err_value(res))
		&& (is_err_value(res) || !crun_seq_item_read(n.name, args)) {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// exec_sum answers `[$sum F]` for a comprehension `F`: its field's column folded (sum_column),
// or the builtin over F's answer as the generic builtin call answers it.
//
// Its own frame, reached from exec_node by a bare return: exec_node is a frame of every level of
// a compiled run's recursion, and the wasm build compiles the evaluator at -O0 (every local of
// every branch takes stack) against a fixed linear-stack budget (cx_stack_guard.c; code.md §7.7).
@[noinline]
fn (mut r CRun) exec_sum(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if s := r.sum_column(n.kids[0].fr, mut env) {
		return s, CCtl.val
	}
	f := n.kids[0].fr
	plain_for := !isnil(f) && f.yform == .sequence && f.oform == .sequence
	unplanned := !isnil(f) && (!f.src_bind || (r.hosted && r.fdepth == 0))
	if plain_for && !r.discard {
		res, rc, done := r.fold_for(n, f, unplanned, mut env)
		if done {
			return res, rc
		}
	} else if plain_for && unplanned {
		res, rc, done := r.sum_in_place(n, f, mut env)
		if done {
			return res, rc
		}
	}
	v, cv := r.exec(n.kids[0], mut env)
	if cv != .val {
		return v, cv
	}
	res := invoke_builtin(n.name, [v]) or { return cx.Node{}, CCtl.bail }
	if res.is_element() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// sum_in_place answers `[$sum F]` for the comprehension `f` over the
// comprehension's own result buffer (cx-examples#249): exec_for_xb's steps,
// then the builtin sum over a sequence view of the buffer — the same items in
// the same order as the answer exec_for builds, so the same total, lane and
// refusal — and the buffer kept for the next comprehension at this depth.
// exec_for handed a buffer of 4,096 items or more out as its answer, so every
// such sum grew a fresh buffer and dropped it: spectral-norm 5,500 builds
// ~220,000 sequences of 5,500 items (~29 GB over the run) only to sum each
// one. A buffer holding an empty yield (the answer drops those) is left to
// exec_for: false, and the comprehension runs again there (it is pure).
fn (mut r CRun) sum_in_place(n &CN, f &CFor, mut env MatchEnv) (cx.Node, CCtl, bool) {
	d := r.fdepth
	if r.fbufs.cap == 0 {
		// lever 7: the thread's spare table
		r.fbufs = ftab_take()
	}
	for r.fbufs.len <= d {
		r.fbufs << []cx.Node{}
	}
	mut results := r.fbufs[d]
	results.clear()
	was_done := r.for_done
	r.for_done = f.take == 0 || f.ptake == 0
	for st in f.steps {
		if st.kind == .drop_while {
			// still dropping, until the predicate first fails
			r.slots[st.slots[0]] = cx.mk_bool(true)
		}
	}
	r.fdepth++
	ctl := if r.for_done {
		CCtl.val
	} else if f.nbar > 0 {
		r.for_barriers(f, mut results, mut env)
	} else {
		r.for_step(f, 0, mut results, mut env)
	}
	r.fdepth--
	r.for_done = was_done
	mut res := cx.Node{}
	mut rc := ctl
	mut done := true
	if ctl == .val {
		if for_results_have_empty_yield(results) {
			done = false
		} else {
			view := cx.mk_element(cx.Element{
				name:  ''
				attrs: unsafe { crun_no_attrs }
				items: results
			})
			if s := invoke_builtin(n.name, [view]) {
				if s.is_element() {
					rc = .bail
				} else {
					res = s
				}
			} else {
				rc = .bail
			}
		}
	}
	// the buffer kept, its items dropped (exec_for_xb's own epilogue)
	unsafe { vmemset(results.data, 0, results.len * int(sizeof(cx.Node))) }
	results.clear()
	r.fbufs[d] = results
	if ctl != .val {
		return cx.Node{}, ctl, true
	}
	return res, rc, done
}

// fold_for answers `[$sum F]` / `[$max F]` / `[$min F]` of a comprehension F
// whose yields shape into a sequence (lever 5,
// https://github.com/cx-home/cx-core-code/issues/297): F runs into the thread's
// spare yield buffer (g_nbuf_pool, taken off the stack while it runs, so a
// nested fold takes its own), and when every yield is a plain int the answer
// is folded on the stack — the builtin's own for ints (a sum that would leave
// i64 is left to the builtin); yields that are all scalars answer what the
// builtin answers over them (the shaped answer: node_push keeps every item that
// is not an element); a yield that is an element answers false — the caller's
// lane runs F again (it is pure), except a $sum's unplanned comprehension with
// no empty yield, which the builtin reads over its yields as sum_in_place did.
// A comprehension a fused plan answered (plan_hit) answers false as well, so
// its plan run is reported as before. fannkuch-redux's combine was a fresh run
// per k=3 tally, each of its comprehensions a new buffer table, buffer, view
// element and argument array (~280 B; perf-297d probe 11-26).
@[noinline]
fn (mut r CRun) fold_for(n &CN, f &CFor, unplanned bool, mut env MatchEnv) (cx.Node, CCtl, bool) {
	if isnil(f) || f.yform != .sequence || f.oform != .sequence || f.nbar > 0 {
		return cx.Node{}, CCtl.val, false
	}
	mut results := nbuf_take()
	prev_hit := r.plan_hit
	prev_src := r.plan_src
	r.plan_hit = false
	was_done := r.for_done
	r.for_done = f.take == 0 || f.ptake == 0
	for st in f.steps {
		if st.kind == .drop_while {
			// still dropping, until the predicate first fails
			r.slots[st.slots[0]] = cx.mk_bool(true)
		}
	}
	// a $sum with neither bound adds its yields as they are made (CRun.sfd):
	// spectral-norm's row sum held its 5,500 float yields in a buffer no thread
	// keeps (fbuf_keep_max), 24 B an item of the 605,000,000 a run
	// (https://github.com/cx-home/cx-examples/issues/249)
	stream := n.name == 'sum' && f.take < 0 && f.ptake < 0
	prev_sfd := r.sfd
	prev_lane := r.sum_lane
	prev_bad := r.sum_bad
	prev_i := r.sum_i
	prev_f := r.sum_f
	prev_n := r.sum_n
	r.fdepth++
	if stream {
		r.sfd = r.fdepth
		r.sum_lane = 0
		r.sum_bad = false
		r.sum_i = 0
		r.sum_f = FBlockSum{}
		r.sum_n = 0
	}
	ctl := if r.for_done { CCtl.val } else { r.for_step(f, 0, mut results, mut env) }
	r.fdepth--
	r.for_done = was_done
	hit := r.plan_hit
	r.plan_hit = prev_hit
	r.plan_src = prev_src
	s_lane := if stream { r.sum_lane } else { u8(0) }
	s_bad := stream && r.sum_bad
	s_i := r.sum_i
	s_f := r.sum_f.sum()
	r.sfd = prev_sfd
	r.sum_lane = prev_lane
	r.sum_bad = prev_bad
	r.sum_i = prev_i
	r.sum_f = prev_f
	r.sum_n = prev_n
	if s_lane != 0 {
		// every yield was added (nothing is in the buffer), or one after the
		// first was not: F runs again in the caller's lane
		nbuf_give(results)
		if ctl != .val {
			return cx.Node{}, ctl, true
		}
		if s_bad || hit || results.len > 0 {
			return cx.Node{}, CCtl.val, false
		}
		if s_lane == 1 {
			return cx.mk_int(s_i), CCtl.val, true
		}
		return cx.mk_float(s_f), CCtl.val, true
	}
	mut res := cx.Node{}
	mut rc := ctl
	mut done := ctl != .val
	if ctl == .val && !hit && results.len > 0 {
		mut ints := true
		mut elems := false
		mut acc := i64(0)
		is_sum := n.name == 'sum'
		is_max := n.name == 'max'
		for i, x in results {
			if x.is_element() {
				ints = false
				elems = true
				break
			}
			if !ints {
				continue
			}
			if !x.is_scalar_node() {
				ints = false
				continue
			}
			sv := x.scalar_node()
			if sv.data_type != cx.ScalarType.int_type || !sv.value.is_int() {
				ints = false
				continue
			}
			v := sv.value.int_value()
			if is_sum {
				t := acc + v
				if (v > 0 && t < acc) || (v < 0 && t > acc) {
					// past i64: the builtin's answer
					ints = false
					continue
				}
				acc = t
			} else if i == 0 || (is_max && v > acc) || (!is_max && v < acc) {
				acc = v
			}
		}
		if ints {
			res = cx.mk_int(acc)
			done = true
		} else if !elems || (is_sum && unplanned && !for_results_have_empty_yield(results)) {
			view := cx.mk_element(cx.Element{
				name:  ''
				attrs: unsafe { crun_no_attrs }
				items: results
			})
			if s := invoke_builtin(n.name, [view]) {
				if s.is_element() {
					rc = .bail
				} else {
					res = s
				}
			} else {
				rc = .bail
			}
			done = true
		}
	}
	// the buffer back to the thread's stack, its items dropped
	nbuf_give(results)
	if ctl != .val {
		return cx.Node{}, ctl, true
	}
	return res, rc, done
}

// sum_column answers `[$sum F]` for the comprehension `f` when it is one field of a shaped record
// list's records (fused_project_field) and the field's column folds (sum_column_of), with its plan
// record; none — the call runs as always. The source is a plain binding (src_bind): reading it
// here does nothing else.
fn (mut r CRun) sum_column(f &CFor, mut env MatchEnv) ?cx.Node {
	if !f.src_bind || isnil(f.ast) || f.steps.len != 1 || f.steps[0].kind != .gen
		|| isnil(f.steps[0].expr) || !isnil(f.steps[0].skip) || !isnil(f.steps[0].chunk)
		|| fused_off || g_fused_force_off || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return none
	}
	sv, c := r.exec(f.steps[0].expr, mut env)
	if c != .val {
		return none
	}
	l := sv.shaped_record_list() or { return none }
	if l.len() == 0 {
		return none
	}
	j := fused_project_field(*f.ast, l)
	if j < 0 {
		return none
	}
	s := sum_column_of(l, j, false) or { return none }
	mut pr := plan_run_begin(f.ast, 'list', sv)
	pr.fused = true
	pr.set(0, 'kernel', 'scan')
	pr.set(1, 'kernel', 'field')
	pr.columns = [l.chunks[0].keys()[j].key_value.string_value()]
	plan_record(mut pr, cx.mk_null())
	g_fused_runs++
	return s
}

// for_handoff_min: the answer length from which exec_for_xb hands its yield
// buffer out as the answer instead of copying it (cx-core-code#233)
const for_handoff_min = 4096

// for_results_have_empty_yield: a sequence answer drops each empty yield
// (`[]`, the empty sequence marker) — a buffer holding one cannot be the answer
fn for_results_have_empty_yield(results []cx.Node) bool {
	for x in results {
		if for_yield_is_empty(x) {
			return true
		}
	}
	return false
}

// for_yield_is_empty: X is the empty yield a sequence answer drops — the empty
// sequence `()` (its marker element with no items); the native [?for] asks the
// same of an opaque yield (cx-private#2049)
fn for_yield_is_empty(x cx.Node) bool {
	return x.is_element() && x.element_head().name == seq_marker_name
		&& x.element().items.len == 0
}

// for_countable: a comprehension `$count` may count as it runs (cx-examples#249)
// — a sequence answer with no bound and no barrier step, so its answer's items
// are exactly its non-empty yields, one each
fn for_countable(f &CFor) bool {
	return f.yform == .sequence && f.oform == .sequence && f.take < 0 && f.ptake < 0 && f.nbar == 0
}

// for_yields_once_per_item: every step after the first generator is a [= …]
// bind, so each item of that generator makes exactly one frame and one yield
// (cx-core-code#233)
fn for_yields_once_per_item(f &CFor) bool {
	for j in 1 .. f.steps.len {
		if f.steps[j].kind != .bind {
			return false
		}
	}
	return f.nbar == 0
}

// range_item_count: the items of the int range lo..hi by step (step != 0), 0
// when it is empty
fn range_item_count(lo i64, hi i64, step i64) i64 {
	if (step > 0 && lo > hi) || (step < 0 && lo < hi) {
		return 0
	}
	span := if step > 0 { u64(hi) - u64(lo) } else { u64(lo) - u64(hi) }
	st := if step > 0 { u64(step) } else { u64(0) - u64(step) }
	q := span / st
	if q >= u64(max_i64) {
		return max_i64
	}
	return i64(q) + 1
}

// exec_for_xb is exec_for_x's run.
fn (mut r CRun) exec_for_xb(f &CFor, first bool, mut env MatchEnv) (cx.Node, CCtl, bool) {
	d := r.fdepth
	// a comprehension over a fold's own array answers that array, each yield
	// written in the record the fold built (for_fold_try, compiled_kernel.v;
	// https://github.com/cx-home/cx-core-code/issues/308) — before this depth's
	// buffer is made: it needs none
	fold := !first && for_fold_shape(f) && !(r.discard && d == 0) && !(r.cfd > 0 && d + 1 == r.cfd)
		&& kernel_env_ok(env)
	mut fo := KForOwn{}
	if fold {
		fold_was := r.for_done
		r.for_done = false
		r.fdepth++
		fo = r.for_fold_try(f, mut env)
		r.fdepth--
		r.for_done = fold_was
		if fo.ctl != .val {
			return cx.Node{}, fo.ctl, false
		}
		if fo.done {
			return fo.src, CCtl.val, false
		}
	}
	if r.fbufs.cap == 0 {
		// lever 7: the thread's spare table
		r.fbufs = ftab_take()
	}
	for r.fbufs.len <= d {
		r.fbufs << []cx.Node{}
	}
	mut results := r.fbufs[d]
	results.clear()
	was_done := r.for_done
	r.for_done = f.take == 0 || f.ptake == 0
	for st in f.steps {
		if st.kind == .drop_while {
			// still dropping, until the predicate first fails
			r.slots[st.slots[0]] = cx.mk_bool(true)
		}
	}
	r.fdepth++
	frec0 := r.frec
	r.frec = 0
	ctl := if r.for_done {
		CCtl.val
	} else if f.nbar > 0 {
		r.for_barriers(f, mut results, mut env)
	} else if fold {
		r.for_fold_rest(f, fo, mut results, mut env)
	} else {
		r.for_step(f, 0, mut results, mut env)
	}
	nfrec := r.frec
	r.frec = frec0
	r.fdepth--
	r.for_done = was_done
	defer {
		// the buffer kept for the next comprehension at this depth, its
		// items dropped (nothing reads them past the shaped copy below)
		unsafe { vmemset(results.data, 0, results.len * int(sizeof(cx.Node))) }
		results.clear()
		r.fbufs[d] = results
	}
	if ctl != .val {
		return cx.Node{}, ctl, false
	}
	if first && f.yform == .sequence && f.oform == .sequence {
		for x in results {
			if x.is_element() && x.element_head().name == seq_marker_name
				&& x.element().items.len == 0 {
				continue
			}
			return x, CCtl.val, true
		}
	}
	// cx-core-code#233: a large sequence answer with no empty yield in it IS the
	// buffer — handed out, not copied (the copy held the answer twice at the
	// peak); the next comprehension at this depth starts a fresh buffer. A
	// small answer is copied so a per-item inner [?for] keeps reusing one.
	// https://github.com/cx-home/cx-examples/issues/249: a buffer past fbuf_keep_max
	// that its answer fills exactly (for_step sized it to the range) is the answer
	// too — the run keeps no buffer that long past its end, so the copy bought an
	// array a comprehension and nothing else (mandelbrot's row: 2,000 items, the
	// buffer and its copy 48 KB each on every [par] worker).
	if f.yform == .sequence && f.oform == .sequence && (results.len >= for_handoff_min
		|| (results.len > fbuf_keep_max && results.cap == results.len))
		&& !for_results_have_empty_yield(results) {
		items := results
		r.fbufs[d] = []cx.Node{}
		results = []cx.Node{}
		return cx.mk_element(cx.Element{ name: '', attrs: unsafe { crun_no_attrs }, items: items }), CCtl.val, false
	}
	if f.yform == .sequence && f.oform == .sequence && results.len > 0 && results.len <= fbuf_keep_max
		&& !for_results_have_empty_yield(results) {
		// lever 8: the answer in one packed block (Element + items), the
		// thread's spare when one fits; the caller learns it is fresh
		blk := seq_spare_take(results.len)
		g_for_fresh = blk
		g_for_fresh_rec = nfrec == results.len
		return cx.mk_element_packed_at(blk, 0, '', unsafe { crun_no_attrs }, results), CCtl.val, false
	}
	mut shaped := []cx.Node{cap: results.len}
	match f.yform {
		.sequence {
			for x in results {
				if x.is_element() && x.element_head().name == seq_marker_name
					&& x.element().items.len == 0 {
					continue
				}
				node_push(mut shaped, x)
			}
		}
		.array {
			for x in results {
				if is_arr_value(x) {
					shaped << x
				} else {
					shaped << mk_arr_value([x])
				}
			}
		}
		.map {
			return cx.Node{}, CCtl.bail, false
		}
	}
	match f.oform {
		.sequence {
			return cx.mk_element(cx.Element{ name: '', attrs: unsafe { crun_no_attrs }, items: shaped }), CCtl.val, false
		}
		.array {
			return mk_arr_value(shaped), CCtl.val, false
		}
		.map {
			return cx.Node{}, CCtl.bail, false
		}
	}
}

// for_shaped_walk runs generator step `st` (i) of `f` over the shaped record list `l` past its first
// `skip` records, each record built from its chunk's columns as it is walked (Chunk.record) and
// dropped after its step — the items for_plain_items would answer, in their order, with the index
// of a [?enumerate] pair counted from 1 after the skip as there; the answer sized once when this
// is the outermost generator (cx-core-data#83 row 4: a 1e6-row list's twin held ~230 MB).
@[noinline]
fn (mut r CRun) for_shaped_walk(f &CFor, i int, st &CForStep, l &cx.ShapedRecordList, skip int, mut out []cx.Node, mut env MatchEnv) CCtl {
	n := l.len() - skip
	if n <= 0 {
		return .val
	}
	if i == 0 && out.len == 0 && out.cap < n && n > 16 {
		mut want := n
		if f.take >= 0 && f.take < i64(want) {
			want = int(f.take)
		}
		if f.ptake >= 0 && f.ptake < i64(want) {
			want = int(f.ptake)
		}
		out = []cx.Node{cap: want}
	}
	mut k := 0
	for ch in l.chunks {
		if k + ch.rows <= skip {
			k += ch.rows
			continue
		}
		r0 := if skip > k { skip - k } else { 0 }
		for row in r0 .. ch.rows {
			if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
				&& timeout_cancel_pending(env))
				|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
				return .bail
			}
			item := ch.record(row)
			if st.kind == .gen {
				r.slots[st.slots[0]] = item
			} else {
				r.slots[st.slots[0]] = cx.mk_int(i64(k + row - skip + 1))
				r.slots[st.slots[1]] = item
			}
			c := r.for_step(f, i + 1, mut out, mut env)
			if c != .val {
				return c
			}
			if r.for_done {
				return .val
			}
		}
		k += ch.rows
	}
	return .val
}

// CX_FOR_LEAF=0: every yield through for_step — the A/B arm
const for_leaf_off = os.getenv('CX_FOR_LEAF') == '0'

// for_leaf_ok: generator step I is the last clause, its yield is no kernel site
// and nothing counts, sums, drops or bounds the answer — for_step at the yield
// would only evaluate it and push it
// (https://github.com/cx-home/cx-core-code/issues/455)
fn (r &CRun) for_leaf_ok(f &CFor, i int) bool {
	return !for_leaf_off && i + 1 == f.steps.len && cn_ks_no(f.yield)
		&& !(r.cfd > 0 && r.fdepth == r.cfd) && !(r.discard && r.fdepth == 1)
		&& !(r.sfd > 0 && r.fdepth == r.sfd) && f.take < 0 && f.ptake < 0
}

// for_leaf is for_step at the yield when the caller has found none of its other
// cases can hold (the generator's loop, `leaf`)
@[inline]
fn (mut r CRun) for_leaf(f &CFor, mut out []cx.Node, mut env MatchEnv) CCtl {
	scrub_point()
	frec0 := r.frec
	g_rec_fresh = unsafe { nil }
	v, cv := if cn_pel_flat(f.yield) {
		r.exec_pel_flat(f.yield.c.pel, f.yield.c.pkids, mut env)
	} else {
		r.exec(f.yield, mut env)
	}
	if cv != .val {
		return cv
	}
	r.frec = frec0
	if !isnil(g_rec_fresh) {
		if v.map_is_shaped() && voidptr(v.shaped_map()) == g_rec_fresh {
			r.frec++
		}
		g_rec_fresh = unsafe { nil }
	}
	node_push(mut out, v)
	return .val
}

fn (mut r CRun) for_step(f &CFor, i int, mut out []cx.Node, mut env MatchEnv) CCtl {
	if i == f.steps.len {
		// the previous item's frames below are dead (cx-private#1924)
		scrub_point()
		mut v := cx.Node{}
		mut cv := CCtl.val
		mut kdone := false
		frec0 := r.frec
		g_rec_fresh = unsafe { nil }
		if !cn_ks_no(f.yield) {
			// the compact tier (compiled_kernel.v): the yield's flat operations
			// over the run's slots; a guard in them runs it on the tree
			yk := r.site_kernel(f.yield, mut env)
			if !isnil(yk) {
				kv, kok := kernel_exec(yk, unsafe { &cx.Node(r.slots.data) }, unsafe { nil })
				kernel_done(yk, kok)
				if kok {
					v = kv
					kdone = true
				}
			}
		}
		if !kdone {
			v, cv = r.exec(f.yield, mut env)
		}
		if cv != .val {
			return cv
		}
		// the record slice: a yield whose value is the record this thread built
		// last, during the yield, is its fresh record (a fold or comprehension
		// inside the yield counted its own: the count before it stands)
		r.frec = frec0
		if !isnil(g_rec_fresh) {
			if v.map_is_shaped() && voidptr(v.shaped_map()) == g_rec_fresh {
				r.frec++
			}
			g_rec_fresh = unsafe { nil }
		}
		if r.cfd > 0 && r.fdepth == r.cfd {
			// $count's comprehension (cx-examples#249): an empty yield is
			// dropped from the answer, any other value but a sequence or an
			// err is one item of it
			if v.is_element() {
				head := v.element_head().name
				if head == seq_marker_name || head == '' {
					if v.element().items.len == 0 {
						return .val
					}
					return .bail
				}
				if is_err_value(v) {
					return .bail
				}
			}
			r.count_n++
			return .val
		}
		if r.discard && r.fdepth == 1 {
			// cx-core-code#123: the root comprehension of a discarded
			// [?do] form — counted against its bounds, never held
			r.discard_n++
			if !r.discard_has_err && is_err_value(v) {
				r.discard_has_err = true
				r.discard_err = v
			}
			if f.take >= 0 && r.discard_n >= f.take {
				r.for_done = true
			}
			if f.ptake >= 0 && !is_absence_node(v) {
				r.discard_np++
				if r.discard_np >= f.ptake {
					r.for_done = true
				}
			}
			return .val
		}
		if r.sfd > 0 && r.fdepth == r.sfd {
			// [$sum F]'s yields added as they are made (fold_for): the first
			// yield picks the lane; one that is neither a plain int nor a float
			// is held as before (the buffer's lane, from the first yield on)
			if v.nkind == .scalar_node && v.skind == .float_type && r.sum_lane != 1 {
				r.sum_lane = 2
				r.sum_f.add(r.sum_n, crun_float_payload(v))
				r.sum_n++
				return .val
			}
			if v.nkind == .scalar_node && v.skind == .int_type && r.sum_lane != 2 {
				sv := v.scalar_node()
				if sv.value.is_int() {
					x := sv.value.int_value()
					t := r.sum_i + x
					if (x > 0 && t < r.sum_i) || (x < 0 && t > r.sum_i) {
						// past i64: the builtin's answer, over F run again
						r.sum_bad = true
						r.for_done = true
						return .val
					}
					r.sum_lane = 1
					r.sum_i = t
					return .val
				}
			}
			if r.sum_lane != 0 {
				r.sum_bad = true
				r.for_done = true
				return .val
			}
			r.sfd = 0
		}
		node_push(mut out, v)
		if f.take >= 0 && out.len >= f.take {
			r.for_done = true
		}
		if f.ptake >= 0 && !is_absence_node(v) {
			mut n := i64(0)
			for x in out {
				if !is_absence_node(x) {
					n++
				}
			}
			if n >= f.ptake {
				r.for_done = true
			}
		}
		return .val
	}
	st := unsafe { &f.steps[i] }
	match st.kind {
		.gen, .gen_enum, .gen_pair {
			mut skip := 0
			if !isnil(st.skip) {
				nv, cn := r.exec(st.skip, mut env)
				if cn != .val {
					return cn
				}
				ni := scalar_int(nv) or { return .bail }
				if ni < 0 || ni > i64(max_i32) {
					return .bail
				}
				skip = int(ni)
			}
			mut csize := 0
			if !isnil(st.chunk) {
				nv, cn := r.exec(st.chunk, mut env)
				if cn != .val {
					return cn
				}
				ni := scalar_int(nv) or { return .bail }
				if ni <= 0 || ni > i64(max_i32) {
					return .bail
				}
				csize = int(ni)
			}
			if st.kind == .gen && skip == 0 && csize == 0 && st.expr.k == .call_b
				&& st.expr.name == 'range' && st.expr.kids.len in [2, 3] {
				// an int [$range lo hi step?] is walked in place, never built
				// (cx-private#1877: a prefix-bounded comprehension over a
				// 3,000,000-item range costs what one over 3 items does)
				if lo, hi, step := r.int_range_args(st.expr, mut env) {
					if step == 0 {
						return .bail
					}
					// cx-core-code#233: the root comprehension's only generator, with
					// nothing after it but [= …] binds, yields once per item — its
					// buffer is sized to the range before the walk, not doubled
					// through it (3,000,000 items: doubling held ~1.4x the answer's
					// array again in dead generations at the peak)
					if i == 0 && out.len == 0 && !(r.discard && r.fdepth == 1)
						&& !(r.cfd > 0 && r.fdepth == r.cfd) && !(r.sfd > 0 && r.fdepth == r.sfd)
						&& for_yields_once_per_item(f) {
						n := range_item_count(lo, hi, step)
						mut want := if f.take >= 0 && f.take < n { f.take } else { n }
						if f.ptake >= 0 && f.ptake < want {
							want = f.ptake
						}
						if want > 16 && want <= i64(max_i32) && out.cap < want {
							// exactly the items (ensure_cap would round up to a power of two)
							out = []cx.Node{cap: int(want)}
						}
					}
					// the last clause's items, each yielded here (for_leaf)
					leaf := r.for_leaf_ok(f, i)
					mut v := lo
					for (step > 0 && v <= hi) || (step < 0 && v >= hi) {
						if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
							&& timeout_cancel_pending(env))
							|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
							return .bail
						}
						r.slot_set(st.slots[0], cx.mk_int(v))
						if leaf {
							c := r.for_leaf(f, mut out, mut env)
							if c != .val {
								return c
							}
						} else {
							c := r.for_step(f, i + 1, mut out, mut env)
							if c != .val {
								return c
							}
							if r.for_done {
								return .val
							}
						}
						if (step > 0 && v > max_i64 - step) || (step < 0 && v < min_i64 - step) {
							break
						}
						v += step
					}
					return .val
				}
			}
			mut src := cx.Node{}
			if st.kind == .gen && skip == 0 && csize == 0 && st.expr.k == .call_d && st.expr.slot == 1
				&& st.expr.kids.len == 2 {
				// a generator over [$array:windows A K]: each window built as
				// it is walked, never the array of all of them (k-nucleotide
				// held 1.25M windows live per frame: the GC marked them all)
				mut wargs := []cx.Node{cap: 2}
				for kid in st.expr.kids {
					v, cv := r.exec(kid, mut env)
					if cv != .val {
						return cv
					}
					wargs << v
				}
				clp, cc := r.call_d_closure(st.expr, wargs, mut env)
				if cc != .val {
					return cc
				}
				if witems, wk := fwd_windows_lazy(clp, wargs, mut env) {
					nw := witems.len - wk + 1
					if i == 0 && out.len == 0 && out.cap < nw && nw > 16 {
						mut want := nw
						if f.take >= 0 && f.take < i64(want) {
							want = int(f.take)
						}
						if f.ptake >= 0 && f.ptake < i64(want) {
							want = int(f.ptake)
						}
						out = []cx.Node{cap: want}
					}
					for wi in 0 .. nw {
						if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
							&& timeout_cancel_pending(env))
							|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
							return .bail
						}
						r.slots[st.slots[0]] = arr_native_rebuild(witems[wi..wi + wk])
						c := r.for_step(f, i + 1, mut out, mut env)
						if c != .val {
							return c
						}
						if r.for_done {
							return .val
						}
					}
					return .val
				}
				wv, wc := r.call_d_run(clp, wargs, mut env)
				if wc != .val {
					return wc
				}
				src = wv
			} else {
				sv, cs := r.exec(st.expr, mut env)
				if cs != .val {
					return cs
				}
				src = sv
				if i == 0 && f.src_bind {
					if _ := sv.shaped_record_list() {
						r.plan_hit = true
						r.plan_src = sv
					}
				}
			}
			if st.kind == .gen && skip == 0 && csize == 0 && st.expr.k in [.call_b, .call_d]
				&& iter_own_fresh_host_pull(src) {
				// cx-private#1836 (k-nucleotide): a host pull source not yet
				// read (strings:windows) answered by a CALL — fresh at every
				// evaluation, so a bail's re-run on the walker pulls it
				// afresh — is single-use and this comprehension its one
				// reader: pulled one item at a time here, as the walker's
				// iter_pull_walk pulls it, never built. The bail to the
				// walker that stood here cost the walk's ~420 ns per window
				// (frame, bind, guard, yield) where this step is ~70 ns.
				mut pi := i64(0)
				for {
					if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
						&& timeout_cancel_pending(env))
						|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
						return .bail
					}
					item, ended := iter_owned_read(src, pi, mut env)
					if ended {
						return .val
					}
					if item.is_element() && is_err_value(item) {
						return .bail
					}
					r.slots[st.slots[0]] = item
					c := r.for_step(f, i + 1, mut out, mut env)
					if c != .val {
						return c
					}
					if r.for_done {
						return .val
					}
					pi++
				}
			}
			if csize == 0 && st.kind in [.gen, .gen_enum] {
				// cx-core-data#83 row 4: a shaped record list is read a record at a time from its
				// chunks' columns, as the walker reads it (columnar_list_walk) — never its flat twin,
				// which for_plain_items builds (element()) and the list keeps while it lives
				if l := src.shaped_record_list() {
					return r.for_shaped_walk(f, i, st, l, skip, mut out, mut env)
				}
			}
			all_items := for_plain_items(src) or { return .bail }
			mut items := if skip == 0 { all_items } else if skip >= all_items.len { []cx.Node{} } else { all_items[skip..] }
			if csize > 0 {
				// [?chunks N …]'s items, as iter_chunks pulls them: a sequence
				// of N items each (a view of the source's), the last shorter
				mut chunks := []cx.Node{cap: (items.len + csize - 1) / csize}
				for start := 0; start < items.len; start += csize {
					end := if start + csize < items.len { start + csize } else { items.len }
					chunks << cx.mk_element(cx.Element{
						name:  seq_marker_name
						attrs: unsafe { crun_no_attrs }
						items: items[start..end]
					})
				}
				items = unsafe { chunks }
			}
			if i == 0 && out.len == 0 && out.cap < items.len && items.len > 16
				&& !(r.sfd > 0 && r.fdepth == r.sfd) {
				// the outermost generator sizes the answer once (it grew by
				// doubling: a large copy per doubling over 750k draws)
				mut want := items.len
				if f.take >= 0 && f.take < i64(want) {
					want = int(f.take)
				}
				if f.ptake >= 0 && f.ptake < i64(want) {
					want = int(f.ptake)
				}
				out = []cx.Node{cap: want}
			}
			// the last clause's items, each yielded here (for_leaf)
			leaf := r.for_leaf_ok(f, i)
			for ii, item in items {
				if g_signal_pending != 0 || (env.timeout_scope != unsafe { nil }
					&& timeout_cancel_pending(env))
					|| (env.current_worker != unsafe { nil } && env.current_worker.cancelled) {
					return .bail
				}
				if st.kind == .gen {
					r.slot_set(st.slots[0], item)
				} else if st.kind == .gen_enum {
					r.slots[st.slots[0]] = cx.mk_int(i64(ii + 1))
					r.slots[st.slots[1]] = item
				} else {
					// a two-item sequence, its items plain values: anything
					// else is structural_match's to judge
					if !item.is_element() {
						return .bail
					}
					pe := item.element()
					if (pe.name != seq_marker_name && pe.name != '') || pe.items.len != 2
						|| pe.attrs.len > 0 || pe.items[0].is_element() || pe.items[1].is_element() {
						return .bail
					}
					r.slots[st.slots[0]] = pe.items[0]
					r.slots[st.slots[1]] = pe.items[1]
				}
				if leaf {
					c := r.for_leaf(f, mut out, mut env)
					if c != .val {
						return c
					}
					continue
				}
				c := r.for_step(f, i + 1, mut out, mut env)
				if c != .val {
					return c
				}
				if r.for_done {
					return .val
				}
			}
			return .val
		}
		.filter {
			p, cp := r.exec(st.expr, mut env)
			if cp != .val {
				return cp
			}
			if p.is_element() && is_err_value(p) {
				return .bail
			}
			ebv := node_ebv(p) or { return .bail }
			if ebv {
				return r.for_step(f, i + 1, mut out, mut env)
			}
			return .val
		}
		.take_while {
			p, cp := r.exec(st.expr, mut env)
			if cp != .val {
				return cp
			}
			if p.is_element() && is_err_value(p) {
				return .bail
			}
			ebv := node_ebv(p) or { return .bail }
			if ebv {
				return r.for_step(f, i + 1, mut out, mut env)
			}
			// the first candidate the predicate refuses ends the comprehension
			r.for_done = true
			return .val
		}
		.drop_while {
			dropping := r.slots[st.slots[0]]
			if dropping.is_bool() && dropping.bool_value() {
				p, cp := r.exec(st.expr, mut env)
				if cp != .val {
					return cp
				}
				if p.is_element() && is_err_value(p) {
					return .bail
				}
				ebv := node_ebv(p) or { return .bail }
				if ebv {
					return .val
				}
				r.slots[st.slots[0]] = cx.mk_bool(false)
			}
			return r.for_step(f, i + 1, mut out, mut env)
		}
		.bind {
			v, cv := r.exec(st.expr, mut env)
			if cv != .val {
				return cv
			}
			r.slots[st.slots[0]] = v
			return r.for_step(f, i + 1, mut out, mut env)
		}
		.barrier {
			// a frame reaches the barrier: kept for it (for_barriers)
			if isnil(r.bcol) {
				return .bail
			}
			mut col := r.bcol
			if col.bar.group && col.bar.stream {
				return r.bar_group_add(mut col, mut env)
			}
			col.frames << r.slots.clone()
			return .val
		}
	}
}

// bar_restore makes a collected frame the running one. A free name's slot
// read since the snapshot (the run's once-per-run cache: fmask, a hosted run's
// fset) keeps its value — the snapshot may predate that read, and restoring it
// would hand the cached read an empty node (the 1935 tuple-key fixture's
// `[= [$first $key] $long]` read false).
@[inline]
fn (mut r CRun) bar_restore(fr []cx.Node) {
	for j in 0 .. fr.len {
		if j < 64 && r.fmask & (u64(1) << u64(j)) != 0 {
			continue
		}
		if r.hosted && j < r.fset.len && r.fset[j] {
			continue
		}
		r.slots[j] = fr[j]
	}
}

// bar_group_add files the running frame under its [group-by] key, as
// eval_for_buffered_frames' .group_by partitions (#1082 hash-assisted for the
// image kinds, the structural scan from the first key without one; group order
// first appearance; #1829 an err key, or an err a grouped binder holds, is the
// comprehension's err — the walker's answer, so the run bails).
fn (mut r CRun) bar_group_add(mut col CBarCol, mut env MatchEnv) CCtl {
	bar := col.bar
	key, ck := r.exec(bar.gkey, mut env)
	if ck != .val {
		return ck
	}
	if is_err_value(key) {
		col.bail = true
		return .bail
	}
	for bs in bar.bslots {
		if is_err_value(r.slots[bs]) {
			col.bail = true
			return .bail
		}
	}
	mut found := -1
	mut img := ''
	mut fast := false
	if !col.exotic {
		if im := group_key_image_cls(key, mut col.cls) {
			img = im
			fast = true
			// read in place: a new key's missed read built an error value (cx-core-code#225)
			gi_at := unsafe { &int(col.index.value_ptr(img)) }
			if !isnil(gi_at) {
				gi := *gi_at
				found = gi
			}
		} else {
			col.exotic = true
		}
	}
	if !fast {
		for ki, kk in col.keys {
			if nodes_equal(kk, key) {
				found = ki
				break
			}
		}
	}
	if found < 0 {
		col.keys << key
		col.reps << r.slots.clone()
		col.counts << 1
		col.items << []cx.Node{}
		found = col.keys.len - 1
		if fast {
			col.index[img] = found
		}
	} else {
		col.counts[found]++
	}
	if bar.need_group && bar.columnar {
		// the columns the rest reads, as the walker's ForGroupSink keeps them
		// (cx-core-code#313): a summed-only column folds at group_sum_chunk
		// values into its partial, so the group holds its sums, not its rows
		if col.cols.len <= found {
			col.cols << [][]cx.Node{len: bar.col_bi.len, init: []cx.Node{}}
		}
		for ci, bi in bar.col_bi {
			v := r.slots[bar.bslots[bi]]
			if is_absence_node(v) {
				continue
			}
			col.cols[found][ci] << v
			if col.fold[ci] && col.cols[found][ci].len >= group_sum_chunk {
				if p := group_sum_partial(col.cols[found][ci]) {
					col.cols[found][ci].clear()
					col.cols[found][ci] << p
				} else {
					col.fold[ci] = false
				}
			}
		}
	} else if bar.need_group {
		// one [item …] per grouped frame: its binders' values as named
		// children, an absent one contributing none (#1083)
		mut children := []cx.Node{}
		for bi, bs in bar.bslots {
			v := r.slots[bs]
			if is_absence_node(v) {
				continue
			}
			children << cx.mk_element(cx.Element{
				name:  bar.bnames[bi]
				items: [v]
			})
		}
		col.items[found] << cx.mk_element(cx.Element{
			name:  'item'
			items: children
		})
	}
	return .val
}

// for_barriers runs a comprehension with [order-by] / [group-by] barriers
// (cx-private#1965) as eval_for_buffered_frames does: every frame flows through
// the clauses before the next barrier, the barrier applies to the whole set (a
// stable sort by its keys; a partition into groups, each its first frame with
// $count, $key and — when read — $group bound), and the clauses after it run
// per resulting frame, the last stretch yielding.
fn (mut r CRun) for_barriers(f &CFor, mut out []cx.Node, mut env MatchEnv) CCtl {
	mut frames := [r.slots.clone()]
	mut start := 0
	saved := r.bcol
	defer {
		r.bcol = saved
	}
	for {
		mut b := -1
		for j := start; j < f.steps.len; j++ {
			if f.steps[j].kind == .barrier {
				b = j
				break
			}
		}
		if b < 0 {
			for fr in frames {
				r.bar_restore(fr)
				r.bcol = saved
				ctl := r.for_step(f, start, mut out, mut env)
				if ctl != .val {
					return ctl
				}
			}
			return .val
		}
		bar := f.steps[b].bar
		mut col := &CBarCol{
			bar: bar
		}
		if bar.group && bar.need_group && bar.columnar {
			// a `sum` the program binds (a closure, a value) is not the
			// builtin [$sum] the fold stands for (the walker's check)
			mut sum_bound := 'sum' in env.closures
			if _ := env.bind_get('sum') {
				sum_bound = true
			}
			col.fold = if sum_bound { []bool{len: bar.col_sum.len} } else { bar.col_sum.clone() }
		}
		for fr in frames {
			r.bar_restore(fr)
			r.bcol = col
			ctl := r.for_step(f, start, mut out, mut env)
			r.bcol = saved
			if ctl != .val || col.bail {
				return if ctl != .val { ctl } else { CCtl.bail }
			}
		}
		if bar.group {
			if !bar.stream {
				// the key read after the whole prefix ran, frame by frame
				for fr in col.frames {
					r.bar_restore(fr)
					ctl := r.bar_group_add(mut col, mut env)
					if ctl != .val {
						return ctl
					}
				}
			}
			mut reps := [][]cx.Node{cap: col.keys.len}
			for gi in 0 .. col.keys.len {
				mut rep := col.reps[gi]
				rep[bar.count_slot] = cx.mk_int(col.counts[gi])
				rep[bar.key_slot] = col.keys[gi]
				if bar.need_group && bar.columnar {
					mut kids := []cx.Node{cap: bar.col_bi.len}
					for ci, nm in bar.col_names {
						kids << cx.mk_element(cx.Element{
							name:  nm
							items: col.cols[gi][ci]
						})
					}
					rep[bar.group_slot] = cx.mk_element(cx.Element{
						name:  cbar_gcols_name
						items: kids
					})
				} else if bar.need_group {
					rep[bar.group_slot] = cx.mk_element(cx.Element{
						name:  seq_marker_name
						items: col.items[gi]
					})
				}
				reps << rep
			}
			frames = reps.clone()
		} else {
			mut keyed := []KeyedFrame{cap: col.frames.len}
			for fi, fr in col.frames {
				r.bar_restore(fr)
				mut keys := []cx.Node{cap: bar.keys.len}
				for k in bar.keys {
					kv, ck := r.exec(k, mut env)
					if ck != .val {
						return ck
					}
					// an err key is the comprehension's err (the walker's)
					if is_err_value(kv) {
						return .bail
					}
					keys << kv
				}
				keyed << KeyedFrame{
					keys: keys
					idx:  fi
				}
			}
			sort_keyed_frames(mut keyed, bar.descs)
			mut sorted := [][]cx.Node{cap: keyed.len}
			for kf in keyed {
				sorted << col.frames[kf.idx]
			}
			frames = sorted.clone()
		}
		start = b + 1
	}
	return .val
}

// compiled_lambda_capture is fn_capture for a lambda whose body compiled: the
// same candidate names (cd.refs, as FreeNameWalk records them, both the raw
// and the `$`-less spelling) bound in `env`, parameters excluded; the whole
// frame when a call head is a cx-stdlib/cx member (FreeNameWalk.call_head's
// data-as-code rule) or the differ forces it.
fn compiled_lambda_capture(cd &CompiledDef, params []string, env MatchEnv) map[string]cx.Node {
	if env.state != unsafe { nil } && env.state.fn_capture_all {
		return env.bind_snapshot()
	}
	for raw in cd.refs {
		name := if raw.starts_with('$') { raw[1..] } else { raw }
		idx := name.index(':') or { continue }
		if env.state != unsafe { nil } {
			mut st := unsafe { env.state }
			if cx_stdlib_alias(mut st, name[..idx]) {
				return env.bind_snapshot()
			}
		}
	}
	mut out := map[string]cx.Node{}
	for raw in cd.refs {
		for name in [raw, if raw.starts_with('$') && raw.len > 1 { raw[1..] } else { '' }] {
			if name == '' || name in params || name in out {
				continue
			}
			if v := env.bind_get(name) {
				out[name] = v
			}
		}
	}
	return out
}

// reduce compiles `[?reduce SOURCE [using [?fn ($acc $x) BODY]] [init INIT]]`
// with the step inlined: its two parameters are slots of this body and its
// free names this body's (it reads them as the walker's captured values —
// nothing a compiled body binds changes while the fold runs). Any other
// step, a [par], a labeled slot, keeps the walker.
// compiled_bare_hole: N is a bare `_` partial-application hole.
fn compiled_bare_hole(n cx.ProgramNode) bool {
	if n is cx.ProgramCall {
		return n.name == cx.program_hole_name && n.args().len == 0 && n.path().len == 0
	}
	return false
}

fn (mut c CCtx) reduce(d cx.ProgramDirective) &CN {
	if d.path().len > 0 {
		return c.fail()
	}
	mut src := ?cx.ProgramNode(none)
	mut step := ?cx.ProgramDirective(none)
	mut step_op := ''
	mut init := ?cx.ProgramNode(none)
	for sl in d.slots() {
		if sl.kind != .positional {
			return c.fail()
		}
		v := sl.value
		if v is cx.ProgramLiteral && v.kind == .cx_element && v.name() in ['using', 'init', 'par'] {
			if v.name() == 'par' || v.items().len != 1 || v.slots().len > 0 || v.attrs().len > 0 {
				return c.fail()
			}
			if v.name() == 'init' {
				init = v.items()[0]
				continue
			}
			f := v.items()[0]
			if f is cx.ProgramDirective {
				if f.name == 'fn' {
					step = f
					continue
				}
			}
			if v.name() == 'using' && f is cx.ProgramLiteral && f.kind == .cx_element
				&& f.name() in compiled_def_ops && f.items().len == 2 && f.slots().len == 0
				&& f.attrs().len == 0 && f.path().len == 0 && f.name_expr() == none
				&& f.items().all(compiled_bare_hole(it)) {
				// [using [OP _ _]] (cx-private#1994): the operator's partial
				// application, its holes the accumulator and the item in
				// order — no argument of its own to evaluate first
				step_op = f.name()
				continue
			}
			return c.fail()
		}
		if _ := src {
			return c.fail()
		}
		src = v
	}
	s := src or { return c.fail() }
	iv := init or { return c.fail() }
	if step_op != '' {
		if _ := step {
			return c.fail()
		}
		sn := c.node(s)
		inn := c.node(iv)
		if !c.ok {
			return unsafe { nil }
		}
		a := c.nslots
		c.nslots += 2
		return &CN{
			k:     .reduce
			kids:  [sn, inn, &CN{
				k:    .op
				name: step_op
				kids: [&CN{
					k:    .local
					slot: a
				}, &CN{
					k:    .local
					slot: a + 1
				}]
			}]
			slots: [a, a + 1]
		}
	}
	f := step or { return c.fail() }
	if fn_param_specs(f).len > 0 {
		return c.fail()
	}
	params, body := extract_params_and_body(f) or { return c.fail() }
	if params.len != 2 || params[0] == params[1] {
		return c.fail()
	}
	sn := c.node(s)
	inn := c.node(iv)
	saved := c.names.clone()
	was := c.in_loop
	c.in_loop = false
	mut slots := []int{}
	for p in params {
		c.refs[p] = true
		c.names[p] = c.nslots
		slots << c.nslots
		c.nslots++
	}
	bn := c.node(body)
	c.in_loop = was
	c.names = saved.clone()
	if !c.ok {
		return unsafe { nil }
	}
	// the step's candidate free names (conservative; a cx-stdlib/cx member,
	// which reads its caller's frame, bails the compiled run to the walker)
	mut w := FreeNameWalk{
		names: map[string]bool{}
	}
	w.node(body)
	p0 := params[0].trim_left('\$')
	return &CN{
		k:        .reduce
		kids:     [sn, inn, bn]
		slots:    slots
		acc_dead: !w.capture_all && p0 != '' && p0 !in w.names && '\$${p0}' !in w.names
		// the step's accumulator parameter and body, for the transient fold
		// decision at run time (reduce_fold_of)
		c: &CNCold{
			keys: [params[0]]
			asts: [body]
		}
	}
}

// ── σ placement, once per comprehension ──────────────────────────────────
//
// planar_place_filters is a pure function of a comprehension's clauses, and
// eval_for_comp asked it on every evaluation (cx-private#1836: 18% of fasta,
// 4% of n-body). The placed clauses are kept per clause array (the entry
// holds the array, so its storage is never reused while the entry lives).

struct PlacedClauses {
	orig   []cx.ProgramForClause
	placed []cx.ProgramForClause
}

const planar_placed_mu = sync.new_mutex()

__global (
	g_planar_placed map[voidptr]PlacedClauses
)

fn planar_placed_clauses(clauses []cx.ProgramForClause) []cx.ProgramForClause {
	key := clauses.data
	planar_placed_mu.@lock()
	if e := g_planar_placed[key] {
		if e.orig.data == key && e.orig.len == clauses.len {
			planar_placed_mu.unlock()
			return e.placed
		}
	}
	planar_placed_mu.unlock()
	mut report := PlanarRewriteReport{}
	placed := planar_place_filters(clauses, mut report)
	planar_placed_mu.@lock()
	if g_planar_placed.len > 4096 {
		g_planar_placed.clear()
	}
	g_planar_placed[key] = PlacedClauses{
		orig:   clauses
		placed: placed
	}
	planar_placed_mu.unlock()
	return placed
}

// prefix_bounded_clauses is a comprehension's clauses plus a [take K] (the
// prefix consumers' bound, for_comp_prefix_bounded), built once per clause
// array and K so the bounded comprehension is one stable AST — its σ
// placement then caches like any other's.
struct BoundedClauses {
	orig    []cx.ProgramForClause
	k       int
	bounded []cx.ProgramForClause
}

__global (
	g_prefix_bounded map[voidptr]BoundedClauses
)

fn prefix_bounded_clauses(clauses []cx.ProgramForClause, k int) []cx.ProgramForClause {
	key := clauses.data
	planar_placed_mu.@lock()
	if e := g_prefix_bounded[key] {
		if e.orig.data == key && e.orig.len == clauses.len && e.k == k {
			planar_placed_mu.unlock()
			return e.bounded
		}
	}
	planar_placed_mu.unlock()
	mut cl := clauses.clone()
	cl << cx.ProgramForClause{
		kind: .take
		bind: for_prefix_bind
		expr: cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
			kind:    .int_lit
			int_val: i64(k)
		}))
	}
	planar_placed_mu.@lock()
	if g_prefix_bounded.len > 4096 {
		g_prefix_bounded.clear()
	}
	g_prefix_bounded[key] = BoundedClauses{
		orig:    clauses
		k:       k
		bounded: cl
	}
	planar_placed_mu.unlock()
	return cl
}

// compiled_owns reports a kid whose value no name holds once the parent has
// it: an arithmetic `.op` (+ - *) answers a fresh value (an int, a float, or
// a bigint record and limb buffer of its own — cx.big_sub never answers its
// operand), and the parent is its only consumer (cx-core-data#69).
@[inline]
fn compiled_owns(k &CN) bool {
	return k.k == .op && k.name.len == 1 && (k.name[0] == `+` || k.name[0] == `-`
		|| k.name[0] == `*`)
}

// compiled_big_limbs answers an operand's limbs for the bigint lane: a
// bigint held as its value (owned when its kid owns it), or an int (fresh
// limbs, always owned); none for a bigint held as an image and every other
// scalar (the walker's operator answers those).
@[inline]
fn compiled_big_limbs(v cx.Node, owned bool) ?(&cx.BigLimbs, bool) {
	sv := v.scalar_value()
	if v.skind == .bigint_type {
		if bl := sv.big_limbs() {
			return bl, owned
		}
		return none
	}
	if v.skind == .int_type && sv.is_int() {
		return cx.big_from_i64(sv.int_value()), true
	}
	return none
}

// compiled_big_op is `+ - *` over two integers, at least one a bigint held
// as its limbs: the value exact_int_fold answers (a bigint), computed by the
// owned operations, which build the answer in a kid's own buffer when that
// kid owns its value — pi-digits' `[* [+ $acc [* 2 $num]] $odd]` makes one
// limb array where it made three, and an int operand multiplies the limbs
// directly (no limb record for the 2). none for every other shape.
fn compiled_big_op(n &CN, a cx.Node, b cx.Node) ?cx.Node {
	return compiled_big_op_owned(n.name, a, b, compiled_owns(n.kids[0]), compiled_owns(n.kids[1]))
}

// compiled_big_op_owned is compiled_big_op with the kids' ownership given:
// the native backend's host site for an operator over opaque numbers hands
// NHost.own (cx-private#2052: pi-digits' spigot in native code ran every
// bigint operator through eval_operator_element's fresh allocation). none
// for an operand that is not a scalar integer, as compiled_big_op's caller
// guards.
fn compiled_big_op_owned(name string, a cx.Node, b cx.Node, own_a bool, own_b bool) ?cx.Node {
	if name.len != 1 {
		return none
	}
	op := name[0]
	if op != `+` && op != `-` && op != `*` {
		return none
	}
	if !a.is_scalar_node() || !b.is_scalar_node()
		|| (a.skind != .bigint_type && b.skind != .bigint_type) {
		return none
	}
	if op == `*` {
		if a.skind == .int_type && b.skind == .bigint_type {
			sa := a.scalar_value()
			if sa.is_int() {
				if bl := b.scalar_value().big_limbs() {
					r := cx.big_mul_i64_owned(bl, own_b, sa.int_value())
					big_release_dead(r, bl, own_b)
					return cx.mk_bigint(r)
				}
			}
			return none
		}
		if b.skind == .int_type && a.skind == .bigint_type {
			sb := b.scalar_value()
			if sb.is_int() {
				if al := a.scalar_value().big_limbs() {
					r := cx.big_mul_i64_owned(al, own_a, sb.int_value())
					big_release_dead(r, al, own_a)
					return cx.mk_bigint(r)
				}
			}
			return none
		}
	}
	la, oa := compiled_big_limbs(a, own_a)?
	lb, ob := compiled_big_limbs(b, own_b)?
	r := if op == `*` {
		cx.big_mul_owned(la, oa, lb, ob)
	} else {
		cx.big_addsub_owned(la, oa, lb, ob, op == `-`)
	}
	if voidptr(la) != voidptr(lb) {
		big_release_dead(r, la, oa)
		big_release_dead(r, lb, ob)
	}
	return cx.mk_bigint(r)
}

// big_release_dead hands an owned operand's limb buffer X back to the
// allocator when the answer R was built elsewhere (cx-private#2052): no
// name holds X once its operation has read it, so pi-digits' `[* 2 $num]`
// beside an owned `$acc`, or a `$den` grown past its buffer, frees its
// limbs at once instead of feeding the collector
@[inline]
fn big_release_dead(r &cx.BigLimbs, x &cx.BigLimbs, own bool) {
	if own && voidptr(r) != voidptr(x) {
		cx.big_release(x)
	}
}

// exec_idiv is `[$idiv a b]`: two integers with a bigint held as its limbs
// take the quotient here (exact_idiv_op's limb lane: a bigint), and a
// dividend its kid owns hands its limb buffer back once the quotient is out
// (pi-digits' `[$idiv [+ [* 3 $num] $acc] $den]`: the sum is dead, cx-core-
// data#69). A zero divisor and every other pair take the builtin.
fn (mut r CRun) exec_idiv(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	a, ca := r.exec(n.kids[0], mut env)
	if ca != .val {
		return a, ca
	}
	b, cb := r.exec(n.kids[1], mut env)
	if cb != .val {
		return b, cb
	}
	if a.is_scalar_node() && b.is_scalar_node() {
		if a.skind == .bigint_type || b.skind == .bigint_type {
			if q := compiled_big_idiv(a, b, compiled_owns(n.kids[0])) {
				return q, CCtl.val
			}
		} else {
			// https://github.com/cx-home/cx-examples/issues/249 (spectral-norm):
			// two ints answer here — the idiv builtin's int lane (the i64
			// quotient truncated toward zero) without its argument array, 56 B
			// a call; a divisor of 0 (its refusal) or -1 (MIN ÷ -1 leaves i64)
			// and every other pair take the builtin
			sa := a.scalar_node()
			sb := b.scalar_node()
			if sa.data_type == cx.ScalarType.int_type && sb.data_type == cx.ScalarType.int_type
				&& sa.value.is_int() && sb.value.is_int() {
				y := sb.value.int_value()
				if y != 0 && y != -1 {
					return cx.mk_int(sa.value.int_value() / y), CCtl.val
				}
			}
		}
	}
	res := invoke_builtin('idiv', [a, b]) or { return cx.Node{}, CCtl.bail }
	if res.is_element() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// native_big_idiv is exec_idiv's limb lane for the native backend's idiv
// host site (NHost.own, cx-private#2052): two scalar integers with a bigint
// among them, the dividend's buffer handed back when its kid owned it; none
// for every other pair (the builtin answers).
fn native_big_idiv(a cx.Node, b cx.Node, own_a bool) ?cx.Node {
	if !a.is_scalar_node() || !b.is_scalar_node()
		|| (a.skind != .bigint_type && b.skind != .bigint_type) {
		return none
	}
	return compiled_big_idiv(a, b, own_a)
}

// compiled_big_idiv is exec_idiv's limb lane: none for a zero divisor or an
// operand the lane does not hold as limbs.
fn compiled_big_idiv(a cx.Node, b cx.Node, own_a bool) ?cx.Node {
	la, oa := compiled_big_limbs(a, own_a)?
	lb, _ := compiled_big_limbs(b, false)?
	if lb.limbs.len == 0 {
		return none
	}
	q := cx.big_idiv(la, lb)?
	if oa {
		cx.big_release(la)
	}
	return cx.mk_bigint(q)
}

// compiled_operator is the walker's operator over evaluated operands
// (eval_operator_element, which the element form calls after its own int
// fast lane); an err answer, or none (the form would construct a data
// element), bails.
fn compiled_operator(op string, args []cx.Node) (cx.Node, CCtl) {
	if res := eval_operator_element(op, args) {
		if res.is_element() && is_err_value(res) {
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	return cx.Node{}, CCtl.bail
}

// compiled_stack_near reports the native stack within twice the #319 guard's
// margin (eval_stack_low's reading, doubled): compiled calls stop nesting
// there and leave the rest of the recursion to the walker.
@[inline]
fn compiled_stack_near() bool {
	remaining := C.cx_stack_guard_remaining()
	if remaining >= eval_stack_margin_bytes * 2 {
		return false
	}
	total := C.cx_stack_guard_stack_size()
	if total != 0 && total < eval_stack_margin_bytes * 4 {
		return remaining < total / 2
	}
	return true
}

// cx_frame_free_members: the cx-stdlib/cx members that read their arguments
// and never their caller's frame — a document parsed from text, and a value
// written, hashed or serialized (cx-private#2048: the store client builds
// every document it writes with cx:parse and prints with cx:canonical). The
// other members (select, propose, the command commit path) run program text
// against the frame.
const cx_frame_free_members = ['parse', 'canonical', 'serialize', 'hash']

// cx_member_frame_free: `name` (alias:member) of the cx-stdlib/cx module
// reads no frame
fn cx_member_frame_free(name string) bool {
	idx := name.index(':') or { return false }
	return name[idx + 1..] in cx_frame_free_members
}

// cx_free_call_name: `cx:<m>`, m a frame-free member, written by the cx
// module's own prefix — the name the walker's cx arm answers
// (dispatch_call_fallback) with or without a [?lib 'cx-stdlib/cx']
fn cx_free_call_name(name string) bool {
	return name.starts_with('cx:') && cx_member_frame_free(name)
}

// cx_stdlib_module: M is the cx module — by its resolver key, Module.name
// (Module.source is the module's TEXT, the synthesized codec surface; a
// compare with the key never matched: cx-core-code#306)
fn cx_stdlib_module(m &Module) bool {
	return m.name == 'cx-stdlib/cx'
}

// cx_stdlib_alias: the program's alias PREFIX names the cx module
fn cx_stdlib_alias(mut st ProgramState, prefix string) bool {
	m := st.module_alias_get(prefix) or { return false }
	return cx_stdlib_module(m)
}

// cx_prefix_is_stdlib: the program's `cx` prefix is the cx module's — no
// alias takes it, or the alias is cx-stdlib/cx's
fn cx_prefix_is_stdlib(state &ProgramState) bool {
	if isnil(state) {
		return false
	}
	mut st := unsafe { state }
	m := st.module_alias_get('cx') or { return true }
	return cx_stdlib_module(m)
}

// compiled_member_ok: a `prefix:name` call is a module member a compiled body
// may call — not a cx-stdlib/cx member that reads its caller's frame (data as
// code: a compiled body does not keep the frame), and an alias the program
// holds.
fn compiled_member_ok(name string, env MatchEnv) bool {
	idx := name.index(':') or { return true }
	if isnil(env.state) {
		return false
	}
	mut st := unsafe { env.state }
	m := st.module_alias_get(name[..idx]) or { return false }
	return !cx_stdlib_module(m) || cx_member_frame_free(name)
}

// compiled_call_closure is invoke_closure_l for a compiled body's call of a
// pure def, its closure by reference: a compiled callee with no capture (invoke_closure_l's
// conditions: no partial, operator, builtin or forwarding form, no budget,
// not a strict [returns]) runs its compiled body; a bail there takes the
// walker's path directly (invoke_closure_l would try the compiled body again).
fn compiled_call_closure(c &Closure, args []cx.Node, mut env MatchEnv) !cx.Node {
	// the arguments' frames below are dead (cx-private#1924)
	scrub_point()
	if c.fwd_native() != '' && c.partial_target().len == 0 && c.operator_head() == ''
		&& c.builtin_name == '' && !c.has_effects {
		// a module verb forwarding to a native (forward_native_fast), its
		// closure by reference; none = the def's own path, as there
		if r := forward_native_fast(c, args, crun_no_labels, mut env) {
			return r
		}
		return invoke_closure_l(*c, args, crun_no_labels, mut env)
	}
	if isnil(c.compiled()) || c.partial_target().len > 0 || c.operator_head() != '' || c.builtin_name != ''
		|| c.fwd_native() != '' || c.captured_len() > 0 || (!isnil(env.eval_budget) && !cd_budget_ok(c.compiled(), &env)) || c.has_effects
		|| (env.state.strict && c.returns_type != '') {
		return invoke_closure_l(*c, args, crun_no_labels, mut env)
	}
	// no capture (a lambda with one keeps invoke_closure_l's copy of it)
	if r := run_compiled(c.compiled(), c.defining_scope, unsafe { &map[string]cx.Node(nil) }, args, mut
		env)
	{
		return r
	}
	native_raise_take(mut env)!
	if c.param_specs.len > 0 {
		if !isnil(c.compiled()) && c.compiled().bind {
			if r := run_compiled_bound(c, args, []string{}, mut env) {
				return r
			}
		}
		return bind_specs_and_eval(*c, args, crun_no_labels, mut env)
	}
	return invoke_positional_l(*c, args, mut env)
}

// ── IR-1934 slice 1: the IR's test surface ─────────────────────────────────
// compiled_ir_capture(true) records one line per def compiled from then on
// (its parameters, node count, spans, each slot's kind:shape, the root's
// effects); compiled_ir_captured answers them. Test/diagnostic surface.

const compiled_ir_mu = sync.new_mutex()

__global (
	g_ir_capture bool
	g_ir_lines   []string
)

pub fn compiled_ir_capture(on bool) {
	compiled_ir_mu.lock()
	g_ir_capture = on
	g_ir_lines = []string{}
	compiled_ir_mu.unlock()
}

pub fn compiled_ir_captured() []string {
	compiled_ir_mu.lock()
	out := g_ir_lines.clone()
	compiled_ir_mu.unlock()
	return out
}

fn ir_count(n &CN) int {
	if isnil(n) {
		return 0
	}
	mut c := 1
	for k in n.kids {
		c += ir_count(k)
	}
	if !isnil(n.fr) {
		for st in n.fr.steps {
			c += ir_count(st.expr) + ir_count(st.skip) + ir_count(st.chunk)
		}
		c += ir_count(n.fr.yield)
	}
	return c
}

fn compiled_ir_record(params []string, cd &CompiledDef) {
	mut slots := []string{cap: cd.nslots}
	for i in 0 .. cd.slot_shapes.len {
		slots << '${cd.slot_kinds[i]}:${cd.slot_shapes[i]}'
	}
	root_eff := if isnil(cd.root) { CEff.zero() } else { cd.root.eff }
	root_span := if isnil(cd.root) || cd.root.span_id == 0 {
		'-'
	} else {
		sp := cd.spans[cd.root.span_id]
		'${sp.line}:${sp.col}'
	}
	root_shape := if isnil(cd.root) { CShape.any } else { cd.root.shape }
	eff_s := if root_eff == CEff.zero() { 'pure' } else { root_eff.str() }
	line := '(${params.join(' ')}) nodes=${ir_count(cd.root)} spans=${cd.spans.len - 1} root=${root_span} shape=${root_shape} eff=${eff_s} slots=[${slots.join(' ')}]'
	compiled_ir_mu.lock()
	g_ir_lines << line
	compiled_ir_mu.unlock()
}

// hosted_def_ok: a hosted run's def call whose name the evaluating frame does
// not shadow (binding_shadows_def). The frame cannot change under the run, so
// the first four call sites are remembered (CRun.dok) and checked once per run;
// a run with more checks the rest per call.
fn (mut r CRun) hosted_def_ok(n &CN, env &MatchEnv) bool {
	for i in 0 .. r.ndok {
		if r.dok[i] == voidptr(n) {
			return true
		}
	}
	if binding_shadows_def(env, n.name, r.ds) {
		return false
	}
	if r.ndok < r.dok.len {
		r.dok[r.ndok] = voidptr(n)
		r.ndok++
	}
	return true
}

// cn_fresh_str_shape marks a call written in place for exec_fstr (strings.md
// §3.6, cx-examples#249): 1 for a call of one argument that is a call_d of three
// (`[$strings:reverse [$strings:replace S FROM TO]]`), 2 for a call of three
// whose first is a call marked 1 (`[$strings:translate <that> F T]`), 0 for any
// other — calls named `reverse`, `replace` and `translate` (bare or as a
// member), so no other call leaves its own path. Which defs the names are is
// read when the calls run (exec_fstr_reverse).
fn cn_fresh_str_shape(n cx.ProgramCall, kids []&CN) u8 {
	if n.path().len != 0 || n.fallible() || n.must_succeed() || n.args().len != kids.len || n.args().len == 0
		|| n.args()[0] !is cx.ProgramCall || isnil(kids[0]) || kids[0].k != .call_d
		|| kids[0].c.keys.len != 0 {
		return 0
	}
	if n.args().len == 3 {
		return if kids[0].fstr == 1 && cn_names_member(n.name, 'translate') { u8(2) } else { u8(0) }
	}
	if n.args().len != 1 || !cn_names_member(n.name, 'reverse') {
		return 0
	}
	ic := n.args()[0] as cx.ProgramCall
	if ic.args().len != 3 || !cn_names_member(ic.name, 'replace') || ic.path().len != 0 || ic.fallible() || ic.must_succeed()
		|| !ic.arg_labels().all(it == '') || kids[0].kids.len != 3 {
		return 0
	}
	return 1
}

// exec_call_d_fstr runs a call_d marked fstr (exec_fstr). Its own frame, reached
// by a bare return from exec_node, as exec_call_d_jfat is.
@[noinline]
fn (mut r CRun) exec_call_d_fstr(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if n.fstr == 2 {
		v, cv, _ := r.exec_fstr_translate(n, mut env)
		return v, cv
	}
	v, cv, _ := r.exec_fstr_reverse(n, mut env, false)
	return v, cv
}

// let_own_room is the room past its text a let that owns its binding asks for
// (exec_let_own): the line the concat writes before the joined text and the
// separators and text after it beyond the newlines replace took out. The join
// that writes in the buffer reads its size from LetOwn.cap: the text before
// replace and this (re_join_find_all_text).
const let_own_room = 4096

// cn_let_own_shape marks a let for exec_let_own (strings.md §3.6,
// cx-examples#249): one binding, a translate over reverse over replace written
// in place (fstr 2), and a body that is a $concat of at most four arguments
// whose join over find-all-text in place (concat_jfat_at) has the binding as
// its subject, the binding read nowhere else and the body made only of
// literals, names and calls — reverse-complement's `reversed`.
fn cn_let_own_shape(n &CN) bool {
	if n.slots.len != 1 || n.kids.len != 2 || isnil(n.kids[0]) || n.kids[0].k != .call_d
		|| n.kids[0].fstr != 2 {
		return false
	}
	b := n.kids[1]
	if isnil(b) || b.k != .call_b || b.op != .b_concat || b.kids.len > 4 {
		return false
	}
	j := concat_jfat_at(b)
	if j < 0 {
		return false
	}
	ic := b.kids[j].kids[0]
	if isnil(ic) || ic.kids.len != 2 || isnil(ic.kids[1]) || ic.kids[1].k != .local
		|| ic.kids[1].slot != n.slots[0] {
		return false
	}
	reads := cn_slot_reads(b, n.slots[0]) or { return false }
	return reads == 1
}

// cn_slot_reads counts the reads of slot `s` in a tree of literals, names
// (the def's own and free ones) and calls; none when the tree holds any other form (a comprehension, a
// lambda, a let) whose reads this does not follow.
fn cn_slot_reads(n &CN, s int) ?int {
	if isnil(n) {
		return 0
	}
	match n.k {
		.lit {
			return 0
		}
		.local {
			return if n.slot == s { 1 } else { 0 }
		}
		.free {
			// a name the def does not bind (a [?const], a capture): its own
			// slot, never the let's (reverse-complement's `line`)
			return 0
		}
		.call_b, .call_d {
			if !isnil(n.fr) || !isnil(n.c.nest_cd) {
				return none
			}
			mut c := 0
			for k in n.kids {
				c += cn_slot_reads(k, s)?
			}
			return c
		}
		else {
			return none
		}
	}
}

// exec_let_own runs a let marked own (cn_let_own_shape): the binding is
// evaluated with room past its text (fresh_room); when it is a new text in
// its own buffer (exec_fstr_translate), the concat that reads it once may
// write its answer in that buffer (env.own, re_join_find_all_text) — the
// binding is not read again, and its slot is cleared after the body.
// Anything else runs as every let does. Its own frame (exec_call_d_jfat's
// note).
@[noinline]
fn (mut r CRun) exec_let_own(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	s := n.slots[0]
	room := r.fresh_room
	r.fresh_room = let_own_room
	v, cv, fresh := r.exec_fstr_translate(n.kids[0], mut env)
	r.fresh_room = room
	fcap := r.fresh_cap
	r.fresh_cap = 0
	if cv != .val {
		return v, cv
	}
	if is_err_value(v) {
		return cx.Node{}, CCtl.bail
	}
	r.slots[s] = v
	if fresh == voidptr(0) || fcap <= 0 {
		return r.exec(n.kids[1], mut env)
	}
	ob := env.own
	env.own = &LetOwn{
		buf: fresh
		cap: fcap
	}
	res, rc := r.exec(n.kids[1], mut env)
	env.own = ob
	r.slots[s] = cx.Node{}
	return res, rc
}

// call_d_finish runs a call_d over arguments already evaluated, resolved by
// call_d_closure to (`clp`, `cc`) — the rest of exec_call_d_many's path, so a
// fused call that does not answer evaluates nothing twice.
fn (mut r CRun) call_d_finish(clp &Closure, cc CCtl, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	if cc == .tail {
		r.targs = held_forced_args(args.clone())
		return cx.Node{}, cc
	}
	if cc != .val || isnil(clp) {
		return cx.Node{}, if cc == .val { CCtl.bail } else { cc }
	}
	return r.call_d_run(clp, held_forced_args(args), mut env)
}

// fstr_text answers the text of a plain string value (the one a strings
// native reads), none for any other value.
fn fstr_text(v cx.Node) ?string {
	if !v.is_scalar_node() || v.scalar_kind() != .string_type {
		return none
	}
	sv := v.scalar_value()
	if !sv.is_string() || sv.is_big() {
		return none
	}
	return sv.string_value()
}

// fstr_strings_linked: the strings natives answer here (in the link kit, when
// the strings slot is filled — forward_native_call's own condition).
fn fstr_strings_linked() bool {
	$if cx_kit ? {
		return g_code_slot_on[g_code_slot_strings]
	} $else {
		return true
	}
}

// exec_fstr_reverse runs `[$strings:reverse [$strings:replace S FROM TO]]`
// written in place (strings.md §3.6, cx-examples#249) and answers its value,
// its control, and the buffer of its text when that text is a new one no
// binding or member holds (nil otherwise). The replace's arguments are
// evaluated, then each call resolved as the compiled call resolves it
// (call_d_closure); when each is the strings forwarder its native answers
// (fwd_native_answers) over plain strings, replace's new text is reversed in
// its own buffer when it is all ASCII without a CR (its clusters its bytes,
// §3.1) — reverse-complement's sequence was copied three times. A replace that
// replaced nothing answers S itself, which is reversed into a new buffer as
// the native does. Anything else runs each call over the values already
// evaluated (call_d_finish).
@[noinline]
fn (mut r CRun) exec_fstr_reverse(n &CN, mut env MatchEnv, defer_rev bool) (cx.Node, CCtl, voidptr) {
	r.fresh_cap = 0
	ic := n.kids[0]
	mut a := []cx.Node{cap: 3}
	mut view := false
	for j, k in ic.kids {
		if j == 0 {
			// the subject: a group read in its match's subject (exec_group_view)
			v, cv, isv := r.exec_group_view(k, mut env)
			if cv != .val {
				return v, cv, unsafe { nil }
			}
			a << v
			view = isv
			continue
		}
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv, unsafe { nil }
		}
		a << v
	}
	pr, cr := r.call_d_closure(ic, a, mut env)
	mut rv := cx.Node{}
	mut fresh := voidptr(0)
	mut replaced := false
	if cr == .val && !isnil(pr) && fstr_strings_linked() && pr.fwd_native() == 'str-replace'
		&& fwd_native_answers(pr, 3, []string{}, mut env) {
		if s0 := fstr_text(a[0]) {
			if f := fstr_text(a[1]) {
				if t := fstr_text(a[2]) {
					out := str_replace_n_room(s0, f, t, -1, r.fresh_room)
					if out.str != s0.str {
						fresh = voidptr(out.str)
						r.fresh_cap = s0.len + r.fresh_room
						rv = s_str(out)
					} else if view {
						// replaced nothing: the answer is the group's text,
						// which leaves here as the copy re:group makes
						rv = s_str(s0.clone())
					} else {
						rv = s_str(out)
					}
					replaced = true
				}
			}
		}
	}
	if !replaced {
		if view {
			// the replace call takes the group's text as re:group answers it
			a[0] = s_str((fstr_text(a[0]) or { '' }).clone())
		}
		v, cv := r.call_d_finish(pr, cr, a, mut env)
		if cv != .val {
			return v, cv, unsafe { nil }
		}
		rv = v
	}
	args := [rv]
	pu, cu := r.call_d_closure(n, args, mut env)
	r.fstr_pending = false
	if cu == .val && !isnil(pu) && fstr_strings_linked() && pu.fwd_native() == 'str-reverse'
		&& fwd_native_answers(pu, 1, []string{}, mut env) {
		if s := fstr_text(rv) {
			if str_ascii_no_cr(s) {
				if fresh != voidptr(0) && voidptr(s.str) == fresh {
					if defer_rev {
						// the translate over this call reverses the buffer as it
						// translates it, or reverses it first (exec_fstr_translate)
						r.fstr_pending = true
						return rv, CCtl.val, fresh
					}
					fstr_reverse_ascii(s)
					return rv, CCtl.val, fresh
				}
				// the native's ASCII path: one pass into a new buffer
				mut buf := unsafe { malloc_noscan(s.len + 1 + r.fresh_room) }
				r.fresh_cap = s.len + 1 + r.fresh_room
				unsafe {
					sp := s.str
					for i in 0 .. s.len {
						buf[i] = sp[s.len - 1 - i]
					}
					buf[s.len] = 0
				}
				return s_str(unsafe { buf.vstring_with_len(s.len) }), CCtl.val, voidptr(buf)
			}
		}
	}
	v, cv := r.call_d_finish(pu, cu, args, mut env)
	return v, cv, unsafe { nil }
}

// exec_group_view evaluates the subject of a replace written in place under
// reverse (exec_fstr_reverse): `[$re:group M I]` written in place, resolved as
// the compiled call resolves it to the re def that forwards to the native
// (closure_forward_target, fwd_target_answers), is read in the match's
// subject (re_group_view, true) —
// reverse-complement's `reversed` copied its 127 MB group out of the input
// first, which replace then read once. Anything else is evaluated as every
// argument is (false); a group call that does not answer runs over the values
// already evaluated (call_d_finish). Its own frame (exec_call_d_jfat's note).
@[noinline]
fn (mut r CRun) exec_group_view(k &CN, mut env MatchEnv) (cx.Node, CCtl, bool) {
	if k.k != .call_d || k.c.keys.len != 0 || k.kids.len != 2 || k.jfat || k.fstr != 0
		|| !cn_names_member(k.name, 'group') {
		v, cv := r.exec(k, mut env)
		return v, cv, false
	}
	m, cm := r.exec(k.kids[0], mut env)
	if cm != .val {
		return m, cm, false
	}
	i, ci := r.exec(k.kids[1], mut env)
	if ci != .val {
		return i, ci, false
	}
	ga := [m, i]
	pg, cg := r.call_d_closure(k, ga, mut env)
	if cg == .val && !isnil(pg) && closure_forward_target(pg) == 're-group'
		&& fwd_target_answers(pg, 're-group', 2, []string{}, mut env) {
		if t := re_group_view(m, i) {
			return s_str(t), CCtl.val, true
		}
	}
	v, cv := r.call_d_finish(pg, cg, ga, mut env)
	return v, cv, false
}

// exec_fstr_translate runs `[$strings:translate <reverse over replace> F T]`
// written in place (exec_fstr_reverse's call first, then F and T): when the
// reverse answered a new text in its own buffer, the call resolves to the
// strings translate def (its body forwards to the native, `*$to` its rest
// parameter: closure_forward_target_of) under the native's conditions, and the
// position form's F and T are ASCII strings of equal length, the text is
// translated in that buffer by str_translate's byte table (the first position
// winning). Anything else runs the call over the values already evaluated.
//
// With F and T literals (their evaluation reads and writes nothing), the
// reverse leaves its ASCII text unreversed in its own buffer (fstr_pending)
// and the translate reverses and translates it in one pass — or, when the call
// does not resolve so, reverses it first and runs as before. The text is then
// known ASCII without a CR (exec_fstr_reverse's str_ascii_no_cr).
@[noinline]
fn (mut r CRun) exec_fstr_translate(n &CN, mut env MatchEnv) (cx.Node, CCtl, voidptr) {
	lits := n.kids[1].k == .lit && n.kids[2].k == .lit
	v0, c0, fresh := r.exec_fstr_reverse(n.kids[0], mut env, lits)
	pending := r.fstr_pending
	r.fstr_pending = false
	if c0 != .val {
		return v0, c0, unsafe { nil }
	}
	// F and T may make new texts of their own (exec_let_own reads this one's)
	fcap := r.fresh_cap
	v1, c1 := r.exec(n.kids[1], mut env)
	if c1 != .val {
		return v1, c1, unsafe { nil }
	}
	v2, c2 := r.exec(n.kids[2], mut env)
	if c2 != .val {
		return v2, c2, unsafe { nil }
	}
	args := [v0, v1, v2]
	pt, ct := r.call_d_closure(n, args, mut env)
	if fresh != voidptr(0) && ct == .val && !isnil(pt) && fstr_strings_linked()
		&& closure_forward_target_of(pt, true) == 'str-translate'
		&& fwd_target_answers(pt, 'str-translate', 3, []string{}, mut env) {
		s := fstr_text(v0) or { '' }
		from := fstr_text(v1) or { '' }
		to := fstr_text(v2) or { '' }
		if voidptr(s.str) == fresh && v1.is_scalar_node() && v1.scalar_kind() == .string_type
			&& v2.is_scalar_node() && v2.scalar_kind() == .string_type && from.len == to.len && ascii7(from) && ascii7(to) && (pending || ascii7(s)) {
			mut tbl := []u8{len: 128, init: u8(index)}
			mut seen := []bool{len: 128}
			for i in 0 .. from.len {
				c := int(from[i])
				if !seen[c] {
					seen[c] = true
					tbl[c] = to[i]
				}
			}
			unsafe {
				mut p := &u8(s.str)
				tp := &u8(tbl.data)
				if pending {
					mut i := 0
					mut j := s.len - 1
					for i < j {
						c := p[i]
						p[i] = tp[p[j]]
						p[j] = tp[c]
						i++
						j--
					}
					if i == j {
						p[i] = tp[p[i]]
					}
				} else {
					for i in 0 .. s.len {
						p[i] = tp[p[i]]
					}
				}
			}
			r.fresh_cap = fcap
			return v0, CCtl.val, fresh
		}
	}
	if pending {
		fstr_reverse_ascii(fstr_text(v0) or { '' })
	}
	v, cv := r.call_d_finish(pt, ct, args, mut env)
	return v, cv, unsafe { nil }
}

// fstr_reverse_ascii reverses an ASCII text in its own buffer (a new text
// exec_fstr_reverse made, which nothing else reads yet).
fn fstr_reverse_ascii(s string) {
	unsafe {
		mut p := &u8(s.str)
		mut i := 0
		mut j := s.len - 1
		for i < j {
			c := p[i]
			p[i] = p[j]
			p[j] = c
			i++
			j--
		}
	}
}

// cn_names_member: `name` is `m` or a member `prefix:m`.
fn cn_names_member(name string, m string) bool {
	return name == m || (name.len > m.len && name.ends_with(m) && name[name.len - m.len - 1] == `:`)
}

// ── lever 8b (cx-private#1934): a native answer held by a [?let] binding ──
// A def call a [?let] binds may answer a native tree held in its arena
// (cxdm.md §2.10, a Node of kind NativeHeld). The slot keeps the held node; a
// general reader of the slot forces it (once — the memo answers after), a
// native callee takes it by its handle (to_native), and the arena goes back at
// the binding's exit (held_release).

// held_read: a slot's value for a general reader — a held answer forced
@[inline]
fn held_read(v cx.Node) cx.Node {
	if v.is_native_held() {
		return v.force_held()
	}
	return v
}

// ── change 14 (cx-examples#249): a def call's tree answer held as an argument ──
// A def call written as an argument of a def call ([$check [$tree $n]], at
// most four arguments, no labels) holds a native tree answer in its arena as
// a [?let] binding does (lever 8b): the callee's native unit takes it by its
// handle, its compiled tree and the walker force it, and the arena goes back
// when the call answers (exec_call_d_holding) — binary-trees' stretch tree
// was read back as nested arrays and then copied into the check's arena, both
// live at once (performance_budget.md §6 "A native answer held by a binding").

// cn_holds_kids: some argument is an unlabelled def call
fn cn_holds_kids(kids []&CN) bool {
	if kids.len > 4 {
		return false
	}
	for k in kids {
		if !isnil(k) && k.k == .call_d && k.c.keys.len == 0 {
			return true
		}
	}
	return false
}

// cn_mark_hold marks those arguments held (the call is a call_d)
fn cn_mark_hold(kids []&CN) bool {
	for k in kids {
		if !isnil(k) && k.k == .call_d && k.c.keys.len == 0 {
			mut m := unsafe { &CN(k) }
			m.hold = true
		}
	}
	return true
}

// held_kids_release gives back the arenas of the answers held for n's
// arguments (n.hkids) — never a slot's (a [?let] binding releases its own)
fn held_kids_release(n &CN, args []cx.Node) {
	for i, k in n.kids {
		if i < args.len && k.hold && args[i].is_native_held() {
			mut h := args[i].native_held_mut()
			h.release()
		}
	}
}

// exec_call_d_holding runs a call_d over arguments some of which are held
// answers (n.hkids): a compiled callee is tried as exec_call_d_small tries it
// — its native unit takes a held tree by its handle — and every other path
// runs over the arguments forced; the held arenas go back before it answers.
@[noinline]
fn (mut r CRun) exec_call_d_holding(n &CN, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	clp, cc := r.call_d_closure(n, args, mut env)
	if cc == .val && !isnil(clp.compiled()) && clp.fwd_native() == '' && clp.partial_target().len == 0
		&& clp.operator_head() == '' && clp.builtin_name == '' && clp.captured_len() == 0
		&& (isnil(env.eval_budget) || cd_budget_ok(clp.compiled(), &env)) && !(env.state.strict && clp.returns_type != '') {
		if n.hold {
			env.native_hold = true
		}
		mut res := cx.Node{}
		if v := run_compiled_x(clp.compiled(), clp.defining_scope, unsafe { &map[string]cx.Node(nil) },
			args, true, mut env)
		{
			res = v
			held_kids_release(n, args)
		} else {
			env.native_hold = false
			heap := held_forced_args(args.clone())
			held_kids_release(n, args)
			res = if clp.param_specs.len > 0 {
				if clp.compiled().bind {
					run_compiled_bound(clp, heap, crun_no_labels, mut env) or {
						bind_specs_and_eval(*clp, heap, crun_no_labels, mut env) or {
							return cx.Node{}, CCtl.bail
						}
					}
				} else {
					bind_specs_and_eval(*clp, heap, crun_no_labels, mut env) or { return cx.Node{}, CCtl.bail }
				}
			} else {
				invoke_positional_l(*clp, heap, mut env) or { return cx.Node{}, CCtl.bail }
			}
		}
		if res.is_element() && is_err_value(res) {
			if is_resource_refusal_text(err_value_summary(res)) {
				r.rerr = res
				r.has_rerr = true
			}
			return cx.Node{}, CCtl.bail
		}
		return res, CCtl.val
	}
	forced := held_forced_args(args.clone())
	held_kids_release(n, args)
	if cc == .tail {
		r.targs = forced
		return cx.Node{}, cc
	}
	if cc != .val {
		return cx.Node{}, cc
	}
	return r.call_d_run(clp, forced, mut env)
}

// held_any: some argument is a held answer
fn held_any(args []cx.Node) bool {
	for a in args {
		if a.is_native_held() {
			return true
		}
	}
	return false
}

// held_forced_args: the arguments with every held one forced — the same
// array when none is (no copy on the common path)
fn held_forced_args(args []cx.Node) []cx.Node {
	mut any := false
	for a in args {
		if a.is_native_held() {
			any = true
			break
		}
	}
	if !any {
		return args
	}
	mut out := args.clone()
	for i in 0 .. out.len {
		out[i] = held_read(out[i])
	}
	return out
}

// held_release gives back the arenas of the held answers among a [?let]'s
// first upto bindings (the binding's exit, every exit path). Its own frame,
// reached from exec_node's [?let] arm with scalars only (the wasm build's
// -O0 frame rule, exec_node's [?let] arm).
@[noinline]
fn (mut r CRun) held_release(n &CN, upto int) {
	for i in 0 .. upto {
		v := r.slots[n.slots[i]]
		if v.is_native_held() {
			mut h := v.native_held_mut()
			h.release()
		}
	}
}

// region_slots: a policy form's config slots, in the region node's kid order
// (DESIGN-413 R); a [?timeout]'s one slot is its positional DURATION
const region_slots = {
	'rate-limit':      ['max', 'per', 'name']
	'circuit-breaker': ['threshold', 'window', 'reset', 'min-samples', 'name']
	'timeout':         ['']
	'retry':           ['max', 'delay', 'backoff', 'jitter']
}

const region_required = {
	'rate-limit':      ['max', 'per']
	'circuit-breaker': ['threshold', 'window', 'reset']
	'timeout':         ['']
	'retry':           ['max']
}

// region compiles a policy form of a plain impure def as one region node
// (DESIGN-413 R guard 2): its slot set the known one, every config slot
// effect-free (a literal, a local, a path, a pure builtin over those), one
// body, no [body …] clause; else the def keeps the walker, as before
fn (mut c CCtx) region(d cx.ProgramDirective) &CN {
	if !c.impure || !c.effects || native_impure_compiles || d.path().len > 0 {
		return c.fail()
	}
	names := region_slots[d.name] or { return c.fail() }
	clause := match d.name {
		'timeout' { 'on-timeout' }
		'retry' { 'on' }
		else { '' }
	}
	// the labeled slots by name (lnames / lvals: a map of ProgramNode values
	// hits V's default-value nesting bound in cgen)
	mut lnames := []string{}
	mut lvals := []cx.ProgramNode{}
	mut pos := []cx.ProgramNode{}
	mut nclause := 0
	for sl in d.slots() {
		if sl.kind == .labeled {
			if sl.label !in names || sl.label in lnames {
				return c.fail()
			}
			lnames << sl.label
			lvals << sl.value
			continue
		}
		v := sl.value
		if v is cx.ProgramLiteral && v.kind == .cx_element && (v.name() == 'body' || v.name() == clause) {
			if v.name() == 'body' {
				return c.fail()
			}
			nclause++
			continue
		}
		pos << v
	}
	if nclause > 1 {
		return c.fail()
	}
	// [?timeout DURATION BODY]: the first positional is the duration
	if d.name == 'timeout' {
		if pos.len != 2 {
			return c.fail()
		}
		lnames << ''
		lvals << pos[0]
		pos = pos[1..].clone()
	}
	if pos.len != 1 {
		return c.fail()
	}
	for rq in region_required[d.name] or { []string{} } {
		if rq !in lnames {
			return c.fail()
		}
	}
	mut kids := []&CN{cap: names.len}
	mut keys := []string{cap: names.len + 3}
	for nm in names {
		if nm in ['backoff', 'jitter'] {
			// read at the compile: a strategy name (retry_enum_of)
			mut lit := cn_new()
			lit.k = .lit
			kids << lit
			keys << 'A'
			continue
		}
		li := lnames.index(nm)
		if li < 0 {
			mut lit := cn_new()
			lit.k = .lit
			kids << lit
			keys << 'A'
			continue
		}
		sv := lvals[li]
		if nm in ['per', 'window', 'reset', 'delay', ''] {
			if sv is cx.ProgramLiteral && sv.kind == .duration_lit {
				mut lit := cn_new()
				lit.k = .lit
				kids << lit
				keys << 'D' + sv.dur_val()
				continue
			}
		}
		k := c.node(sv)
		if !c.ok || isnil(k) || !cn_effect_free(k, 0) {
			return c.fail()
		}
		kids << k
		keys << ''
	}
	keys << '${d.pos().line}:${d.pos().col}'
	if d.name == 'retry' {
		mut b := 'exponential'
		mut j := 'equal'
		if lnames.index('backoff') >= 0 {
			b = retry_enum_of(lvals[lnames.index('backoff')]) or { return c.fail() }
			if b !in retry_backoff_strategies {
				return c.fail()
			}
		}
		if lnames.index('jitter') >= 0 {
			j = retry_enum_of(lvals[lnames.index('jitter')]) or { return c.fail() }
			if j !in retry_jitter_modes {
				return c.fail()
			}
		}
		keys[2] = b
		keys[3] = j
	}
	body := c.node(pos[0])
	if !c.ok || isnil(body) {
		return c.fail()
	}
	mut cn_ := cn_new()
	cn_.k = .region
	cn_.name = d.name
	cn_.kids = kids
	if keys.len > 0 {
		cn_.cold().keys = keys
	}
	cn_.cold().fbody = body
	return cn_
}

// cn_effect_free: a region's config slot reads only — literals, slots, free
// names, paths, casts, operators, logic, [?if] and pure builtins' calls
fn cn_effect_free(n &CN, depth int) bool {
	if isnil(n) {
		return true
	}
	if depth > 64 || n.k !in [CK.lit, .local, .free, .path, .cast, .op, .logic, .if_, .call_b]
		|| !isnil(n.fr) || !isnil(n.c.fbody) {
		return false
	}
	for k in n.kids {
		if !cn_effect_free(k, depth + 1) {
			return false
		}
	}
	return cn_effect_free(n.c.alt, depth + 1)
}
