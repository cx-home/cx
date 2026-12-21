@[has_globals]
module code

import cx
import os
import sync

// compiled_effects.v — an impure [?fn] body runs compiled (cx-examples#301,
// cx-platform-db#8: the [?reduce] step that makes one SQL round trip each).
//
// A compiled run bails off its success path and the walker runs the call again
// from the start; that is sound for a body that observed nothing, so only pure
// bodies compiled, and an effect met inside an open run refuses before it acts
// (cx-core-code#176). A [?fn] body may now hold calls of impure natives the
// stdlib chain answers (CK.call_e). The run makes each such call itself, through
// the walker's own entry (dispatch_call_fallback), and logs the name, the
// arguments and the answer. When the run then bails, its caller re-runs the
// call on the walker with the log armed: each effect call the walker reaches
// answers the next logged answer, its name and arguments equal to the logged
// ones, without acting again; past the log, effects act. The compiled tree and
// the walker make the same calls in the same order (the compiled answers are
// the walker's), so the log is the walker's own prefix; a call that differs
// from the logged one refuses rather than act twice.
//
// Only the caller that re-runs with the log may start such a run (eff_allow,
// invoke_closure_l), and only with no other run open on the thread, so no
// enclosing run's bail can repeat what this run did; every other effect inside
// the run still refuses as before. The native backend does not take such a body.

struct EffEntry {
	name string
	// args: the shared empty array by default — CRun holds an EffEntry (e0) and
	// a field with no default is an empty array literal V allocates a heap block
	// for, at every compiled run, effectful or not (cx-core-code#297:
	// compiled_call_alloc_test)
	args []cx.Node = crun_no_nodes
	res  cx.Node
	// attr: the attribute the call's native answered alone (exec_path_attr);
	// the walker's re-run, asking for the same one, takes res as that answer
	attr string
	// cl: an impure def's call made through the walker's entry and logged as
	// one call (exec_call_d_eff, DESIGN-413 B2) — the def (closure_key), its
	// labels and, when the call raised, the raise's text
	cl    voidptr
	lab   string
	raise string
	// rg: a policy form's region (DESIGN-413 R, exec_region): 0 a call, 1 OPEN
	// (its enter acted on the tree; res the timeout's deadline instant), 2
	// CLOSED (res the form's value; the region's own calls cut from the log)
	rg u8
}

@[heap]
struct EffLog {
mut:
	entries []EffEntry
	pos     int
	// poisoned: a call of the re-run was refused — every later logged call of
	// that re-run refuses too, rather than act a second time (DESIGN-413)
	poisoned bool
}

// ── two test switches (https://github.com/cx-home/cx-core-code/issues/413,
// DESIGN-413 §3: impure_def_replay_equal_test) ──
// CX_EFF_BAIL_AT=<k>: every outermost effectful run bails right after its k-th
// logged call (k = 0: before its first node, nothing acted), so a test reads
// each bail point of a body against the walker. CX_EFF_STATS=1: one stderr
// line at exit, `eff runs=… bails=… replayed=… unread=… refused=…
// impure_tree_runs=…`. Neither changes a run when unset.
const eff_bail_at = eff_env_int('CX_EFF_BAIL_AT')
// CX_EFF_REFUSE_AT=<r>: the r-th logged call a re-run reaches is refused (the
// test's forced refusal: a refusal poisons the held log)
const eff_refuse_at = eff_env_int('CX_EFF_REFUSE_AT')
const eff_stats_on = eff_stats_init()

__global (
	// effectful runs started (past their guards) and bailed, counted under
	// CX_EFF_STATS=1 only (the rest always)
	g_eff_st_runs  u64
	g_eff_st_bails u64
	// walker re-runs made with a run's log armed
	g_eff_st_replayed u64
	// g_eff_unread: re-runs that ended with logged calls they never reached —
	// the run made a call the walker would not have made (DESIGN-413 rule 3)
	g_eff_unread u64
	// g_eff_refused: replayed calls refused (CXER0001, rule 4)
	g_eff_refused u64
	// g_eff_tree_runs: impure defs run on the compiled tree under `cx run`
	g_eff_tree_runs u64
	// g_eff_wlit_runs: walker holes (exec_wlit) an effectful run of a tree read,
	// counted under CX_EFF_STATS=1 (https://github.com/cx-home/cx-core-code/issues/413 P5)
	g_eff_wlit_runs u64
	// g_eff_yc_loads: item runs of an effectful yield that started from the
	// checks an earlier item of the same walk found (YieldLoopCache), counted
	// under CX_EFF_STATS=1 (cx-core-code#412: a list walk's items)
	g_eff_yc_loads u64
	// g_eff_walk_why: the walker's impure def calls (invoke_closure_lx) by
	// why the tree did not take them, counted under CX_EFF_STATS=1: a
	// command, no compiled tree (not hot yet, refused by the compile, a kind
	// not reviewed, a binding the tree does not take), a labelled call, a
	// call inside an open run (cx-core-code#176), a re-run with a log armed,
	// a def past the bail rule, the rest
	g_eff_walk_why [8]u64
	// g_eff_walk_depth: the deepest cx_call_depth of a walker's impure def call
	g_eff_walk_depth i64
	// g_eff_nocd_by: the walker's nocd calls by def (CX_EFF_STATS=1), and
	// g_cdx_why_by the reason the compile gave each def no tree (P3: the
	// walker's forms a publish by reason)
	g_eff_nocd_by map[string]int
	g_cdx_why_by  map[string]string
	// g_eff_holes: each def whose walker hole held an effect-point directive
	// (wnode_holes refused it; the def keeps the walker) and that directive
	g_eff_holes map[string]string
	// g_eff_holebail_by: the runs a hole's effect-point directive bailed
	// (exec_wlit's guard), by def
	g_eff_holebail_by map[string]int
	// g_cdx_why: the last compile refusal's reason (compile_def_x, cn_tree_eff)
	g_cdx_why string
)

const eff_walk_names = ['cmd', 'nocd', 'labelled', 'inrun', 'replay', 'bailrule', 'tree', 'other']

// eff_walk_note counts an impure def call the walker's entry made (above)
fn eff_walk_note(c &Closure, labels []string) {
	// the compiled form as it stands (Closure.compiled would count a lazy
	// def's heat)
	mut cd := c.compiled_
	if !isnil(c.lazy) {
		p := C.atomic_load_ptr(unsafe { voidptr(&c.lazy.compiled) })
		cd = if p == voidptr(lazy_def_no_compile) { unsafe { &CompiledDef(nil) } } else { unsafe { &CompiledDef(p) } }
	}
	i := if c.has_effects {
		0
	} else if isnil(cd) || !cd.tree_eff {
		1
	} else if !labels.all(it == '') {
		2
	} else if crun_effect_refused() {
		3
	} else if !isnil(eff_replay_held()) {
		4
	} else if cd.bails > 2 && cd.bails * 16 > cd.runs {
		5
	} else {
		6
	}
	g_eff_walk_why[i]++
	// the deepest call level a walker's impure def call was made at: a
	// tail loop the walker trampolines stays flat
	// (https://github.com/cx-home/cx-core-code/issues/426 D2)
	d := C.cx_call_depth()
	if d > g_eff_walk_depth {
		g_eff_walk_depth = d
	}
	if i == 1 {
		nm := closure_stat_name(c)
		g_eff_nocd_by[nm] = g_eff_nocd_by[nm] + 1
	}
}

// closure_stat_name names an impure def for CX_EFF_STATS=1's nocd rows
fn closure_stat_name(c &Closure) string {
	if !isnil(c.lazy) {
		return c.lazy.name
	}
	if c.body_.len > 0 {
		p := cx.program_node_position(c.body_[0])
		return 'line${p.line}'
	}
	return '?'
}

// eff_hole_log: CX_EFF_HOLE_LOG=<file> — each hole refusal (cdx_why_note,
// 'effhole <def> [<dir>]') and each run the hole guard bailed (exec_wlit,
// 'effholebail <def>') appended as one line with the process's directory
const eff_hole_log = os.getenv('CX_EFF_HOLE_LOG')

fn eff_hole_log_line(line string) {
	if eff_hole_log == '' {
		return
	}
	if mut f := os.open_append(eff_hole_log) {
		f.write_string('${line} ${os.getwd()}\n') or {}
		f.close()
	}
}

// cdx_why_note keeps why the compile gave def NAME no tree (CX_EFF_STATS=1)
fn cdx_why_note(name string) {
	// CX_EFF_HOLE_LOG=<file>: each hole refusal appended as one line, so a
	// suite's every process can be read without a stats line on its stderr
	if name != '' && g_cdx_why.starts_with('hole [') {
		eff_hole_log_line('effhole ${name} ${g_cdx_why#[5..]}')
	}
	if eff_stats_on && name != '' {
		g_cdx_why_by[name] = g_cdx_why
		if g_cdx_why.starts_with('hole [') {
			g_eff_holes[name] = g_cdx_why#[6..-1]
		}
	}
}

fn eff_env_int(name string) int {
	s := os.getenv(name)
	if s == '' {
		return -1
	}
	return s.int()
}

fn eff_stats_init() bool {
	if os.getenv('CX_EFF_STATS') != '1' {
		return false
	}
	C.atexit(eff_stats_print)
	return true
}

fn eff_stats_print() {
	mut why := []string{}
	for i, nm in eff_walk_names {
		why << '${nm}:${g_eff_walk_why[i]}'
	}
	eprintln('eff runs=${g_eff_st_runs} bails=${g_eff_st_bails} replayed=${g_eff_st_replayed} unread=${g_eff_unread} refused=${g_eff_refused} impure_tree_runs=${g_eff_tree_runs} holes=${g_eff_wlit_runs} impure_calls=${why.join(',')} yc_loads=${g_eff_yc_loads} regions_closed=${g_eff_regions_closed} walk_depth=${g_eff_walk_depth}')
	mut ks := g_eff_nocd_by.keys()
	ks.sort_with_compare(fn (a &string, b &string) int {
		return g_eff_nocd_by[*b] - g_eff_nocd_by[*a]
	})
	for k in ks#[..24] {
		eprintln('effnocd ${g_eff_nocd_by[k]} ${k} why=${g_cdx_why_by[k] or { 'not compiled' }}')
	}
	mut hb := g_eff_holebail_by.keys()
	hb.sort()
	mut nhb := 0
	for k in hb {
		nhb += g_eff_holebail_by[k]
	}
	eprintln('effholebail ${nhb}')
	for k in hb {
		eprintln('effholebail ${g_eff_holebail_by[k]} ${k}')
	}
	// every def a hole refusal kept on the walker
	// (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7630909501)
	mut hs := g_eff_holes.keys()
	hs.sort()
	for k in hs {
		eprintln('effhole ${k} [${g_eff_holes[k]}]')
	}
}

// ── an impure def on the compiled tree under `cx run`
// (https://github.com/cx-home/cx-core-code/issues/413 DESIGN-413 step A) ──
// A plain impure def (not a command, not idempotent or memo, positional,
// its body not ending in a [?do]) compiles as a [?fn] body with effects does:
// its impure natives' calls are call_e, made and logged by the run, and a
// bail re-runs the call on the walker with the log armed. It is marked
// tree_eff only when every node of its tree is of a kind whose evaluation
// order and err rule are the walker's (impure_tree_kinds); any other kind
// keeps the walker. CX_IMPURE_TREE=0 keeps every impure def on the walker.
const impure_tree_off = os.getenv('CX_IMPURE_TREE') == '0'

// impure_tree_kinds: the reviewed kinds — literal, slot, free name, path and
// attribute read, cast, sequence / array construction, and / or, operators,
// ?if, ?let, ?match, ?else, ?str, a builtin call (an impure native's is
// call_e), a def call (an impure callee bails before it acts, call_d_resolve;
// an io forwarder is made and logged, exec_call_fwd_e) and call_e. Not on it:
// comprehensions, folds, loops, scans, iterators. A walker hole (wlit: an
// element literal, a core builtin's call or a path the tree reads through
// the walker, unlogged) is on it: on an impure def's tree the compile makes
// one only when its every call is effect-free (wnode_holes, eff_free_heads;
// https://github.com/cx-home/cx-core-code/issues/413 P3). A [?to-sequence]
// of a value (to_seq) is on it: its operand first, then a reshape — an err,
// a lazy or single-use iterator bails (exec_to_seq). A map literal (map_)
// is: its values in order, then the record (exec_map_lit).
// A policy form (region: [?rate-limit] / [?retry] / [?timeout] /
// [?circuit-breaker]) is on it: one logged region (exec_region, DESIGN-413 R).
// A [?element NAME …] built by the tree (elem_) is: its name, then each
// item's parts in written order, then the element (exec_elem; P5).
const impure_tree_kinds = [CK.lit, .local, .free, .path, .cast, .arr, .seq, .logic, .op, .if_,
	.let_, .call_b, .call_d, .call_e, .match_, .else_, .str_, .wlit, .to_seq, .map_, .region, .elem_]

fn cn_tree_eff(n &CN, sname string, depth int) bool {
	if isnil(n) {
		return true
	}
	// a call of the def itself that is not a tail hop nests a run a level:
	// the walker scrubs each level's dead temporaries as its recursion goes
	// down (walk_let_scrub, walker_let_scrub_memory_test) and the tree's
	// nested runs would keep them marked — such a def keeps the walker
	if n.k == .call_d && sname != '' && n.name == sname && !n.tail_self {
		if native_trace {
			eprintln('cx-compiled: impure def keeps the walker at its own non-tail call ${n.name}')
		}
		g_cdx_why = 'tree: own non-tail call'
		return false
	}
	// an iter_ node is a closure literal (fn_val) or a closure value's call
	// (call_l: an effectful [?fn] runs nested and logged, exec_call_l_eff; an
	// impure def's value refuses before it acts) — every other iter_ is a loop
	if depth > 2048 || (n.k !in impure_tree_kinds && !(n.k == .iter_ && n.name in ['fn_val', 'call_l']))
		|| !isnil(n.fr) {
		if native_trace {
			eprintln('cx-compiled: impure def keeps the walker at a ${n.k} node ${n.name}')
		}
		g_cdx_why = 'tree: ${n.k} ${n.name}'
		return false
	}
	for k in n.kids {
		if !cn_tree_eff(k, sname, depth + 1) {
			return false
		}
	}
	return cn_tree_eff(n.c.fbody, sname, depth + 1) && cn_tree_eff(n.c.alt, sname, depth + 1)
}

// impure_tree_walker_shape: a body the walker runs with a fused form the tree
// has not — a write of joined chunks written in place (write_join_shape, by
// the names it reads: the walker gives the joined text's blocks back,
// walker_write_join_own_test) — keeps the walker
fn impure_tree_walker_shape(body cx.ProgramNode) bool {
	return prog_calls_named(body, 'write-string', 0) && prog_calls_named(body, 'join', 0)
		&& prog_calls_named(body, 'chunks', 0)
}

fn prog_calls_named(n cx.ProgramNode, suffix string, depth int) bool {
	if depth > 256 {
		return true
	}
	match n {
		cx.ProgramCall {
			if n.name.ends_with(suffix) {
				return true
			}
			for a in n.args() {
				if prog_calls_named(a, suffix, depth + 1) {
					return true
				}
			}
		}
		cx.ProgramDirective {
			for sl in n.slots() {
				if prog_calls_named(sl.value, suffix, depth + 1) {
					return true
				}
			}
		}
		// a let's `[= $w value]` clause is a cx_element literal (binding_clause)
		cx.ProgramLiteral {
			for it in n.items() {
				if prog_calls_named(it, suffix, depth + 1) {
					return true
				}
			}
		}
		cx.Program {
			return prog_calls_named(n.body, suffix, depth + 1)
		}
		else {}
	}
	return false
}

// impure_tree_mark marks a plain impure def's compiled tree tree_eff (above);
// body is the def's body (a [?do] tail keeps the walker: its err rule is not
// the tree's)
fn impure_tree_mark(mut cdm CompiledDef, body cx.ProgramNode) {
	if impure_tree_off || cdm.cmd || cdm.bind || isnil(cdm.root) || !isnil(do_tail_key(body))
		|| impure_tree_walker_shape(body) {
		g_cdx_why = if cdm.bind { 'bind' } else if !isnil(do_tail_key(body)) { 'do tail' } else { 'mark' }
		return
	}
	cdm.tree_eff = cn_tree_eff(cdm.root, cdm.sname, 0)
}

// eff_bail_due: CX_EFF_BAIL_AT asks the run to bail now that NE entries were
// appended (CRun.nap: a closed region shortens the log, every point stays reachable)
@[inline]
fn eff_bail_due(ne int) bool {
	return eff_bail_at > 0 && ne >= eff_bail_at
}

// eff_replay_done ends a walker re-run made with log HELD armed: a log still
// armed has calls the re-run never reached (counted), and is dropped
fn eff_replay_done(held voidptr) {
	if !isnil(held) && eff_replay_held() == held {
		l := unsafe { &EffLog(held) }
		if !l.poisoned {
			g_eff_unread++
		}
	}
	eff_replay_clear()
}

fn C.cx_eff_allow_set(v int)
fn C.cx_eff_hole() i64
fn C.cx_eff_hole_set(v i64)
fn C.cx_eff_hole_aborts() i64
fn C.cx_eff_hole_abort_note()
fn C.cx_eff_hole_sink_set(p voidptr)
fn C.cx_eff_hole_sink_read(p voidptr) i64

// eff_hole_carry_off: CX_EFF_HOLE_CARRY=0 (a test's mutant arm) — a [par]
// fan-out inside an open hole starts its workers with no hole
// (https://github.com/cx-home/cx-core-code/issues/440)
const eff_hole_carry_off = os.getenv('CX_EFF_HOLE_CARRY') == '0'

// ParHole is the refusal counter of one [par] fan-out started inside an open
// walker hole: its workers' threads move it (cx_eff_hole_abort_note through
// their sink), the spawner reads it after the join (par_hole_fold)
@[heap]
struct ParHole {
mut:
	n i64
}

// par_hole_open: nil outside a hole (and on the mutant arm), else this
// fan-out's counter. par_carry: the spawn's CapCarry with the hole in it.
// par_hole_fold: after the join — a worker refused an effect point, so the
// spawner's hole notes one refusal and bails, as it does for a directive on
// its own thread (https://github.com/cx-home/cx-core-code/issues/440: before,
// the fan-out itself refused in an open hole and a pure map under a 'cn' site
// of an impure def's native run bailed to the walker)
fn par_hole_open() &ParHole {
	if eff_hole_carry_off || C.cx_eff_hole() <= 0 {
		return unsafe { nil }
	}
	return &ParHole{}
}

fn par_carry(ph &ParHole) CapCarry {
	if isnil(ph) {
		return cap_thread_carry()
	}
	return CapCarry{
		...cap_thread_carry()
		hole: C.cx_eff_hole()
		habt: voidptr(ph)
	}
}

fn par_hole_fold(ph &ParHole) {
	if !isnil(ph) && C.cx_eff_hole_sink_read(voidptr(ph)) != 0 {
		C.cx_eff_hole_abort_note()
	}
}

// eff_hole_guard_off: CX_EFF_HOLE_GUARD=0 (a test's mutant arm) — exec_wlit
// opens no hole and the walker's effect-point directive acts inside the run
const eff_hole_guard_off = os.getenv('CX_EFF_HOLE_GUARD') == '0'

// eff_note_bail_off: CX_EFF_NOTE_BAIL=0 (a test's mutant arm) turns Rule N off
const eff_note_bail_off = os.getenv('CX_EFF_NOTE_BAIL') == '0'

// eff_lift_guard_off: CX_EFF_LIFT_GUARD=0 (a test's mutant arm) turns Rule G off
const eff_lift_guard_off = os.getenv('CX_EFF_LIFT_GUARD') == '0'

// crun_lift_unlogged is the guard lift of a site that logs nothing: a
// comprehension handed to the interpreter (fcomp_eval), a native unit's host
// call and its source reads. DESIGN-433 Rule G
// (https://github.com/cx-home/cx-core-code/issues/433): while an effectful run
// is open on the thread (cx_eff_open above zero) the guard is lifted only by
// that run's logged effect points, for their one call — an effect made under
// any other lift acted in the run unlogged, and a later bail's re-run on the
// walker made it a second time (shape FWMS: 27 bytes for 18, exit 0). Here
// the guard stays: the effect is refused and noted as any guarded effect is,
// Rule N bails the run before its next act, and the walker makes the call
// once. Outside an effectful run nothing changes. The caller restores the
// guard it read, as before.
@[inline]
fn crun_lift_unlogged() {
	if C.cx_eff_open() == 0 || eff_lift_guard_off {
		C.cx_crun_set_guard(0)
	}
}

// eff_noted: DESIGN-432 Rule N (https://github.com/cx-home/cx-core-code/issues/432):
// an effectful run makes no call after a refusal was noted in it. A walker
// entry under the run's guard (a pure callee's walker fallback running a step
// [?fn], a closure a walker directive runs, a kernel's walker step) refuses an
// effect before it acts and notes it (crun_effect_refused); the run bails, but
// only at its end. Every point where the run acts asks this first and bails
// before acting when the count moved since the outermost effectful run began
// (eab0): the log then holds only calls made before the refused one, and the
// walker's re-run makes the refused call and everything after it, once.
@[inline]
fn (mut r CRun) eff_noted() bool {
	if eff_note_bail_off {
		return false
	}
	return C.cx_crun_aborts() != r.eff_root().eab0
}

fn C.cx_native_acted_set(v int)
fn C.cx_native_acted() int
fn C.cx_native_g0_set(v i64)
fn C.cx_native_g0() i64

// Rule L (https://github.com/cx-home/cx-core-code/issues/467): a host site of
// a native run lifts only the guard its own run entered. A [?fn] closure is
// not an impure def, so its native unit is tried under any guard
// (run_compiled_y); when the unit holds an effect site and runs under a guard
// some other run owns — the native run of an impure def whose hole runs the
// closure, on that thread or on a [par] worker that adopted the guard — the
// site's lift let the impure callee act inside that run with nothing marked,
// and a later bail ran the def again on the walker: the effect acted twice
// (native_hole_effect_test rows par-fn-unit, fn-unit, par-a4-shape).
// native_lift_foreign answers true at such a site, the refusal noted as
// crun_effect_refused notes one: the site bails with nothing acted, the unit
// answers none and the walker's run meets the guard. CX_NATIVE_LIFT_OWN=0 is
// the mutant arm (every site lifts, as before).
const native_lift_own_off = os.getenv('CX_NATIVE_LIFT_OWN') == '0'

@[inline]
fn native_lift_foreign() bool {
	if native_lift_own_off || C.cx_native_g0() <= 0 {
		return false
	}
	C.cx_crun_abort_note()
	return true
}

// native_lift_foreign_q: the same test, nothing noted (a site that makes its
// call under the guard instead of bailing)
@[inline]
fn native_lift_foreign_q() bool {
	return !native_lift_own_off && C.cx_native_g0() > 0
}

// native_g0_enter / native_g0_leave bracket a caller's native_try: G0 is the
// guard the caller read before it entered its own level
@[inline]
fn native_g0_enter(g0 i64) i64 {
	p := C.cx_native_g0()
	C.cx_native_g0_set(g0)
	return p
}

@[inline]
fn native_g0_leave(p i64) {
	C.cx_native_g0_set(p)
}

// https://github.com/cx-home/cx-core-code/issues/420's three parts, each with an
// off switch for a test's mutant arm: S1 CX_NATIVE_ACTED_LIFT=0 (a host site of
// an impure def's native run after an effect acted keeps the compiled-run
// guard), S2 CX_NATIVE_ACTED_KEEP=0 (run_compiled discards the answer of a
// native run that acted when a nested refusal moved cx_crun_aborts), S3
// CX_NATIVE_REFUSE_BAIL=0 (a host site before any effect acted answers though
// a refusal was noted during it)
const native_acted_lift_off = os.getenv('CX_NATIVE_ACTED_LIFT') == '0'
const native_acted_keep_off = os.getenv('CX_NATIVE_ACTED_KEEP') == '0'
const native_refuse_bail_off = os.getenv('CX_NATIVE_REFUSE_BAIL') == '0'

// native_answer_stands: whether a native run's answer stands, ABORTS0 the
// compiled-run refusal count before it and ACTED cx_native_acted read straight
// after native_try (nothing runs between native_try_x's set and that read):
// the count did not move, or an effect site of the run acted — the walker
// running it again would act its effects twice; a refusal noted elsewhere
// (cx_crun_aborts is process-wide: another thread's) cannot unsay what acted
// (https://github.com/cx-home/cx-core-code/issues/420 S2). Every reader of a
// native answer asks it: run_compiled_y, run_compiled_impure, run_compiled_top,
// run_compiled_hosted, exec_call_d_nested. CX_NATIVE_ACTED_KEEP=0: the mutant
// arm (the answer of a run that acted is thrown away, as before).
@[inline]
fn native_answer_stands(aborts0 u64, acted int) bool {
	if C.cx_crun_aborts() == aborts0 {
		return true
	}
	if acted != 0 && !native_acted_keep_off {
		if native_trace {
			native_tr('cx-native: a refusal was noted during a run that acted: its answer kept')
		}
		return true
	}
	return false
}

// CX_TEST_REFUSE_NOTE=1 (a test only, https://github.com/cx-home/cx-core-code/issues/420
// S2's row): a host site of an impure def's native run after an effect acted
// notes one compiled-run refusal (cx_crun_abort_note), as a refusal on another
// thread during the run would
const native_test_refuse_note = os.getenv('CX_TEST_REFUSE_NOTE') == '1'

// eff_hole_refuse: an effect-point directive the walker met inside an open
// hole of an effectful run, outside a def entry — noted (the run bails at the
// hole's end, whatever the hole's own code made of the refusal) and raised
// before it acts (https://github.com/cx-home/cx-core-code/issues/418)
fn eff_hole_refuse(name string) !cx.Node {
	C.cx_eff_hole_abort_note()
	return error('cx-core-code#418: [?${name}] inside a walker hole of an impure def\'s tree run, which bails to the walker')
}
fn C.cx_eff_allow_take() int
fn C.cx_eff_replay_set(p voidptr)
fn C.cx_eff_replay_get() voidptr
fn C.cx_eff_hop_set(p voidptr)
fn C.cx_eff_hop_take() voidptr

// EffHop: a self tail hop an effectful run handed back to its caller
// (https://github.com/cx-home/cx-core-code/issues/424). An impure def's tree
// run logs every call it makes so a bail's walker re-run answers them; a self
// tail recursion (a loop of impure calls) kept one run for every hop, its log
// grew to eff_log_max, the run bailed there and the walker ran the whole loop
// again over the log (flow saga 300: +20 % peak RSS and time). Every call
// logged before a self tail hop has acted and the hop leaves the caller's
// frame, so the hop is a fresh call of the def over the new arguments: the run
// ends at a hop with a logged call (no bail, nothing to replay) and
// invoke_closure_lx starts the next run with an empty log. A later bail
// re-runs from that run's arguments only.
struct EffHop {
mut:
	on   bool
	args []cx.Node
}
fn C.cx_eq_bits_set(v int)
fn C.cx_eq_bits_get() int

// eff_args_same: a re-run's call arguments against the logged ones, floats by
// their bits (a NaN argument is the same argument; nodes_equal says no)
fn eff_args_same(args []cx.Node, logged []cx.Node) bool {
	if args.len != logged.len {
		return false
	}
	C.cx_eq_bits_set(1)
	mut same := true
	for i, a in args {
		if !nodes_equal(a, logged[i]) {
			same = false
			break
		}
	}
	C.cx_eq_bits_set(0)
	return same
}

// eff_poison refuses a re-run's call and every later logged call of that re-run
fn eff_poison(mut l EffLog, msg string) cx.Node {
	l.poisoned = true
	g_eff_refused++
	return mk_err('cx-err:CXER0001', msg)
}

const eff_poisoned_msg = 'internal: an earlier call of the walker re-run of a compiled body was refused (compiled_effects.v) — this one is refused rather than act twice'

// eff_allow lets the next run_compiled_y on this thread start an effectful run.
@[inline]
fn eff_allow() {
	C.cx_eff_allow_set(1)
}

// eff_allow_take reads and clears that permission.
@[inline]
fn eff_allow_take() bool {
	return C.cx_eff_allow_take() != 0
}

// g_eff_live keeps every armed log reachable from a root while the walker's
// re-run reads it through the thread's C slot, which the collector does not scan
__global (
	g_eff_live []voidptr
)

const eff_live_mu = sync.new_mutex()

fn eff_replay_arm(l &EffLog) {
	unsafe {
		mut m := &EffLog(l)
		m.pos = 0
	}
	eff_live_mu.lock()
	g_eff_live << voidptr(l)
	eff_live_mu.unlock()
	C.cx_eff_replay_set(voidptr(l))
}

@[inline]
fn eff_replay_held() voidptr {
	return C.cx_eff_replay_get()
}

fn eff_replay_clear() {
	p := C.cx_eff_replay_get()
	if isnil(p) {
		return
	}
	C.cx_eff_replay_set(unsafe { nil })
	eff_live_mu.lock()
	i := g_eff_live.index(p)
	if i >= 0 {
		g_eff_live.delete(i)
	}
	eff_live_mu.unlock()
}

// eff_replay_answer answers an effect call the walker's re-run reaches from the
// armed log: none when no log is armed (the call acts), the logged answer when
// the call is the next logged one, a refusal when it is not.
fn eff_replay_answer(name string, args []cx.Node) ?cx.Node {
	p := C.cx_eff_replay_get()
	if isnil(p) {
		return none
	}
	mut l := unsafe { &EffLog(p) }
	if l.poisoned {
		return mk_err('cx-err:CXER0001', eff_poisoned_msg)
	}
	if l.pos >= l.entries.len {
		eff_replay_clear()
		return none
	}
	e := l.entries[l.pos]
	if eff_refuse_at > 0 && l.pos + 1 == eff_refuse_at {
		return eff_poison(mut l, 'internal: CX_EFF_REFUSE_AT=${eff_refuse_at} refused `${name}` (compiled_effects.v)')
	}
	if e.name != name || !eff_args_same(args, e.args) {
		return eff_poison(mut l, 'internal: the walker re-run of a compiled body reached `${name}` where the run had made `${e.name}` (compiled_effects.v) — refused rather than act twice')
	}
	l.pos++
	if l.pos >= l.entries.len {
		eff_replay_clear()
	}
	return e.res
}

// eff_replay_answer_env is eff_replay_answer for dispatch_call_fallback: a
// logged call whose native answered one attribute alone (EffEntry.attr) answers
// the walker's re-run that asks for the same attribute (eval_call_attr_answer)
// as that answer, attr_answered set; one that does not ask for it is refused
// rather than read the attribute as the whole answer.
fn eff_replay_answer_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	p := C.cx_eff_replay_get()
	if isnil(p) {
		return none
	}
	l := unsafe { &EffLog(p) }
	attr := if l.pos < l.entries.len { l.entries[l.pos].attr } else { '' }
	r := eff_replay_answer(name, args)?
	if attr == '' || (r.is_element() && is_err_value(r)) {
		return r
	}
	if env.want_attr != attr {
		mut lp := unsafe { &EffLog(C.cx_eff_replay_get()) }
		if isnil(lp) {
			g_eff_refused++
			return mk_err('cx-err:CXER0001', 'internal: the walker re-run of a compiled body read `${name}` whole where the run had asked it for @${attr} (compiled_effects.v) — refused rather than act twice')
		}
		return eff_poison(mut lp, 'internal: the walker re-run of a compiled body read `${name}` whole where the run had asked it for @${attr} (compiled_effects.v) — refused rather than act twice')
	}
	env.want_attr = ''
	env.attr_answered = true
	return r
}

// eff_log_cap: the entries a fresh call log starts with room for, and
// eff_log_keep_cap the most a log given back keeps (a longer run's log is
// dropped rather than held by the def)
const eff_log_cap = 16
const eff_log_keep_cap = 64

// eff_log_take is the call log for an outermost effectful run of CD: the one
// its last run gave back, emptied, or a fresh one
// (https://github.com/cx-home/cx-core-code/issues/443: a run of a dozen impure
// calls grew its log 1 -> 2 -> 4 -> 8 -> 16, each copy a collection's worth of
// allocation over the run)
fn eff_log_take(cd &CompiledDef) &EffLog {
	if !isnil(cd) {
		p := C.atomic_exchange_ptr(voidptr(&cd.elog_spare), unsafe { nil })
		if !isnil(p) {
			return unsafe { &EffLog(p) }
		}
	}
	return &EffLog{
		entries: []EffEntry{cap: eff_log_cap}
	}
}

// eff_log_give hands an outermost run's log back to its def once the run is
// over (answered or bailed: a bail's walker re-run reads eff_log's copy, never
// this log). Its entries are cleared to zero so the kept array holds no
// argument or answer of the run alive.
fn (mut r CRun) eff_log_give() {
	if isnil(r.elog) {
		return
	}
	mut el := r.elog
	r.elog = unsafe { nil }
	if isnil(r.cd) || el.entries.cap > eff_log_keep_cap {
		return
	}
	unsafe {
		vmemset(el.entries.data, 0, el.entries.cap * int(sizeof(EffEntry)))
		el.entries.len = 0
	}
	el.pos = 0
	el.poisoned = false
	// a V assignment, so codegen puts the collector's barrier on the store (a
	// def promoted to the permanent generation is re-scanned only through its
	// card: an atomic store skipped it, and the kept log was swept under the
	// def — build-vcx-dev crashed in eff_push_e). An aligned pointer store; a
	// racing take reads the old log or this one, both whole.
	unsafe {
		mut cd := &CompiledDef(r.cd)
		cd.elog_spare = el
	}
}

// eff_log is the run's calls as one log, made when a bail needs it.
fn (r &CRun) eff_log() &EffLog {
	mut l := &EffLog{
		entries: []EffEntry{cap: r.ne}
	}
	// a call's arguments may sit in the run's own slots (abuf), which go with
	// the run's C frame: the log keeps copies
	l.entries << EffEntry{
		name:  r.e0.name
		args:  r.e0.args.clone()
		res:   r.e0.res
		attr:  r.e0.attr
		cl:    r.e0.cl
		lab:   r.e0.lab
		raise: r.e0.raise
		rg:    r.e0.rg
	}
	if !isnil(r.elog) {
		for e in r.elog.entries {
			l.entries << EffEntry{
				name:  e.name
				args:  e.args.clone()
				res:   e.res
				attr:  e.attr
				cl:    e.cl
				lab:   e.lab
				raise: e.raise
				rg:    e.rg
			}
		}
	}
	return l
}

// crun_args_unkept: a native whose call keeps no reference to its argument
// array — it reads the arguments during the call and builds its answer from
// arrays of its own — so exec_call_e may hand it arguments in the run's slots.
// The db pack's statement calls (cx-platform-db sql.v: sql_exec_impl /
// sql_query_impl bind from the arguments and answer fresh nodes; the refusals
// on the way, effect_point_arity_refusal and operand_fault_err, copy nothing
// of the array). A pack declares more with ring2_args_unkept_register (the
// identity pack's session-token- natives, https://github.com/cx-home/cx-core-code/issues/443).
@[inline]
fn crun_args_unkept(name string) bool {
	return name == 'sql-exec' || name == 'sql-query'
		|| (g_ring2_args_unkept.len > 0 && name in g_ring2_args_unkept)
}

// exec_call_e makes a call_e call in an effectful run and logs it; an err
// argument, a name shadowed since the body compiled, a run not allowed to act,
// no native answering, an err answer and a lazy answer bail (the walker words
// the errs and reads the lazy answer; an answer that acted is in the log).
fn (mut r CRun) exec_call_e(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	return r.exec_call_e_a(n, '', mut env)
}

// exec_call_e_a is exec_call_e asking the native for the attribute ATTR alone
// when ATTR is not '' (exec_path_attr): the request is put on the env after the
// arguments ran, so it is this call's; env.attr_answered tells the caller.
fn (mut r CRun) exec_call_e_a(n &CN, attr string, mut env MatchEnv) (cx.Node, CCtl) {
	if !r.eff_ok {
		return cx.Node{}, CCtl.bail
	}
	// the log's bound, as the forwarder's: past it the run bails before the
	// call acts (a self-tail-recursive def would otherwise log every call)
	if r.eff_root().ne >= eff_log_max {
		return cx.Node{}, CCtl.bail
	}
	mut seen := false
	for i in 0 .. r.neok {
		if r.eok[i] == voidptr(n) {
			seen = true
			break
		}
	}
	if !seen {
		// a name the capture, the frame or the scope binds is not the
		// native's: the walker calls what it names. None of them changes
		// under a run (a callee's frame is its own), so a call site found
		// unshadowed is remembered for the run (eok)
		if r.name_shadowed(n.name, env) {
			return cx.Node{}, CCtl.bail
		}
		if r.neok < r.eok.len {
			r.eok[r.neok] = voidptr(n)
			r.neok++
		}
	}
	nk := n.kids.len
	mut args := unsafe { crun_no_nodes }
	cr := cn_call_route(n)
	unkept := if isnil(cr) { crun_args_unkept(n.name) } else { cr.unkept }
	if nk > 0 && r.aused + nk <= r.abuf.len && unkept {
		// the slots are taken before the arguments run, so an impure call
		// among them takes the ones after
		args = frame_nodes(unsafe { &r.abuf[r.aused] }, nk)
		r.aused += nk
	} else if nk > 0 {
		// a call with no argument keeps crun_no_nodes: a 0-length array is an
		// allocation of its own (https://github.com/cx-home/cx-core-code/issues/451)
		args = []cx.Node{len: nk}
	}
	for i, k in n.kids {
		v, cv := r.exec(k, mut env)
		if cv != .val {
			return v, cv
		}
		if v.is_element() && is_err_value(v) {
			return cx.Node{}, CCtl.bail
		}
		args[i] = v
	}
	// Rule N: a refusal noted while the arguments ran (or before) bails the
	// run before this call acts
	if r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	// the call acts: this run's guard is lifted for it alone (an effect the
	// native's own work reaches is this call's, as on the walker)
	// the call's position is current while it runs, as eval_node's enter makes
	// it on the walker: an err the native builds carries it (at=)
	pl, pc := eval_pos_snapshot()
	if !isnil(r.cd) && n.span_id > 0 && n.span_id < r.cd.spans.len {
		sp := r.cd.spans[n.span_id]
		if sp.line > 0 && !sp.foreign {
			unsafe {
				mut slot := &cx_eval_pos
				slot.line = sp.line
				slot.col = sp.col
				slot.file = sp.file
			}
		}
	}
	g := C.cx_crun_guard()
	C.cx_crun_set_guard(0)
	eo := C.cx_eff_open()
	C.cx_eff_open_set(0)
	if attr != '' {
		env.want_attr = attr
		env.attr_answered = false
	}
	// asked again after the arguments ran: one of them may have registered
	cn := cn_call_route(n)
	kept := if isnil(cn) { unsafe { &BuiltinRoute(nil) } } else { &cn.route }
	res := crun_native_call(cn, n.name, args, kept, mut env) or {
		C.cx_crun_set_guard(g)
		C.cx_eff_open_set(eo)
		eval_pos_leave(pl, pc)
		env.want_attr = ''
		env.attr_answered = false
		return cx.Node{}, CCtl.bail
	}
	C.cx_crun_set_guard(g)
	C.cx_eff_open_set(eo)
	eval_pos_leave(pl, pc)
	env.want_attr = ''
	e := EffEntry{
		name: n.name
		args: args
		res:  res
		attr: if env.attr_answered { attr } else { '' }
	}
	// the outermost run's log, the one a bail arms: a call made in a run
	// nested by exec_call_l_eff or exec_call_d_eff is that run's too (it was
	// kept in the nested run's own log and dropped with it — a later bail of
	// the outer run re-ran it on the walker)
	mut root := r.eff_root()
	if root.ne == 0 {
		root.e0 = e
	} else {
		if isnil(root.elog) {
			root.elog = eff_log_take(root.cd)
		}
		root.elog.entries << e
	}
	root.ne++
	root.nap++
	if eff_bail_due(root.nap) {
		return cx.Node{}, CCtl.bail
	}
	if res.is_element() && is_err_value(res) {
		return cx.Node{}, CCtl.bail
	}
	if res.is_iterator_node() || res.is_lazy_record() {
		// a lazy answer is read as it is pulled, and an owned one keeps no
		// item it has passed: the walker's re-run takes it unread from the log
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// ── a walker-iterated [?for]'s impure yield (cx-examples#302) ────────────
//
// sql-roundtrips' INSERT loop is `[?for [in $i …] [yield [$sql-exec …]]]` in an
// impure def: the walker iterates it (the hosted compiled walk takes pure
// bodies only), so each item's yield was walked. An item's yield expression
// that calls an impure native now runs compiled, one run per item, its free
// names read from the loop's frame as a hosted run reads them; the run logs
// its calls as a [?fn] body's does, and a bail re-runs that item's yield on the
// walker with the log armed. A run logs one item's calls only.

struct CompiledYield {
	// held: the expression, so the storage the key names lives as long as the
	// entry (a freed expression's array could otherwise come back as another's key)
	held []cx.ProgramNode
	ds   &Scope = unsafe { nil }
	cd   &CompiledDef = unsafe { nil }
}

__global (
	g_compiled_yields map[voidptr]CompiledYield
	// g_compiled_yield_locked: the lookups that took compiled_yield_mu (a test's count)
	g_compiled_yield_locked u64
)

const compiled_yield_mu = sync.new_mutex()

// yield_key is the yield expression's own storage — a call's argument array, a
// directive's slot array, a [?element]'s item array — which the program tree holds for as long as the
// expression exists (compiled_lambda_for keys a [?fn] the same way); the node's own
// address when the array is empty (an empty list has no storage of its own); nil for
// an expression with none, which keeps the walker.
fn yield_key(expr cx.ProgramNode) voidptr {
	return match expr {
		cx.ProgramCall { expr.storage_key() }
		cx.ProgramDirective { expr.storage_key() }
		cx.ProgramLiteral { if yield_literal(expr) { expr.storage_key() } else { unsafe { nil } } }
		else { unsafe { nil } }
	}
}

// yield_literal: a yield that is a [?element 'name' …] literal with items — the
// record an audit loop yields, its 'at' the formatted clock
// (https://github.com/cx-home/cx-core-code/issues/471): compiled when its plan
// takes it (compiled_yield_of), every other literal the walker's
@[inline]
fn yield_literal(l cx.ProgramLiteral) bool {
	return l.kind == .cx_element && l.name() == '' && l.items().len > 0 && !pel_comp_off
		&& l.name_expr() != none
}

fn C.cx_cy_gen_now() u64
fn C.cx_cy_gen_bump()
fn C.cx_cy_hit(key voidptr, ds voidptr, gen u64) int
fn C.cx_cy_cd() voidptr
fn C.cx_cy_put(key voidptr, ds voidptr, cd voidptr, gen u64)

// cn_reads_clock: a call in N, of a def resolved in DS, that only forwards to a
// clock read (fwd_clock_body)
fn cn_reads_clock(n &CN, ds &Scope, depth int) bool {
	if isnil(n) || depth > 64 {
		return false
	}
	if n.k == .call_d && n.kids.len == 0 && n.c.keys.len == 0 {
		clp := call_d_resolve(n, ds)
		if !isnil(clp) && clp.declared_impure && !clp.has_effects
			&& clp.fwd_native() in time_clock_prims {
			return true
		}
	}
	for k in n.kids {
		if cn_reads_clock(k, ds, depth + 1) {
			return true
		}
	}
	for k in n.c.pkids {
		if cn_reads_clock(k, ds, depth + 1) {
			return true
		}
	}
	return cn_reads_clock(n.c.fbody, ds, depth + 1) || cn_reads_clock(n.c.alt, ds, depth + 1)
}

// compiled_yield_of answers the effectful compiled body of a yield expression;
// nil for one that does not compile or calls no impure native (it keeps the
// walker's evaluation, as before). A thread answers the yield it looked up last
// from its own slot while the shared cache is the one it read it from (the same
// generation): a `[par]` worker runs one yield on every item, and the lookup
// under compiled_yield_mu on each was where k workers queued (cx-private#1923:
// a quarter of sql-roundtrips' samples at k = 8). A miss, an insert and a reset
// go through the lock; an insert or a reset moves the generation, so no slot
// answers a body the shared cache no longer holds.
fn compiled_yield_of(key voidptr, expr cx.ProgramNode, ds &Scope) &CompiledDef {
	if C.cx_cy_hit(key, voidptr(ds), C.cx_cy_gen_now()) != 0 {
		return unsafe { &CompiledDef(C.cx_cy_cd()) }
	}
	compiled_yield_mu.lock()
	g_compiled_yield_locked++
	if e := g_compiled_yields[key] {
		if e.ds == ds {
			C.cx_cy_put(key, voidptr(ds), voidptr(e.cd), C.cx_cy_gen_now())
			compiled_yield_mu.unlock()
			return e.cd
		}
	}
	compiled_yield_mu.unlock()
	mut cd := compile_def_e([]string{}, []ParamSpec{}, expr, ds, true)
	if !isnil(cd) && !cd.effectful && cn_reads_clock(cd.root, ds, 0) {
		// the clock read by the time module's own name, [$time:now]: a def that
		// forwards to the native, made and logged as the native's call is
		// (exec_call_fwd_e)
		cd.effectful = true
	}
	if !isnil(cd) && !cd.effectful {
		cd = unsafe { nil }
	}
	if !isnil(cd) && expr is cx.ProgramLiteral && (cd.root.k != .wlit || cd.root.c.pkids.len == 0) {
		// a literal whose expressions are not all nodes of the tree is a walker
		// hole: the walker's own evaluation, as before
		cd = unsafe { nil }
	}
	compiled_yield_mu.lock()
	C.cx_cy_gen_bump()
	if g_compiled_yields.len > 4096 {
		g_compiled_yields.clear()
	}
	g_compiled_yields[key] = CompiledYield{
		held: [expr]
		ds:   unsafe { ds }
		cd:   cd
	}
	C.cx_cy_put(key, voidptr(ds), voidptr(cd), C.cx_cy_gen_now())
	compiled_yield_mu.unlock()
	return cd
}

// compiled_yield_locked_lookups answers how many yield lookups took the lock.
fn compiled_yield_locked_lookups() u64 {
	compiled_yield_mu.lock()
	n := g_compiled_yield_locked
	compiled_yield_mu.unlock()
	return n
}

// run_compiled_yield runs one item's yield: none when it may not (another run
// open, a log armed, too many bails) or when it bailed — its log then armed for
// the caller's walker evaluation of the item (eval_yield_leaf).
fn run_compiled_yield(cd &CompiledDef, ds &Scope, mut env MatchEnv) ?cx.Node {
	if (cd.bails > 2 && cd.bails * 16 > cd.runs) || C.cx_crun_guard() != 0
		|| !isnil(eff_replay_held()) || eval_stack_low() {
		return none
	}
	if eff_stats_on {
		g_eff_st_runs++
	}
	if eff_bail_at == 0 {
		if eff_stats_on {
			g_eff_st_bails++
		}
		return none
	}
	aborts0 := C.cx_crun_aborts()
	crun_outer_enter()
	// an item of the walk that set env.ycache, the env the walk made for it (its
	// frame the item's, whose parent is the walk's): what this yield's previous
	// item found unshadowed holds for this one — the walk's frames do not change
	// between its items, and each item's frame binds the same clause names
	mut yc := unsafe { &YieldLoopCache(nil) }
	if !isnil(env.ycache) && !isnil(env.frame) && voidptr(env.frame.parent) == env.ycache.outer {
		yc = env.ycache
		if yc.rec_cd == voidptr(cd) && !yc.rec_busy {
			return run_yield_kept(cd, ds, aborts0, unsafe { nil }, mut yc, mut env)
		}
	}
	if g_kernel_probe {
		g_eff_yrecs++
	}
	mut r := CRun{
		ds:     unsafe { ds }
		cd:     unsafe { cd }
		hosted: true
		kcd:    unsafe { cd }
		// a free name in a slot under 64 is read once per run through fmask
		fset:   if cd.nfree > 0 && cd.nslots > 64 { []bool{len: cd.nslots} } else { crun_no_bools }
		eff_ok: true
		eab0:   aborts0
		yc:     yc
	}
	// the run's call log back to the def when the run is over (cx-core-code#443)
	defer {
		r.eff_log_give()
	}
	ab := unsafe { C.alloca(usize(crun_eff_args_max) * sizeof(cx.Node)) }
	crun_abuf_set(mut r, ab)
	if cd.nslots <= compiled_stack_slots_max {
		// the item's slots live in this C frame, as run_compiled_y's do: a
		// heap array per item (nothing keeps r.slots past the run)
		nb := usize(cd.nslots) * sizeof(cx.Node)
		p := unsafe { C.alloca(if nb == 0 { usize(sizeof(cx.Node)) } else { nb }) }
		unsafe {
			vmemset(p, 0, int(nb))
		}
		r.slots = frame_nodes(p, cd.nslots)
	} else {
		r.slots = []cx.Node{len: cd.nslots}
	}
	if !isnil(yc) && yc.cd == voidptr(cd) && yc.filled {
		r.cache_load(yc)
		if eff_stats_on {
			g_eff_yc_loads++
		}
	}
	v, ctl := r.yield_exec(cd, aborts0, mut env)
	if ctl != .val {
		return r.yield_bailed()
	}
	if !isnil(yc) {
		unsafe {
			mut m := yc
			m.cd = voidptr(cd)
			r.cache_store(mut m)
		}
	}
	return v
}

// yield_exec runs an effectful yield's body in this run, its guards passed and
// the compiled run open (crun_outer_enter), and closes it
@[inline]
fn (mut r CRun) yield_exec(cd &CompiledDef, aborts0 u64, mut env MatchEnv) (cx.Node, CCtl) {
	// an effectful run is open (Rule G, https://github.com/cx-home/cx-core-code/issues/433)
	C.cx_eff_open_enter()
	v, ctl0 := r.exec(cd.root, mut env)
	C.cx_eff_open_leave()
	C.cx_crun_leave()
	mut ctl := ctl0
	if C.cx_crun_aborts() != aborts0 {
		ctl = .bail
		r.has_rerr = false
	}
	unsafe {
		mut m := &CompiledDef(cd)
		if ctl != .val {
			m.bails++
		} else if m.runs < compiled_runs_cap {
			m.runs++
			g_compiled_def_runs++
		}
	}
	return v, ctl
}

// yield_bailed is what a yield's run that did not answer leaves its caller: a
// resource refusal as the item's answer, else none, the calls it made armed for
// the walker's evaluation of the item
fn (mut r CRun) yield_bailed() ?cx.Node {
	if eff_stats_on {
		g_eff_st_bails++
	}
	if r.has_rerr {
		return r.rerr
	}
	if r.ne > 0 {
		eff_replay_arm(r.eff_log())
	}
	return none
}

// ── one run record a walk (https://github.com/cx-home/cx-core-code/issues/443,
// DESIGN-443 S2) ──
//
// Every item of a walk made its run's record afresh: the fields set one by one,
// the record copied, its slots and argument slots taken and zeroed, the checks
// copied in from the walk's cache and back out — 64 of an item's 225 samples.
// The walk now keeps the record, with its slots and argument slots, in its own C
// frame (yield_walk_cd, YieldLoopCache.rec), and an item resets what a run
// changes (yield_rec_reset). What one item found unshadowed and the free names
// it read from the walk's frames stay in the record. A run still logs one item's
// calls; a run that bails drops the record, and the next item makes it afresh.

// yield_walk_cd answers the effectful compiled yield every item of a walk will
// run in the env the walk makes for it, nil when there is none: the clauses from
// FROM on must bind nothing (a further generator or binding gives the yield an
// env of its own, and a generator its own walk).
fn yield_walk_cd(clauses []cx.ProgramForClause, from int, spec YieldSpec, env &MatchEnv) &CompiledDef {
	if spec.pivot || spec.form == .map || compiled_defs_off || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) || C.cx_crun_guard() != 0 {
		return unsafe { nil }
	}
	for i in from .. clauses.len {
		if clauses[i].kind in [.generator, .binding] {
			return unsafe { nil }
		}
	}
	key := yield_key(spec.expr)
	yds := if !isnil(env.cur_defining_scope) { env.cur_defining_scope } else { env.scope }
	if isnil(key) || isnil(yds) {
		return unsafe { nil }
	}
	cd := compiled_yield_of(key, spec.expr, yds)
	// slots past the stack's bound are a heap array per run, as before
	if isnil(cd) || cd.nslots > compiled_stack_slots_max {
		return unsafe { nil }
	}
	return cd
}

// yield_rec_bytes: a walk's kept record, its slots and its argument slots
@[inline]
fn yield_rec_bytes(cd &CompiledDef) usize {
	return sizeof(CRun) + usize(cd.nslots + crun_eff_args_max) * sizeof(cx.Node)
}

// rec_set gives the walk's cache its record's memory: P, yield_rec_bytes(cd) of
// the walk's C frame, zeroed here so a collection before the first item reads
// nothing stale in it
@[inline]
fn (mut c YieldLoopCache) rec_set(cd &CompiledDef, p voidptr) {
	unsafe {
		vmemset(p, 0, int(yield_rec_bytes(cd)))
	}
	c.rec = p
	c.rec_cd = voidptr(cd)
}

// run_yield_kept is run_compiled_yield in the record the walk keeps; ITEM, when
// not nil, is the walk's item, put in the slot the yield reads it from (yc.islot)
fn run_yield_kept(cd &CompiledDef, ds &Scope, aborts0 u64, item &cx.Node, mut yc YieldLoopCache, mut env MatchEnv) ?cx.Node {
	mut r := unsafe { &CRun(yc.rec) }
	if yc.rec_live && voidptr(r.ds) == voidptr(ds) {
		r.yield_rec_reset(aborts0)
		if !isnil(item) && yc.islot > 0 {
			s := yc.islot - 1
			unsafe {
				vmemcpy(&cx.Node(r.slots.data) + s, item, int(sizeof(cx.Node)))
			}
			r.fmask |= u64(1) << u64(s)
		}
		if eff_stats_on {
			g_eff_yc_loads++
		}
	} else {
		yield_rec_build(cd, ds, aborts0, mut yc)
	}
	// live again only when this run answers; busy while it runs, so a yield that
	// met this cache from inside the run makes a record of its own
	yc.rec_live = false
	yc.rec_busy = true
	v, ctl := r.yield_exec(cd, aborts0, mut env)
	yc.rec_busy = false
	if ctl != .val {
		res := r.yield_bailed()
		r.eff_log_give()
		return res
	}
	if !isnil(r.elog) {
		r.eff_log_give()
	}
	if !yc.filled {
		// for the record made after a bail
		yc.cd = voidptr(cd)
		r.cache_store(mut yc)
	}
	yc.rec_live = true
	yc.ran = true
	return v
}

// yield_rec_build makes the walk's record afresh, at its first item and after a bail
@[noinline]
fn yield_rec_build(cd &CompiledDef, ds &Scope, aborts0 u64, mut yc YieldLoopCache) {
	if g_kernel_probe {
		g_eff_yrecs++
	}
	n := cd.nslots
	unsafe {
		mut r := &CRun(yc.rec)
		*r = CRun{
			ds:     ds
			cd:     cd
			hosted: true
			kcd:    cd
			eff_ok: true
			eab0:   aborts0
			yc:     yc
		}
		p := &cx.Node(voidptr(&u8(yc.rec) + sizeof(CRun)))
		vmemset(p, 0, n * int(sizeof(cx.Node)))
		r.slots = frame_nodes(p, n)
		crun_abuf_set(mut r, voidptr(p + n))
		if yc.filled && yc.cd == voidptr(cd) {
			r.cache_load(yc)
			if eff_stats_on {
				g_eff_yc_loads++
			}
		}
	}
}

// crun_zero clears the record's bytes from A up to B (fields in declaration
// order). A byte fill, as Frame.reset's: a store of nothing makes no reference,
// so the collector's barrier has nothing to record.
@[inline]
fn crun_zero(a voidptr, b voidptr) {
	unsafe {
		vmemset(a, 0, int(usize(b) - usize(a)))
	}
}

// yield_rec_reset makes the kept record what a fresh one is after cache_load, for
// the next item: every field but the run's own (ds, cd, kcd, hosted, eff_ok, yc,
// the two slot arrays) and what holds for every item of the walk — the call sites
// found unshadowed (bok, dok, eok, cok) and the free names read from outside the
// item's frame (fs, fv). yield_rec_reset_test holds each field of CRun to this.
fn (mut r CRun) yield_rec_reset(aborts0 u64) {
	unsafe {
		// cnt .. own_seq_rec, frec
		crun_zero(&r.cnt, &r.conts)
		if r.conts.cap != 0 {
			vmemcpy(&r.conts, &crun_no_nodes, int(sizeof(r.conts)))
		}
		// cap, for_done, rerr, has_rerr
		crun_zero(&r.cap, &r.binds)
		if r.binds.cap != 0 {
			vmemcpy(&r.binds, &crun_no_binds, int(sizeof(r.binds)))
		}
		r.eab0 = aborts0
		// e0 .. plan_src: the log's first call and its count, the runs nested in
		// this one, the captured value, the text buffers, elog, the plan
		crun_zero(&r.e0, &r.fset)
		vmemcpy(&r.e0.args, &crun_no_nodes, int(sizeof(r.e0.args)))
		if r.fset.cap != 0 {
			vmemcpy(&r.fset, &crun_no_bools, int(sizeof(r.fset)))
		}
		if r.fbufs.cap != 0 {
			vmemcpy(&r.fbufs, &crun_no_bufs, int(sizeof(r.fbufs)))
		}
		// fdepth, bcol
		crun_zero(&r.fdepth, &r.cd)
		if r.targs.cap != 0 {
			vmemcpy(&r.targs, &crun_no_nodes, int(sizeof(r.targs)))
		}
		r.tbool = false
		r.nsok = 0
		// the argument slots the item took, and every slot but the walk's free names
		used := if r.aused < r.abuf.len { r.aused } else { r.abuf.len }
		vmemset(r.abuf.data, 0, used * int(sizeof(cx.Node)))
		r.aused = 0
		vmemset(r.slots.data, 0, r.slots.len * int(sizeof(cx.Node)))
		mut fm := u64(0)
		mut sp := &cx.Node(r.slots.data)
		for k in 0 .. r.nf {
			s := r.fs[k]
			vmemcpy(sp + s, &r.fv[k], int(sizeof(cx.Node)))
			fm |= u64(1) << u64(s)
		}
		r.fmask = fm
		// discard .. sum_n
		crun_zero(&r.discard, voidptr(&u8(voidptr(r)) + sizeof(CRun)))
	}
}

// cache_load starts a run from what the previous run its cache serves
// found (YieldLoopCache): the unshadowed call sites and the free names' values
fn (mut r CRun) cache_load(c &YieldLoopCache) {
	r.bok = c.bok
	r.dok = c.dok
	r.ndok = c.ndok
	r.eok = c.eok
	r.neok = c.neok
	r.cok = c.cok
	r.ncok = c.ncok
	for k in 0 .. c.nf {
		s := c.fs[k]
		if s < r.slots.len && s < 64 {
			r.slots[s] = c.fv[k]
			r.fmask |= u64(1) << u64(s)
			r.fs[r.nf] = s
			r.fv[r.nf] = c.fv[k]
			r.nf++
		}
	}
}

// cache_store keeps what a run that answered found, for the next run the
// cache serves
fn (r &CRun) cache_store(mut c YieldLoopCache) {
	c.bok = r.bok
	c.dok = r.dok
	c.ndok = r.ndok
	c.eok = r.eok
	c.neok = r.neok
	c.cok = r.cok
	c.ncok = r.ncok
	c.fs = r.fs
	c.fv = r.fv
	c.nf = r.nf
	c.filled = true
}

// YieldLoopCache is what the items of one bounded range walk
// (for_bounded_range_walk) or one walk over a list (run_for_clauses,
// cx-core-code#412) share for an effectful yield (cx-examples#302): the
// builtin, def and call_e call sites its run found unshadowed (bok, dok,
// eok) and the free names it read from outside the item's frame (fs, fv). An
// item ran its yield as one run, so each item walked the frames again for
// `sql-exec`, `key-of` and `$db`; the walk's own frames hold still for the
// whole walk, and every item's frame binds the same clause names, so what one
// item found holds for the next. outer: the walk's frame, the parent of each
// item's; cd: the compiled yield the checks are for. A [?reduce] over a range
// keeps one for its step's calls the same way (env.lcache): the closure, its
// capture and its scope hold still for the whole fold.
struct YieldLoopCache {
mut:
	outer voidptr
	cd    voidptr
	bok   u64
	dok   [4]voidptr
	ndok  int
	eok   [4]voidptr
	neok  int
	// fs / fv / nf: the free names (by slot) the yield read from the walk's own
	// frames or the scope, and their values — an item's own binding is never one
	cok   [4]voidptr
	ncok  int
	fs [4]int
	fv [4]cx.Node
	nf int
	// lambda / cap: the cache serves a fold's step (eval_reduce_directive),
	// the closure whose capture is cap — every free name it reads is the
	// capture's or the scope's; filled: a run has stored into it
	lambda bool
	cap    voidptr
	filled bool
	// rec: the run record the walk keeps for its items (run_yield_kept), in the
	// walk's C frame; rec_cd the yield it is for; rec_live: the last item's run
	// answered in it; rec_busy: an item is running in it
	rec      voidptr
	rec_cd   voidptr
	rec_live bool
	rec_busy bool
	// ran: an item's run answered in rec since the walk cleared it
	// (for_items_one_frame)
	ran bool
	// islot: 1 + the slot the yield reads the first name of the item's frame in,
	// 0 until an item's run read it (for_items_steady)
	islot int
}

// eval_yield_effectful evaluates a plain yield: compiled when its expression is
// an effectful body, else (and after a bail, with the log armed) the walker's.
fn eval_yield_effectful(expr cx.ProgramNode, mut env MatchEnv) !cx.Node {
	if compiled_defs_off || !isnil(env.eval_budget) || (!isnil(env.state) && env.state.strict) {
		return eval_node(expr, mut env)!
	}
	key := yield_key(expr)
	yds := if !isnil(env.cur_defining_scope) { env.cur_defining_scope } else { env.scope }
	if isnil(key) || isnil(yds) {
		return eval_node(expr, mut env)!
	}
	cd := compiled_yield_of(key, expr, yds)
	if isnil(cd) {
		return eval_node(expr, mut env)!
	}
	held0 := eff_replay_held()
	if v := run_compiled_yield(cd, yds, mut env) {
		return v
	}
	return eval_yield_unanswered(expr, held0, mut env)!
}

// eval_yield_unanswered is the walker's evaluation of a yield whose compiled run
// answered none: the calls that run made answer from its log, when it armed one
// (HELD0: the log armed before it)
fn eval_yield_unanswered(expr cx.ProgramNode, held0 voidptr, mut env MatchEnv) !cx.Node {
	held := eff_replay_held()
	if isnil(held) || held == held0 {
		return eval_node(expr, mut env)!
	}
	if eff_stats_on {
		g_eff_st_replayed++
	}
	res := eval_node(expr, mut env) or {
		eff_replay_done(held)
		return err
	}
	eff_replay_done(held)
	return res
}

// ── an effect made through a closure value (cx-core-code#308: fasta's lines) ──
//
// fasta's fold hands each line to a step it was given — `[\$step \$acc \$line]`,
// the step a [?fn] that writes the line through an io handle verb's forwarder
// (`[\$io:write-string \$out \$line]`). The forwarder is an impure def, so the
// step's compiled body bailed at it, the fold's own step bailed at the step, and
// every line ran on the walker (42,000 instructions a line beside the draws).
// With native code off both now run compiled: the forwarder's call is made and
// logged as a call_e is (exec_call_fwd_e, under the name of the native it
// forwards to — the name the walker's re-run reaches, forward_native_call), and
// the step's body runs inside the fold step's run (exec_call_l_eff), its calls
// in that run's log. A plain run that meets either is marked effectful
// (eff_want) and bails before anything is done; its next call starts as an
// effectful run, where the rules above hold: only a caller that re-runs a bail
// with the log starts one, with no other run open.

// eff_log_max: the calls one run logs through these two paths; past it the next
// one bails before acting (a fold inside the run would otherwise keep every
// line it wrote until the run ends)
const eff_log_max = 256

__global (
	// g_eff_nested: the closure-value calls made inside an effectful run
	// (exec_call_l_eff answered), counted under g_kernel_probe (a test's count)
	g_eff_nested u64
	// g_eff_yrecs: the run records made for effectful yields (one a walk,
	// https://github.com/cx-home/cx-core-code/issues/443), counted the same way
	g_eff_yrecs u64
	// g_for_item_frames: the item frames list walks took (run_for_clauses),
	// counted the same way
	g_for_item_frames u64
	// g_for_steady: the items a list walk ran without re-entering its clauses
	// (for_items_steady, https://github.com/cx-home/cx-core-code/issues/451),
	// counted the same way
	g_for_steady u64
)

// eff_want marks this run's body effectful: a [?fn]'s body only (a named def
// keeps the walker — its fold would be one run logging every line)
fn (mut r CRun) eff_want() {
	if r.hosted || isnil(r.cd) || r.cd.sname != '' || r.cd.impure || r.cd.bind || !isnil(r.eup) {
		return
	}
	unsafe {
		mut m := &CompiledDef(r.cd)
		m.effectful = true
	}
}

// eff_root: the run whose log a bail arms (the outermost of exec_call_l_eff's chain)
@[inline]
fn (mut r CRun) eff_root() &CRun {
	mut t := unsafe { &CRun(r) }
	for !isnil(t.eup) {
		t = t.eup
	}
	return t
}

// eff_push logs one call this run made; the arguments are copied (a def call's
// may sit in a C frame that ends before the run does)
fn (mut r CRun) eff_push(name string, args []cx.Node, res cx.Node) {
	r.eff_push_e(EffEntry{
		name: name
		args: args
		res:  res
	})
}

fn (mut r CRun) eff_push_e(e0 EffEntry) {
	mut cp := []cx.Node{cap: e0.args.len}
	for a in e0.args {
		cp << a
	}
	e := EffEntry{
		...e0
		args: cp
	}
	if r.ne == 0 {
		r.e0 = e
	} else {
		if isnil(r.elog) {
			r.elog = eff_log_take(r.cd)
		}
		r.elog.entries << e
	}
	r.ne++
	r.nap++
}

// exec_call_fwd_e makes the call of an io handle verb's forwarder (an impure
// def whose body is its native's call: forward_io_verbs) or a clock read's
// (`[$time:now]`, forward_clock_call;
// https://github.com/cx-home/cx-core-code/issues/471) in an effectful run
// and logs it under the native's name. The forwarder's own conditions hold
// first (fwd_fast_ok, as the walker's fast path asks them), with this run's
// guard lifted as exec_call_e lifts it; a native that declines, an err answer
// and a lazy answer bail.
fn (mut r CRun) exec_call_fwd_e(n &CN, clp &Closure, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	name := clp.fwd_native()
	clock := name in time_clock_prims
	if name == '' || (!clock && name !in forward_io_verbs) || !builtin_is_impure(name) {
		return cx.Node{}, CCtl.bail
	}
	if !r.eff_ok {
		r.eff_want()
		return cx.Node{}, CCtl.bail
	}
	mut root := r.eff_root()
	if root.ne >= eff_log_max || r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	pl, pc := eval_pos_snapshot()
	if !isnil(r.cd) && n.span_id > 0 && n.span_id < r.cd.spans.len {
		sp := r.cd.spans[n.span_id]
		if sp.line > 0 && !sp.foreign {
			unsafe {
				mut slot := &cx_eval_pos
				slot.line = sp.line
				slot.col = sp.col
				slot.file = sp.file
			}
		}
	}
	g := C.cx_crun_guard()
	C.cx_crun_set_guard(0)
	eo := C.cx_eff_open()
	C.cx_eff_open_set(0)
	if !fwd_fast_ok(clp, args, crun_no_labels, mut env) {
		C.cx_crun_set_guard(g)
		C.cx_eff_open_set(eo)
		eval_pos_leave(pl, pc)
		return cx.Node{}, CCtl.bail
	}
	ans := if clock { forward_clock_call(name, args) } else { forward_io_call(name, args) }
	res := ans or {
		C.cx_crun_set_guard(g)
		C.cx_eff_open_set(eo)
		eval_pos_leave(pl, pc)
		return cx.Node{}, CCtl.bail
	}
	C.cx_crun_set_guard(g)
	C.cx_eff_open_set(eo)
	eval_pos_leave(pl, pc)
	root.eff_push(name, args, res)
	if eff_bail_due(root.nap) {
		return cx.Node{}, CCtl.bail
	}
	if res.is_element() && is_err_value(res) {
		return cx.Node{}, CCtl.bail
	}
	if res.is_iterator_node() || res.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// exec_call_d_eff makes the call of an impure def CLP that call_d_closure
// refused in an effectful run (https://github.com/cx-home/cx-core-code/issues/413
// DESIGN-413 step B). B1: a tree_eff def called positionally runs inside this
// run (eff_nested), its calls in the outermost run's log. B2: any other — a
// command, an idempotent or memo def, a [?do] tail, a named or defaulted
// binding, a tree that did not qualify — is made through the walker's own
// entry (invoke_closure_l), this run's guard lifted for it alone as
// exec_call_e lifts it, and logged as ONE call: the def, its arguments, its
// answer. The walker's re-run answers that call from the log without running
// the def (eff_replay_def). An argument that is lazy bails before the call
// (rule 6b: the replay's comparison would pull it).
fn (mut r CRun) exec_call_d_eff(n &CN, clp &Closure, args []cx.Node, labels []string, mut env MatchEnv) (cx.Node, CCtl) {
	mut root := r.eff_root()
	if root.ne >= eff_log_max || eval_stack_low() || !isnil(env.eval_budget) || r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	for a in args {
		if a.is_iterator_node() || a.is_lazy_record() || (a.is_element() && is_err_value(a)) {
			return cx.Node{}, CCtl.bail
		}
	}
	// the call is a walked call env:stack names (cx-core-code#186), as the
	// walker's call site pushes it (eval_call_dispatch): a lazy frame on this
	// C frame, linked from the thread's pool for both arms below and unlinked
	// on every return (env.cxd env-core186: the stack read one call deep)
	mut fp := unsafe { env.frame_pool }
	mut lf := LazyFrame{
		n:  unsafe { n }
		cd: unsafe { r.cd }
	}
	if !isnil(fp) {
		lf.depth = fp.calls.len
		lf.up = fp.lazy
		fp.lazy = unsafe { &lf }
	}
	defer {
		if !isnil(fp) {
			fp.lazy = lf.up
		}
	}
	cd := clp.compiled()
	if labels.len == 0 && !isnil(cd) && !isnil(cd.root) && cd.tree_eff && !cd.cmd && !cd.bind
		&& args.len == cd.nparam && !(cd.typed && !isnil(env.state) && env.state.strict)
		&& !(!isnil(env.state) && env.state.strict && clp.returns_type != '')
		&& !(cd.bails > 2 && cd.bails * 16 > cd.runs) {
		g_eff_tree_runs++
		return r.eff_nested(clp, cd, args, mut env)
	}
	pl, pc := eval_pos_snapshot()
	// a call of another def in a tail position that the walker trampolines
	// (tco_tail_shape) is made after the caller's frame is left: an err
	// it answers carries the caller's call position there, not this call's
	// (impure_def_replay_equal_test FWR / FWT;
	// https://github.com/cx-home/cx-core-code/issues/413)
	if !isnil(r.cd) && n.span_id > 0 && n.span_id < r.cd.spans.len
		&& !(n.tail_other && tco_tail_shape(clp)) {
		sp := r.cd.spans[n.span_id]
		if sp.line > 0 && !sp.foreign {
			unsafe {
				mut slot := &cx_eval_pos
				slot.line = sp.line
				slot.col = sp.col
				slot.file = sp.file
			}
		}
	}
	g := C.cx_crun_guard()
	C.cx_crun_set_guard(0)
	eo := C.cx_eff_open()
	C.cx_eff_open_set(0)
	mut raised := ''
	mut res := cx.Node{}
	mut hargs := unsafe { args } // the caller's arguments: eff_push_e copies them
	mut asked := false
	// a native-first def (ring2_first_register) is answered by its native here,
	// before the def's entry (invoke_closure_l -> invoke_closure_lx), with the
	// guard and the open-effect count lifted as for that entry; a `null`
	// answer is marked so the def's own path below runs the body without
	// asking again, and a none takes that path unchanged
	// (https://github.com/cx-home/cx-core-code/issues/474 S4b). The log entry
	// is the def's either way; eff_push_e copies the arguments itself, so the
	// copy below is made on the def's own path only.
	if labels.len == 0 && g_ring2_first.len > 0 && clp.fwd_native() == '' {
		nf := clp.native_first()
		if !isnil(nf) {
			if nr := native_first_call(clp, nf, args, labels, true, mut env) {
				res = nr
				asked = true
				if g_nfirst_probe {
					g_nfirst_site[2]++
				}
			}
		}
	}
	if !asked {
		hargs = args.clone()
		res = invoke_closure_l(*clp, hargs, labels, mut env) or {
			raised = err.msg()
			cx.Node{}
		}
	}
	C.cx_crun_set_guard(g)
	C.cx_eff_open_set(eo)
	eval_pos_leave(pl, pc)
	// a forwarder's entry carries its native's name: the walker's re-run may
	// reach it through the forward fast path, which asks the log by that name
	// with the same arguments (eff_replay_answer), or through
	// invoke_closure_lx (eff_replay_def, by the def)
	fwn := clp.fwd_native()
	root.eff_push_e(EffEntry{
		name:  if fwn != '' { fwn } else { 'def' }
		args:  hargs
		res:   res
		cl:    closure_key(clp)
		lab:   eff_labels_key(labels)
		raise: if raised == '' { '' } else { raised }
	})
	if raised != '' || eff_bail_due(root.nap) {
		return cx.Node{}, CCtl.bail
	}
	if res.is_element() && is_err_value(res) {
		return cx.Node{}, CCtl.bail
	}
	if res.is_iterator_node() || res.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	return res, CCtl.val
}

// LazyFrame is an impure def call an effectful run is making (exec_call_d_eff),
// read by env:stack as a walked call (call_stack_value): its name and call
// site come from the run's node, read only when the stack is
struct LazyFrame {
mut:
	n  &CN          = unsafe { nil }
	cd &CompiledDef = unsafe { nil }
	// depth: the walked calls below it (FramePool.calls.len when it was made)
	depth int
	up    &LazyFrame = unsafe { nil }
}

// lazy_frame_site: a lazy frame's call, as a CallSite
fn lazy_frame_site(lf &LazyFrame) CallSite {
	if !isnil(lf.cd) && lf.n.span_id > 0 && lf.n.span_id < lf.cd.spans.len {
		sp := lf.cd.spans[lf.n.span_id]
		if !sp.foreign {
			return CallSite{
				name: lf.n.name
				line: sp.line
				col:  sp.col
			}
		}
	}
	return CallSite{
		name: lf.n.name
	}
}

// eff_labels_key: a call's labels as one string; a positional call is ''
// whether its labels are none (the run's) or one empty label an argument (the
// walker's)
fn eff_labels_key(labels []string) string {
	if labels.all(it == '') {
		return ''
	}
	return labels.join('\x01')
}

// closure_key: what names one def across copies of its closure value — its
// body's storage, which a lazy def's copies share once it is forced (a copy
// may carry the lazy record and another the forced body; the walker's re-run
// and the run reach the def through either), else its lazy record
fn closure_key(c &Closure) voidptr {
	b := c.body()
	if b.len > 0 {
		return b.data
	}
	return voidptr(c.lazy)
}

// eff_replay_def answers the walker's re-run reaching an impure def's call
// while a log is armed: 1 with the logged answer when the next logged call is
// this def's (the run made it through the walker's entry, B2) with the same
// labels and equal arguments, 2 with the text of the raise it logged; 0 for
// any other entry — the def runs on the walker and its own calls answer from
// the log or are refused there, before they act. A def entry that is not this
// call's is no refusal at the def: the run may have made this call inside
// itself (B1, eff_nested), its body's calls logged one by one — and a def
// entry among them (a forwarder's, a callee's B2 call) is a call of that body
// (https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7602729900:
// `least` calling `ns` three times, ns's `prof:now-cpu-ns` a logged def
// entry, refused the walker's first `ns` call as another def's)
fn eff_replay_def(c &Closure, args []cx.Node, labels []string) (cx.Node, int, string) {
	p := C.cx_eff_replay_get()
	if isnil(p) {
		return cx.Node{}, 0, ''
	}
	mut l := unsafe { &EffLog(p) }
	if l.poisoned {
		return mk_err('cx-err:CXER0001', eff_poisoned_msg), 1, ''
	}
	if l.pos >= l.entries.len {
		eff_replay_clear()
		return cx.Node{}, 0, ''
	}
	e := l.entries[l.pos]
	if isnil(e.cl) {
		return cx.Node{}, 0, ''
	}
	if eff_refuse_at > 0 && l.pos + 1 == eff_refuse_at {
		return eff_poison(mut l, 'internal: CX_EFF_REFUSE_AT=${eff_refuse_at} refused a def call (compiled_effects.v)'), 1, ''
	}
	if e.cl != closure_key(c) || e.lab != eff_labels_key(labels) || !eff_args_same(args, e.args) {
		return cx.Node{}, 0, ''
	}
	l.pos++
	if l.pos >= l.entries.len {
		eff_replay_clear()
	}
	if e.raise != '' {
		return cx.Node{}, 2, e.raise
	}
	return e.res, 1, ''
}

// exec_call_l_eff runs a closure value's effectful compiled body inside this
// effectful run (exec_call_l found the value a plain [?fn] closure): a run of
// its own over the closure's scope and capture, eff_ok, its calls logged in the
// outermost run's log (eup) — a bail here or later in the caller arms that log,
// and the walker's re-run answers every call made so far from it.
fn (mut r CRun) exec_call_l_eff(cl &Closure, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	cd := cl.compiled()
	if isnil(cd) || isnil(cd.root) || args.len != cd.nparam || cd.impure || cd.bind
		|| (cd.typed && !isnil(env.state) && env.state.strict)
		|| (cd.bails > 2 && cd.bails * 16 > cd.runs) || eval_stack_low() || r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	return r.eff_nested(cl, cd, args, mut env)
}

// eff_nested runs CD (CL's compiled body) inside this effectful run: a run of
// its own over the closure's scope and capture, eff_ok, its calls logged in
// the outermost run's log (eup)
fn (mut r CRun) eff_nested(cl &Closure, cd &CompiledDef, args []cx.Node, mut env MatchEnv) (cx.Node, CCtl) {
	capm := cl.captured_ptr()
	mut c := CRun{
		ds:     cl.defining_scope
		cap:    if isnil(capm) || capm.len == 0 { unsafe { nil } } else { unsafe { capm } }
		cd:     unsafe { cd }
		eff_ok: true
		eup:    unsafe { &CRun(r) }
	}
	if cd.nslots <= compiled_stack_slots_max {
		nb := usize(cd.nslots) * sizeof(cx.Node)
		p := unsafe { C.alloca(if nb == 0 { usize(sizeof(cx.Node)) } else { nb }) }
		unsafe {
			vmemset(p, 0, int(nb))
		}
		c.slots = frame_nodes(p, cd.nslots)
	} else {
		c.slots = []cx.Node{len: cd.nslots}
	}
	crun_args_in(mut c, cd, args)
	aborts0 := C.cx_crun_aborts()
	C.cx_crun_enter()
	C.cx_call_depth_enter()
	v, ctl := c.exec(cd.root, mut env)
	C.cx_call_depth_leave()
	C.cx_crun_leave()
	if ctl != .val || C.cx_crun_aborts() != aborts0 {
		if c.has_rerr {
			r.rerr = c.rerr
			r.has_rerr = true
		}
		cd_count(cd, false)
		return cx.Node{}, CCtl.bail
	}
	cd_count(cd, true)
	if v.is_element() && is_err_value(v) {
		if is_resource_refusal_text(err_value_summary(v)) {
			r.rerr = v
			r.has_rerr = true
		}
		return cx.Node{}, CCtl.bail
	}
	if g_kernel_probe {
		g_eff_nested++
	}
	return v, CCtl.val
}

// ── the four policy forms as logged regions (DESIGN-413 R,
// https://github.com/cx-home/cx-core-code/issues/413#issuecomment-7628163667) ──
//
// A [?rate-limit] / [?circuit-breaker] / [?timeout] / [?retry] in a plain impure
// def runs on the tree as one REGION of the run's effect log. The tree runs a
// form's happy path only: its enter action (a token taken, a sample counted, a
// deadline armed — the walker's own phase functions, eval.v), then an OPEN
// entry; the body, its calls logged as any; on a value that is not an err (and
// a deadline not passed) the exit action and the log cut back to ONE CLOSED
// entry holding the value, in one step. Every other path bails: refused at
// enter (before anything acted, nothing logged), an err value, a raise, a
// bail, a fired deadline, retry's attempt 1 failing — the region stays OPEN.
// The walker's re-run asks eff_replay_region at each form: CLOSED answers the
// logged value, nothing walked; OPEN skips the enter action (a timeout's
// scope takes the logged deadline) and walks the body against the log, the
// exit live once. CX_EFF_REGION_NOLOG=1 (a test's mutation) appends no region
// entry: the re-run then refuses at the form (impure_def_replay_equal_test MUT).
const eff_region_nolog = os.getenv('CX_EFF_REGION_NOLOG') == '1'
// CX_EFF_REGION_NOLOG=2 (the second mutation): the entries are logged, but the
// walker's re-run takes an OPEN region as live — the enter action acts again
// (a token taken, a sample counted, the deadline re-armed from the clock)
const eff_region_live_open = os.getenv('CX_EFF_REGION_NOLOG') == '2'

__global (
	// g_eff_regions_closed: CLOSED region entries a walker re-run answered
	g_eff_regions_closed u64
)

// eff_replay_region answers the walker's re-run reaching policy form NAME
// ('?rate-limit' …) with identity IDENT while a log is armed: 0 when the log
// is exhausted (the form acts live), 1 a CLOSED region (the value), 2 an OPEN
// one (res: the timeout's deadline instant; the bool: the tree's run fired
// that deadline before it bailed), 3 a refusal (the next entry is not this
// region: the re-run is poisoned rather than act twice)
fn eff_replay_region(name string, ident []cx.Node) (int, cx.Node, bool) {
	p := C.cx_eff_replay_get()
	if isnil(p) {
		return 0, cx.Node{}, false
	}
	mut l := unsafe { &EffLog(p) }
	if l.poisoned {
		return 3, mk_err('cx-err:CXER0001', eff_poisoned_msg), false
	}
	if l.pos >= l.entries.len {
		eff_replay_clear()
		return 0, cx.Node{}, false
	}
	e := l.entries[l.pos]
	if eff_refuse_at > 0 && l.pos + 1 == eff_refuse_at {
		return 3, eff_poison(mut l, 'internal: CX_EFF_REFUSE_AT=${eff_refuse_at} refused the region `${name}` (compiled_effects.v)'), false
	}
	if e.rg == 0 || e.name != name || !eff_args_same(ident, e.args) {
		return 3, eff_poison(mut l, 'internal: the walker re-run of a compiled body reached the region `${name}` where the run had made `${e.name}` (compiled_effects.v) — refused rather than act twice'), false
	}
	l.pos++
	if l.pos >= l.entries.len {
		eff_replay_clear()
	}
	if e.rg == 2 {
		g_eff_regions_closed++
		return 1, e.res, false
	}
	if eff_region_live_open {
		return 0, cx.Node{}, false
	}
	return 2, e.res, e.lab == 'fired'
}

// eff_region_open appends a region's OPEN entry to the outermost run's log:
// its index there, -1 under CX_EFF_REGION_NOLOG
fn (mut r CRun) eff_region_open(name string, ident []cx.Node, res cx.Node) int {
	if eff_region_nolog {
		return -1
	}
	mut root := r.eff_root()
	idx := root.ne
	root.eff_push_e(EffEntry{
		name: name
		args: ident
		res:  res
		rg:   1
	})
	return idx
}

// eff_region_close cuts the log back to the region's OPEN entry at IDX and
// makes it ONE CLOSED entry holding V (a closed region is one entry, as a
// def's B2 call is)
fn (mut r CRun) eff_region_close(idx int, v cx.Node) {
	if idx < 0 {
		return
	}
	mut root := r.eff_root()
	if idx >= root.ne {
		return
	}
	if idx == 0 {
		root.e0 = EffEntry{
			...root.e0
			res: v
			rg:  2
		}
		if !isnil(root.elog) {
			root.elog.entries.clear()
		}
	} else {
		mut el := root.elog
		el.entries[idx - 1] = EffEntry{
			...el.entries[idx - 1]
			res: v
			rg:  2
		}
		el.entries.trim(idx)
	}
	root.ne = idx + 1
	// the close is an append (CX_EFF_BAIL_AT counts it: a bail right after a
	// close leaves the CLOSED entry last in the log)
	root.nap++
}

// eff_region_fired marks the OPEN timeout region at IDX as fired by the
// tree's run before it bailed: the walker's re-run starts its scope fired
// (it does not fire while the log is armed, timeout_cancel_pending)
fn (mut r CRun) eff_region_fired(idx int) {
	if idx < 0 {
		return
	}
	mut root := r.eff_root()
	if idx >= root.ne {
		return
	}
	if idx == 0 {
		if root.e0.rg == 1 {
			root.e0 = EffEntry{
				...root.e0
				lab: 'fired'
			}
		}
	} else {
		mut el := root.elog
		if el.entries[idx - 1].rg == 1 {
			el.entries[idx - 1] = EffEntry{
				...el.entries[idx - 1]
				lab: 'fired'
			}
		}
	}
}

// region_val: a region node's config slot I evaluated on the tree (an err or
// any control but a value: false — the walker words it)
fn (mut r CRun) region_val(n &CN, i int, mut env MatchEnv) (cx.Node, bool) {
	v, cv := r.exec(n.kids[i], mut env)
	if cv != .val || (v.is_element() && is_err_value(v)) {
		return cx.Node{}, false
	}
	return v, true
}

// region_dur: a DURATION slot's text — a literal's (keys 'D…') or a duration
// scalar's (eval_duration_attr_text's rule)
fn (mut r CRun) region_dur(n &CN, i int, mut env MatchEnv) ?string {
	k := n.c.keys[i]
	if k.starts_with('D') {
		return k[1..]
	}
	if k == 'A' {
		return none
	}
	v, ok := r.region_val(n, i, mut env)
	if !ok || !v.is_scalar_node() || v.scalar_kind() != cx.ScalarType.duration_type {
		return none
	}
	return scalar_to_string(v)
}

// region_key: the form's state key (state_key's rule): name='s value, else the
// directive's line:col (keys past the kids)
fn (mut r CRun) region_key(n &CN, i int, mut env MatchEnv) ?string {
	if n.c.keys[i] == 'A' {
		return n.c.keys[n.kids.len]
	}
	v, ok := r.region_val(n, i, mut env)
	if !ok || !v.is_scalar_node() {
		return none
	}
	return scalar_to_string(v)
}

// exec_region runs a policy form's happy path as one logged region (above)
fn (mut r CRun) exec_region(n &CN, mut env MatchEnv) (cx.Node, CCtl) {
	if !r.eff_ok || isnil(env.state) {
		return cx.Node{}, CCtl.bail
	}
	mut root := r.eff_root()
	if root.ne >= eff_log_max || r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	mut ident := []cx.Node{}
	mut res := cx.Node{}
	mut key := ''
	mut deadline := i64(0)
	mut threshold := 0.0
	mut reset_ns := i64(0)
	mut cbrec := CbStateRecord{}
	match n.name {
		'rate-limit' {
			mv, ok := r.region_val(n, 0, mut env)
			if !ok {
				return cx.Node{}, CCtl.bail
			}
			max_n := scalar_int(mv) or { return cx.Node{}, CCtl.bail }
			pt := r.region_dur(n, 1, mut env) or { return cx.Node{}, CCtl.bail }
			per_ns := duration_to_ns(pt) or { return cx.Node{}, CCtl.bail }
			key = r.region_key(n, 2, mut env) or { return cx.Node{}, CCtl.bail }
			if max_n <= 0 {
				return cx.Node{}, CCtl.bail
			}
			ident = rl_identity(key, max_n, per_ns)
			// refused: bail before acting, nothing written or logged
			// (Rule N: a refusal noted while the form's values ran, too)
			if r.eff_noted() || !rl_enter(key, max_n, per_ns, mut env, false) {
				return cx.Node{}, CCtl.bail
			}
		}
		'circuit-breaker' {
			tv, ok := r.region_val(n, 0, mut env)
			if !ok {
				return cx.Node{}, CCtl.bail
			}
			threshold = scalar_f64(tv) or { return cx.Node{}, CCtl.bail }
			if threshold < 0.0 || threshold > 1.0 {
				return cx.Node{}, CCtl.bail
			}
			wt := r.region_dur(n, 1, mut env) or { return cx.Node{}, CCtl.bail }
			window_ns := duration_to_ns(wt) or { return cx.Node{}, CCtl.bail }
			rt := r.region_dur(n, 2, mut env) or { return cx.Node{}, CCtl.bail }
			reset_ns = duration_to_ns(rt) or { return cx.Node{}, CCtl.bail }
			// min-samples is read at enter as the walker reads it
			if n.c.keys[3] != 'A' {
				_, mok := r.region_val(n, 3, mut env)
				if !mok {
					return cx.Node{}, CCtl.bail
				}
			}
			key = r.region_key(n, 4, mut env) or { return cx.Node{}, CCtl.bail }
			ident = cb_identity(key, threshold, window_ns, reset_ns)
			if r.eff_noted() {
				return cx.Node{}, CCtl.bail
			}
			admitted, rec, _ := cb_enter(key, window_ns, mut env, false)
			if !admitted {
				return cx.Node{}, CCtl.bail
			}
			cbrec = rec
		}
		'timeout' {
			dt := r.region_dur(n, 0, mut env) or { return cx.Node{}, CCtl.bail }
			dns := duration_to_ns(dt) or { return cx.Node{}, CCtl.bail }
			if dns <= 0 {
				return cx.Node{}, CCtl.bail
			}
			ident = [cx.mk_int(dns)]
			deadline = env.state.clock_now() + dns
			res = cx.mk_int(deadline)
		}
		'retry' {
			mv, ok := r.region_val(n, 0, mut env)
			if !ok {
				return cx.Node{}, CCtl.bail
			}
			max_n := scalar_int(mv) or { return cx.Node{}, CCtl.bail }
			if max_n <= 0 {
				return cx.Node{}, CCtl.bail
			}
			mut cfg := RetryCfg{
				backoff:  n.c.keys[2]
				jitter:   n.c.keys[3]
				delay_ns: i64(100) * 1_000_000
			}
			if n.c.keys[1] != 'A' {
				dt := r.region_dur(n, 1, mut env) or { return cx.Node{}, CCtl.bail }
				dns := duration_to_ns(dt) or { return cx.Node{}, CCtl.bail }
				if dns < 0 {
					return cx.Node{}, CCtl.bail
				}
				cfg.delay_ns = dns
			}
			ident = retry_identity(max_n, cfg)
		}
		else {
			return cx.Node{}, CCtl.bail
		}
	}
	if r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	idx := r.eff_region_open('?' + n.name, ident, res)
	if idx >= 0 && eff_bail_due(root.nap) {
		return cx.Node{}, CCtl.bail
	}
	saved := env.timeout_scope
	mut ts := unsafe { &TimeoutScope(nil) }
	if n.name == 'timeout' {
		ts = timeout_enter(deadline, false, mut env)
	}
	v, cv := r.exec(n.c.fbody, mut env)
	if n.name == 'timeout' {
		env.timeout_scope = saved
		// the bail paths below leave the region OPEN: a deadline this run
		// fired is in its entry, for the re-run's scope (timeout_cancel_ours)
		if ts.fired {
			r.eff_region_fired(idx)
		}
	}
	if cv != .val {
		return v, CCtl.bail
	}
	if (v.is_element() && is_err_value(v)) || v.is_iterator_node() || v.is_lazy_record() {
		return cx.Node{}, CCtl.bail
	}
	if n.name == 'timeout' && timeout_expired(ts, mut env) {
		return cx.Node{}, CCtl.bail
	}
	// Rule N (https://github.com/cx-home/cx-core-code/issues/432, JUDGE-432 (5)):
	// the close is an acting point — a refusal noted while the body ran (a pure
	// callee's walker fallback refused a step's effect) bails here, before the
	// exit action and the close. The region stays OPEN in the log, as on the
	// bail paths above: the re-run walks its body under the logged enter and
	// makes the refused call once (a CLOSED entry would answer the region
	// without its body — the refused effect never made, silently)
	if r.eff_noted() {
		return cx.Node{}, CCtl.bail
	}
	// the exit action and the close are one step: no bail point between them
	if n.name == 'circuit-breaker' {
		cb_exit(key, cbrec, v, threshold, reset_ns, i64(10), mut env)
	}
	r.eff_region_close(idx, v)
	// a bail right after the close (CX_EFF_BAIL_AT): the region is closed, its
	// value logged — the re-run answers it from the CLOSED entry
	if idx >= 0 && eff_bail_due(root.nap) {
		return cx.Node{}, CCtl.bail
	}
	return v, CCtl.val
}

// eff_raise_err is a logged def call's raise as the walker's re-run answers it:
// a cancellation keeps its code (CXER0260 — the enclosing [?timeout] region's
// re-run takes it as its own, timeout_cancel_ours), any other raise its text
fn eff_raise_err(raised string) IError {
	pre := 'cx-err:CXER0260: '
	if raised.starts_with(pre) {
		return EvalError{
			code:    'cx-err:CXER0260'
			message: raised[pre.len..]
		}
	}
	return error(raised)
}

// crun_native_call hands a call to the one function its pack declared for the
// name, past the name tests of dispatch_call_fallback_at, none of which is the
// name's (CallRoute.direct) — unless that function reads more than the name: a
// log is armed, too few arguments, an element first (a client called by postfix)
@[inline]
fn crun_native_call(cr &CallRoute, name string, args []cx.Node, kept &BuiltinRoute, mut env MatchEnv) ?cx.Node {
	if !isnil(cr) && cr.direct && args.len >= cr.route.min_args && isnil(eff_replay_held())
		&& (args.len == 0 || !args[0].is_element()) {
		if r := ring2_direct_call(cr.route.direct, name, args) {
			return r
		}
	}
	return dispatch_call_fallback_at(name, args, kept, mut env)
}
